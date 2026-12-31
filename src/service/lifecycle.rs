//! One listener per library. Only a service started on demand can be adopted.
//! The lifetime descriptor is never replaced, so the listener can poll it
//! without holding a lock across a blocking wait.
use super::*;
use std::{os::fd::AsRawFd, sync::OnceLock};

const IDLE: Duration = Duration::from_secs(300);
const PROTOCOL: u32 = 1;

pub(super) fn build() -> u64 {
    static BUILD: OnceLock<u64> = OnceLock::new();
    *BUILD.get_or_init(|| {
        include_str!("../../Cargo.toml")
            .lines()
            .find_map(|line| line.strip_prefix("build = "))
            .and_then(|v| v.parse().ok())
            .expect("missing SQLPier build number")
    })
}

pub(super) enum Startup {
    Manual,
    Desktop(u32),
    Cli,
}

pub(super) struct Lifecycle {
    startup: Startup,
    instance: Uuid,
    started: Instant,
    last_use: Mutex<Instant>,
    clients: AtomicUsize,
    adopted: OnceLock<(u32, UnixStream)>,
}

impl Lifecycle {
    pub(super) fn new(startup: Startup) -> Self {
        let now = Instant::now();
        Self {
            startup,
            instance: Uuid::new_v4(),
            started: now,
            last_use: Mutex::new(now),
            clients: AtomicUsize::new(0),
            adopted: OnceLock::new(),
        }
    }

    pub(super) fn owner(&self) -> Option<u32> {
        match self.startup {
            Startup::Desktop(pid) => Some(pid),
            _ => self.adopted.get().map(|(pid, _)| *pid),
        }
    }

    pub(super) fn owner_fd(&self) -> i32 {
        match self.startup {
            Startup::Desktop(_) => libc::STDIN_FILENO,
            _ => self.adopted.get().map_or(-1, |(_, fd)| fd.as_raw_fd()),
        }
    }

    pub(super) fn confirm_exit(&self) {
        if let Some((_, stream)) = self.adopted.get() {
            let mut socket = stream;
            let _ = socket.write_all(b"1");
        }
    }

    pub(super) fn temporary(&self) -> bool {
        matches!(self.startup, Startup::Cli) && self.adopted.get().is_none()
    }

    pub(super) fn identity(&self) -> Value {
        let owner = self.owner();
        let mode = if owner.is_some() {
            "desktop"
        } else if matches!(self.startup, Startup::Cli) {
            "cli"
        } else {
            "manual"
        };
        json!({"version":env!("CARGO_PKG_VERSION"),"build":build(),"lifecycleProtocol":PROTOCOL,
            "pid":std::process::id(),"instance":self.instance.to_string(),"mode":mode,"desktopOwner":owner})
    }

    fn matches(&self, r: &Value) -> bool {
        r["pid"] == std::process::id() && r["instance"] == self.instance.to_string()
    }

    pub(super) fn open_channel(&self) {
        self.clients.fetch_add(1, Ordering::AcqRel);
    }
    pub(super) fn close_channel(&self) {
        self.touch();
        self.clients.fetch_sub(1, Ordering::AcqRel);
    }
    pub(super) fn touch(&self) {
        if self.temporary() {
            *self.last_use.lock().unwrap() = Instant::now();
        }
    }
    pub(super) fn usage(&self) -> Usage<'_> {
        Usage(self)
    }

    fn remaining(&self) -> Duration {
        IDLE.saturating_sub(self.last_use.lock().unwrap().elapsed())
    }

    pub(super) fn wake_after(&self) -> Option<Duration> {
        // With an overdue timer and a busy session the normal listener poll
        // suffices. The last session release starts a full new idle window.
        self.temporary()
            .then(|| self.remaining())
            .filter(|t| !t.is_zero())
    }
}

pub(super) struct Usage<'a>(&'a Lifecycle);
impl Drop for Usage<'_> {
    fn drop(&mut self) {
        self.0.touch();
    }
}

