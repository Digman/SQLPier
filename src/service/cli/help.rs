//! Offline CLI help. Never open a service, read stdin or run a command to describe it.
use super::{Result, bail, io};
use std::io::{IsTerminal, Write};

const TITLE: &str = concat!("SQLPier ", env!("CARGO_PKG_VERSION"));
pub(super) const BATCH_EXAMPLE: &str = r#"{"statements":[{"sql":"SELECT 1"},{"sql":"SELECT 2"}]}"#;
const OVERVIEW: &str = r#"A native SQL workspace for MySQL, MariaDB and SQLite.

USAGE
  sqlpier [shell] [-c ID [-d DB]]             Interactive terminal
  sqlpier -c ID [-d DB] -e SQL                Run a read-only statement
  sqlpier COMMAND [ARGUMENTS] [OPTIONS]       Run a single command
  sqlpier help [COMMAND [SUBCOMMAND]]         Browse offline help

GET STARTED
  sqlpier ls                                 List saved connections
  sqlpier find shop                          Search by name or database
  sqlpier -c demo                            Open the sample database
  sqlpier -c demo -e 'SELECT 42'              Try a read-only query

COMMANDS
  Connections    connections, ls, find, shell
  Schema         databases (dbs), tables, columns, describe (desc), ddl
                 indexes, foreign-keys, context, compare, views, triggers
                 procedures, functions, definition
  Data           query, explain, sample, count, sizes, server-info
  Tasks          start, get, history, cancel
  Operations     write, export, processes, kill, copy
  Service        status, ping, serve, stop, audit, mcp
  Compatibility  list, query ID, rpc

COMMON OPTIONS
  -c, --connection ID    Saved connection ID from sqlpier ls
  -d, --database DB      Database for this command (SQLite uses main)
  -e, --execute SQL      One statement on the command line
  -f, --file FILE        One statement from a UTF-8 file
      --request          Read a JSON request from stdin
      --format FORMAT    table, json or markdown
  -h, --help             Show help for the selected command
  -V, --version          Show the version and local protocol

EXAMPLES
  sqlpier tables -c demo --search order
  sqlpier query -c demo -e 'SELECT * FROM orders LIMIT 3' --format markdown
  sqlpier help connections add
  sqlpier write --help

In the terminal, use \l to list connections, \c #1 to connect and \? for help.
Interactive SQL uses desktop permissions. Managed changes require confirmation.
Output defaults to table on a terminal and JSON in a pipe.
JSON results are indented on a terminal and single-line when redirected.
Exit codes    0 success    1 error    130 interrupted"#;

struct Command {
    name: &'static str,
    usage: &'static str,
    summary: &'static str,
    example: &'static str,
}

const fn command(
    name: &'static str,
    usage: &'static str,
    summary: &'static str,
    example: &'static str,
) -> Command {
    Command {
        name,
        usage,
        summary,
        example,
    }
}

const CONNECTIONS: &[Command] = &[
    command(
        "connections list",
        "[--limit N] [--offset N]",
        "List saved connections and their IDs.",
        "ls",
    ),
    command(
        "connections search",
        "TEXT [--limit N] [--offset N]",
        "Find connections by name or database.",
        "find shop",
    ),
    command(
        "connections show",
        "ID",
        "Show permissions and revision numbers without credentials.",
        "connections show demo",
    ),
    command(
        "connections test",
        "ID",
        "Test a saved connection without starting a terminal session.",
        "connections test demo",
    ),
    command(
        "connections add",
        "--request",
        "Add a connection from a profile object on stdin.",
        "connections add --request < private-profile.json",
    ),
    command(
        "connections update",
        "ID --request",
        "Update a saved connection using its current revisions.",
        "connections update ID --request < private-update.json",
    ),
    command(
        "connections remove",
        "ID --request",
        "Remove the favorite and credential. Keep the database.",
        "connections remove ID --request < revisions.json",
    ),
    command(
        "connections unlock",
        "ID --request",
        "Unlock a connection for this service session.",
        "connections unlock ID --request < private-unlock.json",
    ),
    command(
        "connections validate",
        "FILE",
        "Validate a connection file offline.",
        "connections validate connections.json",
    ),
    command(
        "connections preview",
        "FILE",
        "Preview duplicate and new entries before import.",
        "connections preview connections.json",
    ),
    command(
        "connections import",
        "FILE [--allow-duplicates]",
        "Import favorites and folders. Duplicates are skipped by default.",
        "connections import connections.json",
    ),
    command(
        "connections export",
        "FILE [ID ...]",
        "Export connection definitions without passwords to a new file.",
        "connections export favorites.json",
    ),
    command(
        "connections status",
        "",
        "Inspect the connection file synchronization state.",
        "connections status",
    ),
    command(
        "connections reload",
        "",
        "Reload saved connection definitions from disk.",
        "connections reload",
    ),
];

