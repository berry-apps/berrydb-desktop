#!/usr/bin/env bash
# Tests for scripts/check-resolved-pins.sh. Each case runs the real script in a
# throwaway git repository holding a committed Package.resolved, with a stub
# swift in front of PATH. The stub reports the Swift version FAKE_SWIFT_VERSION
# names and, for `swift package resolve`, records its arguments and writes the
# file FAKE_RESOLVED names over Package.resolved, as SwiftPM rewrites it when
# resolution changes. Nothing here resolves a real package or reaches the
# network.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/check-resolved-pins.sh"
TMP="$(cd "$(mktemp -d)" && pwd -P)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

mkdir -p "$TMP/bin" "$TMP/variants"
cat > "$TMP/bin/swift" <<'STUB'
#!/bin/bash
if [ "$1" = --version ]; then
  echo "Apple Swift version ${FAKE_SWIFT_VERSION:-6.4.4} (swiftlang-fixture)"
  echo "Target: arm64-apple-macosx15.0"
  exit 0
fi
echo "swift $* [BERRYDB_APP_STORE=${BERRYDB_APP_STORE:-}]" >> "$CALLS"
[ -n "${FAKE_RESOLVE_FAILS:-}" ] && { echo "error: fixture resolution failure" >&2; exit 1; }
[ -n "${FAKE_RESOLVED:-}" ] && cp "$FAKE_RESOLVED" Package.resolved
exit 0
STUB
chmod +x "$TMP/bin/swift"

# The committed file: four pins in the layout SwiftPM writes.
COMMITTED="$TMP/variants/committed.json"
cat > "$COMMITTED" <<'JSON'
{
  "originHash" : "1111111111111111111111111111111111111111111111111111111111111111",
  "pins" : [
    {
      "identity" : "eventsource",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/mattt/eventsource.git",
      "state" : {
        "revision" : "86b5096ac59ab46e66bd1f6377c604bc1dab0bc2",
        "version" : "1.5.1"
      }
    },
    {
      "identity" : "sparkle",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/sparkle-project/Sparkle.git",
      "state" : {
        "revision" : "bef2743ccad93e1c04e70c44cd80252d90d2637f",
        "version" : "2.11.0"
      }
    },
    {
      "identity" : "swift-configuration",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-configuration.git",
      "state" : {
        "revision" : "be76c4ad929eb6c4bcaf3351799f2adf9e6848a9",
        "version" : "1.2.0"
      }
    },
    {
      "identity" : "swift-nio",
      "kind" : "remoteSourceControl",
      "location" : "https://github.com/apple/swift-nio.git",
      "state" : {
        "revision" : "a1605a3303a28e14d822dec8aaa53da8a9490461",
        "version" : "2.101.3"
      }
    }
  ],
  "version" : 3
}
JSON

# variant <name> <python statements on d, the parsed committed file> — writes
# the variant as SwiftPM would, and prints its path.
variant() {
  python3 -I - "$COMMITTED" "$TMP/variants/$1.json" "$2" <<'PY'
import json, sys
d = json.load(open(sys.argv[1]))
pin = {p["identity"]: p for p in d["pins"]}
def added(identity, location):
    return {"identity": identity, "kind": "remoteSourceControl", "location": location,
            "state": {"revision": "0123456789abcdef0123456789abcdef01234567", "version": "1.36.2"}}
exec(sys.argv[3])
d["pins"].sort(key=lambda p: p["identity"])
with open(sys.argv[2], "w") as f:
    f.write(json.dumps(d, indent=2, separators=(",", " : ")) + "\n")
PY
  echo "$TMP/variants/$1.json"
}

# make_repo <dir> — a git repository with the real script, the committed
# Package.resolved, the repository's deploy/upstreams.json and a stub of
# scripts/check-package-artifacts.sh, which has its own tests.
make_repo() {
  mkdir -p "$1/scripts" "$1/deploy"
  cp "$ROOT/deploy/upstreams.json" "$1/deploy/"
  cat > "$1/scripts/check-package-artifacts.sh" <<'STUB'
echo "check-package-artifacts $*" >> "$CALLS"
[ -z "${FAKE_ARTIFACTS_FAIL:-}" ] || { echo "fixture: an unlisted binary" >&2; exit 1; }
STUB
  cp "$SCRIPT" "$1/scripts/check-resolved-pins.sh"
  cp "$COMMITTED" "$1/Package.resolved"
  : > "$1/calls.log"
  git -C "$1" init -q
  git -C "$1" add Package.resolved scripts
  git -C "$1" -c user.name=fixture -c user.email=fixture@example.com commit -q -m fixture
}

