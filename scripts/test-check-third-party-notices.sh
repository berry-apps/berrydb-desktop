#!/usr/bin/env bash
# Tests for scripts/check-third-party-notices.sh. The first case runs the real
# script against this repository. The next cases run it against a throwaway
# copy of the files it reads, with one thing changed, so each failure is
# caused by that change alone. The --checkouts cases use a small repository
# written here, with package checkouts made by `git init`, because the real
# checkouts exist only after SwiftPM has resolved the packages. Nothing here
# reaches the network.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/check-third-party-notices.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# Runs the real script with the given arguments; sets OUT and CODE.
run_check() {
    set +e
    OUT="$(bash "$SCRIPT" "$@" 2>&1)"
    CODE=$?
    set -e
}

expect_pass() { # expect_pass <name> <script arguments...>
    local name="$1"
    shift
    run_check "$@"
    [ "$CODE" -eq 0 ] && pass "$name" || fail "$name" "exit=$CODE out: $OUT"
}

expect_fail() { # expect_fail <name> <text the failure must contain> <script arguments...>
    local name="$1" needle="$2"
    shift 2
    run_check "$@"
    if [ "$CODE" -eq 0 ]; then
        fail "$name" "exit=0 out: $OUT"
    elif [[ "$OUT" != *"$needle"* ]]; then
        fail "$name" "exit=$CODE but the output does not contain '$needle': $OUT"
    else
        pass "$name"
    fi
}

# A copy of every file the check reads: the pins, the notices, the licence
# texts, the pin files deploy/upstreams.json names and the C sources, scripts,
# fonts, images and prebuilt libraries under Packages. Prints the copy's root.
make_sandbox() {
    local dir="$TMP/repo" path
    rm -rf "$dir"
    mkdir -p "$dir/deploy"
    cp "$ROOT/Package.resolved" "$ROOT/THIRD-PARTY-NOTICES.md" "$dir/"
    cp "$ROOT/deploy/upstreams.json" "$dir/deploy/"
    cp -R "$ROOT/deploy/third-party-notices" "$dir/deploy/"
    while IFS= read -r path; do
        mkdir -p "$dir/$(dirname "$path")"
        cp "$ROOT/$path" "$dir/$path"
    done < <(
        python3 -I -c '
import json, sys
for entry in json.load(open(sys.argv[1]))["native"]:
    for path in entry.get("pin_files", []):
        print(path)
' "$ROOT/deploy/upstreams.json"
        cd "$ROOT" && find Packages App MCP -type f \
            \( -name '*.js' -o -name '*.mjs' -o -name '*.css' -o -name '*.wasm' -o -name '*.ttf' \
               -o -name '*.otf' -o -name '*.ttc' -o -name '*.woff' -o -name '*.woff2' \
               -o -name '*.c' -o -name '*.h' -o -name '*.cc' -o -name '*.cpp' -o -name '*.cxx' -o -name '*.hpp' \
               -o -name '*.m' -o -name '*.mm' -o -name '*.s' -o -name '*.asm' -o -name '*.a' -o -name '*.o' \
               -o -name '*.dylib' -o -name '*.so' -o -name '*.png' -o -name '*.jpg' -o -name '*.jpeg' \
               -o -name '*.gif' -o -name '*.svg' -o -name '*.pdf' -o -name '*.icns' -o -name '*.webp' \
               -o -name '*.heic' -o -name '*.tiff' \) -not -path '*/Tests/*' -not -path '*/.build/*'
    )
    echo "$dir"
}

# edit <file> <python expression over `text`>: rewrites the file with the
# expression's value, and fails the test run when the expression changes
# nothing, so a case cannot pass on an edit that no longer applies.
edit() {
    python3 -I -c '
import re, sys
path, expression = sys.argv[1], sys.argv[2]
text = open(path, encoding="utf-8").read()
changed = eval(expression)
if changed == text:
    sys.exit("edit changed nothing in " + path + ": " + expression)
open(path, "w", encoding="utf-8").write(changed)
' "$1" "$2"
}

# json_edit <file> <python statements over `data`>
json_edit() {
    python3 -I -c '
import json, sys
path, statements = sys.argv[1], sys.argv[2]
data = json.load(open(path, encoding="utf-8"))
exec(statements)
json.dump(data, open(path, "w", encoding="utf-8"), indent=2)
' "$1" "$2"
}

