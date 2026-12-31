pub(crate) mod copy;
mod field_upload;
pub(crate) use field_upload::FieldUpload;
mod mcp_admin;
pub(crate) use mcp_admin::Statement;
mod mcp_transaction;
mod mcp_write;
pub(crate) use mcp_transaction::{TransactionItem, WriteRequest};

pub(crate) fn ident(name: &str) -> String {
    format!("`{}`", name.replace('`', "``"))
}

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
        Arc, Condvar, Mutex, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::{Duration, Instant},
};

/// 桌面授权按权限递增排序。只有显式授予 Write 才能执行写入 SQL。
#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum McpScope {
    Off,
    Schema,
    Sample,
    Read,
    Write,
}

/// 运维操作独立授权，修改基础访问级别时一起撤销。
#[derive(Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(crate) struct McpOperations {
    pub process_list: bool,
    pub kill_query: bool,
    pub export_results: bool,
}

impl McpOperations {
    pub fn empty(&self) -> bool {
        *self == Self::default()
    }
}

/// 私有快照中 mcp=true 仅表示可读。写权限单独存放，让旧后台仍能打开收藏并按未共享处理。
#[derive(Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub(crate) struct McpGrant {
    mcp: bool,
    #[serde(rename = "mcpScope", skip_serializing_if = "Option::is_none")]
    level: Option<McpScope>,
    #[serde(rename = "mcpSqlWrite", skip_serializing_if = "std::ops::Not::not")]
    sql_write: bool,
    #[serde(rename = "mcpOperations", skip_serializing_if = "McpOperations::empty")]
    pub(crate) operations: McpOperations,
}

impl McpGrant {
    pub(crate) fn scope(&self) -> McpScope {
        match (self.level, self.mcp, self.sql_write) {
            (None, false, true) => McpScope::Write,
            (Some(level), _, false) => level,
            (None, true, false) => McpScope::Read,
            _ => McpScope::Off,
        }
    }

    pub(crate) fn enabled(&self) -> bool {
        self.scope() != McpScope::Off
    }
}

impl From<McpScope> for McpGrant {
    fn from(scope: McpScope) -> Self {
        Self {
            mcp: scope == McpScope::Read,
            level: matches!(scope, McpScope::Schema | McpScope::Sample).then_some(scope),
            sql_write: scope == McpScope::Write,
            operations: McpOperations::default(),
        }
    }
}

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
    #[serde(flatten)]
    pub(crate) mcp: McpGrant,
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
            mcp: McpGrant::default(),
            remember: false,
        }
    }
}
impl Profile {
    pub(crate) const DEMO_WORKSPACE: &str = "workspace:demo:";

    fn is_demo(&self) -> bool {
        self.id == "demo" || self.id.starts_with(Self::DEMO_WORKSPACE)
    }

    /// The built-in demo uses an in-memory SQLite database without a file path.
    pub(crate) fn is_sqlite(&self) -> bool {
        self.is_demo() || !self.sqlite.is_empty()
    }

    pub(crate) fn allows_mcp_writes(&self) -> bool {
        !self.readonly && !self.is_demo()
    }

    pub(crate) fn mcp_writable(&self) -> bool {
        self.allows_mcp_writes() && self.mcp.scope() == McpScope::Write
    }

    // ':' is excluded from persistent connection and folder identifiers.
    pub(crate) fn is_live(&self) -> bool {
        self.id.contains(':')
    }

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
        Ok(())
    }
}

pub(crate) const CONTROL_TIMEOUT: Duration = Duration::from_secs(3);

/// 上一条查询的清理成本。下一条请求可能只等了其中一部分。
#[derive(Default)]
pub(crate) struct McpResetTiming {
    pub command: Duration,
    pub restore: Duration,
}

/// 仅用于备用登录与桌面恢复。取消可中断握手后的固定探测，绝不关闭已经交给用户的连接。
#[derive(Default)]
pub(crate) struct PendingLogin {
    cancelled: AtomicBool,
    socket: OnceLock<TcpStream>,
}

impl PendingLogin {
    pub(crate) fn cancel(&self) {
        self.cancelled.store(true, Ordering::Release);
        if let Some(socket) = self.socket.get() {
            let _ = socket.shutdown(std::net::Shutdown::Both);
        }
    }

