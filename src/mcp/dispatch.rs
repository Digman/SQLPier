use super::{
    Ticket, mask, metadata,
    tools::{Problem, SQL_MAX, Tool},
};
use crate::{db::Profile, service::State};
use serde_json::{Value, json};
use std::sync::{Arc, atomic::Ordering};
use uuid::Uuid;

/// All database choices are local to a single read. Neither the persisted
/// profile nor any desktop session is modified by an MCP request.
fn select_database(p: &mut Profile, name: &str, requested: Option<&str>) -> Result<(), Problem> {
    if p.id == "demo" || !p.sqlite.is_empty() {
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

fn register(
    s: &State,
    client: Uuid,
    p: &Profile,
    name: &str,
    sql: &str,
) -> Result<Arc<Ticket>, Problem> {
    if sql.len() > SQL_MAX || crate::policy::read(sql).is_err() {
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

fn execute(s: &State, t: &Ticket, p: &Profile, sql: &str) -> Result<Value, Problem> {
    let result =
        crate::service::run_background(|| s.read_mcp(t, p, sql)).map_err(|e| read_problem(&e));
    if let Err(problem) = &result {
        let _ = t.failure.set(*problem);
        t.job.done(Some("Read failed".to_string()));
    }
    if t.revoked.load(Ordering::Acquire) {
        return Err(Problem::NotShared);
    }
    if t.job.cancel.load(Ordering::Acquire) {
        return Err(Problem::Interrupted);
    }
    let mut result = result?;
    mask(&mut result);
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

pub(super) fn call(s: &Arc<State>, spec: &Tool, a: &Value, client: Uuid) -> Result<Value, Problem> {
    spec.check(a)?;
    let name = spec.name;
    if name == "list_connections" {
        return Ok(metadata::Page::new(a).connections(s.list(true), a));
    }
    let id = a["connection"].as_str().unwrap();
    let mut profile = s.shared_profile(id).map_err(|_| Problem::NotShared)?;
    if name == "get_query_history" {
        return Ok(json!({"queries":s.activity.list(Some((client,id)))}));
    }
    if matches!(name, "get_query" | "cancel_query") {
        let token = Uuid::parse_str(a["task"].as_str().unwrap()).map_err(|_| Problem::Arguments)?;
        return s.activity.access(client, id, token, name == "cancel_query");
    }
    let lite = profile.id == "demo" || !profile.sqlite.is_empty();
    select_database(&mut profile, name, a["database"].as_str())?;
    if name == "compare_schema" {
        let read_columns = |p: &Profile, key: &str| -> Result<(Value, Arc<Ticket>), Problem> {
            let sql = metadata::columns(lite, a[key].as_str().unwrap());
            let ticket = register(s, client, p, name, &sql)?;
            let mut data = execute(s, &ticket, p, &sql)?;
            if data["truncated"] != false {
                return Err(Problem::TooLarge);
            }
            if !data["rows"].as_array().is_some_and(|rows| !rows.is_empty()) {
                return Err(Problem::TableUnknown);
            }
            Ok((data["rows"].take(), ticket))
        };
        let mut right_profile = profile.clone();
        select_database(&mut right_profile, name, a["other_database"].as_str())?;
        let (left, first) = read_columns(&profile, "table")?;
        let (right, second) = read_columns(&right_profile, "other_table")?;
        if first.revoked.load(Ordering::Acquire) || second.revoked.load(Ordering::Acquire) {
            return Err(Problem::NotShared);
        }
        if first.job.cancel.load(Ordering::Acquire) || second.job.cancel.load(Ordering::Acquire) {
            return Err(Problem::Interrupted);
        }
        return Ok(json!({"equal":left==right,"left":left,"right":right,
            "scope":"describe_table","note":if lite {
                "SQLite table_info omits hidden and generated columns. Check show_create_table for complete DDL."
            } else {
                "Column metadata only. Check show_create_table for generated expressions, indexes and constraints."
            }
        }));
    }
    let (sql, page) = metadata::query(name, a, lite)?;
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
    if let Some(page) = page {
        if !result["rows"].is_array() || result["truncated"] != false {
            return Err(Problem::TooLarge);
        }
        page.finish(&mut result, "rows");
        let _ = ticket.returned.set(result["count"].as_u64().unwrap_or(0));
    }
    if name == "sample_table" {
        result["sample"] = json!(true);
        result["limit"] = json!(a["limit"].as_u64().unwrap_or(super::tools::SAMPLE_DEFAULT));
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
                queue.access(client, "demo", ticket.id, false),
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
