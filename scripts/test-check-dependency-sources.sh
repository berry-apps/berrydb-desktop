#!/usr/bin/env bash
# Tests for scripts/check-dependency-sources.sh. The first cases run the real
# script against this repository. Every other case runs it against a throwaway
# copy of the files it reads (Package.resolved, Package.swift,
# deploy/upstreams.json, deploy/requirements.in and requirements.txt, the
# workflows, the website's pages and the vendored files), with one thing changed, so each failure is caused by that
# change alone. Nothing here reaches the network.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SCRIPT="$ROOT/scripts/check-dependency-sources.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# Runs the real script against the repository root $1; sets OUT and CODE.
run_check() {
    set +e
    OUT="$(bash "$SCRIPT" "$1" 2>&1)"
    CODE=$?
    set -e
}

expect_pass() { # expect_pass <name> <root>
    run_check "$2"
    [ "$CODE" -eq 0 ] && pass "$1" || fail "$1" "exit=$CODE out: $OUT"
}

expect_fail() { # expect_fail <name> <root> <text the failure must contain>
    run_check "$2"
    if [ "$CODE" -eq 0 ]; then
        fail "$1" "exit=0 out: $OUT"
    elif [[ "$OUT" != *"$3"* ]]; then
        fail "$1" "exit=$CODE but the output does not name '$3': $OUT"
    else
        pass "$1"
    fi
}

