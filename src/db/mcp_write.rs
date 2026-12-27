//! 仅对一个已授权库执行一条参数化 DML。每次独占新连接，主键核对和写入在同一事务内。
use super::{Backend, Job, Link, LinkUse, ident};
use mysql::prelude::Queryable;
use serde_json::{Map, Value};
use std::sync::atomic::Ordering;

#[derive(Debug, PartialEq)]
pub(crate) enum WriteError {
    Target,
    Key,
    Revoked,
    Failed,
    Warning,
    Unknown,
}

type Fields = Map<String, Value>;
pub(crate) struct RowChange<'a> {
    pub database: &'a str,
    table: &'a str,
    values: Option<&'a Fields>,
    key: Option<&'a Fields>,
}

impl<'a> RowChange<'a> {
    /// 请求的名称、类型和非空对象已由工具目录校验。三种操作各有唯一的参数组合。
    pub(crate) fn parse(args: &'a Value) -> Option<Self> {
        let values = args["values"].as_object();
        let key = args["primaryKey"].as_object();
        match (args["operation"].as_str()?, values, key) {
            ("insert", Some(_), None)
            | ("update", Some(_), Some(_))
            | ("delete", None, Some(_)) => {}
            _ => return None,
        }
        Some(Self {
            database: args["database"].as_str()?,
            table: args["table"].as_str()?,
            values,
            key,
        })
    }

    fn target(&self) -> String {
        format!("{}.{}", ident(self.database), ident(self.table))
    }

    fn validate_key(&self, columns: &[String]) -> Result<(), WriteError> {
        if let Some(key) = self.key
            && (key.len() != columns.len() || columns.iter().any(|c| !key.contains_key(c)))
        {
            return Err(WriteError::Key);
        }
        Ok(())
    }

    fn statement(&self, sqlite: bool) -> String {
        let table = self.target();
        let abort = if sqlite { " OR ABORT" } else { "" };
        let pairs = |fields: &Fields, sep: &str| {
            fields
                .keys()
                .map(|k| format!("{}=?", ident(k)))
                .collect::<Vec<_>>()
                .join(sep)
        };
        match (self.values, self.key) {
            (Some(values), None) => {
                let names = values
                    .keys()
                    .map(|name| ident(name))
                    .collect::<Vec<_>>()
                    .join(",");
                let params = vec!["?"; values.len()].join(",");
                format!("INSERT{abort} INTO {table} ({names}) VALUES ({params})")
            }
            (Some(values), Some(key)) => format!(
                "UPDATE{abort} {table} SET {} WHERE {}",
                pairs(values, ","),
                pairs(key, " AND ")
            ),
            (None, Some(key)) => format!("DELETE FROM {table} WHERE {}", pairs(key, " AND ")),
            _ => unreachable!(),
        }
    }

    fn params(&self) -> impl Iterator<Item = &Value> {
        [self.values, self.key]
            .into_iter()
            .flatten()
            .flat_map(Fields::values)
    }
}

pub(super) fn sqlite_value(v: &Value) -> rusqlite::types::Value {
    use rusqlite::types::Value as Sql;
    match v {
        Value::Null => Sql::Null,
        Value::Bool(b) => Sql::Integer(i64::from(*b)),
        Value::String(s) => Sql::Text(s.clone()),
        Value::Number(n) => Sql::Integer(n.as_i64().unwrap()),
        _ => unreachable!(),
    }
}

pub(super) fn mysql_value(v: &Value) -> mysql::Value {
    match v {
        Value::Null => mysql::Value::NULL,
        Value::Bool(b) => u8::from(*b).to_string().into(),
        Value::String(s) => s.as_str().into(),
        Value::Number(n) => n.to_string().into(),
        _ => unreachable!(),
    }
}

