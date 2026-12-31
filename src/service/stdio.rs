//! stdio 每条消息单独连接。只观察已经发来桥接请求的本机进程，不扫描进程表或读取命令行。
use std::{
    collections::HashSet,
    io,
    os::{
        fd::{AsRawFd, FromRawFd, OwnedFd},
        unix::net::UnixStream,
    },
    ptr,
    sync::Mutex,
};

/// 进程统计只用于设置页，不参与鉴权、任务归属或服务退出判断。
pub(super) struct Bridges(Mutex<Option<Watch>>);

struct Watch {
    queue: OwnedFd,
    pids: HashSet<usize>,
}

impl Default for Bridges {
    fn default() -> Self {
        // SAFETY: kqueue 返回新描述符或 -1。统计不可用不应阻止后台启动。
        let fd = unsafe { libc::kqueue() };
        Self(Mutex::new((fd >= 0).then(|| Watch {
            queue: unsafe { OwnedFd::from_raw_fd(fd) },
            pids: HashSet::new(),
        })))
    }
}

impl Bridges {
    pub(super) fn observe(&self, peer: &UnixStream) {
        let Ok(mut guard) = self.0.lock() else { return };
        if let Some(watch) = guard.as_mut()
            && watch.register(peer).is_err()
        {
            // 漏掉进程后不能将不完整数字当作真实数量。关闭队列会释放所有监听。
            *guard = None;
        }
    }

    pub(super) fn count(&self) -> Option<usize> {
        let mut guard = self.0.lock().ok()?;
        let watch = guard.as_mut()?;
        watch.drain().ok()?;
        Some(watch.pids.len())
    }
}

pub(super) fn peer_pid(peer: &UnixStream) -> io::Result<libc::pid_t> {
    let mut pid: libc::pid_t = 0;
    let mut size = size_of_val(&pid) as libc::socklen_t;
    // SAFETY: 只从已连接的 Unix socket 读取内核提供的 PID，输出缓冲区恰好容纳一个 pid_t。
    let rc = unsafe {
        libc::getsockopt(
            peer.as_raw_fd(),
            libc::SOL_LOCAL,
            libc::LOCAL_PEERPID,
            ptr::from_mut(&mut pid).cast(),
            &mut size,
        )
    };
    if rc < 0 {
        return Err(io::Error::last_os_error());
    }
    if size as usize != size_of_val(&pid) || pid <= 0 {
        return Err(io::ErrorKind::InvalidData.into());
    }
    Ok(pid)
}

impl Watch {
    fn register(&mut self, peer: &UnixStream) -> io::Result<()> {
        let pid = match peer_pid(peer) {
            Ok(pid) => pid,
            // A sender may disconnect before observation. Keep the other registrations.
            Err(e) if e.raw_os_error() == Some(libc::ENOTCONN) => return Ok(()),
            Err(e) => return Err(e),
        };
        // 先取走旧进程的退出通知，避免 PID 复用或同一 PID 重新 exec 时误删新登记。
        self.drain()?;
        let ident = pid as usize;
        if self.pids.contains(&ident) {
            return Ok(());
        }
        let change = libc::kevent {
            ident,
            filter: libc::EVFILT_PROC,
            flags: libc::EV_ADD | libc::EV_ONESHOT,
            fflags: libc::NOTE_EXIT | libc::NOTE_EXEC,
            data: 0,
            udata: ptr::null_mut(),
        };
        // SAFETY: 内核复制单条监听请求，不持有用户态指针；不分配独立线程或长连接。
        if unsafe {
            libc::kevent(
                self.queue.as_raw_fd(),
                &change,
                1,
                ptr::null_mut(),
                0,
                ptr::null(),
            )
        } < 0
        {
            let error = io::Error::last_os_error();
            if error.raw_os_error() != Some(libc::ESRCH) {
                return Err(error);
            }
        } else {
            self.pids.insert(ident);
        }
        Ok(())
    }

    fn drain(&mut self) -> io::Result<()> {
        let timeout = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        // SAFETY: kevent 是仅含整数及可空指针的 C 结构，零初始化用作输出缓冲区。
        let mut events = [unsafe { std::mem::zeroed::<libc::kevent>() }; 32];
        while !self.pids.is_empty() {
            // SAFETY: 只读取返回的事件数，不等待未来事件。
            let n = unsafe {
                libc::kevent(
                    self.queue.as_raw_fd(),
                    ptr::null(),
                    0,
                    events.as_mut_ptr(),
                    events.len() as _,
                    &timeout,
                )
            };
            if n < 0 {
                return Err(io::Error::last_os_error());
            }
            for event in &events[..n as usize] {
                let pid = event.ident;
                self.pids.remove(&pid);
            }
            if n < events.len() as i32 {
                break;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::net::UnixListener;

    #[test]
    fn disconnected_sender_does_not_disable_counts() -> io::Result<()> {
        let home = tempfile::tempdir_in("/private/tmp")?;
        let path = home.path().join("peer.sock");
        let listener = UnixListener::bind(&path)?;
        let counts = Bridges::default();
        let sender = UnixStream::connect(&path)?;
        let (peer, _) = listener.accept()?;
        drop(sender);
        counts.observe(&peer);
        assert_eq!(counts.count(), Some(0));
        let _active = UnixStream::connect(path)?;
        let (live, _) = listener.accept()?;
        counts.observe(&live);
        counts.observe(&live);
        assert_eq!(counts.count(), Some(1));
        Ok(())
    }
}
