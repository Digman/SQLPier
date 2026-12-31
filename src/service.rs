mod audit;
mod cli;
mod copy;
mod fields;
mod library;
mod mcp_export;
mod mcp_http;
mod mcp_operations;
mod mcp_pool;
mod metadata;
mod pressure;
mod quick;
mod stdio;
mod transport;

pub(crate) use audit::{APPLICATION_ID as AUDIT_APPLICATION_ID, Event as AuditEvent};
pub(crate) use transport::diagnostic;

use crate::{
    catalog::Catalogs,
    db::{DesktopSql, Job, Link, LinkUse, McpScope, Profile},
    mcp,
    policy::ReadSql,
    store::{logical, projection},
};
use anyhow::{Context, Result, bail, ensure};
use security_framework::passwords::{
    delete_generic_password, get_generic_password, set_generic_password,
};
use serde_json::{Value, json};
use std::{
    collections::{HashMap, HashSet, VecDeque},
    env, fs,
    io::{self, Read, Write},
    os::unix::{
        fs::MetadataExt,
        net::{UnixListener, UnixStream},
        process::CommandExt,
    },
    path::{Path, PathBuf},
    process::{Command, Stdio},
    sync::{
        Arc, Mutex, RwLock, Weak,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    thread,
    time::{Duration, Instant},
};
use uuid::Uuid;
const SERVICE: &str = "app.sqlpier.connection";
const FRAME: u64 = 12 << 20;
struct Shared {
    binding: Profile,
    link: Arc<Mutex<Option<Link>>>,
    seen: Instant,
    lease: String,
    latest: Option<StartReceipt>,
}

impl Shared {
    fn check_reconnect(&self) -> Result<()> {
        let link = self
            .link
            .try_lock()
            .map_err(|_| anyhow::anyhow!("请先停止当前查询"))?;
        if let Some(link) = link.as_ref() {
            link.check_reconnect()?;
        }
        Ok(())
    }
}

// Only the last admission may recover its own handles. Keeping it alongside
// the lease makes expiry and close invalidate both under the same lock.
struct StartReceipt {
    request_id: Uuid,
    job: String,
    first: bool,
}

fn request_id(r: &Value) -> Result<Uuid> {
    let id = Uuid::parse_str(field(r, "requestID")?).context("Invalid request ID")?;
    ensure!(
        id.get_version_num() == 4 && id.get_variant() == uuid::Variant::RFC4122,
        "Invalid request ID"
    );
    Ok(id)
}
const RESULT_IDLE: Duration = Duration::from_secs(30 * 60);
// 只有未绑定工作区的直接 RPC 会话需要超时兜底；桌面持有者通过套接字 EOF 释放。
const UNBOUND_IDLE: Duration = Duration::from_secs(60 * 60);
const KEEP_ALIVE: Duration = Duration::from_secs(60);

fn retain_results(jobs: &mut HashMap<String, Arc<Job>>, now: Instant) {
    jobs.retain(|_, job| {
        // A page reader that has acquired the job must get a chance to refresh it.
        Arc::strong_count(job) > 1 || {
            let s = job.store.lock().unwrap();
            !s.finished || now.saturating_duration_since(s.touched) < RESULT_IDLE
        }
    });
}
#[derive(Default)]
struct Profiles {
    file: library::Storage,
    items: Vec<Profile>,
    volatile: HashMap<String, String>,
    // Never included in items, library snapshots, MCP or Keychain operations.
    live: HashMap<String, quick::Entry>,
}
impl Profiles {
    fn locked(&self, profile: &Profile) -> bool {
        !profile.remember
            && !profile.is_live()
            && !profile.is_sqlite()
            && !self.volatile.contains_key(&profile.id)
    }
    fn describe(&self, profile: &Profile) -> Value {
        let mut value = json!(profile);
        value.as_object_mut().unwrap().remove("mcpSqlWrite");
        value["mcp"] = json!(profile.mcp.enabled());
        value["mcpScope"] = json!(profile.mcp.scope());
        value["mcpOperations"] = json!(profile.mcp.operations);
        value["locked"] = json!(self.locked(profile));
        value
    }
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct AccessTarget {
    id: String,
    revision: u64,
    view_revision: u64,
    access_revision: u64,
    expected_scope: McpScope,
}

fn advance_access_revision(profile: &mut Profile) -> Result<()> {
    profile.access_revision = profile
        .access_revision
        .checked_add(1)
        .context("Invalid revision")?;
    Ok(())
}

fn set_access(profile: &mut Profile, scope: McpScope) -> Result<()> {
    advance_access_revision(profile)?;
    profile.mcp = scope.into();
    Ok(())
}

pub struct State {
    root: PathBuf,
    desktop_owner: Option<u32>,
    catalogs: Catalogs,
    copies: copy::Registry,
    metadata: Mutex<metadata::Pool>,
    mcp_pool: Mutex<mcp_pool::Pool>,
    mcp_http: Mutex<mcp_http::Http>,
    stdio: stdio::Bridges,
    previews: Mutex<Vec<mcp_operations::Preview>>,
    profiles: Mutex<Profiles>,
    jobs: Mutex<HashMap<String, Arc<Job>>>,
    reads: Mutex<Vec<Weak<Job>>>,
    sessions: Mutex<HashMap<(String, String), Shared>>,
    audit: Mutex<audit::Audit>,
    pub activity: mcp::Activity,
    requests: RwLock<()>,
    quit: AtomicBool,
    workers: AtomicUsize,
    replying: AtomicUsize,
    channels: AtomicUsize,
}
fn root_path() -> Result<PathBuf> {
    let path = env::var_os("SQLPIER_HOME")
        .map(PathBuf::from)
        .unwrap_or_else(|| {
            PathBuf::from(env::var_os("HOME").unwrap_or_default())
                .join("Library/Application Support/SQLPier/Library")
        });
    ensure!(path.is_absolute(), "需要绝对路径");
    Ok(path)
}

fn ensure_directory(path: &Path, create: bool) -> Result<bool> {
    if create {
        fs::create_dir_all(path)?;
    }
    let meta = match fs::symlink_metadata(path) {
        Ok(meta) => meta,
        Err(e) if !create && e.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(e) => return Err(e.into()),
    };
    ensure!(
        meta.is_dir() && meta.uid() == unsafe { libc::geteuid() },
        "数据目录权限无效"
    );
    ensure!(
        meta.mode() & 0o077 == 0,
        "SQLPIER_HOME must be a private directory (0700)"
    );
    Ok(true)
}
pub fn field<'a>(v: &'a Value, k: &str) -> Result<&'a str> {
    v[k].as_str()
        .filter(|s| !s.is_empty())
        .with_context(|| format!("缺少 {k}"))
}

// A versioned operation requires explicit support. Older services reject it before
// dispatch, even on the one-shot transport. Public RPC names remain available.
fn operation(op: &str) -> &str {
    match op {
        "desktop.1.start" | "desktop.1.fieldWrite" | "cli.2.start" => "start",
        "desktop.1.query" => "query",
        "desktop.1.schemaRead" => "schemaRead",
        other => other,
    }
}

// Both standalone clients and persistent desktop channels submit these requests.
// Reject invalid SQL before acquiring credentials, a lease or a new start receipt.
fn check_query(request: &Value) -> Result<()> {
    if matches!(
        request["op"].as_str().map(operation),
        Some("query" | "start")
    ) {
        crate::policy::check_sql_size(field(request, "sql")?)?;
    }
    Ok(())
}

fn key(p: &Profile) -> String {
    if p.revision == 0 {
        format!("sqlpier-{}", p.id)
    } else {
        format!("sqlpier-{}-{}", p.id, p.revision)
    }
}
/// 由本机套接字或 MCP 桥指定，业务参数不能选择来源。只有显式保留的
/// 本机任务可通过同一私有服务的后续 CLI 命令访问。确认始终绑定原通道。
#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Caller {
    Stdio(Uuid),
    Http(Uuid),
    Cli(Uuid),
    CliTask(Uuid),
}

impl Caller {
    pub(crate) fn id(self) -> Uuid {
        match self {
            Self::Stdio(id) | Self::Http(id) | Self::Cli(id) | Self::CliTask(id) => id,
        }
    }

    pub(crate) fn local(self) -> bool {
        matches!(self, Self::Cli(_) | Self::CliTask(_))
    }

    pub(crate) fn owns(self, task: Self) -> bool {
        // Only a CLI command can pick up a retained task on a new channel.
        // The task registry also matches the original profile.
        self == task || matches!((self, task), (Self::Cli(_), Self::CliTask(_)))
    }

    fn current(self, now: &Profile, snapshot: &Profile) -> bool {
        if self.local() {
            now.id == snapshot.id && now.revision == snapshot.revision
        } else {
            same_mcp_grant(now, snapshot)
        }
    }
}

fn same_mcp_grant(p: &Profile, snapshot: &Profile) -> bool {
    p.id == snapshot.id
        && p.mcp.enabled()
        && p.mcp == snapshot.mcp
        && p.revision == snapshot.revision
        && p.access_revision == snapshot.access_revision
}

fn keypass(p: &Profile, store: &Profiles) -> Result<String> {
    if p.is_live() {
        store.live_password(&p.id)
    } else if p.remember {
        Ok(String::from_utf8(
            get_generic_password(SERVICE, &key(p)).context("无法读取钥匙串，请重新保存连接")?,
        )?)
    } else if p.is_sqlite() {
        Ok(String::new())
    } else {
        store
            .volatile
            .get(&p.id)
            .cloned()
            .context("需要重新输入密码，当前服务未保存凭据")
    }
}
fn new_profile(value: &Value) -> Result<Profile> {
    let mut profile: Profile = serde_json::from_value(value.clone())?;
    if value.get("readonly").is_none() {
        profile.readonly = profile.environment == "Production";
    }
    profile.view_revision = 0;
    profile.access_revision = 0;
    profile.mcp = Default::default();
    Ok(profile)
}

fn check_view_revision(old: &Profile, request: &Value) -> Result<()> {
    let version = match request.get("viewRevision") {
        None => 0,
        Some(value) => value.as_u64().context("Invalid profile")?,
    };
    ensure!(
        version == old.view_revision,
        "配置已更新，请重新打开连接管理"
    );
    Ok(())
}

