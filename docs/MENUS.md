# SQLPier 菜单与快捷键

本页列出简体中文和英文界面的常用命令。⌘ 表示 Command，⌥ 表示 Option，⇧ 表示 Shift，⌃ 表示 Control。表中「—」表示菜单没有显示默认快捷键。自定义以后以「设置 → 快捷键」为准。

- **查看当前按键**　主菜单右侧显示主快捷键。将指针停在菜单项或按钮上可查看当前按键及可用的兼容键。改键或清除后提示立即更新。对话框中的回车和 Esc 由当前对话框处理。
- **补全**　输入两个字符后短暂停顿，或按 ⌘J。关闭自动提示后仍可手动补全。⌃空格是兼容键，输入法可能优先响应。在编辑器内输入 ⌥. 保留键盘布局原有行为。
- **复制名称**　在对象树选中对象后按 ⌘C，复制原始名称。切换到文本框或表格后，⌘C 复制该控件的选区。⌥⌘C 仍用于复制建表语句。
- **查找**　⌘F 按焦点打开查找。在查询结果网格中使用缓存结果筛选，在表数据网格中只查找已载入的本页。⌘G 和 ⇧⌘G 在当前显示的匹配行间向前或向后循环，不重新执行 SQL。编辑器和文本输出沿用系统查找栏。
- **SQL 片段**　通过「编辑」或编辑器右键菜单进入「SQL 编辑辅助 → 插入 SQL 片段」。管理窗口中，⌘S 保存当前修改，⌘↩ 插入当前可用片段。插入后仍需手动执行。
- **连接与查询**　⌘N 打开新窗口，⇧⌘K 新建连接，⌘T 在当前连接下新建查询。⇧⌘N 使用当前工作区的参数新开连接。右键已保存的连接标签选「重新连接」，只将该工作区切换到最新收藏；快速连接可选「另存为连接…」。焦点在 SQL 编辑器时，⌘R 优先执行选区，没有选区时执行光标所在语句。⇧⌘R 运行全文。
- **局部刷新**　在比较表结构的列表中可用 ⌘F 查找，⌘R 重新读取两侧定义。快捷键跟随「查找」和「刷新当前视图」设置。在表数据、表结构、DDL 或信息区域按 ⌘R 从数据库重读当前对象。普通查询结果不重跑 SQL。可在设置中单独更改「刷新当前视图」。顶部工具栏的刷新按钮、⌥⌘R 和 F5 刷新对象树。
- **定位**　连按两次 Shift 或按 ⇧⌘P 搜索命令和当前窗口的工作页。可在「设置 → 快捷键」中单独关闭双按 Shift。⇧⌘T 重新打开可恢复的标签页。⌘1 到 ⌘8 切换连接，⌘9 定位最后一个连接。再按住 ⌥ 可切换下方的结果标签。用 ⌃⌘B、⌃⌘E、⌃⌘R 在对象树、编辑器和结果之间移动焦点。
- **表格**　「结果」保留 SQL 的返回值。「表数据」单独浏览当前表或视图。在「结果」中，点表头或选「当前页排序」只重排已显示的行。多页结果可右键选择「排序全部缓存行」（Sort All Cached Rows）。在「表数据」中，点表头按整表排序，按住 ⌘ 或 ⇧ 点按其他列可追加排序条件。
- **独立表页**　「在独立标签打开表」按页浏览，默认不置顶。在表页「…」或工作标签右键菜单中选择「新建并运行查询」（Run New Query），会立即在新 SQL 标签从头读取最多 1,000 行。新查询不沿用当前筛选和排序。
- **行编辑**　有未保存的行、正在保存或结果待核实时，结果切换命令暂停使用。保存成功或撤销草稿后，可用 ⌃⌘L 切换表格与文本，用 ⌥⌘9 前往最后一个结果标签。
- **导入**　在「文件 → 导入与导出连接」中选择本机收藏或连接文件。如何处理重复项和可选的密码迁移，见[连接管理](CONNECTION_LIBRARY.md)。

