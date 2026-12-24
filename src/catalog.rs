//! Desktop-only object directories. No tab lease, arbitrary SQL, result rows,
//! passwords or MCP operations cross this boundary.
mod cache;
mod index;
#[cfg(test)]
mod tests;

use crate::{
    db::{Identity, Job, Link, LinkUse, Profile},
    service::{field, run_background},
};
use anyhow::{Context, Result, ensure};
use index::{Index, Kind, valid_name};
use mysql::{Conn, prelude::Queryable};
use serde::Deserialize;
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Condvar, Mutex, Weak, atomic::Ordering},
    time::{Duration, Instant},
};
use uuid::Uuid;

const NAMES: &str =
    "SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()";
const TYPES: &str =
    "SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()";
const EXACT: &str = "SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE() AND TABLE_NAME = ?";
const IDLE: Duration = Duration::from_secs(60 * 60);

#[derive(Default)]
struct Progress {
    index: Arc<Index>,
    version: u64,
    unpublished: Option<Instant>,
    force: bool,
    skipping_types: bool,
    cached: bool,
    names_ready: bool,
    verified: bool,
    finished: bool,
    error: Option<String>,
    identity: Option<String>,
}

pub(crate) struct Load {
    pub id: String,
    pub revision: u64,
    pub database: String,
    job: Arc<Job>,
    state: Mutex<Progress>,
    changed: Condvar,
}

struct Ticket {
    load: Arc<Load>,
    touched: Instant,
    cancelled: bool,
}

#[derive(Default)]
struct Registry {
    tickets: HashMap<String, Ticket>,
    running: Vec<Weak<Load>>,
    // Keep probes accounted for until the RPC returns, even after release.
    probes: HashMap<String, Arc<Job>>,
    waiters: usize,
}

#[derive(Default)]
pub(crate) struct Catalogs(Mutex<Registry>);

impl Catalogs {
    /// Called under the same profile lock as desktop query admission. Reuse
    /// in-flight work only. A new opening after completion authenticates anew.
    pub fn open(&self, root: PathBuf, p: Profile, pass: String, force: bool) -> Result<Value> {
        let mut registry = self.0.lock().unwrap();
        ensure!(registry.tickets.len() < 64, "Too many open catalogs");
        registry
            .running
            .retain(|w| w.upgrade().is_some_and(|l| !l.finished()));
        let prior = registry.running.iter().filter_map(Weak::upgrade).find(|l| {
            l.id == p.id && l.revision == p.revision && l.database == p.database && l.join(force)
        });
        let load = if let Some(existing) = prior {
            existing
        } else {
            ensure!(
                registry.running.len() < 12,
                "Too many concurrent catalog reads"
            );
            let load = Arc::new(Load {
                id: p.id.clone(),
                revision: p.revision,
                database: p.database.clone(),
                job: Job::new(p.id.clone(), String::new(), 0)?,
                state: Mutex::new(Progress {
                    force,
                    ..Progress::default()
                }),
                changed: Condvar::new(),
            });
            let worker = load.clone();
            std::thread::Builder::new()
                .name("object-catalog".into())
                .spawn(move || {
                    let result = run_background(|| worker.refresh(&root, p, pass));
                    worker.update(|state| {
                        state.finished = true;
                        state.error = result.err().map(|e| format!("{e:#}"));
                    });
                })?;
            registry.running.push(Arc::downgrade(&load));
            load
        };
        let token = Uuid::new_v4().to_string();
        registry.tickets.insert(
            token.clone(),
            Ticket {
                load,
                touched: Instant::now(),
                cancelled: false,
            },
        );
        Ok(json!({"catalog":token}))
    }

    pub fn get(&self, token: &str) -> Result<Arc<Load>> {
        let mut registry = self.0.lock().unwrap();
        let ticket = registry.tickets.get_mut(token).context("Catalog expired")?;
        ticket.touched = Instant::now();
        Ok(ticket.load.clone())
    }

    /// Bound blocking RPCs independently of the 24-worker service limit.
    /// Overflow subscribers back off without cancelling their directory.
    pub fn wait(&self, load: &Load, r: &Value) -> Result<Value> {
        let version = r["version"].as_u64().context("Invalid catalog version")?;
        let mut registry = self.0.lock().unwrap();
        if registry.waiters >= 8 {
            let s = load.state.lock().unwrap();
            return Ok(
                json!({"version":s.version, "finished":s.finished || load.cancelled(),"retry":true}),
            );
        }
        registry.waiters += 1;
        drop(registry);
        let result = load.wait(version);
        self.0.lock().unwrap().waiters -= 1;
        Ok(result)
    }

