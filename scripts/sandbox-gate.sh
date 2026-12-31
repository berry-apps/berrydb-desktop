#!/usr/bin/env bash
# Checks the system ssh engine of BerryTunnel signed and inside the App
# Sandbox, which unit tests cannot: they run unsandboxed and unsigned.
# Tests/sandbox-gate/README.md describes the tool and what each check means.
#
#   scripts/sandbox-gate.sh build
#       Builds BerryDBSandboxGate and berrydb-ssh-supervisor in release,
#       bundles them as .build/sandbox-gate/BerryDBSandboxGate.app with the
#       supervisor in Contents/Helpers, where the app ships it, and signs them
#       as deploy/sign.sh signs a release: hardened runtime, secure
#       timestamp, the supervisor with deploy/pg-tool.entitlements and the
#       gate with the sandbox entitlements of deploy/BerryDB.entitlements. A
#       copy of the gate, signed as psql is, stands for a client tool.
#       Needs SIGNING_IDENTITY, a codesigning identity in the keychain.
#
#   scripts/sandbox-gate.sh run
#       Opens tunnels with the bundled gate against the public-key bastions
#       of Tests/docker/compose.yml and checks the processes, files and
#       agent of each. Needs BERRYDB_TEST_SSH_KEYS and
#       BERRYDB_TEST_SSH_RSA_HOST, which scripts/test-docker.sh exports:
#         scripts/test-docker.sh --service ssh-keys --service ssh-rsa-host \
#             -- scripts/sandbox-gate.sh run
#       Exits 1 when a check fails.
#
#   scripts/sandbox-gate.sh clean
#       Empties the gate's container and tries to remove it from
#       ~/Library/Containers.
#
# The gate has a bundle identifier of its own, so it never opens the
# container or the data of BerryDB. On macOS 27.3 the system policy denied
# a non-interactive shell reading the gate's container ("System Policy:
# ls(...) deny(1) file-read-data" in the log); a terminal allowed to access
# other apps' data might read it, this script may not count on that. So the
# gate itself lists the connection folder, reads every file of its container
# and empties it.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
BUNDLE_ID=dev.berrydb.sandbox-gate
APP="$ROOT/.build/sandbox-gate/BerryDBSandboxGate.app"
GATE="$APP/Contents/MacOS/BerryDBSandboxGate"
SUPERVISOR="$APP/Contents/Helpers/berrydb-ssh-supervisor"
TOOL="$APP/Contents/Helpers/sandbox-gate-tool"
CONTAINER="$HOME/Library/Containers/$BUNDLE_ID"
DATA="$CONTAINER/Data"
FIXTURES="$ROOT/Packages/BerryTunnel/Tests/Fixtures"
# The passphrase of every encrypted key fixture (OpenSSHKeys/generate.sh).
PASSPHRASE="berrydb-test-only-passphrase"

# The entitlements of deploy/BerryDB.entitlements the gate leaves out:
# - the application and team identifiers and the keychain access group are
#   restricted: macOS accepts them only with a provisioning profile for
#   dev.berrydb.app, which a gate with an identifier of its own cannot have;
# - the application group would let the gate into the group container that
#   holds BerryDB's data, and BerryTunnel would then keep its ssh process
#   log there (DataDirectory);
# - the mach-lookup exception names Sparkle's installer services.
# None of them is used by the tunnel. The gate keeps every other key, so a
# key added to the app later fails the build here until it is sorted into
# one list or the other.
GATE_DROPPED_ENTITLEMENTS="com.apple.application-identifier com.apple.developer.team-identifier keychain-access-groups com.apple.security.application-groups com.apple.security.temporary-exception.mach-lookup.global-name"
GATE_ENTITLEMENTS="com.apple.security.app-sandbox com.apple.security.files.bookmarks.app-scope com.apple.security.files.user-selected.read-write com.apple.security.network.client com.apple.security.network.server com.apple.security.print"

say() { printf '%s\n' "$*"; }
die() { printf 'sandbox-gate: %s\n' "$*" >&2; exit 2; }

# ---- build --------------------------------------------------------------------

build() {
    [ -n "${SIGNING_IDENTITY:-}" ] \
        || die "set SIGNING_IDENTITY to a codesigning identity (security find-identity -v -p codesigning)"
    # The compiler options are those of scripts/build-products.sh, which has
    # the reason.
    swift build -c release -Xswiftc -Xllvm -Xswiftc -sil-disable-pass=compute-escape-effects --product BerryDBSandboxGate || exit 1
    swift build -c release -Xswiftc -Xllvm -Xswiftc -sil-disable-pass=compute-escape-effects --product berrydb-ssh-supervisor || exit 1
    local bin
    bin="$(swift build -c release --show-bin-path)" || exit 1

    rm -rf "$APP"
    mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers"
    cp "$bin/BerryDBSandboxGate" "$GATE"
    cp "$bin/berrydb-ssh-supervisor" "$SUPERVISOR"
    cp "$bin/BerryDBSandboxGate" "$TOOL"
    cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleExecutable</key><string>BerryDBSandboxGate</string>
	<key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
	<key>CFBundleName</key><string>BerryDBSandboxGate</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>LSMinimumSystemVersion</key><string>15.0</string>
</dict>
</plist>
PLIST

    local entitlements="$ROOT/.build/sandbox-gate/gate.entitlements"
    python3 -I - deploy/BerryDB.entitlements "$entitlements" "$GATE_DROPPED_ENTITLEMENTS" "$GATE_ENTITLEMENTS" <<'PY' || exit 1
import plistlib, sys
source, target, dropped, kept = sys.argv[1], sys.argv[2], sys.argv[3].split(), sys.argv[4].split()
with open(source, "rb") as file:
    entitlements = plistlib.load(file)
unsorted = sorted(set(entitlements) - set(dropped) - set(kept))
if unsorted:
    sys.exit("sandbox-gate: deploy/BerryDB.entitlements has keys the gate neither keeps nor drops: " + ", ".join(unsorted))
missing = sorted(set(kept) - set(entitlements))
if missing:
    sys.exit("sandbox-gate: deploy/BerryDB.entitlements no longer has " + ", ".join(missing))
with open(target, "wb") as file:
    plistlib.dump({key: entitlements[key] for key in kept}, file)
PY

    # Inner code first, as deploy/sign.sh signs a release: the app's seal
    # covers the helpers' signatures.
    local sign=(codesign --force --options runtime --timestamp --sign "$SIGNING_IDENTITY")
    "${sign[@]}" --entitlements deploy/pg-tool.entitlements "$SUPERVISOR" || exit 1
    "${sign[@]}" --entitlements deploy/pg-tool.entitlements "$TOOL" || exit 1
    "${sign[@]}" --entitlements "$entitlements" "$APP" || exit 1
    verify_build "$entitlements"
}

