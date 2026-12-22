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
# --filter ...` passes. Each call's arguments go to swift.calls.
stand_in() {
    cat > "$TMP/swift" <<STUB
#!/bin/bash
echo "\$*" >> "$TMP/swift.calls"
if [ "\$2" = "--filter" ]; then echo "stdio suite"; [ "$1" = crash ] && exit 1; exit 0; fi
# swift test prints the signal line right after the last output, without a
# line break of its own, and exits 1.
case "$1" in
    pass) echo "main suite"; exit 0 ;;
    fail) echo "main suite"; exit 3 ;;
    hang) echo "main suite"; /bin/sleep 600 & echo \$! > "$TMP/sleeper"; wait ;;
    # The test process died on SIGSEGV, and ReportCrash writes its report
    # a moment after swift test has exited. The other suite then fails too.
    crash) echo "main suite"; mkdir -p "$TMP/reports"
           ( /bin/sleep 2; cp "$TMP/crash.ips" "$TMP/reports/helper.ips" ) > /dev/null 2>&1 &
           printf "Test somethingerror: Exited with unexpected signal code 11\n"; exit 1 ;;
    # SIGSEGV with no report ever written.
    segv) echo "main suite"; echo "error: Exited with unexpected signal code 11"; exit 1 ;;
    # SIGPIPE: the system writes no crash report for it.
    sigpipe) echo "main suite"; echo "error: Exited with unexpected signal code 13"; exit 1 ;;
    # A test process that died while a process it started still holds its
    # output pipe: the reader waits with nothing below it but itself, as
    # swift test does, and the holder belongs to launchd.
    orphan) echo "main suite"; mkdir -p "$TMP/reports"; cp "$TMP/crash.ips" "$TMP/reports/helper.ips"
            cp "$TMP/jetsam.ips" "$TMP/reports/JetsamEvent.ips"
            ( /bin/sleep 600 & echo \$! > "$TMP/sleeper" ) | /bin/cat ;;
esac
STUB
    chmod +x "$TMP/swift"
}

# Runs the script with the watchdog cut to seconds, and gives up on it
# after 60 s, so a regression fails here instead of hanging the CI job.
# Arguments go to the script after the log file. WAIT sets the crash report
# wait and RUN_PATH the script's PATH; ELAPSED is how long the run took, in
# seconds.
run() {
    local start=$SECONDS
    rm -f "$TMP/sleeper" "$TMP/swift.calls"
    (cd "$TMP" && PATH="${RUN_PATH:-$PATH}" SWIFT="$TMP/swift" TEST_WATCHDOG_QUIET_SECONDS=2 TEST_WATCHDOG_POLL_SECONDS=1 \
        TEST_WATCHDOG_CRASH_REPORTS="$TMP/reports" TEST_WATCHDOG_LOG="$TMP/log" \
        TEST_CRASH_REPORT_WAIT_SECONDS="${WAIT:-5}" exec "$SCRIPT" "$TMP/test-output.log" "$@" > "$TMP/stdout" 2>&1) &
    local script=$! waited=0
    while kill -0 "$script" 2> /dev/null && [ "$waited" -lt 60 ]; do sleep 1; waited=$((waited + 1)); done
    if kill -0 "$script" 2> /dev/null; then
        kill -9 "$script" 2> /dev/null
        echo "run-test-suite.sh did not finish within 60 s" >> "$TMP/stdout"
        [ -f "$TMP/sleeper" ] && kill "$(cat "$TMP/sleeper")" 2> /dev/null
    fi
    wait "$script"
    local status=$?
    ELAPSED=$((SECONDS - start))
    return "$status"
}

# A crash report in the .ips layout: a JSON header line, then the report.
cat > "$TMP/crash.ips" <<'IPS'
{"app_name":"swiftpm-testing-helper","bug_type":"309"}
{"procPath":"/usr/libexec/swift/pm/swiftpm-testing-helper","exception":{"type":"EXC_BREAKPOINT","signal":"SIGTRAP"},"faultingThread":0,"usedImages":[{"name":"BerryTunnelTests"}],"threads":[{"name":"NIO-SGLTN-0-#1","frames":[{"imageIndex":0,"symbol":"EventLoopFuture.deinit","sourceFile":"EventLoopFuture.swift","sourceLine":479}]}]}
IPS

# A jetsam report: the system's record of the processes it killed for memory.
cat > "$TMP/jetsam.ips" <<'IPS'
{"bug_type":"298"}
{"largestProcess":"swiftpm-testing-helper","processes":[{"name":"swiftpm-testing-helper","pid":4242,"rpages":900000,"reason":"vm-pageshortage"},{"name":"sshd","pid":4300,"rpages":800}]}
IPS

# Stands in for log(1): echoes the options it got, then a kernel line.
cat > "$TMP/log" <<'LOG'
#!/bin/sh
echo "log options: $*"
echo "kernel: memorystatus: killing_specific_process pid 4242 [swiftpm-testing-helper] (vm-pageshortage)"
LOG
chmod +x "$TMP/log"

stand_in pass
run; status=$?
if [ "$status" -eq 0 ] && grep -q "main suite" "$TMP/test-output.log" && grep -q "stdio suite" "$TMP/test-output.log"; then
    pass "both suites passing exits 0 and logs both"
