use super::{
    AuditEvent, Caller, Ticket, mask, metadata,
    tools::{self, Problem, SQL_MAX, Tool},
};
use crate::{
    db::{McpScope, Profile},
    policy::ReadSql,
    service::State,
};
use serde_json::{Value, json};
use std::{borrow::Cow, sync::Arc};
use uuid::Uuid;

/// All database choices are local to a single request. Neither the persisted
/// profile nor any desktop session is modified by an MCP request.
pub(super) fn select_database(
    p: &mut Profile,
    name: &str,
    requested: Option<&str>,
) -> Result<(), Problem> {
    if p.is_sqlite() {
        if requested.is_some_and(|db| db != "main") {
            return Err(Problem::DatabaseUnknown);
        }
        p.database = "main".into();
    } else if matches!(
        name,
        "list_databases" | "server_info" | "process_list" | "kill_query"
    ) {
        p.database.clear();
        p.databases.clear();
    } else if let Some(db) = requested {
        p.database = db.into();
        p.databases.clear();
    } else if p.database.is_empty()
        && !matches!(
            name,
            "run_query" | "start_query" | "explain_query" | "export_results"
        )
    {
        return Err(Problem::DatabaseRequired);
    }
    Ok(())
}

pub(super) fn register<'a>(
    s: &State,
    client: Caller,
    p: &Profile,
    name: &str,
    sql: &'a str,
) -> Result<(Arc<Ticket>, ReadSql<'a>), Problem> {
    let read = check_read(client, p.is_sqlite(), &p.database, name, sql)?;
    Ok((s.admit(client, p, name)?, read))
}

pub(super) fn check_read<'s>(
    client: Caller,
    sqlite: bool,
    database: &str,
    name: &str,
    sql: &'s str,
) -> Result<ReadSql<'s>, Problem> {
    // EXPLAIN 前缀由服务添加，不占用户的 SQL 配额和错误位置。
    let prefix = if name == "explain_query" {
        metadata::explain_prefix(sqlite).len()
    } else {
        0
    };
    if sql.len() > SQL_MAX + prefix {
        return Err(Problem::Arguments);
    }
    let check = if client.local() {
        crate::policy::desktop_read(sql, sqlite)
    } else if sqlite {
        crate::policy::sqlite_read(sql, tools::is_detailed_schema(name))
    } else if name == "get_routine_definition" {
        // 只有内部生成的 SHOW CREATE 可以使用对象查看器的固定语法。
        crate::policy::desktop_read(sql, false)
    } else if matches!(
        name,
        "run_query"
            | "start_query"
            | "explain_query"
            | "sample_table"
            | "count_rows"
            | "export_results"
    ) {
        crate::policy::mcp_read(sql, database)
    } else {
        crate::policy::read(sql)
    };
    check.map_err(|mut issue| {
        issue.position = issue.position.saturating_sub(prefix).max(1);
        Problem::Rejected(issue)
    })
}

pub(crate) fn read_problem(error: &anyhow::Error) -> Problem {
    if let Some(issue) = error.downcast_ref::<crate::policy::ReadIssue>() {
        return Problem::Rejected(*issue);
    }
    if let Some(e) = error.downcast_ref::<mysql::Error>() {
        use mysql::{DriverError, Error};
        return match e {
            Error::DriverError(DriverError::MismatchedStmtParams(..)) => Problem::Arguments,
            Error::DriverError(DriverError::PacketTooLarge) => Problem::TooLarge,
            // 当前驱动未导出包解码错误类型。只匹配本地编解码器的固定提示。
            Error::CodecError(e) if e.to_string() == "Packet is larger than max_allowed_packet" => {
                Problem::TooLarge
            }
            Error::MySqlError(e) => match e.code {
                1044 | 1049 => Problem::DatabaseUnknown,
                1046 => Problem::DatabaseRequired,
                1054 => Problem::ColumnsUnknown,
                1146 => Problem::TableUnknown,
                1305 | 1347 | 1360 | 1539 => Problem::DefinitionUnavailable,
                _ => Problem::Failed,
            },
            _ => Problem::Failed,
        };
    }
    if let Some(e) = error.downcast_ref::<rusqlite::Error>() {
        if matches!(e, rusqlite::Error::InvalidParameterCount(..)) {
            return Problem::Arguments;
        }
        let message = e.to_string();
        if message.starts_with("no such table:") {
            return Problem::TableUnknown;
        }
        if message.starts_with("no such column:") {
            return Problem::ColumnsUnknown;
        }
    }
    match error.to_string().as_str() {
        "Access revoked" | "连接不存在或未授权" => Problem::NotShared,
        "MCP credentials unavailable" => Problem::Locked,
        "MCP database unavailable" => Problem::DatabaseUnknown,
        "结果超出缓存上限，请缩小查询范围" | "行超过 4 MiB，请使用投影或 SUBSTRING 查询" => {
            Problem::TooLarge
        }
        _ => Problem::Failed,
    }
}

