# 语言包规范与翻译指南 / Language packs

SQLPier 使用独立 UTF-8 JSON 语言包。首发提供简体中文 `zh-Hans` 和英语 `en`。语言集合来自应用资源目录，不能在菜单里写死语言数量或使用中英二选一布尔值。项目源文件位于 `locales/<BCP-47>.json`，打包后位于 `SQLPier.app/Contents/Resources/locales/`。应用签名覆盖资源，新增语言在源目录完成并重新打包。切换语言在下次启动生效，不会丢弃未保存查询。

## 增加一种语言

1. 复制 `locales/en.json` 为新文件，例如 `locales/ja.json`。将 `locale` 改为 `ja`，`nativeName` 改为 `日本語`。文件名必须与 locale 完全一致。
2. 只翻译 `strings` 的值。保留稳定键名、命名占位符、快捷键和 SQL 术语。应用内使用指南随 `guide.*` 词条翻译。无需修改 Swift、Rust、语言菜单或打包脚本。
3. 运行 `python3 scripts/check_locales.py --self-test`。发布包必须完整，拒绝重复 JSON 键、空文案、缺失或额外键、丢失和重复占位符、错误的文件名及无效语言标签。
4. 运行 `bash scripts/build.sh` 重新打包，打开 SQLPier → Language，选择新增语言后重启。用实际窗口检查长文本、组合字符、截断、菜单和键盘焦点。RTL 语言还要单独验收布局镜像。没有对应翻译时不要发布该语言。
5. 增加新界面文案时，使用稳定的语义标识，例如 `result.summary`。同时更新全部语言文件，调用 `L("result.summary", ["rows": "100", "affected": "0", "ms": "12"])`。翻译支持调整变量顺序，不能添加或删除变量。复数变化复杂时增加专用词条，当前不声称提供完整 ICU 语法。

### 文件节选

```json
{
  "locale": "ja",
  "nativeName": "日本語",
  "strings": {
    "result.summary": "{rows} 行 · 影響 {affected} 行 · {ms} ms"
  }
}
```

### 加载、降级与边界

- 语言选择优先级依次为测试环境覆盖、用户偏好、系统语言、英文。依次匹配完整标签、语言与文字、基础语言。简体中文可匹配 zh-CN 与 zh-SG，其他中文变体在没有对应包时使用简体包。
- 资源文件按文件名自动发现，语言菜单使用 nativeName。无效包忽略，当前语言缺词回退到英文，英文仍缺时显示键名供定位。语言包只描述界面文本，不加载脚本、网址和动态可执行组件。
- 服务端操作名、MCP 工具与参数名、引擎名、SQL、表名、数据和用户输入不翻译。用户界面的 SQLPier 自有错误用稳定键，数据库原始错误保留原样。系统文件面板和输入法按 macOS 系统语言显示。
- 资源文件随应用分发，禁止运行时修改应用包。语言包不能包含用户名、主机、数据库凭据或业务记录。

## Translator quick start

Copy `locales/en.json` to `locales/<locale>.json`. Use the locale tag for the file name and the locale field. Set nativeName to the language's own name. Translate the string values, keeping stable keys and named placeholders intact. Translate the in-app guide under the guide.* keys. Run `python3 scripts/check_locales.py --self-test`, then `bash scripts/build.sh`. Select the new language in the app menu and relaunch. No changes to menu code or build logic are required. Test long strings, shortcuts, input methods and bidirectional layout where applicable.

## 原生资源 / Native bundles

打包脚本从同一份 JSON 自动生成每个语言的 .lproj/Localizable.strings 和 InfoPlist.strings，并填充 CFBundleLocalizations。界面按语言包选择，系统语言匹配通过同一套资源标识工作。生成文件无需单独编辑。构建期无需 Crowdin 账户或联网翻译。新增语言也会自动生成对应的原生资源。