verify_build() {
    # shellcheck source=deploy/sign.sh
    . "$ROOT/deploy/sign.sh"
    local tool_expected='{"com.apple.security.app-sandbox": true, "com.apple.security.inherit": true}'
    local actual expected file signature team=""
    for file in "$SUPERVISOR" "$TOOL"; do
        actual="$(entitlements_json "$file")"
        [ "$actual" = "$tool_expected" ] || die "the entitlements of $file are $actual, expected $tool_expected"
    done
    expected="$(plutil -convert json -o - "$1" | python3 -I -c 'import json, sys; print(json.dumps(json.load(sys.stdin), sort_keys=True))')"
    actual="$(entitlements_json "$GATE")"
    [ "$actual" = "$expected" ] || die "the gate's entitlements are $actual, expected $expected"
    for file in "$SUPERVISOR" "$TOOL" "$GATE"; do
        signature="$(codesign -dvv "$file" 2>&1)" || die "cannot read the signature of $file"
        grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$signature" \
            || die "$file is not signed with the hardened runtime"
        grep -q '^Timestamp=' <<<"$signature" || die "$file carries no secure timestamp"
        local this_team
        this_team="$(sed -n 's/^TeamIdentifier=//p' <<<"$signature")"
        [ -n "$this_team" ] && [ "$this_team" != "not set" ] || die "$file is not signed by a team"
        [ -z "$team" ] || [ "$team" = "$this_team" ] || die "the gate and its helpers are signed by different teams"
        team="$this_team"
    done
    codesign --verify --strict --deep --verbose=2 "$APP" || die "the bundle's signature does not verify"
    say "built and signed $APP (team $team)"
}

# ---- run ----------------------------------------------------------------------

FAILURES=0
CHECKS=0
WORK=""
# Every process the run has seen, as pid:start tokens (`identify`).
RECORDED=""
STALE_FOLDERS=""
KEY3=/dev/null PASS4="" KEY5=/dev/null PASS6=""
# How long the gate may take to report: a tunnel open or failed, the agent
# socket probed, the connect ended after the agent check releases it.
REPORT_SECONDS=90 PROBE_SECONDS=45 RELEASE_SECONDS=30

pass() { CHECKS=$((CHECKS + 1)); say "  ok    $*"; }
fail() { CHECKS=$((CHECKS + 1)); FAILURES=$((FAILURES + 1)); say "  FAIL  $*"; }
expect() { # description, then a command that succeeds when the check holds
    local description="$1"
    shift
    if "$@"; then pass "$description"; else fail "$description"; fi
}

# host port user of a BERRYDB_TEST_* value such as 127.0.0.1:22259:berry:
server_of() {
    local value="$1"
    IFS=: read -r SERVER_HOST SERVER_PORT SERVER_USER _ <<<"$value"
}

# The private parts of the decrypted keys under test. With the passphrase and
# the PEM armour, any of these lines found in a process's arguments or
# environment, or in a file of the container, is a key or passphrase that
# leaked.
#
# For the OpenSSH and PKCS#1 keys: the second half of the base64 lines of
# each unencrypted copy, past the public key that the start of such a file
# also encodes. The OpenSSH format repeats the public key inside its private
# section, so a line of that half can still be public: ecdsa-p256's
# "Czl/2+7G..." line is a substring of its key.pub. Every line a public key
# fixture holds is dropped, so the public key files of a connection folder
# cannot match.
#
# The PKCS#8 ECDSA key has three base64 lines, too few for that rule, and is
# under test only encrypted: its patterns come from the key the encrypted
# fixture decrypts to (`pkcs8_ec_patterns`).
#
# The patterns are private key material, so their files are created under
# umask 077. The caller's umask is restored afterwards, since the gate, and
# the supervisor and ssh it starts, inherit it: under 077 a file the tunnel
# creates with too wide a mode would still come out 0600 and pass unseen.
write_secret_patterns() {
    local file lines count mask
    mask="$(umask)"
    umask 077
    : > "$WORK/secrets"
    : > "$WORK/candidates"
    chmod 600 "$WORK/secrets" "$WORK/candidates"
    printf '%s\n' "$PASSPHRASE" "PRIVATE KEY" >> "$WORK/secrets"
    for file in OpenSSHKeys/rsa/unencrypted OpenSSHKeys/ed25519/unencrypted OpenSSHKeys/ecdsa-p256/unencrypted \
        OpenSSHKeys/pem/rsa-pkcs1; do
        lines="$(grep -v -e '-----' "$FIXTURES/$file")"
        count="$(wc -l <<<"$lines")"
        tail -n "$((count / 2))" <<<"$lines" | sed '$d' | awk 'length($0) >= 40' > "$WORK/candidates"
        add_private_patterns "$file"
    done
    file=PEMKeys/named-prime256v1-pkcs8-encrypted
    pkcs8_ec_patterns "$FIXTURES/$file" > "$WORK/candidates" || die "cannot derive the patterns of $file"
    add_private_patterns "$file"
    rm -f "$WORK/candidates"
    umask "$mask"
}

