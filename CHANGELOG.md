# 更新日志 / Changelog

## 0.12.4 - 2027-01-02

### zh-Hans

#### 表数据与查询结果

- 新增、复制、修改或删除记录后，「表数据」按原筛选和排序回读当前页。等待期间保留原画面，列布局兼容时只更新变化的单元格。删空末页会返回上一页。
- 修改字段值不再触发新一轮行数统计。新增和删除只更新相关表的计数。清空表成功后，空闲的当前数据页自动回到第一页，保留筛选和排序。
- 在结果网格或表数据中按 ⌘F 查找，用 ⌘G 和 ⇧⌘G 在当前显示的匹配行间前后移动。查找使用已加载的数据，不会重新执行 SQL。

#### 表结构与对象浏览器

- 保存字段或索引时保留编辑界面，按需更新对应表的结构和已展开的对象节点。写入成功但回读失败时，会明确提示更改已生效。
- 从对象浏览器删除字段前会复核字段定义。跨窗口修改表结构或跨库复制后，相关页面会根据实际变更更新，保留其他表的筛选、位置和计数。

#### SQL 编辑器与命令行

- 改善大文件和超长 SQL 行的输入、滚动与高亮。跳过闭合符和成对删除只作用于编辑器自动补齐的符号，保留手写或粘贴的引号。
- 命令行的 Markdown 输出用空行隔开结果表格与任务号、耗时，避免这些信息被显示成数据行。

### en

#### Table data and query results

- After an insert, duplication, edit or deletion, Table Data reads the current page with the same filters and sort order. Rows stay visible while loading. When the column layout is compatible, only changed cells are updated. Deleting the last row on the final page returns you to the previous page.
- Editing a value no longer starts another row count. Inserts and deletions update counts only for affected tables. After you empty a table, the active data view returns to the first page when idle, keeping its filters and sort order.
- Press ⌘F in a result grid or Table Data, then use ⌘G and ⇧⌘G to move between visible matches. Find uses loaded data without rerunning SQL.

#### Table structure and object browser

- The editor stays visible while you save columns or indexes. SQLPier updates the affected table and expanded nodes as needed. If the change succeeds but reloading the definition fails, a message confirms that the change took effect.
- SQLPier rechecks a column's definition before dropping it from the object browser. Schema changes in another window and cross-database copies update affected views while preserving filters, positions and counts for other tables.

#### SQL editor and CLI

- Typing, scrolling and highlighting are smoother in large files and long SQL lines. Skipping closing characters and deleting pairs now apply only to characters inserted automatically by the editor, preserving quotes you typed or pasted.
- Markdown output separates the result table from the task ID and timing with a blank line so they no longer appear as data rows.

## 0.12.3 - 2027-01-01

### zh-Hans

#### 跨库复制

- 在终端运行 sqlpier copy，按向导在两个 MySQL 收藏连接或两个 MariaDB 收藏连接之间复制表结构和数据。可按库选表、设置同名表与主键冲突的处理方式，预览计划后再确认执行。
- 自动化工具可通过 sqlpier copy --request 提交 JSON 计划，在同一进程中核对并确认。重建表时必须确认完整清单。启动应答丢失时只核对原任务回执，避免重复执行。
- 桌面端预检中断后，如果无法确认清理结果，页面会保留任务号。点击「重试清理」只处理原预检任务，不会启动复制。

#### 结构对比

- 在结构对比列表中按 ⌘F 查找、⌘R 刷新。比较同一工作区的同一张表时只读取一次，交换两侧可复用已有结果。
- 输入中文表名时，组字期间不再触发补全，迟到的候选列表也不会覆盖新结果。缩小窗口时，统计数字和当前选中行保持可见。

#### 查询与工作区

- 将 SQL 文件改回上次保存的内容后，修改标记会消失，关闭时不再提示丢弃这些修改。导出面板的「全选」与各列复选框对齐。
- 手动刷新审计日志会保留有效的筛选条件和自动刷新设置。刷新期间修改筛选条件，首页会按最新条件显示。
- 管理页刷新失败或停止后会标明正在显示上次的结果。筛选和排序不会清除这条提示。

### en

