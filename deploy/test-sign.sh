#!/bin/bash
# Tests for deploy/sign.sh. The real functions sign a throwaway bundle of tiny
# Mach-O files compiled here, with the ad-hoc identity, so no certificate or
# Keychain is needed. Ad-hoc signatures carry no team and no timestamp, so
# verify_app is expected to refuse them; a Developer ID run is the only way
# to see it pass.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# shellcheck source=deploy/sign.sh
. "$ROOT/deploy/sign.sh"

build_exe() { # build_exe <path>
  printf 'int main(void) { return 0; }\n' > "$TMP/main.c"
  clang -mmacosx-version-min=15.0 -o "$1" "$TMP/main.c"
}

build_dylib() { # build_dylib <path>
  printf 'int fixture(void) { return 1; }\n' > "$TMP/lib.c"
  clang -dynamiclib -mmacosx-version-min=15.0 -install_name "@rpath/$(basename "$1")" -o "$1" "$TMP/lib.c"
}

# A bundle laid out as scripts/make_app.sh lays it out, plus a second helper,
# a second dylib and a library without the .dylib extension standing in for
# code added after sign.sh was written, and a Sparkle.framework whose current
# version is not B.
APP="$TMP/BerryDB.app"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Frameworks"
cat > "$APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>BerryDB</string>
<key>CFBundleIdentifier</key><string>dev.berrydb.app</string>
<key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
PLIST
build_exe "$APP/Contents/MacOS/BerryDB"
build_exe "$APP/Contents/Helpers/berrydb-mcp"
build_exe "$APP/Contents/Helpers/psql"
build_exe "$APP/Contents/Helpers/another-tool"
build_dylib "$APP/Contents/Frameworks/libsybdb.5.dylib"
build_dylib "$APP/Contents/Frameworks/libadded-later.dylib"
mkdir -p "$APP/Contents/Frameworks/lib"
build_dylib "$APP/Contents/Frameworks/lib/libnoextension"

# make_sparkle <framework> <version> — a minimal versioned framework.
make_sparkle() {
  local fw="$1" version="$2"
  mkdir -p "$fw/Versions/$version/Resources"
  build_dylib "$fw/Versions/$version/Sparkle"
  cat > "$fw/Versions/$version/Resources/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Sparkle</string>
<key>CFBundleIdentifier</key><string>org.sparkle-project.Sparkle</string>
<key>CFBundlePackageType</key><string>FMWK</string>
</dict></plist>
PLIST
  build_exe "$fw/Versions/$version/Autoupdate"
  ln -s "$version" "$fw/Versions/Current"
  ln -s Versions/Current/Sparkle "$fw/Sparkle"
  ln -s Versions/Current/Resources "$fw/Resources"
}
make_sparkle "$APP/Contents/Frameworks/Sparkle.framework" C

echo "testing $ROOT/deploy/sign.sh"
(cd "$ROOT" && sign_app "$APP" - >/dev/null 2>&1) \
  && pass "sign_app signs the fixture bundle" \
  || fail "sign_app signs the fixture bundle" "sign_app failed"

codesign --verify --strict --deep "$APP" 2>"$TMP/verify" \
  && pass "the signed bundle verifies strictly" \
  || fail "the signed bundle verifies strictly" "$(cat "$TMP/verify")"

entitlements() { codesign -d --entitlements - --xml "$1" 2>/dev/null; }
has_key() { plutil -extract "$2" raw -o - - <<<"$(entitlements "$1")" >/dev/null 2>&1; }

HELPER="$APP/Contents/Helpers/berrydb-mcp"
grep -qxF "Identifier=dev.berrydb.mcp" <<<"$(codesign -dvv "$HELPER" 2>&1)" \
  && pass "the helper has the identifier the relay requires" \
  || fail "the helper has the identifier the relay requires" "$(codesign -dvv "$HELPER" 2>&1 | grep Identifier)"
[ "$(plutil -extract 'com\.apple\.security\.app-sandbox' raw -o - - <<<"$(entitlements "$HELPER")")" = true ] \
  && pass "the helper is sandboxed" \
  || fail "the helper is sandboxed" "$(entitlements "$HELPER")"
grep -qF "<string>CAJ8TACZKD.dev.berrydb</string>" <<<"$(entitlements "$HELPER")" \
  && pass "the helper is in the application group" \
  || fail "the helper is in the application group" "$(entitlements "$HELPER")"

grep -qF "<string>CAJ8TACZKD.dev.berrydb</string>" <<<"$(entitlements "$APP")" \
  && pass "the app is in the application group" \
  || fail "the app is in the application group" "$(entitlements "$APP")"
