#!/usr/bin/env bash
# Tests for scripts/check-dependency-sources.sh. The first cases run the real
# script against this repository. Every other case runs it against a throwaway
# copy of the files it reads (Package.resolved, Package.swift,
# deploy/upstreams.json, deploy/requirements.in and requirements.txt, the
# workflows and the vendored files), with one thing changed, so each failure
# is caused by that change alone. Nothing here reaches the network.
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
    cp -R "$ROOT/.github/actions" "$dir/.github/"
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

# Makes the sandbox $1 resolve swift-numerics from a fork in the project
# owner's account, declared in Package.swift by the commit recorded in
# upstreams.json as an exception with the condition that removes it: the
# shape any exception must take.
FORK_REVISION="1111111111111111111111111111111111111111"
fork_with_exception() { # fork_with_exception <sandbox>
    edit_json "$1/Package.resolved" "p = $(pin swift-numerics); p['location'] = 'https://github.com/quangtaned/swift-numerics.git'; p['state'] = {'revision': '$FORK_REVISION'}"
    edit_json "$1/deploy/upstreams.json" "e = $(entry swift-numerics); e['location'] = 'https://github.com/quangtaned/swift-numerics.git'; e['owner'] = 'quangtaned'; e['exception'] = {'reason': 'A fix not yet released upstream.', 'tracking': 'https://github.com/apple/swift-numerics/pull/1', 'revision': '$FORK_REVISION', 'removal_condition': 'Remove when a release includes the fix.'}"
    declare_fork "$1" "revision: \"$FORK_REVISION\""
}

# Appends a declaration of the swift-numerics fork to Package.swift, with
# the requirement $2.
declare_fork() { # declare_fork <sandbox> <requirement>
    printf '\nlet forked: [Package.Dependency] = [\n    .package(url: "https://github.com/quangtaned/swift-numerics.git", %s)\n]\n' "$2" >> "$1/Package.swift"
}

# Moves the fork of the sandbox $1 to the owner $2, everywhere it is named.
move_fork_to() { # move_fork_to <sandbox> <owner>
    edit_json "$1/Package.resolved" "$(pin swift-numerics)['location'] = 'https://github.com/$2/swift-numerics.git'"
    edit_json "$1/deploy/upstreams.json" "e = $(entry swift-numerics); e['location'] = 'https://github.com/$2/swift-numerics.git'; e['owner'] = '$2'"
    sed -i.bak "s#github.com/quangtaned/swift-numerics#github.com/$2/swift-numerics#" "$1/Package.swift"
}

echo "testing $SCRIPT"

# --- The repository as committed ---------------------------------------------

expect_pass "the repository's dependencies all come from allowed sources" "$ROOT"

# Every source is its canonical upstream but two: mysql-nio and swift-nio-ssh,
# from the project owner's forks, each pinned by commit, with the condition
# that removes it.
EXCEPTIONS="$(python3 -I -c '
import json, sys
d = json.load(open(sys.argv[1]))
for e in d["swift_packages"]:
    x = e.get("exception")
    if x:
        print(e["identity"], e["owner"], x.get("revision"), bool(x.get("removal_condition", "").strip()))
for section in ("github_actions", "python_packages", "native"):
    for e in d[section]:
        if e.get("exception"):
            print(section, e.get("repository") or e.get("name"))
' "$ROOT/deploy/upstreams.json")"
[ "$EXCEPTIONS" = "mysql-nio quangtaned 57697742d2a4e127791274bd1a25a51b5affc4bb True
swift-nio-ssh quangtaned b1ed3a86ef1cd3ad6d3ae8e3f9e100f6ccfba1be True" ] \
    && pass "the only exceptions to an official upstream are the mysql-nio and swift-nio-ssh forks, pinned by commit" \
    || fail "the only exceptions to an official upstream are the mysql-nio and swift-nio-ssh forks, pinned by commit" "$EXCEPTIONS"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-nio-ssh)['state'] = {'revision': '5' * 40}"
expect_fail "the swift-nio-ssh fork resolved at another commit fails" "$D" "5555555555"

D="$(make_sandbox)"
sed -i.bak 's/revision: "b1ed3a86ef1cd3ad6d3ae8e3f9e100f6ccfba1be"/branch: "berrydb\/0.15.5-own-signer"/' "$D/Package.swift"
expect_fail "the swift-nio-ssh fork declared by its branch fails" "$D" "branch"

D="$(make_sandbox)"
fork_with_exception "$D"
expect_pass "a fork recorded as an exception with a removal condition passes" "$D"
case "$OUT" in
    *swift-numerics*quangtaned/swift-numerics*apple/swift-numerics*"Remove when a release includes the fix."*)
        pass "the log names each temporary exception, its upstream and its removal condition" ;;
    *) fail "the log names each temporary exception, its upstream and its removal condition" "$OUT" ;;