echo "testing $SCRIPT"

expect_pass "this repository's notices list every component at its pinned version" "$ROOT"

D="$(make_sandbox)"
expect_pass "a copy of the files the check reads passes" "$D"

# --- Swift packages -----------------------------------------------------------

D="$(make_sandbox)"
json_edit "$D/Package.resolved" '
for pin in data["pins"]:
    if pin["identity"] == "swift-nio":
        pin["state"]["version"] = "2.999.0"
'
expect_fail "a package moved to another version fails" \
    "swift-nio 2.999.0 (https://github.com/apple/swift-nio): THIRD-PARTY-NOTICES.md has no table row" "$D"
expect_fail "the failure names the line to add to the licence texts" \
    "NOTICE-SwiftPackages.txt has no line starting 'swift-nio 2.999.0 ('" "$D"

D="$(make_sandbox)"
json_edit "$D/Package.resolved" '
data["pins"].append({"identity": "swift-newcomer", "kind": "remoteSourceControl",
    "location": "https://github.com/apple/swift-newcomer.git",
    "state": {"revision": "0123456789abcdef0123456789abcdef01234567", "version": "1.0.0"}})
'
expect_fail "a package the notices do not list fails" \
    "swift-newcomer 1.0.0 (https://github.com/apple/swift-newcomer): THIRD-PARTY-NOTICES.md has no table row" "$D"

D="$(make_sandbox)"
edit "$D/THIRD-PARTY-NOTICES.md" '"\n".join(l for l in text.split("\n") if "(https://github.com/groue/GRDB.swift)" not in l)'
expect_fail "a pinned package whose row was removed fails" \
    "grdb.swift 7.11.1 (https://github.com/groue/GRDB.swift): THIRD-PARTY-NOTICES.md has no table row" "$D"

D="$(make_sandbox)"
json_edit "$D/Package.resolved" '
for pin in data["pins"]:
    if pin["identity"] == "swift-nio-ssh":
        pin["location"] = "https://github.com/someone-else/swift-nio-ssh.git"
'
expect_fail "a package taken from another repository fails" \
    "(https://github.com/someone-else/swift-nio-ssh): THIRD-PARTY-NOTICES.md has no table row" "$D"

D="$(make_sandbox)"
json_edit "$D/Package.resolved" '
for pin in data["pins"]:
    if pin["identity"] == "swift-nio-ssh":
        pin["state"]["revision"] = "ffffffffffffffffffffffffffffffffffffffff"
'
expect_fail "a fork moved to another commit fails" \
    "swift-nio-ssh ffffffffffffffffffffffffffffffffffffffff (https://github.com/quangtaned/swift-nio-ssh): THIRD-PARTY-NOTICES.md has no table row" "$D"

D="$(make_sandbox)"
edit "$D/THIRD-PARTY-NOTICES.md" 'text.replace("(https://github.com/apple/swift-nio-ssh)", "(https://example.com/upstream)")'
expect_fail "a fork's row that does not link its upstream fails" \
    "does not link the upstream https://github.com/apple/swift-nio-ssh" "$D"

D="$(make_sandbox)"
edit "$D/deploy/third-party-notices/NOTICE-SwiftPackages.txt" 'text.replace("\nvalkey-swift 1.4.0 (", "\nvalkey-swift 1.3.0 (")'
expect_fail "a package missing from the licence texts fails" \
    "NOTICE-SwiftPackages.txt has no line starting 'valkey-swift 1.4.0 ('" "$D"

# The texts also name a package's version where they say which package
# carries code from another project. A line left at the earlier version fails,
# so the list of that code is read again when the package moves.
D="$(make_sandbox)"
edit "$D/deploy/third-party-notices/NOTICE-SwiftPackages.txt" 're.sub(r"in swift-nio [0-9.]+ as Sources/CNIOLLHTTP", "in swift-nio 2.100.0 as Sources/CNIOLLHTTP", text)'
expect_fail "a line that names a package at another version fails" \
    "NOTICE-SwiftPackages.txt names swift-nio 2.100.0 on line" "$D"

