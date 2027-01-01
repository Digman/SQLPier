//! A capability refers to a single immutable preview. Only a ready preview can
//! transition to writing. A lost start response is recovered by receipt, never retry.
use super::{AuditEvent, Caller, Profiles, State, field, request_id};
use crate::db::copy::{self, Action, Endpoint, Login, Plan, Progress, Report, Spec};
use anyhow::{Context, Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    collections::HashMap,
    net::{Shutdown, TcpStream},
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    thread,
    time::Instant,
};
use uuid::Uuid;

#[derive(Default)]
pub(super) struct Registry {
    tasks: Mutex<HashMap<Uuid, Arc<Task>>>,
    workers: Mutex<Vec<thread::JoinHandle<()>>>,
}

struct Task {
    spec: Spec,
    stop: AtomicBool,
    reader: Mutex<Option<TcpStream>>,
    state: Mutex<Status>,
}

struct Status {
    phase: &'static str,
    stage: &'static str,
    current: usize,
    inspecting: Option<(String, String, String)>,
    plan: Option<Arc<Plan>>,
    reports: Vec<Report>,
    receipt: Option<Uuid>,
    error: String,
    touched: Instant,
}

impl Registry {
    pub(super) fn work(&self) -> (usize, Option<Instant>) {
        let mut running = 0;
        let mut last = None;
        for task in self.tasks.lock().unwrap().values() {
            let status = task.state.lock().unwrap();
            if status.busy() {
                running += 1;
            } else {
                last = last.max(Some(status.touched));
            }
        }
        (running, last)
    }
    pub(super) fn detach(&self, id: &str) {
        for task in self.tasks.lock().unwrap().values() {
            if task.spec.source.id == id || task.spec.target.id == id {
                task.cancel();
            }
        }
    }
    pub(super) fn reap(&self, now: Instant) {
        self.tasks.lock().unwrap().retain(|_, t| {
            let s = t.state.lock().unwrap();
            s.busy() || now.saturating_duration_since(s.touched) < super::RESULT_IDLE
        });
    }

    // A terminal receipt can be released before its audit has been persisted.
    // Track the thread independently of the lifetime of the receipt.
    fn track(&self, worker: thread::JoinHandle<()>) {
        let mut workers = self.workers.lock().unwrap();
        workers.retain(|w| !w.is_finished());
        workers.push(worker);
    }

    /// Admission has stopped. Interrupt readers, then let the caller join outside all locks.
    pub(super) fn begin_shutdown(&self) -> Vec<thread::JoinHandle<()>> {
        let tasks = std::mem::take(&mut *self.tasks.lock().unwrap());
        for task in tasks.values() {
            task.cancel();
        }
        std::mem::take(&mut *self.workers.lock().unwrap())
    }
}

impl Status {
    fn busy(&self) -> bool {
        matches!(self.phase, "planning" | "running")
    }

