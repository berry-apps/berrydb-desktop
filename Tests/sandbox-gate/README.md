# Sandbox gate

Unit tests run unsigned and outside the App Sandbox, so they cannot show
whether the system ssh engine of BerryTunnel works in the sandbox. The gate
checks that with a real signature and real entitlements. It is a test tool:
`scripts/make_app.sh` never packages it.

- `Sources/SandboxGate.swift` builds `BerryDBSandboxGate`. The tool opens one
  tunnel with `SSHTunnel.open`, as the app does, so BerryTunnel picks the
  engine itself. It reads the target's greeting through the tunnel and
  keeps the tunnel open until the script releases it.
- `scripts/sandbox-gate.sh` builds the tool and signs it. It then opens
  tunnels to the Docker bastions and checks each one from outside.

## Running it

```sh
SIGNING_IDENTITY="Developer ID Application" scripts/sandbox-gate.sh build
scripts/test-docker.sh --service ssh-keys --service ssh-rsa-host -- scripts/sandbox-gate.sh run
scripts/sandbox-gate.sh clean
```

`build` makes `.build/sandbox-gate/BerryDBSandboxGate.app`. The supervisor
goes in `Contents/Helpers`, where the app ships it. Signing follows
`deploy/sign.sh`: the hardened runtime and a secure timestamp on both
binaries, and the inner code first. The supervisor gets
`deploy/pg-tool.entitlements` unchanged. The gate gets the keys of
`deploy/BerryDB.entitlements` that a bundle with its own identifier can
hold: the sandbox, client and server networking, user-selected files and
app-scoped bookmarks.

The gate drops five keys, which the tunnel does not use:

- The application identifier, the team identifier and the keychain access
  group. macOS accepts them only with a provisioning profile for
  `dev.berrydb.app`.
- The application group. With it, BerryTunnel would keep its ssh process
  log in the group container that holds BerryDB's data.
- Sparkle's mach-lookup exception.

If `deploy/BerryDB.entitlements` gains a key, `build` fails until the key is
added to the list the gate keeps or the list it drops. Notarization is not
needed: macOS checks it only for downloaded (quarantined) files.

The gate's identifier is `dev.berrydb.sandbox-gate`, so it never opens
BerryDB's container, data or keychain items. On macOS 27.3 the system
policy denied a non-interactive shell reading the gate's container: `ls`
failed with "Operation not permitted", and the log showed "System Policy:
ls(...) deny(1) file-read-data". A terminal allowed to access other apps'
data might read it, but the script does not count on that. The gate
therefore does three things inside the sandbox:

- lists the connection folder;
- reads every file of its container;
- empties its stores (`reset`).

`clean` removes the container if macOS allows it. Otherwise it leaves an
empty container in `~/Library/Containers`.

`run` needs Docker, and only one run may use the test ports at a time. In a
workspace that shares Docker between checkouts, start it through the
workspace's test lock.

Keys reach the gate as `/dev/fd/3` and `/dev/fd/5`, opened by the script.
Passphrases arrive on descriptors, never in arguments or the environment.
Bash may back the here-strings that carry them with a temporary file, which
is acceptable for the fixtures' published test passphrase.

## What a run checks

The run uses Ed25519, ECDSA and RSA key fixtures from
`Packages/BerryTunnel/Tests/Fixtures`. Each tunnel reads an SSH greeting
through itself. While each tunnel is open, the run checks the following.

- **Processes.** For the system engine, `ps` shows:
  - one supervisor, from the gate's `Contents/Helpers`, started by the gate;
  - one `/usr/bin/ssh` per server of the route;
  - one stopped (`T`) `sleep 2147483647`, which leads the process group of
    every ssh.

  `lsof` must show `/usr/bin/ssh` as the executable of each ssh, since the
  command line's first word is whatever the parent passed. For the
  in-process engine, the gate has no child process. No `ssh-agent` or
  `ssh-add` ever runs.
