<div align="center">

<img src="webapp/public/images/berrydb-logo.png" alt="BerryDB Logo" width="112" height="112" />

# BerryDB 🫐

### A Native Database Client Built for macOS

[![GitHub Stars](https://img.shields.io/github/stars/berry-apps/berrydb-desktop?style=for-the-badge&logo=github&color=gold)](https://github.com/berry-apps/berrydb-desktop/stargazers)
[![Homebrew](https://img.shields.io/badge/brew-berry--apps%2Ftap%2Fberrydb-orange?style=for-the-badge&logo=homebrew)](https://github.com/berry-apps/homebrew-tap)
[![macOS](https://img.shields.io/badge/macOS-15.0%2B-000000?style=for-the-badge&logo=apple&logoColor=white)](https://apple.com/macos)
[![Swift 6](https://img.shields.io/badge/Swift-6.0-F05138?style=for-the-badge&logo=swift&logoColor=white)](https://swift.org)
[![Zero Electron](https://img.shields.io/badge/Electron-0%25_Pure_Native-007ACC?style=for-the-badge)](https://db.berryhub.app)
[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg?style=for-the-badge)](LICENSE)
[![Donate via Ko-fi](https://img.shields.io/badge/Donate-Ko--fi-FF5E5B?style=for-the-badge&logo=ko-fi&logoColor=white)](https://ko-fi.com/dautay)

<p align="center">
  <b>Swift 6 + AppKit</b> • <b>10 database engines</b> • <b>AI SQL assistant</b> • <b>Open-source core (Apache 2.0)</b>
</p>

<p align="center">
  <a href="https://download-db.berryhub.app/BerryDB-latest.dmg"><b>Download .DMG (macOS 15+)</b></a> •
  <a href="https://db.berryhub.app"><b>Official Website</b></a> •
  <a href="https://github.com/berry-apps/berrydb-desktop/stargazers"><b>⭐️ Star on GitHub</b></a> •
  <a href="https://ko-fi.com/dautay"><b>☕ Donate on Ko-fi</b></a>
</p>

---

![BerryDB with the recorded changes of a schema, the dependencies of a table, and the SQL editor with its result](webapp/public/images/workspace-history.png)

![A schema of 141 tables as a diagram in BerryDB](webapp/public/images/schema-diagram.png)

</div>

<br/>

## 📖 Overview

**BerryDB** is a native database client for macOS developers, data engineers, and DBAs. It is built with **Swift 6, AppKit, and SwiftUI**, with no Electron: the data grid is an AppKit `NSTableView`.

Whether you're querying production PostgreSQL databases, inspecting Redis caches, managing MongoDB collections, exploring Qdrant vector spaces, or querying SQLite files locally, BerryDB keeps the grid responsive and every credential in the macOS Keychain.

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
- **Built-in SSH Tunneling**: Runs in-process on Apple's SwiftNIO SSH, so no external terminal session is needed. It signs in with a password, a private key, a certificate or a key of your SSH agent, and with an answer to what the server asks. A route on which every server signs in with a key, and one of them with an RSA key, a certificate or a key of your agent, starts on the macOS system `ssh`. When a server also wants a password or a one-time code, BerryDB signs in again in-process, and starts there until you quit; an agent that asks you to agree asks twice that first time. A route with a server that shares no algorithm with SwiftNIO SSH (such as a server with only an RSA host key), or that is trusted with its RSA host key, can run on the system `ssh` only, where no server can use a password or a one-time code.
  - **Keys**: OpenSSH or PEM (PKCS#1, SEC1, PKCS#8) private keys, with or without a passphrase; hardware security keys (FIDO) are not supported. BerryDB decrypts each key itself; the system `ssh` gets only the signatures it asks BerryDB for.
  - **Asked while connecting**: BerryDB asks for an SSH password or a key passphrase that is not saved, or that turned out to be wrong, and names the server and the key file. A password the server refuses is tried once. A connection can be set to ask every time; then nothing is kept in the Keychain, and one that drops waits until you sign in again. Work without a window, such as MCP reads, fails with a message instead. What a server asks by itself, such as for a one-time code, is shown as it asks it, and the answer is never saved.
  - **Certificates**: Next to a private key file you can choose the OpenSSH certificate your company signed for it; BerryDB suggests one named like `id_ed25519-cert.pub` beside the key and shows its identity, user names, signing authority and end. The file is read again for each sign-in, so a renewed certificate is used by itself. An expired, missing or wrong certificate stops the connection with a message that names the file; BerryDB does not sign in with the plain key instead. Certificates in an agent are not supported.
  - **SSH agent**: The SSH host and each jump host can sign in with a key that stays in your `ssh-agent`, chosen from its list by name, type and fingerprint. BerryDB asks the agent for the sign-in signature of that one key, with SHA-2 for RSA, and forwards the agent to no server. The App Store version cannot reach an agent and does not offer the choice.
  - **SSH config file**: A connection can take its SSH server from a `Host` in `~/.ssh/config`: address, port, user, key file, certificate and `ProxyJump`, with `Include`, patterns and `Match` read as OpenSSH 10.6 reads them. BerryDB reads the file again for each connection, never changes it, and never starts a program named in it: `ProxyCommand` and `Match exec` stop the connection with the line they stand on where they would decide it. Settings that BerryDB does not use are listed in the connection's SSH tab. In the App Store version you allow access to the `~/.ssh` folder once.
  - **Jump hosts**: A tunnel can pass through jump hosts before the SSH host (like OpenSSH's `ProxyJump`). Each server signs in with its own password or private key, and an error names the server it came from whenever the message identifies one. A route on the system `ssh` takes at most 15 jump hosts; the in-process engine sets no limit.
  - **Host keys**: Before BerryDB signs in to a server it has not seen, it shows the server's address, key type and SHA-256 fingerprint and asks. Nothing but the key exchange happens before that. A connection can be set to trust new servers without asking; a changed key is always asked about, with the trusted and the new fingerprint. On a route through the system `ssh`, BerryDB can ask about a changed key only when the output of `ssh` identifies the server and its new key. Test Connection asks the same questions. Work without a window, such as MCP reads, never accepts a new or a changed key. Settings → SSH lists the trusted servers, removes one, and exports the list in the format of `known_hosts`. A removed server is asked about again, whatever the connection's setting or your own `known_hosts` says. If you allow it there, BerryDB also reads your own `known_hosts`, never writes it, trusts a server listed with the same key, asks about one that is listed only with a key of another type and names that key, and refuses a key marked `@revoked`.
  - **Outdated algorithms**: An algorithm the system `ssh` no longer offers by default (an `ssh-rsa` host key signature, SHA-1 Diffie-Hellman key exchange, a CBC cipher, or signing in with an RSA key by a SHA-1 `ssh-rsa` signature) is used only for a server that offers nothing else, and BerryDB asks before using each outdated algorithm a server needs; the consent can be revoked in the connection's SSH settings. SHA-1 sign-in, asked about as `ssh-rsa sign-in`, is a question of its own: allowing the `ssh-rsa` host key does not allow it. Only a server that accepts no SHA-2 RSA signature, such as one older than OpenSSH 7.2, needs it.
  - **Key exchanges the server starts**: An SSH server may start a new key exchange at any time after the sign-in (RFC 4253, section 9, recommends one after each gigabyte or each hour, and OpenSSH's `RekeyLimit` sets when its server does). Tunnels on both engines carry on through it, and the data in flight is neither lost nor reordered.
  - **Reconnecting**: When the SSH connection drops, tabs and staged edits stay, and BerryDB signs in again by itself, also after sleep or a change of network. A statement that was running is never sent again. A COMMIT without an answer is reported as not known to be saved. A changed host key, a refused sign-in, or one that needs you, such as for a password that is not saved or an agent that asks, stops the tries at once; ten minutes without an answer stop them until the Mac wakes or changes networks. On the system `ssh` it can take about a minute after a wake until a dead connection is noticed. Connections through the same servers share one SSH connection, so a second database behind them opens without another sign-in. On the system `ssh` this needs OpenSSH 10.3 to 10.6 (`ssh -V`), and in the first minute after a wake or a change of network such a database signs in by itself; with any other version only connections to the same database server share one.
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

Contributions, issues, and feature requests are welcome!
1. Fork the repository.
2. Create your feature branch (`git checkout -b feature/AmazingFeature`).
3. Commit your changes (`git commit -m 'feat: add amazing feature'`).
4. Push to the branch (`git push origin feature/AmazingFeature`).
5. Open a Pull Request.

---

## 📄 License & Third-Party Notices

The source in this repository is licensed under the **[Apache License 2.0](LICENSE)**, free for personal and commercial use.

From version 1.5.0, the app you download also has screens whose source is not published. They come with AI credit, and using them does not spend it. Everything in this repository stays open source under the Apache License 2.0. A build from this source does not have those screens.

For detailed third-party attributions and compliance (including LGPL-2.1 dynamic linking compliance for FreeTDS), please refer to **[THIRD-PARTY-NOTICES.md](THIRD-PARTY-NOTICES.md)**.

---

## ⭐️ Support the Project

If you find BerryDB useful, please consider giving it a **star on GitHub**! It helps more developers discover the tool and supports continuous open-source development.
