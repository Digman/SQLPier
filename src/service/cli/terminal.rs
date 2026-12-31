//! Human-facing terminal text goes to stderr, independently of the result format.
use super::{Format, help, output, personal::Session};
use std::io::{self, IsTerminal};
use unicode_width::UnicodeWidthStr;

pub(super) fn columns(fd: libc::c_int) -> usize {
    dimensions(fd).0
}

pub(super) fn dimensions(fd: libc::c_int) -> (usize, usize) {
    // SAFETY: TIOCGWINSZ fills one winsize. Some pseudo-terminals report zero
    // until their first resize, so use a standard 80-column layout then.
    let mut size = libc::winsize {
        ws_row: 0,
        ws_col: 0,
        ws_xpixel: 0,
        ws_ypixel: 0,
    };
    if unsafe { libc::ioctl(fd, libc::TIOCGWINSZ, &mut size) } != 0 {
        return (80, 24);
    }
    (
        if size.ws_col == 0 {
            80
        } else {
            size.ws_col.into()
        },
        if size.ws_row == 0 {
            24
        } else {
            size.ws_row.into()
        },
    )
}

struct Topic {
    usage: &'static str,
    alias: &'static str,
    summary: &'static str,
    example: &'static str,
    detail: &'static str,
}

impl Topic {
    fn name(&self) -> &str {
        self.usage
            .split_once(' ')
            .map_or(self.usage, |(name, _)| name)
    }
}

const GROUPS: &[(&str, &[Topic])] = &[
    (
        "CONNECTIONS",
        &[
            Topic {
                usage: r"\connections [text]",
                alias: r"\l",
                summary: "List or search saved connections",
                example: r"\l shop",
                detail: r"Search by name or database. Use \c #1 to open a listed connection.",
            },
            Topic {
                usage: r"\connect ID|#N",
                alias: r"\c",
                summary: "Open a connection by ID or number",
                example: r"\c #1",
                detail: r"Run \l first for numbers, or use \c demo for the sample database.",
            },
            Topic {
                usage: r"\disconnect",
                alias: "",
                summary: "Close the current session",
                example: r"\disconnect",
                detail: "Commit or roll back an active transaction before disconnecting.",
            },
        ],
    ),
    (
        "DATABASES AND TABLES",
        &[
            Topic {
                usage: r"\databases",
                alias: r"\db",
                summary: "List available databases",
                example: r"\db",
                detail: r"SQLite uses main. For MySQL and MariaDB, select a database with \u.",
            },
            Topic {
                usage: r"\use DB",
                alias: r"\u",
                summary: "Select a database",
                example: r"\u main",
                detail: "A failed switch keeps your previous session. Finish transactions first.",
            },
            Topic {
                usage: r"\tables [text]",
                alias: r"\dt",
                summary: "List or find tables and views",
                example: r"\dt order",
                detail: r"Use \dt without a filter to list the objects in the current database.",
            },
            Topic {
                usage: r"\describe TABLE",
                alias: r"\d",
                summary: "Inspect columns and types",
                example: r"\d orders",
                detail: r"Use the exact table name shown by \dt.",
            },
            Topic {
                usage: r"\more",
                alias: "",
                summary: "Continue the last list",
                example: r"\more",
                detail: "Continue a connection, database, table or column list with its filter.",
            },
        ],
    ),
    (
        "SESSION",
        &[
            Topic {
                usage: r"\status",
                alias: r"\s",
                summary: "Show session and transaction state",
                example: r"\s",
                detail: "Show the local session state without sending SQL.",
            },
            Topic {
                usage: r"\format FORMAT",
                alias: r"\f",
                summary: "Set table, json or markdown output",
                example: r"\f markdown",
                detail: r"Use \f table to restore table output. Help always goes to stderr.",
            },
            Topic {
                usage: r"\editmode MODE",
                alias: "",
                summary: "Choose Emacs or Vi keys",
                example: r"\editmode vi",
                detail: r"Emacs is the default. In Vi, press Esc for command mode and i to insert. Use \editmode emacs to switch back.",
            },
            Topic {
                usage: r"\completion STYLE",
                alias: "",
                summary: "List or cycle Tab matches",
                example: r"\completion circular",
                detail: r"List shows common prefixes and choices. Circular uses Tab and Shift+Tab to cycle. Use \completion list to switch back.",
            },
            Topic {
                usage: r"\help [topic]",
                alias: r"\?",
                summary: "Browse or search offline help",
                example: r"\? con*",
                detail: r"Use ? for one character and * for any sequence. Try \? SELECT.",
            },
            Topic {
                usage: r"\quit",
                alias: r"\q",
                summary: "Exit SQLPier",
                example: r"\q",
                detail: "Finish any transaction first. You can also type quit or exit.",
            },
        ],
    ),
];

