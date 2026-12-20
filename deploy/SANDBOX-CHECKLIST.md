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
| 11 | SSH tunnel with each of these keys: an unencrypted OpenSSH key; an Ed25519 key with a passphrase from `ssh-keygen -t ed25519` 10.6 or later (32 bcrypt rounds by default); an ECDSA key with a passphrase from `ssh-keygen -t ecdsa`; an encrypted PEM key. Then one of the passphrase-protected keys with a wrong passphrase. | Each key connects through the tunnel. The wrong passphrase reports "The key passphrase is wrong." Verified without the app on macOS 27.3 (26C62), signed with Developer ID, by `scripts/sandbox-gate.sh` (`Tests/sandbox-gate/README.md`): a sandboxed tool linking BerryTunnel connected on the in-process engine with an unencrypted Ed25519 key, an Ed25519 key with 32 bcrypt rounds, an ECDSA P-256 key with a passphrase and an encrypted PKCS#8 ECDSA key, and a wrong passphrase reported "The key passphrase is wrong." Still to check with the app: keys chosen in the open panel and read through their bookmarks. |
| 11a | SSH tunnel with an RSA key (a passphrase-protected OpenSSH key, then an encrypted PEM key) to a new bastion, once more to the same bastion, and to a server that offers only an RSA host key. Repeat the first with an Ed25519 key through a jump host that offers only an RSA host key. While a tunnel is open, `ps -o pid,ppid,pgid,stat,command -U "$USER" \| grep -e berrydb-ssh -e ssh-agent -e ssh-add -e "ssh -" -e "sleep 2147483647"` and `ls -l ~/Library/Containers/dev.berrydb.app/Data/tmp/bs-*`; then quit the app; then reopen it, connect, and `kill -9` the app. | Each connects: ssh signs in through the app's own agent, which checks that the peer is Apple's ssh in the tunnel's process group, so a Sandbox denial or a "Permission denied (publickey)" here means that check or the agent socket failed in the sandbox. While connected, ps lists the supervisor, one ssh per server of the route and one stopped (`T`) `sleep 2147483647` in the ssh's process group, and never an ssh-agent or ssh-add. The connection folder holds no `a0` or `a1` socket once the tunnel is open. After a quit, and within a few seconds of the kill, none of them remains. Verified without the app on macOS 27.3 (26C62) with OpenSSH 10.6p1, signed with Developer ID, by `scripts/sandbox-gate.sh`: the bundled supervisor, signed with `deploy/pg-tool.entitlements`, ran `/usr/bin/ssh` in the sandbox (`sandbox_check` was 1 for the tool, the supervisor, ssh and sleep). An RSA OpenSSH key signed in through the agent to a new bastion and again to the same one, an RSA OpenSSH key and an encrypted PEM RSA key to an RSA-host-key-only bastion, and an Ed25519 key through an RSA-host-key-only jump host on the system ssh. ps listed what this row expects, and lsof showed `/usr/bin/ssh` as the executable of each ssh; the connection folder held no agent socket; no argument, environment variable or file of the container held the passphrase or the decrypted key. A process other than ssh, and Apple's ssh outside the tunnel's process group, were both refused by the agent. Closing the tunnel, or `kill -9` of the tool, left no process. The tool's container could not be listed from a non-interactive shell ("Operation not permitted"; the system policy denies reading another app's container), so the tool listed and scanned it itself; the `ls -l` of this row needs a terminal allowed to access other apps' data. Still to check with the app: quitting and relaunching it, and the Mac App Store build. |
| 11b | Connect an RSA-key tunnel, note the supervisor's PID with the ps command of 11a, then `kill -9` the supervisor and the app in one command: `kill -9 <supervisor> <app>`. Run the ps command again, relaunch the app and run it once more. | Within a few seconds of the kill, and after the relaunch, no ssh, supervisor or `sleep 2147483647` remains. Verified without the app on macOS 27.3 (26C62) by `scripts/sandbox-gate.sh`: `kill -9` of the supervisor and of the sandboxed tool that started it left no ssh, supervisor or sleep within 5 seconds. The connection folder `bs-*` stays in the container's `tmp`. It holds no secret. Still to check with the app: the relaunch. |
| 12 | TLS with a CA certificate, then with a client certificate and key. | Both connect. |
| 13 | Import a CSV file. Import a SQL file with "use the command-line client" on, then off. | All three imports complete. With the toggle on, the bundled or system client runs without a denial. |
| 14 | Restore a PostgreSQL dump (custom format, and one compressed with lz4 or zstd). | The bundled `pg_restore` runs and the restore completes. |
| 15 | Export CSV and SQL to a folder chosen in the save panel; run a backup. | The files are written. |
| 16 | MCP from Claude Code with the app open: list tables, run a read query. | Both answer. |
| 17 | MCP from Claude Code with the app closed and "launch in background" on. | The app starts hidden, without a Dock icon or window, and the agent's call is answered. |
| 18 | `berrydb_status` from the agent. | It reports the release's version, not `dev`. |
| 18a | External MCP servers in the AI panel. Release builds ship an empty `Packages/BerryAI/Sources/Resources/mcp-allowlist.json`, so the menu is hidden; for this check, build with two entries added there, one launching `npx` (for example `@modelcontextprotocol/server-everything`) and one launching `uvx` or `python3` (for example `mcp-server-time`). Enable each in the AI panel's MCP servers menu and ask the assistant to call one of its tools. | Its tools are offered to the assistant and the call answers. If not, record the error from `/usr/bin/log show --last 5m --predicate 'subsystem == "dev.berrydb" AND category == "mcp-client"'`, any Sandbox denial naming env, node, npx, python or uv, and where the command is installed (`which npx uvx`). The app runs the command through `/usr/bin/env` with the PATH it was launched with and inside its sandbox, so a command under the home folder or one that writes outside the container may fail. |
| 19 | Sparkle update: point a test build at a local appcast with a newer signed version and choose Check for Updates. | The update downloads, installs and relaunches as the new version, without a denial. |
| 19a | On the owner's machine, after the first launch of a release that embeds the provisioning profile: `security find-generic-password -s dev.berrydb.db.<uuid>` for a saved connection, then connect with each saved connection. | The command no longer finds the legacy login-keychain item, because the secret moved to the data-protection keychain, and every saved connection connects with no Keychain prompt. |

## Mac App Store build

Build with `BERRYDB_APP_STORE=1` (see `deploy/README.md`), sign it with
Apple Development and `deploy/BerryDB-AppStore.entitlements`, and run it
locally. The build carries `keychain-access-groups`, so a run signed with Apple Development needs a Mac development provisioning profile embedded in the app, or macOS kills it at launch. Repeat items 2 to 18a above, skipping 19 (no Sparkle). In addition:

| # | Check | Expected result |
|---|---|---|
| 20 | `codesign -d --entitlements - BerryDB.app` | No `mach-lookup` exception. |
| 21 | `berrydb_status` from the agent, with the store build's helper. | It reports the build's version, not `dev`. |
| 22 | Item 9 with the store build: a bookmark made by the Developer ID build. | It opens without asking for the file again, or asks once and then remembers. Record which. |
