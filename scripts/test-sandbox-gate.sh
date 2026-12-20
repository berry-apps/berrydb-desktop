#!/usr/bin/env bash
# Tests for the checks of scripts/sandbox-gate.sh that can be fed broken input
# without a signed gate, Docker or a bastion. The script is sourced, so each
# case calls the real function; a stub stands in for the gate where a case
# needs one. `scripts/sandbox-gate.sh run` itself needs the signed gate and
# the Docker bastions, and is not run here.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/sandbox-gate.sh
. "$ROOT/scripts/sandbox-gate.sh"
set +e

TMP="$(mktemp -d -t berrydb-test-sandbox-gate)"
STUB_PIDS="$TMP/stub-pids"
export STUB_PIDS
: > "$STUB_PIDS"
end_tests() {
    local pid
    while read -r pid; do kill -9 "$pid" 2>/dev/null; done < "$STUB_PIDS"
    rm -rf "$TMP"
}
trap end_tests EXIT
TEST_FAILURES=0

t_pass() { echo "ok   - $1"; }
t_fail() { echo "FAIL - $1"; echo "       ${2:-}"; TEST_FAILURES=$((TEST_FAILURES + 1)); }
t_expect() { # description, then a command that succeeds when the case holds
    local description="$1"
    shift
    if "$@"; then t_pass "$description"; else t_fail "$description"; fi
}
# Succeeds when the command fails, but not when it does not exist (status
# 127), so a missing function cannot pass a case.
fails() {
    "$@"
    local status=$?
    [ "$status" -ne 0 ] && [ "$status" -ne 127 ]
}

# A PID that no process holds: one of a process that has just exited.
dead_pid() {
    sleep 0 &
    local pid=$!
    wait "$pid"
    echo "$pid"
}

# Runs a command in the background for at most $1 seconds, its output in $2.
# Status 124 when it had to be stopped, as timeout(1) reports.
bounded() {
    local seconds="$1" output="$2" pid tries
    shift 2
    "$@" > "$output" 2>&1 &
    pid=$!
    tries=$((seconds * 10))
    while kill -0 "$pid" 2>/dev/null && [ "$tries" -gt 0 ]; do
        sleep 0.1
        tries=$((tries - 1))
    done
    if kill -0 "$pid" 2>/dev/null; then
        kill -9 "$pid" 2>/dev/null
        wait "$pid" 2>/dev/null
        return 124
    fi
    wait "$pid"
}

# ---- every process of the tunnel is in the App Sandbox ----------------------

dead="$(dead_pid)"
t_expect "identify names no process for a PID that no process holds" test -z "$(identify "$dead")"
t_expect "sandbox_flags reports a PID that no process holds as gone" \
    test "$(sandbox_flags "$dead:$(date +%s).000000")" = "$dead gone"
t_expect "sandbox_flags reports a running PID with another start time as gone" \
    test "$(sandbox_flags "$$:1.000000")" = "$$ gone"
t_expect "sandbox_flags reports 0 for this unsandboxed script" test "$(sandbox_flags "$(identify $$)")" = "$$ 0"
t_expect "a dead PID fails the sandbox verdict" fails sandbox_verdict "$dead" "$(sandbox_flags $(identify "$dead"))"
t_expect "a dead PID among live ones fails the sandbox verdict" \
    fails sandbox_verdict "$$ $dead" "$$ 1"
t_expect "an empty flag list fails the sandbox verdict" fails sandbox_verdict "101 102" ""
t_expect "no PID at all fails the sandbox verdict" fails sandbox_verdict "" ""
t_expect "a PID with no flag fails the sandbox verdict" fails sandbox_verdict "101 102" "101 1"
t_expect "two flags for one PID fail the sandbox verdict" fails sandbox_verdict "101" $'101 1\n101 1'
t_expect "a flag for a PID outside the tunnel fails the sandbox verdict" fails sandbox_verdict "101" $'101 1\n103 1'
t_expect "an unsandboxed process fails the sandbox verdict" fails sandbox_verdict "101 102" $'101 1\n102 0'
t_expect "a process gone during the check fails the sandbox verdict" fails sandbox_verdict "101" "101 gone"
t_expect "one flag 1 for each PID passes the sandbox verdict" sandbox_verdict "101 102" $'102 1\n101 1'
t_expect "the control passes when this script is reported unsandboxed" control_verdict "$(sandbox_flags "$(identify $$)")"
t_expect "the control fails when this script is reported sandboxed" fails control_verdict "$$ 1"
t_expect "the control fails when it reports nothing" fails control_verdict ""