## 主菜单

「SQLPier → 关于 SQLPier」显示版本、构建号和版权。点击「MIT 许可证」或「第三方开源声明」可离线查看原文。「关于」和「帮助」中的 GitHub 项目主页、反馈问题和版本记录会在默认浏览器打开。

启用更新的发行版和本机签名版在「关于 SQLPier」下方提供「SQLPier → 检查更新…」（SQLPier → Check for Updates…）。在「设置 → 通用 → 软件更新」切换自动检查和测试版，并查看上次检查时间。本机版仅提示手动更新，未配置时可点击检查入口查看原因。

### 窗口、连接与文件

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| SQLPier › 关于 SQLPier | SQLPier › About SQLPier | — |
| SQLPier › 设置… | SQLPier › Settings… | ⌘, |
| SQLPier › 收起至菜单栏 | SQLPier › Hide in Menu Bar | — |
| SQLPier › 退出 SQLPier | SQLPier › Quit SQLPier | ⌘Q |
| 文件 › 新窗口 | File › New Window | ⌘N |
| 文件 › 连接 | File › Connect | ⌘K |
| 文件 › 新建连接 | File › New Connection | ⇧⌘K |
| 文件 › 使用当前设置新建连接 | File › New Connection with Current Settings | ⇧⌘N |
| 文件 › 导入与导出连接 › 选择连接文件… | File › Import & Export Connections › Choose Connection File… | — |
| 文件 › 导入与导出连接 › 导出连接… | File › Import & Export Connections › Export Connections… | — |
| 文件 › 导入与导出连接 › 在 Finder 中显示连接文件 | File › Import & Export Connections › Show Connections in Finder | — |
| 文件 › 新建查询 | File › New Query | ⌘T |
| 文件 › 打开 SQL | File › Open SQL | ⌘O |
| 文件 › 执行 SQL 文件… | File › Run SQL File… | — |
| 文件 › 保存 SQL | File › Save SQL | ⌘S |
| 文件 › SQL 另存为… | File › Save SQL As… | ⌥⌘S |
| 文件 › 工作会话 › 保存工作会话… | File › Workspaces › Save Workspace… | ⇧⌘S |
| 文件 › 工作会话 › 打开工作会话… | File › Workspaces › Open Workspace… | ⇧⌘O |
| 文件 › 重命名标签页… | File › Rename Tab… | ⌥⌘L |
| 文件 › 固定标签页 | File › Pin Tab | — |
| 文件 › 将标签移至新窗口 | File › Move Tab to New Window | — |
| 文件 › 重新打开关闭的标签页 | File › Reopen Closed Tab | ⇧⌘T |
| 文件 › 关闭工作页 | File › Close Tab | ⌘W |
| 文件 › 关闭窗口 | File › Close Window | ⇧⌘W |