    pub fn exact(
        &self,
        load: &Arc<Load>,
        r: &Value,
        credentials: impl FnOnce() -> Result<(Profile, String)>,
    ) -> Result<Value> {
        let name = field(r, "name")?;
        ensure!(valid_name(name), "Invalid catalog name");
        let token = field(r, "catalog")?;
        let mut registry = self.0.lock().unwrap();
        ensure!(
            registry
                .tickets
                .get(token)
                .is_some_and(|t| !t.cancelled && Arc::ptr_eq(&t.load, load)),
            "Catalog expired"
        );
        if let Some(result) = load.confirmed(name) {
            return Ok(result);
        }
        ensure!(
            registry.probes.len() < 6 && !registry.probes.contains_key(token),
            "Too many concurrent catalog lookups"
        );
        let job = Job::new(load.id.clone(), String::new(), 0)?;
        registry.probes.insert(token.to_owned(), job.clone());
        drop(registry);
        // Local lookups do not need the keychain. Profile access must occur
        // outside the registry lock, after reserving a bounded probe slot.
        let result = credentials().and_then(|(p, pass)| {
            ensure!(
                p.id == load.id && p.revision == load.revision,
                "Catalog expired"
            );
            run_background(|| load.exact(p, pass, name, &job))
        });
        self.0.lock().unwrap().probes.remove(token);
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        // The final typed scan may have superseded an earlier equality probe.
        load.confirmed(name).map_or(result, Ok)
    }

    /// Only the last subscriber stops the server query. Never hold a global
    /// lock while establishing a cancellation connection.
    pub fn close(&self, r: &Value, release: bool) -> Result<Value> {
        let token = field(r, "catalog")?;
        let mut registry = self.0.lock().unwrap();
        let Some(ticket) = registry.tickets.get_mut(token) else {
            return Ok(json!(true));
        };
        let load = ticket.load.clone();
        ticket.cancelled = true;
        if release {
            registry.tickets.remove(token);
        }
        let probe = registry
            .probes
            .get(token)
            .filter(|j| !j.cancel.swap(true, Ordering::AcqRel))
            .cloned();
        let stop = !load.finished()
            && !registry
                .tickets
                .values()
                .any(|t| !t.cancelled && Arc::ptr_eq(&t.load, &load))
            && !load.job.cancel.swap(true, Ordering::AcqRel);
        drop(registry);
        load.changed.notify_all();
        let stopped_probe = probe.map(|j| j.stop()).transpose();
        if stop {
            load.job.stop()?;
        }
        stopped_probe?;
        Ok(json!(true))
    }

    pub fn busy(&self, id: Option<&str>) -> bool {
        let registry = self.0.lock().unwrap();
        registry
            .probes
            .values()
            .any(|j| id.is_none_or(|id| id == j.profile))
            || registry
                .running
                .iter()
                .filter_map(Weak::upgrade)
                .any(|l| id.is_none_or(|id| id == l.id) && !l.finished())
    }

    pub fn reap(&self, now: Instant) {
        self.0
            .lock()
            .unwrap()
            .tickets
            .retain(|_, t| now.saturating_duration_since(t.touched) < IDLE || !t.load.finished());
    }

    pub fn forget(&self, root: &Path, id: &str) {
        let mut registry = self.0.lock().unwrap();
        registry.tickets.retain(|_, t| t.load.id != id);
        let mut cancelled = Vec::new();
        for load in registry
            .running
            .iter()
            .filter_map(Weak::upgrade)
            .filter(|load| load.id == id)
        {
            if !load.finished() && !load.job.cancel.swap(true, Ordering::AcqRel) {
                cancelled.push(load.job.clone());
            }
            load.changed.notify_all();
        }
        for job in registry.probes.values().filter(|job| job.profile == id) {
            if !job.cancel.swap(true, Ordering::AcqRel) {
                cancelled.push(job.clone());
            }
        }
        drop(registry);
        // The profile lock is held by the caller. Do not wait for network cancellation here.
        for job in cancelled {
            std::thread::spawn(move || {
                let _ = job.stop();
            });
        }
        // A failed cleanup never makes an old revision readable.
        let _ = cache::forget(root, id);
    }
}

#[derive(Deserialize)]
struct Page {
    #[serde(default)]
    query: String,
    #[serde(default)]
    starts: [usize; 3],
    #[serde(default)]
    anchor: String,
    #[serde(default)]
    selected: String,
    limit: usize,
}

