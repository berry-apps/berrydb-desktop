#!/usr/bin/env bash
# Fails when resolving the packages would move a pin away from the committed
# Package.resolved. Run it before every `swift build` and `swift test` that
# CI or a release pipeline runs, so a build compiles only revisions a pull
# request reviewed.
#
# It runs `swift package resolve` (with --scratch-path when given, and in the
# caller's environment, so BERRYDB_APP_STORE=1 selects the App Store
# manifest), then compares the Package.resolved SwiftPM leaves with the one
# committed at HEAD:
#   - a pin whose location, revision, version or branch changed fails;
#   - a pin SwiftPM added fails, except one that old_swift_packages in
#     deploy/upstreams.json lists, from the address given there, on a
#     toolchain older than Swift 6.2;
#   - a pin SwiftPM removed fails, except one --allow-removed names, or one
#     listed in OLD_SWIFT_REMOVED on a toolchain older than Swift 6.2;
#   - a changed originHash fails unless --allow-removed applied or the
#     toolchain is older than Swift 6.2: the App Store manifest changes the
#     root dependency list the hash covers, and Swift 6.1.2 wrote a
#     different hash for the same manifest;
#   - any other change to the top-level fields fails.
# Then scripts/check-package-artifacts.sh compares the binaries and plugins the
# resolved packages bring with deploy/upstreams.json.
# Whenever the file changed it prints the diff. On failure it puts back the
# bytes the file had before the run; on success it leaves the file SwiftPM
# wrote, so the build that follows resolves nothing new.
#
# This replaces `--force-resolved-versions` on the build commands. Swift
# 6.1.2, the default toolchain of the macos-15 runner, counts a dependency a
# package declares only for an optional trait as added, so with the flag it
# stops with "an out-of-date resolved file was detected" for
# async-http-client, which eventsource (pulled in by the MCP Swift SDK)
# declares for its AsyncHTTPClient trait. BerryDB does not enable that trait,
# and Swift 6.2 and later leave the package out of Package.resolved. SwiftPM
# fixed this in https://github.com/swiftlang/swift-package-manager/pull/8852
# (in release/6.2 as #8948, first shipped in swift-6.2-RELEASE). The App
# Store workflow's build with Swift 6.2.4 (Xcode 26.3) did not fetch
# async-http-client, and Swift 6.4.4 resolves this repository with
# --force-resolved-versions and leaves Package.resolved unchanged. Return to
# --force-resolved-versions, and delete this script, once every toolchain CI
# builds with is Swift 6.2 or later.
#
# BERRYDB_PACKAGE_PATH is the root package, default this repository: the
# Package.resolved committed there is the one compared, and
# deploy/upstreams.json is read from this repository. BERRYDB_BUILD_DIR is the
# scratch path when no --scratch-path is given. Relative paths start at the
# root of this repository. BERRYDB_FORCE_RESOLVED=1 resolves with
# --force-resolved-versions, as scripts/build-products.sh then builds.
#
# Usage:  scripts/check-resolved-pins.sh [--scratch-path DIR] [--allow-removed IDENTITY]...
# Exit:   0 pins unchanged, 1 a pin changed or resolution failed, 2 usage error.
set -euo pipefail

usage() {
    echo "usage: check-resolved-pins.sh [--scratch-path DIR] [--allow-removed IDENTITY]..." >&2
    exit 2
}

SCRATCH="${BERRYDB_BUILD_DIR:-}"
ALLOW_REMOVED=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --scratch-path)
            [ "$#" -ge 2 ] && [ -n "$2" ] || usage
            SCRATCH="$2"
            shift 2
            ;;
        --allow-removed)
            [ "$#" -ge 2 ] && [ -n "$2" ] || usage
            ALLOW_REMOVED="$ALLOW_REMOVED $2"
            shift 2
            ;;
        *) echo "check-resolved-pins: unknown argument: $1" >&2; usage ;;
    esac
