#!/usr/bin/env bash
# Tests for scripts/build-products.sh. Each case runs the real script with a
# stub swift in front of PATH that records its arguments, one call per line and
# each argument in brackets. Only the last check compiles, one small file.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/build-products.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

mkdir -p "$TMP/bin"
cat > "$TMP/bin/swift" <<'STUB'
#!/bin/bash
{ printf 'swift'; printf ' [%s]' "$@"; printf '\n'; } >> "$CALLS"
[ -z "${FAKE_BUILD_FAILS:-}" ] || exit 1
STUB
chmod +x "$TMP/bin/swift"

# run [NAME=value ...] -- [script arguments ...]; sets OUT, CODE and CALLED.
run() {
  local assignments=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do assignments+=("$1"); shift; done
  shift
  : > "$TMP/calls.log"
  set +e
  OUT="$(env -i HOME="$HOME" PATH="$TMP/bin:/usr/bin:/bin" CALLS="$TMP/calls.log" \
    ${assignments[@]+"${assignments[@]}"} sh "$SCRIPT" "$@" 2>&1)"
  CODE=$?
  set -e
  CALLED="$(cat "$TMP/calls.log")"
}

OPTIMIZER="-Xswiftc -Xllvm -Xswiftc -sil-disable-pass=compute-escape-effects"

# expect_calls <name> <config> <arguments between the configuration and
# --product, without the compiler options of a release> <app product>
expect_calls() {
  local expected arguments="$3"
  [ "$2" != release ] || arguments="$arguments [${OPTIMIZER// /] [}]"
  expected="swift [build] [-c] [$2] $arguments [--product] [$4]
swift [build] [-c] [$2] $arguments [--product] [berrydb-mcp]
swift [build] [-c] [$2] $arguments [--product] [berrydb-ssh-supervisor]"
  [ "$CODE" -eq 0 ] && [ "$CALLED" = "$expected" ] && pass "$1" || fail "$1" "exit=$CODE calls: $CALLED $OUT"
}

echo "testing $SCRIPT"

run -- release
expect_calls "builds the three products of this package by default" release "[--package-path] [.]" BerryApp

run BERRYDB_PACKAGE_PATH=.. BERRYDB_APP_PRODUCT=Other -- debug
expect_calls "builds the package and app product of the variables" debug "[--package-path] [..]" Other

run BERRYDB_BUILD_DIR=.build-app-store -- release
expect_calls "builds into the named scratch path" release "[--package-path] [.] [--scratch-path] [.build-app-store]" BerryApp

run "BERRYDB_PACKAGE_PATH=../a package" "BERRYDB_BUILD_DIR=a build" -- release
expect_calls "keeps paths with spaces whole and makes the scratch path absolute when the package path is set" \
  release "[--package-path] [../a package] [--scratch-path] [$ROOT/a build]" BerryApp

run BERRYDB_PACKAGE_PATH=.. BERRYDB_BUILD_DIR=/scratch -- release
expect_calls "passes an absolute scratch path as given" release "[--package-path] [..] [--scratch-path] [/scratch]" BerryApp

run BERRYDB_FORCE_RESOLVED=1 -- release
expect_calls "forces the resolved versions when asked to" release "[--package-path] [.] [--force-resolved-versions]" BerryApp

for value in 0 true; do
  run "BERRYDB_FORCE_RESOLVED=$value" -- release
  expect_calls "forces nothing for BERRYDB_FORCE_RESOLVED=$value" release "[--package-path] [.]" BerryApp
done

run BERRYDB_BUILD_JOBS=4 -- release
expect_calls "limits the number of build jobs when asked to" release "[--package-path] [.] [--jobs] [4]" BerryApp

for value in 0 04 -1 four "4 --verbose"; do
  run "BERRYDB_BUILD_JOBS=$value" -- release
  [ "$CODE" -eq 1 ] && [ -z "$CALLED" ] \
    && pass "refuses '$value' build jobs without calling swift" \
    || fail "refuses '$value' build jobs without calling swift" "exit=$CODE calls: $CALLED $OUT"
done

for name in 'App;true' 'App Other' '../App' 'Äpp' 'App.app'; do
  run "BERRYDB_APP_PRODUCT=$name" -- release
  [ "$CODE" -eq 1 ] && [ -z "$CALLED" ] \
    && pass "refuses the product name '$name' without calling swift" \
    || fail "refuses the product name '$name' without calling swift" "exit=$CODE calls: $CALLED $OUT"
done

for args in "" "profile" "release extra"; do
  run -- $args
  [ "$CODE" -eq 2 ] && [ -z "$CALLED" ] \
    && pass "rejects the arguments '$args' as a usage error" \
    || fail "rejects the arguments '$args' as a usage error" "exit=$CODE calls: $CALLED $OUT"
