# 更新日志 / Changelog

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