# A copy of every file the check reads. Vendored files come from
# deploy/upstreams.json itself, so a newly vendored file is copied too.
make_sandbox() {
    local dir="$TMP/repo" path
    rm -rf "$dir"
    mkdir -p "$dir/deploy" "$dir/.github/workflows"
    cp "$ROOT/Package.resolved" "$ROOT/Package.swift" "$dir/"
    cp "$ROOT/deploy/upstreams.json" "$ROOT/deploy/requirements.in" "$ROOT/deploy/requirements.txt" "$dir/deploy/"
    cp "$ROOT"/.github/workflows/*.yml "$dir/.github/workflows/"
    mkdir -p "$dir/webapp"
    cp "$ROOT"/webapp/*.html "$dir/webapp/"
    while IFS= read -r path; do
        mkdir -p "$dir/$(dirname "$path")"
        cp "$ROOT/$path" "$dir/$path"
    done < <(python3 -I -c '
import json, sys
data = json.load(open(sys.argv[1]))
for entry in data["native"]:
    for path in entry.get("pin_files", []):
        print(path)
    for item in entry.get("files", []):
        print(item["path"])
' "$ROOT/deploy/upstreams.json")
    echo "$dir"
}

# Edits a JSON file in place with a Python expression over `d`.
edit_json() { # edit_json <file> <python statements using d>
    python3 -I -c '
import json, sys
path, code = sys.argv[1], sys.argv[2]
d = json.load(open(path))
exec(code)
json.dump(d, open(path, "w"), indent=2)
' "$1" "$2"
}

pin() { # python expression selecting the Package.resolved pin with identity $1
    printf 'next(p for p in d["pins"] if p["identity"] == "%s")' "$1"
}
entry() { # python expression selecting the swift_packages entry with identity $1
    printf 'next(e for e in d["swift_packages"] if e["identity"] == "%s")' "$1"
}

echo "testing $SCRIPT"

# --- The repository as committed ---------------------------------------------

expect_pass "the repository's dependencies all come from allowed sources" "$ROOT"

# The only sources that are not the canonical upstream are the two SSH forks,
# each bound to its own package and carrying the condition that removes it.
EXCEPTIONS="$(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
for e in d["swift_packages"]:
    x = e.get("exception")
    if x:
        print(e["identity"], e["owner"], bool(x.get("removal_condition", "").strip()))
for section in ("github_actions", "python_packages", "native"):
    for e in d[section]:
        if e.get("exception"):
            print(section, e.get("repository") or e.get("name"))
' "$ROOT/deploy/upstreams.json")"
[ "$EXCEPTIONS" = "citadel quangtaned True
swift-nio-ssh Wellz26 True" ] \
    && pass "only quangtaned/Citadel and Wellz26/swift-nio-ssh are exceptions, each with a removal condition" \
    || fail "only quangtaned/Citadel and Wellz26/swift-nio-ssh are exceptions, each with a removal condition" "$EXCEPTIONS"

case "$OUT" in
    *citadel*quangtaned/Citadel*orlandos-nl/Citadel*) pass "the log names each temporary exception and its upstream" ;;
    *) fail "the log names each temporary exception and its upstream" "$OUT" ;;
esac

# --- Package.resolved ----------------------------------------------------------

D="$(make_sandbox)"
expect_pass "a copy of the repository passes" "$D"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin mysql-nio)['location'] = 'https://github.com/quangtaned/mysql-nio.git'"
expect_fail "a pin resolved from a fork of its upstream fails" "$D" "mysql-nio"
[[ "$OUT" == *"quangtaned/mysql-nio"* ]] \
    && pass "the failure names the fork" || fail "the failure names the fork" "$OUT"

# An exception belongs to one package: Citadel's owner is no licence for any
# other package from that owner.
D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-log)['location'] = 'https://github.com/quangtaned/swift-log.git'"
expect_fail "an exception's owner is not allowed for another package" "$D" "swift-log"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "d['pins'].append({'identity': 'left-pad', 'kind': 'remoteSourceControl', 'location': 'https://github.com/someone/left-pad.git', 'state': {'revision': '0' * 40}})"
expect_fail "a pin missing from upstreams.json fails" "$D" "left-pad"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "d['pins'] = [p for p in d['pins'] if p['identity'] != 'bigint']"
expect_fail "an upstreams.json entry no longer resolved fails" "$D" "bigint"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-nio)['location'] = 'https://gitlab.com/apple/swift-nio.git'"
expect_fail "a pin from a host other than github.com fails" "$D" "swift-nio"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-nio)['location'] = 'http://github.com/apple/swift-nio.git'"
expect_fail "a pin fetched over plain http fails" "$D" "http://github.com/apple/swift-nio.git"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-nio)['location'] = 'https://mirror@github.com/apple/swift-nio.git'"
expect_fail "a pin URL with user information fails" "$D" "mirror@github.com"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-nio)['location'] = 'git@github.com:apple/swift-nio.git'"
expect_fail "a pin with an scp-style URL fails" "$D" "git@github.com:apple/swift-nio.git"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-nio)['kind'] = 'localSourceControl'"
expect_fail "a local source-control pin fails" "$D" "localSourceControl"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-nio)['kind'] = 'registry'"
expect_fail "a registry pin fails" "$D" "registry"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "d['version'] = 1"
expect_fail "an unknown Package.resolved format fails" "$D" "version"

D="$(make_sandbox)"
printf '{ "pins": [ \n' > "$D/Package.resolved"
expect_fail "a malformed Package.resolved fails" "$D" "Package.resolved"

# GitHub owner and repository names are case-insensitive and SwiftPM accepts a
# URL with or without .git, so these name the same repository.
D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-nio)['location'] = 'https://github.com/Apple/swift-nio'"
expect_pass "owner case and a missing .git suffix name the same repository" "$D"

# --- deploy/upstreams.json -----------------------------------------------------

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "del $(entry citadel)['exception']['removal_condition']"
expect_fail "an exception without a removal condition fails" "$D" "removal_condition"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "del $(entry swift-nio-ssh)['exception']"
expect_fail "a non-canonical source without an exception fails" "$D" "swift-nio-ssh"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "$(entry swift-log)['exception'] = {'reason': 'x', 'removal_condition': 'y'}"
expect_fail "an exception on a canonical source fails" "$D" "swift-log"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "$(entry swift-log)['owner'] = 'someone'"
expect_fail "an owner that does not match the location fails" "$D" "swift-log"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['swift_packages'].append(dict($(entry swift-log)))"
expect_fail "a duplicate entry fails" "$D" "swift-log"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "del $(entry swift-log)['pin']"
expect_fail "an entry that does not say how it is pinned fails" "$D" "pin"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['schema'] = 2"
expect_fail "an unknown upstreams.json schema fails" "$D" "schema"

# --- Package.swift -------------------------------------------------------------

D="$(make_sandbox)"
printf '\nlet extra: [Package.Dependency] = [.package(path: "../Local")]\n' >> "$D/Package.swift"
expect_fail "a local path dependency in Package.swift fails" "$D" "Package.swift"

D="$(make_sandbox)"
printf '\nlet extra: [Package.Dependency] = [.package(id: "someone.thing", from: "1.0.0")]\n' >> "$D/Package.swift"
expect_fail "a registry dependency in Package.swift fails" "$D" "Package.swift"

D="$(make_sandbox)"
printf '\nlet extra: [Package.Dependency] = [\n    .package(\n        url: "https://github.com/someone/thing.git", from: "1.0.0")]\n' >> "$D/Package.swift"
expect_fail "a Package.swift URL missing from upstreams.json fails" "$D" "someone/thing"

# A binary target downloads a prebuilt archive that Package.resolved never
# records, so each one has to be listed with its URL and checksum.
BIN_URL="https://github.com/someone/thing/releases/download/1.0.0/Thing.xcframework.zip"
BIN_SUM="$(printf 'a%.0s' $(seq 64))"
bin_entry() { # python statement adding a binary_targets entry with checksum $1
    printf "d['binary_targets'].append({'name': 'Thing', 'url': '%s', 'checksum': '%s', 'upstream': 'https://github.com/someone/thing', 'owner': 'someone', 'pin': 'x'})" "$BIN_URL" "$1"
}
add_binary_target() { # add_binary_target <root> <swift expression>
    printf '\nlet extraTargets: [Target] = [\n    %s\n]\n' "$2" >> "$1/Package.swift"
}

D="$(make_sandbox)"
add_binary_target "$D" '.binaryTarget(name: "Evil", url: "https://evil.example.org/evil.zip", checksum: "00")'
expect_fail "an unlisted remote binary target fails" "$D" "evil.example.org"

D="$(make_sandbox)"
add_binary_target "$D" ".binaryTarget(
        name: \"Thing\",
        url: \"$BIN_URL\",
        checksum: \"$BIN_SUM\"
    )"
edit_json "$D/deploy/upstreams.json" "$(bin_entry "$BIN_SUM")"
expect_pass "a listed remote binary target with its checksum passes" "$D"

D="$(make_sandbox)"
add_binary_target "$D" ".binaryTarget(name: \"Thing\", url: \"$BIN_URL\", checksum: \"$BIN_SUM\")"
edit_json "$D/deploy/upstreams.json" "$(bin_entry "$(printf 'b%.0s' $(seq 64))")"
expect_fail "a listed binary target with another checksum fails" "$D" "checksum"

D="$(make_sandbox)"
add_binary_target "$D" ".binaryTarget(name: \"Thing\", url: \"https://github.com/someone/other/releases/download/1.0.0/Thing.zip\", checksum: \"$BIN_SUM\")"
edit_json "$D/deploy/upstreams.json" "$(bin_entry "$BIN_SUM")"
expect_fail "a listed binary target downloaded from another URL fails" "$D" "someone/other"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "$(bin_entry "$BIN_SUM")"
expect_fail "an upstreams.json binary target Package.swift no longer declares fails" "$D" "Thing"

D="$(make_sandbox)"
add_binary_target "$D" 'Target.binaryTarget (name: "Evil", url: "https://evil.example.org/evil.zip", checksum: "00")'
expect_fail "a binary target spelled with a space before its arguments fails" "$D" "evil.example.org"

D="$(make_sandbox)"
printf '\nlet make = Target.binaryTarget\n' >> "$D/Package.swift"
expect_fail "a binary target constructor used other than as a call fails" "$D" "binaryTarget"

D="$(make_sandbox)"
add_binary_target "$D" '.binaryTarget(name: "Evil", url: base + "/evil.zip", checksum: "00")'
expect_fail "a binary target whose URL is not a plain string fails" "$D" "binaryTarget"

D="$(make_sandbox)"
add_binary_target "$D" '.binaryTarget(name: "Local", path: "Vendor/Local.xcframework")'
expect_fail "a local binary target that is not a recorded vendored file fails" "$D" "Vendor/Local.xcframework"

D="$(make_sandbox)"
mkdir -p "$D/Vendor"
printf 'fixture archive\n' > "$D/Vendor/Local.zip"
add_binary_target "$D" '.binaryTarget(name: "Local", path: "Vendor/Local.zip")'
edit_json "$D/deploy/upstreams.json" "d['native'].append({'name': 'Local', 'upstream': 'https://github.com/someone/local', 'owner': 'someone', 'source': 'x', 'pin': 'x', 'files': [{'path': 'Vendor/Local.zip', 'sha256': '$(shasum -a 256 "$D/Vendor/Local.zip" | cut -d' ' -f1)'}]})"
expect_pass "a local binary target recorded as a vendored file passes" "$D"

D="$(make_sandbox)"
add_binary_target "$D" '.systemLibrary(name: "CThing", path: "Sources/CThing", providers: [.brew(["thing"])])'
expect_fail "a system library that names a package manager provider fails" "$D" "providers"

D="$(make_sandbox)"
printf '\nlet extra: [Package.Dependency] = [.package (path: "../Local")]\n' >> "$D/Package.swift"
expect_fail "a package dependency spelled with a space before its arguments fails" "$D" "../Local"

# `package` other than as `.package(` is allowed only as an argument label
# (`package:`) and in `let package = Package(`; any other spelling could hide
# a path or registry dependency.
D="$(make_sandbox)"
printf '\nlet extra: [Package.Dependency] = [.`package`(path: "../Local")]\n' >> "$D/Package.swift"
expect_fail "a package dependency with a backtick-quoted name fails" "$D" "package"

D="$(make_sandbox)"
printf '\nlet extra: [Package.Dependency] = [./* x */package(path: "../Local")]\n' >> "$D/Package.swift"
expect_fail "a package dependency with a comment after the dot fails" "$D" "package"

