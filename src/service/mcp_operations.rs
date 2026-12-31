//! 额外授权只由本机设置页管理。确认句柄只证明预览一致，不能替代客户端征得用户同意。
use super::*;
use crate::db::{McpOperations, Statement};
use mcp::Problem;
use sha2::{Digest, Sha256};

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct OperationChange {
    id: String,
    revision: u64,
    view_revision: u64,
    access_revision: u64,
    expected: McpOperations,
    operations: McpOperations,
    confirm: bool,
}

const LIFETIME: Duration = Duration::from_secs(60);

pub(super) enum Target {
    Statement(Statement, Box<Link>),
    Export(String),
    Sql,
}

pub(super) struct Preview {
    pub(super) connection: String,
    pub(super) client: Caller,
    token: Uuid,
    created: Instant,
    digest: [u8; 32],
    target: Target,
}

impl Preview {
    pub(super) fn belongs_to(&self, client: Caller) -> bool {
        self.client == client
    }

    pub(super) fn holds_link(&self) -> bool {
        matches!(self.target, Target::Statement(..))
    }
}

// 预览只保存摘要。授权版本只参与 MCP 确认，连接和显示版本参与所有确认。
fn digest(client: Caller, p: &Profile, args: &Value) -> [u8; 32] {
    let mut hasher = Sha256::new();
    hasher.update(p.revision.to_be_bytes());
    hasher.update(p.view_revision.to_be_bytes());
    if !client.local() {
        hasher.update(p.access_revision.to_be_bytes());
    }
    // JSON 对象键按名称排序；只借用字段，避免克隆整份查询及其参数。
    let fields: std::collections::BTreeMap<_, _> = args
        .as_object()
        .unwrap()
        .iter()
        .filter(|(name, _)| *name != "confirmation")
        .collect();
    serde_json::to_writer(&mut hasher, &fields).expect("JSON values serialize to a digest");
    hasher.finalize().into()
}

impl State {
    /// 独立于 SQL 写入的能力。提交时校验设置页看到的完整版本，新权限不能借旧接口开启。
    pub(super) fn operation_permissions(&self, mut r: Value) -> Result<Value> {
        r.as_object_mut().unwrap().remove("op");
        let change: OperationChange = serde_json::from_value(r).context("授权请求无效")?;
        let mut closing = Vec::new();
        let mut store = self.profiles.lock().unwrap();
        let mut items = store.items.clone();
        let p = items
            .iter_mut()
            .find(|p| p.id == change.id)
            .context("连接不存在")?;
        let next = change.operations;
        let old = p.mcp.operations;
        ensure!(
            p.revision == change.revision
                && p.view_revision == change.view_revision
                && p.access_revision == change.access_revision
                && old == change.expected
                && next != old,
            "授权列表已变更，请刷新"
        );
        ensure!(
            p.mcp.scope() >= McpScope::Read
                && (!next.process_list || !p.is_sqlite())
                && (!next.kill_query || (next.process_list && !p.readonly)),
            "授权请求无效"
        );
        let expands = (next.process_list && !old.process_list)
            || (next.kill_query && !old.kill_query)
            || (next.export_results && !old.export_results);
        ensure!(change.confirm == expands, "授权请求无效");
        advance_access_revision(p)?;
        p.mcp.operations = next;
        let receipt = json!({"id":p.id,"accessRevision":p.access_revision,"mcpOperations":next});
        store.file.save_access(&self.root, &items, expands)?;
        store.items = items;
        self.forget_mcp(&change.id, &mut closing);
        self.activity.revoke_mcp(&change.id);
        drop(store);
        self.log(AuditEvent::local(
            &change.id,
            if expands {
                "grant_operations"
            } else {
                "restrict_operations"
            },
            true,
        ));
        Ok(receipt)
    }

    /// 在既有服务循环里回收预览。调用方持有的收藏锁释放后再关闭连接和 SSH 隧道。
    pub(super) fn retire_previews(
        &self,
        matches: impl Fn(&Preview) -> bool,
        closing: &mut Vec<Link>,
    ) {
        let mut previews = self.previews.lock().unwrap();
        let retired = previews.extract_if(.., |entry| {
            matches(entry) || entry.created.elapsed() >= LIFETIME
        });
        for entry in retired {
            if let Target::Statement(_, link) = entry.target {
                closing.push(*link);
            }
        }
    }

    pub(super) fn preview_wait(&self) -> Option<Duration> {
        self.previews
            .lock()
            .unwrap()
            .iter()
            .map(|p| LIFETIME.saturating_sub(p.created.elapsed()))
            .min()
    }

