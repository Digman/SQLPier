use crate::{
    policy,
    profiler::{self, Probe, Report},
    store::{BinaryMark, CellFormat, Row, Store},
};
use anyhow::{Context, Result, bail, ensure};
use mysql::{Conn, LocalInfileHandler, Opts, OptsBuilder, Value, prelude::Queryable};
use rusqlite::{
    Connection,
    hooks::{AuthAction, AuthContext, Authorization},
    types::ValueRef,
};
use serde::{Deserialize, Serialize};
use std::{
    net::{TcpListener, TcpStream},
    process::{Child, Command, Stdio},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Profile {
    pub revision: u64,
    /// Optimistic lock for labels and lazy loading. Changes here never rekey
    /// a credential, invalidate a query lease or redirect an existing session.
    #[serde(rename = "viewRevision")]
    pub view_revision: u64,
    /// Authorization edits are independent of credentials and desktop leases.
    #[serde(rename = "accessRevision")]
    pub access_revision: u64,
    pub sqlite: String,
    pub id: String,
    pub name: String,
    pub host: String,
    pub port: u16,
    pub user: String,
    pub database: String,
    /// Optional ordered browser filter. The driver and MCP always receive a
    /// single default database. The list does not limit SQL privileges.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub databases: Vec<String>,
    pub tls: bool,
    pub ca: String,
    pub ssh: String,
    pub mode: String,
    pub environment: String,
    pub readonly: bool,
    pub mcp: bool,
    pub remember: bool,
}
impl Default for Profile {
    fn default() -> Self {
        Self {
            revision: 0,
            view_revision: 0,
            access_revision: 0,
            sqlite: String::new(),
            id: String::new(),
            name: String::new(),
            host: "127.0.0.1".into(),
            port: 3306,
            user: String::new(),
            database: String::new(),
            databases: Vec::new(),
            tls: false,
            ca: String::new(),
            ssh: String::new(),
            mode: "Auto".into(),
            environment: "Development".into(),
            readonly: false,
            mcp: false,
            remember: false,
        }
    }
}
impl Profile {
    pub fn demo() -> Self {
        Self {
            id: "demo".into(),
            name: "SQLPier · 示例".into(),
            database: "main".into(),
            host: "SQLite".into(),
            user: "local".into(),
            port: 0,
            readonly: false,
            tls: false,
            environment: "Local".into(),
            ..Self::default()
        }
    }
    pub fn check(&self) -> Result<()> {
        self.check_settings()?;
        ensure!(
            self.sqlite.is_empty() || std::path::Path::new(&self.sqlite).is_file(),
            "请选择现有 SQLite 文件"
        );
        Ok(())
    }
    // A temporarily unmounted SQLite volume must not prevent loading unrelated profiles.
    pub(crate) fn check_settings(&self) -> Result<()> {
        ensure!(
            matches!(
                self.environment.as_str(),
                "Local" | "Development" | "Testing" | "Staging" | "Production"
            ),
            "Invalid environment"
        );
        ensure!(
            !self.name.chars().any(char::is_control)
                && !self.user.contains('\0')
                && !self.database.contains('\0')
                && !self.ca.contains('\0'),
            "Invalid character"
        );
        ensure!(
            matches!(self.mode.as_str(), "Auto" | "Manual"),
            "未知加载模式"
        );
        ensure!(
            self.databases.is_empty()
                || (self.sqlite.is_empty()
                    && self.databases.first() == Some(&self.database)
                    && self
                        .databases
                        .iter()
                        .all(|db| !db.is_empty() && !db.contains('\0'))
                    && self
                        .databases
                        .iter()
                        .collect::<std::collections::HashSet<_>>()
                        .len()
                        == self.databases.len()),
            "数据库筛选列表无效"
        );
        if !self.sqlite.is_empty() {
            let path = std::path::Path::new(&self.sqlite);
            ensure!(
                !self.name.trim().is_empty() && path.is_absolute() && !self.sqlite.contains('\0'),
                "请选择现有 SQLite 文件"
            );
            ensure!(
                self.environment != "Production" || self.readonly,
                "生产库仅只读"
            );
            return Ok(());
        }
        ensure!(
            self.port > 0 && !self.user.trim().is_empty() && !self.name.trim().is_empty(),
            "请填写连接名、账号和端口"
        );
        ensure!(
            !self.host.is_empty()
                && self
                    .host
                    .bytes()
                    .all(|c| c.is_ascii_alphanumeric() || b".:-_".contains(&c)),
            "主机名格式错误"
        );
        ensure!(
            self.ssh
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"@._-".contains(&c))
                && !self.ssh.starts_with('-'),
            "SSH 使用 user@host 或已有别名"
        );
        ensure!(
            !self.tls || self.ssh.is_empty(),
            "当前版本支持直连 TLS 或 SSH 隧道，请勿同时使用"
        );
        ensure!(self.tls || self.ca.is_empty(), "CA 需要 TLS");
        ensure!(
            self.environment != "Production" || self.readonly,
            "生产连接须设置为只读"
        );
        Ok(())
    }
}