    fn check(&self) -> Result<()> {
        ensure!(!self.cancelled.load(Ordering::Acquire), "Login cancelled");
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
    fn launch(
        p: &Profile,
        mut client: Command,
        opening: Option<&PendingLogin>,
    ) -> Result<(Self, u16)> {
        if let Some(opening) = opening {
            opening.check()?;
        }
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
            if let Some(opening) = opening {
                opening.check()?;
            }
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

// 代理可能同时隐藏主机和端口。此时只可继续使用原套接字，不能据服务器编号
// 判定另一条连接指向相同实例，也不能拿它关联磁盘目录。
#[derive(PartialEq, Eq)]
enum ServerIdentity {
    Verified(Identity),
    HiddenAddress(u64),
    Unavailable,
}

type ProbeRow = (Option<String>, Option<u16>, u64);

impl ServerIdentity {
    fn from_probe(row: ProbeRow) -> Self {
        match row {
            (Some(host), Some(port), id) if !host.trim().is_empty() && port != 0 => {
                Self::Verified((host, port, id))
            }
            (None, None, id) if id > 0 => Self::HiddenAddress(id),
            _ => Self::Unavailable,
        }
    }

    // 代理可以隐藏身份字段，但不能让身份解析失败掩盖选库错误。
    fn from_mcp_probe(row: mysql::Row, expected: Option<&str>) -> Result<Self> {
        ensure!(
            row.len() == 4 && row.as_ref(0) == Some(&mysql::Value::from(expected)),
            "MCP database unavailable"
        );
        Ok(mysql::from_row_opt::<(mysql::Value, _, _, _)>(row)
            .map_or(Self::Unavailable, |(_, host, port, id)| {
                Self::from_probe((host, port, id))
            }))
    }

    fn verified(&self) -> Option<&Identity> {
        match self {
            Self::Verified(id) => Some(id),
            _ => None,
        }
    }
}

fn probe_row<T: mysql::prelude::FromRow>(conn: &mut Conn, sql: &str) -> mysql::Result<Option<T>> {
    let row = single_probe_row(conn.query_iter(sql)?)?;
    Ok(row.and_then(|row| mysql::from_row_opt(row).ok()))
}

/// 固定探测只信任一个完整结果集的一行。首行后仍可能收到 ERR，不能依赖驱动 Drop。
fn single_probe_row(
    mut result: mysql::QueryResult<'_, '_, '_, mysql::Text>,
) -> mysql::Result<Option<mysql::Row>> {
    let row = result.next().transpose()?;
    if result.next().transpose()?.is_some() || result.iter().is_some() {
        return Ok(None);
    }
    Ok(row)
}

/// 只认直接的全局或整库授权。角色、单表权限、部分撤销和未知格式不能证明元数据完整。
/// 只比较权限和作用域，不记录或返回授权文本。
pub(crate) fn schema_grant(conn: &mut Conn, database: &str, privilege: &str) -> Result<bool> {
    let scope = format!("{}.*", ident(database));
    // GRANT 的库级作用域可以把 _ 和 % 转义成字面值；不对其他库名做通配匹配。
    let escaped = scope.replace('_', r"\_").replace('%', r"\%");
    let mut allowed = false;
    for row in conn.query_iter("SHOW GRANTS")? {
        let row = row?;
        let Some(mysql::Value::Bytes(bytes)) = row.as_ref(0) else {
            return Ok(false);
        };
        let Ok(grant) = std::str::from_utf8(bytes) else {
            return Ok(false);
        };
        if grant.starts_with("REVOKE ") {
            return Ok(false);
        }
        let Some((privileges, target)) = grant
            .strip_prefix("GRANT ")
            .and_then(|g| g.split_once(" ON "))
        else {
            continue;
        };
        let Some((target, _)) = target.split_once(" TO ") else {
            continue;
        };
        if (target == "*.*" || target == scope || target == escaped)
            && privileges
                .split(", ")
                .any(|v| v == privilege || v == "ALL PRIVILEGES")
        {
            allowed = true;
        }
    }
    Ok(allowed)
}

fn identity_restricted(code: u16) -> bool {
    // Unknown variable, unsupported statement, or access denied to this probe.
    matches!(code, 1193 | 1235 | 1227 | 1142)
}

fn identity(conn: &mut Conn) -> Result<ServerIdentity> {
    match probe_row(conn, "SELECT @@hostname, @@port, @@server_id") {
        Ok(Some(row)) => Ok(ServerIdentity::from_probe(row)),
        Ok(_) => {
            crate::service::diagnostic(c"mysql.identity: missing or incompatible fields");
            Ok(ServerIdentity::Unavailable)
        }
        Err(mysql::Error::MySqlError(e)) if identity_restricted(e.code) => {
            crate::service::diagnostic(c"mysql.identity: variable unavailable");
            Ok(ServerIdentity::Unavailable)
        }
        Err(e) => Err(e.into()),
    }
}

// 只有首次预检能记录原认证账号。一旦执行过状态不明的命令，后续 SELECT
// 不能证明临时表、变量或锁已清除，因此不再自动更换物理连接。
enum Recovery {
    FirstCheck,
    Reads(String),
    Pinned,
}

struct Server {
    identity: ServerIdentity,
    conn: Conn,
    opts: Opts,
    _tunnel: Option<Tunnel>,
    session_lost: bool,
    profile_read_only: bool,
    forced_read_only: bool,
    pending_transaction: bool,
    recovery: Recovery,
    ping_failed: bool,
    /// 仅当最后下发的是用户命令时，下一条语句才能读取它的会话诊断。
    diagnostics_ready: bool,
}

impl Server {
    // 账户仅用于恢复，不能成为首次连接的必要条件。
    fn session_info(&mut self, account: bool) -> Result<(String, u8, Option<String>)> {
        let info: Option<(Option<String>, u8, Option<String>)> = if account {
            probe_row(
                &mut self.conn,
                "SELECT DATABASE(), @@SESSION.autocommit, CURRENT_USER()",
            )?
        } else {
            probe_row(&mut self.conn, "SELECT DATABASE(), @@SESSION.autocommit")?
                .map(|(db, auto)| (db, auto, None))
        };
        let (db, auto, user) = info.context("Invalid session information")?;
        ensure!(auto <= 1, "Invalid session information");
        Ok((db.unwrap_or_default(), auto, user))
    }

    fn reads_only(&self) -> bool {
        matches!(self.recovery, Recovery::Reads(_)) && !self.pending_transaction
    }

    fn restore_timeouts(&self, socket: &TcpStream) -> std::io::Result<()> {
        socket.set_read_timeout(self.opts.get_read_timeout().copied())?;
        socket.set_write_timeout(self.opts.get_write_timeout().copied())
    }

    fn ping(&mut self, socket: &TcpStream) -> bool {
        // COM_PING 也可能改变服务器保留的上一条命令诊断。
        self.diagnostics_ready = false;
        socket
            .set_read_timeout(Some(CONTROL_TIMEOUT))
            .and_then(|_| socket.set_write_timeout(Some(CONTROL_TIMEOUT)))
            .is_ok()
            && self.conn.ping().is_ok()
            && self.restore_timeouts(socket).is_ok()
    }

    fn autocommit_idle(&self) -> bool {
        use mysql::consts::StatusFlags as Flags;
        self.conn.last_status_flags().is_some_and(|flags| {
            flags.contains(Flags::SERVER_STATUS_AUTOCOMMIT)
                && !flags.intersects(
                    Flags::SERVER_STATUS_IN_TRANS | Flags::SERVER_STATUS_IN_TRANS_READONLY,
                )
        })
    }

    fn socket(&self) -> Option<TcpStream> {
        use std::os::fd::{AsRawFd, BorrowedFd};
        // SAFETY: the connection owns this descriptor throughout the borrow.
        let fd = unsafe { BorrowedFd::borrow_raw(self.conn.as_raw_fd()) };
        Some(TcpStream::from(fd.try_clone_to_owned().ok()?))
    }

    /// 代理可能接受登录时指定的库，却把会话留在其他库。服务器身份可选，选库必须核实。
    fn initial_mcp_identity(&mut self) -> Result<ServerIdentity> {
        let expected = self.opts.get_db_name();
        match self
            .conn
            .query_iter("SELECT DATABASE(), @@hostname, @@port, @@server_id")
        {
            Ok(result) => {
                let row = single_probe_row(result)?.context("MCP database unavailable")?;
                return ServerIdentity::from_mcp_probe(row, expected);
            }
            // 只有语句被明确拒绝时才降级。结果已开始传输时不能覆盖先前的错误。
            Err(mysql::Error::MySqlError(e)) if identity_restricted(e.code) => {}
            Err(e) => return Err(e.into()),
        }
        let db = probe_row::<Option<String>>(&mut self.conn, "SELECT DATABASE()")?
            .context("MCP database unavailable")?;
        ensure!(db.as_deref() == expected, "MCP database unavailable");
        Ok(ServerIdentity::Unavailable)
    }

    /// 重置与备用登录共用一次固定请求，逐项核对只读设置、目标库和事务状态。
    /// 初次登录记录本套接字的身份，重置后还须与此前身份一致。
    fn setup_mcp(&mut self, socket: &TcpStream) -> Result<ServerIdentity> {
        use mysql::consts::StatusFlags as Flags;
        const SETUP: &str = "SET NAMES utf8mb4; SET SESSION TRANSACTION READ ONLY; SELECT DATABASE(), @@hostname, @@port, @@server_id";
        let mut sets = self.conn.query_iter(SETUP)?;
        for _ in 0..2 {
            let mut ack = sets.iter().context("Missing MCP setup acknowledgement")?;
            ensure!(
                ack.columns().as_ref().is_empty() && ack.next().transpose()?.is_none(),
                "Unexpected MCP setup result"
            );
        }
        let row = {
            let mut probe = sets.iter().context("Missing MCP probe")?;
            let row = probe.next().transpose()?.context("Missing MCP identity")?;
            ensure!(
                probe.next().transpose()?.is_none(),
                "Ambiguous MCP identity"
            );
            row
        };
        ensure!(sets.iter().is_none(), "Unexpected MCP results");
        drop(sets);
        let identity = ServerIdentity::from_mcp_probe(row, self.opts.get_db_name())?;
        ensure!(
            identity != ServerIdentity::Unavailable,
            "Invalid MCP session"
        );
        let flags = self
            .conn
            .last_status_flags()
            .context("Missing MCP status")?;
        ensure!(
            flags.contains(Flags::SERVER_STATUS_AUTOCOMMIT)
                && !flags.intersects(
                    Flags::SERVER_STATUS_IN_TRANS | Flags::SERVER_STATUS_IN_TRANS_READONLY
                ),
            "Unexpected MCP transaction"
        );
        self.restore_timeouts(socket)?;
        self.forced_read_only = true;
        Ok(identity)
    }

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
pub struct Link {
    backend: Backend,
    usage: LinkUse,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum LinkUse {
    /// Login tests and synchronous desktop reads have no second connection.
    OneShot,
    /// Interactive queries and catalog scans support remote cancellation.
    Session,
    /// 只执行服务构造的短元数据语句；保留服务器身份核验，禁止交互式执行。
    Metadata,
    /// Only a transient desktop job executing a complete fixed report.
    Report,
    /// Unpooled local reads, including SQLite with the desktop policy.
    CliRead,
    /// MCP reads and reusable CLI MySQL reads share strict database and identity checks.
    /// Only MCP uses this restricted mode for SQLite.
    Mcp,
    /// 只供服务生成的 SQLite 结构查询使用，允许读取生成列与索引列。
    McpSchema,
    /// 专用于一次写入请求，不进入查询池或编辑器会话。
    McpWrite,
}

/// Only interactive desktop commands may carry unchecked SQL. Reports must match the
/// fixed command set on their own dedicated link; ordinary reads are checked before admission.
pub(crate) enum DesktopSql {
    Read(policy::ReadSql<'static>),
    Report(String),
    Interactive(String),
    /// 设计器生成的单条 MySQL DDL，字符串中的反斜杠已成对编码。
    Schema(String),
}

#[derive(PartialEq)]
pub(crate) enum TableOrigin {
    MySql(Identity, String),
    File(u64, u64),
}

impl Link {
    pub(crate) fn read_table_field(&mut self, read: &policy::ReadSql<'_>, job: &Job) -> Result<()> {
        let sql = read.for_engine(matches!(self.backend, Backend::Sample(_)))?;
        read.check_server(self.handshake())?;
        ensure!(
            self.usage == LinkUse::Session && job.store.lock().unwrap().single_field,
            "Invalid table field"
        );
        self.execute(sql, true, job, false, &[], ReadCheck::Checked)
    }

    pub(crate) fn table_origin(&self, profile: &Profile) -> Option<TableOrigin> {
        match &self.backend {
            Backend::My(server) => server
                .identity
                .verified()
                .map(|id| TableOrigin::MySql(id.clone(), profile.database.clone())),
            Backend::Sample(_) => {
                use std::os::unix::fs::MetadataExt;
                let meta = std::fs::metadata(&profile.sqlite).ok()?;
                Some(TableOrigin::File(meta.dev(), meta.ino()))
            }
        }
    }
}

pub struct Job {
    pub store: Mutex<Store>,
    pub(crate) table_origin: OnceLock<TableOrigin>,
    pub(crate) field_read: Mutex<()>,
    pub(crate) upload: Mutex<Option<FieldUpload>>,
    pub(crate) bindings: Mutex<Option<FieldUpload>>,
    published: Condvar,
    pub cancel: Arc<AtomicBool>,
    local_cancel_only: AtomicBool,
    active: Mutex<Option<Active>>,
    desktop_stop: OnceLock<Result<(), String>>,
    pub(crate) mcp_started: OnceLock<Instant>,
    pub(crate) mcp_first_row: OnceLock<Instant>,
    pub profile: String,
    pub session: String,
}
enum Active {
    Login(Arc<PendingLogin>),
    Query(Opts, u32, Option<Identity>),
}

enum ReadCheck<'a> {
    Interactive,
    Checked,
    Recovered(&'a dyn Fn() -> Result<String>),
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
            table_origin: OnceLock::new(),
            field_read: Mutex::new(()),
            upload: Mutex::new(None),
            bindings: Mutex::new(None),
            published: Condvar::new(),
            cancel: Arc::new(AtomicBool::new(false)),
            local_cancel_only: AtomicBool::new(false),
            active: Mutex::new(None),
            desktop_stop: OnceLock::new(),
            mcp_started: OnceLock::new(),
            mcp_first_row: OnceLock::new(),
            profile,
            session,
        }))
    }
    /// 旧凭据不再允许新建控制连接。换密时持有收藏锁，不能等待已在执行的网络取消。
    pub(crate) fn expire_credentials(&self) {
        self.local_cancel_only.store(true, Ordering::Release);
    }

    pub(crate) fn credentials_expired(&self) -> bool {
        self.local_cancel_only.load(Ordering::Acquire)
    }

    pub fn stop(&self) -> Result<()> {
        self.stop_with(|opts, id, expected| Self::interrupt(opts.clone(), id, expected))
    }

    /// 同一桌面任务的重复请求共用首次结果。控制连接异常也不重发 KILL。
    pub(crate) fn stop_desktop(&self) -> Result<()> {
        self.desktop_stop
            .get_or_init(|| {
                self.stop_with(|opts, id, expected| {
                    Self::interrupt(Self::control_options(opts), id, expected)
                })
                .map_err(|error| error.to_string())
            })
            .clone()
            .map_err(anyhow::Error::msg)
    }

    fn control_options(opts: &Opts) -> Opts {
        let timeout = Some(CONTROL_TIMEOUT);
        OptsBuilder::from_opts(opts.clone())
            .tcp_connect_timeout(timeout)
            .read_timeout(timeout)
            .write_timeout(timeout)
            .into()
    }

    fn interrupt(opts: Opts, id: u32, expected: &Identity) -> Result<()> {
        let mut ctl = Conn::new(opts).context("取消请求未送达")?;
        ensure!(
            identity(&mut ctl)?.verified() == Some(expected),
            "Database identity mismatch, cancellation not confirmed"
        );
        ctl.query_drop(format!("KILL QUERY {id}"))
            .context("服务器未确认取消")
    }

    fn stop_with(&self, send: impl FnOnce(&Opts, u32, &Identity) -> Result<()>) -> Result<()> {
        self.cancel.store(true, Ordering::Release);
        let guard = self.active.lock().unwrap();
        let (opts, id, expected) = match &*guard {
            Some(Active::Login(opening)) => {
                opening.cancel();
                return Ok(());
            }
            Some(Active::Query(opts, id, expected)) => (opts, id, expected),
            None => return Ok(()),
        };
        // 等待 active 期间凭据可能已失效。普通撤权同样置 cancel，但仍应允许远程停止。
        if self.credentials_expired() {
            return Ok(());
        }
        let expected = expected
            .as_ref()
            .context("服务器标识不完整，未发送远程取消请求")?;
        // Keep the query pinned until cancellation returns. Catch driver failure
        // inside the lock so a failed control connection cannot poison it.
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| send(opts, *id, expected)))
            .map_err(|_| anyhow::anyhow!("服务器未确认取消"))?
    }

