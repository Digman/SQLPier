//! 一条 SQL 独占一条连接。写入不走查询池，也不把数据库错误或绑定值返回给客户端。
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
        use Problem::{Arguments, OutcomeUnknown, WriteDenied, WriteFailed, WriteRejected};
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
                    let mut stmt =
                        tx.prepare(&plan.sql)
                            .map_err(|err| match err.sqlite_error_code() {
                                Some(rusqlite::ErrorCode::AuthorizationForStatementDenied) => {
                                    WriteRejected
                                }
                                _ => WriteFailed,
                            })?;
                    if stmt.readonly() || stmt.column_count() != 0 {
                        return Err(WriteRejected);
                    }
                    if stmt.parameter_count() != params.len() {
                        return Err(Arguments);
                    }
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
                let stmt = server
                    .conn
                    .prep(plan.sql.as_ref())
                    .map_err(|_| WriteFailed)?;
                if stmt.num_columns() != 0 {
                    return Err(WriteRejected);
                }
                if usize::from(stmt.num_params()) != params.len() {
                    return Err(Arguments);
                }
                let values: Vec<_> = params.iter().map(mysql_value).collect();
                let failure = |e| match e {
                    mysql::Error::MySqlError(_) => WriteFailed,
                    _ => OutcomeUnknown,
                };
                if plan.ddl {
                    check()?;
                    server.conn.exec_drop(stmt, values).map_err(failure)?;
                    return Ok((server.conn.affected_rows(), server.conn.warnings()));
                }
                let mut tx = server
                    .conn
                    .start_transaction(mysql::TxOpts::default())
                    .map_err(|_| WriteFailed)?;
                check()?;
                tx.exec_drop(stmt, values).map_err(failure)?;
                let counts = (tx.affected_rows(), tx.warnings());
                // 非事务表可能已经生效，撤权时即使请求了回滚也不声称一定没写入。
                check().map_err(|_| OutcomeUnknown)?;
                tx.commit().map_err(|_| OutcomeUnknown)?;
                Ok(counts)
            }
        }
    }
}