# Appends the lines of $WORK/candidates that no public key fixture holds;
# fails the run when none is left for the key $1, which the scan would then
# not look for.
add_private_patterns() {
    local public=() file kept
    while IFS= read -r file; do public+=("$file"); done < <(find "$FIXTURES" -name '*.pub' | sort)
    # bash 3.2 under set -u (checked with 3.2.57, /bin/bash of macOS 27.3)
    # takes an empty array for an unbound variable.
    kept="$(awk 'FILENAME != "-" { held = held $0 "\n"; next } length($0) > 0 && !index(held, $0)' \
        ${public[@]+"${public[@]}"} - < "$WORK/candidates")"
    [ -n "$kept" ] || die "no leak pattern for $1"
    printf '%s\n' "$kept" >> "$WORK/secrets"
}

# The patterns of an encrypted PKCS#8 ECDSA key, from the key it decrypts to.
# /usr/bin/openssl reads the passphrase from descriptor 3 and writes the
# decrypted key to a pipe, so the key itself is never in an argument, the
# environment or a file. The patterns, which include the whole scalar, are
# written only to the run's work folder: created by mktemp -d (mode 0700),
# its pattern files 0600, and removed when the run ends.
# Its PEM output is PKCS#8 ("BEGIN PRIVATE KEY"),
# while its DER output was the SEC1 form (LibreSSL 3.3.6), so the PEM is
# read. Printed:
# - the base64 lines of its unencrypted PEM form that hold at least 8 bytes
#   of the private scalar (each line encodes 48 bytes of the DER);
# - the scalar's base64 at each of the three byte alignments, which an
#   unwrapped base64 of any encoding of the key contains;
# - the scalar in lowercase and in uppercase hexadecimal.
pkcs8_ec_patterns() {
    /usr/bin/openssl pkcs8 -in "$1" -passin fd:3 3<<<"$PASSPHRASE" 2>/dev/null | python3 -I -c '
import base64, sys
pem = sys.stdin.read().split("\n")
if "-----BEGIN PRIVATE KEY-----" not in pem:
    sys.exit("not an unencrypted PKCS#8 PEM key")
der = base64.b64decode("".join(line for line in pem if line and not line.startswith("-----")))

def element(at):
    tag, length = der[at], der[at + 1]
    at += 2
    if length & 0x80:
        size = length & 0x7F
        length = int.from_bytes(der[at:at + size], "big")
        at += size
    return tag, at, at + length

# PrivateKeyInfo (RFC 5208): version, algorithm, privateKey; privateKey holds
# an ECPrivateKey (RFC 5915): version, then the scalar as an OCTET STRING.
if len(der) < 2 or der[0] != 0x30:
    sys.exit("not a DER PrivateKeyInfo")
_, at, _ = element(0)
_, _, at = element(at)
_, _, at = element(at)
tag, at, _ = element(at)
if tag != 0x04:
    sys.exit("no privateKey OCTET STRING")
_, at, _ = element(at)
_, _, at = element(at)
tag, start, end = element(at)
if tag != 0x04 or end - start < 16:
    sys.exit("no EC private scalar")
scalar = der[start:end].lstrip(b"\0")
start = end - len(scalar)
for chunk in range(0, len(der), 48):
    if min(end, chunk + 48) - max(start, chunk) >= 8:
        print(base64.b64encode(der[chunk:chunk + 48]).decode())
for offset in range(3):
    part = scalar[offset:]
    print(base64.b64encode(part[:len(part) // 3 * 3]).decode())
print(scalar.hex())
print(scalar.hex().upper())
'
}

# Every process descended from $1, $1 included.
tree_of() {
    ps -A -o pid=,ppid= | awk -v root="$1" '
        { parent[$1] = $2 }
        END {
            found[root] = 1
            changed = 1
            while (changed) {
                changed = 0
                for (pid in parent) if (!(pid in found) && (parent[pid] in found)) { found[pid] = 1; changed = 1 }
            }
            for (pid in found) print pid
        }' | sort -n | tr '\n' ' '
}

comma() { tr -s ' ' ',' <<<"$1" | sed 's/^,//; s/,$//'; }

# A process is named by its PID and its start time, as pid:seconds.microseconds,
# so that a PID the system has since given to another process is not taken
# for it. The start time comes from proc_pidinfo(PROC_PIDTBSDINFO), whose
# struct proc_bsdinfo is laid out in <sys/proc_info.h>; it is read only for
# processes of this user, the only ones the run starts.
#   processes identify PID...   the tokens of the PIDs that are running
#   processes running TOKEN...  the PIDs whose process is still the one named
#   processes kill TOKEN...     kill -9 of those, checked right before each
#   processes sandbox TOKEN...  one "pid flag" line per token; see sandbox_flags
processes() {
    python3 -I -c '
import ctypes, os, signal, sys

libc = ctypes.CDLL(None)

class BSDInfo(ctypes.Structure):
    _fields_ = [(name, ctypes.c_uint32) for name in (
        "flags", "status", "xstatus", "pid", "ppid", "uid", "gid", "ruid", "rgid", "svuid", "svgid", "rfu")] + [
        ("comm", ctypes.c_char * 16), ("name", ctypes.c_char * 32)] + [(name, ctypes.c_uint32) for name in (
        "nfiles", "pgid", "pjobc", "tdev", "tpgid")] + [
        ("nice", ctypes.c_int32), ("start_sec", ctypes.c_uint64), ("start_usec", ctypes.c_uint64)]

libc.proc_pidinfo.restype = ctypes.c_int
libc.proc_pidinfo.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_uint64, ctypes.c_void_p, ctypes.c_int]
PROC_PIDTBSDINFO = 3

def started(pid):
    info = BSDInfo()
    if libc.proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, ctypes.byref(info), ctypes.sizeof(info)) != ctypes.sizeof(info):
        return None
    return "%d.%06d" % (info.start_sec, info.start_usec)

def tokens(arguments):
    for token in arguments:
        pid, _, start = token.partition(":")
        yield int(pid), start

mode, arguments = sys.argv[1], sys.argv[2:]
if mode == "identify":
    # One start time per PID, so the token is the one checked to exist.
    starts = ((pid, started(pid)) for pid in map(int, arguments))
    print(" ".join("%d:%s" % (pid, start) for pid, start in starts if start))
elif mode == "running":
    print(" ".join(str(pid) for pid, start in tokens(arguments) if started(pid) == start))
elif mode == "kill":
    # The process can end between the check and the kill, or the kill be
    # refused; either way the kills of the other tokens still run.
    for pid, start in tokens(arguments):
        if started(pid) == start:
            try:
                os.kill(pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            except OSError as error:
                print("sandbox-gate: cannot kill %d: %s" % (pid, error.strerror), file=sys.stderr)
elif mode == "sandbox":
    check = libc.sandbox_check
    check.restype = ctypes.c_int
    check.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_int]
    for pid, start in tokens(arguments):
        before = started(pid)
        flag = check(pid, None, 0)
        print(pid, flag if before == start and started(pid) == start else "gone")
' "$@"
}

identify() { [ "$#" -eq 0 ] || processes identify "$@"; }
running() { [ "$#" -eq 0 ] || processes running "$@"; }

# The PIDs $@ as the run's own processes, for the clean-up and the log search.
record_processes() {
    RECORDED="$RECORDED $(identify "$@")"
}

# One "pid flag" line per process token (`identify`): 1 in the App Sandbox, 0
# not, "gone" when the PID did not hold the process the token names both
# before and after the check. sandbox_check(3) with no operation answers
# whether the process is sandboxed at all; it is not in the SDK headers, but
# libsystem_sandbox exports it, and ctypes calls it from outside the
# sandbox. On macOS 27.3 it returned 1 for a PID that no process held, so
# its answer counts only for the process named, running throughout.
sandbox_flags() { processes sandbox "$@"; }

# Whether the "pid flag" lines $2 hold exactly one line for each PID of $1,
# with the flag 1, and no other line.
sandbox_verdict() {
    [ -n "$(comma "$1")" ] || return 1
    awk -v pids="$1" '
        BEGIN { count = split(pids, list, " "); for (i = 1; i <= count; i++) wanted[list[i]] = 1 }
        NF != 2 || !($1 in wanted) || ($1 in seen) || $2 != "1" { bad = 1 }
        { seen[$1] = 1 }
        END { for (pid in wanted) if (!(pid in seen)) bad = 1; exit bad }' <<<"$2"
}

# The control: sandbox_check must report this unsandboxed script as 0, or
# its 1 for the tunnel's processes proves nothing.
control_verdict() { [ "$1" = "$$ 0" ]; }

wait_for_line() { # file, extended pattern, seconds
    local tries=$(($3 * 10))
    until grep -Eq "$2" "$1" 2>/dev/null; do
        tries=$((tries - 1))
        [ "$tries" -gt 0 ] || return 1
        sleep 0.1
    done
}

field() { # file, line word, key: the value of key= on the first line starting with word
    awk -v word="$2" -v key="$3" '$1 == word {
        for (i = 2; i <= NF; i++) if (index($i, key "=") == 1) { print substr($i, length(key) + 2); exit }
    }' "$1"
}

