//! Optional loopback transport in the existing service. Only the private
//! desktop RPC can configure it. No bearer, session ID or SQL enters status.
use super::{State, transport::Worker};
use crate::mcp;
use anyhow::{Context, Result, ensure};
use base64::{Engine, engine::general_purpose::STANDARD};
use http_body_util::{BodyExt, Full, Limited};
use hyper::{
    HeaderMap, Method, Request, Response, StatusCode as Status,
    body::{Bytes, Incoming},
    server::conn::http1,
    service::service_fn,
};
use hyper_util::{
    rt::{TokioIo, TokioTimer},
    server::graceful::GracefulShutdown,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    collections::HashMap,
    convert::Infallible,
    fs, io,
    net::{Ipv4Addr, TcpListener},
    os::unix::fs::OpenOptionsExt,
    sync::{Arc, Mutex, RwLock, Weak, atomic::Ordering},
    time::{Duration, Instant},
};
use subtle::ConstantTimeEq;
use tokio::{runtime::Runtime, sync::oneshot, task::JoinHandle, time::timeout};
use uuid::Uuid;

const FILE: &str = "mcp-http.json";
const SESSION: &str = "mcp-session-id";
const VERSION: &str = "mcp-protocol-version";
const IDLE: Duration = Duration::from_secs(24 * 3600);
const IO_TIMEOUT: Duration = Duration::from_secs(15);
const DRAIN_TIMEOUT: Duration = Duration::from_secs(3);
// Clients that reconnect without DELETE can accumulate abandoned sessions.
// Reaching capacity must never evict another client's owner.
const MAX_SESSIONS: usize = 4096;
type Reply = Response<Full<Bytes>>;

#[derive(Default, Serialize, Deserialize)]
struct Settings {
    port: u16,
    // The random bearer itself stays in the desktop keychain.
    token_hash: Option<[u8; 32]>,
}

#[derive(Default)]
pub(super) struct Http {
    settings: Settings,
    live: Option<Live>,
    revision: Uuid,
    problem: Option<&'static str>,
    draining: bool,
}

pub(super) fn configure(state: &Arc<State>, r: &Value) -> Result<Value> {
    let mut http = state.mcp_http.lock().unwrap();
    ensure!(!http.draining, "HTTP shutdown in progress");
    if let Some(server) = http.replace(state, r)? {
        // Publish the disabled state before flushing sockets. Reject overlapping
        // changes without blocking Unix status or idle cleanup.
        http.draining = true;
        drop(http);
        server.drain();
        http = state.mcp_http.lock().unwrap();
        http.draining = false;
    }
    Ok(http.status())
}

impl Http {
    /// A missing file means opt-out. A bad file or occupied port disables only
    /// this transport, never the Unix service. Never silently change a saved URL.
    pub(super) fn restore(&mut self, state: &Arc<State>) {
        self.revision = Uuid::new_v4();
        let file = match fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(state.root.join(FILE))
        {
            Err(e) if e.kind() == io::ErrorKind::NotFound => return,
            Ok(file) if file.metadata().is_ok_and(|m| m.is_file()) => Some(file),
            _ => None,
        };
        let Some(settings) = file
            .and_then(|file| serde_json::from_reader::<_, Settings>(file).ok())
            .filter(|s| s.port != 0)
        else {
            self.problem = Some("settings");
            return;
        };
        self.settings = settings;
        self.listen(state);
    }

    pub(super) fn listen(&mut self, state: &Arc<State>) {
        if !state.lifecycle.temporary()
            && let Some(hash) = self.settings.token_hash
        {
            match Bound::bind(self.settings.port) {
                Ok(bound) => self.live = Some(bound.start(state, hash)),
                Err(_) => self.problem = Some("bind"),
            }
        }
    }