# ---- the Sandbox denials in the log ------------------------------------------

WORK="$TMP/denials"
mkdir -p "$WORK"
denial_case() { # log contents; prints the checks and failures it added, then its output
    local checks=$CHECKS failures=$FAILURES
    printf '%s' "$1" > "$WORK/sandbox-ours.log"
    judge_denials > "$WORK/out"
    echo "checks=$((CHECKS - checks)) failures=$((FAILURES - failures))"
    cat "$WORK/out"
}
probe='2026-12-20 10:00:00.000 E  kernel[0:1] (Sandbox) Sandbox: BerryDBSandboxGate(4242) deny(1) file-read-data /private/var/folders/x/outside-probe'
other='2026-12-20 10:00:01.000 E  kernel[0:1] (Sandbox) Sandbox: berrydb-ssh-supervisor(4343) deny(1) file-read-data /etc/master.passwd'
result="$(denial_case "")"
t_expect "a log that misses the deliberate denial counts no check and prints a note" \
    eval '[[ "$result" == "checks=0 failures=0"*note:* ]]'
result="$(denial_case "$probe"$'\n')"
t_expect "a log that shows only the deliberate denial passes two checks" \
    eval '[[ "$result" == "checks=2 failures=0"* ]]'
result="$(denial_case "$probe"$'\n'"$other"$'\n')"
t_expect "another denial beside the deliberate one fails" eval '[[ "$result" == "checks=2 failures=1"* ]]'
result="$(denial_case "$other"$'\n')"
t_expect "a denial still fails when the log misses the deliberate one" eval '[[ "$result" == "checks=1 failures=1"* ]]'

# ---- the run's umask -----------------------------------------------------------

# The gate, and so the supervisor and ssh, inherit the run's umask, so the
# run must not leave the 077 it derives the patterns under in place. The
# subshell's EXIT trap, set by prepare_work, removes its work folder.
result="$(umask 022 && prepare_work && printf '%s %s %s' "$(umask)" "$(stat -f %Lp "$WORK")" \
    "$(stat -f %Lp "$WORK/secrets")")"
t_expect "prepare_work keeps the caller's umask 022, with its folder 700 and patterns 600 ($result)" \
    test "$result" = "0022 700 600"

# run itself must not set a umask either. Its first gate start is `reset`;
# this stub gate writes the umask it inherits and fails, so run dies there,
# and the EXIT trap prepare_work set removes the work folder. The call is a
# function: bash 3.2.57 ran no EXIT trap set under `eval ... &`, and the
# work folder was left behind.
#
# The case records the path mktemp prints and checks that path. Setting
# TMPDIR does not move the folder: `mktemp -t` takes its folder from
# _CS_DARWIN_USER_TEMP_DIR first and falls back to TMPDIR only when that is
# not available (man mktemp). With TMPDIR set, the folder was still made in
# the per-user folder `getconf DARWIN_USER_TEMP_DIR` prints.
cat > "$TMP/umask-gate" <<'UMASK_GATE'
#!/bin/bash
umask > "$UMASK_SEEN"
exit 1
UMASK_GATE
chmod +x "$TMP/umask-gate"
export UMASK_SEEN="$TMP/umask-seen"
run_under_umask_022() {
    mktemp() { command mktemp "$@" | tee "$TMP/umask-work"; }
    umask 022
    GATE="$TMP/umask-gate" RECORDED=""
    BERRYDB_TEST_SSH_KEYS=unused BERRYDB_TEST_SSH_RSA_HOST=unused
    run
}
bounded 30 "$TMP/umask-run.out" run_under_umask_022
seen="$(cat "$UMASK_SEEN" 2>/dev/null)"
work="$(cat "$TMP/umask-work" 2>/dev/null)"
t_expect "run starts the gate with the caller's umask 022 (seen ${seen:-nothing})" test "$seen" = 0022
# shellcheck disable=SC2016
t_expect "run removes its work folder when it dies at the gate's first start (${work:-no folder made})" \
    eval '[ -n "$work" ] && [ ! -e "$work" ]'