else
    fail "both suites passing exits 0 and logs both" "status $status, log: $(cat "$TMP/test-output.log")"
fi

# A release run: both swift test calls build and run the same configuration,
# or the second would build the whole package again in debug.
stand_in pass
run -c release -Xswiftc -enable-testing; status=$?
if [ "$status" -eq 0 ] && grep -qxF -- "test --skip BerryMCPStdioTests -c release -Xswiftc -enable-testing" "$TMP/swift.calls" \
    && grep -qxF -- "test --filter BerryMCPStdioTests -c release -Xswiftc -enable-testing" "$TMP/swift.calls"; then
    pass "options after the log file reach both swift test calls"
else
    fail "options after the log file reach both swift test calls" "status $status, calls: $(cat "$TMP/swift.calls" 2> /dev/null)"
fi

# A failure that is not a signal writes no crash report, so the script
# neither waits for one nor lists the report directories. The bound is far
# below the wait, with room for a loaded machine.
stand_in fail
WAIT=30 run; status=$?
if [ "$status" -eq 3 ]; then pass "the main suite's status is passed on"; else fail "the main suite's status is passed on" "status $status"; fi
if [ "$ELAPSED" -lt 15 ] && ! grep -q "no crash report written" "$TMP/stdout"; then
    pass "a plain failure does not wait for a crash report"
else
    fail "a plain failure does not wait for a crash report" "took ${ELAPSED} s, output: $(cat "$TMP/stdout")"
fi

stand_in sigpipe
WAIT=30 run; status=$?
if [ "$status" -eq 1 ] && [ "$ELAPSED" -lt 15 ] && ! grep -q "no crash report written" "$TMP/stdout"; then
    pass "SIGPIPE does not wait for a crash report"
else
    fail "SIGPIPE does not wait for a crash report" "status $status, took ${ELAPSED} s, output: $(cat "$TMP/stdout")"
fi

stand_in segv
rm -rf "$TMP/reports"; mkdir -p "$TMP/reports"
run; status=$?
if [ "$status" -eq 1 ] && grep -q "no crash report written" "$TMP/stdout"; then
    pass "SIGSEGV without a report lists the report directories"
else
    fail "SIGSEGV without a report lists the report directories" "status $status, output: $(cat "$TMP/stdout")"
fi

stand_in crash
rm -rf "$TMP/reports" "$TMP/copies"
TEST_CRASH_REPORTS_COPY="$TMP/copies" WAIT=30 run; status=$?
if [ "$status" -eq 1 ] && grep -q "exception: EXC_BREAKPOINT SIGTRAP" "$TMP/stdout" \
    && grep -q "BerryTunnelTests EventLoopFuture.deinit EventLoopFuture.swift 479" "$TMP/stdout"; then
    pass "a crash prints the crash report ReportCrash writes after the process died"
else
    fail "a crash prints the crash report ReportCrash writes after the process died" "status $status, output: $(cat "$TMP/stdout")"
fi
if [ "$(grep -c "== crash report" "$TMP/stdout")" -eq 1 ]; then
    pass "a report is printed once although both suites failed"
else
    fail "a report is printed once although both suites failed" "output: $(grep "== crash report" "$TMP/stdout")"
fi
# The second suite failed without a signal line of its own, so it does not
# wait, although the log above its output has one.
if [ "$ELAPSED" -lt 15 ]; then
    pass "the second suite's failure is judged by its own output"
else
    fail "the second suite's failure is judged by its own output" "took ${ELAPSED} s"
fi
if cmp -s "$TMP/crash.ips" "$TMP/copies/helper.ips"; then
    pass "the report is copied for upload"
else
    fail "the report is copied for upload" "copies: $(ls "$TMP/copies" 2> /dev/null)"
fi
rm -rf "$TMP/reports"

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

# ps reports each process's elapsed time in whole seconds of its own clock
# reading, so the watchdog has to read the run's elapsed time after ps, not
# before: a reading in an earlier second than ps's gives the orphan, started
# in the run's first second, one second more than the run has lasted. This
# stand-in ps answers 2 s late, which puts the two readings in different
# seconds on every run. Without the delay the orphan went unnamed in 3 of 100
# runs of this case.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/ps" <<'PS'
#!/bin/sh
[ "$1" = -axo ] && /bin/sleep 2
exec /bin/ps "$@"
PS
chmod +x "$TMP/bin/ps"

stand_in orphan
RUN_PATH="$TMP/bin:$PATH" run; status=$?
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
if grep -q "killed: swiftpm-testing-helper pid 4242 reason vm-pageshortage" "$TMP/stdout" && ! grep -q "killed: sshd" "$TMP/stdout"; then
    pass "a hang prints the processes a jetsam report says were killed"
else
    fail "a hang prints the processes a jetsam report says were killed" "output: $(grep -A3 'JetsamEvent' "$TMP/stdout")"
fi
if grep -q "log options: show .*--start [0-9-]* [0-9:]* " "$TMP/stdout" && grep -q "memorystatus: killing_specific_process pid 4242" "$TMP/stdout"; then
    pass "a hang prints the kernel's log of killed processes since the run started"
else
    fail "a hang prints the kernel's log of killed processes since the run started" "output: $(grep -A2 'kernel log' "$TMP/stdout")"
fi

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failure(s)"; exit 1; }
echo "all passed"