[ "$(plutil -extract 'com\.apple\.security\.app-sandbox' raw -o - - <<<"$(entitlements "$APP")")" = true ] \
  && pass "the app is sandboxed" \
  || fail "the app is sandboxed" "$(entitlements "$APP")"
grep -qF "<string>dev.berrydb.app-spki</string>" <<<"$(entitlements "$APP")" \
  && pass "the Developer ID app may reach Sparkle's installer services" \
  || fail "the Developer ID app may reach Sparkle's installer services" "$(entitlements "$APP")"

# The tools the app runs, psql and one no list names, inherit the app's
# sandbox and carry nothing else.
for tool in psql another-tool; do
  file="$APP/Contents/Helpers/$tool"
  [ "$(entitlements_json "$file")" = '{"com.apple.security.app-sandbox": true, "com.apple.security.inherit": true}' ] \
    && pass "Helpers/$tool carries only the sandbox and inherit" \
    || fail "Helpers/$tool carries only the sandbox and inherit" "$(entitlements "$file")"
done

# Nothing else nested inherits entitlements, and code no list names is
# signed too.
for nested in Helpers/another-tool Frameworks/libsybdb.5.dylib Frameworks/libadded-later.dylib \
  Frameworks/lib/libnoextension Frameworks/Sparkle.framework/Versions/C/Autoupdate; do
  file="$APP/Contents/$nested"
  signature="$(codesign -dvv "$file" 2>&1)"
  grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$signature" \
    && pass "$nested is signed with the hardened runtime" \
    || fail "$nested is signed with the hardened runtime" "$signature"
  case "$nested" in Helpers/*) continue ;; esac
  [ -z "$(entitlements "$file")" ] \
    && pass "$nested carries no entitlements" \
    || fail "$nested carries no entitlements" "$(entitlements "$file")"
done

# Exact entitlements: the fixture passes, and one extra entitlement on either
# the helper or the app fails, naming which.
(cd "$ROOT" && verify_entitlements "$APP" CAJ8TACZKD) >/dev/null 2>"$TMP/ent" \
  && pass "verify_entitlements accepts the entitlements sign_app applies" \
  || fail "verify_entitlements accepts the entitlements sign_app applies" "$(cat "$TMP/ent")"
(cd "$ROOT" && verify_entitlements "$APP" OTHERTEAM1) >/dev/null 2>&1 \
  && fail "verify_entitlements requires the team's own group" "accepted another team" \
  || pass "verify_entitlements requires the team's own group"
cp -R "$APP" "$TMP/Extra.app"
cat > "$TMP/extra.entitlements" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>com.apple.security.app-sandbox</key><true/>
<key>com.apple.security.application-groups</key><array><string>CAJ8TACZKD.dev.berrydb</string></array>
<key>com.apple.security.network.client</key><true/>
</dict></plist>
PLIST
codesign --force --sign - -i dev.berrydb.mcp --entitlements "$TMP/extra.entitlements" \
  "$TMP/Extra.app/Contents/Helpers/berrydb-mcp" 2>/dev/null
OUT="$(cd "$ROOT" && verify_entitlements "$TMP/Extra.app" CAJ8TACZKD 2>&1)" \
  && fail "an extra helper entitlement is refused" "accepted" \
  || case "$OUT" in
    *"Contents/Helpers/berrydb-mcp entitlements"*) pass "an extra helper entitlement is refused" ;;
    *) fail "an extra helper entitlement is refused" "$OUT" ;;
  esac
(cd "$ROOT" && codesign --force --sign - --entitlements deploy/berrydb-mcp.entitlements \
  -i dev.berrydb.mcp "$TMP/Extra.app/Contents/Helpers/berrydb-mcp" 2>/dev/null)
codesign --force --sign - --entitlements "$ROOT/deploy/berrydb-mcp.entitlements" "$TMP/Extra.app" 2>/dev/null
OUT="$(cd "$ROOT" && verify_entitlements "$TMP/Extra.app" CAJ8TACZKD 2>&1)" \
  && fail "an app with another set of entitlements is refused" "accepted" \
  || case "$OUT" in
    *"the app's entitlements"*) pass "an app with another set of entitlements is refused" ;;
    *) fail "an app with another set of entitlements is refused" "$OUT" ;;
  esac

# A tool signed without the inherit entitlement would not start from the
# sandboxed app: refused, naming the tool.
cp -R "$APP" "$TMP/Tool.app"
codesign --force --sign - "$TMP/Tool.app/Contents/Helpers/psql" 2>/dev/null
OUT="$(cd "$ROOT" && verify_entitlements "$TMP/Tool.app" CAJ8TACZKD 2>&1)" \
  && fail "a tool without the inherit entitlement is refused" "accepted" \
  || case "$OUT" in
    *"Contents/Helpers/psql entitlements"*) pass "a tool without the inherit entitlement is refused" ;;
    *) fail "a tool without the inherit entitlement is refused" "$OUT" ;;
  esac

# The Mac App Store variant: signed without the Sparkle exception, accepted
# as that variant, and refused as the Developer ID one.
STORE="$TMP/Store.app"
cp -R "$APP" "$STORE"
rm -rf "$STORE/Contents/Frameworks/Sparkle.framework"
(cd "$ROOT" && BERRYDB_APP_STORE=1 sign_app "$STORE" - >/dev/null 2>&1) \
  && pass "sign_app signs the App Store variant" \
  || fail "sign_app signs the App Store variant" "sign_app failed"
! grep -qF "mach-lookup" <<<"$(entitlements "$STORE")" \
  && pass "the App Store app has no Sparkle exception" \
  || fail "the App Store app has no Sparkle exception" "$(entitlements "$STORE")"
(cd "$ROOT" && BERRYDB_APP_STORE=1 verify_entitlements "$STORE" CAJ8TACZKD) >/dev/null 2>"$TMP/ent" \
  && pass "verify_entitlements accepts the App Store variant as such" \
  || fail "verify_entitlements accepts the App Store variant as such" "$(cat "$TMP/ent")"
OUT="$(cd "$ROOT" && verify_entitlements "$STORE" CAJ8TACZKD 2>&1)" \
  && fail "the App Store entitlements fail a Developer ID check" "accepted" \
  || case "$OUT" in
    *"the app's entitlements"*) pass "the App Store entitlements fail a Developer ID check" ;;
    *) fail "the App Store entitlements fail a Developer ID check" "$OUT" ;;
  esac

# A Sparkle.framework whose Versions/Current points nowhere stops the signing.
BROKEN="$TMP/Broken.app"
cp -R "$APP" "$BROKEN"
rm "$BROKEN/Contents/Frameworks/Sparkle.framework/Versions/Current"
ln -s Z "$BROKEN/Contents/Frameworks/Sparkle.framework/Versions/Current"
OUT="$(cd "$ROOT" && sign_app "$BROKEN" - 2>&1)" \
  && fail "a Sparkle.framework without a current version stops the signing" "signed" \
  || case "$OUT" in
    *"Versions/Current"*) pass "a Sparkle.framework without a current version stops the signing" ;;
    *) fail "a Sparkle.framework without a current version stops the signing" "$OUT" ;;
  esac

# Another bundle in Contents/Frameworks has no signing order: refused.
OTHER="$TMP/Other.app"
cp -R "$APP" "$OTHER"
make_sparkle "$OTHER/Contents/Frameworks/Else.framework" A
OUT="$(cd "$ROOT" && sign_app "$OTHER" - 2>&1)" \
  && fail "another bundle in Contents/Frameworks stops the signing" "signed" \
  || case "$OUT" in
    *"no signing order for Contents/Frameworks/Else.framework"*) pass "another bundle in Contents/Frameworks stops the signing" ;;
    *) fail "another bundle in Contents/Frameworks stops the signing" "$OUT" ;;
  esac

# An ad-hoc signature has no team and no timestamp: verify_app must refuse it
# and name the file.
set +e
OUT="$(verify_app "$APP" CAJ8TACZKD 2>&1)"
CODE=$?
set -e
[ "$CODE" -ne 0 ] \
  && pass "verify_app refuses code not signed by the team" \
  || fail "verify_app refuses code not signed by the team" "exit=$CODE"
case "$OUT" in
  *"✗ Contents/"*) pass "the refusal names the file" ;;
  *) fail "the refusal names the file" "$OUT" ;;
esac

# A bundle with no Contents/Frameworks must not end a `set -euo pipefail`
# caller silently: release.sh runs that way, and a bare `find` on a missing
# directory exits 1.
BARE="$TMP/Bare.app"
mkdir -p "$BARE/Contents/MacOS" "$BARE/Contents/Helpers"
cp "$APP/Contents/Info.plist" "$BARE/Contents/Info.plist"
build_exe "$BARE/Contents/MacOS/BerryDB"
build_exe "$BARE/Contents/Helpers/berrydb-mcp"
OUT="$(cd "$ROOT" && bash -c 'set -euo pipefail; . deploy/sign.sh; sign_app "$1" -; echo signed' _ "$BARE" 2>&1)" && CODE=0 || CODE=$?
case "$CODE:$OUT" in
  0:*signed*|[1-9]*:*✗*) pass "a bundle without Contents/Frameworks is signed or refused with a message" ;;
  *) fail "a bundle without Contents/Frameworks is signed or refused with a message" "exit=$CODE output=$OUT" ;;
esac

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "All sign.sh tests passed."
else
  echo "$FAILURES test(s) failed."
  exit 1
fi