    pub(super) fn preview(
        &self,
        client: Caller,
        p: &Profile,
        args: &Value,
        target: Target,
        result: &mut Value,
        job: Option<&Job>,
    ) -> Result<(), Problem> {
        let token = Uuid::new_v4();
        let entry = Preview {
            connection: p.id.clone(),
            client,
            token,
            created: Instant::now(),
            digest: digest(client, p, args),
            target,
        };
        // 与撤权/换密使用相同锁序，在检查和登记之间不能插入对旧预览的清理。
        let store = self.profiles.lock().unwrap();
        if !self.operation_current(client, &store, p)
            || job.is_some_and(|j| j.cancel.load(Ordering::Acquire))
        {
            return Err(Problem::NotShared);
        }
        if store.locked(p) {
            return Err(Problem::Locked);
        }
        let mut previews = self.previews.lock().unwrap();
        let evicted = (previews.len() >= 32).then(|| previews.remove(0));
        previews.push(entry);
        drop(previews);
        drop(store);
        drop(evicted);
        if client.local() {
            result["connection"] = json!(p.id);
            result["environment"] = json!(p.environment);
            result["name"] = json!(p.name);
        }
        result["preview"] = json!(true);
        result["confirmation"] = json!(token.to_string());
        result["expiresIn"] = json!(LIFETIME.as_secs());
        Ok(())
    }

    /// 在任何有副作用的请求前消费；拒绝、失联或调用失败均不恢复令牌。
    pub(super) fn consume(
        &self,
        client: Caller,
        p: &Profile,
        args: &Value,
        ticket: &mcp::Ticket,
    ) -> Result<(Target, Instant), Problem> {
        // 先登记任务，再消费令牌。换密在登记前使令牌失效，在登记后还会取消该任务。
        ticket.check_read()?;
        let token = args["confirmation"]
            .as_str()
            .and_then(|s| Uuid::parse_str(s).ok())
            .ok_or(Problem::Confirmation)?;
        let preview = {
            let mut previews = self.previews.lock().unwrap();
            let i = previews
                .iter()
                .position(|x| x.client == client && x.token == token)
                .ok_or(Problem::Confirmation)?;
            previews.remove(i)
        };
        if preview.created.elapsed() >= LIFETIME
            || preview.connection != p.id
            || preview.digest != digest(client, p, args)
        {
            return Err(Problem::Confirmation);
        }
        Ok((preview.target, preview.created + LIFETIME))
    }

    pub(super) fn operation_current(&self, client: Caller, store: &Profiles, p: &Profile) -> bool {
        !self.quit.load(Ordering::Acquire)
            && store
                .items
                .iter()
                .any(|now| client.current(now, p) && now.view_revision == p.view_revision)
    }

    /// 破坏性单句和所有事务必须先预览。整批只消费一次确认，不在等待确认时占用数据库连接。
    /// 每次独占新连接；驱动发出命令后失联不能重发。
    pub(crate) fn write_sql(
        &self,
        client: Caller,
        p: &Profile,
        args: &Value,
        request: crate::db::WriteRequest<'_>,
    ) -> Result<Value, Problem> {
        use crate::db::WriteRequest;
        if args.get("confirmation").is_none()
            && let Some(mut result) = request.preview(&p.database, client.local())
        {
            self.preview(client, p, args, Target::Sql, &mut result, None)?;
            return Ok(result);
        }
        let ticket = self.admit(client, p, "execute_sql")?;
        let job = &ticket.job;
        let execute = || -> Result<Value, Problem> {
            let expires = if args.get("confirmation").is_some() {
                let (Target::Sql, expires) = self.consume(client, p, args, &ticket)? else {
                    return Err(Problem::Confirmation);
                };
                // 批次的 60 秒是确认期限，不是独立的事务超时。
                matches!(request, WriteRequest::Single(..)).then_some(expires)
            } else {
                None
            };
            let check = |store: &Profiles| {
                if !self.operation_current(client, store, p) {
                    return Err(Problem::WriteDenied);
                }
                if job.credentials_expired() {
                    return Err(Problem::Locked);
                }
                if job.cancel.load(Ordering::Acquire) {
                    return Err(Problem::Interrupted);
                }
                if expires.is_some_and(|deadline| Instant::now() >= deadline) {
                    return Err(Problem::Confirmation);
                }
                Ok(())
            };
            let pass = {
                let store = self.profiles.lock().unwrap();
                check(&store)?;
                keypass(p, &store).map_err(|_| Problem::Locked)?
            };
            let mut link =
                Link::open(p, pass, LinkUse::McpWrite).map_err(|_| Problem::WriteFailed)?;
            // 代理可能在握手成功后选中其他默认库。核对之前不能预处理用户语句。
            let manual_commit = link
                .check_database(&p.database)
                .map_err(|_| Problem::WriteFailed)?;
            let recheck = || check(&self.profiles.lock().unwrap());
            match &request {
                WriteRequest::Single(plan, params) => {
                    let (affected, warnings) = link.execute_write(plan, params, job, recheck)?;
                    Ok(
                        json!({"preview":false,"database":p.database,"affectedRows":affected,"warnings":warnings}),
                    )
                }
                WriteRequest::Transaction(items) => {
                    let result =
                        link.execute_transaction(&p.database, manual_commit, items, job, recheck);
                    ticket.record_transaction(&result);
                    Ok(result)
                }
            }
        };
        let result = run_background(|| mcp_pool::timed(job, || Ok(execute())))
            .unwrap_or(Err(Problem::OutcomeUnknown));
        ticket.finish_operation(&result, "Write failed");
        result
    }