struct Tunnel(Child);
impl Drop for Tunnel {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}
impl Tunnel {
    fn open(p: &Profile) -> Result<(Self, u16)> {
        Self::launch(p, Command::new("/usr/bin/ssh"))
    }

    fn launch(p: &Profile, mut client: Command) -> Result<(Self, u16)> {
        let port = TcpListener::bind("127.0.0.1:0")?.local_addr()?.port();
        let host = if p.host.contains(':') {
            format!("[{}]", p.host)
        } else {
            p.host.clone()
        };
        let dest = format!("127.0.0.1:{port}:{host}:{}", p.port);
        let mut t = Self(
            client
                .args([
                    "-NT",
                    "-oBatchMode=yes",
                    "-oStrictHostKeyChecking=yes",
                    "-oExitOnForwardFailure=yes",
                    "-oControlMaster=no",
                    "-oControlPath=none",
                    "-oConnectTimeout=8",
                    "-L",
                    &dest,
                    "--",
                    &p.ssh,
                ])
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()?,
        );
        for _ in 0..100 {
            thread::sleep(Duration::from_millis(100));
            ensure!(
                t.0.try_wait()?.is_none(),
                "SSH 连接失败，请检查 SSH Agent、别名和已信任主机"
            );
            if TcpStream::connect(("127.0.0.1", port)).is_ok() {
                return Ok((t, port));
            }
        }
        bail!("SSH 隧道超时")
    }
}
pub(crate) type Identity = (String, u16, u64);

/// A proxy may omit or mask server variables. Only a complete identity can
/// authorize a second connection to cancel work or reuse a disk catalog.
fn identity(conn: &mut Conn) -> Result<Option<Identity>> {
    match conn.query_first_opt::<Identity, _>("SELECT @@hostname, @@port, @@server_id") {
        Ok(Some(Ok(id))) if !id.0.trim().is_empty() && id.1 != 0 => Ok(Some(id)),
        Ok(_) => {
            crate::service::diagnostic(c"mysql.identity: missing or incompatible fields");
            Ok(None)
        }
        // Unknown variable, unsupported statement, or access denied to this probe.
        Err(mysql::Error::MySqlError(e)) if matches!(e.code, 1193 | 1235 | 1227 | 1142) => {
            crate::service::diagnostic(c"mysql.identity: variable unavailable");
            Ok(None)
        }
        Err(e) => Err(e.into()),
    }
}

struct Server {
    identity: Option<Identity>,
    conn: Conn,
    opts: Opts,
    _tunnel: Option<Tunnel>,
    session_lost: bool,
    profile_read_only: bool,
    forced_read_only: bool,
}

impl Server {
    // Only a writable tab can alternate between background reads and
    // editor SQL. Leave server/user defaults alone unless we changed them.
    fn prepare_mode(&mut self, readonly: bool) -> Result<()> {
        if self.forced_read_only == readonly {
            return Ok(());
        }
        if readonly {
            if !self.profile_read_only {
                let modes = self.conn.query_opt::<(String, String), _>(
                    "SHOW SESSION VARIABLES WHERE Variable_name IN ('transaction_read_only','tx_read_only')",
                )?.into_iter().collect::<Result<Vec<_>, _>>()
                    .map_err(|_| anyhow::anyhow!("Cannot read session transaction mode"))?;
                ensure!(
                    !modes.is_empty()
                        && modes.iter().all(|(_, value)| {
                            value.eq_ignore_ascii_case("ON") || value.eq_ignore_ascii_case("OFF")
                        }),
                    "Cannot read session transaction mode"
                );
                if modes
                    .iter()
                    .any(|(_, value)| value.eq_ignore_ascii_case("ON"))
                {
                    return Ok(());
                }
            }
            self.conn.query_drop("SET SESSION TRANSACTION READ ONLY")?;
        } else {
            ensure!(!self.profile_read_only, "Read-only connection");
            self.conn.query_drop("SET SESSION TRANSACTION READ WRITE")?;
        }
        self.forced_read_only = readonly;
        Ok(())
    }
}

