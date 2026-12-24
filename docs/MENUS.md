# SQLPier 菜单与快捷键

本页列出简体中文和英文界面的常用命令。⌘ 表示 Command，⌥ 表示 Option，⇧ 表示 Shift，⌃ 表示 Control。表中「—」表示菜单没有显示默认快捷键。自定义以后以「设置 → 快捷键」为准。

- **连接与查询**　⌘N 打开新窗口，⇧⌘K 新建连接，⌘T 在当前连接下新建查询。⌘R 优先执行选区，没有选区时执行光标所在语句。⇧⌘R 运行全文。
- **定位**　⌘1 到 ⌘8 切换连接，⌘9 定位最后一个连接。再按住 ⌥ 可切换下方的结果标签。用 ⌃⌘B、⌃⌘E、⌃⌘R 在对象树、编辑器和结果之间移动焦点。
- **表格**　「结果」保留 SQL 的返回值。「表数据」单独浏览当前表或视图。前者支持当前页排序，后者按整表排序，按住 ⌘ 点按列标题可以增加排序条件。
- **导入**　在「文件 → 导入与导出连接」中选择本机收藏或连接文件。如何处理重复项和可选的密码迁移，见[连接管理](CONNECTION_LIBRARY.md)。

## 主菜单

### 窗口、连接与文件

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| SQLPier › 设置… | SQLPier › Settings… | ⌘, |
| SQLPier › 收起至菜单栏 | SQLPier › Hide to Menu Bar | — |
| SQLPier › 退出 SQLPier | SQLPier › Quit SQLPier | ⌘Q |
| 文件 › 新窗口 | File › New window | ⌘N |
| 文件 › 连接 | File › Connect | ⌘K |
| 文件 › 新建连接 | File › New connection | ⇧⌘K |
| 文件 › 导入与导出连接 › 选择连接文件… | File › Import & Export Connections › Choose Connection File… | — |
| 文件 › 导入与导出连接 › 导出连接… | File › Import & Export Connections › Export Connections… | — |
| 文件 › 导入与导出连接 › 在 Finder 中显示连接文件 | File › Import & Export Connections › Show Connections in Finder | — |
| 文件 › 新建查询 | File › New query | ⌘T |
| 文件 › 打开 SQL | File › Open SQL | ⌘O |
| 文件 › 保存 SQL | File › Save SQL | ⌘S |
| 文件 › 关闭工作页 | File › Close tab | ⌘W |
| 文件 › 关闭窗口 | File › Close window | ⇧⌘W |
| 文件 › 使用当前设置新建连接 | File › New Connection with Current Settings | ⇧⌘N |
| 文件 › 重命名标签页… | File › Rename Tab… | ⌥⌘L |
| 文件 › SQL 另存为… | File › Save SQL As… | ⌥⌘S |
| 文件 › 工作会话 › 保存工作会话… | File › Workspaces › Save Workspace… | ⇧⌘S |
| 文件 › 工作会话 › 打开工作会话… | File › Workspaces › Open Workspace… | ⇧⌘O |

### 编辑与收藏

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| 编辑 › 连同列名复制 | Edit › Copy with column names | ⇧⌘C |
| 编辑 › 复制所选整行 | Edit › Copy Entire Selected Rows | ⌃⌘C |
| 编辑 › 查找 | Edit › Find | ⌘F |
| 编辑 › 补全 | Edit › Complete | ⌥. |
| 编辑 › 刷新对象浏览器 | Edit › Refresh Object Browser | — |
| 编辑 › 全部折叠 | Edit › Collapse All | — |
| 编辑 › 查找下一个 | Edit › Find Next | ⌘G |
| 编辑 › 查找与替换… | Edit › Find and Replace… | ⌥⌘F |
| 编辑 › 跳转到行… | Edit › Go to Line… | ⌘L |
| 编辑 › 复制并合并多余空白 | Edit › Copy with Normalized Whitespace | ⌥⇧⌘C |
| 编辑 › 注释行 | Edit › Comment Lines | ⌘/ |
| 编辑 › 取消注释 | Edit › Uncomment Lines | ⇧⌘/ |
| 编辑 › 上一个查询标签页 | Edit › Previous Query Tab | ⇧⌘[ |
| 编辑 › 下一个查询标签页 | Edit › Next Query Tab | ⇧⌘] |
| 收藏夹 › 收藏查询… | Favorites › Query favorites… | ⇧⌘B |
| 收藏夹 › 本页查询历史 | Favorites › Query history | ⌥⌘Y |

