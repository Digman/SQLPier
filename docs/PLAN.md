# SQLPier 功能与验证索引

按[工作流程](FEATURES.md)查找入口，按[跨模块回归](REFACTOR.md)选择测试。表中的编号用于关联代码、依赖和[验证记录](VERIFICATION.md)，不随文档排序变化。

| 范围 | 检查内容 |
|---|---|
| A、B、C | 设计与协议、数据库驱动、会话、命令行与 MCP |
| D、E、H | 工作台、数据操作、窗口与表结构编辑 |
| F、G | 品牌、语言、源码与分发 |
| Q、R | SQL 编辑器与跨模块流程 |

“通过”表示已有实现及对应条件下的检查记录。不同引擎、版本和运行环境的限制以记录正文为准。复核某个版本时，仍需对该版本执行适用的测试。

| ID | 检查内容 | 依赖 | 状态 | 实现位置 | 证据或缺口 |
|---|---|---|---|---|---|
| A01 | 根据工作流程明确模块、权限、性能、故障、回退 | - | 通过 | docs/DESIGN.md | [验收记录](VERIFICATION.md#a01) |
| A02 | 检查编号、实现路径、依赖与证据的完整性 | A01 | 通过 | scripts/check_plan.py | [验收记录](VERIFICATION.md#a02) |
| A03 | RPC、CLI、MCP 工具、传输、会话和错误契约与实际实现一致 | A01 | 通过 | docs/PROTOCOL.md | [验收记录](VERIFICATION.md#a03) |
| B01 | Release 编译、Rust 单测、严格 Clippy，工具链可复现 | A01 | 通过 | Cargo.toml | [验收记录](VERIFICATION.md#b01) |
| B02 | 保存、解锁、移除和重启恢复连接。密码不落配置与日志，Keychain 可选 | B01 | 通过 | tests/lifecycle.py | [验收记录](VERIFICATION.md#b02) |
| B03 | MySQL 8.4 身份、中文、NULL、临时表、修改与回滚及多结果 | B01 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#b03) |
| B04 | MariaDB 10.11 同组行为测试 | B01 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#b04) |
| B05 | SQLite 本地文件及内置样例，检查只读、编辑、取消与禁止附加库 | B01 | 通过 | tests/interruptions.py | [验收记录](VERIFICATION.md#b05) |
| B06 | TLS 校验主机与 CA。SSH 仅回环、严格主机验证、失败退出和清理 | B01 | 通过 | tests/transport.py | [验收记录](VERIFICATION.md#b06) |
| B07 | 多服务器、同库多标签隔离事务，会话关闭、过期和服务退出无竞态 | B01 | 通过 | tests/idle_expiry.py | [验收记录](VERIFICATION.md#b07) |
| B08 | 分页与多结果，NULL、空串、二进制、容量上限，过期缓存释放 | B01 | 通过 | src/store.rs | [验收记录](VERIFICATION.md#b08) |
| B09 | 读写权限、表格修改确认、取消、超时、断线不重试和不确定状态提示 | B01 | 通过 | tests/transport.py | [验收记录](VERIFICATION.md#b09) |
| B10 | 连接时兼容缺失或异常的服务器标识，核对取消目标和目录缓存，后台异常及并发上限后可恢复 | B01,B09 | 通过 | src/service.rs | [验收记录](VERIFICATION.md#b10) |
| C01 | CLI 快捷方式、离线帮助、启停、无参交互、桌面同权、连接管理、结构、查询任务、事务、写入、导出、进程操作、跨库复制向导和 JSON 单次确认与回执，独立服务与应用服务分开管理 | B01 | 通过 | tests/cli.py | [验收记录](VERIFICATION.md#c01) |
| C02 | stdio 初始化、工具列表、查询、撤销与多个客户端，消息不串流 | C01 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#c02) |
| C03 | stdio 升级兼容、工具刷新、后台重连、旧命令退出及写入回执丢失 | C01 | 通过 | tests/mcp_compat.py | [验收记录](VERIFICATION.md#c03) |
| C04 | MCP 默认拒绝、授权范围与撤销、专用只读会话、限制和审计脱敏 | B09 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#c04) |
| C05 | MCP 元数据、采样、解释、搜索、历史、结构比较与自身任务管理 | C02 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#c05) |
| C06 | 批量开启、撤销和持久化，版本冲突整批拒绝，撤权取消，重启后区分授权与解锁 | C01,C02 | 通过 | src/service.rs | [验收记录](VERIFICATION.md#c06) |
| C07 | 连接文件、结构校验、目录合并、外部编辑、失效恢复与会话隔离 | C01,C06 | 通过 | src/service/library.rs | [验收记录](VERIFICATION.md#c07) |
| C08 | MCP 显式选库、元数据分页、字段与外键、投影采样、错误提示与任务隔离 | C02,C04,C05,C06 | 通过 | tests/mcp_tools.py | [验收记录](VERIFICATION.md#c08) |
| D01 | AppKit 三层标签、分栏拖动、隐藏恢复、连接环境与状态显示 | B01 | 通过 | macOS/Application/MainWindow.swift | [验收记录](VERIFICATION.md#d01) |
| D02 | 新建与测试连接、选择 SQLite、凭据输入、切换断开、重开和错误保留 | D01 | 通过 | macOS/Connections/Connections.swift | [验收记录](VERIFICATION.md#d02) |
| D03 | Auto 与 Manual，直接加载目录、切库、按需加载、搜索防抖和旧结果隔离 | D01 | 通过 | macOS/Catalog/Catalog.swift | [验收记录](VERIFICATION.md#d03) |
| D04 | 多标签独立编辑、语法色、选区或当前语句、全文、停止、解释和格式化 | D01 | 通过 | macOS/Query/QueryPane.swift | [验收记录](VERIFICATION.md#d04) |
| D05 | 自动补全、历史、收藏、文件打开保存、快捷键与快速搜索 | D04 | 通过 | macOS/Query/QueryLibrary.swift | [验收记录](VERIFICATION.md#d05) |
| D06 | 结果集切换、消息、批量刷新、分页、筛选、排序、滚动状态与表预览 | B08,D01 | 通过 | macOS/Results/ResultTabs.swift | [验收记录](VERIFICATION.md#d06) |
| D07 | 连接排序、独立窗口、左右分屏对照两台服务器、结构与数据差异 | D02,D06 | 通过 | macOS/Application/MainWindow.swift | [验收记录](VERIFICATION.md#d07) |
| D09 | 工作台布局、工具栏及选库、三级标签、对象树、紧凑结果网格、五段状态栏和 macOS 适配 | D01 | 通过 | macOS/Application/Toolbar.swift | [验收记录](VERIFICATION.md#d09) |
| D08 | MCP 连接授权、状态、客户端、任务、审计来源与刷新保留筛选、权限说明和撤销 | C02,D01 | 通过 | macOS/Settings/Settings.swift | [验收记录](VERIFICATION.md#d08) |
| D10 | 核对主菜单、上下文菜单、快捷键与实际分发，按路径列出验证范围 | D09 | 通过 | docs/MENUS.md | [验收记录](VERIFICATION.md#d10) |
| D11 | macOS 独立设置窗、语言与主题、编辑器、网格、MCP 授权和审计分区 | D08 | 通过 | macOS/Settings/Settings.swift | [验收记录](VERIFICATION.md#d11) |
| D12 | 设置页录制快捷键、检测冲突、恢复默认值、应用菜单立即同步 | D01 | 通过 | macOS/Settings/Shortcuts.swift | [验收记录](VERIFICATION.md#d12) |
| D13 | 表结构独立入口、字段与索引编辑预览、查看和直接复制建表语句 | D01 | 通过 | macOS/Schema/Structure.swift | [验收记录](VERIFICATION.md#d13) |
| D14 | 连接面板异步等待、失败保留输入可重试、保存成功打开工作区 | D01 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d14) |
| D15 | 新建 MySQL 和 MariaDB 默认关闭 TLS，历史配置不变，远程明文直连只在连接表单内提示 | D14 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d15) |
| D16 | 连接管理支持检索、新建、编辑、复制、移除和测试，配置标识稳定、凭据保护及冲突检测 | D14 | 通过 | macOS/Connections/Connections.swift | [验收记录](VERIFICATION.md#d16) |
| D17 | 对象树、连接、查询标签、编辑器和结果行右键菜单定位到点击目标，禁用不可用操作 | D01 | 通过 | macOS/Application/ContextMenus.swift | [验收记录](VERIFICATION.md#d17) |
| D18 | 统一连接、表结构、通用输入与 SQL 预览对话框，核对双语和亮暗模式 | D01 | 通过 | macOS/Shared/FormDialog.swift | [验收记录](VERIFICATION.md#d18) |
| D19 | 新建连接默认读写，用户可选只读，生产和 MCP 保持只读，旧配置不被重写（生产策略由 H03 更新） | D14 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d19) |
| D20 | 产品包不包含开发、计划、验收及项目说明文件，运行时白名单校验和独立本地化帮助窗口 | D01 | 通过 | scripts/check_package.py | [验收记录](VERIFICATION.md#d20) |
| D21 | 连接收藏树、嵌套分组、拖放/移动、搜索、重命名与安全移除、同组复制 | D01 | 通过 | macOS/Connections/Connections.swift | [验收记录](VERIFICATION.md#d21) |
| D22 | MariaDB 样例库的双语连接、结构、前缀索引及 131 列宽表 | D01,E11,E12 | 通过 | tests/local_lab.py | [验收记录](VERIFICATION.md#d22) |
| D23 | 紧凑的通用提示、取消默认、滚动长消息、区分草稿和事务提示 | D01 | 通过 | macOS/Shared/FormDialog.swift | [验收记录](VERIFICATION.md#d23) |
| D24 | 设置窗统一侧栏、主题和语言、编辑器与真实表格预览，MCP 和快捷键同窗切换 | D11 | 通过 | macOS/Settings/Settings.swift | [验收记录](VERIFICATION.md#d24) |
| D25 | 快捷键命令表、筛选与录制，执行 ⌘R、全文 ⇧⌘R、刷新 ⌥⌘R，保留旧别名与冲突检测 | D12 | 通过 | macOS/Settings/Shortcuts.swift | [验收记录](VERIFICATION.md#d25) |
| D26 | 常用快捷键、菜单上下文与焦点切换，结构对比的查找与刷新跟随当前页面 | D01 | 通过 | macOS/Settings/Shortcuts.swift | [验收记录](VERIFICATION.md#d26) |
| D27 | 大库名称流、首次精确查找、授权缓存、分页对象树与后台核对，切库和刷新隔离 | D01 | 通过 | src/catalog.rs | [验收记录](VERIFICATION.md#d27) |
| D28 | 数据库范围留空、单库与分号多库，表单、对象树、下拉与恢复一致，指定库不枚举全库 | D01 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d28) |
| D29 | 对象树分组双击及回车展开收起，具体表和视图打开数据，字段与索引定位，空白无操作 | D01 | 通过 | macOS/Application/Workspace.swift | [验收记录](VERIFICATION.md#d29) |
| D30 | 名称、加载方式与环境标签可直接更新。保存技术参数或权限后已有工作区保留原绑定，仅主动重连时复核并替换选中的工作区 | D01 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d30) |
| D31 | 菜单栏开关、收起、恢复、关窗重建、退出时停止自有服务与 MCP 离线处理 | D01,C01 | 通过 | macOS/Application/StatusMenu.swift | [验收记录](VERIFICATION.md#d31) |
| D32 | 对象树字段图标，18 类统一轮廓、尺寸、线宽、居中和选中态，双语和深浅色 | D01 | 通过 | macOS/Catalog/FieldIcon.swift | [验收记录](VERIFICATION.md#d32) |
| D33 | 设置内搜索、多选、全选当前筛选结果、开启与关闭预览、逐连接回读和状态栏汇总 | D31,C06 | 通过 | macOS/Settings/MCPAccess.swift | [验收记录](VERIFICATION.md#d33) |
| D34 | 解释仅限单条只读查询，分隔符历史和光标边界，格式化保留标识符大小写 | D04 | 通过 | macOS/Query/SQLScript.swift | [验收记录](VERIFICATION.md#d34) |
| D35 | 自选 SQL、结果、对象树字体与字号，实时预览、重开保留和缺字库回退 | D01,D04,D06 | 通过 | macOS/Shared/Typography.swift | [验收记录](VERIFICATION.md#d35) |
| D36 | 左侧按库名和当前库表、视图搜索，范围切换、结果定位和保留加载边界 | D03 | 通过 | macOS/Catalog/Catalog.swift | [验收记录](VERIFICATION.md#d36) |
| D37 | 关闭时区分普通浏览、草稿和事务风险，SQL 文件还原保存内容后清除修改标记 | D01 | 通过 | macOS/Application/SessionClose.swift | [验收记录](VERIFICATION.md#d37) |
| D38 | 确认期间目标稳定、执行回执只读找回、旧服务和状态未知保护 | D01,B09 | 通过 | src/service.rs | [验收记录](VERIFICATION.md#d38) |
| D39 | 表数据和信息页签与预览右键、查找、复制和准确定位 | D01 | 通过 | macOS/Results/PreviewActions.swift | [验收记录](VERIFICATION.md#d39) |
| D40 | 结果右键分组，复制单元格、矩形、完整一行或多行、全部缓存结果 | D01 | 通过 | macOS/Grid/GridCopy.swift | [验收记录](VERIFICATION.md#d40) |
| D41 | 单列精确筛选、NULL 与空串、重置筛选与排序 | D01 | 通过 | macOS/Grid/GridFilter.swift | [验收记录](VERIFICATION.md#d41) |
| D42 | 单条只读查询的实测性能、同会话诊断、估算执行计划、阶段与增量及降级 | D34,B05,B09 | 通过 | src/profiler.rs | [验收记录](VERIFICATION.md#d42) |
| D43 | 分析标签采集开关、分组、诊断、复制与离线 HTML 报告，中英文 | D42,D39 | 通过 | macOS/Query/ProfilerPane.swift | [验收记录](VERIFICATION.md#d43) |
| D44 | 消息与历史页签和正文的右键操作、焦点、错误筛选、历史保存与清空 | D01 | 通过 | macOS/Results/OutputText.swift | [验收记录](VERIFICATION.md#d44) |
| D45 | 分析页按后台能力显示不兼容提示，快速进入 MCP 设置，菜单按标签切换采集 | D42 | 通过 | macOS/Query/ProfilerPane.swift | [验收记录](VERIFICATION.md#d45) |
| D46 | 对象类型感知的 F2、F6 与按格式打开导出预览的快捷操作 | D01 | 通过 | macOS/Settings/Shortcuts.swift | [验收记录](VERIFICATION.md#d46) |
| D47 | 分析页分段控件、窄窗菜单、自动采集的字号均小于上排结果标签 | D43 | 通过 | macOS/Query/ProfilerPane.swift | [验收记录](VERIFICATION.md#d47) |
| D48 | 工具栏可选仅图标、图标与文字，数据库控件和无障碍名称保留 | D01 | 通过 | macOS/Application/Toolbar.swift | [验收记录](VERIFICATION.md#d48) |
| D49 | 左侧搜索和元数据设置同一行，只在搜索时显示匹配计数 | D01 | 通过 | macOS/Catalog/BrowserSearch.swift | [验收记录](VERIFICATION.md#d49) |
| D50 | 对象树用 8 pt 可见区域和等宽细线，检查器沿用标准尺寸 | D01 | 通过 | macOS/Catalog/FieldIcon.swift | [验收记录](VERIFICATION.md#d50) |
| D51 | 全结果缓存检索和列条件分页，首尾、零行、取消、失效及延迟字段定位 | D06 | 通过 | macOS/Results/ResultFilter.swift | [验收记录](VERIFICATION.md#d51) |
| D52 | 结果属于 SQL，表数据跟随对象树，独立表标签按需打开 | D06 | 通过 | macOS/Tables/TableBrowser.swift | [验收记录](VERIFICATION.md#d52) |
| D53 | 表结构中直接改列名、类型、NULL 属性、默认值和注释，明确两种数据库的差异 | D01 | 通过 | macOS/Schema/StructureInline.swift | [验收记录](VERIFICATION.md#d53) |
| D54 | 字体与字号只在「字体」页配置，编辑器与结果表格保留预览 | D24,D35 | 通过 | macOS/Settings/Settings.swift | [验收记录](VERIFICATION.md#d54) |
| D55 | 表数据总行数、估算标签与按需精确统计，区分 SQL 结果行数 | D52 | 通过 | macOS/Tables/TableCount.swift | [验收记录](VERIFICATION.md#d55) |
| D56 | 桌面 MySQL 进程列表、状态与变量直接查询，保持 MCP 边界 | B09,C04 | 通过 | src/policy.rs | [验收记录](VERIFICATION.md#d56) |
| D57 | 读写连接按 ⌘R 或 ⇧⌘R 直接执行，表格修改预览紧凑显示 | D38,D42,D56 | 通过 | macOS/Query/QueryOrigin.swift | [验收记录](VERIFICATION.md#d57) |
| D58 | 普通按键与退出不创建隐藏设置窗口，快捷键列表按页加载 | D24,D35 | 通过 | macOS/main.swift | [验收记录](VERIFICATION.md#d58) |
| D59 | 首次打开、没有活动连接和关闭最后一个工作区时的主窗口切换，保留显式示例偏好 | D01 | 通过 | macOS/Application/StartPage.swift | [验收记录](VERIFICATION.md#d59) |
| D60 | 内嵌连接管理，管理器与工作区内的连接面板共享搜索、文件夹、编辑和测试逻辑 | D59 | 通过 | macOS/Connections/Connections.swift | [验收记录](VERIFICATION.md#d60) |
| D61 | 窗口顶部连接标签、分组工具栏、矢量图标、两种显示模式、选库控件与对象树对齐 | D01 | 通过 | macOS/Application/Toolbar.swift | [验收记录](VERIFICATION.md#d61) |
| D62 | 蓝灰色浅色界面、原深色配色、SQL 工作区、表格和断线提示 | D61 | 通过 | macOS/Application/Workspace.swift | [验收记录](VERIFICATION.md#d62) |
| D63 | macOS 27 中英文、深浅色、两种宽度的窗口对照及可独立查看的 PNG | D59,D60,D61,D62 | 通过 | macOS/UITests/LayoutVisualTests.swift | [验收记录](VERIFICATION.md#d63) |
| D64 | 表数据与结果的表头、行号、选中态和工具栏对齐，复用字段查看器 | D62 | 通过 | macOS/Tables/TableBrowser.swift | [验收记录](VERIFICATION.md#d64) |
| D65 | 表数据按全列文本和字段组合条件查询，支持当前值快速筛选、清除与独立分页，保留页内查找 | D64 | 通过 | macOS/Tables/TableFilter.swift | [验收记录](VERIFICATION.md#d65) |
| D66 | 弹窗操作区共用间距，覆盖查看器、结构、连接、设计器、筛选、导入导出、比较与通用确认 | D60,D64,D65 | 通过 | macOS/Shared/Kit.swift | [验收记录](VERIFICATION.md#d66) |
| D67 | 快捷键四列垂直居中，统一选中背景和操作按钮间距 | D62,D66 | 通过 | macOS/Settings/KeyboardPane.swift | [验收记录](VERIFICATION.md#d67) |
| D68 | 提示、工具窗口、设置和连接共用字号层级，保留内容字体偏好 | D66 | 通过 | macOS/Shared/FormDialog.swift | [验收记录](VERIFICATION.md#d68) |
| D69 | 表数据和独立表标签在网格改值，支持同一行连续编辑、跨行保存、单格取消、整行撤销和行操作 | D64,D65 | 通过 | macOS/Grid/GridEditing.swift | [验收记录](VERIFICATION.md#d69) |
| D70 | 表格写入使用原会话，核对结构与主键、处理修改冲突、断线和回读 | D69 | 通过 | macOS/Grid/GridSave.swift | [验收记录](VERIFICATION.md#d70) |
| D71 | 标题栏空白区由系统响应双击和拖动，保留连接标签和工具栏操作 | D61 | 通过 | macOS/Application/WindowPresentation.swift | [验收记录](VERIFICATION.md#d71) |
| D72 | 表数据按点击顺序跨页联合排序，支持表头菜单、优先级与取消 | D65,D69,D70 | 通过 | macOS/Tables/TableSort.swift | [验收记录](VERIFICATION.md#d72) |
| D73 | 数据网格、结构和同类列表统一选中行与编辑焦点 | D66,D68,D69 | 通过 | macOS/Shared/Kit.swift | [验收记录](VERIFICATION.md#d73) |
| D74 | 首窗铺满可用区域，关闭重开恢复普通窗口位置、大小和最大化状态，新窗口同屏错开，换屏后适配可用区域 | D01,D71 | 通过 | macOS/Application/WindowPlacement.swift | [验收记录](VERIFICATION.md#d74) |
| D75 | ⌘N 新建窗口，⌘K 管理连接，⇧⌘K 在当前窗口新建连接，⇧⌘N 复用当前配置 | D12,D60 | 通过 | macOS/Application/Menus.swift | [验收记录](VERIFICATION.md#d75) |
| D76 | 连接页和连接面板均支持 Tab 和 Shift-Tab，动态表单跳过隐藏和禁用项 | D60 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d76) |
| D77 | 连接表单三页共用对齐规则，元数据说明随文字高度排版，推荐标记紧跟选项 | D60,D76 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d77) |
| D78 | 高级页区分 TLS 与 SSH，支持选择、粘贴或拖入单个 CA 文件，两页共用 TLS 状态 | D60,D76 | 通过 | macOS/Connections/CertificatePathField.swift | [验收记录](VERIFICATION.md#d78) |
| D79 | 中英文导入导出窗口、连接文件与收藏解析、分组预览、过滤、选择、重复、取消和变更刷新 | D21,C07 | 通过 | macOS/Connections/ConnectionTransferSheet.swift | [验收记录](VERIFICATION.md#d79) |
| D80 | 读取本机原始收藏并按用户选择迁移钥匙串密码 | D79 | 通过 | macOS/Connections/ConnectionTransfer.swift | [验收记录](VERIFICATION.md#d80) |
| D81 | 连接表单的输入、占位符、密码和加载提示垂直居中。支持显隐输入密码，查看钥匙串密码前须验证身份 | D01 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d81) |
| D82 | 两个工作区一键并排，多个工作区按名称和库选择，标签可指定另一侧 | D18 | 通过 | macOS/Application/MainWindow.swift | [验收记录](VERIFICATION.md#d82) |
| D83 | 建库表单读取服务器默认值，独立会话直接创建一次，核对回执、范围和新库定位 | D18 | 通过 | macOS/Schema/DatabaseSheet.swift | [验收记录](VERIFICATION.md#d83) |
| D84 | 统一改库与删库入口，固定目标并生成草稿，复制表可选数据 | D18 | 通过 | macOS/Application/Commands.swift | [验收记录](VERIFICATION.md#d84) |
| D85 | 标签、表、索引、收藏、文件夹原位命名，行号在编辑器内跳转 | D18 | 通过 | macOS/Shared/InlineName.swift | [验收记录](VERIFICATION.md#d85) |
| D86 | 表工具、行操作、列位置使用上下文菜单并检查操作目标 | D18 | 通过 | macOS/Query/Operations.swift | [验收记录](VERIFICATION.md#d86) |
| D87 | 统一输入、结构操作、查询构建、授权与只读详情的排版及键盘行为 | D18 | 通过 | macOS/Shared/FormDialog.swift | [验收记录](VERIFICATION.md#d87) |
| D88 | 覆盖操作流程、双语与外观切换，集中验证并记录实际覆盖范围 | D82,D83,D84,D85,D86,D87 | 通过 | macOS/UITests/WorkflowVisualTests.swift | [验收记录](VERIFICATION.md#d88) |
| D89 | 工具窗口独立移动、缩放、键盘关闭、来源与生命周期 | D88 | 通过 | macOS/Shared/ToolWindow.swift | [验收记录](VERIFICATION.md#d89) |
| D90 | 表操作固定连接和库，隔离执行，单次提交、结果核对和资源释放 | D83 | 通过 | macOS/Schema/DatabaseCreation.swift | [验收记录](VERIFICATION.md#d90) |
| D91 | 建表、复制、重命名直接执行，清空和删除经确认执行 | D89,D90 | 通过 | macOS/Schema/TableDesigner.swift | [验收记录](VERIFICATION.md#d91) |
| D92 | 保存结构、列、索引和外键，预览与执行一致，删除需确认 | D89,D90 | 通过 | macOS/Schema/Structure.swift | [验收记录](VERIFICATION.md#d92) |
| D93 | 视图勾选与活动窗口、标签、表格密度和外观同步 | D88 | 通过 | macOS/Application/Menus.swift | [验收记录](VERIFICATION.md#d93) |
| D94 | 工具窗口、表操作和视图菜单联动 | D89,D90,D91,D92,D93 | 通过 | macOS/UITests/SchemaToolTests.swift | [验收记录](VERIFICATION.md#d94) |
| E01 | 浏览表内容、结构、索引、外键、触发器、视图和建表定义 | D03,D06 | 通过 | macOS/Schema/Structure.swift | [验收记录](VERIFICATION.md#e01) |
| E02 | 多条件筛选、可靠主键定位、增删改、复制行、SQL 预览与回读 | E01,B09 | 通过 | macOS/Grid/RowChange.swift | [验收记录](VERIFICATION.md#e02) |
| E03 | 结构设计、建表、修改列与索引、外键操作的 SQL 预览 | E01 | 通过 | macOS/Schema/Structure.swift | [验收记录](VERIFICATION.md#e03) |
| E04 | 字段检查器、按需大字段、JSON、Hex、图片、时间戳和编解码 | D06 | 通过 | macOS/Results/FieldSheet.swift | [验收记录](VERIFICATION.md#e04) |
| E05 | 矩形选区、复制、粘贴及批量编辑，生成 INSERT、UPDATE、IN 列表 | E02 | 通过 | macOS/Grid/GridTransfer.swift | [验收记录](VERIFICATION.md#e05) |
| E06 | CSV 与 SQL 导入预览，CSV、JSON、SQL、Markdown 导出，范围与截断明示 | D06 | 通过 | macOS/Transfer/ImportSheet.swift | [验收记录](VERIFICATION.md#e06) |
| E07 | 可视化选择字段、条件与排序，跨列搜索文字并处理通配符 | D01 | 通过 | macOS/Schema/Designers.swift | [验收记录](VERIFICATION.md#e07) |
| E08 | 对比两个打开的连接或同库两表的字段及定义，显示左右差异，相同端点共享本次读取，输入法组字和过期候选不改变结果 | D13 | 通过 | macOS/Schema/Comparison.swift | [验收记录](VERIFICATION.md#e08) |
| E09 | 可增删多字段的建表设计器、主键、自动编号、默认值与冲突检查 | D13 | 通过 | macOS/Schema/Designers.swift | [验收记录](VERIFICATION.md#e09) |
| E10 | 浏览当前库表关系，切换焦点表、标注主键、区分入向和出向外键，跳转结构 | D13 | 通过 | macOS/Schema/Relationships.swift | [验收记录](VERIFICATION.md#e10) |
| E11 | 各索引入口共用列选择、排序、类型、前缀长度、校验与预览，宽表可操作 | D13 | 通过 | macOS/Schema/IndexDesigner.swift | [验收记录](VERIFICATION.md#e11) |
| E12 | 建表编辑选中字段、移动、复制和批量添加，宽表查询不受 128 列限制 | E09 | 通过 | macOS/Schema/TableDesigner.swift | [验收记录](VERIFICATION.md#e12) |
| E13 | 紧凑字段面板、原值与 NULL、文本图片 Hex JSON、文件和编码操作、长值检索 | D01 | 通过 | macOS/Results/FieldSheet.swift | [验收记录](VERIFICATION.md#e13) |
| E14 | 字段编辑与主键定位，空串区分、只读、草稿、取消与过时数据保护 | E13 | 通过 | macOS/Results/FieldSelection.swift | [验收记录](VERIFICATION.md#e14) |
| E15 | 结构比较表格按字段和属性对齐、变化过滤、两侧定义、互换与宽表 | E08 | 通过 | macOS/Schema/Comparison.swift | [验收记录](VERIFICATION.md#e15) |
| E16 | 库表、对象和管理工具的草稿、执行与回读，保留刷新失败或停止提示 | D01 | 通过 | docs/MENUS.md | [验收记录](VERIFICATION.md#e16) |
| E17 | 建表、修改表共用表选项，联动引擎、字符集、排序规则，包含注释、行格式、自增及高级属性 | D13,E09 | 通过 | macOS/Schema/TableDesigner.swift | [验收记录](VERIFICATION.md#e17) |
| E18 | 实时读取目标服务器编码，建表字段、增加列、修改列支持继承与覆盖并保留其余定义 | D13 | 通过 | macOS/Schema/OptionControls.swift | [验收记录](VERIFICATION.md#e18) |
| E19 | 选中单元格或多行，对同一列设置 NULL、空串、空字节或 MySQL 默认值 | E02,E05 | 通过 | macOS/Grid/RowMutation.swift | [验收记录](VERIFICATION.md#e19) |
| E20 | 结构窗口按列调整顺序、选择目标位置并复用原始定义保存 | E03 | 通过 | macOS/Schema/StructureActions.swift | [验收记录](VERIFICATION.md#e20) |
| E21 | 表结构内字段与索引右键，支持检查、复制及安全编辑现有索引 | E11 | 通过 | macOS/Schema/IndexDesigner.swift | [验收记录](VERIFICATION.md#e21) |
| E22 | 按选定数据库导出中英文离线 HTML 数据字典，字段、键、默认值、注释与导航 | E01 | 通过 | macOS/Schema/SchemaDocument.swift | [验收记录](VERIFICATION.md#e22) |
| E23 | 视图、存储过程、函数、触发器和事件的定义、修改草稿、受支持对象改名 | E01 | 通过 | macOS/Schema/StoredObject.swift | [验收记录](VERIFICATION.md#e23) |
| E24 | XML 和 JSON 导入表格、映射列、预览及回读导出文件 | E06 | 通过 | docs/IMPLEMENTATION.md | [验收记录](VERIFICATION.md#e24) |
| F01 | 正式图标母版、ICNS、多尺寸、Dock 与应用包内引用 | A01 | 通过 | design-system/art/SQLPier.png | [验收记录](VERIFICATION.md#f01) |
| F02 | 可编辑主标、字标、组合、单色、反白、配色、字号、辅助图形和素材包 | F01 | 通过 | design-system/Brand.html | [验收记录](VERIFICATION.md#f02) |
| F03 | 设计规范清单、Token、控件、键盘和亮暗两种窗口的截图与溢出验收 | D01,F01 | 通过 | scripts/check_ui.py | [验收记录](VERIFICATION.md#f03) |
| F04 | 中文和英文窗口、菜单、表单、提示、错误及切换，验证两种语言 | D01,F06 | 通过 | macOS/Shared/Localization.swift | [验收记录](VERIFICATION.md#f04) |
| F05 | 双语入门、使用和故障文档，无凭据可走通样例演示 | A03 | 通过 | README.md | [验收记录](VERIFICATION.md#f05) |
| F06 | 独立可扩展语言包、自动发现、术语与占位符校验、第三语言与回退测试、贡献指南 | A01 | 通过 | docs/LOCALIZATION.md | [验收记录](VERIFICATION.md#f06) |
| G01 | 实测 100 万行、启动、CPU、RSS、首批展示、滚动与 MCP 开销 | B08,D06 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#g01) |
| G02 | Rust、Swift 诊断，脚本静态检查，最终文件自审和独立高风险复审 | B09,D02 | 通过 | macOS/main.swift | [验收记录](VERIFICATION.md#g02) |
| G03 | 开源准备，第三方依赖与许可、素材来源、隐私、构建说明、无敏感文件 | B01 | 通过 | docs/DEPENDENCIES.md | [验收记录](VERIFICATION.md#g03) · [私密反馈](../SECURITY.md) |
| G04 | 安装包、签名、归档解压启动、真实界面和独立服务冒烟 | F01,D01,C01 | 通过 | scripts/check_package.py | [验收记录](VERIFICATION.md#g04) |
| G05 | 验证记录完整性和测试环境清理 | A02,G02,G04 | 通过 | docs/VERIFICATION.md | [验收记录](VERIFICATION.md#g05) |
| G06 | 源码目录整理、双语首页截图、Git 候选文件检查及隔离构建 | A02 | 通过 | scripts/check_source.py | [验收记录](VERIFICATION.md#g06) |
| G07 | Apple 芯片测试版归档、随附许可、校验和及解压后服务验证 | G06 | 通过 | scripts/package_release.py | [验收记录](VERIFICATION.md#g07) |
| R01 | 中英文指南中的直接提交、草稿、回执、快捷键与补全 | D92 | 通过 | docs/USER_GUIDE.en.md | [验收记录](VERIFICATION.md#r01) |
| R02 | 菜单、工具栏、右键和快捷键共用命令状态，按焦点检查目标、禁用和勾选 | D25 | 通过 | macOS/Application/MenuPolicy.swift | [验收记录](VERIFICATION.md#r02) |
| Q01 | 自动与手动候选，默认两字符、200 ms，中文组词、注释、引号、粘贴和焦点切换不打扰 | D04 | 通过 | macOS/Query/SQL.swift | [验收记录](VERIFICATION.md#q01) |
| Q02 | 按引擎、版本区分关键字、数据类型和内置函数，关联参数及高亮 | D04 | 通过 | macOS/Query/SQLVocabulary.swift | [验收记录](VERIFICATION.md#q02) |
| Q03 | 库、表、视图和别名限定补全，按需读取目标列，禁止混入其他会话 | Q02,D27 | 通过 | macOS/Query/SQLCompletion.swift | [验收记录](VERIFICATION.md#q03) |
| Q04 | 函数签名与当前参数定位，适配嵌套调用、字符串中的逗号和重载 | Q02 | 通过 | macOS/Query/SQLCompletion.swift | [验收记录](VERIFICATION.md#q04) |
| Q05 | 自动配对、跳过自动生成的闭合符、成对删除、选区包裹及光标定位，保留手写和粘贴的引号 | D04 | 通过 | macOS/Query/SQL.swift | [验收记录](VERIFICATION.md#q05) |
| Q06 | 按语句位置和已引用对象排序，支持可选模糊匹配及去重 | Q03 | 通过 | macOS/Query/SQLCompletion.swift | [验收记录](VERIFICATION.md#q06) |
| Q07 | 编辑器设置支持开关、延迟、字符阈值、大小写、配对和匹配偏好 | D24 | 通过 | macOS/Settings/Settings.swift | [验收记录](VERIFICATION.md#q07) |
| Q08 | 增量维护行号和多行词法状态，按可见范围高亮，测长文件输入与滚动 | D04 | 通过 | macOS/Query/SQL.swift | [验收记录](VERIFICATION.md#q08) |
| R03 | 桌面复用本地通信，独立取消、响应关联、失效恢复，不重发结果不明的写请求 | A03 | 通过 | src/service.rs | [验收记录](VERIFICATION.md#r03) |
| R04 | 合并可复用的目录初始化，分别记录连接、缓存、首批名称、首个精确命中和全量时间 | D27 | 通过 | src/catalog.rs | [验收记录](VERIFICATION.md#r04) |
| R05 | 缓存筛选和排序在后台完成，分页回读可取消，不重跑 SQL，核对延迟值与资源释放 | R03 | 通过 | macOS/Results/ResultPaging.swift | [验收记录](VERIFICATION.md#r05) |
| R06 | 多类型标签、排序、固定、关闭恢复、分离、分屏和工作会话，验证焦点、草稿与事务隔离 | D01,D89 | 通过 | macOS/Application/Workspace.swift | [验收记录](VERIFICATION.md#r06) |
| R07 | 独立整页表浏览与下方预览共享网格，联合排序、稳定翻页、筛选和总行数 | R06,D72 | 通过 | macOS/Tables/TableBrowser.swift | [验收记录](VERIFICATION.md#r07) |
| R08 | 行内与专用类型编辑、空白新增、批量赋值、矩形粘贴、整行复制及写入冲突处理 | D69,D70 | 通过 | macOS/Grid/GridEditing.swift | [验收记录](VERIFICATION.md#r08) |
| R09 | 连接管理、分组、导入更新、外部编辑、凭据与分阶段错误提示，验证活跃会话隔离 | C07 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#r09) |
| R10 | 统一工具栏、列表间距、侧栏、选中和输入焦点，双语、明暗、窗口及后台切换 | D68 | 通过 | macOS/Shared/Typography.swift | [验收记录](VERIFICATION.md#r10) |
| R11 | 统一建表、改表设计，字段、索引、外键、触发器、选项、DDL 与预览，按引擎保存回读 | R06,D92 | 通过 | macOS/Schema/Structure.swift | [验收记录](VERIFICATION.md#r11) |
| R12 | 对象编辑、关系导航和查询构建，覆盖多表连接、条件、分组、排序及生成 SQL | R06,E07 | 通过 | macOS/Schema/Designers.swift | [验收记录](VERIFICATION.md#r12) |
| R13 | 跨库结构和数据差异、按键匹配、同步范围和变更预览、复制及管理工具能力核对 | R06,E15 | 通过 | macOS/Schema/Comparison.swift | [验收记录](VERIFICATION.md#r13) |
| Q09 | 折叠语句、注释和代码块，执行、保存及复制保留原文 | Q08 | 通过 | macOS/Query/SQL.swift | [验收记录](VERIFICATION.md#q09) |
| Q10 | 内置和自定义 SQL 片段，光标或选区插入，模板管理与补全联动 | Q01 | 通过 | macOS/Query/SQLSnippet.swift | [验收记录](VERIFICATION.md#q10) |
| R14 | 分析与离线报告，按用户选择保存历史，按库、时间、状态、耗时搜索并管理收藏 | D42 | 通过 | macOS/Query/QueryLibrary.swift | [验收记录](VERIFICATION.md#r14) |
| R15 | 大文件分块导入、脚本执行、编码与映射预览、进度取消、失败行和已提交范围，流式导出 | E06 | 通过 | macOS/Transfer/ImportSheet.swift | [验收记录](VERIFICATION.md#r15) |
| R16 | MCP 端到端自检、配置复制、服务和授权状态、分页、任务与撤销隔离 | C08 | 通过 | macOS/Settings/MCPAccess.swift | [验收记录](VERIFICATION.md#r16) |
| R17 | 从典型工作流程核对十类功能、实现入口、缺口、验证方式和实测边界 | A02 | 通过 | docs/FEATURES.md | [验收记录](VERIFICATION.md#r17) |
| R18 | 隔离构建、应用签名与资源白名单、DMG 和校验和、版本标签发布路径及隐私检查 | G07 | 通过 | docs/PACKAGING.md | [验收记录](VERIFICATION.md#r18) |
| D95 | 双按 Shift 搜索命令和当前窗口的工作页，支持中英文、快捷键、别名、最近使用和禁用提示 | R02,R06 | 通过 | macOS/Application/CommandPalette.swift | [验收记录](VERIFICATION.md#d95) |
| E25 | 复制所选 Markdown 表格和查询报告，校验来源与剪贴板版本，敏感附加字段默认关闭 | R14,E06 | 通过 | macOS/Query/MarkdownReport.swift | [验收记录](VERIFICATION.md#e25) |
| E26 | 同服与跨服多库选表复制，结构与数据模式、同名表和主键策略、桌面和 CLI 预检清理、停止及写入回执 | D84,R03 | 通过 | macOS/Transfer/DatabaseCopy.swift | [验收记录](VERIFICATION.md#e26) |
| D96 | 单条分析语句匹配兼容尾分号，显示可证实的缺失原因、会话增量和一致的勾选状态 | D42,D43 | 通过 | src/profiler.rs | [验收记录](VERIFICATION.md#d96) |
| D97 | 分析与建改表只读 SQL 按可见范围高亮，长文本降级；类型选择与行内编辑实时更新预览 | R11,D43 | 通过 | macOS/Query/SQLPreview.swift | [验收记录](VERIFICATION.md#d97) |
| D98 | 工作标签延迟显示系统进度，停止只针对原任务，区分等待、先完成和未确认状态 | D04,R07 | 通过 | macOS/Query/QueryActivity.swift | [验收记录](VERIFICATION.md#d98) |
| D99 | 普通和筛选结果翻页保留原页，减少重复布局，页码和表数据范围对齐 | D51,R07 | 通过 | macOS/Results/ResultPaging.swift | [验收记录](VERIFICATION.md#d99) |
| H01 | 表结构 DDL 正常加载和缓存命中后不重复显示库表名，保留操作反馈 | D97 | 通过 | macOS/Schema/Structure.swift | [验收记录](VERIFICATION.md#h01) |
| H02 | 连接地址移入悬停提示，保留生产提醒与分屏连接名 | D61,R06 | 通过 | macOS/Application/Workspace.swift | [验收记录](VERIFICATION.md#h02) |
| H03 | 生产默认只读，允许显式读写，重连与 MCP 只读隔离保持有效 | D19 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#h03) |
| H04 | 结构比较兼容缺少生成列表达式的服务器，无法核实的字段不可自动同步 | E15 | 通过 | macOS/Schema/Comparison.swift | [验收记录](VERIFICATION.md#h04) |
| H05 | 连接可关闭多个空闲查询，工具、运行任务与状态变化阻断时说明原因 | D37,R06 | 通过 | macOS/Application/MainWindow.swift | [验收记录](VERIFICATION.md#h05) |
| H06 | 连接图标和状态栏统一五种环境颜色，独立显示执行状态与读写权限，保留生产提醒 | H02,H03 | 通过 | macOS/Shared/EnvironmentStyle.swift | [验收记录](VERIFICATION.md#h06) |
| H07 | 命令搜索的三项筛选等分剩余宽度，与自定义快捷键按钮保持标准间距 | D95 | 通过 | macOS/Application/CommandPalette.swift | [验收记录](VERIFICATION.md#h07) |
| H08 | 字段查看器的状态与搜索框居中对齐，编码、页码和统计与导航箭头居中对齐 | D66 | 通过 | macOS/Results/FieldSheet.swift | [验收记录](VERIFICATION.md#h08) |
| H09 | 对象浏览器一键建表，修改表进入字段页，按连接和目标库校验入口 | D91,H02 | 通过 | macOS/Application/Workspace.swift | [验收记录](VERIFICATION.md#h09) |
| H10 | 字段网格支持独立长度、默认值、列注释、高级属性、键盘录入和表注释同页 | E12,E18 | 通过 | macOS/Schema/DesignerGrid.swift | [验收记录](VERIFICATION.md#h10) |
| H11 | 主键、自引用外键联动，默认值与时间精度校验，原始属性无损保留 | R11 | 通过 | macOS/Schema/FieldRules.swift | [验收记录](VERIFICATION.md#h11) |
| H12 | 调序、表注释和字段修改暂存后合并预览，按原定义复核，显式保存和恢复 | H10,H11,D97 | 通过 | macOS/Schema/StructureInline.swift | [验收记录](VERIFICATION.md#h12) |

## 更新索引

新增条目时指定实现或测试文件、依赖编号和验证范围。在验证记录中用独立的三级标题保留对应编号。检查通过前，记录尚未覆盖的路径和失败条件。

运行 `python3 scripts/check_plan.py --self-test --strict` 校验索引和依赖。如果只有编译结果，请分别标明尚未执行的界面、数据库或外部集成测试。
