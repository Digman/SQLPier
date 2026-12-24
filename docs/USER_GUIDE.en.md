# SQLPier user guide

[Project home](../README.en.md) · [简体中文](USER_GUIDE.md) · [Menus and shortcuts](MENUS.md) · [Connections](CONNECTION_LIBRARY.md) · [Packaging](PACKAGING.md) · [Data and privacy](../SECURITY.md)

## Start

Launch SQLPier. If you have a source checkout, [build the app](#build) first. Start with a new MySQL or MariaDB connection, open a SQLite file, restore a workspace, or try the sample database. After you choose a SQLite file, review its name and path and click **Save & connect** to enter the workspace. On the welcome screen, use ↑ and ↓ to select an action and Return to open it. Hover over the version number to see the build number. Saved profiles appear in the main window on subsequent launches. The option to open the sample at startup is still available in Settings → General.

Double-click an empty area of the title bar to use your macOS window action. Drag that area to move the window. Click a connection tab to switch workspaces.

Choose Try the Sample Database to start with 1,250 orders. The initial query shows 100 rows. Each demo tab has its own in-memory SQLite database. Select the following statement and press ⌘R.

```sql
SELECT region, COUNT(*) AS n, ROUND(SUM(amount), 2) AS revenue
FROM orders GROUP BY region ORDER BY revenue DESC;
```

- Choose Connect to test and save a MySQL or MariaDB profile, open an existing SQLite file or reopen a profile. New connections allow reads and writes. Select Read only to restrict them. Production and MCP stay read-only. New profiles start with TLS off. A remote direct connection without encryption shows an inline notice in the connection form. Use direct TLS with certificate verification or an SSH alias with a trusted host and an SSH agent. Combined TLS over SSH is unavailable. Without Keychain, unlock the connection again after a service restart.
- On a writable connection, ⌘R and ⇧⌘R execute SQL directly, including writes and batches. The grid lets you inspect a row's SQL before saving. Batch edits and deletions show the target, expected count and statement for review. Read-only connections and MCP keep their access limits.
- Double-click a group to expand or collapse it. Double-click a table or view to browse its rows. Table tools show structure, keys, references, triggers and DDL. Use ⌘R for the selection or current statement, ⇧⌘R for the script and ⌥⌘R to refresh the tree. Command Return, F9 and F5 still work. Switch databases via the selector to open a separate tab.
- Double-click a query result to see text, images, hex or formatted JSON. Use ⌘F to find, ⌘O to open a file and ⌘S to save the value as bytes in the field viewer. The result filter searches all cached pages in the current result set. Sorting applies to the displayed page. Scripts may partially succeed. Check the outcome of a failed or cancelled request before trying again.
- Tools opens SQL files, CSV import, favorites and side-by-side comparisons. Import CSV or TSV with or without a header. Files must be smaller than 4 MiB. The marker `\N` denotes NULL. SQL files must be under 8 MiB. The editor recognizes MySQL DELIMITER directives and SQLite triggers. Favorites store plain SQL locally. Keep credentials out of queries and favorites. Choose a page, selection or cached results for export.
- Choose SQLPier → Settings (⌘,) → General → Language and relaunch to switch languages. Use View to switch appearance or show and hide panels.

## Import and edit connections

- Open **File → Import & Export Connections**. Import local favorites or use **Choose Connection File…** for an exported favorites plist or SQLPier JSON file. Filter by folder or keyword and review duplicates and skipped entries. SQLPier keeps the folder structure by default. Password transfer is optional and MCP sharing is off for new connections.
- If macOS asks for access, choose the original `Favorites.plist` on this Mac. To bring over passwords, select the password transfer option when importing favorites. SQLPier checks the original local favorites before requesting Keychain access. You can skip this step and enter a password when you first connect.
- Already imported the connections? Select the password option, review the selection, then click **Sync Passwords** to fill missing passwords. Saved passwords and folder assignments stay intact. If your selection also includes new connections, the same button reads **Import & Sync**.
- **Export Connections…** lets you select a subset or the whole library. Treat exported hostnames, accounts and paths as private.
- Choose **Show Connections in Finder** to edit `~/Library/Application Support/SQLPier/Library/connections.json`. Omit `id` when creating entries and keep existing IDs when editing. Saving reloads the list automatically. Invalid changes leave the last valid list available. Version 0.5.0 starts with a fresh library in its own directory.

[Example file](connections.example.json) · [Connection format and CLI](PROTOCOL.md#connection-files)

## Workbench

Connection tabs sit above the toolbar. The toolbar defaults to icons only. Choose View → Toolbar to show labels or customize the button order. The database picker stays visible in both modes. The sidebar search field has metadata settings on its right and a scope selector in its magnifier. Search counts appear below the field as you type.

Use the view selector above the result grid to switch between grid and text. The More menu at the right of the results bar includes copy, inspect, export, and row actions. Click row numbers to toggle a selection on the current page. If a connection drops, the tab keeps the SQL and available cached results. Reconnect checks connectivity and opens a new editor with a copy of the SQL. It never replays the statement or transfers a transaction.

Select a view, trigger, procedure, function or event to inspect its definition. F6 opens an edit draft where supported. Check privileges and dependencies before recreating objects. Drafts do not execute automatically.

- Press ⌘P to search visible databases and the current database’s loaded tables and views. ⌥⌘P searches databases only. Use the magnifier to switch scope. Return or a double-click opens the target and keeps your previous tab. In Manual mode, refresh to load missing names.
- In Settings → Fonts, search installed fonts and adjust the size for the SQL editor, result grids and browser separately. Changes apply to open windows. Reset restores the defaults.
- Use ⌘1 through ⌘8 to select a connection and ⌘9 for the last one. Hold Option as well to navigate the output sections. ⌃⌘B, ⌃⌘E and ⌃⌘R focus the browser, editor and output.

Use Database → Table Relationships or right-click a table to browse declared foreign keys within the current database. Click a related table to refocus the diagram and choose Table Structure for details. A dot marks unsaved SQL. Open a base table from the browser to edit data. Ordinary query results are snapshots.

An edited connection requires Save or Save & Connect. Double-clicking the list does not save pending changes. Cancelling during the connection test prevents the profile update.

⌘N always opens a new window. The first window opens in the center of the usable screen area. SQLPier remembers its position and size for the next launch. Additional windows open slightly below and to the right of the active window on the same display.

⇧⌘K starts a new MySQL or MariaDB connection in the current folder, just like the **+** button. Use Tab and Shift-Tab to move between fields. When the connection list is already open, ⌘K focuses its search field. With an active connection, ⇧⌘N starts another session using the same settings.

Choose a saved connection with ⌘K to edit it. Create nested folders, search by folder or drag a profile into a folder. Removing a folder moves its contents up one level. ⌘D creates a copy in the same folder without credentials or MCP access. Save the copy offline and unlock it when connecting. A copied SQLite profile points to the same file. Right-click a saved connection or open the … menu to test it, duplicate it or choose **Delete Connection…**. Close its workspaces first. Confirming removes the local settings and saved credentials while keeping server data and SQLite files. Rename a connection or change its metadata mode while its workspaces are open. Sessions, transactions and MCP permissions stay intact. For host or account changes, duplicate the connection or close the associated workspaces before updating and granting access again.

For MySQL, leave the database field blank to list all accessible databases, enter a single database to show just that database or separate names with semicolons. This setting controls the object browser. Auto is the default. It loads columns on demand in large databases and preloads column names for completion in MySQL or MariaDB databases with up to 64 objects. Manual waits until you click Refresh.

You can search on the first connection. Partial matches update as names arrive. A pending search can still find more objects. In Auto mode, enter the full name and press Return to look up one table or view before the first batch arrives. Pausing after three or more characters also triggers an exact lookup. The browser treats `%` and `_` literally.

On subsequent connections, SQLPier verifies the server, account and database privileges before showing a local snapshot. It checks names in the background. The snapshot stores object names, types and information identifying the connection and database. Accounts without a confirmed database-wide read grant use a live scan. Click Refresh or press ⌥⌘R to recheck all types.

Press F7 to manage indexes. Search for fields and select several at once. Reorder them with drag and drop or arrows. Set MySQL prefix lengths where required. Press ⌘↩ to open a draft. In Table Designer, paste tab-separated or newline-separated names, move and duplicate rows, and edit lengths inline. Query Builder can select all matching columns and add or remove filter rows.

Select a table and press ⌥⌘I for columns, indexes, references, triggers and DDL. Press ⌥⌘C to copy its original CREATE statement. Open Query Builder or Search Table Data from the table menu to generate editable SQL. Table Designer handles multiple columns, keys, required values and defaults. SQLite type changes still require a rebuild. Compare Table Structures aligns columns, indexes, foreign keys and triggers from two tables in the same database or across workspaces. Search, filter, swap sides and copy the visible changes or either CREATE statement. Right-click results to inspect, copy with headers, generate SQL or export.

In Settings → Shortcuts, choose a command and record the new shortcut. Escape cancels. Customize a command to replace its legacy function key as well. Reset individual commands or all shortcuts.

### Results and Table Data

Results shows the rows returned by your SQL, including joins, projections and multiple result sets. Table Data follows the object browser and reads 100, 250 or 500 rows per page without changing your query. Returning to Table Data reuses the last page. Refresh reads it again. In Results, a header click sorts the current page. In Table Data, the database filters and sorts the rows before returning a page.

- Click a Table Data header to cycle through ascending, descending and unsorted. Clicking a new column replaces the previous sort.
- ⌘-click other headers to add columns. Arrows show direction and numbers show priority. Adding a sixth column replaces the fifth. Right-click a header to set its direction, remove it or clear all sorting.
- Changing the sort returns to page one and keeps your filters. Paging, refreshing and saving preserve the order. Changing tables resets it. Save or revert pending edits before sorting. For a consistent tie-breaker, add the primary key last. Pages can still reflect changes made between reads.

In Table Data, type a search term and press Return to filter the entire table or view. Open the filter panel to match all or any of several conditions, or right-click a cell to filter by its value. The search term and the group of conditions must both match. Click the × on the match count to clear all filters and return to the first page. Searching every column can be slow on a large table. Prefer equality or range conditions on indexed columns.

Choose Inspect field from the context menu to browse the original value and adjacent columns. Find on This Page searches the current page. The Results filter searches the cached result set. Single-page tables omit redundant paging controls. Both grids use the same row height, grid lines and alternating backgrounds. Click row numbers to toggle individual rows or click the top-left corner to select the page's records.

### Edit table rows

Double-click a table in the sidebar to edit it under Table Data. Open Table in a Separate Tab pins a table and reads up to 1,000 rows.

1. Double-click a cell, select it and click the pencil, or press Return or F2. Type directly into short fields. For long text, JSON and binary values, use the field editor and click Apply to Row.
2. Use Tab and Shift-Tab to move between fields. Escape cancels the current cell. Changed values are highlighted. Revert discards the whole draft. SQL shows the statement.
3. **Moving to another row, pressing ⌘S or clicking Save writes the current row.** In a manual transaction, issue COMMIT or ROLLBACK separately. A failed save keeps the draft and stops automatic retries. Use the status check to recover a missing receipt.
4. Double-click below the last record or anywhere in an empty table body to add a row. If the table fills the window, use ＋ in the footer or the context menu. Duplicate row starts a copy. The context menu offers NULL, empty text and empty bytes where supported. Omitted columns use database defaults. Review the SQL before deleting 1 to 100 selected rows.

The footer shows edit availability. Updates and deletions require a writable base table, a complete non-null primary key, typed values and verified columns. Tables without a primary key still allow inserts. Views, read-only connections and generated fields remain read-only. SQLPier keeps arbitrary query results separate and does not infer a write target from your SQL.

### Copying, filtering and profiling

- Right-click Table Data or Info for refresh, a separate table tab, structure and definition commands. Use ⌘F and ⌘G inside a preview to find matching rows.
- In Results, Shift-click a rectangle or click row numbers for noncontiguous rows. ⌘C copies the selection, ⇧⌘C includes headers, and ⌃⌘C copies all columns of the selected rows. Right-clicking a selected row preserves the selection. More Copy Options offers the displayed page and all cached results in their original order. Complete copies require an untruncated result and are limited to 16 MiB.
- Right-click to filter by a column across the cached result set. The column condition combines with text search. A change or reset returns to page one. No matches gives 0 / 0. The SQL is never re-executed. Use × to remove a condition, clear all filters or restore the original order separately. Local comparisons require all values in that column to be loaded.
- Open Query Profiler in the Query menu or the bottom pane, enable Auto Profile, then run a single read-only SELECT with ⌘R. SQLPier captures time to first row, fetch time and plan estimates for eligible queries in that tab. MySQL and MariaDB show available session deltas, matched statement events and timed stages. Stage totals rank cumulative duration and show counts, shares and averages. The timeline retains the original order. SQLite reports full-scan steps, sorts, automatic index entries and VM steps.
- Profiling is off by default. It adds round trips and can affect session counters and warnings. It uses existing server instrumentation and never replays the SELECT. Right-click the profiler tab to copy or save an offline HTML report. Keep it private because it includes the SQL and any available optimizer rewrite.

- Right-click Messages to show failures, including partial edits and refresh failures. Right-click History to save or clear the current query tab’s history. With focus in the history text, ⌘S saves all entries in that tab. History files may contain sensitive SQL.
- Database → Export Schema as HTML… creates an offline directory of columns, indexes and foreign keys. No table rows are included. Check defaults and comments for sensitive information before sharing the file.

### Closing tabs and checking a missing acknowledgement

Browsing or running a single ordinary query does not trigger a close warning by itself. SQLite reports its transaction state directly. On MySQL, a command or batch that may change session state may cause a rollback warning even if autocommit was on. A successful standalone `COMMIT` or `ROLLBACK` clears that warning. Closing a tab with unsaved SQL requires an explicit decision to discard it.

When a reply is lost, use the query status command in the Query menu to look up the original task. SQLPier never automatically resubmits SQL. If the receipt is unavailable, closing might leave locks on the server. Check the server before taking another action.

### Table design and data editing

- For MySQL and MariaDB, choose an engine, character set and collation above the column grid. Character columns may override the table encoding. Table Options includes storage hints, comments, the auto-increment starting value and row format. Inherited options are omitted from CREATE TABLE.
- Right-click a table and choose Alter Table, or open Options in the structure inspector. Changing the default normally affects new columns. Converting existing character columns may rebuild or lock the table and change column types. Column edits support a form and the original definition. Review the SQL draft and its transaction impact before execution.
- Right-click a base table row to edit or duplicate it. Defaults, NULL, empty strings and bytes are distinct. Review & Run checks the schema in the current session and refreshes up to 1,000 rows after the write. An affected row count does not establish that your transaction has committed. If the receipt is lost, check Messages and verify the outcome before any retry.
- Shift-click selects a rectangle. Use ⌘C to copy, ⇧⌘C to include column names, or ⌘V to review an insert. In external TSV an unquoted `\N` represents NULL. The quoted value `"\N"` is literal text. Copies between SQLPier views preserve binary data and SQLite number types. For generated columns, select only writable fields or copy a whole SQLPier row with matching column names. The 4 MiB row check uses known values. Verify the results of defaults, triggers and server-side conversions after execution.
- In split view, compare the current filtered pages by whole rows, primary key or a chosen column. The comparison preserves duplicate counts and distinguishes NULL, empty strings, numbers and bytes.

- Select multiple rows in a dedicated table tab and right-click a column to preset NULL, empty text, empty bytes or a MySQL default. Review the SQL and expected row count before applying.
- In Structure, right-click a field to change column order or a supported MySQL secondary index to edit its key parts, prefix lengths and direction. Review the ALTER TABLE draft before running, then refresh the table definition.

### Large values, batch edits and files

- Double-click to load a large field on demand. For values over 4 MiB, page through text or hex, jump to a page, or save all the original bytes. The cached value belongs to its result. Markers never stand in for data during export, copy or SQL generation.
- In a dedicated table tab, select up to 100 rows of a base table to change multiple fields together. Primary keys and generated columns stay locked. Review the key and old value predicates. Concurrent changes may cause only part of the selection to match. Check the affected count and the refreshed rows.
- Choose a delimiter, quoting, NULL marker, header, skipped records and import method. Automatic decoding accepts UTF-8 and BOM-marked UTF-16. GB18030, Big5 and other encodings can be selected manually. Inspect the mapping before opening an editable SQL draft. The input limit is one million cells. Preview shows the first 100 rows and 40 columns. REPLACE can delete an existing row.
- Select columns and export the selection, the filtered page or all cached pages without repeating the original query. Formats include CSV, TSV, JSON, SQL, Markdown, HTML, XML and Excel 2003 XML. Each batch can load up to 64 MiB. Reduce the number of columns or save a single large value from the field viewer.
- CSV and TSV protect formula-like text with a leading apostrophe. Imports treat `base64:` values as text. Export SQL to preserve binary types. Use an external client for SQL files of 8 MiB or more.

## MCP and service

Use the menu bar icon to hide the workbench, restore the same window, manage connections or open MCP settings. Hiding keeps drafts and selections. Closing the last window releases its sessions. With the menu bar icon enabled, hiding to the menu bar or closing the last window hides SQLPier from the Dock. Restoring the workbench or opening Settings brings it back. Turning off the menu bar icon in General keeps SQLPier in the Dock. Quitting with ⌘Q removes the menu bar icon and leaves the independent service available to authorized clients.

Open SQLPier → Settings (⌘,) → MCP service → Connection access. Search by name, account, address or environment. Check individual connections or select all visible rows. Enable or disable the selection and review the targets before confirming. The app verifies saved changes. Grants survive closing the window and restarting the app or service. Temporary passwords need unlocking after the service restarts. Changing the account or host clears the grant. Use a dedicated read-only account. The account's grants define what clients may read. Column masking is a convenience and cannot protect aliases, derived values or sensitive records. Copy the stdio configuration into your MCP client. No login item is registered. The user service can run after the app exits.

Choose **Client access → Copy Example Prompt** to get started. Ask your assistant to identify the shared connection and database, search for tables or columns, and inspect indexes and foreign keys. Select only the columns you need for a sample. The default sample size is five rows. Use `nextOffset` for larger catalogs. See [all 17 MCP tools and their results](PROTOCOL.md#mcp-clients).

```sh
CLI="dist/SQLPier.app/Contents/Helpers/sqlpier"
"$CLI" list
printf 'SELECT count(*) FROM orders' | "$CLI" query demo
"$CLI" audit
```

The example uses the local build. For an installed app, set `CLI` to `/Applications/SQLPier.app/Contents/Helpers/sqlpier`. To stop the service, finish transactions and close tabs before running `"$CLI" stop`.

Check ports, CA, SSH trust and database permissions when troubleshooting. Never share passwords or logs containing private data. See [protocol and limits](PROTOCOL.md).

## Build

See [Contributing](../CONTRIBUTING.md), [safety and privacy](../SECURITY.md) and [packaging](PACKAGING.md).

Use macOS 13 or later with Xcode (Swift 5.10 or later), Rust 1.89 or later and Python 3. From the project root, choose an unused output path and run the following commands.

```sh
bash scripts/build.sh dist/SQLPier.app
open dist/SQLPier.app
```

Run `cargo test --release --locked`, `swift test -c release` and `python3 scripts/check_plan.py --self-test` for local checks. The optional `--strict` check reports any outstanding acceptance items. See [Contributing](../CONTRIBUTING.md) for isolated integration, interface and database tests.