pub(super) fn execute(
    s: &State,
    t: &Ticket,
    p: &Profile,
    sql: &ReadSql<'_>,
    params: &[Value],
) -> Result<Value, Problem> {
    let result = crate::service::run_background(|| s.read_mcp(t, p, sql, params))
        .map_err(|e| read_problem(&e));
    if let Err(problem) = &result {
        let _ = t.failure.set(*problem);
        t.job.done(Some("Read failed".to_string()));
    }
    t.check_read()?;
    let mut result = result?;
    if !t.query() && !t.client.local() {
        mask(&mut result);
    }
    Ok(result)
}

pub(super) fn start_query(
    state: &Arc<State>,
    ticket: &Arc<Ticket>,
    origin: Caller,
    run: impl FnOnce(&State, &Ticket) -> bool + Send + 'static,
) -> Result<Value, Problem> {
    let state = state.clone();
    let worker = ticket.clone();
    let launch = std::thread::Builder::new().spawn(move || {
        let ok = run(&state, &worker);
        state.log(AuditEvent {
            origin: Some(origin),
            elapsed: Some(worker.created.elapsed()),
            ..AuditEvent::local(&worker.job.profile, "background_read", ok)
        });
        state.finish_mcp_task(worker);
    });
    start_reply(ticket, launch)
}

fn start_reply(
    t: &Ticket,
    launch: std::io::Result<std::thread::JoinHandle<()>>,
) -> Result<Value, Problem> {
    if launch.is_err() {
        // 登记早于线程创建。启动失败也必须交付终态，否则队列槽位永远不能回收。
        let _ = t.failure.set(Problem::Busy);
        t.job.done(Some("Read failed".into()));
        return Err(Problem::Busy);
    }
    Ok(json!({"task":t.id.to_string()}))
}

/// 仅允许固定的元数据工具跨越结构授权边界。采样不能提交 SQL、通配符或别名。
fn authorize(scope: McpScope, name: &str, args: &Value) -> Result<(), Problem> {
    if scope == McpScope::Off {
        return Err(Problem::NotShared);
    }
    if scope >= McpScope::Read || tools::is_metadata(name) {
        return Ok(());
    }
    if scope == McpScope::Sample
        && name == "sample_table"
        && args["offset"].as_u64().unwrap_or(0) == 0
        && args["limit"].as_u64().unwrap_or(tools::SAMPLE_DEFAULT) <= 5
        && args["columns"].as_array().is_some_and(|cols| {
            !cols.is_empty()
                && cols.iter().all(|c| {
                    c.as_str()
                        .is_some_and(|s| s.trim() != "*" && !super::sensitive(s))
                })
        })
    {
        return Ok(());
    }
    Err(Problem::Scope)
}

