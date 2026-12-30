#!/usr/bin/env bash
# Tests for the argument and checksum handling of scripts/build-native-libs.sh.
# Each case runs a copy of the real script in a throwaway repository whose
# deploy/ pins fixture versions of the four libraries, with curl replaced by a
# stub on PATH that serves small tarballs built here. Nothing reaches the
# network and nothing is compiled: every case stops at the pins, the
# arguments, the download or the patch, or because the fixture of OpenSSL has
# no Configure. The stub appends its arguments to calls.log.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

LIBS="openssl freetds lz4 zstd"
version_of() { case "$1" in openssl) echo 9.1.1 ;; freetds) echo 9.6.5 ;; lz4) echo 9.11.1 ;; zstd) echo 9.6.0 ;; esac; }
tarball_of() { case "$1" in freetds) echo "freetds-$(version_of freetds).tar.bz2" ;; *) echo "$1-$(version_of "$1").tar.gz" ;; esac; }
url_of() {
    local t; t="$(tarball_of "$1")"
    case "$1" in
        openssl) echo "https://github.com/openssl/openssl/releases/download/openssl-$(version_of openssl)/$t" ;;
        freetds) echo "https://www.freetds.org/files/stable/$t" ;;
        lz4) echo "https://github.com/lz4/lz4/releases/download/v$(version_of lz4)/$t" ;;
        zstd) echo "https://github.com/meta/zstd/releases/download/v$(version_of zstd)/$t" ;;
    esac
}

# Fixture releases, each a tar of one directory named after the release.
mkdir -p "$TMP/good" "$TMP/tree"
for lib in $LIBS; do
    top="$lib-$(version_of "$lib")"
    mkdir -p "$TMP/tree/$top"
    echo "fixture $lib source" > "$TMP/tree/$top/README"
    case "$lib" in
        freetds) tar -cjf "$TMP/good/$(tarball_of "$lib")" -C "$TMP/tree" "$top" ;;
        *) tar -czf "$TMP/good/$(tarball_of "$lib")" -C "$TMP/tree" "$top" ;;
    esac
done
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }

# make_sandbox <dir> — the script, pins matching the good fixtures, the stub,
# and a served/ directory the stub reads from (a copy of the good fixtures).
make_sandbox() {
    local dir="$1" lib
    rm -rf "$dir"
    mkdir -p "$dir/scripts" "$dir/deploy" "$dir/bin" "$dir/dist" "$dir/served"
    cp "$ROOT/scripts/build-native-libs.sh" "$dir/scripts/"
    cp "$TMP"/good/* "$dir/served/"
    for lib in $LIBS; do
        printf '%s\n' "$(version_of "$lib")" > "$dir/deploy/$lib-version.txt"
        printf '# fixture digest\n%s  %s\n' "$(sha_of "$TMP/good/$(tarball_of "$lib")")" "$(tarball_of "$lib")" \
            > "$dir/deploy/$lib-source.sha256"
    done
    # Changes the one line of the fixture source.
    printf '%s\n' '--- a/README' '+++ b/README' '@@ -1 +1 @@' '-fixture freetds source' '+changed' \
        > "$dir/deploy/freetds-routing.patch"
    : > "$dir/calls.log"

    # curl: copies served/<last URL component> to the -o path, or fails as a
    # 404 would when that file is absent or FAKE_CURL_FAIL is set.
    cat > "$dir/bin/curl" <<'STUB'
#!/bin/bash
echo "curl $*" >> "$CALLS"
[ -z "${FAKE_CURL_FAIL:-}" ] || exit 22
out=""; url=""
while [ $# -gt 0 ]; do
  case "$1" in -o) out="$2"; shift ;; https://*) url="$1" ;; esac
  shift
done
[ -f "$SERVED/${url##*/}" ] || exit 22
cp "$SERVED/${url##*/}" "$out"
STUB
    chmod +x "$dir/bin/curl"
}

# run_script <dir> <arguments...> — sets OUT and CODE. Extra environment goes
# in EXTRA_ENV (a bash array).
EXTRA_ENV=()
run_script() {
    local dir="$1"; shift
    set +e
    OUT="$(cd "$dir" && env PATH="$dir/bin:$PATH" CALLS="$dir/calls.log" SERVED="$dir/served" \
        "${EXTRA_ENV[@]+"${EXTRA_ENV[@]}"}" sh scripts/build-native-libs.sh "$@" 2>&1)"
    CODE=$?
    set -e
    EXTRA_ENV=()
}