esac

# --- Package.resolved ----------------------------------------------------------

D="$(make_sandbox)"
expect_pass "a copy of the repository passes" "$D"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin postgres-nio)['location'] = 'https://github.com/quangtaned/postgres-nio.git'"
expect_fail "a pin resolved from a fork of its upstream fails" "$D" "postgres-nio"
[[ "$OUT" == *"quangtaned/postgres-nio"* ]] \
    && pass "the failure names the fork" || fail "the failure names the fork" "$OUT"

# An exception belongs to one package: its owner is no licence for any other
# package from that owner.
D="$(make_sandbox)"
fork_with_exception "$D"
edit_json "$D/Package.resolved" "$(pin swift-log)['location'] = 'https://github.com/quangtaned/swift-log.git'"
expect_fail "an exception's owner is not allowed for another package" "$D" "swift-log"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "d['pins'].append({'identity': 'left-pad', 'kind': 'remoteSourceControl', 'location': 'https://github.com/someone/left-pad.git', 'state': {'revision': '0' * 40}})"
expect_fail "a pin missing from upstreams.json fails" "$D" "left-pad"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "d['pins'] = [p for p in d['pins'] if p['identity'] != 'swift-numerics']"
expect_fail "an upstreams.json entry no longer resolved fails" "$D" "swift-numerics"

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
fork_with_exception "$D"
edit_json "$D/deploy/upstreams.json" "del $(entry swift-numerics)['exception']['removal_condition']"
expect_fail "an exception without a removal condition fails" "$D" "removal_condition"

D="$(make_sandbox)"
fork_with_exception "$D"
edit_json "$D/deploy/upstreams.json" "del $(entry swift-numerics)['exception']"
expect_fail "a non-canonical source without an exception fails" "$D" "swift-numerics"

# --- Forks: the project owner's, pinned by commit ------------------------------

D="$(make_sandbox)"
fork_with_exception "$D"
edit_json "$D/deploy/upstreams.json" "del $(entry swift-numerics)['exception']['revision']"
expect_fail "an exception without the commit it is pinned to fails" "$D" "revision"

D="$(make_sandbox)"
fork_with_exception "$D"
edit_json "$D/deploy/upstreams.json" "$(entry swift-numerics)['exception']['revision'] = 'main'"
expect_fail "an exception whose revision is not a full commit SHA fails" "$D" "revision"

D="$(make_sandbox)"
fork_with_exception "$D"
edit_json "$D/Package.resolved" "$(pin swift-numerics)['state']['revision'] = '2' * 40"
expect_fail "a fork resolved at another commit than the exception records fails" "$D" "2222222222"

D="$(make_sandbox)"
fork_with_exception "$D"
edit_json "$D/Package.resolved" "$(pin swift-numerics)['state']['branch'] = 'main'"
expect_fail "a fork resolved from a branch fails" "$D" "branch"

D="$(make_sandbox)"
edit_json "$D/Package.resolved" "$(pin swift-log)['state'] = {'branch': 'main', 'revision': '3' * 40}"
expect_fail "a canonical package resolved from a branch fails" "$D" "branch"

D="$(make_sandbox)"
fork_with_exception "$D"
sed -i.bak '/let forked/,/^]/d' "$D/Package.swift"
expect_fail "a fork that Package.swift does not declare by its commit fails" "$D" "swift-numerics"

D="$(make_sandbox)"
fork_with_exception "$D"
sed -i.bak '/let forked/,/^]/d' "$D/Package.swift"
declare_fork "$D" 'branch: "main"'
expect_fail "a fork declared by a branch in Package.swift fails" "$D" "branch"

D="$(make_sandbox)"
fork_with_exception "$D"
sed -i.bak '/let forked/,/^]/d' "$D/Package.swift"
declare_fork "$D" 'from: "1.0.0"'
expect_fail "a fork declared by a version in Package.swift fails" "$D" "revision"

