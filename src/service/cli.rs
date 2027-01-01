//! Terminal, pipes and local automation have the same permissions. Legacy
//! positional and management commands keep their original wire format.
use super::{field, mcp};
use anyhow::{Context, Result, bail, ensure};
use mcp::command;
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    fs::File,
    io::{self, BufRead, IsTerminal, Read, Write},
    os::unix::net::UnixStream,
    sync::atomic::{AtomicBool, Ordering},
    time::Duration,
};

mod channel;
mod completion;
mod copy;
mod help;
mod output;
mod personal;
mod shell;
mod terminal;
pub(super) use help::try_help;
use output::Format;

static INTERRUPTED: AtomicBool = AtomicBool::new(false);

fn interrupted() -> bool {
    INTERRUPTED.swap(false, Ordering::AcqRel)
}

// Leave connection library commands such as import and export to the legacy parser.
fn connection_action(sub: Option<&String>) -> Option<&'static str> {
    match sub?.as_str() {
        "list" => Some("list_connections"),
        "search" => Some("search_connections"),
        "show" => Some("show"),
        "test" => Some("test"),
        "add" => Some("add"),
        "update" => Some("update"),
        "remove" => Some("remove"),
        "unlock" => Some("unlock"),
        _ => None,
    }
}

pub(super) fn handles(args: &[String]) -> bool {
    let Some(first) = args.first().map(String::as_str) else {
        return io::stdin().is_terminal();
    };
    match first {
        "connections" => connection_action(args.get(1)).is_some(),
        // A historical profile ID may itself start with a hyphen.
        "query" => {
            args.len() != 2
                || matches!(
                    args[1].as_str(),
                    "-c" | "--connection"
                        | "-d"
                        | "--database"
                        | "-e"
                        | "--execute"
                        | "-f"
                        | "--file"
                        | "--format"
                        | "--request"
                        | "--limit"
                        | "--offset"
                        | "--timing"
                        | "--compact"
                )
        }
        "ls" | "find" | "dbs" | "desc" | "shell" | "copy" => true,
        "-V" | "--version" => false,
        _ => first.starts_with('-') || command::COMMANDS.iter().any(|&(name, _)| name == first),
    }
}

#[derive(Debug)]
struct Failure(Value);
impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        if let Some(index) = self.0["failedAt"].as_u64() {
            write!(f, "Statement {index}. ")?;
        }
        let message = self.0["message"].as_str().unwrap_or("Request failed");
        f.write_str(message)?;
        if self.0["code"] == "read_rejected"
            && let Some(hint) = self.0["hint"].as_str()
            && !message.ends_with(hint)
        {
            write!(f, " {hint}")?;
        }
        Ok(())
    }
}
impl std::error::Error for Failure {}

fn failed_with(e: &anyhow::Error, code: &str) -> bool {
    e.downcast_ref::<Failure>()
        .is_some_and(|f| f.0["code"] == code)
}

fn error(code: &str, message: &str) -> anyhow::Error {
    Failure(json!({"code":code,"message":message})).into()
}

fn reject(problem: mcp::Problem) -> anyhow::Error {
    Failure(command::local_response(problem.details())).into()
}

fn response(mut value: Value) -> Result<Value> {
    if value["ok"] != true {
        return Err(error(
            value["code"].as_str().unwrap_or("invalid_response"),
            value["error"]
                .as_str()
                .unwrap_or("Invalid service response"),
        ));
    }
    ensure!(value.get("data").is_some(), "Missing service response");
    Ok(value["data"].take())
}

fn socket() -> Result<UnixStream> {
    let root = super::root_path()?;
    if super::ensure_directory(&root, false)? {
        match UnixStream::connect(super::socket(&root)) {
            Ok(stream) => return Ok(stream),
            Err(e)
                if matches!(
                    e.kind(),
                    io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                ) => {}
            Err(e) => return Err(e.into()),
        }
    }
    Err(error("service_offline", "SQLPier service is not running"))
}

fn encode(request: Value, limit: u64) -> Result<Vec<u8>> {
    let mut bytes = serde_json::to_vec(&request)?;
    if bytes.len() >= limit as usize {
        return Err(error("invalid_arguments", "Request too large"));
    }
    bytes.push(b'\n');
    Ok(bytes)
}

fn exchange(stream: &UnixStream, bytes: &[u8]) -> Result<Value> {
    super::transport::exchange(stream, bytes, 64 << 20, Duration::from_secs(160))
}

