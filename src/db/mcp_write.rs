//! 每次写入（含整笔事务）独占一条连接。写入不走查询池，也不把数据库错误或绑定值返回给客户端。
use super::{Backend, Job, Link, LinkUse};
use crate::{mcp::Problem, policy::WritePlan};
use mysql::prelude::Queryable;
use serde_json::Value;

// 参数类型和安全数值范围已由 MCP 工具校验，读写共用驱动原生绑定。
pub(super) fn sqlite_value(v: &Value) -> rusqlite::types::Value {
    use rusqlite::types::Value as Sql;
    match v {
        Value::Null => Sql::Null,
        Value::Bool(b) => Sql::Integer(i64::from(*b)),
        Value::String(s) => Sql::Text(s.clone()),
        Value::Number(n) => n
            .as_i64()
            .map(Sql::Integer)
            .unwrap_or_else(|| Sql::Real(n.as_f64().unwrap())),
        _ => unreachable!(),
    }
}

pub(super) fn mysql_value(v: &Value) -> mysql::Value {
    use mysql::Value as Sql;
    match v {
        Value::Null => Sql::NULL,
        Value::Bool(b) => Sql::Int(i64::from(*b)),
        Value::String(s) => s.as_str().into(),
        Value::Number(n) => n
            .as_i64()
            .map(Sql::Int)
            .unwrap_or_else(|| Sql::Double(n.as_f64().unwrap())),
        _ => unreachable!(),
    }
}

pub(super) fn prepare_sqlite<'a>(
    db: &'a rusqlite::Connection,
    sql: &str,
    count: usize,
) -> Result<rusqlite::Statement<'a>, Problem> {
    let stmt = db
        .prepare(sql)
        .map_err(|err| match err.sqlite_error_code() {
            Some(rusqlite::ErrorCode::AuthorizationForStatementDenied) => Problem::WriteRejected,
            _ => Problem::WriteFailed,
        })?;
    if stmt.readonly() || stmt.column_count() != 0 {
        return Err(Problem::WriteRejected);
    }
    if stmt.parameter_count() != count {
        return Err(Problem::Arguments);
    }
    Ok(stmt)
}

pub(super) fn prepare_mysql(
    conn: &mut mysql::Conn,
    sql: &str,
    count: usize,
) -> Result<mysql::Statement, Problem> {
    let stmt = conn.prep(sql).map_err(|_| Problem::WriteFailed)?;
    if stmt.num_columns() != 0 {
        return Err(Problem::WriteRejected);
    }
    if usize::from(stmt.num_params()) != count {
        return Err(Problem::Arguments);
    }
    Ok(stmt)
}

pub(super) fn mysql_failure(e: mysql::Error) -> Problem {
    match e {
        mysql::Error::MySqlError(_) => Problem::WriteFailed,
        _ => Problem::OutcomeUnknown,
    }
}

impl Link {
    /// 返回数据库报告的直接影响行数和警告数。MySQL DDL 可能隐式提交，非事务表也不能保证回滚。
    /// 即使没有参数也先预处理：一条语句只能有一次执行，不回退到多语句文本协议。
    pub(crate) fn execute_write(
        &mut self,
        plan: &WritePlan<'_>,
        params: &[Value],
        job: &Job,
        check: impl Fn() -> Result<(), Problem>,
    ) -> Result<(u64, u16), Problem> {
        use Problem::{OutcomeUnknown, WriteDenied, WriteFailed};
        if self.usage != LinkUse::McpWrite {
            return Err(WriteDenied);
        }
        check()?;
        match &mut self.backend {
            Backend::Sample(db) => {
                let cancel = job.cancel.clone();
                db.progress_handler(
                    1000,
                    Some(move || cancel.load(std::sync::atomic::Ordering::Acquire)),
                )
                .map_err(|_| WriteFailed)?;
                let tx = db.transaction().map_err(|_| WriteFailed)?;
                let affected = {
                    let mut stmt = prepare_sqlite(&tx, &plan.sql, params.len())?;
                    check()?;
                    stmt.execute(rusqlite::params_from_iter(params.iter().map(sqlite_value)))
                        .map_err(|_| WriteFailed)?
                };
                check()?;
                tx.commit().map_err(|_| OutcomeUnknown)?;
                Ok((affected as u64, 0))
            }
            Backend::My(server) => {
                let _active = job.activate(server);
                let stmt = prepare_mysql(&mut server.conn, &plan.sql, params.len())?;
                let values: Vec<_> = params.iter().map(mysql_value).collect();
                if plan.ddl {
                    check()?;
                    server.conn.exec_drop(stmt, values).map_err(mysql_failure)?;
                    return Ok((server.conn.affected_rows(), server.conn.warnings()));
                }
                let mut tx = server
                    .conn
                    .start_transaction(mysql::TxOpts::default())
                    .map_err(|_| WriteFailed)?;
                check()?;
                tx.exec_drop(stmt, values).map_err(mysql_failure)?;
                let counts = (tx.affected_rows(), tx.warnings());
                // 非事务表可能已经生效，撤权时即使请求了回滚也不声称一定没写入。
                check().map_err(|_| OutcomeUnknown)?;
                tx.commit().map_err(|_| OutcomeUnknown)?;
                Ok(counts)
            }
        }
    }
}