### 数据库与表

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| 数据库 › 连接 | Database › Connect | — |
| 数据库 › 断开当前连接 | Database › Disconnect | — |
| 数据库 › 在新窗口打开连接 | Database › Open connection in new window | — |
| 数据库 › 创建数据库… | Database › Create Database… | — |
| 数据库 › 新建表 | Database › Create table | — |
| 数据库 › 导出结构为 HTML… | Database › Export Schema as HTML… | ⌥⇧⌘S |
| 数据库 › 表关系图… | Database › Table Relationships… | — |
| 表 › 浏览表数据 | Table › Browse | ⌥⌘B |
| 表 › 表结构 | Table › Table Structure | ⌥⌘I |
| 表 › 查看建表语句 | Table › Show CREATE Statement | — |
| 表 › 复制建表语句 | Table › Copy CREATE Statement | ⌥⌘C |
| 表 › 数据操作 | Table › Edit rows | — |
| 表 › 导入 CSV… | Table › Import CSV… | — |
| 表 › 导出结果 | Table › Export results | ⇧⌘E |
| 表 › 在独立标签打开表 | Table › Open Table in a Separate Tab | — |
| 表 › 修改表… | Table › Alter Table… | — |
| 表 › 列与索引 › 索引 | Table › Columns and Indexes › Indexes | ⇧⌘I |
| 表 › 列与索引 › 建立索引 | Table › Columns and Indexes › Create index | — |
| 表 › 筛选数据 | Table › Filter rows | — |

### 查询与事务

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| 查询 › 执行当前语句或选区 | Query › Run selection or current | ⌘R |
| 查询 › 运行全部 | Query › Run all | ⇧⌘R |
| 查询 › 停止 | Query › Stop | ⌘. |
| 查询 › 回读查询状态 | Query › Check query status | — |
| 查询 › 刷新 | Query › Refresh | ⌥⌘R |
| 查询 › 执行计划 | Query › Explain | ⌥⌘E |
| 查询 › 格式化 | Query › Format | ⇧⌘F |
| 查询 › 对象搜索 | Query › Find object | ⌘P |
| 查询 › 查找数据库… | Query › Find Database… | ⌥⌘P |
| 查询 › 查询性能分析 | Query › Query Profiler | — |
| 查询 › 自动采集当前标签的查询性能 | Query › Auto Profile This Tab | — |
| 事务 › 开始事务 | Transactions › Start transaction | — |
| 事务 › 提交事务 | Transactions › Commit transaction | — |
| 事务 › 回滚事务 | Transactions › Roll back transaction | — |

### 界面与工具

| 中文路径 | English path | 默认快捷键 |
| --- | --- | --- |
| 视图 › 对象树 | View › Sidebar | ⇧⌘1 |
| 视图 › 结果区 | View › Results | ⇧⌘2 |
| 视图 › 编辑器 | View › Editor | ⇧⌘3 |
| 视图 › 工具栏 › 仅图标 | View › Toolbar › Icons Only | — |
| 视图 › 工具栏 › 图标与文字 | View › Toolbar › Icons and Text | — |
| 视图 › 工具栏 › 自定义工具栏… | View › Toolbar › Customize Toolbar… | — |
| 视图 › 移动焦点 › 聚焦对象树 | View › Move Focus › Focus Object Browser | ⌃⌘B |
| 视图 › 移动焦点 › 聚焦 SQL 编辑器 | View › Move Focus › Focus SQL Editor | ⌃⌘E |
| 视图 › 移动焦点 › 聚焦结果区 | View › Move Focus › Focus Results | ⌃⌘R |
| 视图 › 切换网格或文本 | View › Switch Between Grid and Text | ⌃⌘L |
| 视图 › 字段查看器 | View › Inspect field | ⌃⌘I |
| 工具 › 进程列表 | Tools › Process List | — |
| 工具 › 字体设置… | Tools › Fonts… | — |
| 工具 › 自定义快捷键… | Tools › Keyboard Shortcuts… | — |
| 工具 › 语言… | Tools › Language… | — |
| 工具 › MCP 服务 | Tools › MCP service | — |
| 高级工具 › 查询构建器… | Power Tools › Query Builder… | — |
| 高级工具 › 表设计器… | Power Tools › Table Designer… | — |
| 高级工具 › 搜索表数据… | Power Tools › Search Table Data… | — |
| 高级工具 › 表关系图… | Power Tools › Table Relationships… | — |
| 高级工具 › 比较表结构… | Power Tools › Compare Table Structures… | — |
| 高级工具 › 分屏 | Power Tools › Compare | — |
| 高级工具 › 比较两页结果 | Power Tools › Compare both results | — |
| 窗口 › 切换连接 › 第 1 个连接 | Window › Switch Connection › Connection 1 | ⌘1 |
| 窗口 › 切换连接 › 最后一个连接 | Window › Switch Connection › Last Connection | ⌘9 |
| 窗口 › 切换结果标签 › 第 1 个结果标签 | Window › Switch Result Tab › Result Tab 1 | ⌥⌘1 |
| 窗口 › 切换结果标签 › 最后一个结果标签 | Window › Switch Result Tab › Last Result Tab | ⌥⌘9 |
| 帮助 › 使用指南 | Help › User Guide | — |
| 帮助 › 键盘快捷键 | Help › Keyboard Shortcuts | — |

