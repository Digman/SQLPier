//! 一个 statements 请求只占一个任务和一条连接。报告只保存每条语句的交付信息，
//! 不保留 SQL 或参数。行数据仍由 Store 管理，失败语句未完成的块不能被分页取出。
use super::{Problem, Ticket, compact, dispatch, metadata::Page, tools};
use crate::{db::Profile, policy::ReadSql, service::State, store::Store};
use serde_json::{Value, json};
use std::{sync::Arc, time::Instant};
use uuid::Uuid;

struct ReadItem {
    sql: ReadSql<'static>,
    params: Vec<Value>,
    first_page: Page,
}

struct ResultInfo {
    first_page: Page,
    elapsed_ms: u128,
    clipped: bool,
    cached: usize,
}

pub(super) struct ReadReport {
    pub count: usize,
    sets: Vec<ResultInfo>,
    failure: Option<Failure>,
}

#[derive(Clone, Copy)]
struct Failure {
    index: usize,
    problem: Problem,
    skipped: bool,
}

pub(super) fn read(
    state: &Arc<State>,
    origin: super::Caller,
    profile: Profile,
    name: &str,
    items: &[Value],
    args: &Value,
) -> Result<Value, Problem> {
    let mut plan = Vec::with_capacity(items.len());
    for (i, item) in items.iter().enumerate() {
        let sql = item["sql"].as_str().unwrap();
        let params = item["params"].as_array().cloned().unwrap_or_default();
        let read =
            match dispatch::check_read(origin, profile.is_sqlite(), &profile.database, name, sql)
                .and_then(|read| {
                    (read.bindings == Some(params.len()))
                        .then_some(read)
                        .ok_or(Problem::Arguments)
                }) {
                Ok(read) => read.into_owned(),
                Err(error) => {
                    let mut value = error.details();
                    value["failedAt"] = json!(i + 1);
                    return Ok(value);
                }
            };
        plan.push(ReadItem {
            sql: read,
            params,
            first_page: Page::with_default(item, tools::QUERY_PAGE),
        });
    }
    let ticket = state.admit(origin, &profile, name)?;
    if name == "start_query" {
        return dispatch::start_query(state, &ticket, origin, move |state, worker| {
            execute(state, worker, &profile, plan).is_ok()
                && worker.batch.get().is_some_and(|r| r.failure.is_none())
        });
    }
    execute(state, &ticket, &profile, plan)?;
    ticket.page(Page::with_default(args, tools::QUERY_PAGE))
}

fn execute(
    state: &State,
    ticket: &Ticket,
    p: &Profile,
    plan: Vec<ReadItem>,
) -> Result<(), Problem> {
    let job = &ticket.job;
    let mut report = ReadReport {
        count: plan.len(),
        sets: Vec::with_capacity(plan.len()),
        failure: None,
    };
    let mut current = None;
    let result = crate::service::run_background(|| {
        state.with_read_link(ticket, p, |link, recheck| {
            for (index, item) in plan.iter().enumerate() {
                current = Some(index);
                item.sql.check_server(link.handshake())?;
            }
            current = None;
            job.store.lock().unwrap().enable_mcp_pages()?;
            for (index, item) in plan.iter().enumerate() {
                current = Some(index);
                recheck()?;
                let start = Instant::now();
                let before = job.store.lock().unwrap().total;
                link.execute_read(&item.sql, job, &item.params)?;
                let data = job.store.lock().unwrap();
                report.sets.push(ResultInfo {
                    first_page: item.first_page,
                    elapsed_ms: start.elapsed().as_millis(),
                    clipped: data.clipped,
                    cached: data.total - before,
                });
                if data.mcp_budget_exhausted() {
                    break;
                }
            }
            Ok(Value::Null)
        })
    });
    let failure = match result {
        Err(err) => {
            let problem = dispatch::read_problem(&err);
            let _ = ticket.failure.set(problem);
            let Some(index) = current else {
                job.done(Some("Read failed".into()));
                return Err(problem);
            };
            Some(Failure {
                index,
                problem,
                skipped: false,
            })
        }
        Ok(_) if report.completed() < report.count => Some(Failure {
            index: report.completed(),
            problem: Problem::TooLarge,
            skipped: true,
        }),
        Ok(_) => None,
    };
    report.failure = failure;
    // 失败语句可能已缓存了若干块，历史和分页均只统计已完成的结果集。
    let _ = ticket
        .returned
        .set(report.sets.iter().map(|set| set.cached as u64).sum());
    let _ = ticket.batch.set(report);
    job.done(failure.map(|_| "Read failed".into()));
    ticket.check_read()
}