    /// 进程管理始终使用独立会话。进程 ID 只作查找键，提交必须再次匹配服务端、线程和事件。
    pub(crate) fn server_operation(
        &self,
        client: Caller,
        p: &Profile,
        name: &str,
        args: &Value,
    ) -> Result<Value, Problem> {
        if p.is_sqlite() {
            return Err(Problem::Unsupported);
        }
        let ops = p.mcp.operations;
        let allowed = match name {
            "server_info" => true,
            "process_list" => client.local() || ops.process_list,
            "kill_query" => !p.readonly && (client.local() || (ops.process_list && ops.kill_query)),
            _ => false,
        };
        if !allowed || (!client.local() && p.mcp.scope() < McpScope::Read) {
            return Err(Problem::OperationDenied);
        }
        let action = mcp::action_name(name, args);
        let ticket = self.admit(client, p, action)?;
        let result = run_background(|| {
            mcp_pool::timed(&ticket.job, || {
                Ok(self.run_admin(client, p, action, args, &ticket))
            })
        })
        .unwrap_or(Err(if action == "kill_query" {
            Problem::OperationUnknown
        } else {
            Problem::Failed
        }));
        ticket.finish_operation(&result, "Operation failed");
        result
    }

    fn run_admin(
        &self,
        client: Caller,
        p: &Profile,
        action: &str,
        args: &Value,
        ticket: &mcp::Ticket,
    ) -> Result<Value, Problem> {
        let job = &ticket.job;
        let expected = if action == "kill_query" {
            let (Target::Statement(target, link), expires) =
                self.consume(client, p, args, ticket)?
            else {
                return Err(Problem::Confirmation);
            };
            Some((target, link, expires))
        } else {
            None
        };
        let pass = {
            let store = self.profiles.lock().unwrap();
            if !self.operation_current(client, &store, p) || job.cancel.load(Ordering::Acquire) {
                return Err(Problem::NotShared);
            }
            keypass(p, &store).map_err(|_| Problem::Locked)?
        };
        // 只消费原控制会话，不借用普通查询连接，也不允许断线后重连。
        let (mut link, original) = if let Some((statement, link, expires)) = expected {
            if Instant::now() >= expires || !link.mcp_matches(&pass) || !link.socket_idle() {
                return Err(Problem::Confirmation);
            }
            (*link, Some((statement, expires)))
        } else {
            let mut profile = p.clone();
            profile.readonly = true;
            let link = Link::open(&profile, pass, LinkUse::Mcp).map_err(|_| Problem::Failed)?;
            (link, None)
        };
        if matches!(action, "server_info" | "process_list") {
            let page = mcp::Page::new(args);
            let (offset, limit) = page.range();
            let report = link.mcp_report(job, action == "process_list", limit, offset);
            ticket.check_read()?;
            let mut result = report.map_err(|_| Problem::Failed)?;
            ticket.finish_page(page, &mut result);
            return Ok(result);
        }
        let id = args["process_id"].as_u64().unwrap() as u32;
        let statement =
            link.current_statement(job, id, original.as_ref().map(|(target, _)| target));
        ticket.check_read()?;
        let statement = statement.map_err(|_| {
            if original.is_some() {
                Problem::Confirmation
            } else {
                Problem::OperationFailed
            }
        })?;
        if let Some((original, expires)) = original {
            if !self.operation_current(client, &self.profiles.lock().unwrap(), p)
                || job.cancel.load(Ordering::Acquire)
            {
                return Err(Problem::NotShared);
            }
            if Instant::now() >= expires || statement != original {
                return Err(Problem::Confirmation);
            }
            link.kill_statement(id)?;
            return Ok(json!({"preview":false,"process_id":id,"stopRequested":true}));
        }
        let mut result =
            json!({"process_id":id,"user":statement.user,"database":statement.database});
        self.preview(
            client,
            p,
            args,
            Target::Statement(statement, Box::new(link)),
            &mut result,
            Some(job),
        )?;
        Ok(result)
    }
}

#[test]
fn expired_batch_preview_cannot_be_consumed() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let state = State::new(dir.path().to_path_buf())?;
    let client = Caller::Stdio(Uuid::new_v4());
    let mut p = Profile::demo();
    p.id = Uuid::new_v4().to_string();
    let mut request =
        json!({"connection":p.id,"statements":[{"sql":"UPDATE t SET n=1 WHERE id=0"}]});
    let token = Uuid::new_v4();
    state.previews.lock().unwrap().push(Preview {
        connection: p.id.clone(),
        client,
        token,
        created: Instant::now() - LIFETIME,
        digest: digest(client, &p, &request),
        target: Target::Sql,
    });
    request["confirmation"] = json!(token.to_string());
    let ticket = state.activity.register(client, &p.id, "execute_sql")?;
    assert!(matches!(
        state.consume(client, &p, &request, &ticket),
        Err(Problem::Confirmation)
    ));
    assert!(state.previews.lock().unwrap().is_empty());
    ticket.job.done(None);
    Ok(())
}