# The keys and passphrases of the next gate: the first server's key file and
# passphrase, then the jump host's. Plain shell variables, never exported,
# so the gate's environment does not carry them.
keys() {
    KEY3="$1" PASS4="${2:-}" KEY5="${3:-/dev/null}" PASS6="${4:-}"
}

# Starts the gate in the background with the arguments given, its standard
# input a FIFO the script holds open on descriptor 9. The key paths and
# passphrase descriptors in the arguments refer to descriptors 3 to 6, set
# from `keys`; descriptor 7 carries the secret patterns for the container
# scan. Here-strings, unlike process substitutions, start no process that
# would be left as a child of the gate.
start_gate() {
    local name="$1"
    shift
    OUT="$WORK/$name.out"
    ERR="$WORK/$name.err"
    rm -f "$WORK/control"
    mkfifo "$WORK/control"
    BERRYDB_TUNNEL_DEBUG=1 "$GATE" connect "$@" --scan-fd 7 <"$WORK/control" >"$OUT" 2>"$ERR" \
        3<"$KEY3" 4<<<"$PASS4" 5<"$KEY5" 6<<<"$PASS6" 7<"$WORK/secrets" &
    GATE_PID=$!
    record_processes "$GATE_PID"
    exec 9>"$WORK/control"
}

stop_gate() {
    exec 9>&- 2>/dev/null
    wait "$GATE_PID" 2>/dev/null
}

# Waits up to $2 seconds for a line of the gate's output matching $1. A gate
# that prints none is killed and the wait counts as a failure ($3 names what
# was awaited): until the connect returns, the gate reads no line of its
# input, so stop_gate alone would wait for as long as the connect hangs.
# The gate's processes are recorded before the kill: a child that does not
# end with the gate would otherwise be unknown to cleanup_run. A supervisor
# is built to end with the gate (the kill-gate ending checks it); a gate
# that hangs before reporting may be in a state no other check has seen.
await_gate() {
    wait_for_line "$OUT" "$1" "$2" && return 0
    fail "$NAME: $3 within $2 s"
    sed 's/^/        /' "$OUT" "$ERR" | tail -20
    # shellcheck disable=SC2046
    record_processes $(tree_of "$GATE_PID")
    kill -9 "$GATE_PID" 2>/dev/null
    stop_gate
    return 1
}