    /// Reuse the service's existing idle sweep. Opening a new session does
    /// not need to scan every other client's state.
    pub(super) fn reap_sessions(&self) {
        if let Some(live) = &self.live {
            live.endpoint.sessions.lock().unwrap().retain(active);
        }
    }

    pub(super) fn status(&self) -> Value {
        let live = self.live.as_ref().filter(|s| !s.accept.is_finished());
        let enabled = self.settings.token_hash.is_some();
        let problem = self
            .problem
            .or_else(|| (self.live.is_some() && live.is_none()).then_some("bind"));
        json!({"enabled":enabled, "running":live.is_some(), "port":self.settings.port,
            "sessions":live.map_or(0, |s| s.endpoint.sessions.lock().unwrap().len()), "problem":problem,
            "revision":self.revision.to_string()})
    }

    fn replace(&mut self, state: &Arc<State>, r: &Value) -> Result<Option<Live>> {
        ensure!(
            r["revision"] == self.revision.to_string(),
            "HTTP settings changed"
        );
        let enable = r["enabled"].as_bool().context("Invalid HTTP settings")?;
        ensure!(
            enable != self.settings.token_hash.is_some(),
            "HTTP settings changed"
        );
        let mut next = Settings {
            port: self.settings.port,
            token_hash: None,
        };
        let pending = if enable {
            let hash: [u8; 32] = r["tokenHash"]
                .as_str()
                .and_then(|s| STANDARD.decode(s).ok())
                .and_then(|v| v.try_into().ok())
                .context("Invalid HTTP settings")?;
            let bound = Bound::bind(next.port).context("HTTP bind failed")?;
            next.port = bound.port;
            next.token_hash = Some(hash);
            Some((bound, hash))
        } else {
            None
        };
        // Stop new admissions before saving. Already admitted queries retain
        // their owner until completion. A failed save leaves the listener intact.
        let mut gate = self
            .live
            .as_ref()
            .map(|s| s.endpoint.open.try_write())
            .transpose()
            .map_err(|_| anyhow::anyhow!("HTTP request in progress"))?;
        let mut file = tempfile::NamedTempFile::new_in(&state.root)?;
        serde_json::to_writer(&mut file, &next)?;
        file.as_file().sync_all()?;
        file.persist(state.root.join(FILE))?;
        if let Some(open) = gate.as_mut() {
            **open = false;
        }
        drop(gate);
        let previous = self.stop();
        self.settings = next;
        self.problem = None;
        self.revision = Uuid::new_v4();
        self.live = pending.map(|(bound, hash)| bound.start(state, hash));
        Ok(previous)
    }

    pub(super) fn stop(&mut self) -> Option<Live> {
        let live = self.live.take()?;
        live.accept.abort();
        Some(live)
    }
}

struct Bound {
    runtime: Runtime,
    listener: tokio::net::TcpListener,
    port: u16,
}

pub(super) struct Live {
    runtime: Runtime,
    accept: JoinHandle<()>,
    endpoint: Arc<Endpoint>,
    graceful: Arc<GracefulShutdown>,
}

impl Live {
    /// A completed operation can still have a response queued in Hyper.
    /// Drain through the socket flush, bounded for clients that stopped reading.
    pub(super) fn drain(self) {
        self.runtime.block_on(async {
            let _ = self.accept.await;
            // Only the accept loop owns a second handle. Connections own watchers.
            let graceful = Arc::try_unwrap(self.graceful).unwrap();
            let _ = timeout(DRAIN_TIMEOUT, graceful.shutdown()).await;
        });
        self.runtime.shutdown_background();
    }
}

impl Bound {
    fn bind(port: u16) -> io::Result<Self> {
        let socket = TcpListener::bind((Ipv4Addr::LOCALHOST, port))?;
        let port = socket.local_addr()?.port();
        socket.set_nonblocking(true)?;
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(1)
            .thread_name("sqlpier-http")
            .enable_all()
            .build()?;
        let listener = {
            let _guard = runtime.enter();
            tokio::net::TcpListener::from_std(socket)?
        };
        Ok(Self {
            runtime,
            listener,
            port,
        })
    }