impl Load {
    fn join(&self, force: bool) -> bool {
        let mut state = self.state.lock().unwrap();
        if state.finished || self.cancelled() || (force && state.skipping_types) {
            return false;
        }
        state.force |= force;
        true
    }

    fn update(&self, change: impl FnOnce(&mut Progress)) {
        let mut state = self.state.lock().unwrap();
        change(&mut state);
        state.unpublished = None;
        state.version += 1;
        self.changed.notify_all();
    }

    fn cancelled(&self) -> bool {
        self.job.cancel.load(Ordering::Acquire)
    }

    fn finished(&self) -> bool {
        self.state.lock().unwrap().finished
    }

    fn wait(&self, version: u64) -> Value {
        let state = self.state.lock().unwrap();
        let pending = |s: &mut Progress| s.version == version && !s.finished && !self.cancelled();
        let (mut state, _) = self
            .changed
            .wait_timeout_while(state, Duration::from_secs(3), |s| {
                pending(s) && s.unpublished.is_none()
            })
            .unwrap();
        // A small burst followed by a blocked network read must still reach
        // the UI. The subscriber handles the deadline, with no timer thread.
        if pending(&mut state)
            && let Some(start) = state.unpublished
        {
            let delay = Duration::from_millis(150).saturating_sub(start.elapsed());
            (state, _) = self
                .changed
                .wait_timeout_while(state, delay, pending)
                .unwrap();
            if pending(&mut state) && state.unpublished.take().is_some() {
                state.version += 1;
                self.changed.notify_all();
            }
        }
        json!({"version":state.version,"finished":state.finished || self.cancelled()})
    }

    pub fn page(&self, request: Value) -> Result<Value> {
        let page: Page = serde_json::from_value(request)?;
        ensure!(
            (1..=500).contains(&page.limit)
                && page.query.len() <= 4096
                && (page.anchor.is_empty() || valid_name(&page.anchor))
                && (page.selected.is_empty() || valid_name(&page.selected)),
            "Invalid catalog page"
        );
        let s = self.state.lock().unwrap();
        Ok(json!({
            "version":s.version, "count":s.index.len(), "cached":s.cached, "namesReady":s.names_ready,
            "verified":s.verified, "finished":s.finished, "error":s.error,
            "groups":s.index.page(&page.query, page.starts, page.limit, &page.anchor, &page.selected)
        }))
    }

    pub fn complete(&self, r: &Value) -> Result<Value> {
        let prefix = r["prefix"].as_str().context("Invalid catalog prefix")?;
        ensure!(prefix.len() <= 4096, "Invalid catalog prefix");
        Ok(self.state.lock().unwrap().index.prefix(prefix))
    }

    fn identify(
        &self,
        conn: &mut Conn,
        server: Option<&Identity>,
        p: &Profile,
    ) -> Result<Option<String>> {
        let (database, account): (String, String) = conn
            .query_first_opt("SELECT DATABASE(), CURRENT_USER()")?
            .context("Missing database identity")?
            .map_err(|_| anyhow::anyhow!("Missing database identity"))?;
        ensure!(database == self.database, "Database changed");
        let Some(server) = server else {
            return Ok(None);
        };
        let identity = serde_json::to_string(&(
            &self.id,
            self.revision,
            &p.host,
            p.port,
            &p.user,
            &p.ssh,
            p.tls,
            &p.ca,
            server,
            account,
            database,
        ))?;
        Ok(Some(identity))
    }

    fn confirmed(&self, name: &str) -> Option<Value> {
        let s = self.state.lock().unwrap();
        s.verified.then(|| {
            s.index.kind(name).map_or(
                Value::Null,
                |kind| json!({"name":name, "kind":kind.label()}),
            )
        })
    }

    /// A separate connection lets an exact lookup finish before the server
    /// sends the first row of its directory scan. No LIKE, wildcards or retries.
    fn exact(&self, mut p: Profile, pass: String, name: &str, job: &Job) -> Result<Value> {
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        // Only the primary scan may establish the expected server and account.
        let expected = self
            .state
            .lock()
            .unwrap()
            .identity
            .clone()
            .context("服务器标识不完整，请等待对象列表加载完成")?;
        p.database = self.database.clone();
        p.databases.clear();
        p.readonly = true;
        let mut link = Link::open(&p, pass, LinkUse::Session)?;
        link.catalog(job, |conn, server| {
            let identity = self.identify(conn, server, &p)?;
            ensure!(
                identity.as_ref() == Some(&expected),
                "Database identity changed"
            );
            ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
            for row in conn.exec_iter(EXACT, (name,))? {
                let (found, kind): (String, String) = mysql::from_row_opt(row?)?;
                if found == name {
                    return Ok(json!({"name":found, "kind":Kind::from_server(&kind).label()}));
                }
            }
            Ok(Value::Null)
        })
    }
}

