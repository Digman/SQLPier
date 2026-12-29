# 更新日志 / Changelog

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
