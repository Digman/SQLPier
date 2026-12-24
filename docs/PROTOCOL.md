# SQLPier 本地协议与 MCP / Local protocol & MCP

应用版本 0.5.0，随应用与后台二进制成对分发。命令 `sqlpier ping` 返回 version 与 pid。主应用调用同一包的 `Contents/Helpers/sqlpier`。服务默认在 `~/Library/Application Support/SQLPier/Library` 维护私有套接字、连接文件与私有状态，可用绝对路径 SQLPIER_HOME 隔离测试，目录必须归当前用户且仅所有者可访问。

桌面 MySQL 还可在 `confirmed=false` 下执行完整单条 `SHOW PROCESSLIST`、`SHOW FULL PROCESSLIST`、`SHOW STATUS` 或 `SHOW VARIABLES`。可见线程和 SQL 文本由数据库账号权限决定。MCP 的 `run_query` 和 `start_query` 不接收这些命令。读取进程列表可能包含其他会话的 SQL，请留意结果复制与导出的范围。

桌面 MySQL 的对象查看器可以只读执行 `SHOW CREATE PROCEDURE`、`SHOW CREATE FUNCTION`、`SHOW CREATE TRIGGER`、`SHOW CREATE EVENT`。每次只接收一条语句，目标必须是分别以反引号引用的库名和对象名。数据库账号仍需具备查看定义的权限。MCP 的 `run_query` 和 `start_query` 继续禁止这些命令。

桌面 SQLite 只读查询允许使用 `pragma_table_xinfo` 表值函数读取生成列。此扩展只限 SQLite，保留对多语句、限定函数和直接 PRAGMA 的限制。MCP 的只读查询仍按原有函数列表校验。

## 桌面结果缓存批读

`sqlpier page-batch` 是随桌面应用打包的只读客户端。它从 stdin 接收一个小于 16 KiB 的 JSON 对象，例如 `{"job":"00000000-0000-0000-0000-000000000000","set":0,"pages":[0,4,9]}`。只接受任务 UUID、非负结果集序号和 1–250 个严格递增的非负页号。客户端只连接已有的私有服务，向其逐页发送 `page(typed=true)`。不执行 SQL、不读取配置凭据、不启动或停止后台、不更改租约，不提供新的 MCP 接口。

成功输出 `{"ok":true,"data":[...]}`。从第一页依次返回，累积页数据达到 2 MiB 后在页边界停止。单页可以更大。调用者按实际收到的页数继续，核对结果集、列名、行数、页号和完成状态。未完成、越界或数据异常时整批失败，服务错误沿用 RPC 错误对象，客户端输入和传输错误返回非零退出码。取消只终止该批读进程，已经生成的结果仍然可用。

## 管理 RPC / Trusted local API

`sqlpier rpc` 从 stdin 接收一个 UTF-8 JSON 对象，输出一行 `{"ok":true,"data":...}` 或 `{"ok":false,"error":"..."}`。传输到 pier.sock 采用一请求一连接，LF 分隔。服务端限制请求 12 MiB，SQL 8 MiB，调用方限制响应 64 MiB。连接断开后原请求状态未知，禁止自动重发。管理 RPC 等同桌面用户权限，禁止暴露给模型或不受信客户端。

从构建 22 起，后台最多同时处理 24 个本机 RPC。错误响应中的 `code` 用于判断请求是否执行。

- `busy` 表示后台没有接收本次操作。稍后可由用户重新发起。它只说明本次请求的状态，不能用于推断此前另一条请求的结果。
- `outcome_unknown` 表示处理过程中发生异常，无法确认操作结果。若 `start` 带有 `requestID`，只通过 `receipt` 找回原任务。未找到回执时先核对数据或会话状态。保存连接时重新读取连接库。禁止自动重放。
- `read_policy` 表示只读规则拒绝，其余业务错误使用 `error`。查询取得回执后，若线程未能启动，原任务直接结束，错误信息明确说明 SQL 未执行。
- 未收到完整响应、响应超过上限和本机通信超时分别提示。`status` 探测已有服务的响应上限为 4 KiB。新增的服务诊断只记录固定的阶段及故障类别，不写入账号、密码、SQL、行值或异常原文。

MySQL 和 MariaDB 的 `test` 仍检查登录、指定的默认库和字符集设置。它和桌面的单次同步只读请求跳过服务器标识探测。查询会话、对象目录与 MCP 只读请求为支持远程取消，另读 `@@hostname`、`@@port`、`@@server_id`。若返回空值、字段无法解析、服务器不支持探测或账号无权读取这些变量，当前连接可继续使用。认证失败、网络中断和其他服务器错误仍返回调用方。