### 编辑与收藏

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| 编辑 › 连同列名复制 | Edit › Copy with Column Names | ⇧⌘C |
| 编辑 › 复制所选整行 | Edit › Copy Entire Selected Rows | ⌃⌘C |
| 编辑 › 复制为 Markdown 表格 | Edit › Copy as Markdown Table | — |
| 编辑 › 复制查询报告为 Markdown… | Edit › Copy Query Report as Markdown… | — |
| 编辑 › 复制并合并多余空白 | Edit › Copy with Normalized Whitespace | ⌥⇧⌘C |
| 编辑 › 查找 | Edit › Find | ⌘F |
| 编辑 › 查找下一个 | Edit › Find Next | ⌘G |
| 编辑 › 上一个匹配项 | Edit › Previous Match | ⇧⌘G |
| 编辑 › 查找与替换… | Edit › Find and Replace… | ⌥⌘F |
| 编辑 › 跳转到行… | Edit › Go to Line… | ⌘L |
| 编辑 › 补全 | Edit › Complete | ⌘J |
| 编辑 › 注释行 | Edit › Comment Lines | ⌘/ |
| 编辑 › 取消注释 | Edit › Uncomment Lines | ⇧⌘/ |
| 编辑 › 刷新对象浏览器 | Edit › Refresh Object Browser | — |
| 编辑 › 全部折叠 | Edit › Collapse All | — |
| 编辑 › 上一个标签页 | Edit › Previous Tab | ⇧⌘[ |
| 编辑 › 下一个标签页 | Edit › Next Tab | ⇧⌘] |
| 编辑 › 搜索命令… | Edit › Find a Command… | ⇧⌘P |
| 收藏夹 › 管理收藏查询… | Favorites › Manage Favorite Queries… | ⇧⌘B |
| 收藏夹 › 本页查询历史 | Favorites › Query History for This Tab | ⌥⌘Y |
| 收藏夹 › 添加到收藏… | Favorites › Add to Favorites… | — |
| 收藏夹 › 插入收藏… | Favorites › Insert Favorite… | — |

### 数据库与表

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| 数据库 › 连接 | Database › Connect | — |
| 数据库 › 断开当前连接 | Database › Disconnect | — |
| 数据库 › 在新窗口打开连接 | Database › Open Connection in New Window | — |
| 数据库 › 跨库复制… | Database › Copy Databases… | — |
| 数据库 › 创建数据库… | Database › Create Database… | — |
| 数据库 › 新建表 | Database › Create Table | — |
| 数据库 › 导出结构为 HTML… | Database › Export Schema as HTML… | ⌥⇧⌘S |
| 数据库 › 表关系图… | Database › Table Relationships… | — |
| 表 › 浏览表数据 | Table › Browse | ⌥⌘B |
| 表 › 在独立标签打开表 | Table › Open Table in a Separate Tab | — |
| 表 › 表结构 | Table › Table Structure | ⌥⌘I |
| 表 › 索引 | Table › Indexes | ⇧⌘I |
| 表 › 查看建表语句 | Table › Show CREATE Statement | — |
| 表 › 复制建表语句 | Table › Copy CREATE Statement | ⌥⌘C |
| 表 › 复制到其他数据库… | Table › Copy to Another Database… | — |
| 表 › 数据操作 | Table › Edit Rows | — |
| 表 › 导入数据… | Table › Import Data… | — |
| 表 › 导出结果… | Table › Export Results… | ⇧⌘E |
| 表 › 修改表… | Table › Alter Table… | — |
| 表 › 新增字段 | Table › Add Column | — |
| 表 › 建立索引 | Table › Create Index | — |
| 表 › 筛选数据 | Table › Filter Rows | — |
| 表 › 重命名表… | Table › Rename Table… | — |
| 表 › 管理表 › 检查表 | Table › Manage Table › Check Table | — |
| 表 › 管理表 › 清空表… | Table › Manage Table › Empty Table… | — |
| 表 › 管理表 › 删除表… | Table › Manage Table › Drop Table… | — |

### 查询与事务

