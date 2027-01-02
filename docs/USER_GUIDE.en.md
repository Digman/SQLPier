# SQLPier user guide

[Project home](../README.en.md) · [简体中文](USER_GUIDE.md) · [Menus and shortcuts](MENUS.md) · [CLI](CLI.md) · [Connections](CONNECTION_LIBRARY.md) · [Packaging](PACKAGING.md) · [Data and privacy](../SECURITY.md)

## Start

Launch SQLPier. If you have a source checkout, [build the app](#build) first. Start with a new MySQL or MariaDB connection, open a SQLite file, restore a workspace, or try the sample database. After choosing a SQLite file, check its name and path and click **Connect** to open it without saving a profile. On the welcome screen, use ↑ and ↓ to select an action and Return to open it. Hover over the version number to see the build number. Saved profiles appear in the main window on subsequent launches. The option to open the sample at startup is still available in Settings → General.

Choose **SQLPier → Check for Updates…** to check now. In **Settings → General → Software Update**, you can turn on automatic checks, opt in to betas and see when SQLPier last checked. If a check fails, try again later. Before installing an update, finish running queries and review open transactions and unsaved changes.

A locally signed build only announces new versions. Review the release notes and rebuild the new source with your original Apple Development identity. Replacing it with the public DMG may require new Keychain permissions. If checks are unavailable, the menu explains what is missing. To enable them, set `SQLPIER_SPARKLE_PUBLIC_KEY` to the trusted public key and build with `--local --updates`. No private update key is needed.

Double-click an empty area of the title bar to use your macOS window action. Drag that area to move the window. Click a connection tab to switch workspaces.

Choose Try the Sample Database to start with 1,250 orders. The initial query shows 100 rows. Each demo tab has its own in-memory SQLite database. Select the following statement and press ⌘R.

```sql
SELECT region, COUNT(*) AS n, ROUND(SUM(amount), 2) AS revenue
FROM orders GROUP BY region ORDER BY revenue DESC;
```

- Choose Connect to edit a MySQL or MariaDB profile or select an existing SQLite file. **Test** checks connectivity without saving. **Save** stores settings locally without testing or opening a connection. **Connect** opens the connection without saving changes. Use the arrow next to it to save and connect together. New connections allow reads and writes. Select Read only to restrict them. Choosing Production selects Read only by default. You may clear it. New connections are private until you grant MCP access separately. New profiles start with TLS off. A remote direct connection without encryption shows an inline notice in the connection form. Use direct TLS with certificate verification or an SSH alias with a trusted host and an SSH agent. Combined TLS over SSH is unavailable. Without Keychain, unlock the connection again after a service restart.
- **Refresh only the current view:** click inside Table Data, Table Structure, DDL or Info, then press ⌘R or click the circular arrow in that area. Table Data keeps the current page, filters and sort order. The current transaction still determines which changes are visible. Ordinary query results never rerun SQL on ⌘R. Resolve pending edits and uncertain outcomes first. Change or clear **Refresh Current View** in **Settings → Keyboard Shortcuts**. The main toolbar refresh button, ⌥⌘R and F5 refresh the object tree.
- In the SQL editor on a writable connection, ⌘R and ⇧⌘R execute SQL directly, including writes and batches. The grid lets you inspect a row's SQL before saving. Batch edits and deletions show the target, expected count and statement for review. Read-only connections cannot edit data.
- Double-click a group to expand or collapse it. Double-click a table or view to browse its rows. Table tools show structure, keys, references, triggers and DDL. In the editor, use ⌘R for the selection or current statement and ⇧⌘R for the script. Use ⌥⌘R to refresh the tree. Command Return, F9 and F5 still work. Switch databases via the selector to open a separate tab.
- Double-click a query result to see text, images, hex or formatted JSON. Use ⌘F to find, ⌘O to open a file and ⌘S to save the value as bytes in the field viewer. The result filter searches all cached pages in the current result set. Click a header to sort the displayed page. For multi-page results, you can also right-click and choose **Sort All Cached Rows**. Scripts may partially succeed. Check the outcome of a failed or cancelled request before trying again.
- In the field viewer, choose **… → Unicode Decode** to preview `\u6210\u529f` as “成功” in text or JSON. This view is read-only. **Copy** copies the preview; **Copy Original Value** copies the database value. Switch back to Text or JSON to resume your draft.
- Use More to open or save SQL, import rows, manage favorites or compare data. SQL files of 8 MiB or more open in the script runner. Favorites and custom snippets are stored locally. Keep credentials out of both.
- Choose SQLPier → Settings (⌘,) → General → Language and relaunch to switch languages. Use View to switch appearance or show and hide panels.

## Import and edit connections

Click the eye beside the password field to show or hide what you typed. With **Keep the current password** selected, authenticate on your Mac to view a password saved in Keychain. Switching pages or leaving the window hides it again. Passwords held only in service memory cannot be displayed.

- Open **File → Import & Export Connections**. Import local favorites or use **Choose Connection File…** for an exported favorites plist or SQLPier JSON file. Filter by folder or keyword and review duplicates and skipped entries. SQLPier keeps the folder structure by default. Password transfer is optional. New connections have no MCP access by default.
- If macOS asks for access, choose the original `Favorites.plist` on this Mac. To bring over passwords, select the password transfer option when importing favorites. SQLPier checks the original local favorites before requesting Keychain access. You can skip this step and enter a password when you first connect.
- Already imported the connections? Select the password option, review the selection, then click **Sync Passwords** to fill missing passwords. Saved passwords and folder assignments stay intact. If your selection also includes new connections, the same button reads **Import & Sync**.
- When a connection matches exactly one local entry and one file entry, you can opt in to update its name, folder and metadata mode. Select the rows again after changing the action. Review the old and new names and destination folders before applying. This preserves passwords, access permissions and MCP grants. Sync missing passwords separately.
- **Export Connections…** lets you select a subset or the whole library. Treat exported hostnames, accounts and paths as private.
- Choose **Show Connections in Finder** to edit `~/Library/Application Support/SQLPier/Library/connections.json`. Omit `id` when creating entries and keep existing IDs when editing. Saving reloads the list automatically. Invalid changes leave the last valid list available. To reload the file manually, right-click an empty area of the connection list and choose **Reload Connection File**.

[Example file](connections.example.json) · [Connection format and CLI](PROTOCOL.md#connection-files)

## Workbench

Connection tabs sit above the toolbar. The toolbar defaults to icons only. Choose View → Toolbar to show labels or customize the button order. The database picker stays visible in both modes. The sidebar search field has metadata settings on its right and a scope selector in its magnifier. Search counts appear below the field as you type.

### Work tabs and editor assistance

Press Shift twice or ⇧⌘P to find commands and open tabs in this window. Search by English or Chinese name, alias, shortcut (such as `cmd+r`), tab title, connection or database. Use ↑↓ and Return to run a command or switch to an existing tab. Unavailable commands appear last; select one for a hint. Recent commands retain only the IDs invoked through the palette during this run. Disable double Shift in Settings → Shortcuts. Use ⌘P to find other database objects.

Queries, table browsers, designers, object definitions, the query builder, relationships, comparisons, file transfers and server reports open as work tabs. Drag to reorder. Right-click a tab to pin it or move a supported page to a window. ⇧⌘T restores the most recent recoverable tab. Workspace files store queries and recoverable SQL drafts. Review warnings for incomplete forms. Opening a workspace creates fresh sessions without replaying SQL or restoring previous results or transactions.

Workspace files include a destination fingerprint and an environment label. Renaming, changing metadata preferences or updating a password preserves the destination. Review changed addresses and environments before opening. If a connection is missing, locked or out of scope, choose a compatible unlocked connection for that workspace. All choices are checked together. Table tabs stay paused until opened. The original file is untouched. Save older workspaces again to include their destination fingerprints.

- Type two characters and pause for 200 ms, or press ⌘J for manual completion. Try `o.` after `FROM orders AS o`. Automatic mode can request missing fields for that table. Refresh first if a manual connection has no directory.
- With Prioritize by SQL context enabled, `SELECT * fro` favors `FROM`. In MySQL, `SELECT gro` favors `GROUP_CONCAT`, while `gro` after a table favors `GROUP BY`. Select with the arrows, accept with Tab or Return by default, and dismiss with Escape. After `ORDER B`, completion inserts only `BY`.
- In Settings → SQL Editor → Completion and typing, choose Tab only to let Return start a new line instead of accepting a suggestion. Turn on Keep indentation on Return to carry over leading spaces and tabs before the caret in SQL code. Neither setting changes the Run shortcuts.
- Adjust SQL line spacing in Settings → Fonts (0–12 pt, default 2 pt). In Settings → SQL Editor, toggle line numbers, current line highlighting and wrapping independently. Turn wrapping off to scroll horizontally. Tab display width uses the system default or 2, 4 or 8 spaces. Display options never rewrite SQL. Indent with controls what pressing Tab inserts.
- Press ⌘J to request fields from up to four sources. Type `alias.` for explicitly named outputs of a CTE or derived table; unknown `*` columns are not inferred. After `JOIN … ON ` between two tables in the same database, press ⌘J for conditions based on declared foreign keys. Check the relationship before accepting. Completion inserts text without executing the editor SQL.
- Function tips follow the current argument. Automatic suggestions pause during input method composition, pasting and comments. Settings → SQL Editor controls the delay, minimum characters, case, fuzzy matching and pair insertion.
- Use the editor assistance menu under Edit for folding and snippets. Folding affects display only. Run, save and copy operate on the underlying text. A snippet such as `SELECT ${selection} FROM ${cursor}` inserts the selected text in the column list and places the caret at the table name.
- In the object browser, select a database, table, view, column, index or stored object and press ⌘C or choose **Copy Name**. Selecting `orders` copies just `orders`. Use **Copy Qualified Name** on a table to include its database. In the search box, editor or result grid, ⌘C copies the selection in the focused control.

**Manage SQL snippets**

Right-click in the editor and choose **SQL Assistance → Insert SQL Snippet → Manage SQL Snippets…**. You can also start from **Edit**. Search by name, trigger or SQL, or browse by category. The 80 built-in snippets cover 12 categories, including queries, data changes, window functions, transactions and JSON. The insertion menu and completion list filter snippets by database and known server version.

- Choose **Duplicate** on a built-in snippet to customize a copy, or **New Snippet** to start from scratch. Select an entry under **My Snippets** to edit it directly. Enter a trigger, dialect and SQL, then click **Save** or press ⌘S. The name is optional.
- Triggers are case-insensitive and unique. Use up to 32 ASCII letters, digits or underscores, starting with a letter or underscore. You can keep up to 64 personal snippets with 32 KiB of SQL each. Snippets are saved locally. Keep credentials out of them.
- Click **Delete**, then **Save** to remove a snippet. **Cancel** discards the pending edit or deletion and keeps the library open.
- Select a table name in the editor and insert `selwhere` to fill in FROM and place the caret after WHERE. You can also select an available snippet in the library and press ⌘Return. Insertion never runs SQL. Review sample column names and replace any `?` placeholders before running a statement.

A spinner replaces the tab icon on slower queries and Table Data reads. Click Stop once. You may need to wait for a job ID or for the database to respond. If the query finishes first, its results are kept. If the outcome is unknown, check the query status rather than resubmitting SQL. Stopping is not a rollback. Verify any writes that may have run.

Paging through regular or filtered results reads only the cache. Rows and page numbers stay in place until the next page is ready. Editing and copying are temporarily unavailable. Stop cancels only that page read. Stopping a Table Data read does not cancel an editor query.

Use the view selector above the result grid to switch between grid and text. The More menu at the right of the results bar includes copy, inspect, export, and row actions. Click row numbers to toggle a selection on the current page. If a connection drops, the tab keeps the SQL and available cached results. Reconnect checks connectivity and opens a new editor with a copy of the SQL. It never replays the statement or transfers a transaction.

Select a view, trigger, procedure, function or event to inspect its definition. F6 opens an edit draft where supported. Check privileges and dependencies before recreating objects. Drafts do not execute automatically.

- Press ⌘P to search visible databases and the current database’s loaded tables and views. ⌥⌘P searches databases only. Use the magnifier to switch scope. Return or a double-click opens the target and keeps your previous tab. In Manual mode, refresh to load missing names.
- In Settings → Fonts, search installed fonts and adjust the size for the SQL editor, result grids and browser separately. Changes apply to open windows. Reset restores the defaults.
- Use ⌘1 through ⌘8 to select a connection and ⌘9 for the last one. Hold Option as well to navigate the output sections. ⌃⌘B, ⌃⌘E and ⌃⌘R focus the browser, editor and output.

Use Database → Table Relationships or right-click a table and choose Table tools → Table Relationships to browse declared foreign keys within the current database. Click a related table to refocus the diagram and choose Table Structure for details. A dot marks unsaved SQL. Open a base table from the browser to edit data. Ordinary query results are snapshots.

Use **Connect** to try edited settings without saving, or **Save** to keep them. Double-clicking the list does not apply pending changes. Cancelling during the connection test prevents the profile update.

⌘N always opens a new window. The first window opens in the center of the usable screen area. SQLPier remembers its position and size for the next launch. Additional windows open slightly below and to the right of the active window on the same display.

⇧⌘K starts a new MySQL or MariaDB connection in the current folder, just like the **+** button. Use Tab and Shift-Tab to move between fields. When the connection list is already open, ⌘K focuses its search field. With an active connection, ⇧⌘N starts another session using the same settings.

Choose a saved connection with ⌘K to edit it. Create nested folders, search by folder or drag a profile into a folder. Removing a folder moves its contents up one level. ⌘D creates a copy in the same folder without credentials or MCP access. Save the copy offline and unlock it when connecting. A copied SQLite profile points to the same file. Right-click a saved connection or open the … menu to test it, duplicate it or choose **Delete Connection…**. Close its workspaces first. Confirming removes the local settings and saved credentials while keeping server data and SQLite files. You can change a name, metadata mode or environment label in place. Sessions, transactions and MCP permissions stay intact.

Connection icons and the environment name in the status bar use gray for Local, blue for Development, green for Testing, purple for Staging and orange for Production. Hover over a list item to check its environment and endpoint. The status light indicates connection or query state, not the environment. Only Production gets a persistent warning on the work tab bar. Split views show both connection names. Hover over a connection tab to check the endpoint. Closing a connection closes its idle query tabs together. If a tool or task is holding it open, follow the prompt before trying again.

**Save** updates your local favorite without testing or connecting. Other windows can keep their drafts and transactions open. A new remote profile with an empty password and Keychain off is saved locked. Changes to just the name, metadata mode or environment label appear in workspaces using the same version and do not change access.

**Quick Connect**: click **Connect** or press Return after entering new details or changing a saved profile. The new workspace is independent of the original profile, drafts and transactions. Quick Connect never saves a password, even with Keychain selected. Changing the authentication endpoint or switching from read-only to writable requires entering the password again. Unchanged profiles open normally.

A **Quick** connection supports queries, edits and transactions. To keep its settings, right-click the connection tab, choose **Save as Connection…**, review the settings and click **Save**. This creates a separate profile without copying the password or MCP permissions. Closing the last workspace releases the quick connection. Its queries are excluded from local history and workspace files. Save SQL separately to keep it.

Choose **Save & connect** from the arrow beside **Connect** to open a new workspace. After a change to the host, default database, SQLite file, credentials or access, existing workspaces show **Settings updated**. New queries, metadata refreshes and duplicates (⇧⌘N) in those workspaces still use the original target and access. **Making a favorite read-only does not make existing writable workspaces read-only.** Open the favorite again to use the new settings. Connection changes revoke MCP access. Turn on **Allow access** again in Settings if needed.

To switch one workspace, right-click its connection tab, choose **Reconnect** and review the target and access. Finish its queries, resolve transactions and grid edits, and close related tools first. Reconnecting to the same target keeps SQL and selections, clears old results and pauses table pages. For a different target, save modified SQL first. The replacement opens a blank query. Canceling or failing to connect leaves the old workspace intact. Other workspaces are unaffected and SQL is never replayed.

For MySQL, leave the database field blank to list all accessible databases, enter a single database to show just that database or separate names with semicolons. This setting controls the object browser. Auto is the default. It loads columns on demand in large databases and preloads column names for completion in MySQL or MariaDB databases with up to 64 objects. Manual waits until you click Refresh.

You can search on the first connection. Partial matches update as names arrive. A pending search can still find more objects. In Auto mode, enter the full name and press Return to look up one table or view before the first batch arrives. Pausing after three or more characters also triggers an exact lookup. The browser treats `%` and `_` literally.

On subsequent connections, SQLPier verifies the server, account and database privileges before showing a local snapshot. It checks names in the background. The snapshot stores object names, types and information identifying the connection and database. Accounts without a confirmed database-wide read grant use a live scan. Click Refresh or press ⌥⌘R to recheck all types.

Right-click a table and choose **Indexes**, or press ⇧⌘I or F7. Search for fields and select several at once. Reorder them with drag and drop or arrows. Set MySQL prefix lengths where required. Review the index SQL. On a writable connection, ⌘↩ saves and executes the change immediately. In Table Designer, paste tab-separated or newline-separated names, move and duplicate rows, and edit lengths inline. Query Builder can select all matching columns and add or remove filter rows.

Select a table and press ⌥⌘I for columns, indexes, references, triggers and DDL. Press ⌥⌘C to copy its original CREATE statement. Right-click a table and use Generate SQL → Query Builder or Search Table Data to generate editable SQL. Table Designer handles multiple columns, keys, required values and defaults. MySQL and MariaDB comments and text defaults can contain backslashes. The designer checks the execution connection’s encoding and escape mode before applying these literals. Copied SQL uses standard backslash escapes. Check the destination SQL mode before running it elsewhere. Review the original DDL manually if its escape rules are ambiguous. SQLite type changes still require a rebuild. Compare Table Structures aligns columns, indexes, foreign keys and triggers from two tables in the same database or across workspaces. Search, filter, swap sides and copy the visible changes or either CREATE statement. Right-click results to inspect, copy with headers, generate SQL or export.

In Settings → Shortcuts, choose a command and record the new shortcut. Escape cancels. Customize a command to replace its legacy function key as well. Reset individual commands or all shortcuts. Hover over a command or button to see its current binding and any active alternatives. Reassigning a command refreshes the hints immediately. Completion defaults to ⌘J even when automatic suggestions are off. The input source may reserve ⌃Space.

### Results and Table Data

Hover over the row count next to the table name to see its precision, measurement time and current action. Click an estimate for an exact count or an exact count to refresh it. Click during an exact count to cancel, or after a failure to retry. If no total is available, an ellipsis indicates a pending count and a dash means only a lower bound is known. In the sidebar, right-click the table or view to count or cancel.

Open **Settings → Results → Table row counts**. For automatically loaded data, **Smart** shows the available count or an estimate first and runs `COUNT(*)` in the background on MySQL and MariaDB base tables with less than 5 MiB of data. **Always count exactly** includes larger tables and SQLite base tables. In manual mode, click the count to start or cancel. Use manual counts for views, filters and open transactions. Automatic counts use a separate read-only connection. A manual count during a transaction uses that tab’s session and can see its uncommitted changes.

Turn on **Show IP location on hover** in **Settings → Results** (off by default). If no valid local copy is available, confirm the download of the ip2region IPv4 and IPv6 files from GitHub (about 46.2 MiB). You can cancel or turn the switch on again to retry. Turning it off keeps the files for offline reuse.

Open **Settings → Results → Offline IP Database → Manage…** to see the version, size and local update time, or show the file in Finder. **Check for Updates** reads the official file list. If the data changed, review the version and size and click **Update Now**. Choose **Download Database** if not installed. You can cancel until saving starts. Failed or incompatible updates leave the previous database intact. Updates take effect without restarting and do not enable a disabled hover setting. There are no scheduled checks.

Hover over an IP in Results or Table Data to see the approximate region and provider where available. Private and loopback addresses show their address class. Explicit IP columns such as `login_ip` and `client_ip` also support unsigned decimal IPv4 values. These are not device locations. Hovering uses no network connection and does not change raw values, copying, sorting or exports.

Results shows the first page and the number of rows received while the query runs, then the final count. Use the results bar or **… → Rows per page** to choose 100, 250 (default), 500 or 1,000 rows. Paging, resizing, filtering and sorting cached rows do not repeat the SQL. Resizing keeps the selected record in view when possible. Wide results show a smaller page limit; the remaining rows are on subsequent pages. Click a header or right-click and choose **Sort This Page** to reorder just the rows on screen. For multi-page results, **Sort All Cached Rows** sets the order across pages. Sorting the current page again keeps the same page and rows. Moving to another page restores the cache-wide order. **Restore Original Order** clears both sorts. Copying or exporting all cached rows preserves the original query order.

**Info** is a read-only overview of the selected object. Columns and indexes start expanded. Select a column to highlight matching indexes. Each composite index has one row with its columns in key order, including prefix lengths and descending parts. Right-click to copy names, column lists or verified definitions. Expand foreign keys or DDL to load them. Copying a definition also loads DDL if needed. Recently viewed definitions can be reused in memory for about 60 seconds on the same connection. There is no background polling. After an external change, press ⌘R in Info or click its circular arrow to reload immediately. Open **Table Structure** to edit.

Views show columns and DDL only. MySQL and MariaDB also provide table and column comments. An SQLite `INTEGER PRIMARY KEY` may have no separate index. A failure in one section does not hide other loaded sections.

Table Data follows the object browser. The database filters and sorts the rows before returning a page of 100, 250 or 500 rows. Returning to Table Data reuses the last page. Refresh reads it again.

- Click a Table Data header to cycle through ascending, descending and unsorted. Clicking a new column replaces the previous sort.
- ⌘-click or Shift-click additional columns to extend the sort. Arrows indicate direction and numbers show priority. Adding a sixth column replaces the fifth.
- Changing the sort returns to page one and keeps your filters. Paging, refreshing and saving preserve the order. Changing tables resets it. Save or revert pending edits before sorting. For a consistent tie-breaker, add the primary key last. Pages can still reflect changes made between reads.

In Table Data, type a search term and press Return to filter the entire table or view. Open the filter panel to match all or any of several conditions, or right-click a cell to filter by its value. Filtering by a SQLite numeric cell preserves its numeric type. Values typed into a new condition are text. Cancelling the panel keeps the search text you had before you opened it. The search term and the group of conditions must both match. Click the × on the match count to clear all filters and return to the first page. Searching every column can be slow on a large table. Prefer equality or range conditions on indexed columns.

Click the row range to jump. Adjacent pages use a stable row boundary when available and an offset otherwise. The current grid stays visible while new rows arrive. Copying is paused while switching pages, but you can still copy visible values during a refresh or sort. Drag columns to reorder them. Use the header menu to hide columns, move a column to the front or restore the layout.

Choose Inspect field from the context menu to browse the original value and adjacent columns. Find on This Page searches the current page. The Results filter searches the cached result set. Single-page tables omit redundant paging controls. Both grids use the same row height, grid lines and alternating backgrounds. Click row numbers to toggle individual rows or click the top-left corner to select the page's records.

### Edit table rows

Double-click a table in the sidebar to edit it under Table Data. **Open Table in a Separate Tab** keeps that table in its own tab. You can page past row 1,000. The tab starts unpinned.

In that tab, open **…** or right-click the tab and choose **Run New Query (Up to 1,000 Rows, No Filters or Sorting)**. A new SQL tab immediately runs `SELECT * FROM <table or view> LIMIT 1000;` from the beginning, without the table page’s filters, sort order or offset.

1. Double-click a cell, select it and click the pencil, or press Return or F2. Type directly into short fields. For long text, JSON and binary values, use the field editor and click Apply to Row.
2. Use Tab and Shift-Tab to move between fields. Escape cancels the current cell. Changed values are highlighted. Revert discards the whole draft. SQL shows the statement.
3. **Change rows, click below the last row, press ⌘S or click Save to write the current row.** Clicking below the last row cancels an untouched new row. In a manual transaction, issue COMMIT or ROLLBACK separately. A failed save keeps the draft and stops automatic retries. Use the status check to recover a missing receipt.
4. Double-click below the last record or anywhere in an empty table body to add a row. If the table fills the window, use ＋ in the footer or right-click a record and choose Row actions → Insert row. Duplicate row starts a copy. The context menu offers NULL, empty text and empty bytes where supported. Omitted columns use database defaults. Review the SQL before deleting 1 to 100 selected rows.

The footer shows edit availability. Updates and deletions require a writable base table, typed original values and verified columns. SQLPier uses the primary key first. If there is none, it can use a complete unique index on non-null columns, including a composite key. Partial, prefix, expression and nullable indexes cannot identify a row reliably. You can still insert rows without a reliable key. Views, read-only connections and generated fields remain read-only. SQLPier keeps arbitrary query results separate and does not infer a write target from your SQL.

### Copying, filtering and profiling

Select data in the grid and press Shift twice to search for `md`, or use Edit. Both copy commands can be assigned shortcuts in Settings.

- **Copy as Markdown Table** keeps selected columns. Use row numbers to copy complete rows. Table Data copies selected rows in the current column order.
- **Copy Query Report as Markdown…** is also available by right-clicking a query result. It includes the result set number, original row count, selection dimensions, execution time for the batch and any truncation warning. It never reruns SQL. The database name at execution, the entire SQL batch and a captured estimated plan are opt-in. Table Data has no query report. The entire report is limited to 16 MiB. Check for sensitive values before sharing.

- Right-click Table Data or Info for refresh, a separate table tab, structure and definition commands. Use ⌘F and ⌘G inside a preview to find matching rows.
- In Results, Shift-click a rectangle or click row numbers for noncontiguous rows. ⌘C copies the selection, ⇧⌘C includes headers, and ⌃⌘C copies all columns of the selected rows. Right-clicking a selected row preserves the selection. Choose **Copy as Markdown Table** directly, or open **More Copy Options** to copy the visible page. **Copy All Results** includes all cached pages in their original order. It requires an untruncated result and supports up to 16 MiB.
- Right-click a value to filter a column across cached pages. Search and filters work together. Editing a condition returns to the first page. With zero matches, the grid is empty and the result summary shows a match count of zero. Paging controls appear only for multiple pages. Clearing filters and restoring the original order are separate actions. Multi-page sort and search are cancellable and do not rerun SQL.
- Open Query Profiler in the Query menu or the bottom pane, enable Auto Profile, then run a single read-only SELECT with ⌘R. SQLPier captures time to first row, fetch time and plan estimates for eligible queries in that tab. MySQL and MariaDB show available session deltas, matched statement events and timed stages. Stage totals rank cumulative duration and show counts, shares and averages. The timeline retains the original order. SQLite reports full-scan steps, sorts, automatic index entries and VM steps.
- A checkmark next to Auto Profile This Tab means capture is enabled, not that a statement matched. Overview distinguishes unavailable session samples, access denied, missing or insufficient history, and text mismatches. Check whether the current thread records statement history. Timed stages require separate instrumentation. Session deltas can include sampling overhead and do not establish a problem in this statement.
- Profiler → SQL highlights the original SQL and any optimizer rewrite on demand. Long text remains searchable and copyable as plain text.
- Profiling is off by default. It adds round trips and can affect session counters and warnings. It uses existing server instrumentation and never replays the SELECT. Right-click the profiler tab to copy or save an offline HTML report. Keep it private because it includes the SQL and any available optimizer rewrite.

- Right-click Messages to show failures, including partial edits and refresh failures. Right-click History to save or clear the current query tab’s history. With focus in the history text, ⌘S saves all entries in that tab. History files may contain sensitive SQL.
- The default history keeps the latest 100 items in each tab. Enable local history in Settings → SQL Editor to retain new entries by connection and revision, up to 500 items and 512 KiB in total. Filter by database, period, status and minimum duration. SQL may contain sensitive values. Disabling history and deleting saved entries are separate actions.
- Database → Export Schema as HTML… creates an offline directory of columns, indexes and foreign keys. No table rows are included. Check defaults and comments for sensitive information before sharing the file.

### Closing tabs and checking a missing acknowledgement

**Transactions** applies to the visible query or table data session. When viewing a tool such as Table Structure or DDL, switch back to the intended tab before running a transaction command. Autocommit, isolation levels and extended transaction options are available for MySQL and MariaDB only.

The footer shows the commit mode after the current tab receives a verified result. Manual commit means autocommit is off. When a transaction is active, writable tabs offer **Commit** and **Roll back** for that tab only. MySQL, MariaDB and SQLite report their own session state. An autocommitted edit alone does not trigger a rollback warning. Verify uncertain outcomes after a disconnect. Unsaved SQL still requires a separate decision.

When a reply is lost, use the query status command in the Query menu to look up the original task. While a grid draft is open, you can check a pending save but cannot reload an earlier query. SQLPier never automatically resubmits SQL. If the receipt is unavailable, closing might leave locks on the server. Check the server before taking another action.

Run `USE database` on its own in a writable MySQL or MariaDB tab. The tab follows the database reported by the server. The active tab also updates the database picker and object browser. Other tabs keep their own database. Script imports use the same confirmation. If the database cannot be verified, stop and check the target in a new tab. Switching databases does not extend connection or MCP permissions.

Read-only desktop queries support `LIKE` filters on `SHOW STATUS`, `SHOW VARIABLES` and `SHOW TABLE STATUS`, along with `SHOW CREATE DATABASE`. Read-only access to version-dependent JSON, regular expression, window and UUID functions depends on the server and version. A completion suggestion alone grants no access. The writable editor continues to send your SQL as written.

Query tabs in an open workspace or Quick Connect session no longer expire after an hour of inactivity. SQLPier pings idle MySQL and MariaDB sessions about every 60 seconds without changing server timeouts. Connections, transactions and locks may remain open longer. Commit or roll back promptly and close unused tabs. Cached results can still expire independently. If a completed result expires, decide whether to run the query again. If a write was interrupted or its receipt is missing, check the database before attempting another write.

If a tab has only performed ordinary reads and the connection fails before the next read is sent, SQLPier can reconnect once in the same tab after checking the configuration, server identity, authenticated account and database. The physical connection ID changes. SQLPier does not switch connections automatically after temporary tables, user variables, manual commit or writes. It never resends a dispatched statement.

If the connection drops while fetching rows or waiting for a write acknowledgement, **an unknown outcome does not mean the write failed**. The original tab stops accepting commands. Check the data and transaction state in a new tab before retrying. Reconnect copies only the editor SQL, not grid drafts or transactions.

In a writable MySQL or MariaDB tab, run `SELECT ROW_COUNT()`, `SELECT FOUND_ROWS()` or `SHOW WARNINGS` on its own immediately after the editor statement. You can read its diagnostics once. A keepalive ping, a background read on that connection or profiling may make them unavailable. Never repeat a write just to recover diagnostics.

### Copy databases

1. Open the source and a writable destination. On one server you can use the same connection for both. Choose **Database → Copy Databases…**, or right-click a base table and choose **Table Tools → Copy to Another Database…**. The source can be read-only.
2. Choose the destination connection. Check one or more databases to copy all visible base tables. Select each source database on the left and choose or type its destination on the right. Use a separate destination for each source. On the same server, destinations cannot overlap any source. Enable **Create missing databases** if needed.
3. To copy a subset, search for tables and check them. All, None and Invert affect the filtered list. Shift selects a range and Space toggles it. You can override the primary key policy per table.
4. Choose the content and existing table policy. Click **Preview Copy** and check the source, destination, action and key policy for each table. Select a row to inspect its SQL and foreign keys. Click **Start Copy** to run. Recreating tables requires a separate confirmation listing the tables to drop.

If the preview stops with **Preview cleanup unconfirmed**, the copy has not started. **Retry Cleanup** only handles the original preview job. Once cleanup succeeds, you can go back and edit your choices. Save the job ID if you need to close the page first. If you already clicked **Start Copy** and the outcome is unclear, check the original receipt and destination tables before trying again.

| Content | Missing table | Existing table |
|---|---|---|
| Structure and data | Create the table and copy its rows | Keep its structure and merge by default, skip it, or drop and recreate it |
| Structure only | Create an empty table | Skip it or recreate it empty. Recreating deletes existing data |
| Data only | Preview stops until the table exists | Merge rows or skip the table |

Merging requires the same primary key columns in the same order and compatible writable columns. New keys are inserted. **Skip** keeps existing rows by default. **Overwrite** updates non-key values supplied by the source and leaves identical rows alone. **Stop with error** stops at a matching key. A conflict on another unique index raises an error. Merging preserves rows found only in the destination. Tables without primary keys can be copied by creating or recreating them.

This is a one-way operation between two MySQL databases or two MariaDB databases. It reads whole tables independently of the results grid. Views, triggers, routines and events are excluded. Select referenced tables when copying foreign key definitions. Recreating tables requires checks for triggers and incoming references. The destination must support the source engines, character sets and table definitions.

To write data or recreate tables, SQLPier checks for a direct global or destination database `TRIGGER` grant so it can see existing triggers. It stops if an operation could fire or remove a trigger or cascade an update to other tables. Make sure the account can see foreign keys in related databases. Avoid concurrent writes and schema changes during the copy. Back up destination tables before recreating them.

If text keys compare equal under the destination collation but differ in bytes, the copy stops for inspection. Preview also rejects definitions it cannot safely rewrite, including some partition definitions with executable comments.

Copy uses separate connections. Commit source changes first. InnoDB uses a consistent source snapshot and commits destination rows in batches. For nontransactional tables, pause other writers because snapshot consistency and rollback are unavailable. Stopping or failing leaves committed batches and completed schema changes in place. Review the per-table counts. If a reply is lost, use **Check Receipt**. Inspect the target before starting another copy if the outcome is still unknown.

### Table design and data editing

- Click the table with a plus sign beside the object browser search field or press F4. Enter the table name and columns, review the highlighted SQL, then click Create. The original database stays selected and the editor text is preserved. The browser reveals the new table on success.
- When creating a MySQL or MariaDB table, press Tab in the table name to reach the table comment. Shift-Tab takes you back. Enter each column’s name, type, length, default and comment on one row. Enter a length separately or type `VARCHAR(100)` or `DECIMAL(12,2)`. Tab and Shift-Tab move between inputs. Return accepts a cell and Esc cancels the current edit. In a new table, editing the last row adds a blank row that is omitted from SQL until filled.
- In both Table Designer and Table Structure, click below the last column to add a column inline. A checked Required box means `NOT NULL`. A disabled checkbox shows a property you cannot change directly. To rename an existing table, use its context menu.
- Leave the default blank to omit it. `NULL` means a null value, `''` means an empty string, and `'NULL'` means text. Where supported, choose `CURRENT_TIMESTAMP` with matching precision. Other text is a literal, not executable SQL.
- Right-click a table and choose Manage Table → Duplicate Table to copy it within the same database or to another database on the same MySQL or MariaDB server. Copying rows is optional and excludes generated columns. Recreate foreign keys and triggers separately. SQLite copies ordinary tables within the same database. Self-referencing foreign keys point to the copy; references to other tables stay unchanged. Standalone indexes and triggers need separate changes.
- Right-click a table and choose Table Structure (⌥⌘I) to open Columns. F6 also works for writable MySQL and MariaDB tables. Right-click a table and choose Add Column, or click the blank space below the last row to enter a column name. You can add several columns before saving. Empty rows are ignored. SQLite requires a constant, non-NULL default for a new NOT NULL column.
- Adding, editing and reordering columns and editing table comments update a local draft. Expand, resize or copy the highlighted SQL preview. Wide tables refresh after a short pause. Invalid input clears the old preview. Show CREATE Statement opens the original DDL with syntax highlighting. It can reuse the same tab’s loaded definition. Refresh the DDL tab to read changes made by other clients. Use ⌘S to save changes. Use Save in the index and foreign key editors to apply those changes. Deleting a field, index, foreign key or table requires confirmation.
- Advanced columns include character set, collation, automatic timestamp updates, zerofill and binary attributes. Only compatible, safely represented attributes can be edited. SQLite does not show MySQL-only options.
- In Table Options choose the engine, character set, collation, storage hints, auto-increment starting value and row format. Inherited options are omitted from CREATE TABLE. Changing the default normally affects new columns. Converting existing character columns may rebuild or lock the table and change column types. Column edits support a form and the original definition. Review the SQL preview and choose Save Changes to apply it. Structural changes use a separate session and cannot be rolled back from the query tab.
- Right-click a base table row to edit or duplicate it. Defaults, NULL, empty strings and bytes are distinct. Review & Run checks the schema in the current session and refreshes up to 1,000 rows after the write. An affected row count does not establish that your transaction has committed. If the receipt is lost, check Messages and verify the outcome before any retry.
- Shift-click selects a rectangle. Use ⌘C to copy, ⇧⌘C to include column names, or ⌘V to review an insert. In external TSV an unquoted `\N` represents NULL. The quoted value `"\N"` is literal text. Copies between SQLPier views preserve binary data and SQLite number types. For generated columns, select only writable fields or copy a whole SQLPier row with matching column names. The 4 MiB row check uses known values. Verify the results of defaults, triggers and server-side conversions after execution.
- In split view, compare the current filtered pages by whole rows, primary key or a chosen column. The comparison preserves duplicate counts and distinguishes NULL, empty strings, numbers and bytes.
- Both SQL results and Table Data can be compared. Swap sides to change direction. To prepare selected changes, use matching engines, column names, order and primary keys and a writable target on the right. Sample databases cannot be targets. Choose up to 100 left-only or changed records to preview inserts and updates. Select right-only rows separately to preview deletes. Filters and paging can hide existing records. Check the target data first.
- Schema comparison can prepare missing columns and supported indexes. If a server omits a generated column’s expression, check its original DDL. Unverified columns cannot be used in a sync draft. MySQL also supports changes and reordering for recognized definitions. SQLite supports adding simple columns. Review other constraints, triggers and special indexes in DDL. Preview opens SQL on the target connection for you to review and run.
- Open a report under Tools to inspect the engine, processes, server variables, status, grants or storage engines. SQLite offers file and compile option reports. Filter, sort, copy and refresh on demand, or double-click a row for details. Process cancellation and table maintenance commands open SQL for review. Recheck the process ID before execution.

- Select multiple rows in a dedicated table tab and right-click a column to preset NULL, empty text, empty bytes or a MySQL default. Review the SQL and expected row count before applying.
- In Structure, right-click a field to change column order or a supported MySQL secondary index to edit its key parts, prefix lengths and direction. Review the ALTER TABLE preview before choosing Save. Saving applies the change.

### Large values, batch edits and files

- After you add, duplicate, edit or delete records in Table Data, SQLPier reads the current page using the same filters and sort order. The previous rows stay visible until editing can resume. Deleting the last row on the final page takes you to the preceding page. The current filter or sort order may put a new row out of view.
- After you empty a table, SQLPier reads its first page if you are viewing that table. Other tabs check when you return. Pending edits, an active transaction or a manually stopped read prevent automatic refresh. If the read fails, refresh and verify the data before attempting another write.
- Double-click a table in the sidebar to open Table Data. Large values show their type and size, with a short preview for plain text. Double-click a field to inspect it. For values over 4 MiB, page through text or hex, jump to a page, or save all the original bytes. The 4 MiB threshold is not a limit on SQLite database file size.
- For tables with a reliable row key, the list can fetch only a summary of each large value. The first view, copy, comparison or export loads the field and caches it for this page. Refresh if the row disappeared, the key is ambiguous, or the length or prefix changed. Edits that preserve the summary may be visible on first access. For a single point-in-time result, run a SELECT and use Results. Views, tables without a reliable key and reads inside transactions use the full cache.
- Find on Page skips these fields. Use a table filter to search their contents. You can edit another field without opening large values. Right-click a writable non-key text or binary field and choose **Replace from File…**. Use UTF-8 for text. Check the staged file before saving the row. Staging makes no database changes. Saving checks the original value and sends one update. The original and replacement parameters share a 512 MiB budget, subject to database limits.
- Copy UPDATE creates a draft using only the row key and selected writable columns. It does not load unrelated large fields. The draft can contain more than 100 rows, up to 8 MiB in total. Each statement checks the original key and values.
- In a dedicated table tab, select up to 100 rows of a base table to change multiple fields together. The columns used to identify rows and generated columns stay locked. Each batch update or deletion is a single statement. Reduce the selection if it exceeds the limit. Review the key and old value predicates. Concurrent changes may cause only part of the selection to match. Check the affected count and the refreshed rows.
- Select a starting cell and use the context menu to preview pasting over a rectangle. Columns follow the visible order. Columns used to identify rows and generated columns are locked. Internal copies preserve SQLite storage classes.
- Choose a header, encoding, delimiter, quoting rules, NULL marker, skipped records and import method. The default unquoted `\N` denotes NULL. Small files can open as SQL drafts. SQLPier's JSON table format requires exactly two top-level keys, `columns` and `rows`, each appearing once in either order. CSV, TSV, flat JSON and XML files of 4 MiB or more use batch import. JSON and XML are scanned before execution so that even columns appearing in the last record are available for mapping. Structured input supports up to one million cells. Each record and generated SQL batch must fit in 8 MiB. Check the mapping and first batch before execution. REPLACE may delete an existing row.
- The SQLite editor sends at most 128 statements per run and rejects larger batches before sending any SQL. If MySQL or MariaDB backslash escaping changes statement boundaries, automatic statement selection and file splitting stop. Check the session mode and select the intended SQL explicitly or use doubled quotes.
- Run SQL files separately from the File menu. The runner supports MySQL DELIMITER directives and SQLite triggers. Each statement is limited to 8 MiB. File jobs use separate sessions. Stop does not undo committed batches. Scripts control their own transactions. Closing the session rolls back uncommitted work. Executed statements may still be uncommitted. Check the last range and the target before retrying.
- During an import or script run, **Check Receipt** checks only the original job. It does not resend SQL or start the next batch. If prompted, **Commit transaction** commits only the current import batch. Review the preview and destination before choosing **Continue** to resume the remaining batches or statements. While paused for commit confirmation, **Stop** closes the transfer session without sending `COMMIT`, rolling back uncommitted work. During execution, **Stop** waits for the current operation to finish, so the batch in progress may still be committed.
- Select columns and export the selection, the filtered page or all cached pages without repeating the original query. Formats include CSV, TSV, JSON, SQL, Markdown, HTML, XML and Excel 2003 XML. Each batch can load up to 64 MiB. Table Data pages with large fields export one row at a time. If a single row exceeds the budget, select fewer columns or save a large value from the field viewer.
- CSV and TSV protect formula-like text with a leading apostrophe. Imports treat `base64:` values as text. Export SQL to preserve binary types.

## Run a query in the terminal

Choose **Settings → General → Command Line → Install Command** to create a link to this app at `~/.local/bin/sqlpier`. Existing files are preserved. In your terminal, use `sqlpier -h` for an overview or `sqlpier query -h` for examples. If the shell cannot find the command, run `~/.local/bin/sqlpier` directly. See the [installation guide](CLI.md#安装命令).

After installing the command, run `sqlpier` to start an interactive session. Use `\l` to find saved connections. Review the target, then enter `\c #1` for the connection marked `#1`. To try the in-memory sample, enter `\c demo`. Use `\dt` to list tables, `\d orders` to inspect columns, `\?` for help and `\q` to quit.

The terminal executes one statement at a time with desktop permissions. Check the database and environment before ending a statement with a semicolon on a writable connection. Transactions are independent of desktop tabs. See the [CLI guide](CLI.md) for JSON and Markdown output, confirmation and batch operations.

## MCP and service

Hide to Menu Bar preserves your workspace, drafts and selection. Closing a window releases its sessions. Enable **Settings → General → Show SQLPier in the menu bar** to keep MCP available and hide the Dock icon when the last window closes. Use the menu bar to restore the window, create another window or open Settings. With this option off, closing the last window quits SQLPier.

Press ⌘Q or choose **Quit SQLPier** in the menu bar to close all windows and stop the service the app started or adopted from the CLI. Idle terminals disconnect. Active transactions or running tasks prevent shutdown. The red close button closes only the current workspace and its tools. MCP clients cannot start the service. Subsequent CLI commands can start a temporary service without MCP that exits after five idle minutes. An explicit `sqlpier serve` stays independent and can keep serving MCP after the app quits.

When there are no unsaved changes or transaction risks, you can close queries, table structures, DDL and relationship diagrams together without a prompt. One confirmation lists unsaved SQL, grid rows, table designs, forms and connection settings, along with any potential rollbacks and unconfirmed results. Cancel is the default. Canceling or changing the workspace during confirmation keeps the tabs and drafts open. Quitting does not automatically save drafts, commit transactions or resend SQL.

Wait for running queries, writes, imports and exports to finish or stop them safely first. Return to the relevant tool to resolve a paused import or a result that needs separate verification.

### Choose a transport

**stdio** works by default. Use it with one client or a tool that launches commands. **Local HTTP** lets multiple clients share the service without starting a bridge each. It supports Streamable HTTP versions 2025-06-18 and 2025-11-25. Use stdio for clients that support only older versions. Both transports work together. The service opens database connections on demand, even when no editor is open.

1. Authorize the connections you need in **Settings → MCP Service → Connection access**. Both transports use the same grants. A bearer token grants no additional database privileges.
2. In **Client access**, turn on **Enable local HTTP**. The service picks a loopback port on first use and keeps it across restarts. Select Codex, Claude Code or JSON, then **Copy HTTP configuration**. The preview hides the token. Paste the complete copy only into a trusted client’s private settings on this Mac.
3. Replace the client’s existing SQLPier entry, reconnect, refresh the tools and call `list_connections`. Clients with a stdio entry still launch a bridge. SQLPier never edits client settings.
4. Click **Refresh** to see registered HTTP sessions. A client may open several. Abandoned sessions expire after 24 hours of inactivity and disappear from the count on cleanup. If the service reaches capacity, disconnect idle clients. Existing sessions keep working.

Finish outstanding work before disabling HTTP. stdio stays available. After a service restart, listener shutdown or session expiry, initialize a new HTTP session. Old tasks and write confirmations cannot move to a new session. Verify any unacknowledged write independently before taking further action. If the port is occupied, disable the previous client entry, identify and resolve the conflict, then re-enable HTTP. If the Keychain token was deleted, copy a fresh configuration after re-enabling HTTP.

### Activity and audit

In **Settings → MCP Service → Activity & audit**, the top table shows MCP tasks in the current service. Restarting the service clears this list. **Started** tells you how long ago the task was created. **Duration** includes preparation and execution in the service, stops when the task finishes and is not database execution time. Older services may show `—`.

The bottom table includes MCP actions, desktop and CLI queries, and access changes. On the first event, the new service creates `audit.sqlite3` in its private directory. Events survive a restart and are kept for **up to 30 days or 100,000 entries**, whichever limit is reached first. Events in an older service’s memory are not imported. Names come from current favorites. After deleting a favorite, search by its original ID. Older services and `sqlpier audit` show summaries of only the latest 250 events.

- Pages show 50 events, newest first. Date, connection and status filters apply to all retained events. Search by action, connection name or ID, source or short client ID. Click a header to sort the current page only. In narrow windows, hover over the source to see the short client ID.
- Sources are Local (desktop), CLI (command line), stdio and HTTP (MCP clients). Search for `CLI` in the paginated audit log to find command-line activity. Audit duration measures the time the service spent handling that action. **Accepted** means an asynchronous query started; completion is a separate event. A preview is not an execution. **Rows** counts known affected rows, not query results. A dash means unavailable. Verify an unconfirmed write independently; never replay it automatically.
- Drag the divider to resize the tables, hover for full timestamps, IDs or tool names, and press ⌘C to copy selected rows. Auto-refresh runs every five seconds while the page is visible and pauses when rows are selected. On older pages, only tasks refresh. **Refresh** reloads names and the first page, keeping valid filters and the auto-refresh setting. It does not start the service or run SQL.
- **Memory only** means the table shows only temporary events recorded since storage became unavailable. These disappear on restart. Check disk space and file permissions, then finish any open transactions before restarting the service. A missing event does not prove that a write failed.

### Migrate from the old HTTP command to stdio

**Breaking change** — The `sqlpier http [port]` command has been removed. Existing stdio configurations still work. Use a matching helper and service, reconnect and refresh the tool list. If an older listener is running, verify outstanding writes and jobs before stopping it where it was started. Updating the app does not stop existing processes.

1. Open SQLPier or run `sqlpier serve` for a standalone service. Both use the same private Unix socket for your account. Once an authorized connection is unlocked, the service connects on demand. No open editor tab is required. Desktop transactions and temporary tables remain private to their sessions.
2. Copy the configuration from **Settings → MCP Service → Client access**. Replace the previous URL and authorization header with the absolute helper path and arguments. Leave out database passwords and old tokens.
3. Reconnect this client and refresh its tools. Use `list_connections` to check access. Give each client its own stdio process. Tasks cannot move between processes.

For an app in Applications, the server entry looks like this. Use the path in Settings if the app is elsewhere.

```json
{"command":"/Applications/SQLPier.app/Contents/Helpers/sqlpier","args":["mcp"]}
```

### Check access after an upgrade

**Upgrading from single-row writes.** `execute_sql` replaces `write_row`. Update scripts to use `sql` or `statements` with bound parameters. Reconnect the client, refresh the tool list, and review the authorized connections. Existing single-row grants retain read access only. If you switch back to an older service, connections granted SQL writes appear as unauthorized there. Check access again after upgrading.

**Client access** compares the desktop and running service versions. **Technical details** shows the bundled helper version, service PID and how it started. The helper is the app’s command-line executable, not an extra background service. Matching version numbers do not guarantee identical protocols or tools. Compatible UI-only updates require no reconnect.

Open the page or click **Refresh** to update the counts. HTTP shows registered sessions. The stdio count includes running bridge processes that have contacted the service since it started. After a restart, existing bridges count again on their next request. Older services and unavailable counts show **Count unavailable**. Neither number measures distinct clients or connection health. SQLPier does not scan the process table or read client command lines.

**Test MCP Connection** uses a fresh stdio helper or a temporary HTTP session to check negotiation, tools and grants without running SQL or changing access. This tests only the new connection, not existing clients such as Claude or Codex. If the service has changed, click **Refresh** to update its version, PID and counts together.

| Status | Action |
| --- | --- |
| Service offline | Open SQLPier or run `sqlpier serve` manually, then refresh. |
| External service lacks features | Save work and finish transactions. Restart the service with the updated helper where it was started. The app can restart only a service it manages. |
| Protocol mismatch | Check the configured helper path and running service. Update the incompatible component and reconnect. |
| Tools changed | Refresh the client’s tools with `tools/list`. Reconnect if the client cannot refresh them. |
| No authorized connections or locked credentials | Turn on **Allow access** under **Connection access**, or open the connection in SQLPier and enter its password. |
| Service restarted or write outcome unknown | Old tasks expire on restart. Read back the affected data and verify any outstanding writes. Never replay SQL automatically. |

### Work with AI from the desktop

- Right-click in the editor or choose **Query → Copy Context for AI…**. A selection takes priority over the statement at the caret. The preview replaces string and numeric literals, removes comments and includes matching schemas already in the cache. Copying does not query the database.
- Use the structure menu for loaded schema details or the profiler menu for the last completed query. In the preview, select masked SQL, dialect and version, columns, indexes, foreign keys, metrics, plan or error summary. Only available options appear. Editing the statement so it no longer matches the execution removes its execution details from the editor preview.
- **Database names** is off by default. It controls separate database fields, including foreign key targets. SQL and plan identifiers can still contain sensitive names. Error summaries use recognized MySQL or MariaDB error numbers and SQLite error categories. The preview excludes raw errors, result rows, raw DDL, credentials and history. **Copy** takes only the preview text. SQLPier never sends it to an assistant automatically.
- Copy the reply and choose **Query → Import SQL Draft from Clipboard…**. Preview plain SQL or select one complete SQL block from Markdown. Confirming opens an unsaved tab on the current connection. Comments, hints and line endings are preserved. The previous tab stays intact. Review the database and SQL before running the draft.

### Grant and use MCP access

Open **Settings → MCP Service → Connection access**. New connections are not authorized by default. Turn on **Allow access** and confirm to allow read-only queries. Turn on **Allow writes** to change data and table structures. This also turns on **Allow access**. Turning off **Allow writes** keeps read-only access. Turning off **Allow access** revokes all MCP permissions for that connection. Read-only connections and the demo cannot allow writes.

**Batch access.** The checkboxes on the left select connections without changing access. Filter by environment, name or access status, choose **Select all shown**, select **Read only** or **Read and write**, click **Apply** and confirm once. Only listed changes are applied. Changing filters clears the selection. The app verifies saved grants. Refresh if another edit conflicts. The confirmation explains reductions, revocations and new permissions, including any interrupted tasks or reset operations. Adding write access still requires explicit confirmation.

**Restrict reads.** Advanced choices in the access menu allow schema only, or schema with up to five sample rows from named columns per call. Definitions and samples can contain private data. For a one-off SQL rewrite, copy AI context from the editor and leave **Allow access** off.

**Query several tables.** Use a JOIN for one combined result. For separate results, pass `statements` to `run_query` or `start_query`. Supply one `sql` and optional `params` and `limit` per item. Up to 32 reads run in order, not as a consistent snapshot. Page a completed result with `get_query` on the same client and a 1-based `resultIndex`. For `deferred=true`, begin at offset 0. Check individual statuses on failure. Cancellation stops subsequent reads in the batch.

**Single writes.** Use `execute_sql(sql)` for one statement, including multi-row inserts, conditional updates and deletes, and table or index DDL. You do not need individual primary keys. `run_query` and `start_query` remain read-only. Ordinary writes need no additional SQLPier dialog. Dropping or truncating a table, dropping columns, and updates or deletes without an outer WHERE require a preview. Have the client show the target, SQL and bound values, then submit after approval within 60 seconds. Even a filtered write can affect every row. DDL and nontransactional tables may not roll back. Verify uncertain outcomes; never replay automatically.

**Transactions.** Pass `statements` to `execute_sql` for up to 100 simple same-database inserts, updates or deletes. Each item has `sql`, optional `params` and an optional direct row-count check, `expectedAffectedRows`. Even one item needs a preview. Check the target, all SQL, values and expectations before approving the entire batch once. Submit unchanged within 60 seconds. Use ordinary tables without triggers; MySQL and MariaDB also require InnoDB and verifiable metadata privileges. Errors and count mismatches stop execution and request rollback. Only `transaction=committed` confirms a commit. A missing database name on a commit receipt, a mismatch with the selected database or conflicting execution records result in `unknown`. In that case, verify the outcome independently and never replay automatically. The transaction does not use an editor tab.

**Scope.** The same permissions apply to all clients of the service. It covers current and future writable business databases, including hidden ones. A default database and sidebar filters do not constrain cross-database SQL. To limit access, use an account with appropriate database privileges. SQLite uses `main` only. Old single-row grants retain reads only. Select the connections and enable writes together if needed.

Grants survive restarts. Unlock temporary passwords again after the service restarts. Changing the host or account clears the grant. **Client access** can copy a complete stdio configuration, a server entry, a command or an enabled HTTP configuration.

**Advanced permissions.** Select one connection that permits queries, then click **Advanced…**. Process visibility, stopping queries and exports are off by default even with writes enabled. Changing base access clears them. A `+2` in the access column indicates two extra permissions. Hover to see which ones.

- **Inspect or stop a query.** On MySQL and MariaDB, viewing processes enables only the fixed `process_list` report. It shows threads visible to the account, without hosts or SQL text. Queries, samples and exports cannot read restricted process tables directly. `kill_query` requires both process permissions and a writable profile. The service must verify the same active statement on the original control connection. If it disconnects, the database restarts or the target changes, inspect the target and preview again. To cancel your own background task, use `cancel_query` without extra permissions.
- **Export results.** `export_results` runs one restricted read. Choose JSON or CSV and optionally supply a new file name, not a directory. Files go to `Exports` inside the service’s private data directory. Existing files are never replaced. Narrow the query if it exceeds 50,000 rows or 64 MiB of cached data. CSV prefixes potential formulas with an apostrophe. Choose JSON to preserve text and NULLs.
- **Confirm the operation.** Preview each stop or export. Have the client present the target, action and, for exports, the SQL, bound values and file name. After approval, submit on the same client within 60 seconds. Check the database process or file if the reply is lost. Never retry automatically. Revocation does not delete exported files.

Choose **Client access → Copy Example Prompt** and identify the authorized connection and database.

- **Find tables and columns.** The default search keeps the phrase intact. Ask the assistant to use `match="all"` with `search_schema` or `search_columns` for ranked searches. In a column search for `user points change`, all three words must match the same result, but may be spread across the table name, column name and column comment. Stronger name matches rank higher. Comment search applies to MySQL and MariaDB.
- **Trace joins.** Use `get_table_context` for tables, indexes and foreign keys in both directions. Supply two tables in the same database with `include_path=true` for one shortest path along declared foreign keys. Intermediate tables are discovered automatically. Use every column pair in each composite key. An empty path means no declared route was visible to the account. Incomplete or oversized metadata returns an error.
- **Check the current connection.** In a read-only editor or MCP query on MySQL or MariaDB, run `SELECT @@hostname, @@port, DATABASE(), CURRENT_USER();` to check the reported host, port, default database and authenticated account. You can also read `@@version`, `@@read_only` and `@@session.time_zone`. Proxies may mask or forward addresses. The result describes this session, not the server a later write will reach. `@@read_only` does not describe account or MCP write permissions.
- **Count rows or people.** Check the version with `server_info` and database time with `SELECT CURRENT_TIMESTAMP`. MySQL and MariaDB report estimates in `table_sizes`. For an exact table or view count, `count_rows` may scan the whole table. For a specific interval, bind the start and end in `run_query` with `params`. Include the start and exclude the end. Use `COUNT(DISTINCT user_id)` to count people in a table with multiple records per user.
- **Check a rejected read.** Ordinary comments and OceanBase hints are preserved, including trace comments after the final semicolon of a read. Reads support CTEs, aggregates, window functions and MySQL `USE INDEX`, `FORCE INDEX` and `IGNORE INDEX` on supporting servers. For `read_rejected`, check the `hint` and the 1-based character `position` before editing a function, comment or locking clause.
- **Check the MySQL version.** Both the read-only editor and MCP check the connection that executes the query. `JSON_STORAGE_SIZE()` requires 5.7.22 on the 5.7 branch or 8.0.2 on the 8.0 branch. `JSON_STORAGE_FREE()` requires 8.0.2 or later. With `GROUP BY … WITH ROLLUP`, pass the grouping expressions to `GROUPING()`. Use it in `SELECT` or `HAVING` from 8.0.1, and in `ORDER BY` from 8.0.12.
- **Run consecutive queries.** No editor tab or extra setting is needed. The service normally keeps one read-only connection per client and database. When consecutive queries keep waiting for session cleanup, a free slot can hold a second connection. Idle connections expire after 60 seconds. Every new query reaches the database.
- **Measure latency.** Pass `timing=true` to `run_query` or `get_query` for timings in microseconds. Check `connectionState` first. `setupUs` includes this request’s wait for cleanup (`poolWaitUs`) and connection opening time (`connectUs`). `resetUs` and `restoreUs` describe earlier cleanup that can overlap other work. Avoid counting them twice. `driverUs` includes execution, fetching and `firstRowUs` when a row exists.
- **Inspect definitions.** `describe_table` lists columns. Use `get_table_context` for columns, indexes and foreign keys together. `get_table_ddl` is an alias of `show_create_table`. Routine bodies require read scope.
- **Continue reading.** For larger results, use `get_query`, the original `task` and `nextOffset`. A result with `sourceTruncated=true` only covers part of the query. Column masking cannot protect aliases, derived values or sensitive records. See [MCP tools and their results](PROTOCOL.md#mcp-clients).

```sh
CLI="dist/SQLPier.app/Contents/Helpers/sqlpier"
"$CLI" list
printf 'SELECT count(*) FROM orders' | "$CLI" query demo
"$CLI" audit
```

The example uses the local build. For an installed app, set `CLI` to `/Applications/SQLPier.app/Contents/Helpers/sqlpier`. To stop a standalone service, finish transactions and close tabs before running `"$CLI" stop`.

Check ports, CA, SSH trust and database permissions when troubleshooting. Never share passwords or logs containing private data. See [protocol and limits](PROTOCOL.md).

## Build

See [Contributing](../CONTRIBUTING.md), [safety and privacy](../SECURITY.md) and [packaging](PACKAGING.md).

To build from source, use an Apple silicon Mac with Xcode 27.3 (27C47, macOS SDK 27.3), Rust 1.101.0 and Python 3. The installed app runs on macOS 13 or later without developer tools. From the project root, choose an unused output path and run the following commands.

```sh
bash scripts/build.sh dist/SQLPier.app
open dist/SQLPier.app
```

Run `cargo test --release --locked`, `swift test -c release` and `python3 scripts/check_plan.py --self-test` for local checks. The optional `--strict` check reports any outstanding acceptance items. See [Contributing](../CONTRIBUTING.md) for isolated integration, interface and database tests.
