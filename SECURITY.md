# 数据与隐私 / Data and privacy

- 新建普通连接默认允许读写。连接远程服务器时请启用证书验证或已配置的 SSH 隧道。生产环境在客户端强制只读。建议服务器账号也仅授予实际需要的最小权限。
- `connections.json` 用于编辑和交换当前连接。`connection-state.json` 仅供服务使用，勿复制或提交。密码使用临时内存或可选的 macOS 钥匙串。导出与导入默认不带密码，导出文件仍含服务器、账号和本地路径。只有主动勾选并确认后才会查找本机原始收藏的钥匙串密码。外部 plist 只能用于比对连接，钥匙串地址取自经核对的本机原始收藏。已有连接只允许为唯一匹配、未共享且没有已保存或临时密码的目标补充密码。断开工作区不会清空服务的临时密码。停止服务前请先处理事务并断开全部客户端。
- 收藏、工作区、SQL 文件、导出、截图和剪贴板可能包含敏感内容。分享前检查 SQL 中的字面量、注释、主机、库名和表名。服务报错可能含驱动或服务器返回的原文。
- MCP 需要单独授权。授权后客户端可以读取这个账号可访问的数据。推荐专用只读账号与 stdio。请勿将本地管理 socket 或管理 CLI 交给不受信任的工具。修改连接参数会撤销之前的 MCP 授权。只改名称、分组或加载方式会保留授权。文件校验失败时保留有效状态，包括原有授权。需要撤权请在设置中操作。
- 应用无法确认写入结果时，先通过独立查询核实结果。停止请求或断开连接都无法证明已执行的写入回滚。
- 发现安全问题，请通过 [GitHub 私密漏洞报告](https://github.com/Digman/SQLPier/security/advisories/new) 联系维护者。请附上 SQLPier 和 macOS 版本、使用合成数据的复现步骤及脱敏结果。请勿公开凭据、令牌、证书、私钥、连接配置、数据库或未经审查的日志。

## English

Only edit `connections.json`. Keep the service-owned `connection-state.json` private. Exports contain private endpoint information and paths but exclude passwords and grants. Keychain transfer requires explicit opt-in and confirmation. Exported plists can match endpoints. Only verified original favorites on this Mac supply Keychain addresses. Password-only updates require a unique unshared connection with no saved or temporary password. New connections start unshared. Endpoint changes revoke access. Invalid edits leave the last valid settings and grants active. Use Settings to revoke access immediately.

New ordinary profiles allow writes and start with TLS disabled. Use a verified transport and least-privilege database accounts. Production profiles and MCP sessions enforce read-only access. Every MCP grant exposes data accessible to the underlying account. Keep management RPC private. Review saved queries, exported workspaces, clipboard contents and driver errors for sensitive data. Always verify the outcome of an interrupted write before attempting it again.

[Report a vulnerability privately on GitHub](https://github.com/Digman/SQLPier/security/advisories/new). Include the SQLPier and macOS versions, steps to reproduce with synthetic data and redacted results. Keep credentials, connection files, databases and private logs out of reports and public issues.