impl State {
    // Do not commit ownership while the desktop is still verifying the
    // offer. A dropped probe must leave existing terminal transactions alone.
    pub(super) fn attach(self: &Arc<Self>, r: &Value, mut socket: &UnixStream) -> Result<Value> {
        let pid = stdio::peer_pid(socket)? as u32;
        ensure!(
            self.lifecycle.temporary() && self.lifecycle.matches(r) && r["owner"] == pid,
            "服务进程已变更"
        );
        socket.set_read_timeout(Some(Duration::from_secs(5)))?;
        let offer = json!({"ok":true,"data":self.lifecycle.identity()});
        ensure!(transport::write_reply(socket, &offer), "服务进程已变更");
        let mut accepted = [0u8];
        socket.read_exact(&mut accepted)?;
        ensure!(
            accepted == *b"1" && !transport::disconnected(socket),
            "服务进程已变更"
        );
        let _request = self.requests.read().unwrap();
        let mut http = self.mcp_http.lock().unwrap();
        ensure!(
            !self.quit.load(Ordering::Acquire)
                && self.lifecycle.temporary()
                && self.lifecycle.matches(r)
                && r["owner"] == pid,
            "服务进程已变更"
        );
        self.lifecycle
            .adopted
            .set((pid, socket.try_clone()?))
            .map_err(|_| anyhow::anyhow!("服务进程已变更"))?;
        http.listen(self);
        Ok(self.lifecycle.identity())
    }

    // Asynchronous SQL can outlive its client. Keep its pages available for
    // the full idle window measured from completion, even without another RPC.
    fn work(&self) -> usize {
        let (mut running, mut last) = self.activity.work();
        for job in self.jobs.lock().unwrap().values() {
            let data = job.store.lock().unwrap();
            if data.finished {
                last = last.max(Some(data.touched));
            } else {
                running += 1;
            }
        }
        let (copies, changed) = self.copies.work();
        if self.lifecycle.temporary()
            && let Some(at) = last.max(changed)
        {
            let mut start = self.lifecycle.last_use.lock().unwrap();
            *start = (*start).max(at);
        }
        let reads = self
            .reads
            .lock()
            .unwrap()
            .iter()
            .filter(|job| job.strong_count() > 0)
            .count();
        running + reads + copies + self.catalogs.pending_jobs().len()
    }

    pub(super) fn service_status(&self) -> Value {
        let mut data = {
            let http = self.mcp_http.lock().unwrap();
            let mut info = self.lifecycle.identity();
            info["mcpHttp"] = http.status();
            info
        };
        let tasks = self.work();
        let sessions = self.sessions.lock().unwrap().len();
        let clients = self.lifecycle.clients.load(Ordering::Acquire);
        let profiles = self.profiles.lock().unwrap();
        let terminals = profiles
            .live
            .values()
            .filter(|e| e.terminal.is_some())
            .count();
        data["cliClients"] = json!(clients + terminals);
        data["sessions"] = json!(sessions);
        data["activeTasks"] = json!(tasks);
        data["uptimeSeconds"] = json!(self.lifecycle.started.elapsed().as_secs());
        data["idleRemainingSeconds"] = if data["mode"] == "cli"
            && clients == 0
            && profiles.live.is_empty()
            && tasks == 0
            && sessions == 0
        {
            json!(self.lifecycle.remaining().as_millis().div_ceil(1000))
        } else {
            Value::Null
        };
        data
    }

    pub(super) fn expire_cli(&self) -> bool {
        self.lifecycle.temporary()
            && self.lifecycle.remaining().is_zero()
            && self.shutdown("idle", &Value::Null).is_ok()
    }