# run <dir> [NAME=value ...] -- [script arguments ...]; sets OUT and CODE.
run() {
  local dir="$1"; shift
  local assignments=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do assignments+=("$1"); shift; done
  shift
  set +e
  OUT="$(cd "$dir" && env -i HOME="$HOME" PATH="$TMP/bin:/usr/bin:/bin" CALLS="$dir/calls.log" \
    ${assignments[@]+"${assignments[@]}"} bash scripts/check-resolved-pins.sh "$@" 2>&1)"
  CODE=$?
  set -e
}
expect_ok() { # expect_ok <name>
  [ "$CODE" -eq 0 ] && pass "$1" || fail "$1" "exit=$CODE out: $OUT"
}
expect_refused() { # expect_refused <name> <text the failure must contain>
  if [ "$CODE" -ne 1 ]; then fail "$1" "exit=$CODE out: $OUT"
  elif [[ "$OUT" != *"$2"* ]]; then fail "$1" "exit=$CODE but the output does not name '$2': $OUT"
  else pass "$1"; fi
}
expect_file() { # expect_file <name> <dir> <expected file>
  cmp -s "$2/Package.resolved" "$3" && pass "$1" || fail "$1" "$(diff "$3" "$2/Package.resolved")"
}

echo "testing $SCRIPT"

# --- Nothing changes.
D="$TMP/same"; make_repo "$D"
run "$D" --
expect_ok "passes when resolving leaves Package.resolved as committed"
grep -qxF "swift package resolve [BERRYDB_APP_STORE=]" "$D/calls.log" \
  && pass "runs swift package resolve with no other arguments by default" \
  || fail "runs swift package resolve with no other arguments by default" "$(cat "$D/calls.log")"

# --- The App Store variant: its own scratch path, the caller's environment,
# and the Sparkle pin its manifest leaves out.
NO_SPARKLE="$(variant no-sparkle 'd["pins"].remove(pin["sparkle"]); d["originHash"] = "2" * 64')"
D="$TMP/store"; make_repo "$D"
run "$D" BERRYDB_APP_STORE=1 FAKE_RESOLVED="$NO_SPARKLE" -- --scratch-path .build-app-store --allow-removed sparkle
expect_ok "passes when the App Store manifest drops an allowed pin and its originHash"
grep -qxF "swift package resolve --scratch-path .build-app-store [BERRYDB_APP_STORE=1]" "$D/calls.log" \
  && pass "resolves in the given scratch path with the caller's environment" \
  || fail "resolves in the given scratch path with the caller's environment" "$(cat "$D/calls.log")"
[[ "$OUT" == *"allowed: sparkle"* ]] \
  && pass "names the pin it allowed to drop" || fail "names the pin it allowed to drop" "$OUT"
expect_file "leaves the file SwiftPM wrote after a pass, so the build resolves nothing new" "$D" "$NO_SPARKLE"

D="$TMP/removed"; make_repo "$D"
run "$D" FAKE_RESOLVED="$NO_SPARKLE" --
expect_refused "fails when a pin is dropped without --allow-removed" "sparkle removed"
expect_file "puts the file back after a failure" "$D" "$COMMITTED"

# --- A pin that moves.
D="$TMP/revision"; make_repo "$D"
MOVED="$(variant revision 'pin["swift-nio"]["state"]["revision"] = "f" * 40')"
run "$D" FAKE_RESOLVED="$MOVED" --
expect_refused "fails when a pinned revision changes" "swift-nio changed"
[[ "$OUT" == *"-        \"revision\" : \"a1605a3303a28e14d822dec8aaa53da8a9490461\""* && "$OUT" == *"+        \"revision\" : \"ffff"* ]] \
  && pass "prints the diff of Package.resolved" || fail "prints the diff of Package.resolved" "$OUT"
expect_file "puts the committed bytes back after a moved revision" "$D" "$COMMITTED"

D="$TMP/version"; make_repo "$D"
run "$D" FAKE_RESOLVED="$(variant version 'pin["eventsource"]["state"]["version"] = "1.5.2"')" --
expect_refused "fails when a pinned version changes" "eventsource changed"

D="$TMP/location"; make_repo "$D"
run "$D" FAKE_RESOLVED="$(variant location 'pin["eventsource"]["location"] = "https://github.com/someone-else/eventsource.git"')" --
expect_refused "fails when a pin's location changes" "someone-else"

