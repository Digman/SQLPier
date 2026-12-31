<p align="center">
  <img src="design-system/art/AppIcon.png" width="128" height="128" alt="SQLPier">
</p>

<h1 align="center">SQLPier</h1>

<p align="center">
  <strong>A native macOS database client for MySQL, MariaDB and SQLite.</strong><br>
  Browse and edit tables on your Mac, run SQL in the terminal, and limit AI client access by connection and operation through MCP.
</p>

<p align="center">
  <a href="LICENSE"><img src="docs/images/badges/license.svg" alt="MIT License"></a>
  <a href="https://github.com/Digman/SQLPier/releases/latest"><img src="https://img.shields.io/github/v/release/Digman/SQLPier?display_name=tag&sort=semver" alt="Latest release"></a>
  <a href="https://github.com/Digman/SQLPier/actions/workflows/macos.yml"><img src="https://github.com/Digman/SQLPier/actions/workflows/macos.yml/badge.svg" alt="macOS build"></a>
  <img src="docs/images/badges/macos.svg" alt="macOS 13+ · Apple silicon">
  <img src="docs/images/badges/swift.svg" alt="Swift · AppKit">
  <img src="docs/images/badges/rust.svg" alt="Rust · Core">
</p>

<p align="center">
  <a href="README.md">简体中文</a> ·
  <a href="https://github.com/Digman/SQLPier/releases/latest">Download latest release</a> ·
  <a href="docs/USER_GUIDE.en.md">User guide</a> ·
  <a href="docs/CLI.md">CLI</a> ·
  <a href="docs/PROTOCOL.md#mcp-clients">MCP</a> ·
  <a href="docs/MENUS.md">Menus and shortcuts</a> ·
  <a href="CONTRIBUTING.md">Contributing</a>
</p>

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/workspace-en-dark.png">
  <img src="docs/images/workspace-en-light.png" alt="SQLPier showing the orders table in the sidebar, a SQL editor and a grid of 100 sample orders">
</picture>

[Light screenshot](docs/images/workspace-en-light.png) · [Dark screenshot](docs/images/workspace-en-dark.png)

## Why SQLPier

| Desktop workbench | Terminal CLI | Permission-scoped MCP |
| --- | --- | --- |
| A native AppKit interface to browse, filter, sort and edit table data, inspect schemas and indexes. | Run `sqlpier` interactively and choose table, JSON or Markdown output. Saved connections and permissions are shared with the desktop app. | Read-only by default. Limit access by connection and scope it to schemas or samples; use stdio or local HTTP for AI clients. |

## Try it in one minute

No database server required: open the app, choose **Try the Sample Database**, then press **⌘R** in the SQL editor to run the query below. The built-in sample contains **1,250 orders**, and each demo tab uses its own in-memory database.

```sql
SELECT region, COUNT(*) AS orders, ROUND(SUM(amount), 2) AS revenue
FROM orders
GROUP BY region
ORDER BY revenue DESC;
```

## Install SQLPier

