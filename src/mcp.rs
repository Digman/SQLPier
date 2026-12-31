use crate::db::Job;
use crate::service::{AuditEvent, Caller, State, request};
use anyhow::{Result, ensure};
use serde_json::{Value, json};
use std::io::{self, BufRead, Read, Write};
use std::{
    collections::VecDeque,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};
use uuid::Uuid;

mod batch;
pub(crate) mod command;
mod compat;
mod context;
mod dispatch;
mod metadata;
mod prompts;
mod tools;
pub(crate) use compat::{PREFERRED_PROTOCOL, capabilities, helper_info, http_protocol, route};
pub(crate) use dispatch::read_problem;
pub(crate) use metadata::Page;
use tools::TOOLS;
pub(crate) use tools::{Problem, WRITE_BATCH, valid_name};

pub(crate) const REQUEST_BYTES: u64 = 8 << 20;
pub(crate) const QUERY_ROWS: usize = 50_000;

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

pub(crate) fn mask(result: &mut Value) {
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
/// 预览既不发 KILL，也不落盘。任务与审计使用同一动作名称。
pub(crate) fn action_name<'a>(name: &'a str, args: &Value) -> &'a str {
    match name {
        "kill_query" if args.get("confirmation").is_none() => "preview_kill_query",
        "export_results" if args.get("confirmation").is_none() => "preview_export_results",
        _ => name,
    }
}

pub(crate) fn valid_id(id: &Value) -> bool {
    id.is_string() || id.is_i64() || id.is_u64()
}

fn compact(data: &mut Value) {
    if let Some(fields) = data.as_object_mut() {
        for key in ["error", "sets", "page", "pages", "affected", "total", "ms"] {
            fields.remove(key);
        }
    }
}

fn tool_result(data: Value, failed: bool) -> Value {
    let mut result = json!({"content":[{"type":"text","text":data.to_string()}],"isError":failed});
    result["structuredContent"] = data;
    result
}

// 各入口只负责协议封装。参数、授权、回执和审计走同一次分发。
fn invoke(s: &Arc<State>, spec: &tools::Tool, a: &Value, origin: Caller) -> Value {
    let started = Instant::now();
    let mut profile = if origin.local() { "cli" } else { "mcp" };
    let res = dispatch::call(s, spec, a, origin, &mut profile);
    let mut data = res.unwrap_or_else(|problem| {
        let mut error = problem.details();
        if problem == Problem::OutcomeUnknown && a.get("statements").is_some() {
            error["transaction"] = json!("unknown");
            error["phase"] = json!("execution");
        }
        error
    });
    let failed = data.get("code").is_some();
    let action = if spec.name == "execute_sql" && a.get("statements").is_some() {
        if failed && data.get("transaction").is_none() {
            data["transaction"] = json!("not_started");
            data["phase"] = json!("validation");
            data["executedStatements"] = json!(0);
        }
        if data["transaction"] == "unknown" {
            data["retryable"] = json!(false);
        }
        match data["transaction"].as_str() {
            Some("committed") => "transaction_committed",
            Some("rolled_back") => "transaction_rolled_back",
            Some("unknown") => "transaction_unknown",
            _ if !failed => "preview_transaction",
            _ => "transaction_rejected",
        }
    } else if spec.name == "execute_sql" && data["preview"] == true {
        "preview_execute_sql"
    } else {
        action_name(spec.name, a)
    };
    let affected = match action {
        "execute_sql" if !failed => data["affectedRows"].as_u64(),
        "transaction_committed" | "transaction_rolled_back" => data["committedRows"].as_u64(),
        _ => None,
    };
    s.log(AuditEvent {
        profile,
        action,
        ok: !failed,
        unknown: matches!(
            data["code"].as_str(),
            Some("write_outcome_unknown" | "operation_outcome_unknown")
        ),
        origin: Some(origin),
        elapsed: Some(started.elapsed()),
        affected,
    });
    if !failed && a["compact"] == true {
        compact(&mut data);
    }
    data
}

/// The bridge identity is assigned by the transport. Only registered
/// tools may run. Client-supplied IDs cannot address the local management RPC.
fn respond(s: &Arc<State>, r: &Value, origin: Caller) -> Value {
    let id = &r["id"];
    if r["jsonrpc"] != "2.0" || !r["method"].is_string() {
        return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32600,"message":"Invalid request"}});
    }
    if r.get("id").is_none() {
        return Value::Null;
    }
    let http = matches!(origin, Caller::Http(_));
    let result = match r["method"].as_str().unwrap() {
        "initialize" => {
            let version = compat::negotiate(r["params"]["protocolVersion"].as_str());
            json!({"protocolVersion":version,"capabilities":{"tools":{},"prompts":{}},
                "instructions":tools::INSTRUCTIONS,"serverInfo":{"name":"sqlpier","version":env!("CARGO_PKG_VERSION")},
                "_meta":{(compat::META):capabilities(http)}})
        }
        "ping" => json!({}),
        "tools/list" => {
            json!({"tools":tools::catalog().schemas,"_meta":{(compat::META):capabilities(http)}})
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
            if tools::side_effect(spec.name) && !valid_id(id) {
                return json!({"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"A request ID is required."}});
            }
            let data = invoke(s, spec, a, origin);
            let failed = data.get("code").is_some();
            tool_result(data, failed)
        }
        _ => {
            return json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,"message":"Method not found"}});
        }
    };
    let mut reply = json!({"jsonrpc":"2.0","id":id});
    reply["result"] = result;
    reply
}