    fn activate(&self, server: &Server) -> ActiveQuery<'_> {
        *self.active.lock().unwrap() = Some(Active::Query(
            server.opts.clone(),
            server.conn.connection_id(),
            server.identity.verified().cloned(),
        ));
        ActiveQuery(self)
    }

    /// Wait only for the first published rows or completion. Subsequent
    /// batches update the desktop at most once per bounded waiting window.
    pub(crate) fn wait_page(&self, elapsed: Duration, observed: usize) {
        let store = self.store.lock().unwrap();
        let _wait = self
            .published
            .wait_timeout_while(store, elapsed, |s| {
                !s.finished && (observed != 0 || s.total == 0)
            })
            .unwrap();
    }

    /// 仅将确实被驱动中断的任务标记为已停止。取消与自然完成竞争时保留真实结果。
    pub(crate) fn finish_desktop_query(&self, result: Result<()>) {
        self.done(result.err().map(|error| {
            let interrupted = matches!(error.downcast_ref::<mysql::Error>(),
                Some(mysql::Error::MySqlError(e)) if e.code == 1317)
                || error
                    .downcast_ref::<rusqlite::Error>()
                    .and_then(rusqlite::Error::sqlite_error_code)
                    == Some(rusqlite::ErrorCode::OperationInterrupted);
            if interrupted && self.cancel.load(Ordering::Acquire) {
                "查询已中断，写入结果须回读".to_owned()
            } else {
                format!("{error:#}")
            }
        }));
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
        self.published.notify_all();
    }
}
enum CellKind {
    Text,
    MysqlBinary,
    SqliteBlob,
}
struct Batch<'a> {
    job: &'a Job,
    store: &'a Mutex<Store>,
    rows: Vec<Row>,
    binary: Vec<BinaryMark>,
    sqlite_types: Vec<String>,
    size: usize,
    clipped: bool,
    inline_limit: usize,
    first_row: Option<Instant>,
}
impl<'a> Batch<'a> {
    fn new(job: &'a Job) -> Self {
        Self {
            job,
            store: &job.store,
            rows: vec![],
            binary: vec![],
            sqlite_types: vec![],
            size: 0,
            clipped: false,
            inline_limit: usize::MAX,
            first_row: None,
        }
    }

    fn mysql(&mut self, conn: &mut Conn, sql: &str, report: Option<&mut Report>) -> Result<()> {
        self.mysql_results(conn.query_iter(sql)?, report)
    }

    fn mysql_results<P: mysql::prelude::Protocol>(
        &mut self,
        mut res: mysql::QueryResult<'_, '_, '_, P>,
        mut report: Option<&mut Report>,
    ) -> Result<()> {
        let mut failure = None;
        let mut count = 0;
        while let Some(mut set) = res.iter() {
            count += 1;
            if failure.is_none() {
                failure = self.mysql_set(&mut set, report.as_deref_mut()).err();
            }
            // 驱动的 Drop 会吞掉余包错误。本地缓存失败后不再发布行，但仍要核对
            // 当前结果和后续语句的回执，保留首错并让外层识别断线。
            if let Some(first) = &failure {
                for row in set {
                    if let Err(error) = row
                        && error.is_connectivity_error()
                    {
                        return Err(anyhow::Error::new(error).context(first.to_string()));
                    }
                }
            }
        }
        failure.map_or(Ok(()), Err)?;
        ensure!(
            self.job.mcp_started.get().is_none() || count == 1,
            "Unexpected MCP result count"
        );
        Ok(())
    }

