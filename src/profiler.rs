//! Opt-in diagnostics for one already-authorized desktop SELECT. Queries used
//! for measurements share the tab's connection. Do not change instrumentation,
//! re-execute the SELECT, or expose unrelated statement text in the result.
use anyhow::{Context, Result, ensure};
use mysql::{Conn, Row, Value, prelude::Queryable};
use rusqlite::{Connection, Statement, StatementStatus, types::ValueRef};
use serde::Serialize;
use std::{
    collections::BTreeMap,
    sync::atomic::{AtomicBool, Ordering},
    time::Instant,
};
use uuid::Uuid;

const PLAN_BYTES: usize = 64 << 10;
const PLAN_ROWS: usize = 256;
const COLUMNS: usize = 32;
const READ_COUNTERS: &[&str] = &[
    "Handler_read_first",
    "Handler_read_key",
    "Handler_read_last",
    "Handler_read_next",
    "Handler_read_prev",
    "Handler_read_rnd",
    "Handler_read_rnd_next",
];
const COUNTERS: &[&str] = &[
    "Select_scan",
    "Select_full_join",
    "Select_range_check",
    "Sort_rows",
    "Sort_merge_passes",
    "Sort_range",
    "Sort_scan",
    "Created_tmp_tables",
    "Created_tmp_disk_tables",
];
type Counters = BTreeMap<String, u64>;

pub(crate) fn select(sql: &str) -> bool {
    let first = sql
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '_')
        .next()
        .unwrap_or("");
    first.eq_ignore_ascii_case("SELECT") || first.eq_ignore_ascii_case("WITH")
}

#[derive(Default, Serialize)]
pub(crate) struct Plan {
    columns: Vec<String>,
    rows: Vec<Vec<Option<String>>>,
    clipped: bool,
    #[serde(skip)]
    bytes: usize,
}

