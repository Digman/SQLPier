//! Local commands share validated database operations with the protocol adapter.
//! No management RPC, user-selected client or MCP grants cross this boundary.
use super::{Caller, Problem, State, TOOLS, invoke, tools};
use anyhow::Result;
use serde::Deserialize;
use serde_json::Value;
use std::sync::Arc;
use uuid::Uuid;

pub(crate) use super::compat::transaction_outcome;
pub(crate) use super::metadata::Names;
pub(crate) use super::tools::SQL_MAX;

/// Public commands map to explicit operations. Future tools need a deliberate CLI mapping.
pub(crate) const COMMANDS: &[(&str, &str)] = &[
    ("databases", "list_databases"),
    ("tables", "list_tables"),
    ("columns", "search_columns"),
    ("describe", "describe_table"),
    ("ddl", "show_create_table"),
    ("views", "list_views"),
    ("procedures", "list_procedures"),
    ("functions", "list_functions"),
    ("triggers", "list_triggers"),
    ("definition", "get_routine_definition"),
    ("indexes", "list_indexes"),
    ("foreign-keys", "list_foreign_keys"),
    ("context", "get_table_context"),
    ("compare", "compare_schema"),
    ("count", "count_rows"),
    ("sizes", "table_sizes"),
    ("sample", "sample_table"),
    ("server-info", "server_info"),
    ("processes", "process_list"),
    ("explain", "explain_query"),
    ("query", "run_query"),
    ("start", "start_query"),
    ("get", "get_query"),
    ("cancel", "cancel_query"),
    ("history", "get_query_history"),
    ("write", "execute_sql"),
    ("kill", "kill_query"),
    ("export", "export_results"),
];

fn spec(name: &str, args: &Value) -> Result<&'static tools::Tool, Problem> {
    if !(name == "search_schema" || COMMANDS.iter().any(|&(_, op)| op == name))
        || name == "execute_sql" && !args["database"].is_string()
    {
        return Err(Problem::Arguments);
    }
    TOOLS
        .iter()
        .find(|tool| tool.name == name)
        .ok_or(Problem::Arguments)
}

pub(crate) fn validate(name: &str, args: &Value) -> Result<(), Problem> {
    if name == "list_connections" {
        return TOOLS
            .iter()
            .find(|t| t.name == name)
            .ok_or(Problem::Arguments)?
            .check(args);
    }
    spec(name, args)?.check(args)
}

/// Shell shortcuts run on the already bound interactive session, never a
/// second connection looked up by a possibly edited favorite.
pub(crate) fn catalog(name: &str, args: &Value, sqlite: bool, db: &str) -> Result<String, Problem> {
    validate(name, args)?;
    if name != "list_databases" && db.is_empty() {
        return Err(Problem::DatabaseRequired);
    }
    super::metadata::query(name, args, sqlite, db).map(|(sql, _)| sql)
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    action: String,
    args: Value,
}

pub(crate) fn cli(s: &Arc<State>, channel: Uuid, packet: Value) -> Result<Value> {
    let Request { action, args } = serde_json::from_value(packet)?;
    // A synchronous read is cancelled on EOF. Explicit background tasks and
    // paged or batched results live in this OS user's private service.
    let (name, caller) = match action.as_str() {
        "read" => ("start_query", Caller::Cli(channel)),
        name @ ("start_query" | "run_query") => (name, Caller::CliTask(channel)),
        name => (name, Caller::Cli(channel)),
    };
    let result = match spec(name, &args) {
        Ok(tool) => invoke(s, tool, &args, caller),
        Err(error) => error.details(),
    };
    Ok(local_response(result))
}

/// Keep shared failure codes and receipts, but point the caller to commands
/// available in this interface. Local parsing can fail before a channel opens.
pub(crate) fn local_response(mut result: Value) -> Value {
    let hint = match result["code"].as_str() {
        Some("not_shared") => {
            result["code"] = "connection_not_found".into();
            result["message"] = "Saved connection unavailable or changed.".into();
            "Check the connection ID with sqlpier ls."
        }
        Some("invalid_arguments") => {
            result["message"] = "Invalid command arguments. See sqlpier --help.".into();
            "Check the options, input fields and limits. Send decimals and large integers as strings."
        }
        Some("unknown_task") => {
            result["message"] = "Task unavailable for this connection.".into();
            "Use sqlpier history -c ID with the original connection and running service."
        }
        Some("write_denied" | "operation_denied") => {
            "Check the saved connection's read-only setting and database permissions."
        }
        Some("connection_locked") => {
            "Unlock in SQLPier or use sqlpier connections unlock ID --request with protected stdin."
        }
        Some("database_required" | "database_unavailable") => {
            "Use sqlpier dbs -c ID, then select a database with -d DB. For SQLite use main."
        }
        Some("table_unavailable") => {
            "Verify the exact name with sqlpier tables -c ID --search NAME."
        }
        Some("column_unavailable") => "Check the column names with sqlpier describe -c ID TABLE.",
        Some("unsupported_engine") => {
            result["message"] = "Command unavailable for this engine.".into();
            "Check the engine with sqlpier connections show ID."
        }
        Some("write_rejected") => {
            result["message"] = "Unsupported statement for sqlpier write.".into();
            "Use one DML or table/index DDL statement without returned rows. For reads use sqlpier query."
        }
        Some("result_too_large") => {
            "Request fewer rows or columns. Use sqlpier describe for each table."
        }
        Some("read_failed") => "Check the database, object names and database account permissions.",
        _ => return result,
    };
    result["hint"] = hint.into();
    result
}

#[test]
fn all_database_operations_have_a_cli_entry() {
    use std::collections::BTreeSet;
    let mut actual: BTreeSet<_> = COMMANDS.iter().map(|&(_, action)| action).collect();
    actual.extend(["list_connections", "search_schema", "get_table_ddl"]);
    assert_eq!(actual, TOOLS.iter().map(|t| t.name).collect());
}
