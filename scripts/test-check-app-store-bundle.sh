#!/bin/sh
# Tests for scripts/check-app-store-bundle.sh. Each case builds a small bundle
# in a temp folder (a real Mach-O executable, a real Info.plist) and runs the
# real script against it, the same approach as test-check-minos.sh. The script
# runs from a copy of the files it reads, in which the pin of FreeTDS names a
# small archive made here, so nothing is downloaded.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
SCRIPT="$TMP/repo/scripts/check-app-store-bundle.sh"
mkdir -p "$TMP/repo/scripts" "$TMP/repo/deploy" "$TMP/freetds-9.9.9"
for name in check-app-store-bundle fetch-freetds-source build-native-libs; do
    cp "$ROOT/scripts/$name.sh" "$TMP/repo/scripts/"
done
cp "$ROOT/deploy/freetds-routing.patch" "$TMP/repo/deploy/"
for lib in openssl lz4 zstd; do
    cp "$ROOT/deploy/$lib-version.txt" "$ROOT/deploy/$lib-source.sha256" "$TMP/repo/deploy/"
done
echo "fixture source" > "$TMP/freetds-9.9.9/README"
tar -cjf "$TMP/freetds-9.9.9.tar.bz2" -C "$TMP" freetds-9.9.9
echo 9.9.9 > "$TMP/repo/deploy/freetds-version.txt"
cp "$TMP/freetds-9.9.9.tar.bz2" "$TMP/freetds-9.9.9-library.tar.bz2"
(cd "$TMP" && shasum -a 256 freetds-9.9.9.tar.bz2 freetds-9.9.9-library.tar.bz2) > "$TMP/repo/deploy/freetds-source.sha256"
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

echo "testing $ROOT/scripts/check-app-store-bundle.sh"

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

# $1 = bundle name, $2 = plist entries. A resource bundle as SwiftPM lays it
# out: Info.plist at the bundle's root.
add_resource_bundle() {
    mkdir -p "$TMP/Fixture.app/Contents/Resources/$1.bundle"
    cat > "$TMP/Fixture.app/Contents/Resources/$1.bundle/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
$2
</dict>
</plist>
PLIST
}

make_clean_bundle
add_resource_bundle BerryDB_BerryUI "    <key>CFBundleIdentifier</key><string>dev.berrydb.app.resources.BerryDB-BerryUI</string>"
add_resource_bundle GRDB_GRDB "    <key>CFBundleIdentifier</key><string>dev.berrydb.app.resources.GRDB-GRDB</string>"
run_case "resource bundles with their own identifiers pass" 0

# The bundle as `swift build` writes it, which App Store Connect rejected
# with "Missing Bundle Identifier".
make_clean_bundle
add_resource_bundle BerryDB_BerryUI "    <key>CFBundleIdentifier</key><string>dev.berrydb.app.resources.BerryDB-BerryUI</string>"
add_resource_bundle GRDB_GRDB ""
run_case "resource bundle without CFBundleIdentifier fails" 1 "Contents/Resources/GRDB_GRDB.bundle has no CFBundleIdentifier"

make_clean_bundle
mkdir -p "$TMP/Fixture.app/Contents/Frameworks/Example.framework/Resources"
run_case "framework without Info.plist fails" 1 "Contents/Frameworks/Example.framework has no Info.plist"

make_clean_bundle
add_resource_bundle One "    <key>CFBundleIdentifier</key><string>dev.berrydb.app.resources.same</string>"
add_resource_bundle Two "    <key>CFBundleIdentifier</key><string>dev.berrydb.app.resources.same</string>"
run_case "two bundles sharing an identifier fail" 1 "share a CFBundleIdentifier: dev.berrydb.app.resources.same"

make_clean_bundle
add_resource_bundle BerryDB_BerryUI "    <key>CFBundleIdentifier</key><string>dev.berrydb.app.resources.BerryDB_BerryUI</string>"
run_case "identifier with an underscore fails" 1 "characters other than A-Z"

# A clean bundle that embeds FreeTDS and carries its source as
# scripts/make_app.sh lays it out. $1 = the function that the library exports,
# by default the one that this project's change adds.
SOURCE="$TMP/Fixture.app/Contents/Resources/FreeTDS-source"
make_freetds_bundle() {
    make_clean_bundle
    mkdir -p "$TMP/Fixture.app/Contents/Frameworks" "$SOURCE/scripts"
    printf 'int %s(void) { return 1; }\n' "${1:-tds_refuses_routing}" > "$TMP/sybdb.c"
    clang -dynamiclib -o "$TMP/Fixture.app/Contents/Frameworks/libsybdb.5.dylib" "$TMP/sybdb.c"
    cp "$TMP/freetds-9.9.9-library.tar.bz2" "$SOURCE/"
    cp "$TMP/repo/scripts/build-native-libs.sh" "$SOURCE/scripts/"
    cp -R "$TMP/repo/deploy" "$SOURCE/deploy"
}

make_freetds_bundle
run_case "FreeTDS with its source passes" 0

make_freetds_bundle dbopen
run_case "FreeTDS without this project's change fails" 1 "is not the one that scripts/build-native-libs.sh builds"

make_freetds_bundle
cp "$TMP/freetds-9.9.9.tar.bz2" "$SOURCE/"
run_case "the whole release of FreeTDS fails" 1 "files under the GPL"

make_freetds_bundle
rm -r "$SOURCE"
run_case "FreeTDS without its source fails" 1 "without its source release"

make_freetds_bundle
rm "$SOURCE/freetds-9.9.9-library.tar.bz2"
run_case "FreeTDS without the archive fails" 1 "freetds-9.9.9-library.tar.bz2 is not in"

make_freetds_bundle
echo more >> "$SOURCE/freetds-9.9.9-library.tar.bz2"
run_case "an archive with another SHA-256 fails" 1 "not the pinned"

make_freetds_bundle
rm "$SOURCE/scripts/build-native-libs.sh"
run_case "FreeTDS without the script that builds it fails" 1 "lacks scripts/build-native-libs.sh"

make_freetds_bundle
rm "$SOURCE/deploy/openssl-version.txt"
run_case "a script without one of its pins fails" 1 "deploy/openssl-version.txt is missing"

make_freetds_bundle
echo more >> "$SOURCE/deploy/freetds-routing.patch"
run_case "another change to FreeTDS than this repository's fails" 1 "another freetds-routing.patch"

if [ "$FAILURES" -ne 0 ]; then
    echo "$FAILURES failure(s)"
    exit 1
fi
echo "all passed"