    fn audit<'a>(&self, id: &'a str, started: Instant, origin: Option<Caller>) -> AuditEvent<'a> {
        let mut event = AuditEvent::local(id, "database_copy", self.phase == "finished");
        event.origin = origin;
        event.unknown = self.phase == "unknown";
        event.elapsed = Some(started.elapsed());
        // Per-table counters cover acknowledged commits only.
        if !event.unknown {
            event.affected = Some(
                self.reports
                    .iter()
                    .map(|r| r.counts.inserted + r.counts.updated)
                    .sum(),
            );
        }
        event
    }

    fn page(&mut self, offset: usize, detail: Option<usize>) -> Result<Value> {
        self.touched = Instant::now();
        let mut entries = Vec::new();
        let mut destructive = false;
        let mut actionable = false;
        let mut sql = None;
        if let Some(plan) = &self.plan {
            ensure!(offset <= plan.items.len(), "copy.invalid");
            if let Some(index) = detail {
                sql = Some(plan.items.get(index).context("copy.invalid")?.statements());
            }
            for (i, t) in plan.items.iter().enumerate() {
                destructive |= t.action == Action::Rebuild;
                actionable |= t.action != Action::Skip;
                if i >= offset && i - offset < 200 {
                    entries.push(json!({"from":t.from,"to":t.to,"table":t.table,
                        "action":t.action,"conflict":t.conflict,"createDatabase":t.create_db.is_some(),
                        "constraints":t.constraints.len(),"report":self.reports[i]}));
                }
            }
        }
        Ok(
            json!({"phase":self.phase,"stage":self.stage,"current":self.current,
            "error":self.error,"inspecting":self.inspecting,
            "total":self.reports.len(),"offset":offset,"items":entries,
            "complete":self.reports.iter().filter(|r|r.done).count(),"sql":sql,
            "destructive":destructive,"actionable":actionable}),
        )
    }

    fn admit(&mut self, request: Uuid, confirmed: bool, destructive: bool) -> Result<Arc<Plan>> {
        ensure!(
            self.phase == "ready" && self.receipt.is_none() && confirmed,
            "copy.confirm"
        );
        let plan = self.plan.as_ref().context("copy.changed")?;
        ensure!(
            plan.items.iter().any(|t| t.action != Action::Skip),
            "copy.empty"
        );
        ensure!(
            destructive == plan.items.iter().any(|t| t.action == Action::Rebuild),
            "copy.confirm"
        );
        self.receipt = Some(request);
        self.phase = "running";
        self.stage = "inspect";
        self.current = 0;
        Ok(plan.clone())
    }
}

impl Progress for Task {
    fn check(&self) -> Result<()> {
        ensure!(!self.stop.load(Ordering::Acquire), "copy.cancelled");
        Ok(())
    }
    fn reading(&self, socket: Option<TcpStream>) {
        *self.reader.lock().unwrap() = socket;
    }
    fn inspect(&self, index: usize, from: &str, to: &str, table: &str) {
        let mut s = self.state.lock().unwrap();
        s.current = index;
        s.stage = "inspect";
        s.inspecting = Some((from.to_owned(), to.to_owned(), table.to_owned()));
    }
    fn stage(&self, index: usize, phase: &'static str) {
        let mut s = self.state.lock().unwrap();
        s.current = index;
        s.stage = phase;
        s.inspecting = None;
    }
    fn record(&self, index: usize, report: &Report) {
        self.state.lock().unwrap().reports[index] = report.clone();
    }
}

// Database errors can contain row values, credentials or SQL. Return stable
// localization keys plus the numeric server error only.
fn message(error: &anyhow::Error) -> String {
    if let Some(mysql::Error::MySqlError(e)) = error.downcast_ref::<mysql::Error>() {
        return format!("copy.server:{}", e.code);
    }
    let key = error.to_string();
    if key.starts_with("copy.") {
        key
    } else {
        "copy.failed".into()
    }
}

impl Task {
    fn cancel(&self) {
        self.stop.store(true, Ordering::Release);
        // Only interrupt the private reader. Leave a target commit in flight
        // long enough to obtain its outcome and never reuse either connection.
        if let Some(stream) = self.reader.lock().unwrap().as_ref() {
            let _ = stream.shutdown(Shutdown::Both);
        }
    }

    fn new(spec: Spec) -> Self {
        Self {
            spec,
            stop: AtomicBool::new(false),
            reader: Mutex::new(None),
            state: Mutex::new(Status {
                phase: "planning",
                stage: "inspect",
                current: 0,
                inspecting: None,
                plan: None,
                reports: Vec::new(),
                receipt: None,
                error: String::new(),
                touched: Instant::now(),
            }),
        }
    }