D="$TMP/origin"; make_repo "$D"
run "$D" FAKE_RESOLVED="$(variant origin 'd["originHash"] = "3" * 64')" --
expect_refused "fails when only the originHash changes" "originHash changed"

D="$TMP/format"; make_repo "$D"
run "$D" FAKE_RESOLVED="$(variant format 'd["version"] = 2')" --
expect_refused "fails when another top-level field changes" "version changed"

# --- Toolchains older than Swift 6.2. Swift 6.1 adds async-http-client for a
# trait BerryDB does not enable, drops swift-configuration, which valkey-swift
# declares only for compilers from 6.2 on, and writes another originHash.
# Nothing else is allowed, and none of it from 6.2 on.
OLD="$(variant old 'd["pins"].append(added("async-http-client", "https://github.com/swift-server/async-http-client.git")); d["pins"].remove(pin["swift-configuration"]); d["originHash"] = "4" * 64')"
D="$TMP/old-61"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=6.1.2 FAKE_RESOLVED="$OLD" --
expect_ok "passes what Swift 6.1 changes: async-http-client added, swift-configuration dropped, another originHash"
[[ "$OUT" == *"allowed: swift-configuration left out by Swift version 6.1.2"* ]] \
  && pass "names the pin Swift 6.1 left out" || fail "names the pin Swift 6.1 left out" "$OUT"
expect_file "leaves the file Swift 6.1 wrote after a pass" "$D" "$OLD"

D="$TMP/old-62"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=6.2.4 FAKE_RESOLVED="$OLD" --
expect_refused "fails when Swift 6.2 drops swift-configuration" "swift-configuration removed"

D="$TMP/old-61-other-removed"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=6.1.2 FAKE_RESOLVED="$(variant oldremoved 'd["pins"].remove(pin["eventsource"])')" --
expect_refused "fails when Swift 6.1 drops a pin outside its list" "eventsource removed"

AHC="$(variant ahc 'd["pins"].append(added("async-http-client", "https://github.com/swift-server/async-http-client.git"))')"
D="$TMP/ahc-61"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=6.1.2 FAKE_RESOLVED="$AHC" --
expect_ok "passes when Swift 6.1 adds the trait-gated async-http-client"
[[ "$OUT" == *"allowed: async-http-client added by Swift version 6.1.2"* ]] \
  && pass "names the trait-gated pin it allowed" || fail "names the trait-gated pin it allowed" "$OUT"

D="$TMP/ahc-elsewhere"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=6.1.2 \
  FAKE_RESOLVED="$(variant ahcelsewhere 'd["pins"].append(added("async-http-client", "https://github.com/someone-else/async-http-client.git"))')" --
expect_refused "fails when Swift 6.1 adds a listed package from another address" "added from another address than https://github.com/swift-server/async-http-client.git"

D="$TMP/ahc-62"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=6.2 FAKE_RESOLVED="$AHC" --
expect_refused "fails when Swift 6.2 adds async-http-client" "async-http-client added"

D="$TMP/ahc-unknown"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=unknown FAKE_RESOLVED="$AHC" --
expect_refused "fails when the Swift version cannot be read" "async-http-client added"

D="$TMP/other-61"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=6.1.2 \
  FAKE_RESOLVED="$(variant other 'd["pins"].append(added("swift-foo", "https://github.com/apple/swift-foo.git"))')" --
expect_refused "fails when Swift 6.1 adds a package outside the trait-gated list" "swift-foo added"

D="$TMP/moved-61"; make_repo "$D"
run "$D" FAKE_SWIFT_VERSION=6.1.2 \
  FAKE_RESOLVED="$(variant moved61 'd["pins"].append(added("async-http-client", "https://github.com/swift-server/async-http-client.git")); pin["swift-nio"]["state"]["revision"] = "f" * 40')" --
expect_refused "fails when Swift 6.1 also moves a committed pin" "swift-nio changed"

# --- The baseline is the committed file, not the working copy.
D="$TMP/uncommitted"; make_repo "$D"
cp "$MOVED" "$D/Package.resolved"
run "$D" --
expect_refused "fails when the working copy pins other revisions than HEAD" "swift-nio changed"
expect_file "keeps the uncommitted working copy after a failure" "$D" "$MOVED"

