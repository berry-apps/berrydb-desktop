#!/usr/bin/env bash
# Tests for scripts/check-package-artifacts.sh. The real script runs in a
# throwaway repository with the repository's deploy/upstreams.json and a
# scratch directory laid out as `swift package resolve` leaves it: a
# workspace-state.json in the form Swift 6.4 writes, and a manifest per
# checkout. Nothing here resolves a package or reaches the network.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# make_repo <name> [python statements over d, the state, and a(...)] — prints
# the path of a repository with three resolved packages and Sparkle's binary.
make_repo() {
  local dir="$TMP/$1"
  mkdir -p "$dir/scripts" "$dir/deploy"
  cp "$ROOT/scripts/check-package-artifacts.sh" "$dir/scripts/"
  cp "$ROOT/deploy/upstreams.json" "$dir/deploy/"
  python3 -I - "$dir" "${2:-}" <<'PY'
import json, os, sys
root, change = sys.argv[1:3]
listed = json.load(open(f"{root}/deploy/upstreams.json"))["package_binaries"][0]
def package(identity, subpath):
    return {"basedOn": None, "packageRef": {"identity": identity, "kind": "remoteSourceControl", "location": f"https://github.com/example/{subpath}.git", "name": subpath},
            "state": {"checkoutState": {"revision": "a" * 40, "version": "1.0.0"}, "name": "sourceControlCheckout"}, "subpath": subpath}
def a(identity, name, url, checksum, kind="remote"):
    source = {"type": kind, "url": url, "checksum": checksum} if kind == "remote" else {"type": kind}
    return {"kind": {"xcframework": {}}, "packageRef": {"identity": identity}, "path": "/x", "source": source, "targetName": name}
d = {"version": 7, "object": {"prebuilts": [], "artifacts": [a("sparkle", "Sparkle", listed["url"], listed["checksum"])],
     "dependencies": [package("sparkle", "Sparkle"), package("swift-nio", "swift-nio"), package("valkey-swift", "valkey-swift")]}}
exec(change)
base = f"{root}/.build"
for entry in d["object"]["dependencies"]:
    os.makedirs(f"{base}/checkouts/{entry['subpath']}")
    with open(f"{base}/checkouts/{entry['subpath']}/Package.swift", "w") as f:
        f.write("let package = Package(name: \"x\")\nswitch target.type {\ncase .macro, .plugin, .system, .binary:\n    ()\n}\n")
with open(f"{base}/checkouts/valkey-swift/Package.swift", "a") as f:
    f.write("plugins: [\n    .plugin(name: \"BenchmarkPlugin\", package: \"package-benchmark\")\n]\n")
json.dump(d, open(f"{base}/workspace-state.json", "w"))
PY
  echo "$dir"
}

run_check() { # run_check <repository> [arguments]; sets OUT and CODE
  local dir="$1"; shift
  set +e
  OUT="$(bash "$dir/scripts/check-package-artifacts.sh" "$@" 2>&1)"
  CODE=$?
  set -e
}
expect_ok() { [ "$CODE" -eq 0 ] && pass "$1" || fail "$1" "exit=$CODE out: $OUT"; }
expect_refused() { # expect_refused <name> <text the failure must contain>
  if [ "$CODE" -ne 1 ]; then fail "$1" "exit=$CODE out: $OUT"
  elif [[ "$OUT" != *"$2"* ]]; then fail "$1" "the output does not name '$2': $OUT"
  else pass "$1"; fi
}

D="$(make_repo listed)"
run_check "$D"
expect_ok "passes when every binary and plugin is listed"

mv "$D/.build" "$D/.build-app-store"
run_check "$D" --scratch-path .build-app-store
expect_ok "reads the scratch path it is given"
run_check "$D"
expect_refused "fails when nothing has been resolved" "workspace-state.json"

D="$(make_repo no-sparkle 'd["object"]["artifacts"] = []; del d["object"]["dependencies"][0]')"
run_check "$D"
expect_ok "passes without Sparkle, as the App Store manifest resolves"

# --- Binaries
D="$(make_repo added-binary 'd["object"]["artifacts"].append(a("swift-nio", "Fast", "https://example.org/fast.zip", "b" * 64))')"
run_check "$D"
expect_refused "fails when a package brings a binary nobody listed" "brings the binary 'Fast' (https://example.org/fast.zip)"

D="$(make_repo local-binary 'd["object"]["artifacts"].append(a("swift-nio", "Inside", None, None, "local"))')"
run_check "$D"
expect_refused "fails when a package holds a binary in its own files" "brings the binary 'Inside' (local)"

D="$(make_repo moved-binary 'd["object"]["artifacts"][0]["source"]["url"] = "https://example.org/Sparkle.zip"')"
run_check "$D"
expect_refused "fails when a listed binary comes from another address" "https://example.org/Sparkle.zip"

