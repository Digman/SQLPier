use super::*;
use completion::LineDisplay;
use personal::Session;
use rustyline::{
    Behavior, ColorMode, CompletionType, Config, EditMode, Editor, GraphemeClusterMode,
    config::Configurer,
    error::{ReadlineError, Signal},
    history::MemHistory,
};
use std::{
    io::BufReader,
    os::fd::{AsFd, AsRawFd},
    time::Instant,
};

pub(super) fn interrupts() -> Result<()> {
    extern "C" fn interrupt(_: libc::c_int) {
        INTERRUPTED.store(true, Ordering::Release);
    }
    // SAFETY: installed only in the foreground CLI. The handler only sets an
    // atomic flag. Polling, cancellation and all cleanup stay on the main thread.
    unsafe {
        let mut action: libc::sigaction = std::mem::zeroed();
        action.sa_sigaction = interrupt as *const () as usize;
        libc::sigemptyset(&mut action.sa_mask);
        if libc::sigaction(libc::SIGINT, &action, std::ptr::null_mut()) != 0 {
            return Err(io::Error::last_os_error().into());
        }
    }
    Ok(())
}

pub(super) fn check_interrupt() -> Result<()> {
    if interrupted() {
        return Err(error("interrupted", "Interrupted"));
    }
    Ok(())
}

/// Bound incomplete lines as well as complete frames. A write confirmation
/// must still time out when only part of a line arrived.
pub(super) struct Lines(BufReader<File>);
impl Lines {
    pub fn new() -> Result<Self> {
        Ok(Self(BufReader::new(File::from(
            io::stdin().as_fd().try_clone_to_owned()?,
        ))))
    }

    // Count the line terminator as well. An unfinished draft can have zero bytes left.
    pub fn next(&mut self, budget: usize, deadline: Option<Instant>) -> Result<Option<String>> {
        let mut line = Vec::new();
        loop {
            check_interrupt()?;
            if deadline.is_some_and(|end| Instant::now() >= end) {
                return Ok(None);
            }
            if self.0.buffer().is_empty() {
                let mut fd = libc::pollfd {
                    fd: self.0.get_ref().as_raw_fd(),
                    events: libc::POLLIN,
                    revents: 0,
                };
                // SAFETY: one live descriptor, valid only for this poll.
                let ready = unsafe { libc::poll(&mut fd, 1, 200) };
                if ready == 0 {
                    continue;
                }
                if ready < 0 {
                    let err = io::Error::last_os_error();
                    if err.kind() == io::ErrorKind::Interrupted {
                        continue;
                    }
                    return Err(err.into());
                }
            }
            let buf = self.0.fill_buf()?;
            if buf.is_empty() {
                if line.is_empty() {
                    return Ok(None);
                }
                break;
            }
            let newline = buf.iter().position(|&byte| byte == b'\n');
            let n = newline.unwrap_or(buf.len());
            ensure!(
                line.len() + n < budget,
                error("invalid_arguments", "Input line too long")
            );
            line.extend_from_slice(&buf[..n]);
            self.0.consume(n + usize::from(newline.is_some()));
            if newline.is_some() {
                break;
            }
        }
        Ok(Some(String::from_utf8(line)?))
    }
}

enum Input {
    Plain(Lines),
    Terminal(Box<Editor<LineDisplay, MemHistory>>),
}

impl Input {
    fn new() -> Result<Self> {
        // PreferTerm opens /dev/tty. Never read another terminal's input or
        // let the editor fall back to writing a prompt to a results pipe.
        let basic = std::env::var("TERM").is_ok_and(|term| {
            ["dumb", "emacs", "cons25"]
                .iter()
                .any(|name| term.eq_ignore_ascii_case(name))
        });
        // SAFETY: these calls only inspect the controlling terminal and process group.
        let foreground = unsafe { libc::tcgetpgrp(libc::STDIN_FILENO) == libc::getpgrp() };
        if !basic && foreground && io::stderr().is_terminal() {
            let config = Config::builder()
                .behavior(Behavior::PreferTerm)
                // Keep the redraw hook active. terminal::prompt respects NO_COLOR.
                .color_mode(ColorMode::Forced)
                .grapheme_cluster_mode(GraphemeClusterMode::Unicode)
                .completion_type(CompletionType::List)
                .completion_show_all_if_ambiguous(true)
                .completion_prompt_limit(usize::MAX)
                .history_ignore_space(true)
                .max_history_size(100)?
                .build();
            let mut editor = Editor::with_config(config)?;
            if editor.dimensions().is_some() {
                return Ok(Self::Terminal(Box::new(editor)));
            }
        }
        Ok(Self::Plain(Lines::new()?))
    }

