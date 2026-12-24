# SQLPier 开发计划与验收台账

开发与验收范围 · 2026-12-24

连接库与 MCP 专项按 [分项方案](CONNECTION_LIBRARY.md) 和 C07、C08、D79、D80 对账。

[技术设计](DESIGN.md)说明模块边界，[实现方案](IMPLEMENTATION.md)记录具体行为。已分配的任务编号保持稳定，新增需求追加编号。项目许可证和分发准备见 G03。

**状态**　待办 → 进行中 → 待验收 → 通过。部分表示只满足部分条件。阻断要记录原因、解除条件和执行人。只有通过计入完成。每一条通过必须有实现文件和可定位的实测或审查记录，依赖也须通过。验收记录格式为 `docs/VERIFICATION.md` 中独立标题 `### 编号`。脚本校验台账完整性、文件存在、依赖、证据和未完成项，行为由对应测试和人工验收判定。

**顺序**　A 方案和契约 → B 驱动、会话、权限 → C 独立 MCP 与 CLI → D 工作台 → E 数据操作 → F 品牌与本地化 → G 交付。F 的素材可与 B 并行。按批次归并相关改动后执行 `bash scripts/check_batch.sh` 静默检查。单独安排界面与真实连接的集中验收。发现问题回退到进行中，按影响范围补验。