# Comments are found by lexing, as Swift does. A block comment opened on one
# line and closed after `//` on the next leaves the rest of that line as code.
D="$(make_sandbox)"
printf '\n/*\n// */ let evil = Target.binaryTarget(name: "Evil", url: "https://evil.example.org/evil.zip", checksum: "%s")\n' "$BIN_SUM" >> "$D/Package.swift"
expect_fail "a binary target after a block comment closed on a // line fails" "$D" "evil.example.org"

D="$(make_sandbox)"
printf '\n/*\n// */ let extra: [Package.Dependency] = [.package(path: "../Local")]\n' >> "$D/Package.swift"
expect_fail "a package dependency after a block comment closed on a // line fails" "$D" "../Local"

D="$(make_sandbox)"
printf '\nlet open = "/*"\nlet extra: [Package.Dependency] = [.package(path: "../Local")]\nlet close = "*/"\n' >> "$D/Package.swift"
expect_fail "comment markers inside strings do not hide the code between them" "$D" "../Local"

D="$(make_sandbox)"
printf '\n/* outer /* inner */ .package(path: "../Local") */\n' >> "$D/Package.swift"
expect_pass "a nested block comment is a comment to its outermost end" "$D"

D="$(make_sandbox)"
printf '\n/* never closed\nlet extra: [Package.Dependency] = []\n' >> "$D/Package.swift"
expect_fail "an unterminated block comment fails" "$D" "Package.swift"

# String forms the lexer does not read fail rather than risk losing track of
# where a string ends.
D="$(make_sandbox)"
printf '\nlet hidden = "\\("/*")"\n' >> "$D/Package.swift"
expect_fail "string interpolation in Package.swift fails" "$D" "interpolation"

D="$(make_sandbox)"
printf '\nlet hidden = #"/*"#\n' >> "$D/Package.swift"
expect_fail "a raw string in Package.swift fails" "$D" "raw string"

D="$(make_sandbox)"
printf '\nlet hidden = """\n/*\n"""\n' >> "$D/Package.swift"
expect_fail "a multi-line string in Package.swift fails" "$D" "multi-line string"

