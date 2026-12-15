#!/bin/sh
# Launches a built BerryDB.app and fails if it exits or leaves a crash report
# within the wait. Unit tests never start the app, so a crash in launch code
# (store migrations, scene setup, resource loading) would otherwise first show
# up on a tester's Mac.
#
# Usage: scripts/launch-smoke.sh path/to/BerryDB.app [seconds]
#
# The app opens its real data folder, so the script refuses to run where one
# already exists, unless CI is set (a fresh runner has none).
set -eu

app="${1:?usage: launch-smoke.sh path/to/BerryDB.app [seconds]}"
wait_seconds="${2:-30}"

data_dir="$HOME/Library/Application Support/BerryDB"
if [ -z "${CI:-}" ] && [ -e "$data_dir" ]; then
    echo "error: $data_dir exists; run this on a machine without BerryDB data (CI)." >&2
    exit 2
fi

executable_name=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist")
executable="$app/Contents/MacOS/$executable_name"
reports="$HOME/Library/Logs/DiagnosticReports"
log_file=$(mktemp -t berrydb-launch)
# The app keeps writing to the log, so the log's own mtime cannot mark the
# launch time for picking out new crash reports.
launch_marker=$(mktemp -t berrydb-launch-marker)

count_reports() {
    find "$reports" -maxdepth 1 -name "${executable_name}*" 2>/dev/null | wc -l | tr -d ' '
}

reports_before=$(count_reports)
"$executable" >"$log_file" 2>&1 &
pid=$!
echo "Launched $executable (pid $pid); waiting ${wait_seconds}s."
sleep "$wait_seconds"

failed=0
if ! kill -0 "$pid" 2>/dev/null; then
    status=0
    wait "$pid" || status=$?
    echo "error: the app exited during the wait (status $status)." >&2
    failed=1
fi

# ReportCrash writes the .ips file a few seconds after the process dies.
if [ "$failed" = 1 ]; then
    sleep 10
fi
if [ "$(count_reports)" -gt "$reports_before" ]; then
    echo "error: a crash report was written:" >&2
    find "$reports" -maxdepth 1 -name "${executable_name}*" -newer "$launch_marker" -exec sh -c 'echo "== $1"; head -c 20000 "$1"' _ {} \; >&2
    failed=1
fi

if kill -0 "$pid" 2>/dev/null; then
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
fi
if [ "$failed" = 0 ]; then
    echo "The app was still running after ${wait_seconds}s with no crash report."
fi

echo "== app output (last 200 lines)"
tail -n 200 "$log_file"
rm -f "$log_file" "$launch_marker"
exit "$failed"