| ID | 交付项与可检验条件 | 依赖 | 状态 | 实现位置 | 证据或缺口 |
|---|---|---|---|---|---|
| A01 | 根据工作流程明确模块、权限、性能、故障、回退 | - | 通过 | docs/DESIGN.md | [验收记录](VERIFICATION.md#a01) |
| A02 | 任务编号、覆盖检查、依赖与证据校验，缺一项即识别 | A01 | 通过 | scripts/check_plan.py | [验收记录](VERIFICATION.md#a02) |
| A03 | RPC、CLI、MCP 工具、传输、会话和错误契约与实际实现一致 | A01 | 通过 | docs/PROTOCOL.md | [验收记录](VERIFICATION.md#a03) |
| B01 | Release 编译、Rust 单测、严格 Clippy，工具链可复现 | A01 | 通过 | Cargo.toml | [验收记录](VERIFICATION.md#b01) |
| B02 | 保存、解锁、移除和重启恢复连接。密码不落配置与日志，Keychain 可选 | B01 | 部分 | tests/lifecycle.py | 保存、临时凭据锁定、编辑、版本冲突、密码防跨主机复用、重启与移除通过。尚无实际系统钥匙串交互验收。 |
| B03 | MySQL 8.4 身份、中文、NULL、临时表、修改与回滚及多结果 | B01 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#b03) |
| B04 | MariaDB 10.11 同组行为测试 | B01 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#b04) |
| B05 | SQLite 本地文件及内置样例，检查只读、编辑、取消与禁止附加库 | B01 | 通过 | tests/interruptions.py | [验收记录](VERIFICATION.md#b05) |
| B06 | TLS 校验主机与 CA。SSH 仅回环、严格主机验证、失败退出和清理 | B01 | 通过 | tests/transport.py | [验收记录](VERIFICATION.md#b06) |
| B07 | 多服务器、同库多标签隔离事务，会话关闭、过期和服务退出无竞态 | B01 | 通过 | tests/idle_expiry.py | [验收记录](VERIFICATION.md#b07) |
| B08 | 分页与多结果，NULL、空串、二进制、容量上限，过期缓存释放 | B01 | 通过 | src/store.rs | [验收记录](VERIFICATION.md#b08) |
| B09 | 读写权限、表格修改确认、取消、超时、断线不重试和不确定状态提示 | B01 | 通过 | tests/transport.py | [验收记录](VERIFICATION.md#b09) |
| B10 | 连接时兼容缺失或异常的服务器标识，核对取消目标和目录缓存，后台异常及并发上限后可恢复 | B01,B09 | 通过 | src/service.rs | [验收记录](VERIFICATION.md#b10) |
| C01 | CLI 启停、列表、管道查询、版本及异常路径，退出 GUI 后仍可用 | B01 | 通过 | tests/lifecycle.py | [验收记录](VERIFICATION.md#c01) |
| C02 | stdio 初始化、工具列表、查询、撤销与多个客户端，消息不串流 | C01 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#c02) |
| C03 | 可选 HTTP POST、回环、鉴权、Origin 校验、拒绝不合法请求 | C01 | 通过 | src/mcp.rs | [验收记录](VERIFICATION.md#c03) |
| C04 | MCP 默认拒绝、授权范围与撤销、专用只读会话、限制和审计脱敏 | B09 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#c04) |
| C05 | MCP 元数据、采样、解释、搜索、历史、结构比较与自身任务管理 | C02 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#c05) |
| C06 | 批量开启、撤销和持久化，版本冲突整批拒绝，撤权取消，重启后区分授权与解锁 | C01,C02 | 通过 | src/service.rs | [验收记录](VERIFICATION.md#c06) |
| C07 | 连接文件、结构校验、目录合并、外部编辑、失效恢复与会话隔离 | C01,C06 | 通过 | src/service/library.rs | [验收记录](VERIFICATION.md#c07) |
| C08 | MCP 显式选库、元数据分页、字段与外键、投影采样、错误提示与任务隔离 | C02,C04,C05,C06 | 通过 | tests/mcp_tools.py | [验收记录](VERIFICATION.md#c08) |
| D01 | AppKit 三层标签、分栏拖动、隐藏恢复、连接环境与状态显示 | B01 | 通过 | macOS/Application/MainWindow.swift | [验收记录](VERIFICATION.md#d01) |
| D02 | 新建与测试连接、选择 SQLite、凭据输入、切换断开、重开和错误保留 | D01 | 部分 | macOS/Connections/Connections.swift | MySQL 拒绝和错误保留、本机 MariaDB 成功、切换及重开、SQLite、临时凭据以及底层 TLS / SSH 通过。未在系统钥匙串保存和取回凭据。 |
| D03 | Auto 与 Manual，直接加载目录、切库、按需加载、搜索防抖和旧结果隔离 | D01 | 通过 | macOS/Catalog/Catalog.swift | [验收记录](VERIFICATION.md#d03) |
| D04 | 多标签独立编辑、语法色、选区或当前语句、全文、停止、解释和格式化 | D01 | 通过 | macOS/Query/QueryPane.swift | [验收记录](VERIFICATION.md#d04) |
| D05 | 自动补全、历史、收藏、文件打开保存、快捷键与快速搜索 | D04 | 通过 | macOS/Query/QueryLibrary.swift | [验收记录](VERIFICATION.md#d05) |
| D06 | 结果集切换、消息、批量刷新、分页、筛选、排序、滚动状态与表预览 | B08,D01 | 通过 | macOS/Results/ResultTabs.swift | [验收记录](VERIFICATION.md#d06) |
| D07 | 连接排序、独立窗口、左右分屏对照两台服务器、结构与数据差异 | D02,D06 | 部分 | macOS/Application/MainWindow.swift | 已验证两份工作区与分屏切换。补齐按类型比较当前筛选页、重复行和按键匹配，核验不同连接、双语与暗色。 |
| D09 | 工作台布局、工具栏及选库、三级标签、对象树、紧凑结果网格、五段状态栏和 macOS 适配 | D01 | 通过 | macOS/Application/Toolbar.swift | [验收记录](VERIFICATION.md#d09) |
| D08 | MCP 连接授权、状态、客户端、任务、审计、权限说明和撤销 | C02,D01 | 通过 | macOS/Settings/Settings.swift | [验收记录](VERIFICATION.md#d08) |
| D10 | 核对主菜单、上下文菜单、快捷键与实际分发，按路径列出验证范围 | D09 | 部分 | docs/MENUS.md | 有双语菜单快照。常用入口与快捷键可逐项检查，全部命令的前置条件、禁用状态与操作结果仍需验证。 |
| D11 | macOS 独立设置窗、语言与主题、编辑器、网格、MCP 授权和审计分区 | D08 | 通过 | macOS/Settings/Settings.swift | [验收记录](VERIFICATION.md#d11) |
| D12 | 设置页录制快捷键、检测冲突、恢复默认值、应用菜单立即同步 | D01 | 通过 | macOS/Settings/Shortcuts.swift | [验收记录](VERIFICATION.md#d12) |
| D13 | 表结构独立入口、字段与索引编辑预览、查看和直接复制建表语句 | D01 | 通过 | macOS/Schema/Structure.swift | [验收记录](VERIFICATION.md#d13) |
| D14 | 连接面板异步等待、失败保留输入可重试、保存成功打开工作区 | D01 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d14) |
| D15 | 新建 MySQL 和 MariaDB 默认关闭 TLS，历史配置不变，远程明文直连只在连接表单内提示 | D14 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d15) |
| D16 | 连接管理支持检索、新建、编辑、复制、移除和测试，配置标识稳定、凭据保护及冲突检测 | D14 | 通过 | macOS/Connections/Connections.swift | [验收记录](VERIFICATION.md#d16) |
| D17 | 对象树、连接、查询标签、编辑器和结果行右键菜单定位到点击目标，禁用不可用操作 | D01 | 部分 | macOS/Application/ContextMenus.swift | 已实测 5 类工作区菜单共 76 个路径、连接列表菜单及分屏右键切焦点。逐个命令的禁用状态仍待核对。 |
| D18 | 统一连接、表结构、通用输入与 SQL 预览对话框，核对双语和亮暗模式 | D01 | 通过 | macOS/Shared/FormDialog.swift | [验收记录](VERIFICATION.md#d18) |
| D19 | 新建连接默认读写，用户可选只读，生产和 MCP 保持只读，旧配置不被重写 | D14 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d19) |
| D20 | 产品包不包含开发、计划、验收及项目说明文件，运行时白名单校验和独立本地化帮助窗口 | D01 | 通过 | scripts/check_package.py | [验收记录](VERIFICATION.md#d20) |
| D21 | 连接收藏树、嵌套分组、拖放/移动、搜索、重命名与安全移除、同组复制 | D01 | 通过 | macOS/Connections/Connections.swift | [验收记录](VERIFICATION.md#d21) |
| D22 | 本机 MySQL 兼容实库回归。双语工作区、测试连接、结构、前缀索引及 131 列宽表 | D01,E11,E12 | 通过 | tests/local_lab.py | [验收记录](VERIFICATION.md#d22) |
| D23 | 紧凑的通用提示、取消默认、滚动长消息、区分草稿和事务提示 | D01 | 通过 | macOS/Shared/FormDialog.swift | [验收记录](VERIFICATION.md#d23) |
| D24 | 设置窗统一侧栏、主题和语言、编辑器与真实表格预览，MCP 和快捷键同窗切换 | D11 | 通过 | macOS/Settings/Settings.swift | [验收记录](VERIFICATION.md#d24) |
| D25 | 快捷键命令表、筛选与录制，执行 ⌘R、全文 ⇧⌘R、刷新 ⌥⌘R，保留旧别名与冲突检测 | D12 | 通过 | macOS/Settings/Shortcuts.swift | [验收记录](VERIFICATION.md#d25) |
| D26 | 常用快捷键、菜单上下文与焦点切换 | D01 | 进行中 | macOS/Settings/Shortcuts.swift | 核对连接、结果、编辑器与格式化命令。仍需验证焦点切换、快捷键冲突和系统保留组合。 |
| D27 | 大库名称流、首次精确查找、授权缓存、分页对象树与后台核对，切库和刷新隔离 | D01 | 通过 | src/catalog.rs | [验收记录](VERIFICATION.md#d27) |
| D28 | 数据库范围留空、单库与分号多库，表单、对象树、下拉与恢复一致，指定库不枚举全库 | D01 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d28) |
| D29 | 对象树分组双击及回车展开收起，具体表和视图打开数据，字段与索引定位，空白无操作 | D01 | 通过 | macOS/Application/Workspace.swift | [验收记录](VERIFICATION.md#d29) |
| D30 | 使用中的连接可修改显示属性和加载方式，避免中断事务或重写凭据；技术参数与现有会话隔离 | D01 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d30) |
| D31 | 菜单栏图标和显示开关，收起、恢复、关闭后重建、MCP 状态与设置、真正退出 | D01,C01 | 通过 | macOS/Application/StatusMenu.swift | [验收记录](VERIFICATION.md#d31) |
| D32 | 对象树字段图标，18 类统一轮廓、尺寸、线宽、居中和选中态，双语和深浅色 | D01 | 通过 | macOS/Catalog/FieldIcon.swift | [验收记录](VERIFICATION.md#d32) |
| D33 | 设置内搜索、多选、全选当前筛选结果、开启与关闭预览、逐连接回读和状态栏汇总 | D31,C06 | 通过 | macOS/Settings/MCPAccess.swift | [验收记录](VERIFICATION.md#d33) |
| D34 | 解释仅限单条只读查询，分隔符历史和光标边界，格式化保留标识符大小写 | D04 | 通过 | macOS/Query/SQLScript.swift | [验收记录](VERIFICATION.md#d34) |
| D35 | 自选 SQL、结果、对象树字体与字号，实时预览、重开保留和缺字库回退 | D01,D04,D06 | 通过 | macOS/Shared/Typography.swift | [验收记录](VERIFICATION.md#d35) |
| D36 | 左侧按库名和当前库表、视图搜索，范围切换、结果定位和保留加载边界 | D03 | 通过 | macOS/Catalog/Catalog.swift | [验收记录](VERIFICATION.md#d36) |
| D37 | 关闭时区分普通浏览、草稿和事务风险，优化通用提示和关闭面板 | D01 | 部分 | macOS/Application/SessionClose.swift | 中英文紧凑对话框、取消、回车与草稿保护已实测。断线与回执未知并存的提示通过单测，最新混合关闭流程待在窗口集中复验。 |
| D38 | 确认期间目标稳定、执行回执只读找回、旧服务和状态未知保护 | D01,B09 | 通过 | src/service.rs | [验收记录](VERIFICATION.md#d38) |
| D39 | 表数据和信息页签与预览右键、查找、复制和准确定位 | D01 | 待验收 | macOS/Results/PreviewActions.swift | 已补页签和内容右键、复制、查找与分屏切换保护。待集中验证最新中英文窗口。 |
| D40 | 结果右键分组，复制单元格、矩形、完整一行或多行、全部缓存结果 | D01 | 待验收 | macOS/Grid/GridCopy.swift | 复制选中整行、全部列、当前页、缓存所有页的选择和格式通过单测。待验证实际右键、组合键与剪贴板争用。 |
| D41 | 单列精确筛选、NULL 与空串、重置筛选与排序 | D01 | 待验收 | macOS/Grid/GridFilter.swift | 单列比较、NULL 与空串、大整数和延迟字段限制已通过单测，待在真实表格操作复验。 |
| D42 | 单条只读查询的实测性能、同会话诊断、估算执行计划、阶段与增量及降级 | D34,B05,B09 | 通过 | src/profiler.rs | [验收记录](VERIFICATION.md#d42) |
| D43 | 分析标签采集开关、分组、诊断、复制与离线 HTML 报告，中英文 | D42,D39 | 待验收 | macOS/Query/ProfilerPane.swift | 采集、报告、复制和 HTML 已实现。断线、计数和转义通过单测，界面与导出文件待集中验收。 |
| D44 | 消息与历史页签和正文的右键操作、焦点、错误筛选、历史保存与清空 | D01 | 待验收 | macOS/Results/OutputText.swift | 通过历史隔离、消息筛选、清空后回执、部分写入与刷新失败测试。待在双语窗口检查焦点和系统保存面板。 |
| D45 | 分析页按后台能力显示不兼容提示，快速进入 MCP 设置，菜单按标签切换采集 | D42 | 待验收 | macOS/Query/ProfilerPane.swift | 已核对旧后台、不支持语句、错误与断线提示。菜单切换、MCP 设置跳转待在双语窗口验证。 |
| D46 | 对象类型感知的 F2、F6 与按格式打开导出预览的快捷操作 | D01 | 待验收 | macOS/Settings/Shortcuts.swift | 已核对 F2、F6 的分发、按格式导出和快捷键让位规则，待在键盘和菜单中验证。 |
| D47 | 分析页分段控件、窄窗菜单、自动采集的字号均小于上排结果标签 | D43 | 待验收 | macOS/Query/ProfilerPane.swift | 上排 12 pt，次级 11 pt，栏高 30 pt。双语窄宽窗口切换断言已编译，尚未运行窗口。 |
| D48 | 工具栏可选仅图标、图标与文字，数据库控件和无障碍名称保留 | D01 | 待验收 | macOS/Application/Toolbar.swift | 视图菜单支持仅图标、图标与文字和自定义，系统保存布局。待在真实窗口验证跨重启恢复。 |
| D49 | 左侧搜索和元数据设置同一行，只在搜索时显示匹配计数 | D01 | 待验收 | macOS/Catalog/BrowserSearch.swift | 无搜索时收回 20 pt 统计行，库名提示移到切库控件。编译了菜单与侧栏几何检查，待窗口验收。 |
| D50 | 对象树用 8 pt 可见区域和等宽细线，检查器沿用标准尺寸 | D01 | 待验收 | macOS/Catalog/FieldIcon.swift | 18 种矢量图标、2 种尺寸在 1× 和 2× 下通过离屏栅格测试，选中态和复用待在窗口复核。 |
| D51 | 全结果缓存检索和列条件分页，首尾、零行、取消、失效及延迟字段定位 | D06 | 待验收 | macOS/Results/ResultFilter.swift | 第 7/14 页重筛、零匹配、组合条件、延迟单元格、取消、换页和 2 MiB 分批回读通过。待窗口核对快捷键和分页控件。 |
| D52 | 结果属于 SQL，表数据跟随对象树，独立表标签按需打开 | D06 | 待验收 | macOS/Tables/TableBrowser.swift | 预读多取一行、缓存目标、快速切换时合并旧请求和关闭清理的测试通过。待复核实际分屏和换页。 |
| D53 | 表结构中直接改列名、类型、NULL 属性、默认值和注释，明确两种数据库的差异 | D01 | 待验收 | macOS/Schema/StructureInline.swift | SQLite 内存库真实执行改名和 NULL 变更、失败回滚和 128 条限制通过。已核对 MySQL 默认时间精度、编码、复制和组合字符。待窗口和实际 MySQL 验收。 |
| D54 | 字体与字号只在「字体」页配置，编辑器与结果表格保留预览 | D24,D35 | 待验收 | macOS/Settings/Settings.swift | 已归一字体入口并保留原偏好键。字体与缩放测试通过，待复核两个语言的窗口焦点和亮暗外观。 |
| D55 | 表数据总行数、估算标签与按需精确统计，区分 SQL 结果行数 | D52 | 待验收 | macOS/Tables/TableCount.swift | 行数上下界、精确值优先级和无符号数解析通过。已复核切换隐藏工作区、空页与取消状态，待窗口和真实 MySQL 估值验证。 |
| D56 | 桌面 MySQL 进程列表、状态与变量直接查询，保持 MCP 边界 | B09,C04 | 通过 | src/policy.rs | [验收记录](VERIFICATION.md#d56) |
| D57 | 读写连接按 ⌘R 或 ⇧⌘R 直接执行，表格修改预览紧凑显示 | D38,D42,D56 | 待验收 | macOS/Query/QueryOrigin.swift | 直发与自动读取分流、分析、只读、单次提交、会话事务和回执丢失均有自动回归。待按键、错误显示和表格预览的真实界面验收。 |
| D58 | 普通按键与退出不创建隐藏设置窗口，快捷键列表按页加载 | D24,D35 | 待验收 | macOS/main.swift | 静态复核按键和退出只访问已打开的设置实例，快捷键列表按页创建。等待同条件桌面测量和录键检查。 |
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
| D74 | 首窗居中，关闭重开恢复普通窗口位置和大小，新窗口同屏错开，显示区域变化后窗口仍可见 | D01,D71 | 通过 | macOS/Application/WindowPlacement.swift | [验收记录](VERIFICATION.md#d74) |
| D75 | ⌘N 新建窗口，⌘K 管理连接，⇧⌘K 在当前窗口新建连接，⇧⌘N 复用当前配置 | D12,D60 | 通过 | macOS/main.swift | [验收记录](VERIFICATION.md#d75) |
| D76 | 连接页和连接面板均支持 Tab 和 Shift-Tab，动态表单跳过隐藏和禁用项 | D60 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d76) |
| D77 | 连接表单三页共用对齐规则，元数据说明随文字高度排版，推荐标记紧跟选项 | D60,D76 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d77) |
| D78 | 高级页区分 TLS 与 SSH，支持选择、粘贴或拖入单个 CA 文件，两页共用 TLS 状态 | D60,D76 | 通过 | macOS/Connections/CertificatePathField.swift | [验收记录](VERIFICATION.md#d78) |
| D79 | 中英文导入导出窗口、连接文件与收藏解析、分组预览、过滤、选择、重复、取消和变更刷新 | D21,C07 | 通过 | macOS/Connections/ConnectionTransferSheet.swift | [验收记录](VERIFICATION.md#d79) |
| D80 | 读取本机原始收藏并按用户选择迁移钥匙串密码 | D79 | 待验收 | macOS/Connections/ConnectionTransfer.swift | 已完成迁移实现和只读审查。隔离测试仅用合成收藏，未访问个人数据或钥匙串。 |
| D81 | 连接表单的普通文字、占位符和密码圆点在编辑及失焦时垂直居中 | D01 | 通过 | macOS/Connections/ConnectionEditor.swift | [验收记录](VERIFICATION.md#d81) |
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
| D94 | 工具窗口、表操作和视图菜单集中验证 | D89,D90,D91,D92,D93 | 通过 | macOS/UITests/SchemaToolTests.swift | [验收记录](VERIFICATION.md#d94) |
| E01 | 浏览表内容、结构、索引、外键、触发器、视图和建表定义 | D03,D06 | 通过 | macOS/Schema/Structure.swift | [验收记录](VERIFICATION.md#e01) |
| E02 | 多条件筛选、可靠主键定位、增删改、复制行、SQL 预览与回读 | E01,B09 | 通过 | macOS/Grid/RowChange.swift | [验收记录](VERIFICATION.md#e02) |
| E03 | 结构设计、建表、修改列与索引、外键操作的 SQL 预览 | E01 | 部分 | macOS/Schema/Structure.swift | 建表、改列、改名、索引与外键支持在工具窗口直接提交。未实测全套 MySQL DDL 执行回读及 SQLite 重建表。 |
| E04 | 字段检查器、按需大字段、JSON、Hex、图片、时间戳和编解码 | D06 | 通过 | macOS/Results/FieldSheet.swift | [验收记录](VERIFICATION.md#e04) |
| E05 | 矩形选区、复制、粘贴及批量编辑，生成 INSERT、UPDATE、IN 列表 | E02 | 通过 | macOS/Grid/GridTransfer.swift | [验收记录](VERIFICATION.md#e05) |
| E06 | CSV 与 SQL 导入预览，CSV、JSON、SQL、Markdown 导出，范围与截断明示 | D06 | 通过 | macOS/Transfer/ImportSheet.swift | [验收记录](VERIFICATION.md#e06) |
| E07 | 可视化选择字段、条件与排序，跨列搜索文字并处理通配符 | D01 | 通过 | macOS/Schema/Designers.swift | [验收记录](VERIFICATION.md#e07) |
| E08 | 对比两个打开的连接或同库两表的字段及定义，显示左右差异，拒绝过期结果 | D13 | 通过 | macOS/Schema/Comparison.swift | [验收记录](VERIFICATION.md#e08) |
| E09 | 可增删多字段的建表设计器、主键、自动编号、默认值与冲突检查 | D13 | 通过 | macOS/Schema/Designers.swift | [验收记录](VERIFICATION.md#e09) |
| E10 | 浏览当前库表关系，切换焦点表、标注主键、区分入向和出向外键，跳转结构 | D13 | 通过 | macOS/Schema/Relationships.swift | [验收记录](VERIFICATION.md#e10) |
| E11 | 各索引入口共用列选择、排序、类型、前缀长度、校验与预览，宽表可操作 | D13 | 通过 | macOS/Schema/IndexDesigner.swift | [验收记录](VERIFICATION.md#e11) |
| E12 | 建表编辑选中字段、移动、复制和批量添加，宽表查询不受 128 列限制 | E09 | 通过 | macOS/Schema/TableDesigner.swift | [验收记录](VERIFICATION.md#e12) |
| E13 | 紧凑字段面板、原值与 NULL、文本图片 Hex JSON、文件和编码操作、长值检索 | D01 | 通过 | macOS/Results/FieldSheet.swift | [验收记录](VERIFICATION.md#e13) |
| E14 | 字段编辑与主键定位，空串区分、只读、草稿、取消与过时数据保护 | E13 | 通过 | macOS/Results/FieldSelection.swift | [验收记录](VERIFICATION.md#e14) |
| E15 | 结构比较表格按字段和属性对齐、变化过滤、两侧定义、互换与宽表 | E08 | 通过 | macOS/Schema/Comparison.swift | [验收记录](VERIFICATION.md#e15) |
| E16 | 库表、对象和管理工具的草稿、执行与回读 | D01 | 进行中 | docs/MENUS.md | 分别验收过滤、导入导出、数据库、对象操作和管理工具。批量操作与部分高级功能仍需实现或验证。 |
| E17 | 建表、修改表共用表选项，联动引擎、字符集、排序规则，包含注释、行格式、自增及高级属性 | D13,E09 | 通过 | macOS/Schema/TableDesigner.swift | [验收记录](VERIFICATION.md#e17) |
| E18 | 实时读取目标服务器编码，建表字段、增加列、修改列支持继承与覆盖并保留其余定义 | D13 | 通过 | macOS/Schema/OptionControls.swift | [验收记录](VERIFICATION.md#e18) |
| E19 | 选中单元格或多行，对同一列设置 NULL、空串、空字节或 MySQL 默认值 | E02,E05 | 待验收 | macOS/Grid/RowMutation.swift | SQLite 内存回读和空串、空字节、DEFAULT 语句测试通过。待验证真实选区、只读状态与 MySQL 默认值回读。 |
| E20 | 结构窗口按列调整顺序、选择目标位置并复用原始定义保存 | E03 | 待验收 | macOS/Schema/StructureActions.swift | 移动列保留原始定义和相邻位置的测试通过。待验证面板、真实 MySQL 操作和 E03 依赖。 |
| E21 | 表结构内字段与索引右键，支持检查、复制及安全编辑现有索引 | E11 | 待验收 | macOS/Schema/IndexDesigner.swift | 测试覆盖前缀、唯一性、方向、同形异码、不可编辑索引和过期 DDL。待实测结构窗口的右键与 MySQL 回读。 |
| E22 | 按选定数据库导出中英文离线 HTML 数据字典，字段、键、默认值、注释与导航 | E01 | 待验收 | macOS/Schema/SchemaDocument.swift | 通过 SQLite 真查询、演示服务分页、转义、计数不符、释放失败和取消保留旧文件的测试。待窗口和 MySQL 验收。 |
| E23 | 视图、存储过程、函数、触发器和事件的定义、修改草稿、受支持对象改名 | E01 | 待验收 | macOS/Schema/StoredObject.swift | 已核对限定名、定义类型、重建注释、只读策略、SQLite 内存库和独立复审意见。待真实 MySQL 和双语窗口验收。 |
| E24 | XML 和 JSON 导入表格、映射列、预览及回读导出文件 | E06 | 进行中 | docs/IMPLEMENTATION.md | 行标签、XML 属性与字段、JSON 平面对象、空值、精度、拒绝不支持的结构和取消。 |
| F01 | 正式图标母版、ICNS、多尺寸、Dock 与应用包内引用 | A01 | 通过 | design-system/art/SQLPier.png | [验收记录](VERIFICATION.md#f01) |
| F02 | 可编辑主标、字标、组合、单色、反白、配色、字号、辅助图形和素材包 | F01 | 通过 | design-system/Brand.html | [验收记录](VERIFICATION.md#f02) |
| F03 | 设计规范清单、Token、控件、键盘和亮暗两种窗口的截图与溢出验收 | D01,F01 | 通过 | scripts/check_ui.py | [验收记录](VERIFICATION.md#f03) |
| F04 | 中文和英文窗口、菜单、表单、提示、错误及切换，验证两种语言 | D01,F06 | 通过 | macOS/Shared/Localization.swift | [验收记录](VERIFICATION.md#f04) |
| F05 | 双语入门、使用和故障文档，无凭据可走通样例演示 | A03 | 通过 | README.md | [验收记录](VERIFICATION.md#f05) |
| F06 | 独立可扩展语言包、自动发现、术语与占位符校验、第三语言与回退测试、贡献指南 | A01 | 通过 | docs/LOCALIZATION.md | [验收记录](VERIFICATION.md#f06) |
| G01 | 实测 100 万行、启动、CPU、RSS、首批展示、滚动与 MCP 开销 | B08,D06 | 通过 | tests/integration.py | [验收记录](VERIFICATION.md#g01) |
| G02 | Rust、Swift 诊断，脚本静态检查，最终文件自审和独立高风险复审 | B09,D02 | 部分 | macOS/main.swift | Swift、Python、Shell 与 Rust 检查通过。Rust LSP 首次通知超时的 4 项已单独复查，原生分析器全扫通过。独立复审已核对关键路径。D02 尚未验收系统钥匙串。 |
| G03 | 开源准备，第三方依赖与许可、素材来源、隐私、构建说明、无敏感文件 | B01 | 通过 | docs/DEPENDENCIES.md | [验收记录](VERIFICATION.md#g03) · [私密反馈](../SECURITY.md) |
| G04 | 安装包、签名、归档解压启动、真实界面和独立服务冒烟 | F01,D01,C01 | 通过 | scripts/check_package.py | [验收记录](VERIFICATION.md#g04) |
| G05 | 逐项回读证据，清理本次私有测试进程，报告所有缺口 | A02,G02,G04 | 部分 | docs/VERIFICATION.md | 对照计划和交付目录复核，测试服务已停止。严格模式保留未通过项，依赖 G02。 |
| G06 | 源码目录整理、双语首页截图、Git 候选文件检查及隔离构建 | A02 | 通过 | scripts/check_source.py | [验收记录](VERIFICATION.md#g06) |
| G07 | Apple 芯片测试版归档、随附许可、校验和及解压后服务验证 | G06 | 通过 | scripts/package_release.py | [验收记录](VERIFICATION.md#g07) |

### 对账规则

1. 每次新增需求更新编号、依赖、验收条件。保留原始需求，不把目标改写成已完成的功能。
2. `python3 scripts/check_plan.py` 检查结构和进度。`python3 scripts/check_plan.py --strict` 把所有非通过项作为未完成退出。可用 `--self-test` 检查缺项和伪通过的识别。
3. 通过项链接实测记录。每次检查记录环境、输入、结果和局限。权限、事务、并发、凭据、服务退出和对外契约另需独立复核。
4. 对 GUI 只运行编译不能标为通过。未实测的外部 SSH、证书、登录项、签名、公证、帧率和真实生产连接不得宣称已验收。
