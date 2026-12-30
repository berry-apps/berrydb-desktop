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

# A stand-in for swift: the first call, `swift test --skip ...`, acts as $1
# says, and the others, `swift test --skip-build --filter ...`, pass. Each
# call's arguments go to swift.calls.
stand_in() {
    cat > "$TMP/swift" <<STUB
#!/bin/bash
echo "\$*" >> "$TMP/swift.calls"
if [ "$1 \$4" = 'windows BerryUITests\.WindowFitTests' ]; then /bin/sleep 5; exit 0; fi
[ "$1 \$4" = 'windows BerryCoreTests\.[A-C]' ] && /bin/sleep 1.5
if [ "\$2" = "--skip-build" ]; then echo "later suite: \$4"; [ "$1" = crash ] && exit 1; [ "$1 \$4" = 'later BerryCoreTests\.[A-C]' ] && exit 4; exit 0; fi
# swift test prints the signal line right after the last output, without a
# line break of its own, and exits 1.
case "$1" in
    pass | later | windows) echo "main suite"; exit 0 ;;
    fail) echo "main suite"; exit 3 ;;
    hang) echo "main suite"; /bin/sleep 600 & echo \$! > "$TMP/sleeper"; wait ;;
    # swift test holds the last lines until the test process has ended.
    held) echo "◇ Test ended() started."; echo "◇ Test stuck(value:) started."
          /bin/sleep 600 & echo \$! > "$TMP/sleeper"; wait
          echo "✔ Test ended() passed after 1.000 seconds." ;;
    # The test process died on SIGSEGV, and ReportCrash writes its report
    # a moment after swift test has exited. The other suites then fail too.
    crash) echo "main suite"; mkdir -p "$TMP/reports"
           ( /bin/sleep 2; cp "$TMP/crash.ips" "$TMP/reports/helper.ips" ) > /dev/null 2>&1 &
           printf "Test somethingerror: Exited with unexpected signal code 11\n"; exit 1 ;;
    # SIGSEGV with no report ever written.
    segv) echo "main suite"; echo "error: Exited with unexpected signal code 11"; exit 1 ;;
    # SIGPIPE: the system writes no crash report for it.
    sigpipe) echo "main suite"; echo "error: Exited with unexpected signal code 13"; exit 1 ;;
    # A test process that died while a process it started still holds its
    # output pipe: the reader waits with nothing below it but itself, as
    # swift test does, and the holder belongs to launchd. Like the sshd that
    # held the pipe in a CI hang, the holder leads a process group of its own.
    # The bystander is adopted by launchd during the run too, but holds no
    # pipe that was made in the run.
    orphan) echo "main suite"; mkdir -p "$TMP/reports"; cp "$TMP/crash.ips" "$TMP/reports/helper.ips"
            cp "$TMP/jetsam.ips" "$TMP/reports/JetsamEvent.ips"
            ( perl -e 'setpgrp; exec @ARGV' /bin/sleep 600 & echo \$! > "$TMP/sleeper"
              perl -e 'setpgrp; exec @ARGV' /bin/sleep 600 > /dev/null 2>&1 & echo \$! > "$TMP/bystander" ) | /bin/cat ;;
esac
STUB
    chmod +x "$TMP/swift"
}