#### Cross-database copy

- Run sqlpier copy to copy table structures and data between two saved MySQL connections or two saved MariaDB connections. Select tables by database, choose how to handle existing tables and primary key conflicts, then review the plan before confirming.
- Automation tools can use sqlpier copy --request to submit a JSON plan and confirm it in the same process. Recreating tables requires confirmation of the full list. If the start reply is lost, SQLPier checks the original receipt to avoid starting the copy twice.
- If a desktop preview is interrupted and cleanup cannot be confirmed, the page keeps the job ID visible. Retry Cleanup only handles the original preview job and never starts a copy.

#### Structure comparison

- Press ⌘F to search the structure comparison list and ⌘R to refresh it. Comparing a table with itself in the same workspace reads it once. Swapping sides reuses the existing results.
- Table name completion waits until you finish composing Chinese text. Late suggestions no longer replace newer ones. Counts and the selected row stay visible when you narrow the window.

#### Queries and workspace

- Restoring a SQL file to its last saved contents clears the modified indicator and the discard prompt. In the export panel, Select All now aligns with the column checkboxes.
- Refreshing the audit log manually keeps valid filters and your auto-refresh setting. If you change filters during the refresh, the first page uses the latest filters.
- When a management page refresh fails or stops, a message identifies the previous results still on screen. Filtering and sorting keep the message visible.

## 0.12.2 - 2027-01-01

### zh-Hans

#### 查询与编辑

- 输入法组字期间，执行快捷键不会误发 SQL。搜索表字段或 MCP 授权连接时，未完成的输入不会改变筛选结果或勾选状态。
- 格式化 SQL 时保留 SQLite 命名参数的大小写。搜索或刷新查询历史时，即使多条记录标题相同，也能保留原来的选择。
- 查询构建器会定位到缺少字段的筛选条件。加载 JOIN 表失败后可直接重试，移除 JOIN 时保留无关条件。

#### 结果比较与工作页

- 在比较页按 ⌘F 即可查找。交换左右结果、重新排序或取得主键信息后，再次比较会使用最新结果。取消读取大字段或读取失败时，原比较页仍然保留。
- 生成同步 SQL 草稿前会重新核对两侧结果和目标会话，避免把草稿发到已切换的工作页。
- 关闭后台标签时保持当前页不变。取消关闭表设计页会保留正在编辑的字段、索引和外键。建表和改表页的表名与注释标题现已对齐。

#### 数据复制与导入

- 跨库复制时，切回上一个库可复用已加载的表清单。刷新失败会提示目录不完整，并保留已选表和逐表策略。
- 脚本切换数据库后显示会话确认的库名。脚本或导入结果不明时，显示实际发送的语句，方便回读核对。
- 在窄窗口中，表数据保存结果不明时会为提示和回读按钮留出空间。

### en

#### Queries and editing

- Execution shortcuts no longer send SQL while you compose text with an input method. In column and MCP connection searches, unconfirmed input leaves filters and checked items unchanged.
- SQL formatting preserves the case of SQLite named parameters. Searching or refreshing query history keeps the selected entry even when several entries share a title.
- The query builder focuses the filter that needs a column. You can retry loading a JOIN table directly, and removing a JOIN keeps unrelated conditions.

#### Result comparison and tabs

- Press ⌘F to search a comparison. Comparing again reflects swapped sides, changes in sort order and newly available primary keys. The previous comparison stays open if loading a large value fails or you cancel it.
- Before creating a synchronization SQL draft, SQLPier checks both results and the destination session again to avoid sending the draft to the wrong tab.
- Closing a background tab keeps the current tab active. If you cancel closing the table designer, your field, index and foreign key edits stay intact. Table name and comment labels now align when creating or editing tables.

#### Data copy and import

- When copying across databases, switching back to the previous database can reuse its table list. If a refresh fails, SQLPier flags the incomplete list and preserves table selections and per-table settings.
- After a script switches databases, the window shows the database confirmed by the session. If a script or import outcome is uncertain, you can review the exact statement sent.
- Narrow table views now leave space for the status message and the button to check an uncertain save result.

## 0.12.1 - 2026-12-31

### zh-Hans