    fn mysql_set<P: mysql::prelude::Protocol>(
        &mut self,
        set: &mut mysql::ResultSet<'_, '_, '_, '_, P>,
        mut report: Option<&mut Report>,
    ) -> Result<()> {
        let fields: Vec<_> = set
            .columns()
            .as_ref()
            .iter()
            .map(|c| (binary_column(c), c.column_type(), c.decimals()))
            .collect();
        let names = set
            .columns()
            .as_ref()
            .iter()
            .map(|c| c.name_str().into_owned())
            .collect();
        self.begin(names, set.affected_rows())?;
        for row in set {
            let row = row?;
            if self.clipped {
                ensure!(!self.job.cancel.load(Ordering::Acquire), "已停止");
                continue;
            }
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
                        Value::Bytes(v) => Some(self.cell(
                            column,
                            &v,
                            if fields[column].0 {
                                CellKind::MysqlBinary
                            } else {
                                CellKind::Text
                            },
                        )?),
                        v => Some(mysql_scalar(v, fields[column].1, fields[column].2)),
                    })
                })
                .collect::<Result<_>>()?;
            self.add(row)?;
        }
        self.flush()
    }

    fn begin(&mut self, columns: Vec<String>, affected: u64) -> Result<()> {
        let mut store = self.store.lock().unwrap();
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
            self.store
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
        // 首行之前的执行和网络等待不属于本批的累积时间，不能把首行单独切成一页。
        let first = self.first_row.get_or_insert_with(|| {
            let now = Instant::now();
            if self.job.mcp_started.get().is_some() {
                let _ = self.job.mcp_first_row.set(now);
            }
            now
        });
        if self.rows.len() >= 250
            || self.size >= 256 * 1024
            || first.elapsed() >= Duration::from_millis(100)
        {
            self.flush()?
        }
        Ok(())
    }
    fn flush(&mut self) -> Result<()> {
        self.size = 0;
        self.first_row = None;
        let mut store = self.store.lock().unwrap();
        let first = store.total == 0;
        store.push_marked(
            std::mem::take(&mut self.rows),
            std::mem::take(&mut self.binary),
            std::mem::take(&mut self.sqlite_types),
        )?;
        self.clipped = store.full_mcp_page_cache();
        if first && store.total > 0 {
            self.job.published.notify_all();
        }
        Ok(())
    }
}
fn connection_error(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<mysql::Error>()
        .is_some_and(mysql::Error::is_connectivity_error)
}
/// 二进制结果中的日期和时间没有引号。午夜、零微秒也按列类型和精度显示。
fn mysql_scalar(v: mysql::Value, kind: mysql::consts::ColumnType, decimals: u8) -> String {
    use mysql::{
        Value::{Date, Time},
        consts::ColumnType,
    };
    let (mut value, micros) = match v {
        Date(y, m, d, h, i, s, us) => {
            let date = format!("{y:04}-{m:02}-{d:02}");
            if matches!(
                kind,
                ColumnType::MYSQL_TYPE_DATE | ColumnType::MYSQL_TYPE_NEWDATE
            ) {
                return date;
            }
            (format!("{date} {h:02}:{i:02}:{s:02}"), us)
        }
        Time(negative, days, h, i, s, us) => {
            let sign = if negative { "-" } else { "" };
            let hours = u64::from(days) * 24 + u64::from(h);
            (format!("{sign}{hours:02}:{i:02}:{s:02}"), us)
        }
        _ => return v.as_sql(false),
    };
    if decimals > 0 {
        value.push('.');
        value.push_str(&format!("{micros:06}")[..usize::from(decimals.min(6))]);
    }
    value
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
    /// 仅在独立只读连接上执行固定目录或管理读取。跨连接取消要求完整的服务端身份。
    pub(crate) fn catalog<T>(
        &mut self,
        job: &Job,
        read: impl FnOnce(&mut Conn, Option<&Identity>) -> Result<T>,
    ) -> Result<T> {
        let Backend::My(server) = &mut self.backend else {
            bail!("Invalid catalog engine")
        };
        ensure!(server.profile_read_only, "Invalid catalog connection");
        server.prepare_mode(true)?;
        let _active = job.activate(server);
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        read(&mut server.conn, server.identity.verified())
    }

    /// Replacing a live profile must not roll back an unreviewed transaction.
    /// A failed or interrupted write has no trustworthy final status.
    pub(crate) fn check_reconnect(&self) -> Result<()> {
        let busy = match &self.backend {
            Backend::Sample(conn) => !conn.is_autocommit(),
            Backend::My(server) => {
                if server.session_lost || (server.ping_failed && !server.reads_only()) {
                    bail!("Session lost. Open a new query tab.");
                }
                server.pending_transaction
            }
        };
        ensure!(!busy, "Finish transaction before reconnecting");
        Ok(())
    }

    /// A constraint error may leave the transaction open or roll it back.
    /// Do not reuse flags from before the error or reconnect to sample status.
    pub(crate) fn refresh_terminal_error(&mut self, job: &Job) {
        match &mut self.backend {
            Backend::Sample(conn) => {
                let mut store = job.store.lock().unwrap();
                store.transaction_active = Some(!conn.is_autocommit());
                store.transaction_rechecked = true;
            }
            Backend::My(server) if !server.session_lost => {
                // Read the terminator without fetching or clearing the user's warnings.
                let flags = server
                    .conn
                    .query_drop("SHOW WARNINGS LIMIT 0")
                    .ok()
                    .and_then(|_| server.conn.last_status_flags());
                let mut store = job.store.lock().unwrap();
                if let Some(flags) = flags {
                    server.pending_transaction = store.set_mysql_status(flags);
                    store.transaction_rechecked = true;
                } else {
                    server.session_lost = true;
                    store.session_lost = true;
                }
            }
            Backend::My(_) => {}
        }
    }

    /// 空闲探测只触及原套接字，不申请凭据、不登录、不提交用户 SQL。
    pub(crate) fn keep_alive(&mut self) {
        let Backend::My(server) = &mut self.backend else {
            return;
        };
        if self.usage != LinkUse::Session || server.session_lost || server.ping_failed {
            return;
        }
        let Some(socket) = server.socket() else {
            return;
        };
        if !server.ping(&socket) {
            server.ping_failed = true;
            let _ = socket.shutdown(std::net::Shutdown::Both);
        }
    }

    /// 只读池的心跳不能改变事务状态。失败时由持有者丢弃连接。
    pub(crate) fn ping_read(&mut self, socket: &TcpStream) -> bool {
        let Backend::My(server) = &mut self.backend else {
            return false;
        };
        server.ping(socket) && server.autocommit_idle()
    }

    /// 原租约只允许在用户 SQL 发送前、无状态读取的预检断线时重建一次。
    /// 连接、目标库与认证账号全部核对后才替换；失败沿用终态断线处理。
    fn recover_read(
        &mut self,
        profile: &Profile,
        job: &Job,
        readonly: bool,
        credential: &dyn Fn() -> Result<String>,
    ) -> Result<()> {
        let Backend::My(previous) = &self.backend else {
            bail!("Invalid session")
        };
        let Recovery::Reads(account) = &previous.recovery else {
            bail!("Invalid session")
        };
        let expected = previous.identity.verified().context("Missing identity")?;
        ensure!(
            profile.is_live()
                && !previous.pending_transaction
                && !previous.session_lost
                && previous.opts.get_db_name().unwrap_or_default() == profile.database
                && !job.cancel.load(Ordering::Acquire),
            "Invalid session"
        );
        let password = credential()?;
        ensure!(
            previous.opts.get_pass() == Some(&password),
            "Connection changed"
        );
        let opening = Arc::new(PendingLogin::default());
        *job.active.lock().unwrap() = Some(Active::Login(opening.clone()));
        let _guard = ActiveQuery(job);
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        let mut next = Link::connect_mysql(profile, password, LinkUse::Session, Some(&opening))?;
        ensure!(!next.check_database(&profile.database)?, "Manual commit");
        let Backend::My(server) = &mut next.backend else {
            bail!("Invalid session")
        };
        ensure!(
            server.identity.verified() == Some(expected)
                && matches!(&server.recovery, Recovery::Reads(current) if current == account)
                && !job.cancel.load(Ordering::Acquire),
            "Connection changed"
        );
        server.prepare_mode(readonly)?;
        server.restore_timeouts(opening.socket.get().context("Missing login socket")?)?;
        *self = next;
        Ok(())
    }

    /// 租约已由服务校验；连接在整个调用期间由当前标签独占。已下发的命令绝不重放。
    pub(crate) fn execute_desktop(
        &mut self,
        statement: &DesktopSql,
        profile: &Profile,
        job: &Job,
        collect: bool,
        editor: bool,
        credential: impl Fn() -> Result<String>,
    ) -> Result<()> {
        let database = &profile.database;
        let sqlite = matches!(self.backend, Backend::Sample(_));
        let (sql, readonly) = match (self.usage, statement) {
            (LinkUse::Session, DesktopSql::Read(read)) => (read.for_engine(sqlite)?, true),
            (LinkUse::Session, DesktopSql::Interactive(sql) | DesktopSql::Schema(sql)) => {
                (sql.as_str(), false)
            }
            (LinkUse::Report, DesktopSql::Report(sql))
                if !collect && policy::desktop_report(sql, sqlite) =>
            {
                (sql.as_str(), true)
            }
            _ => bail!("Invalid desktop statement"),
        };
        let interactive = editor && !readonly;
        // 读写编辑器仍然原样执行。此判定只用于恢复、采样和事务状态兜底。
        let analyzed = (!readonly && (!sqlite || collect))
            .then(|| policy::desktop_read(sql, sqlite).ok())
            .flatten();
        let read = match statement {
            DesktopSql::Read(read) => Some(read),
            _ => analyzed.as_ref(),
        };
        let supports = |link: &Link| {
            if let Some(read) = read {
                read.check_server(link.handshake())?;
            }
            Ok::<(), policy::ReadIssue>(())
        };
        let safe_read = readonly || (read.is_some() && supports(self).is_ok());
        let result = (|| {
            if let Backend::My(server) = &mut self.backend {
                let ready = std::mem::take(&mut server.diagnostics_ready);
                if interactive && let Some(command) = policy::session_diagnostic(sql) {
                    ensure!(
                        ready
                            && !server.profile_read_only
                            && !server.forced_read_only
                            && !server.session_lost,
                        "Previous statement diagnostics unavailable"
                    );
                    return self.previous_diagnostic(command, database, job);
                }
            }
            // USE 改变目标后，只允许单独的 ROLLBACK 释放原事务，不能提交到不同的库。
            let trimmed = sql.trim();
            let command = trimmed.strip_suffix(';').unwrap_or(trimmed).trim_end();
            if readonly {
                supports(self)?;
            }
            let mut check = if safe_read {
                ReadCheck::Checked
            } else {
                ReadCheck::Interactive
            };
            // 只有同一连接连续完成的无状态读取可以省略往返。待收数据可能是空闲断线通知。
            let verified = safe_read
                && matches!(&self.backend, Backend::My(server)
                if server.reads_only() && !server.ping_failed && !server.session_lost
                    && server.autocommit_idle()
                    && server.opts.get_db_name().unwrap_or_default() == database)
                && self.socket_idle();
            if !verified && (readonly || !command.eq_ignore_ascii_case("ROLLBACK")) {
                match self.check_database(database) {
                    Ok(true) if !readonly => job.store.lock().unwrap().manual_commit = true,
                    Ok(_) => (),
                    Err(error) if connection_error(&error) => {
                        if !safe_read
                            || !(readonly || editor)
                            || self
                                .recover_read(profile, job, readonly, &credential)
                                .is_err()
                        {
                            return Err(error);
                        }
                        supports(self)?;
                        check = ReadCheck::Recovered(&credential);
                    }
                    Err(error) => return Err(error),
                }
            }
            let schema;
            let sql = if let DesktopSql::Schema(ddl) = statement {
                let Backend::My(server) = &mut self.backend else {
                    bail!("Invalid desktop statement")
                };
                let (client, connection, mode): (String, String, String) = probe_row(
                    &mut server.conn,
                    "SELECT @@SESSION.character_set_client, @@SESSION.character_set_connection, @@SESSION.sql_mode",
                )?.context("Cannot verify DDL encoding")?;
                ensure!(
                    client == "utf8mb4" && connection == "utf8mb4",
                    "Cannot verify DDL encoding"
                );
                schema = policy::schema_sql(
                    ddl,
                    mode.split(',')
                        .any(|m| m.trim().eq_ignore_ascii_case("NO_BACKSLASH_ESCAPES")),
                )?;
                schema.as_ref()
            } else {
                sql
            };
            self.execute(sql, readonly, job, collect, &[], check)?;
            if interactive
                && !sqlite
                && !safe_read
                && policy::use_statement(sql)
                && let Backend::My(server) = &mut self.backend
            {
                server.diagnostics_ready = false;
                match server.session_info(false) {
                    Ok((db, _, _)) if !db.is_empty() => {
                        job.store.lock().unwrap().database = Some(db)
                    }
                    _ => {
                        server.session_lost = true;
                        bail!("Cannot verify selected database");
                    }
                }
            }
            Ok(())
        })();
        if let Backend::My(server) = &mut self.backend {
            server.session_lost |=
                server.ping_failed || result.as_ref().is_err_and(connection_error);
            if result.is_err() && !safe_read {
                server.recovery = Recovery::Pinned;
            }
            server.diagnostics_ready &= interactive && !server.session_lost;
            if server.session_lost {
                job.store.lock().unwrap().session_lost = true;
            }
        }
        result
    }

    /// 先在原会话读取固定诊断，再核对当前库。临时结果只在校验成功后发布，
    /// 不让 SELECT DATABASE()、模式切换或性能采样覆盖上一条语句的诊断。
    fn previous_diagnostic(&mut self, command: &str, database: &str, job: &Job) -> Result<()> {
        let Backend::My(server) = &mut self.backend else {
            bail!("Previous statement diagnostics unavailable");
        };
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        // 保持原任务的取消身份与行编码，只将缓存写入独立的受限 Store。
        let staged = Mutex::new(Store::new(50_000)?);
        {
            let _active = job.activate(server);
            let mut batch = Batch {
                store: &staged,
                ..Batch::new(job)
            };
            batch.mysql(&mut server.conn, command, None)?;
        }
        let mut staged = staged.into_inner().unwrap();
        ensure!(!staged.clipped, "结果超出缓存上限，请缩小查询范围");
        let flags = server.conn.last_status_flags();
        staged.manual_commit = self.check_database(database)?;
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        if let Some(flags) = flags {
            staged.set_mysql_status(flags);
        }
        let mut store = job.store.lock().unwrap();
        staged.started = store.started;
        *store = staged;
        Ok(())
    }

    /// Detect an earlier USE or mismatched tab context before dispatching user SQL.
    /// Return whether the session was in manual commit mode before dispatch.
    /// This is a hint for closing the tab, not an active transaction indicator.
    pub fn check_database(&mut self, expected: &str) -> Result<bool> {
        if let Backend::My(server) = &mut self.backend {
            ensure!(!server.session_lost, "Session lost. Open a new query tab.");
            if server.ping_failed {
                return Err(mysql::Error::server_disconnected().into());
            }
            let first = matches!(server.recovery, Recovery::FirstCheck);
            let mut probe = server.session_info(first);
            if first && probe.as_ref().is_err_and(|e| matches!(e.downcast_ref::<mysql::Error>(),
                Some(mysql::Error::MySqlError(e)) if matches!(e.code, 1142 | 1193 | 1227 | 1235 | 1305 | 1370))) {
                server.recovery = Recovery::Pinned;
                probe = server.session_info(false);
            }
            // 只将预检阶段的 MySQL 空闲超时解释为断线，用户 SQL 返回相同编号时不重试。
            let (actual, autocommit, account) = match probe {
                Err(error)
                    if self.usage == LinkUse::Session
                        && matches!(error.downcast_ref::<mysql::Error>(),
                    Some(mysql::Error::MySqlError(e)) if e.code == 4031 && e.state == "HY000") =>
                {
                    return Err(mysql::Error::server_disconnected().into());
                }
                Err(error) if !connection_error(&error) => {
                    server.recovery = Recovery::Pinned;
                    return Err(error);
                }
                other => other?,
            };
            if actual != expected {
                server.recovery = Recovery::Pinned;
                bail!("Database changed. Verify the current database and open a new tab.");
            }
            if autocommit != 1 || !server.autocommit_idle() {
                server.recovery = Recovery::Pinned;
            } else if first {
                server.recovery = match account {
                    Some(name) if !name.is_empty() && server.identity.verified().is_some() => {
                        Recovery::Reads(name)
                    }
                    _ => Recovery::Pinned,
                };
            }
            return Ok(autocommit == 0);
        }
        Ok(false)
    }

    fn protect_sqlite(conn: &mut Connection, usage: LinkUse) -> Result<()> {
        conn.authorizer(Some(move |a: AuthContext<'_>| match a.action {
            // 写入仅限 main。不能一概禁止 temp 访问，主库 ALTER 也会更新 SQLite 内部临时元数据。
            AuthAction::CreateTempTable { .. } | AuthAction::CreateTempIndex { .. }
                if usage == LinkUse::McpWrite =>
            {
                Authorization::Deny
            }
            AuthAction::CreateTable { .. } | AuthAction::CreateIndex { .. }
                if usage == LinkUse::McpWrite && a.database_name != Some("main") =>
            {
                Authorization::Deny
            }
            AuthAction::Pragma {
                pragma_name: "table_list",
                ..
            } if usage == LinkUse::McpWrite => Authorization::Allow,
            AuthAction::Pragma {
                pragma_name: "table_info" | "index_list" | "foreign_key_list" | "index_info",
                ..
            } => Authorization::Allow,
            AuthAction::Pragma {
                pragma_name: "table_xinfo" | "index_xinfo",
                ..
            } if usage != LinkUse::Mcp => Authorization::Allow,
            AuthAction::Pragma {
                pragma_name: "database_list" | "compile_options",
                pragma_value: None,
            } if usage == LinkUse::Report => Authorization::Allow,
            // Table-valued PRAGMAs can be referenced without parentheses.
            AuthAction::Read { table_name, .. }
                if (usage == LinkUse::Mcp
                    && ["pragma_table_xinfo", "pragma_index_xinfo"]
                        .iter()
                        .any(|name| table_name.eq_ignore_ascii_case(name)))
                    || (matches!(usage, LinkUse::Mcp | LinkUse::McpSchema)
                        && ["pragma_database_list", "pragma_compile_options"]
                            .iter()
                            .any(|name| table_name.eq_ignore_ascii_case(name))) =>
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
        let nofollow = matches!(
            usage,
            LinkUse::CliRead | LinkUse::Mcp | LinkUse::McpSchema | LinkUse::McpWrite
        );
        if !p.sqlite.is_empty() {
            p.check()?;
            use rusqlite::OpenFlags;
            let mode = if p.readonly {
                OpenFlags::SQLITE_OPEN_READ_ONLY
            } else {
                OpenFlags::SQLITE_OPEN_READ_WRITE
            };
            let flags = mode | OpenFlags::SQLITE_OPEN_NO_MUTEX;
            let flags = if nofollow {
                flags | OpenFlags::SQLITE_OPEN_NOFOLLOW
            } else {
                flags
            };
            let mut conn = Connection::open_with_flags(&p.sqlite, flags)?;
            conn.execute_batch("PRAGMA trusted_schema=OFF;PRAGMA foreign_keys=ON;")?;
            // 即使误将内部库保存为收藏，也不能通过普通连接或 MCP 读取其他客户端的审计记录。
            let application_id: i64 =
                conn.query_row("PRAGMA application_id", [], |row| row.get(0))?;
            ensure!(
                application_id != crate::service::AUDIT_APPLICATION_ID,
                "SQLPier audit database is private"
            );
            conn.query_row("SELECT count(*) FROM sqlite_schema", [], |row| {
                row.get::<_, i64>(0)
            })?;
            Self::protect_sqlite(&mut conn, usage)?;
            return Ok(Self {
                backend: Backend::Sample(conn),
                usage,
            });
        }
        if p.is_demo() {
            let mut conn = Connection::open_in_memory()?;
            conn.execute_batch(r#"CREATE TABLE orders(id INTEGER PRIMARY KEY, customer TEXT, region TEXT, amount REAL, status TEXT, details TEXT);
        CREATE TABLE customers(id INTEGER PRIMARY KEY, name TEXT, city TEXT);
        INSERT INTO customers VALUES(1,'林晓','香港'),(2,'Mira','Seattle'),(3,'Theo','Berlin'),(4,'陈宁','上海');
        WITH RECURSIVE n(x) AS (SELECT 1 UNION ALL SELECT x+1 FROM n WHERE x<1250)
        INSERT INTO orders SELECT 10240+x,name,city,round((x*73%91000)/100.0,2),CASE x%4 WHEN 1 THEN 'Pending' WHEN 2 THEN 'Refunded' ELSE 'Paid' END, '{"source":"store","verified":true}' FROM n JOIN customers ON customers.id=1+(x-1)%4;
        CREATE VIEW sales AS SELECT region,count(*) AS orders,round(sum(amount),2) AS revenue FROM orders GROUP BY region;"#)?;
            Self::protect_sqlite(&mut conn, usage)?;
            return Ok(Self {
                backend: Backend::Sample(conn),
                usage,
            });
        }
        Self::connect_mysql(p, pass, usage, None)
    }

    /// 备用登录与实际请求独立认证，仅允许受限读取。准备失败时直接释放连接及隧道。
    pub(crate) fn open_mcp_spare(
        p: &Profile,
        pass: String,
        opening: &PendingLogin,
    ) -> Result<Self> {
        ensure!(p.readonly && !p.is_sqlite(), "Invalid MCP profile");
        Self::connect_mysql(p, pass, LinkUse::Mcp, Some(opening))
    }

    fn connect_mysql(
        p: &Profile,
        pass: String,
        usage: LinkUse,
        opening: Option<&PendingLogin>,
    ) -> Result<Self> {
        p.check()?;
        // Keep a failing driver initialization local to this connection, including
        // callers running outside the RPC thread (new tabs and catalog scans).
        std::panic::catch_unwind(|| Self::open_mysql(p, pass, usage, opening))
            .map_err(|_| anyhow::anyhow!("MySQL 驱动初始化异常"))?
    }

    fn open_mysql(
        p: &Profile,
        pass: String,
        usage: LinkUse,
        opening: Option<&PendingLogin>,
    ) -> Result<Self> {
        let (host, port, tunnel) = if p.ssh.is_empty() {
            (p.host.clone(), p.port, None)
        } else {
            let (t, n) = Tunnel::launch(p, Command::new("/usr/bin/ssh"), opening)?;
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
        if matches!(
            usage,
            LinkUse::Metadata | LinkUse::CliRead | LinkUse::Mcp | LinkUse::McpWrite
        ) {
            // 元数据和 MCP 单行最多 4 MiB，MCP 整个请求最多 8 MiB。
            // 客户端按包限制，分页结果不受整批大小影响，省去一次服务器变量探测。
            b = b.max_allowed_packet(Some(12 << 20));
        }
        if usage == LinkUse::McpWrite {
            // 事务在首条 DML 前预处理整个批次，不能让驱动驱逐仍待执行的语句。
            b = b.stmt_cache_size(crate::mcp::WRITE_BATCH);
        }
        if usage == LinkUse::Mcp {
            // 老版 MySQL 的 COM_CHANGE_USER 不兼容连接属性。
            b = b.connect_attrs::<String, String>(None);
        }
        // 元数据语句始终使用已核准的全限定名称，不能依赖原默认库仍可访问。
        if usage != LinkUse::Metadata && !p.database.is_empty() {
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
        let login = if let Some(opening) = opening {
            opening.check()?;
            Job::control_options(&opts)
        } else {
            opts.clone()
        };
        let conn = Conn::new(login).context("连接失败")?;
        let mut server = Box::new(Server {
            identity: ServerIdentity::Unavailable,
            conn,
            opts,
            _tunnel: tunnel,
            session_lost: false,
            profile_read_only: p.readonly,
            forced_read_only: false,
            pending_transaction: false,
            recovery: if usage == LinkUse::Session && p.is_live() {
                Recovery::FirstCheck
            } else {
                Recovery::Pinned
            },
            ping_failed: false,
            diagnostics_ready: false,
        });
        if let Some(opening) = opening {
            let socket = server.socket().context("Missing login socket")?;
            let socket = opening.socket.get_or_init(|| socket);
            opening.check()?;
            if usage == LinkUse::Mcp {
                server.identity = server.setup_mcp(socket)?;
            }
        }
        if usage != LinkUse::Mcp || opening.is_none() {
            server.conn.query_drop("SET NAMES utf8mb4")?;
            if usage == LinkUse::Mcp {
                server.identity = server.initial_mcp_identity()?;
            } else if usage != LinkUse::OneShot {
                server.identity = identity(&mut server.conn)?;
                if server.identity.verified().is_none() {
                    server.recovery = Recovery::Pinned;
                }
            }
        }
        Ok(Self {
            usage,
            backend: Backend::My(server),
        })
    }

    /// Desktop completion uses the handshake, not a second connection. MariaDB
    /// compatibility handshakes can hide the actual release behind 5.5.5.
    pub(crate) fn handshake(&self) -> Option<policy::Handshake> {
        match &self.backend {
            Backend::My(server) => server.conn.handshake_version(),
            Backend::Sample(_) => None,
        }
    }

    pub(crate) fn editor_version(&self) -> String {
        if matches!(self.backend, Backend::Sample(_)) {
            return rusqlite::version().into();
        }
        match self.handshake() {
            Some(((major, minor, patch), maria)) => {
                let suffix = if maria { "-MariaDB" } else { "" };
                format!("{major}.{minor}.{patch}{suffix}")
            }
            None => String::new(),
        }
    }

    /// 仅比对驱动已持有的凭据，不将密码复制到复用键或审计记录。
    pub(crate) fn mcp_matches(&self, password: &str) -> bool {
        self.usage == LinkUse::Mcp
            && matches!(&self.backend, Backend::My(s) if s.opts.get_pass() == Some(password))
    }

    /// 固定读取可沿用原代理连接。探测失败、字段异常或事务未结束时直接关闭。
    pub(crate) fn mcp_reusable(&self) -> bool {
        self.usage == LinkUse::Mcp
            && matches!(&self.backend, Backend::My(s) if s.profile_read_only
                && s.forced_read_only && !matches!(s.identity, ServerIdentity::Unavailable) && !s.session_lost
                && !s.pending_transaction)
    }

    /// 仅用同一 TCP 套接字的副本设置控制超时或中断重置，不读写协议数据。
    /// TLS 与 SSH 的本地端也使用 TCP。
    pub(crate) fn mcp_socket(&self) -> Option<TcpStream> {
        let Backend::My(server) = &self.backend else {
            return None;
        };
        server.socket()
    }

    /// 用户查询可能经视图改变会话。先用驱动清空临时对象、变量和预处理缓存，
    /// 再用固定语句恢复字符集及只读模式。这里绝不拼入用户 SQL、库名或参数。
    /// 任一回执、默认库、实例或事务状态不符都淘汰连接。
    pub(crate) fn reset_mcp(&mut self, socket: &TcpStream) -> Result<McpResetTiming> {
        ensure!(self.mcp_reusable(), "Invalid MCP session");
        let Backend::My(server) = &mut self.backend else {
            unreachable!()
        };
        server.forced_read_only = false;
        server.diagnostics_ready = false;
        socket.set_read_timeout(Some(CONTROL_TIMEOUT))?;
        socket.set_write_timeout(Some(CONTROL_TIMEOUT))?;
        let started = Instant::now();
        ensure!(server.conn.reset_once()?, "Unknown server version");
        let restoring = Instant::now();
        let identity = server.setup_mcp(socket)?;
        ensure!(identity == server.identity, "MCP session changed");
        Ok(McpResetTiming {
            command: restoring.duration_since(started),
            restore: restoring.elapsed(),
        })
    }

    /// 空闲连接不应有待读数据。已收到 EOF、错误或意外数据时，在发出 SQL 前淘汰。
    pub(crate) fn socket_idle(&self) -> bool {
        use std::os::fd::AsRawFd;
        let Backend::My(server) = &self.backend else {
            return false;
        };
        let mut fd = libc::pollfd {
            fd: server.conn.as_raw_fd(),
            events: libc::POLLIN,
            revents: 0,
        };
        // 只借用当前连接的描述符做一次非阻塞检查，不消费 TLS 或 MySQL 数据。
        unsafe { libc::poll(&mut fd, 1, 0) == 0 }
    }

    /// A login preflight can only become a dedicated read-only directory link.
    /// Never promote it to an editor session, and never substitute credentials.
    pub(crate) fn activate_catalog(&mut self, password: &str) -> Result<bool> {
        let Backend::My(server) = &mut self.backend else {
            return Ok(false);
        };
        if !server.profile_read_only || server.opts.get_pass() != Some(password) {
            return Ok(false);
        }
        server.identity = identity(&mut server.conn)?;
        Ok(true)
    }

    /// 仅接收策略层返回的 SQL，保留原生参数绑定和数据库只读模式。
    pub(crate) fn execute_read(
        &mut self,
        read: &policy::ReadSql<'_>,
        job: &Job,
        params: &[serde_json::Value],
    ) -> Result<()> {
        let sql = read.for_engine(matches!(self.backend, Backend::Sample(_)))?;
        read.check_server(self.handshake())?;
        ensure!(
            matches!(
                self.usage,
                LinkUse::OneShot
                    | LinkUse::Metadata
                    | LinkUse::CliRead
                    | LinkUse::Mcp
                    | LinkUse::McpSchema
            ),
            "Invalid read connection"
        );
        self.execute(sql, true, job, false, params, ReadCheck::Checked)
    }

    /// The caller owns the session exclusively. Never replay a failed statement.
    fn execute(
        &mut self,
        sql: &str,
        readonly: bool,
        job: &Job,
        collect: bool,
        params: &[serde_json::Value],
        check: ReadCheck<'_>,
    ) -> Result<()> {
        let safe_read = !matches!(check, ReadCheck::Interactive);
        ensure!(
            params.is_empty()
                || (matches!(self.usage, LinkUse::CliRead | LinkUse::Mcp) && readonly && !collect),
            "Invalid parameter scope"
        );
        policy::check_sql_size(sql)?;
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        let mut batch = Batch::new(job);
        let upload = job.bindings.lock().unwrap().take();
        if upload.is_some() {
            ensure!(
                self.usage == LinkUse::Session
                    && !readonly
                    && !safe_read
                    && !collect
                    && params.is_empty()
                    && sql.starts_with("UPDATE "),
                "Invalid field update"
            );
        }
        let collect = collect && profiler::select(sql) && safe_read;
        match &mut self.backend {
            Backend::My(server) => {
                ensure!(
                    !server.session_lost && !server.ping_failed,
                    "Session lost. Open a new query tab."
                );
                if !safe_read {
                    server.recovery = Recovery::Pinned;
                }
                if !matches!(check, ReadCheck::Recovered(_)) {
                    server.prepare_mode(readonly)?;
                }
                // Keep a conservative fallback until the entire response arrives.
                if !readonly && !server.pending_transaction {
                    let manual_commit = job.store.lock().unwrap().manual_commit;
                    server.pending_transaction = manual_commit || !safe_read;
                }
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
                    if let ReadCheck::Recovered(credential) = check {
                        // 模式设置和前置采样均可能阻塞，发出用户语句之前再核实绑定。
                        if !credential().is_ok_and(|p| server.opts.get_pass() == Some(&p)) {
                            server.session_lost = true;
                            bail!("Connection changed");
                        }
                        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
                    }
                    if matches!(self.usage, LinkUse::Mcp | LinkUse::CliRead) {
                        ensure!(!job.credentials_expired(), "MCP credentials unavailable");
                        let _ = job.mcp_started.set(Instant::now());
                    }
                    let mut report = collect.then(|| Report::start("mysql"));
                    let mut execution_started = upload.is_none();
                    let read = if let Some(mut upload) = upload {
                        let stmt = server.conn.prep(sql)?;
                        ensure!(
                            stmt.num_columns() == 0
                                && usize::from(stmt.num_params()) == upload.parameter_count(),
                            "Invalid field update"
                        );
                        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
                        server
                            .conn
                            .exec_iter_streaming(&stmt, |index, send| {
                                upload.stream_parameter(index, |bytes| {
                                    ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
                                    Ok(send(bytes)?)
                                })?;
                                ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
                                execution_started = index + 1 == upload.parameter_count();
                                Ok(())
                            })
                            .and_then(|result| batch.mysql_results(result, None))
                    } else if params.is_empty() {
                        batch.mysql(&mut server.conn, sql, report.as_mut())
                    } else {
                        let values: Vec<_> = params.iter().map(mcp_write::mysql_value).collect();
                        server
                            .conn
                            .exec_iter(sql, values)
                            .map_err(anyhow::Error::from)
                            .and_then(|result| batch.mysql_results(result, None))
                    };
                    // 仅在原 SQL 已开始发送、且回执丢失时，才将结果标为未知。
                    if let Err(error) = &read {
                        if execution_started && connection_error(error) {
                            job.store.lock().unwrap().outcome_unknown = true;
                        }
                        // 服务器返回的 SQL 错误仍然可用 SHOW WARNINGS 诊断。
                        server.diagnostics_ready = matches!(
                            error.downcast_ref::<mysql::Error>(),
                            Some(mysql::Error::MySqlError(_))
                        );
                    } else {
                        server.diagnostics_ready = true;
                    }
                    // 解析和名称解析拒绝发生在执行前，只保留原本已验证的读会话。
                    // 其他错误、缺失终态或既有写入风险均不能据错误码恢复。
                    let rejected_read = safe_read && server.reads_only() && read.as_ref().is_err_and(|e| {
                        matches!(e.downcast_ref::<mysql::Error>(), Some(mysql::Error::MySqlError(err))
                            if matches!((err.code, err.state.as_str()), (1064, "42000") | (1054, "42S22") | (1146, "42S02")))
                    }) && !job.store.lock().unwrap().has_results();
                    if !rejected_read && (read.is_err() || !server.autocommit_idle()) {
                        server.recovery = Recovery::Pinned;
                    }
                    read?;
                    // A subsequent EXPLAIN or SHOW has its own status flags. Capture
                    // the last OK/EOF of the user's command before any diagnostics.
                    if matches!(
                        self.usage,
                        LinkUse::Session | LinkUse::Metadata | LinkUse::Mcp
                    ) && let Some(flags) = server.conn.last_status_flags()
                    {
                        server.pending_transaction =
                            job.store.lock().unwrap().set_mysql_status(flags);
                    }
                    if let (Some(probe), Some(mut report)) = (probe, report) {
                        server.diagnostics_ready = false;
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
                if matches!(self.usage, LinkUse::Mcp | LinkUse::CliRead) {
                    let _ = job.mcp_started.set(Instant::now());
                }
                if let Some(mut upload) = upload {
                    let mut statements = rusqlite::Batch::new(c, sql);
                    let mut stmt = statements.next()?.context("Invalid field update")?;
                    ensure!(
                        statements.next()?.is_none()
                            && !stmt.readonly()
                            && stmt.column_count() == 0
                            && stmt.parameter_count() == upload.parameter_count(),
                        "Invalid field update"
                    );
                    ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
                    // SQLite 按数据库编码解释直接转为 TEXT 的 BLOB。通过文本参数绑定
                    // UTF-8，让引擎在 UTF-16 库内转换字符，二进制参数保持原始字节。
                    for index in 0..upload.parameter_count() {
                        let (bytes, text) = upload.parameter(index)?;
                        let param = rusqlite::types::ToSqlOutput::Borrowed(if text {
                            ValueRef::Text(&bytes)
                        } else {
                            ValueRef::Blob(&bytes)
                        });
                        stmt.raw_bind_parameter(index + 1, param)?;
                        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
                    }
                    let affected = stmt.raw_execute()?;
                    let mut store = job.store.lock().unwrap();
                    store.begin(Vec::new(), affected as u64)?;
                    store.transaction_active = Some(!c.is_autocommit());
                    return Ok(());
                }
                let mut report = collect.then(|| Report::start("sqlite"));
                let mut statements = rusqlite::Batch::new(c, sql);
                let mut i = 0;
                // 取消只阻止下一条待执行语句；末句成功后仍应发布真实事务状态。
                while let Some(mut stmt) = statements.next()? {
                    ensure!(i < 128, "需要 1 至 128 条语句");
                    ensure!(!readonly || stmt.readonly(), "SQLite 连接只读");
                    let n = stmt.column_count();
                    let names = stmt.column_names().map(String::from).collect();
                    // changes() 在事务控制和 DDL 后仍保留上一次 DML 的值。
                    // 用总数判断本条是否写入，直接影响行数不含触发器的附带写入。
                    let before = c.total_changes();
                    ensure!(
                        !job.cancel.load(Ordering::Acquire),
                        "已停止，之前已执行 {i} 条"
                    );
                    i += 1;
                    if n == 0 {
                        stmt.execute([])?;
                        let affected = if c.total_changes() == before {
                            0
                        } else {
                            c.changes()
                        };
                        job.store.lock().unwrap().begin(names, affected)?;
                        continue;
                    }
                    batch.begin(names, 0)?;
                    let mut non_finite = false;
                    let values = params.iter().map(mcp_write::sqlite_value);
                    let mut result = stmt.query(rusqlite::params_from_iter(values))?;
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
                                ValueRef::Real(x) => {
                                    if x.is_infinite() && !non_finite {
                                        job.store.lock().unwrap().mark_non_finite()?;
                                        non_finite = true;
                                    }
                                    Some(x.to_string())
                                }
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
                        if batch.clipped {
                            break;
                        }
                    }
                    batch.flush()?;
                    drop(result);
                    // 带列的写入才有 RETURNING 计数，零行不能和 SELECT 或 EXPLAIN 混淆。
                    if !stmt.readonly() && stmt.is_explain() == 0 {
                        let affected = if c.total_changes() == before {
                            0
                        } else {
                            c.changes()
                        };
                        job.store.lock().unwrap().finish_returning(affected)?;
                    }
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
    fn desktop_stop_is_scoped_and_preserves_the_terminal_result() -> Result<()> {
        let main: Opts = OptsBuilder::new()
            .tcp_connect_timeout(Some(Duration::from_secs(8)))
            .read_timeout(Some(Duration::from_secs(120)))
            .write_timeout(Some(Duration::from_secs(30)))
            .into();
        let ctl = Job::control_options(&main);
        let timeout = Duration::from_secs(3);
        assert_eq!(ctl.get_tcp_connect_timeout(), Some(timeout));
        assert_eq!(ctl.get_read_timeout(), Some(&timeout));
        assert_eq!(ctl.get_write_timeout(), Some(&timeout));
        assert_eq!(main.get_read_timeout(), Some(&Duration::from_secs(120)));
        let job = Job::new("test".into(), "slow".into(), 1)?;
        *job.active.lock().unwrap() = Some(Active::Query(main, 1, None));
        let first = job.stop_desktop().unwrap_err().to_string();
        assert!(first.contains("服务器标识不完整"));
        *job.active.lock().unwrap() = None;
        assert_eq!(job.stop_desktop().unwrap_err().to_string(), first);
        job.finish_desktop_query(Ok(()));
        let store = job.store.lock().unwrap();
        assert!(store.finished && store.error.is_none());
        Ok(())
    }

    #[test]
    fn only_expired_credentials_disable_remote_cancellation() -> Result<()> {
        let job = Job::new("probe".into(), String::new(), 1)?;
        *job.active.lock().unwrap() = Some(Active::Query(
            Opts::default(),
            8,
            Some(("fixture".into(), 3306, 3)),
        ));
        let mut sent = 0;
        job.cancel.store(true, Ordering::Release);
        job.stop_with(|_, _, _| {
            sent += 1;
            Ok(())
        })?;
        assert_eq!(sent, 1);
        job.expire_credentials();
        job.stop_with(|_, _, _| {
            sent += 1;
            Ok(())
        })?;
        assert_eq!(sent, 1);
        Ok(())
    }

    #[test]
    fn cancelled_job_can_finish_after_control_driver_failure() -> Result<()> {
        let job = Job::new("probe".into(), "tab".into(), 1)?;
        *job.active.lock().unwrap() = Some(Active::Query(
            Opts::default(),
            8,
            Some(("fixture".into(), 3306, 3)),
        ));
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
    fn sqlite_stop_at_commit_preserves_completion_but_blocks_next_statement() -> Result<()> {
        for tail in [" -- done", " DELETE FROM t;"] {
            let mut db = Connection::open_in_memory()?;
            db.execute_batch("CREATE TABLE t(id INTEGER PRIMARY KEY)")?;
            let job = Job::new("fixture".into(), "commit".into(), 100)?;
            let cancel = job.cancel.clone();
            db.commit_hook(Some(move || {
                cancel.store(true, Ordering::Release);
                false
            }))?;
            let mut link = Link {
                backend: Backend::Sample(db),
                usage: LinkUse::Session,
            };
            let sql = format!("BEGIN; INSERT INTO t VALUES (1); COMMIT;{tail}");
            job.finish_desktop_query(link.execute(
                &sql,
                false,
                &job,
                false,
                &[],
                ReadCheck::Interactive,
            ));
            let page = job.store.lock().unwrap().read_page(2, 0, true)?;
            assert_eq!(page["sets"], 3);
            if tail.contains("DELETE") {
                assert_eq!(page["error"], "已停止，之前已执行 3 条");
            } else {
                assert_eq!(page["error"], json!(null));
                assert_eq!(page["transactionActive"], false);
            }
            let Backend::Sample(db) = &link.backend else {
                unreachable!()
            };
            assert_eq!(
                db.query_row("SELECT count(*) FROM t", [], |r| r.get::<_, i64>(0))?,
                1
            );
        }
        Ok(())
    }

    #[test]
    fn sqlite_affected_counts_belong_to_one_statement() -> Result<()> {
        let mut link = Link {
            backend: Backend::Sample(Connection::open_in_memory()?),
            usage: LinkUse::Session,
        };
        let job = Job::new("fixture".into(), "counts".into(), 100)?;
        link.execute(
            "CREATE TABLE t(id INTEGER PRIMARY KEY, v TEXT); CREATE TABLE log(id INTEGER);
             CREATE TRIGGER audit AFTER UPDATE ON t BEGIN INSERT INTO log VALUES(new.id); END;
             BEGIN; INSERT INTO t(v) VALUES ('a'),('b'); COMMIT; CREATE INDEX ix ON t(v);
             UPDATE t SET v='c' RETURNING id; SELECT * FROM log;
             BEGIN; DELETE FROM t WHERE id=1; ROLLBACK; UPDATE t SET v='d' WHERE 0;",
            false,
            &job,
            false,
            &[],
            ReadCheck::Interactive,
        )?;
        job.done(None);
        let mut store = job.store.lock().unwrap();
        let mut counts = vec![];
        for index in 0..13 {
            counts.push(store.page(index, 0)?["affected"].as_u64().unwrap());
        }
        assert_eq!(counts, [0, 0, 0, 0, 2, 0, 0, 2, 0, 0, 1, 0, 0]);
        assert_eq!(store.audit_affected(), None);
        assert_eq!(store.page(7, 0)?["count"], 2);
        assert_eq!(store.page(8, 0)?["count"], 2);
        Ok(())
    }

    #[test]
    fn checked_reads_cannot_switch_dialects_or_enter_write_and_report_links() -> Result<()> {
        let mut link = Link {
            backend: Backend::Sample(Connection::open_in_memory()?),
            usage: LinkUse::Mcp,
        };
        let job = Job::new("fixture".into(), "read".into(), 1)?;
        let mysql = policy::mcp_read("SELECT 1", "db")?.into_owned();
        assert!(link.execute_read(&mysql, &job, &[]).is_err());
        let sqlite = policy::sqlite_read("SELECT 1", false)?;
        for usage in [LinkUse::McpWrite, LinkUse::Report] {
            link.usage = usage;
            assert!(link.execute_read(&sqlite, &job, &[]).is_err());
        }
        Ok(())
    }

    #[test]
    fn sqlite_generated_columns_obey_client_access() -> Result<()> {
        let mut db = Connection::open_in_memory()?;
        db.execute_batch("CREATE TABLE t(x INT, y INT AS (x+1), z INT AS (x+2) STORED)")?;
        Link::protect_sqlite(&mut db, LinkUse::Session)?;
        let q = "SELECT count(*) FROM pragma_table_xinfo('t') WHERE hidden IN (2,3)";
        assert_eq!(db.query_row(q, [], |r| r.get::<_, i64>(0))?, 2);
        Link::protect_sqlite(&mut db, LinkUse::Mcp)?;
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
    fn report_pragmas_and_index_terms_stay_in_their_desktop_scopes() -> Result<()> {
        let mut db = Connection::open_in_memory()?;
        db.execute_batch("CREATE TABLE t(x TEXT); CREATE INDEX ix ON t(x COLLATE NOCASE DESC);")?;
        let metadata =
            "SELECT i.name,i.`unique`,c.seqno,c.name,i.origin,i.partial,s.sql,c.`desc`,c.coll
          FROM pragma_index_list('t') i LEFT JOIN pragma_index_xinfo(i.name) c ON c.`key`=1
          LEFT JOIN sqlite_schema s ON s.type='index' AND s.name=i.name ORDER BY i.seq,c.seqno";
        assert!(policy::desktop_read(metadata, true).is_ok());
        assert!(policy::desktop_read(metadata, false).is_err());
        assert!(policy::read(metadata).is_err());
        for usage in [LinkUse::Session, LinkUse::OneShot] {
            Link::protect_sqlite(&mut db, usage)?;
            let row = db.query_row(metadata, [], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, i64>(7)?,
                    r.get::<_, String>(8)?,
                ))
            })?;
            assert_eq!(row, ("ix".to_string(), 1, "NOCASE".to_string()));
            for sql in ["PRAGMA database_list", "PRAGMA compile_options"] {
                assert!(db.query_row(sql, [], |_| Ok(())).is_err());
            }
        }
        Link::protect_sqlite(&mut db, LinkUse::Report)?;
        for sql in ["PRAGMA database_list", "PRAGMA compile_options"] {
            let stmt = db.prepare(sql)?;
            assert!(stmt.readonly());
            db.query_row(sql, [], |_| Ok(()))?;
        }
        assert!(db.prepare("PRAGMA database_list=1").is_err());
        Link::protect_sqlite(&mut db, LinkUse::Mcp)?;
        for sql in [
            metadata,
            "PRAGMA database_list",
            "PRAGMA compile_options",
            "SELECT * FROM pragma_database_list",
            "SELECT * FROM pragma_compile_options",
            "SELECT name FROM pragma_index_xinfo('ix')",
            "SELECT name FROM pragma_index_xinfo WHERE arg='ix'",
        ] {
            assert!(db.query_row(sql, [], |_| Ok(())).is_err(), "{sql}");
        }
        Ok(())
    }

    #[test]
    fn bound_temporal_values_keep_the_declared_precision() {
        use mysql::consts::ColumnType::{
            MYSQL_TYPE_DATETIME, MYSQL_TYPE_TIME, MYSQL_TYPE_TIMESTAMP,
        };
        let time = Value::Time(true, 2, 3, 4, 5, 60800);
        assert_eq!(mysql_scalar(time, MYSQL_TYPE_TIME, 4), "-51:04:05.0608");
        let midnight = Value::Date(2025, 1, 1, 0, 0, 0, 0);
        assert_eq!(
            mysql_scalar(midnight, MYSQL_TYPE_DATETIME, 0),
            "2025-01-01 00:00:00"
        );
        let stamp = Value::Date(2025, 1, 1, 12, 34, 56, 7);
        assert_eq!(
            mysql_scalar(stamp, MYSQL_TYPE_TIMESTAMP, 6),
            "2025-01-01 12:34:56.000007"
        );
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
    fn page_timer_only_counts_time_with_buffered_rows() -> Result<()> {
        let job = Job::new("test".into(), "pages".into(), 2_000)?;
        let mut batch = Batch::new(&job);
        batch.begin(vec!["n".into()], 0)?;
        assert!(batch.first_row.is_none());
        batch.add(vec![Some("1".into())])?;
        assert!(batch.first_row.is_some());
        // 模拟同一批内慢速到达的第二行，不依赖线程调度或真实等待。
        batch.first_row = Some(Instant::now() - Duration::from_millis(150));
        batch.add(vec![Some("2".into())])?;
        assert!(batch.first_row.is_none());
        assert_eq!(
            job.store.lock().unwrap().page(0, 0)?["rows"],
            json!([["1"], ["2"]])
        );
        batch.add(vec![Some("3".into())])?;
        batch.flush()?;
        assert!(batch.first_row.is_none());
        batch.begin(vec!["next".into()], 0)?;
        assert!(batch.first_row.is_none());
        batch.add(vec![Some("4".into())])?;
        batch.flush()?;
        let mut store = job.store.lock().unwrap();
        assert_eq!(store.page(0, 1)?["rows"], json!([["3"]]));
        assert_eq!(store.page(1, 0)?["rows"], json!([["4"]]));
        Ok(())
    }

    #[test]
    fn deferred_mysql_bytes_keep_their_column_type() -> Result<()> {
        let job = Job::new("test".into(), "binary".into(), 100_000)?;
        job.store.lock().unwrap().enable_deferred()?;
        let mut batch = Batch::new(&job);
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
        let mut batch = Batch::new(&job);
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

    #[test]
    fn cancelled_spare_stops_before_database_login() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let marker = temp.path().join("started");
        let mut client = Command::new("/bin/sh");
        client
            .args(["-c", r#"echo ready > "$1" && exec /bin/sleep 5"#, "fixture"])
            .arg(&marker);
        let opening = PendingLogin::default();
        let profile = Profile::default();
        thread::scope(|scope| {
            let tunnel = scope.spawn(|| Tunnel::launch(&profile, client, Some(&opening)));
            let started = Instant::now();
            while !marker.exists() && started.elapsed() < Duration::from_secs(2) {
                thread::sleep(Duration::from_millis(5));
            }
            opening.cancel();
            let result = tunnel.join().unwrap();
            assert!(marker.exists());
            assert!(matches!(result, Err(e) if e.to_string() == "Login cancelled"));
        });
        Ok(())
    }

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
            Tunnel::launch(&profile, client, None)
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