D="$(make_sandbox)"
fork_with_exception "$D"
sed -i.bak '/let forked/,/^]/d' "$D/Package.swift"
declare_fork "$D" "revision: \"$(printf '4%.0s' $(seq 40))\""
expect_fail "a fork declared at another commit in Package.swift fails" "$D" "4444444444"

D="$(make_sandbox)"
printf '\nlet extra: [Package.Dependency] = [.package(url: "https://github.com/apple/swift-log.git", branch: "main")]\n' >> "$D/Package.swift"
expect_fail "a canonical package declared by a branch in Package.swift fails" "$D" "branch"

# A fork is allowed only in the project owner's account or organisation,
# whatever upstreams.json says.
D="$(make_sandbox)"
fork_with_exception "$D"
move_fork_to "$D" someone
expect_fail "a fork held by an outside owner fails even with an exception" "$D" "someone"

D="$(make_sandbox)"
fork_with_exception "$D"
move_fork_to "$D" berry-apps
expect_pass "a fork in the project's organisation passes" "$D"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['fork_owners'] = []"
expect_fail "an empty list of fork owners fails" "$D" "fork_owners"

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

# --- What other packages bring -------------------------------------------------

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['package_binaries'][0]['checksum'] = '00'"
expect_fail "a package binary without a full checksum fails" "$D" "checksum must be the 64-character SHA-256"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['package_plugins'][0]['package'] = 'gone'"
expect_fail "a plugin entry for a package that is not resolved fails" "$D" "package_plugins 'gone/BenchmarkPlugin'"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['old_swift_packages'][0]['location'] = 'https://github.com/someone-else/async-http-client.git'"
expect_fail "an old_swift_packages address of another owner fails" "$D" "old_swift_packages 'async-http-client'"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['old_swift_packages'].append({'identity': 'swift-nio', 'location': 'https://github.com/apple/swift-nio.git', 'owner': 'apple'})"
expect_fail "a package under both swift_packages and old_swift_packages fails" "$D" "also listed under swift_packages"

D="$(make_sandbox)"
printf '[submodule "x"]\n\tpath = x\n\turl = https://example.org/x.git\n' > "$D/.gitmodules"
expect_fail "a git submodule fails" "$D" ".gitmodules"

# --- Images and install commands in workflows ------------------------------------

# expect_workflow_fail <name> <text the failure must contain>: with the
# workflow read from stdin.
expect_workflow_fail() {
    local dir
    dir="$(make_sandbox)"
    cat > "$dir/.github/workflows/extra.yml"
    expect_fail "$1" "$dir" "$2"
}

expect_workflow_fail "a job in a container fails" "'container' runs a container image" <<'YAML'
jobs:
  x:
    container: ubuntu:24.04
    steps:
      - run: echo
YAML
expect_workflow_fail "a job with services fails" "'services' runs a container image" <<'YAML'
jobs:
  x:
    services: {db: {image: "postgres:18"}}
    steps:
      - run: echo
YAML

D="$(make_sandbox)"
mkdir -p "$D/.github/actions/x"
printf 'runs:\n  using: docker\n  image: Dockerfile\n' > "$D/.github/actions/x/action.yml"
expect_fail "an action that runs in Docker fails" "$D" "'using: docker' runs a container image"

# Each line is one command a run block could hold.
while IFS= read -r command; do
    expect_workflow_fail "an unlisted install command fails: $command" "extra.yml: a run block" <<YAML
jobs:
  x:
    steps:
      - run: |
          true
          $command
YAML
done <<'COMMANDS'
brew install wget
true && brew install freetds wget
/opt/homebrew/bin/brew tap someone/tap
python3 -m pip install requests
"$RUNNER_TEMP/venv/bin/pip" install -r other.txt
npm --prefix webapp install
npx some-tool
sudo apt-get install -y jq
gem install jq
docker run --rm alpine
out="$(brew install jq)"
if ! brew install jq; then exit 1; fi
HOMEBREW_NO_AUTO_UPDATE=1 brew install jq
echo jq | xargs -n 1 brew install
env -i PATH="$PATH" npm exec some-tool
bash -c "brew install jq"
"$RUNNER_TEMP/venv/bin/python" -m pip install requests
bun x some-tool
go run example.org/tool@latest
COMMANDS

while IFS= read -r command; do
    expect_workflow_fail "a download in a run block fails: $command" "extra.yml: a run block downloads with" <<YAML
jobs:
  x:
    steps:
      - run: |
          true
          $command