    fn start(self, state: &Arc<State>, hash: [u8; 32]) -> Live {
        let endpoint = Arc::new(Endpoint {
            state: Arc::downgrade(state),
            host: format!("127.0.0.1:{}", self.port),
            hash,
            open: RwLock::new(true),
            sessions: Mutex::default(),
        });
        let server = endpoint.clone();
        let graceful = Arc::new(GracefulShutdown::new());
        let connections = graceful.clone();
        let accept = self.runtime.spawn(async move {
            // Bound idle/partial HTTP requests independently from SQL workers.
            let permits = Arc::new(tokio::sync::Semaphore::new(128));
            loop {
                let socket = match self.listener.accept().await {
                    Ok((socket, _)) => socket,
                    Err(e)
                        if matches!(
                            e.kind(),
                            io::ErrorKind::ConnectionAborted | io::ErrorKind::Interrupted
                        ) =>
                    {
                        continue;
                    }
                    Err(_) => break,
                };
                let Ok(permit) = permits.clone().try_acquire_owned() else {
                    continue;
                };
                let endpoint = server.clone();
                let watcher = connections.watcher();
                tokio::spawn(async move {
                    let _permit = permit;
                    let service = service_fn(move |request| {
                        let endpoint = endpoint.clone();
                        async move {
                            let reply = endpoint.handle(request).await.unwrap_or_else(empty);
                            Ok::<_, Infallible>(reply)
                        }
                    });
                    let connection = http1::Builder::new()
                        .timer(TokioTimer::new())
                        .header_read_timeout(IO_TIMEOUT)
                        .serve_connection(TokioIo::new(socket), service);
                    let _ = watcher.watch(connection).await;
                });
            }
        });
        Live {
            runtime: self.runtime,
            accept,
            endpoint,
            graceful,
        }
    }
}

struct Session {
    owner: Uuid,
    protocol: &'static str,
    expires: Instant,
}

fn active(_: &Uuid, session: &mut Session) -> bool {
    session.expires > Instant::now()
}

struct Endpoint {
    state: Weak<State>,
    host: String,
    hash: [u8; 32],
    open: RwLock<bool>,
    sessions: Mutex<HashMap<Uuid, Session>>,
}

fn empty(status: Status) -> Reply {
    let mut builder = Response::builder()
        .status(status)
        .header("Cache-Control", "no-store");
    match status {
        Status::UNAUTHORIZED => builder = builder.header("WWW-Authenticate", "Bearer"),
        Status::METHOD_NOT_ALLOWED => builder = builder.header("Allow", "POST, DELETE"),
        _ => {}
    }
    builder.body(Full::default()).unwrap()
}

fn header<'a>(headers: &'a HeaderMap, name: &str) -> Result<Option<&'a str>, Status> {
    let mut all = headers.get_all(name).iter();
    let value = all
        .next()
        .map(|h| h.to_str())
        .transpose()
        .map_err(|_| Status::BAD_REQUEST)?;
    if all.next().is_some() {
        return Err(Status::BAD_REQUEST);
    }
    Ok(value)
}

impl Endpoint {
    fn initialize(&self, protocol: &'static str) -> Result<(Uuid, Uuid), Status> {
        let mut sessions = self.sessions.lock().unwrap();
        if sessions.len() >= MAX_SESSIONS {
            sessions.retain(active);
            if sessions.len() >= MAX_SESSIONS {
                return Err(Status::TOO_MANY_REQUESTS);
            }
        }
        let id = Uuid::new_v4();
        let owner = Uuid::new_v4();
        sessions.insert(
            id,
            Session {
                owner,
                protocol,
                expires: Instant::now() + IDLE,
            },
        );
        Ok((id, owner))
    }

