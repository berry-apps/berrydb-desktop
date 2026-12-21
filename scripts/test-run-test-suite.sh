#!/bin/bash
# Tests for scripts/run-test-suite.sh, run against a stand-in for swift that
# passes, fails or stops writing, with the watchdog shortened to seconds.
set -u

SCRIPT="$(cd "$(dirname "$0")" && pwd)/run-test-suite.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# A stand-in for swift: `swift test --skip ...` acts as $1 says, `swift test
# --filter ...` passes.
stand_in() {
    cat > "$TMP/swift" <<STUB
#!/bin/bash
if [ "\$2" = "--filter" ]; then echo "stdio suite"; exit 0; fi
case "$1" in
    pass) echo "main suite"; exit 0 ;;
    fail) echo "main suite"; exit 3 ;;
    hang) echo "main suite"; /bin/sleep 600 & echo \$! > "$TMP/sleeper"; wait ;;
    # A test process that died while a process it started still holds its
    # output pipe: the reader waits with nothing below it but itself, as
    # swift test does, and the holder belongs to launchd.
    orphan) echo "main suite"; mkdir -p "$TMP/reports"; cp "$TMP/crash.ips" "$TMP/reports/helper.ips"
            ( /bin/sleep 600 & echo \$! > "$TMP/sleeper" ) | /bin/cat ;;
esac
STUB
    chmod +x "$TMP/swift"
}

# Runs the script with the watchdog cut to seconds, and gives up on it
# after 60 s, so a regression fails here instead of hanging the CI job.
run() {
    rm -f "$TMP/sleeper"
    (cd "$TMP" && SWIFT="$TMP/swift" TEST_WATCHDOG_QUIET_SECONDS=2 TEST_WATCHDOG_POLL_SECONDS=1 \
        TEST_WATCHDOG_CRASH_REPORTS="$TMP/reports" exec "$SCRIPT" "$TMP/test-output.log" > "$TMP/stdout" 2>&1) &
    local script=$! waited=0
    while kill -0 "$script" 2> /dev/null && [ "$waited" -lt 60 ]; do sleep 1; waited=$((waited + 1)); done
    if kill -0 "$script" 2> /dev/null; then
        kill -9 "$script" 2> /dev/null
        echo "run-test-suite.sh did not finish within 60 s" >> "$TMP/stdout"
        [ -f "$TMP/sleeper" ] && kill "$(cat "$TMP/sleeper")" 2> /dev/null
    fi
    wait "$script"
}

# A crash report in the .ips layout: a JSON header line, then the report.
cat > "$TMP/crash.ips" <<'IPS'
{"app_name":"swiftpm-testing-helper","bug_type":"309"}
{"procPath":"/usr/libexec/swift/pm/swiftpm-testing-helper","exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"faultingThread":0,"usedImages":[{"name":"BerryTunnelTests"}],"threads":[{"name":"NIO-SGLTN-0-#1","frames":[{"imageIndex":0,"symbol":"EventLoopFuture.deinit","sourceFile":"EventLoopFuture.swift","sourceLine":479}]}]}
IPS

stand_in pass
run; status=$?
if [ "$status" -eq 0 ] && grep -q "main suite" "$TMP/test-output.log" && grep -q "stdio suite" "$TMP/test-output.log"; then
    pass "both suites passing exits 0 and logs both"
else
    fail "both suites passing exits 0 and logs both" "status $status, log: $(cat "$TMP/test-output.log")"
fi

stand_in fail
run; status=$?
if [ "$status" -eq 3 ]; then pass "the main suite's status is passed on"; else fail "the main suite's status is passed on" "status $status"; fi

stand_in hang
run; status=$?
sleeper=$(cat "$TMP/sleeper" 2> /dev/null)
if [ "$status" -eq 1 ] && grep -q "No test output for 2 seconds" "$TMP/stdout"; then
    pass "a hang fails the run"
else
    fail "a hang fails the run" "status $status, output: $(cat "$TMP/stdout")"
fi
if [ -n "$sleeper" ] && grep -q "== sample of process $sleeper" "$TMP/stdout" && grep -q "Call graph" "$TMP/stdout"; then
    pass "a hang samples the process below the swift stand-in"
else
    fail "a hang samples the process below the swift stand-in" "sleeper $sleeper, output: $(head -20 "$TMP/stdout")"
fi
if [ -n "$sleeper" ] && ! kill -0 "$sleeper" 2> /dev/null; then
    pass "a hang leaves no test process running"
else
    fail "a hang leaves no test process running" "process $sleeper still runs"
    kill "$sleeper" 2> /dev/null
fi

stand_in orphan
run; status=$?
sleeper=$(cat "$TMP/sleeper" 2> /dev/null)
if [ "$status" -eq 1 ] && [ -n "$sleeper" ] && grep -q "Other processes holding their pipes: .*\b$sleeper\b" "$TMP/stdout"; then
    pass "a hang names a process outside the run that holds its pipe"
else
    fail "a hang names a process outside the run that holds its pipe" "status $status, sleeper $sleeper, output: $(head -8 "$TMP/stdout")"
fi
if [ -n "$sleeper" ] && grep -q "== sample of process $sleeper" "$TMP/stdout" && ! kill -0 "$sleeper" 2> /dev/null; then
    pass "that process is sampled and killed"
else
    fail "that process is sampled and killed" "sleeper $sleeper"
    kill "$sleeper" 2> /dev/null
fi
if grep -q "exception: EXC_BREAKPOINT SIGTRAP" "$TMP/stdout" && grep -q "BerryTunnelTests EventLoopFuture.deinit EventLoopFuture.swift 479" "$TMP/stdout"; then
    pass "a hang prints the crash reports written during the run"
else
    fail "a hang prints the crash reports written during the run" "output: $(grep -A4 'crash report' "$TMP/stdout")"
fi

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failure(s)"; exit 1; }
echo "all passed"
