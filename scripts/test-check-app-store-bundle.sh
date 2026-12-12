#!/bin/sh
# Tests for scripts/check-app-store-bundle.sh. Each case builds a small bundle
# in a temp folder (a real Mach-O executable, a real Info.plist) and runs the
# real script against it, the same approach as test-check-minos.sh.
set -eu

SCRIPT="$(cd "$(dirname "$0")" && pwd)/check-app-store-bundle.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# Builds a clean bundle at $TMP/Fixture.app: an executable that links only
# system libraries, and an Info.plist carrying the category key.
make_clean_bundle() {
    rm -rf "$TMP/Fixture.app"
    mkdir -p "$TMP/Fixture.app/Contents/MacOS"
    printf 'int main(void) { return 0; }\n' > "$TMP/main.c"
    clang -o "$TMP/Fixture.app/Contents/MacOS/BerryDB" "$TMP/main.c"
    write_plist "    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>"
}

# $1 = extra plist entries
write_plist() {
    cat > "$TMP/Fixture.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>BerryDB</string>
$1
</dict>
</plist>
PLIST
}

# $1 = description, $2 = expected exit (0 = pass, 1 = fail), $3 = text the
# output must contain (failing cases only)
run_case() {
    set +e
    OUT="$(sh "$SCRIPT" "$TMP/Fixture.app" 2>&1)"
    CODE=$?
    set -e
    if [ "$2" = 0 ]; then
        if [ "$CODE" -eq 0 ]; then pass "$1"; else fail "$1" "expected exit 0, got $CODE: $OUT"; fi
    else
        if [ "$CODE" -eq 0 ]; then
            fail "$1" "expected a non-zero exit, got 0: $OUT"
        elif printf '%s' "$OUT" | grep -qF "$3"; then
            pass "$1"
        else
            fail "$1" "exit $CODE but output lacks '$3': $OUT"
        fi
    fi
}

echo "testing $SCRIPT"

make_clean_bundle
run_case "clean bundle passes" 0

make_clean_bundle
mkdir -p "$TMP/Fixture.app/Contents/Frameworks/Sparkle.framework"
run_case "Sparkle.framework present fails" 1 "Sparkle.framework"

make_clean_bundle
write_plist "    <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
    <key>SUFeedURL</key><string>https://example.invalid/appcast.xml</string>"
run_case "SUFeedURL key fails" 1 "SUFeedURL"

make_clean_bundle
# A dylib named like Sparkle's install name, linked into the executable, so
# otool -L of the executable names Sparkle without a framework directory.
mkdir -p "$TMP/lib"
printf 'int sparkle_stub(void) { return 1; }\n' > "$TMP/stub.c"
clang -dynamiclib -install_name "@rpath/Sparkle.framework/Versions/B/Sparkle" \
    -o "$TMP/lib/Sparkle" "$TMP/stub.c"
printf 'int sparkle_stub(void);\nint main(void) { return sparkle_stub() - 1; }\n' > "$TMP/main2.c"
clang -o "$TMP/Fixture.app/Contents/MacOS/BerryDB" "$TMP/main2.c" "$TMP/lib/Sparkle"
run_case "binary linking Sparkle fails" 1 "otool"

make_clean_bundle
write_plist ""
run_case "missing LSApplicationCategoryType fails" 1 "LSApplicationCategoryType"

if [ "$FAILURES" -ne 0 ]; then
    echo "$FAILURES failure(s)"
    exit 1
fi
echo "all passed"
