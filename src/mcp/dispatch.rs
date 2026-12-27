use super::{
    Ticket, mask, metadata,
    tools::{self, Problem, SQL_MAX, Tool},
};
use crate::{
    db::{McpScope, Profile},
    service::State,
};
use serde_json::{Value, json};
use std::sync::Arc;
use uuid::Uuid;

/// All database choices are local to a single read. Neither the persisted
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
    } else if name == "list_databases" {
        p.database.clear();
    } else if let Some(db) = requested {
        p.database = db.into();
    } else if p.database.is_empty()
        && !matches!(name, "run_query" | "start_query" | "explain_query")
    {
        return Err(Problem::DatabaseRequired);
    }
    Ok(())
}

pub(super) fn register(
    s: &State,
    client: Uuid,
    p: &Profile,
    name: &str,
    sql: &str,
) -> Result<Arc<Ticket>, Problem> {
    let check = if p.is_sqlite() {
        crate::policy::sqlite_read(sql, tools::is_detailed_schema(name))
    } else {
        crate::policy::read(sql)
    };
    if sql.len() > SQL_MAX || check.is_err() {
        return Err(Problem::Rejected);
    }
    s.register_read(client, p, name).map_err(|e| {
        if e.to_string() == "Access revoked" {
            Problem::NotShared
        } else {
            Problem::Busy
        }
    })
}

fn read_problem(error: &anyhow::Error) -> Problem {
    if let Some(mysql::Error::MySqlError(e)) = error.downcast_ref::<mysql::Error>() {
        return match e.code {
            1044 | 1049 => Problem::DatabaseUnknown,
            1046 => Problem::DatabaseRequired,
            1054 => Problem::ColumnsUnknown,
            1146 => Problem::TableUnknown,
            _ => Problem::Failed,
        };
    }
    if let Some(e) = error.downcast_ref::<rusqlite::Error>() {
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
        "结果超出缓存上限，请缩小查询范围" | "行超过 4 MiB，请使用投影或 SUBSTRING 查询" => {
            Problem::TooLarge
        }
        _ => Problem::Failed,
    }
}

pub(super) fn execute(s: &State, t: &Ticket, p: &Profile, sql: &str) -> Result<Value, Problem> {
    let result =
        crate::service::run_background(|| s.read_mcp(t, p, sql)).map_err(|e| read_problem(&e));
    if let Err(problem) = &result {
        let _ = t.failure.set(*problem);
        t.job.done(Some("Read failed".to_string()));
    }
    t.check_read()?;
    let mut result = result?;
    if !t.query() {
        mask(&mut result);
    }
    Ok(result)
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
    if scope == McpScope::Read || tools::is_metadata(name) {
        return Ok(());
    }
    if scope == McpScope::Sample
        && name == "sample_table"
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

pub(super) fn call(
    s: &Arc<State>,
    spec: &Tool,
    a: &Value,
    client: Uuid,
    writes: bool,
) -> Result<Value, Problem> {
    spec.check(a)?;
    let name = spec.name;
    if name == "list_connections" {
        return Ok(metadata::Page::new(a).connections(s.mcp_connections(writes), a));
    }
    let id = a["connection"].as_str().unwrap();
    if name == "write_row" {
        let change = crate::db::RowChange::parse(a).ok_or(Problem::Arguments)?;
        let affected = s.write_mcp(client, id, &change)?;
        return Ok(json!({"committed":true,"affectedRows":affected}));
    }
    let mut profile = s.shared_profile(id).map_err(|_| Problem::NotShared)?;
    authorize(profile.mcp.read_scope(), name, a)?;
    if name == "get_query_history" {
        return Ok(json!({"queries":s.activity.list(Some((client,id)))}));
    }
    if matches!(name, "get_query" | "cancel_query") {
        let token = Uuid::parse_str(a["task"].as_str().unwrap()).map_err(|_| Problem::Arguments)?;
        let page = metadata::Page::with_default(a, tools::QUERY_PAGE);
        return s
            .activity
            .access(client, id, token, name == "cancel_query", page);
    }
    select_database(&mut profile, name, a["database"].as_str())?;
    if tools::is_detailed_schema(name) {
        return super::context::read(s, &profile, client, name, a);
    }
    let (sql, page) = metadata::query(name, a, profile.is_sqlite())?;
    let ticket = register(s, client, &profile, name, &sql)?;
    if name == "start_query" {
        let state = s.clone();
        let worker = ticket.clone();
        let launch = std::thread::Builder::new().spawn(move || {
            let ok = execute(&state, &worker, &profile, &sql).is_ok();
            state.log(&worker.job.profile, "background_read", ok);
        });
        return start_reply(&ticket, launch);
    }
    let mut result = execute(s, &ticket, &profile, &sql)?;
    if name == "run_query" {
        return ticket.page(metadata::Page::with_default(a, tools::QUERY_PAGE));
    }
    if let Some(page) = page {
        if !result["rows"].is_array() || result["truncated"] != false {
            return Err(Problem::TooLarge);
        }
        page.finish(&mut result, "rows");
        let _ = ticket.returned.set(result["count"].as_u64().unwrap_or(0));
    }
    if name == "sample_table" {
        result["sample"] = json!(true);
        result["limit"] = json!(a["limit"].as_u64().unwrap_or(tools::SAMPLE_DEFAULT));
        if let Some(map) = result.as_object_mut() {
            for key in ["total", "page", "pages", "truncated"] {
                map.remove(key);
            }
        }
    }
    if matches!(name, "describe_table" | "show_create_table")
        && a["offset"].as_u64().unwrap_or(0) == 0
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
        let client = Uuid::new_v4();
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
