#!/usr/bin/env bash
# Tests for scripts/test-docker.sh. Each case runs the real script, next to
# copies of the real compose files and make-certs.sh, with fake `docker`,
# `swift`, `curl`, `brew` and `openssl` first in PATH. The fakes record every
# call with the environment it saw, so the cases can check the order of the
# compose commands, what each one carried, and what the tests were given,
# without Docker, a Swift build or a server.
set -u

REAL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0
OUT=""

pass() { echo "ok   - $1"; }
fail() {
    echo "FAIL - $1"
    echo "       $2"
    [ -f "$OUT" ] && sed 's/^/       | /' "$OUT" | tail -15
    FAILURES=$((FAILURES + 1))
}
check() { # name, condition result (0 = holds), detail
    if [ "$2" -eq 0 ]; then pass "$1"; else fail "$1" "$3"; fi
}

BIN="$TMP/bin"
mkdir -p "$BIN"

# docker: compose subcommands are recognised by the word after the -f files.
cat > "$BIN/docker" <<'FAKE'
#!/usr/bin/env bash
state="$FAKE_STATE"
printf 'COMPOSE_PROFILES=%s CERTS=%s ARGS=%s\n' "${COMPOSE_PROFILES:-}" "${BERRYDB_TLS_CERTS:+set}" "$*" >> "$state/docker.calls"
services_of() { # top-level service names of a compose file
    awk '/^services:/ { in_s = 1; next } /^[a-z]/ { in_s = 0 } in_s && /^  [a-z0-9-]+:$/ { sub(/:$/, ""); print $1 }' "$1"
}
if [ "$1" = compose ]; then
    shift
    files=()
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -p) shift 2 ;;
            -f) files+=("$2"); shift 2 ;;
            *) break ;;
        esac
    done
    sub="$1"; shift
    case "$sub" in
        config)
            for f in "${files[@]}"; do services_of "$f"; done ;;
        up)
            [ -z "${FAKE_SLOW_UP_FAILS:-}" ] || [[ " $* " != *" mssql2025 "* ]] || exit 1
            names=()
            for a in "$@"; do case "$a" in -*) ;; *) names+=("$a") ;; esac; done
            if [ "${#names[@]}" -eq 0 ]; then
                for f in "${files[@]}"; do services_of "$f"; done > "$state/started"
            else
                printf '%s\n' "${names[@]}" > "$state/started"
            fi ;;
        ps)
            [ -f "$state/started" ] || exit 0
            case "$*" in
                *--format*)
                    while read -r name; do
                        [ "$name" = "${FAKE_DEAD_SERVICE:-}" ] && echo "$name id-$name exited 139" || echo "$name id-$name running 0"
                    done < "$state/started" ;;
                *) sed 's/^/id-/' "$state/started" ;;
            esac ;;
        logs)
            echo "last words of ${!#}" ;;
        down)
            if [ -f "$state/started" ] && [ "${FAKE_SLOW_DOWN:-0}" = 1 ]; then
                : > "$state/down.started"
                sleep 1
                : > "$state/down.finished"
            fi
            rm -f "$state/started" ;;
        exec)
            echo "fake-version 1.0" ;;
    esac
    exit 0
fi
case "$1" in
    info) echo "${FAKE_MEM_TOTAL:-17179869184}" ;;
    stats) [ -n "${FAKE_STATS:-}" ] && printf '%s\n' "$FAKE_STATS" ;;
    inspect)
        id="${!#}"; service="${id#id-}"
        case "$*" in *OOMKilled*) echo "out of memory: false, at 2026-01-01"; exit 0 ;; esac
        if [ "$service" = "${FAKE_MISSING_TMPFS:-}" ]; then
            echo "$service img-$service "
        else
            echo "$service img-$service /data "
        fi ;;
    image) echo "/data " ;;
esac
exit 0
FAKE

# swift: test runs print the log given in FAKE_SWIFT_LOG once, on the first
# run, and record their arguments and every BERRYDB_TEST_* they saw. Two of
# them run at the same time, so each record is written in one piece.
cat > "$BIN/swift" <<'FAKE'
#!/usr/bin/env bash
state="$FAKE_STATE"
if [ "${1:-}" = --version ]; then echo "Apple Swift version 0.0 (fake)"; exit 0; fi
seen="$(env | grep -E '^BERRYDB_TEST_' | LC_ALL=C sort | sed 's/^/ENV /')"
printf 'ARGS=%s\n%s\n' "$*" "$seen" >> "$state/swift.calls"
[ "$1" != build ] || exit "${FAKE_SWIFT_BUILD_STATUS:-0}"
case "$*" in *"--filter SQLServer"*)
    [ "${FAKE_SWIFT_HANG:-0}" = 1 ] || { echo "from the SQL Server tests"; exit "${FAKE_SWIFT_SQLSERVER_STATUS:-0}"; }
    state="$state/sqlserver"
    mkdir -p "$state" ;;
esac
if [ -n "${FAKE_SWIFT_LOG:-}" ] && [ ! -f "$state/swift.printed" ]; then
    cat "$FAKE_SWIFT_LOG"
    : > "$state/swift.printed"
fi
if [ "${FAKE_SWIFT_HANG:-0}" = 1 ]; then
    sleep 30 &
    echo $! > "$state/grandchild.pid"
    echo $$ > "$state/hang.pid"
    wait
fi
exit "${FAKE_SWIFT_STATUS:-0}"
FAKE

# The command of --service mode.
cat > "$BIN/fake-cmd" <<'FAKE'
#!/usr/bin/env bash
state="$FAKE_STATE"
{
    printf 'ARGS=%s\n' "$*"
    env | grep -E '^BERRYDB_TEST_' | LC_ALL=C sort | sed 's/^/ENV /'
} >> "$state/cmd.calls"
[ -n "${FAKE_CMD_LOG:-}" ] && cat "$FAKE_CMD_LOG"
[ -n "${FAKE_EXIT_TRACE:-}" ] && echo "$FAKE_EXIT_TRACE" >> "$BERRYDB_EXIT_TRACE"
if [ "${FAKE_SWIFT_HANG:-0}" = 1 ]; then
    sleep 30 &
    echo $! > "$state/grandchild.pid"
    echo $$ > "$state/hang.pid"
    wait
fi
exit 0
FAKE

cat > "$BIN/curl" <<'FAKE'
#!/usr/bin/env bash
case "$*" in
    */v3/pipeline*) printf 200 ;;
    *) echo '{"version":"fake","number":"fake"}' ;;
esac
FAKE

cat > "$BIN/brew" <<'FAKE'
#!/usr/bin/env bash
echo "freetds 0.0"
FAKE