impl Plan {
    fn new(columns: Vec<String>) -> Result<Self> {
        let bytes = columns.iter().map(String::len).sum();
        ensure!(
            (1..=COLUMNS).contains(&columns.len()) && bytes <= PLAN_BYTES,
            "Invalid plan"
        );
        Ok(Self {
            columns,
            bytes,
            ..Default::default()
        })
    }
    fn push(&mut self, row: Vec<Option<String>>) -> Result<bool> {
        ensure!(row.len() == self.columns.len(), "Unexpected plan width");
        self.bytes += row.iter().flatten().map(String::len).sum::<usize>();
        if self.rows.len() == PLAN_ROWS || self.bytes > PLAN_BYTES {
            self.clipped = true;
            return Ok(false);
        }
        self.rows.push(row);
        Ok(true)
    }
    fn sqlite(db: &Connection, sql: &str) -> Result<Self> {
        let mut stmt = db.prepare(&format!("EXPLAIN QUERY PLAN {sql}"))?;
        ensure!(stmt.readonly(), "Expected read-only plan");
        let n = stmt.column_count();
        let mut plan = Self::new(stmt.column_names().map(str::to_owned).collect())?;
        let mut rows = stmt.query([])?;
        while let Some(row) = rows.next()? {
            let mut cells = Vec::with_capacity(n);
            for index in 0..n {
                cells.push(match row.get_ref(index)? {
                    ValueRef::Null => None,
                    ValueRef::Text(v) => Some(std::str::from_utf8(v)?.to_owned()),
                    ValueRef::Integer(v) => Some(v.to_string()),
                    _ => anyhow::bail!("Unexpected plan value"),
                });
            }
            if !plan.push(cells)? {
                break;
            }
        }
        Ok(plan)
    }
    fn mysql(conn: &mut Conn, sql: &str) -> Result<Self> {
        let (major, minor, _) = conn.server_version();
        let command = if major >= 10 || (major == 5 && minor <= 6) {
            "EXPLAIN EXTENDED"
        } else {
            "EXPLAIN"
        };
        let mut query = conn.query_iter(format!("{command} {sql}"))?;
        let mut plan = Self::new(
            query
                .columns()
                .as_ref()
                .iter()
                .map(|c| c.name_str().into_owned())
                .collect(),
        );
        // Drain through the terminator even for a clipped or rejected plan.
        // Dropping QueryResult early would hide a disconnect in its tail.
        for row in &mut query {
            let row = row?;
            let Ok(data) = &mut plan else { continue };
            if data.clipped {
                continue;
            }
            let cells = row
                .unwrap()
                .into_iter()
                .map(|v| match v {
                    Value::NULL => None,
                    Value::Bytes(bytes) => Some(String::from_utf8_lossy(&bytes).into_owned()),
                    other => Some(other.as_sql(false)),
                })
                .collect();
            if let Err(error) = data.push(cells) {
                plan = Err(error);
            }
        }
        plan
    }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct Stage {
    name: String,
    micros: f64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Report {
    engine: &'static str,
    #[serde(skip)]
    started: Instant,
    first_micros: Option<u64>,
    read_micros: u64,
    plan: Option<Plan>,
    rewritten: Option<String>,
    counters: Option<Counters>,
    statement: Option<Counters>,
    // 只返回固定原因，不带服务器错误文本、标记或其他语句。
    #[serde(skip_serializing_if = "Option::is_none")]
    statement_issue: Option<&'static str>,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    stages_denied: bool,
    stages: Vec<Stage>,
    stage_source: Option<&'static str>,
    interrupted: bool,
}
impl Report {
    pub fn start(engine: &'static str) -> Self {
        Self {
            engine,
            started: Instant::now(),
            first_micros: None,
            read_micros: 0,
            plan: None,
            rewritten: None,
            counters: None,
            statement: None,
            statement_issue: None,
            stages_denied: false,
            stages: Vec::new(),
            stage_source: None,
            interrupted: false,
        }
    }
    pub fn first_row(&mut self) {
        if self.first_micros.is_none() {
            self.first_micros = Some(self.started.elapsed().as_micros() as u64);
        }
    }
    pub fn sqlite(
        &mut self,
        stmt: &Statement<'_>,
        db: &Connection,
        sql: &str,
        cancel: &AtomicBool,
    ) {
        self.read_micros = self.started.elapsed().as_micros() as u64;
        self.counters = Some(
            [
                ("FullscanStep", StatementStatus::FullscanStep),
                ("Sort", StatementStatus::Sort),
                ("AutoIndex", StatementStatus::AutoIndex),
                ("VmStep", StatementStatus::VmStep),
                ("RePrepare", StatementStatus::RePrepare),
                ("Run", StatementStatus::Run),
            ]
            .into_iter()
            .filter_map(|(name, key)| {
                u64::try_from(stmt.get_status(key))
                    .ok()
                    .map(|value| (name.to_owned(), value))
            })
            .collect(),
        );
        if !cancel.load(Ordering::Acquire) {
            self.plan = Plan::sqlite(db, sql).ok();
        }
        self.interrupted = cancel.load(Ordering::Acquire);
    }

    /// A rejected or absent instrument is optional. A broken connection is
    /// terminal for the lease even after all result rows have been cached.
    pub fn mysql(
        &mut self,
        conn: &mut Conn,
        sql: &str,
        probe: Probe,
        cancel: &AtomicBool,
    ) -> Result<()> {
        let result = self.collect_mysql(conn, sql, probe, cancel);
        self.interrupted = result.is_err() || cancel.load(Ordering::Acquire);
        result
    }
    fn collect_mysql(
        &mut self,
        conn: &mut Conn,
        sql: &str,
        probe: Probe,
        cancel: &AtomicBool,
    ) -> Result<()> {
        self.read_micros = self.started.elapsed().as_micros() as u64;
        let stopped = || cancel.load(Ordering::Acquire);
        let after = status_sql("end");
        self.statement_issue = probe.issue;
        if !stopped()
            && let Some(before) = probe.counters
            && let Some(current) = sample_status(conn, &after, &mut self.statement_issue)?
        {
            self.counters = difference(&before, &current);
            let bracket = [probe.marker.as_str(), sql, after.as_str()];
            if !stopped() {
                let event = statement(conn, bracket, &mut self.statement_issue);
                if let Some((thread, id, statement)) = optional(event)? {
                    self.statement = Some(statement);
                    if !stopped() {
                        let timed = stages(conn, thread, id);
                        self.stages_denied = denied(&timed);
                        self.stages = optional(timed)?.unwrap_or_default();
                        if !self.stages.is_empty() {
                            self.stage_source = Some("performance_schema");
                        }
                    }
                } else if self.statement_issue.is_none() {
                    self.statement_issue = Some("historyUnavailable");
                }
            }
            if !stopped()
                && self.stages.is_empty()
                && let Some(items) = optional(legacy_stages(conn, bracket, cancel))?
                && !items.is_empty()
            {
                self.stages = items;
                self.stage_source = Some("show_profile");
            }
        }
        if !stopped() {
            self.plan = optional(Plan::mysql(conn, sql))?;
            if self.plan.is_some() && !stopped() && conn.warnings() > 0 {
                // Only the optimizer's note for this EXPLAIN, never warnings
                // associated with other SQL or another connection.
                if let Some(notes) = optional(
                    conn.query::<Row, _>("SHOW WARNINGS LIMIT 16")
                        .map_err(Into::into),
                )? {
                    self.rewritten = notes
                        .iter()
                        .filter(|r| number(r, 1) == Some(1003))
                        .filter_map(|r| text(r, 2))
                        .find(|s| s.len() <= PLAN_BYTES);
                }
            }
        }
        Ok(())
    }
}

fn optional<T>(sample: Result<T>) -> Result<Option<T>> {
    match sample {
        Ok(value) => Ok(Some(value)),
        Err(e)
            if e.downcast_ref::<mysql::Error>()
                .is_some_and(mysql::Error::is_connectivity_error) =>
        {
            Err(e)
        }
        Err(_) => Ok(None),
    }
}

fn denied<T>(sample: &Result<T>) -> bool {
    matches!(
        sample.as_ref().err().and_then(|e| e.downcast_ref::<mysql::Error>()),
        Some(mysql::Error::MySqlError(e)) if matches!(e.code, 1044 | 1142 | 1143 | 1227)
    )
}

fn sample_status(
    conn: &mut Conn,
    sql: &str,
    issue: &mut Option<&'static str>,
) -> Result<Option<Counters>> {
    let sample = status(conn, sql);
    if sample.is_err() {
        *issue = Some(if denied(&sample) {
            "statusDenied"
        } else {
            "statusMissing"
        });
    }
    optional(sample)
}

pub(crate) struct Probe {
    marker: String,
    counters: Option<Counters>,
    issue: Option<&'static str>,
}
impl Probe {
    pub fn before(conn: &mut Conn) -> Result<Self> {
        // A never-matching value binds the before snapshot to this execution,
        // even for identical statements in an old or disabled history buffer.
        let marker = status_sql(&Uuid::new_v4().simple().to_string());
        let mut issue = None;
        let counters = sample_status(conn, &marker, &mut issue)?;
        Ok(Self {
            marker,
            counters,
            issue,
        })
    }
}
fn status_sql(marker: &str) -> String {
    // SHOW PROFILES 只保留前 300 字节；按前缀查询，仍只接收白名单中的指标。
    format!(
        "SHOW SESSION STATUS WHERE Variable_name IN ('sqlpier_{marker}','{}') OR Variable_name LIKE 'Handler_read_%'",
        COUNTERS.join("','")
    )
}
fn text(row: &Row, column: usize) -> Option<String> {
    row.get_opt(column)?.ok()
}
fn number(row: &Row, column: usize) -> Option<u64> {
    row.get_opt(column)?.ok()
}
fn status(conn: &mut Conn, sql: &str) -> Result<Counters> {
    let mut result = Counters::new();
    for r in conn.query_iter(sql)? {
        let row = r?;
        if let Some(name) = text(&row, 0)
            && (READ_COUNTERS.contains(&name.as_str()) || COUNTERS.contains(&name.as_str()))
            && let Some(value) = number(&row, 1)
        {
            result.insert(name, value);
        }
    }
    ensure!(!result.is_empty(), "No session counters");
    Ok(result)
}
fn difference(before: &Counters, after: &Counters) -> Option<Counters> {
    let mut values = Counters::new();
    for (key, start) in before {
        let delta = after.get(key)?.checked_sub(*start)?;
        if delta > 0 {
            values.insert(key.clone(), delta);
        }
    }
    Some(values)
}

/// 只允许服务器在记录单条语句时移除尾部分隔符及 ASCII 空白。
/// 不改发出的 SQL，不匹配任意前缀，也不对前后探针做归一化。
fn same_statement(recorded: &str, sent: &str) -> bool {
    !recorded.is_empty()
        && (recorded == sent
            || recorded == sent.trim_end_matches(|c: char| c == ';' || c.is_ascii_whitespace()))
}

fn matched<'a>(rows: &'a [Row], bracket: [&str; 3]) -> Result<&'a Row, &'static str> {
    if rows.is_empty() {
        return Err("historyMissing");
    }
    if rows.len() < 3 {
        return Err("historyShort");
    }
    let found = rows
        .windows(3)
        .find(|w| {
            text(&w[0], 2).as_deref() == Some(bracket[0])
                && text(&w[2], 2).as_deref() == Some(bracket[2])
        })
        .ok_or("historyMismatch")?;
    if !text(&found[1], 2).is_some_and(|s| same_statement(&s, bracket[1])) {
        return Err("textMismatch");
    }
    Ok(&found[1])
}

const METRICS: &[&str] = &[
    "TIMER_WAIT",
    "LOCK_TIME",
    "ROWS_EXAMINED",
    "ROWS_SENT",
    "ROWS_AFFECTED",
    "CREATED_TMP_TABLES",
    "CREATED_TMP_DISK_TABLES",
    "SORT_ROWS",
    "SORT_MERGE_PASSES",
    "NO_INDEX_USED",
    "NO_GOOD_INDEX_USED",
    "WARNINGS",
    "SELECT_FULL_JOIN",
    "SELECT_SCAN",
];

fn statement(
    conn: &mut Conn,
    bracket: [&str; 3],
    issue: &mut Option<&'static str>,
) -> Result<(u64, u64, Counters)> {
    // Limit the read to the current session. Never inspect other users' text.
    let sql = format!(
        "SELECT THREAD_ID,EVENT_ID,SQL_TEXT,{} FROM performance_schema.events_statements_history \
        WHERE THREAD_ID=(SELECT THREAD_ID FROM performance_schema.threads WHERE PROCESSLIST_ID=CONNECTION_ID()) \
        AND (NESTING_EVENT_ID IS NULL OR NESTING_EVENT_TYPE='TRANSACTION') ORDER BY EVENT_ID DESC LIMIT 3",
        METRICS.join(",")
    );
    let sample: Result<Vec<Row>> = conn.query(sql).map_err(Into::into);
    if denied(&sample) {
        *issue = Some("historyDenied");
    }
    let mut rows = sample?;
    rows.reverse();
    let row = matched(&rows, bracket).map_err(|reason| {
        *issue = Some(reason);
        anyhow::anyhow!(reason)
    })?;
    let values = METRICS
        .iter()
        .enumerate()
        .filter_map(|(idx, name)| number(row, 3 + idx).map(|n| (name.to_string(), n)))
        .collect();
    Ok((
        number(row, 0).context("Missing thread id")?,
        number(row, 1).context("Missing event id")?,
        values,
    ))
}
fn stages(conn: &mut Conn, thread: u64, event: u64) -> Result<Vec<Stage>> {
    let rows: Vec<Row> = conn.query(format!(
        "SELECT EVENT_NAME,TIMER_WAIT FROM performance_schema.events_stages_history \
        WHERE THREAD_ID={thread} AND NESTING_EVENT_ID={event} AND NESTING_EVENT_TYPE='STATEMENT' \
        ORDER BY EVENT_ID LIMIT 128"
    ))?;
    Ok(rows
        .iter()
        .filter_map(|r| {
            let name = text(r, 0)?;
            let micros = number(r, 1)? as f64 / 1_000_000.0;
            (name.len() <= 256).then_some(Stage { name, micros })
        })
        .collect())
}
fn legacy_stages(conn: &mut Conn, bracket: [&str; 3], cancel: &AtomicBool) -> Result<Vec<Stage>> {
    let profiles: Vec<Row> = conn.query("SHOW PROFILES")?;
    let entry = matched(&profiles, bracket).map_err(anyhow::Error::msg)?;
    let query_id = number(entry, 0).context("Missing query id")?;
    ensure!(!cancel.load(Ordering::Acquire), "Stopped");
    let rows: Vec<Row> = conn.query(format!("SHOW PROFILE FOR QUERY {query_id} LIMIT 128"))?;
    Ok(rows
        .iter()
        .filter_map(|r| {
            let name = text(r, 0)?;
            let micros = text(r, 1)?.parse::<f64>().ok()? * 1_000_000.0;
            (name.len() <= 256 && micros.is_finite() && micros >= 0.0)
                .then_some(Stage { name, micros })
        })
        .collect())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_server_terminators_are_optional() {
        for sql in ["SELECT 42", "SELECT 42;", "SELECT 42 \n;\t", "SELECT 42;;"] {
            assert!(same_statement("SELECT 42", sql));
            assert!(same_statement(sql, sql));
        }
        assert!(same_statement("SELECT ';'", "SELECT ';';"));
        for value in [
            "",
            "SELECT 4",
            "SELECT 42; DROP",
            "SELECT  42",
            "select 42",
            "SELECT 42;;",
        ] {
            assert!(!same_statement(value, "SELECT 42;"));
        }
        assert!(!same_statement("SELECT 42", "SELECT 42 /*...*/;"));
        assert!(status_sql(&"0".repeat(32)).len() <= 300);
        assert!(status_sql("end").len() <= 300);
        assert_eq!(
            matched(&[], ["before", "sql", "after"]).unwrap_err(),
            "historyMissing"
        );
    }

    #[test]
    fn counters_do_not_underflow_or_invent_missing_samples() {
        let base = Counters::from([("key".into(), 5), ("other".into(), 2)]);
        assert_eq!(difference(&base, &base), Some(Counters::new()));
        let mut other = base.clone();
        other.insert("key".into(), 9);
        assert_eq!(
            difference(&base, &other),
            Some(Counters::from([("key".into(), 4)]))
        );
        assert!(difference(&other, &base).is_none());
        other.remove("key");
        assert!(difference(&base, &other).is_none());
    }
    #[test]
    fn bounded_estimates_and_safe_sql_scope() -> Result<()> {
        assert!(select("SeLeCt(1)"));
        assert!(select("with x as (select 1) select * from x"));
        for statement in [
            "",
            "SELECTED",
            "select_x",
            "SHOW TABLES",
            "EXPLAIN SELECT 2",
            "UPDATE t SET x=2",
        ] {
            assert!(!select(statement));
        }
        let mut plan = Plan::new(vec!["only".into()])?;
        assert!(plan.push(vec![Some("first".into())])?);
        assert!(!plan.push(vec![Some("x".repeat(PLAN_BYTES))])?);
        assert_eq!(plan.rows.len(), 1);
        assert!(plan.clipped);
        Ok(())
    }
    #[test]
    fn stopped_plan_collection_keeps_completed_sqlite_counters() -> Result<()> {
        let db = Connection::open_in_memory()?;
        let sql = "SELECT 1";
        let mut stmt = db.prepare(sql)?;
        let mut report = Report::start("sqlite");
        assert_eq!(stmt.query_row([], |row| row.get::<_, i64>(0))?, 1);
        report.first_row();
        report.sqlite(&stmt, &db, sql, &AtomicBool::new(true));
        assert!(report.interrupted && report.plan.is_none());
        assert_eq!(report.counters.unwrap()["Run"], 1);
        Ok(())
    }
    #[test]
    fn sqlite_captures_the_original_statement_once() -> Result<()> {
        let db = Connection::open_in_memory()?;
        let sql = "SELECT value FROM json_each('[3,2,1]') ORDER BY value";
        let mut stmt = db.prepare(sql)?;
        let mut report = Report::start("sqlite");
        let mut rows = stmt.query([])?;
        while rows.next()?.is_some() {
            report.first_row();
        }
        drop(rows);
        report.sqlite(&stmt, &db, sql, &AtomicBool::new(false));
        assert!(report.first_micros.is_some_and(|t| t <= report.read_micros));
        assert!(report.plan.is_some_and(|plan| !plan.rows.is_empty()));
        let counters = report.counters.unwrap();
        assert_eq!(counters["Run"], 1);
        assert!(counters["VmStep"] > 0 && counters["Sort"] > 0);
        assert_eq!(stmt.get_status(StatementStatus::Run), 1);
        Ok(())
    }
}
