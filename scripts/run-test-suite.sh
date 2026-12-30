#!/bin/bash
# Runs the Swift test suite as CI and the release workflow do, and turns a
# hang or a crash into a failure that names its cause.
#
# Swift Testing runs tests in parallel in one process, so when that process
# dies on a signal, swift test prints only "Exited with unexpected signal
# code N" and the log does not say which test was running. When a swift
# test call fails, the script prints a summary of each crash report written
# since the run started, with the faulting thread's frames. When the call's
# output has that signal line for a fault of the process itself, it first
# waits up to TEST_CRASH_REPORT_WAIT_SECONDS (default 90) for ReportCrash to
# write the report: on the macos-15 runner a report was written 31 s after
# the test process died. With TEST_CRASH_REPORTS_COPY set to a directory,
# the reports are also copied there, for the workflow to upload whole.
#
# The tests run in several processes, one after the other. Swift Testing
# before 6.3 starts all tests of a process at once; 6.3 and later run twice as
# many as there are cores
# (https://github.com/swiftlang/swift-testing/blob/release/6.3/Sources/Testing/Running/Configuration.swift).
# With 3,600 to 7,000 of them on the 3-core runner a task waited more than 60 s
# for a thread of the cooperative pool. Tests with a time limit of their own
# then failed, another one in each run, with nothing wrong in what they test.
# So no process gets more than about 900 tests; the list `parts` below divides
# them, and a part that grows past that should be divided again. The first
# process has every test that the filters leave out, so a new test target needs
# no change here.
#
# BerryUITests has several processes of its own, which
# scripts/ui-test-parts.sh divides and explains.
#
# BerryMCPStdioTests has a process to itself. Its relay answers the helper
# subprocess from a task on the test process's cooperative pool, and the
# helper gives up after its shipped 30 s reply timeout.
#
# When the output stops for TEST_WATCHDOG_QUIET_SECONDS (default 300), the
# script prints what it can find about the cause, kills what it found and
# exits 1:
#
# - every process below this script, found by descent rather than by name:
#   on the macos-15 runner the test bundle runs in a helper whose command
#   line a pattern on the bundle's path did not match, and a hung main CI
#   run printed no stack at all;
# - every orphaned process of this user started during the run that holds
#   one of the pipes made in the run. swift test reads
#   the test process's output until the end of the pipe, so a test process
#   that dies while a process it started still holds the pipe's writing end
#   leaves swift test waiting with no test process below it. A CI run
#   stopped that way, its last line cut off mid-word. A pipe this script was
#   started with, such as its output when that is piped, is no such pipe:
#   every process started from the same place holds it;
# - each of those processes sampled, every thread's stack printed;
# - a summary of each crash report written since the run started, with
#   the faulting thread's frames, and of each jetsam report, with the
#   processes the system killed for memory. Crash reports of user processes
#   go to ~/Library/Logs/DiagnosticReports, jetsam reports to
#   /Library/Logs/DiagnosticReports;
# - the kernel's log lines since the run started about processes it
#   killed. A test process that died without a crash report and with its
#   last line cut off was killed by a signal, and memorystatus (jetsam)
#   logs each process it kills for memory.
#
# At the end it ends the test processes before swift test, which then prints
# the lines it still held, and names the tests that started and did not end. In
# a hang on the macos-15 runner 16 KB were lost that way, and with them the
# results of the tests that had ended.
#
# The watchdog's own calls have time limits: on an overloaded machine ps did
# not answer for over 120 s, and a watchdog waiting for such a call would
# leave the run to the job timeout with nothing printed. A call that ran out
# of time is named in the log, and only processes known to belong to the run
# are killed: its process group, and what the calls that did answer found.
#
# - TEST_WATCHDOG_PROBE_SECONDS (default 60) for each ps, pgrep, lsof and
#   sample call. In two hangs on the macos-15 runner the calls that find the
#   processes took under 0.2 s together and each sample 5 to 6 s, so 60 s is
#   ten times the slowest answer seen there. The limit tells a slow call from
#   a stalled one; it is not meant to outlast the stall.
# - TEST_WATCHDOG_PROBES_SECONDS (default 300) for all of those calls
#   together. That is room for the samples of 50 processes at 6 s each, where
#   those hangs had 2 and 6, and it is what five calls in a row that do not
#   answer cost.
# - TEST_WATCHDOG_LOG_SECONDS (default 120) for log show, which can take
#   minutes on a busy runner.
#
# The call of WindowFitTests may be silent four times as long. swift test
# holds what the tests print until it has several kilobytes of it, and these
# few tests print less: on the macos-15 runner the log had not one line of
# the call after 197 s, when a sample showed it at its last test but one.
#
# With the 300 s of silence and one poll of 20 s before them, a hung run ends
# within 13 minutes of its last output, plus the time to read the crash
# reports, and a hung call of WindowFitTests within 28. The CI job, the
# shortest of the jobs that run this script, is cancelled after 75 minutes,
# and its test step ends about 50 minutes in.
#
# Usage: scripts/run-test-suite.sh [log file [swift test options...]]
#   The log file defaults to test-output.log. The options go to every
#   swift test call, so a run with `-c release -Xswiftc -enable-testing`
#   tests the one configuration that the first call builds.
#
#   With TEST_SUITE_IS_BUILT=1 the first call builds nothing either. It is for
#   a build of all tests with the same options in a step before, which the
#   watchdog does not see: `swift test` has settings of its own, so after
#   `swift build --build-tests` it compiled every module again, and an
#   optimized build prints nothing for longer than the watchdog waits.
set -u