const COMMANDS: &[Command] = &[
    command(
        "shell",
        "[-c ID [-d DB]]",
        "Start an interactive SQL terminal. Requires a TTY.",
        "shell -c demo",
    ),
    command(
        "databases",
        "-c ID",
        "List databases visible to the account.",
        "dbs -c demo",
    ),
    command(
        "tables",
        "-c ID [--search TEXT [--match literal|all]]",
        "List tables or search names in the selected database.",
        "tables -c demo --search order",
    ),
    command(
        "columns",
        "-c ID TEXT [--match literal|all]",
        "Search column names and supported comments.",
        "columns -c demo region",
    ),
    command(
        "describe",
        "-c ID TABLE",
        "Show the columns and types of a table.",
        "desc -c demo orders",
    ),
    command(
        "ddl",
        "-c ID TABLE",
        "Show the definition of a table or view.",
        "ddl -c demo orders",
    ),
    command(
        "views",
        "-c ID",
        "List views in the selected database.",
        "views -c demo",
    ),
    command(
        "procedures",
        "-c ID",
        "List stored procedures in MySQL or MariaDB.",
        "procedures -c ID -d shop",
    ),
    command(
        "functions",
        "-c ID",
        "List stored functions in MySQL or MariaDB.",
        "functions -c ID -d shop",
    ),
    command(
        "triggers",
        "-c ID",
        "List triggers and their tables.",
        "triggers -c demo",
    ),
    command(
        "definition",
        "-c ID TYPE NAME",
        "Inspect a view, procedure, function, trigger or event.",
        "definition -c ID -d shop view recent_orders",
    ),
    command(
        "indexes",
        "-c ID TABLE",
        "List the indexes on a table.",
        "indexes -c demo orders",
    ),
    command(
        "foreign-keys",
        "-c ID TABLE [--direction incoming|outgoing|both]",
        "Find incoming and outgoing foreign keys.",
        "foreign-keys -c demo orders",
    ),
    command(
        "context",
        "-c ID TABLE... [--include-ddl] [--include-path]\n                   [--if-fingerprint HEX]",
        "Inspect related tables. Use --include-path with exactly two tables.",
        "context -c demo orders --include-ddl",
    ),
    command(
        "compare",
        "-c ID TABLE OTHER [--other-database DB] [--full]",
        "Compare two table definitions on one connection.",
        "compare -c ID orders orders_archive --full",
    ),
    command(
        "count",
        "-c ID TABLE",
        "Count rows exactly. This may scan the whole table.",
        "count -c demo orders",
    ),
    command(
        "sizes",
        "-c ID",
        "Show size estimates for MySQL or MariaDB tables.",
        "sizes -c ID -d shop",
    ),
    command(
        "sample",
        "-c ID TABLE [--column NAME ...]",
        "Read a small sample. Repeat --column to select fields.",
        "sample -c demo orders --column id --column region",
    ),
    command(
        "server-info",
        "-c ID",
        "Show database server information.",
        "server-info -c ID",
    ),
    command(
        "processes",
        "-c ID",
        "List visible MySQL or MariaDB server threads.",
        "processes -c ID",
    ),
    command(
        "explain",
        "-c ID INPUT",
        "Get the plan for one SELECT. Supply the plain query.",
        "explain -c demo -e 'SELECT id FROM orders'",
    ),
    command(
        "query",
        "-c ID INPUT [--timing]",
        "Run one read-only statement or an ordered JSON batch.",
        "query -c demo -e 'SELECT COUNT(*) FROM orders' --format json",
    ),
    command(
        "start",
        "-c ID INPUT",
        "Start a background read and return its task ID.",
        "start -c demo -e 'SELECT 42'",
    ),
    command(
        "get",
        "-c ID TASK [--result-index N] [--timing]",
        "Read cached rows without rerunning SQL. Batch results start at index 1.",
        "get -c ID TASK --offset 500",
    ),
    command(
        "cancel",
        "-c ID TASK",
        "Request cancellation of a retained read task.",
        "cancel -c ID TASK",
    ),
    command(
        "history",
        "-c ID",
        "List task metadata without SQL or row values.",
        "history -c demo",
    ),
    command(
        "write",
        "-c ID -d DB INPUT",
        "Preview a single write or a managed transaction before confirmation.",
        "write -c ID -d shop --request",
    ),
    command(
        "export",
        "-c ID INPUT [--file-format json|csv] [--path NAME]",
        "Preview an export of a read-only query to a new file.",
        "export -c demo -e 'SELECT 42' --file-format csv --path answer.csv",
    ),
    command(
        "copy",
        "[--request] [--format FORMAT]",
        "Preview a MySQL or MariaDB copy and confirm the exact plan.",
        "copy",
    ),
    command(
        "kill",
        "-c ID PROCESS_ID",
        "Verify and stop a single MySQL or MariaDB statement with KILL QUERY.",
        "kill -c ID 123",
    ),
    command(
        "status",
        "[--format table|json|markdown]",
        "Inspect mode, clients and idle time without starting the service.",
        "status",
    ),
    command(
        "ping",
        "",
        "Start a temporary CLI service if needed and report capabilities.",
        "ping",
    ),
    command(
        "serve",
        "",
        "Run a standalone foreground service with MCP and no idle timeout.",
        "serve",
    ),
    command(
        "stop",
        "",
        "Stop the local service after closing sessions and finishing work.",
        "stop",
    ),
    command("audit", "", "Inspect the local activity audit.", "audit"),
    command(
        "mcp",
        "",
        "Run the stdio bridge using MCP sharing permissions.",
        "mcp",
    ),
    command(
        "list",
        "",
        "List connection metadata in the legacy JSON format.",
        "list",
    ),
    command(
        "rpc",
        "",
        "Send a local protocol request on stdin. For trusted clients only.",
        r#"rpc < request.json"#,
    ),
];