D="$TMP/not-committed"; make_repo "$D"
git -C "$D" rm -q --cached Package.resolved
git -C "$D" -c user.name=fixture -c user.email=fixture@example.com commit -q -m untrack
run "$D" --
expect_refused "fails when Package.resolved is not committed" "not committed at HEAD"
[ ! -s "$D/calls.log" ] && pass "resolves nothing without a committed file" \
  || fail "resolves nothing without a committed file" "$(cat "$D/calls.log")"

# --- Resolution itself fails.
D="$TMP/resolve-fails"; make_repo "$D"
run "$D" FAKE_RESOLVE_FAILS=1 --
expect_refused "fails when swift package resolve fails" "swift package resolve failed"

# --- Usage.
# --- What the resolved packages bring.
D="$TMP/artifacts"; make_repo "$D"
run "$D" BERRYDB_APP_STORE=1 FAKE_RESOLVED="$NO_SPARKLE" -- --scratch-path .build-app-store --allow-removed sparkle
grep -qxF "check-package-artifacts --scratch-path .build-app-store" "$D/calls.log" \
  && pass "checks the packages in the scratch path it resolved" \
  || fail "checks the packages in the scratch path it resolved" "$(cat "$D/calls.log")"

D="$TMP/artifacts-fail"; make_repo "$D"
run "$D" FAKE_ARTIFACTS_FAIL=1 FAKE_SWIFT_VERSION=6.1.2 FAKE_RESOLVED="$OLD" --
expect_refused "fails when a resolved package brings something unlisted" "an unlisted binary"
expect_file "puts the file back after that failure" "$D" "$COMMITTED"

# --- BERRYDB_PACKAGE_PATH: a folder with a Package.resolved of its own. The path
# holds a space.
D="$TMP/package-path"; make_repo "$D"
mkdir "$D/a package"
cp "$COMMITTED" "$D/a package/Package.resolved"
git -C "$D" add "a package"
git -C "$D" -c user.name=fixture -c user.email=fixture@example.com commit -q -m package
cp "$MOVED" "$D/Package.resolved"
run "$D" "BERRYDB_PACKAGE_PATH=a package" --
expect_ok "compares the Package.resolved of the package path, not the root's"
grep -qxF "swift package resolve --package-path a package [BERRYDB_APP_STORE=]" "$D/calls.log" \
  && grep -qxF "check-package-artifacts --scratch-path a package/.build" "$D/calls.log" \
  && pass "resolves the package path and reads its scratch path" \
  || fail "resolves the package path and reads its scratch path" "$(cat "$D/calls.log")"
cp "$MOVED" "$D/a package/Package.resolved"
run "$D" "BERRYDB_PACKAGE_PATH=a package" --
expect_refused "fails when the package path pins other revisions than its HEAD" "swift-nio changed"

D="$TMP/build-dir"; make_repo "$D"
run "$D" BERRYDB_BUILD_DIR=scratch --
grep -qxF "swift package resolve --scratch-path scratch [BERRYDB_APP_STORE=]" "$D/calls.log" \
  && grep -qxF "check-package-artifacts --scratch-path scratch" "$D/calls.log" \
  && pass "resolves in BERRYDB_BUILD_DIR when no scratch path is given" \
  || fail "resolves in BERRYDB_BUILD_DIR when no scratch path is given" "$(cat "$D/calls.log")"

D="$TMP/usage"; make_repo "$D"
D="$TMP/forced"; make_repo "$D"
run "$D" BERRYDB_FORCE_RESOLVED=1 --
grep -q '^swift package resolve --force-resolved-versions ' "$D/calls.log" && pass "resolves with the committed pins alone for BERRYDB_FORCE_RESOLVED=1" ||
  fail "resolves with the committed pins alone for BERRYDB_FORCE_RESOLVED=1" "$(cat "$D/calls.log")"
D="$TMP/unforced"; make_repo "$D"
run "$D" BERRYDB_FORCE_RESOLVED=0 --
! grep -q force-resolved "$D/calls.log" && pass "forces nothing for BERRYDB_FORCE_RESOLVED=0" ||
  fail "forces nothing for BERRYDB_FORCE_RESOLVED=0" "$(cat "$D/calls.log")"

for args in "--frobnicate" "--scratch-path" "--allow-removed"; do
  run "$D" -- $args
  [ "$CODE" -eq 2 ] && pass "rejects '$args' as a usage error" || fail "rejects '$args' as a usage error" "exit=$CODE out: $OUT"
done

if [ "$FAILURES" -ne 0 ]; then
  echo "$FAILURES failure(s)"
  exit 1
fi
echo "all passed"