curl_calls() { grep -c '^curl ' "$1/calls.log" || true; }

expect_refused() { # expect_refused <name> <dir> <text the failure must contain>
    if [ "$CODE" -eq 0 ]; then
        fail "$1" "exit=0 out: $OUT"
    elif [[ "$OUT" != *"$3"* ]]; then
        fail "$1" "exit=$CODE but the output does not name '$3': $OUT"
    elif [ -n "$(find "$2/dist" -name '*.partial')" ]; then
        fail "$1" "a partial download is left: $(ls -A "$2/dist")"
    else
        pass "$1"
    fi
}

expect_nothing_downloaded() { # expect_nothing_downloaded <name> <dir>
    [ "$(curl_calls "$2")" = 0 ] && pass "$1" || fail "$1" "$(cat "$2/calls.log")"
}

echo "testing $ROOT/scripts/build-native-libs.sh"

# --- The repository's own pins ---------------------------------------------------

set +e
OUT="$(cd "$ROOT" && sh scripts/build-native-libs.sh --check-pins 2>&1)"
CODE=$?
set -e
if [ "$CODE" -eq 0 ] && [ "$(printf '%s\n' "$OUT" | grep -c '^OK: ')" = 4 ]; then
    pass "deploy/ pins a digest for each of the four pinned releases"
else
    fail "deploy/ pins a digest for each of the four pinned releases" "exit=$CODE out: $OUT"
fi

# --- Arguments --------------------------------------------------------------------

D="$TMP/args"; make_sandbox "$D"
for args in "" "--bogus" "--check-pins extra" "--fetch" "--fetch dist extra" "--check" "/abs/one /abs/two"; do
    # shellcheck disable=SC2086 # the cases are word lists on purpose
    run_script "$D" $args
    if [ "$CODE" -eq 2 ] && [[ "$OUT" == *usage:* ]]; then
        pass "'$args' prints the usage and exits 2"
    else
        fail "'$args' prints the usage and exits 2" "exit=$CODE out: $OUT"
    fi
done
expect_nothing_downloaded "a usage error downloads nothing" "$D"

run_script "$D" --fetch "$D/missing"
expect_refused "--fetch into a directory that does not exist is refused" "$D" "not a directory"

run_script "$D" --check "$D/missing"
expect_refused "--check of a prefix that does not exist is refused" "$D" "not a directory"

run_script "$D" relative/prefix
expect_refused "a relative prefix is refused" "$D" "not an absolute path"

run_script "$D" "/tmp/with space/prefix"
expect_refused "a prefix with a space is refused" "$D" "may hold only"

run_script "$D" '/tmp/prefix;rm'
expect_refused "a prefix with a shell metacharacter is refused" "$D" "may hold only"

mkdir -p "$D/existing"
run_script "$D" "$D/existing"
expect_refused "an existing prefix is refused" "$D" "already exists"
[ -z "$(ls -A "$D/existing")" ] && pass "an existing prefix is left untouched" \
    || fail "an existing prefix is left untouched" "$(ls -A "$D/existing")"

D="$TMP/build-badpin"; make_sandbox "$D"
printf 'abc  %s\n' "$(tarball_of lz4)" > "$D/deploy/lz4-source.sha256"
run_script "$D" "$D/prefix"
expect_refused "a build with a malformed pin is refused" "$D" "lz4-source.sha256"
expect_nothing_downloaded "a build with a malformed pin downloads nothing" "$D"
[ ! -e "$D/prefix" ] && pass "a refused build creates no prefix" || fail "a refused build creates no prefix" "$(ls -A "$D/prefix")"

# --- A good fetch -------------------------------------------------------------------

D="$TMP/good-fetch"; make_sandbox "$D"
run_script "$D" --fetch dist
if [ "$CODE" -eq 0 ]; then pass "a fetch whose tarballs match the pins succeeds"; else fail "a fetch whose tarballs match the pins succeeds" "exit=$CODE out: $OUT"; fi
for lib in $LIBS; do
    t="$(tarball_of "$lib")"
    cmp -s "$TMP/good/$t" "$D/dist/$t" && pass "$t is saved to the destination" \
        || fail "$t is saved to the destination" "$(ls -A "$D/dist")"
    grep -qxF "curl -fsSL --proto =https --proto-redir =https -o dist/$t.partial $(url_of "$lib")" "$D/calls.log" \
        && pass "$t is downloaded over HTTPS only, from its project, to a temporary name" \
        || fail "$t is downloaded over HTTPS only, from its project, to a temporary name" "$(cat "$D/calls.log")"
    [[ "$OUT" == *"$(sha_of "$TMP/good/$t")"* ]] && pass "the log records the digest of $t" \
        || fail "the log records the digest of $t" "$OUT"