/// Use the same full snapshot for preflight and commit, including SSH, TLS,
/// production, read-only and Keychain settings omitted by an editing client.
fn edited_profile(old: &Profile, r: &Value) -> Result<Profile> {
    ensure!(
        r["revision"].as_u64() == Some(old.revision),
        "配置已更新，请重新打开连接管理"
    );
    check_view_revision(old, r)?;
    let mut values = json!(old);
    let patch = r["profile"].as_object().context("Invalid profile")?;
    for (name, value) in patch {
        if !matches!(
            name.as_str(),
            "id" | "revision"
                | "viewRevision"
                | "accessRevision"
                | "mcp"
                | "mcpScope"
                | "mcpSqlWrite"
                | "mcpOperations"
        ) {
            values[name] = value.clone();
        }
    }
    let updated: Profile = serde_json::from_value(values)?;
    ensure!(
        updated.sqlite.is_empty() == old.sqlite.is_empty(),
        "不能更改数据库类型"
    );
    updated.check()?;
    Ok(updated)
}
impl State {
    #[cfg(test)]
    pub fn new(root: PathBuf) -> Result<Arc<Self>> {
        Self::open(root, None)
    }
    fn open(root: PathBuf, desktop_owner: Option<u32>) -> Result<Arc<Self>> {
        let profiles = Profiles::load(&root)?;
        Ok(Arc::new(Self {
            audit: Mutex::new(audit::Audit::new(&root)),
            root,
            desktop_owner,
            catalogs: Catalogs::default(),
            copies: copy::Registry::default(),
            metadata: Mutex::default(),
            mcp_pool: Mutex::default(),
            mcp_http: Mutex::default(),
            stdio: stdio::Bridges::default(),
            previews: Mutex::default(),
            profiles: Mutex::new(profiles),
            jobs: Mutex::default(),
            reads: Mutex::default(),
            sessions: Mutex::default(),
            activity: mcp::Activity::default(),
            requests: RwLock::new(()),
            quit: AtomicBool::new(false),
            workers: AtomicUsize::new(0),
            replying: AtomicUsize::new(0),
            channels: AtomicUsize::new(0),
        }))
    }
    fn list(&self) -> Value {
        let store = self.profiles.lock().unwrap();
        Value::Array(store.items.iter().map(|p| store.describe(p)).collect())
    }

    pub(crate) fn mcp_connections(&self) -> Value {
        let store = self.profiles.lock().unwrap();
        let profiles = store
            .items
            .iter()
            .filter(|p| p.mcp.enabled())
            .map(|p| {
                let sqlite = p.is_sqlite();
                json!({
                    "id":p.id, "name":p.name, "database":if sqlite {"main"} else {&p.database},
                    "environment":p.environment, "locked":store.locked(p), "scope":p.mcp.scope(),
                    "engine":if sqlite {"sqlite"} else {"mysql"}, "readOnly":!p.mcp_writable(),
                    "operations":p.mcp.operations
                })
            })
            .collect();
        Value::Array(profiles)
    }
    pub(crate) fn operation_profile(&self, client: Caller, id: &str) -> Result<Profile> {
        self.profiles
            .lock()
            .unwrap()
            .items
            .iter()
            .find(|p| p.id == id && (client.local() || p.mcp.enabled()))
            .cloned()
            .context("Connection is not shared")
    }

    /// 在撤权使用的同一把锁下核对并登记，旧快照不能跟随撤权后重新共享的连接。
    pub(crate) fn admit(
        &self,
        client: Caller,
        snapshot: &Profile,
        name: &str,
    ) -> Result<Arc<mcp::Ticket>, mcp::Problem> {
        let profiles = self.profiles.lock().unwrap();
        if !profiles.items.iter().any(|p| client.current(p, snapshot)) {
            return Err(mcp::Problem::NotShared);
        }
        self.activity
            .register(client, &snapshot.id, name)
            .map_err(|_| mcp::Problem::Busy)
    }

    fn profile(&self, id: &str, is_mcp: bool) -> Result<(Profile, String)> {
        Self::resolve(&self.profiles.lock().unwrap(), id, is_mcp)
    }

    fn resolve(store: &Profiles, id: &str, is_mcp: bool) -> Result<(Profile, String)> {
        let mut p = if is_mcp {
            store.items.iter().find(|p| p.id == id && p.mcp.enabled())
        } else {
            store.desktop(id)
        }
        .context("连接不存在或未授权")?
        .clone();
        p.readonly |= is_mcp;
        let pass = keypass(&p, store);
        let pass = if is_mcp {
            pass.context("MCP credentials unavailable")?
        } else {
            pass?
        };
        Ok((p, pass))
    }
    // Reuse may name a previous profile only for the identical authentication
    // endpoint. The desktop never receives that profile's password.
    fn edit_password(store: &Profiles, r: &Value, p: &Profile) -> Result<String> {
        if r["reuse"] != true {
            return Ok(r["password"].as_str().unwrap_or("").to_owned());
        }
        let id = field(r, "id")?;
        let old = store
            .items
            .iter()
            .find(|old| old.id == id && id != "demo")
            .context("连接不存在")?;
        ensure!(
            r["revision"].as_u64() == Some(old.revision),
            "配置已更新，请重新打开连接管理"
        );
        ensure!(
            p.sqlite.is_empty()
                && old.sqlite.is_empty()
                && old.host == p.host
                && old.port == p.port
                && old.user == p.user
                && old.ssh == p.ssh
                && old.tls == p.tls
                && old.ca == p.ca,
            "连接地址、账号或传输已变更，请重新输入密码"
        );
        keypass(old, store)
    }
    // Called with profiles locked, in the same lock order as start().
    fn require_idle(&self, id: &str) -> Result<()> {
        ensure!(!self.catalogs.busy(Some(id)), "请先停止当前查询");
        ensure!(
            !self
                .jobs
                .lock()
                .unwrap()
                .values()
                .any(|j| j.profile == id && !j.store.lock().unwrap().finished),
            "请先停止当前查询"
        );
        ensure!(
            !self
                .sessions
                .lock()
                .unwrap()
                .keys()
                .any(|(pid, _)| pid == id),
            "请先关闭此连接的所有标签页"
        );
        Ok(())
    }
    /// Commit one reviewed set only. Revocations make all prior task handles
    /// unavailable before another caller can observe the new profile snapshot.
    fn permissions(&self, r: &Value) -> Result<Value> {
        let scope: McpScope = serde_json::from_value(r["scope"].clone()).context("授权请求无效")?;
        let write = scope == McpScope::Write;
        ensure!(
            r.as_object()
                .is_some_and(|o| o.len() == 3 + usize::from(write))
                && (!write || r["confirmWrite"] == true),
            "授权请求无效"
        );
        let enabled = scope != McpScope::Off;
        let targets = r["targets"].as_array().context("授权请求无效")?;
        let mut closing = Vec::new();
        let mut store = self.profiles.lock().unwrap();
        ensure!(
            !targets.is_empty() && targets.len() <= store.items.len(),
            "授权请求无效"
        );
        let positions: HashMap<_, _> = store
            .items
            .iter()
            .enumerate()
            .map(|(idx, p)| (p.id.as_str(), idx))
            .collect();
        let mut unique = HashSet::new();
        let mut items = store.items.clone();
        let mut receipt = Vec::with_capacity(targets.len());
        let mut changes = Vec::with_capacity(targets.len());
        let mut grants_access = false;
        for value in targets {
            ensure!(value.is_object(), "授权请求无效");
            let t: AccessTarget = serde_json::from_value(value.clone())
                .map_err(|_| anyhow::anyhow!("授权请求无效"))?;
            let idx = *positions
                .get(t.id.as_str())
                .context("授权列表已变更，请刷新")?;
            ensure!(unique.insert(idx), "授权请求无效");
            let p = &mut items[idx];
            ensure!(
                p.revision == t.revision
                    && p.view_revision == t.view_revision
                    && p.access_revision == t.access_revision
                    && p.mcp.scope() == t.expected_scope
                    && scope != t.expected_scope,
                "授权列表已变更，请刷新"
            );
            ensure!(!write || p.allows_mcp_writes(), "连接只读，不能开启写入");
            grants_access |= scope > t.expected_scope;
            set_access(p, scope)?;
            changes.push(idx);
            receipt.push(json!({"id":p.id,"mcp":enabled,"mcpScope":scope,"accessRevision":p.access_revision}));
        }
        store.file.save_access(&self.root, &items, grants_access)?;
        store.items = items;
        for idx in changes {
            let id = &store.items[idx].id;
            self.forget_mcp(id, &mut closing);
            self.activity.revoke_mcp(id);
        }
        drop(store);
        let action = match scope {
            McpScope::Off => "revoke_access",
            McpScope::Write => "share_sql_write",
            McpScope::Read => "share_read_only",
            McpScope::Schema => "share_schema",
            McpScope::Sample => "share_sample",
        };
        let events: Vec<_> = receipt
            .iter()
            .map(|row| AuditEvent::local(row["id"].as_str().unwrap(), action, true))
            .collect();
        self.audit.lock().unwrap().record(&events);
        Ok(Value::Array(receipt))
    }

