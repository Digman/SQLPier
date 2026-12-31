//! Rustyline owns editing, completion menus and history. Only explicit Tab may
//! consult the service. Highlighting and history hints use the draft alone.
use super::*;
use crate::policy;
use command::Names;
use rustyline::{
    Changeset, CompletionType, Context as LineContext, Helper,
    completion::{Completer, Pair, extract_word, longest_common_prefix},
    highlight::{CmdKind, Highlighter, MatchingBracketHighlighter},
    hint::{Hinter, HistoryHinter},
    line_buffer::LineBuffer,
    validate::{ValidationContext, ValidationResult, Validator},
};
use std::{borrow::Cow, cell::Cell};
use unicode_segmentation::UnicodeSegmentation;

const KEYWORDS: &str = "ADD ALL ALTER AND AS ASC BEGIN BETWEEN BY CASE CAST CHECK COLUMN COMMIT
    CONSTRAINT COUNT CREATE CROSS CURRENT_TIMESTAMP DATABASE DATABASES DEFAULT DELETE DESC DESCRIBE
    DISTINCT DROP ELSE END EXISTS EXPLAIN FALSE FOREIGN FROM FULL GROUP HAVING IF IN INDEX INNER INSERT
    INTO IS JOIN KEY LEFT LIKE LIMIT MAX MIN NOT NULL OFFSET ON OR ORDER OUTER PRIMARY REFERENCES
    RELEASE RENAME REPLACE RETURNING RIGHT ROLLBACK SAVEPOINT SELECT SET SHOW START SUM TABLE TABLES
    THEN TRANSACTION TRUE TRUNCATE UNION UNIQUE UPDATE USE VALUES VIEW WHEN WHERE WITH";

pub(super) struct LineDisplay {
    catalog: Option<personal::Catalog>,
    shortcuts: Vec<String>,
    draft: String,
    color: bool,
    brackets: MatchingBracketHighlighter,
    style: CompletionType,
    accepted: Cell<bool>,
}

impl LineDisplay {
    pub fn new(
        current: Option<&personal::Session>,
        draft: &str,
        choices: &personal::Choices,
        style: CompletionType,
    ) -> Self {
        Self {
            catalog: current.and_then(personal::Session::catalog),
            shortcuts: choices.keys().cloned().collect(),
            draft: draft.to_owned(),
            color: terminal::color(),
            brackets: MatchingBracketHighlighter::new(),
            style,
            accepted: Cell::new(false),
        }
    }

    pub fn accepted(&self) -> bool {
        self.accepted.get()
    }

    fn sqlite(&self) -> bool {
        self.catalog.as_ref().is_some_and(|c| c.sqlite)
    }

    fn names(&self, kind: Names<'_>, prefix: &str, sql: bool) -> Vec<Pair> {
        let Some(catalog) = &self.catalog else {
            return vec![];
        };
        catalog
            .names(kind, prefix)
            .unwrap_or_default()
            .into_iter()
            .filter(|name| matches_prefix(name, prefix))
            .map(|name| {
                let replacement = if sql
                    && (!name.chars().all(word)
                        || name.starts_with(|c: char| c.is_ascii_digit())
                        || keyword(&name))
                {
                    crate::db::ident(&name)
                } else {
                    name.clone()
                };
                Pair {
                    display: name,
                    replacement,
                }
            })
            .collect()
    }

    // Shell commands take one argument, which can contain spaces, # or
    // hyphens. Use the same range for matching and replacing that argument.
    fn completion_end(&self, line: &str, pos: usize) -> usize {
        let left = line[..pos].trim_start();
        let tail = &line[pos..];
        let stop = if self.draft.is_empty() && left.starts_with('\\') {
            if left.contains(char::is_whitespace) {
                return line.len();
            }
            tail.find(char::is_whitespace)
        } else if left.ends_with(word) {
            tail.find(|c| !word(c))
        } else {
            return pos;
        };
        stop.map_or(line.len(), |n| pos + n)
    }

    fn shell(&self, input: &str) -> (usize, Vec<Pair>) {
        let trimmed = input.trim_start();
        let Some((key, value)) = trimmed.split_once(char::is_whitespace) else {
            return (
                input.len() - trimmed.len(),
                candidates(terminal::names(), trimmed),
            );
        };
        let arg = value.trim_start();
        let items = match key {
            "\\?" | "\\help" => candidates(terminal::topics(), arg),
            "\\format" | "\\f" => candidates(
                [Format::Table, Format::Json, Format::Markdown].map(Format::name),
                arg,
            ),
            "\\editmode" => candidates(["emacs", "vi"], arg),
            "\\completion" => candidates(["list", "circular"], arg),
            "\\connect" | "\\c" if arg.starts_with('#') => {
                candidates(self.shortcuts.iter().map(String::as_str), arg)
            }
            "\\connect" | "\\c" | "\\connections" | "\\l" => {
                let connect = matches!(key, "\\connect" | "\\c");
                personal::favorite_names()
                    .unwrap_or_default()
                    .iter()
                    .filter_map(|p| {
                        let id = p["id"].as_str()?;
                        let name = p["name"].as_str()?;
                        if !matches_prefix(name, arg) && !(connect && matches_prefix(id, arg)) {
                            return None;
                        }
                        let value = if connect { id } else { name };
                        mcp::valid_name(value).then(|| Pair {
                            display: output::visible(&format!("{name}  ({id})"), false),
                            replacement: value.to_owned(),
                        })
                    })
                    .collect()
            }
            "\\use" | "\\u" => self.names(Names::Databases, arg, false),
            "\\describe" | "\\d" | "\\tables" | "\\dt" => self.names(Names::Tables, arg, false),
            _ => vec![],
        };
        (input.len() - arg.len(), items)
    }