done
[ "$(ls -A "$D/dist" | wc -l | tr -d ' ')" = 4 ] && pass "nothing but the four tarballs is left in the destination" \
    || fail "nothing but the four tarballs is left in the destination" "$(ls -A "$D/dist")"

# --- Tarballs beside scripts/ ------------------------------------------------------------

# The layout of the App Store variant: its archive of FreeTDS has a name and a
# digest of its own and the same top folder as the release.
D="$TMP/beside"; make_sandbox "$D"
t="freetds-$(version_of freetds)-library.tar.bz2"
mkdir "$D/other"
echo "without some files" > "$TMP/tree/freetds-$(version_of freetds)/README"
tar -cjf "$D/$t" -C "$TMP/tree" "freetds-$(version_of freetds)"
printf '%s  %s\n' "$(sha_of "$D/$t")" "$t" >> "$D/deploy/freetds-source.sha256"
run_script "$D" --fetch dist
[ "$CODE" -eq 0 ] && cmp -s "$D/$t" "$D/dist/$t" && [ "$(curl_calls "$D")" = 3 ] && ! grep -q freetds "$D/calls.log" \
    && pass "the FreeTDS archive beside scripts/ is taken, and only the others are downloaded" \
    || fail "the FreeTDS archive beside scripts/ is taken, and only the others are downloaded" "exit=$CODE out: $OUT calls: $(cat "$D/calls.log")"
for lib in openssl lz4 zstd; do cp "$TMP/good/$(tarball_of "$lib")" "$D/"; done
: > "$D/calls.log"
run_script "$D" --fetch other
[ "$CODE" -eq 0 ] && [ "$(ls -A "$D/other" | wc -l | tr -d ' ')" = 4 ] && [ "$(curl_calls "$D")" = 0 ] \
    && pass "with all four tarballs beside scripts/ nothing is downloaded" \
    || fail "with all four tarballs beside scripts/ nothing is downloaded" "exit=$CODE out: $OUT calls: $(cat "$D/calls.log")"
echo more >> "$D/$t"
run_script "$D" --fetch other
expect_refused "a tarball beside scripts/ with another digest is refused" "$D" "/$t has SHA-256"

# --- Pins -----------------------------------------------------------------------------

D="$TMP/nopin"; make_sandbox "$D"
printf '# no digest\n' > "$D/deploy/zstd-source.sha256"
run_script "$D" --fetch dist
expect_refused "a release with no pinned digest is refused" "$D" "$(tarball_of zstd)"
expect_nothing_downloaded "nothing is downloaded when any pin is missing" "$D"

D="$TMP/nopinfile"; make_sandbox "$D"
rm "$D/deploy/openssl-source.sha256"
run_script "$D" --fetch dist
expect_refused "a missing digest file is refused" "$D" "openssl-source.sha256 is missing"
expect_nothing_downloaded "nothing is downloaded without a digest file" "$D"

D="$TMP/otherversion"; make_sandbox "$D"
printf '9.6.6\n' > "$D/deploy/freetds-version.txt"
run_script "$D" --fetch dist
expect_refused "a digest recorded for another version does not count" "$D" "freetds-9.6.6.tar.bz2"

D="$TMP/badpin"; make_sandbox "$D"
printf 'ABCDEF  %s\n' "$(tarball_of freetds)" > "$D/deploy/freetds-source.sha256"
run_script "$D" --fetch dist
expect_refused "a malformed digest is refused" "$D" "not a SHA-256 digest"

D="$TMP/twopins"; make_sandbox "$D"
printf '%s  %s\n' "$(printf '0%.0s' $(seq 64))" "$(tarball_of lz4)" >> "$D/deploy/lz4-source.sha256"
run_script "$D" --fetch dist
expect_refused "two digests for one tarball are refused" "$D" "more than one digest"

D="$TMP/badversion"; make_sandbox "$D"
printf '1.6;rm\n' > "$D/deploy/openssl-version.txt"
run_script "$D" --fetch dist
expect_refused "a version that is not dotted numbers is refused" "$D" "not a dotted version number"
expect_nothing_downloaded "nothing is downloaded with a malformed version" "$D"

D="$TMP/noversion"; make_sandbox "$D"
: > "$D/deploy/zstd-version.txt"
run_script "$D" --check-pins
expect_refused "an empty version file is refused" "$D" "zstd-version.txt is missing or empty"