    fn change(&self, r: &Value, op: &str) -> Result<Value> {
        let mut closing = Vec::new();
        let mut store = self.profiles.lock().unwrap();
        let mut items = store.items.clone();
        if matches!(op, "save" | "save_locked" | "update") {
            let mut p: Profile;
            let previous = if op == "update" {
                let id = field(r, "id")?;
                ensure!(id != "demo", "内置示例不可编辑");
                let index = items
                    .iter()
                    .position(|p| p.id == id)
                    .context("连接不存在")?;
                let old = items[index].clone();
                // Do not let a stale dialog silently revoke an intervening MCP grant.
                let expected = match r.get("expectedMCP") {
                    None => false,
                    Some(v) => v.as_bool().context("Invalid profile")?,
                };
                ensure!(
                    old.mcp.enabled() == expected,
                    "配置已更新，请重新打开连接管理"
                );
                p = edited_profile(&old, r)?;
                // 直接使用收藏 ID 的会话需要先关闭。独立工作区持有原绑定，不能在这里断开。
                if let Some(access) = r.get("accessRevision") {
                    ensure!(
                        access.as_u64() == Some(old.access_revision),
                        "配置已更新，请重新打开连接管理"
                    );
                }
                self.require_idle(id)?;
                ensure!(
                    !p.sqlite.is_empty() || r["reuse"] == true || r["password"].is_string(),
                    "请明确是否保留密码"
                );
                p.id = id.into();
                p.revision = old.revision.checked_add(1).context("Invalid revision")?;
                Some((index, old))
            } else {
                ensure!(r["reuse"] != true, "复制连接不能复用密码");
                p = new_profile(&r["profile"])?;
                p.check()?;
                p.id = Uuid::new_v4().to_string();
                p.revision = 0;
                None
            };
            // Offline copies can postpone authentication until the user opens the copy.
            let deferred = op == "save_locked";
            if op == "save" && p.sqlite.is_empty() {
                ensure!(r["password"].is_string(), "缺少密码");
            }
            ensure!(
                !deferred
                    || (previous.is_none()
                        && p.sqlite.is_empty()
                        && !p.remember
                        && r.get("password").is_none()),
                "Invalid profile"
            );
            if p.mcp.enabled() {
                set_access(&mut p, McpScope::Off)?;
            }
            if !p.sqlite.is_empty() {
                p.sqlite = fs::canonicalize(&p.sqlite)?
                    .into_os_string()
                    .into_string()
                    .map_err(|_| anyhow::anyhow!("无效文件名"))?;
                p.host = "SQLite".into();
                p.user.clear();
                p.port = 0;
                p.ca.clear();
                p.database = "main".into();
                p.remember = false;
                p.tls = false;
                p.ssh.clear();
            }
            let pass = Self::edit_password(&store, r, &p)?;
            if p.remember {
                set_generic_password(SERVICE, &key(&p), pass.as_bytes())?
            }
            if let Some((i, _)) = &previous {
                items[*i] = p.clone()
            } else {
                items.push(p.clone())
            }
            if let Err(e) = store.file.save_profile(
                &self.root,
                &items,
                &p.id,
                r.get("folder"),
                previous.is_none(),
            ) {
                if p.remember {
                    delete_generic_password(SERVICE, &key(&p))
                        .context("写入配置失败，需检查钥匙串")?;
                }
                return Err(e);
            }
            if previous.is_some() {
                store.invalidate_catalog(self, &p.id);
                self.forget_profile(&p.id, &mut closing);
                self.activity.revoke(&p.id);
            }
            if p.remember || deferred {
                store.volatile.remove(&p.id);
            } else {
                store.volatile.insert(p.id.clone(), pass);
            }
            store.items = items;
            let mut reply = store.describe(&p);
            if let Some((_, old)) = previous
                && old.remember
                && delete_generic_password(SERVICE, &key(&old)).is_err()
            {
                reply["credentialCleanupRequired"] = json!(true);
            }
            return Ok(reply);
        }
        let id = field(r, "id")?;
        let pos = items
            .iter()
            .position(|p| p.id == id)
            .context("连接不存在")?;
        match op {
            "presentation" => {
                // Never merge a profile patch into an active connection.
                // 环境标签不改变读写权限。修改 readonly 仍须走完整更新或重连。
                ensure!(id != "demo", "内置示例不可编辑");
                ensure!(
                    r.as_object().is_some_and(|m| m.keys().all(|k| matches!(
                        k.as_str(),
                        "op" | "id" | "revision" | "viewRevision" | "name" | "mode" | "environment"
                    ))),
                    "Invalid profile"
                );
                let entry = &mut items[pos];
                ensure!(
                    r["revision"].as_u64() == Some(entry.revision)
                        && r["viewRevision"].as_u64() == Some(entry.view_revision),
                    "配置已更新，请重新打开连接管理"
                );
                let name = field(r, "name")?;
                let mode = field(r, "mode")?;
                ensure!(!name.trim().is_empty(), "Invalid profile");
                ensure!(matches!(mode, "Auto" | "Manual"), "未知加载模式");
                entry.name = name.to_owned();
                entry.mode = mode.to_owned();
                if r.get("environment").is_some() {
                    entry.environment = field(r, "environment")?.to_owned();
                }
                entry.check_settings()?;
                entry.view_revision = entry
                    .view_revision
                    .checked_add(1)
                    .context("Invalid revision")?;
                store.file.save(&self.root, &items, None)?;
                store.items = items;
                return Ok(store.describe(&store.items[pos]));
            }
            "unlock" => {
                check_view_revision(&items[pos], r)?;
                ensure!(
                    items[pos].revision == r["revision"].as_u64().unwrap_or_default(),
                    "配置已更新，请重新打开连接管理"
                );
                ensure!(!items[pos].remember, "已由钥匙串管理");
                let pass = r["password"].as_str().context("缺少密码")?;
                if store.volatile.get(id).is_some_and(|old| old != pass) {
                    ensure!(!self.catalogs.busy(Some(id)), "请先停止当前查询");
                    store.invalidate_catalog(self, id);
                    self.forget_profile(id, &mut closing);
                    self.activity.credentials_changed(id);
                }
                store.volatile.insert(id.to_owned(), pass.into());
                store.file.changed(&self.root);
                return Ok(json!(true));
            }
            "remove" => {
                check_view_revision(&items[pos], r)?;
                ensure!(
                    r["revision"].as_u64().unwrap_or_default() == items[pos].revision,
                    "配置已更新，请重新打开连接管理"
                );
                ensure!(id != "demo", "内置示例无需删除");
                ensure!(!store.bound_to(id), "请先关闭此连接的所有标签页");
                self.require_idle(id)?;
                items.remove(pos);
            }
            _ => bail!("不支持的操作"),
        }
        store.file.save_without(&self.root, &items, id)?;
        self.forget_profile(id, &mut closing);
        self.activity.revoke(id);
        let previous = std::mem::replace(&mut store.items, items);
        self.catalogs.forget(&self.root, id);
        store.volatile.remove(id);
        if previous[pos].remember {
            delete_generic_password(SERVICE, &key(&previous[pos]))
                .context("已移除连接，但旧钥匙串项目未删除")?
        }
        Ok(json!(true))
    }
    pub(crate) fn log(&self, event: AuditEvent<'_>) {
        self.audit.lock().unwrap().record(&[event]);
    }
    /// 桌面同步读取只使用新连接，过期版本不能跟随收藏切换到另一个目标。
    fn read_job(&self, j: Arc<Job>, sql: &str, revision: Option<u64>) -> Result<Value> {
        let (mut p, pass) = self.profile(&j.profile, false)?;
        ensure!(
            revision.is_none_or(|v| v == p.revision),
            "配置已更新，请重新打开连接管理"
        );
        ensure!(!j.cancel.load(Ordering::Acquire), "Access revoked");
        p.readonly = true;
        let read = crate::policy::desktop_read(sql, p.is_sqlite())?;
        let mut link = Link::open(&p, pass, LinkUse::OneShot)?;
        Self::read_rows(&mut link, &j, &read, false, &[])
    }