/// HTTP only accepts a JSON-RPC message. The listener assigns the owner,
/// and an interrupted write must never turn into an invitation to retry.
pub(crate) fn http_response(s: &Arc<State>, r: &Value, client: Uuid) -> Value {
    use std::panic::{AssertUnwindSafe, catch_unwind};
    match catch_unwind(AssertUnwindSafe(|| respond(s, r, Caller::Http(client)))) {
        Ok(reply) => compat::checked_receipt(r, reply),
        Err(_) => compat::lost_reply(r),
    }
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

/// Every task requires the original saved profile. MCP tasks belong to one
/// bridge or HTTP session. CLI reads belong to one channel unless retained
/// for later commands in the same user's private service.
/// Only metadata reaches the desktop audit view, never SQL, tokens or rows.
pub(crate) struct Ticket {
    id: Uuid,
    pub(crate) client: Caller,
    pub(crate) job: Arc<Job>,
    action: String,
    created: Instant,
    revoked: AtomicBool,
    failure: std::sync::OnceLock<Problem>,
    returned: std::sync::OnceLock<u64>,
    timing: std::sync::OnceLock<QueryTiming>,
    batch: std::sync::OnceLock<batch::ReadReport>,
    transaction: std::sync::OnceLock<Value>,
}
struct QueryTiming {
    dispatched: Instant,
    finished: Instant,
    connection: ConnectionTiming,
}

/// 保留旧客户端的 connection 分类，额外区分拿到连接时是否需要等待。
#[derive(Clone, Copy, Default, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum ConnectionState {
    #[default]
    Fresh,
    Sqlite,
    Ready,
    ResetReady,
    ResetWait,
    ResetInline,
}

impl ConnectionState {
    fn source(self) -> &'static str {
        match self {
            Self::Fresh => "fresh",
            Self::Sqlite => "sqlite",
            Self::Ready => "reused",
            Self::ResetReady | Self::ResetWait | Self::ResetInline => "reset",
        }
    }
}

/// 计时随任务保存，后续分页不重新借用连接。后台重置可能早于本次请求。
#[derive(Default)]
pub(crate) struct ConnectionTiming {
    pub state: ConnectionState,
    pub pool_wait: Duration,
    pub connect: Duration,
    pub reset: crate::db::McpResetTiming,
}

impl Ticket {
    pub(crate) fn record_query(&self, dispatched: Instant, connection: ConnectionTiming) {
        let _ = self.timing.set(QueryTiming {
            dispatched,
            connection,
            finished: Instant::now(),
        });
    }

    /// 历史只保留终态和数目，不保存语句、参数、确认句柄或目标表名。
    pub(crate) fn record_transaction(&self, result: &Value) {
        let _ = self.transaction.set(json!({"transaction":result["transaction"],
            "statementCount":result["statementCount"],"executedStatements":result["executedStatements"]}));
    }

    /// 完成任务前保留驱动的结果分类。丢失回执不能当作确定失败。
    pub(crate) fn finish_operation(&self, result: &Result<Value, Problem>, message: &str) {
        let failed = match result {
            Ok(reply) => reply.get("code").is_some(),
            Err(problem) => {
                let _ = self.failure.set(*problem);
                true
            }
        };
        self.job.done(failed.then(|| message.to_owned()));
    }

    pub(crate) fn query(&self) -> bool {
        matches!(self.action.as_str(), "run_query" | "start_query")
    }

    pub(crate) fn export(&self) -> bool {
        self.action == "export_results"
    }

    /// 活动记录只统计实际返回的行，排除为判断下一页多读的那一行。
    pub(crate) fn finish_page(&self, page: metadata::Page, result: &mut Value) {
        page.finish(result, "rows");
        let _ = self.returned.set(result["count"].as_u64().unwrap_or(0));
    }