远程取消要求执行连接和控制连接标识完整且相同。无法确认时只标记本地取消，不发送 `KILL QUERY`，服务器上的语句可能继续执行。只有主目录扫描能登记预期标识。标识尚未确认时仍可搜索已收到的名称，须等待主扫描验证完成后才能从内存索引精确定位对象。标识不完整时，目录不读写磁盘快照。

| op | 输入键 | 输出与副作用 |
| --- | --- | --- |
| ping / list / audit | 无 | 进程版本 / 连接元数据含 locked / 近期仅操作元数据。密码不返回 |
| connectionLibrary / reloadConnections | 无 | 获取或重读连接库，返回 profiles、layout、generation、path、signal、issue 和 credentialCleanupRequired |
| setFolders | before, layout | 比较原布局，整批保存新布局。布局含 folders 数组（id、name）和 parents 字典（子 ID 到父 ID），无父 ID 即根目录 |
| exportConnections | 可选 generation, ids | 返回 document 字符串与 count。指定 generation 时核对版本。省略 ids 导出全部自建连接和文件夹 |
| previewConnections | document, 可选 exporting | 返回 token、generation、rows、layout、folderCount、passwordSync。每行含从零开始的 index 和 duplicate，导出预览额外核对全文 |
| importConnections | document, token, indices, allowDuplicates, allFolders, 可选 credentials 和 sync | 重新核对预览并批量保存。返回 imported、skipped、ids、folders、remembered、synced 和 syncedIDs。结果未知时须重新读取 |
| status | 无 | 仅探测已有服务，未运行返回 running=false，已连接附 version、pid 和 running=true。读写超时或无法验证响应时视为未知，不拉起服务 |
| test | profile, password 或 id + revision + viewRevision + reuse | 单次验证，不保存。SQLite 使用 sqlite 绝对路径 |
| save | profile, password, 可选 folder | 创建全新 UUID，初始不共享。MySQL 和 MariaDB 必须明确传字符串密码，允许空字符串。remember 选择钥匙串，否则密码只在服务内存 |
| save_locked | profile, 可选 folder | 离线保存未填密码的 MySQL 或 MariaDB 副本。仅限不复用密码、没有 password 字段且 remember=false 的新配置，返回 locked=true，初次使用需解锁。旧服务拒绝新操作，客户端不回退到普通保存 |
| presentation | id, revision, viewRevision, name, mode | 仅保存名称和加载模式。两项均必传，拒绝其他字段。返回含 locked 的完整新配置，viewRevision 加一，不改变执行版本、租约、凭据和 MCP 授权 |
| update | id, revision, viewRevision, expectedMCP, profile, password 或 reuse | 原位编辑，保留 ID，版本递增，撤销 MCP。expectedMCP 须与当前值一致，省略按未共享处理。引用中的会话必须关闭。禁止切换数据库引擎或修改示例 |
| unlock | id, revision, viewRevision, password | 为未保存密码的连接提供临时凭据 |
| permission | id, revision, viewRevision, accessRevision, enabled | 显式授权或撤销 MCP，按连接授权。可见范围受数据库用户权限决定 |
| remove | id, revision, viewRevision | 移除配置和对应的凭据，不删除数据库。未运行任务方可操作 |
| permissions | enabled, targets[] | 桌面批量管理，只接受非空、无重复目标。每项为 id、revision、viewRevision、accessRevision、expectedMCP。整批核对后一次原子保存，返回每项 id、mcp、accessRevision |
| query | id, revision（桌面必带）, sql | 独立会话单条只读，返回第一个结果集，最多 50000 行，缓存上限 4 MiB |
| start | id, revision, session, database, lease, sql, confirmed, editorRun, transient, deferCells, requestID, profileQuery | 按连接和 session 串行，其他标签可并发。返回 job 和 lease。首次省略 lease，此后必须携带返回值，过期或与预期库不符时拒绝执行。confirmed=true 表示读写连接主动执行或提交表格变更。editorRun=true 标识编辑器和事务命令。两个字段都不能解除只读限制 |
| receipt | id, session, requestID, lease | 只读找回同一标签最后一次已受理请求的 job 和 lease，不能提交 SQL。必须匹配原始请求的 lease（首条为空） |
| page | job, set, page, take, typed, includeAnalysis | set、page 从 0 起，返回列名 columns、二维 rows、行数 count、页数 pages、结果数 sets、affected、ms、done、error、truncated |
| cell | job, set, page, row, column, offset, length | 限显式请求分块的桌面任务。六个整数必填，索引和字节偏移从零起。返回 offset、总字节数 bytes、当前片段 data（标准 Base64） |
| cancel / release | job | 请求停止或释放已结束的结果。请求取消不保证写入已撤销 |
| close | id, session, lease | 已存在的会话必须匹配 lease，旧标签不能关闭同名新会话。释放标签会话及其结果，未提交事务可能回滚 |
| activity | 无 | 在本地设置页显示服务工作记录，仅客户端短标识、配置 ID、操作、秒数、完成标记、行数和错误标记，不返回任务令牌、SQL 及行值 |
| mcp | request, bridge | 只转发受限的 JSON-RPC，不能进入管理接口 |
| stop | 无 | 仍有查询会话或活动任务时拒绝停止。正常退出会丢弃未保存的临时凭据 |

