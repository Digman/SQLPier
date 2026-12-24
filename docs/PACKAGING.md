# 从源码构建与打包 SQLPier

## 交付边界

`scripts/build.sh` 在本机生成临时签名的应用包。源码仓库保留测试、设计素材和首页截图。构建输出、私人连接和调试数据留在本地。应用 ZIP 只包含 `SQLPier.app/` 目录。本地验证环境为 Apple Silicon。

源码包含 [MIT 许可证](../LICENSE)和[第三方声明](../THIRD_PARTY_NOTICES.txt)。当前本地测试 ZIP 只包含应用。公开分发时请随附项目的版权和许可声明，并对照[依赖清单](DEPENDENCIES.md)核实实际构建需要保留的第三方声明。开发者签名和公证仍待完成。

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

使用 Xcode、Rust 和 Python 3，在项目根目录操作。工具链和测试依赖见[贡献指南](../CONTRIBUTING.md)。以下示例假设输出路径空闲。已有构建时，请选择新路径或直接复用已核验的应用包，从归档步骤开始。

```sh
set -eu
app=dist/SQLPier.app
archive=dist/SQLPier-$(uname -m).zip
verify=target/verify-release
bash scripts/build.sh "$app"
python3 scripts/check_package.py "$app"

# 归档并回读
test ! -e "$archive" && test ! -L "$archive" || exit 1
test ! -e "$verify" && test ! -L "$verify" || exit 1
ditto -c -k --norsrc --keepParent "$app" "$archive"
ditto -x -k "$archive" "$verify"
diff -rq "$app" "$verify/SQLPier.app"
codesign --verify --deep --strict "$verify/SQLPier.app"
python3 scripts/check_package.py "$verify/SQLPier.app"
shasum -a 256 "$archive"
```

## 隔离验证

使用上一步解压的服务程序执行本地测试。数据库容器和真实连接测试的环境要求见[贡献指南](../CONTRIBUTING.md)。请勿将生产连接或钥匙串数据设为测试输入。

```sh
export SQLPIER_BIN="$PWD/target/verify-release/SQLPier.app/Contents/Helpers/sqlpier"
python3 tests/integration.py --performance
"$SQLPIER_BIN" connections validate docs/connections.example.json
python3 tests/connection_library.py
python3 tests/mcp_tools.py
python3 tests/lifecycle.py --bench
```

使用 `--ui-tests` 构建的界面测试程序具有独立标识，仅供本地验证。截图、菜单快照和预览页可能包含界面数据，发布前核对归档根目录与文件清单。

构建脚本将部署目标和当前 SDK 版本分别传给链接器，然后用 `xcrun vtool -show-build` 核对结果。最低系统为 macOS 13。macOS 27 使用标题栏前置标签，旧系统使用独立的连接栏。