done

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PACKAGE="${BERRYDB_PACKAGE_PATH:-.}"
RESOLVED="Package.resolved"
RESOLVE_ARGS=()
if [ "$PACKAGE" != . ]; then
    RESOLVED="$PACKAGE/Package.resolved"
    RESOLVE_ARGS+=(--package-path "$PACKAGE")
    # Absolute, so the directory does not depend on what SwiftPM resolves a
    # relative one against.
    case "$SCRATCH" in
        ""|/*) ;;
        *) SCRATCH="$ROOT/$SCRATCH" ;;
    esac
fi
# check-package-artifacts.sh reads the scratch path SwiftPM resolves into.
ARTIFACT_ARGS=()
if [ -n "$SCRATCH" ]; then
    RESOLVE_ARGS+=(--scratch-path "$SCRATCH")
    ARTIFACT_ARGS=(--scratch-path "$SCRATCH")
elif [ "$PACKAGE" != . ]; then
    ARTIFACT_ARGS=(--scratch-path "$PACKAGE/.build")
fi
[ "${BERRYDB_FORCE_RESOLVED:-}" != 1 ] || RESOLVE_ARGS+=(--force-resolved-versions)

# What Swift 6.1.2 changes in Package.resolved for this repository, observed
# with `swift package resolve` in the swift:6.1.2 Linux image and matching
# the packages a macos-15 CI build with that toolchain checked out. No
# committed pin moved.
# Added: async-http-client and the packages only it brings in. The eventsource
# target depends on AsyncHTTPClient only under its AsyncHTTPClient trait, and
# the CI build compiled none of them. Their versions float within the ranges
# their dependents declare, because the committed file does not pin them.
# old_swift_packages in deploy/upstreams.json lists them with the address each
# may come from.
# Removed: swift-configuration, which valkey-swift 1.5.0 depends on only
# under `#if compiler(>=6.2)` in its Package.swift.
OLD_SWIFT_REMOVED="swift-configuration"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

git -C "$PACKAGE" cat-file -e HEAD:./Package.resolved 2>/dev/null \
    || { echo "check-resolved-pins: Package.resolved is not committed at HEAD" >&2; exit 1; }
git -C "$PACKAGE" show HEAD:./Package.resolved > "$TMP/committed.json"
[ -f "$RESOLVED" ] || { echo "check-resolved-pins: Package.resolved is missing" >&2; exit 1; }
cp "$RESOLVED" "$TMP/before.json"

restore() { cp "$TMP/before.json" "$RESOLVED"; }

TOOLCHAIN="$(swift --version 2>&1 | grep -oE 'Swift version [0-9]+\.[0-9]+(\.[0-9]+)?' | head -1 || true)"
echo "check-resolved-pins: ${TOOLCHAIN:-unknown Swift version}, swift package resolve ${RESOLVE_ARGS[*]+${RESOLVE_ARGS[*]}}"

if ! swift package resolve ${RESOLVE_ARGS[@]+"${RESOLVE_ARGS[@]}"}; then
    echo "check-resolved-pins: swift package resolve failed" >&2
    restore
    exit 1
fi
[ -f "$RESOLVED" ] || { echo "check-resolved-pins: swift package resolve removed Package.resolved" >&2; restore; exit 1; }

if ! cmp -s "$TMP/committed.json" "$RESOLVED"; then
    echo "check-resolved-pins: Package.resolved after resolving differs from HEAD:"
    diff -u "$TMP/committed.json" "$RESOLVED" | sed '1,2d' || true
fi

if ! python3 -I - "$TMP/committed.json" "$RESOLVED" "$TOOLCHAIN" deploy/upstreams.json "$OLD_SWIFT_REMOVED" "$ALLOW_REMOVED" <<'PY'
import json
import re
import sys

committed_path, resolved_path, toolchain, upstreams_path, old_removed, allow_removed = sys.argv[1:7]
try:
    with open(upstreams_path, encoding="utf-8") as f:
        old_added = {entry["identity"]: entry["location"] for entry in json.load(f)["old_swift_packages"]}
except (OSError, ValueError, KeyError, TypeError) as error:
    sys.exit(f"check-resolved-pins: cannot read old_swift_packages from {upstreams_path}: {error!r}")
old_removed = set(old_removed.split())
allow_removed = set(allow_removed.split())

def load(path):
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f)
        pins = {}
        for pin in data["pins"]:
            identity = pin["identity"]
            if identity in pins:
                raise ValueError(f"pin {identity} appears twice")
            pins[identity] = pin
        return data, pins
    except (OSError, ValueError, KeyError, TypeError) as error:
        sys.exit(f"check-resolved-pins: cannot read {path}: {error}")

committed, committed_pins = load(committed_path)
resolved, resolved_pins = load(resolved_path)

# Swift 6.2 is the first release with the fix; an unknown version gets no
# allowance.
match = re.search(r"Swift version (\d+)\.(\d+)", toolchain)
before_fix = bool(match) and (int(match.group(1)), int(match.group(2))) < (6, 2)

def describe(pin):
    state = pin.get("state", {})
    fields = [pin.get("location", "?"), state.get("revision", "?")]
    for key in ("version", "branch"):
        if state.get(key):
            fields.append(f"{key} {state[key]}")
    return ", ".join(fields)

problems = []
notes = []
removal_allowed = False
for identity, pin in sorted(committed_pins.items()):
    if identity not in resolved_pins:
        if identity in allow_removed:
            notes.append(f"{identity} left out by this manifest ({describe(pin)})")
            removal_allowed = True
        elif before_fix and identity in old_removed:
            notes.append(f"{identity} left out by {toolchain} ({describe(pin)})")
        else:
            problems.append(f"{identity} removed (committed: {describe(pin)})")
    elif resolved_pins[identity] != pin:
        problems.append(f"{identity} changed: committed {describe(pin)}; resolved {describe(resolved_pins[identity])}")
for identity, pin in sorted(resolved_pins.items()):
    if identity in committed_pins:
        continue
    if before_fix and identity in old_added and pin.get("location") != old_added[identity]:
        problems.append(f"{identity} added from another address than {old_added[identity]} ({describe(pin)})")
    elif before_fix and identity in old_added:
        notes.append(f"{identity} added by {toolchain} for a trait BerryDB does not enable ({describe(pin)})")
    else:
        problems.append(f"{identity} added ({describe(pin)})")

if committed.get("originHash") != resolved.get("originHash") and not (removal_allowed or before_fix):
    problems.append(f"originHash changed: committed {committed.get('originHash')}; resolved {resolved.get('originHash')}")
for key in sorted((set(committed) | set(resolved)) - {"pins", "originHash"}):
    if committed.get(key) != resolved.get(key):
        problems.append(f"{key} changed: committed {committed.get(key)!r}; resolved {resolved.get(key)!r}")

for note in notes:
    print(f"check-resolved-pins: allowed: {note}")
if problems:
    print("check-resolved-pins: resolving the packages would build other revisions than the committed Package.resolved pins:", file=sys.stderr)
    for problem in problems:
        print(f"  {problem}", file=sys.stderr)
    print("Update Package.resolved with `swift package update` and commit it, or fix Package.swift.", file=sys.stderr)
    sys.exit(1)
print(f"check-resolved-pins: OK, every committed pin resolved unchanged ({len(resolved_pins)} pins)")
PY
then
    restore
    exit 1
fi

if ! bash scripts/check-package-artifacts.sh ${ARTIFACT_ARGS[@]+"${ARTIFACT_ARGS[@]}"}; then
    restore
    exit 1
fi
