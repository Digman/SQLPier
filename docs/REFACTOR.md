# 跨模块回归指南

从变更影响的操作选择测试。完整命令、工具链和数据库环境见[贡献指南](../CONTRIBUTING.md)，各项的实现位置见[功能与验证索引](PLAN.md)。

| 涉及的操作 | 优先检查 | 关键结果 |
|---|---|---|
| 菜单、键盘和命令搜索 | [菜单分发](VERIFICATION.md#d10)、[快捷键](VERIFICATION.md#d26)、[搜索](VERIFICATION.md#d95) | 切换焦点、选区或连接后，入口提示与实际目标一致。改键和清除即时生效 |
| 输入和补全 | [编辑器](VERIFICATION.md#d04)、[词库](VERIFICATION.md#q02) | 覆盖输入法组合、引号、注释、别名和过期候选。用户输入的 SQL 保持原文 |
| 连接与访问 | [凭据](VERIFICATION.md#b02)、[连接文件](VERIFICATION.md#c07)、[工作区](VERIFICATION.md#d30) | 预览、取消和持久化失败后核对磁盘与活动会话。修改收藏不改变已绑定的查询目标 |
| MCP 和对象目录 | [MCP 工具](VERIFICATION.md#c08)、[目录加载](VERIFICATION.md#d27) | 用两个客户端切换库、换密、撤权并取消在途读取。区分冷启动与复用，检查过期数据不会返回 |
| 查询、编辑和导入 | [回执](VERIFICATION.md#d38)、[网格写入](VERIFICATION.md#d70)、[文件](VERIFICATION.md#e06) | 用独立连接核对提交范围和回滚结果。丢失回执后只查询原请求，核对已执行的批次 |
| 表结构与工具页 | [目标绑定](VERIFICATION.md#d90)、[主键和外键](VERIFICATION.md#h11)、[暂存](VERIFICATION.md#h12) | 切库、改名、刷新和外部修改后再保存，确认过期草稿无法写到其他对象 |
| 结果、历史与报告 | [选区](VERIFICATION.md#e05)、[报告](VERIFICATION.md#e25)、[分页](VERIFICATION.md#d99) | 对比单元格、矩形、整行和跨页复制，检查 NULL、空串、二进制和 Markdown 转义。报告默认排除原 SQL 和库名 |
| 生命周期与分发 | [会话过期](VERIFICATION.md#b07)、[标准包](VERIFICATION.md#d20)、[归档](VERIFICATION.md#g07) | 检查后台服务归属、取消和退出后的文件锁。用标准应用核对签名、资源和许可文件 |

## 定位失败

- 命令存在但无法使用时，先查窗口焦点、活动工作页、选区和权限，再查菜单校验与实际处理函数。中英文路径见[菜单与快捷键](MENUS.md)。
- 写入结果不明时，保留会话和原请求标识，按[本地协议](PROTOCOL.md)查询回执。在隔离环境中复现断线，再用独立读取核对最终数据。
- 性能变化应记录构建类型、架构、数据规模、缓存状态和采样区间。将目录加载、SQL 执行、结果传输与窗口布局分开测量。
