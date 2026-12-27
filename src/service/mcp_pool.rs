//! 仅借出同桥接、同授权和同库的独占读取连接。用户查询执行后须先重置，失败即关闭。
use super::*;
use crate::db::{McpOpening, McpResetTiming, RowChange, WriteError};
use mcp::{ConnectionState, ConnectionTiming, Problem};
use std::{
    net::TcpStream,
    sync::mpsc::{self, Receiver, TryRecvError},
};

/// 没有超时保护时不执行。返回前确保定时器和可能的取消请求均已结束。
pub(super) fn timed<T>(job: &Job, work: impl FnOnce() -> Result<T>) -> Result<T> {
    thread::scope(|scope| {
        let (_complete, rx) = std::sync::mpsc::channel::<()>();
        thread::Builder::new().spawn_scoped(scope, move || {
            if matches!(
                rx.recv_timeout(Duration::from_secs(20)),
                Err(std::sync::mpsc::RecvTimeoutError::Timeout)
            ) && !job.cancel.swap(true, Ordering::AcqRel)
            {
                let _ = job.stop();
            }
        })?;
        work()
    })
}

const IDLE: Duration = Duration::from_secs(60);
const LIFETIME: Duration = Duration::from_secs(300);
const LIMIT: usize = 2;

#[derive(Clone, PartialEq, Eq)]
struct Key {
    client: Uuid,
    id: String,
    revision: u64,
    access: u64,
    database: String,
}

impl Key {
    fn for_read(t: &mcp::Ticket, p: &Profile) -> Option<Self> {
        if p.is_sqlite() {
            return None;
        }
        Some(Self {
            client: t.borrow_client()?,
            id: p.id.clone(),
            revision: p.revision,
            access: p.access_revision,
            database: p.database.clone(),
        })
    }

    fn authorized(&self, p: &Profile) -> bool {
        p.id == self.id
            && p.mcp.enabled()
            && p.revision == self.revision
            && p.access_revision == self.access
    }
}

struct Idle {
    key: Key,
    session: Session,
    born: Instant,
    seen: Instant,
    demand: Demand,
}

// 连续两次实际等待才准备备用连接。忽略本机调度抖动，慢查询之间的空档不累计。
enum Demand {
    Single,
    Waited,
    Expand,
    Paired(Arc<()>),
}

impl Demand {
    fn after(self, wait: Duration) -> Self {
        let waited = wait >= Duration::from_millis(1);
        match &self {
            // 同伴尚在使用，或准备失败后本轮连续等待尚未结束，都不再登录。
            Self::Paired(id) if Arc::strong_count(id) > 1 || waited => self,
            _ if !waited => Self::Single,
            Self::Waited | Self::Expand => Self::Expand,
            _ => Self::Waited,
        }
    }

    fn paired_with(&self, other: &Self) -> bool {
        matches!((self, other), (Self::Paired(a), Self::Paired(b)) if Arc::ptr_eq(a, b))
    }
}

/// 元数据连接可直接使用。用户 SQL 的连接只能在重置成功后交给下一个请求。
enum Session {
    Ready(Link, Option<McpResetTiming>),
    Used(Link, thread::ThreadId, Arc<TcpStream>),
    Resetting(Receiver<(Link, McpResetTiming)>, Weak<TcpStream>),
    // 只占一个空闲名额。借用者不等待建连，失效时移除此名额即可阻止发布。
    Opening(Arc<McpOpening>),
}

fn interrupt(socket: &Weak<TcpStream>) {
    if let Some(socket) = socket.upgrade() {
        let _ = socket.shutdown(std::net::Shutdown::Both);
    }
}

fn reset(mut link: Link, socket: Arc<TcpStream>) -> Option<(Link, McpResetTiming)> {
    if !link.mcp_socket_idle() {
        return None;
    }
    let timing = link.reset_mcp(&socket).ok()?;
    // 发布连接前解除可中断状态。若撤权正在并发中断它，则直接丢弃。
    Arc::into_inner(socket)?;
    Some((link, timing))
}