# The checks of a tunnel that is open: $1 is the engine expected, system or
# in-process; $2 the number of servers of the route; $3 the name of its
# known hosts store.
inspect_open_tunnel() {
    local engine="$1" servers="$2" store="$3" tree tree_processes table supervisor ssh_pids sleep_line sentinel_group signatures
    tree="$(tree_of "$GATE_PID")"
    # shellcheck disable=SC2086
    tree_processes="$(identify $tree)"
    RECORDED="$RECORDED $tree_processes"
    table="$WORK/$NAME.ps"
    ps -ww -o pid=,ppid=,pgid=,stat=,command= -p "$(comma "$tree")" > "$table"
    sed 's/^/        /' "$table"

    expect "the gate runs in its container (home $(field "$OUT" started home))" \
        test "$(field "$OUT" started home)" = "$DATA"
    supervisor="$(awk '$5 ~ /\/Contents\/Helpers\/berrydb-ssh-supervisor$/ { print $1 }' "$table")"
    ssh_pids="$(awk '$5 ~ /(^|\/)ssh$/ { print $1 }' "$table" | tr '\n' ' ')"
    sleep_line="$(awk '$5 ~ /(^|\/)sleep$/ && $6 == "2147483647"' "$table")"
    if [ "$engine" = system ]; then
        expect "one supervisor, from the gate's Contents/Helpers, started by the gate" \
            test "$(wc -w <<<"$supervisor")" -eq 1 -a "$(awk -v p="$supervisor" '$1 == p { print $2 }' "$table")" = "$GATE_PID"
        expect "one ssh per server of the route ($servers)" test "$(wc -w <<<"$ssh_pids")" -eq "$servers"
        # The executable each ssh runs, as lsof names its first txt entry;
        # the command line's first word is whatever the parent passed.
        lsof -nP -a -d txt -p "$(comma "$ssh_pids")" 2>/dev/null \
            | awk '$4 == "txt" && !seen[$2]++ { print $2 " " $NF }' > "$WORK/$NAME.executables"
        expect "every ssh runs /usr/bin/ssh ($(tr '\n' ' ' < "$WORK/$NAME.executables"))" \
            test "$(wc -l < "$WORK/$NAME.executables" | tr -d ' ')" -eq "$servers" \
            -a -z "$(awk '$2 != "/usr/bin/ssh"' "$WORK/$NAME.executables")"
        sentinel_group="$(awk '{ print $3 }' <<<"$sleep_line")"
        expect "one stopped sleep 2147483647 leads the ssh process group" \
            test "$(wc -l <<<"$sleep_line" | tr -d ' ')" -eq 1 -a "$(awk '{ print substr($4, 1, 1) }' <<<"$sleep_line")" = T \
            -a "$(awk '{ print $1 }' <<<"$sleep_line")" = "$sentinel_group"
        expect "every ssh is in the sleep's process group" \
            test -z "$(awk -v g="$sentinel_group" '$5 ~ /(^|\/)ssh$/ && $3 != g' "$table")"
        # Counted in the sign-in that opened the tunnel: one that ends at an
        # unknown host key has signed in to the jump hosts before it.
        signatures="$(awk '/Host key verification failed/ { n = 0 } /ssh agent: signed a/ { n++ } END { print n + 0 }' "$ERR")"
        expect "the ssh agent made one signature per server ($signatures)" test "$signatures" -eq "$servers"
    else
        expect "no supervisor, ssh or other process under the gate" test "$(wc -w <<<"$tree")" -eq 1
    fi
    expect "no ssh-agent or ssh-add under the gate" \
        test -z "$(awk '$5 ~ /(^|\/)ssh-(agent|add)$/' "$table")"

    # A PID of the tree that held no process when it was identified has no
    # token, so no flag, and fails the verdict.
    local flags control
    # shellcheck disable=SC2086
    flags="$(sandbox_flags $tree_processes)"
    control="$(sandbox_flags "$(identify $$)")"
    say "        sandbox_check of $tree: $(tr '\n' ',' <<<"$flags" | sed 's/,$//'); of this script: $control"
    expect "sandbox_check reports this unsandboxed script as 0, the control" control_verdict "$control"
    expect "every process of the tunnel is running and in the App Sandbox, one flag each" \
        sandbox_verdict "$tree" "$flags"

    # Arguments and environment, as ps shows them to this user. The PATH the
    # gate gives the supervisor shows that ps can read its environment at
    # all, without which an absent key would prove nothing.
    ps -E -ww -o pid=,command= -p "$(comma "$tree")" > "$WORK/$NAME.environment"
    if [ "$engine" = system ]; then
        expect "ps shows the supervisor's environment (PATH=/usr/bin:/bin)" \
            grep -Eq "^ *$supervisor .* PATH=/usr/bin:/bin( |$)" "$WORK/$NAME.environment"
    fi
    expect "no key or passphrase in any argument or environment variable" \
        test -z "$(grep -F -f "$WORK/secrets" "$WORK/$NAME.environment")"

    lsof -nP -p "$(comma "$tree")" > "$WORK/$NAME.lsof" 2>/dev/null
    awk '$5 == "REG" { print "        open: " $1 " " $2 " " $NF }' "$WORK/$NAME.lsof" | grep -v -e '/usr/lib/' -e '/System/' -e "$APP" | sort -u
    expect "no open file in the key fixtures" test -z "$(grep -F "$FIXTURES" "$WORK/$NAME.lsof")"

    # A connection folder an earlier gate of this run left, as a killed
    # gate does, is reported once and not counted as this tunnel's.
    local folders stale
    # The first line keeps the list from being empty, which would make awk
    # read the gate's output as the list.
    { echo "-"; find "$WORK" -name '*.out' ! -path "$OUT" -exec awk '$1 == "folder" { print $2 }' {} +; } \
        > "$WORK/earlier-folders"
    folders="$(awk 'NR == FNR { seen[$1] = 1; next } $1 == "folder" && !($2 in seen)' "$WORK/earlier-folders" "$OUT")"
    stale="$(awk -v known="$STALE_FOLDERS" 'BEGIN { split(known, old, " "); for (i in old) reported[old[i]] = 1 }
        NR == FNR { seen[$1] = 1; next }
        $1 == "folder" && ($2 in seen) && !($2 in reported) { printf "%s ", $2 }' "$WORK/earlier-folders" "$OUT")"
    if [ -n "$stale" ]; then
        say "        note: left by an earlier gate of this run: $stale"
        STALE_FOLDERS="$STALE_FOLDERS $stale"
    fi
    if [ "$engine" = system ]; then
        say "        connection folder: ${folders:-none}"
        # Only these entries may be there: the configuration, the forward
        # socket, the public keys, ssh's known hosts and the askpass
        # program's and jump hosts' marks.
        expect "one connection folder, holding only the expected entries" \
            test "$(grep -c . <<<"$folders")" -eq 1 -a -z "$(sed 's/.* entries=//' <<<"$folders" | tr ',' '\n' \
                | grep -v -E '^(config|s:f|s:m|id[0-9]+\.pub|known_hosts|presented-hop[0-9]+|signed-in-hop[0-9]+)$')"
        expect "the container scan read the connection folder (id0.pub)" \
            grep -Eq '^scanned path=/tmp/bs-[^/]+/id0\.pub ' "$OUT"
    else
        expect "no connection folder" test -z "$folders"
    fi
    say "        $(grep '^scan ' "$OUT")"
    # A decrypted key could be written in a form the patterns miss, so the
    # container may hold only these files: the known hosts stores,
    # BerryTunnel's ssh process log and the connection folders' entries.
    local unexpected
    unexpected="$(sed -n 's/^scanned path=\(.*\) bytes=[0-9]*$/\1/p; s/^scanned path=\(.*\) unreadable$/\1/p' "$OUT" \
        | grep -v -E '^/Library/Application Support/sandbox-gate/[^/]+$' \
        | grep -v -E '^/Library/Application Support/BerryDB/ssh-processes$' \
        | grep -v -E '^/tmp/bs-[^/]+/(config|id[0-9]+\.pub|known_hosts|presented-hop[0-9]+|signed-in-hop[0-9]+)$')"
    expect "the container holds only the expected files${unexpected:+ (also: $(tr '\n' ' ' <<<"$unexpected"))}" \
        test -z "$unexpected"
    expect "the container scan read the known hosts store" \
        grep -q "^scanned path=/Library/Application Support/sandbox-gate/$store " "$OUT"
    expect "no key or passphrase in any file of the container" grep -q '^scan files=[1-9][0-9]* matches=none$' "$OUT"
}