「执行计划」只分析选区或光标所在的一条 `SELECT` 或 `WITH` 查询。主菜单、右键菜单、工具栏和 `⌥⌘E` 都按连接自动选择命令：SQLite 使用 `EXPLAIN QUERY PLAN`，MariaDB 和低于 5.7.3 的 MySQL 使用 `EXPLAIN EXTENDED`，其余 MySQL（包括版本未知）使用 `EXPLAIN`。手写 SQL 不受影响。

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| 查询 › 执行选区或当前语句 | Query › Run Selection or Current Statement | ⌘R |
| 查询 › 运行全部 | Query › Run All | ⇧⌘R |
| 查询 › 停止 | Query › Stop | ⌘. |
| 查询 › 回读查询状态 | Query › Check Query Status | — |
| 查询 › 刷新当前视图 | Query › Refresh Current View | ⌘R |
| 查询 › 刷新对象浏览器 | Query › Refresh Object Browser | ⌥⌘R |
| 查询 › 执行计划 | Query › Explain | ⌥⌘E |
| 查询 › 查询性能分析 | Query › Query Profiler | — |
| 查询 › 自动采集当前标签的查询性能 | Query › Auto Profile This Tab | — |
| 查询 › 复制 AI 上下文… | Query › Copy Context for AI… | — |
| 查询 › 从剪贴板导入 SQL 草稿… | Query › Import SQL Draft from Clipboard… | — |
| 查询 › 格式化 | Query › Format | ⇧⌘F |
| 查询 › 对象搜索 | Query › Find Object | ⌘P |
| 查询 › 查找数据库… | Query › Find Database… | ⌥⌘P |
| 事务 › 开始事务 | Transactions › Start Transaction | — |
| 事务 › 提交事务 | Transactions › Commit Transaction | — |
| 事务 › 回滚事务 | Transactions › Roll Back Transaction | — |

### 界面与工具

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| 视图 › 对象树 | View › Sidebar | ⇧⌘1 |
| 视图 › 结果区 | View › Results | ⇧⌘2 |
| 视图 › 编辑器 | View › Editor | ⇧⌘3 |
| 视图 › 聚焦对象树 | View › Focus Object Browser | ⌃⌘B |
| 视图 › 聚焦 SQL 编辑器 | View › Focus SQL Editor | ⌃⌘E |
| 视图 › 聚焦结果区 | View › Focus Results | ⌃⌘R |
| 视图 › 切换网格或文本 | View › Switch Between Grid and Text | ⌃⌘L |
| 视图 › 字段查看器 | View › Inspect Field | ⌃⌘I |
| 视图 › 工具栏 › 仅图标 | View › Toolbar › Icons Only | — |
| 视图 › 工具栏 › 图标与文字 | View › Toolbar › Icons and Text | — |
| 视图 › 工具栏 › 自定义工具栏… | View › Toolbar › Customize Toolbar… | — |
| 工具 › 数据库版本 | Tools › Database Version | — |
| 工具 › 进程列表 | Tools › Process List | — |
| 工具 › 服务器变量 | Tools › Server Variables | — |
| 工具 › 服务器状态 | Tools › Server Status | — |
| 工具 › 当前账户授权 | Tools › My Grants | — |
| 工具 › 存储引擎 | Tools › Storage Engines | — |
| 工具 › 字符集 | Tools › Character Sets | — |
| 工具 › 排序规则 | Tools › Collations | — |
| 工具 › 数据库文件 | Tools › Database Files | — |
| 工具 › SQLite 编译选项 | Tools › SQLite Compile Options | — |
| 工具 › 历史 | Tools › History | — |
| 工具 › 信息 | Tools › Info | — |
| 工具 › 字体设置… | Tools › Fonts… | — |
| 工具 › 自定义快捷键… | Tools › Keyboard Shortcuts… | — |
| 工具 › 语言… | Tools › Language… | — |
| 工具 › MCP 服务 | Tools › MCP Service | — |
| 高级工具 › 查询构建器… | Power Tools › Query Builder… | — |
| 高级工具 › 表设计器… | Power Tools › Table Designer… | — |
| 高级工具 › 搜索表数据… | Power Tools › Search Table Data… | — |
| 高级工具 › 表关系图… | Power Tools › Table Relationships… | — |
| 高级工具 › 比较表结构… | Power Tools › Compare Table Structures… | — |
| 高级工具 › 分屏 | Power Tools › Split View | — |
| 高级工具 › 比较两侧数据… | Power Tools › Compare Data Pages… | — |
| 窗口 › 切换连接 › 第 1 个连接 | Window › Switch Connection › Connection 1 | ⌘1 |
| 窗口 › 切换连接 › 最后一个连接 | Window › Switch Connection › Last Connection | ⌘9 |
| 窗口 › 切换结果标签 › 第 1 个结果标签 | Window › Switch Result Tab › Result Tab 1 | ⌥⌘1 |
| 窗口 › 切换结果标签 › 最后一个结果标签 | Window › Switch Result Tab › Last Result Tab | ⌥⌘9 |
| 帮助 › 使用指南 | Help › User Guide | — |
| 帮助 › 键盘快捷键 | Help › Keyboard Shortcuts | — |
| 帮助 › GitHub 项目主页 | Help › GitHub | — |
| 帮助 › 反馈问题 | Help › Report an Issue | — |
| 帮助 › 版本记录 | Help › Releases | — |