// Cache reuse requires a direct schema-wide or global read grant. Role-only,
// per-table, unknown and partially revoked privileges fall back to a live scan.
// Inspect just the privilege and scope, never retain or report grant strings.
fn cache_allowed(conn: &mut Conn, database: &str) -> Result<bool> {
    let scope = format!("\x60{}\x60.*", database.replace('\x60', "\x60\x60"));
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
        if (target == "*.*" || target == scope)
            && privileges
                .split(", ")
                .any(|v| matches!(v, "SELECT" | "ALL PRIVILEGES"))
        {
            allowed = true;
        }
    }
    Ok(allowed)
}

impl Load {
    fn read_names(&self, conn: &mut Conn, warm: bool) -> Result<Index> {
        let mut next = Index::default();
        for row in conn.query_iter(NAMES)? {
            ensure!(!self.cancelled(), "已停止");
            let name: String = mysql::from_row_opt(row?)?;
            if warm {
                next.append(&name, Kind::Pending)?;
                continue;
            }
            // The next read may block indefinitely. Make every arrived name
            // searchable now, but coalesce UI notifications during a burst.
            let mut state = self.state.lock().unwrap();
            let index = Arc::get_mut(&mut state.index).context("Catalog already published")?;
            index.append(&name, Kind::Pending)?;
            let count = index.len();
            if count == 1 || count == 250 {
                state.version += 1;
                state.unpublished = None;
                self.changed.notify_all();
            } else if state.unpublished.is_none() {
                state.unpublished = Some(Instant::now());
                self.changed.notify_all();
            }
        }
        if !warm {
            next = self.state.lock().unwrap().index.snapshot();
        }
        next.finish(false)?;
        Ok(next)
    }

    fn refresh(&self, root: &Path, p: Profile, pass: String) -> Result<()> {
        ensure!(!self.cancelled(), "已停止");
        let mut link = Link::open(&p, pass, LinkUse::Session)?;
        link.catalog(&self.job, |conn, server| {
            let identity = self.identify(conn, server, &p)?;
            self.state.lock().unwrap().identity = identity.clone();
            let cache_key = identity.filter(|_| cache_allowed(conn, &p.database).unwrap_or(false));
            let cached = cache_key
                .as_deref()
                .and_then(|key| cache::read(root, &p, key).ok().flatten());
            let mut fresh = false;
            let old = cached.map(|(index, recent)| {
                let index = Arc::new(index);
                fresh = recent;
                self.update(|s| {
                    s.index = index.clone();
                    s.cached = true;
                });
                index
            });
            ensure!(!self.cancelled(), "已停止");
            let names = self.read_names(conn, old.is_some())?;
            ensure!(!self.cancelled(), "已停止");
            let same = old.filter(|prior| prior.matches(&names));
            let unchanged = same.is_some();
            let current = same.unwrap_or_else(|| Arc::new(names));
            let mut skip = false;
            self.update(|s| {
                s.index = current.clone();
                s.cached = false;
                s.names_ready = true;
                s.verified = current.len() == 0;
                skip = !s.force && unchanged && fresh && current.typed();
                s.skipping_types = skip;
            });
            if let Some(key) = cache_key.as_deref().filter(|_| !unchanged) {
                let _ = cache::write(root, &p, key, &current, || !self.cancelled());
            }
            if current.len() == 0 || skip {
                return Ok(());
            }
            // One background pass, never repeated per page or per row. Keep
            // a complete names-only snapshot even when type reads fail.
            ensure!(!self.cancelled(), "已停止");
            let mut typed = Index::default();
            for row in conn.query_iter(TYPES)? {
                ensure!(!self.cancelled(), "已停止");
                let (name, kind): (String, String) = mysql::from_row_opt(row?)?;
                typed.append(&name, Kind::from_server(&kind))?;
            }
            typed.finish(false)?;
            ensure!(!self.cancelled(), "已停止");
            ensure!(
                current.matches(&typed),
                "Catalog changed during type discovery"
            );
            let typed = Arc::new(typed);
            self.update(|s| {
                s.index = typed.clone();
                s.verified = true;
            });
            if let Some(key) = cache_key.as_deref() {
                let _ = cache::write(root, &p, key, &typed, || !self.cancelled());
            }
            Ok(())
        })
    }
}
