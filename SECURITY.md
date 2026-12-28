# 数据与隐私 / Data and privacy

- 新建普通连接默认允许读写。连接远程服务器时请启用证书验证或已配置的 SSH 隧道。新选生产环境时默认勾选只读；取消勾选后可按账号权限写入，环境标识本身不限制写入。新连接默认未向 MCP 授权。开启「允许访问」后默认只读，写入按连接单独授权。建议服务器账号也仅授予实际需要的最小权限。
- `connections.json` 用于编辑和交换当前连接。`connection-state.json` 仅供服务使用，勿复制或提交。密码使用临时内存或可选的 macOS 钥匙串。导出与导入默认不带密码，导出文件仍含服务器、账号和本地路径。只有主动勾选并确认后才会查找本机原始收藏的钥匙串密码。外部 plist 只能用于比对连接，钥匙串地址取自经核对的本机原始收藏。已有连接只允许为唯一匹配、未向 MCP 授权且没有已保存或临时密码的目标补充密码。断开工作区不会清空服务的临时密码。停止服务前请先处理事务并断开全部客户端。
- 收藏、工作区、SQL 文件、导出、截图和剪贴板可能包含敏感内容。分享前检查 SQL 中的字面量、注释、主机、库名和表名。服务报错可能含驱动或服务器返回的原文。
- MCP 需要单独授权。只读和读写模式下，客户端可以读取该账号能访问的数据。「仅看结构」也能看到可能包含业务信息的定义和注释。「结构与样例」按列名启发式检查，无法识别所有敏感值。优先使用专用只读账号与 stdio。请勿将本地管理 socket 或管理 CLI 交给不受信任的工具。修改连接参数会撤销之前的 MCP 授权。只改名称、分组或加载方式会保留授权。文件校验失败时保留有效状态，包括原有授权。需要撤权请在设置中操作。
- MySQL 和 MariaDB 的查询权限允许读取服务器报告的主机名、端口、账号、版本和部分会话设置。这些信息可能暴露内部环境。只向可信客户端授权；不要将一次只读查询的身份结果视为后续独立写入连接的保证。只读检查不展开视图，也不能替代数据库对存储例程和插件的权限控制。
- 「允许写入」对所有接入该服务的 MCP 客户端生效，包含账号可写的现有和未来业务库。默认库和侧栏筛选不是权限边界。用专用账号限制库、表、函数和视图权限。SQLite 仅限 `main`。旧单行授权不自动升级。
- `execute_sql(sql)` 在独立连接上执行一条参数化写入，可修改多行或表结构。普通写入不另弹窗。删除表或索引、清表、删列及无外层 WHERE 的更新和删除需要一次性确认。确认不预测行数：即使带 WHERE 也可能改动全表，触发器、函数或级联可能影响其他数据。只在可信数据库上使用。DDL 和非事务表不能保证回滚，结果未知时禁止自动重试。
- 现有写授权也允许 `execute_sql(statements)`。数组必须整批预览，客户端须展示完整目标、SQL、参数和预期行数，经用户同意才能确认。令牌只证明请求一致，不证明用户同意。仅支持同库普通表的简单增删改，排除触发器和视图。MySQL / MariaDB 还须核实 InnoDB 和触发器可见性。不要仅为通过检查扩大账号权限。同库限制针对直接目标，外键级联仍可能影响其他表或库；回滚不保证恢复自增序号。
- 附加权限默认关闭，按连接授予。`process_list` 会显示账号和库名，不返回主机和 SQL 正文。通用工具拒绝直接读取已识别的进程系统表，但不会展开用户视图。请用最小权限账号限制间接读取、日志和其他监控数据。
- `kill_query` 仅在预览的原控制会话上复核会话标记、服务端身份、进程可见性和活动语句。原会话丢失时拒绝提交，不重连。只对能保持会话绑定的数据库端点授权。复核和 MySQL 按进程号执行 `KILL QUERY` 并非原子操作，目标仍可能在此期间切换语句。
- 导出使用私有 `Exports` 目录，不覆盖文件；按列名遮盖不等于脱敏保证。预览令牌只能核对请求和客户端，不能证明用户同意。只向可信客户端授权，并要求客户端每次先确认。撤权不会撤回已发送的命令或已生成的文件。
- 复制 AI 上下文前检查预览，尤其是标识符与别名。剪贴板可能跨设备同步。来自 AI 的 SQL 草稿需要人工审查，导入不执行。
- MCP 的 MySQL / MariaDB 只读连接按客户端、连接配置、授权版本和数据库隔离。每次查询都访问数据库，不共用编辑器连接或事务。用户查询和执行计划完成后，后台须重置会话、恢复只读模式并核对默认库、实例与事务状态，才能再次使用该连接。重置失败、结果截断或状态不明时关闭连接。采样、精确计数与例程定义读取后也会关闭连接。代理隐藏主机和端口时，只能复用原连接，不能凭服务器编号另开连接终止查询。空闲连接可能保留 SSH 隧道，空闲 60 秒或连接满 5 分钟后不再复用。在 SQLPier 撤权立即禁止复用并请求取消在途任务。直接在数据库服务器更改权限或密码，已登录的会话未必立即感知；需要立即中止时，请同时在服务器端断开相关会话。
- IP 归属地预览默认关闭。仅在设置中手动检查或确认下载时，应用才向 `api.github.com` 请求 ip2region 公开目录或文件。GitHub 能看到请求来源 IP，不会收到待查询的地址、SQL 或结果。首次通过开关安装的固定版本使用内置 SHA-256。手动更新信任官方仓库的 HTTPS 目录，核对两个 Git 对象 ID、文件长度和 XDB 格式；本机保存的 SHA-256 用于检测文件损坏，不是发布者签名，不能防止上游仓库被篡改。查询只使用本地文件和内存缓存，不自动检查或更新。
- 应用无法确认写入结果时，先通过独立查询核实结果。停止请求或断开连接都无法证明已执行的写入回滚。
- 发现安全问题，请通过 [GitHub 私密漏洞报告](https://github.com/Digman/SQLPier/security/advisories/new) 联系维护者。请附上 SQLPier 和 macOS 版本、使用合成数据的复现步骤及脱敏结果。请勿公开凭据、令牌、证书、私钥、连接配置、数据库或未经审查的日志。

## English

IP location previews are off by default. Only manual checks and confirmed downloads in Settings contact `api.github.com` for the public ip2region directory or files. GitHub sees the source IP of the request, not the addresses being looked up, SQL or query results. The initial switch download uses pinned SHA-256 digests. Manual updates trust the official repository over HTTPS and verify both Git blob IDs, sizes and XDB format. The locally stored SHA-256 checksums detect corruption, not a compromised upstream repository; they are not publisher signatures. Lookups use only local data and an in-memory cache. No automatic checks or updates run.

Only edit `connections.json`. Keep the service-owned `connection-state.json` private. Exports contain private endpoint information and paths but exclude passwords and grants. Keychain transfer requires explicit opt-in and confirmation. Exported plists can match endpoints. Only verified original favorites on this Mac supply Keychain addresses. Password-only updates require a unique match with no MCP access and no saved or temporary password. New connections have no MCP access by default. Endpoint changes revoke access. Invalid edits leave the last valid settings and grants active. Use Settings to revoke access immediately.

New ordinary profiles allow writes and start with TLS disabled. Use a verified transport and least-privilege database accounts. Production defaults to read-only. Clearing Read only permits writes within the account’s privileges. Turning on **Allow access** grants read-only access by default. Read and write modes expose databases the account can read. Schema access can reveal sensitive definitions or comments. Limited sampling relies on column names and cannot detect all private values. Keep management RPC private. Review saved queries, exported workspaces, clipboard contents and driver errors for sensitive data. Always verify the outcome of an interrupted write before attempting it again.

MySQL and MariaDB query access can reveal hostnames, ports, accounts, versions and selected session settings. These may expose internal infrastructure. Authorize only trusted clients. A read does not establish the identity of a separate write connection. Read checks do not expand views or replace database controls on routines and plugins.

**Allow writes** applies to all clients and all current and future business databases the account can write to, including hidden ones. The default database and sidebar filters do not limit access. Use dedicated accounts to restrict databases, tables, functions and views. SQLite is limited to `main`. Single-row grants do not upgrade to SQL writes.

`execute_sql(sql)` runs one prepared statement on a dedicated connection and can change multiple rows or table definitions. Ordinary writes do not open another dialog. Dropping tables or indexes, truncating tables, dropping columns, and updates or deletes without an outer WHERE require one-use confirmation. A predicate does not bound the row count. Triggers, functions and cascades can affect additional data. Use trusted databases only. DDL and nontransactional changes may not roll back. Never retry an uncertain outcome automatically.

Existing write grants also permit `execute_sql(statements)`. Each array requires a preview and one approval for the exact target, ordered SQL, values and row-count expectations. A token proves request consistency, not user consent. Only simple writes to ordinary same-database tables without triggers are eligible. MySQL and MariaDB require verified InnoDB targets and trigger visibility. Do not broaden grants merely to pass this check. The restriction covers direct targets: foreign-key cascades may still affect other tables or databases. Rollback does not guarantee gapless auto-increment values.

Extra permissions default to off per connection. `process_list` shows accounts and database names, not hosts or SQL text. General tools block direct reads of recognized process tables but do not expand user views. Use least-privilege accounts to restrict indirect access, logs and other monitoring data.

`kill_query` rechecks the session marker, server identity, visibility and active statement on the original control session only. Losing that session invalidates the preview; the service does not reconnect. Grant access only on endpoints that preserve session affinity. Verification and MySQL’s process-ID-based `KILL QUERY` are not atomic: the target could start a different statement between them.

Exports cannot replace files and stay in the private `Exports` directory. Column-name masking does not guarantee privacy. A preview handle verifies the request and client, not human consent. Grant access only to trusted clients and require approval per operation. Revocation cannot undo sent commands or remove exported files.

Check the context preview for names and aliases before copying. The clipboard may sync across devices. Treat AI drafts as untrusted SQL. Importing a draft does not execute it.

Read-only MySQL and MariaDB connections are private to each MCP client, profile, authorization revision and database. Each query reaches the database. Desktop sessions and transactions stay separate. Reuse after a user query or plan requires a successful reset, restored read-only mode and verification of the database, server and transaction status. Failed resets, clipped results and uncertain session state close the connection. Sampling, exact counts and routine definitions also close it after use. When a proxy hides the host and port, reuse is limited to the original socket. A server ID alone cannot authorize cancellation over another connection. Idle connections can retain SSH tunnels. Reuse stops after 60 seconds idle or five minutes of connection age. Revoking access in SQLPier immediately blocks reuse and requests cancellation of ongoing work. Server-side grant or password changes may not affect existing sessions immediately. Disconnect those sessions on the server if an immediate cutoff is required.

[Report a vulnerability privately on GitHub](https://github.com/Digman/SQLPier/security/advisories/new). Include the SQLPier and macOS versions, steps to reproduce with synthetic data and redacted results. Keep credentials, connection files, databases and private logs out of reports and public issues.