    fn read_rows(
        link: &mut Link,
        j: &Job,
        sql: &ReadSql<'_>,
        detailed_schema: bool,
        params: &[Value],
    ) -> Result<Value> {
        j.store.lock().unwrap().rows_only()?;
        link.execute_read(sql, j, params)?;
        j.done(None);
        let mut s = j.store.lock().unwrap();
        // Fixed schema queries include index attributes beyond the first eight columns.
        // They still use the same encoded byte budget as other metadata calls.
        if s.total > 1000 && !detailed_schema {
            ensure!(
                s.page(0, 0)?["columns"]
                    .as_array()
                    .is_some_and(|c| c.len() <= 8),
                "元数据列数过多"
            )
        }
        s.all()
    }
    fn reap(&self, now: Instant) {
        self.catalogs.reap(now);
        self.copies.reap(now);
        retain_results(&mut self.jobs.lock().unwrap(), now);
        // Release the map lock before dropping connections, rolling back any
        // open transactions or waiting for SSH children to terminate.
        let expired: Vec<_> = self
            .sessions
            .lock()
            .unwrap()
            .extract_if(|_, tab| {
                !tab.binding.is_live()
                    && Arc::strong_count(&tab.link) == 1
                    && now.saturating_duration_since(tab.seen) >= UNBOUND_IDLE
            })
            .collect();
        drop(expired);
        self.activity.reap();
        self.mcp_http.lock().unwrap().reap_sessions();
        if let Ok(mut audit) = self.audit.try_lock() {
            audit.prune();
        }
    }
    /// 网络等待不占服务循环或会话表锁。工作区使用弱引用，避免心跳延长
    /// 已关闭标签的寿命。独立命令的探测和到期时间由读取池单独计算。
    fn keep_alive(
        &self,
        now: Instant,
        workers: &mut Vec<thread::JoinHandle<()>>,
    ) -> Option<Duration> {
        workers.retain(|worker| !worker.is_finished());
        self.keep_cli_alive(now, workers);
        let mut due = Vec::new();
        let mut wait = None;
        for tab in self.sessions.lock().unwrap().values_mut() {
            if !tab.binding.is_live()
                || tab.binding.is_sqlite()
                || Arc::strong_count(&tab.link) != 1
            {
                continue;
            }
            if now.saturating_duration_since(tab.seen) >= KEEP_ALIVE {
                tab.seen = now;
                due.push(Arc::downgrade(&tab.link));
            }
            let left = KEEP_ALIVE.saturating_sub(now.saturating_duration_since(tab.seen));
            wait = Some(wait.map_or(left, |w: Duration| w.min(left)));
        }
        for weak in due {
            spawn_heartbeat(workers, move || {
                if let Some(link) = weak.upgrade()
                    && let Ok(mut slot) = link.try_lock()
                    && Arc::strong_count(&link) == 2
                    && let Some(conn) = slot.as_mut()
                {
                    conn.keep_alive();
                }
            });
        }
        wait
    }
    fn finish_session(&self, job: &Job) {
        let key = (job.profile.clone(), job.session.clone());
        if let Some(tab) = self.sessions.lock().unwrap().get_mut(&key) {
            tab.seen = Instant::now();
        }
    }
    /// With the listener closed and all dispatched requests drained, no new
    /// jobs can start. Normal quits have already checked that every job is
    /// idle. A lost owner can leave running jobs or a pooled channel holding
    /// State alive, so explicitly release the links (including SSH children).
    fn finish_desktop(&self) {
        self.trim_metadata(true);
        let sessions = std::mem::take(&mut *self.sessions.lock().unwrap());
        drop(sessions);
        let desktop: Vec<_> = self
            .jobs
            .lock()
            .unwrap()
            .values()
            .filter(|job| !job.store.lock().unwrap().finished)
            .cloned()
            .collect();
        for job in &desktop {
            job.cancel.store(true, Ordering::Release);
        }
        // Only the first caller can send a control request. A credential change
        // cancels fixed reads locally without opening a connection with the old password.
        let background: Vec<_> = self
            .catalogs
            .pending_jobs()
            .into_iter()
            .chain(self.activity.pending_jobs())
            .filter(|job| !job.cancel.swap(true, Ordering::AcqRel))
            .collect();
        for job in &desktop {
            let _ = job.stop_desktop();
        }
        for job in background {
            let _ = job.stop();
        }
        while desktop
            .iter()
            .any(|job| !job.store.lock().unwrap().finished)
            || self.catalogs.busy(None)
            || self.activity.begin_shutdown().is_err()
        {
            thread::sleep(Duration::from_millis(20));
        }
    }
    /// A transient read owns a fresh read-only connection, never a user's
    /// transaction or lease. Only finished results can be released.
    fn start(self: &Arc<Self>, r: &Value) -> Result<Value> {
        let id = field(r, "id")?.to_owned();
        let terminal = r["op"] == "cli.2.start";
        if terminal {
            ensure!(
                id.starts_with("workspace:")
                    && r.as_object()
                        .is_some_and(|map| map.keys().all(|key| matches!(
                            key.as_str(),
                            "op" | "id"
                                | "revision"
                                | "session"
                                | "lease"
                                | "database"
                                | "sql"
                                | "requestID"
                                | "confirmed"
                        )))
                    && r["revision"].is_u64()
                    && r["database"]
                        .as_str()
                        .is_some_and(|db| db.is_empty() || mcp::valid_name(db))
                    && r["confirmed"].is_boolean()
                    && (r["confirmed"] != true || r.get("requestID").is_some()),
                "Invalid terminal request"
            );
        }
        let transient = r["transient"] == true;
        let receipt = if r.get("requestID").is_some() {
            ensure!(!transient, "Invalid transient read");
            Some(request_id(r)?)
        } else {
            None
        };
        let session = if transient {
            ensure!(
                r["confirmed"] != true && r["lease"].as_str().unwrap_or("").is_empty(),
                "Invalid transient read"
            );
            Uuid::new_v4().to_string()
        } else {
            field(r, "session")?.to_owned()
        };
        let sql = field(r, "sql")?;
        // Only the holder of the original lease can keep using its live link after
        // an external edit. It cannot reconnect it with new or saved credentials.
        let lease = r["lease"].as_str().unwrap_or("");
        let binding = if lease.is_empty() {
            None
        } else {
            self.sessions
                .lock()
                .unwrap()
                .get(&(id.clone(), session.clone()))
                .filter(|tab| tab.lease == lease)
                .map(|tab| tab.binding.clone())
        };
        let pinned = binding.is_some();
        let (mut p, pass) = if let Some(old) = binding {
            (old, String::new())
        } else {
            self.profile(&id, false)?
        };
        if let Some(db) = r["database"].as_str().filter(|s| terminal || !s.is_empty())
            && !p.is_sqlite()
        {
            p.database = db.to_string();
            // The browser filter is checked on save. Query tabs can select
            // another database explicitly, subject to the server's permissions.
            p.databases.clear();
        }
        ensure!(
            p.revision == r["revision"].as_u64().unwrap_or_default(),
            "配置已更新，请重新打开连接管理"
        );
        p.readonly |= transient;
        let ro = p.readonly || r["confirmed"] != true;
        // The editor flag describes the source of an opt-in profile. It
        // grants no access on its own and never overrides a read-only profile.
        let collect = !transient
            && r["profileQuery"] == true
            && (r["confirmed"] != true || r["editorRun"] == true);
        let sqlite = p.is_sqlite();
        if terminal && sqlite {
            ensure!(r["database"] == "main", "Invalid SQLite database");
        }
        let report = transient && crate::policy::desktop_report(sql, sqlite);
        let editor = !transient && (terminal || r["editorRun"] == true);
        let field_write = r["op"] == "desktop.1.fieldWrite";
        if field_write {
            ensure!(
                pinned
                    && p.is_live()
                    && !ro
                    && !editor
                    && receipt.is_some()
                    && sql.starts_with("UPDATE ")
                    && r.get("ddlEscapes").is_none()
                    && r.get("deferCells").is_none()
                    && r.get("tableCells").is_none(),
                "Invalid field update"
            );
        }
        let sql = if r.get("ddlEscapes").is_some() {
            ensure!(
                r["ddlEscapes"] == true
                    && !ro
                    && !editor
                    && !sqlite
                    && lease.is_empty()
                    && receipt.is_some(),
                "Invalid desktop statement"
            );
            crate::policy::check_sql_size(sql)?;
            DesktopSql::Schema(sql.to_owned())
        } else if report {
            DesktopSql::Report(sql.to_owned())
        } else if ro {
            DesktopSql::Read(crate::policy::desktop_read(sql, sqlite)?.into_owned())
        } else if terminal {
            DesktopSql::Interactive(crate::policy::interactive(sql, sqlite)?.into_owned())
        } else {
            DesktopSql::Interactive(sql.to_owned())
        };
        let token = Uuid::new_v4().to_string();
        let rows = if terminal { mcp::QUERY_ROWS } else { 2_000_000 };
        let j = Job::new(id.clone(), session.clone(), rows)?;
        if r["tableCells"] == true {
            // 仅改变桌面表数据的结果布局，不改变只读检查、租约或写入回执。
            ensure!(
                r["op"] == "desktop.1.start"
                    && r["confirmed"] == false
                    && (transient || pinned)
                    && !report
                    && r["editorRun"] != true
                    && receipt.is_none()
                    && r["deferCells"] != true,
                "Invalid table read"
            );
            j.store.lock().unwrap().enable_table_cells()?;
        } else if r["deferCells"] == true {
            ensure!(!transient, "Invalid transient read");
            j.store.lock().unwrap().enable_deferred()?;
        }
        let fallback = if let Some(full) = r.get("tableFields") {
            ensure!(
                transient && r["tableCells"] == true && p.is_live(),
                "Invalid table read"
            );
            let full = full.as_str().context("Invalid table read")?;
            crate::policy::check_sql_size(full)?;
            Some(DesktopSql::Read(
                crate::policy::desktop_read(full, sqlite)?.into_owned(),
            ))
        } else {
            None
        };
        let audit_source;
        let audit_origin;
        let (link, lease) = {
            let profiles = self.profiles.lock().unwrap();
            // Capture the stable favorite while admitted, even if EOF precedes
            // the terminal status. A runtime handle must not appear in audit.
            let workspace = profiles.live.get(&id);
            audit_source = workspace.and_then(|e| e.source.clone());
            audit_origin = workspace.and_then(|e| e.terminal);
            ensure!(terminal == audit_origin.is_some(), "Wrong workspace type");
            ensure!(
                (pinned && !p.is_live())
                    || profiles
                        .desktop(&id)
                        .is_some_and(|current| current.revision == p.revision),
                "Connection removed"
            );
            let mut jobs = self.jobs.lock().unwrap();
            ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
            retain_results(&mut jobs, Instant::now());
            ensure!(jobs.len() < 64, "请关闭不再使用的查询页");
            ensure!(
                !jobs.values().any(|job| job.profile == id
                    && job.session == session
                    && !job.store.lock().unwrap().finished),
                "当前标签页仍在运行"
            );
            if transient {
                jobs.insert(token.clone(), j.clone());
                (Arc::default(), String::new())
            } else {
                let mut sessions = self.sessions.lock().unwrap();
                ensure!(
                    sessions.len() < 64 || sessions.contains_key(&(id.clone(), session.clone())),
                    "会话数已达上限"
                );
                let key = (id.clone(), session);
                let expected = r["lease"].as_str().unwrap_or("");
                if let Some(tab) = sessions.get(&key) {
                    ensure!(
                        expected == tab.lease,
                        "Session changed. Open a new query tab."
                    );
                    if let (Some(prev), Some(next)) = (&tab.latest, receipt) {
                        ensure!(prev.request_id != next, "Duplicate request ID");
                    }
                    if field_write {
                        let source = field(r, "uploadJob")?;
                        ensure!(
                            tab.latest.as_ref().is_some_and(|v| v.job == source),
                            "Table field changed"
                        );
                        let preflight = jobs.get(source).context("Table field changed")?;
                        let mut upload = preflight.upload.lock().unwrap();
                        ensure!(
                            upload
                                .as_ref()
                                .zip(receipt)
                                .is_some_and(|(u, id)| u.complete(id)),
                            "Incomplete upload"
                        );
                        *j.bindings.lock().unwrap() = upload.take();
                    }
                } else {
                    ensure!(
                        expected.is_empty(),
                        "Session expired. Verify prior changes and open a new query tab."
                    );
                }
                let tab = sessions.entry(key).or_insert_with(|| Shared {
                    binding: p.clone(),
                    link: Arc::default(),
                    seen: Instant::now(),
                    lease: Uuid::new_v4().to_string(),
                    latest: None,
                });
                tab.seen = Instant::now();
                tab.latest = receipt.map(|request_id| StartReceipt {
                    request_id,
                    job: token.clone(),
                    first: expected.is_empty(),
                });
                jobs.insert(token.clone(), j.clone());
                (tab.link.clone(), tab.lease.clone())
            }
        };
        let state = self.clone();
        let pending = j.clone();
        let result_token = p.is_live().then(|| token.clone());
        let launch = thread::Builder::new()
            .name("sqlpier-query".into())
            .spawn(move || {
                let result = run_background(|| {
                    let mut slot = link
                        .lock()
                        .map_err(|_| anyhow::anyhow!("Session lost. Open a new query tab."))?;
                    ensure!(!j.cancel.load(Ordering::Acquire), "已停止");
                    if slot.is_none() {
                        let pass = if pinned {
                            let (current, password) = state.profile(&p.id, false)?;
                            ensure!(
                                current.revision == p.revision,
                                "Connection changed. Open a new query tab."
                            );
                            password
                        } else {
                            pass
                        };
                        let usage = if report {
                            LinkUse::Report
                        } else {
                            LinkUse::Session
                        };
                        *slot = Some(Link::open(&p, pass, usage)?)
                    }
                    let conn = slot.as_mut().unwrap();
                    let selected = match fallback.as_ref() {
                        Some(full) => match conn.table_origin(&p) {
                            Some(origin) => {
                                let _ = j.table_origin.set(origin);
                                &sql
                            }
                            None => full,
                        },
                        None => &sql,
                    };
                    if terminal
                        && let DesktopSql::Interactive(text) = selected
                        && crate::policy::use_statement(text)
                    {
                        conn.check_reconnect()?;
                    }
                    let result = conn.execute_desktop(selected, &p, &j, collect, editor, || {
                        let store = state.profiles.lock().unwrap();
                        let live = store.live.get(&id).context("Workspace expired")?;
                        ensure!(
                            !state.quit.load(Ordering::Acquire)
                                && live
                                    .source
                                    .as_ref()
                                    .is_none_or(|s| s.current.load(Ordering::Acquire)),
                            "Connection changed"
                        );
                        store.live_password(&id)
                    });
                    if terminal && result.is_err() {
                        conn.refresh_terminal_error(&j);
                    }
                    result
                });
                // Until the worker drops the link it is protected against expiry.
                // Measure idle time from completion, including failed statements.
                if !transient {
                    state.finish_session(&j);
                }
                drop(link);
                let mut event = AuditEvent::local(
                    audit_source.as_ref().map_or(&id, |source| &source.id),
                    if ro { "query" } else { "confirmed_sql" },
                    result.is_ok(),
                );
                event.origin = audit_origin;
                {
                    let store = j.store.lock().unwrap();
                    event.elapsed = Some(store.started.elapsed());
                    event.unknown = store.outcome_unknown;
                    if !ro && event.ok {
                        event.affected = store.audit_affected();
                    }
                }
                state.log(event);
                j.finish_desktop_query(result);
                // The last window may have gone away during a running statement.
                // Keep it observable for shutdown until its terminal result, never replay it.
                if let Some(token) = result_token
                    && !state.profiles.lock().unwrap().live.contains_key(&id)
                {
                    state.jobs.lock().unwrap().remove(&token);
                }
            });
        record_launch(&pending, launch);
        Ok(json!({"job":token,"lease":lease,"resultPage":1}))
    }
    /// This lookup does not perform database work, extend the lease, or
    /// guarantee the outcome of SQL. A missing record is never safe to replay.
    fn receipt(&self, r: &Value) -> Result<Value> {
        let unavailable = "Request receipt unavailable";
        let key = (field(r, "id")?.to_owned(), field(r, "session")?.to_owned());
        let request_id = request_id(r)?;
        let original = r["lease"].as_str().context(unavailable)?;
        let sessions = self.sessions.lock().unwrap();
        let tab = sessions.get(&key).context(unavailable)?;
        let receipt = tab.latest.as_ref().context(unavailable)?;
        let expected = if receipt.first { "" } else { &tab.lease };
        ensure!(
            receipt.request_id == request_id && original == expected,
            unavailable
        );
        Ok(json!({"job":receipt.job, "lease":tab.lease,"resultPage":1}))
    }

