//! Coalesce both editor write-in-place and replace-by-rename events. Directory
//! traffic from the catalog cache does not cause a JSON read or a window refresh.
use super::*;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd};
use std::ptr;

type Stamp = (u64, i64, i64, u64);
fn stamp(path: &Path) -> Option<Stamp> {
    fs::symlink_metadata(path)
        .ok()
        .map(|m| (m.ino(), m.mtime(), m.mtime_nsec(), m.size()))
}
pub(in crate::service) struct Watcher {
    queue: Arc<OwnedFd>,
    _pressure: Option<pressure::Source>,
    root: fs::File,
    path: PathBuf,
    watched: Option<fs::File>,
    stamp: Option<Stamp>,
    due: Option<Instant>,
}
impl Watcher {
    pub(in crate::service) fn new(root: &Path) -> Result<Self> {
        // kqueue returns a new owned descriptor or -1, never a borrowed fd.
        let fd = unsafe { libc::kqueue() };
        ensure!(fd >= 0, "Cannot create a configuration watcher");
        let queue = Arc::new(unsafe { OwnedFd::from_raw_fd(fd) });
        let mut watcher = Self {
            _pressure: pressure::Source::new(&queue),
            queue,
            root: fs::File::open(root)?,
            path: root.join(FILE),
            watched: None,
            stamp: None,
            due: None,
        };
        watcher.subscribe(&watcher.root)?;
        watcher.bind();
        Ok(watcher)
    }
    fn subscribe(&self, f: &fs::File) -> io::Result<()> {
        let change = libc::kevent {
            ident: f.as_raw_fd() as usize,
            filter: libc::EVFILT_VNODE,
            flags: libc::EV_ADD | libc::EV_CLEAR,
            fflags: libc::NOTE_DELETE
                | libc::NOTE_WRITE
                | libc::NOTE_RENAME
                | libc::NOTE_EXTEND
                | libc::NOTE_ATTRIB,
            data: 0,
            udata: ptr::null_mut(),
        };
        // The kernel copies this one registration. No pointer to Rust state is retained.
        let result = unsafe {
            libc::kevent(
                self.queue.as_raw_fd(),
                &change,
                1,
                ptr::null_mut(),
                0,
                ptr::null(),
            )
        };
        if result < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(())
    }
    fn bind(&mut self) {
        self.watched = None;
        self.stamp = stamp(&self.path);
        if let Ok(file) = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_EVTONLY | libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(&self.path)
            && file.metadata().is_ok_and(|m| m.is_file())
            && self.subscribe(&file).is_ok()
        {
            self.watched = Some(file);
        }
    }
    fn drain(&mut self, state: &State) -> io::Result<()> {
        let mut events = [libc::kevent {
            ident: 0,
            filter: 0,
            flags: 0,
            fflags: 0,
            data: 0,
            udata: ptr::null_mut(),
        }; 8];
        let no_wait = libc::timespec {
            tv_sec: 0,
            tv_nsec: 0,
        };
        let n = unsafe {
            libc::kevent(
                self.queue.as_raw_fd(),
                ptr::null(),
                0,
                events.as_mut_ptr(),
                events.len() as _,
                &no_wait,
            )
        };
        if n < 0 {
            return Err(io::Error::last_os_error());
        }
        let events = &events[..n as usize];
        if events.iter().any(|e| e.filter == libc::EVFILT_USER) {
            state.trim_mcp(true);
        }
        let file_changed = events
            .iter()
            .any(|e| e.filter == libc::EVFILT_VNODE && e.ident != self.root.as_raw_fd() as usize);
        if file_changed || stamp(&self.path) != self.stamp {
            self.bind();
            if self.due.is_none() {
                self.due = Some(Instant::now() + Duration::from_millis(160));
            }
        }
        Ok(())
    }
    pub(in crate::service) fn wait(
        &mut self,
        listener: &UnixListener,
        state: &State,
    ) -> Result<()> {
        // A desktop helper observes owner loss in the existing blocking poll.
        // Standalone servers have no owner and ignore stdin, including /dev/null.
        let owner = if state.desktop_owner.is_some() {
            libc::STDIN_FILENO
        } else {
            -1
        };
        let mut events =
            [listener.as_raw_fd(), self.queue.as_raw_fd(), owner].map(|fd| libc::pollfd {
                fd,
                events: libc::POLLIN,
                revents: 0,
            });
        let idle = if state.workers.load(Ordering::Acquire) == 0 {
            60_000
        } else {
            200
        };
        if state.quit.load(Ordering::Acquire) {
            return Ok(());
        }
        let timeout = self
            .due
            .map(|t| t.saturating_duration_since(Instant::now()).as_millis() as i32 + 1)
            .unwrap_or(idle);
        let timeout = state
            .metadata
            .lock()
            .unwrap()
            .remaining()
            .map_or(timeout, |left| timeout.min(left.as_millis() as i32 + 1));
        let timeout = state
            .mcp_pool
            .lock()
            .unwrap()
            .remaining()
            .map_or(timeout, |left| timeout.min(left.as_millis() as i32 + 1));
        let n = unsafe { libc::poll(events.as_mut_ptr(), events.len() as _, timeout) };
        if n < 0 {
            let err = io::Error::last_os_error();
            if err.kind() == io::ErrorKind::Interrupted {
                return Ok(());
            }
            return Err(err.into());
        }
        if events[2].revents != 0 {
            state.quit.store(true, Ordering::Release);
            return Ok(());
        }
        if events[1].revents & libc::POLLIN != 0 {
            self.drain(state)?;
        }
        if self.due.is_some_and(|t| t <= Instant::now()) {
            self.due = None;
            state.reload_connections();
        }
        Ok(())
    }
}
