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
# When the output stops for TEST_WATCHDOG_QUIET_SECONDS (default 180), every
# process below this script is listed and sampled, each thread's stack is
# printed, and the script exits 1. The processes are found by descent from
# this script, not by name: on the macos-15 runner the test bundle runs in a
# helper whose command line a pattern on the bundle's path did not match,
# and a hung main CI run printed no stack at all.
#
# Usage: scripts/run-test-suite.sh [log file]   (default test-output.log)
set -u

log="${1:-test-output.log}"
quiet_limit="${TEST_WATCHDOG_QUIET_SECONDS:-180}"
poll="${TEST_WATCHDOG_POLL_SECONDS:-20}"
swift="${SWIFT:-swift}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
status_file="$work/status"

: > "$log"
(
    set +e
    "$swift" test --skip BerryMCPStdioTests 2>&1 | tee "$log"
    main=${PIPESTATUS[0]}
    "$swift" test --filter BerryMCPStdioTests 2>&1 | tee -a "$log"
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
        # shellcheck disable=SC2086
        [ -n "$pids" ] && ps -o pid,ppid,etime,command -p "$(echo $pids | tr ' ' ',')"
        for pid in $pids; do
            echo "== sample of process $pid"
            sample "$pid" 5 -file "sample-$pid.txt" > /dev/null 2>&1 && cat "sample-$pid.txt"
        done
        for pid in $pids; do kill -9 "$pid" 2> /dev/null; done
        exit 1
    fi
done
wait "$runner"
exit "$(cat "$status_file")"