# openssl: creates every file named after -keyout or -out.
cat > "$BIN/openssl" <<'FAKE'
#!/usr/bin/env bash
while [ "$#" -gt 0 ]; do
    case "$1" in -keyout|-out) : > "$2"; shift 2 ;; *) shift ;; esac
done
FAKE
chmod +x "$BIN"/*

# Tests gated one by one on a test server, as Swift Testing prints them: the
# display name in quotes when the trait has one, else `name()`.
gated_tests() {
    find "$REAL_ROOT/Packages" "$REAL_ROOT/App" -name '*.swift' -print0 |
        xargs -0 perl -0777 -ne '
            while (/\@Test\(((?:[^()]|\((?:[^()]|\([^()]*\))*\))*)\)\s*(?:\@\w+\s*)*func\s+(\w+)\(((?:[^()]|\((?:[^()]|\([^()]*\))*\))*)\)/g) {
                my ($traits, $name, $parameters) = ($1, $2, $3);
                next unless $traits =~ /\.enabled\(if:[^)]*(?:TestServer|tlsTunnel)/;
                if ($traits =~ /^\s*("[^"]+")/) { print "$1\n"; next }
                # A label is the first word of a parameter; the types and
                # default values hold no colon.
                my $labels = join "", map { "$_:" } $parameters =~ /(?:^|,)\s*(\w+)(?:\s+\w+)?\s*:/g;
                print "$name($labels)\n"
            }' | sort -u
}

# The value of a multi-line variable of the script under test.
script_list() {
    bash -c 'eval "$(sed -n "/^$1=\"/,/\"\$/p" "$2")"; printf "%s\n" "${!1}"' _ "$1" "$REAL_ROOT/scripts/test-docker.sh"
}

# A log in which every suite and gated test of the source tree started, and
# every family smoke suite ran on every server of its family and printed its
# version line.
GOOD_LOG="$TMP/good.log"
{
    find "$REAL_ROOT/Packages" "$REAL_ROOT/App" -name '*.swift' -print0 |
        xargs -0 perl -0777 -ne 'print "◇ Suite \"$1\" started.\n" while /\@Suite\(\s*"([^"]+)"/g' | sort -u
    gated_tests | sed 's/^/◇ Test /; s/$/ started./'
    while IFS='|' read -r suite line variables; do
        for v in $variables; do
            echo "◇ Test case passing 1 argument server → $v to reportsServerVersion(server:) started."
            case "$v" in
                *MARIADB*) echo "$line $v: 11.8.10-MariaDB-ubu2404" ;;
                *) echo "$line $v: 1.0" ;;
            esac
        done
    done < <(script_list FAMILY_SMOKE)
} > "$GOOD_LOG"

# Fresh copies of the script, the compose files and make-certs.sh.
setup() {
    SANDBOX="$TMP/case"
    rm -rf "$SANDBOX"
    mkdir -p "$SANDBOX/scripts" "$SANDBOX/Tests/docker/tls-tunnel" "$SANDBOX/state"
    cp "$REAL_ROOT/scripts/test-docker.sh" "$REAL_ROOT/scripts/ui-test-parts.sh" "$SANDBOX/scripts/"
    cp "$REAL_ROOT/Tests/docker/compose.yml" "$SANDBOX/Tests/docker/"
    cp "$REAL_ROOT/Tests/docker/tls-tunnel/compose.yml" "$REAL_ROOT/Tests/docker/tls-tunnel/make-certs.sh" \
        "$SANDBOX/Tests/docker/tls-tunnel/"
    STATE="$SANDBOX/state"
    OUT="$SANDBOX/out"
    : > "$STATE/docker.calls"
    : > "$STATE/swift.calls"
    : > "$STATE/cmd.calls"
}

# Runs the script with $@ as its arguments; extra environment comes from the
# caller's `VAR=value run ...` prefix. Sets STATUS.
run() {
    STATUS=0
    PATH="$BIN:$PATH" FAKE_STATE="$STATE" TMPDIR="$SANDBOX" \
        BERRYDB_DOCKER_TEST_LOG="$SANDBOX/test-docker.log" \
        bash "$SANDBOX/scripts/test-docker.sh" "$@" > "$OUT" 2>&1 || STATUS=$?
}

line_of() { # first line number in docker.calls matching the pattern, or 0
    local n
    n="$(grep -nE "$1" "$STATE/docker.calls" | head -1 | cut -d: -f1)"
    echo "${n:-0}"
}

downs_after_up() {
    local up
    up="$(line_of 'ARGS=compose .* up ')"
    [ "$up" -gt 0 ] || { echo 0; return; }
    tail -n "+$up" "$STATE/docker.calls" | grep -cE 'ARGS=compose .* down -t 2 --remove-orphans$'
}

# Every suite whose @Suite trait reads a test server must be in the
# script's list of suites a full run requires. One that also needs
# BERRYDB_PERF measures a release build and is off in a full run.
required="$(script_list REQUIRED_SUITES)"
missing=""
while IFS= read -r name; do
    printf '%s\n' "$required" | grep -qxF "$name" || missing="$missing [$name]"
done < <(find "$REAL_ROOT/Packages" "$REAL_ROOT/App" -name '*.swift' -print0 |
    xargs -0 perl -0777 -ne 'while (/\@Suite\(\s*"([^"]+)"([^)]*(?:\([^)]*\)[^)]*)*)\)/g) { my ($n, $t) = ($1, $2); print "$n\n" if $t =~ /TestServer|tlsTunnel/ && $t !~ /BERRYDB_PERF/ }')
check "every suite that reads a test server is required by a full run" \
    "$([ -z "$missing" ]; echo $?)" "not in the list:$missing"

required="$(script_list REQUIRED_TESTS)"
missing=""
found=0
while IFS= read -r name; do
    found=$((found + 1))
    printf '%s\n' "$required" | grep -qxF "$name" || missing="$missing [$name]"
done < <(gated_tests)
check "every test gated on a test server is required by a full run" \
    "$([ -z "$missing" ] && [ "$found" -gt 0 ]; echo $?)" "found $found, not in the list:$missing"

# The script checks each family smoke suite against its own copy of the
# family lists of TestServers.swift; the two must name the same variables in
# the same order, or a server added to a list would never be checked.
swift_families="$(perl -0777 -ne '
    while (/static let \w+Family = family\(\s*\[(.*?)\]\s*\)/sg) {
        my @v = ($1 =~ /"([A-Z0-9_]+)"/g); print join(" ", @v), "\n";
    }' "$REAL_ROOT/Packages/BerryDriverTestKit/Sources/TestServers.swift" | LC_ALL=C sort)"
script_families="$(script_list FAMILY_SMOKE | cut -d'|' -f3 | LC_ALL=C sort)"
check "the script's family lists match TestServers.swift" \
    "$([ -n "$swift_families" ] && [ "$swift_families" = "$script_families" ]; echo $?)" \
    "TestServers.swift: $(echo $swift_families | tr '\n' ';') script: $(echo $script_families | tr '\n' ';')"

# Every variable of a family is exported by a service, and every service of
# the `latest` profile exports a variable some family reads: a newest-release
# server no test reads would cost memory on every run and test nothing.
table="$(script_list SERVICE_TABLE)"
missing=""
for v in $(script_list FAMILY_SMOKE | cut -d'|' -f3); do
    printf '%s\n' "$table" | awk -v v="$v" '$2 == v { found = 1 } END { exit !found }' || missing="$missing $v"
done
for service in $(awk '/^  [a-z0-9-]+:$/ { name = $1; sub(/:$/, "", name) } /profiles: \[latest\]/ { print name }' "$REAL_ROOT/Tests/docker/compose.yml"); do
    v="$(printf '%s\n' "$table" | awk -v s="$service" '$1 == s { print $2; exit }')"
    { [ -n "$v" ] && script_list FAMILY_SMOKE | cut -d'|' -f3 | tr ' ' '\n' | grep -qxF "$v"; } || missing="$missing $service"
done
check "every family variable has a service and every latest service is in a family" \
    "$([ -z "$missing" ]; echo $?)" "unmatched:$missing"

# --- Full run ---------------------------------------------------------------

setup
BERRYDB_TEST_SQLSERVER_HANG_PROBE=1 FAKE_SWIFT_LOG="$GOOD_LOG" run
check "full run passes on a log where every required suite ran" "$STATUS" "exit $STATUS"
down1="$(line_of 'ARGS=compose .* down ')"
up="$(line_of 'ARGS=compose .* up ')"
check "down runs before up" "$([ "$down1" -gt 0 ] && [ "$down1" -lt "$up" ]; echo $?)" "down at $down1, up at $up"
check "no down removes volumes" "$(grep -E 'ARGS=compose .* down' "$STATE/docker.calls" | grep -qE ' -v( |$)|--volumes'; [ $? -ne 0 ]; echo $?)" \
    "$(grep -E ' down' "$STATE/docker.calls")"
check "up and down carry the same COMPOSE_PROFILES" \
    "$(grep -E 'ARGS=compose .* (up|down) ' "$STATE/docker.calls" | grep -vc '^COMPOSE_PROFILES=mariadb,kv,libsql,ssh,latest ' | grep -qx 0; echo $?)" \
    "$(grep -E ' (up|down) ' "$STATE/docker.calls")"
check "up and down carry BERRYDB_TLS_CERTS" \
    "$(grep -E 'ARGS=compose .* (up|down) ' "$STATE/docker.calls" | grep -vc ' CERTS=set ' | grep -qx 0; echo $?)" \
    "$(grep -E ' (up|down) ' "$STATE/docker.calls")"
names="$(line_of 'ARGS=compose .*-f .*tls-tunnel/compose.yml config --services')"
check "service names are checked before up" "$([ "$names" -gt 0 ] && [ "$names" -lt "$up" ]; echo $?)" "config at $names, up at $up"
tmpfs="$(line_of 'ARGS=image inspect')"
check "tmpfs is checked after up" "$([ "$tmpfs" -gt "$up" ]; echo $?)" "image inspect at $tmpfs, up at $up"
check "the full run starts every service, both files loaded" \
    "$(grep 'ARGS=compose .* up ' "$STATE/docker.calls" | grep -q 'tls-tunnel/compose.yml up -d --wait --build$'; echo $?)" \
    "$(grep ' up ' "$STATE/docker.calls")"
check "a full run starts the slow servers before the others" \
    "$([ "$(grep 'ARGS=compose .* up ' "$STATE/docker.calls" | sed 's/.* up /up /' | tr '\n' '|')" = \
        'up -d --wait mssql mssql2025 elasticsearch elasticsearch96|up -d --wait --build|' ]; echo $?)" \
    "$(grep ' up ' "$STATE/docker.calls")"
check "exactly one final down after up" "$([ "$(downs_after_up)" -eq 1 ]; echo $?)" "$(downs_after_up) downs"
check "the SQL Server step runs without parallelism" \
    "$(grep -qx 'ARGS=test --skip-build --ignore-lock --filter SQLServer --no-parallel' "$STATE/swift.calls"; echo $?)" "$(grep ARGS "$STATE/swift.calls")"
check "the main step skips SQL Server, the stdio suite and BerryUI" \
    "$(grep -qxF 'ARGS=test --skip-build --ignore-lock --skip BerryMCPStdioTests --skip SQLServer --skip BerryUITests\.' "$STATE/swift.calls"; echo $?)" "$(grep ARGS "$STATE/swift.calls")"
check "the stdio suite runs on its own" \
    "$(grep -qx 'ARGS=test --skip-build --ignore-lock --filter BerryMCPStdioTests' "$STATE/swift.calls"; echo $?)" "$(grep ARGS "$STATE/swift.calls")"
sed -n 's/^ARGS=//p' "$STATE/swift.calls" > "$TMP/swift.args"
division="$(python3 -I "$REAL_ROOT/scripts/check-test-division.py" "$TMP/swift.args" 2>&1)"
check "each test runs in one of the steps" "$?" "$(echo "$division" | tail -n 20)"
# The calls for BerryUI of the script that CI runs, without what only one of
# the two scripts adds.
ui_filters() { grep -F -e '--filter BerryUITests' "$1" | sed 's/^.*--skip-build //; s/--ignore-lock //; s/ --skip SQLServer$//'; }
(cd "$TMP" && SWIFT="$BIN/swift" FAKE_STATE="$TMP" "$REAL_ROOT/scripts/run-test-suite.sh" "$TMP/suite.log") > /dev/null 2>&1
check "BerryUI is divided as in CI" \
    "$([ "$(ui_filters "$TMP/swift.args" | wc -l)" -gt 1 ] && [ "$(ui_filters "$TMP/swift.args")" = "$(ui_filters "$TMP/swift.calls")" ]; echo $?)" \
    "here: $(ui_filters "$TMP/swift.args" | tr '\n' ';') in CI: $(ui_filters "$TMP/swift.calls" | tr '\n' ';')"
check "everything is built once, before the first tests" \
    "$([ "$(grep '^ARGS=' "$STATE/swift.calls" | head -1)" = 'ARGS=build --build-tests' ] &&
        [ "$(grep -c '^ARGS=build' "$STATE/swift.calls")" -eq 1 ]; echo $?)" "$(grep ARGS "$STATE/swift.calls")"
steps="$(grep -c '^ARGS=test' "$STATE/swift.calls")"
check "the output of the SQL Server tests is in the log" \
    "$(grep -qx 'from the SQL Server tests' "$SANDBOX/test-docker.log" && [ ! -e "$SANDBOX/test-docker.log.sqlserver" ]; echo $?)" \
    "$(tail -5 "$SANDBOX/test-docker.log")"
check "a full run never sets the SQL Server hang switch" \
    "$(grep -q 'BERRYDB_TEST_SQLSERVER_HANG_PROBE' "$STATE/swift.calls"; [ $? -ne 0 ]; echo $?)" "$(grep HANG "$STATE/swift.calls")"
expected="$(printf '%s\n' BERRYDB_TEST_DYNAMODB BERRYDB_TEST_ELASTICSEARCH BERRYDB_TEST_LIBSQL BERRYDB_TEST_MARIADB \
    BERRYDB_TEST_MONGO BERRYDB_TEST_MONGO_RS BERRYDB_TEST_MYSQL BERRYDB_TEST_POSTGRES BERRYDB_TEST_QDRANT \
    BERRYDB_TEST_REDIS BERRYDB_TEST_REDIS_BUSY BERRYDB_TEST_SQLSERVER BERRYDB_TEST_SSH BERRYDB_TEST_TLS_CA BERRYDB_TEST_TLS_SSH \
    BERRYDB_TEST_POSTGRES19 BERRYDB_TEST_MYSQL97 BERRYDB_TEST_MYSQL2610 BERRYDB_TEST_MARIADB131 \
    BERRYDB_TEST_MSSQL2025 BERRYDB_TEST_MONGO9 BERRYDB_TEST_QDRANT120 BERRYDB_TEST_ELASTICSEARCH96 \
    BERRYDB_TEST_SSH_KEYS BERRYDB_TEST_SSH_ECDSA_HOST BERRYDB_TEST_SSH_RSA_HOST BERRYDB_TEST_SSH_JUMP \
    BERRYDB_TEST_SSH_REKEY BERRYDB_TEST_SSH_OLD_OPENSSH BERRYDB_TEST_SSH_CODES |
    LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
seen="$(awk '/^ARGS=/ { n++ } n == 1 && /^ENV / { sub(/^ENV /, ""); sub(/=.*/, ""); print }' "$STATE/swift.calls" |
    LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