done

run FAKE_BUILD_FAILS=1 -- release
[ "$CODE" -ne 0 ] && [ "$(wc -l < "$TMP/calls.log")" -eq 1 ] \
  && pass "stops at the first build that fails" \
  || fail "stops at the first build that fails" "exit=$CODE calls: $CALLED"

# make_app.sh reads the same variables to find the products. In an empty
# directory it stops at the first one and names the path it looked at.
mkdir "$TMP/empty"
# looks_for <path> [NAME=value ...]
looks_for() {
  local path="$1"; shift
  set +e
  OUT="$(cd "$TMP/empty" && env -i PATH=/usr/bin:/bin "$@" sh "$ROOT/scripts/make_app.sh" debug 2>&1)"
  CODE=$?
  set -e
  [ "$CODE" -eq 1 ] && [[ "$OUT" == *"Not built yet: $path is missing"* ]] \
    && pass "make_app.sh looks for $path with '$*'" \
    || fail "make_app.sh looks for $path with '$*'" "exit=$CODE out: $OUT"
}
looks_for .build/debug/BerryApp
looks_for .build/debug/BerryApp BERRYDB_PACKAGE_PATH=./
looks_for ../.build/debug/Other BERRYDB_PACKAGE_PATH=.. BERRYDB_APP_PRODUCT=Other
looks_for scratch/debug/BerryApp BERRYDB_PACKAGE_PATH=.. BERRYDB_BUILD_DIR=scratch

# Every command that builds a release has the options too. A line that only asks
# for a path builds nothing, and the tests of scripts name commands they expect.
builds="$(cd "$ROOT" && grep -rnE --exclude='test-*' --exclude='*.md' \
  '(swift (build|test|run)|run-test-suite\.sh) .*(-c|--configuration)[ =]*release' Makefile scripts deploy .github \
  | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#|--show-bin-path' || true)"
missing="$(grep -vF -- "$OPTIMIZER" <<<"$builds" || true)"
[ -n "$builds" ] && [ -z "$missing" ] \
  && pass "every release build has the compiler options of a release" \
  || fail "every release build has the compiler options of a release" "$missing"
# A configuration in a variable can be release, so only the script that adds
# the options for it takes one.
others="$(cd "$ROOT" && grep -rlE --exclude='test-*' 'swift build .*(-c|--configuration)[ =]*"?\$' Makefile scripts deploy .github || true)"
[ "$others" = scripts/build-products.sh ] \
  && pass "only build-products.sh takes the configuration from a variable" \
  || fail "only build-products.sh takes the configuration from a variable" "$others"

# Code that is compiled wrongly without the options: a read after a call, reads
# in a loop, and a copy made before a call. Each goes wrong in another pass of
# the optimizer, so all three have to be right.
cat > "$TMP/change.swift" <<'SWIFT'
import Foundation

struct Holder {
    let id: UUID
    let change: () -> Void
    @inline(never) func run() { change() }
}

struct Value {
    var id: any Sendable = 0
    var count = 0
}

@inline(never) func show(_ name: String, _ numbers: Int...) { print(name, numbers) }

@inline(never) func readAfterCall() {
    var count = 0
    let holder = Holder(id: UUID(), change: { count += 1 })
    holder.run()
    show("read", count)
}

@inline(never) func readsInLoop(_ rounds: Int) {
    var count = 0
    var sum = 0
    let holder = Holder(id: UUID(), change: { count += 1 })
    for _ in 0..<rounds {
        holder.run()
        sum += count
    }
    show("loop", sum)
}

@inline(never) func copyBeforeCall() {
    var value = Value()
    let holder = Holder(id: UUID(), change: { value.count = 7 })
    let before = value
    holder.run()
    show("copy", before.count, value.count)
}

@main struct Main {
    static func main() {
        readAfterCall()
        readsInLoop(CommandLine.arguments.count + 2)
        copyBeforeCall()
    }
}
SWIFT
RIGHT="read [1]
loop [6]
copy [0, 7]"
# printed [compiler option ...]
printed() { swiftc -parse-as-library -O "$@" "$TMP/change.swift" -o "$TMP/change" 2>"$TMP/change.log" && "$TMP/change"; }
OUT="$(printed ${OPTIMIZER//-Xswiftc /})" || true
[ "$OUT" = "$RIGHT" ] \
  && pass "the options keep a value that a call has changed" \
  || fail "the options keep a value that a call has changed" "$OUT $(cat "$TMP/change.log")"
[ "$(printed)" != "$RIGHT" ] \
  || echo "note: $(swiftc --version 2>/dev/null | head -1) does not need the options for this code; check the compiler of a release before removing them"

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "All build-products.sh tests passed."
else
  echo "$FAILURES test(s) failed."
  exit 1
fi