impl ReadReport {
    pub(super) fn completed(&self) -> usize {
        self.sets.len()
    }

    pub(super) fn page(&self, store: &mut Store, page: Page, task: Uuid) -> Result<Value, Problem> {
        if let Some(index) = page.result_index {
            let slot = index.checked_sub(1).ok_or(Problem::Arguments)?;
            let info = self.sets.get(slot).ok_or(Problem::Arguments)?;
            return info.page(store, slot, page, task, 4 << 20);
        }
        if page.window {
            return Err(Problem::Arguments);
        }
        store.touched = Instant::now();
        // 为外层元数据、错误和至多 32 个延后交付的集合预留空间。
        let mut remaining = (4usize << 20) - (16 << 10);
        let mut rows = Vec::with_capacity(self.count);
        for (slot, info) in self.sets.iter().enumerate() {
            if remaining != 0 {
                let mut first = info.first_page;
                first.redact = page.redact;
                let value = info.page(store, slot, first, task, remaining)?;
                let size = serde_json::to_vec(&value)
                    .map_err(|_| Problem::Failed)?
                    .len();
                if size <= remaining {
                    remaining -= size;
                    rows.push(value);
                    continue;
                }
                remaining = 0;
            }
            rows.push(json!({"index":slot+1,"status":"success","deferred":true,
                    "elapsedMs":info.elapsed_ms,"count":0,"cachedRows":info.cached,"hasMore":true,"nextOffset":0,
                    "sourceTruncated":info.clipped,"truncated":true}));
        }
        let mut result = json!({"done":true,"status":"success","statementCount":self.count,
            "elapsedMs":store.elapsed,"task":task.to_string()});
        if let Some(Failure {
            index: failed,
            problem,
            skipped,
        }) = self.failure
        {
            let mut failure = problem.details();
            result
                .as_object_mut()
                .unwrap()
                .append(failure.as_object_mut().unwrap());
            result["failedAt"] = json!(failed + 1);
            result["status"] = json!(if rows.is_empty() { "failed" } else { "partial" });
            for slot in rows.len()..self.count {
                let mut value = json!({"index":slot+1,"status":"not_executed"});
                if slot == failed && !skipped {
                    value["status"] = json!("failed");
                    value["code"] = result["code"].clone();
                }
                rows.push(value);
            }
        }
        result["results"] = Value::Array(rows);
        Ok(result)
    }
}

impl ResultInfo {
    fn page(
        &self,
        store: &mut Store,
        slot: usize,
        page: Page,
        task: Uuid,
        budget: usize,
    ) -> Result<Value, Problem> {
        let (offset, limit) = page.range();
        let mut result = store
            .mcp_set_page(slot, offset, limit, budget)
            .map_err(|_| Problem::Failed)?;
        compact(&mut result);
        result["index"] = json!(slot + 1);
        result["status"] = json!("success");
        result["elapsedMs"] = json!(self.elapsed_ms);
        page.finish_query(result, self.cached, self.clipped, task)
    }
}

#[test]
fn expired_batch_does_not_recover_cached_pages() -> anyhow::Result<()> {
    let activity = super::Activity::default();
    let client = super::Caller::Stdio(Uuid::new_v4());
    let ticket = activity.register(client, "demo", "run_query")?;
    let id = ticket.id;
    let _ = ticket.batch.set(ReadReport {
        count: 1,
        sets: vec![ResultInfo {
            first_page: Page::new(&json!({"limit":1})),
            elapsed_ms: 0,
            clipped: false,
            cached: 0,
        }],
        failure: None,
    });
    ticket
        .job
        .store
        .lock()
        .unwrap()
        .begin(vec!["n".into()], 0)?;
    ticket.job.done(None);
    let page = Page::new(&json!({"resultIndex":1}));
    assert!(ticket.page(page).is_ok());
    ticket.job.store.lock().unwrap().touched -= std::time::Duration::from_secs(301);
    drop(ticket);
    activity.reap();
    assert_eq!(
        activity.access(client, "demo", id, false, page),
        Err(Problem::Task)
    );
    Ok(())
}