# Runs the script with the watchdog cut to seconds, and gives up on it
# after 60 s, so a regression fails here instead of hanging the CI job.
# Arguments go to the script after the log file. WAIT sets the crash report
# wait, RUN_PATH the script's PATH, PROBE and PROBES the time limits of one
# probe and of all of them, LOG the stand-in for log(1) and LOG_LIMIT its time
# limit; ELAPSED is how long the run took, in seconds.
run() {
    local start=$SECONDS
    rm -f "$TMP/sleeper" "$TMP/bystander" "$TMP/swift.calls" "$TMP/probes"
    (cd "$TMP" && PATH="${RUN_PATH:-$PATH}" SWIFT="$TMP/swift" TEST_WATCHDOG_QUIET_SECONDS=2 TEST_WATCHDOG_POLL_SECONDS=1 \
        TEST_WATCHDOG_CRASH_REPORTS="$TMP/reports" TEST_WATCHDOG_LOG="${LOG:-$TMP/log}" \
        TEST_WATCHDOG_PROBE_SECONDS="${PROBE:-60}" TEST_WATCHDOG_PROBES_SECONDS="${PROBES:-300}" \
        TEST_WATCHDOG_LOG_SECONDS="${LOG_LIMIT:-120}" \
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

# Whether $1 is one of the `/bin/sleep 600` processes the stand-ins start. The
# command is compared because the PID of one that has ended can be in use again.
sleeping() { [ -n "$1" ] && [ "$(/bin/ps -o command= -p "$1" 2> /dev/null)" = "/bin/sleep 600" ]; }

# Ends those of the processes $@ that still sleep. The stand-ins made by
# hanging() ignore SIGTERM.
end_sleepers() {
    local pid
    for pid in "$@"; do sleeping "$pid" && kill -9 "$pid" 2> /dev/null; done
}

# A directory $1 for the script's PATH in which each command $2... never
# answers. The PIDs of the calls go to the file probes. Like the real lsof,
# they cancel an alarm that was set before they started. They ignore SIGTERM,
# so only SIGKILL ends them, and they first print a 1 with no line end: an
# answer cut off half-way, which read as a PID would be launchd's.
hanging() {
    local dir="$TMP/$1" command
    shift
    mkdir -p "$dir"
    for command in "$@"; do
        cat > "$dir/$command" <<PROBE
#!/bin/sh
echo \$\$ >> "$TMP/probes"
printf 1
exec perl -e 'alarm 0; \$SIG{TERM} = "IGNORE"; exec @ARGV' /bin/sleep 600
PROBE
        chmod +x "$dir/$command"
    done
}

# Passes when no call of a stand-in made by hanging() is still running, and
# ends those that are.
check_probes_ended() {
    local pid left=""
    for pid in $(cat "$TMP/probes" 2> /dev/null); do sleeping "$pid" && left="$left $pid"; done
    if [ -s "$TMP/probes" ] && [ -z "$left" ]; then pass "$1"; else fail "$1" "calls still running:$left"; fi
    # shellcheck disable=SC2086
    end_sleepers $left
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
if [ "$status" -eq 0 ] && grep -q "main suite" "$TMP/test-output.log" && grep -q "later suite: BerryMCPStdioTests" "$TMP/test-output.log"; then
    pass "all suites passing exits 0 and logs all"
else
    fail "all suites passing exits 0 and logs all" "status $status, log: $(cat "$TMP/test-output.log")"
fi
# Every test has to run in exactly one of the calls.
if division=$(python3 -I "$(dirname "$SCRIPT")/check-test-division.py" "$TMP/swift.calls" 2>&1); then
    pass "each test runs in one of the calls: $division"
else
    fail "each test runs in one of the calls" "$(echo "$division" | tail -n 20), calls: $(cat "$TMP/swift.calls")"
fi

# The first call builds, unless a step before has built everything.
if head -n 1 "$TMP/swift.calls" | grep -q '^test --skip ' && [ "$(grep -cv '^test --skip-build ' "$TMP/swift.calls")" -eq 1 ]; then
    pass "only the first call builds"
else
    fail "only the first call builds" "calls: $(cat "$TMP/swift.calls")"
fi
TEST_SUITE_IS_BUILT=1 run -c release; status=$?
if [ "$status" -eq 0 ] && [ -s "$TMP/swift.calls" ] && ! grep -qv '^test --skip-build .* -c release$' "$TMP/swift.calls" \
    && python3 -I "$(dirname "$SCRIPT")/check-test-division.py" "$TMP/swift.calls" > /dev/null 2>&1; then
    pass "no call builds after a build of all tests"
else
    fail "no call builds after a build of all tests" "status $status, calls: $(cat "$TMP/swift.calls")"
fi

# The suites after the failed one still run, and do not hide its status.
stand_in later
run; status=$?
if [ "$status" -eq 4 ] && grep -q "later suite: BerryMCPStdioTests" "$TMP/test-output.log"; then
    pass "a later suite's failure alone fails the run"
else
    fail "a later suite's failure alone fails the run" "status $status, log: $(cat "$TMP/test-output.log")"
fi

# The tests of whole windows print nothing for longer than the limit of the
# other calls, and the call after them may take its time to print.
stand_in windows
run; status=$?
if [ "$status" -eq 0 ] && grep -q "later suite: BerryMCPStdioTests" "$TMP/test-output.log" && ! grep -q "No test output" "$TMP/stdout"; then
    pass "the call of the window tests may be silent for longer"
else
    fail "the call of the window tests may be silent for longer" "status $status, output: $(cat "$TMP/stdout")"
fi

# A release run: every swift test call runs the configuration that the first
# one builds.
stand_in pass
run -c release -Xswiftc -enable-testing; status=$?
if [ "$status" -eq 0 ] && [ -s "$TMP/swift.calls" ] && ! grep -qv -- " -c release -Xswiftc -enable-testing$" "$TMP/swift.calls"; then
    pass "options after the log file reach every swift test call"
else
    fail "options after the log file reach every swift test call" "status $status, calls: $(cat "$TMP/swift.calls" 2> /dev/null)"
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
    pass "a report is printed once although every suite failed"
else
    fail "a report is printed once although every suite failed" "output: $(grep "== crash report" "$TMP/stdout")"
fi
# The later suites failed without a signal line of their own, so they do not
# wait, although the log above their output has one.
if [ "$ELAPSED" -lt 15 ]; then
    pass "a later suite's failure is judged by its own output"
else
    fail "a later suite's failure is judged by its own output" "took ${ELAPSED} s"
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
if [ "$(grep -c . "$TMP/swift.calls")" -eq 1 ]; then
    pass "a hang does not start the next suite"
else
    fail "a hang does not start the next suite" "calls: $(cat "$TMP/swift.calls")"
fi

stand_in held
run; status=$?
if [ "$status" -eq 1 ] && grep -q "Test ended() passed" "$TMP/stdout"; then
    pass "a hang prints what swift test still held"
else
    fail "a hang prints what swift test still held" "status $status, output: $(tail -20 "$TMP/stdout")"
fi
if [ "$(sed -n '/^== tests that started and did not end/,$p' "$TMP/stdout" | sed 1d)" = "stuck(value:)" ]; then
    pass "a hang names the test that did not end, and no other"
else
    fail "a hang names the test that did not end, and no other" "output: $(tail -5 "$TMP/stdout")"
fi
if [ "$(grep -c . "$TMP/swift.calls")" -eq 1 ] && ! sleeping "$(cat "$TMP/sleeper")"; then
    pass "the next suite does not start while the rest is printed"
else
    fail "the next suite does not start while the rest is printed" "calls: $(cat "$TMP/swift.calls")"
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

# The script is started holding a pipe on descriptor 9, which every process of
# the run and the bystander inherit: a pipe from outside the run, which no
# process of the run waits on. While the watchdog counted every pipe, the
# bystander did not outlive this case on the macos-15 runner, and on a
# developer machine it was killed only when the script was started with such
# a pipe. The Actions runner makes the two pipes to its worker process
# inheritable:
# https://github.com/actions/runner/blob/main/src/Runner.Common/ProcessChannel.cs
stand_in orphan
exec 9< <(:)
RUN_PATH="$TMP/bin:$PATH" run; status=$?
exec 9<&-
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
# The failure prints what the watchdog found and the table of the processes it
# went on to kill, which tells a bystander it named from one that ended for
# another reason.
bystander=$(cat "$TMP/bystander" 2> /dev/null)
if sleeping "$bystander"; then
    pass "a process outside the run that shares only a pipe from outside it is left alone"
else
    fail "a process outside the run that shares only a pipe from outside it is left alone" \
        "bystander $bystander, the watchdog found: $(sed -n '/^Processes below the run:/,/^== sample of process/p' "$TMP/stdout")"
fi
end_sleepers "$bystander"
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

# Each command the watchdog looks for processes with, never answering. The
# bound on the whole run is far below the 600 s a stand-in sleeps. Where
# other commands have to answer, the limit is 5 s: a real ps took more than
# 3 s in a run during which the load average of a 10-core machine went from
# 36 to over 400.
hanging no-pgrep pgrep
stand_in hang
PROBE=3 LOG="$TMP/no-such-log" RUN_PATH="$TMP/no-pgrep:$PATH" run; status=$?
sleeper=$(cat "$TMP/sleeper" 2> /dev/null)
if [ "$status" -eq 1 ] && [ "$ELAPSED" -lt 45 ] && grep -q "^::error::.*pgrep -P [0-9]* timed out after 3 s" "$TMP/stdout" \
    && grep -q "^Processes below the run: (incomplete: pgrep did not answer)" "$TMP/stdout" \
    && grep -q "^Other processes holding their pipes: .*pgrep did not answer" "$TMP/stdout"; then
    pass "a pgrep that never answers is named and does not hold up the watchdog"
else
    fail "a pgrep that never answers is named and does not hold up the watchdog" "status $status, took ${ELAPSED} s, output: $(head -20 "$TMP/stdout")"
fi
if [ -n "$sleeper" ] && ! sleeping "$sleeper" && [ "$(grep -c . "$TMP/swift.calls")" -eq 1 ]; then
    pass "the run is stopped although pgrep never answered"
else
    fail "the run is stopped although pgrep never answered" "sleeper $sleeper, calls: $(cat "$TMP/swift.calls")"
fi
check_probes_ended "no pgrep call is left running"
if grep -q "^::error::.*/no-such-log show .* could not be started" "$TMP/stdout"; then
    pass "a log command that cannot be started is named"
else
    fail "a log command that cannot be started is named" "output: $(grep -v '^ ' "$TMP/stdout" | tail -8)"
fi
end_sleepers "$sleeper"

# With ps or lsof silent, the orphan that holds the pipe cannot be told from
# any other process launchd adopted, so neither it nor the bystander may be
# killed.
# This ps and this log leave a process that keeps their output and their
# errors open. A command stuck in the kernel, which not even SIGKILL ends,
# would do the same. The table of processes, a second ps call, is answered.
# This sample writes its file and is then ended by a signal.
mkdir -p "$TMP/no-ps"
cat > "$TMP/no-ps/ps" <<PS
#!/bin/sh
[ "\$1" = -axo ] || exec /bin/ps "\$@"
/bin/sleep 600 &
echo \$! >> "$TMP/probes"
wait
PS
cat > "$TMP/no-ps/log" <<LOG
#!/bin/sh
/bin/sleep 600 &
echo \$! >> "$TMP/probes"
wait
LOG
chmod +x "$TMP/no-ps/ps" "$TMP/no-ps/log"
cat > "$TMP/no-ps/sample" <<'SAMPLE'
#!/bin/sh
echo "sampled $1" > "$4"
kill -KILL $$
SAMPLE
chmod +x "$TMP/no-ps/sample"
stand_in orphan
PROBE=5 LOG="$TMP/no-ps/log" LOG_LIMIT=3 RUN_PATH="$TMP/no-ps:$PATH" run; status=$?
sleeper=$(cat "$TMP/sleeper" 2> /dev/null)
bystander=$(cat "$TMP/bystander" 2> /dev/null)
if [ "$status" -eq 1 ] && [ "$ELAPSED" -lt 45 ] && grep -q "^::error::.*ps -axo [^ ]* timed out after 5 s" "$TMP/stdout" \
    && grep -q "^Other processes holding their pipes: unknown" "$TMP/stdout" && grep -q "^sampled [0-9]" "$TMP/stdout"; then
    pass "a ps that never answers is named and does not hold up the watchdog"
else
    fail "a ps that never answers is named and does not hold up the watchdog" "status $status, took ${ELAPSED} s, output: $(head -20 "$TMP/stdout")"
fi
if sleeping "$sleeper" && sleeping "$bystander"; then
    pass "no process outside the run is killed when ps never answered"
else
    fail "no process outside the run is killed when ps never answered" "sleeper $sleeper, bystander $bystander"
fi
if [ "$ELAPSED" -lt 45 ] && grep -q "^::error::.*/log show .* timed out after 3 s" "$TMP/stdout"; then
    pass "a log show that never answers is named and does not hold up the watchdog"
else
    fail "a log show that never answers is named and does not hold up the watchdog" "took ${ELAPSED} s, output: $(grep -v '^ ' "$TMP/stdout" | tail -8)"
fi
if grep -q "^::error::.*sample [0-9]* 5 .* ended with status 137" "$TMP/stdout" && grep -q "^sampled [0-9]" "$TMP/stdout"; then
    pass "a sample that a signal ended is named, and what it wrote is printed"
else
    fail "a sample that a signal ended is named, and what it wrote is printed" "output: $(grep -v '^ ' "$TMP/stdout" | tail -8)"
fi
# shellcheck disable=SC2046
end_sleepers "$sleeper" "$bystander" $(cat "$TMP/probes")

# sample is silent as well, for each of the three or more processes below
# the run, so the limits of the single calls add up to more than the 12 s all
# of them get.
hanging no-lsof lsof sample
stand_in orphan
PROBE=5 PROBES=12 RUN_PATH="$TMP/no-lsof:$PATH" run; status=$?
sleeper=$(cat "$TMP/sleeper" 2> /dev/null)
bystander=$(cat "$TMP/bystander" 2> /dev/null)
if [ "$status" -eq 1 ] && [ "$ELAPSED" -lt 45 ] && grep -q "^::error::.*lsof -n -P -p [0-9,]* timed out after [1-5] s" "$TMP/stdout" \
    && grep -q "^Other processes holding their pipes: unknown" "$TMP/stdout"; then
    pass "an lsof that never answers is named and does not hold up the watchdog"
else
    fail "an lsof that never answers is named and does not hold up the watchdog" "status $status, took ${ELAPSED} s, output: $(head -20 "$TMP/stdout")"
fi
if sleeping "$sleeper" && sleeping "$bystander"; then
    pass "no process outside the run is killed when lsof never answered"
else
    fail "no process outside the run is killed when lsof never answered" "sleeper $sleeper, bystander $bystander"
fi
if grep -q "^::error::.*sample [0-9]* 5 .* timed out after [1-5] s" "$TMP/stdout" \
    && grep -q "^::error::.*sample [0-9]* 5 .* was not run" "$TMP/stdout" \
    && grep -q "memorystatus: killing_specific_process pid 4242" "$TMP/stdout"; then
    pass "all probes together end at their common limit, and the kernel's log is still printed"
else
    fail "all probes together end at their common limit, and the kernel's log is still printed" "output: $(grep -v '^ ' "$TMP/stdout" | tail -20)"
fi
check_probes_ended "no lsof or sample call is left running"
end_sleepers "$sleeper" "$bystander"

# At a terminal with tostop set, a process of a background process group that
# writes to the terminal is stopped, and the run is such a group. The script
# gets a terminal of its own here, since the case cannot fail without one. A
# run stopped that way ends through the watchdog, with status 1.
stand_in pass
python3 -I - "$SCRIPT" "$TMP" > "$TMP/stdout" 2>&1 << 'TERMINAL'
import os, pty, select, signal, sys, time
script, tmp = sys.argv[1:]
child, terminal = pty.fork()
if child == 0:
    os.chdir(tmp)
    os.environ.update(SWIFT=tmp + "/swift", TEST_WATCHDOG_QUIET_SECONDS="2", TEST_WATCHDOG_POLL_SECONDS="1",
                      TEST_WATCHDOG_CRASH_REPORTS=tmp + "/reports", TEST_WATCHDOG_LOG=tmp + "/log")
    os.execv("/bin/sh", ["sh", "-c", 'stty tostop && exec "$0" "$1"', script, tmp + "/test-output.log"])
deadline = time.time() + 60
while time.time() < deadline:
    if not select.select([terminal], [], [], 1)[0]:
        continue
    try:
        text = os.read(terminal, 65536)
    except OSError:
        break
    if not text:
        break
    sys.stdout.buffer.write(text)
else:
    os.kill(child, signal.SIGKILL)
status = os.waitpid(child, 0)[1]
sys.exit(os.WEXITSTATUS(status) if os.WIFEXITED(status) else 1)
TERMINAL
status=$?
if [ "$status" -eq 0 ] && grep -q "main suite" "$TMP/stdout" && grep -q "later suite: BerryMCPStdioTests" "$TMP/stdout"; then
    pass "a run at a terminal with tostop set is not stopped"
else
    fail "a run at a terminal with tostop set is not stopped" "status $status, output: $(grep -v '^ ' "$TMP/stdout" | head -8)"
fi

# The run has a process group of its own, which a signal to the script's
# group, such as Ctrl-C, does not reach.
stand_in hang
rm -f "$TMP/sleeper"
(cd "$TMP" && SWIFT="$TMP/swift" TEST_WATCHDOG_POLL_SECONDS=1 exec "$SCRIPT" "$TMP/test-output.log" > "$TMP/stdout" 2>&1) &
script=$!
waited=0
while [ ! -s "$TMP/sleeper" ] && [ "$waited" -lt 30 ]; do sleep 1; waited=$((waited + 1)); done
kill -HUP "$script"
wait "$script"
status=$?
sleeper=$(cat "$TMP/sleeper" 2> /dev/null)
waited=0
while sleeping "$sleeper" && [ "$waited" -lt 10 ]; do sleep 1; waited=$((waited + 1)); done
if [ "$status" -ne 0 ] && [ -n "$sleeper" ] && ! sleeping "$sleeper"; then
    pass "a signal that ends the script ends the run"
else
    fail "a signal that ends the script ends the run" "status $status, sleeper $sleeper"
fi
end_sleepers "$sleeper"

[ "$FAILURES" -eq 0 ] || { echo "$FAILURES failure(s)"; exit 1; }
echo "all passed"