- **Sandbox.** `sandbox_check(3)`, called from outside, reports every one
  of those processes as sandboxed. It reports 0 for the script itself, the
  control case.
- **Agent.** With `BERRYDB_TUNNEL_DEBUG=1`, the system engine's agent
  traces exactly one "ssh agent: signed a ..." line per server of the
  route.
- **Secrets.** No argument or environment variable, as `ps -E` shows them,
  holds the passphrase, "PRIVATE KEY", or a line of the private half of a
  decrypted key. The supervisor's `PATH=/usr/bin:/bin` must be visible in
  the same output, as proof that `ps` can read the environment at all.
  `lsof` shows no file of the fixtures open. No file of the container
  holds any of those strings. The file scan must also have read the known
  hosts store and, on the system engine, the connection folder's `id0.pub`.
  The patterns would miss a key written in another encoding, so the
  container may hold only known files: the known hosts stores,
  BerryTunnel's ssh process log, and in the connection folder `config`,
  the forward socket, `id<n>.pub`, `known_hosts` and the askpass and jump
  host marks. The connection folder holds no agent socket once the tunnel
  is open.
- **Ending.** No process of the tunnel remains 5 seconds after one of
  three endings:
  - a close;
  - `kill -9` of the gate;
  - `kill -9` of the gate and the supervisor together.

The route set:

- An RSA key to a new bastion, then to the same bastion again. Only the
  first connect runs the askpass program, since the host key is pinned
  after it.
- An RSA key to a bastion with only an RSA host key, once as an OpenSSH key
  and once as an encrypted PEM key.
- An Ed25519 key, on the in-process engine.
- An Ed25519 key through a jump host with only an RSA host key. The
  in-process engine falls back to the system ssh for the whole route.
- An unencrypted Ed25519 key, an ECDSA key with a passphrase and an
  encrypted PEM ECDSA key, on the in-process engine.
- A wrong passphrase, which must fail with "The key passphrase is wrong."

The agent's peer check gets its own connect. The gate connects to a
listener of its own that never answers, so ssh waits in the key exchange
while the agent socket is served. Two processes then connect to that
socket:

- the gate started again, which is another process and not Apple's ssh;
- Apple's `/usr/bin/ssh`, started from the script outside the tunnel's
  process group, with `IdentityAgent` set to the socket.

The agent must refuse both: two "refused a connection" traces, no
signature, and the outside ssh fails to sign in. Both peers fail the
process group test, which runs before the code signature test. The
signature test is seen to pass only for the tunnel's own ssh. It is not
seen to refuse anything.

Before the tunnels, the gate tries to read a file outside its container,
and the sandbox must deny it. At the end, `log show` must list no Sandbox
denial naming the gate, the supervisor or any process of the run. On
macOS 27.3 the log showed no line even for that deliberate denial. The run
then prints a note instead of counting the log as a check, since a quiet
log proves nothing there.

## Not covered

- The app binary itself and its restricted entitlements: the keychain
  access group, data-protection keychain items and the provisioning
  profile.
- Key files chosen in an open panel and reached through security-scoped
  bookmarks.
- The user interface.
- Clean-up at the app's next launch after a kill.
  `SSHTunnel.endProcessesLeftByEarlierRuns()` does nothing in the sandbox. The gate
  run instead relies on the supervisor and the kernel, and checks that
  nothing remains.
- The Mac App Store build.
- Anything short-lived during sign-in, such as the askpass program's run.
  `ps`, `lsof` and the container scan sample once, after the tunnel is
  open.

`deploy/SANDBOX-CHECKLIST.md` rows 11, 11a and 11b record what the gate
covers and what still needs the app.

A connection folder (`bs-*` in the container's `tmp`) stays behind when
the process that opened the tunnel is killed with `kill -9`. It holds the
configuration, public keys and a dead socket, nothing secret. The run
reports such folders as notes.