## 右键菜单

命令取决于当前对象类型、选区和读写权限。右击表选择「表结构」即可查看字段并按权限编辑；索引、外键、触发器在同一页内切换。右击可写的基表时可直接选择「重命名表…」，清空和删除操作在「管理表」中。表级操作见「表数据」标签，固定、隐藏和恢复列布局请右击列头。对网格执行操作前，请先核对选区和命令的作用范围。

在「表数据」中，右击可唯一定位的一行，选择非键、非生成的文本或二进制字段，可使用「从文件替换…」（Replace from File…）。文件先暂存到当前行，保存或切行时再提交，撤销会丢弃暂存。双击长字段默认分段查看；需要修改可容纳的长文本时，使用右键的编辑命令。

右击连接列表空白处，可直接新建、导入或导出连接。右击已保存的连接，可直接打开、测试、编辑或复制该连接，导入和导出收在「连接管理」中。

右击结果中的单元格或矩形选区，可直接复制选区及列名。选中整行或右击行号时，同一位置改为复制整行及列名。要在保留选区的情况下复制整行及列名，请打开「更多复制选项」。复制为 Markdown 表格可直接从右键菜单执行。需要跨页复制时，展开「复制全部结果」即可选择格式。结果被截断时，此入口不可用。

「将标签移至新窗口」始终位于标签右键菜单首层。只有一个移动方向或一种批量关闭方式可用时，菜单直接显示该命令。下表列出多标签场景。