    fn session(&self, id: Uuid, version: Option<&str>, method: &Method) -> Result<Uuid, Status> {
        let mut sessions = self.sessions.lock().unwrap();
        let session = sessions.get_mut(&id).ok_or(Status::NOT_FOUND)?;
        if session.expires <= Instant::now() {
            sessions.remove(&id);
            return Err(Status::NOT_FOUND);
        }
        if version.is_some_and(|v| v != session.protocol) {
            return Err(Status::BAD_REQUEST);
        }
        let owner = session.owner;
        if method == Method::DELETE {
            sessions.remove(&id);
        } else if method == Method::POST {
            session.expires = Instant::now() + IDLE;
        }
        Ok(owner)
    }

    fn authenticate(&self, headers: &HeaderMap) -> Result<(), Status> {
        if header(headers, "host")? != Some(self.host.as_str())
            || header(headers, "origin")?
                .is_some_and(|o| o.strip_prefix("http://") != Some(&self.host))
        {
            return Err(Status::FORBIDDEN);
        }
        let token = header(headers, "authorization")?
            .and_then(|s| s.split_once(' '))
            .filter(|(scheme, token)| scheme.eq_ignore_ascii_case("Bearer") && !token.is_empty())
            .ok_or(Status::UNAUTHORIZED)?
            .1;
        if !bool::from(self.hash.ct_eq(&Sha256::digest(token))) {
            return Err(Status::UNAUTHORIZED);
        }
        Ok(())
    }

    async fn handle(self: Arc<Self>, request: Request<Incoming>) -> Result<Reply, Status> {
        let (parts, body) = request.into_parts();
        if parts.uri != "/mcp" {
            return Err(Status::NOT_FOUND);
        }
        let headers = &parts.headers;
        self.authenticate(headers)?;
        let version = header(headers, VERSION)?
            .map(|v| mcp::http_protocol(v).ok_or(Status::BAD_REQUEST))
            .transpose()?;
        let sid = header(headers, SESSION)?
            .map(|s| Uuid::parse_str(s).map_err(|_| Status::NOT_FOUND))
            .transpose()?;
        if parts.method != Method::POST {
            if let Some(id) = sid {
                self.session(id, version, &parts.method)?;
                if parts.method == Method::DELETE {
                    return Ok(empty(Status::NO_CONTENT));
                }
            } else if parts.method == Method::DELETE {
                return Err(Status::BAD_REQUEST);
            }
            return Err(Status::METHOD_NOT_ALLOWED);
        }
        if !header(headers, "content-type")?.is_some_and(|v| {
            v.split(';')
                .next()
                .unwrap_or_default()
                .trim()
                .eq_ignore_ascii_case("application/json")
        }) {
            return Err(Status::UNSUPPORTED_MEDIA_TYPE);
        }
        let body = timeout(
            IO_TIMEOUT,
            Limited::new(body, mcp::REQUEST_BYTES as usize).collect(),
        )
        .await
        .map_err(|_| Status::REQUEST_TIMEOUT)?
        .map_err(|e| {
            if e.is::<http_body_util::LengthLimitError>() {
                Status::PAYLOAD_TOO_LARGE
            } else {
                Status::BAD_REQUEST
            }
        })?;
        let state = self.state.upgrade().ok_or(Status::SERVICE_UNAVAILABLE)?;
        if state.quit.load(Ordering::Acquire) {
            return Err(Status::SERVICE_UNAVAILABLE);
        }
        let mut worker = Worker::acquire(&state).ok_or(Status::SERVICE_UNAVAILABLE)?;
        worker.received();
        let (tx, rx) = oneshot::channel();
        // A dropped TCP connection must not cancel a submitted write. Publish
        // the reply before the same blocking worker resets its read connection.
        tokio::task::spawn_blocking(move || {
            let _worker = worker;
            let reply = self.dispatch(&state, sid, version, &body.to_bytes());
            let _ = tx.send(reply);
            state.prepare_mcp_session();
        });
        rx.await.map_err(|_| Status::INTERNAL_SERVER_ERROR)?
    }

