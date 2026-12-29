# SQLPier

[简体中文](README.md) · [User guide](docs/USER_GUIDE.en.md) · [Menus and shortcuts](docs/MENUS.md) · [Contributing](CONTRIBUTING.md)

SQLPier is a native macOS workbench for **MySQL, MariaDB and SQLite**. Switch servers in one window, run SQL, inspect query plans and edit tables. The Swift and AppKit interface connects to a Rust service that also provides schema inspection, queries and optional bulk writes and table changes for MCP clients.

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/workspace-en-dark.png">
  <img src="docs/images/workspace-en-light.png" alt="SQLPier showing the orders table in the sidebar, a SQL editor and a grid of 100 sample orders">
</picture>

[Light screenshot](docs/images/workspace-en-light.png) · [Dark screenshot](docs/images/workspace-en-dark.png)

## Install a beta

SQLPier requires **an Apple silicon Mac running macOS 13 or later**. Download the `macOS-arm64.dmg` file and its matching `.dmg.sha256` file from [GitHub Releases](https://github.com/Digman/SQLPier/releases). In the download directory, run `shasum -a 256 -c SQLPier-VERSION-macOS-arm64.dmg.sha256`, replacing `VERSION` with the version in the filename, including any prerelease suffix. If the check reports `OK`, open the disk image, drag `SQLPier.app` to Applications and eject the image. For older releases distributed as an app ZIP, verify the matching `.zip.sha256` file and unzip the archive first.

The app uses ad hoc signing and has no Apple Developer ID signature or notarization. macOS may block the first launch. Verify the source of the download or build the app locally.

For in-app updates, install a release with **SQLPier → Check for Updates…** once. Under **Settings → General → Software Update**, automatic checks are on by default and beta releases are opt-in. Sparkle verifies the signed feed and DMG. You decide when to install. Finish queries and review transactions and unsaved changes before quitting. A separately started MCP service keeps running. A personal build made with `--local --updates` checks for new releases and offers a link to the release notes. Rebuild with the same signing identity to update it. With `--local` alone, the menu explains how to enable checks. See [release setup](docs/PACKAGING.md#sparkle-应用内更新).

## Build and run

You need macOS 13 or later, Xcode with Swift 5.10 or later, Rust 1.89 or later and Python 3. Local testing uses an Apple Silicon Mac. Run these commands from the project root. Choose a different output path if the app already exists.

```sh
bash scripts/build.sh dist/SQLPier.app
open dist/SQLPier.app
```

## Try the sample database

Choose **Try the Sample Database** to explore 1,250 orders without a server. Paste this query and press **⌘R** to rank four regions by revenue. Each demo tab has its own in-memory database. Closing the tab discards its changes.

```sql
SELECT region, COUNT(*) AS orders, ROUND(SUM(amount), 2) AS revenue
FROM orders
GROUP BY region
ORDER BY revenue DESC;
```

## Work with your own data

- **Connect.** Press **⌘K** to manage servers or open a SQLite file. Limit the visible databases, import favorites or [edit the connection file](docs/CONNECTION_LIBRARY.md). Ordinary connections allow writes by default. Configure TLS or SSH for remote servers.
- **Query.** Press **⌘R** for the selection or current statement and **⇧⌘R** to run the entire script. Each query tab has its own session.
- **Browse and edit.** Double-click a table to filter, sort and edit writable rows in **Table Data**. **Results** keeps the SQL output. Open **Structure** to inspect columns and indexes or copy the table definition.

## Connect an AI client

**stdio** is the default. Each client starts a `sqlpier mcp` bridge. To share one service across clients without separate bridges, enable **local HTTP** in **Settings → MCP Service → Client access**. HTTP is off by default. The old `sqlpier http [port]` command remains retired. See the [connection guide](docs/USER_GUIDE.en.md#mcp-and-service).

Open **Settings → MCP Service → Connection access**. Turn on **Allow access** for read-only queries. Turn on **Allow writes** to make bulk changes and edit table structures with `execute_sql`. These permissions apply to all MCP clients. Use account privileges for database-level restrictions. You can also limit reads to schema or samples. Copy your chosen configuration from **Client access**. Keep HTTP configurations private because they contain a bearer token. Keep the menu bar icon enabled to use MCP after closing the last window. ⌘Q stops the service started by this app. MCP clients cannot restart it.

Without MCP, the **Query** menu lets you preview redacted context or import a draft from the clipboard. Drafts open in a new tab and wait for you to run them.

Once a connection is authorized and unlocked, MCP connects on demand through the running service. No database window or editor tab is required. Run `sqlpier serve` to keep a standalone service available independently of the desktop app.

With MCP, start by listing authorized connections and available databases. Search for a table, inspect columns and indexes, then sample only the columns you need. Use `count_rows` for an exact row count or bind filters with `params` in `run_query`. Use `run_query(statements)` for multiple result sets or `execute_sql(statements)` to preview and commit a same-database transaction. See [MCP tools and arguments](docs/PROTOCOL.md#mcp-clients) and [data and privacy](SECURITY.md).

## Development and distribution

[Design](docs/DESIGN.md) · [Localization](docs/LOCALIZATION.md) · [Test coverage](docs/PLAN.md) · [Verification](docs/VERIFICATION.md) · [Packaging](docs/PACKAGING.md)

## License

SQLPier’s code, documentation, icons and design assets are available under the [MIT License](LICENSE). Keep the copyright and permission notices when redistributing them. Third-party components retain their own licenses. See the [dependency list](docs/DEPENDENCIES.md) and [third-party notices](THIRD_PARTY_NOTICES.txt).