#### 命令行与后台服务

- 单独使用 CLI 时，临时后台不会开启 MCP。最后一个客户端断开且任务完成后，后台连续空闲 5 分钟会自动退出。
- 桌面可以接管 CLI 启动的后台，保留已有会话和任务。通过菜单栏或 ⌘Q 退出时，桌面管理的后台和 MCP 会一起停止。手动启动的 sqlpier serve 保持独立运行。
- 如果终端还有未结束的事务、待确认的操作或运行中的查询，桌面会暂停退出。后台停止后，空闲终端会在下次输入时提示重新连接。
- 用 sqlpier status 查看后台启动方式、版本、进程号、会话、任务和空闲倒计时。支持表格、JSON 和 Markdown，查看状态不会启动后台。

#### 稳定性

- 改善了在建表窗口中首次滚动 SQL 预览时的稳定性。

### en

#### Command line and background service

- Running the CLI on its own starts a temporary service with MCP off. Once the last client disconnects and all tasks finish, the service exits after 5 minutes of inactivity.
- The desktop app can take over a service started by the CLI without interrupting sessions or tasks. Quitting from the menu bar or pressing ⌘Q stops the service managed by the app and its MCP endpoints. A manually started sqlpier serve keeps running independently.
- The desktop app waits for you to resolve open terminal transactions, pending confirmations or running queries before quitting. After the service stops, idle terminals prompt you to reconnect on your next input.
- Use sqlpier status to see how the service started, its version, process ID, sessions, tasks and time until idle shutdown. Choose table, JSON or Markdown output. Checking status leaves a stopped service offline.

#### Stability

- Improved stability when scrolling the SQL preview for the first time in the Create Table window.

## 0.12.0 - 2026-12-31

### zh-Hans

#### 命令行

- 在「设置 → 通用 → 命令行」安装 sqlpier。直接运行即可进入交互模式，用方向键浏览历史，按 Tab 补全连接、库表和字段。
- 在终端管理收藏、查看表结构、批量查询或运行后台任务。命令行沿用桌面权限，事务与桌面标签相互独立。审计日志会标出 CLI 来源。
- 结果可选表格、JSON 或 Markdown。终端表格显示行数和耗时，JSON 在终端自动缩进，传给管道或文件时每个结果占一行。
- 连续执行独立只读命令时，MySQL 和 MariaDB 可复用后台连接。空闲连接约每分钟保活一次，建连满五分钟后空闲即回收。

#### 表数据与文件

- 有可靠行键的表可按需读取大字段。支持分段查看、保存原始内容，以及从文件替换可写的非键文本或二进制字段。
- 复制 UPDATE 时只读取行键和所选字段。页内查找可临时显示命中的隐藏列，结束后恢复原来的显示设置。
- 导入大型平面 JSON 和 XML 文件时，先校验结构，再分批写入。含大字段的表页可逐行导出。

#### 连接与查询

- 点击密码框右侧的眼睛可显示或隐藏密码。查看钥匙串中的密码前需要通过 Mac 身份验证，离开窗口后自动隐藏。
- 只读查询可读取更多 MySQL 和 MariaDB 诊断参数，包括 InnoDB 页大小、当前库字符集和排序规则。变量受限时会提示原因。

### en

#### Command line

- Install sqlpier from Settings → General → Command Line. Run it without arguments for an interactive session. Use the arrow keys for history and Tab to complete connections, databases, tables and columns.
- Manage favorites, inspect schemas, run batches of queries and track background tasks. The CLI uses desktop permissions and keeps transactions separate from desktop tabs. The audit log identifies CLI activity.
- Choose table, JSON or Markdown output. Terminal tables show row counts and elapsed time. JSON is indented in the terminal and stays on one line per result when piped or redirected.
- Separate read-only commands can reuse MySQL and MariaDB connections. Idle connections receive a keepalive about once a minute and close when idle after five minutes of total lifetime.

#### Table data and files

- Tables with reliable row keys can load large values on demand. View them in sections, save the original bytes or replace an editable non-key text or binary value from a file.
- Copy UPDATE reads only the row keys and selected columns. Finding a match in a hidden column temporarily reveals it and restores the previous layout when you finish.
- Large files of flat JSON or XML records are validated before import and written in batches. Table pages with large values can be exported one row at a time.