    fn open_catalog(&self, r: &Value) -> Result<Value> {
        let id = field(r, "id")?;
        let db = field(r, "database")?;
        let store = self.profiles.lock().unwrap();
        let mut p = store.desktop(id).context("连接不存在")?.clone();
        ensure!(
            r["revision"].as_u64() == Some(p.revision),
            "配置已更新，请重新打开连接管理"
        );
        ensure!(
            id != "demo"
                && p.sqlite.is_empty()
                && !db.contains('\0')
                && db.chars().count() <= 64
                && (p.database.is_empty()
                    || p.database == db
                    || p.databases.iter().any(|name| name == db)),
            "Invalid catalog database"
        );
        let pass = keypass(&p, &store)?;
        p.readonly = true;
        p.database = db.to_owned();
        p.databases.clear();
        self.catalogs.open(
            self.root.clone(),
            p,
            pass,
            r["refresh"] == true,
            r["catalogTicket"].as_str(),
            store.live.get(id).and_then(|e| e.source.clone()),
        )
    }

    fn catalog_request(&self, r: Value) -> Result<Value> {
        let token = field(&r, "catalog")?.to_owned();
        let load = self.catalogs.get(&token)?;
        let current = || -> Result<()> {
            let store = self.profiles.lock().unwrap();
            ensure!(
                store
                    .desktop(&load.id)
                    .is_some_and(|p| { p.revision == load.revision && !store.locked(p) }),
                "Catalog expired"
            );
            Ok(())
        };
        current()?;
        let data = match field(&r, "op")? {
            "catalogWait" => self.catalogs.wait(&load, &r)?,
            "catalogPage" => load.page(r)?,
            "catalogComplete" => load.complete(&r)?,
            "catalogExact" => self
                .catalogs
                .exact(&load, &r, || self.profile(&load.id, false))?,
            _ => bail!("未知动作"),
        };
        current()?;
        ensure!(
            Arc::ptr_eq(&load, &self.catalogs.get(&token)?),
            "Catalog expired"
        );
        Ok(data)
    }

    fn handle(self: &Arc<Self>, r: Value, peer: &UnixStream) -> Result<Value> {
        let op = operation(field(&r, "op")?);
        // A synchronous query or connection test holds no desktop job or lease.
        // Refuse shutdown while a request is executing. A worker admitted just
        // before shutdown must not dispatch work after the stop acknowledgement.
        if matches!(op, "stop" | "desktopQuit") {
            if op == "desktopQuit" {
                ensure!(
                    self.desktop_owner.is_some()
                        && r["owner"].as_u64() == self.desktop_owner.map(u64::from)
                        && r["pid"].as_u64() == Some(u64::from(std::process::id())),
                    "服务进程已变更"
                );
            }
            let _exclusive = self
                .requests
                .try_write()
                .map_err(|_| anyhow::anyhow!("后台仍在处理请求，请稍后再试"))?;
            ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
            if op == "stop" {
                ensure!(
                    self.profiles.lock().unwrap().live.is_empty(),
                    "请先关闭所有查询会话"
                );
            }
            ensure!(!self.catalogs.busy(None), "有运行中的查询");
            ensure!(!self.copies.busy(), "有运行中的查询");
            let jobs = self.jobs.lock().unwrap();
            ensure!(
                jobs.values().all(|j| j.store.lock().unwrap().finished),
                "有运行中的查询"
            );
            drop(jobs);
            let mut sessions = self.sessions.lock().unwrap();
            // Validate the entire reviewed set before releasing any transaction. A busy
            // MCP request, a second client or a stale lease must leave every tab intact.
            if op == "desktopQuit" {
                let tabs = r["tabs"].as_array().context("Invalid desktop sessions")?;
                let mut approved = HashMap::with_capacity(tabs.len());
                for tab in tabs {
                    let key = (field(tab, "id")?, field(tab, "session")?);
                    ensure!(
                        approved.insert(key, field(tab, "lease")?).is_none(),
                        "Invalid desktop sessions"
                    );
                }
                for ((profile, session), tab) in sessions.iter() {
                    let lease = approved
                        .get(&(profile.as_str(), session.as_str()))
                        .context("请先关闭所有查询会话")?;
                    ensure!(
                        *lease == tab.lease,
                        "Session changed. Open a new query tab."
                    );
                }
            } else {
                ensure!(sessions.is_empty(), "请先关闭所有查询会话");
            }
            self.activity.begin_shutdown()?;
            self.quit.store(true, Ordering::Release);
            let closing = std::mem::take(&mut *sessions);
            drop(sessions);
            drop(closing);
            return Ok(json!(true));
        }
        let _request = self.requests.read().unwrap();
        ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
        check_query(&r)?;
        match op {
            "ping" => {
                let http = self.mcp_http.lock().unwrap().status();
                let bridges = self.stdio.count();
                let store = self.profiles.lock().unwrap();
                let shared = store.items.iter().filter(|p| p.mcp.enabled());
                let locked = shared.clone().filter(|p| store.locked(p)).count();
                Ok(json!({
                    "connectionLibrary":true,"auditPage":true,"version":env!("CARGO_PKG_VERSION"), "pid":std::process::id(),
                    "desktopOwner":self.desktop_owner, "mcp":mcp::capabilities(false), "mcpHttp":http,
                    "stdioBridges":bridges,
                    "databaseFilter":true,"transientRead":true,"presentation":true,"objectCatalog":true,
                    "desktopChannel":1, "desktopProtocol":1, "resultProjection":true,"resultPage":1,"catalogPreflight":true,"quickConnect":true,"workspaceBindings":true,
                    "batchPermissions":true,"sqlPermissions":true,"databaseCopy":1,
                    "deferredCells":true, "startReceipt":true, "queryProfiler":true, "editorProfiler":true, "sharedCount":shared.count(), "lockedSharedCount":locked
                }))
            }
            "connectionLibrary" | "setFolders" | "previewConnections" | "importConnections"
            | "exportConnections" | "reloadConnections" => self.library_request(op, &r),
            "checkReconnect" => self.check_reconnect(&r),
            "copyPlan" | "copyStart" | "copyStatus" | "copyReceipt" | "copyCancel"
            | "copyRelease" => self.copy_request(op, &r),
            "catalogOpen" => self.open_catalog(&r),
            "catalogPage" | "catalogWait" | "catalogComplete" | "catalogExact" => {
                self.catalog_request(r)
            }
            "catalogCancel" | "catalogRelease" => self.catalogs.close(&r, op == "catalogRelease"),
            "permissions" => self.permissions(&r),
            "mcpOperations" => self.operation_permissions(r),
            "configureMcpHttp" => mcp_http::configure(self, &r),
            "list" => Ok(self.list()),
            "test" => {
                let (p, pass) = {
                    let store = self.profiles.lock().unwrap();
                    let mut p = if r.get("id").is_some() {
                        let id = field(&r, "id")?;
                        let old = store
                            .items
                            .iter()
                            .find(|i| i.id == id && id != "demo")
                            .context("连接不存在")?;
                        edited_profile(old, &r)?
                    } else {
                        let fresh = new_profile(&r["profile"])?;
                        fresh.check()?;
                        fresh
                    };
                    p.id.clear();
                    let pass = Self::edit_password(&store, &r, &p)?;
                    (p, pass)
                };
                let prepare = r["includeVersion"] == true
                    && r["prepareCatalog"] == true
                    && p.sqlite.is_empty()
                    && !p.database.is_empty()
                    && p.mode == "Auto";
                let mut target = p;
                if prepare {
                    target.readonly = true;
                }
                let started = Instant::now();
                let link = Link::open(&target, pass, LinkUse::OneShot)?;
                if r["includeVersion"] != true {
                    return Ok(json!(true));
                }
                let mut info = json!({
                    "connectMs": started.elapsed().as_millis(),
                    "serverVersion": link.editor_version(),
                });
                if prepare {
                    target.id = r["id"].as_str().unwrap_or_default().to_owned();
                    if let Some(token) = self.catalogs.prepare(target, link) {
                        info["catalogTicket"] = Value::String(token);
                    }
                }
                Ok(info)
            }
            "save" | "save_locked" | "update" | "presentation" | "remove" | "unlock" => {
                self.change(&r, op)
            }
            "audit" | "auditPage" => {
                let legacy = op == "audit";
                self.audit.lock().unwrap().read(r, legacy)
            }
            "activity" => Ok(self.activity.list(None)),
            "mcp" => {
                let client = r["bridge"]
                    .as_str()
                    .and_then(|v| Uuid::parse_str(v).ok())
                    .unwrap_or_else(Uuid::nil);
                Ok(mcp::route(self, &r, client, || self.stdio.observe(peer)))
            }
            "schemaTrim" => {
                self.trim_mcp(true);
                self.trim_metadata(true);
                Ok(json!(true))
            }
            "query" | "schemaRead" => {
                let job = Job::new(field(&r, "id")?.into(), String::new(), 50_000)?;
                {
                    // Synchronous reads have no public job ID. Keep a weak
                    // cancellation handle only for the lifetime of the read.
                    let mut reads = self.reads.lock().unwrap();
                    ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
                    reads.retain(|read| read.strong_count() > 0);
                    reads.push(Arc::downgrade(&job));
                }
                if op == "schemaRead" {
                    return self.read_metadata(job, &r);
                }
                self.read_job(job, field(&r, "sql")?, r["revision"].as_u64())
            }
            "desktop.1.tableField" => self.table_field(&r, peer),
            "desktop.1.fieldUpload" => self.upload_field(&r),
            "start" => self.start(&r),
            "receipt" => self.receipt(&r),
            "close" => {
                let k = (
                    field(&r, "id")?.to_owned(),
                    field(&r, "session")?.to_owned(),
                );
                let mut jobs = self.jobs.lock().unwrap();
                ensure!(
                    !jobs.values().any(|j| j.profile == k.0
                        && j.session == k.1
                        && !j.store.lock().unwrap().finished),
                    "请先停止运行中的查询"
                );
                let mut sessions = self.sessions.lock().unwrap();
                if let Some(tab) = sessions.get(&k) {
                    ensure!(
                        field(&r, "lease")? == tab.lease,
                        "Session changed. Open a new query tab."
                    );
                }
                jobs.retain(|_, j| {
                    if j.profile != k.0 || j.session != k.1 {
                        return true;
                    }
                    j.store.lock().unwrap().release_projection(None);
                    false
                });
                let removed = sessions.remove(&k);
                drop(sessions);
                drop(jobs);
                drop(removed);
                Ok(json!(true))
            }
            "pageBatch" => {
                let mut batch: PageBatch = serde_json::from_value(r["batch"].clone())?;
                batch.validate()?;
                let job = self
                    .jobs
                    .lock()
                    .unwrap()
                    .get(&batch.job)
                    .cloned()
                    .context("结果已过期，请重新执行")?;
                let mut pages = Vec::new();
                let mut size = 0;
                for page in batch.pages {
                    ensure!(!transport::disconnected(peer), "已停止");
                    let item = job
                        .store
                        .lock()
                        .unwrap()
                        .desktop_page(batch.set, page, true, false)?;
                    size += checked_page_size(&item, page)?;
                    pages.push(item);
                    if size >= BATCH_BYTES {
                        break;
                    }
                }
                ensure!(
                    self.jobs
                        .lock()
                        .unwrap()
                        .get(&batch.job)
                        .is_some_and(|j| Arc::ptr_eq(j, &job)),
                    "结果已过期，请重新执行"
                );
                Ok(Value::Array(pages))
            }
            "page" | "resultPage" | "cell" | "cancel" | "release" | "project" | "projectPage"
            | "projectRelease" => {
                let token = field(&r, "job")?;
                let job = self
                    .jobs
                    .lock()
                    .unwrap()
                    .get(token)
                    .cloned()
                    .context("结果已过期，请重新执行")?;
                if matches!(op, "project" | "projectPage" | "projectRelease") {
                    let stopped = || transport::disconnected(peer);
                    if op == "projectRelease" {
                        let id = Uuid::parse_str(field(&r, "view")?)?;
                        job.store.lock().unwrap().release_projection(Some(id));
                        return Ok(json!(true));
                    }
                    let result = if op == "project" {
                        ensure!(r.get("offset").is_none(), "Invalid result page");
                        let query = serde_json::from_value(r["projection"].clone())
                            .context("Invalid result projection")?;
                        projection::project(
                            &job.store,
                            query,
                            logical::Request::parse(&r)?,
                            &stopped,
                        )?
                    } else {
                        let id = Uuid::parse_str(field(&r, "view")?)?;
                        let set = r["set"].as_u64().context("Invalid result set")? as usize;
                        let page = r["page"].as_u64().context("Invalid result page")? as usize;
                        projection::page(
                            &job.store,
                            id,
                            set,
                            page,
                            logical::Request::parse(&r)?,
                            &stopped,
                        )?
                    };
                    ensure!(
                        self.jobs
                            .lock()
                            .unwrap()
                            .get(token)
                            .is_some_and(|j| Arc::ptr_eq(j, &job)),
                        "结果已过期，请重新执行"
                    );
                    return Ok(result);
                }
                if op == "cell" {
                    let request = serde_json::from_value(r).context("Invalid cell request")?;
                    return job.store.lock().unwrap().cell(request);
                }
                if op == "cancel" {
                    job.stop_desktop()?;
                    return Ok(json!(true));
                }
                if op == "release" {
                    let mut jobs = self.jobs.lock().unwrap();
                    let mut store = job.store.lock().unwrap();
                    ensure!(store.finished, "查询未结束");
                    store.release_projection(None);
                    jobs.remove(token);
                    return Ok(json!(true));
                }
                let position = |name: &str| -> Result<usize> {
                    match r.get(name) {
                        None => Ok(0),
                        Some(value) => value
                            .as_u64()
                            .and_then(|n| usize::try_from(n).ok())
                            .context("Invalid result position"),
                    }
                };
                let set = position("set")?;
                let page = position("page")?;
                let logical = if op == "resultPage" {
                    ensure!(
                        r.get("take").is_none()
                            && r.get("set").is_some()
                            && r.get("page").is_some(),
                        "Invalid result page"
                    );
                    Some(logical::Request::parse(&r)?.context("Invalid result page")?)
                } else {
                    None
                };
                if let Some(ms) = r.get("waitMs") {
                    let duration = ms.as_u64().context("Invalid result wait")?.min(1_000);
                    if self.workers.load(Ordering::Acquire) < 16 {
                        job.wait_page(Duration::from_millis(duration), position("observed")?);
                    }
                }
                let mut store = job.store.lock().unwrap();
                if r["skipUnchanged"] == true
                    && !store.finished
                    && r["observed"].as_u64() == Some(store.total as u64)
                {
                    return Ok(json!({"waiting":true,"total":store.total}));
                }
                if let Some(request) = logical {
                    drop(store);
                    let reply = logical::page(
                        &job.store,
                        set,
                        page,
                        request,
                        r["includeAnalysis"] == true,
                        &|| transport::disconnected(peer),
                    )?;
                    ensure!(
                        self.jobs
                            .lock()
                            .unwrap()
                            .get(token)
                            .is_some_and(|j| Arc::ptr_eq(j, &job)),
                        "结果已过期，请重新执行"
                    );
                    return Ok(reply);
                }
                if let Some(take) = r.get("take") {
                    store.window(
                        set,
                        page,
                        take.as_u64().context("Invalid page count")? as usize,
                    )
                } else {
                    store.desktop_page(set, page, r["typed"] == true, r["includeAnalysis"] == true)
                }
            }
            _ => bail!("未知动作"),
        }
    }
}
/// A worker may have executed SQL before losing its reply. Finish its job
/// with an unknown outcome and leave the affected session unusable.
pub(crate) fn run_background<T>(work: impl FnOnce() -> Result<T>) -> Result<T> {
    std::panic::catch_unwind(std::panic::AssertUnwindSafe(work))
        .map_err(|_| anyhow::anyhow!("后台处理异常，操作结果未知，请先核实"))?
}

