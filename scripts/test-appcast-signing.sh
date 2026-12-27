#!/bin/sh
# Tests for the appcast signing path: scripts/sparkle-feed-signature.swift,
# scripts/sign-appcast.sh (with `upload-release.py prepare --local` and
# `render`) and scripts/verify-live-appcast.sh.
#
# Each case runs the real scripts, copied into a throwaway repository root,
# with a throwaway Ed25519 key generated here; nothing reaches the network and
# no real Sparkle key is used. sign_update is a stand-in compiled from Swift
# below that writes exactly the format Sparkle 2.11.0 writes
# (common_cli/Signing.swift), so the cases run on a machine that has not built
# the app. When a real sign_update is available (.build after a build, or
# SPARKLE_REAL_SIGN_UPDATE), the last cases sign with it, which is what shows
# the verifier reads Sparkle's own output.
#
# Needs swift (CryptoKit) and python3. Takes about a minute: every call of the
# verifier through the scripts compiles it.
set -eu

HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# The real sign_update, for the last cases. Without it they print "skip" and
# the run still passes, which is right where nothing has been built, such as
# appcast-watch.yml's pull request job. ci.yml runs this after `swift build`
# and sets REQUIRE_REAL_SIGN_UPDATE=1, so that a binary missing from the
# expected path (the release step's SPARKLE_BIN) fails there, before a minute
# of compiling, instead of leaving those cases unrun.
REAL="${SPARKLE_REAL_SIGN_UPDATE:-$REPO/.build/artifacts/sparkle/Sparkle/bin/sign_update}"
if [ "${REQUIRE_REAL_SIGN_UPDATE:-}" = 1 ] && [ ! -x "$REAL" ]; then
  echo "FAIL - REQUIRE_REAL_SIGN_UPDATE=1 but no executable sign_update at $REAL"
  exit 1
fi

# ---- tools -------------------------------------------------------------------

cat > "$TMP/keytool.swift" <<'EOF'
// Test helper: the public key of a seed read from stdin.
import CryptoKit
import Foundation
let seed = Data(base64Encoded: readLine()!.trimmingCharacters(in: .whitespaces))!
print(try! Curve25519.Signing.PrivateKey(rawRepresentation: seed).publicKey.rawRepresentation.base64EncodedString())
EOF

# A stand-in for Sparkle's sign_update with the arguments sign-update.sh
# passes: `--ed-key-file - [-p] <file>`. For a .xml file it signs every byte
# before an existing sparkle-signatures block, without the final newline, and
# appends a new block right after </rss>, as 2.11.0 does; for anything else it
# prints the bare signature. It records
# its arguments, and STUB_EMPTY_FOR_DELTA makes it print nothing for a delta.
cat > "$TMP/fake_sign_update.swift" <<'EOF'
import CryptoKit
import Foundation
let args = Array(CommandLine.arguments.dropFirst())
let dir = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
try! args.joined(separator: " ").write(to: dir.appendingPathComponent("args"), atomically: true, encoding: .utf8)
let path = args.last!
let seedText = String(decoding: FileHandle.standardInput.readDataToEndOfFile(), as: UTF8.self)
let key = try! Curve25519.Signing.PrivateKey(rawRepresentation: Data(base64Encoded: seedText.trimmingCharacters(in: .whitespacesAndNewlines))!)
var data = try! Data(contentsOf: URL(fileURLWithPath: path))
if path.hasSuffix(".xml") {
    if let r = data.range(of: Data("<!-- sparkle-signatures:\n".utf8), options: .backwards) {
        data = data.subdata(in: data.startIndex..<r.lowerBound)
    }
    // 2.11.0 rewrites the feed through XMLDocument, which drops the final
    // newline, so its block follows </rss> on the same line.
    while data.last == UInt8(ascii: "\n") { data.removeLast() }
    let sig = try! key.signature(for: data).base64EncodedString()
    data.append(Data("<!-- sparkle-signatures:\nedSignature: \(sig)\nlength: \(data.count)\n-->\n".utf8))
    try! data.write(to: URL(fileURLWithPath: path))
    print("<!-- Updated signature inside \(URL(fileURLWithPath: path).lastPathComponent) -->")
} else if ProcessInfo.processInfo.environment["STUB_EMPTY_FOR_DELTA"] == nil {
    print(try! key.signature(for: data).base64EncodedString())
}
EOF