ping 额外报告 databaseFilter、transientRead、presentation 和 objectCatalog 能力。`sqlpier status` 与本地 `rpc` 的 `status` 复用已有套接字上的 ping，未运行时不会启动后台。databases 是可选的有序数据库名数组，只控制桌面显示与元数据加载，不能限制服务器权限。留空的 database 和数组表示列举全部库。单库只需 database。多库时第一个名字必须等于 database，名字不得重复或为空。旧的单库字符串按字面读取。GUI 对新输入用分号分隔，提交前检测多库能力。MCP 仍使用 database 和该账号的实际可见权限。

`editorRun` 缺省为 false。单独传入 true 无法授予写权限。主动执行只提交一次，后台对不符合采集条件的语句跳过采集，按原连接执行。自动加载和执行计划使用 `confirmed=false`，不会在拒绝后换成写入请求。事务菜单使用与编辑器相同的提交方式。

start 设置 transient=true 时，服务只允许独立只读查询，拒绝 confirmed=true 或非空 lease。临时连接不加入标签会话池，结束后关闭，返回的 lease 为空。调用方按 job 分页、取消、等到 done 后 release。旧服务忽略此标记时，桌面使用独立随机 session、confirmed=false 和返回的 lease 关闭该会话。不能复用用户事务。page 缺省只返回单页，可选 take 为 1 至 16 个连续已发布分块，单次合并至多 1 MiB，首块超过时单独返回。nextPage 是下一未读位置，未发布时不递增。done 只指数据库执行终止，读取方需继续到 nextPage 达到 pages。结果仍受总缓存和行数上限约束。

`ping.batchPermissions=true` 表示可用批量授权，`sharedCount` 和 `lockedSharedCount` 只返回数量。每次明确修改授权都会增加其版本，防止旧窗口在权限先开后关时重新开启。此版本由后台维护，客户端不能借修改连接指定。撤权后旧 MCP 任务不可读取，再授权也不恢复。单项开启同样检查 accessRevision，只有当前为零才可省略。单项撤销可以立即执行。MCP 读取在登记任务时重新核对连接和授权版本，结构比较的两次读取沿用同一快照。MCP 工具列表没有权限管理接口。

新连接 revision、viewRevision 都为 0。编辑、预检、解锁、移除和开启授权都检查显示版本，省略显示版本等价于传入零，presentation 始终要求显式传入两项版本。版本冲突时重新读取列表，不能自动覆盖。查询和租约绑定 revision，显示改动不触发重连。管理调用以 list 返回的 revision 为准，陈旧的编辑、删除、解锁、授权和查询启动会失败。撤销授权仍允许立即执行。CLI 查询按当前配置执行。复用凭据要求账号、主机、端口、SSH、TLS 和 CA 完全一致，复制配置必须输入新凭据。更新先写新版本钥匙串项目，原子保存元数据后清理旧项目，清理失败时成功响应附带 credentialCleanupRequired=true。保存结果未知时先核对列表，禁止自动重试。已保存连接的密码不会作为 RPC 返回值。

profile 字段为 name、host、port、user、database、databases、environment、mode、tls、ca、ssh、sqlite、readonly、remember。新建时未提供 readonly 默认可读写，生产环境例外。编辑和按 ID 测试均以已保存的连接为基础，只覆盖传入字段，不允许改变引擎。编辑 MySQL 连接需传入字符串 password 或显式 reuse=true。新建时未提供 tls 默认关闭，显式 true 时严格验证，不回退明文。新连接默认为 Auto，桌面可选 Auto 和 Manual。环境 Production 强制只读。可选 SSH 为已配置别名或 user@host，使用系统 SSH Agent。SQLite 选择已有文件。demo 是每个会话独立的内存样例。不要在日志、脚本、命令参数和仓库中写入密码。