# Stops the tunnel as $1 says (close, kill-gate or kill-both) and checks that
# nothing it started remains.
end_tunnel() {
    local how="$1" tree processes_of_tunnel supervisor remaining tries
    tree="$(tree_of "$GATE_PID")"
    # shellcheck disable=SC2086
    processes_of_tunnel="$(identify $tree)"
    supervisor="$(ps -o pid=,command= -p "$(comma "$tree")" | awk '$2 ~ /berrydb-ssh-supervisor$/ { print $1 }')"
    case "$how" in
        close)
            printf 'close\n' >&9
            stop_gate
            expect "the gate closed the tunnel" grep -q '^closed$' "$OUT"
            ;;
        kill-gate)
            kill -9 "$GATE_PID"
            stop_gate
            ;;
        kill-both)
            # shellcheck disable=SC2086
            kill -9 $supervisor "$GATE_PID"
            stop_gate
            ;;
    esac
    tries=50
    # shellcheck disable=SC2086
    remaining="$(running $processes_of_tunnel)"
    while [ -n "$remaining" ] && [ "$tries" -gt 0 ]; do
        sleep 0.1
        tries=$((tries - 1))
        # shellcheck disable=SC2086
        remaining="$(running $processes_of_tunnel)"
    done
    expect "after $how, within 5 s no process of the tunnel remains" test -z "$remaining"
    [ -z "$remaining" ] || ps -o pid=,ppid=,pgid=,stat=,command= -p "$(comma "$remaining")" | sed 's/^/        left: /'
}

# One tunnel: name, engine, servers, how it ends, the known hosts store, then
# the gate's other arguments.
tunnel() {
    NAME="$1"
    local engine="$2" servers="$3" how="$4" store="$5"
    shift 5
    say ""
    say "== $NAME ($engine engine, $servers server(s), then $how)"
    start_gate "$NAME" "$@" --known-hosts "$store"
    await_gate '^(ready|failed)' "$REPORT_SECONDS" "the gate reported nothing" || return
    if grep -q '^failed' "$OUT"; then
        fail "$NAME: $(grep '^failed' "$OUT")"
        sed 's/^/        stderr: /' "$ERR" | tail -20
        stop_gate
        return
    fi
    local greeting
    greeting="$(grep '^connected' "$OUT" | sed 's/.* greeting=//')"
    expect "read the target's greeting through the tunnel ($greeting)" grep -Eq '^SSH-2\.0-' <<<"$greeting"
    # A child of the gate reads it too, as psql does in the app. "only=false"
    # means that macOS does not show the app its child's connections, so a
    # tool works but its port takes those of any program meanwhile.
    expect "a program the gate starts reads it through a port of its own ($(grep '^tool ' "$OUT"))" \
        grep -Eq '^tool only=true greeting=SSH-2\.0-' "$OUT"
    inspect_open_tunnel "$engine" "$servers" "$store"
    end_tunnel "$how"
}

# A connect that must fail with $2 in its error: name, expected text, then the
# gate's arguments.
refused_connect() {
    NAME="$1"
    local expected="$2"
    shift 2
    say ""
    say "== $NAME (expected to fail)"
    start_gate "$NAME" "$@"
    await_gate '^(ready|failed)' "$REPORT_SECONDS" "the gate reported nothing" || return
    if grep -q '^ready' "$OUT"; then printf 'close\n' >&9; fi
    stop_gate
    expect "the connect fails with \"$expected\" ($(grep '^failed' "$OUT" | cut -c1-160))" \
        grep -qF "$expected" "$OUT"
}