# shellcheck source=scripts/ui-test-parts.sh
. "$(dirname "$0")/ui-test-parts.sh" || exit 1

log="${1:-test-output.log}"
[ "$#" -gt 0 ] && shift
quiet_limit="${TEST_WATCHDOG_QUIET_SECONDS:-300}"
poll="${TEST_WATCHDOG_POLL_SECONDS:-20}"
swift="${SWIFT:-swift}"
reports="${TEST_WATCHDOG_CRASH_REPORTS:-$HOME/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports}"
log_command="${TEST_WATCHDOG_LOG:-log}"
crash_report_wait="${TEST_CRASH_REPORT_WAIT_SECONDS:-90}"
probe_limit="${TEST_WATCHDOG_PROBE_SECONDS:-60}"
probes_limit="${TEST_WATCHDOG_PROBES_SECONDS:-300}"
log_limit="${TEST_WATCHDOG_LOG_SECONDS:-120}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
status_file="$work/status"
touch "$work/started" "$work/reported" "$work/unanswered"
started_at=$(date +%s)

# The process, exception and faulting thread of a .ips crash report, or
# the killed processes of a jetsam report.
summarize_crash() {
    python3 -I - "$1" << 'EOF'
import json, sys
text = open(sys.argv[1], errors="replace").read()
header, _, body = text.partition("\n")
try:
    report = json.loads(body)
except ValueError:
    print(text[:4000])
    sys.exit(0)
if "processes" in report:
    print("jetsam report, largest process:", report.get("largestProcess", "?"))
    for process in report["processes"]:
        if process.get("reason"):
            print("  killed:", process.get("name", "?"), "pid", process.get("pid", "?"),
                  "reason", process["reason"], "resident pages", process.get("rpages", "?"))
    sys.exit(0)
exception = report.get("exception", {})
print("process:", report.get("procPath", "?"), "exception:", exception.get("type"), exception.get("signal"),
      exception.get("subtype", ""))
for key in ("asi", "termination", "vmRegionInfo"):
    if report.get(key):
        print(key + ":", json.dumps(report[key])[:600])
images = report.get("usedImages", [])
threads = report.get("threads", [])
index = report.get("faultingThread", 0)
if index < len(threads):
    thread = threads[index]
    print("faulting thread", index, thread.get("queue", ""), thread.get("name", ""))
    frames = thread.get("frames", [])
    # A stack overflow repeats one function far down the stack; the frames
    # that name the test are at the bottom.
    if len(frames) > 45:
        frames = frames[:30] + [{"symbol": "... %d frames ..." % (len(frames) - 45)}] + frames[-15:]
    for frame in frames:
        image = images[frame["imageIndex"]].get("name", "?") if "imageIndex" in frame and frame["imageIndex"] < len(images) else "?"
        print("  ", image, frame.get("symbol", "?"), frame.get("sourceFile", ""), frame.get("sourceLine", ""))
EOF
}

