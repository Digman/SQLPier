//! 固定的 MySQL 运维入口。调用方只传进程号，不接受 SQL 片段、主机或连接凭据。
use super::*;
use crate::mcp::Problem;
use serde_json::json;

/// 进程号可能复用；同一线程也可能已经在运行下一条语句。
#[derive(PartialEq, Eq)]
pub(crate) struct Statement {
    server: Identity,
    marker: uuid::Uuid,
    thread: u64,
    event: u64,
    pub user: String,
    pub database: Option<String>,
}

impl Link {
    /// 仅使用一次性只读连接，连默认库也不切换。不读取 SQL 正文或客户端地址。
    pub(crate) fn mcp_report(
        &mut self,
        job: &Job,
        processes: bool,
        limit: usize,
        offset: usize,
    ) -> Result<serde_json::Value> {
        ensure!(self.usage == LinkUse::Mcp, "Invalid report link");
        self.catalog(job, |conn, _| {
            let (sql, columns) = if processes {
                let sql = format!(
                    "SELECT ID, USER, DB, COMMAND, TIME, STATE FROM information_schema.PROCESSLIST \
                     WHERE ID<>CONNECTION_ID() ORDER BY ID LIMIT {} OFFSET {offset}",
                    limit + 1
                );
                (sql, ["ID", "USER", "DB", "COMMAND", "TIME", "STATE"])
            } else {
                let sql = "SELECT VERSION(), @@version_comment, @@character_set_server, \
                           @@collation_server, @@max_connections, @@read_only";
                (
                    sql.to_owned(),
                    [
                        "version",
                        "version_comment",
                        "character_set_server",
                        "collation_server",
                        "max_connections",
                        "read_only",
                    ],
                )
            };
            let mut rows = Vec::new();
            let mut size = 0;
            for row in conn.query_iter(sql)? {
                let row = row?;
                ensure!(
                    !job.cancel.load(Ordering::Acquire)
                        && row.len() == columns.len()
                        && rows.len() <= limit,
                    "Invalid report"
                );
                let values = row
                    .unwrap()
                    .into_iter()
                    .map(|v| match v {
                        Value::NULL => Ok(None),
                        Value::Bytes(bytes) => Ok(Some(String::from_utf8(bytes)?)),
                        _ => bail!("Invalid report field"),
                    })
                    .collect::<Result<Vec<_>>>()?;
                size += serde_json::to_vec(&values)?.len();
                ensure!(size <= 4 << 20, "Report too large");
                rows.push(values);
            }
            ensure!(processes || rows.len() == 1, "Missing server version");
            Ok(json!({"columns":columns,"rows":rows}))
        })
    }

    /// 预览时只在专用控制会话中设置随机标记，确认时只校验、不重建。
    /// 身份复核和按进程号 KILL 之间仍有数据库协议本身的非原子窗口。
    pub(crate) fn current_statement(
        &mut self,
        job: &Job,
        id: u32,
        prior: Option<&Statement>,
    ) -> Result<Statement> {
        ensure!(
            self.usage == LinkUse::Mcp && id != 0,
            "Invalid control link"
        );
        // 不登记跨连接取消：若控制会话已经丢失，旧线程号也可能被复用。
        // 只做本地取消，专用连接的身份读取和提交均使用短超时。
        if prior.is_none() {
            let socket = self.mcp_socket().context("Missing control socket")?;
            socket.set_read_timeout(Some(CONTROL_TIMEOUT))?;
            socket.set_write_timeout(Some(CONTROL_TIMEOUT))?;
        }
        let Backend::My(control) = &mut self.backend else {
            bail!("Invalid control engine");
        };
        ensure!(
            control.profile_read_only && control.conn.connection_id() != id,
            "Invalid control connection"
        );
        let server = control
            .identity
            .verified()
            .context("Missing server identity")?
            .clone();
        ensure!(!job.cancel.load(Ordering::Acquire), "Cancelled");
        control.prepare_mode(true)?;
        let conn = &mut control.conn;
        let marker = match prior {
            Some(old) => old.marker,
            None => {
                let marker = uuid::Uuid::new_v4();
                conn.query_drop(format!("SET @sqlpier_mcp_control='{}'", marker.simple()))?;
                marker
            }
        };
        ensure!(!job.cancel.load(Ordering::Acquire), "Cancelled");
        // performance_schema 的读权限与 PROCESS 可见性不同，两次都只接受交集。
        let sql = format!(
            "SELECT t.THREAD_ID,s.EVENT_ID,p.USER,p.DB,@sqlpier_mcp_control,@@hostname,@@port,@@server_id \
             FROM information_schema.PROCESSLIST p \
             JOIN performance_schema.threads t ON t.PROCESSLIST_ID=p.ID \
             JOIN performance_schema.events_statements_current s ON s.THREAD_ID=t.THREAD_ID \
             WHERE p.ID={id} AND p.ID<>CONNECTION_ID() AND s.END_EVENT_ID IS NULL \
             AND p.COMMAND IN ('Query','Execute') AND t.TYPE='FOREGROUND' LIMIT 2"
        );
        type TargetRow = (u64, u64, String, Option<String>, String, String, u16, u64);
        let rows = conn.query_opt::<TargetRow, _>(sql)?;
        ensure!(rows.len() == 1, "Missing statement identity");
        let (thread, event, user, database, observed, host, port, server_id) =
            rows.into_iter().next().unwrap()?;
        ensure!(
            observed == marker.simple().to_string()
                && (host, port, server_id) == server
                && thread != 0
                && event != 0
                && !user.is_empty(),
            "Invalid statement identity"
        );
        Ok(Statement {
            server,
            marker,
            thread,
            event,
            user,
            database,
        })
    }

    /// 调用方必须在同一连接上刚刚核对语句身份及授权。收到 OK 仅表示服务器接受请求。
    /// 不把控制请求登记为待取消查询；断连后不能再发第二次 KILL。
    pub(crate) fn kill_statement(&mut self, id: u32) -> Result<(), Problem> {
        let Backend::My(server) = &mut self.backend else {
            return Err(Problem::Unsupported);
        };
        if self.usage != LinkUse::Mcp
            || !server.forced_read_only
            || id == 0
            || id == server.conn.connection_id()
        {
            return Err(Problem::OperationDenied);
        }
        server
            .conn
            .query_drop(format!("KILL QUERY {id}"))
            .map_err(|e| match e {
                mysql::Error::MySqlError(_) => Problem::OperationFailed,
                _ => Problem::OperationUnknown,
            })
    }
}