mkdir -p "$TMP/bin"
swiftc -O "$TMP/fake_sign_update.swift" -o "$TMP/bin/sign_update"
swiftc -O "$REPO/scripts/sparkle-feed-signature.swift" -o "$TMP/verifier"
swiftc -O "$TMP/keytool.swift" -o "$TMP/keytool"

SEED="$(head -c 32 /dev/urandom | base64)"
PUB="$(printf '%s\n' "$SEED" | "$TMP/keytool")"
OTHER_SEED="$(head -c 32 /dev/urandom | base64)"
OTHER_PUB="$(printf '%s\n' "$OTHER_SEED" | "$TMP/keytool")"

# ---- check-key ---------------------------------------------------------------

OUT="$(printf '%s\n' "$SEED" | SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" check-key 2>&1)" \
  && pass "check-key: a seed matching SU_PUBLIC_ED_KEY passes" \
  || fail "check-key: a seed matching SU_PUBLIC_ED_KEY passes" "$OUT"

set +e
OUT="$(printf '%s\n' "$SEED" | SU_PUBLIC_ED_KEY="$OTHER_PUB" "$TMP/verifier" check-key 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 1 ] \
  && pass "check-key: a seed of another key fails" \
  || fail "check-key: a seed of another key fails" "exit=$CODE out=$OUT"
case "$OUT" in
  *"$SEED"*) fail "check-key: the key is not echoed on a mismatch" "$OUT" ;;
  *) pass "check-key: the key is not echoed on a mismatch" ;;
esac

# The older 96-byte layout: 64 bytes of expanded private key, then the public key.
LEGACY="$( (head -c 64 /dev/urandom; printf '%s' "$PUB" | base64 -D) | base64)"
OUT="$(printf '%s\n' "$LEGACY" | SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" check-key 2>&1)" \
  && pass "check-key: a 96-byte legacy key carrying SU_PUBLIC_ED_KEY passes" \
  || fail "check-key: a 96-byte legacy key carrying SU_PUBLIC_ED_KEY passes" "$OUT"
set +e
printf '%s\n' "$LEGACY" | SU_PUBLIC_ED_KEY="$OTHER_PUB" "$TMP/verifier" check-key >/dev/null 2>&1
CODE=$?
set -e
[ "$CODE" -eq 1 ] \
  && pass "check-key: a 96-byte legacy key of another key fails" \
  || fail "check-key: a 96-byte legacy key of another key fails" "exit=$CODE"

set +e
OUT="$(printf 'not base64 at all %s\n' "secret-ish" | SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" check-key 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 1 ] && ! printf '%s' "$OUT" | grep -q 'secret-ish' \
  && pass "check-key: unreadable input fails without echoing it" \
  || fail "check-key: unreadable input fails without echoing it" "exit=$CODE out=$OUT"

set +e
printf '%s\n' "$SEED" | env -u SU_PUBLIC_ED_KEY "$TMP/verifier" check-key >/dev/null 2>&1
CODE=$?
set -e
[ "$CODE" -eq 1 ] \
  && pass "check-key: no SU_PUBLIC_ED_KEY fails" \
  || fail "check-key: no SU_PUBLIC_ED_KEY fails" "exit=$CODE"

# ---- a throwaway repository root --------------------------------------------