    fn launch(
        self: &Arc<Self>,
        registry: &Registry,
        src: Login,
        dst: Login,
        plan: Option<Arc<Plan>>,
        audit: Option<(Arc<State>, String, Option<Caller>)>,
    ) {
        let task = self.clone();
        let worker = thread::Builder::new()
            .name("database-copy".into())
            .spawn(move || {
                let started = Instant::now();
                let writing = plan.is_some();
                let result = catch_unwind(AssertUnwindSafe(|| -> Result<Option<Plan>> {
                    task.check()?;
                    if let Some(plan) = plan {
                        copy::execute(&task.spec, &plan, src, dst, task.as_ref())?;
                        Ok(None)
                    } else {
                        let preview = copy::preview(&task.spec, src, dst, task.as_ref())?;
                        task.check()?;
                        Ok(Some(preview))
                    }
                }));
                task.reading(None);
                let mut s = task.state.lock().unwrap();
                s.touched = Instant::now();
                match result {
                    Ok(Ok(Some(_))) if task.stop.load(Ordering::Acquire) => {
                        s.phase = "cancelled";
                        s.error = "copy.cancelled".into();
                    }
                    Ok(Ok(Some(preview))) => {
                        s.inspecting = None;
                        s.reports = vec![Report::default(); preview.items.len()];
                        s.plan = Some(Arc::new(preview));
                        s.phase = "ready";
                    }
                    Ok(Ok(None)) => s.phase = "finished",
                    Ok(Err(error)) => {
                        s.error = message(&error);
                        s.phase = if s.reports.iter().any(|r| r.unknown) {
                            "unknown"
                        } else if s.error == "copy.cancelled"
                            || (s.error == "copy.failed" && task.stop.load(Ordering::Acquire))
                        {
                            s.error = "copy.cancelled".into();
                            "cancelled"
                        } else {
                            "failed"
                        };
                    }
                    Err(_) => {
                        s.error = "copy.failed".into();
                        s.phase = if writing { "unknown" } else { "failed" };
                    }
                }
                if let Some((service, id, origin)) = audit {
                    let event = s.audit(&id, started, origin);
                    drop(s);
                    service.log(event);
                }
            });
        if let Ok(worker) = worker {
            registry.track(worker);
        } else {
            let mut s = self.state.lock().unwrap();
            s.phase = "failed";
            s.error = "copy.failed".into();
        }
    }
}

fn login(profiles: &Profiles, endpoint: &Endpoint, write: bool) -> Result<Login> {
    let entry = profiles.live.get(&endpoint.id).context("copy.changed")?;
    ensure!(
        entry
            .source
            .as_ref()
            .is_none_or(|s| s.current.load(Ordering::Acquire)),
        "copy.changed"
    );
    let (p, pass) = State::resolve(profiles, &endpoint.id, false)?;
    ensure!(
        p.revision == endpoint.revision && !p.is_sqlite(),
        "copy.changed"
    );
    // Renaming a favorite or changing its environment leaves existing desktop
    // tabs open. A CLI confirmation belongs to the display the operator saw.
    if entry.terminal.is_some() {
        let saved = entry.source.as_ref().context("copy.changed")?;
        ensure!(
            profiles.items.iter().any(|item| item.id == saved.id
                && item.revision == p.revision
                && item.view_revision == p.view_revision),
            "copy.changed"
        );
    }
    ensure!(!write || !p.readonly, "copy.readonly");
    Ok((p, pass))
}

