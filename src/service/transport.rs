//! Each accepted connection carries one request. A refused request has not
//! run. A lost reply or a worker exception never authorizes a replay.
use super::{FRAME, State};
use anyhow::{Result, bail};
use serde_json::{Value, json};
use std::{
    ffi::CStr,
    io::{self, BufRead, BufReader, Read, Write},
    os::unix::net::UnixStream,
    panic::{AssertUnwindSafe, catch_unwind},
    sync::{Arc, atomic::Ordering},
    thread,
    time::Duration,
};

const MAX_WORKERS: usize = 24;
const DISCONNECTED: &str = "后台连接中断，未收到完整响应";
const BUSY: &str = "{\"ok\":false,\"code\":\"busy\",\"error\":\"后台仍在处理请求，请稍后再试\"}\n";

/// The detached service has no stderr. Only static stage and category names
/// belong in the system log, never request bodies, panic payloads or errors.
pub(crate) fn diagnostic(event: &'static CStr) {
    // SAFETY: the fixed format consumes one NUL-terminated string.
    unsafe { libc::syslog(libc::LOG_WARNING, c"SQLPier: %s".as_ptr(), event.as_ptr()) }
}

struct Worker(Arc<State>);
impl Worker {
    fn acquire(state: &Arc<State>) -> Option<Self> {
        let slot = Self(state.clone());
        if state.workers.fetch_add(1, Ordering::AcqRel) >= MAX_WORKERS {
            // Dropping the unadmitted slot also balances this increment.
            return None;
        }
        Some(slot)
    }
}
impl Drop for Worker {
    fn drop(&mut self) {
        self.0.workers.fetch_sub(1, Ordering::AcqRel);
    }
}

enum Frame {
    Request,
    Response(u64),
}

fn receive(socket: &UnixStream, frame: Frame) -> Result<Value> {
    let limit = match frame {
        Frame::Request => FRAME,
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
            Frame::Request if full => bail!("请求过大"),
            Frame::Request => bail!("请求传输中断"),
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

fn reply(work: impl FnOnce() -> Result<Value>) -> Value {
    match catch_unwind(AssertUnwindSafe(work)) {
        Ok(Ok(data)) => json!({"ok":true,"data":data}),
        Ok(Err(err)) => {
            let code = if err.to_string() == "read_policy" {
                "read_policy"
            } else {
                "error"
            };
            json!({"ok":false,"code":code,"error":format!("{err:#}")})
        }
        Err(_) => {
            json!({"ok":false,"code":"outcome_unknown","error":"后台处理异常，操作结果未知，请先核实"})
        }
    }
}

pub(super) fn dispatch(state: &Arc<State>, mut socket: UnixStream) {
    let Some(worker) = Worker::acquire(state) else {
        // Never let a client stall the accept loop. This small refusal fits in
        // the empty send buffer of a newly accepted socket.
        if socket.set_nonblocking(true).is_ok() {
            let _ = socket.write_all(BUSY.as_bytes());
        }
        return;
    };
    // A failed spawn also drops the captured guard and releases the permit.
    if thread::Builder::new()
        .name("sqlpier-rpc".into())
        .spawn(move || {
            let timeout = Some(Duration::from_secs(15));
            let out = reply(|| {
                socket.set_nonblocking(false)?;
                if socket.set_read_timeout(timeout).is_err()
                    || socket.set_write_timeout(timeout).is_err()
                {
                    // An already closed client may have submitted a complete request.
                    // Drain only the bytes already waiting, without an unbounded read.
                    socket.set_nonblocking(true)?;
                }
                let request = receive(&socket, Frame::Request)?;
                worker.0.handle(request)
            });
            // Serialize the entire envelope before writing, so a serialization
            // error cannot leave a partially constructed success message.
            if let Ok(mut buf) = serde_json::to_vec(&out) {
                buf.push(b'\n');
                if socket.write_all(&buf).is_err() {
                    diagnostic(c"rpc.write: interrupted");
                }
            }
        })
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