    fn page(&self, mut page: metadata::Page) -> Result<Value, Problem> {
        page.redact = !self.client.local();
        let page_start = Instant::now();
        let mut data = self.job.store.lock().unwrap();
        if self.job.cancel.load(Ordering::Acquire) {
            return Err(Problem::Interrupted);
        }
        if let Some(report) = self.batch.get().filter(|_| data.finished) {
            let mut result = report.page(&mut data, page, self.id)?;
            drop(data);
            self.add_timing(page, page_start, &mut result);
            self.check_read()?;
            return Ok(result);
        }
        if data.error.is_some() {
            return Err(self.failure.get().copied().unwrap_or(Problem::Failed));
        }
        if !data.finished {
            return Ok(json!({"done":false}));
        }
        if page.result_index.is_some() {
            return Err(Problem::Arguments);
        }
        let (offset, limit) = page.range();
        let mut rows = data.mcp_page(offset, limit).map_err(|_| Problem::Failed)?;
        // Compact pages omit the internal ms field. Keep the original query
        // duration on every CLI page, independent of when the page was read.
        if self.client.local() {
            rows["elapsedMs"] = json!(data.elapsed);
        }
        let cached = data.total;
        let clipped = data.clipped;
        drop(data);
        let mut rows = page.finish_query(rows, cached, clipped, self.id)?;
        self.add_timing(page, page_start, &mut rows);
        self.check_read()?;
        Ok(rows)
    }

    fn add_timing(&self, page: metadata::Page, page_start: Instant, rows: &mut Value) {
        if page.timing
            && let Some(timing) = self.timing.get()
            && let Some(start) = self.job.mcp_started.get().copied()
        {
            let connection = &timing.connection;
            rows["timing"] = json!({
                "connection": connection.state.source(),
                "connectionState": connection.state,
                "poolWaitUs": connection.pool_wait.as_micros(),
                "connectUs": connection.connect.as_micros(),
                "resetUs": connection.reset.command.as_micros(),
                "restoreUs": connection.reset.restore.as_micros(),
                "dispatchUs": timing.dispatched.duration_since(self.created).as_micros(),
                "setupUs": start.duration_since(timing.dispatched).as_micros(),
                "driverUs": timing.finished.duration_since(start).as_micros(),
                "pageUs": page_start.elapsed().as_micros(),
            });
            if let Some(first) = self.job.mcp_first_row.get() {
                rows["timing"]["firstRowUs"] = json!(first.duration_since(start).as_micros());
            }
        }
    }

    // Revocation also cancels the job. Report the permission change first.
    pub(crate) fn check_read(&self) -> Result<(), Problem> {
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
        tools::is_metadata(&self.action)
            || matches!(
                self.action.as_str(),
                "sample_table" | "count_rows" | "table_sizes" | "get_routine_definition"
            )
    }

    pub(crate) fn detailed_schema(&self) -> bool {
        tools::is_detailed_schema(&self.action)
    }

    /// 本机命令和已标识的桥接客户端共用只读分类，物理连接按来源隔离。
    pub(crate) fn can_borrow(&self) -> bool {
        !self.client.id().is_nil() && (self.fixed_read() || self.requires_reset())
    }

    pub(crate) fn requires_reset(&self) -> bool {
        self.query() || self.action == "explain_query"
    }