// The admission receipt already exists. Publish failure on that same job
// so receipt recovery cannot return an indefinitely running handle.
fn record_launch(job: &Job, launch: io::Result<thread::JoinHandle<()>>) {
    if launch.is_err() {
        diagnostic(c"query.launch: thread unavailable");
        job.done(Some("查询线程启动失败，未执行 SQL".into()));
    }
}

fn spawn_heartbeat(
    workers: &mut Vec<thread::JoinHandle<()>>,
    ping: impl FnOnce() + Send + 'static,
) {
    let launch = thread::Builder::new()
        .name("sqlpier-keepalive".into())
        .spawn(ping);
    match launch {
        Ok(worker) => workers.push(worker),
        Err(_) => diagnostic(c"keepalive: thread unavailable"),
    }
}

fn socket(dir: &Path) -> PathBuf {
    dir.join("pier.sock")
}
fn serve(dir: &Path, desktop_owner: Option<u32>) -> Result<()> {
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join("service.lock"))?;
    match lock.try_lock() {
        Ok(()) => (),
        Err(fs::TryLockError::WouldBlock) if desktop_owner.is_some() => {
            // A concurrent launch can own the lock before it binds the socket.
            // Only probe readiness here. Never repeat the desktop request.
            let path = socket(dir);
            for _ in 0..100 {
                if path.exists()
                    && send_request(json!({"op":"status"}), false)
                        .is_ok_and(|r| r["data"]["running"] == true)
                {
                    io::stdout().write_all(b"0")?;
                    return Ok(());
                }
                thread::sleep(Duration::from_millis(25));
            }
            bail!("服务已经运行");
        }
        Err(e) => return Err(e).context("服务已经运行"),
    }
    // The default hook prints panic payloads, which can include database values.
    std::panic::set_hook(Box::new(|_| diagnostic(c"worker: internal exception")));
    let state = State::open(dir.to_owned(), desktop_owner)?;
    let mut watcher = library::Watcher::new(dir)?;
    state.reload_connections();
    let path = socket(dir);
    if path.exists() {
        ensure!(
            std::os::unix::fs::FileTypeExt::is_socket(&fs::symlink_metadata(&path)?.file_type()),
            "套接字路径冲突"
        );
        fs::remove_file(&path)?;
    }
    let listener = UnixListener::bind(&path)?;
    listener.set_nonblocking(true)?;
    state.mcp_http.lock().unwrap().restore(&state);
    if desktop_owner.is_some() {
        // The app retains the only writer of our stdin pipe. A single byte on
        // stdout announces readiness after both the lock and socket are ours.
        let mut ready = io::stdout().lock();
        if let Err(e) = ready.write_all(b"1").and_then(|_| ready.flush()) {
            fs::remove_file(path)?;
            return Err(e.into());
        }
    }
    let mut last_reap = Instant::now();
    let mut heartbeats = Vec::new();
    while !state.quit.load(Ordering::Acquire) {
        state.trim_mcp(false);
        state.trim_metadata(false);
        if last_reap.elapsed().as_secs() > 60 {
            last_reap = Instant::now();
            state.reap(last_reap);
        }
        // Poll the socket and the library together, including while clients
        // continuously queue new requests, so edits cannot be starved.
        let next_ping = state.keep_alive(Instant::now(), &mut heartbeats);
        watcher.wait(&listener, &state, next_ping)?;
        if state.quit.load(Ordering::Acquire) {
            break;
        }
        match listener.accept() {
            Ok((stream, _)) => transport::dispatch(&state, stream),
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => continue,
            Err(e) => return Err(e.into()),
        }
    }
    drop(listener);
    let http = state.mcp_http.lock().unwrap().stop();
    state.trim_mcp(true);
    if desktop_owner.is_some() {
        // Owner EOF can interrupt a synchronous read. Signal the driver before
        // waiting for its worker, even when the calling socket has gone away.
        let reads = std::mem::take(&mut *state.reads.lock().unwrap());
        for job in reads.iter().filter_map(Weak::upgrade) {
            job.cancel.store(true, Ordering::Release);
        }
    }
    while state.replying.load(Ordering::Acquire) > 0 {
        thread::sleep(Duration::from_millis(20))
    }
    if let Some(server) = http {
        server.drain();
    }
    let copies = state.copies.begin_shutdown();
    if desktop_owner.is_some() {
        state.finish_desktop();
    }
    for worker in heartbeats.into_iter().chain(copies) {
        let _ = worker.join();
    }
    fs::remove_file(path)?;
    Ok(())
}
pub fn request(req: Value) -> Result<Value> {
    send_request(req, true)
}