check "a full run exports every BERRYDB_TEST_* variable" "$([ "$seen" = "$expected" ]; echo $?)" "saw: $seen"
check "BERRYDB_TEST_TLS_CA points at the generated CA" \
    "$(grep -qE '^ENV BERRYDB_TEST_TLS_CA=/.*/berrydb-test-certs\.[^/]+/ca\.pem$' "$STATE/swift.calls"; echo $?)" "$(grep TLS_CA "$STATE/swift.calls" | head -1)"
check "the log names FreeTDS, Docker memory and the engine versions" \
    "$(grep -q 'freetds: freetds 0.0' "$SANDBOX/test-docker.log" && grep -q 'Docker memory: 16384 MiB total' "$SANDBOX/test-docker.log" &&
        grep -q 'mariadb118 version: fake-version 1.0' "$SANDBOX/test-docker.log"; echo $?)" "$(grep 'test-docker:' "$SANDBOX/test-docker.log" | head -20)"
check "the certificates are removed after the run" \
    "$(ls -d "$SANDBOX"/berrydb-test-certs.* >/dev/null 2>&1; [ $? -ne 0 ]; echo $?)" "$(ls -d "$SANDBOX"/berrydb-test-certs.* 2>/dev/null)"

setup
FAKE_SWIFT_LOG="$GOOD_LOG" FAKE_SWIFT_STATUS=1 run
check "a failing swift test fails the run" "$([ "$STATUS" -eq 1 ]; echo $?)" "exit $STATUS"
check "a failing swift test still stops the project" "$([ "$(downs_after_up)" -eq 1 ]; echo $?)" "$(downs_after_up) downs"
check "a failing first step does not stop the others" "$([ "$(grep -c '^ARGS=test' "$STATE/swift.calls")" -eq "$steps" ]; echo $?)" \
    "$(grep ARGS "$STATE/swift.calls")"

