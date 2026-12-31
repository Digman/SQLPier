//! 整批在一条独占连接上完成。预处理和检查不能代替事务；提交回执丢失后不再发命令。
use super::mcp_write::{mysql_failure, mysql_value, prepare_mysql, prepare_sqlite, sqlite_value};
use super::{Backend, Job, Link, LinkUse, Server, ServerIdentity, ident, schema_grant};
use crate::{
    mcp::Problem,
    policy::{TransactionDml, WritePlan},
};
use Problem::{AffectedRows, OutcomeUnknown, TransactionTarget, WriteFailed};
use mysql::{consts::StatusFlags, prelude::Queryable};
use serde_json::{Value, json};
use std::{collections::HashSet, sync::atomic::Ordering, time::Instant};

pub(crate) enum WriteRequest<'a> {
    Single(WritePlan<'a>, &'a [Value]),
    Transaction(Vec<TransactionItem<'a>>),
}

pub(crate) struct TransactionItem<'a> {
    pub dml: TransactionDml<'a>,
    pub params: &'a [Value],
    pub expected: Option<u64>,
}

impl WriteRequest<'_> {
    /// 静态摘要不连接数据库，不返回 SQL 或参数。客户端仍须展示完整原始请求。
    pub(crate) fn preview(&self, database: &str, always: bool) -> Option<Value> {
        let mut value = json!({"database":database});
        match self {
            Self::Single(plan, _) if !always && !plan.confirm => return None,
            Self::Single(..) => (),
            Self::Transaction(items) => {
                value["transaction"] = json!("not_started");
                value["statementCount"] = json!(items.len());
                value["results"] = items.iter().enumerate().map(|(i,item)| {
                    let mut summary = json!({"index":i+1,"status":"preview","operation":item.dml.verb,
                        "table":item.dml.table,"parameterCount":item.params.len(),"unfiltered":item.dml.plan.confirm});
                    if let Some(n) = item.expected { summary["expectedAffectedRows"] = json!(n); }
                    summary
                }).collect();
            }
        }
        Some(value)
    }
}

struct Report {
    phase: &'static str,
    index: Option<usize>,
    results: Vec<Value>,
    executed: usize,
    rows: u64,
}