pub(super) fn call<'a>(
    s: &Arc<State>,
    spec: &Tool,
    a: &'a Value,
    origin: Caller,
    audit_profile: &mut &'a str,
) -> Result<Value, Problem> {
    spec.check(a)?;
    let client = origin;
    let name = spec.name;
    if name == "list_connections" {
        return Ok(metadata::Page::new(a).connections(s.mcp_connections(), a));
    }
    let id = a["connection"].as_str().unwrap();
    let mut profile = s
        .operation_profile(client, id)
        .map_err(|_| Problem::NotShared)?;
    // 只记录已匹配的收藏 ID，不把未验证的客户端参数持久化。
    *audit_profile = id;
    if client.local() {
        if name == "execute_sql" && profile.readonly {
            return Err(Problem::WriteDenied);
        }
    } else {
        if name == "execute_sql" && !profile.mcp_writable() {
            return Err(Problem::WriteDenied);
        }
        authorize(profile.mcp.scope(), name, a)?;
    }
    if name == "get_query_history" {
        return Ok(json!({"queries":s.activity.list(Some((client,id)))}));
    }
    if matches!(name, "get_query" | "cancel_query") {
        let token = Uuid::parse_str(a["task"].as_str().unwrap()).map_err(|_| Problem::Arguments)?;
        let mut page = metadata::Page::with_default(a, tools::QUERY_PAGE);
        page.wait = client.local();
        return s
            .activity
            .access(client, id, token, name == "cancel_query", page);
    }
    select_database(&mut profile, name, a["database"].as_str())?;
    if tools::is_detailed_schema(name) {
        return super::context::read(s, &profile, client, name, a);
    }
    let params = a["params"].as_array().map_or(&[][..], Vec::as_slice);
    if name == "execute_sql" {
        use crate::db::{TransactionItem, WriteRequest};
        let request = if let Some(items) = a["statements"].as_array() {
            let mut plan = Vec::with_capacity(items.len());
            for (index, item) in items.iter().enumerate() {
                let params = item["params"].as_array().map_or(&[][..], Vec::as_slice);
                let dml = crate::policy::transaction_dml(
                    item["sql"].as_str().unwrap(),
                    profile.is_sqlite(),
                    &profile.database,
                );
                let dml = match dml {
                    Some(dml) if dml.bindings == params.len() => dml,
                    invalid => {
                        let mut value = if invalid.is_some() {
                            Problem::Arguments
                        } else {
                            Problem::TransactionTarget
                        }
                        .details();
                        value["failedAt"] = json!(index + 1);
                        value["statementCount"] = json!(items.len());
                        return Ok(value);
                    }
                };
                plan.push(TransactionItem {
                    dml,
                    params,
                    expected: item["expectedAffectedRows"].as_u64(),
                });
            }
            WriteRequest::Transaction(plan)
        } else {
            let plan = crate::policy::write(
                a["sql"].as_str().unwrap(),
                profile.is_sqlite(),
                &profile.database,
            )
            .ok_or(Problem::WriteRejected)?;
            WriteRequest::Single(plan, params)
        };
        return s.write_sql(client, &profile, a, request);
    }
    if name == "export_results" {
        let sql = a["sql"].as_str().unwrap();
        if !client.local() && !profile.mcp.operations.export_results {
            return Err(Problem::OperationDenied);
        }
        let read = check_read(client, profile.is_sqlite(), &profile.database, name, sql)?;
        return s.export_results(client, &profile, a, &read, params);
    }
    if matches!(name, "process_list" | "kill_query")
        || (name == "server_info" && !profile.is_sqlite())
    {
        return s.server_operation(client, &profile, name, a);
    }
    if let Some(items) = a["statements"].as_array() {
        return super::batch::read(s, origin, profile, name, items, a);
    }
    let (sql, page) = if matches!(name, "run_query" | "start_query") {
        (Cow::Borrowed(a["sql"].as_str().unwrap()), None)
    } else {
        let (sql, page) = metadata::query(name, a, profile.is_sqlite(), &profile.database)?;
        (Cow::Owned(sql), page)
    };
    let (ticket, read) = register(s, client, &profile, name, &sql)?;
    if name == "start_query" {
        let read = read.into_owned();
        let params = params.to_vec();
        return start_query(s, &ticket, origin, move |state, worker| {
            execute(state, worker, &profile, &read, &params).is_ok()
        });
    }
    let result = execute(s, &ticket, &profile, &read, params)?;
    if name == "run_query" {
        return ticket.page(metadata::Page::with_default(a, tools::QUERY_PAGE));
    }
    // 驱动成功不代表工具拿到了可交付的定义或完整页面。
    finish_rows(&ticket, profile.is_sqlite(), a, page, result).inspect_err(|_| {
        let _ = ticket.returned.set(0);
        ticket.job.done(Some("Read failed".into()));
    })
}