D="$(make_sandbox)"
printf '\nlet hidden = try? Regex(#/"/#)\n' >> "$D/Package.swift"
expect_fail "a regex literal in Package.swift fails" "$D" "Package.swift"

D="$(make_sandbox)"
printf '\nlet r = #//x/#; let extra: [Package.Dependency] = [.package(path: "../Local")]\n' >> "$D/Package.swift"
expect_fail "a regex literal that starts with a slash fails" "$D" "regex literal"

# SwiftPM reads Package@swift-<version>.swift instead of Package.swift when one
# matches the toolchain, and this check reads only Package.swift.
D="$(make_sandbox)"
cp "$D/Package.swift" "$D/Package@swift-6.0.swift"
expect_fail "a version-specific manifest fails" "$D" "Package@swift-6.0.swift"

# --- GitHub Actions ------------------------------------------------------------

D="$(make_sandbox)"
cat > "$D/.github/workflows/extra.yml" <<'YAML'
jobs:
  x:
    steps:
      - uses: actions/checkout@v7
YAML
expect_fail "an action referenced by tag fails" "$D" "actions/checkout@v7"

D="$(make_sandbox)"
cat > "$D/.github/workflows/extra.yml" <<'YAML'
jobs:
  x:
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
YAML
expect_fail "an action pinned by SHA without a version comment fails" "$D" "version comment"

D="$(make_sandbox)"
cat > "$D/.github/workflows/extra.yml" <<'YAML'
jobs:
  x:
    steps:
      - name: unlisted
        uses: "someone/setup-thing@0123456789abcdef0123456789abcdef01234567" # v1.2.3
YAML
expect_fail "an action missing from upstreams.json fails" "$D" "someone/setup-thing"

D="$(make_sandbox)"
cat > "$D/.github/workflows/extra.yml" <<'YAML'
jobs:
  x:
    steps:
      - uses: docker://alpine:3
YAML
expect_fail "a docker action fails" "$D" "docker://alpine:3"

D="$(make_sandbox)"
cat > "$D/.github/workflows/extra.yml" <<'YAML'
jobs:
  x:
    uses: ./.github/workflows/deploy-webapp.yml
  y:
    steps:
      - uses: actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830 # v4.3.0
YAML
expect_pass "a local workflow and a SHA-pinned sub-action of a listed action pass" "$D"

# A local action or reusable workflow runs the actions it uses, wherever in the
# repository it lives, so each local reference is followed and read too.
use_local() { # use_local <root> <local reference>
    printf 'jobs:\n  x:\n    steps:\n      - uses: %s\n' "$2" > "$1/.github/workflows/extra.yml"
}
add_action() { # add_action <root> <directory> <step uses value> [file name]
    mkdir -p "$1/$2"
    printf 'runs:\n  using: composite\n  steps:\n    - uses: %s\n' "$3" > "$1/$2/${4:-action.yml}"
}

D="$(make_sandbox)"
add_action "$D" tools/act evil/thing@main
use_local "$D" ./tools/act
expect_fail "an action used by a local action outside .github fails" "$D" "evil/thing@main"

D="$(make_sandbox)"
add_action "$D" tools/act evil/thing@main action.yaml
use_local "$D" ./tools/act
expect_fail "an action used by a local action.yaml fails" "$D" "evil/thing@main"

D="$(make_sandbox)"
add_action "$D" tools/act evil/thing@main
use_local "$D" '$/tools/act'
expect_fail "an action used by a local action referenced with \$/ fails" "$D" "evil/thing@main"

D="$(make_sandbox)"
add_action "$D" tools/outer ./tools/inner
add_action "$D" tools/inner evil/thing@main
use_local "$D" ./tools/outer
expect_fail "an action used by a local action another local action uses fails" "$D" "evil/thing@main"

D="$(make_sandbox)"
add_action "$D" tools/act "actions/cache/restore@0057852bfaa89a56745cba8c7296529d2fc39830 # v4.3.0"
use_local "$D" ./tools/act
expect_pass "a local action that uses a listed, pinned action passes" "$D"

D="$(make_sandbox)"
use_local "$D" ./tools/missing
expect_fail "a local action that does not exist fails" "$D" "./tools/missing"

D="$(make_sandbox)"
mkdir -p "$D/tools/docker"
printf 'FROM scratch\n' > "$D/tools/docker/Dockerfile"
use_local "$D" ./tools/docker
expect_fail "a local action directory without action.yml fails" "$D" "./tools/docker"

D="$(make_sandbox)"
use_local "$D" ./../outside
expect_fail "a local reference outside the repository fails" "$D" "./../outside"

D="$(make_sandbox)"
add_action "$TMP" outside-action evil/thing@main
ln -s "$TMP/outside-action" "$D/tools-link"
use_local "$D" ./tools-link
expect_fail "a local action linked from outside the repository fails" "$D" "./tools-link"

D="$(make_sandbox)"
mkdir -p "$D/tools"
printf 'on: workflow_call\njobs:\n  x:\n    runs-on: ubuntu-latest\n    steps:\n      - uses: evil/thing@main\n' > "$D/tools/called.yml"
printf 'jobs:\n  x:\n    uses: ./tools/called.yml\n' > "$D/.github/workflows/extra.yml"
expect_fail "an action used by a referenced workflow file fails" "$D" "evil/thing@main"

