# SQLPier 命令行

> 本文适用于 SQLPier 0.12.2。0.11.0 发布包只提供文末的旧命令。客户端和本机服务的版本、构建号及协议须匹配。应用内可执行文件为 `SQLPier.app/Contents/Helpers/sqlpier`，示例假设它已在 PATH 中。`--help`、`-h`、`--version` 和 `-V` 可离线使用。`sqlpier --version` 显示 `CLI protocol 2`，这里的数字是本机协议版本，与应用的发布版本和 JSON 结果中的 `version` 分开。

终端和桌面使用相同的本机用户身份、收藏、解锁状态、只读属性及数据库账号权限。无需启用 MCP 共享。关闭或调整 MCP 授权只影响 MCP 客户端。在 Shell 中调用 SQLPier 的自动化程序也具有本机权限，请只向可信程序开放。连接、查询和事务由各自的会话持有，不会接管桌面标签页。

## 安装命令

先把应用移到准备长期使用的位置，再到「设置 → 通用 → 命令行」点击「安装命令」。SQLPier 在当前用户的 `~/.local/bin/sqlpier` 创建符号链接，指向当前应用的 `Contents/Helpers/sqlpier`。同一路径更新应用后，命令也随之更新。只有点击安装时才创建缺少的目录，不修改 Shell 配置或系统目录。

安装后在终端用 `command -v sqlpier` 检查实际选中的命令，用 `sqlpier --version` 核对版本。如果终端找不到命令，可以直接运行 `~/.local/bin/sqlpier`，或把 `~/.local/bin` 加入当前 Shell 的 `PATH`。例如在 zsh 中运行 `export PATH="$HOME/.local/bin:$PATH"`。

同名文件、失效链接和指向其他应用的链接都会保留。用「在访达中显示」检查现有项目。移动应用后如需重装，先核对并移走旧链接。卸载命令也只需移除这个链接。目录不可用或没有写权限时，仍可直接运行应用中的可执行文件。

## 查找帮助

`sqlpier -h`、`sqlpier --help` 和 `sqlpier help` 列出分组命令、选项和常用示例。把帮助放在子命令后或用 `help` 指定主题，可以离线查看具体用法。帮助不启动服务、不连接数据库，也不读取 SQL 输入。

```sh
sqlpier query -h
sqlpier connections --help
sqlpier connections add --help
sqlpier help connections add
sqlpier help write
```

## 快速开始

```sh
sqlpier                                  # 在终端进入交互模式
sqlpier -c demo                          # 直接连接
sqlpier -c demo -e 'SELECT 42'           # 查询一次
printf 'SELECT 42' | sqlpier -c demo     # 非交互查询
sqlpier find 商城
sqlpier ls --format markdown
```

在终端中只给连接或格式参数也会进入交互。进入后用 `\l 商城` 查找连接，核对结果后输入 `\c #1` 选第一项，省去复制长 ID。输入来自管道时必须指定连接，避免误选目标。单独运行 `sqlpier` 且标准输入不是终端时显示帮助。`shell` 强制要求终端。省略子命令时，`-e`、`-f` 和 `--request` 表示一次只读查询。

如果提示 `cli_unavailable`，先用 `sqlpier --version` 核对客户端，再检查正在运行的 SQLPier 服务。若旧版仍在运行，请先处理未完成的事务、查询和未保存的编辑，再正常退出旧版并启动配套版本。命令行不会自动替换正在使用的服务。

### 命令速查

下表省略 `sqlpier` 和通用选项。除连接管理、跨库复制和未连接终端外，用 `-c ID` 或 `--connection ID` 选择收藏。涉及库时用 `-d DB` 或 `--database DB` 覆盖默认库。表中最后一列便于已有工具调用方迁移，命令不经过 MCP 客户端。