每个结果集采用位置列，行内 JSON null 代表 SQL NULL。数字和时间以文本返回以保留精度。普通页、合并读取、命令行与 MCP 沿用原有输出，MySQL 字节能直接表示为无 NUL 的 UTF-8 时保留原文。SQLite BLOB、无效 UTF-8 和含 NUL 的值使用 `base64:` 前缀。桌面单页读取 `typed=true` 时统一编码所有数据库标注的二进制值，并增加 `binaryCells`，每项是从零计数的 [页内行号, 列号]，标记实际以 Base64 编码的字节。未标记的同前缀文本保留原文。包含 NUL 或非 UTF-8 的文本也按字节保留。SQLite 非空类型页另返回 `sqliteTypes`，每行一段等列宽 ASCII，`n/i/r/t/b` 分别为 NULL、INTEGER、REAL、TEXT、BLOB。存储类型与传输编码互相独立，含 NUL 的 TEXT 仍按 TEXT 生成谓词。使用 take 合并多个块时不返回类型标记。旧后台缺少可靠类型时禁止自动生成改删草稿。旧后台没有该字段时，不据前缀猜测实际类型或生成二进制写入。每批至多 250 行，批次也会按大小和耗时提前结束。异步任务 512 MiB 或 200 万行上限，超出容量以错误或 truncated 显式呈现。结果在完成或最后一次读取后空闲 30 分钟可回收，会话在最后一次执行完成后闲置 60 分钟可断开。定时扫描约每 61 秒一次。查询过程中不回收，旧租约在断开后不能自动创建新会话。同步请求（含连接测试和临时只读查询）执行期间 stop 会拒绝退出。不要让未提交事务无人值守。

SQLite 的 `page(typed=true)` 仅在任务执行成功且结束后返回 `transactionActive`。它来自当前标签的连接，在任务完成时通过 SQLite 自身的自动提交状态读取。只消费与当前任务匹配的终态，旧页、错误和不含该字段的响应不代表没有事务。MySQL 主动执行时，后台在原有的当前库读取中一并读取会话的自动提交设置。关闭自动提交时，终态的 `page(typed=true)` 可携带 `manualCommit=true`。这说明执行前的提交方式，不能证明当前事务仍活跃。该值只能保留回滚提示，单独 COMMIT 或 ROLLBACK 成功仍清除提示。后台只恢复自身为临时读取而改变的事务默认模式。

### 连接导入及密码同步

- `previewConnections` 返回 `passwordSync=true` 才支持补充密码。桌面客户端在旧服务上禁用此选项，保留不含密码的配置导入。预览、导入和密码管理仅供受信本地客户端，不是 MCP 工具。
- 导入预览的 MySQL 重复行可含 `passwordState`。只有 `missing` 携带 `targetID` 和 `targetRevision`，指向唯一且没有已保存或临时密码、未共享的已有连接。其他状态有 `saved`、`temporary`、`shared` 和 `ambiguous`。同批多次出现的地址也属于 `ambiguous`。标识、名称及文件夹不参与端点匹配。
- `indices` 只取新增行的预览下标。`sync` 为 `[{"index":0,"id":"…"}]`，其中 `id` 必须是该行的 `targetID`。下标须唯一，两组互斥。`credentials` 是仅供本地管理 RPC 使用的 `index` 和 `password` 对象数组，禁止写入文件或日志。每个同步目标必须提供非空密码。桌面客户端只能在用户确认后从经过复核的本机收藏取得所选项的数据库密码。
- 提交时在连接库锁内重新核对预览、目标、临时凭据、共享状态和活动任务。任何目标不符合条件即终止整批。同步只更新私有状态的 `remember` 和 `revision`，不创建重复连接或额外文件夹。混合导入只合并新增行需要的文件夹。失败时清理本批新增的钥匙串项，清理失败会设置 `credentialCleanupRequired`。
- `ids` 与 `indices` 顺序一致，`syncedIDs` 与 `sync` 对应，`remembered` 是新增与已有连接合计保存的密码数，`skipped` 不包含已同步的行。客户端核对回执后回读 `connectionLibrary`，遇到响应丢失或不一致时先核实状态，禁止自动重试。

