use crate::db::Job;
use crate::service::{State, request};
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use std::io::{self, BufRead, Read, Write};
use std::{
    collections::VecDeque,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Instant,
};
use uuid::Uuid;

mod compat;
mod context;
mod dispatch;
mod metadata;
mod prompts;
mod tools;
pub(crate) use compat::{capabilities, helper_info, route};
use tools::TOOLS;
pub(crate) use tools::{Problem, valid_name};

const REQUEST_BYTES: u64 = 8 << 20;
const QUERY_ROWS: usize = 50_000;

fn sensitive(name: &str) -> bool {
    let lower = name.to_lowercase().replace(['_', '-', ' '], "");
    [
        "password",
        "passwd",
        "token",
        "secret",
        "apikey",
        "privatekey",
        "credential",
        "cookie",
        "accesskey",
        "密码",
        "密钥",
        "令牌",
    ]
    .iter()
    .any(|key| lower.contains(key))
}

fn mask(result: &mut Value) {
    // Redaction is advisory. Database grants define access even for aliased columns.
    let sensitive: Vec<usize> = result["columns"]
        .as_array()
        .into_iter()
        .flatten()
        .enumerate()
        .filter_map(|(i, c)| sensitive(c.as_str()?).then_some(i))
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
fn valid_id(id: &Value) -> bool {
    id.is_string() || id.is_i64() || id.is_u64()
}

/// The bridge identity is assigned by the transport. Only registered
/// tools may run. Client-supplied IDs cannot address the local management RPC.
fn respond(s: &Arc<State>, r: &Value, client: Uuid, writes: bool) -> Value {
    let id = &r["id"];
    if r["jsonrpc"] != "2.0" || !r["method"].is_string() {
        return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32600,"message":"Invalid request"}});
    }
    if r.get("id").is_none() {
        return Value::Null;
    }
    let result = match r["method"].as_str().unwrap() {
        "initialize" => {
            let version = compat::negotiate(r["params"]["protocolVersion"].as_str());
            json!({"protocolVersion":version,"capabilities":{"tools":{},"prompts":{}},
                "instructions":tools::instructions(writes),"serverInfo":{"name":"sqlpier","version":env!("CARGO_PKG_VERSION")},
                "_meta":{(compat::META):capabilities(writes)}})
        }
        "ping" => json!({}),
        "tools/list" => {
            json!({"tools":tools::catalog(writes).schemas,"_meta":{(compat::META):capabilities(writes)}})
        }
        "prompts/list" => prompts::list(),
        "prompts/get" => match prompts::get(&r["params"]) {
            Some(prompt) => prompt,
            None => {
                return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,"message":"Unknown prompt or unexpected arguments."}});
            }
        },
        "tools/call" => {
            let Some(spec) = TOOLS.iter().find(|t| r["params"]["name"] == t.name) else {
                return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32602,"message":"Unknown tool. Use tools/list to discover available tools."}});
            };
            let empty = json!({});
            let a = r["params"].get("arguments").unwrap_or(&empty);
            if spec.name == "write_row" && !valid_id(id) {
                return json!({"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"A request ID is required."}});
            }
            let res = dispatch::call(s, spec, a, client, writes);
            let profile = a["connection"]
                .as_str()
                .filter(|x| *x == "demo" || Uuid::parse_str(x).is_ok())
                .unwrap_or("mcp");
            s.log(profile, spec.name, res.is_ok());
            let failed = res.is_err();
            let mut data = res.unwrap_or_else(|problem| problem.details());
            if !failed
                && a["compact"] == true
                && let Some(fields) = data.as_object_mut()
            {
                for key in ["error", "sets", "page", "pages", "affected", "total", "ms"] {
                    fields.remove(key);
                }
            }
            json!({"content":[{"type":"text","text":data.to_string()}],"structuredContent":data,"isError":failed})
        }
        _ => {
            return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,"message":"Method not found"}});
        }
    };
    json!({"jsonrpc":"2.0","id":id,"result":result})
}
pub fn stdio() -> Result<()> {
    let mut bridge = compat::Bridge::new();
    let mut input = io::stdin().lock();
    loop {
        let mut line = vec![];
        if input
            .by_ref()
            .take(REQUEST_BYTES + 1)
            .read_until(b'\n', &mut line)?
            == 0
        {
            break;
        }
        let res = if line.len() as u64 > REQUEST_BYTES {
            if line.last() != Some(&b'\n') {
                input.skip_until(b'\n')?;
            }
            json!({"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"MCP request exceeds 8 MiB."}})
        } else {
            bridge.forward(&line)
        };
        if !res.is_null() {
            let mut out = io::stdout().lock();
            writeln!(out, "{res}")?;
            out.flush()?
        }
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
    pub(crate) fn query(&self) -> bool {
        matches!(self.action.as_str(), "run_query" | "start_query")
    }

    fn page(&self, page: metadata::Page) -> Result<Value, Problem> {
        let mut data = self.job.store.lock().unwrap();
        if self.job.cancel.load(Ordering::Acquire) {
            return Err(Problem::Interrupted);
        }
        if data.error.is_some() {
            return Err(self.failure.get().copied().unwrap_or(Problem::Failed));
        }
        if !data.finished {
            return Ok(json!({"done":false}));
        }
        let (offset, limit) = page.range();
        let mut rows = data.mcp_page(offset, limit).map_err(|_| Problem::Failed)?;
        let cached = data.total;
        let clipped = data.clipped;
        drop(data);
        let count = rows["rows"].as_array().ok_or(Problem::Failed)?.len();
        let more = offset + count < cached;
        page.describe(&mut rows, count, more);
        rows["cachedRows"] = json!(cached);
        rows["sourceTruncated"] = json!(clipped);
        rows["truncated"] = json!(clipped || more);
        if more {
            rows["task"] = json!(self.id.to_string());
        }
        mask(&mut rows);
        self.check_read()?;
        Ok(rows)
    }

    // Revocation also cancels the job. Report the permission change first.
    fn check_read(&self) -> Result<(), Problem> {
        if self.revoked.load(Ordering::Acquire) {
            return Err(Problem::NotShared);
        }
        if self.job.cancel.load(Ordering::Acquire) {
            return Err(Problem::Interrupted);
        }
        Ok(())
    }

    /// 只能按登记的工具分类，不能靠 SQL 前缀或调用方提供的参数推断。
    fn fixed_read(&self) -> bool {
        tools::is_metadata(&self.action) || self.action == "sample_table"
    }

    pub(crate) fn detailed_schema(&self) -> bool {
        tools::is_detailed_schema(&self.action)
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
                .rposition(|t| Self::idle(t) && !t.query())
                .or_else(|| {
                    // Keep recently paged results ahead of abandoned cursors.
                    items
                        .iter()
                        .enumerate()
                        .filter(|(_, t)| Self::idle(t))
                        .min_by_key(|(_, t)| t.job.store.lock().unwrap().touched)
                        .map(|(i, _)| i)
                })
                .ok_or_else(|| anyhow::anyhow!("Busy"))?;
            items.remove(index);
        }
        let limit = match action {
            "run_query" | "start_query" => QUERY_ROWS,
            "sample_table" => tools::SAMPLE_MAX as usize,
            _ if tools::is_detailed_schema(action) => tools::QUERY_PAGE_MAX as usize,
            _ => 500,
        };
        let t = Arc::new(Ticket {
            id: Uuid::new_v4(),
            client,
            job: Job::new(id.to_owned(), String::new(), limit)?,
            action: action.into(),
            created: Instant::now(),
            revoked: false.into(),
            failure: Default::default(),
            returned: Default::default(),
        });
        items.push_front(t.clone());
        Ok(t)
    }
    fn access(
        &self,
        client: Uuid,
        id: &str,
        token: Uuid,
        stop: bool,
        page: metadata::Page,
    ) -> Result<Value, Problem> {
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
                    && t.query()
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
        ticket.page(page)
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
                if owner.is_some() && t.query() {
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
    /// 换密后所有任务都不能用旧密码发起远程取消。仅本地停止固定读取和写入，
    /// 保留已授权的自定义查询及其分页结果。
    pub(crate) fn credentials_changed(&self, id: &str) {
        for ticket in &self.0.lock().unwrap().items {
            if ticket.job.profile != id {
                continue;
            }
            ticket.job.expire_credentials();
            if ticket.fixed_read() || ticket.action == "write_row" {
                ticket.job.cancel.store(true, Ordering::Release);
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
        self.reap();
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
            if Arc::strong_count(t) != 1 {
                return true;
            }
            let data = t.job.store.lock().unwrap();
            !data.finished
                || (!t.revoked.load(Ordering::Acquire) && data.touched.elapsed().as_secs() < 300)
        });
    }
}