# A umask set in run after that first start would reach every later gate,
# so no part of the script but write_secret_patterns may set one: no other
# function and no line outside a function. The scan reads the script's
# text, without its comments and with each double-quoted string emptied, so
# `say "... umask $(umask)"` is not a hit. A hit is `umask` followed by an
# argument other than -S or -p alone: a number, a symbolic mode such as
# u=rwx,go=, `-S u=rwx`, or a variable. Each hit is named after the function
# whose `name() {` line comes before it, or "(top level)". Not found: a
# umask run from a string (`eval "umask 077"`), through another command
# name, or in a file the script sources (deploy/sign.sh). Any umask in
# write_secret_patterns passes the scan; the prepare_work case checks that
# it restores the caller's.
# shellcheck disable=SC2016
setters="$(sed -e '/^[[:space:]]*#/d' -e 's/"[^"]*"/""/g' -e 's/[[:space:]]#.*//' \
    "$ROOT/scripts/sandbox-gate.sh" | awk '
    BEGIN { where = "(top level)" }
    /^[A-Za-z_][A-Za-z0-9_]*\(\)/ { where = $0; sub(/\(\).*/, "", where) }
    /(^|[^[:alnum:]_])umask[[:space:]]+(-[Sp][[:space:]]+)*[^-[:space:];|&)]/ && !seen[where]++ { print where }
    /^}/ || /^[A-Za-z_][A-Za-z0-9_]*\(\).*}$/ { where = "(top level)" }
' | tr '\n' ' ')"
t_expect "only write_secret_patterns sets a umask (found: ${setters:-none})" \
    test "$setters" = "write_secret_patterns "

# ---- the leak patterns of the encrypted PKCS#8 ECDSA key ---------------------

WORK="$TMP/patterns"
mkdir -p "$WORK"
write_secret_patterns
t_expect "the pattern list has no empty line, which grep -F -f would match everywhere" \
    test -z "$(grep -n '^$' "$WORK/secrets")"
t_expect "deriving the patterns leaves no decrypted key in the work folder" \
    test "$(find "$WORK" -type f | sed "s|^$WORK/||")" = secrets
t_expect "the patterns file is readable by its owner only" \
    test "$(stat -f %Lp "$WORK/secrets")" = 600
mkdir -m 700 "$TMP/decrypted"
( umask 077 && /usr/bin/openssl pkcs8 -in "$FIXTURES/PEMKeys/named-prime256v1-pkcs8-encrypted" -passin fd:3 \
    -out "$TMP/decrypted/pkcs8.pem" 3<<<"$PASSPHRASE" )
# The decrypted key as a file would hold it without its armour, which the
# "PRIVATE KEY" pattern alone would already catch.
grep -v -e '-----' "$TMP/decrypted/pkcs8.pem" > "$TMP/decrypted/pkcs8.body"
t_expect "the patterns find the decrypted PKCS#8 ECDSA key written without its armour" \
    grep -q -F -f "$WORK/secrets" "$TMP/decrypted/pkcs8.body"
/usr/bin/openssl ec -in "$TMP/decrypted/pkcs8.pem" -outform DER 2>/dev/null | base64 > "$TMP/decrypted/sec1.base64"
t_expect "the patterns find the same key as unwrapped base64 of its SEC1 form" \
    grep -q -F -f "$WORK/secrets" "$TMP/decrypted/sec1.base64"
/usr/bin/openssl ec -in "$TMP/decrypted/pkcs8.pem" -text -noout 2>/dev/null \
    | awk '/^priv:/ { on = 1; next } /^pub:/ { on = 0 } on' | tr -d ' :\n' | sed 's/^\(00\)*//' > "$TMP/decrypted/scalar.hex"
t_expect "the patterns find the key's private scalar in hexadecimal" \
    grep -q -F -f "$WORK/secrets" "$TMP/decrypted/scalar.hex"
tr a-f A-F < "$TMP/decrypted/scalar.hex" > "$TMP/decrypted/scalar-uppercase.hex"
t_expect "the patterns find the key's private scalar in uppercase hexadecimal" \
    grep -q -F -f "$WORK/secrets" "$TMP/decrypted/scalar-uppercase.hex"
public_matches="$(find "$FIXTURES" -name '*.pub' -exec grep -l -F -f "$WORK/secrets" {} +)"
t_expect "no public key fixture matches a pattern${public_matches:+ ($public_matches)}" test -z "$public_matches"

