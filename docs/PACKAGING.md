# 从源码构建与打包 SQLPier

## 校验下载

从 [GitHub Releases](https://github.com/Digman/SQLPier/releases) 下载同一版本的 ZIP 或 DMG 和对应的 SHA-256 文件，将两个文件放在同一目录。在该目录打开终端，将下方的 `VERSION` 替换为下载文件中的版本号，预发布版本需包含后缀。

```sh
shasum -a 256 -c SQLPier-VERSION-macOS-arm64.zip.sha256
```

结果为 `OK` 时，解压 ZIP 或打开 DMG 并将其中的 `SQLPier.app` 拖入「应用程序」。校验失败时请停止安装，核对版本和下载来源。校验和用于检查文件完整性。测试版使用临时签名，尚无 Developer ID 签名和 Apple 公证，macOS 可能阻止启动。

## 交付边界

测试版面向 Apple 芯片 Mac，最低系统为 macOS 13。ZIP 内只有一个与压缩包同名的目录，包含 `SQLPier.app`、[项目许可证](../LICENSE)与[第三方声明](../THIRD_PARTY_NOTICES.txt)。重新分发时请保留两份声明。升级依赖后须对照[依赖清单](DEPENDENCIES.md)更新内容。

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

## 构建和归档

使用 Xcode、Rust 和 Python 3.9 或更高版本，在项目根目录操作。工具链和测试依赖见[贡献指南](../CONTRIBUTING.md)。每个构建任务使用独立的空输出目录。已验证本次应用时可直接从归档步骤开始。应用、后台和 MCP 统一使用 `Cargo.toml` 的 `package.version`，macOS 构建号取自 `package.metadata.sqlpier.build`。发版时同步检查 `Cargo.lock` 中的本包版本。以下以当前构建的 `beta.1` 预发布包为例。

```sh
set -eu
python3 tests/release_package.py
bash scripts/build.sh dist/SQLPier.app
python3 scripts/package_release.py dist/SQLPier.app --prerelease beta.1
version=$(plutil -extract CFBundleShortVersionString raw -o - dist/SQLPier.app/Contents/Info.plist)
name="SQLPier-$version-beta.1-macOS-arm64"
(cd dist && shasum -a 256 -c "$name.zip.sha256")
mkdir -p target
verify=$(mktemp -d "$PWD/target/verify-release.XXXXXXXX")
ditto -x -k "dist/$name.zip" "$verify"
app="$verify/$name/SQLPier.app"
codesign --verify --deep --strict "$app"
python3 scripts/check_package.py "$app"
```

归档脚本读取应用版本，核对两个可执行文件的架构和签名，解压并逐文件比对，最后在 `dist` 下写入 ZIP 和 SHA-256 文件。使用 `--output` 可指定其他目录。脚本拒绝覆盖同名文件。中途终止时请改用空目录重新归档，确认两个文件都存在且校验通过后再分发。

[macOS build](../.github/workflows/macos.yml) 仅在 GitHub Actions 中手动触发。它在独立目录构建，校验通过后保留这两个文件七天。工作流只有读取仓库内容的权限，不会创建标签或发布版本。

## 生成磁盘映像

用相同的发行应用生成只读 DMG。使用 `--tag` 时，输入的版本必须与应用的 `CFBundleShortVersionString` 相符。它只核对版本和命名，不会创建或推送 Git 标签，不能同时传 `--prerelease`。

```sh
version=$(plutil -extract CFBundleShortVersionString raw -o - dist/SQLPier.app/Contents/Info.plist)
python3 scripts/package_release.py dist/SQLPier.app --format dmg --tag "v$version-beta.1"
(cd dist && shasum -a 256 -c "SQLPier-$version-beta.1-macOS-arm64.dmg.sha256")
```

映像根目录包括应用、许可证、第三方声明和指向 `/Applications` 的快捷方式。打包时使用独立挂载点，校验映像、只读挂载并逐文件回读，确认签名、版本和快捷方式后卸载。遇到挂载或卸载错误时先检查 `hdiutil info`，不要对仍挂载的路径执行目录清理。

普通提交和版本标签目前均不会自动创建 GitHub Release。发布者可在干净工作区对同一修订版完成构建与隔离验证，再将版本相同的归档和校验文件作为同一发布版本的附件。预发布版本应保留后缀。对外发布前单独检查签名、分发许可和公证状态。

## 隔离验证

在同一终端使用上一步解压的服务程序执行本地测试。数据库容器和真实连接测试的环境要求见[贡献指南](../CONTRIBUTING.md)。请勿将生产连接或钥匙串数据设为测试输入。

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