# A version is compared as a whole table cell, so 2.11.0 does not pass for
# 2.11.
D="$(make_sandbox)"
json_edit "$D/Package.resolved" '
for pin in data["pins"]:
    if pin["identity"] == "sparkle":
        pin["state"]["version"] = "2.11"
'
expect_fail "a version that is the start of the listed one fails" \
    "sparkle 2.11 (https://github.com/sparkle-project/Sparkle): THIRD-PARTY-NOTICES.md has no table row" "$D"

# --- Libraries, tools and vendored files --------------------------------------

D="$(make_sandbox)"
echo "4.2.0" > "$D/deploy/openssl-version.txt"
expect_fail "an embedded library moved to another release fails" \
    "'OpenSSL (libssl, libcrypto)': the Version line of its section does not name 4.2.0 (deploy/openssl-version.txt)" "$D"

D="$(make_sandbox)"
edit "$D/deploy/postgresql-version.txt" 'text.replace("\n19.0 ", "\n19.1 ")'
expect_fail "the PostgreSQL tools moved to another release fail" \
    "'PostgreSQL client tools (libpq, psql, pg_restore)': the Version line of its section does not name 19.1" "$D"

D="$(make_sandbox)"
edit "$D/Packages/BerryUI/Sources/Resources/mermaid-version.txt" 'text.replace("\nversion 11.17.2\n", "\nversion 11.18.0\n")'
expect_fail "another Mermaid release fails" \
    "'Mermaid': the Version line of its section does not name 11.18.0" "$D"

D="$(make_sandbox)"
edit "$D/Packages/BerryTunnel/Sources/CBcryptPBKDF/README.md" 'text.replace("Tag: `V_10_6_P2`", "Tag: `V_10_7_P1`")'
expect_fail "OpenSSH files from another tag fail" \
    "'OpenSSH bcrypt_pbkdf and Blowfish': the Version line of its section does not name V_10_7_P1" "$D"

D="$(make_sandbox)"
json_edit "$D/deploy/upstreams.json" '
for entry in data["native"]:
    if entry["name"] == "sqlite-vec":
        entry["source"] = entry["source"].replace("release v0.1.9", "release v0.2.0")
'
expect_fail "sqlite-vec from another release fails" \
    "'sqlite-vec': the Version line of its section does not name v0.2.0" "$D"

D="$(make_sandbox)"
json_edit "$D/deploy/upstreams.json" '
data["native"].append({"name": "libexample", "upstream": "https://github.com/example/libexample",
    "owner": "example", "source": "Homebrew formula libexample.", "pin": "deploy/libexample-version.txt",
    "pin_files": ["deploy/libexample-version.txt"]})
'
echo "1.0.0" > "$D/deploy/libexample-version.txt"
expect_fail "a library the notices do not list fails" \
    "'libexample': THIRD-PARTY-NOTICES.md has no section headed 'libexample'" "$D"

D="$(make_sandbox)"
json_edit "$D/deploy/upstreams.json" '
data["native"].append({"name": "libunversioned", "upstream": "https://github.com/example/libunversioned",
    "owner": "example", "source": "Copied by hand.", "pin": "None."})
'
printf '\n### 99. libunversioned\n- **Version:** 1.0.0\n' >> "$D/THIRD-PARTY-NOTICES.md"
expect_fail "an input whose version the check cannot read fails" \
    "'libunversioned': no pin file named *-version.txt" "$D"

D="$(make_sandbox)"
edit "$D/THIRD-PARTY-NOTICES.md" 'text.replace("LZ4 (liblz4)\n", "LZ4\n")'
expect_fail "a section under another heading than the recorded name fails" \
    "'LZ4 (liblz4)': THIRD-PARTY-NOTICES.md has no section headed 'LZ4 (liblz4)'" "$D"

# --- Licence texts ------------------------------------------------------------

D="$(make_sandbox)"
echo "A licence nobody links." > "$D/deploy/third-party-notices/LICENSE-orphan.txt"
expect_fail "a licence text the notices do not name fails" \
    "deploy/third-party-notices/LICENSE-orphan.txt is not named in THIRD-PARTY-NOTICES.md" "$D"

