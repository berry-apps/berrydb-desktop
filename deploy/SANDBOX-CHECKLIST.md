# Sandboxed build: manual checklist

Unit tests run unsandboxed, so they cannot show what the App Sandbox denies.
Run this checklist on a release candidate before it ships: once for the
Developer ID build and once for the Mac App Store build.

## Before starting

- **Use a separate macOS user account.** The first launch of a sandboxed
  build has macOS move `~/Library/Application Support/BerryDB` into
  `~/Library/Containers/dev.berrydb.app` (`deploy/container-migration.plist`).
  The app then copies that folder into the group container
  `~/Library/Group Containers/CAJ8TACZKD.dev.berrydb`. Neither step is undone
  by deleting the app.
- **Prepare that account.** Before the sandboxed build first runs, install
  the last unsandboxed release, create one connection of each kind below and
  choose a SQLite file. This gives the account legacy data, legacy keychain
  items and bookmarks made outside the sandbox.
- **Keep a denial log open** in Terminal for the whole session:

  ```sh
  /usr/bin/log stream --style compact --predicate 'sender == "Sandbox"'
  ```

  Use `/usr/bin/log`: in zsh, a plain `log` can resolve to a shell builtin.
  The stream also shows other processes; a denial naming BerryDB, psql,
  pg_restore, berrydb-mcp, berrydb-ssh-supervisor, ssh, sleep, sqlite3,
  Autoupdate, Updater, env, node or python is a failure. A quiet log is not proof of success: a sandboxed test
  app was denied its SQLite side files with nothing printed in this stream.
  The expected result of each item decides.

## Developer ID build (DMG)

Install it from the DMG by dragging it into Applications.