| 命令 | 用途与主要参数 | 对应业务操作 |
| --- | --- | --- |
| `connections list`、`ls`、`connections search 词`、`find 词` | 所有收藏或按名称、默认库搜索 | `list_connections` |
| `connections show ID`、`connections test ID` | 核对版本、权限和连通性 | 本机连接管理 |
| `connections add --request`、`connections update ID --request`、`connections remove ID --request`、`connections unlock ID --request` | 从标准输入读取管理请求 | 本机连接管理 |
| `databases`、`dbs` | 账号可见数据库 | `list_databases` |
| `tables`、`tables --search 词` | 表和视图，搜索支持 `--match literal` 或 `--match all` | `list_tables`、`search_schema` |
| `columns 词` | 按列名及支持的注释搜索，同样支持 `--match` | `search_columns` |
| `describe 表`、`desc 表` | 字段和类型 | `describe_table` |
| `ddl 表` | 建表或视图定义 | `show_create_table`、`get_table_ddl` |
| `views`、`procedures`、`functions`、`triggers` | 枚举对象 | `list_views`、`list_procedures`、`list_functions`、`list_triggers` |
| `definition 类型 名称` | `view`、`procedure`、`function`、`trigger`、`event` | `get_routine_definition` |
| `indexes 表`、`foreign-keys 表` | 外键可加 `--direction incoming`、`outgoing` 或 `both` | `list_indexes`、`list_foreign_keys` |
| `context 表 [表 …]` | `--include-ddl`、两表 `--include-path`、`--if-fingerprint 指纹` | `get_table_context` |
| `compare 表 另一表` | 可加 `--other-database 库`、`--full` | `compare_schema` |
| `count 表`、`sizes` | 精确计数和容量估算。计数可能扫描全表 | `count_rows`、`table_sizes` |
| `sample 表` | 可重复 `--column 列` 选择投影，默认 5 行 | `sample_table` |
| `server-info`、`processes` | 服务器信息、可见线程 | `server_info`、`process_list` |
| `explain`、`query` | 传入原始 SELECT 获取计划，或执行单读和有序批读 | `explain_query`、`run_query` |
| `start`、`get 任务`、`cancel 任务`、`history` | 后台读、缓存页、请求停止、历史 | `start_query`、`get_query`、`cancel_query`、`get_query_history` |
| `write -d 库` | 单条增删改、表和索引 DDL 或同库受管事务 | `execute_sql` |
| `kill 线程号` | 核对后仅终止该条语句 | `kill_query` |
| `export` | 导出一次只读查询，可选 `--file-format json` 或 `csv`、`--path 文件名` | `export_results` |
| `copy`、`copy --request` | 预览跨库复制计划，确认后执行（开发版） | 本机跨库复制 |
| `shell` | 独立的交互式 SQL 会话，支持事务 | 本机编辑器 |

MySQL 与 MariaDB 支持例程、容量估算和进程操作。SQLite 支持视图和触发器，数据库固定为 `main`。不支持的操作明确报错，不自动更换目标或改写 SQL。目录及查询中支持精简结果的操作可加 `--compact`。

## 发现连接和对象

```sh
sqlpier connections list
sqlpier connections search 商城
sqlpier connections show demo
sqlpier connections test demo
sqlpier databases -c demo
sqlpier tables -c demo -d main --search order
sqlpier describe -c demo -d main orders
```

- 连接列表返回收藏的 ID、名称、环境、引擎、默认库和锁定状态。搜索匹配名称和默认库，忽略大小写。零匹配返回空列表，同名保留各自 ID。测试只核对连通性，不保存连接或修改授权。
- 先核对 ID、环境、库、锁定状态及权限。执行时 `-c` 必须传明确 ID。匹配有歧义时先选择，不能取第一项、活动标签或上一次使用的 ID。
- `-d` 指定本次调用的默认库。SQLite 仅接受 `main`。MySQL 和 MariaDB 未指定时沿用收藏的默认库。需要库名却没有默认库时显式给出。默认库不会缩小账号的跨库权限。
- 连接和对象列表支持 `--limit` 和从零开始的 `--offset`。默认每页 100 条，范围 1–400。续页保持同一连接、库和过滤条件，使用返回的 `nextOffset`。目录内容可能在两次调用间变化。

### 收藏管理

`connections show ID` 提供 `revision`、`viewRevision`、`accessRevision` 和 `mcp` 供核对。新增、修改、删除和解锁命令均从标准输入读取一个 JSON 对象，拒绝重复字段和不支持的字段。用受保护的输入管道传递密码，避免放入参数、历史或日志。仅在新建或更新技术参数时选择是否将密码保存在钥匙串中。修改前核对目标，`connections update` 会重新保存连接并撤销旧 MCP 共享，即使请求只改了名称。仅整理显示信息并希望保留共享时，请使用桌面的重命名操作。

- `add` 传 `{"profile":{"name":"本地示例","sqlite":"/tmp/example.sqlite","readonly":true}}`。使用已存在的 SQLite 文件。MySQL/MariaDB 在 `profile` 内填写 `host`、`port`、`user` 等[连接设置](PROTOCOL.md)，另在顶层提供 `password`。可选顶层 `folder`。
- `update ID` 传 `{"revision":0,"viewRevision":0,"accessRevision":0,"expectedMCP":false,"profile":{"name":"示例二"}}`。未指定字段保持不变。远程连接明确提供新密码，或在认证端点未变时传 `"reuse":true`。
- `remove ID` 传 `{"revision":0,"viewRevision":0}`。仅删除收藏及其托管凭据，保留数据库。`unlock ID` 在相同版本字段之外提供 `password`，仅解锁当前服务。
- 示例中的版本值仅作演示。操作前从对应连接读取，遇到冲突先重新核对。管理命令不会启用 MCP 授权。

## 查询与任务

```sh
sqlpier query -c demo -d main -e 'SELECT 42 AS answer' --format table
sqlpier query -c demo -f report.sql --format markdown
sqlpier query -c demo --format json < report.sql
sqlpier explain -c demo -e 'SELECT 42'
```

`-e`、`-f`、`--request` 三选一。只读查询在非交互环境中省略三者时，从标准输入读取 SQL。在终端中显式指定 `query` 时要选择一种输入方式。普通 SQL 输入只接收一条只读语句，拒绝空白、堆叠语句和写操作。文件仅作为单条 SQL 的输入。需要传值时使用 `--request`，从标准输入读取一个 JSON 对象，使用原生参数绑定。大整数和精确小数以字符串传入。标识符单独核对。