fn send(stream: &UnixStream, request: Value, limit: u64) -> Result<Value> {
    exchange(stream, &encode(request, limit)?)
}

#[derive(Deserialize, serde::Serialize)]
#[serde(untagged, deny_unknown_fields)]
enum SqlInput {
    Single {
        sql: String,
        #[serde(default)]
        params: Vec<Value>,
    },
    Batch {
        statements: Vec<Statement>,
    },
}

// Deserialize before converting to a map. A duplicate key or explicit null
// must not silently discard the caller's affected-row check.
#[derive(Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Statement {
    sql: String,
    #[serde(default)]
    params: Vec<Value>,
    #[serde(
        default,
        deserialize_with = "number",
        skip_serializing_if = "Option::is_none"
    )]
    expected_affected_rows: Option<u64>,
    #[serde(
        default,
        deserialize_with = "number",
        skip_serializing_if = "Option::is_none"
    )]
    limit: Option<u64>,
}

fn number<'de, D: serde::Deserializer<'de>>(d: D) -> std::result::Result<Option<u64>, D::Error> {
    u64::deserialize(d).map(Some)
}

fn input(mut reader: impl Read, max: u64) -> Result<Vec<u8>> {
    let mut bytes = Vec::new();
    reader.by_ref().take(max + 1).read_to_end(&mut bytes)?;
    ensure!(bytes.len() as u64 <= max, "Input too large");
    Ok(bytes)
}

struct Command {
    action: &'static str,
    args: Value,
    format: Format,
}

fn set(args: &mut Value, key: &str, value: impl Into<Value>) -> Result<()> {
    ensure!(args.get(key).is_none(), "Duplicate option: {key}");
    args[key] = value.into();
    Ok(())
}

