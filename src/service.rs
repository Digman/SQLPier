mod library;
mod transport;

pub(crate) use transport::diagnostic;

use crate::{
    catalog::Catalogs,
    db::{Job, Link, LinkUse, Profile},
    mcp,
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
        Arc, Mutex, RwLock,
        atomic::{AtomicBool, AtomicUsize, Ordering},
    },
    thread,
    time::{Duration, Instant, SystemTime},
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
const SESSION_IDLE: Duration = Duration::from_secs(60 * 60);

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
}
impl Profiles {
    fn locked(&self, profile: &Profile) -> bool {
        !profile.remember
            && profile.id != "demo"
            && profile.sqlite.is_empty()
            && !self.volatile.contains_key(&profile.id)
    }
    fn describe(&self, profile: &Profile) -> Value {
        let mut value = json!(profile);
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
    #[serde(rename = "expectedMCP")]
    expected_mcp: bool,
}

fn set_access(profile: &mut Profile, enabled: bool) -> Result<()> {
    profile.access_revision = profile
        .access_revision
        .checked_add(1)
        .context("Invalid revision")?;
    profile.mcp = enabled;
    Ok(())
}

/// One-off reads are either desktop requests or reads pinned to an already
/// authorized MCP connection. The latter can choose a database for this link only.
pub(crate) enum ReadTarget<'a> {
    Desktop(Option<u64>),
    Mcp(&'a Profile),
}
pub struct State {
    root: PathBuf,
    catalogs: Catalogs,
    profiles: Mutex<Profiles>,
    jobs: Mutex<HashMap<String, Arc<Job>>>,
    sessions: Mutex<HashMap<(String, String), Shared>>,
    audit: Mutex<VecDeque<Value>>,
    pub activity: mcp::Activity,
    requests: RwLock<()>,
    quit: AtomicBool,
    workers: AtomicUsize,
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
fn key(p: &Profile) -> String {
    if p.revision == 0 {
        format!("sqlpier-{}", p.id)
    } else {
        format!("sqlpier-{}-{}", p.id, p.revision)
    }
}
fn keypass(p: &Profile, store: &Profiles) -> Result<String> {
    if p.remember {
        Ok(String::from_utf8(
            get_generic_password(SERVICE, &key(p)).context("无法读取钥匙串，请重新保存连接")?,
        )?)
    } else if p.id == "demo" || !p.sqlite.is_empty() {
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
    profile.mcp = false;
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
            "id" | "revision" | "viewRevision" | "accessRevision" | "mcp"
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
    pub fn new(root: PathBuf) -> Result<Arc<Self>> {
        let profiles = Profiles::load(&root)?;
        Ok(Arc::new(Self {
            root,
            catalogs: Catalogs::default(),
            profiles: Mutex::new(profiles),
            jobs: Mutex::default(),
            sessions: Mutex::default(),
            audit: Mutex::default(),
            activity: mcp::Activity::default(),
            requests: RwLock::new(()),
            quit: AtomicBool::new(false),
            workers: AtomicUsize::new(0),
        }))
    }
    pub fn list(&self, for_mcp: bool) -> Value {
        let store = self.profiles.lock().unwrap();
        let profiles: Vec<Value> = store.items.iter().filter(|p| !for_mcp || p.mcp).map(|p|{
            if for_mcp {
                json!({"id":p.id,"name":p.name,"database":if p.id=="demo"||!p.sqlite.is_empty(){"main"}else{&p.database},
                    "environment":p.environment,"locked":store.locked(p),
                    "engine":if p.id=="demo"||!p.sqlite.is_empty(){"sqlite"}else{"mysql"},"readOnly":true})
            } else {
                store.describe(p)
            }
        }).collect();
        json!(profiles)
    }
    pub(crate) fn shared_profile(&self, id: &str) -> Result<Profile> {
        self.profiles
            .lock()
            .unwrap()
            .items
            .iter()
            .find(|p| p.id == id && p.mcp)
            .cloned()
            .context("Connection is not shared")
    }

    /// Check and register under the same profile lock as revocation. A request
    /// authorized before a revoke/regrant must never follow the new target.
    pub(crate) fn register_read(
        &self,
        client: Uuid,
        snapshot: &Profile,
        name: &str,
    ) -> Result<Arc<mcp::Ticket>> {
        let profiles = self.profiles.lock().unwrap();
        ensure!(
            profiles.items.iter().any(|p| p.id == snapshot.id
                && p.mcp
                && p.revision == snapshot.revision
                && p.access_revision == snapshot.access_revision),
            "Access revoked"
        );
        self.activity.register(client, &snapshot.id, name)
    }

    fn profile(&self, id: &str, is_mcp: bool) -> Result<(Profile, String)> {
        let store = self.profiles.lock().unwrap();
        let mut p = store
            .items
            .iter()
            .find(|p| p.id == id && (!is_mcp || p.mcp))
            .context("连接不存在或未授权")?
            .clone();
        p.readonly |= is_mcp;
        let pass = keypass(&p, &store);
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
        ensure!(r.as_object().is_some_and(|o| o.len() == 3), "授权请求无效");
        let enabled = r["enabled"].as_bool().context("需要 enabled")?;
        let mut store = self.profiles.lock().unwrap();
        let targets = r["targets"].as_array().context("授权请求无效")?;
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
        for value in targets {
            ensure!(value.is_object(), "授权请求无效");
            let t: AccessTarget = serde_json::from_value(value.clone())
                .map_err(|_| anyhow::anyhow!("授权请求无效"))?;
            let idx = *positions
                .get(t.id.as_str())
                .context("授权列表已变更，请刷新")?;
            ensure!(
                unique.insert(idx) && enabled != t.expected_mcp,
                "授权请求无效"
            );
            let p = &mut items[idx];
            ensure!(
                p.revision == t.revision
                    && p.view_revision == t.view_revision
                    && p.access_revision == t.access_revision
                    && p.mcp == t.expected_mcp,
                "授权列表已变更，请刷新"
            );
            set_access(p, enabled)?;
            changes.push(idx);
            receipt.push(json!({"id":p.id,"mcp":enabled,"accessRevision":p.access_revision}));
        }
        store.file.save_access(&self.root, &items, enabled)?;
        store.items = items;
        for idx in changes {
            let id = &store.items[idx].id;
            if !enabled {
                self.activity.revoke(id);
            }
            self.log(
                id,
                if enabled {
                    "share_read_only"
                } else {
                    "revoke_access"
                },
                true,
            );
        }
        Ok(Value::Array(receipt))
    }
    fn change(&self, r: &Value, op: &str) -> Result<Value> {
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
                ensure!(old.mcp == expected, "配置已更新，请重新打开连接管理");
                p = edited_profile(&old, r)?;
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
            if p.mcp {
                set_access(&mut p, false)?;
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
                self.catalogs.forget(&self.root, &p.id);
                self.activity.revoke(&p.id);
            }
            if p.remember || deferred {
                store.volatile.remove(&p.id);
            } else {
                store.volatile.insert(p.id.clone(), pass);
            }
            store.items = items;
            let mut reply = json!(p);
            if deferred {
                reply["locked"] = json!(true);
            }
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
                // Never merge a profile patch into an active connection. Only these
                // two presentation fields can change without require_idle().
                ensure!(id != "demo", "内置示例不可编辑");
                ensure!(
                    r.as_object().is_some_and(|m| m.keys().all(|k| matches!(
                        k.as_str(),
                        "op" | "id" | "revision" | "viewRevision" | "name" | "mode"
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
                    self.catalogs.forget(&self.root, id);
                }
                store.volatile.insert(id.to_owned(), pass.into());
                store.file.changed(&self.root);
                return Ok(json!(true));
            }
            "permission" => {
                ensure!(
                    r["enabled"] != true
                        || items[pos].revision == r["revision"].as_u64().unwrap_or_default(),
                    "配置已更新，请重新打开连接管理"
                );
                if r["enabled"] == true {
                    check_view_revision(&items[pos], r)?;
                    let access = match r.get("accessRevision") {
                        None => 0,
                        Some(v) => v.as_u64().context("授权请求无效")?,
                    };
                    ensure!(
                        access == items[pos].access_revision,
                        "授权列表已变更，请刷新"
                    );
                }
                set_access(
                    &mut items[pos],
                    r["enabled"].as_bool().context("需要 enabled")?,
                )?;
            }
            "remove" => {
                check_view_revision(&items[pos], r)?;
                ensure!(
                    r["revision"].as_u64().unwrap_or_default() == items[pos].revision,
                    "配置已更新，请重新打开连接管理"
                );
                ensure!(id != "demo", "内置示例无需删除");
                self.require_idle(id)?;
                items.remove(pos);
            }
            _ => bail!("不支持的操作"),
        }
        if op == "remove" {
            store.file.save_without(&self.root, &items, id)?;
        } else {
            store
                .file
                .save_access(&self.root, &items, r["enabled"] == true)?;
        }
        if op == "remove" || (op == "permission" && r["enabled"] != true) {
            self.activity.revoke(id);
        }
        let previous = std::mem::replace(&mut store.items, items);
        if op == "remove" {
            self.catalogs.forget(&self.root, id);
            store.volatile.remove(id);
            if previous[pos].remember {
                delete_generic_password(SERVICE, &key(&previous[pos]))
                    .context("已移除连接，但旧钥匙串项目未删除")?
            }
        }
        Ok(json!(true))
    }
    pub fn log(&self, profile: &str, action: &str, ok: bool) {
        let mut logs = self.audit.lock().unwrap();
        logs.push_front(json!({"time":SystemTime::now().duration_since(SystemTime::UNIX_EPOCH).unwrap_or_default().as_secs(),"connection":profile,"action":action,"ok":ok}));
        logs.truncate(250)
    }
    /// Snapshot the target before opening a connection. A desktop request
    /// with a stale revision cannot follow an edited profile to another host.
    pub(crate) fn read_job(&self, j: Arc<Job>, sql: &str, target: ReadTarget<'_>) -> Result<Value> {
        let mcp = matches!(target, ReadTarget::Mcp(_));
        let (mut p, pass) = self.profile(&j.profile, mcp)?;
        match target {
            ReadTarget::Desktop(revision) => ensure!(
                revision.is_none_or(|v| v == p.revision),
                "配置已更新，请重新打开连接管理"
            ),
            ReadTarget::Mcp(snapshot) => {
                ensure!(
                    snapshot.id == p.id
                        && snapshot.revision == p.revision
                        && snapshot.access_revision == p.access_revision,
                    "Access revoked"
                );
                // The editable database list scopes the GUI, not database grants.
                // Only the driver's default database can differ for this request.
                if p.sqlite.is_empty() && p.id != "demo" {
                    p.database.clone_from(&snapshot.database);
                    p.databases.clear();
                }
            }
        }
        ensure!(!j.cancel.load(Ordering::Acquire), "Access revoked");
        p.readonly = true;
        let usage = if mcp { LinkUse::Mcp } else { LinkUse::OneShot };
        let mut link = Link::open(&p, pass, usage)?;
        let (_complete, rx) = std::sync::mpsc::channel::<()>();
        if mcp {
            let weak = Arc::downgrade(&j);
            thread::spawn(move || {
                if matches!(
                    rx.recv_timeout(Duration::from_secs(20)),
                    Err(std::sync::mpsc::RecvTimeoutError::Timeout)
                ) && let Some(j) = weak.upgrade()
                {
                    let _ = j.stop();
                }
            });
        }
        j.store.lock().unwrap().rows_only()?;
        link.execute(sql, true, &j, false)?;
        j.done(None);
        let mut s = j.store.lock().unwrap();
        if s.total > 1000 {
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
        retain_results(&mut self.jobs.lock().unwrap(), now);
        // Release the map lock before dropping connections, rolling back any
        // open transactions or waiting for SSH children to terminate.
        let expired: Vec<_> = self
            .sessions
            .lock()
            .unwrap()
            .extract_if(|_, tab| {
                Arc::strong_count(&tab.link) == 1
                    && now.saturating_duration_since(tab.seen) >= SESSION_IDLE
            })
            .collect();
        drop(expired);
        self.activity.reap();
    }
    fn finish_session(&self, job: &Job) {
        let key = (job.profile.clone(), job.session.clone());
        if let Some(tab) = self.sessions.lock().unwrap().get_mut(&key) {
            tab.seen = Instant::now();
        }
    }
    /// A transient read owns a fresh read-only connection, never a user's
    /// transaction or lease. Only finished results can be released.
    fn start(self: &Arc<Self>, r: &Value) -> Result<Value> {
        let id = field(r, "id")?.to_owned();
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
        let sql = field(r, "sql")?.to_owned();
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
        if let Some(db) = r["database"].as_str().filter(|s| !s.is_empty())
            && p.id != "demo"
            && p.sqlite.is_empty()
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
        if ro {
            crate::policy::desktop_read(&sql, p.id == "demo" || !p.sqlite.is_empty())
                .context("read_policy")?;
        }
        let token = Uuid::new_v4().to_string();
        let j = Job::new(id.clone(), session.clone(), 2_000_000)?;
        if r["deferCells"] == true {
            ensure!(!transient, "Invalid transient read");
            j.store.lock().unwrap().enable_deferred()?;
        }
        let (link, lease) = {
            let profiles = self.profiles.lock().unwrap();
            ensure!(
                pinned
                    || profiles
                        .items
                        .iter()
                        .any(|current| current.id == id && current.revision == p.revision),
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
                        *slot = Some(Link::open(&p, pass, LinkUse::Session)?)
                    }
                    // Read-only session defaults must not leak into an editable tab.
                    let conn = slot.as_mut().unwrap();
                    // Permit only an explicit, complete rollback to free an existing
                    // transaction after USE. Never allow a commit on a changed target.
                    let statement = sql.trim();
                    let command = statement.strip_suffix(';').unwrap_or(statement).trim_end();
                    if (ro || !command.eq_ignore_ascii_case("ROLLBACK"))
                        && conn.check_database(&p.database)?
                        && !ro
                    {
                        j.store.lock().unwrap().manual_commit = true;
                    }
                    conn.execute(&sql, ro, &j, collect)?;
                    Ok(())
                });
                // Until the worker drops the link it is protected against expiry.
                // Measure idle time from completion, including failed statements.
                if !transient {
                    state.finish_session(&j);
                }
                drop(link);
                state.log(
                    &id,
                    if ro { "query" } else { "confirmed_sql" },
                    result.is_ok(),
                );
                j.done(result.err().map(|e| format!("{e:#}")));
            });
        record_launch(&pending, launch);
        Ok(json!({"job":token,"lease":lease}))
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
        Ok(json!({"job":receipt.job, "lease":tab.lease}))
    }

    fn open_catalog(&self, r: &Value) -> Result<Value> {
        let id = field(r, "id")?;
        let db = field(r, "database")?;
        let store = self.profiles.lock().unwrap();
        let mut p = store
            .items
            .iter()
            .find(|p| p.id == id)
            .context("连接不存在")?
            .clone();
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
        self.catalogs
            .open(self.root.clone(), p, pass, r["refresh"] == true)
    }

    fn catalog_request(&self, r: Value) -> Result<Value> {
        let token = field(&r, "catalog")?.to_owned();
        let load = self.catalogs.get(&token)?;
        let current = || -> Result<()> {
            let store = self.profiles.lock().unwrap();
            ensure!(
                store
                    .items
                    .iter()
                    .any(|p| p.id == load.id && p.revision == load.revision && !store.locked(p)),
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

    fn handle(self: &Arc<Self>, r: Value) -> Result<Value> {
        let op = field(&r, "op")?;
        // A synchronous query or connection test holds no desktop job or lease.
        // Refuse shutdown while a request is executing. A worker admitted just
        // before shutdown must not dispatch work after the stop acknowledgement.
        if op == "stop" {
            let _exclusive = self
                .requests
                .try_write()
                .map_err(|_| anyhow::anyhow!("后台仍在处理请求，请稍后再试"))?;
            ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
            ensure!(!self.catalogs.busy(None), "有运行中的查询");
            let jobs = self.jobs.lock().unwrap();
            ensure!(
                jobs.values().all(|j| j.store.lock().unwrap().finished),
                "有运行中的查询"
            );
            ensure!(
                self.sessions.lock().unwrap().is_empty(),
                "请先关闭所有查询会话"
            );
            self.activity.begin_shutdown()?;
            self.quit.store(true, Ordering::Release);
            return Ok(json!(true));
        }
        let _request = self.requests.read().unwrap();
        ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
        match op {
            "ping" => {
                let store = self.profiles.lock().unwrap();
                let shared = store.items.iter().filter(|p| p.mcp);
                let locked = shared.clone().filter(|p| store.locked(p)).count();
                Ok(json!({
                    "connectionLibrary":true,"version":env!("CARGO_PKG_VERSION"), "pid":std::process::id(),
                    "databaseFilter":true,"transientRead":true,"presentation":true,"objectCatalog":true,
                    "batchPermissions":true, "deferredCells":true, "startReceipt":true, "queryProfiler":true, "editorProfiler":true, "sharedCount":shared.count(), "lockedSharedCount":locked
                }))
            }
            "connectionLibrary" | "setFolders" | "previewConnections" | "importConnections"
            | "exportConnections" | "reloadConnections" => self.library_request(op, &r),
            "catalogOpen" => self.open_catalog(&r),
            "catalogPage" | "catalogWait" | "catalogComplete" | "catalogExact" => {
                self.catalog_request(r)
            }
            "catalogCancel" | "catalogRelease" => self.catalogs.close(&r, op == "catalogRelease"),
            "permissions" => self.permissions(&r),
            "list" => Ok(self.list(false)),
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
                Link::open(&p, pass, LinkUse::OneShot)?;
                Ok(json!(true))
            }
            "save" | "save_locked" | "update" | "presentation" | "remove" | "unlock"
            | "permission" => self.change(&r, op),
            "audit" => Ok(json!(*self.audit.lock().unwrap())),
            "activity" => Ok(self.activity.list(None)),
            "mcp" => {
                let client = r["bridge"]
                    .as_str()
                    .and_then(|v| Uuid::parse_str(v).ok())
                    .unwrap_or_else(Uuid::nil);
                Ok(mcp::respond(self, &r["request"], client))
            }
            "query" => {
                let job = Job::new(field(&r, "id")?.into(), String::new(), 50_000)?;
                self.read_job(
                    job,
                    field(&r, "sql")?,
                    ReadTarget::Desktop(r["revision"].as_u64()),
                )
            }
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
                jobs.retain(|_, j| j.profile != k.0 || j.session != k.1);
                let removed = sessions.remove(&k);
                drop(sessions);
                drop(jobs);
                drop(removed);
                Ok(json!(true))
            }
            "page" | "cell" | "cancel" | "release" => {
                let token = field(&r, "job")?;
                let job = self
                    .jobs
                    .lock()
                    .unwrap()
                    .get(token)
                    .cloned()
                    .context("结果已过期，请重新执行")?;
                if op == "cell" {
                    let request = serde_json::from_value(r).context("Invalid cell request")?;
                    return job.store.lock().unwrap().cell(request);
                }
                if op == "cancel" {
                    job.stop()?;
                    return Ok(json!(true));
                }
                if op == "release" {
                    ensure!(job.store.lock().unwrap().finished, "查询未结束");
                    self.jobs.lock().unwrap().remove(token);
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
                let mut store = job.store.lock().unwrap();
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

fn socket(dir: &Path) -> PathBuf {
    dir.join("pier.sock")
}
fn serve(dir: &Path) -> Result<()> {
    let lock = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join("service.lock"))?;
    lock.try_lock().context("服务已经运行")?;
    // The default hook prints panic payloads, which can include database values.
    std::panic::set_hook(Box::new(|_| diagnostic(c"worker: internal exception")));
    let state = State::new(dir.to_owned())?;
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
    let mut last_reap = Instant::now();
    while !state.quit.load(Ordering::Acquire) {
        if last_reap.elapsed().as_secs() > 60 {
            last_reap = Instant::now();
            state.reap(last_reap);
        }
        // Poll the socket and the library together, including while clients
        // continuously queue new requests, so edits cannot be starved.
        watcher.wait(&listener, &state)?;
        if state.quit.load(Ordering::Acquire) {
            break;
        }
        match listener.accept() {
            Ok((stream, _)) => transport::dispatch(&state, stream),
            Err(e) if e.kind() == io::ErrorKind::WouldBlock => continue,
            Err(e) => return Err(e.into()),
        }
    }
    while state.workers.load(Ordering::Acquire) > 0 {
        thread::sleep(Duration::from_millis(20))
    }
    fs::remove_file(path)?;
    Ok(())
}
pub fn request(req: Value) -> Result<Value> {
    let probe = req["op"] == "status";
    let directory = root_path()?;
    if !ensure_directory(&directory, !probe)? {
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
            ensure!(req["op"] != "stop", "服务未运行");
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
        }
        return Ok(response);
    }
    let mut data = serde_json::to_vec(&req)?;
    ensure!(data.len() < FRAME as usize, "请求过大");
    data.push(b'\n');
    transport::exchange(&s, &data, 64 << 20, Duration::from_secs(160))
}
/// Local desktop transport for an ordered set of already cached result pages.
/// No new daemon operation, SQL execution, job creation, or lease change is allowed.
/// A byte-limited prefix is intentional. The caller advances only by returned pages.
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct PageBatch {
    job: String,
    set: usize,
    pages: Vec<usize>,
}

fn cached_pages(input: impl Read) -> Result<Value> {
    let mut bytes = Vec::new();
    input.take(16 << 10).read_to_end(&mut bytes)?;
    ensure!(bytes.len() < 16 << 10, "Invalid page request");
    let batch: PageBatch = serde_json::from_slice(&bytes)?;
    let job = batch.job.parse::<Uuid>()?.to_string();
    ensure!(
        (1..=250).contains(&batch.pages.len())
            && batch.pages.windows(2).all(|pair| pair[0] < pair[1]),
        "Invalid page list"
    );
    let directory = root_path()?;
    ensure!(ensure_directory(&directory, false)?, "服务未运行");
    let path = socket(&directory);
    let mut pages = Vec::new();
    let mut size = 0;
    for page in batch.pages {
        let stream = UnixStream::connect(&path)?;
        let query = json!({"op":"page","job":job,"set":batch.set,"page":page,"typed":true});
        let mut response = transport::exchange(
            &stream,
            format!("{query}\n").as_bytes(),
            64 << 20,
            Duration::from_secs(15),
        )?;
        if response["ok"] != true {
            return Ok(response);
        }
        let item = response["data"].take();
        ensure!(
            item["done"] == true
                && item["error"].is_null()
                && item["page"].as_u64() == Some(page as u64)
                && item["pages"].as_u64().is_some_and(|n| n > page as u64),
            "Invalid result page"
        );
        size += serde_json::to_vec(&item)?.len();
        pages.push(item);
        if size >= 2 << 20 {
            break;
        }
    }
    let mut result = json!({"ok":true});
    result["data"] = Value::Array(pages);
    Ok(result)
}

pub fn run() -> Result<()> {
    unsafe {
        libc::umask(0o077);
    }
    let a: Vec<String> = env::args().collect();
    let arg = a.get(1).map(String::as_str).unwrap_or("help");
    let req = match arg {
        "connections" => return library::cli(&a[2..]),
        "serve" => {
            let dir = root_path()?;
            ensure_directory(&dir, true)?;
            return serve(&dir);
        }
        "mcp" => return mcp::stdio(),
        "http" => return mcp::http(a.get(2).map(|s| s.parse()).transpose()?.unwrap_or(8769)),
        "page-batch" => {
            let reply = cached_pages(io::stdin())?;
            serde_json::to_writer(io::stdout().lock(), &reply)?;
            return Ok(());
        }
        "rpc" => serde_json::from_reader(io::stdin().take(FRAME))?,
        "query" => {
            let mut sql = String::new();
            io::stdin().take(FRAME).read_to_string(&mut sql)?;
            json!({"op":"query","id":a.get(2).context("需要连接 ID")?,"sql":sql})
        }
        "ping" | "status" | "list" | "audit" | "stop" => json!({"op":arg}),
        _ => {
            println!(
                "SQLPier {} • serve | status | ping | list | connections | query ID < query.sql | audit | mcp | http [port] | stop | rpc",
                env!("CARGO_PKG_VERSION")
            );
            return Ok(());
        }
    };
    let res = request(req)?;
    if arg == "rpc" {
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
        let client = Uuid::new_v4();
        let old = json!({"id":"demo","enabled":true});
        state.change(&old, "permission")?;
        let snapshot = state.shared_profile("demo")?;
        state.change(&json!({"id":"demo","enabled":false}), "permission")?;
        assert!(state.change(&old, "permission").is_err());
        state.change(
            &json!({"id":"demo","enabled":true,"accessRevision":2}),
            "permission",
        )?;
        assert!(
            state
                .register_read(client, &snapshot, "compare_schema")
                .is_err()
        );
        let mut current = state.shared_profile("demo")?;
        current.revision += 1;
        assert!(
            state
                .register_read(client, &current, "start_query")
                .is_err()
        );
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
        let request = json!({"op":"permissions","enabled":true,"targets":[
            {"id":"demo","expectedMCP":false,"revision":0,"viewRevision":0,"accessRevision":0}]});
        let before = state.list(false);
        assert!(state.permissions(&request).is_err());
        assert_eq!(state.list(false), before);
        assert_eq!(state.list(true), json!([]));
        assert!(state.audit.lock().unwrap().is_empty());
        Ok(())
    }

    #[test]
    fn result_expiry_keeps_running_and_active_readers() -> Result<()> {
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
    fn lease_expiry_starts_after_long_query_and_rejects_reuse() -> Result<()> {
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
        state.reap(start + SESSION_IDLE);
        assert!(state.sessions.lock().unwrap().contains_key(&key));
        state.finish_session(&job);
        let finish = state.sessions.lock().unwrap()[&key].seen;
        assert!(finish > start);
        drop(link);
        state.reap(finish + SESSION_IDLE - Duration::from_nanos(1));
        assert!(state.sessions.lock().unwrap().contains_key(&key));
        state.reap(finish + SESSION_IDLE);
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