# GitHub runs every `uses` key its YAML parser sees, in any YAML form. Each
# one has to be the one-line block form the line scan reads.
expect_uses_fail() { # expect_uses_fail <name> <yaml step lines>
    local dir
    dir="$(make_sandbox)"
    printf 'jobs:\n  x:\n    steps:\n%s\n' "$2" > "$dir/.github/workflows/extra.yml"
    expect_fail "$1" "$dir" "evil/thing@main"
}
expect_uses_fail "a uses key in a flow mapping fails" '      - { name: x, uses: evil/thing@main }'
expect_uses_fail "a uses key spelled with an escape fails" '      - "u\x73es": evil/thing@main'
expect_uses_fail "a uses key written as an explicit key fails" "$(printf '      - ? uses\n        : evil/thing@main')"
expect_uses_fail "a uses key with a space before the colon fails" '      - uses : evil/thing@main'
expect_uses_fail "a uses key inside an anchored mapping fails" "$(printf '      - &step\n        uses: "evil/thing@main"\n        name: x\n      - <<: *step')"

D="$(make_sandbox)"
printf 'jobs:\n  x: [unclosed\n' > "$D/.github/workflows/extra.yml"
expect_fail "a workflow that is not valid YAML fails" "$D" "extra.yml"

D="$(make_sandbox)"
printf 'jobs:\n  x:\n    steps:\n      - run: echo\n---\njobs: {}\n' > "$D/.github/workflows/extra.yml"
expect_fail "a workflow with more than one YAML document fails" "$D" "extra.yml"

# Without Ruby the YAML cannot be read, so the check fails instead of passing.
NO_RUBY="$TMP/no-ruby"
mkdir -p "$NO_RUBY"
for tool in bash python3 dirname; do ln -sf "$(command -v "$tool")" "$NO_RUBY/$tool"; done
D="$(make_sandbox)"
set +e
OUT="$(PATH="$NO_RUBY" bash "$SCRIPT" "$D" 2>&1)"
CODE=$?
set -e
[ "$CODE" -ne 0 ] && [[ "$OUT" == *"ruby"* ]] \
    && pass "the check fails when Ruby is missing" \
    || fail "the check fails when Ruby is missing" "exit=$CODE out: $OUT"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['github_actions'].append({'repository': 'actions/setup-python', 'owner': 'actions', 'upstream': 'https://github.com/actions/setup-python', 'pin': 'x'})"
expect_fail "an upstreams.json action no workflow uses fails" "$D" "actions/setup-python"

# --- --verify-remote: each pinned SHA is the commit its tag names upstream ------

# A stub git answers `git ls-remote <url> refs/tags/<tag> refs/tags/<tag>^{}`
# from $FAKE_REFS (lines of "<url> <sha> <ref>"), as GitHub would, and logs
# each call. GitHub serves a commit from any fork under the parent's name, so
# only the tag in the upstream repository ties a SHA to that repository.
GIT_STUB="$TMP/git-stub"
mkdir -p "$GIT_STUB"
cat > "$GIT_STUB/git" <<'STUB'
#!/bin/bash
echo "git $*" >> "$GIT_CALLS"
[ -z "${FAKE_GIT_FAIL:-}" ] || { echo "fatal: unable to access" >&2; exit 128; }
[ "$1" = ls-remote ] || exit 1
url="$2"; shift 2
while read -r u sha ref; do
  [ "$u" = "$url" ] || continue
  for want in "$@"; do [ "$ref" = "$want" ] && printf '%s\t%s\n' "$sha" "$ref"; done
done < "$FAKE_REFS"
exit 0
STUB
chmod +x "$GIT_STUB/git"

CHECKOUT_SHA=3d3c42e5aac5ba805825da76410c181273ba90b1
OTHER_SHA="$(printf 'e%.0s' $(seq 40))"
TAG_OBJECT_SHA="$(printf 'f%.0s' $(seq 40))"
# The tags the repository's workflows name, each a lightweight tag on the
# pinned commit.
write_refs() { # write_refs <file> [extra lines]
    {
        echo "https://github.com/actions/checkout $CHECKOUT_SHA refs/tags/v7.0.1"
        echo "https://github.com/actions/cache 0057852bfaa89a56745cba8c7296529d2fc39830 refs/tags/v4.3.0"
        echo "https://github.com/actions/upload-artifact cf430e030ddbb5b0abf93d22962f4752f3646cd9 refs/tags/v7.0.2"
    } > "$1"
}

run_remote() { # run_remote <root> <refs file> [env assignments...]; sets OUT, CODE
    local dir="$1" refs="$2"; shift 2
    : > "$TMP/git-calls"
    set +e
    OUT="$(env PATH="$GIT_STUB:$PATH" GIT_CALLS="$TMP/git-calls" FAKE_REFS="$refs" "$@" bash "$SCRIPT" --verify-remote "$dir" 2>&1)"
    CODE=$?
    set -e
}

D="$(make_sandbox)"
write_refs "$TMP/refs"
run_remote "$D" "$TMP/refs"
[ "$CODE" -eq 0 ] && pass "--verify-remote passes when each SHA is its lightweight tag's commit" \
    || fail "--verify-remote passes when each SHA is its lightweight tag's commit" "exit=$CODE out: $OUT"
[ "$(wc -l < "$TMP/git-calls" | tr -d ' ')" = 3 ] \
    && pass "--verify-remote asks once per action and tag" \
    || fail "--verify-remote asks once per action and tag" "$(cat "$TMP/git-calls")"