## 右键菜单

命令取决于当前对象类型、选区和读写权限。下表给出了常用入口的查找位置。对网格执行操作前，请先核对选区和命令的作用范围。

| 位置 | 中文命令 | English command |
| --- | --- | --- |
| 对象树 | 浏览表数据 | Browse |
| 对象树 | 精确统计行数 | Count Rows Exactly |
| 对象树 | 在新标签页打开表 | Open Table in New Tab |
| 对象树 | 表结构 | Table Structure |
| 对象树 | 复制建表语句 | Copy CREATE Statement |
| 对象树 | 复制完整名称 | Copy qualified name |
| 对象树 | 建立索引 | Create index |
| 对象树 | 刷新对象浏览器 | Refresh Object Browser |
| 查询结果 | 复制单元格 | Copy Cell |
| 查询结果 | 复制整行 | Copy Entire Row |
| 查询结果 | 更多复制选项 › 复制整行及列名 | More Copy Options › Complete Rows with Column Names |
| 查询结果 | 更多复制选项 › 复制为 › 复制 IN 列表 | More Copy Options › Copy as › Copy IN list |
| 查询结果 | 按此列筛选结果 › 等于 | Filter Result by This Column › Equals |
| 查询结果 | 当前页排序 › 升序 | Sort This Page › Ascending |
| 查询标签 | 新建查询 | New query |
| 查询标签 | 复制标签页 | Duplicate tab |
| 查询标签 | 重命名标签页… | Rename Tab… |
| 查询标签 | 保存 SQL… | Save SQL… |
| 查询标签 | 复制 SQL | Copy SQL |
| 查询标签 | 关闭其他标签页 | Close other tabs |
| 查询标签 | 关闭右侧标签页 | Close tabs to the right |
| 连接标签 | 在新窗口打开连接 | Open connection in new window |
| 连接标签 | 断开当前连接 | Disconnect |
| SQL 编辑器 | 执行当前语句或选区 | Run selection or current |
| SQL 编辑器 | 运行全部 | Run all |
| SQL 编辑器 | 执行计划 | Explain |
| SQL 编辑器 | 格式化 | Format |
| SQL 编辑器 | 补全 | Complete |
| SQL 编辑器 | 添加到收藏… | Add to Favorites… |
| SQL 编辑器 | 本页查询历史 | Query history |
| 表数据标签 | 刷新预览 | Refresh Preview |
| 表数据标签 | 复制全部预览行 | Copy All Preview Rows |
| 表数据标签 | 在独立标签打开表 | Open Table in a Separate Tab |
| 信息标签 | 显示此页 | Show Tab |
| 表数据网格 | 字段查看器 | Inspect field |
| 表数据网格 | 修改单元格 | Edit cell |
| 表数据网格 | 设置字段值 › 设为 NULL… | Set Field Value › Set to NULL… |
| 表数据网格 | 设置字段值 › 设为空字符串… | Set Field Value › Set to Empty String… |
| 表数据网格 | 新增行 | Insert row |
| 表数据网格 | 复制为新行 | Duplicate row |
| 表数据网格 | 删除选中行 | Delete selected rows |
| 表数据网格 | 按当前值筛选 › 等于 | Filter by This Value › Equals |
| 表数据网格 | 按字段筛选… | Filter by Column… |
| 表数据网格 | 整表排序 › 升序 | Sort Entire Table › Ascending |
| 表数据网格 | 整表排序 › 降序 | Sort Entire Table › Descending |

## 验证范围

按[贡献指南](../CONTRIBUTING.md)生成中英文菜单快照后运行 `python3 scripts/menu_coverage.py target/ui-snapshots`。检查器只核对本页声明的主菜单路径、默认按键与右键命令。系统服务和包含数据内容的动态菜单不收录。

快照中的右键命令没有记录点击位置。位置、可用状态、快捷键分发及操作结果仍需在对应场景中验证。详细进度见[开发计划](PLAN.md)中的 D10、D26 和 E16。
