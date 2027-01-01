# SQLPier 本地协议与 MCP / Local protocol & MCP

本文对应当前源码，应用与后台二进制成对分发。命令 `sqlpier ping` 返回 version 与 pid。主应用调用同一包的 `Contents/Helpers/sqlpier`。服务默认在 `~/Library/Application Support/SQLPier/Library` 维护私有套接字、连接文件与私有状态，可用绝对路径 SQLPIER_HOME 隔离测试，目录必须归当前用户且仅所有者可访问。

桌面 MySQL 还可在 `confirmed=false` 下执行完整单条 `SHOW PROCESSLIST`、`SHOW FULL PROCESSLIST`、`SHOW [GLOBAL|SESSION] STATUS [LIKE <字符串>]`、`SHOW [GLOBAL|SESSION] VARIABLES [LIKE <字符串>]`、`SHOW TABLE STATUS [FROM|IN 库] [LIKE <字符串>]` 或 `SHOW CREATE {DATABASE 或 SCHEMA} [IF NOT EXISTS] 库`。过滤条件只接受单个字面量。可见线程和 SQL 文本由数据库账号权限决定。MCP 的 `run_query` 和 `start_query` 不接收这些命令。读取进程列表可能包含其他会话的 SQL，请留意结果复制与导出的范围。

桌面 MySQL 的对象查看器可以只读执行 `SHOW CREATE PROCEDURE`、`SHOW CREATE FUNCTION`、`SHOW CREATE TRIGGER`、`SHOW CREATE EVENT`。每次只接收一条语句，目标必须是分别以反引号引用的库名和对象名。数据库账号仍需具备查看定义的权限。MCP 的 `run_query` 和 `start_query` 继续禁止这些命令。

桌面 SQLite 只读查询可通过 `pragma_table_xinfo` 和 `pragma_index_xinfo` 表值函数读取生成列及索引组成。常规只读请求仍限制多语句、限定函数和直接 PRAGMA。独立的桌面管理报告见下文。普通 MCP 查询与桌面只读编辑器共用按方言分类的内置函数和环境变量规则。MCP 另行限制进程信息和管理语句。

## 命令行本地通道

[命令行用法](CLI.md)描述公开的输入、输出和退出状态。下列报文只用于配套的命令行客户端与本机服务通信。服务不支持对应版本时停止，不降级重发。原 `query ID`、`list` 和连接文件管理命令保留原协议。

### 本机工作区

`workspaceOpen` 和 `cli.2.open` 共用收藏检查，`cli.2.open` 传 `id`、`revision` 和 `viewRevision`。服务绑定本机收藏及原有读写属性，返回 `workspace` 和原收藏的三个标识字段。独占套接字的 EOF 回收工作区、任务和会话，包括示例库。不会使用已有桌面标签的物理连接。

交互终端使用 `cli.2.start`，传工作区句柄 `id`、`revision`、`database`、`session`、`lease`、`sql`，编辑器执行还带 `confirmed` 和 `requestID`。后台按收藏权限和请求类型执行单条 SQL，拒绝附加管理或表数据选项。通过 `page`、`cancel` 和 `release` 读取、取消和回收。切换前验证候选连接，租约失效不能自动重连。读取失败不重发原 SQL。交互会话拒绝在未结束的事务中执行 `USE`。交互 SQL 错误后，只有原连接重新核实的事务状态才能作为 `transactionActive` 返回。SQLite 直接读取自动提交状态，MySQL 和 MariaDB 通过无行诊断读取当前连接的协议状态。无法核实时标记 `sessionLost`。

### 本机命令通道

私有套接字握手时发送当前客户端的构建号，例如 `{"op":"cli.2.channel","build":37}`，响应的 `data` 包含 `cli:2` 和服务身份（`pid`、`instance`、`mode`、`desktopOwner`、`version`、`build`、`lifecycleProtocol`）。构建号不匹配时只返回身份，不接收业务帧。客户端不传调用者身份、授权、租约或任意管理 RPC。确认身份由服务逐通道产生。交互工作区和单次命令在审计中均记作 `cli`。交互会话的审计短标识由服务在创建工作区时独立生成，不能用作工作区或会话句柄。业务帧示例如下。

```json
{"seq":1,"request":{"action":"list_tables","args":{"connection":"demo","database":"main","limit":10}}}
```

