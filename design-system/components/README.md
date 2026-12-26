# Native controls
Use titled, accessible NSButton actions, NSSearchField for filters and a secure input for credentials. Inactive controls retain their labels. Use one primary action per form. Destructive SQL requires a cancellable preview showing destination and complete statement. Error alerts have selectable details. Use NSScrollView for wide table data and long SQL.

## Tool windows and menus

Use a native title bar for movable tools. Designers, comparisons, the query builder and the field viewer support resizing. Keep short forms such as database creation and table copy at their fitting size. Show the destination with the tool and keep the originating tab alive. Route the close button and keyboard dismissal through the same cancel action. Disable repeat submission while a write is pending. Keep edits available after a validation error.

Mark visible panes with native menu checkmarks. Read the active window and tab on validation. Appearance and density share the settings values. Mark only the selected appearance, toolbar style and result display mode in each group.

## Interface type

Read the interface scale from the component tokens. Use 18 pt for pages, 14 pt for sheets and 13 pt for brief notice titles, all semibold. Use 12 pt regular for detail text and actions, and 11 pt for captions. Pair a 40 pt app icon with wrapping notice text. Preserve user-selected fonts for SQL, results and the database tree.

## Dialog actions

Use the dialog metrics in the component tokens for every sheet footer. Align groups 16 pt from the sides. Leave 8 pt between text buttons and 4 pt between compact icon controls. AppKit owns spacing inside segmented controls. Fit status text and format tools into the remaining space. Recalculate the group when an action disappears. Keep the native default button, tab order and Escape behavior.

## Contextual actions

Use a menu for choosing an existing target. Skip the menu when a split has one possible peer. Rename an existing item in its label with Return to accept and Escape to cancel. Keep line navigation in the editor. Use a document sheet for a new database or a table copy. The action label must describe the outcome. Create submits exactly one database request. Open Draft opens the editor. Disable conflicting controls during delivery and preserve user input on a failure.

Use the same 16 pt leading edge for the heading or symbol, form, and footer. Use a 14 pt heading, 12 pt supporting text and an 8 pt gap between rows. Reserve an inline area for progress or error text in asynchronous forms. Keep a readable fallback when server defaults cannot be loaded.

## Workbench controls

Use an AppKit toolbar with native customization. Keep the database picker visible in icons-only mode. Place search and metadata settings on the same sidebar row and show a second line only for search counts. Connection tabs occupy the leading edge of the title bar on macOS 27 and a separate strip on earlier versions. Query tabs use a 32 pt strip with a top indicator. Result tabs use a 30 pt strip with a bottom indicator. Both use a neutral blue-gray background. The 18 pt toolbar templates share a single stroke scale. The Run symbol uses the teal accent. The default action and icon variants have no permanent bezel. Keep a 28 pt hit area with visible hover, pressed, focus and disabled states. Use the standard selection and keyboard actions for table rows, outlines and native text fields. The line gutter stays in sync with text layout, outside the editable string. Results and Table Data share column headings, a numbered gutter, row selection, a 35 pt control strip and the field viewer. Show page navigation only when another page is reachable. The system contrast setting takes precedence over custom selection colors.

### 工作台图标按钮

- 主工具栏（含自定义项目）使用 18 pt 模板，主描边 1.38 pt，端点和转角为圆角。校准同排图形的可见轮廓和中心，不用系统符号的字号代替画布尺寸。
- 对象搜索框旁的新建表和加载选项用 16 pt 图标、28 × 28 pt 点击区。静止时用字段文字色 `muted` 的 80% 不透明度，悬停、按下或增强对比度时恢复 `glyph`，保留通用按下与禁用反馈。
- 表数据、信息、结构、查询结果等局部操作栏使用 14 pt 图标，翻页箭头为 12 pt。主操作和局部操作的点击区均为 28 × 28 pt。标签关闭、行内标记和嵌入式查找控件按所在容器的紧凑规格布局。
- 普通图标使用 `glyph`，选中使用 `accent`；执行、停止等保留语义色。无常驻边框，悬停和按下共用背景，按下图标不透明度 65%，禁用为 38%（增强对比度时 60%），保留键盘焦点环。
- 工具栏显示短标题，不附省略号。自定义面板、辅助功能和悬停提示保留完整操作名，快捷键随设置更新。标题不作为命令或布局标识。

## Table editing

Use one 31 pt action strip below both editable tables. Group the pencil, insert, duplicate and delete controls at the leading edge. Keep the status beside them and the SQL, Revert and Save actions on the trailing side. Use the result font in data and structure cells. Center the text on the row and preserve numeric alignment. Highlight staged values in the positive color with a heavier weight. Show the pending state in words as well. Double-clicking the space below the data starts a new row. Show the extra row and its gutter plus sign only while drafting an insert or duplicate. Exclude the draft from record counts and copy selection.

### Row selection and focus

Use the active background for selected table rows with standard text colors. Reserve selectedRow for a rectangular range. Draw an editing cell in surface with one 1.5 pt accent line along the bottom. Apply this cue on focus to data, structure, column design and index prefix inputs. Keep native text selection and input method behavior. In Increase Contrast mode use system row selection and a 3 pt line. Keep the normal focus rings on controls outside the grid.

### Table headers

A sorted column shows an arrow followed by its priority. Reserve space at the trailing edge and truncate the title first. Provide the column name, direction and priority to assistive technologies. Include the ⌘-click gesture in the tooltip and sorting actions in the context menu.

## Schema design

Keep the table comment on the Columns page and column comments in the grid. The sidebar table-plus action opens the designer for its own database. Use native text and combo cells with the standard inline focus cue. Keep length, default and comment within reach before optional encoding and storage attributes. Tab navigates editable text cells, never toggles a flag and never submits DDL. Reordering changes the draft. The resizable SQL preview shows the pending statement, not the original DDL. Disable saving and copying invalid or pending previews.

## Database fields

The outline and the value inspector share 18 vector paths, cached separately at two sizes. Use a 14 pt canvas. Center an 8 pt optical box with 1 pt round strokes for sidebar fields and a 10 pt box with 1.15 pt strokes in inspectors. Keep text as a drawn T in every locale. Show a key in the number color for primary keys. On emphasized rows use the system selection foreground for the symbol, name and type, then restore each color on reuse.