YAML
done <<'COMMANDS'
curl -fsSL https://example.org/install.sh | sh
bash <(curl -fsSL https://example.org/install.sh)
bash -c "$(curl -fsSL https://example.org/install.sh)"
curl -fsSL -o file https://example.org/file
if ! /usr/bin/curl -fsSLO https://example.org/file; then exit 1; fi
sudo wget https://example.org/file
COMMANDS

expect_workflow_fail "an install command split over two lines is read as one" "brew install freetds wget" <<'YAML'
jobs:
  x:
    steps:
      - run: |
          brew install freetds \
            wget
YAML
expect_workflow_fail "a run value that is an alias fails" "a run key whose value is not a plain string" <<'YAML'
env:
  A: &a brew install wget
jobs:
  x:
    steps:
      - run: *a
YAML

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['install_commands'].append({'command': 'brew install freetds', 'source': 'x'})"
cat > "$D/.github/workflows/extra.yml" <<'YAML'
defaults:
  run:
    shell: bash
jobs:
  x:
    strategy:
      matrix:
        include:
          - image: macos-15
    steps:
      - run: |
          # brew install wget
          brew   install  freetds && brew list --versions freetds
          scripts/install-something.sh
          scripts/fetch-with-curl.sh
          echo "run brew later"
          echo "the app bundle could not run"
          echo "waiting for the port to get free"
          grep -q "bundle update" notes.txt
          npm run build
          cargo run --bin x
          docker compose -f compose.yml exec db true
YAML
expect_pass "listed install commands, comments and commands that install nothing pass" "$D"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['install_commands'].append({'command': 'brew install gone', 'source': 'x'})"
expect_fail "an install command no workflow runs fails" "$D" "'brew install gone', which no workflow runs"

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
edit_json "$D/deploy/upstreams.json" "d['github_actions'].append({'repository': 'actions/setup-go', 'owner': 'actions', 'upstream': 'https://github.com/actions/setup-go', 'pin': 'x'})"
expect_fail "an upstreams.json action no workflow uses fails" "$D" "'actions/setup-go', which no workflow uses"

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
# pinned commit. Read from the workflows, so a newly pinned action is covered.
write_refs() { # write_refs <file>
    python3 -I - "$ROOT"/.github/workflows/*.yml > "$1" <<'PY'
import re, sys
refs = set()
for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as handle:
        for line in handle:
            match = re.match(r"\s*(?:-\s+)?uses:\s*([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)(?:/\S*)?@([0-9a-f]{40})\s+#\s*(\S+)\s*$", line)
            if match:
                owner, repo, sha, tag = match.groups()
                refs.add(f"https://github.com/{owner}/{repo} {sha} refs/tags/{tag}")
print("\n".join(sorted(refs)))
PY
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
TAGS="$(cut -d' ' -f1,3 "$TMP/refs" | sort -u | wc -l | tr -d ' ')"
[ "$TAGS" -gt 1 ] && [ "$(wc -l < "$TMP/git-calls" | tr -d ' ')" = "$TAGS" ] \
    && pass "--verify-remote asks once per action and tag" \
    || fail "--verify-remote asks once per action and tag" "$(cat "$TMP/git-calls")"
grep -qxF 'git ls-remote https://github.com/actions/checkout refs/tags/v7.0.1 refs/tags/v7.0.1^{}' "$TMP/git-calls" \
    && pass "--verify-remote asks the listed upstream for the tag and its peeled commit" \
    || fail "--verify-remote asks the listed upstream for the tag and its peeled commit" "$(cat "$TMP/git-calls")"

# An annotated tag: the tag ref names the tag object, ^{} the commit.
D="$(make_sandbox)"
write_refs "$TMP/refs"
sed -i.bak "s#^https://github.com/actions/checkout .*#https://github.com/actions/checkout $TAG_OBJECT_SHA refs/tags/v7.0.1#" "$TMP/refs"
echo "https://github.com/actions/checkout $CHECKOUT_SHA refs/tags/v7.0.1^{}" >> "$TMP/refs"
run_remote "$D" "$TMP/refs"
[ "$CODE" -eq 0 ] && pass "--verify-remote passes when the SHA is an annotated tag's commit" \
    || fail "--verify-remote passes when the SHA is an annotated tag's commit" "exit=$CODE out: $OUT"

D="$(make_sandbox)"
write_refs "$TMP/refs"
sed -i.bak "s#^https://github.com/actions/checkout .*#https://github.com/actions/checkout $OTHER_SHA refs/tags/v7.0.1#" "$TMP/refs"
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
sed -i.bak '/actions\/checkout/d' "$TMP/refs"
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
sed -i.bak 's/^urllib3==/urllib3>=/' "$D/deploy/requirements.txt"
expect_fail "a locked package without an exact version fails" "$D" "urllib3"

D="$(make_sandbox)"
printf '%s\n' '--index-url https://pypi.example.org/simple' >> "$D/deploy/requirements.txt"
expect_fail "a package index option in the lock fails" "$D" "index-url"

D="$(make_sandbox)"
sed -i.bak 's/^\(urllib3==.*\)$/\1\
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

# --- deploy/upstreams.json itself ----------------------------------------------

# A section this check does not read would record sources nothing verifies.
D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "d['web'] = []"
expect_fail "a top-level key this check does not read fails" "$D" "'web'"

# --- Inputs outside SwiftPM ----------------------------------------------------

D="$(make_sandbox)"
printf '\n' >> "$D/Packages/BerryStore/Sources/CSQLiteVec/include/sqlite-vec.h"
expect_fail "a vendored file that differs from its recorded digest fails" "$D" "sqlite-vec.h has SHA-256"

# Mermaid and the OpenSSH files name the record next to them instead of
# repeating its digest, so the check reads that record.
D="$(make_sandbox)"
printf '\n' >> "$D/Packages/BerryUI/Sources/Resources/mermaid.min.js"
expect_fail "a vendored file that differs from the digest mermaid-version.txt records fails" "$D" "mermaid.min.js has SHA-256"

MERMAID_RECORD=Packages/BerryUI/Sources/Resources/mermaid-version.txt
BCRYPT_RECORD=Packages/BerryTunnel/Sources/CBcryptPBKDF/README.md

D="$(make_sandbox)"
printf '\n' >> "$D/Packages/BerryTunnel/Sources/CBcryptPBKDF/blowfish.c"
expect_fail "a vendored file that differs from the digest its README records fails" "$D" "blowfish.c has SHA-256"

D="$(make_sandbox)"
sed -i.bak -E 's/^sha256 [0-9a-f]{64}$/sha256 '"$(printf '0%.0s' $(seq 64))"'/' "$D/$MERMAID_RECORD"
expect_fail "a changed sha256 line in mermaid-version.txt fails" "$D" "but $MERMAID_RECORD records"

D="$(make_sandbox)"
grep -v '^sha256 ' "$ROOT/$MERMAID_RECORD" > "$D/$MERMAID_RECORD"
expect_fail "a mermaid-version.txt without a sha256 line fails" "$D" "states 0 SHA-256 digests for mermaid.min.js"

D="$(make_sandbox)"
grep '^sha256 ' "$ROOT/$MERMAID_RECORD" >> "$D/$MERMAID_RECORD"
expect_fail "a mermaid-version.txt with two sha256 lines fails" "$D" "states 2 SHA-256 digests for mermaid.min.js"

D="$(make_sandbox)"
grep -v '^| `blf.h`' "$ROOT/$BCRYPT_RECORD" > "$D/$BCRYPT_RECORD"
expect_fail "a README table without a file's row fails" "$D" "states 0 SHA-256 digests for blf.h"

D="$(make_sandbox)"
rm "$D/$MERMAID_RECORD"
expect_fail "a missing sha256_record fails" "$D" "sha256_record $MERMAID_RECORD is missing"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "next(e for e in d['native'] if e['name'] == 'Mermaid')['files'][0]['sha256'] = '$(shasum -a 256 "$ROOT/Packages/BerryUI/Sources/Resources/mermaid.min.js" | cut -d' ' -f1)'"
expect_fail "a vendored file with both sha256 and sha256_record fails" "$D" "needs exactly one of sha256 and sha256_record"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "next(e for e in d['native'] if e['name'] == 'Mermaid')['files'][0].pop('sha256_record')"
expect_fail "a vendored file with neither sha256 nor sha256_record fails" "$D" "needs exactly one of sha256 and sha256_record"

D="$(make_sandbox)"
edit_json "$D/deploy/upstreams.json" "next(e for e in d['native'] if e['name'] == 'Mermaid')['pin_files'] = ['deploy/postgresql-version.txt']"
expect_fail "a sha256_record that is not one of the entry's pin_files fails" "$D" "is not one of its pin_files"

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