    fn dispatch(
        &self,
        state: &Arc<State>,
        sid: Option<Uuid>,
        version: Option<&str>,
        bytes: &[u8],
    ) -> Result<Reply, Status> {
        let _request = state.requests.read().unwrap();
        let open = self.open.read().unwrap();
        if !*open || state.quit.load(Ordering::Acquire) {
            return Err(Status::SERVICE_UNAVAILABLE);
        }
        let mut frame: Value = serde_json::from_slice(bytes).map_err(|_| Status::BAD_REQUEST)?;
        if frame["jsonrpc"] != "2.0"
            || frame.get("id").is_some_and(|v| !mcp::valid_id(v))
            || (frame["method"] == "tools/call" && frame.get("id").is_none())
        {
            return Err(Status::BAD_REQUEST);
        }
        let initialize = frame["method"] == "initialize";
        let (id, owner) = if initialize {
            if sid.is_some() || !mcp::valid_id(&frame["id"]) {
                return Err(Status::BAD_REQUEST);
            }
            let requested = frame["params"]["protocolVersion"]
                .as_str()
                .ok_or(Status::BAD_REQUEST)?;
            let protocol = mcp::http_protocol(requested).unwrap_or(mcp::PREFERRED_PROTOCOL);
            if version.is_some_and(|v| v != protocol) {
                return Err(Status::BAD_REQUEST);
            }
            frame["params"]["protocolVersion"] = json!(protocol);
            self.initialize(protocol)?
        } else {
            let id = sid.ok_or(Status::BAD_REQUEST)?;
            (id, self.session(id, version, &Method::POST)?)
        };
        if !frame["method"].is_string() {
            return if frame.get("id").is_some()
                && (frame.get("result").is_some() ^ frame.get("error").is_some())
            {
                Ok(empty(Status::ACCEPTED))
            } else {
                Err(Status::BAD_REQUEST)
            };
        }
        let response = mcp::http_response(state, &frame, owner);
        if response.is_null() {
            return Ok(empty(Status::ACCEPTED));
        }
        let mut builder = Response::builder()
            .header("Content-Type", "application/json")
            .header("Cache-Control", "no-store");
        if initialize {
            builder = builder.header(SESSION, id.to_string());
        }
        Ok(builder
            .body(Full::new(Bytes::from(response.to_string())))
            .unwrap())
    }
}

#[test]
fn session_capacity_preserves_owners_and_recovers_on_delete_or_expiry() {
    let endpoint = Endpoint {
        state: Weak::new(),
        host: String::new(),
        hash: [0; 32],
        open: RwLock::new(true),
        sessions: Mutex::default(),
    };
    let create = || endpoint.initialize(mcp::PREFERRED_PROTOCOL);
    let (id, owner) = create().unwrap();
    for _ in 1..MAX_SESSIONS {
        create().unwrap();
    }
    assert_eq!(create(), Err(Status::TOO_MANY_REQUESTS));
    assert_eq!(endpoint.session(id, None, &Method::POST), Ok(owner));
    assert_eq!(endpoint.session(id, None, &Method::DELETE), Ok(owner));
    let (id, _) = create().unwrap();
    let expire = |id| {
        endpoint
            .sessions
            .lock()
            .unwrap()
            .get_mut(&id)
            .unwrap()
            .expires = Instant::now()
    };
    expire(id);
    let (replacement, _) = create().unwrap();
    assert_eq!(
        endpoint.session(id, None, &Method::POST),
        Err(Status::NOT_FOUND)
    );
    expire(replacement);
    assert_eq!(
        endpoint.session(replacement, None, &Method::POST),
        Err(Status::NOT_FOUND)
    );
    assert_eq!(endpoint.sessions.lock().unwrap().len(), MAX_SESSIONS - 1);
}