# The agent's peer check: the gate connects to a listener of its own that
# never answers, so ssh waits in the key exchange with the agent socket
# bound and served for as long as the gate keeps the listener. Meanwhile two
# processes connect to that socket: the gate itself started again (another
# process, not Apple's ssh), and Apple's ssh started from this script (the
# right signature, outside the tunnel's process group). Each is refused.
agent_peer_check() {
    NAME=agent-peer-check
    say ""
    say "== $NAME"
    server_of "$BERRYDB_TEST_SSH_RSA_HOST"
    keys "$FIXTURES/OpenSSHKeys/rsa/aes256-ctr-a32" "$PASSPHRASE"
    start_gate "$NAME" \
        --tarpit --user "$SERVER_USER" --key /dev/fd/3 --passphrase-fd 4 --target 127.0.0.1:1 \
        --known-hosts agent-peer-check
    await_gate '^probe-agent ' "$PROBE_SECONDS" "the gate never found the agent socket" || return
    local socket_path probe_status
    socket_path="$(field "$OUT" agent-socket path)"
    # shellcheck disable=SC2046
    record_processes $(tree_of "$GATE_PID")
    say "        $(grep '^probe-agent' "$OUT")"
    expect "another sandboxed process is refused by the agent" grep -q '^probe-agent .*result=refused' "$OUT"

    # Only the fixture's public key is offered, and nothing of this user's own
    # ssh configuration, keys or known hosts is read. ssh loads the public
    # half from <IdentityFile>.pub when the private file does not exist.
    cp "$FIXTURES/OpenSSHKeys/rsa/key.pub" "$WORK/probe-id.pub"
    /usr/bin/ssh -F /dev/null -o IdentityAgent="$socket_path" -o IdentitiesOnly=yes \
        -o IdentityFile="$WORK/probe-id" -o BatchMode=yes -o PreferredAuthentications=publickey \
        -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o LogLevel=ERROR \
        -p "$SERVER_PORT" "$SERVER_USER@$SERVER_HOST" true > "$WORK/$NAME.ssh" 2>&1
    probe_status=$?
    say "        Apple's ssh outside the group: status $probe_status, $(tr '\n' ' ' < "$WORK/$NAME.ssh")"
    expect "Apple's ssh outside the tunnel's process group does not sign in" test "$probe_status" -ne 0
    printf 'release\n' >&9
    await_gate '^(failed|ready)' "$RELEASE_SECONDS" "the gate did not end the connect after the release" || return
    stop_gate
    local refusals
    refusals="$(grep -c "refused a connection from a process that is not this tunnel's ssh" "$ERR")"
    expect "the agent refused both connections ($refusals refusals traced)" test "$refusals" -ge 2
    expect "the agent signed nothing" test -z "$(grep 'ssh agent: signed a' "$ERR")"
    local remaining
    sleep 2
    # shellcheck disable=SC2086
    remaining="$(running $RECORDED)"
    expect "no process of the connect remains" test -z "$remaining"
}

# The gate reads a file outside its container before the tunnels, which the
# sandbox must deny. The search for denials in the log counts only when it
# finds that one.
outside_read() {
    say ""
    say "== outside-read"
    printf 'outside the container\n' > "$WORK/outside-probe"
    local result
    result="$("$GATE" read-outside "$WORK/outside-probe")"
    say "        $result"
    expect "the sandbox denies the gate a file outside its container" grep -q '^read-outside result=denied' <<<"$result"
}

sandbox_denials() {
    # The Sandbox sender also logs exceptions it registers, such as the App
    # Management exception for a newly signed bundle; a denial says "deny".
    /usr/bin/log show --start "$1" --style compact --predicate 'sender == "Sandbox" AND eventMessage CONTAINS "deny"' \
        2>/dev/null > "$WORK/sandbox.log"
    local pids pattern
    pids="$(tr -s ' ' '\n' <<<"$RECORDED" | sed -n 's/:.*//p' | sort -u | tr '\n' '|' | sed 's/|$//')"
    pattern="BerryDBSandboxGate|berrydb-ssh-supervisor"
    [ -z "$pids" ] || pattern="$pattern|\\(($pids)\\)"
    grep -E "$pattern" "$WORK/sandbox.log" > "$WORK/sandbox-ours.log"
    sed 's/^/        /' "$WORK/sandbox-ours.log" | head -40
    judge_denials
}

# Judges $WORK/sandbox-ours.log, the Sandbox denials naming the run's
# processes. The absence of other denials counts as a check only when the
# same log shows the denial outside_read caused: on macOS 27.3 the log
# showed no line at all for that read, while it did for a system policy
# denial of `ls`, so an empty result there proves nothing and is reported
# as a note. A denial the log does show fails the run either way.
judge_denials() {
    local others
    others="$(grep -v 'outside-probe' "$WORK/sandbox-ours.log")"
    if grep -q "BerryDBSandboxGate.*deny.*outside-probe" "$WORK/sandbox-ours.log"; then
        pass "the log shows the denied read outside the container"
        expect "no other Sandbox denial in the log names the gate, the supervisor or a process of a tunnel" \
            test -z "$others"
    elif [ -n "$others" ]; then
        fail "the log shows a Sandbox denial naming the gate, the supervisor or a process of a tunnel"
    else
        say "        note: the log shows not even the denied read outside the container, so finding no other denial there proves nothing and is not counted as a check"
    fi
}

# Kills what the run started and left running. Only a process whose PID and
# start time are those recorded is killed, so a PID the system has given to
# another process since is left alone.
cleanup_run() {
    exec 9>&- 2>/dev/null
    # shellcheck disable=SC2086
    [ -z "${RECORDED// /}" ] || processes kill $RECORDED
    [ -z "$WORK" ] || rm -rf "$WORK"
}