const SQL: &[Topic] = &[
    Topic {
        usage: "SELECT",
        alias: "",
        summary: "Read rows or expressions",
        example: "SELECT 42 AS answer;",
        detail: "End a statement with a semicolon. Use Ctrl+C to clear an unfinished line.",
    },
    Topic {
        usage: "EXPLAIN",
        alias: "",
        summary: "Inspect a query plan",
        example: "EXPLAIN SELECT id FROM orders;",
        detail: "Plan output depends on the database engine.",
    },
    Topic {
        usage: "INSERT",
        alias: "",
        summary: "Add rows",
        example: "INSERT INTO items (id, name) VALUES (1, 'sample');",
        detail: "Use a writable session. Submitting the statement executes it directly.",
    },
    Topic {
        usage: "UPDATE",
        alias: "",
        summary: "Change matching rows",
        example: "UPDATE items SET name = 'updated' WHERE id = 1;",
        detail: "Check the target with SELECT first. Without WHERE, all rows can change.",
    },
    Topic {
        usage: "DELETE",
        alias: "",
        summary: "Remove matching rows",
        example: "DELETE FROM items WHERE id = 1;",
        detail: "Check the target with SELECT first. Without WHERE, all rows can be removed.",
    },
    Topic {
        usage: "BEGIN",
        alias: "",
        summary: "Start a transaction",
        example: "BEGIN;",
        detail: "Use COMMIT or ROLLBACK in this session. Some DDL commits implicitly.",
    },
    Topic {
        usage: "COMMIT",
        alias: "",
        summary: "Save transaction changes",
        example: "COMMIT;",
        detail: "Use ROLLBACK instead to discard pending transaction changes.",
    },
    Topic {
        usage: "ROLLBACK",
        alias: "",
        summary: "Discard uncommitted changes",
        example: "ROLLBACK;",
        detail: "A rollback cannot undo a committed statement.",
    },
];

pub(super) fn color() -> bool {
    io::stderr().is_terminal()
        && std::env::var_os("NO_COLOR").is_none()
        && std::env::var("TERM").is_ok_and(|s| !s.is_empty() && s != "dumb")
}

fn heading(text: &str) -> String {
    if color() {
        format!("\x1b[1;36m{text}\x1b[0m")
    } else {
        text.into()
    }
}

pub(super) fn welcome(editing: bool) {
    eprintln!(
        "\n{}  {}    Interactive SQL Shell\n",
        heading("SQLPier"),
        env!("CARGO_PKG_VERSION")
    );
    eprintln!(
        r"  \l          List saved connections
  \c #1       Connect by number after listing
  \c demo     Try the sample database{}
  \help       Browse commands and SQL examples
  \quit       Exit the shell
",
        if editing {
            "\n  Tab         Complete commands, SQL and database objects"
        } else {
            ""
        }
    );
}

pub(super) fn prompt(session: Option<&Session>) -> (String, String) {
    const PLAIN: &str = "SQLPier";
    // The editor measures the unstyled prompt before drawing the colored one.
    let pair = |suffix: &str| {
        (
            format!("{PLAIN}{suffix}"),
            format!("{}{suffix}", heading(PLAIN)),
        )
    };
    let Some(s) = session else {
        return pair(" > ");
    };
    let name = if s.binding.id == "demo" || s.name.trim().is_empty() {
        &s.binding.id
    } else {
        &s.name
    };
    let database = if s.database.is_empty() {
        "-"
    } else {
        &s.database
    };
    let target = output::visible(&format!("{name}/{database}"), false);
    let mode = if s.readonly { "RO" } else { "RW" };
    let state = if s.lost {
        " disconnected"
    } else if s.transaction {
        " TX"
    } else {
        ""
    };
    let tail = output::visible(&format!("[{}] {mode}{state} > ", s.environment), false);
    // Keep the target intact and leave room to type on narrow terminals.
    let length = PLAIN.len() + 3 + target.width() + tail.width();
    let gap = if length + 16 > columns(libc::STDERR_FILENO) {
        "\n  "
    } else {
        " "
    };
    pair(&format!("  {target}{gap}{tail}"))
}

pub(super) fn status(session: Option<&Session>, format: Format) {
    eprintln!("\n{}", heading("SESSION"));
    if let Some(s) = session {
        let transaction = if s.lost {
            "unknown"
        } else if s.transaction {
            "active"
        } else {
            "none"
        };
        for (label, value) in [
            ("Name", s.name.as_str()),
            ("Connection", s.binding.id.as_str()),
            ("State", if s.lost { "disconnected" } else { "connected" }),
            (
                "Engine",
                if s.sqlite {
                    "SQLite"
                } else {
                    "MySQL / MariaDB"
                },
            ),
            (
                "Database",
                if s.database.is_empty() {
                    "(none)"
                } else {
                    &s.database
                },
            ),
            ("Environment", s.environment.as_str()),
            (
                "Access",
                if s.readonly {
                    "read-only"
                } else {
                    "read-write"
                },
            ),
            ("Transaction", transaction),
        ] {
            eprintln!("  {label:<14}{}", output::visible(value, false));
        }
    } else {
        eprintln!("  Connection    disconnected");
    }
    eprintln!("  Output        {}\n  Encoding      UTF-8\n", format.name());
}