# Seconds to wait for a crash report after a failed swift test call whose
# output starts at line $1 of the log. Apple's list of crash report
# exception types
# (https://developer.apple.com/documentation/xcode/understanding-the-exception-types-in-a-crash-report)
# names SIGILL, SIGTRAP, SIGABRT, SIGBUS, SIGSEGV and SIGSYS, and
# EXC_ARITHMETIC, which a process receives as SIGFPE, for a fault of the
# process itself. SIGKILL, SIGTERM and SIGQUIT, also on that list, come from
# another process when a test run dies on them, and SIGPIPE is not on it: a
# CI test process that died on SIGPIPE left no report. An ordinary test failure or build error has no signal
# line and writes no report either, so the wait would only delay the log.
report_wait() {
    local signal
    signal=$(tail -n +"$1" "$log" | sed -n 's/.*Exited with unexpected signal code \([0-9][0-9]*\).*/\1/p' | tail -n 1)
    case "$signal" in
        4 | 5 | 6 | 8 | 10 | 11 | 12) touch "$work/signalled"; echo "$crash_report_wait" ;;
        *) echo 0 ;;
    esac
}

# Prints a summary of each crash or jetsam report written since the run
# started that has not been printed yet, and copies it to
# TEST_CRASH_REPORTS_COPY when that names a directory, for the workflow to
# upload. ReportCrash writes a report after the process has died, so with
# $1 seconds given this waits up to that long for the first one, with the
# watchdog paused: the wait writes no test output.
print_crash_reports() {
    local wait="${1:-0}" found report
    touch "$work/collecting"
    while :; do
        # shellcheck disable=SC2086
        found=$(find $reports -newer "$work/started" -name '*.ips' 2> /dev/null | sort)
        found=$(echo "$found" | grep -vxF -f "$work/reported" | grep . || true)
        [ -n "$found" ] || [ "$wait" -le 0 ] && break
        sleep 1
        wait=$((wait - 1))
    done
    # A report found while waiting may still be being written.
    [ -n "$found" ] && [ "${1:-0}" -gt 0 ] && sleep 2
    for report in $found; do
        echo "$report" >> "$work/reported"
        echo "== crash report $report"
        summarize_crash "$report"
        if [ -n "${TEST_CRASH_REPORTS_COPY:-}" ]; then
            mkdir -p "$TEST_CRASH_REPORTS_COPY" && cp "$report" "$TEST_CRASH_REPORTS_COPY/"
        fi
    done
    rm -f "$work/collecting"
}