# --- Downloads ------------------------------------------------------------------------

D="$TMP/tampered"; make_sandbox "$D"
t="$(tarball_of zstd)"
mkdir -p "$TMP/tampered-tree/zstd-$(version_of zstd)"
echo "tampered" > "$TMP/tampered-tree/zstd-$(version_of zstd)/README"
tar -czf "$D/served/$t" -C "$TMP/tampered-tree" "zstd-$(version_of zstd)"
run_script "$D" --fetch dist
expect_refused "a tarball whose digest differs from the pin is refused" "$D" "$(sha_of "$TMP/good/$t")"
[ ! -e "$D/dist/$t" ] && pass "the refused tarball is not kept" || fail "the refused tarball is not kept" "$(ls -A "$D/dist")"
[[ "$OUT" == *"zstd-source.sha256"* ]] && pass "the refusal names the pin file" || fail "the refusal names the pin file" "$OUT"

D="$TMP/curlfail"; make_sandbox "$D"
EXTRA_ENV=(FAKE_CURL_FAIL=1)
run_script "$D" --fetch dist
expect_refused "a failed download is refused" "$D" "downloading $(url_of openssl) failed"

# An archive is checked only after its digest matches, so these pin the
# digest of the bad file, as a compromised pin and download together would.
D="$TMP/garbage"; make_sandbox "$D"
t="$(tarball_of lz4)"
printf 'not an archive\n' > "$D/served/$t"
printf '%s  %s\n' "$(sha_of "$D/served/$t")" "$t" > "$D/deploy/lz4-source.sha256"
run_script "$D" --fetch dist
expect_refused "a file that is not a tar archive is refused" "$D" "not a tar archive"
[ ! -e "$D/dist/$t" ] && pass "the file that is not an archive is not kept" || fail "the file that is not an archive is not kept" "$(ls -A "$D/dist")"

D="$TMP/outside"; make_sandbox "$D"
t="$(tarball_of lz4)"
mkdir -p "$TMP/outside-tree/lz4-$(version_of lz4)" "$TMP/outside-tree/elsewhere"
echo x > "$TMP/outside-tree/lz4-$(version_of lz4)/README"
echo x > "$TMP/outside-tree/elsewhere/payload"
tar -czf "$D/served/$t" -C "$TMP/outside-tree" "lz4-$(version_of lz4)" elsewhere
printf '%s  %s\n' "$(sha_of "$D/served/$t")" "$t" > "$D/deploy/lz4-source.sha256"
run_script "$D" --fetch dist
expect_refused "an archive with entries outside the release's directory is refused" "$D" "outside lz4-$(version_of lz4)/"

D="$TMP/dotdot"; make_sandbox "$D"
t="$(tarball_of lz4)"
mkdir -p "$TMP/dotdot-tree/lz4-$(version_of lz4)"
echo x > "$TMP/dotdot-tree/lz4-$(version_of lz4)/README"
(cd "$TMP/dotdot-tree" && tar -czf "$D/served/$t" -P "lz4-$(version_of lz4)/README" "lz4-$(version_of lz4)/../lz4-$(version_of lz4)/README")
printf '%s  %s\n' "$(sha_of "$D/served/$t")" "$t" > "$D/deploy/lz4-source.sha256"
run_script "$D" --fetch dist
expect_refused "an archive with a .. component is refused" "$D" ".. component"