    fn next(
        &mut self,
        current: Option<&Session>,
        draft: &str,
        choices: &personal::Choices,
    ) -> Result<Option<String>> {
        let continuing = !draft.is_empty();
        let prompt = if continuing {
            ("    -> ".to_owned(), "    -> ".to_owned())
        } else {
            terminal::prompt(current)
        };
        let editor = match self {
            Self::Plain(lines) => {
                eprint!("{}", prompt.1);
                io::stderr().flush()?;
                return lines.next(command::SQL_MAX - draft.len(), None);
            }
            Self::Terminal(editor) => editor,
        };
        // SIGINT during the previous output must not cancel the next query.
        check_interrupt()?;
        let style = editor.config_mut().completion_type();
        editor.set_helper(Some(LineDisplay::new(current, draft, choices, style)));
        // A continuation must not append a recalled statement to the draft.
        let history = continuing.then(|| std::mem::take(editor.history_mut()));
        let input = editor.readline(&prompt);
        if let Some(history) = history {
            *editor.history_mut() = history;
        }
        check_interrupt()?;
        match input {
            // Vi Ctrl+D can return a nonempty line without validating it.
            // A draft may only be submitted by the normal accept-line path.
            Ok(_) if !editor.helper().is_some_and(LineDisplay::accepted) => {
                Err(error("interrupted", "Interrupted"))
            }
            Ok(line) => {
                ensure!(line.len() <= command::SQL_MAX, "Input line too long");
                Ok(Some(line))
            }
            Err(ReadlineError::Eof) => Ok(None),
            Err(ReadlineError::Interrupted | ReadlineError::Signal(Signal::Interrupt)) => {
                Err(error("interrupted", "Interrupted"))
            }
            Err(e) => Err(e.into()),
        }
    }

    fn remember(&mut self, input: &str) -> Result<()> {
        if let Self::Terminal(editor) = self {
            editor.add_history_entry(input)?;
        }
        Ok(())
    }

    fn configure(&mut self, key: &str, value: &str) -> Result<()> {
        let Self::Terminal(editor) = self else {
            bail!("Line editing requires an interactive terminal");
        };
        match (key, value) {
            ("\\editmode", "vi") => editor.set_edit_mode(EditMode::Vi),
            ("\\editmode", "emacs") => editor.set_edit_mode(EditMode::Emacs),
            ("\\completion", "list") => editor.set_completion_type(CompletionType::List),
            ("\\completion", "circular") => editor.set_completion_type(CompletionType::Circular),
            _ => bail!(terminal::usage(key)),
        }
        eprintln!(
            "{} set to {value}.",
            if key == "\\editmode" {
                "Edit mode"
            } else {
                "Completion"
            }
        );
        Ok(())
    }

    fn reset_scope(&mut self) -> Result<()> {
        if let Self::Terminal(editor) = self {
            // Keep only key and completion preferences, never history or the Ctrl+Y buffer.
            **editor = Editor::with_config(editor.config_mut().clone())?;
        }
        Ok(())
    }
}