: > "$log"
# With job control on, the background job leads a process group of its own, so
# the watchdog can stop the run without having found its processes first. Job
# control also leaves the job this script's input, where a read in the
# background would stop it, so it gets /dev/null as it would without.
set -m
(
    set +e
    # At a terminal with tostop set, a process of a background group that
    # writes to the terminal is stopped unless it ignores SIGTTOU: under a
    # pseudo-terminal with `stty tostop`, tee stopped at the first line of a
    # passing run and the watchdog took that for a hang.
    trap '' TTOU
    failed=0
    # Runs swift test with the arguments given and adds its output to the log.
    part() {
        local from status
        from=$(($(wc -l < "$log") + 1))
        "$swift" test "$@" 2>&1 | tee -a "$log"
        status=${PIPESTATUS[0]}
        [ "$status" -eq 0 ] && return
        print_crash_reports "$(report_wait "$from")"
        [ "$failed" -ne 0 ] || failed=$status
    }
    # The tests of BerryUI, with the options for every call.
    options=("$@")
    ui_part() {
        [ "$2" = "$window_tests" ] && touch "$work/windows"
        part --skip-build "$@" ${options[@]+"${options[@]}"}
        rm -f "$work/windows"
    }
    first=()
    [ "${TEST_SUITE_IS_BUILT:-}" = 1 ] && first=(--skip-build)
    stdio='BerryMCPStdioTests'
    parts=(
        'BerryCoreTests\.[A-C]' 'BerryCoreTests\.[D-O]' 'BerryCoreTests\.[PQ]' 'BerryCoreTests\.R'
        'BerryCoreTests\.S' 'BerryCoreTests\.[T-Z]'
        'BerryGraphTests\.[A-R]' 'BerryGraphTests\.[S-Z]'
        'BerryDriver(Kit|MySQL)Tests\.' 'BerryDriver(Mongo|Postgres|SQLServer)Tests\.'
        'BerryDriver(DynamoDB|Elasticsearch|LibSQL|Qdrant|Redis|SQLite)Tests\.'
        'Berry(Store|Credentials)Tests\.' 'BerryTunnelTests\.'
        'BerryAITests\.' 'Berry(DBMCP|MCP[A-Za-z]*)Tests\.'
    )
    left_out=()
    for filter in "${parts[@]}"; do left_out+=(--skip "$filter"); done
    part ${first[@]+"${first[@]}"} --skip "$stdio" --skip "$ui_tests" "${left_out[@]}" "$@"
    each_ui_part ui_part
    for filter in "${parts[@]}"; do part --skip-build --filter "$filter" --skip "$stdio" "$@"; done
    part --skip-build --filter "$stdio" "$@"
    # The later calls gave ReportCrash more time for a report of the earlier.
    if [ "$failed" -ne 0 ]; then
        print_crash_reports 0
        if [ -f "$work/signalled" ] && [ ! -s "$work/reported" ]; then
            echo "== no crash report written during the run; the report directories hold:"
            # shellcheck disable=SC2086
            ls -lt $reports 2>&1 | head -n 20
        fi
    fi
    echo "$failed" > "$status_file"
) < /dev/null &
runner=$!
set +m

# Sends signal $1 to the run's process group. Without disown, bash would print
# the whole source of the background job when that job is killed.
stop_run() {
    disown "$runner"
    kill "-$1" -- "-$runner"
} 2> /dev/null

# Ctrl-C and a closed terminal signal this script's group, not the run's.
trap 'stop_run TERM; exit 130' INT HUP TERM

# Runs a command for at most $1 seconds and passes its output on. Fails when
# the command ran out of time, could not be started or was ended by a signal,
# and notes that in the file unanswered, since most callers run in a
# subshell. The command's own status is not passed on: lsof exits 1 when one
# of several processes is gone, and pgrep when a process has no children.
#
# The timer runs in a parent of the command, which ends it with SIGKILL. A
# timer set in the command's own process before the exec is lost when the
# command calls alarm() itself, as lsof does: started by `perl -e 'alarm 3;
# exec @ARGV'` and writing to a pipe nobody read, the lsof of macOS 27.3 was
# still there after 10 s, where ps ended after 3 s. The parent reads the
# output through a pipe of its own and does not wait for a command it has
# killed, so a command that SIGKILL does not end, or a process that command
# started, cannot keep the caller's end of the pipe open. Such a command still
# holds what it writes its errors to, so no caller reads that through a pipe.
#
# The command is started with pipe and fork, not with a piped open: when the
# fork fails for the limit on processes, perl 5.34 tries a piped open again
# every 5 s without end, and its handler for the timer does not run between
# the tries. Under `ulimit -u 3` such an open, with a timer of 2 s set before
# it, was still trying after 50 s. A plain fork fails at once, and the command
# is named as not started. Status 124 stands for a command that ran out of
# time, since one that SIGALRM ended gives 142.
bounded() {
    local limit="$1" status
    shift
    perl -MPOSIX=_exit,dup2 -e '
        my $limit = shift;
        pipe(my $output, my $input) or _exit(127);
        my $child = fork() // _exit(127);
        if (!$child) {
            dup2(fileno($input), 1) or _exit(127);
            exec { $ARGV[0] } @ARGV or _exit(127);
        }
        close $input;
        $SIG{ALRM} = sub { kill "KILL", $child; _exit(124) };
        alarm $limit;
        while (sysread($output, my $text, 65536)) { syswrite(STDOUT, $text) }
        waitpid($child, 0);
        _exit($? & 127 ? 128 + ($? & 127) : $? >> 8 == 127 ? 127 : 0)' "$limit" "$@"
    status=$?
    case $status in
        0) return 0 ;;
        124) echo "$* timed out after $limit s" ;;
        127) echo "$* could not be started" ;;
        *) echo "$* ended with status $status" ;;
    esac >> "$work/unanswered"
    return 1
}