# --- The prefix for the pins -------------------------------------------------
# The compile itself is left to the pilot workflow and the release; here the
# prefix of the pins exists already, as after a build.
D="$TMP/ensure"; make_sandbox "$D"
run_script "$D" --key
KEY="$OUT"
[[ "$CODE" -eq 0 && "$KEY" =~ ^[0-9a-f]{16}$ ]] && pass "--key prints one key" || fail "--key prints one key" "exit=$CODE out: $OUT"
echo "# another comment" >> "$D/deploy/lz4-source.sha256"
run_script "$D" --key
[ "$OUT" = "$KEY" ] && pass "a comment beside a digest keeps the key" || fail "a comment beside a digest keeps the key" "$OUT"
cp "$D/deploy/lz4-source.sha256" "$TMP/lz4-source.sha256"
printf '%s  %s\n' "$(printf '0%.0s' $(seq 64))" "$(tarball_of lz4)" > "$D/deploy/lz4-source.sha256"
run_script "$D" --key
[ "$OUT" != "$KEY" ] && pass "another pinned digest changes the key" || fail "another pinned digest changes the key" "$OUT"
cp "$TMP/lz4-source.sha256" "$D/deploy/lz4-source.sha256"
# A prefix made by an older script can lack what this one leaves in it.
echo "# another script" >> "$D/scripts/build-native-libs.sh"
run_script "$D" --key
[ "$CODE" -eq 0 ] && [ "$OUT" != "$KEY" ] && pass "another build script changes the key" || fail "another build script changes the key" "exit=$CODE out: $OUT"
cp "$ROOT/scripts/build-native-libs.sh" "$D/scripts/"
cp "$D/deploy/freetds-routing.patch" "$TMP/freetds-routing.patch"
echo "another line" >> "$D/deploy/freetds-routing.patch"
run_script "$D" --key
[ "$CODE" -eq 0 ] && [ "$OUT" != "$KEY" ] && pass "another patch changes the key" || fail "another patch changes the key" "exit=$CODE out: $OUT"
rm "$D/deploy/freetds-routing.patch"
run_script "$D" --key
expect_refused "a missing patch is refused" "$D" "freetds-routing.patch is missing"
cp "$TMP/freetds-routing.patch" "$D/deploy/freetds-routing.patch"

BUILT="$(cd "$D" && pwd)/.build-native-libs/$KEY"
mkdir -p "$BUILT/lib"
echo lz4 > "$BUILT/lib/liblz4.9.11.1.dylib"
ln -s liblz4.9.11.1.dylib "$BUILT/lib/liblz4.9.dylib"
echo ssl > "$BUILT/lib/libssl.9.dylib"
(cd "$BUILT/lib" && shasum -a 256 liblz4.9.11.1.dylib libssl.9.dylib) > "$BUILT/libraries.sha256"
STDOUT="$(cd "$D" && PATH="$D/bin:$PATH" CALLS="$D/calls.log" sh scripts/build-native-libs.sh --ensure 2>/dev/null || true)"
[ "$STDOUT" = "$BUILT" ] \
    && pass "--ensure prints the built prefix alone on standard output" || fail "--ensure prints the built prefix alone on standard output" "$STDOUT"
expect_nothing_downloaded "a prefix that matches its digests is used again" "$D"
[ "$(readlink "$D/.build-native-libs/current")" = "$KEY" ] \
    && pass "current points to the prefix" || fail "current points to the prefix" "$(ls -l "$D/.build-native-libs")"

# A changed, an added and a missing library each start a new build, which the
# failing download stops here.
rebuilds() { # rebuilds <name>
    : > "$D/calls.log"
    EXTRA_ENV=(FAKE_CURL_FAIL=1 BERRYDB_NATIVE_JOBS=1)
    run_script "$D" --ensure
    if [ "$CODE" -ne 0 ] && [ "$(curl_calls "$D")" = 1 ] && [ ! -e "$BUILT" ]; then pass "$1"
    else fail "$1" "exit=$CODE out: $OUT"; fi
}
if [ "$(uname -m)" = arm64 ]; then
    cp -R "$BUILT" "$TMP/built"
    echo changed >> "$BUILT/lib/libssl.9.dylib"
    rebuilds "a changed library starts a new build"
    cp -R "$TMP/built" "$BUILT"; echo extra > "$BUILT/lib/libextra.1.dylib"
    rebuilds "a library the build did not list starts a new build"
    cp -R "$TMP/built" "$BUILT"; rm "$BUILT/libraries.sha256"
    rebuilds "a prefix whose build did not finish starts a new build"

    # --- The patch ------------------------------------------------------------
    D="$TMP/patch"; make_sandbox "$D"
    run_script "$D" "$D/prefix"
    expect_refused "a patch that applies lets the build go on" "$D" "openssl-configure.log"
    # A source with another line there, and one that has the change already.
    for lines in "-another source|+changed" "-before|+fixture freetds source"; do
        printf '%s\n' '--- a/README' '+++ b/README' '@@ -1 +1 @@' "${lines%|*}" "${lines#*|}" \
            > "$D/deploy/freetds-routing.patch"
        run_script "$D" "$D/prefix"
        expect_refused "a patch with '$lines' does not apply and fails the build" "$D" "freetds-patch.log"
        [ ! -e "$D/prefix" ] && [[ "$OUT" != *openssl-configure* ]] && pass "nothing is compiled without the patch" \
            || fail "nothing is compiled without the patch" "$OUT"
    done
fi

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "All build-native-libs tests passed."
else
    echo "$FAILURES test(s) failed."
    exit 1
fi