setup
FAKE_SWIFT_LOG="$GOOD_LOG" FAKE_SWIFT_SQLSERVER_STATUS=1 run
check "failing SQL Server tests fail the run" "$([ "$STATUS" -eq 1 ]; echo $?)" "exit $STATUS"

setup
FAKE_SWIFT_BUILD_STATUS=1 run
check "a failing build ends the run before the tests" \
    "$([ "$STATUS" -eq 1 ] && ! grep -q '^ARGS=test' "$STATE/swift.calls"; echo $?)" "exit $STATUS, $(grep ARGS "$STATE/swift.calls")"

for suite in "Redis driver conformance" "libSQL driver conformance" "MySQL family smoke" "TLS through an SSH tunnel" "Postgres driver conformance"; do
    setup
    { grep -vF "Suite \"$suite\" started" "$GOOD_LOG"; echo "➜ Suite \"$suite\" skipped."; } > "$TMP/skipped.log"
    FAKE_SWIFT_LOG="$TMP/skipped.log" run
    check "a skipped \"$suite\" fails the run" \
        "$([ "$STATUS" -ne 0 ] && grep -qF "skipped: $suite" "$OUT"; echo $?)" "exit $STATUS"
done

for test in 'pgDumpInsertsOutputImports()' "\"Through a real SSH tunnel psql dials the port opened for it and reaches the server\""; do
    setup
    { grep -vF "Test $test started" "$GOOD_LOG"; echo "➜ Test $test skipped."; } > "$TMP/skipped.log"
    FAKE_SWIFT_LOG="$TMP/skipped.log" run
    check "a skipped test $test fails the run" \
        "$([ "$STATUS" -ne 0 ] && grep -qF "skipped: $test" "$OUT"; echo $?)" "exit $STATUS"
done

setup
grep -vF 'Suite "Workspace Redis key-value" started' "$GOOD_LOG" > "$TMP/absent.log"
FAKE_SWIFT_LOG="$TMP/absent.log" run
check "a required suite that never started fails the run" \
    "$([ "$STATUS" -ne 0 ] && grep -qF "did not run: Workspace Redis key-value" "$OUT"; echo $?)" "exit $STATUS"

setup
grep -vF 'Test pgDumpInsertsOutputImports() started' "$GOOD_LOG" > "$TMP/absent.log"
FAKE_SWIFT_LOG="$TMP/absent.log" run
check "a required test with neither a start line nor a result line fails the run" \
    "$([ "$STATUS" -ne 0 ] && grep -qF "did not run: pgDumpInsertsOutputImports()" "$OUT"; echo $?)" "exit $STATUS"

