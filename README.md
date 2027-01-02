<div align="center">

<img src="webapp/public/images/berrydb-logo.png" alt="BerryDB logo" width="96" height="96" />

# BerryDB

A native database client for macOS, written in Swift and AppKit.

<b>10 database engines</b> · no Electron · open-source core

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
[![macOS](https://img.shields.io/badge/macOS-15.0%2B-000000?logo=apple&logoColor=white)](https://apple.com/macos)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?logo=swift&logoColor=white)](https://swift.org)

[Website](https://db.berryhub.app) · [Docs](https://db.berryhub.app/docs) · [Releases](https://github.com/berry-apps/berrydb-desktop/releases) · [Contributing](#-contributing)

</div>

![A schema opened as a diagram: relationships without a foreign key are added as dashed lines, and the page of a table lists the functions and triggers that use it](docs/images/diagram.gif)

BerryDB opens PostgreSQL, MySQL, MariaDB, SQLite, libSQL, SQL Server, Redis, Valkey, MongoDB, DynamoDB, Elasticsearch and Qdrant in one window. It is made for databases you did not design yourself:

- **See how tables connect**, also where nobody declared a foreign key.
- **See what uses a table** before you change it: functions, procedures, triggers and views.
- **Compare two schemas**, and get the script for the difference.
- **Keep production safe**: read-only connections, a confirmation before each write if you want one, and an undo for the last save.

## Try it

```sh
brew install --cask berry-apps/tap/berrydb
```

It needs macOS 15 or later on Apple Silicon. Without a database at hand, choose **Open Sample Database** in the empty connection list. There is also a [DMG](#option-2-download-pre-built-dmg), and you can [build from source](#option-3-build-from-source).

This repository is the core of the app, under the Apache License 2.0. From version 1.5.0 the download also has screens whose source is not published; see [License](#-license--third-party-notices).

## Want to help?

- **Found a bug, or something is confusing?** [Open an issue](https://github.com/berry-apps/berrydb-desktop/issues/new/choose).
- **Looking for a first change?** Start with a [good first issue](https://github.com/berry-apps/berrydb-desktop/issues?q=is%3Aissue+is%3Aopen+label%3A%22good+first+issue%22), then [your first pull request](CONTRIBUTING.md#your-first-pull-request).
- **Something larger?** Issues marked [help wanted](https://github.com/berry-apps/berrydb-desktop/issues?q=is%3Aissue+is%3Aopen+label%3A%22help+wanted%22) need a second pair of hands. libSQL support [came from a contributor](https://github.com/berry-apps/berrydb-desktop/pull/119).

---

## ✨ Key Features

### ⚡ Native, No Electron
- **Fast Launch**: A window is on screen about 0.85s after a cold start — no Chromium runtime, no NodeJS backend overhead.
- **Streaming Data Grid**: A view-based AppKit `NSTableView`. Rows arrive in batches while the query is still running, and only the rows on screen get cell views.
- **Bounded by Default**: Results are capped at 1,000 rows; raise the limit or turn it off when you need more. Every row you load is kept in memory.

> Launch time measured on an Apple M1 (16GB, macOS 26.6.2) with a release build. Run `scripts/measure-performance.sh` to reproduce it on your own machine — it reports process spawn and first window separately, because they are not the same number.

### 🗄️ Multi-Engine Database Support
Connect to SQL, NoSQL, Key-Value, and Vector databases all in a unified native workspace:
- **Relational / SQL**:
  - **PostgreSQL**: Native wire protocol (`PostgresNIO`), query cancellation via `pg_cancel_backend`, SSL/TLS.
  - **MySQL & MariaDB**: Native driver (`MySQLNIO`), `caching_sha2_password` (with TLS on) and `mysql_native_password`, SSL/TLS, `KILL QUERY`.
  - **SQLite**: Direct embedded driver via `libsqlite3`, opens WAL-mode databases.
  - **libSQL**: libSQL servers (`sqld`) over the Hrana 3 HTTP protocol, from a `libsql://`, `https://` or `http://` URL. TLS follows the URL scheme, and an auth token is sent over plain `http://` only to a loopback host. No SSH tunnel.
  - **Microsoft SQL Server**: TDS protocol via dynamically linked FreeTDS (`libsybdb`). Requires SQL Server 2012 or later; BerryDB refuses to connect to SQL Server 2008 R2 and older.
- **In-Memory & Key-Value**:
  - **Redis & Valkey**: Valkey-Swift driver, key browser with a tree of prefixes, values and expiry edited in place, viewers for Strings, Hashes, Lists, Sets, Sorted Sets, and Streams, a command console, and a view of the server with its clients and slow commands.
- **Document & Cloud NoSQL**:
  - **MongoDB**: Collection browser, JSON document editor, custom filter syntax, and Replica Set support.
  - **AWS DynamoDB**: PartiQL in the SQL editor, a form or JSON to query, scan and write items without it, item inspection, and AWS SigV4 authentication.
- **Vector & Full-Text Search**:
  - **Elasticsearch**: Index browser, searches with their aggregations, ES|QL (Elasticsearch 8.11 or later) in a result grid, and JSON document insert/edit/delete.
  - **Qdrant**: Collection browser with a column for each vector, and searches by a named, sparse or multiple vector or by a similar point (Qdrant 1.10 or later).

### 🔒 Keychain & Connection Security
- **Keychain secrets**: Passwords, API keys, SSH passwords, and SSH key passphrases are stored in the macOS Keychain, except those of an SSH connection set to ask every time. SSH private keys stay in their own files; BerryDB stores only the path and a bookmark that lets it open the file.
- **Built-in SSH tunnels**: Passwords, private keys, certificates, keys of your SSH agent and one-time codes, also through jump hosts, with hosts taken from `~/.ssh/config` if you like. A dropped tunnel comes back without closing tabs. [How SSH works in BerryDB](docs/ssh.md) has the details and the limits.
- **TLS/SSL Encryption**: Verify modes, a custom CA, and client certificates for PostgreSQL and MySQL; TLS on/off with system trust for MongoDB, Redis, Elasticsearch, Qdrant, and DynamoDB; libSQL takes TLS from its URL scheme.

### 🤖 Intelligent AI SQL Copilot
- **Context-Aware SQL Generation**: Turn natural language into SQL; the assistant reads your schema through tools.
- **Query Explanation & Tuning**: `EXPLAIN` analysis, bottleneck detection, and index recommendations.
- **Chat with Your Database**: Ask questions about your schema, tables, and relationships directly inside the integrated AI panel.
- **Where the AI runs**: In cloud mode (free trial, then prepaid AI credit; no subscription), your questions with the conversation so far, the database type, your schema, what your open tabs show, recent queries from the query history, and the results of queries the assistant runs (up to 100 rows each) are sent to BerryDB's AI service. The schema includes the names and definitions of tables, views and columns: default values, check conditions, row security policies, comments, and the SQL of views, rules and triggers. The app lists everything before you turn the assistant on. Values in statements of other sessions are left out, and table sample rows and the rows open in a tab are shared only if you turn that on. On macOS 26 with Apple Intelligence you can switch to Apple's on-device model for free; its turns send nothing to BerryDB's service, so the assistant's search of earlier conversation does not cover them. If you switch back to cloud mode in the same conversation, the earlier messages go with your next question as context.
- **What runs without asking**: Read-only queries the assistant writes run automatically unless you turn off *Auto-run safe SELECTs*; anything that changes data needs your approval. On PostgreSQL, MySQL/MariaDB, and SQLite, a query that runs without asking goes through a separate read-only connection, so the database itself refuses a write; on SQL Server and DynamoDB, BerryDB's own read-only check is the only one. When the read-only connection can't take a query, the approval card shows why. AI is off by default on connections marked as production.

### 🔌 Schema for Coding Agents (MCP)

[![berry-apps/berrydb-desktop MCP server](https://glama.ai/mcp/servers/berry-apps/berrydb-desktop/badges/score.svg)](https://glama.ai/mcp/servers/berry-apps/berrydb-desktop)

- **Local MCP helper**: Claude Code, Codex, and Antigravity can start `berrydb-mcp`, a helper inside BerryDB.app, to read the schema BerryDB has cached for the connections you choose: tables, columns, keys, indexes, relationships, the schema graph, and ER diagrams as Mermaid or DBML text. Here BerryDB is the MCP server and your coding agent is the client.
- **Schema without a connection**: The helper opens BerryDB's local store read-only; the schema tools never connect to your databases or read connection passwords.
- **Live reads, off by default**: For PostgreSQL, MySQL/MariaDB, and SQLite connections you can turn on **Live reads** per connection in Settings → AI Agents. The agent then gets `berrydb_execute_read_query`, which runs one SQL statement in a read-only transaction (SQLite: `query_only`), so the database itself refuses a write; a read policy also turns away risky statements before they reach the server. Each read has a row, size, and time limit (production-labeled connections get stricter ones), and one agent session runs at most four reads at once. You can hide columns by name, which is best effort: only database column privileges keep a column from being returned. A read-only database user is recommended, and a read replica for production: if the user can write, BerryDB warns you before live reads turn on and asks you to acknowledge it; on a production-labeled connection it refuses instead. Live reads on a production-labeled connection also expire: you choose 1 hour, 8 hours, 24 hours (the default) or 7 days when you turn them on and renew them in the same place, and `berrydb_list_connections` reports the time as `live_read_until`. On MySQL/MariaDB a user with the `FILE` privilege can write files on the server even inside a read-only transaction; only the read policy and the server's `secure_file_priv` stop that. On a DynamoDB connection, **Live reads** give the agent `berrydb_dynamodb_query` instead: one `Query` per call on a partition key, never a `Scan`, with the same item, size, and time limits. BerryDB can't check the connection's IAM permissions, so use an access key limited to `dynamodb:ListTables` (used to check the connection when it opens), `dynamodb:DescribeTable` and `dynamodb:Query` on the tables the agent may read. `ListTables` can't be limited to tables, so it needs `"Resource": "*"`; What `ListTables` returns is never passed to the agent; the schema tools serve only the stored schema of the connections you assigned to the project. DynamoDB live reads don't work through an SSH tunnel. Tool calls made for the project are listed under **Recent Activity** in its settings (the newest 100), with no query text or rows. Query digests in that list's file are keyed, so a recipient of the file cannot recover or confirm a query or key value.
- **Where the data goes**: Whatever the tools return, schema or rows, goes to the agent and from there to that agent's model provider.

### 📊 Database Intelligence & ER Diagrams
- **Mermaid Diagrams**: The AI assistant can draw Mermaid diagrams, such as an ER diagram of your schema, and open them in a tab.
- **Table Analytics & Health**: On-demand table sizing, index usage statistics, and row count estimations.
- **Persistent Query History**: Searchable query log with execution duration, row counts, and one click to open a statement in a new SQL tab.

### ✏️ Pro Query Editor & Inline Data Editing
- **Atomic Inline Editing**: Edit cells directly in the grid (the result needs a primary key); staged edits are written in one transaction when you apply them. DynamoDB saves them one at a time; if one is refused, the grid says which were saved and keeps the others staged.
- **Code Editor**: SQL syntax highlighting, completion for keywords, tables, columns, and aliases, and multiple editor tabs.
- **Query Cancellation**: Cancel long-running queries (PostgreSQL, MySQL, SQLite).

---

## 📊 Database Compatibility Matrix

| Database Engine | Driver / Protocol | Direct Connection | SSH Tunnel | Inline Grid Edit | Schema Browser |
| :--- | :--- | :---: | :---: | :---: | :---: |
| **PostgreSQL** | Pure Swift (`PostgresNIO`) | ✅ | ✅ | ✅ | ✅ |
| **MySQL / MariaDB** | Pure Swift (`MySQLNIO`) | ✅ | ✅ | ✅ | ✅ |
| **SQLite** (3.x) | Embedded (`libsqlite3`) | ✅ | N/A | ✅ | ✅ |
| **libSQL** | Hrana 3 over HTTP(S) | ✅ | ❌ | ✅ | ✅ |
| **Microsoft SQL Server** | FreeTDS (`libsybdb`) | ✅ | ✅ | ✅ | ✅ |
| **Redis / Valkey** | Pure Swift (`valkey-swift`) | ✅ | ✅ | ✅ (KV Editor) | ✅ (Keyspace) |
| **MongoDB** | Pure Swift (`MongoWireClient`) | ✅ | ✅ | ✅ (JSON Edit) | ✅ (Collections) |
| **AWS DynamoDB** | AWS REST + SigV4 | ✅ | Self-hosted endpoint only | ✅ | ✅ (Tables) |
| **Elasticsearch** | REST Client | ✅ | ✅ | ✅ (JSON Edit) | ✅ (Indices) |
| **Qdrant** | REST Client | ✅ | ✅ | ✅ (JSON Edit) | ✅ (Collections) |

Integration tests target PostgreSQL 16, MySQL 8.4, MariaDB 11.8, SQL Server 2022, MongoDB 7, Valkey 9.2, Elasticsearch 9.5, Qdrant 1.10, dynamodb-local 3.3, and libSQL server (`sqld`) 0.24 (see `Tests/docker/compose.yml`). A smoke test (connect, version, read and write) also runs against the newest release of each line: PostgreSQL 19, MySQL 9.7 and 26.10, MariaDB 13.1, SQL Server 2025, MongoDB 9.0, Elasticsearch 9.6 and Qdrant 1.20. Other versions may work but are not tested.

---

## 🚀 Installation & Quick Start

### Option 1: Via Homebrew (Recommended)

Install BerryDB in a single command using the official Homebrew tap:

```sh
brew install --cask berry-apps/tap/berrydb
```

Or add the tap first and install:

```sh
brew tap berry-apps/tap
brew install --cask berrydb
```

### Option 2: Download Pre-built DMG

1. Download the latest release `.dmg` from [download-db.berryhub.app/BerryDB-latest.dmg](https://download-db.berryhub.app/BerryDB-latest.dmg) (or from [GitHub Releases](https://github.com/berry-apps/berrydb-desktop/releases/latest)).
2. Open the `.dmg` file and drag **BerryDB.app** into your **Applications** folder.
3. Launch BerryDB from Spotlight (⌘Space) or Launchpad.

From version 1.5.0, the download is this source plus screens that are not open source. See [License](#-license--third-party-notices).

> **System Requirements**: macOS 15.0 (Sequoia) or later. Apple Silicon only (M1/M2/M3/M4).

### Option 3: Build from Source

BerryDB uses the standard Swift Package Manager (SPM) and `make`. A build from this source is the open-source core, without the additional screens that the download has from version 1.5.0.

#### Prerequisites
- macOS 15.0 or higher
- **Xcode 16.0+** (with Swift 6 toolchain)
- **FreeTDS library**: `brew install freetds` (required for FreeTDS / SQL Server C headers)

#### Build Steps
```sh
# 1. Clone repository
git clone https://github.com/berry-apps/berrydb-desktop.git
cd berrydb-desktop

# 2. Setup local development configuration
cp .env.example .env

# 3. Build debug bundle and launch application
make run
```

#### Available Make Commands
| Command | Description |
| :--- | :--- |
| `make run` | Build debug app bundle, package into `dist/BerryDB.app`, and launch. |
| `make watch` | Watch for file changes, auto-rebuild, and reload application. |
| `make test` | Run the complete Swift unit and integration test suite. |
| `make app` | Build optimized release application bundle in `dist/BerryDB.app`. |

---

## 🎯 User Guide

### 1. Adding a Database Connection
1. Click **New Connection** (⇧⌘N) or select the `+` button in the sidebar.
2. Choose your database type (PostgreSQL, MySQL, SQLite, Redis, MongoDB, SQL Server, etc.).
3. Enter your connection credentials (Host, Port, User, Password, Database).
   - *Optional*: Toggle **SSH Tunnel** to route traffic through an SSH server. Under **Jump Hosts** on the same tab, add the servers to pass through on the way, in order; the arrows reorder them.
   - *Optional*: Toggle **SSL/TLS** for secure encrypted connections.
4. Click **Test Connection** to verify connectivity, then click **Save**. Passwords are encrypted securely in your macOS Keychain.

### 2. Navigating the Schema
- Use the sidebar schema tree to browse tables, views, functions, procedures, and triggers; **Quick Info** shows columns, keys, and indexes.
- Right-click a table for **Open Data**, **Edit Table…**, **Show DDL**, or **Quick Info**. The last two open one tab with the table's structure, size, and definition; its foreign keys lead to the other tables.
- **Database** → **Routines…** lists functions, procedures, and triggers with the tables they use; the tab of a table lists those that use it.

### 3. Writing Queries & Using the AI Copilot
- Press **⌘T** to open a new query editor tab.
- Type SQL queries with keyword completion, then press **⌘Return** to execute.
- Open the **AI Assistant** panel (or press **⌘J**):
  - Type a natural language prompt, e.g. *"Show top 10 customers by revenue this month"* or *"Find slow queries and suggest index optimization"*.
  - The assistant writes proposed SQL into the active editor tab. Before running a statement itself, it asks you to **Run** or **Deny**; read-only queries run automatically unless you turn off *Auto-run safe SELECTs*. On PostgreSQL, MySQL/MariaDB, and SQLite they run on a separate read-only connection; when that isn't possible, for example inside an open transaction, the card asks you instead and says why.
  - On a query plan, the insights, the graph explorer, the schema history and the list of processes, **Ask…** (or **⇧⌘J**) offers questions about what is on the screen or selected, and shows the text before it is sent: names and counts, with the values left out.

### 4. Editing Data Directly in the Grid
- Double-click a cell in the data grid to edit it inline (the result needs a primary key).
- Edited values show in orange and deleted rows are dimmed. Use the **Apply** (✓) or **Discard** button in the status bar to commit them in one transaction (one at a time on DynamoDB) or revert.

### 5. Connecting Coding Agents (MCP)
1. Run BerryDB from your **Applications** folder, and open each connection you want agents to see once, so BerryDB caches its schema. Connections marked as production are not cached.
2. Open **Settings** (⌘,) → **AI Agents** → **New Project…**. Name the project, turn on **Enabled**, add the repositories it covers under **Workspace Folders**, turn on its connections, and click **Save**.
3. Copy your agent's command from the project's **Agent Setup** section and run it once in Terminal. For Claude Code it looks like this:
   ```sh
   claude mcp add --scope user berrydb -- '/Applications/BerryDB.app/Contents/Helpers/berrydb-mcp'
   ```
4. Start a new agent session in one of those folders and ask the agent to call `berrydb_status`. If macOS asks whether `berrydb-mcp` may use a key in your login keychain, choose **Always Allow**.

5. To let the agent run read queries, open the project, turn on **Live reads** for a connection, review its redacted columns (attributes, on DynamoDB), acknowledge any privilege warning (on a production-labeled connection a database user that can write is refused instead), for a production-labeled connection confirm the production notice and choose how long live reads stay on (24 hours by default; renew them here when they expire), and click **Save**. The agent's next session lists `berrydb_execute_read_query`, or `berrydb_dynamodb_query` for a DynamoDB connection. Its first read on a connection reads that connection's secrets from your Keychain, so macOS may ask once for each of them whether `berrydb-mcp` may use it; choose **Always Allow**. The read waits for your answer and fails if you have not answered within 15 seconds.

Only add connections whose schema and data you are willing to share: what the tools return, including query rows, goes to the agent's model provider. Per-repository entries, status reasons, and current limits are in the [Coding Agents (MCP) guide](https://db.berryhub.app/docs#coding-agents).

---

## ☕ Support the Project (Donate)

BerryDB is free and open source for everyday database work: connecting, browsing, editing, querying, diagrams, schema comparison, query plans and server activity. The cloud AI assistant uses paid credit. From version 1.5.0, some screens of the download, such as the export of a database specification, come with AI credit and do not spend it. If BerryDB saves you time, enhances your workflow, or replaces expensive subscription tools, consider buying the creators a coffee:

<div align="center">

[![Buy Me A Coffee on Ko-fi](https://img.shields.io/badge/Ko--fi-Support_Development-FF5E5B?style=for-the-badge&logo=ko-fi&logoColor=white)](https://ko-fi.com/dautay)

### 👉 **[https://ko-fi.com/dautay](https://ko-fi.com/dautay)**

Your support helps cover Apple Developer program fees, maintain server infrastructure, and fuel continuous feature development!

</div>

---

## 🤝 Contributing

[CONTRIBUTING.md](CONTRIBUTING.md) has the setup, a short path for a first pull request, and the rules the code follows. Small pull requests and partial ones are welcome. For a larger change, please open an issue first, so that nobody builds the same thing twice.

---

## 📄 License & Third-Party Notices

The source in this repository is licensed under the **[Apache License 2.0](LICENSE)**, free for personal and commercial use.

From version 1.5.0, the app you download also has screens whose source is not published. They come with AI credit, and using them does not spend it. Everything in this repository stays open source under the Apache License 2.0. A build from this source does not have those screens.

For detailed third-party attributions and compliance (including LGPL-2.1 dynamic linking compliance for FreeTDS), please refer to **[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)**.

---

If BerryDB is useful to you, a star helps other people find it.