D="$(make_sandbox)"
rm "$D/deploy/third-party-notices/LICENSE-zstd.txt"
expect_fail "a licence text the notices name but the repository lacks fails" \
    "THIRD-PARTY-NOTICES.md names deploy/third-party-notices/LICENSE-zstd.txt, which does not exist" "$D"

# --- Sources and assets usually copied from another project -------------------

D="$(make_sandbox)"
mkdir -p "$D/Packages/BerryUI/Sources/Resources/Fonts"
: > "$D/Packages/BerryUI/Sources/Resources/Fonts/Example-Regular.ttf"
expect_fail "a font nothing records fails" \
    "Packages/BerryUI/Sources/Resources/Fonts/Example-Regular.ttf" "$D"

D="$(make_sandbox)"
: > "$D/Packages/BerryUI/Sources/Resources/chart.min.js"
expect_fail "a script nothing records fails" \
    "Packages/BerryUI/Sources/Resources/chart.min.js" "$D"

D="$(make_sandbox)"
mkdir -p "$D/Packages/BerryUI/Tests/Fixtures"
: > "$D/Packages/BerryUI/Tests/Fixtures/fixture.js"
expect_pass "a script under Tests, which no bundle carries, passes" "$D"

# C sources are how sqlite-vec and the OpenSSH files came into the app, so a
# new C target is held to the same rule as a script.
D="$(make_sandbox)"
mkdir -p "$D/Packages/BerryStore/Sources/CExample/include"
: > "$D/Packages/BerryStore/Sources/CExample/example.c"
expect_fail "a C source nothing records fails" \
    "Packages/BerryStore/Sources/CExample/example.c" "$D"

D="$(make_sandbox)"
mkdir -p "$D/Packages/BerryStore/Sources/CExample/include"
: > "$D/Packages/BerryStore/Sources/CExample/include/example.h"
expect_fail "a C header nothing records fails" \
    "Packages/BerryStore/Sources/CExample/include/example.h" "$D"

D="$(make_sandbox)"
json_edit "$D/deploy/upstreams.json" '
for entry in data["native"]:
    entry["files"] = [item for item in entry.get("files", []) if not item["path"].endswith("/sqlite-vec.c")]
'
expect_fail "a vendored C source passes only while deploy/upstreams.json records it" \
    "Packages/BerryStore/Sources/CSQLiteVec/sqlite-vec.c" "$D"

D="$(make_sandbox)"
: > "$D/Packages/BerryUI/Sources/Resources/icon-set.png"
expect_fail "an image nothing records fails" \
    "Packages/BerryUI/Sources/Resources/icon-set.png" "$D"

D="$(make_sandbox)"
mkdir -p "$D/Packages/BerryStore/Sources/CExample"
: > "$D/Packages/BerryStore/Sources/CExample/libexample.a"
expect_fail "a prebuilt library nothing records fails" \
    "Packages/BerryStore/Sources/CExample/libexample.a" "$D"

# --- Usage --------------------------------------------------------------------

run_check --no-such-option
case "$CODE:$OUT" in
    "2:"*usage:*) pass "an unknown option is refused" ;;
    *) fail "an unknown option is refused" "exit=$CODE out: $OUT" ;;
esac

run_check "$TMP/no-such-directory"
[ "$CODE" -eq 2 ] && pass "a missing repository root is refused" || fail "a missing repository root is refused" "exit=$CODE out: $OUT"

# --- --checkouts: licence and NOTICE texts against the pinned sources ----------

# fixture_git <directory> <git arguments...>: git in a fixture checkout, with
# an identity of its own and without the signing or default branch settings
# of whoever runs the tests.
fixture_git() {
    local directory="$1"
    shift
    git -C "$directory" -c user.name=fixture -c user.email=fixture@example.com \
        -c commit.gpgsign=false -c init.defaultBranch=main "$@"
}

# commit_checkout <directory>: commits everything in it and prints the commit.
commit_checkout() {
    fixture_git "$1" init --quiet
    fixture_git "$1" add -A
    fixture_git "$1" commit --quiet -m fixture
    fixture_git "$1" rev-parse HEAD
}