enum Backend {
    My(Box<Server>),
    Sample(Connection),
}
pub struct Link(Backend);

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum LinkUse {
    /// Login tests and synchronous desktop reads have no second connection.
    OneShot,
    /// Interactive queries and catalog scans support remote cancellation.
    Session,
    /// MCP reads additionally require the restricted SQLite access mode.
    Mcp,
}

pub struct Job {
    pub store: Mutex<Store>,
    pub cancel: Arc<AtomicBool>,
    active: Mutex<Option<(Opts, u32, Option<Identity>)>>,
    pub profile: String,
    pub session: String,
}
struct ActiveQuery<'a>(&'a Job);
impl Drop for ActiveQuery<'_> {
    fn drop(&mut self) {
        *self.0.active.lock().unwrap() = None;
    }
}

impl Job {
    pub fn new(profile: String, session: String, limit: usize) -> Result<Arc<Self>> {
        Ok(Arc::new(Self {
            store: Mutex::new(Store::new(limit)?),
            cancel: Arc::new(AtomicBool::new(false)),
            active: Mutex::new(None),
            profile,
            session,
        }))
    }
    pub fn stop(&self) -> Result<()> {
        self.stop_with(|opts, id, expected| {
            let mut ctl = Conn::new(opts.clone()).context("取消请求未送达")?;
            ensure!(
                identity(&mut ctl)?.as_ref() == Some(expected),
                "Database identity mismatch, cancellation not confirmed"
            );
            ctl.query_drop(format!("KILL QUERY {id}"))
                .context("服务器未确认取消")
        })
    }

    fn stop_with(&self, send: impl FnOnce(&Opts, u32, &Identity) -> Result<()>) -> Result<()> {
        self.cancel.store(true, Ordering::Release);
        let guard = self.active.lock().unwrap();
        let Some((opts, id, expected)) = &*guard else {
            return Ok(());
        };
        let expected = expected
            .as_ref()
            .context("服务器标识不完整，未发送远程取消请求")?;
        // Keep the query pinned until cancellation returns. Catch driver failure
        // inside the lock so a failed control connection cannot poison it.
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| send(opts, *id, expected)))
            .map_err(|_| anyhow::anyhow!("服务器未确认取消"))?
    }

    fn activate(&self, server: &Server) -> ActiveQuery<'_> {
        *self.active.lock().unwrap() = Some((
            server.opts.clone(),
            server.conn.connection_id(),
            server.identity.clone(),
        ));
        ActiveQuery(self)
    }

    pub fn done(&self, err: Option<String>) {
        let mut s = self.store.lock().unwrap();
        s.finished = true;
        s.elapsed = s.started.elapsed().as_millis();
        s.error = err.map(|message| {
            if s.discard_unpublished().is_err() {
                format!("{message} (temporary file cleanup failed)")
            } else {
                message
            }
        });
        s.touched = Instant::now();
    }
}
enum CellKind {
    Text,
    MysqlBinary,
    SqliteBlob,
}
struct Batch<'a> {
    job: &'a Job,
    rows: Vec<Row>,
    binary: Vec<BinaryMark>,
    sqlite_types: Vec<String>,
    size: usize,
    inline_limit: usize,
    last: Instant,
}
impl Batch<'_> {
    fn begin(&mut self, columns: Vec<String>, affected: u64) -> Result<()> {
        let mut store = self.job.store.lock().unwrap();
        self.inline_limit = store.inline_limit(columns.len());
        store.begin(columns, affected)
    }

    fn cell(&mut self, col: usize, data: &[u8], kind: CellKind) -> Result<String> {
        use base64::Engine;
        if data.len() >= self.inline_limit {
            ensure!(
                !self.job.cancel.load(Ordering::Acquire),
                "已请求停止，写入结果须回读"
            );
            let format = match kind {
                CellKind::SqliteBlob | CellKind::MysqlBinary => CellFormat::Binary,
                CellKind::Text if data.contains(&0) || std::str::from_utf8(data).is_err() => {
                    CellFormat::EncodedText
                }
                CellKind::Text => CellFormat::Text,
            };
            self.job
                .store
                .lock()
                .unwrap()
                .stage_cell(self.rows.len(), col, data, format)?;
            self.size += 64;
            return Ok(String::new());
        }
        if !matches!(kind, CellKind::SqliteBlob)
            && !data.contains(&0)
            && let Ok(s) = std::str::from_utf8(data)
        {
            // Legacy callers see UTF-8 MySQL bytes as text. Encode only for typed pages.
            if matches!(kind, CellKind::MysqlBinary) {
                self.binary.push((self.rows.len(), col, true));
            }
            return Ok(s.to_owned());
        }
        self.binary.push((self.rows.len(), col, false));
        Ok(format!(
            "base64:{}",
            base64::engine::general_purpose::STANDARD.encode(data)
        ))
    }
    fn add(&mut self, row: Row) -> Result<()> {
        ensure!(
            !self.job.cancel.load(Ordering::Acquire),
            "已请求停止，写入结果须回读"
        );
        let n = row.iter().flatten().map(|s| s.len()).sum::<usize>();
        ensure!(n <= 4 << 20, "行超过 4 MiB，请使用投影或 SUBSTRING 查询");
        self.size += n;
        self.rows.push(row);
        if self.rows.len() >= 250
            || self.size >= 256 * 1024
            || self.last.elapsed().as_millis() >= 100
        {
            self.flush()?
        }
        Ok(())
    }
    fn flush(&mut self) -> Result<()> {
        self.size = 0;
        self.last = Instant::now();
        self.job.store.lock().unwrap().push_marked(
            std::mem::take(&mut self.rows),
            std::mem::take(&mut self.binary),
            std::mem::take(&mut self.sqlite_types),
        )
    }
}
fn binary_column(column: &mysql::Column) -> bool {
    use mysql::consts::ColumnType::*;
    let data_type = column.column_type();
    matches!(
        data_type,
        MYSQL_TYPE_BIT | MYSQL_TYPE_GEOMETRY | MYSQL_TYPE_VECTOR
    ) || (column.character_set() == 63
        && (data_type.is_character_type()
            || matches!(
                data_type,
                MYSQL_TYPE_TINY_BLOB | MYSQL_TYPE_MEDIUM_BLOB | MYSQL_TYPE_LONG_BLOB
            )))
}
impl Link {
    /// Run only the fixed desktop catalog statements on a dedicated read-only
    /// connection. Cancellation uses the same verified server as a query job.
    pub(crate) fn catalog<T>(
        &mut self,
        job: &Job,
        read: impl FnOnce(&mut Conn, Option<&Identity>) -> Result<T>,
    ) -> Result<T> {
        let Backend::My(server) = &mut self.0 else {
            bail!("Invalid catalog engine")
        };
        ensure!(server.profile_read_only, "Invalid catalog connection");
        server.prepare_mode(true)?;
        let _active = job.activate(server);
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        read(&mut server.conn, server.identity.as_ref())
    }

