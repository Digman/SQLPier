use crate::db::Job;
use crate::service::{State, request};
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use std::io::{self, BufRead, Read, Write};
use std::{
    collections::{HashMap, VecDeque},
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Instant,
};
use tiny_http::{Header, Method, Response, Server};
use uuid::Uuid;

mod dispatch;
mod metadata;
mod tools;
use tools::{Problem, TOOLS};

fn mask(result: &mut Value) {
    // Redaction is advisory. Database grants define access even for aliased columns.
    let sensitive: Vec<usize> = result["columns"]
        .as_array()
        .into_iter()
        .flatten()
        .enumerate()
        .filter_map(|(i, c)| {
            let lower = c.as_str()?.to_lowercase();
            [
                "password",
                "passwd",
                "token",
                "secret",
                "api_key",
                "private_key",
                "credential",
                "cookie",
            ]
            .iter()
            .any(|x| lower.contains(x))
            .then_some(i)
        })
        .collect();
    if !sensitive.is_empty() {
        result["redactedColumns"] = json!(
            sensitive
                .iter()
                .map(|i| &result["columns"][*i])
                .collect::<Vec<_>>()
        );
    }
    if let Some(rows) = result["rows"].as_array_mut() {
        for row in rows {
            for i in &sensitive {
                row[*i] = json!("[redacted]")
            }
        }
    }
}
/// The bridge identity is assigned by the transport. Only registered read
/// tools may run. Client-supplied IDs cannot address the local management RPC.
pub fn respond(s: &Arc<State>, r: &Value, client: Uuid) -> Value {
    let id = &r["id"];
    if r["jsonrpc"] != "2.0" || !r["method"].is_string() {
        return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32600,"message":"Invalid request"}});
    }
    if r.get("id").is_none() {
        return Value::Null;
    }
    let result = match r["method"].as_str().unwrap() {
        "initialize" => {
            let version = r["params"]["protocolVersion"]
                .as_str()
                .filter(|v| {
                    matches!(
                        *v,
                        "2024-11-05" | "2025-03-26" | "2025-06-18" | "2025-11-25"
                    )
                })
                .unwrap_or("2025-11-25");
            json!({"protocolVersion":version,"capabilities":{"tools":{}},"instructions":tools::INSTRUCTIONS,"serverInfo":{"name":"sqlpier","version":env!("CARGO_PKG_VERSION")}})
        }
        "ping" => json!({}),
        "tools/list" => json!({"tools":TOOLS.iter().map(|t|t.schema()).collect::<Vec<_>>()}),
        "tools/call" => {
            let Some(spec) = TOOLS.iter().find(|t| r["params"]["name"] == t.name) else {
                return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,"message":"Unknown tool. Use tools/list to discover available tools."}});
            };
            let empty = json!({});
            let a = r["params"].get("arguments").unwrap_or(&empty);
            let res = dispatch::call(s, spec, a, client);
            let profile = a["connection"]
                .as_str()
                .filter(|x| *x == "demo" || Uuid::parse_str(x).is_ok())
                .unwrap_or("mcp");
            s.log(profile, spec.name, res.is_ok());
            let failed = res.is_err();
            let data = res.unwrap_or_else(|problem| problem.details());
            json!({"content":[{"type":"text","text":data.to_string()}],"structuredContent":data,"isError":failed})
        }
        _ => {
            return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,"message":"Method not found"}});
        }
    };
    json!({"jsonrpc":"2.0","id":id,"result":result})
}
fn forward(buf: &[u8], client: Uuid) -> Value {
    let Ok(r) = serde_json::from_slice::<Value>(buf) else {
        return json!({"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}});
    };
    match request(json!({"op":"mcp","request":r,"bridge":client.to_string()})) {
        Ok(mut v) if v["ok"] == true => v["data"].take(),
        _ if r.get("id").is_none() && r.get("method").is_some() => Value::Null,
        _ => json!({"jsonrpc":"2.0","id":r["id"],"error":{"code":-32603,
            "message":"SQLPier service unavailable. Open SQLPier or start sqlpier serve."}}),
    }
}
pub fn stdio() -> Result<()> {
    let client = Uuid::new_v4();
    let mut input = io::stdin().lock();
    loop {
        let mut line = vec![];
        if input.by_ref().take(1 << 20).read_until(b'\n', &mut line)? == 0 {
            break;
        }
        ensure!(line.len() < 1 << 20, "MCP frame too large");
        let res = forward(&line, client);
        if !res.is_null() {
            let mut out = io::stdout().lock();
            writeln!(out, "{res}")?;
            out.flush()?
        }
    }
    Ok(())
}
pub fn http(port: u16) -> Result<()> {
    let mut sessions: HashMap<Uuid, (Uuid, Instant)> = HashMap::new();
    let secret = std::env::var("SQLPIER_HTTP_TOKEN")?;
    ensure!(
        secret.len() >= 32 && secret.bytes().all(|b| b.is_ascii_graphic()),
        "Set SQLPIER_HTTP_TOKEN to a random secret, at least 32 bytes"
    );
    let auth = format!("Bearer {secret}");
    let server = Server::http(("127.0.0.1", port)).map_err(|e| anyhow::anyhow!("{e}"))?;
    for mut r in server.incoming_requests() {
        let has = |key: &str, expected: &str| {
            r.headers().iter().any(|h| {
                h.field.as_str().as_str().eq_ignore_ascii_case(key) && h.value.as_str() == expected
            })
        };
        let status = if r.headers().iter().any(|h| h.field.equiv("Origin"))
            || !has("Host", &format!("127.0.0.1:{port}"))
        {
            403
        } else if !has("Authorization", &auth) {
            401
        } else if r.url() != "/mcp" {
            404
        } else if r.method() != &Method::Post {
            405
        } else {
            200
        };
        if status != 200 {
            let _ = r.respond(Response::empty(status));
            continue;
        }
        let mut body = vec![];
        if r.as_reader().take(1 << 20).read_to_end(&mut body).is_err() || body.len() >= 1 << 20 {
            let _ = r.respond(Response::empty(413));
            continue;
        }
        let Ok(message) = serde_json::from_slice::<Value>(&body) else {
            let _ = r.respond(Response::empty(400));
            continue;
        };
        let initialize = message["method"] == "initialize"
            && message["jsonrpc"] == "2.0"
            && !message["id"].is_null();
        sessions.retain(|_, (_, seen)| seen.elapsed().as_secs() < 1800);
        let sid_headers: Vec<_> = r
            .headers()
            .iter()
            .filter(|h| h.field.equiv("Mcp-Session-Id"))
            .collect();
        let (session, client) = if initialize {
            if !sid_headers.is_empty() {
                let _ = r.respond(Response::empty(400));
                continue;
            }
            if sessions.len() >= 64 {
                let _ = r.respond(Response::empty(503));
                continue;
            }
            (Uuid::new_v4(), Uuid::new_v4())
        } else {
            if sid_headers.len() != 1 || message["method"] == "initialize" {
                let _ = r.respond(Response::empty(400));
                continue;
            }
            let Some(id) = Uuid::parse_str(sid_headers[0].value.as_str()).ok() else {
                let _ = r.respond(Response::empty(404));
                continue;
            };
            let Some((client, seen)) = sessions.get_mut(&id) else {
                let _ = r.respond(Response::empty(404));
                continue;
            };
            *seen = Instant::now();
            (id, *client)
        };
        let result = forward(&body, client);
        if result.is_null() {
            let _ = r.respond(Response::empty(202));
            continue;
        }
        let mut reply = Response::from_string(result.to_string())
            .with_header(Header::from_bytes("Content-Type", "application/json").unwrap());
        if initialize && result["result"]["serverInfo"].is_object() {
            sessions.insert(session, (client, Instant::now()));
            reply = reply
                .with_header(Header::from_bytes("Mcp-Session-Id", session.to_string()).unwrap());
        }
        let _ = r.respond(reply);
    }
    Ok(())
}

/// Task IDs are scoped to the bridge process and an explicitly shared profile.
/// Only metadata reaches the desktop audit view, never SQL, tokens or rows.
pub(crate) struct Ticket {
    id: Uuid,
    client: Uuid,
    pub(crate) job: Arc<Job>,
    action: String,
    created: Instant,
    revoked: AtomicBool,
    failure: std::sync::OnceLock<Problem>,
    returned: std::sync::OnceLock<u64>,
}
impl Ticket {
    /// 只能按登记的工具分类，不能靠 SQL 前缀或调用方提供的参数推断。
    fn fixed_read(&self) -> bool {
        matches!(
            self.action.as_str(),
            "list_databases"
                | "list_tables"
                | "search_schema"
                | "search_columns"
                | "describe_table"
                | "show_create_table"
                | "list_indexes"
                | "list_foreign_keys"
                | "compare_schema"
                | "sample_table"
        )
    }

    pub(crate) fn fixed_client(&self) -> Option<Uuid> {
        (self.fixed_read() && !self.client.is_nil()).then_some(self.client)
    }

    /// 采样可能执行视图中的函数。空定义也可能表示对象不可见，不能把它当作成功回执。
    pub(crate) fn reusable_result(&self, value: &Value) -> bool {
        value["sets"] == 1
            && value["truncated"] == false
            && value["rows"].is_array()
            && match self.action.as_str() {
                "sample_table" => false,
                "describe_table" | "show_create_table" | "compare_schema" => value["count"] != 0,
                _ => true,
            }
    }
}

#[derive(Default)]
struct Queue {
    stopping: bool,
    items: VecDeque<Arc<Ticket>>,
}
#[derive(Default)]
pub struct Activity(Mutex<Queue>);
impl Activity {
    fn idle(t: &Arc<Ticket>) -> bool {
        Arc::strong_count(t) == 1 && t.job.store.lock().unwrap().finished
    }
    pub(crate) fn register(&self, client: Uuid, id: &str, action: &str) -> Result<Arc<Ticket>> {
        let mut queue = self.0.lock().unwrap();
        ensure!(!queue.stopping, "Service stopping");
        let items = &mut queue.items;
        if items.len() >= 32 {
            let index = items
                .iter()
                .rposition(|t| Self::idle(t) && t.action != "start_query")
                .or_else(|| items.iter().rposition(Self::idle))
                .ok_or_else(|| anyhow::anyhow!("Busy"))?;
            items.remove(index);
        }
        let t = Arc::new(Ticket {
            id: Uuid::new_v4(),
            client,
            job: Job::new(id.to_owned(), String::new(), 500)?,
            action: action.into(),
            created: Instant::now(),
            revoked: false.into(),
            failure: Default::default(),
            returned: Default::default(),
        });
        items.push_front(t.clone());
        Ok(t)
    }
    fn access(&self, client: Uuid, id: &str, token: Uuid, stop: bool) -> Result<Value, Problem> {
        let ticket = self
            .0
            .lock()
            .unwrap()
            .items
            .iter()
            .find(|t| {
                t.id == token
                    && !t.revoked.load(Ordering::Acquire)
                    && t.client == client
                    && t.job.profile == id
                    && t.action == "start_query"
            })
            .cloned()
            .ok_or(Problem::Task)?;
        if stop {
            // Timeout, revocation and repeated requests share one control connection.
            if !ticket.job.cancel.swap(true, Ordering::AcqRel) {
                ticket.job.stop().map_err(|_| Problem::Failed)?;
            }
            return Ok(json!({"stopRequested":true}));
        }
        let mut data = ticket.job.store.lock().unwrap();
        if ticket.job.cancel.load(Ordering::Acquire) {
            return Err(Problem::Interrupted);
        }
        if data.error.is_some() {
            return Err(ticket.failure.get().copied().unwrap_or(Problem::Failed));
        }
        if !data.finished {
            return Ok(json!({"done":false}));
        }
        let mut rows = data.all().map_err(|_| Problem::Failed)?;
        mask(&mut rows);
        if ticket.revoked.load(Ordering::Acquire) {
            return Err(Problem::NotShared);
        }
        Ok(rows)
    }
    pub fn list(&self, owner: Option<(Uuid, &str)>) -> Value {
        let queue = self.0.lock().unwrap();
        let rows = queue
            .items
            .iter()
            .filter(|t| !t.revoked.load(Ordering::Acquire))
            .filter(|t| owner.is_none_or(|(client, id)| client == t.client && t.job.profile == id))
            .map(|t| {
                let data = t.job.store.lock().unwrap();
                let mut item = json!({
                    "action": t.action,
                    "connection": t.job.profile,
                    "client": &t.client.to_string()[..8],
                    "age": t.created.elapsed().as_secs(),
                    "done": data.finished,
                    "count": t.returned.get().copied().unwrap_or(data.total as u64),
                    "error": data.error.is_some()
                });
                if owner.is_some() && t.action == "start_query" {
                    item["task"] = json!(t.id.to_string());
                }
                item
            })
            .collect();
        Value::Array(rows)
    }
    pub fn begin_shutdown(&self) -> Result<()> {
        let mut q = self.0.lock().unwrap();
        ensure!(q.items.iter().all(Self::idle), "有运行中的查询");
        q.stopping = true;
        Ok(())
    }
    pub(crate) fn pending_jobs(&self) -> Vec<Arc<Job>> {
        let queue = self.0.lock().unwrap();
        queue
            .items
            .iter()
            .filter(|ticket| !ticket.job.store.lock().unwrap().finished)
            .map(|ticket| ticket.job.clone())
            .collect()
    }
    /// 换临时密码不会改变授权版本。阻止旧凭据对应的固定读取继续发送或返回数据，
    /// 不撤销共享、不删除已有后台查询，也不使用旧密码另开控制连接。
    pub(crate) fn credentials_changed(&self, id: &str) {
        for ticket in &self.0.lock().unwrap().items {
            if ticket.job.profile == id && ticket.fixed_read() {
                ticket.job.cancel_with_expired_credentials();
            }
        }
    }

    pub fn revoke(&self, id: &str) {
        let targets: Vec<_> = self
            .0
            .lock()
            .unwrap()
            .items
            .iter()
            .filter(|t| {
                if t.job.profile != id || t.revoked.swap(true, Ordering::AcqRel) {
                    return false;
                }
                !t.job.cancel.swap(true, Ordering::AcqRel) && !t.job.store.lock().unwrap().finished
            })
            .cloned()
            .collect();
        // Keep a strong reference during cancellation. Shutdown must include
        // driver cleanup, but the profile and activity locks must not wait for I/O.
        for ticket in targets {
            if std::thread::Builder::new()
                .spawn(move || {
                    let _ = ticket.job.stop();
                })
                .is_err()
            {
                crate::service::diagnostic(c"mcp.revoke: thread unavailable");
            }
        }
    }
    pub fn reap(&self) {
        self.0.lock().unwrap().items.retain(|t| {
            (!t.revoked.load(Ordering::Acquire) && t.created.elapsed().as_secs() < 300)
                || !Self::idle(t)
        });
    }
}