下例假设 `ID` 来自本次连接列表，目标是示例库 `shop`。自动化命令不需要 MCP 客户端或 MCP 初始化。

```sh
sqlpier connections search 商城
sqlpier databases -c "$ID"
sqlpier tables -c "$ID" -d shop --search order
sqlpier describe -c "$ID" -d shop orders
sqlpier query -c "$ID" -d shop --request <<'JSON'
{"sql":"SELECT id, status FROM orders WHERE id = ?","params":[101]}
JSON
```

`query --request` 和 `start --request` 从标准输入读取一个 JSON 对象。单条传 `sql` 和可选的 `params`，批量把数组放在 `statements` 字段中。直接传数组、批次数量越界或单项 `limit` 无效时返回 `invalid_arguments`，提示批次要求并给出对象示例。

```sh
echo '{"statements":[{"sql":"SELECT 1"},{"sql":"SELECT 2"}]}' | sqlpier query -c demo --request
```

每批 1–32 条有序只读语句，使用同一连接，不保证快照一致性。每项可带参数和行数上限，例如 `{"sql":"SELECT ?","params":[42],"limit":1}`。失败时检查每项状态。`sql` 和 `statements` 互斥，不能传入 SQL 脚本。

批读返回概览，每项默认最多展示前 500 行。首批数据共享约 4 MiB 的输出预算，超出预算的结果标记 `deferred=true`。批读不接受顶层 `--limit` 或 `--offset`。对 `hasMore=true` 的结果，用概览中的 `task`、该项的 `index` 和 `nextOffset` 续读。例如第一项的下一页从 500 开始时，执行 `sqlpier get -c "$ID" "$TASK" --result-index 1 --offset 500`。延迟返回的结果从偏移 0 开始。表格和 Markdown 会按结果分别提示续读位置和源数据截断。两者同时出现时，继续翻页只能取回已缓存的部分，不能补回超出捕获上限的行。

```sh
sqlpier start -c demo -e 'SELECT 42'
sqlpier history -c demo
sqlpier get -c demo "$TASK" --limit 50 --offset 0 --timing
sqlpier cancel -c demo "$TASK"
```

- `start` 返回 `task`。`get` 返回 `done=false` 时稍后再查。批次省略 `--result-index` 可看概览，传从 1 开始的序号读取对应结果。批次出错时，终端按 `failedAt` 标出失败语句的序号。只读校验失败还会给出原因。`cancel` 只表示请求停止。历史不含 SQL 和行值。
- 单条 `query` 默认读取全部已捕获的行。用 `--limit`、`--offset` 取一页，之后用 `get` 和 `nextOffset` 续读。`query` 和 `get` 可加 `--timing`。查询页默认 500 行，上限 10,000 行。一个任务最多缓存 50,000 行或 64 MiB，超限显式报告。每次请求 SQL 合计最多 1 MiB，读参数每条最多 999 个，整帧含封装最多 8 MiB。
- 后台、分页和批读任务留在当前私有服务中。发起命令退出后，同一本机用户可以在另一个终端指定原连接 ID，继续使用 `get`、`cancel` 或 `history`。普通同步读取只在原命令中有效。缓存空闲 5 分钟后可回收，容量紧张时可能提前回收。更换连接目标或重启服务后不能续读。不可拿 MCP 或桌面的任务标识使用。
- 表及对象分页默认每页 100 行，`context` 每页最多 4 张表。分页只改变返回窗口。减少查询开销时，在 SQL 中指定需要的列、排序和 `LIMIT`。

### 后台的启动和退出

同一连接库只运行一个后台。用 `sqlpier status` 查看启动方式、版本和构建号、PID、运行时间、CLI 客户端、会话、任务和空闲倒计时。终端默认显示摘要，管道保留 JSON，也可指定 `--format table`、`--format json` 或 `--format markdown`。帮助、版本和状态检查不会启动后台。

| 启动方式 | MCP | 退出方式 |
| --- | --- | --- |
| CLI 按需启动（`cli`） | stdio 和 HTTP 均不可用，保留已保存的设置 | 最后一个客户端离开且工作完成后，连续空闲 300 秒自动退出。状态检查、MCP 探测和数据库保活不延长倒计时 |
| 桌面启动或接管（`desktop`） | 按已保存设置提供服务 | 关窗驻留时保留后台。菜单栏退出或 ⌘Q 安全关闭后台，断开空闲终端，MCP 无法唤醒它 |
| 手动运行 `sqlpier serve`（`manual`） | 按已保存设置提供服务 | 保持前台运行，桌面退出不停止它。结束工作并关闭会话后用 `sqlpier stop` 停止 |

先用 CLI 再打开桌面，兼容的临时后台原地切换到桌面管理，已有会话和任务保持有效。退出被拒绝时，请回到原终端处理事务、核实未确认的操作或等待任务完成，再退出。退出后新的 CLI 命令可以再次启动临时后台。需要长期提供 MCP 时请保持桌面驻留。也可以在结束工作、用 `sqlpier stop` 停止临时后台后，显式运行 `sqlpier serve`。