| # | Check | Expected result |
|---|---|---|
| 1 | Open the DMG and launch the app from the mounted image. | The alert "Move BerryDB to Applications" tells the user to quit and drag the app. "Show in Finder" opens Applications and selects the app. With an installed copy already in Applications, it opens that copy and quits. |
| 2 | First launch over the legacy data (account prepared as above with a release that predates the application group, so the data was never copied into the group container). | Every connection, saved query and setting is there. `~/Library/Application Support/BerryDB` is gone. The group container holds `.migrated-from-legacy` and `store.sqlite`. |
| 3 | First launch on an account where an unsandboxed release with the application group already copied the data into the group container. | Data unchanged. A change made now (rename a connection) updates `store.sqlite` in the group container, not the copy moved into `~/Library/Containers/dev.berrydb.app`. |
| 4 | Connect to PostgreSQL, MySQL, SQL Server, MongoDB, Redis, Qdrant, Elasticsearch, DynamoDB and LibSQL; run one query each. | Each connects and returns rows. Passwords saved by the unsandboxed build are read without a keychain prompt. |
| 5 | Delete a connection whose password the unsandboxed build saved. | The connection disappears. `security find-generic-password -s <its service>` no longer finds the item. A sandboxed test app could read and update such an item but got `errSecInvalidOwnerEdit` (-25244) deleting it; an unsandboxed Developer ID build got the same. Record what happens. |
| 6 | Open a SQLite file in WAL mode (`PRAGMA journal_mode=WAL`) with no `-wal` or `-shm` next to it, insert a row, and keep the connection open. | The insert succeeds. `<file>-wal` and `<file>-shm` appear next to the database. |
| 6a | With that connection open, open a second tab or run an MCP read on the same file; disconnect and reconnect; insert again. | Every insert succeeds: each connection registers and removes its own presenters. |
| 7 | Open a SQLite file in rollback mode and insert a row. | The insert succeeds; `<file>-journal` appears during the write. |
| 8 | Repeat item 6 with files named `.db`, `.sqlite`, `.sqlite3` and `.db3`. | Each one writes. |
| 9 | Open the SQLite connection the unsandboxed build saved (its bookmark was made outside the sandbox). | It opens without asking for the file again. |
| 10 | Quit, rename that SQLite file in the Finder, reopen the connection. | It opens the renamed file. The profile shows the new path. A sealed MCP live-read grant on it shows as needing to be saved again. |
| 11 | SSH tunnel with each of these keys: an unencrypted OpenSSH key; an Ed25519 key with a passphrase from `ssh-keygen -t ed25519` 10.6 or later (32 bcrypt rounds by default); an ECDSA key with a passphrase from `ssh-keygen -t ecdsa`; an encrypted PEM key. Then one of the passphrase-protected keys with a wrong passphrase. | Each key connects through the tunnel. The wrong passphrase reports "The key passphrase is wrong." |
| 11a | SSH tunnel with an RSA key (a passphrase-protected OpenSSH key, then an encrypted PEM key) to a new bastion, once more to the same bastion, and to a server that offers only an RSA host key. Repeat the first with an Ed25519 key through a jump host that offers only an RSA host key. While a tunnel is open, `ps -o pid,ppid,pgid,stat,command -U "$USER" \| grep -e berrydb-ssh -e ssh-agent -e ssh-add -e "ssh -" -e "sleep 2147483647"` and `ls -l ~/Library/Containers/dev.berrydb.app/Data/tmp/bs-*`; then quit the app; then reopen it, connect, and `kill -9` the app. | Each connects: ssh signs in through the app's own agent, which checks that the peer is Apple's ssh in the tunnel's process group, so a Sandbox denial or a "Permission denied (publickey)" here means that check or the agent socket failed in the sandbox. While connected, ps lists the supervisor, one ssh per server of the route and one stopped (`T`) `sleep 2147483647` in the ssh's process group, and never an ssh-agent or ssh-add. The connection folder holds no `a0` or `a1` socket once the tunnel is open. After a quit, and within a few seconds of the kill, none of them remains. |
| 11b | Connect an RSA-key tunnel, note the supervisor's PID with the ps command of 11a, then `kill -9` the supervisor and the app in one command: `kill -9 <supervisor> <app>`. Run the ps command again, relaunch the app and run it once more. | Within a few seconds of the kill, and after the relaunch, no ssh, supervisor or `sleep 2147483647` remains. |
| 11c | SSH tunnel with an RSA key to a server with an RSA host key whose `sshd_config` allows only outdated algorithms: `KexAlgorithms diffie-hellman-group14-sha1`, `HostKeyAlgorithms ssh-rsa`, `Ciphers aes128-cbc` and `PubkeyAcceptedAlgorithms ssh-rsa`. Choose **Allow & Reconnect** at each question. Then choose **Revoke** under **Outdated Algorithms** on the connection's SSH tab and connect again. | Four questions come in turn: "Allow an Outdated Algorithm?" naming the server and `diffie-hellman-group14-sha1`, then `ssh-rsa`, then `aes128-cbc`, then "Allow SHA-1 RSA Sign-In?" naming the server and `ssh-rsa sign-in`; after the fourth the tunnel connects. After the revoke the first question comes back. The app runs `/usr/bin/ssh -Q` itself to list what ssh supports. If that run fails in the sandbox, the list is empty, so no question comes: the connect fails with "Connection failed: SSH: <server> offers no key exchange method the ssh of this Mac supports; it offers diffie-hellman-group14-sha1, …". The app keeps the empty list until it quits. |
| 11d | Connect once with an RSA key and once with an Ed25519 key, each to its own bastion, then give each server new host keys (`ssh-keygen -A` after removing its old ones) and connect again from the workspace. | Each reconnect is refused with a question showing the trusted and the new fingerprint; a plain "host key verification failed" error with the RSA key counts as a failure. **Trust New Key & Reconnect** connects, and the next connect does not ask again. Test Connection asks the same question. MCP reads fail with an error. |
| 11e | In Settings → SSH, choose `~/.ssh/known_hosts` with **Use File…**. Quit and reopen the app, and connect to a server that is listed there and was never opened in BerryDB. Then run `ssh-keygen -R` for some other host, which replaces the file, and connect to a second listed server. | Neither connection asks about the key, and Settings still shows the file and its number of keys. |
| 11f | In a new connection's SSH tab, choose **From SSH config file**, allow the `~/.ssh` folder, and choose a host whose key file is in that folder. Save, connect, quit, reopen and connect again. Then remove the permission in Settings → SSH and connect. | The first two connections work without another question. The last one says that BerryDB needs the folder and offers **Choose Folder…**. |
| 11g | SSH tunnel with an Ed25519 key and a certificate for it, both chosen with **Choose…**. Connect, quit, sign the key again (`ssh-keygen -s`, which replaces the certificate file), reopen and connect. Then replace the file by moving a new one over it (`mv new-cert.pub id_ed25519-cert.pub`), quit, reopen and connect. Then delete the certificate file and connect. | The first three connections work without another question, and the status of the tunnel shows the end of the new certificate each time. The last one names the missing certificate file. If the third fails with "cannot read the certificate", the bookmark of the replaced file no longer gives access. |
| 12 | TLS with a CA certificate, then with a client certificate and key. | Both connect. |
| 13 | Import a CSV file. Import a SQL file with "use the command-line client" on, then off. | All three imports complete. With the toggle on, the bundled or system client runs without a denial. |
| 14 | Restore a PostgreSQL dump (custom format, and one compressed with lz4 or zstd). | The bundled `pg_restore` runs and the restore completes. The Docker suite "pg_restore of lz4 and zstd archives" (`scripts/test-docker.sh`) already restores lz4 and zstd archives with the `pg_restore` the app ships, outside the sandbox; this row checks that the app starts it inside the sandbox and that its libraries load from the bundle. |
| 15 | Export CSV and SQL to a folder chosen in the save panel; run a backup. | The files are written. |
| 15a | Open the diagram of a table and choose Print…, then PDF > Save as PDF in the print dialog. Do the same in the tab of a Mermaid diagram of the assistant. | The print dialog opens with a preview of the whole diagram on one page. The file is written. Without the print entitlement, macOS says that the app does not support printing. |
| 16 | MCP from Claude Code with the app open: list tables, run a read query. | Both answer. |
| 17 | MCP from Claude Code with the app closed and "launch in background" on. | The app starts hidden, without a Dock icon or window, and the agent's call is answered. |
| 18 | `berrydb_status` from the agent. | It reports the release's version, not `dev`. |
| 18a | External MCP servers in the AI panel. Release builds ship an empty `Packages/BerryAI/Sources/Resources/mcp-allowlist.json`, so the menu is hidden; for this check, build with two entries added there, one launching `npx` (for example `@modelcontextprotocol/server-everything`) and one launching `uvx` or `python3` (for example `mcp-server-time`). Enable each in the AI panel's MCP servers menu and ask the assistant to call one of its tools. | Its tools are offered to the assistant and the call answers. If not, record the error from `/usr/bin/log show --last 5m --predicate 'subsystem == "dev.berrydb" AND category == "mcp-client"'`, any Sandbox denial naming env, node, npx, python or uv, and where the command is installed (`which npx uvx`). The app runs the command through `/usr/bin/env` with the PATH it was launched with and inside its sandbox, so a command under the home folder or one that writes outside the container may fail. |
| 19 | Sparkle update: point a test build at a local appcast with a newer signed version and choose Check for Updates. | The update downloads, installs and relaunches as the new version, without a denial. |
| 19a | On the owner's machine, after the first launch of a release that embeds the provisioning profile: `security find-generic-password -s dev.berrydb.db.<uuid>` for a saved connection, then connect with each saved connection. | The command no longer finds the legacy login-keychain item, because the secret moved to the data-protection keychain, and every saved connection connects with no Keychain prompt. |

`scripts/sandbox-gate.sh` runs the tunnel part of rows 11 to 11b without the app: a sandboxed, Developer ID signed tool that links BerryTunnel starts the bundled supervisor against the Docker bastions. `Tests/sandbox-gate/README.md` lists what it checks and what only the app can show, such as keys chosen in the open panel, quitting and relaunching the app, rows 11c and 11d, and the Mac App Store build. A passing gate does not replace these rows.

## Mac App Store build

Build with `BERRYDB_APP_STORE=1` (see `deploy/README.md`), sign it with
Apple Development and `deploy/BerryDB-AppStore.entitlements`, and run it
locally. The build carries `keychain-access-groups`, so a run signed with Apple Development needs a Mac development provisioning profile embedded in the app, or macOS kills it at launch. Repeat items 2 to 18a above, skipping 19 (no Sparkle). In addition:

| # | Check | Expected result |
|---|---|---|
| 20 | `codesign -d --entitlements - BerryDB.app` | No `mach-lookup` exception. |
| 21 | `berrydb_status` from the agent, with the store build's helper. | It reports the build's version, not `dev`. |
| 22 | Item 9 with the store build: a bookmark made by the Developer ID build. | It opens without asking for the file again, or asks once and then remembers. Record which. |