fn action(words: &mut std::slice::Iter<'_, String>) -> Result<&'static str> {
    if words.as_slice().first().is_none_or(|s| s.starts_with('-')) {
        return Ok(
            if !io::stdin().is_terminal()
                || words.as_slice().iter().any(|s| {
                    matches!(
                        s.as_str(),
                        "-e" | "--execute" | "-f" | "--file" | "--request"
                    )
                })
            {
                "run_query"
            } else {
                "shell"
            },
        );
    }
    let name = words.next().unwrap().as_str();
    match name {
        "connections" => connection_action(words.next()).context("Unknown connections command"),
        "ls" => Ok("list_connections"),
        "find" => Ok("search_connections"),
        "dbs" => Ok("list_databases"),
        "desc" => Ok("describe_table"),
        "shell" => Ok("shell"),
        "copy" => Ok("copy"),
        _ => command::COMMANDS
            .iter()
            .find(|&&(cmd, _)| cmd == name)
            .map(|&(_, op)| op)
            .context("Unknown command. See sqlpier --help"),
    }
}

fn positional(args: &mut Value, action: &str, value: &str) -> Result<()> {
    let key = match action {
        "search_connections" | "search_columns" => "keyword",
        "show" | "test" | "update" | "remove" | "unlock" => "connection",
        "describe_table" | "show_create_table" | "list_indexes" | "list_foreign_keys"
        | "count_rows" | "sample_table" => "table",
        "get_query" | "cancel_query" => "task",
        "kill_query" => return set(args, "process_id", value.parse::<u32>()?),
        "get_routine_definition" => {
            if args.get("type").is_none() {
                "type"
            } else {
                "name"
            }
        }
        "compare_schema" => {
            if args.get("table").is_none() {
                "table"
            } else {
                "other_table"
            }
        }
        "get_table_context" => return push(args, "tables", value),
        _ => bail!("Unexpected argument"),
    };
    set(args, key, value)
}

fn push(args: &mut Value, key: &str, value: &str) -> Result<()> {
    if args.get(key).is_none() {
        args[key] = json!([]);
    }
    args[key]
        .as_array_mut()
        .context("Invalid list")?
        .push(json!(value));
    Ok(())
}

fn parse(words: &[String], format: &mut Format) -> Result<Command> {
    let mut iter = words.iter();
    let mut action = action(&mut iter)?;
    let mut words = iter.map(String::as_str);
    let mut args = json!({});
    let mut source = None;
    let mut formatted = false;
    let mut positional_only = false;
    while let Some(word) = words.next() {
        if positional_only {
            positional(&mut args, action, word)?;
            continue;
        }
        let next = |words: &mut std::iter::Map<_, _>| words.next().context("Missing option value");
        if action == "copy" && !matches!(word, "--request" | "--format") {
            bail!(
                "Copy accepts only --request and --format. Confirm the resulting plan in this process."
            );
        }
        match word {
            "--" => positional_only = true,
            "--format" if !formatted => {
                *format = Format::parse(next(&mut words)?)?;
                formatted = true;
            }
            "-c" | "--connection"
                if !matches!(action, "show" | "test" | "update" | "remove" | "unlock") =>
            {
                set(&mut args, "connection", next(&mut words)?)?
            }
            "-d" | "--database" => set(&mut args, "database", next(&mut words)?)?,
            "--search" if action == "list_tables" => {
                action = "search_schema";
                set(&mut args, "keyword", next(&mut words)?)?;
            }
            "--limit" | "--offset" | "--result-index" => {
                let key = if word == "--result-index" {
                    "resultIndex"
                } else {
                    &word[2..]
                };
                set(&mut args, key, next(&mut words)?.parse::<u64>()?)?;
            }
            "--column" => push(&mut args, "columns", next(&mut words)?)?,
            "--direction" | "--other-database" | "--match" | "--if-fingerprint" | "--path"
            | "--file-format" => {
                let key = if word == "--file-format" {
                    "format".into()
                } else {
                    word[2..].replace('-', "_")
                };
                set(&mut args, &key, next(&mut words)?)?;
            }
            "--include-ddl" | "--include-path" | "--full" | "--timing" | "--compact" => {
                set(&mut args, &word[2..].replace('-', "_"), true)?
            }
            "--request" if action == "copy" => set(&mut args, "copyInput", true)?,
            "--request" | "-e" | "--execute" | "-f" | "--file" => {
                ensure!(source.is_none(), "Choose only one input source");
                source = Some((
                    word,
                    if word == "--request" {
                        ""
                    } else {
                        next(&mut words)?
                    },
                ));
            }
            arg if !arg.starts_with('-') || matches!(action, "show" | "test") => {
                positional(&mut args, action, arg)?
            }
            _ => bail!("Unknown or duplicate option. See sqlpier --help"),
        }
    }
    if action == "search_connections" {
        field(&args, "keyword")?;
        action = "list_connections";
    }
    let managed = matches!(action, "execute_sql" | "export_results" | "kill_query");
    if managed {
        ensure!(
            !formatted || *format == Format::Json,
            "Confirmation requires JSON"
        );
        *format = Format::Json;
    }
    if action == "copy" {
        if args["copyInput"] == true {
            ensure!(
                !formatted || *format == Format::Json,
                "Copy requests require JSON output"
            );
            *format = Format::Json;
        }
        return Ok(Command {
            action,
            args,
            format: *format,
        });
    }
    if matches!(
        action,
        "shell" | "show" | "test" | "add" | "update" | "unlock" | "remove"
    ) {
        let change = matches!(action, "add" | "update" | "unlock" | "remove");
        ensure!(
            source == change.then_some(("--request", "")),
            "Connection changes require --request, other commands do not accept SQL"
        );
        if action == "shell" {
            ensure!(
                io::stdin().is_terminal(),
                "Shell requires an interactive terminal"
            );
        }
        ensure!(
            args.as_object()
                .unwrap()
                .keys()
                .all(|k| (action != "add" && k == "connection")
                    || (action == "shell" && k == "database")),
            "Unexpected option"
        );
        if action != "add" && (action != "shell" || args.get("database").is_some()) {
            field(&args, "connection")?;
        }
        if let Some(db) = args.get("database") {
            ensure!(
                db.as_str().is_some_and(mcp::valid_name),
                "Invalid database name"
            );
        }
    } else {
        let input_error = |problem| {
            if problem == mcp::Problem::Arguments
                && source == Some(("--request", ""))
                && matches!(action, "run_query" | "start_query")
            {
                return error(
                    "invalid_arguments",
                    &format!(
                        "--request expects a JSON object with sql or a statements array (1 to 32 items). \
                         Each item requires sql and accepts params and limit (1 to 10000). Try {}",
                        help::BATCH_EXAMPLE
                    ),
                );
            }
            reject(problem)
        };
        if matches!(
            action,
            "run_query" | "start_query" | "explain_query" | "execute_sql" | "export_results"
        ) {
            field(&args, "connection")?;
            if action == "execute_sql" {
                field(&args, "database")?;
            }
            if managed && source == Some(("--request", "")) {
                // The same buffered reader must consume the request and its confirmation.
                return Ok(Command {
                    action,
                    args,
                    format: *format,
                });
            }
            let max = command::SQL_MAX as u64;
            let sql = match source {
                Some(("--request", _)) => {
                    let bytes = input(io::stdin(), mcp::REQUEST_BYTES)?;
                    serde_json::from_slice::<SqlInput>(&bytes)
                        .map_err(|_| input_error(mcp::Problem::Arguments))?
                }
                Some(("-e" | "--execute", sql)) => SqlInput::Single {
                    sql: sql.into(),
                    params: Vec::new(),
                },
                _ => {
                    let bytes = if let Some((_, file)) = source {
                        input(File::open(file).context("Cannot open SQL file")?, max)?
                    } else {
                        ensure!(
                            !managed && !io::stdin().is_terminal(),
                            "Use -e, -f or --request"
                        );
                        input(io::stdin(), max)?
                    };
                    SqlInput::Single {
                        sql: String::from_utf8(bytes)?,
                        params: Vec::new(),
                    }
                }
            };
            set_sql(&mut args, sql)?;
        } else {
            ensure!(source.is_none(), "This command does not take SQL");
        }
        command::validate(action, &args).map_err(input_error)?;
    }
    Ok(Command {
        action,
        args,
        format: *format,
    })
}

fn set_sql(args: &mut Value, sql: SqlInput) -> Result<()> {
    let mut values = serde_json::to_value(sql)?;
    args.as_object_mut()
        .unwrap()
        .append(values.as_object_mut().unwrap());
    Ok(())
}

pub(super) fn run(words: &[String]) -> Result<()> {
    let mut format = if io::stdout().is_terminal() {
        Format::Table
    } else {
        Format::Json
    };
    let result = parse(words, &mut format)
        .map_err(|e| {
            if e.is::<Failure>() {
                e
            } else {
                error("invalid_arguments", &e.to_string())
            }
        })
        .and_then(|cmd| {
            shell::interrupts()?;
            if cmd.action == "shell" {
                return shell::run(cmd);
            }
            let result = match cmd.action {
                "list_connections" | "test" | "show" | "add" | "update" | "remove" | "unlock" => {
                    personal::connections(&cmd)?
                }
                "copy" => return copy::run(cmd),
                _ => channel::run(cmd)?,
            };
            output::write(result, format)
        });
    if let Err(e) = result {
        output::failure(&e, format);
        std::process::exit(if failed_with(&e, "interrupted") {
            130
        } else {
            1
        });
    }
    Ok(())
}

/// Preserve the legacy service JSON, including its version string and the
/// offline object. Only format a summary for a person reading a terminal.
pub(super) fn status(args: &[String]) -> Result<()> {
    let format = match args {
        [] if io::stdout().is_terminal() => Format::Table,
        [] => Format::Json,
        [flag, word] if flag == "--format" => Format::parse(word)?,
        _ => bail!("Unexpected argument. See sqlpier status --help"),
    };
    let info = response(super::send_request(json!({"op":"status"}), false)?)?;
    if format == Format::Json {
        println!("{}", serde_json::to_string_pretty(&info)?);
        return Ok(());
    }
    let mut rows = vec![json!([
        "Service",
        if info["running"] == true {
            "running"
        } else {
            "stopped"
        }
    ])];
    if info["running"] == true {
        for (label, key) in [
            ("Mode", "mode"),
            ("Version", "version"),
            ("Build", "build"),
            ("PID", "pid"),
            ("Desktop PID", "desktopOwner"),
            ("Uptime (s)", "uptimeSeconds"),
            ("CLI clients", "cliClients"),
            ("Sessions", "sessions"),
            ("Active tasks", "activeTasks"),
            ("Idle exit in (s)", "idleRemainingSeconds"),
        ] {
            if !info[key].is_null() {
                rows.push(json!([label, info[key]]));
            }
        }
        if info["mode"] == "cli" {
            rows.push(json!(["MCP", "unavailable"]));
        } else if let Some(http) = info["mcpHttp"]["running"].as_bool() {
            rows.push(json!(["MCP HTTP", if http { "listening" } else { "off" }]));
        }
    }
    output::write(json!({"columns":["Field","Value"],"rows":rows}), format)
}