后台退出后，交互终端在下一次输入时显示断开，清除历史和未完成的 SQL。请用 `\c ID` 主动重连。仅打开终端或停留在未连接的提示符不会占用数据库会话。临时后台退出后，仅驻留内存的解锁状态和查询结果随之释放。

### 连接复用和保活

交互终端和桌面标签一样，在连接期间保留独立会话。MySQL 和 MariaDB 空闲约 60 秒时通过原连接发心跳，执行中跳过。退出或断开即释放该会话。

同一本机用户的独立命令可在同一后台复用 MySQL 和 MariaDB 的只读连接。收藏、技术版本、当前凭据和目标库须一致。`query`、`start` 和 `explain` 执行后先重置，再核对只读模式、库和服务器身份。列库、查表、查结构、索引等固定读取可直接复用干净的连接。采样、精确计数和例程定义用后即关闭。写入、导出、进程管理、服务器报告、SQLite、交互会话和 MCP 不使用这些空闲连接。

独立命令退出后，后台约每空闲 60 秒在原连接发一次心跳。自建连满 300 秒即回收空闲连接，正在执行的请求可正常完成。心跳失败只关闭连接。重置失败或身份不符的连接不会再借出。只有在本次 SQL 尚未发送时才能重新建连。可用 `query --timing` 或 `get --timing` 查看 `timing.connection`，其中 `fresh` 为新建，`reset` 为重置后复用，`reused` 为直接复用，`sqlite` 为本地读取。

## 输出和完整性

| 格式 | 行为 |
| --- | --- |
| `table` | 本机终端默认格式。按原列序和行序显示，控制字符可见化。连接列表过宽时分行保留完整 ID 和访问状态。查询结果按实际显示宽度对齐，超出终端宽度时按行列出字段，长值换行显示，排版不会丢弃内容 |
| `json` | 终端中的查询结果和列表自动换行并按两空格缩进。管道和文件重定向默认使用 JSON，每个结果保留一行。提示和错误写入标准错误 |
| `markdown` | 输出 Markdown 表格，对表头和数据中的竖线、换行及 HTML 特殊字符转义，不附原 SQL 或凭据 |

单次查询可用 `sqlpier -c demo -e 'SELECT 42 AS answer' --format json`，交互终端用 `\f json`。缩进由标准输出是否连接终端决定。`--compact` 只减少冗余元数据。受管操作的预览和回执始终各占一行，便于脚本逐条读取。

终端表格和逐行展示都在行数后显示耗时，例如 `122 rows (0.032 sec)`。交互写入显示影响行数和耗时。查询 JSON 的 `elapsedMs` 是后台从任务开始到完成的毫秒数，包含后台等待和读取结果的时间，不含终端排版。批次的每个结果使用该语句的耗时。续读缓存沿用原值，缺少计时的列表只显示行数。`--timing` 仍可查看详细阶段。Markdown、管道表格和受管写入回执不附加计时文本。

元数据和连接列表使用相同的分页字段，连接对象放在 `connections` 数组内。单条查询示例如下。

```json
{"version":1,"columns":["id","status"],"rows":[["101","ready"]],"count":1,"elapsedMs":32,"hasMore":false,"nextOffset":null,"sourceTruncated":false,"truncated":false,"redactedColumns":[]}
```

- 以列位置取值，允许重名列。SQL NULL 为 JSON `null`，空串为 `""`，数字和时间保留文本精度，二进制沿用[本机协议](PROTOCOL.md)的 `base64:` 规则。
- `count` 是交付行数。`hasMore` 表示还有可读页，`sourceTruncated` 表示源数据超过捕获上限。`truncated` 为两者的并集。续读缓存时使用原任务标识，不重新执行查询。发生截断时表格和 Markdown 也应提示。
- `redactedColumns` 记录已遮盖的列。本机查询按账号权限返回实际值，结果和导出文件须按敏感数据处理。
- 成功退出码为 0。新命令一般错误返回 1，收到 `interrupted` 时返回 130，包括读取已取消的任务。JSON 模式错误在标准错误中包含 `version`、`code` 和 `message`。调用方同时检查退出码和完整性字段。收到不完整回执时不要重放 SQL。

| 常见错误码 | 含义与处理 |
| --- | --- |
| `invalid_arguments` | 参数、输入来源或 JSON 结构不符合要求。核对帮助和请求内容 |
| `read_rejected` | 只读校验未通过。批次中的 `failedAt` 和语句内的 `position` 从 1 开始。预检失败时整批均未执行。遇到 `variable` 时核对[变量名称和作用域](PROTOCOL.md)，例如建表前可读取 `SELECT @@innodb_page_size, @@innodb_default_row_format, @@character_set_database, @@collation_database`。用户变量和赋值仍受限 |
| `service_offline`、`cli_unavailable` | 服务未运行或无法建立当前版本的通道。核对服务和构建，不能重发已有请求 |
| `connection_not_found`、`write_denied` | 连接不存在或不能写入，停止当前操作 |
| `confirmation_invalid` | 未收到与本次预览匹配的有效确认。原句柄不能用于其他请求 |
| `busy` | 服务在分发前明确拒绝本次确认时返回 `not_started`。不要自动重发 |
| `affected_rows_mismatch` | 直接影响行数与预期不符。检查 `transaction` 及 `failedAt` |
| `write_outcome_unknown` | 无法核实提交结果。只允许独立只读回查 |
| `operation_outcome_unknown` | 导出、终止语句或连接变更缺失可靠回执。先核实现状，不要重试 |
| `receipt_delivery_failed` | 标准输出无法交付已核实的操作回执。检查标准错误中的原操作字段。只有已提交的受管事务标记 `committed`。`stopRequested` 仅表示已请求停止。不要重试 |