#### Connections and queries

- Use the eye button next to the password field to show or hide a password. Viewing a saved Keychain password requires Mac authentication. It is hidden again when the window loses focus.
- Read-only queries can inspect more MySQL and MariaDB settings, including the InnoDB page size and the current database’s character set and collation. Restricted variables now come with an explanation.

## 0.11.0 - 2026-12-30

### zh-Hans

#### 跨库复制

- 从「数据库 → 跨库复制」选择多个库或指定表，也可以右击单张表开始复制。支持同服和跨服的 MySQL 到 MySQL、MariaDB 到 MariaDB 复制。
- 可复制表结构、数据或两者。执行前能预览每张表的操作、建表语句和外键。选择重建时，会单独列出将被删除的目标表。
- 合并数据时保留目标表独有的记录。遇到相同主键，可为每张表选择跳过、覆盖或报错停止。
- 可逐表查看复制进度和结果。停止后，已提交的批次仍会保留。连接中断时可先查询回执，避免重复写入。

#### 查询与工作页

- 多库连接的查询标签和悬停提示会显示当前库名。后台标签切换数据库时，当前标签和对象树保持不变。
- 将鼠标移到后台标签上即可关闭该页，当前页保持选中。关闭有未保存草稿的后台工具页时，会先请你确认。

#### 稳定性

- 修复在 macOS 27 上将指针移到窗口标题栏或在该区域滚动时可能导致应用崩溃的问题。

### en

#### Copying between databases

- Choose Database → Copy Databases to select multiple databases or specific tables, or right-click a single table to start. Copy from MySQL to MySQL or MariaDB to MariaDB on the same server or across servers.
- Copy table structures, data or both. Preview each table’s planned action, CREATE TABLE statement and foreign keys. If you choose to recreate tables, SQLPier lists the target tables it will drop before you confirm.
- Merging keeps rows found only in the target. For matching primary keys, choose whether to skip, overwrite or stop with an error for each table.
- Track progress and results for each table. Stopping a copy preserves committed batches. If the connection drops, use Check Receipt before trying again to avoid duplicate writes.

#### Queries and tabs

- On connections with multiple databases, query tabs and their tooltips show the current database. Switching databases in a background tab leaves the active tab and object browser unchanged.
- Hover over a background tab to close it without switching tabs. SQLPier asks for confirmation before closing a background tool tab with unsaved drafts.

#### Stability

- Fixed a crash that could occur on macOS 27 when moving the pointer over the window title bar or scrolling there.

## 0.10.0 - 2026-12-30

### zh-Hans

#### SQL 片段与编辑

- 片段库提供 12 类共 80 个内置片段，可按名称、触发词或 SQL 搜索。插入菜单和自动补全会按数据库类型和版本筛选片段。
- 可以复制内置片段，也可以从头创建个人片段，设置触发词和适用数据库。插入时可带入选中文本并定位光标，不会执行 SQL。
- 修复光标停在纯注释行末时，运行当前语句可能误执行下一条 SQL 的问题。

#### 对象与连接

- 在对象树中选中数据库、表、视图、字段、索引或存储对象，按 ⌘C 即可复制原始名称。
- 连接表单有未保存的修改，或连接正在测试、保存时，更改搜索词不会打断当前操作。原搜索词、选中项和表单内容都会保留。

#### 查询结果与表数据

- 单元格有未保存的修改时，通过菜单或快捷键切换结果视图会保留编辑内容、选区和焦点。
- 对全部缓存行排序后，仍可单独重排当前页。翻页后恢复全部缓存的顺序，无需重新运行 SQL。
- 按 SQLite 单元格的当前值筛选时保留数值类型。修复在较窄的窗口中应用筛选后搜索框消失的问题。
- 独立表页的菜单现在会在运行查询前说明，新标签将立即读取最多 1,000 行，不沿用表页的筛选和排序。

### en

#### SQL snippets and editing