impl Report {
    fn execute<S>(
        &mut self,
        items: &[TransactionItem<'_>],
        statements: Vec<S>,
        check: &impl Fn() -> Result<(), Problem>,
        mut run: impl FnMut(S, &[Value]) -> Result<(u64, u16), Problem>,
    ) -> Result<(), Problem> {
        self.phase = "execute";
        for (i, (item, stmt)) in items.iter().zip(statements).enumerate() {
            self.index = Some(i);
            check()?;
            let start = Instant::now();
            let outcome = run(stmt, item.params);
            self.executed += 1;
            let row = &mut self.results[i];
            row["elapsedMs"] = json!(start.elapsed().as_millis());
            row["status"] = json!("failed");
            let (affected, warnings) = outcome?;
            row["affectedRows"] = json!(affected);
            row["warnings"] = json!(warnings);
            if item.expected.is_some_and(|expected| expected != affected) {
                return Err(AffectedRows);
            }
            row["status"] = json!("executed");
            self.rows += affected;
        }
        self.index = None;
        self.phase = "commit";
        check()
    }

    fn finish(mut self, outcome: Result<(), Problem>, database: &str, start: Instant) -> Value {
        let mut value = match outcome {
            Ok(()) => json!({"transaction":"committed","committedRows":self.rows}),
            Err(error) => {
                let mut value = error.details();
                value["transaction"] = if error == OutcomeUnknown {
                    json!("unknown")
                } else if self.phase == "begin" {
                    json!("not_started")
                } else {
                    value["committedRows"] = json!(0);
                    json!("rolled_back")
                };
                if let Some(i) = self.index {
                    value["failedAt"] = json!(i + 1);
                    self.results[i]["code"] = value["code"].clone();
                }
                value
            }
        };
        value["preview"] = json!(false);
        value["phase"] = json!(self.phase);
        value["database"] = json!(database);
        value["statementCount"] = json!(self.results.len());
        value["executedStatements"] = json!(self.executed);
        value["results"] = Value::Array(self.results);
        value["elapsedMs"] = json!(start.elapsed().as_millis());
        value
    }
}

impl Link {
    /// 仅在消费整批确认后调用。每条执行前和提交前重新检查授权；失败显式回滚并核实终态。
    pub(crate) fn execute_transaction(
        &mut self,
        database: &str,
        manual_commit: bool,
        items: &[TransactionItem<'_>],
        job: &Job,
        check: impl Fn() -> Result<(), Problem>,
    ) -> Value {
        let start = Instant::now();
        let mut report = Report {
            phase: "begin",
            index: None,
            executed: 0,
            rows: 0,
            results: items
                .iter()
                .enumerate()
                .map(|(i, item)| {
                    let mut row = json!({"index":i+1,"status":"not_executed"});
                    if let Some(n) = item.expected {
                        row["expectedAffectedRows"] = json!(n);
                    }
                    row
                })
                .collect(),
        };
        let outcome = if self.usage != LinkUse::McpWrite {
            Err(Problem::WriteDenied)
        } else {
            check().and_then(|()| match &mut self.backend {
                Backend::Sample(db) => sqlite(db, job, items, &check, &mut report),
                Backend::My(server) => {
                    // 预检值和协议状态都必须允许开事务。代理隐藏地址时仅使用原连接。
                    if manual_commit
                        || !server.autocommit_idle()
                        || matches!(server.identity, ServerIdentity::Unavailable)
                    {
                        return Err(TransactionTarget);
                    }
                    let _active = job.activate(server);
                    mysql_batch(server, database, items, &check, &mut report)
                }
            })
        };
        report.finish(outcome, database, start)
    }
}

fn sqlite(
    db: &mut rusqlite::Connection,
    job: &Job,
    items: &[TransactionItem<'_>],
    check: &impl Fn() -> Result<(), Problem>,
    report: &mut Report,
) -> Result<(), Problem> {
    let cancel = job.cancel.clone();
    db.progress_handler(1000, Some(move || cancel.load(Ordering::Acquire)))
        .map_err(|_| WriteFailed)?;
    db.execute_batch("BEGIN IMMEDIATE")
        .map_err(|_| WriteFailed)?;
    let result = (|| {
        report.phase = "target";
        // 直接读取 PRAGMA，不让用户创建的同名表遮蔽表值函数。
        let mut unsupported: HashSet<_> = items
            .iter()
            .map(|item| item.dml.table.to_ascii_lowercase())
            .collect();
        let mut table_list = db
            .prepare("PRAGMA main.table_list")
            .map_err(|_| TransactionTarget)?;
        let mut tables = table_list.query([]).map_err(|_| TransactionTarget)?;
        while let Some(row) = tables.next().map_err(|_| TransactionTarget)? {
            if row.get::<_, String>(2).map_err(|_| TransactionTarget)? == "table" {
                unsupported.remove(
                    &row.get::<_, String>(1)
                        .map_err(|_| TransactionTarget)?
                        .to_ascii_lowercase(),
                );
            }
        }
        let mut triggers = db
            .prepare("SELECT tbl_name FROM main.sqlite_schema WHERE type='trigger'")
            .map_err(|_| TransactionTarget)?;
        let mut rows = triggers.query([]).map_err(|_| TransactionTarget)?;
        while let Some(row) = rows.next().map_err(|_| TransactionTarget)? {
            unsupported.insert(
                row.get::<_, String>(0)
                    .map_err(|_| TransactionTarget)?
                    .to_ascii_lowercase(),
            );
        }
        if let Some(index) = items
            .iter()
            .position(|item| unsupported.contains(&item.dml.table.to_ascii_lowercase()))
        {
            report.index = Some(index);
            return Err(TransactionTarget);
        }
        report.phase = "prepare";
        let mut statements = Vec::with_capacity(items.len());
        for (i, item) in items.iter().enumerate() {
            report.index = Some(i);
            check()?;
            statements.push(prepare_sqlite(db, &item.dml.plan.sql, item.params.len())?);
        }
        report.execute(items, statements, check, |mut stmt, params| {
            let affected = stmt
                .execute(rusqlite::params_from_iter(params.iter().map(sqlite_value)))
                .map_err(|_| WriteFailed)?;
            Ok((affected as u64, 0))
        })
    })();
    // 取消不能同时阻断清理。SQLite 的约束错误或中断也可能已自动回滚。
    let _ = db.progress_handler(0, None::<fn() -> bool>);
    let error = match result {
        Ok(()) => match db.execute_batch("COMMIT") {
            Ok(()) if db.is_autocommit() => return Ok(()),
            Err(_) if !db.is_autocommit() => WriteFailed,
            _ => return Err(OutcomeUnknown),
        },
        Err(error) => error,
    };
    if !db.is_autocommit() && (db.execute_batch("ROLLBACK").is_err() || !db.is_autocommit()) {
        report.phase = "rollback";
        return Err(OutcomeUnknown);
    }
    Err(error)
}

// query_drop/exec_drop 会忽略额外结果的错误。事务控制和 DML 都只能收到一个 OK。
fn ack<P: mysql::prelude::Protocol>(
    mut result: mysql::QueryResult<'_, '_, '_, P>,
) -> Result<(u64, u16), Problem> {
    let counts = (result.affected_rows(), result.warnings());
    if !result.columns().as_ref().is_empty() || result.next().is_some() || result.iter().is_some() {
        return Err(OutcomeUnknown);
    }
    Ok(counts)
}

fn in_transaction(conn: &mysql::Conn) -> bool {
    conn.last_status_flags()
        .is_some_and(|s| s.contains(StatusFlags::SERVER_STATUS_IN_TRANS))
}

fn mysql_batch(
    server: &mut Server,
    database: &str,
    items: &[TransactionItem<'_>],
    check: &impl Fn() -> Result<(), Problem>,
    report: &mut Report,
) -> Result<(), Problem> {
    let conn = &mut server.conn;
    ack(conn
        .query_iter("START TRANSACTION")
        .map_err(|_| WriteFailed)?)
    .map_err(|_| WriteFailed)?;
    let result = (|| {
        report.phase = "target";
        if !in_transaction(conn) {
            return Err(TransactionTarget);
        }
        // PREPARE 的元数据锁不会跨语句保留。先在同一事务中访问全部目标，之后才读取元数据。
        let mut targets = HashSet::new();
        for (i, item) in items.iter().enumerate() {
            report.index = Some(i);
            if targets.insert(item.dml.table) {
                check()?;
                let sql = format!("SELECT 1 FROM {} LIMIT 0", ident(item.dml.table));
                let mut result = conn.query_iter(sql).map_err(|_| TransactionTarget)?;
                if result.next().is_some() || result.iter().is_some() {
                    return Err(TransactionTarget);
                }
            }
        }
        report.index = None;
        // 没有 TRIGGER 权限时，空的 TRIGGERS 不足以证明没有触发器。
        if !schema_grant(conn, database, "TRIGGER").unwrap_or(false) {
            return Err(TransactionTarget);
        }
        for (i, item) in items.iter().enumerate() {
            report.index = Some(i);
            if !targets.remove(item.dml.table) {
                continue;
            }
            check()?;
            let mut rows = conn.exec_iter("SELECT TABLE_NAME FROM information_schema.TABLES t WHERE TABLE_SCHEMA=DATABASE() \
                AND TABLE_NAME=? AND TABLE_TYPE='BASE TABLE' AND ENGINE='InnoDB' \
                AND NOT EXISTS (SELECT 1 FROM information_schema.TRIGGERS WHERE EVENT_OBJECT_SCHEMA=DATABASE() \
                AND EVENT_OBJECT_TABLE=t.TABLE_NAME)", (item.dml.table,)).map_err(|_| TransactionTarget)?;
            let name = rows
                .next()
                .and_then(Result::ok)
                .and_then(|row| mysql::from_row_opt::<String>(row).ok());
            if name.as_deref() != Some(item.dml.table)
                || rows.next().is_some()
                || rows.iter().is_some()
            {
                return Err(TransactionTarget);
            }
        }
        if !in_transaction(conn) {
            return Err(TransactionTarget);
        }
        report.phase = "prepare";
        let mut statements = Vec::with_capacity(items.len());
        for (i, item) in items.iter().enumerate() {
            report.index = Some(i);
            check()?;
            statements.push(prepare_mysql(conn, &item.dml.plan.sql, item.params.len())?);
        }
        report.execute(items, statements, check, |stmt, params| {
            let values: Vec<_> = params.iter().map(mysql_value).collect();
            let counts = ack(conn.exec_iter(stmt, values).map_err(mysql_failure)?)?;
            if !in_transaction(conn) {
                return Err(OutcomeUnknown);
            }
            Ok(counts)
        })
    })();
    match result {
        Ok(()) => {
            ack(conn
                .query_iter("COMMIT AND NO CHAIN NO RELEASE")
                .map_err(|_| OutcomeUnknown)?)?;
            if !server.autocommit_idle() {
                return Err(OutcomeUnknown);
            }
            Ok(())
        }
        Err(error) => {
            let rollback = conn
                .query_iter("ROLLBACK AND NO CHAIN NO RELEASE")
                .map_err(mysql_failure)
                .and_then(ack);
            if rollback.is_err() || !server.autocommit_idle() {
                report.phase = "rollback";
                return Err(OutcomeUnknown);
            }
            Err(error)
        }
    }
}