# Runs a command that looks at processes, within the limit of one call and
# what is left of the time for all of them.
probe() {
    local limit=$((probes_end - $(date +%s)))
    [ "$limit" -le "$probe_limit" ] || limit=$probe_limit
    # alarm 0 would mean no limit.
    if [ "$limit" -lt 1 ]; then
        echo "$* was not run, the $probes_limit s for all probes had passed" >> "$work/unanswered"
        return 1
    fi
    bounded "$limit" "$@"
}

# The functions below fail when a probe did not answer, and drop what it had
# printed: a PID cut off half-way is the PID of another process.
descendants() {
    local children child
    children=$(probe pgrep -P "$1") || return 1
    for child in $children; do
        echo "$child"
        descendants "$child" || return 1
    done
}

# Processes of this user that launchd adopted after the run started: what
# a test process started and left behind when it died. ps gives each
# process's elapsed time as whole seconds of its own clock reading minus
# whole seconds of the start (checked on macOS against processes started
# and read at known fractions of a second), so the run's elapsed time is
# taken after ps has answered. Taken before, a ps that read its clock in a
# later second gave a process started in the run's first second one second
# more than the run had lasted, and that process was left out.
orphans_since_start() {
    local processes elapsed
    processes=$(probe ps -axo pid=,ppid=,uid=,etime=) || return 1
    elapsed=$(( $(date +%s) - started_at ))
    echo "$processes" | awk -v uid="$(id -u)" -v limit="$elapsed" '
        function seconds(t,   days, parts, n) {
            days = 0
            if (index(t, "-")) { split(t, parts, "-"); days = parts[1]; t = parts[2] }
            n = split(t, parts, ":")
            if (n == 3) return days * 86400 + parts[1] * 3600 + parts[2] * 60 + parts[3]
            return days * 86400 + parts[1] * 60 + parts[2]
        }
        $2 == 1 && $3 == uid && seconds($4) <= limit { print $1 }'
}