# `swift test` drops lines of the test output now and then (the comment above
# ran_in_log in the script says how), so the result line of a suite or test
# proves that it ran as well as its start line does. Each result line has
# the form a real run printed, known issues included.
for pair in 'Test postgresMetadataStatementsAreBoundedInATransactionOfTheirOwn()|✔ Test postgresMetadataStatementsAreBoundedInATransactionOfTheirOwn() passed after 1.434 seconds.' \
    'Test pgDumpInsertsOutputImports()|━ Test pgDumpInsertsOutputImports() passed after 0.763 seconds with 1 known issue.' \
    "Test \"Through a real SSH tunnel psql dials the port opened for it and reaches the server\"|✔ Test \"Through a real SSH tunnel psql dials the port opened for it and reaches the server\" passed after 2.117 seconds." \
    'Suite "Workspace Redis key-value"|✔ Suite "Workspace Redis key-value" passed after 0.103 seconds.' \
    'Suite "Mongo driver conformance"|━ Suite "Mongo driver conformance" passed after 6.797 seconds with 3 known issues.'; do
    IFS='|' read -r subject result <<< "$pair"
    setup
    { grep -vF "$subject started" "$GOOD_LOG"; echo "$result"; } > "$TMP/result-only.log"
    FAKE_SWIFT_LOG="$TMP/result-only.log" run
    check "a result line without a start line counts as run: $result" \
        "$([ "$STATUS" -eq 0 ] && ! grep -qF "did not run" "$OUT"; echo $?)" "exit $STATUS"
done

# A failed suite or test did run; `swift test` fails the run with its exit
# status, and the check neither hides that nor reports "did not run".
for pair in 'Test pgDumpInsertsOutputImports()|✘ Test pgDumpInsertsOutputImports() failed after 37.805 seconds with 1 issue.' \
    'Suite "Workspace Redis key-value"|✘ Suite "Workspace Redis key-value" failed after 1.033 seconds with 2 issues.'; do
    IFS='|' read -r subject result <<< "$pair"
    setup
    { grep -vF "$subject started" "$GOOD_LOG"; echo "$result"; } > "$TMP/result-only.log"
    FAKE_SWIFT_LOG="$TMP/result-only.log" FAKE_SWIFT_STATUS=1 run
    check "a failed result line without a start line still fails the run: $result" \
        "$([ "$STATUS" -eq 1 ] && ! grep -qF "did not run" "$OUT"; echo $?)" "exit $STATUS"
done

# The result line of "SSH tunnel byte probe" says nothing about "SSH tunnel",
# and neither does that of a test whose name only starts the same way.
setup
{
    grep -vF -e 'Suite "SSH tunnel" started' -e 'Test aSQLDatabaseComesBack() started' "$GOOD_LOG"
    echo '✔ Suite "SSH tunnel byte probe" passed after 0.412 seconds.'
    echo '✔ Test aSQLDatabaseComesBack(server:) with 2 test cases passed after 0.412 seconds.'
} > "$TMP/other-result.log"
FAKE_SWIFT_LOG="$TMP/other-result.log" run
check "the result line of another suite or test does not count" \
    "$([ "$STATUS" -ne 0 ] && grep -qxF "  did not run: SSH tunnel" "$OUT" &&
        grep -qxF "  did not run: aSQLDatabaseComesBack()" "$OUT"; echo $?)" "exit $STATUS"

# A skipped suite or test prints no start line and no result line; a skip
# with a comment ends in the comment instead of a full stop.
for pair in 'Suite "Redis driver conformance"|➜ Suite "Redis driver conformance" skipped: "BERRYDB_TEST_REDIS is not set"|skipped: Redis driver conformance' \
    'Test pgDumpInsertsOutputImports()|➜ Test pgDumpInsertsOutputImports() skipped: "MSSQL is a MariaDB SQL mode; MySQL 8.4.11 refuses it"|skipped: pgDumpInsertsOutputImports()'; do
    IFS='|' read -r subject result message <<< "$pair"
    setup
    { grep -vF "$subject started" "$GOOD_LOG"; echo "$result"; } > "$TMP/skipped.log"
    FAKE_SWIFT_LOG="$TMP/skipped.log" run
    check "a skip with a comment fails the run: $result" \
        "$([ "$STATUS" -ne 0 ] && grep -qxF "  $message" "$OUT"; echo $?)" "exit $STATUS"
done

setup
grep -v 'BERRYDB_TEST_MARIADB to reportsServerVersion' "$GOOD_LOG" > "$TMP/one-case.log"
FAKE_SWIFT_LOG="$TMP/one-case.log" run
check "MySQL family smoke without its MariaDB case fails the run" \
    "$([ "$STATUS" -ne 0 ] && grep -qF "MySQL family smoke ran on 4 servers, expected 5" "$OUT"; echo $?)" "exit $STATUS"

# The newest release of each engine is checked like the baseline. Taking out
# BERRYDB_TEST_MYSQL's case also checks that BERRYDB_TEST_MYSQL97 and
# BERRYDB_TEST_MYSQL2610, which start with the same name, are not counted
# in its place.
for pair in "MySQL family smoke|BERRYDB_TEST_MYSQL|4 servers, expected 5" \
    "MySQL family smoke|BERRYDB_TEST_MYSQL2610|4 servers, expected 5" \
    "Postgres family smoke|BERRYDB_TEST_POSTGRES19|1 servers, expected 2" \
    "SQL Server family smoke|BERRYDB_TEST_MSSQL2025|1 servers, expected 2" \
    "Mongo family smoke|BERRYDB_TEST_MONGO9|1 servers, expected 2" \
    "Qdrant family smoke|BERRYDB_TEST_QDRANT120|1 servers, expected 2" \
    "Elasticsearch family smoke|BERRYDB_TEST_ELASTICSEARCH96|1 servers, expected 2"; do
    IFS='|' read -r suite variable counts <<< "$pair"
    setup
    grep -vF "→ $variable to reportsServerVersion" "$GOOD_LOG" > "$TMP/missing-case.log"
    FAKE_SWIFT_LOG="$TMP/missing-case.log" run
    check "$suite without its $variable case fails the run" \
        "$([ "$STATUS" -ne 0 ] && grep -qF "$suite ran on $counts" "$OUT"; echo $?)" "exit $STATUS"
done