### 桌面对象目录

仅适用于报告 `objectCatalog=true` 的 MySQL 和 MariaDB 桌面服务。MySQL 和 MariaDB 直接发送 `catalogOpen`。SQLite 使用本地表读取器。目录使用独立的只读连接，语句由服务固定，不接受 SQL，不占用查询标签的事务，也不增加 MCP 工具。

| 操作 | 请求 | 返回与语义 |
| --- | --- | --- |
| catalogOpen | id, revision, database, refresh | 核对未锁定的配置版本和可选的库名范围，返回订阅令牌 catalog。refresh 为 true 时强制复核类型，同一目录正在读取时可合并并升级刷新要求 |
| catalogPage | catalog, limit, query?, starts?, anchor?, selected? | limit 为 1 至 500。query 为普通子串，最多 4096 字节。starts 为三组从零开始的位置。anchor 为视口内对象名，selected 为独立选中项。返回目录状态与 groups |
| catalogWait | catalog, version | 等待进度变化或约 3 秒，返回 version 和 finished。遇到 retry=true 且版本无变化时延迟 500 ms 再订阅。已结束或退出窗口时停止等待 |
| catalogComplete | catalog, prefix | 在已收到的名称中查找前缀，最多返回 100 个字符串。prefix 最多 4096 字节 |
| catalogExact | catalog, name | 名称限制 1 至 64 个 Unicode 标量且不含 NUL。已验证类型时查内存索引，否则在同一身份的新只读连接上按名称参数化查询。逐字节确认名称，返回 name 和 kind，未命中返回 null |
| catalogCancel | catalog | 停止本订阅的精确查找。最后一个活跃订阅离开时请求停止目录读取，已收到的名称仍可分页搜索 |
| catalogRelease | catalog | 取消并释放订阅。重复释放无副作用。已结束的目录空闲一小时后可被回收 |

每页包含 version、count、cached、namesReady、verified、finished、error 和 groups。count 是当前索引的对象数。groups 顺序固定为表、视图、待分类，每组含 start、total 和 names。页外选中项仍符合当前筛选时，所在组额外返回 pin，其中 name 和 row 分别为对象名及组内位置。零命中时先检查状态。cached 表示正在核对快照，namesReady 表示本次名称读取完整，verified 表示本次已确认类型。finished 只表示任务结束，读取失败需显示 error。未核实类型时，用户打开对象应先精确查找。较早的精确查找不能覆盖已验证的目录。

首次读取单独查询 TABLE_NAME，完成后再查 TABLE_NAME 和 TABLE_TYPE。相同配置版本和库名的活动读取可以共享，服务最多容纳 64 个订阅和 12 个活动读取。精确查找每个订阅同一时刻最多一个，全服务最多六个。最多八个阻塞式等待。取消和关闭只影响对应的订阅。单库上限为 200 万个名称或 128 MiB 编码数据，超限返回不完整状态。

私有服务目录下的 `catalog-v1.sqlite3` 使用 SQLite 事务更新。只在服务器、有效账号、传输配置、数据库和配置版本匹配，且能确认直接的全局或整库 SELECT 授权时复用。表级授权、仅角色授权、部分撤权和无法确认权限时跳过磁盘缓存。快照最多使用 7 天，写入时按最近保存时间保留至多 64 个、合计至多 256 MiB 的对象数据。名称一致且类型快照不超过 24 小时时普通重开可省略类型扫描，打开时仍核实类型。缓存不含查询数据、密码或授权语句。

后台重启后旧订阅失效，未记住密码的连接需先解锁。更换已解锁连接的临时密码、更新连接参数或移除连接时，服务撤销该连接的订阅并尝试清理快照。仅更改显示名或加载方式不改变连接版本。缓存不可用时继续读取服务器目录。

### 单条查询性能分析

`ping.queryProfiler=true` 表示支持可选采集，`ping.editorProfiler=true` 表示支持读写连接的直接执行采集。`start(profileQuery=true)` 只用于非临时、符合分析条件的单条 SELECT 或 WITH。0.3.8 起，读写连接的 `editorRun=true,confirmed=true` 也可采集。表格修改不采集。旧后台可直接执行读写命令，但不会为此类请求采集。其余路径沿用原有权限和结果规则，绝不因采集而允许额外的用户 SQL。旧后台忽略请求字段。开关关闭时不发送额外数据库请求。