D="$(make_repo changed-binary 'd["object"]["artifacts"][0]["source"]["checksum"] = "c" * 64')"
run_check "$D"
expect_refused "fails when a listed binary has another checksum" "cccccccc"

D="$(make_repo absent-binary 'd["object"]["artifacts"] = []')"
run_check "$D"
expect_refused "fails when the package of a listed binary is there without it" "recorded no binary 'Sparkle'"

D="$(make_repo prebuilt 'd["object"]["prebuilts"].append({"identity": "swift-syntax"})')"
run_check "$D"
expect_refused "fails when SwiftPM fetched a prebuilt library" "swift-syntax"

# --- Plugins and macros
D="$(make_repo plugin)"
printf '.plugin(\n    name: "Generate",\n    capability: .buildTool()\n)\n' >> "$D/.build/checkouts/swift-nio/Package.swift"
run_check "$D"
expect_refused "fails when a package declares a plugin nobody listed" "names the plugin 'Generate' (Package.swift line 6)"

D="$(make_repo macro)"
printf '.macro(name: "Expand")\n' > "$D/.build/checkouts/swift-nio/Package@swift-6.1.swift"
run_check "$D"
expect_refused "reads a manifest for one Swift version too" "names the macro 'Expand' (Package@swift-6.1.swift line 1)"

D="$(make_repo unnamed)"
printf 'let name = "Generate"\n.plugin(name: name)\n' >> "$D/.build/checkouts/swift-nio/Package.swift"
run_check "$D"
expect_refused "fails when a plugin's name cannot be read" "without a plain name"

D="$(make_repo other-package)"
printf '.plugin(name: "BenchmarkPlugin", package: "package-benchmark")\n' >> "$D/.build/checkouts/swift-nio/Package.swift"
run_check "$D"
expect_refused "allows a listed plugin in its own package only" "package 'swift-nio' names the plugin 'BenchmarkPlugin'"

# --- What the script cannot read
D="$(make_repo edited 'd["object"]["dependencies"][1]["state"] = {"name": "edited", "path": "/x"}')"
run_check "$D"
expect_refused "fails for a package under edit" "package 'swift-nio' is in the state 'edited'"

# --- Path dependencies: only the repository that holds the script. SwiftPM
# records one as {"name": "fileSystem", "path": …}
# (Sources/Workspace/Workspace+State.swift at swift-6.1.2-RELEASE).
on_disk() { # on_disk <repository> <directory the swift-nio dependency is read from>
  python3 -I -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); d["object"]["dependencies"][1]["state"] = {"name": "fileSystem", "path": sys.argv[2]}; json.dump(d, open(p, "w"))' \
    "$1/.build/workspace-state.json" "$2"
}
D="$(make_repo path-self)"
on_disk "$D" "$D"
run_check "$D"
expect_ok "accepts the repository itself as a path dependency"
ln -s "$D" "$TMP/link-to-self"
on_disk "$D" "$TMP/link-to-self"
run_check "$D"
expect_ok "accepts a symlink to the repository"
run_check "$TMP/link-to-self"
expect_ok "accepts the repository when the script runs through that symlink"

mkdir -p "$TMP/elsewhere" "$D/inside"
ln -s "$TMP/elsewhere" "$D/link-out"
for directory in "$TMP/elsewhere" "$D/link-out" "$D/inside" "$TMP" "$TMP/absent" "."; do
  on_disk "$D" "$directory"
  run_check "$D"
  expect_refused "refuses the path dependency ${directory#"$TMP/"}" "package 'swift-nio' is read from the directory $directory, which is not this repository"
done

D="$(make_repo no-manifest)"
rm "$D/.build/checkouts/swift-nio/Package.swift"
run_check "$D"
expect_refused "fails when a checkout has no manifest" "package 'swift-nio' has no manifest"

D="$(make_repo version 'd["version"] = 8')"
run_check "$D"
expect_refused "fails on a state file of another version" "this script reads version 7"

D="$(make_repo empty 'd["object"]["artifacts"] = []')"
python3 -I -c 'import json, sys; p = sys.argv[1]; d = json.load(open(p)); d["object"]["dependencies"] = []; json.dump(d, open(p, "w"))' "$D/.build/workspace-state.json"
run_check "$D"
expect_refused "fails when the state file lists no package" "lists no package"

D="$(make_repo shape 'del d["object"]["artifacts"][0]["source"]')"
run_check "$D"
expect_refused "fails on fields it does not know" "does not have the expected fields"

run_check "$D" --frobnicate
[ "$CODE" -eq 2 ] && pass "rejects an unknown argument" || fail "rejects an unknown argument" "exit=$CODE out: $OUT"

if [ "$FAILURES" -ne 0 ]; then
  echo "$FAILURES failure(s)"
  exit 1
fi
echo "all passed"