- Browse 80 built-in snippets in 12 categories and search by name, trigger or SQL. The insertion menu and autocomplete filter snippets by database type and version.
- Duplicate a built-in snippet or create your own, then choose a trigger and the databases it applies to. Inserting a snippet can include selected text and position the cursor without running SQL.
- Fixed an issue where running the current statement with the cursor at the end of a comment-only line could execute the next statement.

#### Objects and connections

- Select a database, table, view, column, index or stored object in the object browser and press ⌘C to copy its original name.
- If you try to change the search while a connection has unsaved edits or is being tested or saved, SQLPier keeps the original search text, selection and form contents.

#### Query results and table data

- When a cell has unsaved edits, trying to switch result views using a menu or shortcut preserves the edits, selection and focus.
- After sorting all cached rows, you can reorder just the current page. Changing pages restores the overall sort order without rerunning SQL.
- Filtering by a SQLite cell’s current value preserves its numeric type. Fixed an issue where applying a filter could hide the search field in narrower windows.
- The query command on a separate table tab now makes clear that it immediately loads up to 1,000 rows in a new tab without the table’s filters or sort order.

## 0.9.0 - 2026-12-30

### zh-Hans

#### 表格编辑与性能

- 表格编辑针对整数主键和定点小数生成更紧凑的 SQL，同时保留并发修改检查和唯一行定位。
- 批量粘贴按实际变更列生成更新，未修改列不再阻止保存；相同值的多行不重复生成条件。
- 页面、导入和编辑回读减少无进展轮询，复杂表格和大批量操作响应更快。

#### MCP 客户端接入

- 可开启本机 HTTP，让多个客户端共用同一后台。默认仍使用 stdio，两种方式可同时使用。
- 可复制 Codex、Claude Code 或通用 JSON 格式的 HTTP 配置，并在 SQLPier 中测试接入。
- 「客户端接入」可对比桌面与后台版本，查看正在运行的 stdio 桥接进程数和已登记的 HTTP 会话数。

#### 任务与审计

- 可查看 MCP 任务耗时，按时间、连接和状态筛选审计记录，并区分本地、stdio 和 HTTP 请求。
- 审计记录保存在本机，重启后台后仍可查看。最多保留 30 天或 10 万条，以先达到的限制为准。

#### 更新说明

- GitHub 发布页同时提供简体中文和英文说明。应用内更新会按 macOS 语言偏好显示相应语言的说明。

### en

#### Table editing and performance

- Table edits now generate more compact SQL for integer keys and exact decimal values while retaining optimistic concurrency and unique-row checks.
- Batch pastes update only the columns that actually changed, so an untouched column no longer blocks the save; identical values do not duplicate row conditions.
- Paging, imports and edit readback perform fewer no-progress polls, improving responsiveness for wide tables and larger batches.

#### MCP client access

- Enable local HTTP to let multiple clients share one background service. You can use it alongside stdio, which remains the default.
- Copy HTTP settings for Codex, Claude Code or other clients that use JSON, then test the connection in SQLPier.
- Client access shows the app and service versions side by side, along with counts of running stdio bridge processes and registered HTTP sessions.

#### Activity and audit

- View elapsed time for MCP tasks, filter audit records by time, connection and status, and distinguish local requests from stdio and HTTP requests.
- Audit records stay on your Mac across service restarts. SQLPier keeps up to 30 days or 100,000 records, whichever limit comes first.

#### Release notes

- GitHub releases include notes in Simplified Chinese and English. In-app updates show the notes in your preferred macOS language.

## 0.8.1 - 2026-12-29

### zh-Hans

#### 窗口与工具栏

- 修复连接标签与工具栏重叠的问题。
- 在不同尺寸的显示器之间切换后，窗口会更好地保留原有大小和最大化状态。

#### MCP 兼容性

- 通过隐藏服务器地址的 MySQL 代理连接时，如果代理能在原连接上保持事务，现在也可以在一次请求中执行批量事务。

### en

#### Windows and toolbars

- Fixed an issue where connection tabs overlapped the toolbar.
- Windows now better retain their size and zoom state when you switch between displays of different sizes.

#### MCP compatibility

- You can now run a batch in a single transaction through a MySQL proxy that hides the server address, provided the proxy keeps the transaction on the original connection.
