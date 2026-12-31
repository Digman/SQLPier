//! Plain requests are one-shot. Only a desktop or CLI handshake opts into
//! persistent sequenced framing. A refused request has not
//! run. A lost reply or a worker exception never authorizes a replay.
use super::{FRAME, State};
use anyhow::{Result, bail, ensure};
use serde_json::{Value, json};
use std::{
    ffi::CStr,
    io::{self, BufRead, BufReader, Read, Write},
    os::{fd::AsRawFd, unix::net::UnixStream},
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{Arc, atomic::Ordering},
    thread,
    time::Duration,
};
use uuid::Uuid;

const MAX_WORKERS: usize = 24;
const DISCONNECTED: &str = "后台连接中断，未收到完整响应";
const BUSY: &str = "{\"ok\":false,\"code\":\"busy\",\"error\":\"后台仍在处理请求，请稍后再试\"}\n";

/// The detached service has no stderr. Only static stage and category names
/// belong in the system log, never request bodies, panic payloads or errors.
pub(crate) fn diagnostic(event: &'static CStr) {
    // SAFETY: the fixed format consumes one NUL-terminated string.
    unsafe { libc::syslog(libc::LOG_WARNING, c"SQLPier: %s".as_ptr(), event.as_ptr()) }
}

pub(super) struct Worker(Arc<State>, bool);
impl Worker {
    pub(super) fn acquire(state: &Arc<State>) -> Option<Self> {
        let slot = Self(state.clone(), false);
        if state.workers.fetch_add(1, Ordering::AcqRel) >= MAX_WORKERS {
            // Dropping the unadmitted slot also balances this increment.
            return None;
        }
        Some(slot)
    }

    // A partial frame cannot have changed any state. Only a complete request
    // needs to be kept alive until its reply has been written during shutdown.
    pub(super) fn received(&mut self) {
        self.0.replying.fetch_add(1, Ordering::AcqRel);
        self.1 = true;
    }
}
impl Drop for Worker {
    fn drop(&mut self) {
        if self.1 {
            self.0.replying.fetch_sub(1, Ordering::AcqRel);
        }
        self.0.workers.fetch_sub(1, Ordering::AcqRel);
    }
}

enum Frame {
    Request(u64),
    Response(u64),
}

fn receive(socket: &UnixStream, frame: Frame) -> Result<Value> {
    let limit = match frame {
        Frame::Request(bytes) => bytes,
        Frame::Response(bytes) => bytes,
    };
    let mut data = Vec::new();
    if let Err(e) = BufReader::new(socket)
        .take(limit)
        .read_until(b'\n', &mut data)
    {
        match e.kind() {
            io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => bail!("本机服务通信超时"),
            io::ErrorKind::ConnectionReset | io::ErrorKind::UnexpectedEof => bail!(DISCONNECTED),
            _ => return Err(e.into()),
        }
    }
    if data.last() != Some(&b'\n') {
        let full = data.len() as u64 == limit;
        match frame {
            Frame::Request(_) if full => bail!("请求过大"),
            Frame::Request(_) => bail!("请求传输中断"),
            Frame::Response(_) if full => bail!("后台响应超过大小限制"),
            Frame::Response(_) => bail!(DISCONNECTED),
        }
    }
    Ok(serde_json::from_slice(&data)?)
}

/// A saturated service can refuse a connection before a large write finishes.
/// Only accept an explicit refusal on a broken write. Never resend the request.
pub(super) fn exchange(
    mut socket: &UnixStream,
    bytes: &[u8],
    limit: u64,
    timeout: Duration,
) -> Result<Value> {
    let sent = socket
        .set_read_timeout(Some(timeout))
        .and_then(|()| socket.set_write_timeout(Some(timeout)))
        .and_then(|()| socket.write_all(bytes));
    if let Err(e) = sent {
        // Darwin can return EINVAL from setsockopt after the peer has closed,
        // even with a complete refusal waiting in the local receive buffer.
        if socket.set_nonblocking(true).is_ok()
            && let Ok(reply) = receive(socket, Frame::Response(4096))
            && reply["ok"] == false
            && reply["code"] == "busy"
        {
            return Ok(reply);
        }
        match e.kind() {
            io::ErrorKind::BrokenPipe
            | io::ErrorKind::ConnectionReset
            | io::ErrorKind::InvalidInput => bail!(DISCONNECTED),
            io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut => bail!("本机服务通信超时"),
            _ => return Err(e.into()),
        }
    }
    receive(socket, Frame::Response(limit))
}

pub(super) fn failure(err: anyhow::Error) -> Value {
    if let Some(issue) = err.downcast_ref::<crate::policy::ReadIssue>() {
        return json!({"ok":false,"code":"read_policy","error":issue.to_string(),
            "reason":issue.reason,"position":issue.position});
    }
    json!({"ok":false,"code":"error","error":format!("{err:#}")})
}