# With no public key fixture the list of them is empty, which bash 3.2 under
# set -u takes for an unbound variable and exits on.
mkdir -p "$TMP/no-public/fixtures" "$TMP/no-public/work"
result="$(FIXTURES="$TMP/no-public/fixtures" WORK="$TMP/no-public/work" && : > "$WORK/secrets" \
    && printf 'a-private-line\n' > "$WORK/candidates" && add_private_patterns probe 2>&1 && cat "$WORK/secrets")"
t_expect "add_private_patterns keeps every candidate when no public key fixture exists ($result)" \
    test "$result" = "a-private-line"

# ---- a gate that never reports -----------------------------------------------

# Prints nothing, or with --tarpit the lines of a gate probing its agent,
# then waits without reading its standard input, so closing it does not end
# the stub: only a kill does. STUB_MODE=silent keeps it silent under
# --tarpit too, as a gate whose ssh never binds the agent socket;
# STUB_MODE=child first starts a child, as the gate starts the supervisor,
# and writes its PID to $STUB_CHILD.
STUB="$TMP/stub-gate"
cat > "$STUB" <<'STUB'
#!/bin/bash
echo $$ >> "$STUB_PIDS"
if [ "${STUB_MODE:-}" = child ]; then
    sleep 600 &
    echo $! >> "$STUB_PIDS"
    echo $! > "$STUB_CHILD"
fi
case " $* " in
    *" --tarpit "*) [ "${STUB_MODE:-}" = silent ] \
        || printf 'agent-socket path=/nonexistent/agent\nprobe-agent result=refused\n' ;;
esac
exec sleep 600
STUB
chmod +x "$STUB"
GATE="$STUB"
REPORT_SECONDS=1 PROBE_SECONDS=5 RELEASE_SECONDS=1
BERRYDB_TEST_SSH_RSA_HOST=127.0.0.1:1:berry

WORK="$TMP/refused"
mkdir -p "$WORK"
: > "$WORK/secrets"
bounded 20 "$TMP/refused.out" refused_connect silent-gate "The key passphrase is wrong." --host 127.0.0.1
status=$?
t_expect "refused_connect returns when the gate reports nothing (status $status)" test "$status" -ne 124
t_expect "refused_connect counts a gate that reports nothing as a failure" grep -q 'FAIL' "$TMP/refused.out"

WORK="$TMP/agent"
mkdir -p "$WORK"
: > "$WORK/secrets"
bounded 30 "$TMP/agent.out" agent_peer_check
status=$?
t_expect "agent_peer_check returns when the gate never ends after the release (status $status)" test "$status" -ne 124
t_expect "agent_peer_check counts a gate that never ends as a failure" \
    grep -q 'FAIL.*did not end' "$TMP/agent.out"

WORK="$TMP/agent-silent"
mkdir -p "$WORK"
: > "$WORK/secrets"
export STUB_MODE=silent
PROBE_SECONDS=1
bounded 20 "$TMP/agent-silent.out" agent_peer_check
status=$?
unset STUB_MODE
t_expect "agent_peer_check returns when the gate never reports the agent socket (status $status)" \
    test "$status" -ne 124
t_expect "agent_peer_check counts a gate that never reports the agent socket as a failure" \
    grep -q 'FAIL.*agent socket within 1 s' "$TMP/agent-silent.out"

# A child that does not end with a gate killed after reporting nothing, as
# the stub's sleep does not, must still be ended by the clean-up, so the
# wait records it before the kill.
# bounded runs its command in a subshell, so the clean-up runs in the same one.
WORK="$TMP/refused-child"
mkdir -p "$WORK"
: > "$WORK/secrets"
export STUB_MODE=child STUB_CHILD="$TMP/stub-child"
RECORDED=""
silent_connect_then_cleanup() {
    refused_connect silent-gate-with-child "The key passphrase is wrong." --host 127.0.0.1
    cleanup_run
}
bounded 20 "$TMP/refused-child.out" silent_connect_then_cleanup
unset STUB_MODE
sleep 0.2
child="$(cat "$STUB_CHILD" 2>/dev/null)"
t_expect "the clean-up ends the child of a gate killed after reporting nothing (child ${child:-none})" \
    eval '[ -n "$child" ] && fails kill -0 "$child" 2>/dev/null'