impl State {
    pub(super) fn copy_request(self: &Arc<Self>, op: &str, r: &Value) -> Result<Value> {
        // Keep the same profiles -> tasks lock order as workspace socket EOF.
        // No connection, query or join runs while either lock is held.
        let profiles = self.profiles.lock().unwrap();
        let mut tasks = self.copies.tasks.lock().unwrap();
        if op == "copyPlan" {
            let spec: Spec = serde_json::from_value(r["spec"].clone())
                .map_err(|_| anyhow::anyhow!("copy.invalid"))?;
            spec.validate()?;
            let src = login(&profiles, &spec.source, false)?;
            let dst = login(&profiles, &spec.target, true)?;
            ensure!(
                !tasks
                    .values()
                    .any(|t| t.spec.target.id == spec.target.id && t.state.lock().unwrap().busy()),
                "copy.busy"
            );
            let task = Arc::new(Task::new(spec));
            let id = Uuid::new_v4();
            tasks.insert(id, task.clone());
            drop(tasks);
            drop(profiles);
            task.launch(&self.copies, src, dst, None, None);
            return Ok(json!({"job":id.to_string()}));
        }
        let job = Uuid::parse_str(field(r, "job")?).context("copy.changed")?;
        let task = tasks.get(&job).context("copy.changed")?.clone();
        match op {
            "copyStart" => {
                let src = login(&profiles, &task.spec.source, false)?;
                let dst = login(&profiles, &task.spec.target, true)?;
                task.check()?;
                let preview = task
                    .state
                    .lock()
                    .unwrap()
                    .plan
                    .clone()
                    .context("copy.changed")?;
                ensure!(
                    !tasks.values().any(|t| {
                        if Arc::ptr_eq(t, &task) {
                            return false;
                        }
                        let other = t.state.lock().unwrap();
                        other.busy()
                            && (t.spec.target.id == task.spec.target.id
                                || other.plan.as_ref().is_some_and(|p| preview.overlaps(p)))
                    }),
                    "copy.busy"
                );
                let plan = task.state.lock().unwrap().admit(
                    request_id(r)?,
                    r["confirmed"] == true,
                    r["rebuild"].as_bool().context("copy.invalid")?,
                )?;
                let id = &task.spec.target.id;
                let target = &profiles.live[id];
                let origin = target.terminal.as_ref().map(|(caller, _)| *caller);
                let audit_id = target.source.as_ref().map_or(id, |s| &s.id).clone();
                drop(tasks);
                drop(profiles);
                task.launch(
                    &self.copies,
                    src,
                    dst,
                    Some(plan),
                    Some((self.clone(), audit_id, origin)),
                );
                Ok(json!({"job":job.to_string()}))
            }
            "copyStatus" | "copyReceipt" => {
                drop(tasks);
                drop(profiles);
                let mut status = task.state.lock().unwrap();
                if op == "copyReceipt" {
                    ensure!(status.receipt == Some(request_id(r)?), "copy.noReceipt");
                }
                status.page(
                    r["offset"].as_u64().unwrap_or_default() as usize,
                    r["detail"].as_u64().map(|v| v as usize),
                )
            }
            "copyCancel" => {
                task.cancel();
                let mut s = task.state.lock().unwrap();
                if s.phase == "ready" {
                    s.phase = "cancelled";
                }
                Ok(json!(true))
            }
            "copyRelease" => {
                ensure!(!task.state.lock().unwrap().busy(), "copy.busy");
                tasks.remove(&job);
                Ok(json!(true))
            }
            _ => bail!("copy.invalid"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::{sync::mpsc, time::Duration};

    fn task() -> Arc<Task> {
        let spec = serde_json::from_value(json!({
            "source": {"id": "source", "revision": 1},
            "target": {"id": "destination", "revision": 2},
            "mode": "full", "existing": "keep", "conflict": "skip", "create": false,
            "mappings": [{"from": "sales", "to": "archive", "tables": ["orders"]}]
        }))
        .unwrap();
        Arc::new(Task::new(spec))
    }

    #[test]
    fn cli_confirmation_rechecks_the_selected_favorite_without_changing_desktop_tabs() -> Result<()>
    {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_owned())?;
        let mut profile = super::super::new_profile(&json!({
            "name":"copy fixture", "user":"fixture", "remember":false, "readonly":false
        }))?;
        profile.id = "copy-fixture".into();
        let mut request = json!({"id":profile.id, "revision":profile.revision, "viewRevision":profile.view_revision});
        {
            let mut profiles = state.profiles.lock().unwrap();
            profiles.volatile.insert(profile.id.clone(), String::new());
            profiles.items.push(profile);
        }
        let (socket, _peer) = std::os::unix::net::UnixStream::pair()?;
        let open = |op: &str, request: &mut Value| -> Result<_> {
            request["op"] = json!(op);
            let (owner, data) = state.open_workspace(request, &socket)?;
            if op == "cli.2.open" {
                assert_eq!(data["copyProtocol"], 1);
            } else {
                assert!(data.get("copyProtocol").is_none());
            }
            Ok((
                owner,
                Endpoint {
                    id: field(&data, "workspace")?.to_owned(),
                    revision: request["revision"].as_u64().unwrap(),
                },
            ))
        };
        let (_cli, cli) = open("cli.2.open", &mut request)?;
        let (_desktop, desktop) = open("workspaceOpen", &mut request)?;
        let mut profiles = state.profiles.lock().unwrap();
        assert!(login(&profiles, &cli, true).is_ok());
        assert!(profiles.live[&cli.id].terminal.is_some());
        assert!(profiles.live[&desktop.id].terminal.is_none());
        profiles.items.last_mut().unwrap().view_revision += 1;
        assert!(login(&profiles, &cli, true).is_err());
        assert!(login(&profiles, &cli, false).is_err());
        assert!(login(&profiles, &desktop, true).is_ok());
        Ok(())
    }

    #[test]
    fn delayed_planning_cancel_remains_readable_after_owners_close() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_owned())?;
        let task = task();
        let job = Uuid::new_v4();
        state.copies.tasks.lock().unwrap().insert(job, task.clone());
        let request = |op| state.copy_request(op, &json!({"job":job.to_string()}));
        assert_eq!(request("copyCancel")?, true);
        state.copies.detach(&task.spec.source.id);
        state.copies.detach(&task.spec.target.id);
        assert!(task.check().is_err());
        assert_eq!(request("copyRelease").unwrap_err().to_string(), "copy.busy");
        assert_eq!(request("copyStatus")?["phase"], "planning");
        // The worker acknowledges cancellation after the CLI has exited.
        task.state.lock().unwrap().phase = "cancelled";
        assert_eq!(request("copyStatus")?["phase"], "cancelled");
        assert_eq!(request("copyRelease")?, true);
        assert!(request("copyStatus").is_err());
        Ok(())
    }

