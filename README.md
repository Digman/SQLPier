# SQLPier

[English](README.en.md) · [使用手册](docs/USER_GUIDE.md) · [菜单与快捷键](docs/MENUS.md) · [参与开发](CONTRIBUTING.md)

SQLPier 是一款原生 macOS 数据库工作台，支持 **MySQL、MariaDB 和 SQLite**。在同一窗口切换服务器，编写 SQL、查看执行计划、编辑数据和表结构。Swift 与 AppKit 负责界面，Rust 服务管理会话，也可以独立为 MCP 客户端提供结构查询、数据分析和按连接授权的批量写入和表结构修改。

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/workspace-zh-Hans-dark.png">
  <img src="docs/images/workspace-zh-Hans-light.png" alt="SQLPier 中文工作台，左侧展开订单表结构，右侧显示 SQL 编辑器和 100 条示例订单的查询结果">
</picture>

[浅色截图](docs/images/workspace-zh-Hans-light.png) · [深色截图](docs/images/workspace-zh-Hans-dark.png)

## 安装测试版

适用于 **Apple 芯片 Mac，macOS 13 或更高版本**。在 [GitHub Releases](https://github.com/Digman/SQLPier/releases) 下载同一版本的 `macOS-arm64.dmg` 和 `.dmg.sha256` 文件。按[打包说明](docs/PACKAGING.md#校验下载)核对 SHA-256，打开磁盘映像，将 `SQLPier.app` 拖到「应用程序」，然后推出映像。旧版若只提供应用 ZIP，请下载对应的 `.zip.sha256` 校验后解压安装。

应用使用临时签名，尚无 Developer ID 签名和 Apple 公证。macOS 可能会阻止首次打开。请先确认下载来源，或按下面的步骤在本机编译。

支持应用内更新的发行版提供「SQLPier → 检查更新…」。旧版本需先手动安装一次带此菜单的 DMG。「设置 → 通用 → 软件更新」默认自动检查正式版，可选择接收测试版。确认安装前，请先处理运行中的查询、事务和未保存的修改。独立启动的 MCP 后台会继续运行。本机签名版可用 `--local --updates` 检查新版，需用原签名身份手动更新。仅指定 `--local` 时，检查入口会说明如何启用。详见[更新与发布](docs/PACKAGING.md#sparkle-应用内更新)。

## 从源码运行

需要 macOS 13 或更高版本、Xcode（Swift 5.10 或更高版本）、Rust 1.89 或更高版本和 Python 3。本地验证使用 Apple 芯片 Mac。请在项目根目录运行，输出路径已有同名应用时换一个路径。

```sh
bash scripts/build.sh dist/SQLPier.app
open dist/SQLPier.app
```

## 试用示例数据库

在欢迎页选择「试用示例数据库」，即可用内存中的 1,250 条订单练习查询。把下面的 SQL 粘贴到编辑器，按 **⌘R**，可以看到按销售额排列的四个地区。每个示例标签都有独立的数据，关闭后自动释放。

```sql
SELECT region, COUNT(*) AS orders, ROUND(SUM(amount), 2) AS revenue
FROM orders
GROUP BY region
ORDER BY revenue DESC;
```

## 使用自己的数据库

- **连接**　按 **⌘K** 管理服务器或打开 SQLite 文件。可以指定可见数据库、导入收藏或[编辑连接文件](docs/CONNECTION_LIBRARY.md)。普通连接默认可读写，连接远程服务器时请配置 TLS 或 SSH。
- **查询**　按 **⌘R** 执行选区或当前语句，按 **⇧⌘R** 运行全部语句。每个查询标签使用独立会话。
- **浏览与编辑**　双击左侧表名打开「表数据」，在这里筛选、排序和编辑可写记录。「结果」保留 SQL 返回的数据。打开「结构」可以检查字段和索引、复制建表语句。

## 让 AI 使用已授权的连接

默认使用 **stdio**，每个客户端启动一个 `sqlpier mcp` 桥接进程。同时使用多个客户端时，可在「设置 → MCP 服务 → 客户端接入」启用**本机 HTTP**，让客户端直接连接同一后台。HTTP 默认关闭。旧的 `sqlpier http [port]` 命令已移除，迁移请看[接入指南](docs/USER_GUIDE.md#mcp-与服务)。

在「设置 → MCP 服务 → 连接授权」中开启「允许访问」，MCP 客户端默认只能读取数据。需要批量修改数据或表结构时，打开「允许写入」，由客户端使用 `execute_sql`。权限由所有接入客户端共用，按库限制请使用数据库账号权限。也可将访问范围限制为仅看结构或读取少量样例。到「客户端接入」复制所选方式的配置。HTTP 配置含私密令牌。开启菜单栏图标后，关闭最后一个窗口仍可使用 MCP。按 ⌘Q 退出会停止本应用启动的服务。MCP 客户端不会自行唤醒它。

不使用 MCP 时，可以在「查询」菜单预览脱敏上下文或从剪贴板导入 SQL 草稿。导入后会新建标签页，运行由你决定。

为连接授权后，只要 SQLPier 后台在运行且凭据可用，MCP 就能直接查询，无需先打开数据库或编辑器标签页。也可单独运行 `sqlpier serve` 保持后台可用。

使用 MCP 时，先让客户端列出已授权的连接和可见数据库，再按关键字查表、核对字段和索引，最后只采样需要的列。做统计时，可用 `count_rows` 获取精确行数，或用 `run_query` 的 `params` 绑定筛选值。多个独立结果集可用 `run_query(statements)` 一次取回；同库多条增删改可用 `execute_sql(statements)` 整批确认并提交事务。详见 [MCP 工具与参数](docs/PROTOCOL.md#mcp-clients) 和[数据与隐私](SECURITY.md)。

## 开发与发布

[技术设计](docs/DESIGN.md) · [语言包](docs/LOCALIZATION.md) · [功能与验证索引](docs/PLAN.md) · [验证记录](docs/VERIFICATION.md) · [构建和打包](docs/PACKAGING.md)

## 许可证

SQLPier 的代码、文档、图标和设计素材采用 [MIT 许可证](LICENSE)。分发时请保留版权和许可声明。第三方组件沿用各自的许可，详见[依赖清单](docs/DEPENDENCIES.md)和[第三方声明](THIRD_PARTY_NOTICES.txt)。
