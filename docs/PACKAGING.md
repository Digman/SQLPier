# 从源码构建与打包 SQLPier

## 校验下载

从 [GitHub Releases](https://github.com/Digman/SQLPier/releases) 下载同一次发布的 DMG 和对应的 `.dmg.sha256` 文件，保存在同一目录。在该目录打开终端，将下方的 `VERSION` 替换为文件名中的版本号，预发布版本需包含后缀。

```sh
shasum -a 256 -c SQLPier-VERSION-macOS-arm64.dmg.sha256
```

结果为 `OK` 时，打开 DMG，将 `SQLPier.app` 拖入「应用程序」，然后推出映像。若下载的是旧版应用 ZIP，将命令中的 `.dmg.sha256` 换为 `.zip.sha256`，校验后解压安装。校验失败时请停止安装，核对文件和下载来源。GitHub 自动提供的 `Source code` 归档用于获取源码。

SHA-256 用于核对文件完整性。同一应用重新打包后，映像的校验和也可能变化。应用和后台使用临时签名，尚无 Developer ID 签名和 Apple 公证，macOS 可能阻止启动。启用更新后，Sparkle 另行验证更新清单和 DMG 的 Ed25519 签名。

## 交付边界

安装包面向 Apple 芯片 Mac，最低系统为 macOS 13。映像包含 `SQLPier.app`、指向 `/Applications` 的快捷方式、[项目许可证](../LICENSE)与[第三方声明](../THIRD_PARTY_NOTICES.txt)。重新分发时请保留两份声明。升级依赖后须对照[依赖清单](DEPENDENCIES.md)更新内容。

| 应用内文件 | 用途 |
| --- | --- |
| `Contents/MacOS/SQLPier` | AppKit 工作台 |
| `Contents/Helpers/sqlpier` | Rust 服务、CLI、MCP |
| `Contents/Frameworks/Sparkle.framework` | 仅随启用更新的发行版或本机签名版嵌入 |
| `Contents/Info.plist` 与 `Contents/_CodeSignature/CodeResources` | 应用元数据与签名资源 |
| `Contents/Resources/AppIcon.icns` | 应用图标 |
| `Contents/Resources/StatusMark.svg` | 系统菜单栏单色图标 |
| `Contents/Resources/BrandMark.svg` | 起始页矢量标志 |
| `Contents/Resources/LICENSE.txt`、`Contents/Resources/THIRD_PARTY_NOTICES.txt` | 「关于 SQLPier」离线查看的 MIT 许可证和第三方声明，逐字节复制自仓库原文 |
| `Contents/Resources/{primitive,semantic,component}.json` | 运行时读取的颜色和控件参数 |
| `Contents/Resources/locales/<语言>.json` | 每个语言包中的界面文案与使用指南 |
| `Contents/Resources/<语言>.lproj/{InfoPlist,Localizable}.strings` | 每个语言的原生字符串 |

基础应用包含 12 个固定文件，每种语言再增加 3 个文件。简体中文与英文合计 18 个文件。发行版、本机签名版和界面测试版都随包提供两份许可文件。打包时从 `LICENSE` 提取版权行写入 `NSHumanReadableCopyright`，验包时核对版权及两份许可原文。映像根目录仍保留两份声明。`scripts/check_package.py` 单独核对更新框架的文件内容、路径和链接目标，拒绝框架外的符号链接、未列入的文件和测试入口。构建会重映射 Rust 源码路径并移除 Swift 调试信息。

## macOS SDK 选择

安装 DMG 中的应用无需 Xcode 或 SDK。源码构建由 [SDK 脚本](../scripts/sdk.sh) 为 Swift 和 Rust 选择同一套 macOS SDK，最低运行系统保持 macOS 13。

| 场景 | SDK 选择 |
| --- | --- |
| 普通构建、界面测试、日常检查 | 当前 Xcode 的默认 SDK |
| `--local`，包括 `--local --updates` | 优先 26.5，未安装时提示并使用默认 SDK |
| 显式设置 `SQLPIER_SDK` | 优先级最高。按完整版本号依次检查当前 Xcode 和 Command Line Tools，找不到或版本不符时停止 |
| GitHub 构建任务 | 指定 Xcode 26.6，并在编译前核对其默认 SDK 为 26.5 |

例如，在安装了 SDK 26.5 的 Mac 上可以运行 `SQLPIER_SDK=26.5 bash scripts/build.sh dist/SDK26.app`。选择另一套完整 Xcode 时，可为该命令设置 `DEVELOPER_DIR`。两个变量都只需传给当前命令。切换 SDK 不会改变本机签名要求。

使用非默认 SDK 时，脚本指定 SwiftPM 的 `native` 构建方式，避免 Swift Build 使用 Xcode 默认 SDK 编译源码。部分 SwiftPM 版本会提示该方式已弃用。发行验证优先使用自带目标 SDK 的完整 Xcode。

## 本机自用签名

频繁重编并在同一台 Mac 上安装时，用同一张 **Apple Development** 证书签名。首次配置可用 `security find-identity -v -p codesigning` 查看有效身份。仅将所选证书的 40 位十六进制指纹单独写入 `~/.config/sqlpier/signing-identity`。目录和文件应由当前用户持有，目录建议设为 `0700`，不允许组或其他用户写入，文件权限必须为 `0600`。私钥留在钥匙串，不把证书或指纹写入仓库。

每次安装自用版都要指定 `--local`，并使用尚不存在的输出路径，例如：

```sh
bash scripts/build.sh dist/local/SQLPier.app --local
```

脚本先签名读取钥匙串的 `app.sqlpier.helper`，再签名 `app.sqlpier.desktop`，并分别核对签名身份。证书缺失、无效或签名失败时停止，不会降级到临时签名。首次从临时签名切换时，macOS 可能对已有连接逐项询问。确认是自己构建的程序后，可在系统弹窗中选择「始终允许」。更换证书或创建新凭据时可能需要再次授权。

本机签名包含开发者身份，不用于分发或公证。`--local` 构建会在签名覆盖的 `Info.plist` 中写入布尔标记 `SQLPierLocalBuild`，归档脚本会拒绝将它打包为 DMG 或 ZIP。普通构建和 `--ui-tests` 保留临时签名，CI 禁止 `--local`。用临时签名的包覆盖自用版后，可能再次出现钥匙串授权提示。

要让本机版检查更新，请从可信渠道核对发布者的 Sparkle 公钥，设置构建环境变量 `SQLPIER_SPARKLE_PUBLIC_KEY`，再执行以下命令。仅验签公钥写入包内，构建不需要更新私钥。

```sh
bash scripts/build.sh dist/local-updates/SQLPier.app --local --updates
```

本机版固定使用下文的 HTTPS 更新清单。配置完整时，可在「SQLPier → 检查更新…」手动检查，或在「设置 → 通用 → 软件更新」切换自动检查、测试版并查看上次检查时间。仅指定 `--local` 或组合构建缺少公钥时，不嵌入 Sparkle，菜单和设置保留入口并说明如何启用。提供格式错误的公钥会导致构建失败。清单不可用或验签失败时，手动检查会提示失败。

本机版只获取并验证清单，发现兼容的新构建时提供发行说明链接，不下载或安装 DMG。公开包使用临时签名，无法保证应用和后台延续原钥匙串授权。请核对发行标签和源码，使用原 Apple Development 身份重新构建。即使启用了检查，本机包仍不得归档、分发或用于生成更新清单。

## 构建和归档

使用 Xcode、Rust 和 Python 3.9 或更高版本，在项目根目录操作。工具链和测试依赖见[贡献指南](../CONTRIBUTING.md)。每个构建任务使用独立的空输出目录。已验证本次应用时可直接从归档步骤开始。应用、后台和 MCP 统一使用 `Cargo.toml` 的 `package.version`，macOS 构建号取自 `package.metadata.sqlpier.build`。发版时同步检查 `Cargo.lock` 中的本包版本。以下以当前构建的 `beta.1` 预发布包为例。

```sh
set -eu
python3 tests/build_signing.py
python3 tests/release_package.py
app=dist/SQLPier.app
bash scripts/build.sh "$app"
version=$(plutil -extract CFBundleShortVersionString raw -o - "$app/Contents/Info.plist")
python3 scripts/package_release.py "$app" --format dmg --tag "v$version-beta.1"
(cd dist && shasum -a 256 -c "SQLPier-$version-beta.1-macOS-arm64.dmg.sha256")
```

脚本核对两个可执行文件的架构和签名，生成只读映像并挂载，逐文件比对应用、许可证和快捷方式，验证后卸载。遇到挂载或卸载错误时先检查 `hdiutil info`，不要清理仍挂载的路径。默认输出目录是 `dist`，可用 `--output` 指定其他目录。脚本拒绝覆盖同名文件。

本地 `--tag` 只校验版本并确定文件名，不创建或推送 Git 标签。使用 `--prerelease beta.1` 也能生成同名的预发布包，两个参数不能同时使用。需要本地 ZIP 时可改用 `--format zip`。

## GitHub Actions 与版本发布

普通分支提交、推送与合并不会触发 [macOS build](../.github/workflows/macos.yml)。发布前确认目标提交的版本号、构建号、签名和分发许可。

| 入口 | 结果 |
| --- | --- |
| [Run workflow](https://github.com/Digman/SQLPier/actions/workflows/macos.yml)，选择分支并填写后缀，例如 `beta.1` | 仅验证，DMG 和校验文件作为构建产物保留七天 |
| 推送新的预发布标签，例如 `v0.7.0-beta.1` | 检查通过后创建 GitHub 预发布版 |
| 推送新的正式标签，例如 `v0.7.0` | 检查通过后创建 GitHub 正式版 |

从手动运行页面下载 `SQLPier-macOS-arm64` 构建产物时，先解开 GitHub 提供的外层 ZIP，再校验其中的 DMG。Release 页面直接提供 DMG 和校验文件。

标签格式为 `vX.Y.Z` 或 `vX.Y.Z-后缀`，其中 `X.Y.Z` 必须与应用版本一致。后缀由英文字母、数字和连字符组成，可用点分段。一次推送一个新标签。修改或删除已有标签不会发布。

构建任务只读取仓库，运行测试并验证 DMG。只有标签触发的发布任务获得仓库内容写权限。它下载同一次构建的产物，复核校验和与标签指向的提交，使用已校验的多语言正文创建 Release，并附上 DMG 和校验文件。发布后核对正文、版本类型和每份附件的 SHA-256。已有发布不会被覆盖。

### 发布说明

[更新日志](../CHANGELOG.md)是两个发布渠道共用的文案来源。每个完整版本只维护一次，不要求每次 Git 提交附上翻译。普通提交和手动验证构建不要求新版本条目。

1. 对照已公开的 Release 和目标提交，检查整个版本的提交与实际差异。正式版从上一个已发布正式版开始，包含中间的预发布改进；预发布版从同系列最近一次已发布的预发布版开始，没有时从上一正式版开始。不要把只有标签、没有发布成功的构建当成基线。
2. 在更新日志顶部加入 `## 版本号 - YYYY-MM-DD`。版本号不含 `v`，预发布后缀不可省略，正式版和预发布版不能共用条目。每种语言以 `### 语言标识` 开始，使用 `#### 分类` 和单行 `- 变化`，各段之间空一行。语言标识与 `locales/*.json` 文件名一致，例如 `zh-Hans` 和 `en`。
3. 按用户能观察到的变化分类说明，省去空分类、提交前缀和内部实现细节。使用纯文本，不写链接、图片、HTML、嵌套列表或行内格式。各语言分类和条目顺序对应。校验器检查结构和每类条数，翻译是否准确、重要变更是否遗漏仍由发布者核对。
4. 预览下方命令的完整输出，将示例标签换为实际发布标签。发布确认时展示基线、目标提交、版本、构建号和每种语言的文案。确认更新日志与版本变更在同一目标提交中，内容变化后重新预览。缺少说明或校验失败时不推送标签。

```sh
python3 scripts/release_notes.py v0.8.1
python3 tests/release_notes.py
python3 tests/sparkle_updates.py
```

标签工作流在打包前用 Cargo 的应用版本和完整标签定位唯一条目。缺少日志、版本重复、语言缺失或重复、分类为空、各语言条数不匹配、直接粘贴常规提交标题等都会阻止发布。新增语言只要求当前待发布版本提供该语言，历史记录不必补译。

GitHub Release 展示各语言的 Markdown 分组正文。Sparkle 使用每种语言各一段的纯文本 `description`，通过 `xml:lang` 按 macOS 本地化偏好选择；应用内手选语言可能与此不同。构建产物中的 `release-notes.md` 仅用于任务间传递，不作为公开附件。签名任务从同一提交重新生成文案，对照构建正文，并在验签后核对新条目的版本、语言和文本。发布任务先核对正文摘要，发布后回读 GitHub 正文（仅容许换行编码和末尾换行的差异）；不一致则停止后续部署。

## Sparkle 应用内更新

发行版使用同一份 DMG 供首次安装和应用内更新。更新清单的固定地址为 `https://digman.github.io/SQLPier/appcast.xml`。签名清单包含应用标识、版本、构建号、最低系统版本、按语言区分的更新说明，以及指向指定标签下 DMG 的下载地址、长度和签名。清单只保留最新正式版和比它新的最近一份预发布版。测试版开关默认关闭，开启后仍可收到后续正式版。

### 首次启用

1. 确认项目的 GitHub Pages 站点可专用于更新清单。工作流会部署整个站点，部署包只含 `appcast.xml`。如已有官网，请先独立规划站点和清单地址。选择 **Settings → Pages → Source → GitHub Actions**，允许 `github-pages` 环境从受信任的发布标签部署。
2. 使用 [Sparkle 官方工具](https://sparkle-project.org/documentation/) 的 `generate_keys --account SQLPier` 创建并妥善备份专用密钥。后续发版沿用同一密钥。通过受保护的方式导出，私钥不得进入仓库、命令行参数、构建日志和产物。
3. 在 **Settings → Environments** 创建 `sparkle-signing` 环境，只允许受保护的发布标签部署。限制标签创建权限，仅发布已审查的可信提交。将匹配的单行 Base64 私钥保存为该环境的 Secret `SPARKLE_PRIVATE_KEY`。无需将本机 Apple Development 证书上传到 GitHub。
4. 在 **Settings → Secrets and variables → Actions → Variables** 中设置仓库变量 `SPARKLE_PUBLIC_KEY`。它是启用更新构建的开关。只有签名任务在独立的运行器上使用私钥，构建和测试任务只使用公钥。
5. 修改 `Cargo.toml` 中的版本与 `package.metadata.sqlpier.build`，同步 `Cargo.lock`，按[发布说明](#发布说明)核对更新日志后再推送匹配的新标签。每次发布的构建号都要大于上一份清单中的所有构建号，包括同版本从 beta 转正式的情况。建议先用一个测试标签验证分发链路。

未配置公钥且从未发布签名清单时，标签发布沿用 DMG 和 SHA-256 流程。手动构建仍只生成这两个文件。公钥已配置后，缺少私钥、公私钥不匹配、上一份清单签名无效或构建号未递增会阻止新 Release。已有清单时，移除公钥也会阻止发布。密钥遗失或轮换前应先规划现有客户端的信任迁移。

### 发布和验证

工作流从最近一次带有 `appcast.xml` 附件的 Release 读取并验签历史清单。签名任务只读挂载校验过的 DMG，用其中的应用公钥独立验证磁盘映像签名。创建 Release 前再次检查历史清单是否变化。上传后核对所有附件摘要，并在部署前复核最新清单的标签、附件 ID 和 SHA-256，避免重跑旧任务导致更新回退。

若带签名清单的 Release 已发布，回读时中断，可在同一次运行中重跑失败的发布任务。只有最新清单仍属于该标签、清单摘要与签名任务一致时，才会复用已有发布。工作流重新核对提交、发布类型、附件状态和全部摘要，不重复创建或覆盖 Release。已有更新版本或内容不一致时停止。

Pages 任务从已核验的 Release 下载清单，校验摘要、部署并回读公开地址。如果准备站点、上传或部署时失败，排除原因后仅重跑最新版本的 Pages 任务。它会重新读取原附件，保留已发布的标签、DMG 和签名清单。

已配置公钥的隔离构建可按下列方式检查。第二条命令使用临时随机密钥运行签名正反例，无需发布私钥。

```sh
bash scripts/build.sh dist/updates/SQLPier.app --updates
python3 tests/sparkle_updates.py --signed
```

构建前将公钥放入环境变量 `SQLPIER_SPARKLE_PUBLIC_KEY`。默认构建、单独使用 `--local` 和 `--ui-tests` 均不嵌入 Sparkle。发行构建使用 `--updates` 时必须提供公钥。用户首次手动安装带「检查更新…」菜单的发行版后，可在通用设置中关闭自动检查或接收测试版。安装需用户确认，退出时继续检查运行中的查询、未提交事务和未保存修改。升级不会重启独立的 `sqlpier serve`，有兼容性提示时按 MCP 设置页的指引重连。

发布后对照更新日志逐语言核对 Release 正文和公网 `appcast.xml` 的最新条目、附件摘要及工作流的签名验证结果。旧正式版随预发布清单保留时，应保留原有说明。上传、回读或部署失败时，GitHub 上可能已存在草稿或已公开的版本；工作流不会自动撤销。先检查 Release 正文、标签指向、附件及线上清单，再决定如何处理。不要直接修改已签名清单。

## 隔离验证

在同一终端使用上一步构建的服务程序执行本地测试。数据库容器和真实连接测试的环境要求见[贡献指南](../CONTRIBUTING.md)。请勿将生产连接或钥匙串数据设为测试输入。

```sh
export SQLPIER_BIN="$app/Contents/Helpers/sqlpier"
python3 tests/integration.py --performance
"$SQLPIER_BIN" connections validate docs/connections.example.json
python3 tests/connection_library.py
python3 tests/mcp_tools.py
python3 tests/lifecycle.py --bench
```

使用 `--ui-tests` 构建的界面测试程序具有独立标识，仅供本地验证。截图、菜单快照和预览页可能包含界面数据，发布前核对归档根目录与文件清单。

构建脚本在签名前使用 `xcrun lipo -archs` 和 `xcrun vtool -show-build` 分别检查主程序和 helper。两者都必须是 arm64，目标为 macOS 13.0，链接 SDK 与选定版本一致。运行时 macOS 27 及以上使用标题栏连接标签，较早系统使用独立连接栏。两种布局的验证方法见[贡献指南](../CONTRIBUTING.md#集中界面验收)。