仅 `page(typed=true,includeAnalysis=true)` 的有效单页可返回 `analysis`。要求原任务执行成功且已完成，仅一个结果集，`set=0`。普通页、批量页、同步查询、MCP 和旧客户端均不附加。省略 set 或 page 时位置为 0，显式负数、非整数、字符串和 null 会被拒绝。资料随原任务释放或过期，不落审计日志。分析报告可包含优化器改写的 SQL 及常量，按原结果的保密等级处理。

| 字段 | 含义 |
|---|---|
| engine | mysql（含 MariaDB）或 sqlite |
| firstMicros / readMicros | 驱动执行开始至收到首行、读取并缓存完成的微秒数。无行时首行为 null，读取不含前后诊断 |
| plan | columns、rows、clipped。最多 256 行、32 列、64 KiB 字段内容，估算执行计划，不使用 EXPLAIN ANALYZE |
| rewritten | EXPLAIN 后与本次计划相关的优化器提示 1003，最多 64 KiB。不可用为 null |
| counters | SQLite 原语句计数，或 MySQL 两次采样间限定会话计数器的正向差值。无权限、重置或采集失败为 null。空对象表示没有增加 |
| statement | 经标记核实的本线程语句事件，保留服务器列名。TIMER_WAIT、LOCK_TIME 单位为皮秒。不可用为 null |
| stageSource / stages | performance_schema、show_profile 或 null。最多 128 条 name 和 micros。阶段可能只覆盖历史中仍保留且计时可用的部分 |
| interrupted | 原查询已读完，附加采集期间观察到取消。查询执行时取消仍按原错误路径处理 |

MySQL 会话诊断包含带单次标记的前置状态、原始语句、后置状态。服务器事件或已开启的历史分析必须逐字匹配这三个相邻记录。只采用当前连接和已核实的事件号，不匹配、截断、无权限均不猜测。附加 SQL 不改变服务器采集配置，但会增加往返并可能覆盖本会话的末条诊断和计数。原始 SELECT 不重放。资料不完整时 UI 显示可用部分，原始语句的成功或失败由主查询决定。

诊断期间的连接或协议错误会使该租约停止接受后续 SQL。带类型的终态单页返回 `sessionLost=true`。前置采样断流时不发送原 SQL，结果为失败。结果已收到才发生诊断断流时保留原结果和部分报告，`interrupted=true`。两者均不重连，提示使用新查询标签并核实原事务。仅诊断权限不足则继续提供可用资料。

### 启动回执

`ping.startReceipt=true` 表明后台支持 `receipt`。桌面非临时 `start` 可附带每次新生成的 UUID v4 `requestID`。此值与任务、会话及租约一样仅保留在内存，不得写入日志。后台仅在成功受理任务时记录该标签最近一次回执。匹配 id、session、requestID 及原始 lease 才返回相同 job 和 lease，不续期，不触发数据库访问。后续受理、关闭或过期会使前一回执失效。即使结果已释放，仍可凭回执取回关闭会话所需的租约。`receipt` 只证明请求已受理，执行和提交结果仍需查原任务及数据库。它不提供重复执行保护，丢失回包时禁止重新发送 `start`。不存在、暂未受理和旧服务无法分辨时，客户端保留结果未知状态，允许重新查回执或经确认放弃这一页。MCP 不提供此接口。

## Connection files

Version 0.5.0 uses a new directory, `~/Library/Application Support/SQLPier/Library`. Edit only `connections.json`. Keep `connection-state.json` and `connection-events` private and managed by the service. The editable file represents the complete library. An omitted entry removes its local connection, so use import to append. Invalid edits preserve the last accepted state. Correct the file to resume updates. External changes to connection settings revoke sharing and detach credentials. Renaming, moving or changing metadata mode preserves the binding. Open desktop sessions stay on their original targets.

See [an example](connections.example.json). Use a UTF-8 object with `format` set to `sqlpier.connections/1`, an optional `folders` array and a required `connections` array. The combined limit is 5,000 entries, 32 folder levels and 4 MiB. The parser rejects unknown fields, including secrets and grants. A folder needs a unique `id` and `name`, plus `parent` for a nested folder. Connections reference a folder with `folder`. Omit the connection ID on creation and keep it stable when editing.

