//! MCP 只保留已授权的固定读取连接。借出即从池中移除，失败和异常展开都直接关闭。
use super::*;
use crate::db::{RowChange, WriteError};
use mcp::Problem;

/// 没有超时保护时不执行。返回前确保定时器和可能的取消请求均已结束。
fn timed<T>(job: &Job, work: impl FnOnce() -> Result<T>) -> Result<T> {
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

#[derive(PartialEq, Eq)]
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
            client: t.fixed_client()?,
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
    link: Link,
    born: Instant,
    seen: Instant,
}

fn remaining(born: Instant, seen: Instant, now: Instant) -> Duration {
    IDLE.saturating_sub(now.saturating_duration_since(seen))
        .min(LIFETIME.saturating_sub(now.saturating_duration_since(born)))
}

#[derive(Default)]
pub(super) struct Pool {
    idle: Vec<Idle>,
    generation: u64,
}

impl Pool {
    pub(super) fn remaining(&self) -> Option<Duration> {
        let now = Instant::now();
        self.idle
            .iter()
            .map(|slot| remaining(slot.born, slot.seen, now))
            .min()
    }

    fn retire(&mut self, closing: &mut Vec<Link>, matches: impl Fn(&Idle) -> bool) {
        closing.extend(self.idle.extract_if(.., |s| matches(s)).map(|s| s.link));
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
        // 单个收藏的在途请求由授权版本和任务取消标记失效，不影响其他收藏。
        self.mcp_pool
            .lock()
            .unwrap()
            .retire(closing, |s| s.key.id == id);
    }

    pub(super) fn trim_mcp(&self, all: bool) {
        let mut closing = Vec::new();
        let mut pool = self.mcp_pool.lock().unwrap();
        if all {
            pool.generation = pool.generation.wrapping_add(1);
        }
        let now = Instant::now();
        pool.retire(&mut closing, |s| {
            all || remaining(s.born, s.seen, now).is_zero()
        });
    }

    /// 授权与借出使用相同的 profiles → mcp_pool 锁序。并发请求不排队、不共享在途连接。
    /// SQL 只执行一次；即使读到的是视图，采样也不会把会话状态留给下一次调用。
    pub(crate) fn read_mcp(&self, t: &mcp::Ticket, snapshot: &Profile, sql: &str) -> Result<Value> {
        let job = &t.job;
        let mut closing = Vec::new();
        let (p, pass, key, idle, generation) = {
            let store = self.profiles.lock().unwrap();
            let (mut p, pass) = Self::resolve(&store, &job.profile, true).inspect_err(|_| {
                self.forget_mcp(&job.profile, &mut closing);
            })?;
            ensure!(
                snapshot.id == p.id
                    && snapshot.revision == p.revision
                    && snapshot.access_revision == p.access_revision
                    && p.mcp == snapshot.mcp
                    && !job.cancel.load(Ordering::Acquire),
                "Access revoked"
            );
            // 收藏中的数据库列表只约束 GUI。MCP 的默认库只对本次请求生效。
            if !p.is_sqlite() {
                p.database.clone_from(&snapshot.database);
                p.databases.clear();
            }
            let key = Key::for_read(t, &p);
            let mut pool = self.mcp_pool.lock().unwrap();
            pool.retire(&mut closing, |s| {
                s.key.id == p.id && !s.link.mcp_matches(&pass)
            });
            let idle = key.as_ref().and_then(|k| {
                let index = pool.idle.iter().position(|s| s.key == *k)?;
                Some(pool.idle.remove(index))
            });
            (p, pass, key, idle, pool.generation)
        };
        drop(closing);
        let (mut link, born) = match idle.filter(|s| {
            !remaining(s.born, s.seen, Instant::now()).is_zero() && s.link.mcp_socket_idle()
        }) {
            Some(slot) => (slot.link, slot.born),
            None => {
                let born = Instant::now();
                let usage = if t.detailed_schema() && p.is_sqlite() {
                    LinkUse::McpSchema
                } else {
                    LinkUse::Mcp
                };
                (Link::open(&p, pass, usage)?, born)
            }
        };
        let value = timed(job, || {
            if t.query() {
                job.store.lock().unwrap().enable_mcp_pages()?;
                link.execute(sql, true, job, false)?;
                job.done(None);
                // 首屏与后续分页共用同一读取路径，避免在工作线程展开完整结果。
                Ok(Value::Null)
            } else {
                Self::read_rows(&mut link, job, sql, t.detailed_schema())
            }
        })?;
        if let Some(key) = key
            && t.reusable_result(&value)
            && link.mcp_reusable()
        {
            let clean = {
                let s = job.store.lock().unwrap();
                s.auto_commit == Some(true) && s.transaction_active == Some(false)
            };
            if clean {
                self.return_mcp(key, link, born, generation, job);
            }
        }
        Ok(value)
    }

    fn return_mcp(&self, key: Key, link: Link, born: Instant, generation: u64, job: &Job) {
        let mut closing = Vec::new();
        let store = self.profiles.lock().unwrap();
        if self.quit.load(Ordering::Acquire) || job.cancel.load(Ordering::Acquire) {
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
                s.key.id == key.id && !s.link.mcp_matches(&pass)
            });
            return;
        }
        let seen = Instant::now();
        if generation != pool.generation
            || seen.duration_since(born) >= LIFETIME
            || pool.idle.iter().any(|s| s.key == key)
        {
            return;
        }
        if pool.idle.len() == LIMIT {
            closing.push(pool.idle.remove(0).link);
        }
        pool.idle.push(Idle {
            key,
            link,
            born,
            seen,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