    /// Detect an earlier USE or mismatched tab context before dispatching user SQL.
    /// Return whether the session was in manual commit mode before dispatch.
    /// This is a hint for closing the tab, not an active transaction indicator.
    pub fn check_database(&mut self, expected: &str) -> Result<bool> {
        if let Backend::My(server) = &mut self.0 {
            ensure!(!server.session_lost, "Session lost. Open a new query tab.");
            let (actual, autocommit): (Option<String>, u8) = server
                .conn
                .query_first_opt("SELECT DATABASE(), @@SESSION.autocommit")?
                .context("Missing session information")?
                .map_err(|_| anyhow::anyhow!("Invalid session information"))?;
            ensure!(
                actual.unwrap_or_default() == expected,
                "Database changed. Verify the current database and open a new tab."
            );
            return Ok(autocommit == 0);
        }
        Ok(false)
    }

    fn protect_sqlite(conn: &mut Connection, mcp: bool) -> Result<()> {
        conn.authorizer(Some(move |a: AuthContext<'_>| match a.action {
            AuthAction::Pragma {
                pragma_name: "table_info" | "index_list" | "foreign_key_list" | "index_info",
                ..
            } => Authorization::Allow,
            AuthAction::Pragma {
                pragma_name: "table_xinfo",
                ..
            } if !mcp => Authorization::Allow,
            AuthAction::Read { table_name, .. }
                if mcp && table_name.eq_ignore_ascii_case("pragma_table_xinfo") =>
            {
                Authorization::Deny
            }
            AuthAction::Attach { .. } | AuthAction::Detach { .. } | AuthAction::Pragma { .. } => {
                Authorization::Deny
            }
            _ => Authorization::Allow,
        }))?;
        Ok(())
    }

    pub(crate) fn open(p: &Profile, pass: String, usage: LinkUse) -> Result<Self> {
        let mcp = usage == LinkUse::Mcp;
        if !p.sqlite.is_empty() {
            p.check()?;
            use rusqlite::OpenFlags;
            let mode = if p.readonly {
                OpenFlags::SQLITE_OPEN_READ_ONLY
            } else {
                OpenFlags::SQLITE_OPEN_READ_WRITE
            };
            let flags = mode | OpenFlags::SQLITE_OPEN_NO_MUTEX;
            let flags = if mcp {
                flags | OpenFlags::SQLITE_OPEN_NOFOLLOW
            } else {
                flags
            };
            let mut conn = Connection::open_with_flags(&p.sqlite, flags)?;
            conn.execute_batch("PRAGMA trusted_schema=OFF;PRAGMA foreign_keys=ON;")?;
            conn.query_row("SELECT count(*) FROM sqlite_schema", [], |row| {
                row.get::<_, i64>(0)
            })?;
            Self::protect_sqlite(&mut conn, mcp)?;
            return Ok(Self(Backend::Sample(conn)));
        }
        if p.id == "demo" {
            let mut conn = Connection::open_in_memory()?;
            conn.execute_batch(r#"CREATE TABLE orders(id INTEGER PRIMARY KEY, customer TEXT, region TEXT, amount REAL, status TEXT, details TEXT);
        CREATE TABLE customers(id INTEGER PRIMARY KEY, name TEXT, city TEXT);
        INSERT INTO customers VALUES(1,'林晓','香港'),(2,'Mira','Seattle'),(3,'Theo','Berlin'),(4,'陈宁','上海');
        WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1250)
        INSERT INTO orders SELECT 10240+x,name,city,round((x*73%91000)/100.0,2),CASE x%4 WHEN 1 THEN 'Pending' WHEN 2 THEN 'Refunded' ELSE 'Paid' END, '{"source":"store","verified":true}' FROM n JOIN customers ON customers.id=1+(x-1)%4;
        CREATE VIEW sales AS SELECT region,count(*) AS orders,round(sum(amount),2) AS revenue FROM orders GROUP BY region;"#)?;
            Self::protect_sqlite(&mut conn, mcp)?;
            return Ok(Self(Backend::Sample(conn)));
        }
        p.check()?;
        // Keep a failing driver initialization local to this connection, including
        // callers running outside the RPC thread (new tabs and catalog scans).
        std::panic::catch_unwind(|| Self::open_mysql(p, pass, usage))
            .map_err(|_| anyhow::anyhow!("MySQL 驱动初始化异常"))?
    }

    fn open_mysql(p: &Profile, pass: String, usage: LinkUse) -> Result<Self> {
        let (host, port, tunnel) = if p.ssh.is_empty() {
            (p.host.clone(), p.port, None)
        } else {
            let (t, n) = Tunnel::open(p)?;
            ("127.0.0.1".into(), n, Some(t))
        };
        let mut b = OptsBuilder::new()
            .ip_or_hostname(Some(host))
            .tcp_port(port)
            .user(Some(&p.user))
            .pass(Some(pass))
            .prefer_socket(false)
            .tcp_connect_timeout(Some(Duration::from_secs(8)))
            .read_timeout(Some(Duration::from_secs(120)))
            .write_timeout(Some(Duration::from_secs(30)))
            .local_infile_handler(Some(LocalInfileHandler::new(|_, _| {
                Err(std::io::Error::other("LOCAL INFILE disabled"))
            })));
        if !p.database.is_empty() {
            b = b.db_name(Some(&p.database))
        }
        if p.tls {
            let mut ssl = mysql::SslOpts::default();
            if !p.ca.is_empty() {
                ssl = ssl.with_root_cert_path(Some(std::path::PathBuf::from(&p.ca)))
            }
            b = b.ssl_opts(Some(ssl))
        }
        let opts: Opts = b.into();
        let mut conn = Conn::new(opts.clone()).context("连接失败")?;
        conn.query_drop("SET NAMES utf8mb4")?;
        Ok(Self(Backend::My(Box::new(Server {
            identity: if usage == LinkUse::OneShot {
                None
            } else {
                identity(&mut conn)?
            },
            conn,
            opts,
            _tunnel: tunnel,
            session_lost: false,
            profile_read_only: p.readonly,
            forced_read_only: false,
        }))))
    }
    /// The caller owns the tab's session exclusively. Never replay a failed statement.
    /// Diagnostics are allowed only for one checked, read-only SELECT on a
    /// persistent desktop connection. A diagnostic failure is not a SQL failure.
    pub fn execute(&mut self, sql: &str, readonly: bool, job: &Job, collect: bool) -> Result<()> {
        ensure!(
            !sql.trim().is_empty() && sql.len() <= 8 << 20,
            "SQL 为空或超过 8 MiB"
        );
        let sql = if readonly {
            policy::desktop_read(sql, matches!(self.0, Backend::Sample(_)))?
        } else {
            sql
        };
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        let mut batch = Batch {
            job,
            rows: vec![],
            binary: vec![],
            sqlite_types: vec![],
            size: 0,
            inline_limit: usize::MAX,
            last: Instant::now(),
        };
        // For an interactive run a failed profiler eligibility check only
        // suppresses diagnostics. Never change or replay the user's statement.
        let collect = collect
            && profiler::select(sql)
            && (readonly
                || policy::desktop_read(sql, matches!(self.0, Backend::Sample(_))).is_ok());
        match &mut self.0 {
            Backend::My(server) => {
                ensure!(!server.session_lost, "Session lost. Open a new query tab.");
                server.prepare_mode(readonly)?;
                let _active = job.activate(server);
                {
                    ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
                    let probe = collect
                        .then(|| Probe::before(&mut server.conn))
                        .transpose()
                        .map_err(|_| {
                            server.session_lost = true;
                            job.store.lock().unwrap().session_lost = true;
                            anyhow::anyhow!("Session lost before execution. Open a new query tab.")
                        })?;
                    ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
                    let mut report = collect.then(|| Report::start("mysql"));
                    let mut res = server.conn.query_iter(sql)?;
                    while let Some(mut set) = res.iter() {
                        let binary: Vec<bool> =
                            set.columns().as_ref().iter().map(binary_column).collect();
                        let names = set
                            .columns()
                            .as_ref()
                            .iter()
                            .map(|c| c.name_str().into_owned())
                            .collect();
                        batch.begin(names, set.affected_rows())?;
                        for row in &mut set {
                            let row = row?;
                            if let Some(stats) = report.as_mut() {
                                stats.first_row();
                            }
                            let row = row
                                .unwrap()
                                .into_iter()
                                .enumerate()
                                .map(|(column, v)| {
                                    Ok(match v {
                                        Value::NULL => None,
                                        Value::Bytes(v) => Some(batch.cell(
                                            column,
                                            &v,
                                            if binary[column] {
                                                CellKind::MysqlBinary
                                            } else {
                                                CellKind::Text
                                            },
                                        )?),
                                        v => Some(v.as_sql(false)),
                                    })
                                })
                                .collect::<Result<_>>()?;
                            batch.add(row)?;
                        }
                        batch.flush()?;
                    }
                    drop(res);
                    if let (Some(probe), Some(mut report)) = (probe, report) {
                        server.session_lost = report
                            .mysql(&mut server.conn, sql, probe, &job.cancel)
                            .is_err();
                        let mut cache = job.store.lock().unwrap();
                        cache.session_lost = server.session_lost;
                        cache.analysis = Some(report);
                    }
                }
            }
            Backend::Sample(c) => {
                let cancel = job.cancel.clone();
                c.progress_handler(1000, Some(move || cancel.load(Ordering::Acquire)))?;
                use rusqlite::fallible_iterator::FallibleIterator;
                let mut report = collect.then(|| Report::start("sqlite"));
                let mut statements = rusqlite::Batch::new(c, sql);
                let mut i = 0;
                loop {
                    ensure!(
                        !job.cancel.load(Ordering::Acquire),
                        "已停止，之前已执行 {i} 条"
                    );
                    let Some(mut stmt) = statements.next()? else {
                        break;
                    };
                    ensure!(i < 128, "需要 1 至 128 条语句");
                    i += 1;
                    ensure!(!readonly || stmt.readonly(), "SQLite 连接只读");
                    let n = stmt.column_count();
                    let names = stmt.column_names().map(String::from).collect();
                    if n == 0 {
                        ensure!(
                            !job.cancel.load(Ordering::Acquire),
                            "已停止，之前已执行 {i} 条"
                        );
                        let affected = stmt.execute([])?;
                        job.store.lock().unwrap().begin(names, affected as u64)?;
                        continue;
                    }
                    batch.begin(names, 0)?;
                    let mut result = stmt.query([])?;
                    while let Some(row) = result.next()? {
                        if let Some(stats) = report.as_mut() {
                            stats.first_row();
                        }
                        let mut values = Vec::with_capacity(n);
                        let mut types = String::with_capacity(n);
                        for col in 0..n {
                            let value = row.get_ref(col)?;
                            types.push(match value {
                                ValueRef::Null => 'n',
                                ValueRef::Integer(_) => 'i',
                                ValueRef::Real(_) => 'r',
                                ValueRef::Text(_) => 't',
                                ValueRef::Blob(_) => 'b',
                            });
                            values.push(match value {
                                ValueRef::Null => None,
                                ValueRef::Real(x) => Some(x.to_string()),
                                ValueRef::Integer(x) => Some(x.to_string()),
                                ValueRef::Text(data) => {
                                    Some(batch.cell(col, data, CellKind::Text)?)
                                }
                                ValueRef::Blob(data) => {
                                    Some(batch.cell(col, data, CellKind::SqliteBlob)?)
                                }
                            })
                        }
                        batch.sqlite_types.push(types);
                        batch.add(values)?;
                    }
                    batch.flush()?;
                    drop(result);
                    if let Some(mut stats) = report.take() {
                        stats.sqlite(&stmt, c, sql, &job.cancel);
                        job.store.lock().unwrap().analysis = Some(stats);
                        // The read policy admits exactly one statement for this
                        // branch. A late cancel belongs to the diagnostics only.
                        break;
                    }
                }
                job.store.lock().unwrap().transaction_active = Some(!c.is_autocommit());
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod binary_tests {
    use super::*;
    use mysql::consts::ColumnType::*;
    use serde_json::json;

    #[test]
    fn cancelled_job_can_finish_after_control_driver_failure() -> Result<()> {
        let job = Job::new("probe".into(), "tab".into(), 1)?;
        *job.active.lock().unwrap() = Some((Opts::default(), 8, Some(("fixture".into(), 3306, 3))));
        let active = ActiveQuery(&job);
        let failure = job.stop_with(|_, _, _| panic!("control connection failed"));
        assert_eq!(failure.unwrap_err().to_string(), "服务器未确认取消");
        drop(active);
        assert!(job.active.lock().unwrap().is_none());
        assert!(job.cancel.load(Ordering::Acquire));
        job.done(Some("已停止".into()));
        assert!(job.store.lock().unwrap().finished);
        Ok(())
    }

    #[test]
    fn sqlite_generated_columns_obey_client_access() -> Result<()> {
        let mut db = Connection::open_in_memory()?;
        db.execute_batch("CREATE TABLE t(x INT, y INT AS (x+1), z INT AS (x+2) STORED)")?;
        Link::protect_sqlite(&mut db, false)?;
        let q = "SELECT count(*) FROM pragma_table_xinfo('t') WHERE hidden IN (2,3)";
        assert_eq!(db.query_row(q, [], |r| r.get::<_, i64>(0))?, 2);
        Link::protect_sqlite(&mut db, true)?;
        assert!(db.query_row(q, [], |_| Ok(())).is_err());
        assert!(
            db.query_row(
                "SELECT name FROM pragma_table_xinfo WHERE arg='t'",
                [],
                |_| Ok(())
            )
            .is_err()
        );
        assert_eq!(
            db.query_row("SELECT name FROM pragma_table_info('t')", [], |r| r
                .get::<_, String>(0))?,
            "x"
        );
        Ok(())
    }
    #[test]
    fn distinguish_text_and_binary_metadata() {
        for (kind, charset, expected) in [
            (MYSQL_TYPE_BLOB, 63, true),
            (MYSQL_TYPE_LONG_BLOB, 63, true),
            (MYSQL_TYPE_VAR_STRING, 63, true),
            (MYSQL_TYPE_STRING, 63, true),
            (MYSQL_TYPE_BIT, 63, true),
            (MYSQL_TYPE_GEOMETRY, 63, true),
            (MYSQL_TYPE_VAR_STRING, 45, false),
            (MYSQL_TYPE_BLOB, 45, false),
            (MYSQL_TYPE_LONG, 63, false),
            (MYSQL_TYPE_NEWDECIMAL, 63, false),
            (MYSQL_TYPE_JSON, 63, false),
            (MYSQL_TYPE_TIMESTAMP, 63, false),
        ] {
            assert_eq!(
                binary_column(&mysql::Column::new(kind).with_character_set(charset)),
                expected
            );
        }
    }

    #[test]
    fn deferred_mysql_bytes_keep_their_column_type() -> Result<()> {
        let job = Job::new("test".into(), "binary".into(), 100_000)?;
        job.store.lock().unwrap().enable_deferred()?;
        let mut batch = Batch {
            job: &job,
            rows: vec![],
            binary: vec![],
            sqlite_types: vec![],
            size: 0,
            inline_limit: usize::MAX,
            last: Instant::now(),
        };
        batch.begin(vec!["bin".into(), "text".into(), "encoded".into()], 0)?;
        let data = vec![b'A'; 128 << 10];
        let row = vec![
            Some(batch.cell(0, &data, CellKind::MysqlBinary)?),
            Some(batch.cell(1, &data, CellKind::Text)?),
            Some(batch.cell(2, &vec![0xff; data.len()], CellKind::Text)?),
        ];
        batch.add(row)?;
        batch.flush()?;
        let page = job.store.lock().unwrap().read_page(0, 0, true)?;
        assert_eq!(page["binaryCells"], json!([]));
        for (col, kind) in ["binary", "text", "encodedText"].iter().enumerate() {
            assert_eq!(page["deferredCells"][col]["kind"], *kind);
        }
        Ok(())
    }
    #[test]
    fn typed_pages_preserve_legacy_readers() -> Result<()> {
        let job = Job::new("test".into(), "binary".into(), 1)?;
        job.store.lock().unwrap().begin(
            vec!["bin".into(), "text".into(), "blob".into(), "bits".into()],
            0,
        )?;
        let mut batch = Batch {
            job: &job,
            rows: vec![],
            binary: vec![],
            sqlite_types: vec![],
            size: 0,
            inline_limit: usize::MAX,
            last: Instant::now(),
        };
        let values = vec![
            Some(batch.cell(0, b"A", CellKind::MysqlBinary)?),
            Some(batch.cell(1, b"base64:QQ==", CellKind::Text)?),
            Some(batch.cell(2, b"A", CellKind::SqliteBlob)?),
            Some(batch.cell(3, &[0xff], CellKind::MysqlBinary)?),
        ];
        batch.add(values)?;
        let extra = batch.cell(0, b"B", CellKind::MysqlBinary)?;
        batch.add(vec![Some(extra), None, None, None])?;
        batch.flush()?;
        let mut store = job.store.lock().unwrap();
        let original = json!([["A", "base64:QQ==", "base64:QQ==", "base64:/w=="]]);
        assert_eq!(store.page(0, 0)?["rows"], original);
        let t = store.read_page(0, 0, true)?;
        assert_eq!(t["binaryCells"], json!([[0, 0], [0, 2], [0, 3]]));
        assert_eq!(
            t["rows"],
            json!([["base64:QQ==", "base64:QQ==", "base64:QQ==", "base64:/w=="]])
        );
        assert_eq!(store.window(0, 0, 4)?["rows"], original);
        assert_eq!(store.all()?["rows"], original);
        Ok(())
    }
}

#[cfg(test)]
mod tunnel_tests {
    use super::*;
    use std::{env, io::Read, path::PathBuf};

    // Invoked by tests/ssh. Never read the login user's agents, keys or config.
    #[test]
    #[ignore = "needs the isolated loopback peer in tests/ssh"]
    fn isolated_forward() -> Result<()> {
        let temp = PathBuf::from(env::var("SQLPIER_TEST_SSH_HOME")?);
        let port = env::var("SQLPIER_TEST_SSH_PORT")?.parse::<u16>()?;
        ensure!(port > 1023 && temp.is_absolute(), "Invalid test peer");
        let open = |file: &str, key: &str| {
            let mut client = Command::new("/usr/bin/ssh");
            client
                .current_dir(&temp)
                .env_remove("SSH_AUTH_SOCK")
                .env_remove("SSH_ASKPASS")
                .args([
                    "-F",
                    "none",
                    "-oGlobalKnownHostsFile=/dev/null",
                    "-oIdentitiesOnly=yes",
                    "-oIdentityAgent=none",
                    "-oForwardAgent=no",
                    "-oUpdateHostKeys=no",
                    "-oPreferredAuthentications=publickey",
                    "-i",
                    key,
                    "-p",
                    &port.to_string(),
                    &format!("-oUserKnownHostsFile={file}"),
                ]);
            let profile = Profile {
                host: "db.fixture.invalid".into(),
                ssh: "fixture@127.0.0.1".into(),
                tls: false,
                ..Default::default()
            };
            Tunnel::launch(&profile, client)
        };
        for (hosts, identity) in [
            ("empty", "test_key"),
            ("mismatch", "test_key"),
            ("trusted", "other_key"),
        ] {
            ensure!(
                open(hosts, identity).is_err(),
                "Untrusted SSH pair accepted"
            );
        }
        let (client, local) = open("trusted", "test_key")?;
        let mut reader = TcpStream::connect(("127.0.0.1", local))?;
        reader.set_read_timeout(Some(Duration::from_secs(5)))?;
        let mut data = [0; 7];
        reader.read_exact(&mut data)?;
        assert_eq!(&data, b"fixture");
        drop(reader);
        drop(client);
        let _released = TcpListener::bind(("127.0.0.1", local))?;
        Ok(())
    }
}