pub(super) fn overview() -> String {
    format!("{TITLE}\n{OVERVIEW}")
}

pub(super) fn topics() -> impl Iterator<Item = &'static str> {
    COMMANDS.iter().chain(CONNECTIONS).map(|c| c.name)
}

pub(super) fn page(topic: &str) -> Result<String> {
    let name = match topic {
        "" | "help" => return Ok(overview()),
        "connections" => {
            let mut text = String::from(
                "sqlpier connections   Manage saved connections\n\nUSAGE\n  sqlpier connections COMMAND [OPTIONS]\n\nCOMMANDS\n",
            );
            for c in CONNECTIONS {
                let sub = c.name.trim_start_matches("connections ");
                text.push_str(&format!("  {sub:<10} {}\n", c.summary));
            }
            text.push_str("\nEXAMPLES\n  sqlpier ls\n  sqlpier find shop\n  sqlpier connections show demo\n  sqlpier connections add --help");
            return Ok(text);
        }
        "ls" => "connections list",
        "find" => "connections search",
        "desc" => "describe",
        "dbs" => "databases",
        other => other,
    };
    let Some(c) = COMMANDS.iter().chain(CONNECTIONS).find(|c| c.name == name) else {
        bail!("Unknown help topic. See sqlpier --help");
    };
    let usage = format!("sqlpier {name} {}", c.usage);
    let mut text = format!(
        "sqlpier {name}\n{}\n\nUSAGE\n  {}\n",
        c.summary,
        usage.trim_end()
    );
    let mut options = Vec::new();
    if name == "copy" {
        options.push("--request             Read a plan from stdin and use JSON lines for replies");
        options.push("--format FORMAT       Wizard: table, json or markdown. Requests: json only");
    }
    if c.usage.contains("-c ID") {
        options.push("-c, --connection ID   Saved connection ID from sqlpier ls");
    }
    if matches!(
        name,
        "query"
            | "start"
            | "explain"
            | "export"
            | "write"
            | "shell"
            | "tables"
            | "columns"
            | "describe"
            | "ddl"
            | "views"
            | "procedures"
            | "functions"
            | "triggers"
            | "definition"
            | "indexes"
            | "foreign-keys"
            | "context"
            | "compare"
            | "sample"
            | "count"
            | "sizes"
    ) {
        options.push(if name == "write" {
            "-d, --database DB     Required target database"
        } else {
            "-d, --database DB     Override the default database (SQLite uses main)"
        });
    }
    if c.usage.contains("INPUT") {
        text.push_str("\nINPUT   Choose one\n  -e, --execute SQL     One SQL statement\n  -f, --file FILE       One statement from a UTF-8 file\n      --request         JSON on stdin with sql and optional params\n");
        if matches!(name, "query" | "start" | "explain") {
            text.push_str("\n  With redirected stdin, omit these flags to read one statement.\n");
        }
        if matches!(name, "query" | "start") {
            text.push_str(
                "  For a batch, send a JSON object with a statements array (1 to 32 items).\n",
            );
        } else if name == "write" {
            text.push_str("\n  For a transaction, send a statements array of 1 to 100 DML operations.\n  Each item accepts sql, params and expectedAffectedRows.\n");
        }
    }
    if matches!(name, "query" | "get") {
        options.push("--limit N --offset N  Page size 1..10000 and zero-based row offset");
        options.push("--timing              Include timing information");
    } else if matches!(
        name,
        "connections list"
            | "connections search"
            | "databases"
            | "tables"
            | "columns"
            | "describe"
            | "views"
            | "procedures"
            | "functions"
            | "triggers"
            | "sizes"
            | "processes"
            | "indexes"
            | "foreign-keys"
    ) {
        options.push("--limit N --offset N  Page size 1..400 and zero-based offset");
    } else if name == "sample" {
        options.push("--limit N --offset N  Sample size 1..1000 and zero-based row offset");
    } else if name == "context" {
        options.push("--limit N --offset N  Up to four tables per page, starting at offset 0");
    }
    let database_command = !name.starts_with("connections ") && c.usage.starts_with("-c ID");
    if database_command
        && !matches!(
            name,
            "history" | "cancel" | "start" | "write" | "kill" | "export"
        )
    {
        options.push("--compact             Omit redundant metadata");
    }
    if (database_command && !matches!(name, "write" | "kill" | "export"))
        || matches!(
            name,
            "shell"
                | "connections list"
                | "connections search"
                | "connections test"
                | "connections show"
        )
    {
        options.push("--format FORMAT       table, json (indented on a terminal) or markdown");
    }
    if !options.is_empty() {
        text.push_str(&format!("\nOPTIONS\n  {}\n", options.join("\n  ")));
    }
    let note = match name {
        "copy" => {
            r#"Use saved IDs from sqlpier ls. Without --request the wizard prompts on stderr.
  Put mode (full/schema/data), existing (keep/skip/rebuild), conflict
  (skip/update/stop) and create (boolean) in the plan. Data-only mode
  requires create=false and existing=keep or skip. For each mapping,
  use a nonempty tables list or except. Omitting both selects ALL base tables.
  Use a matching service with CLI copy support. Review the wizard preview,
  then enter COPY CODE or REBUILD N CODE using the new eight-digit hex code.
  JSON plan and confirmation each allow 8 MiB, excluding the final newline.
  Use compact UTF-8 JSON. If the full answer cannot fit, no token is issued.
  For copy_confirmation_too_large, check cleanup and preview fewer tables.
  Inspect the complete ready reply. Within 60s send its confirmation on
  the next line in this same process. Include the exact rebuild list when
  dropping tables. EOF or Ctrl+C before submission makes no changes.
  Exit 0 on success, 1 on failure or unknown outcome, 130 on cancellation.
  If unknown after submission, use copyReceipt with the job and requestID.
  If plan cleanup is pending, check copyStatus with the job. Never replay."#
        }
        "status" => {
            "CLI mode exits after 300 idle seconds. Only desktop and manual services\n  provide MCP. Output defaults to a table on a terminal and JSON in a pipe."
        }
        "shell" => {
            r"Use \l to list favorites, \c #1 to connect, \? for help and \q to exit.
  Use Up/Down for history, Ctrl+R to search and Left/Right to edit.
  Tab completes commands, SQL and database objects. Right accepts a hint.
  Switch keys with \editmode emacs|vi and Tab with \completion list|circular.
  History stays in memory and clears on reconnect or database change.
  Enter one SQL statement ending in ;. Writable sessions execute SQL directly."
        }
        "connections add" => {
            r#"Pass a profile object via protected stdin, for example
  {"profile":{"name":"Local","sqlite":"/path/to/file.sqlite","readonly":true}}"#
        }
        "connections update" => {
            "Read the current values with sqlpier connections show ID. Supply revision,\n  viewRevision, accessRevision, expectedMCP and profile on protected stdin."
        }
        "connections remove" => {
            "Use connections show ID first. Send revision and viewRevision on stdin."
        }
        "connections unlock" => {
            "Send revision, viewRevision and password on protected stdin. Never use argv."
        }
        "query" => {
            "Use a single SELECT or a read batch. Use write for managed changes.\n  An explicit page can be continued with sqlpier get -c ID TASK."
        }
        "start" | "get" | "history" | "cancel" => {
            "Use the original connection ID and running local service. Retained tasks\n  can be accessed from another terminal under the same macOS account."
        }
        "write" | "kill" | "export" => {
            "Review the JSON preview. Send confirmation in the same process within 60s.\n  Do not retry a missing receipt. Only JSON output is supported."
        }
        "tables" | "columns" => {
            "Use --match literal for a literal search or --match all for all terms."
        }
        _ => "",
    };
    if !note.is_empty() {
        text.push_str(&format!("\nNOTES\n  {note}\n"));
    }
    text.push_str(&format!("\nEXAMPLES\n  sqlpier {}", c.example));
    if name == "copy" {
        text.push_str(
            r#"
  sqlpier copy --request

  First input (plan)
  {"sourceConnection":"src","targetConnection":"dst","mode":"schema",
   "mappings":[{"from":"shop","to":"archive","tables":["orders"]}]}

  Next input after review (substitute the current token and rebuild list)
  {"confirmation":"<ready.confirmation>","rebuild":[]}"#,
        );
    }
    if name == "query" {
        text.push_str(
            "\n  echo '{\"sql\":\"SELECT ?\",\"params\":[42]}' | sqlpier query -c demo --request",
        );
    }
    if matches!(name, "query" | "start") {
        text.push_str(&format!(
            "\n  echo '{BATCH_EXAMPLE}' |\n    sqlpier {name} -c demo --request"
        ));
    } else if name == "write" {
        text.push_str("\n\n  First input line (JSON)\n  {\"sql\":\"UPDATE items SET name = ? WHERE id = 1\",\"params\":[\"example\"]}");
    }
    Ok(text)
}