fn finish_rows(
    ticket: &Ticket,
    sqlite: bool,
    a: &Value,
    page: Option<metadata::Page>,
    mut result: Value,
) -> Result<Value, Problem> {
    let name = ticket.action.as_str();
    if let Some(page) = page {
        if !result["rows"].is_array() || result["truncated"] != false {
            return Err(Problem::TooLarge);
        }
        ticket.finish_page(page, &mut result);
    }
    if name == "sample_table" {
        result["sample"] = json!(true);
        result["offset"] = json!(a["offset"].as_u64().unwrap_or(0));
        result["limit"] = json!(a["limit"].as_u64().unwrap_or(tools::SAMPLE_DEFAULT));
        if let Some(map) = result.as_object_mut() {
            for key in ["total", "page", "pages", "truncated"] {
                map.remove(key);
            }
        }
    }
    if name == "get_routine_definition" {
        if result["truncated"] != false {
            return Err(Problem::TooLarge);
        }
        if result["count"] == 0 && a["type"] == "view" {
            return Err(Problem::TableUnknown);
        }
        // SHOW CREATE 在权限不足时可能只返回名称而定义为 NULL。
        let column = match (sqlite, a["type"].as_str()) {
            (true, _) => 0,
            (_, Some("view")) => 1,
            (_, Some("event")) => 3,
            _ => 2,
        };
        if !result["rows"][0][column]
            .as_str()
            .is_some_and(|s| !s.trim().is_empty())
        {
            return Err(Problem::DefinitionUnavailable);
        }
    }
    if matches!(
        name,
        "describe_table" | "show_create_table" | "get_table_ddl"
    ) && a["offset"].as_u64().unwrap_or(0) == 0
        && result["count"] == 0
    {
        return Err(Problem::TableUnknown);
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn launch_failure_releases_capacity_and_allows_shutdown() -> anyhow::Result<()> {
        let queue = crate::mcp::Activity::default();
        let client = Caller::Stdio(Uuid::new_v4());
        for _ in 0..33 {
            let ticket = queue.register(client, "demo", "start_query")?;
            let launch = Err(std::io::Error::other("fixture"));
            assert_eq!(start_reply(&ticket, launch), Err(Problem::Busy));
            assert_eq!(
                queue.access(
                    client,
                    "demo",
                    ticket.id,
                    false,
                    metadata::Page::new(&json!({}))
                ),
                Err(Problem::Busy)
            );
            assert!(queue.pending_jobs().is_empty());
        }
        queue.begin_shutdown()
    }

    #[test]
    fn database_selection_is_per_request() {
        let mut p = Profile {
            database: "start".into(),
            ..Profile::default()
        };
        select_database(&mut p, "list_databases", None).unwrap();
        assert_eq!(p.database, "");
        assert_eq!(
            select_database(&mut p, "list_tables", None),
            Err(Problem::DatabaseRequired)
        );
        select_database(&mut p, "run_query", None).unwrap();
        select_database(&mut p, "list_tables", Some("reporting")).unwrap();
        assert_eq!(p.database, "reporting");
        let mut second = p.clone();
        select_database(&mut second, "compare_schema", Some("warehouse")).unwrap();
        assert_eq!(p.database, "reporting");
        assert_eq!(second.database, "warehouse");
        p.id = "demo".into();
        assert_eq!(
            select_database(&mut p, "list_tables", Some("warehouse")),
            Err(Problem::DatabaseUnknown)
        );
    }
}