for pair in "MySQL family smoke|MySQLFamilySmokeTests VERSION()|BERRYDB_TEST_MYSQL97" \
    "MySQL family smoke|MySQLFamilySmokeTests VERSION()|BERRYDB_TEST_MYSQL" \
    "Postgres family smoke|PostgresFamilySmokeTests version()|BERRYDB_TEST_POSTGRES19" \
    "SQL Server family smoke|SQLServerFamilySmokeTests @@VERSION|BERRYDB_TEST_MSSQL2025" \
    "Mongo family smoke|MongoFamilySmokeTests buildInfo|BERRYDB_TEST_MONGO9" \
    "Qdrant family smoke|QdrantFamilySmokeTests GET /|BERRYDB_TEST_QDRANT120" \
    "Elasticsearch family smoke|ElasticsearchFamilySmokeTests GET /|BERRYDB_TEST_ELASTICSEARCH96"; do
    IFS='|' read -r suite line variable <<< "$pair"
    setup
    grep -vF "$line $variable: " "$GOOD_LOG" > "$TMP/missing-version.log"
    FAKE_SWIFT_LOG="$TMP/missing-version.log" run
    check "a log without the version line of $variable fails the run" \
        "$([ "$STATUS" -ne 0 ] && grep -qF "no $line line for $variable from $suite" "$OUT"; echo $?)" "exit $STATUS"
done

setup
grep -v 'VERSION() BERRYDB_TEST_MARIADB: ' "$GOOD_LOG" > "$TMP/no-mariadb.log"
FAKE_SWIFT_LOG="$TMP/no-mariadb.log" run
check "a log without the MariaDB VERSION() line fails the run" \
    "$([ "$STATUS" -ne 0 ] && grep -qF "no MariaDB VERSION() line" "$OUT"; echo $?)" "exit $STATUS"

# A MySQL version behind BERRYDB_TEST_MARIADB131 still prints its line, so
# only the MariaDB check can catch it.
setup
sed 's/BERRYDB_TEST_MARIADB131: .*/BERRYDB_TEST_MARIADB131: 9.7.4/' "$GOOD_LOG" > "$TMP/mysql-as-mariadb131.log"
FAKE_SWIFT_LOG="$TMP/mysql-as-mariadb131.log" run
check "a MariaDB 13.1 line without MariaDB in it fails the run" \
    "$([ "$STATUS" -ne 0 ] && grep -qF "no MariaDB VERSION() line for BERRYDB_TEST_MARIADB131" "$OUT"; echo $?)" "exit $STATUS"

setup
sed -i.bak 's/^  tls-bastion:$/  sshd:/' "$SANDBOX/Tests/docker/tls-tunnel/compose.yml"
FAKE_SWIFT_LOG="$GOOD_LOG" run
check "a service name used in both files stops the run before up" \
    "$([ "$STATUS" -ne 0 ] && [ "$(line_of 'ARGS=compose .* up ')" -eq 0 ] && grep -q 'used in both compose files: sshd' "$OUT"; echo $?)" "exit $STATUS"

setup
FAKE_MISSING_TMPFS=mariadb118 FAKE_SWIFT_LOG="$GOOD_LOG" run
check "an image VOLUME without a tmpfs fails the run and names the service" \
    "$([ "$STATUS" -ne 0 ] && grep -qF 'without a tmpfs in the compose file: mariadb118:/data' "$OUT" &&
        [ ! -s "$STATE/swift.calls" ]; echo $?)" "exit $STATUS"
check "the missing tmpfs still stops the project" "$([ "$(downs_after_up)" -eq 1 ]; echo $?)" "$(downs_after_up) downs"

setup
FAKE_SLOW_UP_FAILS=1 FAKE_SWIFT_LOG="$GOOD_LOG" run
check "a slow server that does not start fails the run before any test" \
    "$([ "$STATUS" -ne 0 ] && grep -q 'compose up failed' "$OUT" && [ ! -s "$STATE/swift.calls" ]; echo $?)" "exit $STATUS"
check "a slow server that does not start still stops the project" "$([ "$(downs_after_up)" -eq 1 ]; echo $?)" "$(downs_after_up) downs"

setup
FAKE_STATS="$(printf 'other-db 10.5GiB / 15.6GiB\nother-cache 512MiB / 15.6GiB')" FAKE_SWIFT_LOG="$GOOD_LOG" run
check "too little free memory stops the run before up and names the largest container" \
    "$([ "$STATUS" -ne 0 ] && [ "$(line_of 'ARGS=compose .* up ')" -eq 0 ] && grep -q '10752 other-db' "$OUT"; echo $?)" "exit $STATUS"

# --- One service --------------------------------------------------------------

setup
BERRYDB_TEST_MYSQL=127.0.0.1:1:u:p BERRYDB_TEST_SQLSERVER_HANG_PROBE=1 run --service mssql -- fake-cmd one "two words"
check "--service mssql passes" "$STATUS" "exit $STATUS"
check "--service mssql starts only mssql" \
    "$(grep 'ARGS=compose .* up ' "$STATE/docker.calls" | grep -q 'up -d --wait --build mssql$'; echo $?)" "$(grep ' up ' "$STATE/docker.calls")"
check "--service runs the command it was given, arguments intact" \
    "$(grep -qx 'ARGS=one two words' "$STATE/cmd.calls"; echo $?)" "$(grep ARGS "$STATE/cmd.calls")"
check "--service runs no swift test" "$(grep -q '^ARGS=test' "$STATE/swift.calls"; [ $? -ne 0 ]; echo $?)" "$(cat "$STATE/swift.calls")"
seen="$(grep -E '^ENV BERRYDB_TEST_' "$STATE/cmd.calls" | sed 's/^ENV //; s/=.*//' | tr '\n' ' ' | sed 's/ $//')"
check "--service mssql exports only its variable and keeps the hang switch" \
    "$([ "$seen" = "BERRYDB_TEST_SQLSERVER BERRYDB_TEST_SQLSERVER_HANG_PROBE" ]; echo $?)" "saw: $seen"
check "--service mssql stops the project once" "$([ "$(downs_after_up)" -eq 1 ]; echo $?)" "$(downs_after_up) downs"

setup
BERRYDB_TEST_MARIADB=127.0.0.1:1:u:p run --service sshd --service mysql84 -- fake-cmd
check "two --service flags start both services" \
    "$(grep 'ARGS=compose .* up ' "$STATE/docker.calls" | grep -q 'up -d --wait --build sshd mysql84$'; echo $?)" "$(grep ' up ' "$STATE/docker.calls")"
seen="$(grep -E '^ENV BERRYDB_TEST_' "$STATE/cmd.calls" | sed 's/^ENV //; s/=.*//' | tr '\n' ' ' | sed 's/ $//')"
check "two --service flags export exactly their two variables" \
    "$([ "$seen" = "BERRYDB_TEST_MYSQL BERRYDB_TEST_SSH" ]; echo $?)" "saw: $seen"

setup
BERRYDB_TEST_MYSQL=127.0.0.1:1:u:p BERRYDB_TEST_MYSQL2610=127.0.0.1:2:u:p BERRYDB_TEST_MARIADB=127.0.0.1:3:u:p \
    BERRYDB_TEST_MARIADB131=127.0.0.1:4:u:p run --service mysql97 -- fake-cmd
