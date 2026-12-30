# 更新日志 / Changelog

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
