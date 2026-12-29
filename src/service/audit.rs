//! 仅本地管理通道可读。审计事务与业务事务分离，记录失败绝不改变业务回执或重试操作。
use super::diagnostic;
use anyhow::{Result, ensure};
use rusqlite::{Connection, OpenFlags, params};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    fs,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
    time::{Duration, SystemTime},
};
use uuid::Uuid;

const FILE: &str = "audit.sqlite3";
pub(crate) const APPLICATION_ID: i64 = 0x53504155;
const RETENTION: i64 = 30 * 86_400;
const CAPACITY: i64 = 100_000;
const PAGE: usize = 50;

#[derive(Clone, Copy)]
pub(crate) enum Origin {
    Stdio(Uuid),
    Http(Uuid),
}

impl Origin {
    pub(crate) fn client(self) -> Uuid {
        match self {
            Self::Stdio(id) | Self::Http(id) => id,
        }
    }

    fn fields(self) -> (&'static str, Option<String>) {
        let source = match self {
            Self::Stdio(_) => "stdio",
            Self::Http(_) => "http",
        };
        (source, Some(self.client().to_string()[..8].to_owned()))
    }
}

/// 不接收请求正文、错误文本、连接名称或结果集。动作名仅可来自服务定义。
pub(crate) struct Event<'a> {
    pub profile: &'a str,
    pub action: &'static str,
    pub ok: bool,
    pub unknown: bool,
    pub origin: Option<Origin>,
    pub elapsed: Option<Duration>,
    pub affected: Option<u64>,
}

impl<'a> Event<'a> {
    pub(crate) fn local(profile: &'a str, action: &'static str, ok: bool) -> Self {
        Self {
            profile,
            action,
            ok,
            unknown: false,
            origin: None,
            elapsed: None,
            affected: None,
        }
    }

    fn outcome(&self) -> &'static str {
        if self.unknown {
            return "unknown";
        }
        match self.action {
            "transaction_unknown" => "unknown",
            "transaction_committed" => "committed",
            "transaction_rolled_back" => "rolled_back",
            "transaction_rejected" => "rejected",
            _ if !self.ok => "failed",
            "start_query" => "accepted",
            name if name.starts_with("preview_") => "preview",
            _ => "success",
        }
    }
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(SystemTime::UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs() as i64
}

#[derive(Default, Deserialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
struct Filter {
    before: Option<i64>,
    since: Option<i64>,
    until: Option<i64>,
    connection: Option<String>,
    status: Option<String>,
    search: String,
    match_local: bool,
    // 本地化名称只在 GUI 中解析，数据库只接收匹配的稳定 ID 和动作代码。
    matching_ids: Vec<String>,
    matching_actions: Vec<String>,
}

impl Filter {
    fn parse(mut request: Value) -> Result<Self> {
        request.as_object_mut().unwrap().remove("op");
        let filter: Self = serde_json::from_value(request)?;
        ensure!(
            filter.before.is_none_or(|n| n > 0)
                && filter.since.unwrap_or(0) >= 0
                && filter.until.unwrap_or(i64::MAX) > filter.since.unwrap_or(0)
                && filter
                    .connection
                    .as_ref()
                    .is_none_or(|v| !v.is_empty() && v.len() <= 96)
                && filter.status.as_deref().is_none_or(|s| matches!(
                    s,
                    "success"
                        | "accepted"
                        | "failed"
                        | "unknown"
                        | "preview"
                        | "committed"
                        | "rolled_back"
                        | "rejected"
                ))
                && filter.search.len() <= 1024
                && filter.matching_ids.len() <= 10_000
                && filter.matching_actions.len() <= 128
                && filter
                    .matching_ids
                    .iter()
                    .chain(&filter.matching_actions)
                    .all(|v| v.len() <= 96),
            "Invalid audit filter"
        );
        Ok(filter)
    }
}

struct Journal {
    db: Connection,
    count: i64,
}

impl Journal {
    fn open(path: &Path) -> Result<Self> {
        if !path.try_exists()? {
            // 初始化失败不能在正式路径留下空库。先关闭 SQLite，再独占发布并按正式路径重新打开。
            let temp = tempfile::NamedTempFile::new_in(path.parent().unwrap())?.into_temp_path();
            let mut db = Self::connect(&temp)?;
            Self::create_schema(&mut db)?;
            db.close().map_err(|(_, error)| error)?;
            temp.persist_noclobber(path)?;
        }
        let mut db = Self::connect(path)?;
        let id: i64 = db.query_row("PRAGMA application_id", [], |r| r.get(0))?;
        ensure!(id == APPLICATION_ID, "Not an audit database");
        let version: i64 = db.query_row("PRAGMA user_version", [], |r| r.get(0))?;
        ensure!(version == 1, "Unknown audit schema");
        let tx = db.transaction()?;
        Self::delete_expired(&tx)?;
        tx.execute("DELETE FROM events WHERE id <= (SELECT id FROM events ORDER BY id DESC LIMIT 1 OFFSET ?1)", [CAPACITY])?;
        let count = tx.query_row("SELECT count(*) FROM events", [], |r| r.get(0))?;
        tx.commit()?;
        Ok(Self { db, count })
    }