check "--service mysql97 starts only mysql97" \
    "$(grep 'ARGS=compose .* up ' "$STATE/docker.calls" | grep -q 'up -d --wait --build mysql97$'; echo $?)" "$(grep ' up ' "$STATE/docker.calls")"
seen="$(grep -E '^ENV BERRYDB_TEST_' "$STATE/cmd.calls" | sed 's/^ENV //; s/=.*//' | tr '\n' ' ' | sed 's/ $//')"
check "--service mysql97 exports only BERRYDB_TEST_MYSQL97, none of the other MySQL family variables" \
    "$([ "$seen" = "BERRYDB_TEST_MYSQL97" ]; echo $?)" "saw: $seen"
check "--service mysql97 runs with the latest profile enabled" \
    "$(grep -E 'ARGS=compose .* up ' "$STATE/docker.calls" | grep -q '^COMPOSE_PROFILES=mariadb,kv,libsql,ssh,latest '; echo $?)" \
    "$(grep ' up ' "$STATE/docker.calls")"

# The public-key bastions accept no password, so their variables end in an
# empty password field, which must reach the tests intact.
setup
BERRYDB_TEST_SSH=127.0.0.1:1:u:p run --service ssh-rsa-host -- fake-cmd
check "--service ssh-rsa-host starts only ssh-rsa-host with the ssh profile enabled" \
    "$(grep -E 'ARGS=compose .* up ' "$STATE/docker.calls" | grep -q '^COMPOSE_PROFILES=mariadb,kv,libsql,ssh,latest .*up -d --wait --build ssh-rsa-host$'; echo $?)" \
    "$(grep ' up ' "$STATE/docker.calls")"
seen="$(grep -E '^ENV BERRYDB_TEST_' "$STATE/cmd.calls" | sed 's/^ENV //' | tr '\n' ' ' | sed 's/ $//')"
check "--service ssh-rsa-host exports only its variable, empty password field included" \
    "$([ "$seen" = "BERRYDB_TEST_SSH_RSA_HOST=127.0.0.1:22259:berry:" ]; echo $?)" "saw: $seen"

# ssh-old-openssh is the one service built from a Dockerfile of this repo.
# Without --build, compose starts the image an earlier run built, however
# the Dockerfile changed since.
setup
run --service ssh-old-openssh -- fake-cmd
check "--service ssh-old-openssh builds its image before it starts it" \
    "$(grep -E 'ARGS=compose .* up ' "$STATE/docker.calls" | grep -q ' up -d --wait --build ssh-old-openssh$'; echo $?)" \
    "$(grep ' up ' "$STATE/docker.calls")"
seen="$(grep -E '^ENV BERRYDB_TEST_' "$STATE/cmd.calls" | sed 's/^ENV //' | tr '\n' ' ' | sed 's/ $//')"
check "--service ssh-old-openssh exports only its variable" \
    "$([ "$seen" = "BERRYDB_TEST_SSH_OLD_OPENSSH=127.0.0.1:22289:berry:" ]; echo $?)" "saw: $seen"

# Ends that the output of the tests does not mention.
setup
echo "left by an earlier run" > "$SANDBOX/test-docker.log.exit-trace"
printf '◇ Test run started.\n✔ Test run with 1 test in 1 suite passed after 0.1 seconds.\n' > "$TMP/whole.log"
FAKE_CMD_LOG="$TMP/whole.log" run --service mssql --service mssql2025 -- fake-cmd
check "a run in which nothing ended early reports nothing" \
    "$([ "$STATUS" -eq 0 ] && ! grep -qE 'is not running|without a summary|something else ended|left by an earlier run' "$OUT"; echo $?)" "exit $STATUS"

setup
printf '◇ Test run started.\n◇ Test run started.\n✔ Test run with 2 tests in 1 suite passed after 0.1 seconds.\n' > "$TMP/cut.log"
FAKE_CMD_LOG="$TMP/cut.log" FAKE_DEAD_SERVICE=mssql2025 FAKE_EXIT_TRACE="Test process 7 ended early" \
    run --service mssql --service mssql2025 -- fake-cmd
check "a server that ended is named with its exit code and its last log lines" \
    "$(grep -q 'server mssql2025 is not running: exited, exit code 139, out of memory: false' "$OUT" &&
        grep -qx 'last words of mssql2025' "$OUT" && ! grep -q 'server mssql is not running' "$OUT"; echo $?)" "$(cat "$OUT")"
check "a test process without a summary is counted" \
    "$(grep -q '1 test process(es) without a summary' "$OUT"; echo $?)" "$(cat "$OUT")"
check "what the test processes said of their own end is in the log" \
    "$(grep -qx 'Test process 7 ended early' "$SANDBOX/test-docker.log"; echo $?)" "$(cat "$OUT")"
check "the report does not change the result" "$([ "$STATUS" -eq 0 ]; echo $?)" "exit $STATUS"

setup
FAKE_SWIFT_LOG="$GOOD_LOG" FAKE_DEAD_SERVICE=mssql2025 run
check "a full run names a server that ended" \
    "$(grep -q 'server mssql2025 is not running: exited, exit code 139' "$OUT"; echo $?)" "exit $STATUS"

setup
run --service nosuch -- fake-cmd
check "an unknown service is refused before up" \
    "$([ "$STATUS" -eq 2 ] && [ "$(line_of 'ARGS=compose .* up ')" -eq 0 ]; echo $?)" "exit $STATUS"

setup
printf '%s\n' '➜ Suite "MySQL family smoke" skipped.' '➜ Test reportsServerVersion(server:) skipped.' > "$TMP/label-skipped.log"
FAKE_CMD_LOG="$TMP/label-skipped.log" run --service mariadb118 --expect-label -- fake-cmd
check "--expect-label fails when the suite was skipped" \
    "$([ "$STATUS" -ne 0 ] && grep -q 'no test case named after BERRYDB_TEST_MARIADB ran' "$OUT"; echo $?)" "exit $STATUS"

setup
echo '◇ Test case passing 1 argument server → BERRYDB_TEST_MYSQL to reportsServerVersion(server:) started.' > "$TMP/label-other.log"
FAKE_CMD_LOG="$TMP/label-other.log" run --service mariadb118 --expect-label -- fake-cmd
check "--expect-label fails when only another server's cases ran" "$([ "$STATUS" -ne 0 ]; echo $?)" "exit $STATUS"

setup
echo '◇ Test case passing 1 argument server → BERRYDB_TEST_MARIADB to reportsServerVersion(server:) started.' > "$TMP/label-ran.log"
FAKE_CMD_LOG="$TMP/label-ran.log" run --service mariadb118 --expect-label -- fake-cmd
check "--expect-label passes when a case of the started server ran" "$STATUS" "exit $STATUS"