grep -qxF 'git ls-remote https://github.com/actions/checkout refs/tags/v7.0.1 refs/tags/v7.0.1^{}' "$TMP/git-calls" \
    && pass "--verify-remote asks the listed upstream for the tag and its peeled commit" \
    || fail "--verify-remote asks the listed upstream for the tag and its peeled commit" "$(cat "$TMP/git-calls")"

# An annotated tag: the tag ref names the tag object, ^{} the commit.
D="$(make_sandbox)"
write_refs "$TMP/refs"
sed -i '' "s#^https://github.com/actions/checkout .*#https://github.com/actions/checkout $TAG_OBJECT_SHA refs/tags/v7.0.1#" "$TMP/refs"
echo "https://github.com/actions/checkout $CHECKOUT_SHA refs/tags/v7.0.1^{}" >> "$TMP/refs"
run_remote "$D" "$TMP/refs"
[ "$CODE" -eq 0 ] && pass "--verify-remote passes when the SHA is an annotated tag's commit" \
    || fail "--verify-remote passes when the SHA is an annotated tag's commit" "exit=$CODE out: $OUT"

D="$(make_sandbox)"
write_refs "$TMP/refs"
sed -i '' "s#^https://github.com/actions/checkout .*#https://github.com/actions/checkout $OTHER_SHA refs/tags/v7.0.1#" "$TMP/refs"
run_remote "$D" "$TMP/refs"
expect_fail_out() { # expect_fail_out <name> <text>
    if [ "$CODE" -eq 0 ]; then fail "$1" "exit=0 out: $OUT"
    elif [[ "$OUT" != *"$2"* ]]; then fail "$1" "exit=$CODE but the output does not name '$2': $OUT"
    else pass "$1"; fi
}
expect_fail_out "--verify-remote fails when the tag names another commit" "$OTHER_SHA"

# The pinned SHA is the tag object, not the commit the tag names.
D="$(make_sandbox)"
write_refs "$TMP/refs"
echo "https://github.com/actions/checkout $OTHER_SHA refs/tags/v7.0.1^{}" >> "$TMP/refs"
run_remote "$D" "$TMP/refs"
expect_fail_out "--verify-remote compares with the peeled commit of an annotated tag" "$OTHER_SHA"

D="$(make_sandbox)"
write_refs "$TMP/refs"
sed -i '' '/actions\/checkout/d' "$TMP/refs"
run_remote "$D" "$TMP/refs"
expect_fail_out "--verify-remote fails when the upstream has no such tag" "no tag v7.0.1"

D="$(make_sandbox)"
write_refs "$TMP/refs"
run_remote "$D" "$TMP/refs" FAKE_GIT_FAIL=1
expect_fail_out "--verify-remote fails when the upstream cannot be reached" "cannot list"

D="$(make_sandbox)"
cat > "$D/.github/workflows/extra.yml" <<'YAML'
jobs:
  x:
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1;rm
YAML
write_refs "$TMP/refs"
run_remote "$D" "$TMP/refs"
expect_fail_out "--verify-remote refuses a version comment that is not a plain tag name" "v7.0.1;rm"

D="$(make_sandbox)"
: > "$TMP/git-calls"
set +e
OUT="$(env PATH="$GIT_STUB:$PATH" GIT_CALLS="$TMP/git-calls" FAKE_REFS="$TMP/refs" bash "$SCRIPT" "$D" 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 0 ] && [ ! -s "$TMP/git-calls" ] \
    && pass "without --verify-remote the check runs no git command" \
    || fail "without --verify-remote the check runs no git command" "exit=$CODE calls: $(cat "$TMP/git-calls")"

set +e
OUT="$(bash "$SCRIPT" --no-such-option "$D" 2>&1)"
CODE=$?
set -e
[ "$CODE" -eq 2 ] && pass "an unknown option is a usage error" || fail "an unknown option is a usage error" "exit=$CODE out: $OUT"

# --- deploy/requirements.in and the hash-locked deploy/requirements.txt -------

D="$(make_sandbox)"
printf 'requests>=2\n' >> "$D/deploy/requirements.in"
expect_fail "a Python requirement missing from upstreams.json fails" "$D" "requests"

D="$(make_sandbox)"
printf '%s\n' '--extra-index-url https://pypi.example.org/simple' >> "$D/deploy/requirements.in"
expect_fail "an extra package index fails" "$D" "extra-index-url"

D="$(make_sandbox)"
printf 'boto3 @ git+https://github.com/someone/boto3.git\n' > "$D/deploy/requirements.in"
expect_fail "a requirement fetched from a repository URL fails" "$D" "git+https"

D="$(make_sandbox)"
printf '# no requirements\n' > "$D/deploy/requirements.in"
expect_fail "a locked package nothing requires any more fails" "$D" "boto3"

HASH="$(printf 'c%.0s' $(seq 64))"
D="$(make_sandbox)"
printf 'requests==2.32.0 \\\n    --hash=sha256:%s\n' "$HASH" >> "$D/deploy/requirements.txt"
expect_fail "a locked package missing from upstreams.json fails" "$D" "requests"

D="$(make_sandbox)"
python3 -I -c '
import re, sys
path = sys.argv[1]
text = open(path).read()
text = re.sub(r"(urllib3==\S+) \\\n(\s+--hash=sha256:[0-9a-f]{64}( \\\n)?)+", r"\1\n", text)
open(path, "w").write(text)
' "$D/deploy/requirements.txt"
expect_fail "a locked package without a hash fails" "$D" "urllib3"