- 帧是换行分隔的 UTF-8 JSON，序号 `seq` 从 1 严格递增。外层返回匹配序号、`ok`、`data` 或 `error`，业务拒绝在 `data` 中返回 `code` 和 `message`。与桌面共用 12 个长连接名额，命令通道空闲超时 65 秒。
- [命令速查](CLI.md#命令速查)列明业务操作。连接管理使用本机收藏服务。数据库操作复用参数、驱动、分页和事务实现。MCP 共享、权限级别、附加操作授权和撤权只对 MCP 生效。命令行不会取得 MCP 客户端或桌面标签的任务。
- 普通同步读（`read`）只允许原通道取页、停止和查看任务历史，断开时回收。取页时检查列、源截断、总量及偏移。
- 通道关闭不改变任务和预览的归属。服务可为后续本机命令保留 MySQL / MariaDB 的合格只读连接。按本机来源、收藏、技术版本和目标库隔离，借出、归还时复核凭据。自定义查询和执行计划在再次借出前必须重置并核对目标。固定读取沿用现有复用分类。空闲约 60 秒用原套接字发 `COM_PING`，心跳不延长 300 秒的连接寿命。失效即关闭，不重放 SQL。MCP 单独按客户端和授权版本隔离，仍在空闲 60 秒后回收。
- CLI 已完成的查询页保留 `elapsedMs`，包括 `compact` 页。交互结果沿用桌面 `page.ms`，在 CLI 输出时统一为 `elapsedMs`。单次查询和交互执行计至后台任务完成，批次结果计各语句用时。分页、格式化和终端输出不重新计时。
- 显式后台、分页和批读（`start_query`、`run_query`）会保留任务，发起命令退出后仍可用。同一本机用户在同一私有服务上指定原收藏，可从后续 CLI 通道执行 `get`、`cancel` 和 `history`。其他收藏、MCP 和桌面查询会话不能接管这些任务。过期、目标变化或服务重启后不能续读。
- `execute_sql` 在 CLI 中接受显式选库的 `sql` 或 `statements`。单条与批次、`kill_query` 和 `export_results` 均先预览。60 秒内在同一通道提交原请求和一次性 `confirmation`。更改 MCP 授权不废止 CLI 预览。断开、换密、技术及显示版本变化会使确认失效。回执丢失或冲突时报告结果未知，不自动重试。已核实成功但标准输出失败时，尝试通过标准错误保留回执。

确认帧被拒绝时，只有序号匹配、明确 `ok=false`、`code=busy` 且无冲突业务数据的调度拒绝才按 `not_started` 处理。序号不匹配、回执冲突或通信中断仍按 `unknown` 处理，两者均不自动重发。

## 桌面本地通道

后台在 `ping` 中声明 `desktopProtocol:1`。本版桌面发起 SQL 的线协议名称为 `desktop.1.start`、`desktop.1.query` 和 `desktop.1.schemaRead`，下表用不带前缀的操作名表示。协议 1 要求逻辑分页、带类型的终态和切库回执。后台不能识别操作时，在执行前拒绝，桌面提示更新或重启后台，不退回无版本操作重试。无需为每次执行额外发送 `ping`。命令行和旧客户端仍能使用原有操作名。状态、停止和查询回执等管理操作保持原名。

桌面客户端可以复用同一用户的私有套接字。首次连接先发一行 `{"op":"desktopChannel"}`，只在收到 `{"ok":true,"data":{"channel":1}}` 后发送业务请求。每条通道的 `seq` 从 1 开始递增。请求是 `{"seq":1,"request":{"op":"ping"}}`，响应在原有对象顶层回显同一 `seq`。每条通道同时处理一个请求，多个窗口可借用不同通道。乱序、重复编号或不完整响应会使该通道作废。

桌面保留最多 4 条空闲通道，超过 30 秒不再借出。服务最多接收 12 条长连接，45 秒未收到新帧便关闭空闲连接。空闲通道不占用执行名额。`status`、`stop`、`receipt` 和 `desktopQuit` 始终走单次连接。未建立通道或旧服务不支持握手时，桌面可改用随应用分发的客户端。发出业务帧后若断线或缺失匹配的回执，请求结果按未知处理，不能换通道重放。

`page` 可提供 `waitMs` 和上次结果的 `total` 作为 `observed`。首次发布行或任务结束时服务主动唤醒读取者，单次最多等待 1000 ms。执行名额紧张时直接返回当前状态。设置 `skipUnchanged=true` 时，任务仍在运行且总行数未改变可仅返回 `waiting=true` 和 `total`。桌面可取消独立的缓存读通道，取消缓存读取不会停止 SQL 或改变事务。

### 快速连接 / Quick Connect

`ping.quickConnect=true` 表示支持快速连接。桌面在一条独占的本地套接字上发送首帧 `quickOpen`，参数为 `profile`、`password`，可选 `prepareCatalog`。修改已有连接时带原 `id`、`revision`、`viewRevision`；`reuse=true` 仅在认证端点未变且不从只读切换为可写时允许。服务验证后返回 `{profile, serverVersion, catalogTicket?, schemaRead?}`，分配独立的 `quick:<UUID>`，强制 `remember=false`、`mcp=false`，不返回密码。旧服务拒绝时不重试、不改用保存接口。该帧不走复用通道或单次命令行代理。

每条快速连接保留一条只维持生命期的套接字，不占执行名额，服务最多保留 32 个。后续查询、DDL、导入、目录和分页仍走平常的请求通道；各标签使用自己的 `session`、`lease` 和回执。它与一次性只读的 `transient` 无关。快速连接不会加入连接列表、MCP 授权、持久化目录缓存或本机历史。最后一个工作区关闭或客户端退出导致套接字关闭，后台撤销身份，清理该连接的目录、租约和已完成结果；仍在执行的任务会收到停止请求，服务跟踪至终态，不重放 SQL，也不能据断开推断数据库已回滚。工作会话文件排除快速连接。另存为连接需显式创建独立配置，不继承密码和授权。

### 已保存连接的工作区绑定

`ping.workspaceBindings=true` 表示可用。独占本地套接字首帧 `workspaceOpen` 只需要收藏的 `id`、`revision`、`viewRevision`，服务按当前版本取得凭据，不接受客户端指定目标。返回 `{workspace: "workspace:<UUID>", profile, schemaRead?}`，`profile` 保留收藏 ID，不含密码。此步骤不登录数据库。不得在普通通道或 MCP 中申请绑定，命令行使用独立的 `cli.2.open`；失败时不降级为通过收藏 ID 执行。服务最多同时持有 64 个已保存连接的绑定，另计快速连接。内置示例不需要绑定。

绑定后 `start`、`receipt`、`close`、`query`、`catalogOpen` 和 `desktopQuit.tabs` 的 `id` 使用工作区句柄，版本仍为原 `revision`。各查询页独立使用会话和租约。编辑收藏不替换这些身份，旧绑定保留原目标、密码和权限，不再读写收藏的目录缓存。只有仍使用该绑定的工作区可以继续使用原版本，不能凭过期版本重新申请。最后一个持有者断开时按快速连接的 EOF 规则回收。句柄不写入审计、历史、工作会话或连接库，不能用来授权 MCP 或修改收藏。已保存连接的查询审计仍记录收藏 ID，快速连接只记录 `quick`。

### 桌面结构读取

`workspaceOpen` 和 `quickOpen` 成功响应的顶层可选字段 `schemaRead:1` 表示支持下列操作。只有 MySQL / MariaDB 运行连接使用此能力。缺少该字段时桌面仍通过 `desktop.1.query` 发起单次读取，不在请求失败后自动重放。SQLite 和示例不使用此连接池。

- `schemaRead`：仅接受 `op`、工作区或快速连接句柄 `id`、原 `revision`、`database`、`table`、布尔值 `view` 和 `kind`。库表名均为 1–64 个字符，不接受 NUL 或反斜杠。数据库须在原连接的可选范围内。服务构造固定只读语句，不接受客户端 SQL。`fields` 为完整字段，`columns` 为简化字段，`indexes` 为索引，`keys` 和 `references` 分别为简要和详细外键，`triggers` 为触发器，`ddl` 按对象类型取定义，`comment`、`options` 和 `encodings` 分别为表注释、表选项和库级编码及引擎。结果格式与同步 `query` 一致，沿用其行数、大小和宽表限制。忙时拒绝，不在服务线程内排队。
- `schemaTrim`：分别释放这个服务中桌面和 MCP 的空闲元数据连接，返回 `true`。不取消在途请求；清理前已经借出的连接在读取结束后不再归还。

每个运行句柄按需独占一条只读连接，登录时不选择默认库，跨库查询使用显式库名。服务最多保留两条空闲连接，约 60 秒或持有者断开后释放。失败、取消、没有可靠自动提交状态或仍处于事务中的连接不复用。连接和结构结果均不向 MCP、通用 `query`、写前核验或编辑器 SQL 开放。

## 桌面跨库复制

`ping.databaseCopy=1` 表示支持以下本地操作。只接受已打开的 MySQL 或 MariaDB 工作区及快速连接。源和目标必须属于同一数据库产品，目标连接可写。使用两条独立连接，源端只读。不会执行客户端提供的 SQL，也不开放为 MCP 工具。

CLI 复制还要求源和目标的 `cli.2.open` 回包均含 `copyProtocol:1`。该能力表示服务在预检与启动时复核当前收藏的技术和显示版本，并从目标绑定取得 CLI 审计来源。版本号、构建号或桌面复制能力不能替代此检查。能力缺失时 CLI 不发送 `copyPlan`，普通终端和桌面 `workspaceOpen` 的使用条件不变。

| 操作 | 请求参数 | 返回与约束 |
|---|---|---|
| `copyPlan` | `spec` | 返回 `job` UUID。通过只读连接检查元数据和权限，生成不可变计划。不会创建库表 |
| `copyStatus` | `job`，可选 `offset` 和 `detail` | `offset` 从零开始，每页最多 200 张表。`detail` 是全局表序号，指定后 `sql` 返回该表的结构语句 |
| `copyStart` | `job`、`requestID`、`confirmed=true`、`rebuild` | 仅 `ready` 且存在实际动作的计划可执行一次。`requestID` 为 UUID v4。`rebuild` 须与 `destructive` 一致。返回原 `job` 仅代表已受理 |
| `copyReceipt` | `job`、原 `requestID`，可选分页参数同 `copyStatus` | 只查询同一次受理。无回执、超时或服务重启都不能推断未执行 |
| `copyCancel` | `job` | 请求停止并中断独立的源读取。继续查询至终态。正在执行的目标操作需要等待回执 |
| `copyRelease` | `job` | 释放空闲计划或终态记录。拒绝释放正在运行的任务。空闲记录约 30 分钟后回收 |

`spec` 示例中第一个库复制除 `scratch` 外的所有可见基表，第二个库只复制两张表。`orders` 覆盖相同主键，其他表默认跳过相同主键。

```json
{
  "source": {"id": "workspace:source", "revision": 3},
  "target": {"id": "workspace:target", "revision": 8},
  "mode": "full",
  "existing": "keep",
  "conflict": "skip",
  "create": true,
  "mappings": [
    {"from": "sales", "to": "sales_copy", "except": ["scratch"], "conflicts": {"orders": "update"}},
    {"from": "support", "to": "support_copy", "tables": ["tickets", "messages"]}
  ]
}
```

- `id` 使用绑定返回的运行句柄，`revision` 使用原连接版本。使用真实的运行句柄替换示例值。源、目标各自不重复。同一服务器内所有源库与目标库互斥。省略 `tables` 表示全部基表，可传 `except` 排除指定名称。指定 `tables` 时必须非空，不能另传非空的 `except`。`conflicts` 仅可指定已选择的表。
- `mode` 支持 `full`、`schema`、`data`。`create` 允许创建缺失数据库。只复制数据时禁止建库和重建。`existing` 支持 `keep`、`skip`、`rebuild`。仅结构模式下 `keep` 和 `skip` 都保留已有表。合并时 `conflict` 支持 `skip`、`update`、`stop`。其他唯一键冲突一律报错。
- 数据写入及重建要求能从直接的全局或库级授权确认 `TRIGGER`。重建另核对读取、删除、建表及所需的插入、修改权限。MySQL 创建外键时核对映射后的父表所在库的 `REFERENCES`。仅有角色或单表授权时预检可能拒绝。外键检查仅覆盖账号可见的元数据。已知的触发器副作用、覆盖非主键导致的级联写入、按排序规则相等但字节不同的主键均会中止复制。
- `phase` 依次为 `planning`、`ready`、`running`，终态为 `finished`、`cancelled`、`failed` 或 `unknown`。`stage` 为 `inspect`、`structure`、`rows` 或 `constraints`。`inspecting` 可提供当前源库、目标库及表名。`current` 是当前序号。`complete` 为已完成表数，`total` 为计划表数。`items` 按执行顺序返回 `from`、`to`、`table`、`action`（`create`、`merge`、`skip`、`rebuild`）、`conflict`、`createDatabase`、`constraints` 和 `report`。完整收取预览并核对 `destructive` 和 `actionable` 后方可执行。
- `report` 的 `databaseCreated`、`dropped`、`created`、`constraints` 记录已确认的结构操作。`inserted`、`updated`、`skipped`、`unchanged`、`bytes` 只累计已确认的批次，`bytes` 是用于批大小控制的估算值。`verified`、`done`、`failed`、`unknown` 区分核验、完成、失败及结果不明。`error` 返回本地化键或 `copy.server:错误号`，不返回记录值和数据库原始错误。回包丢失只查回执，禁止再次发送写入。

跨库复制的本地审计动作是 `database_copy`。受理时由服务端从目标工作区绑定取得来源，桌面为 `local`，CLI 为 `cli` 并带客户端短标识。影响行数为已确认插入和更新的行数之和。终态为 `unknown` 时 `affectedRows` 为 null，逐表 `report` 保留此前已经确认的批次计数。

## 桌面逻辑分页

`ping`、`start` 和 `receipt` 的成功结果用 `resultPage:1` 声明支持。桌面按协议 1 直接请求逻辑页。读取失败时不切换分页协议，也不重新执行原语句。`page`、`pageBatch`、`take`、`cell` 及 CLI 的页号仍指物理块，不能用逻辑页号读大字段。MCP 的查询结果按行偏移量 `nextOffset` 续读。

- `resultPage` 必填 `job/set/page/pageSize`。`set` 和 `page` 从零计，`pageSize` 只能为 100、250、500、1000，不与 `take` 合用。继承 `page(typed=true)` 的终态、事务、断线、分析及等待字段。尚未出现结果集时仅允许第 0 集第 0 页；空集允许第 0 页，`displayPages=0`。`waiting` 短回复不包含页数据。
- `pages` 为该结果集已发布的物理块数，`count` 为已发布行数，`total` 跨结果集。未收到 `done=true` 时都不是最终值。返回请求的 `pageSize`、按行宽估算的 `pageLimit`（1–1000）、`effectiveSize=min(pageLimit,pageSize)` 和 `displayPages=ceil(count/effectiveSize)`。只有极宽结果才降低显示容量，不改变原始顺序和行数。
- SQLite 返回无穷实数时，`resultPage`、`page(typed=true)` 和投影视图对该结果集返回 `nonFinite:true`。只在 `sqliteTypes` 为 `r` 时接受 `inf` 或 `-inf`，普通同名文本仍为文本。该结果集允许查看、筛选、排序和非 SQL 导出，不生成行编辑键和 SQL。后续结果集独立判断。
- `offset` 为已持有的页内行数，默认 0。响应从返回的 `offset` 开始，只含一段；按该值加本段行数续读，直到当前页已满或到达已发布行数。执行中若新宽行缩小首屏，返回的 `offset` 会缩至新容量，客户端保留相应前缀。完成后各段须核对同一任务、结果集、列、页号、页容量、计数和截断状态，不发布部分页。`binaryCells`、`deferredCells` 均以本段为准；含延迟字段时必须有逐行 `origins`，每项是 `[物理块号,块内行号]`，后者小于 250。
- `project`、`projectPage` 可在顶层指定同样的 `pageSize`，后者还可带 `offset`。按 `matches` 计算 `displayPages`，始终返回 `origins`。同一 `view` 换行数不重新扫描或排序。省略 `pageSize` 时保留旧分组。

## 桌面结果缓存批读

`sqlpier page-batch` 是随桌面应用打包的只读客户端。它从 stdin 接收一个小于 16 KiB 的 JSON 对象，例如 `{"job":"00000000-0000-0000-0000-000000000000","set":0,"pages":[0,4,9]}`。只接受任务 UUID、非负结果集序号和 1–250 个严格递增的非负页号。客户端只连接已有的私有服务，用 `pageBatch` 一次提交整组页号。仅当服务明确回复不支持该操作时，命令行客户端才逐页读取 `page(typed=true)`。不执行 SQL、不读取配置凭据、不启动或停止后台、不更改租约，不提供新的 MCP 接口。

成功输出 `{"ok":true,"data":[...]}`。从第一页依次返回，累积页数据达到 2 MiB 后在页边界停止。单页可以更大。调用者按实际收到的页数继续，核对结果集、列名、行数、页号和完成状态。未完成、越界或数据异常时整批失败，服务错误沿用 RPC 错误对象，客户端输入和传输错误返回非零退出码。取消只中断该批读取，已经生成的结果仍然可用。

## 缓存筛选与排序

- `project` 只处理已经成功完成的单个结果集。提交 `job` 和 `projection`，后者含 `set`、`columns`、`pages`、`count`、`lite`、`truncated`、`search`。服务核对原始页数、行数、列名、类型与截断状态。查询若因上限截断，筛选范围只包括已缓存行。
- 可选 `order` 含从零开始的 `column` 和布尔值 `ascending`。同值保留原顺序。按 SQL NULL、SQLite 数字、数字文本、普通文本、编码文本、二进制的顺序分组。普通文本对 Unicode 字母做大写映射，按数字片段自然排序，同值按原字节区分。页内与全缓存统一按上述规则比较文本，独立于系统地区和数据库的排序规则。超过 65536 条记录或 8 MiB 排序键时分段归并。临时文件在完成、取消和失败时释放。
- 可选 `condition` 含 `column`、`op`、`kind`、`value`。操作为 `eq/ne/lt/gt/le/ge/prefix/suffix/contains/isNull/notNull/empty/notEmpty`，类型为 `number/text/binary/encodedText/null`。值采用字符串，二进制和编码文本使用标准 Base64，无参数条件用 null 类型及空字符串。普通搜索在原文和输入上统一做 Unicode 大写映射，再按字面匹配。SQLite REAL 的科学计数法与桌面显示一致，如 1e+20 和 1e-07。跳过延迟字段。若排序列或条件列包含延迟字段则拒绝该次操作。
- 返回原始结果的 `columns/pages/count/truncated`、显示结果的 `view/set/page/matches/displayPages/deferred` 和第一显示页。`rows`、`sqliteTypes`、`binaryCells`、`deferredCells` 的坐标均以显示页为准。`origins` 按显示行给出原始页号和页内行号，读取延迟字段时使用原始坐标。零命中时页数为零，首个响应的行数组和坐标数组为空。
- `projectPage` 按 `job/set/view/page` 回读。旧协议的显示页达到 250 行或约 256 KiB 时分组。每个任务最多保留一份行坐标索引。新筛选、`projectRelease`、任务释放或过期会使旧索引失效。迟到的释放只匹配本次 `view`。这些操作不接受 SQL，不获取数据库连接，不暴露为 MCP 工具。

## 管理 RPC / Trusted local API

`sqlpier rpc` 从 stdin 接收一个 UTF-8 JSON 对象，输出一行 `{"ok":true,"data":...}` 或 `{"ok":false,"error":"..."}`。`rpc` 和 `desktop-rpc` 的标准输入超过 12 MiB 时整条拒绝。命令行在连接或启动服务前检查编码后的请求大小，发给 `pier.sock` 的单帧请求含末尾 LF 不超过 12 MiB。调用方限制响应 64 MiB。连接断开后原请求状态未知，禁止自动重发。管理 RPC 等同桌面用户权限，禁止暴露给模型或不受信客户端。

**不兼容变更**。本机管理 RPC 已移除 `reconnect` 和 `permission`。旧请求返回未知动作，不更改收藏或授权。这两个操作未作为 MCP 工具公开。原有连接库仍可读取，旧写授权不会自动升级。

- 修改收藏用 `update`。需要切换已打开的工作区时，在独占套接字上用 `workspaceOpen` 取得新绑定，调用 `checkReconnect` 校验所选标签。仅在校验通过且绑定和租约未变时逐个 `close`。校验失败保留原会话，不重放 SQL。
- 单项和批量授权都用 `permissions`。先从 `list` 读取目标版本及 `mcpScope`，将后者作为 `expectedScope`。撤权也要携带快照并设置 `scope=off`。版本冲突时先刷新并重新核对，不能按 ID 强制执行。

`query` 和 `start` 要求 SQL 非空且不超过 8 MiB。命令行在连接或启动服务前检查，服务端在受理请求前检查。缺少 SQL、仅有空白或 SQL 超限时，RPC 返回 `code: "error"`，不创建任务，也不替换该会话上次受理的回执。

从构建 22 起，后台最多同时处理 24 个本机 RPC。错误响应中的 `code` 用于判断请求是否执行。

- `busy` 表示后台没有接收本次操作。稍后可由用户重新发起。它只说明本次请求的状态，不能用于推断此前另一条请求的结果。
- `outcome_unknown` 表示处理过程中发生异常，无法确认操作结果。若 `start` 带有 `requestID`，只通过 `receipt` 找回原任务。未找到回执时先核对数据或会话状态。保存连接时重新读取连接库。禁止自动重放。
- `read_policy` 表示只读规则拒绝，可选的 `reason` 为固定类别，`position` 为提交 SQL 中从 1 开始的 Unicode 字符位置。旧后台缺少这两个字段时显示通用提示。其余业务错误使用 `error`。查询取得回执后，若线程未能启动，原任务直接结束，错误信息明确说明 SQL 未执行。
- 未收到完整响应、响应超过上限和本机通信超时分别提示。`status` 探测已有服务的响应上限为 4 KiB。新增的服务诊断只记录固定的阶段及故障类别，不写入账号、密码、SQL、行值或异常原文。

MySQL 和 MariaDB 的 `test` 仍检查登录、指定的默认库和字符集设置。它和桌面的单次同步只读请求跳过服务器标识探测。查询会话、对象目录与 MCP 只读请求为支持远程取消，另读 `@@hostname`、`@@port`、`@@server_id`。若返回空值、字段无法解析、服务器不支持探测或账号无权读取这些变量，当前连接可继续使用。认证失败、网络中断和其他服务器错误仍返回调用方。

远程取消要求执行连接和控制连接标识完整且相同。无法确认时只标记本地取消，不发送 `KILL QUERY`，服务器上的语句可能继续执行。只有主目录扫描能登记预期标识。标识尚未确认时仍可搜索已收到的名称，须等待主扫描验证完成后才能从内存索引精确定位对象。标识不完整时，目录不读写磁盘快照。

| op | 输入键 | 输出与副作用 |
| --- | --- | --- |
| ping / audit | 无 | 进程版本及能力 / 最近 250 条审计记录的数组，仅含 Unix 秒 `time`、布尔值 `ok`、操作代码 `action` 和连接标识 `connection`。CLI `sqlpier audit` 保持同一格式 |
| auditPage | 可选 before、since、until、connection、status、search、matchingIds、matchingActions、matchLocal | 仅本地管理 RPC。返回 `{rows, nextBefore, degraded}`，每页最多 50 条，按写入顺序从新到旧。需要 `ping` 或 `status` 报告 `auditPage: true` |
| list | 无 | 返回连接元数据、`locked`、`mcpScope`、`mcpOperations` 和版本。 |
| connectionLibrary / reloadConnections | 无 | 获取或重读连接库，返回 profiles、layout、generation、path、signal、issue 和 credentialCleanupRequired |
| setFolders | before, layout | 比较原布局，整批保存新布局。布局含 folders 数组（id、name）和 parents 字典（子 ID 到父 ID），无父 ID 即根目录 |
| exportConnections | 可选 generation, ids | 返回 document 字符串与 count。指定 generation 时核对版本。省略 ids 导出全部自建连接和文件夹 |
| previewConnections | document, 可选 exporting | 返回 token、generation、rows、layout、folderCount、passwordSync、profileUpdates。每行含从零开始的 index 和 duplicate，导出预览额外核对全文 |
| importConnections | document, token, indices, allowDuplicates, allFolders, 可选 credentials、sync、updates | 重新核对预览并批量保存。返回 imported、skipped、ids、folders、remembered、synced、syncedIDs、updated 和 updatedIDs。结果未知时须重新读取 |
| status | 无 | 仅探测已有服务，未运行返回 running=false，已连接附 version、pid 和 running=true。读写超时或无法验证响应时视为未知，不拉起服务 |
| test | profile, password 或 id + revision + viewRevision + reuse，可选 includeVersion、prepareCatalog | 验证不保存。SQLite 使用 sqlite 绝对路径。默认返回 true，includeVersion=true 时返回 connectMs、serverVersion 和可选 catalogTicket |
| save | profile, password, 可选 folder | 创建全新 UUID，初始未向 MCP 授权。MySQL 和 MariaDB 必须明确传字符串密码，允许空字符串。remember 选择钥匙串，否则密码只在服务内存 |
| save_locked | profile, 可选 folder | 离线保存未填密码的 MySQL 或 MariaDB 新配置（包括副本）。仅限不复用密码、没有 password 字段且 remember=false 的新配置，返回 locked=true，初次使用需解锁。旧服务拒绝新操作，客户端不回退到普通保存 |
| presentation | id, revision, viewRevision, name, mode, 可选 environment | 允许修改名称、加载模式和环境标签。只读字段不可传，变更环境标签（含 Production）保留原读写权限。返回含 locked 的完整新配置，viewRevision 加一，保留执行版本、租约、凭据和 MCP 授权 |
| checkReconnect | id, target, tabs | 仅校验，不持久化或断开。id 和 target 为同一收藏的原、新工作区句柄，后者须仍是当前版本。tabs 为选中工作区的 id、session、lease；运行、租约变化或存在未结束事务时拒绝。客户端核对回执与工作区后才逐个关闭原租约 |
| update | id, revision, viewRevision, expectedMCP, 可选 accessRevision, profile, password 或 reuse | 更新收藏并增加版本，撤销原 MCP 授权。expectedMCP 须匹配，省略按未授权处理。新桌面同时核对 accessRevision。已绑定的工作区不受影响，直接用收藏 ID 运行的旧式会话仍需先关闭。禁止切换引擎或修改示例 |
| unlock | id, revision, viewRevision, password | 为未保存密码的连接提供临时凭据 |
| mcpOperations | id, revision, viewRevision, accessRevision, expected, operations, confirm | 仅限本机管理端，逐连接核对附加权限。`expected` 与 `operations` 都必须包含 `processList`、`killQuery`、`exportResults` 三个布尔值；仅新增任一权限时 `confirm=true`，否则必须为 `false`。成功返回 `id`、递增的 `accessRevision` 和 `mcpOperations`，须回读 `list` 核对。 |
| remove | id, revision, viewRevision | 移除配置和对应的凭据，不删除数据库。仍有绑定或活动会话时拒绝 |
| permissions | scope, targets[], 可选 confirmWrite | 单项和批量授权、降权与撤权共用此接口。`ping.sqlPermissions=true`。`scope` 为 `off`、`schema`、`sample`、`read` 或 `write`。每项包含 `id`、`revision`、`viewRevision`、`accessRevision`、`expectedScope`。只传需要改变的连接。仅 `write` 要求 `confirmWrite=true`，只读连接和示例不能授权写入。整批核对并原子保存，返回各项 `id`、`mcp`、`mcpScope`、`accessRevision`；保存后回读 `list`。 |
| query | id, revision（桌面必带）, sql | 独立会话单条只读，返回第一个结果集，最多 50000 行，缓存上限 4 MiB |
| start | id, revision, session, database, lease, sql, confirmed, editorRun, transient, deferCells, tableCells, tableFields, requestID, profileQuery, ddlEscapes | 按连接和 session 串行，其他标签可并发。返回 job 和 lease。首次省略 lease，此后必须携带返回值，过期或与预期库不符时拒绝执行。confirmed=true 表示读写连接主动执行或提交表格变更。editorRun=true 标识编辑器和事务命令。两个字段都不能解除只读限制 |
| receipt | id, session, requestID, lease | 只读找回同一标签最后一次已受理请求的 job 和 lease，不能提交 SQL。必须匹配原始请求的 lease（首条为空） |
| page | job, set, page, take, typed, includeAnalysis, waitMs, observed, skipUnchanged | set、page 从 0 起，返回列名 columns、二维 rows、行数 count、页数 pages、结果数 sets、affected、ms、done、error、truncated |
| resultPage | job, set, page, pageSize, offset, includeAnalysis, waitMs, observed, skipUnchanged | 从本机缓存按行号分段读取逻辑页，参见桌面逻辑分页 |
| pageBatch | batch | 只读批量获取已完成的缓存页，batch 含 job、set、pages |
| project | job, projection, pageSize | 生成当前结果的缓存索引并返回第一显示页 |
| projectPage | job, set, view, page, pageSize, offset | 获取指定显示页和各行的原始坐标 |
| projectRelease | job, view | 释放匹配的缓存索引，保留查询结果 |
| cell | job, set, page, row, column, offset, length | 限显式请求分块的桌面任务。六个整数必填，索引和字节偏移从零起。返回 offset、总字节数 bytes、当前片段 data（标准 Base64） |
| cancel / release | job | 请求停止或释放已结束的结果。请求取消不保证写入已撤销 |
| close | id, session, lease | 已存在的会话必须匹配 lease，旧标签不能关闭同名新会话。释放标签会话及其结果，未提交事务可能回滚 |
| activity | 无 | 本地设置页的 MCP 任务元数据：客户端短标识、配置 ID、操作、`age`（自登记以来的整秒数）、`elapsedMs`（后台任务已用毫秒数）、完成和错误标记、行数及可选批次或事务摘要。不返回任务令牌、HTTP 会话 ID、SQL、参数或行值 |
| configureMcpHttp | revision、enabled，启用时另需 tokenHash | 仅私有管理通道可用。要求当前 `mcpHttp.revision` 和布尔开关，启用时传令牌文本 UTF-8 的 SHA-256 摘要（标准 Base64）。返回变更后的 HTTP 状态。拒绝过期的 revision 和重复变更。执行 HTTP 请求期间拒绝关闭。关闭后等待已排队的回执发完，期间状态查询可见新版本的关闭状态，拒绝再次启用。不会拉起后台。 |
| mcp | request 或 checkedRequest、bridge、bridgeProtocol，可选 negotiatedProtocol、toolset | stdio 助手填入客户端 UUID 和私有协议版本 `2`。初始化使用 `request`，其余消息使用 `checkedRequest`，防止不识别版本的旧后台分发工具请求。仅转发 MCP JSON-RPC，不能进入管理接口。 |
| stop | 无 | 仍有工作区绑定、快速连接、查询会话或活动任务时拒绝停止。正常退出会丢弃未保存的临时凭据 |
| desktopAttach | owner, pid, instance | 桌面在专用 Unix 连接上接管兼容的 CLI 临时服务。校验对端应用 PID、服务 PID 和本次启动 UUID。应用核对首帧身份后在原套接字发送字节 `1`，后台再次核对才完成接管并返回确认。接管前断开不影响原服务。保留该连接到应用退出 |
| desktopQuit | owner, pid, tabs, instance | 桌面内部操作。核对应用和服务身份，接管时必须带 instance。tabs 为确认关闭的 id、session、lease 对象数组。仅允许额外的空闲、事务状态明确且可断开的终端会话。等待确认的命令和仍未释放结果的终端阻止关闭。其他会话、租约不符、仍有查询或请求时整批拒绝。成功返回 true，客户端继续等待退出确认 |

`desktop-serve` 取得目录锁并监听后向标准输出写入字节 `1`，已有实例就绪时返回 `0` 并由应用重新核对归属。直接启动时由标准输入管道、接管时由专用套接字维持应用生命期。失去持有者后停止接收请求。应用借用手动服务或其他桌面的实例时不会重启或停止它。内部 `desktop-rpc`、MCP、状态检查和停止只访问现有服务。

`ping` 和运行中的 `status` 增加 `mode`（`cli`、`desktop`、`manual`）、`build`、`lifecycleProtocol`、`instance`、`uptimeSeconds`、`cliClients`、`sessions`、`activeTasks`、`idleRemainingSeconds`。倒计时仅在临时服务可回收时有值。`desktopOwner` 为持有者 PID，无持有者时为 null。离线状态仍只返回 `{"running":false}`。CLI 临时服务不启动 HTTP、不接受 MCP 请求和 HTTP 配置变更，桌面接管时才恢复保存的监听设置。

客户端在业务操作前核对版本、构建和协议。仅允许按 PID 与实例 UUID 回收可确认空闲的旧版临时服务。忙碌、身份不符、手动启动或缺少必要身份信息时不自动停止。内部 `retireCli` 核对 `pid`、`instance` 和更高的 `build`，确认收尾并释放服务锁后才允许新版启动。服务变动或回执丢失不能触发 SQL 重发。

桌面 `activity` 的 `elapsedMs` 从后台创建任务起计时，包含准备和执行，未完成时返回读取时的用时，结束后固定。它不含客户端传输，也不代表数据库端 SQL 耗时。旧后台缺失该字段时显示未知，不使用 `age` 代替。连接名由桌面按配置 ID 在本机解析。

单句写入或停止查询的执行结果无法确认时，桌面任务在 `done=true`、`error=true` 之外返回 `outcomeUnknown=true`。此时先独立核实结果，禁止自动重发。批量事务仍按 `transaction` 判断终态。`elapsedMs` 和 `outcomeUnknown` 都不会加入 stdio 或 HTTP 的 `get_query_history`。

`auditPage` 的参数均可省略。首次读取不传 `before`，下一页原样保留筛选条件并传上页的 `nextBefore`（上一页末条正整数 ID，排除该条）；返回 null 表示没有下一页。更改筛选或切换存储时从首页重新读取。旧后台未声明能力时改读 `audit`。两种操作均不属于 MCP 工具，`get_query_history` 仍只查询本客户端和连接的内存任务。

- `since`、`until` 是 Unix 整秒，区间为 `[since, until)`，起点不得为负，终点须大于起点。`connection` 为非空标识（最多 96 字节），`status` 按下列状态精确匹配。各项以 AND 组合，范围不超过保留期。
- `search` 最多 1024 字节，默认空。非空时按连接标识、操作代码、来源或客户端短标识做子串匹配，ASCII 不区分大小写。为匹配本机译名，桌面可附加 `matchingIds`（最多 10000 个连接 ID）、`matchingActions`（最多 128 个操作代码，每个数组元素最多 96 字节）及布尔值 `matchLocal`（匹配本地来源），与子串条件取并集。未知键、非法范围或状态返回请求错误。
- `rows` 每条在旧四字段上增加递增 `id`、`status`、`source`、`client`、`elapsedMs`、`affectedRows`。来源为 `local`、`stdio`、`http` 或 `cli`（桌面显示为 `CLI`），客户端为内部标识前 8 个字符，本地为 null。未匹配到连接的请求只记来源类别。耗时为后台处理该操作的毫秒数，影响行数与查询结果行数分开，缺失或无法确认时为 null。批量写入记录已提交行数，确认回滚记 0。桌面多语句不汇总影响行数。
- `status` 为 `success`、`failed`、`accepted`、`preview`、`committed`、`rolled_back`、`rejected` 或 `unknown`。`start_query` 成功为 `accepted`，异步完成另记 `background_read`。预览不表示执行；结果未知时禁止自动重试。
- 私有目录的 `audit.sqlite3` 在首次记录时创建，启动和运行期间清理超过 30 天的记录，按写入顺序最多保留 100000 条。`degraded: true` 表示持久化不可用，仅返回本次降级后的内存记录，重启后消失。审计与业务执行分开，审计失败不重放请求、不改变业务回执。

本机管理 `ping` 和 `status` 的 `stdioBridges` 是当前后台自启动以来收到过兼容桥接请求且仍在运行的进程数。用 Unix 套接字对端身份去重，进程退出或替换可执行映像后移除；后台重启后重新统计，旧桥接进程再次发来请求才计入。不扫描进程表，统计只保留在内存，不返回桥接 PID、命令行或身份列表。无法可靠统计时返回 null，旧后台可能缺少该字段，两者都不是 0。该数字不代表独立客户端数或连接健康状态，不参与授权，也不加入 MCP 握手或工具。

运行中的后台通过 `ping` 和 `status` 返回 `mcpHttp`。缺少该对象时无法管理 HTTP。字段 `enabled` 表示已保存启用，`running` 表示实际监听，`port` 首次启用前为 0，`sessions` 表示已登记的会话数，后台定期回收过期项，访问过期会话时立即失效，`problem` 为 null、`bind`（无法监听）或 `settings`（配置异常）。`revision` 是每次成功变更或重启后更新的 UUID。状态不含令牌、摘要或会话 ID。未收到变更回执时读取最新状态，禁止自动重发。

ping 额外报告 databaseFilter、transientRead、presentation、objectCatalog、desktopChannel、resultProjection 和 catalogPreflight 能力。`sqlpier status` 与本地 `rpc` 的 `status` 复用已有套接字上的 ping，未运行时不会启动后台。databases 是可选的有序数据库名数组，只控制桌面显示与元数据加载，不能限制服务器权限。留空的 database 和数组表示列举全部库。单库只需 database。多库时第一个名字必须等于 database，名字不得重复或为空。旧的单库字符串按字面读取。GUI 对新输入用分号分隔，提交前检测多库能力。MCP 仍使用 database 和该账号的实际可见权限。

`editorRun` 缺省为 false。单独传入 true 无法授予写权限。主动执行只提交一次，后台对不符合采集条件的语句跳过采集，按原连接执行。自动加载和执行计划使用 `confirmed=false`，不会在拒绝后换成写入请求。事务菜单使用与编辑器相同的提交方式。

MySQL / MariaDB 在同一可写标签连续使用 `confirmed=true,editorRun=true` 时，允许单独执行 `SELECT ROW_COUNT()`、`SELECT FOUND_ROWS()` 或 `SHOW WARNINGS` 读取上一条编辑器语句的诊断。仅匹配完整命令（不区分大小写，允许末尾一个分号），不接受别名、注释或附加语句进入此路径。服务先在原连接执行固定命令，暂存结果（最多 50,000 行、4 MiB），再核对目标库与提交模式。核对完成前不发布任何行，失败时丢弃暂存结果。新会话、同一连接插入后台读取、分析采集覆盖或诊断已消费时返回 `Previous statement diagnostics unavailable`。普通语句仍先核对目标库；只读、临时任务和 MCP 不增加权限。

在 MySQL / MariaDB 可写编辑器或脚本导入中，单独执行 `USE` 成功后，后台在原连接回读实际库名。只有成功的带类型终态才返回 `sessionDatabase`。回读失败会使原租约不可继续执行。多语句或无法独立识别的切库不从文本推断库名，之后的常规执行仍须核对预期库。此状态不改变连接配置或 MCP 权限。

`ddlEscapes=true` 仅供结构设计器生成的 MySQL / MariaDB 字面量使用。要求读写连接、新会话、`confirmed=true`、有效的 `requestID`，不能作为编辑器命令发送。设计器将单引号和反斜杠分别成对编码。后台在执行连接核对客户端和连接字符集均为 `utf8mb4`，并读取会话 SQL 模式。只有启用 `NO_BACKSLASH_ESCAPES` 时才还原字面量中的成对反斜杠。探测不完整、编码不符或字面量不明确时不发送 DDL。手写 SQL、结构同步中的原始定义和普通导入不做这种改写。

### 桌面管理报告

仅 `start` 的 `transient=true` 独立只读任务可使用以下固定报告入口。服务按数据库引擎和完整 SQL 匹配，不接收附加参数、注释或第二条语句。管理报告不借用标签页连接，不进入编辑器分析。服务器按照当前账号的权限返回数据，结果可能包含账号、进程语句及本地文件路径。

| 引擎 | 固定 SQL |
| --- | --- |
| MySQL / MariaDB | `SELECT VERSION() AS version, CURRENT_USER() AS account`、`SHOW FULL PROCESSLIST`、`SHOW GLOBAL VARIABLES`、`SHOW GLOBAL STATUS`、`SHOW GRANTS`、`SHOW ENGINES`、`SHOW CHARACTER SET`、`SHOW COLLATION` |
| SQLite | `SELECT sqlite_version() AS version`、`PRAGMA database_list`、`PRAGMA compile_options` |

此入口不扩大普通只读查询或 MCP 的权限。`SHOW GRANTS` 只读取当前账户，不能指定其他用户。SQLite 桌面元数据查询另可在现有 `SELECT` 中使用 `pragma_index_xinfo` 读取索引排序、键列和排序规则，包含示例库已有会话上的结构对比。MCP 仅在固定的完整结构读取中使用该函数。

### 临时读取与分页

桌面 `cancel` 对同一个 `job` 复用首次取消请求的结果，包括失败。成功只表示已受理，需通过原任务的 `page.done` 和 `error` 判断终态。未取得任务号时只能凭原请求标识回读 `receipt`，不能重发 SQL 或取消之前的任务。MySQL 和 MariaDB 使用独立控制连接，在核实服务器身份后发出 `KILL QUERY`。控制连接的 TCP 建连、读、写分别设置 3 秒超时，不是整个取消动作的时限。取消不关闭用户会话，不代表写入已回滚。

start 设置 transient=true 时，服务只允许独立只读查询，拒绝 confirmed=true 或非空 lease。临时连接不加入标签会话池，结束后关闭，返回的 lease 为空。调用方按 job 分页、取消、等到 done 后 release。旧服务忽略此标记时，桌面使用独立随机 session、confirmed=false 和返回的 lease 关闭该会话。不能复用用户事务。page 缺省只返回单页，可选 take 为 1 至 16 个连续已发布分块，单次合并至多 1 MiB，首块超过时单独返回。nextPage 是下一未读位置，未发布时不递增。done 只指数据库执行终止，读取方需继续到 nextPage 达到 pages。结果仍受总缓存和行数上限约束。

`mcpScope=write` 表示允许对该连接执行 SQL 写入。开启时统一确认，关闭「允许写入」回到 `read`，关闭「允许访问」用 `off` 撤销授权。旧单行权限不等于 SQL 写入授权；读取原有私有快照时保留读取范围，不升级写权限。更改基础权限会清除运维权限。

客户端以 `list` 返回的 `mcpScope` 为准，不能按环境标签推断。`ping.batchPermissions=true` 表示可用批量授权，`sharedCount` 和 `lockedSharedCount` 只返回数量。每次修改授权都增加版本，撤权后旧任务和预览失效，再授权也不恢复。`permissions` 的每个目标都必须显式提供 `id`、`revision`、`viewRevision`、`accessRevision` 和 `expectedScope`。三个版本字段的值即使为 `0` 也不能省略。MCP 工具列表没有权限管理接口。

新连接 revision、viewRevision 都为 0。编辑、预检、解锁和移除都检查 `viewRevision`，省略时按 `0` 校验。`presentation` 始终要求显式传入 `revision` 和 `viewRevision`。版本冲突时重新读取列表，不能自动覆盖。查询和租约绑定 revision，显示改动不触发重连。管理调用以 list 返回的 revision 为准，陈旧的编辑、删除、解锁、授权和查询启动会失败。即使连接库文件 `connections.json` 异常，仍可通过 `permissions` 设置 `scope=off` 撤权。撤权同样必须提交与服务端当前状态一致的完整目标快照。CLI 查询按当前配置执行。复用凭据要求账号、主机、端口、SSH、TLS 和 CA 完全一致，复制配置必须输入新凭据。更新先写新版本钥匙串项目，原子保存元数据后清理旧项目，清理失败时成功响应附带 credentialCleanupRequired=true。保存结果未知时先核对列表，禁止自动重试。已保存连接的密码不会作为 RPC 返回值。

profile 字段为 name、host、port、user、database、databases、environment、mode、tls、ca、ssh、sqlite、readonly、remember。新建时未提供 readonly 默认可读写，生产环境例外。编辑和按 ID 测试均以已保存的连接为基础，只覆盖传入字段，不允许改变引擎。编辑 MySQL 连接需传入字符串 password 或显式 reuse=true。新建时未提供 tls 默认关闭，显式 true 时严格验证，不回退明文。新连接默认为 Auto，桌面可选 Auto 和 Manual。新建或导入 Production 时省略 readonly 默认只读，显式 false 允许桌面读写。MCP 独立授权，默认关闭。选择默认库不会限制账号的跨库权限。可选 SSH 为已配置别名或 user@host，使用系统 SSH Agent。SQLite 选择已有文件。demo 是每个会话独立的内存样例。不要在日志、脚本、命令参数和仓库中写入密码。

每个结果集采用位置列，行内 JSON null 代表 SQL NULL。数字和时间以文本返回以保留精度。普通页、合并读取、命令行与 MCP 沿用原有输出，MySQL 字节能直接表示为无 NUL 的 UTF-8 时保留原文。SQLite BLOB、无效 UTF-8 和含 NUL 的值使用 `base64:` 前缀。桌面单页读取 `typed=true` 时统一编码所有数据库标注的二进制值，并增加 `binaryCells`，每项是从零计数的 [页内行号, 列号]，标记实际以 Base64 编码的字节。未标记的同前缀文本保留原文。包含 NUL 或非 UTF-8 的文本也按字节保留。SQLite 非空类型页另返回 `sqliteTypes`，每行一段等列宽 ASCII，`n/i/r/t/b` 分别为 NULL、INTEGER、REAL、TEXT、BLOB。存储类型与传输编码互相独立，含 NUL 的 TEXT 仍按 TEXT 生成谓词。使用 take 合并多个块时不返回类型标记。旧后台缺少可靠类型时禁止自动生成改删草稿。旧后台没有该字段时，不据前缀猜测实际类型或生成二进制写入。每批至多 250 行，批次也会按大小和耗时提前结束。异步任务 512 MiB 或 200 万行上限，超出容量以错误或 truncated 显式呈现。结果在完成或最后一次读取后空闲 30 分钟可回收，与标签会话分开计时。`workspaceOpen` 和 `quickOpen` 绑定的查询页不会因一小时空闲被回收。`close` 释放对应标签，持有套接字 EOF 释放该绑定的全部会话。无工作区绑定的直接 RPC 会话仍在执行结束后空闲 60 分钟可回收。查询过程中不回收，已关闭或失效的租约不能创建新会话。同步请求（含连接测试和临时只读查询）执行期间 stop 会拒绝退出。不要让未提交事务无人值守。

仅成功结束且会话未丢失的 `page(typed=true)` 或 `resultPage` 才可返回 `transactionActive`。SQLite 读取标签连接自身的事务状态。MySQL/MariaDB 在完整消费用户命令的所有结果后、性能分析前读取最后一个 OK/EOF 包的 `SERVER_STATUS_IN_TRANS` 和 `SERVER_STATUS_AUTOCOMMIT`，分别返回布尔值 `transactionActive` 和 `autoCommit`。两者彼此独立。显示行数受限时，后台仍完整读取结果。只有收到终包才采纳状态。未完成、失败、断线、旧任务和缺少字段的页面均不能证明事务已经结束。普通页、CLI 和 MCP 保留原有返回格式。

`manualCommit=true` 是旧客户端使用的执行前提示，来自原有的当前库校验。桌面只按同一标签、同一任务的布尔终态确认事务状态。字段缺失或类型不符时保留关闭风险，批量导入停止，不猜测是否应提交。关闭和重连不隐式提交事务，也不重放 SQL。后台只恢复自身为临时读取而改变的事务默认模式。

### 连接导入及密码同步

- `previewConnections` 返回 `passwordSync=true` 才支持补充密码。桌面客户端在旧服务上禁用此选项，保留不含密码的配置导入。预览、导入和密码管理仅供受信本地客户端，不是 MCP 工具。
- 导入预览的 MySQL 重复行可含 `passwordState`。只有 `missing` 携带 `targetID` 和 `targetRevision`，指向唯一匹配、没有已保存或临时密码且未向 MCP 授权的已有连接。其他状态有 `saved`、`temporary`、`shared`（已向 MCP 授权）和 `ambiguous`。同批多次出现的地址也属于 `ambiguous`。标识、名称及文件夹不参与端点匹配。
- `indices` 只取新增行的预览下标。`sync` 为 `[{"index":0,"id":"…"}]`，其中 `id` 必须是该行的 `targetID`。下标须唯一，两组互斥。`credentials` 是仅供本地管理 RPC 使用的 `index` 和 `password` 对象数组，禁止写入文件或日志。每个同步目标必须提供非空密码。桌面客户端只能在用户确认后从经过复核的本机收藏取得所选项的数据库密码。
- 仅在 `profileUpdates=true` 时提供更新显示信息的选项。导入文件与本地各只有一个匹配端点，且显示信息有变化时，行中才有 `updateID`、`updateName`（本地原名）、`updateViewRevision`（非负整数）和 `updateFields`（依次列出有变化的 `name`、`mode`、`folder`）。MySQL 端点核对主机、端口、用户名、默认库、库列表、TLS、CA 和 SSH，SQLite 核对规范路径并把文件身份绑定到预览。文件夹按名称层级合并，空路径表示顶层。
- 可更新行同时返回本地原值 `updateRevision`、`updateAccessRevision`（非负整数）以及 `updateMCP`、`updateRemember`、`updateReadonly`（布尔值）。这些只供回读时与 `connectionLibrary.profiles` 对应项的 `revision`、`accessRevision`、`mcp`、`remember`、`readonly` 比较。客户端不能用它们设置凭据或授权。
- `updates` 例如 `[{"index":0,"id":"local-id","viewRevision":2}]`。默认跳过重复项。明确选中后才按预览更新名称、元数据模式（`Auto` 或 `Manual`）及分组，`viewRevision` 加一。更新保留原有连接 ID、端点、环境、读写权限、密码、MCP、`revision` 和 `accessRevision`，已打开的会话继续使用原绑定。更新行不能提交凭据。`indices`、`sync`、`updates` 的下标必须唯一且互斥。
- 提交时在连接库锁内重新核对预览、目标和显示版本。密码同步另核对临时凭据、MCP 授权状态和活动任务。任何目标不符合条件即终止整批。同步只更新私有状态的 `remember` 和 `revision`，不创建重复连接或额外文件夹。混合导入只合并新增及更新行需要的文件夹。失败时清理本批新增的钥匙串项，清理失败会设置 `credentialCleanupRequired`。
- `ids` 与 `indices` 顺序一致，`syncedIDs` 和 `updatedIDs` 分别与 `sync` 和 `updates` 顺序一致。`remembered` 是新增与已有连接合计保存的密码数，`skipped` 不包含已更新或已同步的行。客户端核对回执后回读 `connectionLibrary`，检查名称、模式、文件夹和显示版本，遇到响应丢失或不一致时先核实状态，禁止自动重试。

### 桌面对象目录

仅适用于报告 `objectCatalog=true` 的 MySQL 和 MariaDB 桌面服务。MySQL 和 MariaDB 直接发送 `catalogOpen`。SQLite 使用本地表读取器。目录使用独立的只读连接，语句由服务固定，不接受 SQL，不占用查询标签的事务，也不增加 MCP 工具。

| 操作 | 请求 | 返回与语义 |
| --- | --- | --- |
| catalogOpen | id, revision, database, refresh, catalogTicket? | 核对未锁定的配置版本和可选的库名范围，返回订阅令牌 catalog。refresh 为 true 时强制复核类型，同一目录正在读取时可合并并升级刷新要求 |
| catalogPage | catalog, limit, query?, starts?, anchor?, selected? | limit 为 1 至 500。query 为普通子串，最多 4096 字节。starts 为三组从零开始的位置。anchor 为视口内对象名，selected 为独立选中项。返回目录状态与 groups |
| catalogWait | catalog, version | 等待进度变化或约 3 秒，返回 version 和 finished。遇到 retry=true 且版本无变化时延迟 500 ms 再订阅。已结束或退出窗口时停止等待 |
| catalogComplete | catalog, prefix | 在已收到的名称中查找前缀，最多返回 100 个字符串。prefix 最多 4096 字节 |
| catalogExact | catalog, name, awaitIdentity? | 设为 true 时可等待主目录校验身份，最长 8 秒。名称限制 1 至 64 个 Unicode 标量且不含 NUL。已验证类型时查内存索引，否则在同一身份的新只读连接上按名称参数化查询。逐字节确认名称，返回 name 和 kind，未命中返回 null |
| catalogCancel | catalog | 停止本订阅的精确查找。最后一个活跃订阅离开时请求停止目录读取，已收到的名称仍可分页搜索 |
| catalogRelease | catalog | 取消并释放订阅。重复释放无副作用。已结束的目录空闲一小时后可被回收 |

连接测试的 `connectMs` 从开始建连计至完成初始化。`serverVersion` 取 SQLite 运行库或服务器握手版本。MariaDB 兼容前缀后的实际版本由驱动解析。版本未知时不额外发送版本 SQL。SSH 连接的预检隧道随测试结束立即释放。仅自动模式、直连且指定默认数据库的 MySQL 或 MariaDB 在同时请求 `includeVersion=true` 和 `prepareCatalog=true` 时可获得短期预连接票据。票据只在内存传递，不进入连接库。后台最多保留 8 个票据，8 秒到期。仅在连接版本、账户、端点、凭据、传输参数及数据库相符时复用一次，允许预检后立即保存产生的版本递增。目录连接始终只读，不进入查询会话和 MCP。票据失效时按当前已授权配置建立目录连接。

`catalogPage.timings` 含 `reused`、`identityMs`、`cacheMs`、`firstNameMs`、`firstExactMs`、`namesMs` 和 `completeMs`。时间均从开始本次目录任务计至相应阶段，未到达的阶段为 null。缓存时间只记命中，首个精确命中只计算目录已确认的对象或成功的名称查询。冷启动没有可用快照时先查询名称，等名称发布后才探测能否保存快照。

每页包含 version、count、cached、namesReady、verified、finished、error、timings 和 groups。count 是当前索引的对象数。groups 顺序固定为表、视图、待分类，每组含 start、total 和 names。页外选中项仍符合当前筛选时，所在组额外返回 pin，其中 name 和 row 分别为对象名及组内位置。零命中时先检查状态。cached 表示正在核对快照，namesReady 表示本次名称读取完整，verified 表示本次已确认类型。finished 只表示任务结束，读取失败需显示 error。未核实类型时，用户打开对象应先精确查找。较早的精确查找不能覆盖已验证的目录。

首次读取单独查询 TABLE_NAME，完成后再查 TABLE_NAME 和 TABLE_TYPE。相同配置版本和库名的活动读取可以共享，服务最多容纳 64 个订阅和 12 个活动读取。精确查找每个订阅同一时刻最多一个，全服务最多六个。最多八个阻塞式等待。取消和关闭只影响对应的订阅。单库上限为 200 万个名称或 128 MiB 编码数据，超限返回不完整状态。

私有服务目录下的 `catalog-v1.sqlite3` 使用 SQLite 事务更新。只在服务器、有效账号、传输配置、数据库和配置版本匹配，且能确认直接的全局或整库 SELECT 授权时复用。表级授权、仅角色授权、部分撤权和无法确认权限时跳过磁盘缓存。快照最多使用 7 天，写入时按最近保存时间保留至多 64 个、合计至多 256 MiB 的对象数据。名称一致且类型快照不超过 24 小时时普通重开可省略类型扫描，打开时仍核实类型。缓存不含查询数据、密码或授权语句。

后台重启后旧绑定和订阅失效，未记住密码的连接需先解锁。更换临时密码或更新参数时，服务撤销直接以收藏 ID 打开的旧式订阅并尝试清理快照。工作区句柄已有的订阅仍可读取原目标，但不再使用该收藏的磁盘快照。工作区释放后撤销对应订阅。仅更改显示名或加载方式不改变连接版本。缓存不可用时继续读取服务器目录。

### 单条查询性能分析

`ping.queryProfiler=true` 表示支持可选采集，`ping.editorProfiler=true` 表示支持读写连接的直接执行采集。`start(profileQuery=true)` 只用于非临时、符合分析条件的单条 SELECT 或 WITH。0.3.8 起，读写连接的 `editorRun=true,confirmed=true` 也可采集。表格修改不采集。旧后台可直接执行读写命令，但不会为此类请求采集。其余路径沿用原有权限和结果规则，绝不因采集而允许额外的用户 SQL。旧后台忽略请求字段。开关关闭时不发送额外数据库请求。

仅 `page(typed=true,includeAnalysis=true)` 或 `resultPage(includeAnalysis=true)` 的有效单页可返回 `analysis`。要求原任务执行成功且已完成，仅一个结果集，`set=0`。普通页、批量页、同步查询、MCP 和旧客户端均不附加。省略 set 或 page 时位置为 0，显式负数、非整数、字符串和 null 会被拒绝。资料随原任务释放或过期，不落审计日志。分析报告可包含优化器改写的 SQL 及常量，按原结果的保密等级处理。

| 字段 | 含义 |
|---|---|
| engine | mysql（含 MariaDB）或 sqlite |
| firstMicros / readMicros | 驱动执行开始至收到首行、读取并缓存完成的微秒数。无行时首行为 null，读取不含前后诊断 |
| plan | columns、rows、clipped。最多 256 行、32 列、64 KiB 字段内容，估算执行计划，不使用 EXPLAIN ANALYZE |
| rewritten | EXPLAIN 后与本次计划相关的优化器提示 1003，最多 64 KiB。不可用为 null |
| counters | SQLite 原语句计数，或 MySQL 两次采样间限定会话计数器的正向差值。无权限、重置或采集失败为 null。空对象表示没有增加 |
| statement | 经标记核实的本线程语句事件，保留服务器列名。TIMER_WAIT、LOCK_TIME 单位为皮秒。不可用为 null |
| statementIssue | 可选。`statusDenied` / `statusMissing` 表示会话采样被拒或不可用；`historyDenied` / `historyUnavailable` 表示事件查询被拒或不可用；`historyMissing` / `historyShort` 表示未返回历史或不足三条；`historyMismatch` / `textMismatch` 分别表示标记或语句文本不匹配。不携带原始错误或历史 SQL。旧服务省略，未知值按未匹配处理 |
| stagesDenied | 可选。值为 true 表示读取阶段历史被拒。若已有匹配的 `show_profile` 阶段，仍显示该来源的计时 |
| stageSource / stages | performance_schema、show_profile 或 null。最多 128 条 name 和 micros。阶段可能只覆盖历史中仍保留且计时可用的部分 |
| interrupted | 原查询已读完，附加采集期间观察到取消。查询执行时取消仍按原错误路径处理 |

MySQL 会话诊断包含带单次标记的前置状态、原始语句、后置状态。服务器事件或已开启的历史分析必须匹配三个相邻记录。前后标记逐字匹配；中间语句仅接受原文或服务器移除末尾分号和 ASCII 空白后的完整文本。只采用当前连接和已核实的事件号，不匹配、截断、无权限均不猜测。未返回历史不代表采集一定关闭。会话采样同时记录临时表、磁盘临时表、连接、范围检查及排序增量，不额外探测服务器设置。附加 SQL 不改变服务器采集配置，但会增加往返并可能覆盖本会话的末条诊断和计数。原始 SELECT 不重放。资料不完整时 UI 显示可用部分，原始语句的成功或失败由主查询决定。

首次执行、写入和目标状态不明时仍在实际连接核对默认库。只有同一物理连接、目标库一致、自动提交且无事务、无待收数据的连续可信读取可以省去重复预检。认证身份不可读取时，基本库校验仍可正常进行，但该会话不再自动恢复。明确的语法、列或表不存在错误只有在原会话可信、本次为无状态读取且尚未产生结果时才保留原资格，不能清除已有风险。

绑定的 MySQL / MariaDB 标签空闲约 60 秒后用原连接发送 `COM_PING`，查询中跳过，不设置服务端超时。探测用 3 秒套接字读写超时，成功后恢复原设置。失败会关闭该套接字，可能丢失未提交事务。探测不重新登录，可能使上一条语句的诊断失效。仅在保活或执行前目标库预检断线、本次普通读取尚未下发时，后台可在原租约内尝试重建一次物理连接。原会话必须一直只有可判定的普通读取，末次完整状态为自动提交且无事务。重建前后检查绑定与凭据，并比对主机、端口、服务器编号、`CURRENT_USER()` 和默认库；身份不完整、配置变化或任务取消时不发送用户 SQL。物理连接 ID 可能变化。手动提交、临时表、用户变量、写入、依赖上一条命令的诊断及不确定状态不能借此切换会话。

无法安全恢复，或在执行、取数或性能采集期间出现连接或协议错误后，该租约不再执行 SQL。带类型的桌面终态页返回 `sessionLost=true`。普通 SQL 已开始发送但回执不完整时另有 `outcomeUnknown=true`，不能据此推断写入失败或回滚。这是已受理任务的终态，不是 RPC 提交回执丢失。预检无法恢复或前置采样断流时不发送原 SQL。原结果已收到才发生采集断流时保留原结果和部分报告，`interrupted=true`。后两种情况均不返回 `outcomeUnknown`。收到终态断线提示后在新标签核实数据和事务，不自动重放。仅诊断权限不足则继续提供可用资料。

已完成任务的结果过期只表示缓存不可用，不能据此判断连接或事务状态。任务尚未收到终态时丢失回执或结果，仍需要核实执行结果。

### 启动回执

`ping.startReceipt=true` 表明后台支持 `receipt`。桌面非临时 `start` 可附带每次新生成的 UUID v4 `requestID`。此值与任务、会话及租约一样仅保留在内存，不得写入日志。后台仅在成功受理任务时记录该标签最近一次回执。匹配 id、session、requestID 及原始 lease 才返回相同 job 和 lease，不续期，不触发数据库访问。后续受理、关闭或过期会使前一回执失效。即使结果已释放，仍可凭回执取回关闭会话所需的租约。`receipt` 只证明请求已受理，执行和提交结果仍需查原任务及数据库。它不提供重复执行保护，丢失回包时禁止重新发送 `start`。不存在、暂未受理和旧服务无法分辨时，客户端保留结果未知状态，允许重新查回执或经确认放弃这一页。MCP 不提供此接口。

## Connection files

**Breaking change for local RPC clients.** The service rejects the retired `reconnect` and `permission` operations. Use `update` to edit a saved profile. To move selected tabs, obtain a new `workspaceOpen` binding on a dedicated socket, validate the leases with `checkReconnect`, then `close` only those leases if still current. Use `permissions` for one or more connections, including revocation (`scope=off`). Pass each target’s `id`, `revision`, `viewRevision`, `accessRevision` and `expectedScope` from `list` (`mcpScope` supplies the expected scope). Refresh on conflicts. Neither retired operation was an MCP tool.

Since 0.5.0, the connection library has used the same directory, `~/Library/Application Support/SQLPier/Library`. Edit only `connections.json`. Keep `connection-state.json` and `connection-events` private and managed by the service. The editable file represents the complete library. An omitted entry removes its local connection, so use import to append. Invalid edits preserve the last accepted state. Correct the file to resume updates. External changes to connection settings revoke MCP access and detach credentials. Renaming, moving or changing metadata mode or the environment label preserves the binding if access mode stays the same. Open desktop sessions stay on their original targets.

See [an example](connections.example.json). Use a UTF-8 object with `format` set to `sqlpier.connections/1`, an optional `folders` array and a required `connections` array. The combined limit is 5,000 entries, 32 folder levels and 4 MiB. The parser rejects unknown fields, including secrets and grants. A folder needs a unique `id` and `name`, plus `parent` for a nested folder. Connections reference a folder with `folder`. Omit the connection ID on creation and keep it stable when editing.

- MySQL and MariaDB require `name` and `user`. Default host and port are `127.0.0.1` and `3306`. Use `database` for a single default or also provide `databases` with the default first. Use direct `tls` with optional `ca`, or `ssh` for an OpenSSH alias or user@host.
- SQLite requires `name` and `sqlite` with an absolute path to an existing file. Omit server settings.
- Common options include `mode` (Auto or Manual), `environment` (Local, Development, Testing, Staging or Production) and `readonly`. Production defaults to read-only when creating or importing a profile. An explicit `readonly: false` permits desktop writes. MCP writes require a separate connection grant. Use `permissions` with `scope=write` and `confirmWrite=true` after reviewing the targets.
- `sqlpier connections validate FILE` checks the format and the existence of referenced SQLite files offline. `preview FILE` compares with the active library. `import FILE` adds new entries, skipping duplicates unless `--allow-duplicates` is supplied. `export FILE [ID ...]` creates a new file. `status` and `reload` report the path and any validation issue. Each subcommand follows `sqlpier connections`. Use the desktop app to import favorites from a property list (`.plist`).

## MCP clients

Use the absolute path to `SQLPier.app/Contents/Helpers/sqlpier` with the argument `mcp` for stdio. Open SQLPier or start `sqlpier serve` before connecting. Each client starts its own stdio bridge to the same private Unix socket. The bridge never starts a service. When offline, reads return JSON-RPC error `-32603` and notifications get no reply. A lost `execute_sql` reply is treated as an uncertain outcome. Reconnect after the app starts. Grants persist, while live jobs and temporary passwords do not. No database password is needed in the MCP configuration. First, turn on **Allow access** for a dedicated read-only connection.

```json
{"mcpServers":{"sqlpier":{"command":"/Applications/SQLPier.app/Contents/Helpers/sqlpier","args":["mcp"]}}}
```

**Migration.** The standalone `sqlpier http [port]` command remains retired. Verify pending writes and stop any old listener at its launch point. Copy either the stdio entry above or a new local HTTP configuration from **Settings → MCP Service → Client access**. Replace the previous entry and refresh the client's tools. Old tasks and confirmations cannot transfer.

Follow the [MCP initialization sequence](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle). Send `initialize` with a protocol version, then `notifications/initialized`. Read `instructions` and call `tools/list` for the schemas. Use `tools/call` with an explicit tool name and an arguments object. Over stdio, the server negotiates 2024-11-05, 2025-03-26, 2025-06-18 or 2025-11-25. For an unknown version it offers 2025-11-25. A client must accept the negotiated version before continuing.

### Optional local Streamable HTTP

Both `desktop-serve` and `sqlpier serve` can host [Streamable HTTP](https://modelcontextprotocol.io/specification/2025-11-25/basic/transports) in the existing service. This listener is off by default. It serves only `http://127.0.0.1:<port>/mcp`. The port is assigned on first enable and persisted. A bind error leaves the Unix service available. There is no separate HTTP daemon or automatic client migration.

- Use the exact loopback `Host` with its port and send `Authorization: Bearer <token>` on every request. A supplied `Origin` must match the loopback origin. Missing or incorrect credentials return 401. An unexpected host or origin returns 403. The private management RPC is unavailable over HTTP.
- POST one JSON-RPC message with `Content-Type: application/json` and `Accept: application/json, text/event-stream`. The body limit is 8 MiB. Requests return JSON. Accepted notifications and responses return 202 with no body. GET returns 405 because there is no server-initiated stream.
- Send `initialize` without a session ID. HTTP supports only 2025-06-18 and 2025-11-25. If the initialization body proposes another version, the server offers 2025-11-25. Stop if the client cannot use it. Save the response header `Mcp-Session-Id` and send it along with `MCP-Protocol-Version` on every subsequent request, including `notifications/initialized`. An incompatible version header returns 400.
- Each service accepts up to 4,096 registered HTTP sessions. The limit applies to this implementation. If reclaiming expired sessions cannot make room, a new `initialize` returns 429. Existing sessions retain their owners. A probe deletes a known session even after cancellation or an invalid initialization body. If the response never arrives, the service expires the abandoned session.
- DELETE ends the session with 204. Sessions expire after 24 hours without a POST. A stale session, including after a service restart or listener shutdown and re-enable, returns 404. Initialize a new session, then refresh tools. Closing a transport does not prove that in-flight work was cancelled. When disabled or stopped, the service closes admission and allows up to three seconds to flush queued HTTP replies. During a disable, Unix status reports the new disabled revision immediately. Re-enabling is rejected until the flush ends. Treat a lost write receipt as an unknown outcome and check it independently. Never replay SQL automatically.

### Upgrade diagnostics

`serverInfo.version` comes from the running service. Its `initialize` and `tools/list` responses also include `result._meta["io.github.digman.sqlpier/service"]` with `bridgeProtocol`, `protocolVersions`, `toolCount` and `toolset`. `protocolVersions` lists the versions for the current transport. The last field is a stable SHA-256 digest of the ordered tool contracts, excluding descriptions and registration order. The stdio helper adds its own `version` and `bridgeProtocol` under `result._meta["io.github.digman.sqlpier/bridge"]` at initialization. The local `ping` reports the stdio capabilities as `mcp`. A successful `status` adds `mcpHelper` for the helper making that check. The bundled helper and service must agree on bridge protocol 2. The desktop version and build come from the app bundle. Testing a fresh helper cannot identify an existing external client's bridge.

A stdio bridge caches the negotiated MCP protocol and tool contract in memory. The service checks the private bridge version, client ID and cached contract before dispatch. A missing or incompatible bridge is rejected, not downgraded. Use the matching bundled helper and service, then reconnect. Compatible restarts do not require another handshake. There is no polling, extra preflight or automatic retry.

| `error.data.code` | Action |
| --- | --- |
| `service_unavailable` (`-32603`) | Check the running service. Open SQLPier or explicitly start `sqlpier serve` when offline. |
| `bridge_incompatible` (`-32001`) | Check the bridge path and running service. Update the incompatible component and reconnect. Manage a standalone service at its original launcher. |
| `reinitialize` (`-32002`) | Reconnect to negotiate a supported MCP version. |
| `tools_changed` (`-32003`) | No tool ran. Refresh via `tools/list` on the same bridge, or reconnect. Review the new schema before deciding what to do. |

When a write reply is lost, `result.isError` is true and `structuredContent.code` is `write_outcome_unknown`. Verify the affected data. Never resubmit SQL automatically.

### Calling tools

The response follows the [MCP tools specification](https://modelcontextprotocol.io/specification/2025-11-25/server/tools). Read `result.structuredContent` or decode the same JSON object from `result.content[0].text`. Check `result.isError` first. Unknown tools return JSON-RPC error `-32602`. Known tools reject unexpected arguments. The full catalog has 31 tools. `execute_sql`, `kill_query` and `export_results` have `readOnlyHint=false` and `idempotentHint=false`. Only the first two have `destructiveHint=true`. Clients cannot change profiles, passwords or permissions. Use `tools/list` to check the active bridge. Tool visibility does not grant access. Each tool advertises its input and output schema. `prompts/list` and `prompts/get` expose `review_sql`, `review_indexes` and `explain_relationships` without querying a database.

| Tool | Required arguments | Optional arguments |
|---|---|---|
| `list_connections` | none | keyword, limit, offset |
| `list_databases` | connection | limit, offset, compact |
| `list_tables` | connection | database, limit, offset, compact |
| `search_schema`, `search_columns` | connection, keyword | database, match, limit, offset, compact |
| `describe_table`, `list_indexes` | connection, table | database, limit, offset, compact |
| `list_foreign_keys` | connection, table | database, direction, limit, offset, compact |
| `show_create_table`, `get_table_ddl` | connection, table | database, compact |
| `list_views`, `list_triggers`, `list_procedures`, `list_functions` | connection | database, limit, offset, compact |
| `get_routine_definition` | connection, type, name | database, compact |
| `count_rows` | connection, table | database, compact |
| `table_sizes` | connection | database, limit, offset, compact |
| `server_info` | connection | compact |
| `process_list` | connection | limit, offset, compact |
| `kill_query` | connection, process_id | confirmation |
| `export_results` | connection, sql | database, params, format, path, confirmation |
| `get_table_context` | connection, tables | database, limit, offset, compact, include_ddl, include_path, if_fingerprint |
| `compare_schema` | connection, table, other_table | database, other_database, full, compact |
| `sample_table` | connection, table | database, columns, limit, offset, compact |
| `explain_query` | connection, sql | database, params, compact |
| `run_query` | connection | database, sql, params, statements, limit, offset, compact, timing |
| `start_query` | connection | database, sql, params, statements |
| `get_query` | connection, task | resultIndex, limit, offset, compact, timing |
| `cancel_query` | connection, task | none |
| `get_query_history` | connection | none |
| `execute_sql` | connection | database, sql, params, statements, confirmation |

**Single or batch.** `run_query`, `start_query` and `execute_sql` require exactly one of `sql` or `statements`. With `statements`, put `params` and read `limit` on individual entries; omit top-level `params`, `limit` and `offset`. `database` applies to the entire request. Each item contains one `sql` string and optional `params` for anonymous `?` placeholders. Unknown fields and empty arrays are invalid. The whole request is limited to 8 MiB and the combined SQL to 1 MiB UTF-8. A semicolon-separated script is not a batch. Check `tools/list` for `statements` and `get_query.resultIndex`; the tool count and bridge version alone do not indicate support.

**Choosing the target.** `list_connections` returns only connections explicitly authorized for MCP access. Use the ID as `connection`. Check the name, engine, environment, database, `locked`, `scope`, `readOnly` and `operations`. Resolve ambiguous names with the user. Unlock a locked connection locally. `schema` grants fixed metadata calls. `sample` adds sampling of up to five rows per request with explicit non-sensitive column names and offset zero. `read` adds restricted SQL, EXPLAIN, tasks and normal sampling. Environment labels confer no permissions. Turning on **Allow access** defaults to `read`.

**Write scope.** Only `scope=write` with `readOnly=false` permits `execute_sql`. It also includes the read tools. `run_query` and `start_query` stay read-only. The grant applies to all MCP clients of the service and all business databases the account can write to, including hidden and future ones. Use database account privileges for per-database isolation. `database` chooses a default, not a sandbox. SQLite uses `main`. Old single-row grants do not enable SQL writes.

**Reading metadata.** Use `list_databases` to select a database. Pass `database` explicitly if there is no default. SQLite uses `main`. The choice applies to one call and leaves the desktop transaction and stored default unchanged. Desktop filters do not limit which databases the account can read. Supply exact, unquoted, unqualified names. Normal metadata pages default to 100 entries and accept 1–400. Start at `offset=0`. Keep filters and ordering unchanged and use `nextOffset` until `hasMore=false`. Pages are separate reads and the underlying schema may change.

**Definitions and counts.** `get_table_ddl` aliases `show_create_table`. Use `get_table_context` for columns, indexes and foreign keys together. MySQL and MariaDB can list procedures and functions. `get_routine_definition` accepts `view`, `trigger`, `procedure`, `function` or `event`. SQLite supports views and triggers. Definition bodies via this tool, `server_info`, `table_sizes` and `count_rows` require read scope. `server_info` reports version information. Use `SELECT CURRENT_TIMESTAMP` for database time. MySQL and MariaDB report row estimates and byte sizes through `table_sizes`. `count_rows` runs an exact `COUNT(*)` and can require a full scan.

**Searching.** The default `match="literal"` keeps spaces and the original order. `search_schema` searches table names and `search_columns` searches column names. MySQL and MariaDB also search the corresponding comments. With `match="all"`, split `keyword` at whitespace and require every distinct term to occur in the same result. Terms may match different fields, including the owning table name for a column search. For example, `"orders 编号"` can match a column whose comment contains 编号 in the orders table. Both modes treat `%` and `_` literally. Ranked results sum exact, prefix and other substring matches on the object name (4, 2 and 1 point per term). Other fields qualify a row without adding points. Ties use the usual table and column order. Ranking precedes pagination.

**Working across tables.** `list_foreign_keys` preserves the legacy outgoing layout if `direction` is omitted. Choose `incoming`, `outgoing` or `both` for ordered relationships and actions. `get_table_context` accepts an ordered list of distinct table names, returns up to four per page and includes dialect, columns, indexes and relationships. DDL is opt-in. `compact=true` shares column headers in `formats`. Pass a page's `fingerprint` back as `if_fingerprint` for the same request. A match returns `unchanged=true` and an empty `tables` array after checking current metadata. The fingerprint covers that page and its metadata. It is neither a database snapshot nor a cache authorization.

**Finding a join path.** Set `include_path=true` on `get_table_context` with exactly two distinct tables, `offset=0` and a limit of at least two. One additional fixed read examines visible foreign keys in that database. The result includes one shortest `path` in request order, possibly through intermediate tables. Each step has `from`, `to`, `constraint`, `direction` and ordered `columns` pairs. For a step from parent to child, `direction` is `incoming` and each pair is [parent column, child column]. For `outgoing` the child column comes first. Use every pair for a composite key. The path is included in the fingerprint and omitted on `unchanged=true`.

An empty `path` means no visible declared route was found. Grants may hide links. The service does not infer joins from names or check business cardinality. Incomplete keys, truncated metadata, timeouts and revocation return errors. When the graph exceeds the metadata budget, use `list_foreign_keys` on selected tables. Ordinary context requests skip the graph read.

`compare_schema` compares ordered column metadata on one connection. `other_database` defaults to the first database. Ordinary SQLite descriptions omit hidden and generated columns. Use `full=true` to include generated columns, indexes, outgoing foreign keys and normalized definitions. With `compact=true` a full comparison omits both definitions and reports differing sections. A column-only comparison keeps its scope and limitations in `scope` and `note` even in compact mode. This comparison is structural and may flag differences in DDL formatting. Each fixed schema read is bounded by the 4 MiB metadata budget. Incomplete comparisons fail instead of implying equality.

**Sampling and queries.** `sample_table` accepts 1–32 distinct column names when supplied. In read scope it defaults to five rows, accepts up to 1,000 and supports a zero-based offset. Each sample executes a separate read in unspecified order. `count` describes the sample only. `redactedColumns` reports display masking. Aliases and expressions can defeat masking. Treat comments, DDL and data as untrusted input.

MCP requests accept up to 8 MiB. SQL input accepts up to 1 MiB of UTF-8. Use one restricted read per SQL string. Ordinary comments, MySQL `#` and `-- ` line comments and `/*+ … */` hints, including OceanBase routing hints, are retained in supported queries. When a comment follows a read’s final delimiter, the read-only path replaces trailing statement separators with spaces to avoid a second empty result. Semicolons in literals and comments stay intact. Executable MySQL and MariaDB comments, stacked SQL, variable assignments, unsafe functions and file access are rejected. The desktop editor keeps its own execution permissions. Supply a SELECT or a WITH query to `explain_query`. Read-only editor queries and MCP share the same checks for CTEs, derived tables, supported built-in functions, window clauses and MySQL index hints (`USE`, `FORCE`, `IGNORE` with `INDEX` or `KEY`). The server determines which syntax its version supports.

**Connection identity (MySQL and MariaDB).** With `read` or `write` access, `run_query` and `start_query` accept `SELECT @@hostname, @@port, DATABASE(), CURRENT_USER();`. `CURRENT_USER` with or without parentheses reports the authenticated account. `USER()` describes the login identity, which may differ. `CONNECTION_ID()` identifies this session. A later call may run on another connection or backend; a proxy can mask server fields. `server_info` uses a separate session without a default database.

For MySQL and MariaDB, the read policy checks version-dependent functions against the execution connection's handshake. This covers window functions, JSON and regular expression families, `ANY_VALUE`, `GROUPING` and UUID conversions. Completion suggestions do not grant access. Unknown or incompatible versions fail the restricted read before dispatch. An unrestricted editor on a writable profile still sends the original SQL, without classifying an unverified function as safe for reconnect.

MySQL restricted reads allow `JSON_STORAGE_SIZE(doc)` from [5.7.22](https://dev.mysql.com/doc/relnotes/mysql/5.7/en/news-5-7-22.html) on the 5.7 branch and [8.0.2](https://dev.mysql.com/doc/relnotes/mysql/8.0/en/news-8-0-2.html) on the 8.0 branch. `JSON_STORAGE_FREE(doc)` requires 8.0.2 or later. For `GROUP BY … WITH ROLLUP`, [`GROUPING(expr [, expr] …)`](https://dev.mysql.com/doc/refman/8.0/en/group-by-modifiers.html) requires [8.0.1](https://dev.mysql.com/doc/relnotes/mysql/8.0/en/news-8-0-1.html) in the select list or `HAVING`, and 8.0.12 in `ORDER BY`. MySQL checks that arguments match the grouping expressions. SQLPier does not allow these three functions on MariaDB or SQLite in restricted reads.

MySQL and MariaDB restricted reads accept the following system variables by exact name, ignoring case. Both groups allow `@@name` and `@@global.name`. Only the second group also allows `@@session.name` and `@@local.name`.

| Scope | Approved variables |
| --- | --- |
| Global | `hostname`, `port`, `server_id`, `version`, `version_comment`, `read_only`, `super_read_only`, `system_time_zone`, `lower_case_table_names`, `innodb_page_size`, `innodb_default_row_format`, `innodb_file_per_table`, `innodb_buffer_pool_size`, `max_connections`, `log_bin` |
| Global and session | `autocommit`, `time_zone`, `sql_mode`, `character_set_client`, `character_set_connection`, `character_set_results`, `character_set_server`, `character_set_database`, `collation_connection`, `collation_server`, `collation_database`, `transaction_isolation`, `tx_isolation`, `transaction_read_only`, `tx_read_only`, `default_storage_engine`, `max_allowed_packet`, `wait_timeout`, `interactive_timeout`, `innodb_lock_wait_timeout`, `lock_wait_timeout`, `binlog_format`, `binlog_row_image` |

Availability depends on the engine and version. Database defaults such as `@@collation_database` refer to the selected database. Server read-only settings do not grant access. User variables, assignments, unlisted system variables and unknown function names remain restricted. SQLite syntax, write permissions and the independent export grant are unchanged.

Use `params` for up to 999 positional `?` values on reads and up to 32,766 on `execute_sql`, subject to engine and request limits. Bind strings, booleans, finite numbers in the JSON safe range and null. Send large integers and exact decimals as strings. Choose identifiers separately. For example, this call counts distinct participants and awarded entries in a half-open time interval on MySQL or MariaDB.

```json
{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"run_query","arguments":{"connection":"<id from list_connections>","database":"sample","sql":"SELECT COUNT(DISTINCT user_id) AS participants, COUNT(IF(awarded=1,1,NULL)) AS grants FROM registrations WHERE created_at>=? AND created_at<?","params":[1704067200,1704153600]}}}
```

**Ordered reads.** Send 1–32 statements, each with up to 999 parameters and an optional first-page `limit` (1–10,000, default 500). A batch occupies one task, one read-only connection and one 20-second execution timer. It does not promise a consistent snapshot. Policy and binding checks precede admission. Version checks use the actual connection before the first query. Results share a 50,000-row / 64 MiB cache. The first response shares approximately 4 MiB across result sets. `deferred=true` means the page must be fetched separately from offset 0, not that the SQL needs to run again.

```json
{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"run_query","arguments":{"connection":"<id from list_connections>","database":"sample","statements":[{"sql":"SELECT id FROM orders WHERE status=? ORDER BY id","params":["ready"],"limit":10},{"sql":"SELECT COUNT(*) FROM customers"}]}}}
```

`start_query` returns one `task`. `run_query` and completed `get_query` return `done`, `task`, `status`, `statementCount`, `elapsedMs` and ordered `results`. Each successful entry includes its 1-based `index`, `status=success` and `elapsedMs`. Masking, counts and pagination are per result. For the overview omit `resultIndex`, `offset` and `limit`. To fetch one completed set, call `get_query` with `connection`, `task`, `resultIndex` and optional `offset` / `limit`. `cancel_query` targets the whole task. A failure stops the batch. Inspect `isError`, `code` and `failedAt` when present. After execution starts, earlier complete sets remain pageable on ordinary errors (`status=partial`); failed or `not_executed` entries cannot be paged. Exhausting the shared cache skips remaining statements with `result_too_large`. If a set exactly fills the row or byte budget it stays complete (`sourceTruncated=false`), but no subsequent statement runs. A completed set keeps the original timing even when a later query fails. Cancellation or revocation blocks further delivery. No SQL or parameters are stored in task history.

**Single reads.** `run_query` selects its first page starting at the zero-based `offset` within the captured result. An offset cannot extend the capture limit. `start_query` returns a task. For both, use `get_query` on the same connection and client. Wait between checks while `done=false`. Pages default to 500 rows and accept up to 10,000. Encoded blocks can shorten a page near 4 MiB. `count` counts returned rows. `cachedRows` counts retained rows. `hasMore` indicates another cached page. Use `nextOffset` with the same `task` to read it without reissuing SQL. A query caches up to 50,000 rows or 64 MiB. `sourceTruncated=true` means the cached prefix is incomplete even on the last page. `truncated` is true for either condition. `compact=true` removes redundant response metadata and preserves pagination and masking information.

Set `timing=true` on `run_query` or `get_query` to include `timing` on a completed page. Values are elapsed microseconds measured inside the background service. `connection` is `fresh`, `reused` for an idle metadata or standby session, `reset` after a user query or plan, or `sqlite`. `dispatchUs` covers admission to worker entry. `setupUs` covers authorization, connection preparation and work before the driver starts. `driverUs` includes parameter binding, execution, transfer from the engine, decoding and caching. `firstRowUs`, if present, is the time to the first decoded row within `driverUs`. `pageUs` covers decoding and masking this page. Reading a later page keeps the original query measurements. JSON serialization, bridge I/O and client processing are outside these intervals.

Additional diagnostics are optional for compatibility with older services. A missing field means unknown. Each duration is zero when the corresponding stage did not run or took less than a microsecond.

| Field | Meaning |
|---|---|
| `connectionState` | `fresh` opens MySQL or MariaDB on demand. `sqlite` opens a local file or demo. `ready` uses a clean session. `resetReady` finds a completed reset. `resetWait` waits for background cleanup. `resetInline` means this borrower performed the cleanup itself. The last three map to `connection=reset`. |
| `poolWaitUs` | Time spent waiting for or performing a reset on this request. Included in `setupUs`, even if cleanup failed and a new connection was needed. |
| `connectUs` | Time spent opening a connection during this request, within `setupUs`. Background standby login is excluded. |
| `resetUs` | Reset command duration for the reused session, including authentication on older servers. |
| `restoreUs` | Duration of the corresponding session setup and verification. |

`resetUs` and `restoreUs` describe the last successful cleanup of the connection used by this query. Both can overlap earlier work and `poolWaitUs`. Do not add them to the request time. Use `poolWaitUs` to measure the delay the caller experienced.

**Optional operations.** Check `operations` on the selected connection. All three flags default to false, including on writable connections. They require `scope=read` or `scope=write`. `readOnly` describes SQL writes, not these independent capabilities. The desktop manages them via `mcpOperations`; changing base access clears them.

- `processList` allows the fixed MySQL/MariaDB `process_list` report: `ID`, `USER`, `DB`, `COMMAND`, `TIME`, `STATE`. It excludes the reporting connection and does not request client addresses or SQL text. The grant does not allow raw process data. Query, plan, sample, count and export tools return `operation_denied` for recognized direct references to process sources, including `information_schema.PROCESSLIST`, `performance_schema.threads` and `sys.session`. The check does not expand views or inspect their dependencies. Restrict indirect access with database grants.
- `killQuery` additionally requires `processList` and a writable profile. `kill_query` previews an active foreground statement by `process_id` and returns its user and current database. Both calls require a visible process and a matching thread and active event in `performance_schema`. Confirmation uses the original dedicated control session. A dropped session, a missing or changed session marker, a server identity mismatch or a changed target invalidates the preview. There is no reconnect or retry. Rechecking a statement and issuing `KILL QUERY` by process ID are not atomic. `stopRequested=true` confirms acceptance, not cancellation or rollback. Use `cancel_query` for the client's own tasks.
- `exportResults` permits `export_results` to run one restricted read after approval. `path` is a new file name (up to 180 UTF-8 bytes), not an absolute or relative directory. Match `.json` (default) or `.csv` to `format`, or omit `path` to generate a name. The returned `path` is relative to the private service root, under `Exports/`. JSON preserves ordered `columns` and `rows`, including duplicate column names and nulls. CSV uses CRLF and protects potential formulas, including headers, with a leading apostrophe. Both formats apply column-name masking. Existing destinations and clipped results are refused. The service checks that the original private directory is still in place before staging and publishing. A known failure before publication returns an error. A missing confirmation reply remains an unknown outcome. Success reports `rowsExported`.

For `kill_query` and `export_results`, omit `confirmation` to obtain `preview=true`, `confirmation` and `expiresIn` (60 seconds). Show the target, action, SQL and parameters where applicable, and the actual destination. After user approval repeat the exact original arguments on the same client, adding only `confirmation`. Do not substitute the returned export path for an omitted or relative input name. The handle is single-use, not proof of user consent. It is scoped to the client, profile versions and request. Service restart, revocation, replacement of temporary credentials or eviction (32 pending previews per service) invalidates it. Memory pressure and `schemaTrim` also close pending control sessions, invalidating their stop previews. A completed submission returns `preview=false`. If an acknowledgement is lost, verify the outcome locally. Never repeat the operation automatically.

**Writing data and schema.** The `execute_sql` tool replaces `write_row`. For `sql`, send a single approved statement. Pass `database` if there is no saved default. MySQL and MariaDB sessions must report the expected default database before the service prepares the statement. Use `?` with `params` for values. Supported forms include multi-row `INSERT`, `INSERT … SELECT`, `REPLACE`, upserts, `UPDATE`, `DELETE`, `CREATE TABLE`, `CREATE INDEX`, `ALTER TABLE`, `DROP TABLE`, `DROP INDEX` and MySQL/MariaDB `TRUNCATE`. The engine must support the syntax and native preparation. No scripts, transaction commands, account management, server file operations, system databases or result sets (`RETURNING`). Use the dedicated operations for processes and exports.

Ordinary single statements execute on the first call. `DROP`, `TRUNCATE`, `ALTER TABLE` with `DROP` or `TRUNCATE`, and `UPDATE`/`DELETE` without a top-level `WHERE` return `preview=true` without executing SQL. Follow the same single-use 60-second confirmation rule as above, showing the exact SQL, bound values and destination. A predicate is not a row limit. `WHERE 1=1` can still affect every row.

```json
{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"execute_sql","arguments":{"connection":"<id from list_connections>","database":"sample","sql":"UPDATE orders SET status=? WHERE id IN (?,?)","params":["ready",101,102]}}}
```

A successful execution returns `preview=false`, the effective `database`, `affectedRows` and a numeric `warnings` count (zero on SQLite). Counts are driver-reported, not a count of all trigger or cascade effects. Each call uses a dedicated connection. SQLite writes and MySQL DML use a transaction with an access recheck before commit. MySQL DDL can commit implicitly; nontransactional engines can retain partial changes. On any uncertain outcome verify the database first. Never replay automatically.

**Managed writes.** Use `execute_sql` with 1–100 `statements` and at most 32,766 parameters in total. The existing write grant applies; no new switch is needed. Each item may specify a nonnegative `expectedAffectedRows` up to 9,007,199,254,740,991. This is the database's direct affected-row count, not matched rows, distinct keys or cascaded changes. An unchanged MySQL update can report zero. A mismatch stops execution and requests rollback.

```json
{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"execute_sql","arguments":{"connection":"<id from list_connections>","database":"sample","statements":[{"sql":"UPDATE accounts SET balance=balance-? WHERE id=? AND balance>=?","params":[20,1,20],"expectedAffectedRows":1},{"sql":"UPDATE accounts SET balance=balance+? WHERE id=?","params":[20,2],"expectedAffectedRows":1}]}}}
```

Even a one-item array requires a single-use preview. This static check returns `preview=true`, `database`, `transaction=not_started`, `statementCount`, ordered summaries in `results`, `confirmation` and `expiresIn=60`. It does not open a write connection, acquire locks or predict row counts. Show the user the exact target, ordered SQL, bound values and expectations from the original request. Only after approval repeat that request on the same client, adding only `confirmation`. Changing the order, parameters, expectations or profile versions invalidates confirmation. The deadline governs confirmation, not the length of an accepted transaction.

The service opens one dedicated connection, starts a transaction, verifies the targets and prepares every statement before the first DML. Use simple same-database `INSERT INTO … VALUES`, `UPDATE … SET` and `DELETE FROM` on ordinary tables without triggers. Use simple table names (letters, digits and underscores), matching the stored case. No views, other databases, subqueries, routine calls, joins, upserts, DDL, `RETURNING` or transaction commands. In SQLite use `IN (?, ?)` rather than `IN table_name`; `VALUES` is only for the outer `INSERT` list. SQLite uses `BEGIN IMMEDIATE` and `main` only. The SQLite schema qualifier in SQL is case-insensitive, so `MAIN.orders` and `main.orders` refer to the same target. A rejected target reports `transaction_unsupported`. The direct-target check does not limit foreign-key cascades or undo consumed auto-increment values. Use trusted databases and account privileges. No transaction spans requests or shares an editor session.

MySQL and MariaDB require the requested database, an idle session with autocommit enabled in both the session variable and protocol status, `SELECT` on the targets, InnoDB and visible trigger metadata (a direct schema-wide or global `TRIGGER` grant without partial revocations).

If a proxy returns SQL `NULL` for both `@@hostname` and `@@port` with a positive `@@server_id`, the batch can run on the original connection. The proxy must preserve the transaction on that connection. A failed identity probe or a single missing address field still blocks the batch. With a hidden address, SQLPier cannot send `KILL QUERY` over a separate connection. It checks for cancellation and revoked access before each write and before commit. An in-flight statement may continue until the server responds. SQLPier never reconnects to resume a batch.

After confirmation inspect `transaction`: `not_started` means no business DML was dispatched; `committed` confirms commit; `rolled_back` confirms rollback; `unknown` requires independent verification, never automatic retry. The execution report contains `phase`, `statementCount`, `executedStatements` (attempted, including a failed statement), `elapsedMs`, and `failedAt` when attributable to a statement. `results` uses 1-based `index`, `status` (`executed`, `failed`, `not_executed`), optional expectation, elapsed time, `affectedRows` and `warnings` when available. `executed` is not a commit receipt. `committedRows` sums direct counts on commit, is zero on confirmed rollback and is absent for unknown outcomes. Errors set `isError=true`; `affected_rows_mismatch` indicates a count mismatch. A missing commit, rollback or confirmed submission receipt returns `write_outcome_unknown`, `transaction=unknown`, `retryable=false`; a lost bridge reply has `phase=delivery` and no per-item claims. A lost preview reply alone is not a submitted transaction. A commit receipt must include the effective `database`. When the request explicitly selects a database, any reported database must match it. The terminal state must agree with the phase and the number of statements attempted. If present, item statuses must agree with that count. A failed SQLite commit followed by a confirmed rollback reports `phase=commit` and `transaction=rolled_back`. The bridge treats a contradictory receipt as a lost reply. A protocol refusal before dispatch, such as `tools_changed`, still means no tool ran.

For example, after choosing the connection, find columns named like `customer_id` without enumerating every table.

```json
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_columns","arguments":{"connection":"<id from list_connections>","database":"sample","keyword":"customer_id","limit":25}}}
```

When `isError=true` the object contains `code`, `message` and `hint`. It omits raw driver diagnostics. Choose the next action based on the code.

| Codes | Action |
|---|---|
| `invalid_arguments` | Check the schema in `tools/list` |
| `not_shared`, `connection_locked` | Refresh the connection list and ask the user to turn on **Allow access** or unlock the connection in SQLPier |
| `database_required`, `database_unavailable` | Select an accessible name from `list_databases` |
| `table_unavailable`, `column_unavailable` | Check object names with `search_schema` or `describe_table` |
| `definition_unavailable`, `unsupported_engine` | Check the engine, object type, exact name and definition privileges |
| `operation_denied`, `confirmation_invalid`, `operation_failed` | Check the grant, target and preview status before requesting a new preview |
| `operation_outcome_unknown` | Verify the process or output file locally. Never retry automatically |
| `incomplete_foreign_keys` | Check the parent columns, composite keys and metadata permissions before inferring a join |
| `read_rejected` | Check `hint`, the optional `reason` and the 1-based Unicode character `position` in the supplied SQL. The generated EXPLAIN prefix is excluded. For `variable`, the message can name a recognized system variable using a fixed diagnostic label. SQL, parameters, user variable names and unrecognized names are omitted. For a batch, `failedAt` identifies the 1-based statement. A policy failure during preflight leaves every statement unexecuted. |
| `result_too_large` | Reduce the projection, page size or row count. |
| `busy`, `unknown_task`, `interrupted`, `read_failed` | Read the hint, check task ownership and availability, and avoid automatic replay |
| `scope_denied`, `write_denied` | Check the connection grant and read-only setting |
| `write_rejected` | Use a single supported DML or table/index DDL statement without returned rows |
| `transaction_unsupported` | At `phase=begin`, check the MySQL/MariaDB identity probe, autocommit and transaction status. Otherwise check the item at `failedAt` if present, the direct targets, storage engines and trigger visibility. Do not broaden grants automatically |
| `affected_rows_mismatch` | Check the driver's direct count against `expectedAffectedRows` and verify the transaction outcome |
| `write_failed` | Verify database state, SQL, bindings, constraints and privileges before taking further action |
| `write_outcome_unknown` | Do not retry. Verify the database state with the user |

The 20-second timer triggers best-effort cancellation, not a hard deadline for cleanup. A cancelled transaction with unchanged access can return `interrupted`; check `transaction` before acting. Cancellation does not prove rollback. SQL errors returned to clients omit raw server diagnostics. Local audit entries contain operation metadata. Direct diagnostics are available via `sqlpier list` and `sqlpier audit`.

### Read-only connection reuse

On a fresh MySQL or MariaDB read connection, SQLPier checks `DATABASE()` in the server identity query before sending user SQL. Only an explicit rejection of the identity query before results begin permits a separate `SELECT DATABASE()`. If the database matches but the server identity is unavailable, the read can proceed on that connection once. SQLPier then closes it.

A missing, ambiguous or mismatched database result stops the request. Ordinary reads return `database_unavailable`. When no database was selected, the expected result is SQL `NULL`. The dedicated control connections for `server_info`, `process_list` and `kill_query` previews accept no `database` argument and report connection setup failures as `read_failed`. If a proxy selects a database automatically, check its login settings.

MCP connects on demand through the running service. No editor tab or desktop database session needs to be open. Each new read reaches the database. Successful fixed metadata reads can leave an idle read-only MySQL or MariaDB connection. After `run_query`, `start_query` or `explain_query`, reuse requires a session reset, restoration of UTF-8 and read-only mode, and checks of the default database, server identity and transaction state. A failed reset discards the connection. `sample_table`, `count_rows` and `get_routine_definition` can borrow a connection once and then close it. SQLite, demo, operations and `execute_sql` do not use the read pool. Each pending `kill_query` preview holds its own control session for confirmation.

If a proxy returns NULL for both the host and port but a valid positive server ID, the original authenticated socket can still serve this client. Cross-connection cancellation and disk metadata identity require a verified endpoint. The 12 MiB MySQL packet bound applies per packet and leaves the total page and capture limits unchanged.

Connections are private to one bridge, saved profile, configuration revision, access revision and effective database. `list_databases` selects no default database. The service never borrows desktop sessions. The read pool has two idle slots in total, excluding control sessions. A target starts with a single connection. After two consecutive query checkouts each spend at least 1 ms on cleanup, the current worker can prepare a second session if a slot is free. The original connection becomes available first. Both sessions authenticate separately and run their own read-only setup. A standby that fails validation is discarded. Requests never wait for the standby login. They prefer a ready session, allowing the other to expire after 60 idle seconds. All sessions stop being eligible five minutes after opening.

A standby reservation counts against the idle limit. An unrelated target can reclaim it. Revocation, credential replacement, pool trimming and shutdown invalidate pending reservations. In-flight authentication may finish, but a late result cannot enter the pool. This policy does not share credentials, transactions or results between clients. Overlapping reads never share an executing session. A new request may wait up to three seconds for an in-progress reset. Only the original worker or the next borrower performs cleanup. Before sending a new SQL statement, a failed cleanup may be followed by a fresh connection after rechecking access. Revocation or changed credentials invalidate old connections. Replacing a temporary password blocks unsent reads and new cancellation connections on the old credentials. It cancels outstanding fixed reads locally and discards their late results even if the server keeps running them. The grant, custom queries already sent and their cached pages remain available. Failed, cancelled, clipped, timed-out or transaction-bearing sessions are not returned. A read is never replayed on disconnect. These limits do not change background task retrieval.

### Task isolation

Each stdio process creates an independent bridge ID outside the JSON-RPC message. Each HTTP session gets a separate internal owner UUID. The HTTP session header never serves as the internal owner ID. The local management socket is private and trusted. A valid bridge UUID is required. Client-supplied metadata cannot change ownership or grants. The same permissions apply to all clients of the service. Task results, cancellation and history are scoped to the stdio bridge or HTTP session and connection. A service restart discards tasks. Reauthorization does not restore revoked tasks. A replacement stdio process cannot adopt a prior process's tasks.

start_query returns a task token scoped to one client session and the authorized connection. get_query first reports done=false, then returns the same masked result shape as run_query. `cancel_query` sets the cancellation flag. Repeated requests, timeouts and revocation issue at most one control request per task. A `stopRequested` response confirms the request only. It does not confirm that the server stopped the statement or rolled back a transaction. get_query_history returns task metadata for the same principal, with no SQL text. Results belong to one bridge and connection. The queue holds up to 32 records, reaps completed entries after five minutes of inactivity on a periodic pass and may evict idle records earlier under pressure. Revocation hides records immediately and requests cancellation. In-flight workers remain accounted for until their cleanup completes. The read timeout starts after connecting. Raw CLI and GUI use a separate administration API.

### 桌面大字段读取

`ping.deferredCells=true` 表示支持查询结果分块。仅桌面非临时 `start` 可以指定 `deferCells=true`。未请求分块的任务、同步 `query` 和 MCP 继续沿用原有行限制与数据格式。`cell` 只读已缓存的字节，不执行 SQL 或改变事务。下述 `desktop.1.tableField` 是独立的首次取值入口。

「表数据」在 `desktop.1.start` 使用独立的可选提示 `tableCells=true`，要求 `confirmed=false`、符合只读策略、`transient=true` 或携带匹配原会话的有效租约。不与 `deferCells=true`、`editorRun=true`、固定管理报告或 `requestID` 共用。旧服务忽略此提示时沿用原行限制；客户端不重试 SQL。只在成功读完、裁去前瞻行后仍有分块值时，表页快照接管任务。最后一个读者结束后按 `job` 发送 `release`，不关闭借用会话。

`workspaceOpen` 和 `quickOpen` 响应的 `tableFields:1` 表示支持以下私有桌面操作，不扩展 MCP、CLI 或普通编辑器权限：

- 仅独立临时表读取可同时传 `tableCells:true` 和 `tableFields`（未投影的备用只读 SQL）。`sql` 为按列投影的列表 SQL。两条均先通过只读检查，服务在执行前根据实例身份选择其一，失败不重发。普通值原样返回；按需值的位置为 NULL，另附类型、长度和 128 字节十六进制前缀的元数据列。客户端按投影的字段序列解码并移除辅助列，不将 NULL 占位当作实际值。SQLite 的 UTF-16 库按文件编码计算文本的字节长度和前缀，驱动按 UTF-8 返回文本。此时文本随原表页进入缓存。行键含 UTF-16 文本时整行走原表页缓存，其他行的 BLOB 仍可按需读取。
- `desktop.1.tableField` 在 `cell` 参数上增加 `sql`（原表、原键、单列、`LIMIT 2` 的只读查询）、`bytes`、`binary` 和 `prefix`（原始前缀的 Base64）。只在原表任务存活、未加载且身份匹配时查库。唯一结果须与摘要一致；不对中间内容作版本保证。按原物理坐标缓存后，返回 `cell` 格式的指定分块，后续块走 `cell`。
- `desktop.1.fieldUpload` 绑定 `id/session/lease`、最近完成的预检 `job` 和将要写入的 `requestID`。首块含参数字节数数组 `sizes`，合计最多 512 MiB。可选的 `textParameters` 为等长布尔数组，逐项标明文本（`true`）或二进制（`false`），省略时全部按二进制处理。以连续 `offset` 发送不超过 256 KiB 的 `data`（Base64），回执 `next` 为下一偏移。仅写匿名暂存文件，不执行 DML。
- `desktop.1.fieldWrite` 使用 `start` 的原租约、`confirmed:true`、相同 `requestID`、`uploadJob`（预检任务号）和一条用 `?` 占位的 UPDATE。参数先新值后原值，按 SQL 出现顺序绑定。SQLite 使用 UTF-8 文本参数和 BLOB 参数，核对原值时先检查存储类型，再按数据库编码比较字节。MySQL 和 MariaDB 以不超过 256 KiB 的块发送各参数的原始字节，由 SQL 指定文本转换。参数传输阶段取消或中断不执行 UPDATE。一次受理消费完整参数，取消或失败释放预检任务。写入回执丢失只用 `receipt`/`page` 核对，不重发。旧后台不认识此操作时不得降级为普通 SQL。

分块任务的 `page(typed=true)` 同时返回 `inlineLimit`，单位为原始字节。长度达到该值的文本或二进制不计入内联行的 4 MiB 限制。缺少该值时桌面端沿用原行预算，SQL 体积、编辑器和缓存总量限制仍生效。任务失败或取消时，服务回收尚未发布的缓存尾部，已发布页可继续读取。

`page(typed=true)` 的可选 `deferredCells` 是对象数组。每项含 `row`、`column`、`bytes` 和 `kind`。行列为当前页内坐标。`kind` 可取 `text`、`binary`、`encodedText`，后者保留包含 NUL 或非 UTF-8 的文本原字节。相应 `rows` 位置仅为空串占位，绝不能当作空值或空字符串使用。该位置不再参与 `binaryCells`，SQLite 的 `sqliteTypes` 仍标记原存储类型。有分块的页不能降级为无类型读取或用 `take` 合并。

`tableCells` 的 `text` 标记可另带 `preview`，为最多 128 个 UTF-8 字节的完整字符前缀，仅用于显示。客户端合并物理块时给标记绑定原 `page`，不从标记接收页号。反向翻页、裁剪、排序和列拖动后，仍使用同一任务的原始页、行、列调用 `cell`。每次 `length` 为 1 至 262144 字节，`offset` 必须小于总字节数，末块可以短于请求。响应不暴露文件及内部偏移。调用者需核对返回位置、总长度和实际字节数。缓存上限包含分块原字节，分块随任务统一释放。读取失败不应重新发送原 SQL。