setup
echo '◇ Test case passing 1 argument server → BERRYDB_TEST_MONGO9 to reportsServerVersion(server:) started.' > "$TMP/label-prefix.log"
FAKE_CMD_LOG="$TMP/label-prefix.log" run --service mongo --expect-label -- fake-cmd
check "--expect-label does not take a case of BERRYDB_TEST_MONGO9 for one of BERRYDB_TEST_MONGO" \
    "$([ "$STATUS" -ne 0 ]; echo $?)" "exit $STATUS"

setup
echo '◇ Test case passing 1 argument server → BERRYDB_TEST_MSSQL2025 to reportsServerVersion(server:) started.' > "$TMP/label-latest.log"
FAKE_CMD_LOG="$TMP/label-latest.log" run --service mssql2025 --expect-label -- fake-cmd
check "--expect-label passes when a case of a latest-profile server ran" "$STATUS" "exit $STATUS"

# --- TERM while the tests run, as a supervisor's timeout sends it -------------

term_case() { # name, script arguments...
    local name="$1" pid waited=0 sleeper beside=""
    shift
    [ $# -gt 0 ] || beside=sqlserver
    setup
    PATH="$BIN:$PATH" FAKE_STATE="$STATE" TMPDIR="$SANDBOX" FAKE_SWIFT_HANG=1 \
        BERRYDB_DOCKER_TEST_LOG="$SANDBOX/test-docker.log" \
        bash "$SANDBOX/scripts/test-docker.sh" "$@" > "$OUT" 2>&1 &
    pid=$!
    while [ ! -s "$STATE/hang.pid" ] || [ ! -s "$STATE/$beside/hang.pid" ]; do
        [ "$waited" -lt 100 ] || break
        sleep 0.1
        waited=$((waited + 1))
    done
    sleeper="$(cat "$STATE/hang.pid" 2>/dev/null)"
    kill -TERM "$pid"
    STATUS=0
    wait "$pid" || STATUS=$?
    check "$name: TERM ends the run with a failure" "$([ "$STATUS" -eq 143 ]; echo $?)" "exit $STATUS"
    check "$name: TERM stops the project exactly once" "$([ "$(downs_after_up)" -eq 1 ]; echo $?)" "$(downs_after_up) downs"
    sleep 0.2
    check "$name: TERM stops the running command" \
        "$([ -n "$sleeper" ] && ! kill -0 "$sleeper" 2>/dev/null; echo $?)" "pid ${sleeper:-none} still running"
    grandchild="$(cat "$STATE/grandchild.pid" 2>/dev/null)"
    check "$name: TERM stops the processes the command started" \
        "$([ -n "$grandchild" ] && ! kill -0 "$grandchild" 2>/dev/null; echo $?)" "pid ${grandchild:-none} still running"
    if [ -n "$beside" ]; then
        for file in "$STATE/$beside/hang.pid" "$STATE/$beside/grandchild.pid"; do
            other="$(cat "$file" 2>/dev/null)"
            check "$name: TERM stops the SQL Server tests (${file##*/})" \
                "$([ -n "$other" ] && ! kill -0 "$other" 2>/dev/null; echo $?)" "pid ${other:-none} still running"
            [ -n "$other" ] && kill "$other" 2>/dev/null
        done
    fi
    [ -n "$sleeper" ] && kill "$sleeper" 2>/dev/null
    [ -n "$grandchild" ] && kill "$grandchild" 2>/dev/null
}
term_case "full run"
term_case "--service mssql" --service mssql -- fake-cmd

# A second TERM while `down` runs, as when a supervisor signals both `make`
# and the script, must not cut `down` short.
setup
PATH="$BIN:$PATH" FAKE_STATE="$STATE" TMPDIR="$SANDBOX" FAKE_SWIFT_HANG=1 FAKE_SLOW_DOWN=1 \
    BERRYDB_DOCKER_TEST_LOG="$SANDBOX/test-docker.log" \
    bash "$SANDBOX/scripts/test-docker.sh" > "$OUT" 2>&1 &
pid=$!
waited=0
while [ ! -s "$STATE/hang.pid" ] && [ "$waited" -lt 100 ]; do sleep 0.1; waited=$((waited + 1)); done
kill -TERM "$pid"
waited=0
while [ ! -f "$STATE/down.started" ] && [ "$waited" -lt 100 ]; do sleep 0.1; waited=$((waited + 1)); done
kill -TERM "$pid" 2>/dev/null
STATUS=0
wait "$pid" || STATUS=$?
check "a second TERM during down lets down finish" "$([ -f "$STATE/down.finished" ]; echo $?)" "down was cut short, exit $STATUS"
check "a second TERM during down still stops the project once" "$([ "$(downs_after_up)" -eq 1 ]; echo $?)" "$(downs_after_up) downs"
check "a second TERM during down still removes the certificates" \
    "$(ls -d "$SANDBOX"/berrydb-test-certs.* >/dev/null 2>&1; [ $? -ne 0 ]; echo $?)" "$(ls -d "$SANDBOX"/berrydb-test-certs.* 2>/dev/null)"
sleeper="$(cat "$STATE/hang.pid" 2>/dev/null)"
[ -n "$sleeper" ] && kill "$sleeper" 2>/dev/null
grandchild="$(cat "$STATE/grandchild.pid" 2>/dev/null)"
[ -n "$grandchild" ] && kill "$grandchild" 2>/dev/null

# --- No certificate directory ------------------------------------------------

# mktemp fails when TMPDIR does not exist. The run must stop before any
# compose command and must not remove the directory it was started from.
setup
mkdir -p "$SANDBOX/cwd"
touch "$SANDBOX/cwd/keep"
STATUS=0
(cd "$SANDBOX/cwd" && PATH="$BIN:$PATH" FAKE_STATE="$STATE" TMPDIR="$SANDBOX/missing" \
    BERRYDB_DOCKER_TEST_LOG="$SANDBOX/test-docker.log" \
    bash "$SANDBOX/scripts/test-docker.sh") > "$OUT" 2>&1 || STATUS=$?
check "a failed mktemp ends the run with a failure" "$([ "$STATUS" -ne 0 ]; echo $?)" "exit $STATUS"
check "a failed mktemp leaves the working directory in place" "$([ -f "$SANDBOX/cwd/keep" ]; echo $?)" "$SANDBOX/cwd was removed"
check "a failed mktemp runs no compose command" "$([ ! -s "$STATE/docker.calls" ]; echo $?)" "$(cat "$STATE/docker.calls")"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All test-docker tests passed."
else
    echo "$FAILURES test-docker test(s) failed."
    exit 1
fi