## 交互终端

```text
sqlpier shell
\connect demo
\status
\use main
SELECT
  42 AS answer;
\format markdown
\quit
```

`sqlpier` 与 `sqlpier shell` 等效。未选择连接或主动执行 `\disconnect` 后，提示符为 `SQLPier >`。交互模式只接受 SQL 语句和内置命令。`sqlpier -c demo -d main` 直接连接内置示例库，每次会话使用独立的内存库，断开后数据不保留。

```text
SQLPier > \c demo
SQLPier  demo/main [Local] RW >
```

连接后显示收藏名、当前库和环境。`RW` 表示可读写，`RO` 表示只读。事务期间显示 `TX`，已建立的会话意外中断时显示 `disconnected`。用 `\s` 核对完整连接 ID、名称、库、权限和事务状态。

在 Ghostty 等支持行编辑的终端，按 `↑` 回看上一条命令或 SQL，按 `↓` 往后翻，按 `Ctrl+R` 搜索历史。翻到最新一条之后，会恢复翻阅前正在输入的内容。`←`、`→` 移动光标，可以在中文中间插入或删除文字。翻阅和编辑都不会执行 SQL，按回车才提交。按 `Ctrl+C` 放弃当前草稿。

多行 SQL 结束后整条记入历史。续行时只编辑当前行，避免把旧语句拼进草稿。输入历史最多保留最近 100 条，连续重复的输入只保留一条。以空格开头可跳过记录。历史只在当前交互进程的内存里，重新连接、切换到其他库、断开或退出时清空。切换失败且原会话仍有效时保留原历史。`sqlpier history` 单独查询后台任务记录，无法读取这里的输入。

#### 输入与补全

在可编辑的终端中按 `Tab` 补全光标处的内容。唯一匹配会直接填入，有多项时延长共同前缀并列出候选。列表一屏放不下时，按 `… type more` 提示多输入几个字再按 `Tab`。按 `Ctrl+C` 放弃草稿。补全、接受建议和浏览历史都不会提交 SQL，仍需按回车确认。

| 输入示例 | 按 `Tab` 的结果 |
| --- | --- |
| `\con`、`\? sel`、`\f ma` | 内置命令、帮助主题或输出格式 |
| `\c de`、`\c #` | 按 ID 或收藏名查找连接并填入 ID，编号仅来自最近显示的列表 |
| `\u `、`\d ord` | 当前连接可见的数据库、当前库的表或视图 |
| `SEL`、`SELECT * FR` | `SELECT`、`FROM` 等 SQL 关键字 |
| `SELECT * FROM ord` | 当前库中匹配的表或视图 |
| `SELECT o. FROM orders AS o` | 将光标放在点后，补全别名对应表的字段 |

普通输入和历史建议只查本地内存。需要数据库对象时，`Tab` 按当前工作区和库读取只读元数据，每次最多取 100 个匹配对象。不会执行输入框中的语句，也不借用正在编辑的事务。独立读取看不到当前会话的临时表和未提交的定义。列名支持当前库中简单的表名、库名限定和别名。字符串和注释内不做 SQL 补全。没有匹配或读取失败时保留输入，仍可继续编辑。

彩色终端会标出关键字和匹配括号。行尾的灰色建议来自同一会话的单行历史，用 `→` 接受。`NO_COLOR` 关闭上色和灰色建议，仍可用 `Ctrl+R`。以空格开头的输入不显示历史建议。交互式编辑不会创建历史文件。

默认使用 Emacs 按键。`Ctrl+A` / `Ctrl+E` 到行首或行尾，`Alt+B` / `Alt+F` 按词移动，`Ctrl+W` 删除前一个词，`Ctrl+K` 剪切至行尾，`Ctrl+Y` 粘贴，`Ctrl+_` 撤销，`Ctrl+L` 清屏。`\editmode vi` 切换到 Vi，按 `Esc` 进入命令模式，`i` 返回插入模式。`\completion circular` 让 `Tab` 和 `Shift+Tab` 在候选中正反循环。两项选择只在本次交互进程生效。

输入 `\help` 或 `\?` 打开帮助。主题包括 Shell Commands、SQL Syntax 和 Command Line。支持命令全名、简写和不区分大小写的主题名。`?` 匹配一个字符，`*` 匹配任意长度。多项命中时列出候选，精确命中时显示用法和示例。SQL 主题是本地速查，查看帮助不会执行示例。

```text
\? Shell Commands
\help \c
\? con*
\? SELECT
\? sqlpier query
```