new_root() {
    ROOT="$TMP/root-$1"
    mkdir -p "$ROOT/scripts" "$ROOT/deploy" "$ROOT/dist"
    cp "$REPO/scripts/sign-appcast.sh" "$REPO/scripts/sign-update.sh" \
       "$REPO/scripts/sparkle-feed-signature.swift" "$ROOT/scripts/"
    cp "$REPO/deploy/upload-release.py" "$ROOT/deploy/"
    printf 'new dmg bytes' > "$ROOT/dist/BerryDB-1.0.6.dmg"
    cat > "$ROOT/deploy/last-release.json" <<'EOF'
{"version": "1.0.6", "build": "6", "file": "BerryDB-1.0.6.dmg", "path": "dist/BerryDB-1.0.6.dmg",
 "length": 13, "edSignature": "c2lnLWRtZy0xMDYuLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLg==", "minimumSystemVersion": "15.0",
 "pubDate": "Tue, 01 Dec 2026 00:00:00 +0000"}
EOF
    cat > "$ROOT/deploy/releases.json" <<'EOF'
[{"version": "1.0.5", "build": "5", "file": "BerryDB-1.0.5.dmg", "path": "dist/BerryDB-1.0.5.dmg",
  "length": 12, "edSignature": "c2lnLWRtZy0xMDUuLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLi4uLg==", "minimumSystemVersion": "15.0",
  "pubDate": "Mon, 30 Nov 2026 00:00:00 +0000"}]
EOF
    (cd "$ROOT" && DOWNLOAD_BASE_URL=https://dl.example.com python3 deploy/upload-release.py prepare --local >/dev/null)
    # prepare --local builds no delta; add one as a release's prepare would.
    mkdir -p "$ROOT/dist/appcast/deltas"
    printf 'delta bytes' > "$ROOT/dist/appcast/deltas/BerryDB-1.0.5-1.0.6.delta"
    python3 - "$ROOT/dist/appcast/plan.json" <<'EOF'
import json, sys
plan = json.load(open(sys.argv[1]))
plan["deltas"] = [{"deltaFrom": "1.0.5", "file": "BerryDB-1.0.5-1.0.6.delta", "length": 11}]
json.dump(plan, open(sys.argv[1], "w"))
EOF
}

# sign-appcast.sh as the release workflow's signing step runs it.
run_sign() {
    (cd "$ROOT" && CI=true SPARKLE_BIN="$1" SPARKLE_PRIVATE_ED_KEY="$2" SU_PUBLIC_ED_KEY="$PUB" \
        sh scripts/sign-appcast.sh dist/appcast) >"$TMP/sign.out" 2>&1
}

# ---- sign-appcast.sh ---------------------------------------------------------

new_root ok
if run_sign "$TMP/bin/sign_update" "$SEED"; then
  pass "sign-appcast: signs with the matching key"
else
  fail "sign-appcast: signs with the matching key" "$(cat "$TMP/sign.out")"
fi
FEED="$ROOT/dist/appcast/appcast.xml"
OUT="$(SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$FEED" dev.berrydb.app 2>&1)" \
  && pass "sign-appcast: appcast.xml verifies with SU_PUBLIC_ED_KEY" \
  || fail "sign-appcast: appcast.xml verifies with SU_PUBLIC_ED_KEY" "$OUT"
grep -q 'sparkle:deltaFrom="1.0.5"' "$FEED" 2>/dev/null \
  && pass "sign-appcast: the delta is in the signed feed" \
  || fail "sign-appcast: the delta is in the signed feed" "$(cat "$FEED" 2>/dev/null)"
DELTA_SIG="$(cut -f2 "$ROOT/dist/appcast/delta-signatures.tsv" 2>/dev/null || true)"
OUT="$(SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-file "$ROOT/dist/appcast/deltas/BerryDB-1.0.5-1.0.6.delta" "$DELTA_SIG" 2>&1)" \
  && grep -qF "sparkle:edSignature=\"$DELTA_SIG\"" "$FEED" \
  && pass "sign-appcast: the delta's signature verifies and is the one in the feed" \
  || fail "sign-appcast: the delta's signature verifies and is the one in the feed" "$OUT"
ARGS="$(cat "$TMP/bin/args")"
case " $ARGS " in
  *" -p "*) fail "sign-appcast: the feed is signed without -p" "last args: $ARGS" ;;
  *.xml*) pass "sign-appcast: the feed is signed without -p" ;;
  *) fail "sign-appcast: the feed is signed without -p" "last args: $ARGS" ;;