    /// 自定义查询已在驱动确认单个结果集，仍必须重置。空定义可能表示对象不可见。
    pub(crate) fn reusable_result(&self, value: &Value) -> bool {
        if self.query() {
            return true;
        }
        (self.fixed_read() || self.action == "explain_query")
            && value["sets"] == 1
            && value["truncated"] == false
            && value["rows"].is_array()
            && match self.action.as_str() {
                "sample_table" | "count_rows" | "get_routine_definition" => false,
                "describe_table" | "show_create_table" | "get_table_ddl" | "compare_schema" => {
                    value["count"] != 0
                }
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
    pub(crate) fn register(&self, client: Caller, id: &str, action: &str) -> Result<Arc<Ticket>> {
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
            "run_query" | "start_query" | "export_results" => QUERY_ROWS,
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
            timing: Default::default(),
            batch: Default::default(),
            transaction: Default::default(),
        });
        items.push_front(t.clone());
        Ok(t)
    }
    fn access(
        &self,
        client: Caller,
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
                    && client.owns(t.client)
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
        if page.wait {
            ticket.job.wait_page(Duration::from_millis(200), 1);
        }
        ticket.page(page)
    }
    pub fn list(&self, owner: Option<(Caller, &str)>) -> Value {
        let queue = self.0.lock().unwrap();
        let rows = queue
            .items
            .iter()
            .filter(|t| !t.revoked.load(Ordering::Acquire))
            .filter(|t| {
                owner.is_none_or(|(client, id)| client.owns(t.client) && t.job.profile == id)
            })
            .map(|t| {
                let data = t.job.store.lock().unwrap();
                let mut item = json!({
                    "action": t.action,
                    "connection": t.job.profile,
                    "client": &t.client.id().to_string()[..8],
                    "age": t.created.elapsed().as_secs(),
                    "done": data.finished,
                    "count": t.returned.get().copied().unwrap_or(data.total as u64),
                    "error": data.error.is_some()
                });
                if let Some(batch) = t.batch.get() {
                    item["statementCount"] = json!(batch.count);
                    item["completedStatements"] = json!(batch.completed());
                }
                if let Some(summary) = t.transaction.get() {
                    for key in ["transaction", "statementCount", "executedStatements"] {
                        item[key] = summary[key].clone();
                    }
                }
                // 仅桌面活动页显示结果未确认标记和用时。age 始终是创建至今的秒数。
                if owner.is_none() {
                    if data.finished
                        && matches!(
                            t.failure.get(),
                            Some(Problem::OutcomeUnknown | Problem::OperationUnknown)
                        )
                    {
                        item["outcomeUnknown"] = json!(true);
                    }
                    item["elapsedMs"] = json!(if data.finished {
                        data.elapsed
                    } else {
                        data.started.elapsed().as_millis()
                    });
                } else if t.query() {
                    item["task"] = json!(t.id.to_string());
                }
                item
            })
            .collect();
        Value::Array(rows)
    }
    pub(crate) fn work(&self) -> (usize, Option<Instant>) {
        let queue = self.0.lock().unwrap();
        let mut running = 0;
        let mut last = None;
        for ticket in &queue.items {
            let data = ticket.job.store.lock().unwrap();
            if data.finished {
                last = last.max(Some(data.touched));
            } else {
                running += 1;
            }
        }
        (running, last)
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
            if ticket.fixed_read()
                || tools::side_effect(&ticket.action)
                || matches!(
                    ticket.action.as_str(),
                    "server_info" | "process_list" | "preview_kill_query"
                )
            {
                ticket.job.cancel.store(true, Ordering::Release);
            }
        }
    }

    pub fn revoke(&self, id: &str) {
        self.revoke_matching(|t| t.job.profile == id);
    }

    pub(crate) fn revoke_mcp(&self, id: &str) {
        self.revoke_matching(|t| !t.client.local() && t.job.profile == id);
    }

    pub(crate) fn close_cli(&self, channel: Uuid) {
        self.revoke_matching(|t| t.client == Caller::Cli(channel));
    }

    fn revoke_matching(&self, matches: impl Fn(&Ticket) -> bool) {
        let targets: Vec<_> = self
            .0
            .lock()
            .unwrap()
            .items
            .iter()
            .filter(|t| {
                if !matches(t) || t.revoked.swap(true, Ordering::AcqRel) {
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

#[test]
fn desktop_activity_keeps_uncertain_receipts_out_of_client_history() -> Result<()> {
    let activity = Activity::default();
    let client = Caller::Stdio(Uuid::new_v4());
    for (action, problem, unknown) in [
        ("execute_sql", Problem::OutcomeUnknown, true),
        ("kill_query", Problem::OperationUnknown, true),
        ("execute_sql", Problem::WriteFailed, false),
        ("kill_query", Problem::OperationFailed, false),
    ] {
        let ticket = activity.register(client, "demo", action)?;
        ticket.finish_operation(&Err(problem), "fixture failure");
        let task = &activity.list(None)[0];
        assert_eq!(task["done"], true);
        assert_eq!(task["error"], true);
        assert_eq!(
            task.get("outcomeUnknown"),
            unknown.then_some(&Value::Bool(true))
        );
        let history = &activity.list(Some((client, "demo")))[0];
        assert_eq!(history["error"], true);
        assert!(history.get("outcomeUnknown").is_none());
    }
    Ok(())
}

#[test]
fn desktop_activity_distinguishes_elapsed_time_from_age() -> Result<()> {
    let activity = Activity::default();
    let client = Caller::Stdio(Uuid::new_v4());
    let ticket = activity.register(client, "demo", "run_query")?;
    ticket.job.store.lock().unwrap().started -= Duration::from_millis(125);
    let running = &activity.list(None)[0];
    assert_eq!(running["done"], false);
    assert!(running["elapsedMs"].as_u64().unwrap() >= 125);
    assert!(running.get("task").is_none());
    ticket.job.done(Some("fixture failure".into()));
    let elapsed = ticket.job.store.lock().unwrap().elapsed;
    ticket.job.store.lock().unwrap().started -= Duration::from_secs(1);
    let done = &activity.list(None)[0];
    assert_eq!(done["error"], true);
    assert_eq!(done["elapsedMs"], json!(elapsed));
    assert!(done["age"].is_u64());
    assert!(!done.to_string().contains("fixture failure"));
    let history = &activity.list(Some((client, "demo")))[0];
    assert!(history.get("elapsedMs").is_none());
    assert_eq!(history["task"], ticket.id.to_string());
    Ok(())
}