D="$(make_sandbox)"
sed -i '' 's/^urllib3==/urllib3>=/' "$D/deploy/requirements.txt"
expect_fail "a locked package without an exact version fails" "$D" "urllib3"

D="$(make_sandbox)"
printf '%s\n' '--index-url https://pypi.example.org/simple' >> "$D/deploy/requirements.txt"
expect_fail "a package index option in the lock fails" "$D" "index-url"

D="$(make_sandbox)"
sed -i '' 's/^\(urllib3==.*\)$/\1\
    --config-settings=x=y \\/' "$D/deploy/requirements.txt"
expect_fail "an option other than --hash on a locked package's continuation line fails" "$D" "--config-settings=x=y"

D="$(make_sandbox)"
printf 'thing @ https://example.org/thing.whl \\\n    --hash=sha256:%s\n' "$HASH" >> "$D/deploy/requirements.txt"
expect_fail "a locked URL requirement fails" "$D" "example.org"

D="$(make_sandbox)"
printf 'boto3==1.0.0 \\\n    --hash=sha256:%s\n' "$HASH" >> "$D/deploy/requirements.txt"
expect_fail "a package locked twice fails" "$D" "boto3"

D="$(make_sandbox)"
python3 -I -c '
import re, sys
path = sys.argv[1]
text = open(path).read()
text = re.sub(r"(?m)^tzdata==\S+ \\\n(\s+--hash=\S+( \\\n)?)+(\s+# .*\n)*", "", text)
open(path, "w").write(text)
' "$D/deploy/requirements.txt"
expect_fail "an upstreams.json Python package the lock no longer holds fails" "$D" "tzdata"

D="$(make_sandbox)"
rm "$D/deploy/requirements.txt"
expect_fail "a missing lock file fails" "$D" "deploy/requirements.txt"

# --- Website pages: every external script and stylesheet ----------------------

GSAP_URL="https://cdn.jsdelivr.net/npm/gsap@3.12.5/dist/gsap.min.js"
GSAP_SRI="$(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
print(next(e["integrity"] for e in d["web"] if e["url"] == sys.argv[2]))
' "$ROOT/deploy/upstreams.json" "$GSAP_URL")"
add_page() { # add_page <root> <html for the head>
    printf '<!DOCTYPE html>\n<html><head>\n%s\n</head><body></body></html>\n' "$2" > "$1/webapp/extra.html"
}

D="$(make_sandbox)"
add_page "$D" '<script src="https://cdn.example.org/thing.js"></script>'
expect_fail "an unlisted external script fails" "$D" "cdn.example.org/thing.js"

D="$(make_sandbox)"
add_page "$D" '<script src="//cdn.example.org/thing.js"></script>'
expect_fail "an unlisted protocol-relative script fails" "$D" "//cdn.example.org/thing.js"

D="$(make_sandbox)"
add_page "$D" '<link rel="stylesheet" href="https://cdn.example.org/thing.css">'
expect_fail "an unlisted external stylesheet fails" "$D" "cdn.example.org/thing.css"

D="$(make_sandbox)"
add_page "$D" "<script src=\"$GSAP_URL\"></script>"
expect_fail "a listed script without its integrity attribute fails" "$D" "integrity"

D="$(make_sandbox)"
add_page "$D" "<script src=\"$GSAP_URL\" integrity=\"sha384-AAAA\" crossorigin=\"anonymous\"></script>"
expect_fail "a listed script with another integrity value fails" "$D" "sha384-AAAA"

D="$(make_sandbox)"
add_page "$D" "<script src=\"$GSAP_URL\" integrity=\"$GSAP_SRI\"></script>"
expect_fail "a listed script without crossorigin fails" "$D" "crossorigin"

D="$(make_sandbox)"
add_page "$D" "<script src=\"$GSAP_URL\" integrity=\"$GSAP_SRI\" crossorigin=\"anonymous\"></script>"
expect_pass "a listed script with its integrity and crossorigin passes" "$D"

D="$(make_sandbox)"
add_page "$D" '<script src="https://cdn.tailwindcss.com/3.4.17" integrity="sha384-AAAA" crossorigin="anonymous"></script>'
expect_fail "an integrity attribute on an input recorded without one fails" "$D" "cdn.tailwindcss.com"

D="$(make_sandbox)"
add_page "$D" '<base href="https://cdn.example.org/"><script src="thing.js"></script>'
expect_fail "a base URL on another host fails" "$D" "base"

D="$(make_sandbox)"
add_page "$D" '<style>@import url("https://cdn.example.org/thing.css");</style>'
expect_fail "an inline stylesheet that imports an external one fails" "$D" "cdn.example.org"

D="$(make_sandbox)"
add_page "$D" '<script type="module">import thing from "https://cdn.example.org/thing.mjs";</script>'
expect_fail "an inline module that imports an external script fails" "$D" "cdn.example.org"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "del next(e for e in d['web'] if 'tailwindcss' in e['url'])['no_integrity']['removal_condition']"
expect_fail "an input without integrity and without a removal condition fails" "$D" "removal_condition"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "del next(e for e in d['web'] if e['url'] == '$GSAP_URL')['integrity']"
expect_fail "a web entry with neither integrity nor a recorded reason fails" "$D" "integrity"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['web'].append({'name': 'Unused', 'url': 'https://cdn.example.org/unused.js', 'kind': 'script', 'version': '1', 'upstream': 'https://github.com/someone/unused', 'owner': 'someone', 'source': 'x', 'pin': 'x', 'integrity': '$GSAP_SRI'})"
expect_fail "a web entry no page loads fails" "$D" "unused.js"