impl Session {
    fn stale(&self, pass: &str) -> bool {
        match self {
            Self::Ready(link, _) | Self::Used(link, ..) => !link.mcp_matches(pass),
            Self::Resetting(..) | Self::Opening(_) => false, // 交给借用方时再核对。
        }
    }

    fn retire(self) -> Option<Link> {
        match self {
            Self::Ready(link, _) | Self::Used(link, ..) => Some(link),
            Self::Resetting(rx, socket) => {
                interrupt(&socket);
                rx.try_recv().ok().map(|(link, _)| link)
            }
            Self::Opening(token) => {
                token.cancel();
                None
            }
        }
    }

    fn checkout(self, pass: &str, timing: &mut ConnectionTiming) -> Option<Link> {
        let start = Instant::now();
        let (state, result) = match self {
            // Pool::take 已排除失效连接，并在有多个候选时优先选择可用的那条。
            Self::Ready(link, cleanup) => {
                timing.state = if let Some(cleanup) = cleanup {
                    timing.reset = cleanup;
                    ConnectionState::ResetReady
                } else {
                    ConnectionState::Ready
                };
                return Some(link);
            }
            // 后续请求可能先于原工作线程取走连接，此时由借用方负责重置。
            Self::Used(link, _, socket) => (ConnectionState::ResetInline, reset(link, socket)),
            Self::Resetting(rx, socket) => {
                let result = rx
                    .recv_timeout(crate::db::CONTROL_TIMEOUT)
                    .inspect_err(|_| interrupt(&socket))
                    .ok();
                (ConnectionState::ResetWait, result)
            }
            Self::Opening(_) => return None,
        };
        timing.pool_wait = start.elapsed();
        let (link, cleanup) = result?;
        if !link.mcp_matches(pass) || !link.mcp_socket_idle() {
            return None;
        }
        timing.state = state;
        timing.reset = cleanup;
        Some(link)
    }
}

fn remaining(born: Instant, seen: Instant, now: Instant) -> Duration {
    IDLE.saturating_sub(now.saturating_duration_since(seen))
        .min(LIFETIME.saturating_sub(now.saturating_duration_since(born)))
}

#[derive(Default)]
pub(super) struct Pool {
    idle: Vec<Idle>,
    // 即使预留名额被回收，同时也只允许一个后台建连。
    opening: Weak<McpOpening>,
    // 借用方移除槽位后，仍须能中断正在等待的重置。只记录弱引用，最多 LIMIT 条。
    resetting: Vec<(String, Weak<TcpStream>)>,
    generation: u64,
}

impl Pool {
    // 同时就绪时取最近使用的连接，另一条自然空闲过期。都在清理则等最早归还的。
    fn take(&mut self, key: &Key, pass: &str, closing: &mut Vec<Link>) -> Option<Idle> {
        let now = Instant::now();
        for i in (0..self.idle.len()).rev() {
            let slot = &mut self.idle[i];
            if &slot.key != key {
                continue;
            }
            if remaining(slot.born, slot.seen, now).is_zero() {
                closing.extend(self.idle.remove(i).session.retire());
                continue;
            }
            if let Session::Resetting(rx, _) = &slot.session {
                match rx.try_recv() {
                    Ok((link, timing)) => slot.session = Session::Ready(link, Some(timing)),
                    Err(TryRecvError::Disconnected) => {
                        self.idle.remove(i);
                        continue;
                    }
                    Err(TryRecvError::Empty) => {}
                }
            }
            if let Session::Ready(link, _) = &slot.session {
                if link.mcp_matches(pass) && link.mcp_socket_idle() {
                    return Some(self.idle.remove(i));
                }
                closing.extend(self.idle.remove(i).session.retire());
            }
        }
        let i = self
            .idle
            .iter()
            .position(|s| &s.key == key && !matches!(s.session, Session::Opening(_)))?;
        Some(self.idle.remove(i))
    }