esac
case "$ARGS" in
  *"$SEED"*) fail "sign-appcast: the key never reaches an argument list" "$ARGS" ;;
  *) pass "sign-appcast: the key never reaches an argument list" ;;
esac
if grep -rqF "$SEED" "$ROOT" "$TMP/sign.out"; then
  fail "sign-appcast: the key is in no file and no output" "found under the sandbox"
else
  pass "sign-appcast: the key is in no file and no output"
fi
[ ! -e "$ROOT/dist/appcast/appcast.signing.xml" ] \
  && pass "sign-appcast: leaves no intermediate feed behind" \
  || fail "sign-appcast: leaves no intermediate feed behind" "appcast.signing.xml exists"

# The signing step's python3 runs with -I: a module planted beside
# upload-release.py or on PYTHONPATH is not imported in place of the standard
# library while the key is in the environment. The cases after these two go
# on with the root signed above.
SIGNED_ROOT="$ROOT"
new_root isolated
mkdir -p "$TMP/pythonpath"
for planted in "$ROOT/deploy/json.py" "$TMP/pythonpath/json.py"; do
    printf 'open(%s, "a").write("imported\\n")\n' "'$TMP/planted-imported'" > "$planted"
done
rm -f "$TMP/planted-imported"
if (cd "$ROOT" && PYTHONPATH="$TMP/pythonpath" CI=true SPARKLE_BIN="$TMP/bin/sign_update" \
        SPARKLE_PRIVATE_ED_KEY="$SEED" SU_PUBLIC_ED_KEY="$PUB" \
        sh scripts/sign-appcast.sh dist/appcast) >"$TMP/sign.out" 2>&1 \
   && [ ! -e "$TMP/planted-imported" ]; then
  pass "sign-appcast: python3 imports no module from the script's directory or PYTHONPATH"
else
  fail "sign-appcast: python3 imports no module from the script's directory or PYTHONPATH" \
       "planted module imported: $([ -e "$TMP/planted-imported" ] && echo yes || echo no); $(cat "$TMP/sign.out")"
fi
rm -rf "$TMP/pythonpath" "$TMP/planted-imported"

# make exports a PYTHON given on its command line to every recipe, and
# `make upload PYTHON=<venv>` names the boto3 venv for publish. -I does not
# take a venv's own site-packages off sys.path, so the signing script must
# not run the interpreter PYTHON names.
new_root python-variable
if (cd "$ROOT" && PYTHON=/usr/bin/false CI=true SPARKLE_BIN="$TMP/bin/sign_update" \
        SPARKLE_PRIVATE_ED_KEY="$SEED" SU_PUBLIC_ED_KEY="$PUB" \
        sh scripts/sign-appcast.sh dist/appcast) >"$TMP/sign.out" 2>&1; then
  pass "sign-appcast: ignores a PYTHON set in the environment"
else
  fail "sign-appcast: ignores a PYTHON set in the environment" "$(cat "$TMP/sign.out")"
fi
ROOT="$SIGNED_ROOT"

# Signing again (a rerun of the step) replaces the signature, not stacks it.
run_sign "$TMP/bin/sign_update" "$SEED" || true
[ "$(grep -c '<!-- sparkle-signatures:$' "$FEED")" -eq 1 ] \
  && SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$FEED" >/dev/null 2>&1 \
  && pass "sign-appcast: a rerun yields one valid signature" \
  || fail "sign-appcast: a rerun yields one valid signature" "$(tail -5 "$FEED")"

# A key that does not match SU_PUBLIC_ED_KEY: the step fails and leaves no feed.
new_root wrongkey
if run_sign "$TMP/bin/sign_update" "$OTHER_SEED"; then
  fail "sign-appcast: a key other than SU_PUBLIC_ED_KEY's fails" "it succeeded"
else
  pass "sign-appcast: a key other than SU_PUBLIC_ED_KEY's fails"