# The run's work folder (mktemp -d makes it 0700) and its leak patterns.
prepare_work() {
    WORK="$(mktemp -d -t berrydb-sandbox-gate)"
    trap cleanup_run EXIT
    write_secret_patterns
}

run() {
    [ -x "$GATE" ] || die "run scripts/sandbox-gate.sh build first"
    [ -n "${BERRYDB_TEST_SSH_KEYS:-}" ] && [ -n "${BERRYDB_TEST_SSH_RSA_HOST:-}" ] \
        || die "BERRYDB_TEST_SSH_KEYS and BERRYDB_TEST_SSH_RSA_HOST are not set; run through scripts/test-docker.sh"
    prepare_work
    local started
    started="$(date '+%Y-%m-%d %H:%M:%S')"
    say "macOS $(sw_vers -productVersion) ($(sw_vers -buildVersion)), $(/usr/bin/ssh -V 2>&1), umask $(umask)"
    say "gate signed by: $(codesign -dvv "$APP" 2>&1 | sed -n 's/^Authority=//p' | head -1)"
    # A run starts from empty stores and no connection folders, so the first
    # connect to each bastion records its host key.
    "$GATE" reset >/dev/null || die "the gate could not empty its container"

    outside_read

    local keys_host keys_port keys_user rsa_host rsa_port rsa_user
    server_of "$BERRYDB_TEST_SSH_KEYS"
    keys_host="$SERVER_HOST" keys_port="$SERVER_PORT" keys_user="$SERVER_USER"
    server_of "$BERRYDB_TEST_SSH_RSA_HOST"
    rsa_host="$SERVER_HOST" rsa_port="$SERVER_PORT" rsa_user="$SERVER_USER"
    local rsa="$FIXTURES/OpenSSHKeys/rsa/aes256-ctr-a32"
    local ed25519="$FIXTURES/OpenSSHKeys/ed25519/aes256-ctr-a32"
    local to_keys=(--host "$keys_host" --port "$keys_port" --user "$keys_user" --target ssh-keys:2222)
    local to_rsa_only=(--host "$rsa_host" --port "$rsa_port" --user "$rsa_user" --target ssh-rsa-host:2222)
    local secret=(--key /dev/fd/3 --passphrase-fd 4)

    # An RSA key signs in through the system ssh: to a new bastion, again to
    # the same one (its key now pinned), and to a bastion with only an RSA
    # host key, once with an OpenSSH key and once with an encrypted PEM key.
    keys "$rsa" "$PASSPHRASE"
    tunnel rsa-new-bastion system 1 close rsa "${to_keys[@]}" "${secret[@]}"
    tunnel rsa-same-bastion system 1 kill-gate rsa "${to_keys[@]}" "${secret[@]}"
    expect "ssh refused the unknown host key at the first connect, and the second had it pinned" \
        eval "grep -q 'Host key verification failed' '$WORK/rsa-new-bastion.err' && ! grep -q 'Host key verification failed' '$WORK/rsa-same-bastion.err'"
    tunnel rsa-host-key-only system 1 close rsa-only "${to_rsa_only[@]}" "${secret[@]}"
    keys "$FIXTURES/OpenSSHKeys/pem/rsa-pkcs1-encrypted" "$PASSPHRASE"
    tunnel rsa-pem-key system 1 kill-both rsa-pem "${to_rsa_only[@]}" "${secret[@]}"
    # An Ed25519 key signs in in-process, and goes to the system ssh only
    # through a jump host with nothing but an RSA host key.
    keys "$ed25519" "$PASSPHRASE"
    tunnel ed25519-in-process in-process 1 close ed25519 "${to_keys[@]}" "${secret[@]}"
    keys "$ed25519" "$PASSPHRASE" "$ed25519" "$PASSPHRASE"
    tunnel ed25519-through-rsa-jump system 2 close jump \
        --jump "$rsa_host:$rsa_port:$rsa_user:/dev/fd/5:6" --host ssh-keys --port 2222 --user "$keys_user" \
        --target ssh-keys:2222 "${secret[@]}"
    # The other key formats the in-process engine reads.
    keys "$FIXTURES/OpenSSHKeys/ed25519/unencrypted"
    tunnel ed25519-unencrypted in-process 1 close formats "${to_keys[@]}" --key /dev/fd/3
    keys "$FIXTURES/OpenSSHKeys/ecdsa-p256/aes256-ctr-a16" "$PASSPHRASE"
    tunnel ecdsa-passphrase in-process 1 close formats "${to_keys[@]}" "${secret[@]}"
    keys "$FIXTURES/PEMKeys/named-prime256v1-pkcs8-encrypted" "$PASSPHRASE"
    tunnel ecdsa-encrypted-pem in-process 1 close formats "${to_keys[@]}" "${secret[@]}"
    keys "$ed25519" "not-the-passphrase"
    refused_connect wrong-passphrase "The key passphrase is wrong." \
        "${to_keys[@]}" "${secret[@]}" --known-hosts formats

    agent_peer_check

    say ""
    say "== Sandbox denials since $started"
    sandbox_denials "$started"

    say ""
    if [ "$FAILURES" -eq 0 ]; then
        say "sandbox gate: all $CHECKS checks passed"
    else
        say "sandbox gate: $FAILURES of $CHECKS checks FAILED"
        return 1
    fi
}

clean() {
    if [ -x "$GATE" ]; then "$GATE" reset >/dev/null || die "the gate could not empty its container"; fi
    rm -rf "$CONTAINER" 2>/dev/null
    if [ -e "$CONTAINER" ]; then
        say "emptied the gate's stores; macOS kept $CONTAINER itself"
    else
        say "removed $CONTAINER"
    fi
}

# scripts/test-sandbox-gate.sh sources this file to test its checks.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    case "${1:-}" in
        build) build ;;
        run) run ;;
        clean) clean ;;
        *) die "usage: scripts/sandbox-gate.sh build | run | clean" ;;
    esac
fi