fn flag(s: &str) -> bool {
    matches!(s, "-h" | "--help")
}

/// Handle help before *either* command dispatcher. In particular, stop and
/// connections import must never run just because the user asked for help.
pub(in crate::service) fn try_help(args: &[String]) -> Result<bool> {
    let words = match args {
        [] if !io::stdin().is_terminal() => &[][..],
        [first, rest @ ..] if first == "help" || flag(first) => rest,
        [name] if name == "connections" => args,
        [name, sub] if name == "connections" && sub == "help" => &args[..1],
        _ => {
            // Only the modern parser accepts a '--' positional delimiter.
            // Legacy commands (notably stop) otherwise ignore extra arguments.
            let modern = super::handles(args);
            if !args
                .iter()
                .take_while(|s| !modern || *s != "--")
                .any(|s| flag(s))
            {
                return Ok(false);
            }
            let depth = if args[0] == "connections" { 2 } else { 1 };
            &args[..args
                .iter()
                .take(depth)
                .take_while(|w| !w.starts_with('-'))
                .count()]
        }
    };
    let topic = match words {
        [head @ .., last] if flag(last) => head,
        other => other,
    };
    writeln!(io::stdout(), "{}", page(&topic.join(" "))?)?;
    Ok(true)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn offline_pages_fit_a_standard_terminal() {
        for name in ["", "connections"]
            .into_iter()
            .chain(COMMANDS.iter().chain(CONNECTIONS).map(|c| c.name))
        {
            let text = page(name).unwrap();
            for line in text.lines() {
                assert!(line.is_ascii() && line.len() <= 80, "{name}: {line}");
            }
        }
    }

    #[test]
    fn command_pages_cover_all_database_operations() {
        for (name, _) in super::super::command::COMMANDS {
            let text = page(name).unwrap();
            assert!(
                OVERVIEW.contains(name) && text.contains("USAGE") && text.contains("EXAMPLES"),
                "{name}"
            );
        }
    }
}