fi
[ ! -e "$ROOT/dist/appcast/appcast.xml" ] && [ ! -e "$ROOT/dist/appcast/appcast.signing.xml" ] \
  && pass "sign-appcast: a failed signature leaves no feed to publish" \
  || fail "sign-appcast: a failed signature leaves no feed to publish" "$(ls "$ROOT/dist/appcast")"

# No sign_update at the configured path: fails, no feed.
new_root notool
if run_sign "$TMP/does-not-exist" "$SEED"; then
  fail "sign-appcast: a missing sign_update fails" "it succeeded"
else
  pass "sign-appcast: a missing sign_update fails"
fi
[ ! -e "$ROOT/dist/appcast/appcast.xml" ] \
  && pass "sign-appcast: a missing sign_update leaves no feed" \
  || fail "sign-appcast: a missing sign_update leaves no feed" "appcast.xml exists"

# A feed that does not name the app would be refused by it, however it is signed.
new_root noidentifier
sed -i '' '/^    <sparkle:bundleIdentifier>/d' "$ROOT/deploy/upload-release.py"
if run_sign "$TMP/bin/sign_update" "$SEED"; then
  fail "sign-appcast: a feed that does not name the app fails" "it succeeded"
else
  grep -q 'does not name dev.berrydb.app' "$TMP/sign.out" \
    && pass "sign-appcast: a feed that does not name the app fails" \
    || fail "sign-appcast: a feed that does not name the app fails" "$(cat "$TMP/sign.out")"
fi
[ ! -e "$ROOT/dist/appcast/appcast.xml" ] \
  && pass "sign-appcast: a feed that does not name the app is not handed on" \
  || fail "sign-appcast: a feed that does not name the app is not handed on" "appcast.xml exists"

# A delta that cannot be signed fails the step instead of being dropped.
new_root nodelta
if (export STUB_EMPTY_FOR_DELTA=1; run_sign "$TMP/bin/sign_update" "$SEED"); then
  fail "sign-appcast: an unsignable delta fails the step" "it succeeded"
else
  pass "sign-appcast: an unsignable delta fails the step"
fi
[ ! -e "$ROOT/dist/appcast/appcast.xml" ] \
  && pass "sign-appcast: an unsignable delta leaves no feed" \
  || fail "sign-appcast: an unsignable delta leaves no feed" "appcast.xml exists"

# ---- verify-feed -------------------------------------------------------------

new_root verify
run_sign "$TMP/bin/sign_update" "$SEED" || true
FEED="$ROOT/dist/appcast/appcast.xml"

cp "$FEED" "$TMP/tampered.xml"
sed -i '' 's/BerryDB-1.0.6.dmg/BerryDB-evil.dmg/' "$TMP/tampered.xml"
SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$TMP/tampered.xml" >/dev/null 2>&1 \
  && fail "verify-feed: an edit after signing fails" "it verified" \
  || pass "verify-feed: an edit after signing fails"

SU_PUBLIC_ED_KEY="$OTHER_PUB" "$TMP/verifier" verify-feed "$FEED" >/dev/null 2>&1 \
  && fail "verify-feed: another public key fails" "it verified" \
  || pass "verify-feed: another public key fails"

cp "$FEED" "$TMP/appended.xml"
printf '<!-- added later -->\n' >> "$TMP/appended.xml"
SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$TMP/appended.xml" >/dev/null 2>&1 \
  && fail "verify-feed: content after the signature block fails" "it verified" \
  || pass "verify-feed: content after the signature block fails"

(cd "$ROOT" && python3 deploy/upload-release.py render "$TMP/unsigned.xml") >/dev/null
SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$TMP/unsigned.xml" >/dev/null 2>&1 \
  && fail "verify-feed: an unsigned feed fails" "it verified" \
  || pass "verify-feed: an unsigned feed fails"

OUT="$(SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed - < "$FEED" 2>&1)" \
  && pass "verify-feed: reads the feed from stdin" \
  || fail "verify-feed: reads the feed from stdin" "$OUT"

