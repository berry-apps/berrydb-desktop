#!/bin/bash
# Runs the Swift test suite as CI and the release workflow do, and turns a
# hang into a failure that names its cause.
#
# BerryMCPStdioTests runs in a second process. Its relay answers the helper
# subprocess from a task on the test process's cooperative pool, and the
# helper gives up after its shipped 30 s reply timeout. In the full run on
# the 3-core runner, tasks waited 30-40 s for a pool thread, sampled with
# every thread busy in other tests' subprocess reads and SQLite migrations,
# so the helper fell back to "app did not answer" with nothing wrong in the
# relay.
#
# When the output stops for TEST_WATCHDOG_QUIET_SECONDS (default 180), the
# script prints what it can find about the cause, kills what it found and
# exits 1:
#
# - every process below this script, found by descent rather than by name:
#   on the macos-15 runner the test bundle runs in a helper whose command
#   line a pattern on the bundle's path did not match, and a hung main CI
#   run printed no stack at all;
# - every orphaned process of this user started during the run that holds
#   one of their pipes. swift test reads
#   the test process's output until the end of the pipe, so a test process
#   that dies while a process it started still holds the pipe's writing end
#   leaves swift test waiting with no test process below it. A CI run
#   stopped that way, its last line cut off mid-word;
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
# Usage: scripts/run-test-suite.sh [log file [swift test options...]]
#   The log file defaults to test-output.log. The options go to both
#   swift test calls, so a run with `-c release -Xswiftc -enable-testing`
#   builds and tests one configuration instead of building the package again
#   in debug for the second process.
set -u

log="${1:-test-output.log}"
[ "$#" -gt 0 ] && shift
quiet_limit="${TEST_WATCHDOG_QUIET_SECONDS:-180}"
poll="${TEST_WATCHDOG_POLL_SECONDS:-20}"
swift="${SWIFT:-swift}"
reports="${TEST_WATCHDOG_CRASH_REPORTS:-$HOME/Library/Logs/DiagnosticReports /Library/Logs/DiagnosticReports}"
log_command="${TEST_WATCHDOG_LOG:-log}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
status_file="$work/status"
touch "$work/started"
started_at=$(date +%s)

: > "$log"
(
    set +e
    "$swift" test --skip BerryMCPStdioTests "$@" 2>&1 | tee "$log"
    main=${PIPESTATUS[0]}
    "$swift" test --filter BerryMCPStdioTests "$@" 2>&1 | tee -a "$log"
    stdio=${PIPESTATUS[0]}
    if [ "$main" -ne 0 ]; then echo "$main"; else echo "$stdio"; fi > "$status_file"
) &
runner=$!

descendants() {
    local child
    for child in $(pgrep -P "$1"); do
        echo "$child"
        descendants "$child"
    done
}

# Processes of this user that launchd adopted after the run started: what
# a test process started and left behind when it died.
orphans_since_start() {
    local elapsed=$(( $(date +%s) - started_at ))
    ps -axo pid=,ppid=,uid=,etime= | awk -v uid="$(id -u)" -v limit="$elapsed" '
        function seconds(t,   days, parts, n) {
            days = 0
            if (index(t, "-")) { split(t, parts, "-"); days = parts[1]; t = parts[2] }
            n = split(t, parts, ":")
            if (n == 3) return days * 86400 + parts[1] * 3600 + parts[2] * 60 + parts[3]
            return days * 86400 + parts[1] * 60 + parts[2]
        }
        $2 == 1 && $3 == uid && seconds($4) <= limit { print $1 }'
}

# Of the processes in $2..., those holding either end of a pipe one of the
# processes in $1 holds. lsof names a pipe end by its address and the
# other end's ("->0x..."). Only these candidates are listed: lsof over every
# process of a CI runner can run for minutes.
pipe_holders() {
    local pids="$1" candidates="$2" ends
    [ -n "$candidates" ] || return 0
    ends=$(for pid in $pids; do
        lsof -n -P -p "$pid" 2> /dev/null | awk '$5 == "PIPE" { print $6; sub("^->", "", $8); print $8 }'
    done | sort -u | grep '^0x' | tr '\n' ' ')
    [ -n "$ends" ] || return 0
    lsof -n -P -p "$(echo $candidates | tr ' ' ',')" 2> /dev/null | awk -v ends="$ends" '
        BEGIN { split(ends, e, " "); for (i in e) end[e[i]] = 1 }
        $5 == "PIPE" && ($6 in end) { print $2 }' | sort -u
}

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
print("process:", report.get("procPath", "?"), "exception:", exception.get("type"), exception.get("signal"))
for key in ("asi", "termination"):
    if report.get(key):
        print(key + ":", json.dumps(report[key])[:600])
images = report.get("usedImages", [])
threads = report.get("threads", [])
index = report.get("faultingThread", 0)
if index < len(threads):
    thread = threads[index]
    print("faulting thread", index, thread.get("queue", ""), thread.get("name", ""))
    for frame in thread.get("frames", [])[:40]:
        image = images[frame["imageIndex"]].get("name", "?") if "imageIndex" in frame and frame["imageIndex"] < len(images) else "?"
        print("  ", image, frame.get("symbol", "?"), frame.get("sourceFile", ""), frame.get("sourceLine", ""))
EOF
}

last=-1
quiet=0
while [ ! -f "$status_file" ]; do
    sleep "$poll"
    [ -f "$status_file" ] && break
    lines=$(wc -l < "$log")
    if [ "$lines" = "$last" ]; then quiet=$((quiet + poll)); else quiet=0; fi
    last=$lines
    if [ "$quiet" -ge "$quiet_limit" ]; then
        echo "::error::No test output for $quiet_limit seconds; sampling every test process."
        pids=$(descendants "$runner")
        holders=$(pipe_holders "$pids" "$(orphans_since_start)")
        # shellcheck disable=SC2086
        all=$(echo $pids $holders | tr ' ' '\n' | sort -un | tr '\n' ' ')
        echo "Processes below the run: $(echo $pids)"
        echo "Other processes holding their pipes: $(echo $holders)"
        # shellcheck disable=SC2086
        [ -n "${all// /}" ] && ps -o pid,ppid,stat,etime,command -p "$(echo $all | tr ' ' ',')"
        for pid in $all; do
            echo "== sample of process $pid"
            sample "$pid" 5 -file "sample-$pid.txt" > /dev/null 2>&1 && cat "sample-$pid.txt"
        done
        # shellcheck disable=SC2086
        for report in $(find $reports -newer "$work/started" -name '*.ips' 2> /dev/null); do
            echo "== crash report $report"
            summarize_crash "$report"
        done
        # log show can take minutes on a busy runner, so it is given two.
        echo "== kernel log of killed processes since the run started"
        perl -e 'alarm shift; exec @ARGV' 120 "$log_command" show --style compact \
            --start "$(date -r "$started_at" '+%Y-%m-%d %H:%M:%S')" \
            --predicate 'process == "kernel" AND eventMessage CONTAINS[c] "kill"' \
            2>&1 | tail -n 60
        for pid in $all; do kill -9 "$pid" 2> /dev/null; done
        exit 1
    fi
done
wait "$runner"
exit "$(cat "$status_file")"