left="$(while read -r pid; do kill -0 "$pid" 2>/dev/null && echo "$pid"; done < "$STUB_PIDS")"
t_expect "no stub gate is left running" test -z "$left"

# ---- the clean-up kills only the run's own processes -------------------------

WORK="$TMP/cleanup"
mkdir -p "$WORK"
RECORDED=""
sleep 600 &
ours=$!
echo "$ours" >> "$STUB_PIDS"
record_processes "$ours"
sleep 600 &
reused=$!
echo "$reused" >> "$STUB_PIDS"
# The record of an earlier process that held this PID: same PID, another
# start time, as after the PID is reused.
RECORDED="$RECORDED $reused:1.000000"
cleanup_run
sleep 0.2
t_expect "cleanup_run kills a recorded process still running" fails kill -0 "$ours" 2>/dev/null
t_expect "cleanup_run leaves alone a process that holds a recorded PID but started at another time" \
    kill -0 "$reused"
t_expect "running lists a recorded process only while its PID and start time match" \
    test -z "$(running "$reused:1.000000")" -a "$(running "$(identify "$reused")")" = "$reused"
kill -9 "$reused" 2>/dev/null

# A process can end between the start time check and the kill, and a kill
# can be refused; neither may stop the kills after it. Real processes cannot
# be made to do either on cue, so this python3 wrapper makes os.kill raise
# ProcessLookupError for the PID $GONE and PermissionError for $REFUSED, and
# runs the script's code unchanged after that.
python3() {
    if [ "$1" = -I ] && [ "$2" = -c ]; then
        local code="$3"
        shift 3
        command python3 -I -c "import os
_kill = os.kill
def _faulty_kill(pid, sig):
    if pid == $GONE:
        raise ProcessLookupError(3, 'No such process')
    if pid == $REFUSED:
        raise PermissionError(1, 'Operation not permitted')
    _kill(pid, sig)
os.kill = _faulty_kill
$code" "$@"
    else
        command python3 "$@"
    fi
}
sleep 600 &
GONE=$!
sleep 600 &
REFUSED=$!
sleep 600 &
last=$!
printf '%s\n' "$GONE" "$REFUSED" "$last" >> "$STUB_PIDS"
processes kill $(identify "$GONE" "$REFUSED" "$last") 2> "$TMP/kill.err"
unset -f python3
sleep 0.2
t_expect "processes kill goes on after a process gone and a kill refused" fails kill -0 "$last" 2>/dev/null
t_expect "processes kill ends without a traceback" test -z "$(grep Traceback "$TMP/kill.err")"
kill -9 "$GONE" "$REFUSED" 2>/dev/null

# identify must print the start time it checked: a process can end right
# after its start time is read, and a second read then finds nothing. This
# python3 wrapper makes proc_pidinfo fail on every read of a PID after the
# first, as for a process that has just ended, and runs the script's code
# unchanged after that.
python3() {
    if [ "$1" = -I ] && [ "$2" = -c ]; then
        local code="$3"
        shift 3
        command python3 -I -c "import ctypes
_CDLL = ctypes.CDLL
class _FirstReadOnly:
    def __init__(self, function):
        self.__dict__.update(function=function, read=set())
    def __setattr__(self, name, value):
        setattr(self.function, name, value)
    def __call__(self, pid, *arguments):
        if pid in self.read:
            return 0
        self.read.add(pid)
        return self.function(pid, *arguments)
class _Library:
    def __init__(self, library):
        self.__dict__.update(library=library, proc_pidinfo=_FirstReadOnly(library.proc_pidinfo))
    def __getattr__(self, name):
        return getattr(self.library, name)
ctypes.CDLL = lambda *arguments, **options: _Library(_CDLL(*arguments, **options))
$code" "$@"
    else
        command python3 "$@"
    fi
}
token="$(identify $$)"
unset -f python3
t_expect "identify prints the start time it read once for the PID ($token)" \
    eval '[[ "$token" =~ ^$$:[0-9]+\.[0-9]{6}$ ]]'

echo
if [ "$TEST_FAILURES" -eq 0 ]; then
    echo "test-sandbox-gate: all cases passed"
else
    echo "test-sandbox-gate: $TEST_FAILURES case(s) failed"
    exit 1
fi
