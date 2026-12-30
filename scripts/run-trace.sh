#!/usr/bin/env bash
# Build once and launch BerryDB under LLDB with automatic backtrace
# on AppKit NSTableRowHeightData reentrancy.
# Full output is mirrored to reentrancy_trace.log in repository root for analysis.
set -euo pipefail
cd "$(dirname "$0")/.."

[ -f .env ] && set -a && source .env && set +a

CONFIG="${1:-debug}"

echo "▸ Building ($CONFIG)…"
scripts/build-products.sh "$CONFIG"

pkill -x BerryApp 2>/dev/null || true
pkill -x BerryDB 2>/dev/null || true

scripts/make_app.sh "$CONFIG"

APP_BIN="dist/BerryDB.app/Contents/MacOS/BerryDB"

if security find-certificate -c "BerryDB Dev" >/dev/null 2>&1; then
    if codesign --force --deep --sign "BerryDB Dev" "dist/BerryDB.app" >/dev/null 2>&1; then
        echo "▸ Signed as \"BerryDB Dev\" (stable Keychain identity)"
    fi
fi

mkdir -p dist
TRACE_LOG="$(pwd)/reentrancy_trace.log"
rm -f "$TRACE_LOG"

echo "▸ Log file will be saved to: $TRACE_LOG"
echo "▸ Launching $APP_BIN under LLDB with auto-trace on reentrancy warning…"

xcrun lldb --batch \
  -o "target create $APP_BIN" \
  -o 'breakpoint set -n NSLog -c "(int)[(id)$arg1 containsString:@\"reentrant\"] != 0" -C "bt 40" -G1' \
  -o 'breakpoint set -n NSLogv -c "(int)[(id)$arg1 containsString:@\"reentrant\"] != 0" -C "bt 40" -G1' \
  -o "process launch" 2>&1 | tee "$TRACE_LOG"