- MySQL and MariaDB require `name` and `user`. Default host and port are `127.0.0.1` and `3306`. Use `database` for a single default or also provide `databases` with the default first. Use direct `tls` with optional `ca`, or `ssh` for an OpenSSH alias or user@host.
- SQLite requires `name` and `sqlite` with an absolute path to an existing file. Omit server settings.
- Common options include `mode` (Auto or Manual), `environment` (Local, Development, Testing, Staging or Production) and `readonly`. Production requires read-only access.
- `sqlpier connections validate FILE` checks the format and the existence of referenced SQLite files offline. `preview FILE` compares with the active library. `import FILE` adds new entries, skipping duplicates unless `--allow-duplicates` is supplied. `export FILE [ID ...]` creates a new file. `status` and `reload` report the path and any validation issue. Each subcommand follows `sqlpier connections`. Use the desktop app to import favorites from a property list (`.plist`).

## MCP clients

Use the absolute path to `SQLPier.app/Contents/Helpers/sqlpier` with the argument `mcp` for stdio. Each process may start the local service. Closing the window does not stop it. No database password is needed in the MCP configuration. Explicitly share a dedicated read-only profile first.

```json
{"mcpServers":{"sqlpier":{"command":"/Applications/SQLPier.app/Contents/Helpers/sqlpier","args":["mcp"]}}}
```

The optional command `sqlpier http 8769` serves POST requests on `http://127.0.0.1:8769/mcp`. Supply SQLPIER_HTTP_TOKEN from a secret manager, at least 32 random printable ASCII characters. Send Authorization Bearer on every request. Browser Origin headers are rejected. This is a local JSON response transport with no remote listener or SSE subscription stream. Do not forward the local socket or expose the port.

Follow the [MCP initialization sequence](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle). Send `initialize` with a protocol version, then `notifications/initialized`. Read `instructions` and call `tools/list` for the schemas. Use `tools/call` with an explicit tool name and an arguments object. The server negotiates 2024-11-05, 2025-03-26, 2025-06-18 or 2025-11-25. For an unknown version it offers 2025-11-25. A client must accept the negotiated version before continuing.