    fn reservation(&self, token: &Arc<McpOpening>) -> Option<usize> {
        self.idle.iter().position(
            |s| matches!(&s.session, Session::Opening(current) if Arc::ptr_eq(current, token)),
        )
    }

    fn reserve_spare(&mut self, i: usize) -> Option<Arc<McpOpening>> {
        let slot = &self.idle[i];
        if !matches!(slot.demand, Demand::Expand)
            || self.idle.len() == LIMIT
            || self.opening.strong_count() != 0
        {
            return None;
        }
        let key = slot.key.clone();
        let pair = Arc::new(());
        self.idle[i].demand = Demand::Paired(pair.clone());
        let token = Arc::new(McpOpening::default());
        self.opening = Arc::downgrade(&token);
        let now = Instant::now();
        self.idle.push(Idle {
            key,
            session: Session::Opening(token.clone()),
            born: now,
            seen: now,
            demand: Demand::Paired(pair),
        });
        Some(token)
    }

    pub(super) fn remaining(&self) -> Option<Duration> {
        let now = Instant::now();
        self.idle
            .iter()
            .map(|slot| remaining(slot.born, slot.seen, now))
            .min()
    }

    fn retire(&mut self, closing: &mut Vec<Link>, matches: impl Fn(&Idle) -> bool) {
        closing.extend(
            self.idle
                .extract_if(.., |s| matches(s))
                .filter_map(|s| s.session.retire()),
        );
    }
}

impl State {
    /// 按精确库名核对写权限，同时登记任务。撤销、重连和换密会使旧任务失效。
    /// 只有确认提交成功的回执才能返回成功，提交期间撤权不能证明事务已回滚。
    pub(crate) fn write_mcp(
        &self,
        client: Uuid,
        id: &str,
        change: &RowChange<'_>,
    ) -> Result<u64, Problem> {
        let (ticket, mut profile, pass) = {
            let store = self.profiles.lock().unwrap();
            let p = store
                .items
                .iter()
                .find(|p| p.id == id && p.mcp.enabled())
                .ok_or(Problem::NotShared)?;
            if !p.mcp_writable(change.database) {
                return Err(Problem::WriteDenied);
            }
            let pass = keypass(p, &store).map_err(|_| Problem::Locked)?;
            let ticket = self
                .activity
                .register(client, id, "write_row")
                .map_err(|_| Problem::Busy)?;
            (ticket, p.clone(), pass)
        };
        let job = &ticket.job;
        if profile.sqlite.is_empty() {
            profile.database = change.database.to_owned();
            profile.databases.clear();
        }
        let authorized = || {
            let store = self.profiles.lock().unwrap();
            !job.cancel.load(Ordering::Acquire)
                && store.items.iter().any(|p| {
                    p.id == id
                        && p.revision == profile.revision
                        && p.access_revision == profile.access_revision
                        && p.mcp_writable(change.database)
                })
        };
        let result = run_background(|| {
            timed(job, || {
                let Ok(mut link) = Link::open(&profile, pass, LinkUse::McpWrite) else {
                    return Ok(Err(Problem::WriteFailed));
                };
                Ok(link
                    .write_row(change, job, authorized)
                    .map_err(|err| match err {
                        WriteError::Target => Problem::WriteTarget,
                        WriteError::Key => Problem::PrimaryKey,
                        WriteError::Failed => Problem::WriteFailed,
                        WriteError::Warning => Problem::WriteWarning,
                        WriteError::Revoked => Problem::WriteDenied,
                        WriteError::Unknown => Problem::OutcomeUnknown,
                    }))
            })
        })
        .unwrap_or(Err(Problem::OutcomeUnknown));
        job.done(result.is_err().then(|| "Write failed".into()));
        result
    }