SQLPier requires **an Apple silicon Mac running macOS 13 or later**. Download the `macOS-arm64.dmg` file and its matching `.dmg.sha256` file from [GitHub Releases](https://github.com/Digman/SQLPier/releases/latest). In the download directory, run `shasum -a 256 -c SQLPier-VERSION-macOS-arm64.dmg.sha256`, replacing `VERSION` with the version in the filename, including any prerelease suffix. If the check reports `OK`, open the disk image, drag `SQLPier.app` to Applications and eject the image. For older releases distributed as an app ZIP, verify the matching `.zip.sha256` file and unzip the archive first.

The app uses ad hoc signing and has no Apple Developer ID signature or notarization. macOS may block the first launch. Verify the source of the download or build the app locally.

For in-app updates, install a release with **SQLPier → Check for Updates…** once. Under **Settings → General → Software Update**, automatic checks are on by default and beta releases are opt-in. Sparkle verifies the signed feed and DMG. You decide when to install. Finish queries and review transactions and unsaved changes before quitting. A separately started MCP service keeps running. A personal build made with `--local --updates` checks for new releases and offers a link to the release notes. Rebuild with the same signing identity to update it. With `--local` alone, the menu explains how to enable checks. See [release setup](docs/PACKAGING.md#sparkle-应用内更新).

## Build and run

Build on Apple silicon with Xcode 27.3 (27C47, macOS SDK 27.3), Rust 1.101.0 and Python 3. With rustup, `rust-toolchain.toml` selects the Rust version. Run these commands from the project root. Choose a different output path if the app already exists. The built app still runs on macOS 13 or later.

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

## Use SQLPier in the terminal

Starting with 0.12.0, choose **Settings → General → Command Line → Install Command** to link `~/.local/bin/sqlpier` to the current app. Run `sqlpier -h` for an overview or `sqlpier query --help` for examples. Run `sqlpier` without arguments in a terminal to start an interactive session.

To try a source build without installing the link, run these commands from the project root. The `PATH` change lasts for the current shell.

```sh
export PATH="$PWD/dist/SQLPier.app/Contents/Helpers:$PATH"
sqlpier
```

Start with `\c demo` to connect to the built-in sample database. Type `\dt` to list tables, `\d orders` to inspect the schema and `SELECT COUNT(*) FROM orders;` to count the orders. Expect **1,250**. Use `\?` to browse help, `\? con*` to search commands, `\? SELECT` for SQL examples and `\q` to quit.

For your own connections, use `\l` to list favorites or `\l shop` to search. Check the name, environment and database, then type `\c #1` to connect to the entry marked `#1`. You can also choose an output format directly from your system shell.

```sh
sqlpier -c demo -e 'SELECT COUNT(*) AS orders FROM orders' --format json
sqlpier -c demo -e 'SELECT region, COUNT(*) AS orders FROM orders GROUP BY region' --format markdown
```

The CLI shares saved connections, unlock state and database permissions with the desktop app. Each session is independent. On a writable connection, ending interactive SQL with a semicolon executes it. One-shot queries are read-only. The dedicated write, export and kill commands require a preview and confirmation in the same process. See the [CLI reference and examples](docs/CLI.md).

## Grant AI clients access through MCP

Programs that can run local commands have the same database access as the desktop app. To limit an AI client to selected connections and operations, use MCP and restrict the client's access to local shell commands.

**stdio** is the default. Each client starts a `sqlpier mcp` bridge. To share one service across clients without separate bridges, enable **local HTTP** in **Settings → MCP Service → Client access**. HTTP is off by default. The old `sqlpier http [port]` command remains retired. See the [connection guide](docs/USER_GUIDE.en.md#mcp-and-service).

Open **Settings → MCP Service → Connection access**. Turn on **Allow access** for read-only queries. Turn on **Allow writes** to make bulk changes and edit table structures with `execute_sql`. These permissions apply to all MCP clients. Use account privileges for database-level restrictions. You can also limit reads to schema or samples. Copy your chosen configuration from **Client access**. Keep HTTP configurations private because they contain a bearer token. Keep the menu bar icon enabled to use MCP after closing the last window. ⌘Q stops the service started by this app. MCP clients cannot restart it.

Without MCP, the **Query** menu lets you preview redacted context or import a draft from the clipboard. Drafts open in a new tab and wait for you to run them.

Once a connection is authorized and unlocked, MCP connects on demand through the running service. No database window or editor tab is required. Run `sqlpier serve` to keep a standalone service available independently of the desktop app.

With MCP, start by listing authorized connections and available databases. Search for a table, inspect columns and indexes, then sample only the columns you need. Use `count_rows` for an exact row count or bind filters with `params` in `run_query`. Use `run_query(statements)` for multiple result sets or `execute_sql(statements)` to preview and commit a same-database transaction. See [MCP tools and arguments](docs/PROTOCOL.md#mcp-clients) and [data and privacy](SECURITY.md).

## Development and distribution

[Design](docs/DESIGN.md) · [Localization](docs/LOCALIZATION.md) · [Test coverage](docs/PLAN.md) · [Verification](docs/VERIFICATION.md) · [Packaging](docs/PACKAGING.md)

## License

SQLPier’s code, documentation, icons and design assets are available under the [MIT License](LICENSE). Keep the copyright and permission notices when redistributing them. Third-party components retain their own licenses. See the [dependency list](docs/DEPENDENCIES.md) and [third-party notices](THIRD_PARTY_NOTICES.txt).