    fn connect(path: &Path) -> Result<Connection> {
        let meta = fs::symlink_metadata(path)?;
        ensure!(
            meta.is_file()
                && meta.nlink() == 1
                && meta.uid() == unsafe { libc::geteuid() }
                && meta.mode() & 0o077 == 0,
            "Unsafe audit file"
        );
        let db = Connection::open_with_flags(
            path,
            OpenFlags::SQLITE_OPEN_READ_WRITE
                | OpenFlags::SQLITE_OPEN_NO_MUTEX
                | OpenFlags::SQLITE_OPEN_NOFOLLOW,
        )?;
        db.busy_timeout(Duration::from_millis(30))?;
        db.execute_batch("PRAGMA trusted_schema=OFF; PRAGMA temp_store=MEMORY;")?;
        db.set_db_config(
            rusqlite::config::DbConfig::SQLITE_DBCONFIG_ENABLE_TRIGGER,
            false,
        )?;
        Ok(db)
    }

    fn memory() -> Result<Self> {
        let mut db = Connection::open_in_memory()?;
        Self::create_schema(&mut db)?;
        Ok(Self { db, count: 0 })
    }

    fn create_schema(db: &mut Connection) -> Result<()> {
        let tx = db.transaction()?;
        tx.pragma_update(None, "application_id", APPLICATION_ID)?;
        tx.execute_batch(
            "PRAGMA user_version=1;
                CREATE TABLE events (
                    id INTEGER PRIMARY KEY AUTOINCREMENT, time INTEGER NOT NULL,
                    connection TEXT NOT NULL, action TEXT NOT NULL, ok INTEGER NOT NULL,
                    status TEXT NOT NULL, source TEXT NOT NULL, client TEXT,
                    elapsed_ms INTEGER, affected_rows INTEGER
                ) STRICT;
                CREATE INDEX events_time ON events(time);
                CREATE INDEX events_connection ON events(connection, id);
                CREATE INDEX events_status ON events(status, id);",
        )?;
        tx.commit()?;
        Ok(())
    }

    // 同一次授权只有一个业务回执，审计也按整批提交或降级，避免逐个连接同步磁盘。
    fn append(&mut self, events: &[Event<'_>]) -> Result<()> {
        let tx = self.db.transaction()?;
        let mut insert = tx.prepare_cached(
            "INSERT INTO events(time,connection,action,ok,status,source,client,elapsed_ms,affected_rows)
             VALUES (?1,?2,?3,?4,?5,?6,?7,?8,?9)",
        )?;
        let time = now();
        for event in events {
            let connection = match event.profile.split_once(':') {
                Some((kind @ ("workspace" | "quick"), _)) => kind,
                _ => event.profile,
            };
            let (source, client) = event.origin.map_or(("local", None), Origin::fields);
            insert.execute(params![
                time,
                connection,
                event.action,
                event.ok,
                event.outcome(),
                source,
                client,
                event.elapsed.map(|d| d.as_millis() as i64),
                event.affected.and_then(|n| i64::try_from(n).ok())
            ])?;
        }
        drop(insert);
        let count = self.count + events.len() as i64;
        if count > CAPACITY {
            tx.execute(
                "DELETE FROM events WHERE id IN (SELECT id FROM events ORDER BY id LIMIT ?1)",
                [count - CAPACITY],
            )?;
        }
        tx.commit()?;
        self.count = count.min(CAPACITY);
        Ok(())
    }

    fn delete_expired(db: &Connection) -> rusqlite::Result<usize> {
        db.execute("DELETE FROM events WHERE time < ?1", [now() - RETENTION])
    }

    fn prune(&mut self) -> Result<()> {
        let removed = Self::delete_expired(&self.db)?;
        self.count = (self.count - removed as i64).max(0);
        Ok(())
    }

    fn rows(&self, filter: &Filter, legacy: bool) -> Result<Vec<Value>> {
        let mut stmt = self.db.prepare_cached(
            "SELECT id,time,connection,action,ok,status,source,client,elapsed_ms,affected_rows
             FROM events WHERE id < ?1 AND time >= ?2 AND time < ?3
               AND (?4 IS NULL OR connection = ?4) AND (?5 IS NULL OR status = ?5)
               AND (?6 = '' OR instr(lower(connection),lower(?6)) OR instr(action,lower(?6))
                    OR instr(client,lower(?6)) OR instr(source,lower(?6)) OR (?10 AND source='local')
                    OR connection IN (SELECT value FROM json_each(?7))
                    OR action IN (SELECT value FROM json_each(?8)))
             ORDER BY id DESC LIMIT ?9",
        )?;
        let fields = params![
            filter.before.unwrap_or(i64::MAX),
            filter.since.unwrap_or(0).max(now() - RETENTION),
            filter.until.unwrap_or(i64::MAX),
            filter.connection,
            filter.status,
            filter.search,
            serde_json::to_string(&filter.matching_ids)?,
            serde_json::to_string(&filter.matching_actions)?,
            if legacy { 250 } else { PAGE as i64 + 1 },
            filter.match_local
        ];
        let rows = stmt.query_map(fields, |row| {
            let mut item = json!({"time":row.get::<_,i64>(1)?,"connection":row.get::<_,String>(2)?,
                "action":row.get::<_,String>(3)?,"ok":row.get::<_,bool>(4)?});
            if !legacy {
                item["id"] = json!(row.get::<_, i64>(0)?);
                item["status"] = json!(row.get::<_, String>(5)?);
                item["source"] = json!(row.get::<_, String>(6)?);
                item["client"] = json!(row.get::<_, Option<String>>(7)?);
                item["elapsedMs"] = json!(row.get::<_, Option<i64>>(8)?);
                item["affectedRows"] = json!(row.get::<_, Option<i64>>(9)?);
            }
            Ok(item)
        })?;
        Ok(rows.collect::<rusqlite::Result<_>>()?)
    }
}

/// 串行访问单个审计连接，不与授权、连接池或任务互斥锁嵌套。
/// 磁盘不可用时改用本进程的内存库，保留原文件，分页响应明确报告降级。
pub(super) struct Audit {
    path: PathBuf,
    journal: Option<Journal>,
    degraded: bool,
}

impl Audit {
    pub(super) fn new(root: &Path) -> Self {
        let path = root
            .canonicalize()
            .unwrap_or_else(|_| root.to_owned())
            .join(FILE);
        let mut audit = Self {
            path,
            journal: None,
            degraded: false,
        };
        if audit.path.try_exists().unwrap_or(true) {
            audit.connect();
        }
        audit
    }