#[derive(Default)]
struct Lists {
    choices: personal::Choices,
    next: Option<(&'static str, Value)>,
}

impl Lists {
    fn show(
        &mut self,
        action: &'static str,
        mut args: Value,
        current: &mut Option<Session>,
        format: Format,
    ) -> Result<()> {
        let data = if action == "list_connections" {
            self.choices.clear();
            personal::list(&args, Some(&mut self.choices))?
        } else {
            let s = current.as_mut().context("Not connected")?;
            args["connection"] = json!(s.binding.id);
            let sql = command::catalog(action, &args, s.sqlite, &s.database).map_err(reject)?;
            let mut data = s.query(&sql)?;
            ensure!(data["truncated"] == false, "Incomplete metadata");
            mcp::Page::new(&args).finish(&mut data, "rows");
            data
        };
        if let Some(offset) = data["nextOffset"].as_u64() {
            args["offset"] = json!(offset);
            self.next = Some((action, args));
        }
        output::render(data, format, true)
    }
}

fn meta(
    line: &str,
    current: &mut Option<Session>,
    format: &mut Format,
    lists: &mut Lists,
    input: &mut Input,
) -> Result<bool> {
    let (key, arg) = line.split_once(char::is_whitespace).unwrap_or((line, ""));
    let arg = arg.trim();
    match key {
        "\\editmode" | "\\completion" => {
            input.configure(key, arg)?;
            return Ok(false);
        }
        "\\help" | "\\?" => {
            terminal::show(arg, matches!(input, Input::Terminal(_)));
            return Ok(false);
        }
        "\\status" | "\\s" if arg.is_empty() => {
            terminal::status(current.as_ref(), *format);
            return Ok(false);
        }
        "\\format" | "\\f" if !arg.is_empty() => {
            *format = Format::parse(arg)?;
            eprintln!("Output format set to {}.", format.name());
            return Ok(false);
        }
        _ => {}
    }
    let next = lists.next.take();
    if matches!(
        key,
        "\\connect" | "\\c" | "\\disconnect" | "\\use" | "\\u" | "\\quit" | "\\q" | "quit" | "exit"
    ) && current.as_ref().is_some_and(|s| s.transaction && !s.lost)
    {
        bail!("Active transaction. Use COMMIT; or ROLLBACK; first.");
    }
    match key {
        "\\quit" | "\\q" | "quit" | "exit" if arg.is_empty() => return Ok(true),
        "\\disconnect" if arg.is_empty() => *current = None,
        "\\connect" | "\\c" if !arg.is_empty() => {
            let binding = if arg.starts_with('#') {
                Some(
                    lists
                        .choices
                        .get(arg)
                        .context("Unknown connection number. Use \\l first.")?,
                )
            } else {
                None
            };
            let id = binding.map_or(arg, |b| b.id.as_str());
            *current = Some(Session::connect(&json!({"connection":id}), binding)?);
        }
        "\\use" | "\\u" if !arg.is_empty() => {
            let old = current.as_ref().context("Not connected")?;
            // Reopening the current database would discard temporary tables and demo edits.
            if !old.lost && old.database == arg {
                return Ok(false);
            }
            *current = Some(Session::connect(
                &json!({"connection":old.binding.id,"database":arg}),
                Some(&old.binding),
            )?);
        }
        "\\l" | "\\connections" => {
            let args = if arg.is_empty() {
                json!({})
            } else {
                json!({"keyword":arg})
            };
            lists.show("list_connections", args, current, *format)?;
        }
        "\\more" if arg.is_empty() => {
            let (action, args) = next.context("No more list pages")?;
            lists.show(action, args, current, *format)?;
        }
        "\\db" | "\\databases" | "\\dt" | "\\tables" | "\\d" | "\\describe" => {
            let mut args = json!({});
            let action = match key {
                "\\db" | "\\databases" if arg.is_empty() => "list_databases",
                "\\dt" | "\\tables" if arg.is_empty() => "list_tables",
                "\\dt" | "\\tables" => {
                    args["keyword"] = json!(arg);
                    "search_schema"
                }
                "\\d" | "\\describe" if !arg.is_empty() => {
                    args["table"] = json!(arg);
                    "describe_table"
                }
                _ => bail!(terminal::usage(key)),
            };
            lists.show(action, args, current, *format)?;
        }
        _ => bail!(terminal::usage(key)),
    }
    Ok(false)
}

pub(super) fn run(cmd: Command) -> Result<()> {
    let mut current = if cmd.args.get("connection").is_some() {
        Some(Session::connect(&cmd.args, None)?)
    } else {
        None
    };
    let mut format = cmd.format;
    let mut lists = Lists::default();
    let mut input = Input::new()?;
    let mut draft = String::new();
    terminal::welcome(matches!(input, Input::Terminal(_)));
    loop {
        let line = match input.next(current.as_ref(), &draft, &lists.choices) {
            Ok(Some(line)) => line,
            Ok(None) => {
                ensure!(draft.trim().is_empty(), "Incomplete SQL discarded");
                break;
            }
            Err(e) if failed_with(&e, "interrupted") => {
                draft.clear();
                if matches!(input, Input::Plain(_)) {
                    eprintln!();
                }
                continue;
            }
            Err(e) if failed_with(&e, "invalid_arguments") => {
                // The unread tail of a rejected line must never become the next command.
                if let Input::Plain(lines) = &mut input {
                    lines.0.skip_until(b'\n')?;
                }
                draft.clear();
                lists.next = None;
                output::failure(&e, format);
                continue;
            }
            Err(e) => return Err(e),
        };
        if current.as_mut().is_some_and(Session::owner_lost) {
            lists = Lists::default();
            input.reset_scope()?;
            eprintln!("Service disconnected. Use \\connect to reconnect.");
            if !draft.is_empty() {
                draft.clear();
                continue;
            }
        }
        if draft.is_empty() && line.trim().is_empty() {
            continue;
        }
        let previous = current.as_ref().map(Session::input_scope);
        let result = if draft.is_empty()
            && (line.trim_start().starts_with('\\') || matches!(line.trim(), "quit" | "exit"))
        {
            input.remember(&line)?;
            meta(
                line.trim(),
                &mut current,
                &mut format,
                &mut lists,
                &mut input,
            )
        } else if let Some(session) = current.as_mut() {
            lists.next = None;
            draft.push_str(&line);
            draft.push('\n');
            if !crate::policy::terminal_complete(&draft, session.sqlite) {
                continue;
            }
            input.remember(&draft[..draft.len() - 1])?;
            let result = session.query(&draft);
            draft.clear();
            result
                .and_then(|data| output::write(data, format))
                .map(|()| false)
        } else {
            Err(error("not_connected", "Use \\connect ID first"))
        };
        match result {
            Ok(true) => break,
            Ok(false) => (),
            Err(e) => output::failure(&e, format),
        }
        if previous != current.as_ref().map(Session::input_scope) {
            input.reset_scope()?;
        }
    }
    Ok(())
}