impl Link {
    /// 发送提交前再次核对授权。提交回执丢失时只能由调用方回读，不能重放语句。
    pub(crate) fn write_row(
        &mut self,
        change: &RowChange<'_>,
        job: &Job,
        authorized: impl Fn() -> bool,
    ) -> Result<u64, WriteError> {
        use WriteError::*;
        let check = || {
            if !job.cancel.load(Ordering::Acquire) && authorized() {
                Ok(())
            } else {
                Err(Revoked)
            }
        };
        if self.usage != LinkUse::McpWrite {
            return Err(Target);
        }
        check()?;
        match &mut self.backend {
            Backend::Sample(db) => {
                if change.database != "main"
                    || change.table.to_ascii_lowercase().starts_with("sqlite_")
                {
                    return Err(Target);
                }
                let cancel = job.cancel.clone();
                db.progress_handler(1000, Some(move || cancel.load(Ordering::Acquire)))
                    .map_err(|_| Failed)?;
                let tx = db
                    .transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
                    .map_err(|_| Failed)?;
                let table = ident(change.table);
                let kind: String = tx
                    .query_row(&format!("PRAGMA main.table_list({table})"), [], |r| {
                        r.get(2)
                    })
                    .map_err(|_| Target)?;
                if kind != "table" {
                    return Err(Target);
                }
                if change.key.is_some() {
                    let mut info = tx
                        .prepare(&format!("PRAGMA main.table_xinfo({table})"))
                        .map_err(|_| Target)?;
                    let mut rows = info.query([]).map_err(|_| Failed)?;
                    let mut key = Vec::new();
                    while let Some(row) = rows.next().map_err(|_| Failed)? {
                        if row.get::<_, i64>(5).map_err(|_| Failed)? > 0 {
                            key.push(row.get(1).map_err(|_| Failed)?);
                        }
                    }
                    change.validate_key(&key)?;
                }
                check()?;
                let values = rusqlite::params_from_iter(change.params().map(sqlite_value));
                let affected = tx
                    .execute(&change.statement(true), values)
                    .map_err(|_| Failed)?;
                if affected > 1 {
                    return Err(Key);
                }
                check()?;
                tx.commit().map_err(|_| Unknown)?;
                Ok(affected as u64)
            }
            Backend::My(server) => {
                let _active = job.activate(server);
                let mut tx = server
                    .conn
                    .start_transaction(mysql::TxOpts::default())
                    .map_err(|_| Failed)?;
                // 保持目标表的元数据锁至事务结束。非事务表和视图不能保证失败回滚。
                tx.query_drop(format!("SELECT 1 FROM {} LIMIT 0", change.target()))
                    .map_err(|_| Target)?;
                let columns:Vec<(String,Option<String>)> = tx.exec(
                    "SELECT e.TRANSACTIONS,k.COLUMN_NAME FROM information_schema.TABLES t \
                     JOIN information_schema.ENGINES e ON t.ENGINE=e.ENGINE \
                     LEFT JOIN information_schema.KEY_COLUMN_USAGE k ON BINARY k.TABLE_SCHEMA=BINARY t.TABLE_SCHEMA \
                      AND BINARY k.TABLE_NAME=BINARY t.TABLE_NAME AND k.CONSTRAINT_NAME='PRIMARY' \
                     WHERE BINARY t.TABLE_SCHEMA=BINARY ? AND BINARY t.TABLE_NAME=BINARY ? \
                      AND t.TABLE_TYPE='BASE TABLE' ORDER BY k.ORDINAL_POSITION",
                    (change.database,change.table)).map_err(|_|Target)?;
                if columns.is_empty() || columns.iter().any(|(flag, _)| flag != "YES") {
                    return Err(Target);
                }
                let key: Vec<_> = columns.into_iter().filter_map(|(_, name)| name).collect();
                change.validate_key(&key)?;
                let params: Vec<_> = change.params().map(mysql_value).collect();
                check()?;
                tx.exec_drop(change.statement(false), params).map_err(|e| {
                    if matches!(e, mysql::Error::MySqlError(_)) {
                        Failed
                    } else {
                        Unknown
                    }
                })?;
                let affected = tx.affected_rows();
                if tx.warnings() != 0 {
                    return Err(Warning);
                }
                if affected > 1 {
                    return Err(Key);
                }
                check()?;
                tx.commit().map_err(|_| Unknown)?;
                Ok(affected)
            }
        }
    }
}