    fn connect(&mut self) {
        match Journal::open(&self.path) {
            Ok(db) => self.journal = Some(db),
            Err(_) => self.fallback(),
        }
    }

    fn fallback(&mut self) {
        diagnostic(c"audit: persistence unavailable; using memory");
        self.degraded = true;
        self.journal = Journal::memory().ok();
    }

    pub(super) fn record(&mut self, events: &[Event<'_>]) {
        if self.journal.is_none() && !self.degraded {
            self.connect();
        }
        if let Some(journal) = &mut self.journal
            && journal.append(events).is_err()
            && !self.degraded
        {
            self.fallback();
            if let Some(memory) = &mut self.journal {
                let _ = memory.append(events);
            }
        }
    }

    pub(super) fn prune(&mut self) {
        if let Some(journal) = &mut self.journal
            && journal.prune().is_err()
            && !self.degraded
        {
            self.fallback();
        }
    }

    pub(super) fn read(&self, request: Value, legacy: bool) -> Result<Value> {
        let filter = if legacy {
            Filter::default()
        } else {
            Filter::parse(request)?
        };
        let mut rows = match &self.journal {
            Some(db) => db.rows(&filter, legacy)?,
            None if !self.degraded => Vec::new(),
            None => anyhow::bail!("Audit unavailable"),
        };
        if legacy {
            return Ok(Value::Array(rows));
        }
        let next = if rows.len() > PAGE {
            rows.truncate(PAGE);
            rows.last().map(|r| &r["id"])
        } else {
            None
        };
        Ok(json!({"rows":rows,"nextBefore":next,"degraded":self.degraded}))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn failed_batch_leaves_no_partial_audit_or_count() -> Result<()> {
        let mut journal = Journal::memory()?;
        journal
            .db
            .execute_batch("CREATE UNIQUE INDEX fail_on_duplicate ON events(connection)")?;
        let events = [
            Event::local("demo", "revoke_access", true),
            Event::local("demo", "revoke_access", true),
        ];
        assert!(journal.append(&events).is_err());
        assert_eq!(journal.count, 0);
        assert!(journal.rows(&Filter::default(), false)?.is_empty());
        Ok(())
    }

    #[test]
    fn uncertain_writes_are_not_failures_or_confirmed_transactions() {
        let mut event = Event::local("demo", "confirmed_sql", false);
        event.unknown = true;
        assert_eq!(event.outcome(), "unknown");
        assert_eq!(
            Event::local("demo", "transaction_unknown", false).outcome(),
            "unknown"
        );
        assert_eq!(
            Event::local("demo", "preview_transaction", false).outcome(),
            "failed"
        );
    }
}