// Desktop requests are owned by the app. An MCP bridge is only a client,
// including when an existing client reconnects after the app has quit.
fn send_request(req: Value, allow_start: bool) -> Result<Value> {
    let timeout = if req["op"] == "desktopQuit" || (!allow_start && req["op"] == "receipt") {
        5
    } else {
        160
    };
    timed_request(req, allow_start, Duration::from_secs(timeout))
}

fn timed_request(req: Value, allow_start: bool, timeout: Duration) -> Result<Value> {
    if let Err(error) = check_query(&req) {
        return Ok(transport::failure(error));
    }
    // Escaping the input can increase its size. Check the actual frame before starting a service.
    let mut data = serde_json::to_vec(&req)?;
    ensure!(data.len() < FRAME as usize, "请求过大");
    data.push(b'\n');
    let probe = req["op"] == "status";
    let autostart = allow_start
        && !matches!(
            req["op"].as_str(),
            Some("status" | "stop" | "desktopQuit" | "mcp" | "configureMcpHttp")
        );
    let directory = root_path()?;
    if !ensure_directory(&directory, autostart)? {
        ensure!(probe, "服务未运行");
        return Ok(json!({"ok":true,"data":{"running":false}}));
    }
    let path = socket(&directory);
    let s = match UnixStream::connect(&path) {
        Ok(stream) => stream,
        Err(e)
            if matches!(
                e.kind(),
                io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
            ) =>
        {
            if probe {
                return Ok(json!({"ok":true, "data":{"running":false}}));
            }
            ensure!(autostart, "服务未运行");
            let mut child = Command::new(env::current_exe()?);
            child
                .arg("serve")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null());
            unsafe {
                child.pre_exec(|| {
                    if libc::setsid() < 0 {
                        return Err(io::Error::last_os_error());
                    }
                    Ok(())
                });
            }
            let mut proc = child.spawn()?;
            let mut conn = None;
            for _ in 0..100 {
                thread::sleep(Duration::from_millis(25));
                if let Ok(c) = UnixStream::connect(&path) {
                    conn = Some(c);
                    break;
                }
            }
            thread::spawn(move || {
                let _ = proc.wait();
            });
            conn.context("无法启动服务，请用 sqlpier serve 查看详情")?
        }
        Err(e) => return Err(e.into()),
    };
    if probe {
        // The menu bar only probes the existing socket. Even older services know ping.
        let mut response =
            transport::exchange(&s, b"{\"op\":\"ping\"}\n", 4096, Duration::from_secs(2))?;
        if response["ok"] == true {
            ensure!(
                response["data"]["version"].is_string() && response["data"]["pid"].is_u64(),
                "Invalid service response"
            );
            response["data"]["running"] = json!(true);
            response["data"]["mcpHelper"] = mcp::helper_info();
        }
        return Ok(response);
    }
    transport::exchange(&s, &data, 64 << 20, timeout)
}

const INVALID_BATCH_PAGE: &str = "Invalid result page";
const BATCH_BYTES: usize = 2 << 20;

fn checked_page_size(item: &Value, page: usize) -> Result<usize> {
    ensure!(
        item["done"] == true
            && item["error"].is_null()
            && item["page"].as_u64() == Some(page as u64)
            && item["pages"].as_u64().is_some_and(|n| n > page as u64),
        INVALID_BATCH_PAGE
    );
    // 按实际转义后的 JSON 计费，不为每页另存一份编码缓冲。
    struct ByteCount(usize);
    impl Write for ByteCount {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.0 += bytes.len();
            Ok(bytes.len())
        }
        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }
    let mut size = ByteCount(0);
    serde_json::to_writer(&mut size, item)?;
    Ok(size.0)
}

/// Local desktop transport for an ordered set of already cached result pages.
/// A byte-limited prefix is intentional. The caller advances only by returned pages.
#[derive(serde::Deserialize, serde::Serialize)]
#[serde(deny_unknown_fields)]
struct PageBatch {
    job: String,
    set: usize,
    pages: Vec<usize>,
}

impl PageBatch {
    fn validate(&mut self) -> Result<()> {
        self.job = self.job.parse::<Uuid>()?.to_string();
        ensure!(
            (1..=250).contains(&self.pages.len())
                && self.pages.windows(2).all(|pair| pair[0] < pair[1]),
            "Invalid page list"
        );
        Ok(())
    }
}

fn cached_pages(input: impl Read) -> Result<Value> {
    let mut bytes = Vec::new();
    input.take(16 << 10).read_to_end(&mut bytes)?;
    ensure!(bytes.len() < 16 << 10, "Invalid page request");
    let mut batch: PageBatch = serde_json::from_slice(&bytes)?;
    batch.validate()?;
    let directory = root_path()?;
    ensure!(ensure_directory(&directory, false)?, "服务未运行");
    let path = socket(&directory);
    let request = json!({"op":"pageBatch","batch":batch});
    let response = transport::exchange(
        &UnixStream::connect(&path)?,
        format!("{request}\n").as_bytes(),
        64 << 20,
        Duration::from_secs(15),
    )?;
    // The CLI has always rejected out-of-range page lists without writing JSON.
    // A released job, in contrast, is an ordinary service error for the caller.
    ensure!(
        response["ok"] != false || response["error"] != INVALID_BATCH_PAGE,
        INVALID_BATCH_PAGE
    );
    Ok(response)
}

fn cli_input() -> Result<Vec<u8>> {
    // A valid JSON prefix at the limit is not proof that stdin ended there.
    let mut bytes = Vec::new();
    io::stdin().take(FRAME + 1).read_to_end(&mut bytes)?;
    ensure!(bytes.len() <= FRAME as usize, "请求过大");
    Ok(bytes)
}