| 位置 | 中文命令 | English command |
| --- | --- | --- |
| 对象树 | 浏览表数据 | Browse |
| 对象树 | 精确统计行数 | Count Rows Exactly |
| 对象树 | 在新标签页打开表 | Open Table in New Tab |
| 对象树 | 表结构 | Table Structure |
| 对象树 | 索引 | Indexes |
| 对象树 | 重命名表… | Rename Table… |
| 对象树 | 复制建表语句 | Copy CREATE Statement |
| 对象树 | 复制名称 | Copy Name |
| 对象树 | 复制完整名称 | Copy Qualified Name |
| 对象树 | 查看建表语句 | Show CREATE Statement |
| 对象树 | 生成 SQL › 查询构建器… | Generate SQL › Query Builder… |
| 对象树 | 生成 SQL › 搜索表数据… | Generate SQL › Search Table Data… |
| 对象树 | 表工具 › 表关系图… | Table Tools › Table Relationships… |
| 连接标签、服务器或数据库 | 跨库复制… | Copy Databases… |
| 对象树 | 表工具 › 复制到其他数据库… | Table Tools › Copy to Another Database… |
| 对象树 | 新增字段 | Add Column |
| 对象树 | 建立索引 | Create Index |
| 对象树 | 管理表 › 复制表… | Manage Table › Duplicate Table… |
| 对象树 | 刷新对象浏览器 | Refresh Object Browser |
| 查询结果 | 复制单元格 | Copy Cell |
| 查询结果 | 复制整行 | Copy Entire Row |
| 查询结果 | 复制整行及列名 | Copy Entire Rows with Column Names |
| 查询结果 | 复制为 Markdown 表格 | Copy as Markdown Table |
| 查询结果 | 复制查询报告为 Markdown… | Copy Query Report as Markdown… |
| 查询结果 | 更多复制选项 › 复制 IN 列表 | More Copy Options › Copy IN List |
| 查询结果 | 按此列筛选结果 › 等于 | Filter Result by This Column › Equals |
| 查询结果 | 当前页排序 › 升序 | Sort This Page › Ascending |
| 查询标签 | 新建查询 | New Query |
| 查询标签 | 固定标签页 | Pin Tab |
| 查询标签 | 将标签移至新窗口 | Move Tab to New Window |
| 查询标签 | 复制标签页 | Duplicate Tab |
| 查询标签 | 重命名标签页… | Rename Tab… |
| 查询标签 | 保存 SQL… | Save SQL… |
| 查询标签 | 复制 SQL | Copy SQL |
| 查询标签 | 批量关闭 › 关闭其他标签页 | Close Multiple Tabs › Close Other Tabs |
| 查询标签 | 批量关闭 › 关闭右侧标签页 | Close Multiple Tabs › Close Tabs to the Right |
| 连接标签 | 在新窗口打开连接 | Open Connection in New Window |
| 连接标签 | 断开当前连接 | Disconnect |
| SQL 编辑器 | 执行选区或当前语句 | Run Selection or Current Statement |
| SQL 编辑器 | 运行全部 | Run All |
| SQL 编辑器 | 执行计划 | Explain |
| SQL 编辑器 | 复制 AI 上下文… | Copy Context for AI… |
| SQL 编辑器 | 从剪贴板导入 SQL 草稿… | Import SQL Draft from Clipboard… |
| SQL 编辑器 | 格式化 | Format |
| SQL 编辑器 | 补全 | Complete |
| SQL 编辑器 | SQL 编辑辅助 › 插入 SQL 片段 › 管理 SQL 片段… | SQL Assistance › Insert SQL Snippet › Manage SQL Snippets… |
| SQL 编辑器 | 收藏夹 › 添加到收藏… | Favorites › Add to Favorites… |
| SQL 编辑器 | 本页查询历史 | Query History for This Tab |
| 表数据标签 | 刷新预览 | Refresh Preview |
| 表数据标签 | 复制全部预览行 | Copy All Preview Rows |
| 表数据标签 | 在独立标签打开表 | Open Table in a Separate Tab |
| 信息标签 | 显示此页 | Show Tab |
| 表数据网格 | 字段查看器 | Inspect Field |
| 表数据网格 | 修改单元格 | Edit Cell |
| 表数据网格 | 设置字段值 › 设为 NULL… | Set Field Value › Set to NULL… |
| 表数据网格 | 设置字段值 › 设为空字符串… | Set Field Value › Set to Empty String… |
| 表数据网格 | 数据操作 › 新增行 | Row Actions › Insert Row |
| 表数据网格 | 数据操作 › 复制为新行 | Row Actions › Duplicate Row |
| 表数据网格 | 数据操作 › 删除选中行 | Row Actions › Delete Selected Rows |
| 表数据网格 | 按当前值筛选 › 等于 | Filter by This Value › Equals |
| 表数据网格 | 按字段筛选… | Filter by Column… |
| 表数据网格 | 整表排序 › 升序 | Sort Entire Table › Ascending |
| 表数据网格 | 整表排序 › 降序 | Sort Entire Table › Descending |

## 验证范围

按[贡献指南](../CONTRIBUTING.md)生成中英文菜单快照后运行 `python3 scripts/menu_coverage.py target/ui-snapshots`。检查器只核对本页声明的主菜单路径、默认按键与右键命令。系统服务和包含数据内容的动态菜单不收录。

快照中的右键命令没有记录点击位置。位置、可用状态、快捷键分发及操作结果仍需在对应场景中验证。验证范围见[功能索引](PLAN.md)中的 D10、D26 和 E16。
