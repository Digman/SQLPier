# 从源码构建与打包 SQLPier

## 校验下载

从 [GitHub Releases](https://github.com/Digman/SQLPier/releases) 下载同一次发布的 DMG 和对应的 `.dmg.sha256` 文件，保存在同一目录。在该目录打开终端，将下方的 `VERSION` 替换为文件名中的版本号，预发布版本需包含后缀。

```sh
shasum -a 256 -c SQLPier-VERSION-macOS-arm64.dmg.sha256
```

结果为 `OK` 时，打开 DMG，将 `SQLPier.app` 拖入「应用程序」，然后推出映像。若下载的是旧版应用 ZIP，将命令中的 `.dmg.sha256` 换为 `.zip.sha256`，校验后解压安装。校验失败时请停止安装，核对文件和下载来源。GitHub 自动提供的 `Source code` 归档用于获取源码。

SHA-256 用于核对文件完整性。同一应用重新打包后，映像的校验和也可能变化。应用和后台使用临时签名，DMG 未签名，尚无 Developer ID 签名和 Apple 公证，macOS 可能阻止启动。

## 交付边界

安装包面向 Apple 芯片 Mac，最低系统为 macOS 13。映像包含 `SQLPier.app`、指向 `/Applications` 的快捷方式、[项目许可证](../LICENSE)与[第三方声明](../THIRD_PARTY_NOTICES.txt)。重新分发时请保留两份声明。升级依赖后须对照[依赖清单](DEPENDENCIES.md)更新内容。

| 应用内文件 | 用途 |
| --- | --- |
| `Contents/MacOS/SQLPier` | AppKit 工作台 |
| `Contents/Helpers/sqlpier` | Rust 服务、CLI、MCP |
| `Contents/Info.plist` 与 `Contents/_CodeSignature/CodeResources` | 应用元数据与签名资源 |
| `Contents/Resources/AppIcon.icns` | 应用图标 |
| `Contents/Resources/StatusMark.svg` | 系统菜单栏单色图标 |
| `Contents/Resources/BrandMark.svg` | 起始页矢量标志 |
| `Contents/Resources/{primitive,semantic,component}.json` | 运行时读取的颜色和控件参数 |
| `Contents/Resources/locales/<语言>.json` | 每个语言包中的界面文案与使用指南 |
| `Contents/Resources/<语言>.lproj/{InfoPlist,Localizable}.strings` | 每个语言的原生字符串 |

应用包含 10 个固定文件，每种语言再增加 3 个文件。简体中文与英文合计 16 个文件。`scripts/check_package.py` 校验应用清单，拒绝未列入的文档、测试入口和符号链接。构建会重映射 Rust 源码路径并移除 Swift 调试信息。

## 本机自用签名

频繁重编并在同一台 Mac 上安装时，用同一张 **Apple Development** 证书签名。首次配置可用 `security find-identity -v -p codesigning` 查看有效身份。仅将所选证书的 40 位十六进制指纹单独写入 `~/.config/sqlpier/signing-identity`。目录和文件应由当前用户持有，目录建议设为 `0700`，不允许组或其他用户写入，文件权限必须为 `0600`。私钥留在钥匙串，不把证书或指纹写入仓库。

每次安装自用版都要指定 `--local`，并使用尚不存在的输出路径，例如：

```sh
bash scripts/build.sh dist/local/SQLPier.app --local
```

脚本先签名读取钥匙串的 `app.sqlpier.helper`，再签名 `app.sqlpier.desktop`，并分别核对签名身份。证书缺失、无效或签名失败时停止，不会降级到临时签名。首次从临时签名切换时，macOS 可能对已有连接逐项询问。确认是自己构建的程序后，可在系统弹窗中选择「始终允许」。更换证书或创建新凭据时可能需要再次授权。

本机签名包含开发者身份，不用于分发或公证。`--local` 构建会在签名覆盖的 `Info.plist` 中写入布尔标记 `SQLPierLocalBuild`，归档脚本会拒绝将它打包为 DMG 或 ZIP。普通构建和 `--ui-tests` 保留临时签名，CI 禁止 `--local`。用临时签名的包覆盖自用版后，可能再次出现钥匙串授权提示。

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

构建任务只读取仓库，运行测试并验证 DMG。只有标签触发的发布任务获得仓库内容写权限。它下载同一次构建的产物，复核校验和与标签指向的提交，自动生成发布说明并附上 DMG 和校验文件。发布后核对版本类型和两份附件的 SHA-256。已有发布不会被覆盖。

上传或回读失败时，GitHub 上可能已存在草稿或已公开的版本。先检查 Release 状态、标签指向和附件，再决定如何处理。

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

构建脚本将部署目标和当前 SDK 版本分别传给链接器，然后用 `xcrun vtool -show-build` 核对结果。最低系统为 macOS 13。macOS 27 使用标题栏前置标签，旧系统使用独立的连接栏。