# A repository with two packages, one of them a fork pinned by commit, and
# their checkouts: alpha has a LICENSE, a NOTICE.txt, a licence nested in its
# sources and a vendored BoringSSL; beta has only a LICENSE.txt. Prints the
# repository root; the checkouts are in <root>/checkouts.
make_checkout_sandbox() {
    local dir="$TMP/small" alpha beta alpha_revision beta_revision
    rm -rf "$dir"
    alpha="$dir/checkouts/Alpha.swift"
    beta="$dir/checkouts/beta"
    mkdir -p "$dir/deploy/third-party-notices" "$alpha/Sources/CVendored" "$alpha/Sources/CBoringSSL" "$alpha/Tests" "$beta"
    printf 'Alpha license.\n\nSecond paragraph.  \n' > "$alpha/LICENSE"
    printf 'Alpha notice.\n' > "$alpha/NOTICE.txt"
    printf 'Vendored license.\n' > "$alpha/Sources/CVendored/LICENSE"
    printf 'Test fixture license.\n' > "$alpha/Tests/LICENSE"
    echo "This directory is derived from BoringSSL cloned from https://boringssl.googlesource.com/boringssl at revision aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
        > "$alpha/Sources/CBoringSSL/hash.txt"
    printf 'Beta license.\n' > "$beta/LICENSE.txt"
    alpha_revision="$(commit_checkout "$alpha")"
    beta_revision="$(commit_checkout "$beta")"
    cat > "$dir/Package.resolved" <<JSON
{"pins": [
  {"identity": "alpha.swift", "kind": "remoteSourceControl", "location": "https://github.com/example/Alpha.swift.git",
   "state": {"revision": "$alpha_revision", "version": "1.2.3"}},
  {"identity": "beta", "kind": "remoteSourceControl", "location": "https://github.com/owner/beta.git",
   "state": {"revision": "$beta_revision"}}
], "version": 3}
JSON
    cat > "$dir/deploy/upstreams.json" <<JSON
{"schema": 1, "swift_packages": [
  {"identity": "alpha.swift", "location": "https://github.com/example/Alpha.swift.git", "upstream": "https://github.com/example/Alpha.swift"},
  {"identity": "beta", "location": "https://github.com/owner/beta.git", "upstream": "https://github.com/upstream/beta"}
], "native": []}
JSON
    cat > "$dir/THIRD-PARTY-NOTICES.md" <<MD
| Package | Version | License |
| :--- | :--- | :--- |
| [Alpha](https://github.com/example/Alpha.swift) | 1.2.3 | MIT |
| [beta](https://github.com/owner/beta), a fork of [upstream/beta](https://github.com/upstream/beta) | \`$beta_revision\` | MIT |

Texts: deploy/third-party-notices/NOTICE-SwiftPackages.txt
MD
    cat > "$dir/deploy/third-party-notices/NOTICE-SwiftPackages.txt" <<TXT
alpha.swift 1.2.3 (MIT)
beta $beta_revision (MIT)
BoringSSL aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa in alpha.swift

NOTICE of: alpha.swift 1.2.3 (NOTICE.txt)
Alpha notice.

Applies to: alpha.swift 1.2.3 (LICENSE)
Alpha license.

Second paragraph.

Applies to: alpha.swift 1.2.3 (Sources/CVendored/LICENSE)
Vendored license.

Applies to: beta $beta_revision (LICENSE.txt)
Beta license.
TXT
    echo "$dir"
}

D="$(make_checkout_sandbox)"
expect_pass "texts that match the checkouts pass, trailing whitespace aside" --checkouts "$D/checkouts" "$D"
expect_pass "without --checkouts the same repository passes" "$D"

D="$(make_checkout_sandbox)"
edit "$D/deploy/third-party-notices/NOTICE-SwiftPackages.txt" 'text.replace("Second paragraph.", "Another paragraph.")'
expect_fail "a license text that differs from the package's file fails" \
    "the text of Alpha.swift/LICENSE at the pinned commit is not in deploy/third-party-notices/NOTICE-SwiftPackages.txt" \
    --checkouts "$D/checkouts" "$D"

D="$(make_checkout_sandbox)"
edit "$D/deploy/third-party-notices/NOTICE-SwiftPackages.txt" 'text.replace("Alpha notice.", "")'
expect_fail "a NOTICE file that is not reproduced fails" \
    "the text of Alpha.swift/NOTICE.txt at the pinned commit is not in" --checkouts "$D/checkouts" "$D"

D="$(make_checkout_sandbox)"
edit "$D/deploy/third-party-notices/NOTICE-SwiftPackages.txt" 'text.replace("Vendored license.", "")'
expect_fail "a license nested in a package's sources that is not reproduced fails" \
    "the text of Alpha.swift/Sources/CVendored/LICENSE at the pinned commit is not in" --checkouts "$D/checkouts" "$D"

D="$(make_checkout_sandbox)"
edit "$D/deploy/third-party-notices/NOTICE-SwiftPackages.txt" 'text.replace("Applies to: alpha.swift 1.2.3 (LICENSE)", "Applies to: alpha.swift (LICENSE)")'
expect_fail "a text without a heading that names its package and file fails" \
    "has no heading that names 'alpha.swift 1.2.3 (LICENSE)'" --checkouts "$D/checkouts" "$D"

D="$(make_checkout_sandbox)"
edit "$D/deploy/third-party-notices/NOTICE-SwiftPackages.txt" 'text.replace("BoringSSL aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", "BoringSSL")'
expect_fail "a vendored BoringSSL revision the notices do not name fails" \
    "Alpha.swift/Sources/CBoringSSL/hash.txt names revision aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" --checkouts "$D/checkouts" "$D"

D="$(make_checkout_sandbox)"
echo "A later change." >> "$D/checkouts/beta/LICENSE.txt"
fixture_git "$D/checkouts/beta" commit --quiet -am later
expect_fail "a checkout at another commit than the pin fails" \
    "checkouts/beta is at" --checkouts "$D/checkouts" "$D"

D="$(make_checkout_sandbox)"
rm -rf "$D/checkouts/beta"
expect_fail "a pinned package without a checkout fails" \
    "beta: no checkout" --checkouts "$D/checkouts" "$D"

D="$(make_checkout_sandbox)"
rm -rf "$D/checkouts/beta"
expect_pass "--allow-missing accepts a pinned package without a checkout" \
    --checkouts "$D/checkouts" --allow-missing beta "$D"
expect_fail "--allow-missing names one package, not every missing one" \
    "beta: no checkout" --checkouts "$D/checkouts" --allow-missing alpha.swift "$D"

# CI compares against the committed pins while the root holds the file an
# older SwiftPM rewrote, which names packages that are not compiled.
D="$(make_checkout_sandbox)"
cp "$D/Package.resolved" "$TMP/committed.resolved"
json_edit "$D/Package.resolved" '
data["pins"].append({"identity": "not-compiled", "kind": "remoteSourceControl",
    "location": "https://github.com/example/not-compiled.git",
    "state": {"revision": "0123456789abcdef0123456789abcdef01234567", "version": "1.0.0"}})
'
expect_fail "the root's Package.resolved is read by default" "not-compiled 1.0.0" --checkouts "$D/checkouts" "$D"
expect_pass "--resolved reads the pins from another file" \
    --checkouts "$D/checkouts" --resolved "$TMP/committed.resolved" "$D"

run_check --allow-missing beta "$D"
[ "$CODE" -eq 2 ] && pass "--allow-missing without --checkouts is refused" \
    || fail "--allow-missing without --checkouts is refused" "exit=$CODE out: $OUT"

D="$(make_checkout_sandbox)"
rm "$D/checkouts/beta/LICENSE.txt"
fixture_git "$D/checkouts/beta" commit --quiet -am removed
json_edit "$D/Package.resolved" '
import subprocess
for pin in data["pins"]:
    if pin["identity"] == "beta":
        pin["state"]["revision"] = subprocess.check_output(
            ["git", "-C", sys.argv[1].rsplit("/", 1)[0] + "/checkouts/beta", "rev-parse", "HEAD"], text=True).strip()
'
run_check --checkouts "$D/checkouts" "$D"
case "$OUT" in
    *"beta: its checkout has no LICENSE, NOTICE or COPYING file"*) pass "a package whose checkout carries no license file fails" ;;
    *) fail "a package whose checkout carries no license file fails" "exit=$CODE out: $OUT" ;;
esac

run_check --checkouts
[ "$CODE" -eq 2 ] && pass "--checkouts without a directory is refused" || fail "--checkouts without a directory is refused" "exit=$CODE out: $OUT"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All check-third-party-notices tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