欢迎信息、交互帮助和状态写到标准错误，查询结果写到标准输出。行编辑在终端内进行，重定向查询结果时不会把按键或提示符混进文件。设置 `NO_COLOR` 可关闭提示符颜色。`TERM=dumb` 等基础终端保留逐行输入，不启用方向键编辑。输出使用 UTF-8。即使 Shell 处于 `C` 语言环境，表格也会为常用汉字预留两格。可用 `\l SQLPier` 核对内置的 `SQLPier · 示例` 连接名。

| 命令 | 简写 | 行为 |
| --- | --- | --- |
| `\help [主题或模式]` | `\? [主题或模式]` | 查看分类、命令、选项或 SQL 示例 |
| `\quit` | `\q` | 退出。空草稿时也可输入 `exit` 或 `quit` |
| `\connections [词]` | `\l [词]` | 列出或搜索收藏，显示本页的连接编号，未连接也可用 |
| `\connect ID`、`\disconnect` | `\c ID`、`\c #1` | 按 ID 或最近一次收藏列表中的编号连接。也可断开 |
| `\databases`、`\use 库` | `\db`、`\u 库` | 查看数据库或切库 |
| `\more` | | 继续上一页的收藏、库、表或列清单，保留原过滤条件 |
| `\tables [词]`、`\describe 表` | `\dt [词]`、`\d 表` | 列表、过滤和查看结构 |
| `\status`、`\format 格式` | `\s`、`\f 格式` | 查看连接名、ID、库、权限、事务和输出状态，或切换 table / json / markdown |
| `\editmode emacs`、`\editmode vi` | | 选择按键模式，默认 emacs |
| `\completion list`、`\completion circular` | | 选择列出或循环补全，默认 list |

终端过窄时，提示符分行显示，为输入保留空间。命令缺少必要参数时会提示用法。

- 连接编号只在本次交互的最近一页收藏中有效，从 `#1` 起按原顺序编号，续页延续序号。服务复核对应 ID 和保存的配置及显示版本。找不到编号或收藏发生变化时重新列表，当前会话保持不变。非交互命令只接受明确 ID。
- 有下一页时可连续输入 `\more`。补全、查看帮助和状态、切换输出格式、键位或补全方式会保留翻页位置。切换目标、运行其他命令或开始输入 SQL 后，先前的翻页位置失效。翻页不会重跑输入的 SQL。
- 交互 SQL 用分号结束。引号和注释中的分号不提交，单次只执行一条。可写收藏沿用桌面编辑器的执行权限，输入并提交 SQL 就是执行请求，包含 DML、DDL 和事务控制。手动事务在同一会话内逐条输入 `BEGIN;`、SQL 和 `COMMIT;` 或 `ROLLBACK;`。DDL 在部分引擎会隐式提交。
- 新连接或新库验证成功才替换旧会话。在会话可用且没有活动事务时，`\u` 或 `\use` 再次指定当前库名会沿用会话，保留临时表。存在未结束的事务时，切换连接、执行 `USE`、`\u` 或正常退出前须先显式提交或回滚。SQL 错误后以引擎实际状态为准，若事务已自动回滚，提示符会退出事务状态。启动响应丢失或后台明确返回结果未知时，只查原请求的回执，不重发 SQL。无法确定会话状态时停止执行后续 SQL。
- 输入超限时，可编辑终端保留当前行供修改；基础终端丢弃当前草稿和超限行的剩余内容，不断开会话。
- `Ctrl+C` 清草稿或请求取消。空行按 `Ctrl+D` 退出。非空行按 `Ctrl+D`，Emacs 模式删除光标处的字符，Vi 模式放弃草稿。退出时释放当前会话，不会提交未完成的事务。断开不能证明回滚成功。
- 只读收藏保持只读。一次性 `query` 也始终只读。不会把被拒绝的查询重新作为写入发送。

## 写入、导出和终止

`write`、`export` 和 `kill` 先预览，必须在同一进程确认。三者的回执均为分行 JSON。终端可直接使用 `-e` 或 `-f` 输入单条 SQL，核对预览后按提示确认。自动化使用 `--request` 输入一行 JSON，`kill` 直接使用线程号。确认前关闭输入只产生预览。

```sh
sqlpier write -c "$ID" -d shop -e 'CREATE TABLE demo_item (id INT PRIMARY KEY)'
sqlpier export -c "$ID" -d shop -e 'SELECT id FROM orders' --file-format csv --path orders.csv
sqlpier kill -c "$ID" 123
```