    fn sql(&self, line: &str, pos: usize) -> (usize, Vec<Pair>) {
        let (start, prefix) = extract_word(line, pos, None, |c| !word(c));
        // Probe the cursor with a word. The shared lexer masks it inside a
        // string or comment, even when the prefix is empty or spans a line.
        let text = format!("{}{} X {}", self.draft, &line[..start], &line[pos..]);
        let cursor = self.draft.len() + start + 1;
        let Some(code) = policy::terminal_code(&text, self.sqlite())
            .filter(|code| code.as_bytes()[cursor] == b'X')
        else {
            return (start, vec![]);
        };
        let tokens: Vec<_> = policy::read_tokens(&code, self.sqlite()).collect();
        let before = tokens.partition_point(|&(i, _)| i < cursor);
        let prev = before.checked_sub(1).map(|n| tokens[n].1).unwrap_or("");
        let database = self.catalog.as_ref().map_or("", |c| c.database.as_str());
        let items = match prev {
            "USE" | "DATABASE" => self.names(Names::Databases, prefix, true),
            "FROM" | "JOIN" | "UPDATE" | "INTO" | "TABLE" | "DESCRIBE" | "DESC" => {
                self.names(Names::Tables, prefix, true)
            }
            "." if before >= 2 => {
                let Some(owner) = original(&text, tokens[before - 2]) else {
                    return (start, vec![]);
                };
                if database.eq_ignore_ascii_case(owner) {
                    self.names(Names::Tables, prefix, true)
                } else if let Some(table) = source(&text, &tokens, database, Some(owner)) {
                    self.names(Names::Columns(table), prefix, true)
                } else {
                    vec![]
                }
            }
            _ => {
                let mut items = candidates(KEYWORDS.split_whitespace(), prefix);
                if matches!(
                    prev,
                    "SELECT" | "WHERE" | "BY" | "ON" | "AND" | "OR" | "SET" | "HAVING" | "," | "("
                ) && let Some(table) = source(&text, &tokens, database, None)
                {
                    items.extend(self.names(Names::Columns(table), prefix, true));
                }
                items
            }
        };
        (start, items)
    }
}

fn word(c: char) -> bool {
    c.is_alphanumeric() || c == '_'
}

fn keyword(text: &str) -> bool {
    KEYWORDS
        .split_ascii_whitespace()
        .any(|k| k.eq_ignore_ascii_case(text))
}

fn matches_prefix(item: &str, prefix: &str) -> bool {
    item.get(..prefix.len())
        .is_some_and(|p| p.eq_ignore_ascii_case(prefix))
}

fn candidates<'a>(items: impl IntoIterator<Item = &'a str>, prefix: &str) -> Vec<Pair> {
    items
        .into_iter()
        .filter(|s| matches_prefix(s, prefix))
        .map(|s| Pair {
            display: s.into(),
            replacement: s.into(),
        })
        .collect()
}

// Keep the spelling from the original SQL for case-sensitive installations.
fn original<'a>(text: &'a str, (offset, token): (usize, &str)) -> Option<&'a str> {
    if token == "QUOTED ID" {
        let raw = &text[offset..];
        let end = match raw.as_bytes()[0] {
            b'[' => ']',
            c => c as char,
        };
        let (name, rest) = raw[1..].split_once(end)?;
        return (!rest.starts_with(end)).then_some(name);
    }
    token
        .chars()
        .all(word)
        .then(|| &text[offset..offset + token.len()])
}

fn source<'a>(
    text: &'a str,
    tokens: &[(usize, &str)],
    database: &str,
    owner: Option<&'a str>,
) -> Option<&'a str> {
    let mut found = None;
    let mut has_source = false;
    for (i, &(_, key)) in tokens.iter().enumerate() {
        if !matches!(key, "FROM" | "JOIN" | "UPDATE" | "INTO") {
            continue;
        }
        has_source = true;
        let mut target = i + 1;
        if tokens.get(target + 1).is_some_and(|t| t.1 == ".") {
            let db = original(text, tokens[target])?;
            if !db.eq_ignore_ascii_case(database) {
                continue;
            }
            target += 2;
        }
        let table = original(text, *tokens.get(target)?)?;
        if let Some(owner) = owner {
            let alias = match tokens.get(target + 1) {
                Some((_, "AS")) => tokens.get(target + 2),
                other => other,
            }
            .and_then(|t| original(text, *t));
            if table.eq_ignore_ascii_case(owner)
                || alias.is_some_and(|a| a.eq_ignore_ascii_case(owner))
            {
                return Some(table);
            }
        } else if found.replace(table).is_some() {
            return None;
        }
    }
    if has_source { found } else { owner }
}