fn entry(usage: &str, alias: &str, summary: &str, columns: usize) {
    // Keep the same layout for the whole index, including the longest summary.
    if columns >= 64 {
        eprintln!("  {usage:<21} {alias:<5} {summary}");
    } else {
        if alias.is_empty() {
            eprintln!("  {usage}");
        } else {
            eprintln!("  {usage:<21} {alias}");
        }
        eprintln!("      {summary}");
    }
}

fn list(section: &str, topics: &[Topic], width: usize) {
    eprintln!("\n{}", heading(section));
    for t in topics {
        entry(t.usage, t.alias, t.summary, width);
    }
}

fn commands() -> impl Iterator<Item = &'static Topic> {
    GROUPS.iter().flat_map(|(_, topics)| *topics)
}

pub(super) fn names() -> impl Iterator<Item = &'static str> {
    commands()
        .flat_map(|t| [t.name(), t.alias])
        .filter(|s| !s.is_empty())
}

pub(super) fn topics() -> impl Iterator<Item = &'static str> {
    ["Shell Commands", "SQL Syntax", "Command Line"]
        .into_iter()
        .chain(names())
        .chain(SQL.iter().map(Topic::name))
        .chain(help::topics())
}

pub(super) fn usage(key: &str) -> String {
    commands()
        .find(|t| key == t.name() || key == t.alias)
        .map_or_else(
            || r"Unknown shell command. Use \help to browse commands.".to_owned(),
            |t| format!("Usage  {}    Example  {}", t.usage, t.example),
        )
}

fn detail(t: &Topic) {
    eprintln!(
        "\n{}\n  {}\n\n  {}\n  {}\n\n{}\n  {}\n",
        heading("USAGE"),
        t.usage,
        t.summary,
        t.detail,
        heading("EXAMPLE"),
        t.example
    );
}

// Topic names are ASCII. Wildcards are local filters, never file or SQL patterns.
fn matches(pattern: &str, name: &str) -> bool {
    let (mut p, mut n, mut star) = (0, 0, None);
    let pattern = pattern.as_bytes();
    let name = name.as_bytes();
    while n < name.len() {
        match pattern.get(p) {
            Some(b'*') => {
                p += 1;
                star = Some((p, n));
            }
            Some(c) if *c == b'?' || *c == name[n] => {
                p += 1;
                n += 1;
            }
            _ => match star {
                None => return false,
                Some((resume, prev)) => {
                    n = prev + 1;
                    p = resume;
                    star = Some((resume, n));
                }
            },
        }
    }
    pattern[p..].iter().all(|c| *c == b'*')
}

pub(super) fn show(arg: &str, editing: bool) {
    let query = arg.to_ascii_lowercase();
    let width = columns(libc::STDERR_FILENO);
    match query.as_str() {
        "" | "shell commands" | "commands" => {
            for (title, topics) in GROUPS {
                list(title, topics, width);
            }
            eprintln!("\n{}", heading("HELP TOPICS"));
            for (name, summary) in [
                (r"\? Shell Commands", "Browse built-in commands"),
                (r"\? SQL Syntax", "Find SQL examples"),
                (r"\? Command Line", "Explore non-interactive commands"),
                (r"\? con*", "Search topics with * or ?"),
            ] {
                entry(name, "", summary, width);
            }
            eprintln!("\nRW read/write   RO read-only   TX active transaction");
            if editing {
                eprintln!("Up/Down history   Ctrl+R search   Left/Right edit");
                eprintln!(
                    "Tab completes names and SQL.{}",
                    if color() {
                        " Right accepts a hint."
                    } else {
                        ""
                    }
                );
            }
            eprintln!("End SQL with a semicolon. Writable sessions run it directly.");
            eprintln!("Ctrl+C clears or cancels. Ctrl+D exits on an empty line.\n");
            return;
        }
        "sql syntax" | "sql" => {
            list("SQL SYNTAX", SQL, width);
            eprintln!("\n  Use \\? SELECT for a statement example.\n");
            return;
        }
        "command line" | "cli" | "sqlpier" => {
            eprintln!("\n{}\n", help::overview());
            return;
        }
        _ => {}
    }
    let mut found = Vec::new();
    for t in commands().chain(SQL) {
        if query.eq_ignore_ascii_case(t.name())
            || (!t.alias.is_empty() && query == t.alias)
            || (t.name() == r"\quit" && matches!(query.as_str(), "exit" | "quit"))
        {
            return detail(t);
        }
        let name = t.name().trim_start_matches('\\').to_ascii_lowercase();
        if matches(query.trim_start_matches('\\'), &name) {
            found.push(t);
        }
    }
    match found.as_slice() {
        [] => match help::page(query.strip_prefix("sqlpier ").unwrap_or(&query)) {
            Ok(text) => eprintln!("\n{text}\n"),
            Err(_) => {
                eprintln!("\nNo matching help topic. Use \\? to browse or \\? con* to search.\n")
            }
        },
        [single] => detail(single),
        _ => {
            eprintln!("\n{}", heading("MATCHING TOPICS"));
            for t in found {
                entry(t.name(), t.alias, t.summary, width);
            }
            eprintln!("\n  Use \\? TOPIC to see usage and an example.\n");
        }
    }
}