    // Admission is exclusive only for the final check. In particular, never
    // detach any workspace or set Activity::stopping on a partial refusal.
    pub(super) fn shutdown(&self, op: &str, r: &Value) -> Result<Value> {
        let _exclusive = self
            .requests
            .try_write()
            .map_err(|_| anyhow::anyhow!("后台仍在处理请求，请稍后再试"))?;
        ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
        let life = &self.lifecycle;
        if op == "desktopQuit" {
            ensure!(
                life.owner().is_some()
                    && r["owner"].as_u64() == life.owner().map(u64::from)
                    && r["pid"] == std::process::id()
                    && (life.adopted.get().is_none() || life.matches(r)),
                "服务进程已变更"
            );
        } else if op == "retireCli" || op == "idle" {
            ensure!(
                life.temporary()
                    && (op == "idle"
                        || (life.matches(r) && r["build"].as_u64().is_some_and(|v| v > build()))),
                "服务进程已变更"
            );
        }
        // A live command channel also covers the gap between a preview
        // and confirmation or between finishing SQL and reading its receipt.
        ensure!(
            life.clients.load(Ordering::Acquire) == 0,
            "后台仍在处理请求，请稍后再试"
        );
        ensure!(self.work() == 0, "有运行中的查询");
        let profiles = self.profiles.lock().unwrap();
        if op == "retireCli" {
            ensure!(profiles.volatile.is_empty(), "请先关闭所有查询会话");
        }
        let terminal = |id: &str| profiles.live.get(id).is_some_and(|e| e.terminal.is_some());
        if op == "desktopQuit" {
            ensure!(
                !self
                    .jobs
                    .lock()
                    .unwrap()
                    .values()
                    .any(|job| terminal(&job.profile)),
                "后台仍在处理请求，请稍后再试"
            );
        }
        let mut sessions = self.sessions.lock().unwrap();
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
                if terminal(profile) {
                    ensure!(
                        tab.check_reconnect().is_ok(),
                        "Review the active terminal session"
                    );
                    continue;
                }
                let lease = approved
                    .get(&(profile.as_str(), session.as_str()))
                    .context("请先关闭所有查询会话")?;
                ensure!(
                    *lease == tab.lease,
                    "Session changed. Open a new query tab."
                );
            }
        } else {
            ensure!(
                profiles.live.is_empty() && sessions.is_empty(),
                "请先关闭所有查询会话"
            );
            ensure!(
                op != "idle" || life.remaining().is_zero(),
                "后台仍在处理请求，请稍后再试"
            );
        }
        self.activity.begin_shutdown()?;
        self.quit.store(true, Ordering::Release);
        // Publish EOF before acknowledging shutdown, independently of the OS
        // order for closing descriptors when the service process exits.
        for (_, terminal) in profiles
            .live
            .values()
            .filter_map(|entry| entry.terminal.as_ref())
        {
            let _ = terminal.shutdown(std::net::Shutdown::Write);
        }
        let closing = std::mem::take(&mut *sessions);
        drop(sessions);
        drop(profiles);
        drop(closing);
        Ok(json!(true))
    }
}

pub(super) fn compatible(info: &Value) -> bool {
    info["version"] == env!("CARGO_PKG_VERSION")
        && info["build"] == build()
        && info["lifecycleProtocol"] == PROTOCOL
        && info["instance"]
            .as_str()
            .is_some_and(|v| Uuid::parse_str(v).is_ok())
        && info["pid"].as_u64().is_some_and(|p| p > 0)
}

// This exchange is for readiness only. It must never receive a user operation.
// A legacy daemon cannot prove ownership and must be stopped by its operator.
pub(super) fn prepare() -> Result<Value> {
    let status = || -> Result<Value> {
        let mut reply = send_request(json!({"op":"status"}), false)?;
        ensure!(reply["ok"] == true, "{}", reply["error"]);
        Ok(reply["data"].take())
    };
    let current = status()?;
    if current["running"] == false || compatible(&current) {
        return Ok(current);
    }
    ensure!(
        current["mode"] == "cli"
            && current["lifecycleProtocol"] == PROTOCOL
            && current["build"].as_u64().is_some_and(|old| old < build())
            && current["idleRemainingSeconds"].is_u64()
            && current["pid"].is_u64()
            && current["instance"]
                .as_str()
                .is_some_and(|v| Uuid::parse_str(v).is_ok()),
        "Incompatible SQLPier service. Check sqlpier status and finish work before restarting the service."
    );
    // Closing the listener precedes draining workers and releasing the lock.
    let lock = fs::File::open(root_path()?.join("service.lock"))?;
    let reply = send_request(
        json!({"op":"retireCli","pid":current["pid"],
        "instance":current["instance"],"build":build()}),
        false,
    )?;
    ensure!(
        reply["ok"] == true && reply["data"] == true,
        "服务进程已变更"
    );
    for _ in 0..100 {
        match lock.try_lock_shared() {
            Ok(()) => return Ok(json!({"running":false})),
            Err(fs::TryLockError::WouldBlock) => thread::sleep(Duration::from_millis(25)),
            Err(error) => return Err(error.into()),
        }
    }
    let next = status()?;
    ensure!(compatible(&next), "服务正在关闭");
    Ok(next)
}