    /// 修改收藏时已持有 profiles。调用方必须在解锁后再销毁取出的连接及其 SSH 子进程。
    pub(super) fn forget_mcp(&self, id: &str, closing: &mut Vec<Link>) {
        self.retire_previews(Some(id), false, closing);
        // 单个收藏的在途请求由授权版本和任务取消标记失效，不影响其他收藏。
        let mut pool = self.mcp_pool.lock().unwrap();
        for (_, socket) in pool.resetting.iter().filter(|(owner, _)| owner == id) {
            interrupt(socket);
        }
        pool.retire(closing, |s| s.key.id == id);
    }

    pub(super) fn trim_mcp(&self, all: bool) {
        let mut closing = Vec::new();
        self.retire_previews(None, all, &mut closing);
        let mut pool = self.mcp_pool.lock().unwrap();
        if all {
            pool.generation = pool.generation.wrapping_add(1);
            for (_, socket) in &pool.resetting {
                interrupt(socket);
            }
        }
        let now = Instant::now();
        pool.retire(&mut closing, |s| {
            all || remaining(s.born, s.seen, now).is_zero()
        });
    }

    /// 已完成的异步查询不再占用任务名额。退出仍需等清理线程释放连接和 SSH 隧道。
    pub(crate) fn finish_mcp_task(&self, ticket: Arc<mcp::Ticket>) {
        struct Cleanup<'a>(&'a State);
        impl Drop for Cleanup<'_> {
            fn drop(&mut self) {
                self.0.replying.fetch_sub(1, Ordering::AcqRel);
            }
        }
        self.replying.fetch_add(1, Ordering::AcqRel);
        let _cleanup = Cleanup(self);
        drop(ticket);
        self.prepare_mcp_session();
    }

    /// 在同步响应已写出或异步结果已发布后，由原工作线程清理，无需轮询。
    /// 若连接已借出或撤销，当前线程不会再持有它。
    pub(crate) fn prepare_mcp_session(&self) {
        let owner = thread::current().id();
        let (link, socket, tx, spare) = {
            let mut pool = self.mcp_pool.lock().unwrap();
            let Some(i) = pool
                .idle
                .iter()
                .position(|s| matches!(s.session, Session::Used(_, id, _) if id == owner))
            else {
                return;
            };
            let slot = &mut pool.idle[i];
            let Session::Used(_, _, socket) = &slot.session else {
                unreachable!()
            };
            let (tx, rx) = mpsc::channel();
            let pending = Session::Resetting(rx, Arc::downgrade(socket));
            let Session::Used(link, _, socket) = std::mem::replace(&mut slot.session, pending)
            else {
                unreachable!()
            };
            (link, socket, tx, pool.reserve_spare(i))
        };
        let published = !self.quit.load(Ordering::Acquire)
            && reset(link, socket).is_some_and(|ready| tx.send(ready).is_ok());
        // 先交还原连接。备用连接只做登录和固定的只读设置，不执行用户 SQL。
        if let Some(token) = spare {
            let link = if published {
                self.open_spare(&token)
            } else {
                None
            };
            let mut pool = self.mcp_pool.lock().unwrap();
            let Some(i) = pool.reservation(&token) else {
                return;
            };
            if let Some(link) = link
                && !self.quit.load(Ordering::Acquire)
            {
                pool.idle[i].session = Session::Ready(link, None);
            } else {
                pool.idle.remove(i);
            }
        }
    }

    // 不持锁建连。撤权、换密、清理或抢占均移除唯一预留名额，迟到的连接随即关闭。
    fn open_spare(&self, token: &Arc<McpOpening>) -> Option<Link> {
        let (profile, pass) = {
            let store = self.profiles.lock().unwrap();
            let key = {
                let pool = self.mcp_pool.lock().unwrap();
                pool.idle[pool.reservation(token)?].key.clone()
            };
            let (mut p, pass) = Self::resolve(&store, &key.id, true).ok()?;
            if !key.authorized(&p) || self.quit.load(Ordering::Acquire) {
                return None;
            }
            p.database = key.database;
            p.databases.clear();
            (p, pass)
        };
        Link::open_mcp_spare(&profile, pass, token).ok()
    }

    /// 授权与借出使用相同的 profiles → mcp_pool 锁序。并发请求不排队、不共享在途连接。
    /// SQL 只执行一次；即使读到的是视图，采样也不会把会话状态留给下一次调用。
    pub(crate) fn read_mcp(
        &self,
        t: &mcp::Ticket,
        snapshot: &Profile,
        sql: &str,
        params: &[Value],
    ) -> Result<Value> {
        let dispatched = Instant::now();
        let job = &t.job;
        let mut closing = Vec::new();
        let (p, pass, key, idle, generation) = {
            let store = self.profiles.lock().unwrap();
            let (mut p, pass) = Self::resolve(&store, &job.profile, true).inspect_err(|_| {
                self.forget_mcp(&job.profile, &mut closing);
            })?;
            ensure!(
                same_mcp_grant(&p, snapshot) && !job.cancel.load(Ordering::Acquire),
                "Access revoked"
            );
            // 收藏中的数据库列表只约束 GUI。MCP 的默认库只对本次请求生效。
            if !p.is_sqlite() {
                p.database.clone_from(&snapshot.database);
                p.databases.clear();
            }
            let key = Key::for_read(t, &p);
            let mut pool = self.mcp_pool.lock().unwrap();
            pool.retire(&mut closing, |s| s.key.id == p.id && s.session.stale(&pass));
            let idle = key.as_ref().and_then(|k| pool.take(k, &pass, &mut closing));
            (p, pass, key, idle, pool.generation)
        };
        drop(closing);
        // 换密和撤权会先中断等待中的重置，再标记旧任务失效。重连与执行前
        // 在同一把收藏锁下核对，不能在这两个动作之间沿用旧密码。
        let recheck = || -> Result<()> {
            let profiles = self.profiles.lock().unwrap();
            if self.quit.load(Ordering::Acquire) {
                job.cancel.store(true, Ordering::Release);
            }
            ensure!(
                !job.cancel.load(Ordering::Acquire)
                    && profiles.items.iter().any(|p| same_mcp_grant(p, snapshot)),
                "Access revoked"
            );
            ensure!(!job.credentials_expired(), "MCP credentials unavailable");
            Ok(())
        };
        // 仅在发送本次 SQL 之前可以更换连接。认证、重置及查询都不持有全局锁。
        let mut timing = ConnectionTiming::default();
        let idle = idle.and_then(|slot| {
            if remaining(slot.born, slot.seen, Instant::now()).is_zero() {
                return None;
            }
            let link = slot.session.checkout(&pass, &mut timing)?;
            let demand = slot.demand.after(if t.query() {
                timing.pool_wait
            } else {
                Duration::ZERO
            });
            (slot.born.elapsed() < LIFETIME).then_some((link, slot.born, demand))
        });
        let (mut link, born, demand) = match idle {
            Some(ready) => ready,
            None => {
                recheck()?;
                let born = Instant::now();
                let usage = if t.detailed_schema() && p.is_sqlite() {
                    LinkUse::McpSchema
                } else {
                    LinkUse::Mcp
                };
                let link = Link::open(&p, pass, usage)?;
                timing.connect = born.elapsed();
                timing.reset = McpResetTiming::default();
                timing.state = if p.is_sqlite() {
                    ConnectionState::Sqlite
                } else {
                    ConnectionState::Fresh
                };
                (link, born, Demand::Single)
            }
        };
        let value = timed(job, || {
            recheck()?;
            if t.query() || t.export() {
                job.store.lock().unwrap().enable_mcp_pages()?;
                link.execute_with_params(sql, true, job, false, params)?;
                if t.query() {
                    t.record_query(dispatched, timing);
                }
                // 首屏与后续分页共用同一读取路径，避免在工作线程展开完整结果。
                Ok(Value::Null)
            } else {
                Self::read_rows(&mut link, job, sql, t.detailed_schema(), params)
            }
        })?;
        if let Some(key) = key
            && t.reusable_result(&value)
            && link.mcp_reusable()
        {
            let clean = {
                let s = job.store.lock().unwrap();
                !s.clipped && s.auto_commit == Some(true) && s.transaction_active == Some(false)
            };
            if clean {
                self.return_mcp(key, link, born, generation, demand, t);
            }
        }
        // 导出仍须编码并原子发布文件，不能提前在活动列表中报告成功。
        if t.query() {
            job.done(None);
        }
        Ok(value)
    }

    fn return_mcp(
        &self,
        key: Key,
        link: Link,
        born: Instant,
        generation: u64,
        demand: Demand,
        t: &mcp::Ticket,
    ) {
        let job = &t.job;
        let mut closing = Vec::new();
        let store = self.profiles.lock().unwrap();
        if self.quit.load(Ordering::Acquire)
            || job.cancel.load(Ordering::Acquire)
            || job.credentials_expired()
        {
            return;
        }
        let Some(p) = store.items.iter().find(|p| key.authorized(p)) else {
            return;
        };
        let Ok(pass) = keypass(p, &store) else {
            self.forget_mcp(&key.id, &mut closing);
            return;
        };
        let mut pool = self.mcp_pool.lock().unwrap();
        if !link.mcp_matches(&pass) {
            // 旧请求可能晚于新凭据的连接完成。只淘汰已经不匹配的会话。
            pool.retire(&mut closing, |s| {
                s.key.id == key.id && s.session.stale(&pass)
            });
            return;
        }
        let seen = Instant::now();
        if generation != pool.generation || seen.duration_since(born) >= LIFETIME {
            return;
        }
        // 真实查询归还的连接优先于未就绪的备用名额。普通并发读不能自行扩容。
        if pool.idle.len() == LIMIT {
            pool.retire(&mut closing, |s| matches!(s.session, Session::Opening(_)));
        }
        if pool
            .idle
            .iter()
            .any(|s| s.key == key && (pool.idle.len() == LIMIT || !s.demand.paired_with(&demand)))
        {
            return;
        }
        let session = if t.requires_reset() {
            pool.resetting.retain(|(_, s)| s.strong_count() > 0);
            if pool.resetting.len() >= LIMIT {
                return;
            }
            let Some(control) = link.mcp_socket().map(Arc::new) else {
                return;
            };
            pool.resetting
                .push((key.id.clone(), Arc::downgrade(&control)));
            Session::Used(link, thread::current().id(), control)
        } else {
            Session::Ready(link, None)
        };
        if pool.idle.len() == LIMIT {
            closing.extend(pool.idle.remove(0).session.retire());
        }
        pool.idle.push(Idle {
            key,
            session,
            born,
            seen,
            demand,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_consecutive_waits_expand_and_concurrent_reads_do_not_form_pairs() {
        let wait = Duration::from_millis(4);
        let hit = Duration::ZERO;
        assert!(matches!(
            Demand::Single.after(wait).after(hit).after(wait),
            Demand::Waited
        ));
        assert!(matches!(
            Demand::Single.after(wait).after(wait),
            Demand::Expand
        ));
        let id = Arc::new(());
        let a = Demand::Paired(id.clone());
        let b = Demand::Paired(id);
        assert!(!a.paired_with(&Demand::Single));
        assert!(!a.paired_with(&Demand::Paired(Arc::new(()))));
        assert!(a.after(hit).paired_with(&b));
        // 准备失败或被抢占时，连续请求不会反复尝试登录。下一次就绪命中结束本轮。
        let b = b.after(wait).after(wait);
        assert!(matches!(b, Demand::Paired(_)));
        assert!(matches!(b.after(hit), Demand::Single));
    }

    #[test]
    fn repeated_reads_do_not_renew_the_absolute_deadline() {
        let start = Instant::now();
        let last = start + Duration::from_secs(292);
        assert_eq!(remaining(start, start, start), IDLE);
        assert!(remaining(start, start, start + IDLE).is_zero());
        assert_eq!(remaining(start, last, last), Duration::from_secs(8));
        assert!(remaining(start, last, start + LIFETIME).is_zero());
    }
}