fn reply(work: impl FnOnce() -> Result<Value>) -> Value {
    match catch_unwind(AssertUnwindSafe(work)) {
        Ok(Ok(data)) => json!({"ok":true,"data":data}),
        Ok(Err(err)) => failure(err),
        Err(_) => {
            json!({"ok":false,"code":"outcome_unknown","error":"后台处理异常，操作结果未知，请先核实"})
        }
    }
}

/// One desktop channel has one reader and at most one in-flight request.
/// Reserve idle descriptors separately so a sleeping GUI cannot exhaust
/// request permits or prevent the daemon from shutting down.
struct Channel {
    state: Arc<State>,
    cli: Option<Uuid>,
}

impl Channel {
    fn acquire(state: &Arc<State>) -> Option<Self> {
        let slot = Self {
            state: state.clone(),
            cli: None,
        };
        if state.channels.fetch_add(1, Ordering::AcqRel) >= 12 {
            return None;
        }
        Some(slot)
    }
}
impl Drop for Channel {
    fn drop(&mut self) {
        self.state.channels.fetch_sub(1, Ordering::AcqRel);
        if let Some(client) = self.cli {
            self.state.close_cli(client);
            self.state.lifecycle.close_channel();
        }
    }
}

/// Only immutable cache readers may abandon their work on a disconnected
/// channel. Statement execution and receipt recovery never consult this.
pub(super) fn disconnected(socket: &UnixStream) -> bool {
    let mut fds = libc::pollfd {
        fd: socket.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    // SAFETY: one writable pollfd, borrowed for the nonblocking poll only.
    let ready = unsafe { libc::poll(&mut fds, 1, 0) };
    if ready <= 0 {
        return false;
    }
    if fds.revents & (libc::POLLERR | libc::POLLHUP | libc::POLLNVAL) != 0 {
        return true;
    }
    // Unix sockets can signal EOF as readable without reporting POLLHUP.
    let mut byte = 0_u8;
    // SAFETY: peek at a single byte without consuming data or blocking.
    unsafe {
        libc::recv(
            fds.fd,
            (&mut byte as *mut u8).cast(),
            1,
            libc::MSG_PEEK | libc::MSG_DONTWAIT,
        ) == 0
    }
}

pub(super) fn write_reply(mut socket: &UnixStream, reply: &Value) -> bool {
    // Serialize before sending. A failed serialization cannot expose a partial
    // success object. A lost response never permits replaying the request.
    let Ok(mut buf) = serde_json::to_vec(reply) else {
        return false;
    };
    buf.push(b'\n');
    if socket.write_all(&buf).is_err() {
        diagnostic(c"rpc.write: interrupted");
        return false;
    }
    true
}

fn run(mut worker: Worker, mut socket: UnixStream) {
    let mut channel = None;
    let mut lifetime = None;
    let mut mcp = false;
    let timeout = Some(Duration::from_secs(15));
    let out = reply(|| {
        socket.set_nonblocking(false)?;
        if socket.set_read_timeout(timeout).is_err() || socket.set_write_timeout(timeout).is_err() {
            // An already closed client may have submitted a complete request.
            socket.set_nonblocking(true)?;
        }
        let request = receive(&socket, Frame::Request(FRAME))?;
        worker.received();
        if matches!(
            request["op"].as_str(),
            Some("quickOpen" | "workspaceOpen" | "cli.2.open")
        ) {
            socket.set_read_timeout(None)?;
            let (owner, data) = if request["op"] == "quickOpen" {
                worker.0.open_quick(&request)?
            } else {
                worker.0.open_workspace(&request, &socket)?
            };
            lifetime = Some(owner);
            return Ok(data);
        }
        if request["op"] == "desktopAttach" {
            return worker.0.attach(&request, &socket);
        }
        if request["op"] == "desktopChannel" || request["op"] == "cli.2.channel" {
            let _guard = worker.0.requests.read().unwrap();
            ensure!(!worker.0.quit.load(Ordering::Acquire), "服务正在关闭");
            channel = Channel::acquire(&worker.0);
            ensure!(channel.is_some(), "后台仍在处理请求，请稍后再试");
            if request["op"] == "cli.2.channel" {
                let mut hello = worker.0.lifecycle.identity();
                hello["cli"] = json!(2);
                if request.get("build").is_some_and(|v| v != &hello["build"]) {
                    channel = None;
                    return Ok(hello);
                }
                worker.0.lifecycle.open_channel();
                channel.as_mut().unwrap().cli = Some(Uuid::new_v4());
                return Ok(hello);
            }
            return Ok(json!({"channel":1}));
        }
        mcp = request["op"] == "mcp";
        worker.0.handle(request, &socket)
    });
    let delivered = write_reply(&socket, &out);
    if mcp {
        worker.0.prepare_mcp_session();
        return;
    }
    if !delivered {
        return;
    }
    drop(worker);
    if let Some(owner) = lifetime {
        // A lifetime socket carries no more frames and holds no RPC worker slot.
        // EOF (including a lost reply or client crash) releases this identity only.
        let _ = socket.read_exact(&mut [0]);
        drop(owner);
        return;
    }
    let Some(channel) = channel else { return };
    // CLI previews may wait up to 60 seconds for a confirmation.
    let (idle, limit) = if channel.cli.is_some() {
        (65, crate::mcp::REQUEST_BYTES)
    } else {
        (45, FRAME)
    };
    if socket
        .set_read_timeout(Some(Duration::from_secs(idle)))
        .is_err()
    {
        return;
    }
    // No pipelining. The client waits for seq=N before sending seq=N+1.
    for seq in 1..=u64::MAX {
        if channel.state.quit.load(Ordering::Acquire) {
            break;
        }
        let Ok(mut packet) = receive(&socket, Frame::Request(limit)) else {
            break;
        };
        if packet["seq"].as_u64() != Some(seq) || !packet["request"].is_object() {
            break;
        }
        let Some(mut slot) = Worker::acquire(&channel.state) else {
            write_reply(
                &socket,
                &json!({"ok":false,"code":"busy","error":"后台仍在处理请求，请稍后再试","seq":seq}),
            );
            break;
        };
        slot.received();
        let prepare_read = channel.cli.is_some() || packet["request"]["op"] == "mcp";
        let mut out = reply(|| {
            if let Some(client) = channel.cli {
                // Neither the identity nor a management operation can come from a command.
                let _guard = slot.0.requests.read().unwrap();
                ensure!(!slot.0.quit.load(Ordering::Acquire), "服务正在关闭");
                return crate::mcp::command::cli(&slot.0, client, packet["request"].take());
            }
            ensure!(
                !matches!(
                    packet["request"]["op"].as_str(),
                    Some("stop" | "desktopQuit" | "retireCli")
                ),
                "Use a one-shot connection to stop"
            );
            slot.0.handle(packet["request"].take(), &socket)
        });
        out["seq"] = json!(seq);
        let delivered = write_reply(&socket, &out);
        if prepare_read {
            slot.0.prepare_mcp_session();
        }
        if !delivered {
            break;
        }
    }
}

pub(super) fn dispatch(state: &Arc<State>, mut socket: UnixStream) {
    let Some(worker) = Worker::acquire(state) else {
        // Never stall the accept loop when overloaded.
        if socket.set_nonblocking(true).is_ok() {
            let _ = socket.write_all(BUSY.as_bytes());
        }
        return;
    };
    if thread::Builder::new()
        .name("sqlpier-rpc".into())
        .spawn(move || run(worker, socket))
        .is_err()
    {
        diagnostic(c"rpc.dispatch: thread unavailable");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::Shutdown;

    #[test]
    fn slots_balance_on_refusal_panic_and_drop() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let state = State::new(dir.path().to_owned())?;
        let slots: Vec<_> = (0..MAX_WORKERS)
            .map(|_| Worker::acquire(&state).unwrap())
            .collect();
        assert!(Worker::acquire(&state).is_none());
        let (client, server) = UnixStream::pair()?;
        dispatch(&state, server);
        let busy = exchange(
            &client,
            b"{\"op\":\"ping\"}\n",
            4096,
            Duration::from_secs(2),
        )?;
        assert_eq!(busy["code"], "busy");
        assert_eq!(busy["ok"], false);
        assert_eq!(state.workers.load(Ordering::Acquire), MAX_WORKERS);
        drop(slots);
        let result = reply(|| {
            let _slot = Worker::acquire(&state).unwrap();
            panic!("synthetic private payload")
        });
        assert_eq!(result["code"], "outcome_unknown");
        assert!(!result.to_string().contains("synthetic"));
        assert_eq!(state.workers.load(Ordering::Acquire), 0);
        let (client, server) = UnixStream::pair()?;
        dispatch(&state, server);
        let ping = exchange(
            &client,
            b"{\"op\":\"ping\"}\n",
            4096,
            Duration::from_secs(2),
        )?;
        assert_eq!(ping["data"]["pid"], std::process::id());
        Ok(())
    }

    #[test]
    fn cache_read_disconnect_does_not_consume_any_request() -> Result<()> {
        let (mut client, mut server) = UnixStream::pair()?;
        assert!(!disconnected(&server));
        client.write_all(b"z")?;
        assert!(!disconnected(&server));
        let mut byte = [0; 1];
        server.read_exact(&mut byte)?;
        assert_eq!(byte, *b"z");
        client.shutdown(Shutdown::Both)?;
        drop(client);
        assert!(disconnected(&server));
        Ok(())
    }

    #[test]
    fn complete_interrupted_and_oversized_responses_are_distinct() -> Result<()> {
        let read = |payload: &[u8]| -> Result<Value> {
            let (client, mut server) = UnixStream::pair()?;
            server.write_all(payload)?;
            server.shutdown(Shutdown::Write)?;
            receive(&client, Frame::Response(5))
        };
        assert_eq!(read(b"true\n")?, true);
        for payload in [b"" as &[u8], b"tru"] {
            assert_eq!(read(payload).unwrap_err().to_string(), DISCONNECTED);
        }
        assert_eq!(
            read(b"false\n").unwrap_err().to_string(),
            "后台响应超过大小限制"
        );
        Ok(())
    }
}