impl Helper for LineDisplay {}
impl Completer for LineDisplay {
    type Candidate = Pair;

    fn complete(
        &self,
        line: &str,
        pos: usize,
        _: &LineContext<'_>,
    ) -> rustyline::Result<(usize, Vec<Pair>)> {
        let end = self.completion_end(line, pos);
        let (start, mut items) = if self.draft.is_empty() && line.trim_start().starts_with('\\') {
            self.shell(&line[..end])
        } else {
            self.sql(line, end)
        };
        if start > pos {
            return Ok((pos, vec![]));
        }
        items.sort_by(|a, b| a.display.cmp(&b.display));
        items.dedup_by(|a, b| a.replacement == b.replacement);
        // Rustyline's pager consumes Ctrl+C. Fit in one screen even with
        // single-column names, keeping the common prefix of the entire set.
        if self.style == CompletionType::List {
            let limit = terminal::dimensions(libc::STDIN_FILENO).1.saturating_sub(1);
            if items.len() > 1 && items.len() > limit {
                if limit < 2 {
                    items.clear();
                } else {
                    let replacement = longest_common_prefix(&items).unwrap_or_default().to_owned();
                    items.truncate(limit - 1);
                    items.push(Pair {
                        display: "… type more".into(),
                        replacement,
                    });
                }
            }
        }
        Ok((start, items))
    }

    fn update(&self, line: &mut LineBuffer, start: usize, elected: &str, changes: &mut Changeset) {
        let end = self.completion_end(line.as_str(), line.pos());
        line.replace(start..end, elected, changes);
    }
}

impl Validator for LineDisplay {
    fn validate(&self, ctx: &mut ValidationContext<'_>) -> rustyline::Result<ValidationResult> {
        let message = if ctx.input().contains('\0') {
            Some("NUL is not valid input")
        } else if self.draft.len() + ctx.input().len() >= command::SQL_MAX {
            Some("Input too long")
        } else {
            None
        };
        self.accepted.set(message.is_none());
        Ok(match message {
            Some(msg) => {
                ValidationResult::Invalid(Some(format!("\n{msg}. Edit the line or press Ctrl+C.")))
            }
            None => ValidationResult::Valid(None),
        })
    }
}

impl Hinter for LineDisplay {
    type Hint = String;

    fn hint(&self, line: &str, pos: usize, ctx: &LineContext<'_>) -> Option<String> {
        if !self.color || !self.draft.is_empty() || line.starts_with(char::is_whitespace) {
            return None;
        }
        HistoryHinter::new()
            .hint(line, pos, ctx)
            .filter(|s| !s.contains(char::is_control))
    }
}

impl Highlighter for LineDisplay {
    fn highlight_hint<'a>(&self, hint: &'a str) -> Cow<'a, str> {
        Cow::Owned(format!("\x1b[90m{hint}\x1b[0m"))
    }

    fn highlight<'a>(&self, line: &'a str, pos: usize) -> Cow<'a, str> {
        if !self.color || line.trim_start().starts_with('\\') {
            return Cow::Borrowed(line);
        }
        let full = format!("{}{line}", self.draft);
        let Some(code) = policy::terminal_code(&full, self.sqlite()) else {
            return Cow::Borrowed(line);
        };
        let code = &code[self.draft.len()..];
        if code.eq_ignore_ascii_case(line)
            && let Cow::Owned(marked) = self.brackets.highlight(line, pos)
        {
            return Cow::Owned(marked);
        }
        let mut styled = String::new();
        let mut from = 0;
        for (offset, token) in policy::read_tokens(code, self.sqlite()) {
            if keyword(token) {
                styled.push_str(&line[from..offset]);
                styled.push_str("\x1b[36m");
                from = offset + token.len();
                styled.push_str(&line[offset..from]);
                styled.push_str("\x1b[0m");
            }
        }
        if styled.is_empty() {
            return Cow::Borrowed(line);
        }
        styled.push_str(&line[from..]);
        Cow::Owned(styled)
    }

    fn highlight_char(&self, line: &str, pos: usize, kind: CmdKind) -> bool {
        if self.color && self.brackets.highlight_char(line, pos, kind) {
            return true;
        }
        if kind != CmdKind::Other || pos != line.len() {
            return false;
        }
        // rustyline 18's fast append counts each code point separately.
        // Ask it to remeasure the line when a character joins the last grapheme.
        line.graphemes(true)
            .next_back()
            .is_some_and(|g| g.chars().nth(1).is_some())
            || (self.color && keyword(extract_word(line, pos, None, |c| !word(c)).1))
    }
}