D="$(make_sandbox)"
add_page "$D" '<script src="http://cdn.example.org/thing.js"></script>'
expect_fail "a script loaded over plain http fails" "$D" "http://cdn.example.org/thing.js"

D="$(make_sandbox)"
add_page "$D" "<link rel=\"stylesheet\" href=\"$GSAP_URL\" integrity=\"$GSAP_SRI\" crossorigin=\"anonymous\">"
expect_fail "a listed script loaded as a stylesheet fails" "$D" "lists it as a script"

# A browser parses URLs by the WHATWG URL Standard: a backslash counts as a
# slash in http(s) URLs, and tab and newline are removed anywhere. Only a plain
# relative path counts as local; everything else must be a listed URL.
D="$(make_sandbox)"
add_page "$D" '<script src="\\cdn.example.org/thing.js"></script>'
expect_fail "a script URL starting with two backslashes fails" "$D" 'cdn.example.org/thing.js'

D="$(make_sandbox)"
add_page "$D" '<script src="/\cdn.example.org/thing.js"></script>'
expect_fail "a script URL starting with a slash and a backslash fails" "$D" 'cdn.example.org/thing.js'

D="$(make_sandbox)"
add_page "$D" '<script src="ht&#9;tps://cdn.example.org/thing.js"></script>'
expect_fail "a script URL with a tab inside its scheme fails" "$D" 'cdn.example.org/thing.js'

D="$(make_sandbox)"
add_page "$D" '<script src="https://cdn.example.org/thing.js" src="local.js"></script>'
expect_fail "a script tag with two src attributes fails" "$D" "more than one src"

D="$(make_sandbox)"
add_page "$D" '<svg><script href="https://cdn.example.org/thing.js"></script></svg>'
expect_fail "an SVG script loaded through href fails" "$D" "cdn.example.org/thing.js"

D="$(make_sandbox)"
add_page "$D" '<svg><script xlink:href="https://cdn.example.org/thing.js"></script></svg>'
expect_fail "an SVG script loaded through xlink:href fails" "$D" "cdn.example.org/thing.js"

D="$(make_sandbox)"
add_page "$D" '<script src="public/js/site.js?v=2"></script><link rel="stylesheet" href="/public/site.css">'
expect_pass "a script and a stylesheet loaded by relative path pass" "$D"

D="$(make_sandbox)"
add_page "$D" '<style>@import url(https://cdn.example.org/thing.css);</style>'
expect_fail "an inline stylesheet that imports an unquoted external URL fails" "$D" "cdn.example.org/thing.css"

D="$(make_sandbox)"
add_page "$D" '<style>@import url(//cdn.example.org/thing.css);</style>'
expect_fail "an inline stylesheet that imports an unquoted protocol-relative URL fails" "$D" "//cdn.example.org/thing.css"

D="$(make_sandbox)"
add_page "$D" '<style>@IMPORT/* x */"https://cdn.example.org/thing.css";</style>'
expect_fail "an inline import in upper case after a comment fails" "$D" "cdn.example.org/thing.css"

D="$(make_sandbox)"
add_page "$D" '<style>.hover\:x { color: red; } @\69mport url(h\74tps://cdn.example.org/thing.css);</style>'
expect_fail "an inline import spelled with CSS escapes fails" "$D" "https://cdn.example.org/thing.css"

D="$(make_sandbox)"
add_page "$D" '<script type="module">import(`https://cdn.example.org/thing.mjs`);</script>'
expect_fail "an inline dynamic import of a template literal fails" "$D" "cdn.example.org/thing.mjs"

D="$(make_sandbox)"
add_page "$D" '<script type="module">import thing from/* x */"https://cdn.example.org/thing.mjs";</script>'
expect_fail "an inline import with a comment before its URL fails" "$D" "cdn.example.org/thing.mjs"

D="$(make_sandbox)"
add_page "$D" '<script type="importmap">{"imports": {"thing": "https://cdn.example.org/thing.mjs"}}</script>'
expect_fail "an import map fails" "$D" "import map"

D="$(make_sandbox)"
add_page "$D" '<script>// Adapted from https://example.org/snippet\nconst x = Array.from([1]);</script>'
expect_pass "a URL in a script comment and Array.from pass" "$D"

# --- Inputs outside SwiftPM ----------------------------------------------------

D="$(make_sandbox)"
printf '\n' >> "$D/Packages/BerryUI/Sources/Resources/mermaid.min.js"
expect_fail "a vendored file that differs from its recorded digest fails" "$D" "mermaid.min.js"

D="$(make_sandbox)"
rm "$D/Packages/BerryStore/Sources/CSQLiteVec/sqlite-vec.c"
expect_fail "a vendored file that is gone fails" "$D" "sqlite-vec.c"

D="$(make_sandbox)"
rm "$D/deploy/postgresql-version.txt"
expect_fail "a pin file that is gone fails" "$D" "postgresql-version.txt"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['native'].append({'name': 'nothing', 'upstream': 'https://example.org', 'owner': 'x', 'source': 'x', 'pin': 'x'})"
expect_fail "an input with no pin file or vendored file fails" "$D" "nothing"

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All check-dependency-sources tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