- `write` 必须明确选库，使用未锁定的可写收藏。单条 `{"sql":"INSERT INTO orders(id) VALUES (?)","params":[101]}` 支持原生参数绑定和[单条写入](PROTOCOL.md#calling-tools)支持的增删改、替换、表或索引 DDL。成功检查 `database`、`affectedRows` 和 `warnings`。批次另有事务回执。
- `export` 支持单条只读查询，输出至私有 `Exports` 目录。只传新文件名，后缀须与格式匹配。默认生成 JSON 文件。CSV 对可能的公式进行防护。拒绝覆盖和截断结果。
- `kill` 只对 MySQL 或 MariaDB 的原活动语句发送 `KILL QUERY`，复核控制连接和目标事件。`stopRequested` 不能证明语句已经停止。它与停止本机查询任务的 `cancel` 分开。
- 预览按原始请求、目标版本及本通道绑定。确认期限为 60 秒，确认不能替换 SQL、参数或目标。发送后回执缺失或不一致时不得重试。

### 同库受管事务

```sh
sqlpier write -c "$ID" -d shop --request
```

1. 调用方保持标准输入打开，发送一行 JSON。需要事务或预期行数时，使用有序的 `statements`。每批 1–100 项，参数合计最多 32,766 个，SQL 合计不超过 1 MiB。批次拒绝空列表、脚本、DDL 和跨库操作。
2. 服务校验收藏可写状态、目标和绑定参数。第一行输出为预览，`preview=true`、`transaction=not_started`。静态预览不会执行 DML，也不能预测实际影响行数。
3. 调用方展示目标、环境、完整 SQL、参数、预期影响和回查方式，经用户批准后，向**同一进程**输入第二行 JSON，只携带原预览的一次性 `confirmation`。确认期限为 60 秒。关闭输入、取消、超时、换密、目标或显示版本变化或新进程均不能沿用该预览。
4. 仅在确认有效时提交一次。逐条核对 `expectedAffectedRows`，不一致即请求回滚。最终回执区分 `not_started`、`committed`、`rolled_back`、`unknown`。逐条执行成功不等于事务提交成功。提交后回执丢失或矛盾时报告 `write_outcome_unknown`，只做独立只读核对，禁止重试。

示例第一行输入只包含合成数据。

```json
{"statements":[{"sql":"UPDATE orders SET status = ? WHERE id = ? AND status = ?","params":["ready",101,"pending"],"expectedAffectedRows":1}]}
```

取得预览并完成确认后，第二行使用以下结构。将示例占位符替换为本次预览返回的值，不再发送 SQL 或参数。

```json
{"confirmation":"<本次预览返回的 confirmation>"}
```

预览与提交成功的回执分别在标准输出刷新，每次一行 JSON。若只收到预览后进程以非零状态退出，读取标准错误中的终态。丢失最终回执时不能仅凭预览判断执行结果。一次性句柄只验证预览一致性，用户意愿由调用方核实。只能运行一次性命令、不能保持输入打开的宿主可以查看预览，不能跨进程提交。

受管事务只接受现有策略支持的简单 `INSERT INTO … VALUES`、`UPDATE … SET` 和 `DELETE FROM`。目标须为同库、无触发器的普通表。MySQL 和 MariaDB 还要求 InnoDB 及足以复核目标的元数据权限。SQLite 仅允许 `main`。`expectedAffectedRows` 可选，表示直接影响行数，允许 0。它不统计级联变更，也不能代替对业务结果的核对。

| 终态 | 调用方处理 |
| --- | --- |
| `not_started` | 未提交业务 DML。检查是预览、取消还是执行前被拒绝 |
| `committed` | 先核对实际数据库、逐条状态、直接影响行数及警告，再独立查询业务结果 |
| `rolled_back` | 保留失败序号和阶段，报告已确认回滚。不得将先前的 `executed` 解释为已写入 |
| `unknown` | 不报告成功、失败或零影响。记录不确定阶段，只读核实，不重试 |

上例可用原目标的 `SELECT id, status FROM orders WHERE id = ?` 和参数 `[101]` 核对当前状态。观察到预期值不能单独证明是哪一次请求写入。

## 跨库复制

本节适用于含 `sqlpier copy --help` 的开发版。已发布的 0.12.2 没有此命令。源和目标需要两个不同的收藏 ID，均为 MySQL 或均为 MariaDB，目标须可写。连接沿用桌面权限。预检与执行使用[桌面复制协议](PROTOCOL.md#桌面跨库复制)，不会复用正在编辑的事务。

### 人工操作

执行 `sqlpier copy`，从清单中输入源和目标的收藏 ID。只读连接只可选为源，输入无效 ID 时可就地更正。按提示选择复制模式、同名表策略、主键冲突策略并填写库映射。「仅数据」模式可保留或跳过同名表，不会建库或重建表。表名用逗号分隔。留空选择**全部可见基表**，例如 `!tmp,logs` 表示排除这两张表。可以连续添加库映射。提示写到标准错误，结果可用 `--format table`、`--format json` 或 `--format markdown` 显示。

核对完整计划中的目标库、建库动作和每张表的操作。普通计划按提示输入 `COPY 短码`。涉及删除并重建表时，向导会再次列出目标连接、库和表，逐项核对后输入 `REBUILD N 短码`，其中 N 是重建表数。短码由本次预览生成，区分大小写，60 秒内有效。不能用预先粘贴的固定答案或上次的短码确认。两端工作区都必须支持 CLI 复制协议。即使版本号相同，缺少该能力的后台也会被拒绝，需在结束原有工作后使用配套后台。

读取计划、预检或等待确认时按 Ctrl+C 不会启动复制。若取消预检后 5 秒内未确认停止，或清理返回忙，标准错误保留原 `job`。JSON 错误中 `started:false` 表示尚未提交复制，`outcome:"unknown"` 和 `nextAction:"status"` 表示清理结果待核对。中断仍返回 `interrupted` 和退出码 130，确认行超限保留 `copy_confirmation_too_large`，其他清理未确认的情况返回 `copy_cleanup_pending`，后两者退出码均为 1。向原服务的 `sqlpier rpc` 输入 `{"op":"copyStatus","job":"<原 job>"}` 核对，仍在预检时不要释放。确认已停止后才可用 `copyRelease` 释放。此时没有写入回执。

### JSON 计划与确认

用 `sqlpier copy --request` 启动一个可双向通信的进程。下例只复制指定表的结构，示例 ID 需替换为实际选择的收藏 ID。

```json
{"sourceConnection":"src","targetConnection":"dst","mode":"schema","mappings":[{"from":"shop","to":"archive","tables":["orders"]}]}
```

- 首个输入对象以换行结束。选择条件写进 JSON，命令行不接收 `--mode`、`--tables` 等覆盖参数。禁止预授权的 `--yes` 和 `confirm:true`。请求中的名称、枚举和选项组合在读取收藏前校验，无效时返回 `invalid_arguments`。若后台不支持 CLI 复制协议，返回 `copy_unavailable`，不提交计划。
- `mode` 可选 `full`（默认）、`schema`、`data`。同名表的 `existing` 可选 `keep`（默认）、`skip`、`rebuild`。仅复制数据时禁止重建和建库。允许创建缺失库时设 `create:true`。
- 主键冲突的 `conflict` 可选 `skip`（默认）、`update`、`stop`。映射内可用 `"conflicts":{"orders":"stop"}` 覆盖某张表。每个映射指定 `from`、`to`。省略 `tables` 时包含全部可见基表，可用 `except` 排除。显式 `tables` 必须是非空数组，拒绝 `null` 和同时使用非空的 `except`。连接 ID、库名及表名不能是空白或含控制字符。重复的冲突策略键、重建目标或目标字段均无效。
- 标准输出先返回一行完整的 `phase:"ready"` 预览。对照 `source` 和 `target` 的 `id`、`revision`、`viewRevision`，核实 `job`、全部 `items`、`destructive` 与 `rebuild`。没有可执行项时 `actionable:false`，不会发出确认令牌。只想查看计划可关闭标准输入，命令以非零退出且不会执行。
- 确认后，在 60 秒内向**原进程**写入第二行 JSON。替换下例令牌，并原样带回已核对的 `rebuild` 数组。重建时数组按预览顺序包含每张目标表，例如 `[{"to":"archive","table":"orders"}]`。超时、错误令牌或重建范围不符均不执行。

```json
{"confirmation":"<本次 ready.confirmation>","rebuild":[]}
```

计划和确认各限 8 MiB（8,388,608 字节，不计最后的换行）。建议使用紧凑 UTF-8 JSON，额外空格和转义也占字节。输入计划超限时，CLI 在预检前返回 `invalid_arguments`。实际需要重建的表由只读预检确定。如果令牌和完整有序清单组成的紧凑确认行仍超限，CLI 返回 `copy_confirmation_too_large`，不输出预览或令牌，并尝试释放未启动的计划。核对清理状态后，缩小选择范围再预览。CLI 不会截断清单、自动拆批或启动复制。人工向导仍按短码确认。

受理后只发送一次启动请求。标准输出最多再写一行终态，包含原 `job`、`requestID` 与可用的逐表回执。执行中按 Ctrl+C 请求停止，等待原回执。已提交的批次可能保留。成功 `finished` 退出 0，失败退出 1，确认取消退出 130。已知终态交付后释放记录。

若 `phase:"unknown"`、`retryable:false`、`nextAction:"receipt"`，或标准错误报告 `receipt_delivery_failed`，**不要重新发起复制**。保存原标识，向原服务只读查询 `copyReceipt`。可将下列对象替换为实际标识后传给 `sqlpier rpc` 的标准输入，每页最多 200 张表。服务重启、记录过期或回执缺失均不能证明未执行，须另行核对目标库。

```json
{"op":"copyReceipt","job":"<原 job>","requestID":"<原 requestID>","offset":0}
```

## 识别 CLI 审计记录

在桌面端的分页审计日志中搜索 `CLI`，或查看「来源」列。交互 SQL 和有审计记录的单次命令使用 `source` 值 `cli`。同一次交互连接的记录共用一个 8 位客户端短标识，重新连接会生成新标识。这个标识只用于关联记录。编辑草稿、查看帮助和补全不会生成用户 SQL 的执行记录。

本地管理接口 [`auditPage`](PROTOCOL.md) 返回来源和客户端标识。旧命令 `sqlpier audit` 保留时间、成功状态、动作和连接四个字段。

## 保留的管理命令

旧 `list`、`query ID < query.sql`、`status`、`ping`、`audit`、`serve`、`stop`、`rpc` 和 `mcp` 保持原协议。`mcp` 单独运行 stdio 桥接，此时使用 MCP 授权。`connections validate FILE`、`preview FILE`、`import FILE [--allow-duplicates]`、`export FILE [ID …]`、`status` 和 `reload` 的用法见[连接文件管理](CONNECTION_LIBRARY.md#命令行)。连接文件导出与 SQL 查询结果导出各自独立。
