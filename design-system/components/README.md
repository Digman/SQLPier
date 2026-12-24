# Native controls
Use titled, accessible NSButton actions, NSSearchField for filters and a secure input for credentials. Inactive controls retain their labels. Use one primary action per form. Destructive SQL requires a cancellable preview showing destination and complete statement. Error alerts have selectable details. Use NSScrollView for wide table data and long SQL.

## Interface type

Read the interface scale from the component tokens. Use 18 pt for pages, 14 pt for sheets and 13 pt for brief notice titles, all semibold. Use 12 pt regular for detail text and actions, and 11 pt for captions. Pair a 40 pt app icon with wrapping notice text. Preserve user-selected fonts for SQL, results and the database tree.

## Dialog actions

Use the dialog metrics in the component tokens for every sheet footer. Align groups 16 pt from the sides. Leave 8 pt between text buttons and 4 pt between compact icon controls. AppKit owns spacing inside segmented controls. Fit status text and format tools into the remaining space. Recalculate the group when an action disappears. Keep the native default button, tab order and Escape behavior.

## Workbench controls

Use an AppKit toolbar with native customization. Keep the database picker visible in icons-only mode. Place search and metadata settings on the same sidebar row and show a second line only for search counts. Connection tabs occupy the leading edge of the title bar on macOS 27 and a separate strip on earlier versions. Query tabs use a 32 pt strip with a top indicator. Result tabs use a 30 pt strip with a bottom indicator. Both use a neutral blue-gray background. The 18 pt toolbar templates share a single stroke scale. The Run symbol uses the teal accent. The default action and icon variants have no permanent bezel. Keep a 28 pt hit area with visible hover, pressed, focus and disabled states. Use the standard selection and keyboard actions for table rows, outlines and native text fields. The line gutter stays in sync with text layout, outside the editable string. Results and Table Data share column headings, a numbered gutter, row selection, a 35 pt control strip and the field viewer. Show page navigation only when another page is reachable. The system contrast setting takes precedence over custom selection colors.

## Table editing

Use one 31 pt action strip below both editable tables. Group the pencil, insert, duplicate and delete controls at the leading edge. Keep the status beside them and the SQL, Revert and Save actions on the trailing side. Use the result font in data and structure cells. Center the text on the row and preserve numeric alignment. Highlight staged values in the positive color with a heavier weight. Show the pending state in words as well. Double-clicking the space below the data starts a new row. Show the extra row and its gutter plus sign only while drafting an insert or duplicate. Exclude the draft from record counts and copy selection.

### Row selection and focus

Use the active background for selected table rows with standard text colors. Reserve selectedRow for a rectangular range. Draw an editing cell in surface with one 1.5 pt accent line along the bottom. Apply this cue on focus to data, structure, column design and index prefix inputs. Keep native text selection and input method behavior. In Increase Contrast mode use system row selection and a 3 pt line. Keep the normal focus rings on controls outside the grid.

### Table headers

A sorted column shows an arrow followed by its priority. Reserve space at the trailing edge and truncate the title first. Provide the column name, direction and priority to assistive technologies. Include the ⌘-click gesture in the tooltip and sorting actions in the context menu.

## Database fields

The outline and the value inspector share 18 vector paths, cached separately at two sizes. Use a 14 pt canvas. Center an 8 pt optical box with 1 pt round strokes for sidebar fields and a 10 pt box with 1.15 pt strokes in inspectors. Keep text as a drawn T in every locale. Show a key in the number color for primary keys. On emphasized rows use the system selection foreground for the symbol, name and type, then restore each color on reuse.