pub fn run() -> Result<()> {
    unsafe {
        libc::umask(0o077);
    }
    let a: Vec<String> = env::args().collect();
    if cli::try_help(&a[1..])? {
        return Ok(());
    }
    if cli::handles(&a[1..]) {
        return cli::run(&a[1..]);
    }
    let arg = a.get(1).map(String::as_str).unwrap_or("help");
    // Reject stray options before a service command reads stdin or takes effect.
    let no_arguments = || -> Result<()> {
        ensure!(a.len() == 2, "Unexpected argument. See sqlpier --help");
        Ok(())
    };
    let req = match arg {
        "connections" => return library::cli(&a[2..]),
        "serve" | "desktop-serve" => {
            no_arguments()?;
            let owner = if arg == "desktop-serve" {
                // SAFETY: getppid has no preconditions. The pipe, not the PID, is
                // authoritative for lifetime even if the parent PID is recycled.
                let pid = unsafe { libc::getppid() };
                ensure!(pid > 1, "服务进程已变更");
                Some(pid as u32)
            } else {
                None
            };
            let dir = root_path()?;
            ensure_directory(&dir, true)?;
            return serve(&dir, owner);
        }
        "mcp" => {
            no_arguments()?;
            return mcp::stdio();
        }
        "page-batch" => {
            no_arguments()?;
            let reply = cached_pages(io::stdin())?;
            serde_json::to_writer(io::stdout().lock(), &reply)?;
            return Ok(());
        }
        "rpc" | "desktop-rpc" => {
            no_arguments()?;
            serde_json::from_slice(&cli_input()?)?
        }
        "query" => {
            let sql = String::from_utf8(cli_input()?)?;
            json!({"op":"query","id":a.get(2).context("需要连接 ID")?,"sql":sql})
        }
        "list" | "ping" | "status" | "audit" | "stop" => {
            no_arguments()?;
            json!({"op":arg})
        }
        "-V" | "--version" => {
            no_arguments()?;
            println!("SQLPier {} (CLI protocol 2)", env!("CARGO_PKG_VERSION"));
            return Ok(());
        }
        _ => bail!("Unknown command. See sqlpier --help"),
    };
    let res = send_request(req, arg != "desktop-rpc")?;
    if matches!(arg, "rpc" | "desktop-rpc") {
        println!("{}", serde_json::to_string(&res)?)
    } else {
        ensure!(res["ok"] == true, "{}", res["error"]);
        println!("{}", serde_json::to_string_pretty(&res["data"])?)
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_explicit_sql_access_can_write() -> Result<()> {
        let mut profile =
            new_profile(&json!({"name":"test", "user":"fixture", "mcp":true, "mcpScope":"write"}))?;
        profile.id = "test".into();
        assert!(!profile.mcp.enabled());
        let edit = json!({"revision":0,"profile":{"mcpSqlWrite":true}});
        assert!(!edited_profile(&profile, &edit)?.mcp_writable());
        set_access(&mut profile, McpScope::Read)?;
        let edit = json!({"revision":0,"profile":{"mcpScope":"write"}});
        assert!(!edited_profile(&profile, &edit)?.mcp_writable());
        for old in [
            json!({"mcp":true,"mcpWriteAll":true}),
            json!({"mcp":true,"mcpWriteDatabases":["db"]}),
        ] {
            let loaded: Profile = serde_json::from_value(old)?;
            assert_eq!(loaded.mcp.scope(), McpScope::Read);
            assert!(!loaded.mcp_writable());
        }
        set_access(&mut profile, McpScope::Write)?;
        let saved = json!(profile);
        assert_eq!(saved["mcp"], false);
        assert!(saved.get("mcpScope").is_none());
        assert_eq!(saved["mcpSqlWrite"], true);
        let mut loaded: Profile = serde_json::from_value(saved)?;
        assert!(loaded.mcp_writable());
        loaded.readonly = true;
        assert!(!loaded.mcp_writable());
        Ok(())
    }

    #[test]
    fn batch_budget_counts_encoded_bytes() -> Result<()> {
        let item = json!({"done":true,"error":null,"page":1,"pages":2,
            "rows":[["中文🌊", "\"\\\n\u{0000}", null, 17], ["x".repeat(BATCH_BYTES)]]});
        let encoded = serde_json::to_vec(&item)?;
        assert_eq!(checked_page_size(&item, 1)?, encoded.len());
        assert!(checked_page_size(&item, 0).is_err());
        Ok(())
    }

    #[test]
    fn production_defaults_to_readonly_but_preserves_explicit_access() -> Result<()> {
        let mut raw = json!({"name":"fixture","user":"test","environment":"Production"});
        let default = new_profile(&raw)?;
        assert!(default.readonly && !default.mcp.enabled());
        raw["readonly"] = json!(false);
        let writable = new_profile(&raw)?;
        writable.check_settings()?;
        assert!(!writable.readonly && !writable.mcp.enabled());
        let edit = json!({"revision":0,"profile":{"name":"renamed"}});
        assert!(edited_profile(&default, &edit)?.readonly);
        assert!(!edited_profile(&writable, &edit)?.readonly);
        let sample = Profile {
            id: "sample".into(),
            mcp: McpScope::Read.into(),
            ..writable
        };
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_path_buf())?;
        {
            let mut store = state.profiles.lock().unwrap();
            store.volatile.insert(sample.id.clone(), String::new());
            store.items.push(sample);
        }
        assert!(state.profile("sample", true)?.0.readonly);
        assert!(!state.profile("sample", false)?.0.readonly);
        Ok(())
    }

    #[test]
    fn idle_channel_cannot_hold_an_ssh_preflight_past_shutdown() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_path_buf())?;
        let idle = state.clone();
        // Admission depends only on transport. Use an in-memory link so the
        // test never launches a real SSH client or touches saved credentials.
        let sample = Profile {
            id: "demo".into(),
            ..Default::default()
        };
        let link = Link::open(&sample, String::new(), LinkUse::OneShot)?;
        let ssh = Profile {
            ssh: "fixture".into(),
            database: "sample".into(),
            readonly: true,
            tls: false,
            ..Default::default()
        };
        assert!(state.catalogs.prepare(ssh, link).is_none());
        let (peer, _client) = UnixStream::pair()?;
        assert_eq!(state.handle(json!({"op": "stop"}), &peer)?, json!(true));
        assert!(idle.handle(json!({"op": "ping"}), &peer).is_err());
        Ok(())
    }

    #[test]
    fn failed_launch_completes_the_admitted_job() -> Result<()> {
        let job = Job::new("fixture".into(), "tab".into(), 1)?;
        record_launch(&job, Err(io::Error::other("fixture")));
        let store = job.store.lock().unwrap();
        assert!(store.finished);
        assert_eq!(store.error.as_deref(), Some("查询线程启动失败，未执行 SQL"));
        Ok(())
    }

    #[test]
    fn old_access_cannot_register_after_regrant() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_path_buf())?;
        let client = Caller::Stdio(Uuid::new_v4());
        let access = |scope, expected, revision| {
            json!({"op":"permissions","scope":scope,"targets":[{
                "id":"demo","revision":0,"viewRevision":0,
                "accessRevision":revision,"expectedScope":expected
            }]})
        };
        let old = access("read", "off", 0);
        state.permissions(&old)?;
        let snapshot = state.operation_profile(client, "demo")?;
        state.permissions(&access("off", "read", 1))?;
        assert!(state.permissions(&old).is_err());
        state.permissions(&access("read", "off", 2))?;
        assert!(state.admit(client, &snapshot, "compare_schema").is_err());
        let mut current = state.operation_profile(client, "demo")?;
        current.revision += 1;
        assert!(state.admit(client, &current, "start_query").is_err());
        assert_eq!(state.activity.list(None), json!([]));
        Ok(())
    }

    #[test]
    fn failed_batch_does_not_publish_or_revoke() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_path_buf())?;
        fs::create_dir(dir.path().join("connection-state.json.blocker"))?;
        fs::rename(
            dir.path().join("connection-state.json"),
            dir.path().join("connection-state.json.blocker/state"),
        )?;
        fs::create_dir(dir.path().join("connection-state.json"))?;
        let request = json!({"op":"permissions","scope":"read","targets":[
            {"id":"demo","expectedScope":"off","revision":0,"viewRevision":0,"accessRevision":0}]});
        let before = state.list();
        assert!(state.permissions(&request).is_err());
        assert_eq!(state.list(), before);
        assert_eq!(state.mcp_connections(), json!([]));
        assert_eq!(
            state.audit.lock().unwrap().read(json!({}), true)?,
            json!([])
        );
        Ok(())
    }

    #[test]
    fn idle_result_expiry_keeps_running_and_active_readers() -> Result<()> {
        let mut jobs = HashMap::new();
        let new = || Job::new("demo".into(), "main".into(), 250);
        let done = new()?;
        done.done(None);
        let touched = done.store.lock().unwrap().touched;
        let weak = Arc::downgrade(&done);
        jobs.insert("done".to_owned(), done);
        jobs.insert("busy".to_owned(), new()?);
        retain_results(&mut jobs, touched + RESULT_IDLE - Duration::from_nanos(1));
        assert_eq!(jobs.len(), 2);
        let reader = weak.upgrade().unwrap();
        retain_results(&mut jobs, touched + RESULT_IDLE);
        assert_eq!(jobs.len(), 2);
        let refresh = {
            let mut store = reader.store.lock().unwrap();
            store.page(0, 0)?;
            store.touched
        };
        assert!(refresh > touched);
        drop(reader);
        retain_results(&mut jobs, refresh + RESULT_IDLE - Duration::from_nanos(1));
        assert_eq!(jobs.len(), 2);
        retain_results(&mut jobs, refresh + RESULT_IDLE);
        assert!(weak.upgrade().is_none());
        assert!(jobs.contains_key("busy"));
        Ok(())
    }

    #[test]
    fn idle_heartbeat_skips_busy_sessions_and_waits_for_the_next_deadline() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_path_buf())?;
        let binding = Profile {
            id: "workspace:test".into(),
            ..Profile::default()
        };
        let key = (binding.id.clone(), "tab".into());
        let busy = Arc::new(Mutex::new(None));
        let start = Instant::now();
        state.sessions.lock().unwrap().insert(
            key.clone(),
            Shared {
                binding,
                link: busy.clone(),
                seen: start,
                lease: "held".into(),
                latest: None,
            },
        );
        let mut workers = Vec::new();
        assert_eq!(state.keep_alive(start + KEEP_ALIVE, &mut workers), None);
        assert!(workers.is_empty());
        drop(busy);
        let now = start + KEEP_ALIVE;
        assert_eq!(state.keep_alive(now, &mut workers), Some(KEEP_ALIVE));
        assert_eq!(workers.len(), 1);
        workers.pop().unwrap().join().unwrap();
        assert_eq!(
            state.keep_alive(now + Duration::from_secs(5), &mut workers),
            Some(KEEP_ALIVE - Duration::from_secs(5))
        );
        assert!(workers.is_empty());
        state.reap(now + 2 * UNBOUND_IDLE);
        assert_eq!(state.sessions.lock().unwrap()[&key].lease, "held");
        Ok(())
    }

    #[test]
    fn idle_bound_sessions_outlive_results_and_end_with_their_owner() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_path_buf())?;
        let file = dir.path().join("live.sqlite");
        rusqlite::Connection::open(&file)?;
        let (owner, data) = state.open_quick(&json!({"profile":{"name":"held", "sqlite":file}}))?;
        let id = &data["profile"]["id"];
        let mut request =
            json!({"id":id,"session":"tab","revision":0,"confirmed":true,"sql":"BEGIN IMMEDIATE"});
        let accepted = state.start(&request)?;
        let job = state.jobs.lock().unwrap()[accepted["job"].as_str().unwrap()].clone();
        job.wait_page(Duration::from_secs(3), 0);
        assert!(job.store.lock().unwrap().finished);
        drop(job);
        let now = Instant::now() + 2 * UNBOUND_IDLE;
        state.reap(now);
        assert!(state.jobs.lock().unwrap().is_empty());
        assert_eq!(state.sessions.lock().unwrap().len(), 1);
        assert_eq!(state.keep_alive(now, &mut Vec::new()), None);
        let other = rusqlite::Connection::open(file)?;
        other.busy_timeout(Duration::ZERO)?;
        assert!(other.execute_batch("BEGIN IMMEDIATE").is_err());
        drop(owner);
        assert!(state.sessions.lock().unwrap().is_empty());
        other.execute_batch("BEGIN IMMEDIATE; ROLLBACK")?;
        request["lease"] = accepted["lease"].clone();
        assert!(state.start(&request).is_err());
        Ok(())
    }

    #[test]
    fn idle_expiry_rolls_back_unbound_writes_and_releases_the_lock() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_path_buf())?;
        let file = dir.path().join("expiry.sqlite");
        let reader = rusqlite::Connection::open(&file)?;
        reader.busy_timeout(Duration::ZERO)?;
        reader.execute_batch("CREATE TABLE numbers(n INTEGER PRIMARY KEY)")?;
        let saved = state.change(&json!({"profile":{"name":"Expiry","sqlite":file}}), "save")?;
        let id = saved["id"].as_str().unwrap();
        let mut request = json!({"id":id, "session":"transaction", "revision":saved["revision"],
            "confirmed":true, "sql":"BEGIN IMMEDIATE; INSERT INTO numbers VALUES(37)"});
        let accepted = state.start(&request)?;
        let job = state.jobs.lock().unwrap()[accepted["job"].as_str().unwrap()].clone();
        job.wait_page(Duration::from_secs(3), 0);
        {
            let status = job.store.lock().unwrap();
            assert!(
                status.finished && status.error.is_none(),
                "{:?}",
                status.error
            );
        }
        let key = (id.to_owned(), job.session.clone());
        let deadline = state.sessions.lock().unwrap()[&key].seen + UNBOUND_IDLE;
        state.reap(deadline - Duration::from_nanos(1));
        let blocked = reader.execute_batch("BEGIN IMMEDIATE").unwrap_err();
        assert_eq!(
            blocked.sqlite_error_code(),
            Some(rusqlite::ErrorCode::DatabaseBusy)
        );
        state.reap(deadline);
        reader.execute_batch("BEGIN IMMEDIATE")?;
        let count: i64 = reader.query_row("SELECT count(*) FROM numbers", [], |r| r.get(0))?;
        assert_eq!(count, 0);
        reader.execute_batch("ROLLBACK")?;
        request["lease"] = accepted["lease"].clone();
        request["sql"] = json!("SELECT 1");
        assert!(
            state
                .start(&request)
                .unwrap_err()
                .to_string()
                .starts_with("Session expired.")
        );
        Ok(())
    }

    #[test]
    fn idle_unbound_lease_expiry_starts_after_long_query_and_rejects_reuse() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_path_buf())?;
        let job = Job::new("demo".into(), "long".into(), 250)?;
        let key = (job.profile.clone(), job.session.clone());
        let link = Arc::new(Mutex::new(None));
        let start = Instant::now();
        state.sessions.lock().unwrap().insert(
            key.clone(),
            Shared {
                binding: Profile::demo(),
                link: link.clone(),
                seen: start,
                lease: "first".into(),
                latest: None,
            },
        );
        state.reap(start + UNBOUND_IDLE);
        assert!(state.sessions.lock().unwrap().contains_key(&key));
        state.finish_session(&job);
        let finish = state.sessions.lock().unwrap()[&key].seen;
        assert!(finish > start);
        drop(link);
        state.reap(finish + UNBOUND_IDLE - Duration::from_nanos(1));
        assert!(state.sessions.lock().unwrap().contains_key(&key));
        state.reap(finish + UNBOUND_IDLE);
        assert!(state.sessions.lock().unwrap().is_empty());
        let expired = json!({"id":"demo","session":"long","sql":"SELECT 1","lease":"first"});
        assert!(
            state
                .start(&expired)
                .unwrap_err()
                .to_string()
                .starts_with("Session expired.")
        );
        assert!(state.jobs.lock().unwrap().is_empty());
        assert!(state.sessions.lock().unwrap().is_empty());
        Ok(())
    }
}