# A validly signed feed with an enclosure that has no edSignature.
cat > "$TMP/nosig.xml" <<'EOF'
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    <item><enclosure url="https://dl.example.com/a.dmg" length="1" type="application/x-apple-diskimage" sparkle:edSignature="c2ln" /></item>
    <item><enclosure url="https://dl.example.com/b.dmg" length="1" type="application/x-apple-diskimage" /></item>
  </channel>
</rss>
EOF
printf '%s\n' "$SEED" | "$TMP/bin/sign_update" --ed-key-file - "$TMP/nosig.xml" >/dev/null
set +e
OUT="$(SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$TMP/nosig.xml" 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 1 ] && printf '%s' "$OUT" | grep -q 'b.dmg' \
  && pass "verify-feed: names an enclosure without sparkle:edSignature" \
  || fail "verify-feed: names an enclosure without sparkle:edSignature" "exit=$CODE out=$OUT"

# The identifier counts only as Sparkle reads it: directly under the channel,
# in the signed part, surrounding space ignored.
identifier() { # identifier <file> <channel line> <item line>
    cat > "$1" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle">
  <channel>
    $2
    <item>$3<enclosure url="https://dl.example.com/a.dmg" length="1" type="application/x-apple-diskimage" sparkle:edSignature="c2ln" /></item>
  </channel>
</rss>
EOF
    printf '%s\n' "$SEED" | "$TMP/bin/sign_update" --ed-key-file - "$1" >/dev/null
    SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$1" dev.berrydb.app >/dev/null 2>&1
}
OWN="<sparkle:bundleIdentifier> dev.berrydb.app </sparkle:bundleIdentifier>"
OTHER_APP="<sparkle:bundleIdentifier>com.example.other</sparkle:bundleIdentifier>"
identifier "$TMP/id.xml" "$OTHER_APP$OWN" "" \
  && pass "verify-feed: a channel that names the app passes" \
  || fail "verify-feed: a channel that names the app passes" "it failed"
identifier "$TMP/id.xml" "$OTHER_APP" "" \
  && fail "verify-feed: a channel that names another app fails" "it verified" \
  || pass "verify-feed: a channel that names another app fails"
identifier "$TMP/id.xml" "" "$OWN" \
  && fail "verify-feed: an identifier inside an item does not count" "it verified" \
  || pass "verify-feed: an identifier inside an item does not count"
identifier "$TMP/id.xml" "" "" || true
SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$TMP/id.xml" >/dev/null 2>&1 \
  && pass "verify-feed: without an identifier to look for, a feed that names none passes" \
  || fail "verify-feed: without an identifier to look for, a feed that names none passes" "it failed"