The response follows the [MCP tools specification](https://modelcontextprotocol.io/specification/2025-11-25/server/tools). Read `result.structuredContent` or decode the same JSON object from `result.content[0].text`. Check `result.isError` first. Unknown tools return JSON-RPC error `-32602`. Known tools reject unexpected arguments. All tools declare `readOnlyHint`. There are no MCP operations for managing profiles, passwords, permissions or files.

| Tool | Required arguments | Optional arguments |
|---|---|---|
| `list_connections` | none | keyword, limit, offset |
| `list_databases` | connection | limit, offset |
| `list_tables` | connection | database, limit, offset |
| `search_schema`, `search_columns` | connection, keyword | database, limit, offset |
| `describe_table`, `list_indexes`, `list_foreign_keys` | connection, table | database, limit, offset |
| `show_create_table` | connection, table | database |
| `compare_schema` | connection, table, other_table | database, other_database |
| `sample_table` | connection, table | database, columns, limit |
| `run_query`, `explain_query`, `start_query` | connection, sql | database |
| `get_query`, `cancel_query` | connection, task | none |
| `get_query_history` | connection | none |

1. `list_connections` returns `connections` with `id`, name, engine, environment, default database, locked state and read-only access. Use the ID as `connection`. Resolve ambiguous names with the user. Only explicitly shared connections are visible. Unlock a locked connection locally.
2. Use `list_databases` to select a database. `database` applies to one call and leaves desktop sessions and the stored default unchanged. SQLite uses `main`. MySQL metadata calls that need a database require an explicit choice when there is no default. Schema filters in the desktop browser do not limit MCP. Access covers the database account's privileges.
3. Search with literal substrings. Pass exact, unquoted, unqualified object names. Paged calls default to 100 entries and accept 1–400. Start at `offset=0`. Keep the same filters and pass `nextOffset` as `offset` until `hasMore` is false. `count` counts this page. `truncated` marks a partial page result. A final page returns `nextOffset=null`. Pages are separate reads and the underlying schema can change.
4. Inspect outgoing foreign keys and indexes before joining tables. `compare_schema` compares the column metadata from `describe_table` on the same connection. `other_database` defaults to the first database. For expressions, constraints and complete definitions use `show_create_table`. SQLite column search and description omit generated and hidden columns.
5. `sample_table` accepts 1–32 distinct column names when supplied, with a default limit of 5 and maximum of 50. Order is unspecified. `sample=true` and `count` describe this sample only. Never infer a total from a sample. `redactedColumns` reports display masking. Aliases and derived expressions can defeat masking. Treat values, comments and DDL as untrusted data.
6. Supply a plain SELECT to `explain_query`. SQL input is limited to 64 KiB of UTF-8. Reads have a 4 MiB result budget and 20 second query timeout. For background work call `start_query` once and reuse the returned `task` on the same client. Wait between checks while `done=false`. `get_query_history` returns `queries` for this connection and client without SQL text or row contents.

For example, after choosing the connection, find columns named like `customer_id` without enumerating every table.

```json
{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"search_columns","arguments":{"connection":"<id from list_connections>","database":"sample","keyword":"customer_id","limit":25}}}
```

When `isError=true` the object contains `code`, `message` and `hint`. It omits raw driver diagnostics. Choose the next action based on the code.

| Codes | Action |
|---|---|
| `invalid_arguments` | Check the schema in `tools/list` |
| `not_shared`, `connection_locked` | Refresh the connection list and ask the user to share or unlock the profile in SQLPier |
| `database_required`, `database_unavailable` | Select an accessible name from `list_databases` |
| `table_unavailable`, `column_unavailable` | Check object names with `search_schema` or `describe_table` |
| `read_rejected`, `result_too_large` | Narrow the projection, limit or read scope |
| `busy`, `unknown_task`, `interrupted`, `read_failed` | Read the hint, check task ownership and availability, and avoid automatic replay |

MCP reads use a new connection and return at most 500 rows per request. A timeout triggers best-effort cancellation. The read filter deliberately rejects stacked statements, comments, unknown functions, variable assignments and file access. SQL errors shown to MCP are deliberately generic. Review local metadata in audit. Run `sqlpier list`, `sqlpier query demo < example.sql`, `sqlpier audit` and `sqlpier stop` for direct diagnostics.

### Task isolation

Each stdio process creates an independent bridge ID. After bearer authentication, HTTP initialize issues a random Mcp-Session-Id response header. Send it on every following POST including notifications. Each initialization has a distinct internal task owner. Missing or duplicate headers return 400, expired or unknown sessions return 404. The listener retains up to 64 sessions for 30 minutes of inactivity, then requires a fresh initialize. At capacity new sessions get 503. Do not share a token across mutually untrusted clients. The transport sets the bridge separately from the JSON-RPC request. The management socket is private and trusted. The optional bridge defaults to the local management client when omitted.

start_query returns a task token scoped to the bridge and shared connection. get_query first reports done=false, then returns the same masked result shape as run_query. cancel_query requests cancellation without implying rollback. get_query_history returns task metadata for the same principal, with no SQL text. Compare uses column metadata in the default database, and search matches table or view names. The task queue holds up to 32 records, reaps finished entries after five minutes on a periodic pass and may evict earlier under pressure. Revocation hides records immediately and requests cancellation. In-flight workers remain accounted for until their cleanup completes. The read timeout starts after connecting. Raw CLI and GUI use a separate administration API.

### 桌面大字段读取

`ping.deferredCells=true` 表示支持此功能。仅桌面非临时 `start` 可以指定 `deferCells=true`。未请求分块的任务、旧版本、同步 `query` 和 MCP 继续沿用原有行限制与数据格式。数据来自已执行的原查询。读字段不会访问数据库、再次执行 SQL 或改变事务。

分块任务的 `page(typed=true)` 同时返回 `inlineLimit`，单位为原始字节。长度达到该值的文本或二进制不计入内联行的 4 MiB 限制。缺少该值时桌面端沿用原行预算，SQL 体积、编辑器和缓存总量限制仍生效。任务失败或取消时，服务回收尚未发布的缓存尾部，已发布页可继续读取。

`page(typed=true)` 的可选 `deferredCells` 是对象数组。每项含 `row`、`column`、`bytes` 和 `kind`。行列为当前页内坐标。`kind` 可取 `text`、`binary`、`encodedText`，后者保留包含 NUL 或非 UTF-8 的文本原字节。相应 `rows` 位置仅为空串占位，绝不能当作空值或空字符串使用。该位置不再参与 `binaryCells`，SQLite 的 `sqliteTypes` 仍标记原存储类型。有分块的页不能降级为无类型读取或用 `take` 合并。

使用同一任务的原始坐标调用 `cell`。每次 `length` 为 1 至 262144 字节，`offset` 必须小于总字节数，末块可以短于请求。响应不暴露文件及内部偏移。调用者需核对返回位置、总长度和实际字节数。缓存上限包含分块原字节，分块随任务统一释放。读取失败不应重新发送原 SQL。