# Of the processes in $2..., those holding either end of a pipe that one of
# the processes in $1 holds and this script does not. lsof names a pipe end by
# its address and the other end's ("->0x..."). Only these candidates are
# listed: lsof over every process of a CI runner can run for minutes.
#
# A pipe this script holds was made before the run, and the run's processes
# have it from the script, so no swift test waits for its end, and a process
# that shares only that pipe need not come from the run. With every pipe
# counted, a script started with a pipe on descriptor 9 named, sampled and
# killed an orphan that had /dev/null on descriptors 0 to 2 and had inherited
# descriptor 9. A script whose output is piped holds such a pipe as well.
pipe_holders() {
    local pids="$1" candidates="$2" files ends
    [ -n "$pids" ] && [ -n "$candidates" ] || return 0
    files=$(probe lsof -n -P -p "$$,$(echo $pids | tr ' ' ',')" 2> /dev/null) || return 1
    ends=$(echo "$files" | awk -v script="$$" '
        $5 == "PIPE" {
            sub("^->", "", $8)
            if ($2 == script) { before[$6]; before[$8] } else { held[$6]; held[$8] }
        }
        END { for (e in held) if (e ~ /^0x/ && !(e in before)) print e }' | tr '\n' ' ')
    [ -n "$ends" ] || return 0
    files=$(probe lsof -n -P -p "$(echo $candidates | tr ' ' ',')" 2> /dev/null) || return 1
    echo "$files" | awk -v ends="$ends" '
        BEGIN { split(ends, e, " "); for (i in e) end[e[i]] = 1 }
        $5 == "PIPE" && ($6 in end) { print $2 }' | sort -u
}

# Ends the test processes, those of $1 that this script's run did not start
# itself, and waits up to 10 s for swift test to print the rest. The run is
# stopped meanwhile, so that it does not start the next swift test.
print_held_output() {
    local direct pid waited=0
    direct=$(probe pgrep -P "$runner") || return
    [ -n "$direct" ] || return
    kill -STOP "$runner" 2> /dev/null || return
    for pid in $1; do
        grep -qx "$pid" <<< "$direct" || kill -9 "$pid" 2> /dev/null
    done
    # With the run stopped, a child of it that has ended stays as a zombie.
    while [ "$waited" -lt 10 ] && probe ps -o stat= -p "$(echo $direct | tr ' ' ',')" | grep -qv '^Z'; do
        sleep 1
        waited=$((waited + 1))
    done
}

# The tests with a line in the log that says they started and none that says
# how they ended.
unfinished_tests() {
    perl -ne 's/\e\[[0-9;]*m//g;
        if (/ Test (?!run |case )(.+) started\.$/) { push @started, $1 }
        elsif (/ Test (?!run |case )(.+?)(?: with \d+ test cases?)? (?:passed|failed) after /) { $ended{$1} = 1 }
        END { print map { "$_\n" } grep { !$ended{$_} } @started }' "$log"
}

last=-1
quiet=0 windows_seen=0
while [ ! -f "$status_file" ]; do
    sleep "$poll"
    [ -f "$status_file" ] && break
    lines=$(wc -l < "$log")
    if [ "$lines" = "$last" ] && [ ! -f "$work/collecting" ]; then quiet=$((quiet + poll)); else quiet=0; fi
    last=$lines
    limit=$quiet_limit
    if [ -f "$work/windows" ]; then
        limit=$((quiet_limit * 4)) windows_seen=1
    elif [ "$windows_seen" -eq 1 ]; then
        # The silence of that call is not the next one's.
        quiet=0 windows_seen=0
    fi
    if [ "$quiet" -ge "$limit" ]; then
        echo "::error::No test output for $limit seconds; sampling every test process."
        probes_end=$(($(date +%s) + probes_limit))
        below="" candidates="" outside=""
        pids=$(descendants "$runner") || below="(incomplete: pgrep did not answer)"
        # With no process below the run known, there is no pipe to look for
        # a holder of, so ps is not asked.
        if [ -n "$pids" ] && ! candidates=$(orphans_since_start); then
            holders="" outside="unknown: ps did not answer"
        elif ! holders=$(pipe_holders "$pids" "$candidates"); then
            holders="" outside="unknown: lsof did not answer"
        else
            outside=$below
        fi
        # shellcheck disable=SC2086
        all=$(echo $pids $holders | tr ' ' '\n' | sort -un | tr '\n' ' ')
        echo "Processes below the run:" $pids $below
        echo "Other processes holding their pipes:" $holders $outside
        # shellcheck disable=SC2086
        [ -n "${all// /}" ] && probe ps -o pid,ppid,stat,etime,command -p "$(echo $all | tr ' ' ',')"
        for pid in $all; do
            echo "== sample of process $pid"
            probe sample "$pid" 5 -file "sample-$pid.txt" > /dev/null 2>&1
            # sample writes no file for a process that has just ended.
            [ -f "sample-$pid.txt" ] && cat "sample-$pid.txt"
        done
        print_crash_reports 0
        # Through a file: tail would wait for a log that did not end to
        # close the pipe its errors go to.
        echo "== kernel log of killed processes since the run started"
        bounded "$log_limit" "$log_command" show --style compact \
            --start "$(date -r "$started_at" '+%Y-%m-%d %H:%M:%S')" \
            --predicate 'process == "kernel" AND eventMessage CONTAINS[c] "kill"' \
            > "$work/kernel-log" 2>&1
        tail -n 60 "$work/kernel-log"
        while read -r line; do echo "::error::The watchdog could not see everything: $line."; done < "$work/unanswered"
        print_held_output "$all"
        echo "== tests that started and did not end"
        unfinished_tests
        # The group first: with only its swift test killed, the run would go
        # on to start the next one.
        stop_run KILL
        for pid in $all; do kill -9 "$pid" 2> /dev/null; done
        exit 1
    fi
done
wait "$runner"
exit "$(cat "$status_file")"