    #[test]
    fn unknown_commit_never_reports_a_definite_total() {
        let task = task();
        let mut status = task.state.lock().unwrap();
        let now = Instant::now();
        status.reports = vec![Report::default(), Report::default()];
        status.phase = "unknown";
        let caller = Caller::Cli(Uuid::new_v4());
        let event = status.audit("destination", now, Some(caller));
        assert!(event.origin == Some(caller));
        assert!(event.unknown && !event.ok && event.affected.is_none());
        status.reports[0].counts.inserted = 5;
        status.reports[1].counts.updated = 2;
        status.reports[1].counts.skipped = 3;
        assert_eq!(status.audit("destination", now, None).affected, None);
        for phase in ["cancelled", "failed", "finished"] {
            status.phase = phase;
            let event = status.audit("destination", now, None);
            assert!(event.origin.is_none());
            assert_eq!(event.ok, phase == "finished");
            assert!(!event.unknown);
            assert_eq!(event.affected, Some(7));
        }
    }

    #[test]
    fn shutdown_cancels_active_copies_and_keeps_workers_after_release() {
        let registry = Registry::default();
        let planning = task();
        let running = task();
        running.state.lock().unwrap().phase = "running";
        for active in [&planning, &running] {
            registry
                .tasks
                .lock()
                .unwrap()
                .insert(Uuid::new_v4(), active.clone());
        }
        // The receipt is gone, but the audit portion of its worker is still in flight.
        let (finish, pending) = mpsc::channel();
        registry.track(thread::spawn(move || {
            pending.recv_timeout(Duration::from_secs(5)).unwrap();
        }));
        let workers = registry.begin_shutdown();
        assert!(planning.check().is_err() && running.check().is_err());
        assert!(registry.tasks.try_lock().unwrap().is_empty());
        assert!(registry.workers.try_lock().unwrap().is_empty());
        assert_eq!(workers.len(), 1);
        finish.send(()).unwrap();
        for worker in workers {
            worker.join().unwrap();
        }
    }
}