# The gate publish runs, through upload-release.py's own verify_feed (the
# interpreter, stdin, the exit), not a stand-in.
gate() {
    (cd "$ROOT" && SU_PUBLIC_ED_KEY="$PUB" python3 -c '
import importlib.util, sys
spec = importlib.util.spec_from_file_location("u", "deploy/upload-release.py")
u = importlib.util.module_from_spec(spec)
spec.loader.exec_module(u)
u.verify_feed(open(sys.argv[1], "rb").read(), previous=sys.argv[2:] == ["previous"])
' "$@") >"$TMP/gate.out" 2>&1
}
gate "$FEED" \
  && pass "publish gate: verify_feed accepts the signed feed" \
  || fail "publish gate: verify_feed accepts the signed feed" "$(cat "$TMP/gate.out")"
gate "$TMP/tampered.xml" \
  && fail "publish gate: verify_feed refuses an edited feed" "it accepted it" \
  || pass "publish gate: verify_feed refuses an edited feed"
gate "$TMP/unsigned.xml" \
  && fail "publish gate: verify_feed refuses an unsigned feed" "it accepted it" \
  || pass "publish gate: verify_feed refuses an unsigned feed"
gate "$TMP/id.xml" \
  && fail "publish gate: verify_feed refuses a new feed that does not name the app" "it accepted it" \
  || pass "publish gate: verify_feed refuses a new feed that does not name the app"
gate "$TMP/id.xml" previous \
  && pass "prepare: the live feed of an earlier release need not name the app" \
  || fail "prepare: the live feed of an earlier release need not name the app" "$(cat "$TMP/gate.out")"

# The key check as the build step runs it: the script through swift, the key
# on stdin from printf.
OUT="$(cd "$REPO" && printf '%s\n' "$SEED" | SU_PUBLIC_ED_KEY="$PUB" swift scripts/sparkle-feed-signature.swift check-key 2>&1)" \
  && pass "check-key through swift, as the build step runs it" \
  || fail "check-key through swift, as the build step runs it" "$OUT"

# ---- verify-live-appcast.sh --------------------------------------------------

# curl stand-in: copies $CURL_SOURCE to the -o target and records its arguments.
mkdir -p "$TMP/curlbin"
cat > "$TMP/curlbin/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" > "$CURL_ARGS"
out=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; esac
  shift
done
[ -f "$CURL_SOURCE" ] || exit 22
cp "$CURL_SOURCE" "$out"
EOF
chmod +x "$TMP/curlbin/curl"

live() {
    CURL_SOURCE="$1" CURL_ARGS="$TMP/curl-args" PATH="$TMP/curlbin:$PATH" \
    APPCAST_FETCH_ATTEMPTS=2 APPCAST_FETCH_DELAY=0 SU_PUBLIC_ED_KEY="$PUB" \
        sh "$REPO/scripts/verify-live-appcast.sh" https://dl.example.com/appcast.xml ${2:+"$2"} >"$TMP/live.out" 2>&1
}

live "$FEED" "$FEED" \
  && pass "verify-live: the published bytes, signed, pass" \
  || fail "verify-live: the published bytes, signed, pass" "$(cat "$TMP/live.out")"
grep -q -- "--proto =https" "$TMP/curl-args" \
  && pass "verify-live: fetches over https only" \
  || fail "verify-live: fetches over https only" "$(cat "$TMP/curl-args")"
live "$FEED" \
  && pass "verify-live: without an expected file, a signed feed passes" \
  || fail "verify-live: without an expected file, a signed feed passes" "$(cat "$TMP/live.out")"
live "$TMP/nosig.xml" "$FEED" \
  && fail "verify-live: a URL still serving other bytes fails" "it passed" \
  || pass "verify-live: a URL still serving other bytes fails"
live "$TMP/unsigned.xml" \
  && fail "verify-live: an unsigned live feed fails" "it passed" \
  || pass "verify-live: an unsigned live feed fails"
live "$TMP/no-such-file" \
  && fail "verify-live: a failing fetch fails" "it passed" \
  || pass "verify-live: a failing fetch fails"

# ---- against the real sign_update --------------------------------------------

if [ -x "$REAL" ]; then
  new_root real
  if run_sign "$REAL" "$SEED"; then
    pass "real sign_update: sign-appcast signs and the verifier accepts it"
  else
    fail "real sign_update: sign-appcast signs and the verifier accepts it" "$(cat "$TMP/sign.out")"
  fi
  if [ -f "$ROOT/dist/appcast/appcast.xml" ]; then
    cp "$ROOT/dist/appcast/appcast.xml" "$TMP/real-tampered.xml"
    sed -i '' 's/1\.0\.5/1.0.4/' "$TMP/real-tampered.xml"
    SU_PUBLIC_ED_KEY="$PUB" "$TMP/verifier" verify-feed "$TMP/real-tampered.xml" >/dev/null 2>&1 \
      && fail "real sign_update: an edit after signing fails" "it verified" \
      || pass "real sign_update: an edit after signing fails"
  else
    fail "real sign_update: an edit after signing fails" "no signed feed to edit"
  fi
  new_root realwrong
  run_sign "$REAL" "$OTHER_SEED" \
    && fail "real sign_update: a key other than SU_PUBLIC_ED_KEY's fails" "it succeeded" \
    || pass "real sign_update: a key other than SU_PUBLIC_ED_KEY's fails"
else
  echo "skip - real sign_update unavailable (build first, or set SPARKLE_REAL_SIGN_UPDATE)"
fi

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "All appcast signing tests passed."
else
  echo "$FAILURES test(s) failed."
  exit 1
fi
