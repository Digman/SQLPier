# 贡献指南 / Contributing

SQLPier 使用 Swift 和 AppKit 构建 macOS 工作台，Rust 处理数据库会话和本地服务。项目采用 [MIT 许可证](LICENSE)。贡献代码、文档、翻译或设计素材前，请确认你有权按该许可提供这些内容。引入第三方内容时，请说明来源并保留适用的版权和许可声明。

- [设计与边界](docs/DESIGN.md) 说明编辑器、会话、权限和多语言约定。
- 根据[回归指南](docs/REFACTOR.md)选择测试，用[功能索引](docs/PLAN.md)关联实现与[验证记录](docs/VERIFICATION.md)。菜单路径和实际分发分别验证。
- [本地协议](docs/PROTOCOL.md) 覆盖 CLI、RPC 和 MCP。变更字段时检查服务、GUI、测试、向后兼容性和文档。
- [语言包指南](docs/LOCALIZATION.md) 说明如何添加语言、保留占位符和测试回退。
- [安全说明](SECURITY.md) 与 [打包说明](docs/PACKAGING.md) 列出隐私和分发要求。

## 提交前检查

首次贡献可先看[代码目录](docs/DESIGN.md#从代码定位功能)。新建或移动 Swift 文件后，请保持生产代码与 `macOS/UITests` 分开。连接库、会话导出、数据库文件、密钥和调试产物留在本机。文档和测试只使用合成数据。

```sh
python3 scripts/check_source.py
```

该命令在 Git 工作区检查已跟踪及未忽略的新文件，包括文件名、文档链接、截图和第三方声明。检查使用当前磁盘内容。若只暂存了部分改动，仍需查看 `git diff --cached` 和 `git diff --cached --check`，核实实际提交内容。

需要验证完整源码时，安装 Gitleaks 并按下节准备工具链，运行 `python3 scripts/check_source.py --verify`。该命令将候选文件复制到临时目录，在那里扫描凭据、运行静默检查、构建应用并验证包内文件，结束时清理副本。无需另跑一遍静默检查。提交前仍请人工检查截图和导出的内容。

## 本地检查

在有 Xcode、Rust、Python 3、ShellCheck 的 Apple Silicon Mac 上从项目根目录运行。构建输出路径必须尚不存在。传输测试使用 PATH 中的 OpenSSL 3，临时生成仅供该测试进程使用的 CA 和证书，在回环端口模拟 TLS 与连接中断，无需提供凭据。可选的 SSH 验证使用 Go 1.26 或更新版本和系统 OpenSSH。单独模块只作本机固定应答，用临时密钥驱动 Rust 隧道测试，不读取个人 SSH 配置，不加入应用依赖。界面测试需要已登录的图形会话，使用隔离的临时目录和回环测试端口。

### 日常静默检查

本机和 GitHub 使用 Xcode 27.3（27C47）、macOS SDK 27.3 和 Rust 1.101.0。在项目根目录运行 `rustup toolchain install --no-self-update`，按 `rust-toolchain.toml` 安装工具链、rustfmt 和 Clippy。Swift 测试、应用和界面测试按构建模式隔离，默认缓存在 `target/sdk-27.3/`。详见[SDK 选择](docs/PACKAGING.md#macos-sdk-选择)。

合并一批本地改动后运行一次 `bash scripts/check_batch.sh`。脚本执行静态检查、Rust 和 Swift 测试、界面测试源码的类型检查、临时服务、SQLite、连接文件往返、MCP 工具与连接池、元数据读取、回环传输与中断测试。资源检查不带应用参数。该命令不打开窗口，不读写系统剪贴板，不需要现有数据库、保存的连接或用户密码。编译使用低优先级，最多使用三个构建任务。首次运行需已装好构建工具。

`check_batch.sh` 已运行 `check_plan.py --self-test` 和无参数的 `check_ui.py`。编号或证据变更仍需严格检查。单独核验计划时用 `python3 scripts/check_plan.py --self-test --strict`。设计清单的静态检查和可访问性检查使用同一条无参数命令，只需运行一次。这条命令检查资源、对比度和源码中的可访问性接口，VoiceOver 和实际焦点需单独验证。

### 测试版打包

变更归档逻辑后运行 `python3 tests/release_package.py`，再按[打包说明](docs/PACKAGING.md)制作并验证真实磁盘映像。请为每次构建选择独立的输出目录。

维护者可在 GitHub Actions 的 **macOS build** 页面选择 **Run workflow**，指定待验证的分支和预发布后缀（例如 `beta.1`）。手动构建只保存 DMG 和 SHA-256 文件七天。普通分支推送不会触发构建。推送新的[版本标签](docs/PACKAGING.md#github-actions-与版本发布)会在检查通过后自动创建 GitHub Release。

### 本地打包和可选的独立检查

```sh
bash scripts/build.sh dist/SQLPier.app
export SQLPIER_BIN="$PWD/dist/SQLPier.app/Contents/Helpers/sqlpier"
python3 tests/integration.py --performance
python3 tests/lifecycle.py --bench
python3 tests/connection_library.py
python3 tests/cli.py --expiry
python3 tests/mcp_tools.py
python3 tests/mcp_compat.py
python3 tests/mcp_pool.py --bench --idle --timeout
python3 tests/schema_metadata.py --bench --idle
(cd -P tests/ssh && go test -race -mod=readonly -count=1 -v .)
```

### 菜单与快捷键

使用下方的界面检查流程，以示例库和默认快捷键生成同一轮的中英文菜单快照。运行 `python3 scripts/menu_coverage.py target/ui-snapshots`，核对[菜单指南](docs/MENUS.md)中的常用命令、快捷键和右键入口。用 `python3 scripts/menu_coverage.py --self-test` 可单独检查校验器。快照可能包含系统服务、连接名和选中值，请留在本地。

### 集中界面验收

连接栏或工具栏变化时，在已登录的图形会话中运行以下命令。它用 SDK 27.3 构建一个专用包，依次检查简体中文和英文布局。

```sh
bash scripts/sdk.sh --check-layout
```

该快捷入口会新建测试包和截图目录。**已构建当前源码的 UI 测试包时，直接用下方 `visual.sh` 的布局分支，不再执行此构建入口**，无需重跑数据库回归。使用同一构建分别在 macOS 27 及以上和较早的受支持系统核对连接标签、选库框和工具栏的实际点击区域，覆盖多连接、断开重连、窗口缩放及两种工具栏显示模式。前者使用原生标题栏附件，后者使用独立连接栏。

同一份源码、资源、工具链、SDK 和编译选项可复用一个专用测试包。按涉及的操作分别运行 `visual.sh`，每次使用独立的输出目录。每个分支都运行简体中文和英文。`SQLPIER_GRID_REVIEW=1` 优先于 `SQLPIER_LAYOUT_REVIEW=1`，同时设置只运行网格分支。

| 入口 | 核对内容 |
|---|---|
| 默认 | 菜单快照、编辑器、结果筛选、工作区导航和独立表页 |
| `SQLPIER_LAYOUT_REVIEW=1` | 连接搜索、缓存翻页、表筛选与排序、控件布局和请求次数 |
| `SQLPIER_GRID_REVIEW=1` | 临时 SQLite 的行编辑、草稿保护、保存及回执恢复 |
| `SQLPIER_UI_GROUP=table` | 示例库表数据、字段查看、筛选、排序和翻页，跳过连接表单和恢复流程 |
| `SQLPIER_UI_GROUP=paging` | 缓存翻页、窄窗下清除筛选、后台标签关闭、停止和回执恢复 |
| `SQLPIER_UI_GROUP=editor` | 编辑器、文件修改标记、选句、历史和分析 |
| `SQLPIER_UI_GROUP=compare` | 分屏、结果和结构对比、查找与刷新、补读取消与失败、同步草稿目标复核、管理页刷新恢复 |
| `SQLPIER_UI_GROUP=schema` | 结构、建改表草稿、查询构建器，以及脚本与导入回执的模拟交互 |
| `SQLPIER_UI_GROUP=mcp` | 设置、连接授权、任务列表、审计分页与离线恢复 |

局部回归可以先运行 `SQLPIER_ASSERT_ONLY=1 SQLPIER_UI_GROUP=table bash scripts/visual.sh target/UITests.app`。断言模式保留控件、布局和对话框检查，但不编码或保存 PNG。每个定向组须返回中英文两条 `QA group OK`。定向模式不要与网格或实连夹具混用。跨库复制单独使用下方的 `--copy-only`。需要检查外观时去掉 `SQLPIER_ASSERT_ONLY`，仅查看变化区域；定向组不能替代完整视觉验收或全量菜单快照。

先核对退出码和相关用例输出，再在本机比对受影响的语言、外观和窗口尺寸。带应用与截图参数的 `check_ui.py` 还会检查包内资源和窗口尺寸。菜单快照核对命令名称和路径，实际分发由对应的交互用例验证。

下列命令启动应用，可能切换焦点、显示菜单和面板。集中安排在允许操作界面的时间段。设置后台预览标志仍会创建窗口。

```sh
python3 tests/app_lifecycle.py dist/SQLPier.app
bash scripts/build.sh target/UITests.app --ui-tests
python3 tests/window_inputs.py --app target/UITests.app
python3 tests/schema_metadata.py --app target/UITests.app
SQLPIER_PREVIEW_BACKGROUND=1 bash scripts/visual.sh target/UITests.app target/ui-snapshots
SQLPIER_PREVIEW_BACKGROUND=1 SQLPIER_LAYOUT_REVIEW=1 bash scripts/visual.sh target/UITests.app target/layout-snapshots
SQLPIER_PREVIEW_BACKGROUND=1 SQLPIER_GRID_REVIEW=1 bash scripts/visual.sh target/UITests.app target/grid-snapshots
python3 scripts/layout_preview.py target/layout-snapshots dist --panels target/ui-snapshots --grid target/grid-snapshots
python3 scripts/check_ui.py dist/SQLPier.app target/ui-snapshots
python3 scripts/menu_coverage.py target/ui-snapshots
```

后台测试使用独立目录和隐藏窗口。行内编辑测试会创建临时 SQLite 文件，验证新增、修改、删除、并发冲突、事务回滚和回执恢复。应用退出后，测试以只读方式重新打开该文件核对存储结果和完整性，再清理本轮创建的文件。仅测试构建接受这些入口。后台模式可测试控件和回调，系统键盘焦点、菜单分发与文件选择器交互仍需桌面验收。

带 `--strict` 的计划检查会在有未完成项目时返回 2。容器实连检查会启动数据库并创建临时表，与上述本地检查分开执行。请勿把创建临时表或事务的容器用例指向现有数据库。

### 可选的隔离引擎验收

单独核对 DDL、对象定义、管理报表和双语数据字典。先准备仍在本机运行的 Docker 服务、本地 Unix socket、`mariadb:10.11` 与 `mysql:8.4` 镜像，以及上面生成的专用测试应用。命令使用应用自带的后台程序，需启用 Python 断言。不要传入日常使用的应用或连接配置。

```sh
python3 tests/engine_tools.py --app target/UITests.app --engines
```

该命令顺序创建 `sqlpier-tools-maria` 和 `sqlpier-tools-mysql` 两个临时容器。每个容器只映射到本机回环地址，数据放在临时内存卷中。脚本核对镜像、容器身份和服务端身份后，在临时 `sqlpier_ci` 库中建表、写入样例、修改列和索引、创建和修改程序对象，读取报表和定义。随后用这次回读的数据检查两种语言的界面逻辑。它不读取个人连接，也不会在已有库上建表。收尾时会按本次容器标识核对并停止，等待自动移除。若进程被强制终止，请先核对测试日志中的标识和 Docker 状态，勿按名称批量清理。

跨库复制单独使用以下入口。首条命令使用私有服务和模拟的复制回执，检查两个语言包的控件和列宽。第二条命令每种引擎启动一对带随机标识的临时容器，核对身份后在 `sqlpier_ci` 与 `sqlpiercopy` 中操作合成数据。包括建库、建表、插入、更新、重建选定目标表、停止、事务回滚及回读。专用应用通过绑定后的连接再合并一批记录，并从另一条会话核验结果。每组容器退出后核对移除结果。省略 `--app` 时，第二条命令只检查后台，使用 `SQLPIER_BIN` 指定的可执行文件。

```sh
python3 tests/window_inputs.py --app target/UITests.app --copy-only
python3 tests/database_copy.py --app target/UITests.app --engines
```

## 本机 MySQL 兼容性回归

日常兼容性验证优先在已准备好的 `127.0.0.1:3306/sqlpier_lab` 进行，SQLite 另跑内存与文件回归。先用管理员提供的服务标识核对环境。远程业务库不参与。本机测试仅在显式调用时运行，不属于通常构建或发布步骤。

`tests/local_lab.py` 预期专用样例库包含 `customers` 三行、`orders` 六行合计 590.90 及 `wide_metrics` 一行 131 列。测试会读取并截图样例行，不要放入个人或业务数据。服务端凭据通过系统安全提示或标准输入提供，禁止写入命令参数。测试程序固定查询目标和 SQL，使用独立临时目录，不保存凭据，也不向 MCP 授权，结束时关闭服务。使用专用测试账号并限制权限。

```sh
python3 tests/local_lab.py --app target/UITests.app \
  --release dist/SQLPier.app --output target/lab-shots \
  --user "$LAB_USER" --server-hostname "$LAB_SERVER_HOSTNAME"
```

测试顺序为后台身份、行数和宽表值，随后在中英文应用内测试连接、重连、对象树、订单、原始定义、索引顺序与前缀以及宽表末两列。测试只预览新索引，取消后退出。请用实际引擎与版本记录验证结果。

## English

Local and GitHub builds use Xcode 27.3 (27C47), macOS SDK 27.3 and Rust 1.101.0. Run `rustup toolchain install --no-self-update` from the project root to install the pinned toolchain, rustfmt and Clippy. Set `DEVELOPER_DIR` to select the matching Xcode if necessary. The installed app needs no SDK.

For toolbar changes, run `bash scripts/sdk.sh --check-layout` in a graphical session. It builds one instrumented app and keeps it and the snapshots under `target/`. Check the title bar on macOS 27 or later and the separate connection bar on earlier supported systems. The database suite only needs to run once.

Start with the [source layout](docs/DESIGN.md#从代码定位功能). Run `python3 scripts/check_source.py` to check tracked and unignored new files on disk. With Gitleaks and the toolchain installed, add `--verify` to scan, test and build a temporary copy. Review the staged diff separately, especially when staging only part of a change.

Use the commands above in a fresh checkout on a signed-in Apple Silicon Mac with Xcode, Rust, Python 3 and ShellCheck. Keep credentials, database files, generated packages and private logs out of patches. The UI test bundle is instrumented and has its own build directory. The disk image contains the regular app, the project license and third-party notices. Include an isolated reproduction and tests for changes to data handling, file operations or permissions. See [localization](docs/LOCALIZATION.md) for translation work.

For packaging changes, run `python3 tests/release_package.py` and verify a real DMG. Manual **macOS build** runs retain the disk image and checksum for seven days without publishing. Branch pushes do not trigger builds. Pushing a new [version tag](docs/PACKAGING.md#github-actions-与版本发布) publishes a GitHub Release after the checks pass. A tag with a suffix, such as `v0.7.0-beta.1`, creates a prerelease.

SQLPier uses the [MIT License](LICENSE). Make sure you can contribute your code, documentation, translations or design work under these terms. Identify third-party material and keep its copyright and license notices.
