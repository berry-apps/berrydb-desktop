#!/bin/sh
# Linkage gates for a packaged bundle: where each Mach-O in Contents/MacOS,
# Contents/Helpers and Contents/Frameworks loads its libraries from, weak
# imports in code built from C sources, and the exact file list of
# Contents/Frameworks.
#
# scripts/check-size.sh runs it on the release and App Store bundles, and CI
# runs it with --pull-request on the App Store bundle it builds for every
# pull request, so a gate that refuses a legitimate bundle shows on the pull
# request rather than at release time. It reads the OpenSSL, LZ4 and Zstd
# pins from deploy/ under the current directory, as
# scripts/check-bundled-library-versions.sh does, so it runs from the
# repository root.
#
# --pull-request splits the gates by cause. CI builds with the runner's
# Homebrew OpenSSL, LZ4 and Zstd, whose major release can move with a
# Homebrew update that no pull request made. So when the only file of one of
# those libraries carries another major release than its pin in deploy/,
# the script prints a warning and does not fail. Everything the code and the
# build scripts decide still fails: load paths, install names, rpaths, weak
# imports, a library missing or embedded twice, any other file in
# Contents/Frameworks, and a missing pin. Without the flag, as check-size.sh
# runs it for a release, the major release mismatch fails too.
#
# Usage: scripts/check-bundle-linkage.sh [--pull-request] [path/to/BerryDB.app]
#        (default: dist/BerryDB.app)
set -eu

usage() {
    echo "usage: $0 [--pull-request] [path/to/BerryDB.app]" >&2
    exit 2
}
PULL_REQUEST=0
case "${1:-}" in
    --pull-request) PULL_REQUEST=1; shift ;;
    -*) usage ;;
esac
[ "$#" -le 1 ] || usage
APP="${1:-dist/BerryDB.app}"
BIN="$APP/Contents/MacOS/BerryDB"
[ -f "$BIN" ] || { echo "FAIL: main binary not found at $BIN" >&2; exit 1; }

# Every library a Mach-O loads, and its own install name, as
# "<load command> <path>", one per line, read from otool -l. otool -L is not
# used: for a universal binary, such as the ones Sparkle ships, it prints a
# header per architecture whose first field is the file's own absolute path.
# otool -l prints the load commands of every architecture.
dylib_loads() {
    otool -l "$1" | awk '
        /^ *cmd LC_(ID|LOAD|LOAD_WEAK|REEXPORT|LAZY_LOAD|LOAD_UPWARD)_DYLIB$/ { cmd = $2; next }
        cmd != "" && /^ *name / { print cmd, $2; cmd = "" }'
}

# Every LC_RPATH entry of a Mach-O, one per line.
rpaths() {
    otool -l "$1" | awk '
        /^ *cmd LC_RPATH$/ { r = 1; next }
        r && /^ *path / { print $2; r = 0 }'
}

# find -L follows symbolic links, so a link in Helpers to a binary elsewhere
# is read like the file it names.
MACHO_LIST="$(mktemp)"
trap 'rm -f "$MACHO_LIST"' EXIT
for dir in "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Frameworks"; do
    [ -d "$dir" ] || continue
    find -L "$dir" -type f -print
done | while IFS= read -r f; do
    case "$(file -L -b "$f")" in *Mach-O*) printf '%s\n' "$f" ;; esac
done > "$MACHO_LIST"

# --- Library paths ---
# A library path outside the OS and the bundle resolves on the build machine
# only: a Homebrew prefix, /usr/local, or the prefix a library was built into
# from source. Paths are allowed, not refused, so a new prefix cannot slip
# through. @rpath and @loader_path resolve inside the bundle. A path naming
# /opt/homebrew or /usr/local anywhere, or holding a ".." component, fails
# before the allowlist is read, so "@rpath/../../opt/homebrew/lib/x.dylib"
# or "/usr/lib/../local/lib/x.dylib" cannot pass on its prefix. No embedded
# code loads a library through @executable_path, which would resolve against
# whichever executable loaded the dylib, or through a path with "..": otool -l
# on the 1.2.1 App Store and 1.2.2 Developer ID bundles, and on Sparkle 2.11.0.
# A dylib's own install name is held to the same rule, and a dylib at the top
# of Contents/Frameworks must be named "@rpath/<its file name>", which is
# what scripts/make_app.sh sets.
#
# LC_RPATH entries are held to it too, except in the Swift executables and
# Sparkle.framework: the Swift toolchain writes the absolute path of its own
# runtime directory into its executables, after /usr/lib/swift (otool -l on
# the berrydb-mcp of 1.2.1). Code built from C sources must find its
# libraries through @loader_path or @executable_path only. An rpath into a
# build prefix would make an @rpath library load from that prefix on the
# build machine, the release smoke launch included, instead of from the
# bundle.
LOAD_FAIL=""

# Code built from C sources must not weak-import anything. Built against a
# newer SDK than its deployment target, a call to an API the older macOS
# lacks becomes a weak import, and "if you attempt to use a non-existent
# symbol without first checking, the dynamic linker may generate a runtime
# binding error and terminate"
# (https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPFrameworks/Concepts/WeakLinking.html).
# A guarded call, such as one behind __builtin_available, is safe but
# weak-imports the same way, so each weak import found here must be confirmed
# as guarded or the library rebuilt against its deployment target. None of
# these files carries one in the 1.2.1 and 1.2.2 bundles.
# The Swift executables and Sparkle.framework are exempt: the Swift compiler
# weak-links its overlays and weak-imports newer runtime entry points, and
# each binary in Sparkle.framework 2.11.0 weak-imports
# __availability_version_check and _dispatch_once_f from libSystem, the
# runtime support of an availability check, while Autoupdate also
# weak-imports _renamex_np and libxar's _xar_get_safe_path (nm -m). The weak
# symbols are read with nm -m, which reports every undefined symbol whose
# N_WEAK_REF flag ld set in the symbol table, and ships with every Xcode
# toolchain.
WEAK_FAIL=""

while IFS= read -r f; do
    rel="${f#"$APP"/}"
    loads="$(dylib_loads "$f" | sort -u)"
    while read -r cmd dep; do
        [ -n "$cmd" ] || continue
        if [ "$cmd" = LC_ID_DYLIB ]; then what="has install name"; else what="links"; fi
        case "$dep" in
            */opt/homebrew*|/usr/local/*|*/../*|*/..) ok=0 ;;
            /usr/lib/*|/System/Library/*|@rpath/*|@loader_path/*) ok=1 ;;
            *) ok=0 ;;
        esac
        [ "$ok" -eq 1 ] || LOAD_FAIL="$LOAD_FAIL
  $rel $what $dep"
    done <<EOF
$loads
EOF
    case "$rel" in
        Contents/Frameworks/*/*) ;;
        Contents/Frameworks/*.dylib)
            name="${rel#Contents/Frameworks/}"
            ids="$(printf '%s\n' "$loads" | awk '$1 == "LC_ID_DYLIB" {print $2}')"
            [ "$ids" = "@rpath/$name" ] || LOAD_FAIL="$LOAD_FAIL
  $rel has install name ${ids:-none}, not @rpath/$name"
            ;;
    esac

    case "$rel" in
        Contents/MacOS/*|Contents/Helpers/berrydb-mcp|Contents/Helpers/berrydb-ssh-supervisor) continue ;;
        Contents/Frameworks/Sparkle.framework/*) continue ;;
    esac

    for rp in $(rpaths "$f" | sort -u); do
        case "$rp" in
            */opt/homebrew*|*/usr/local/*) ok=0 ;;
            @loader_path|@loader_path/*|@executable_path|@executable_path/*) ok=1 ;;
            *) ok=0 ;;
        esac
        [ "$ok" -eq 1 ] || LOAD_FAIL="$LOAD_FAIL
  $rel has LC_RPATH $rp"
    done

    for dep in $(printf '%s\n' "$loads" | awk '$1 == "LC_LOAD_WEAK_DYLIB" {print $2}' | sort -u); do
        WEAK_FAIL="$WEAK_FAIL
  $rel weak-links $dep"
    done
    if ! symbols="$(nm -m "$f" 2>&1)"; then
        WEAK_FAIL="$WEAK_FAIL
  $rel: nm -m could not read its symbols: $symbols"
        continue
    fi
    for sym in $(printf '%s\n' "$symbols" | sed -n 's/^ *(undefined) weak external \([^ ]*\).*/\1/p' | sort -u); do
        WEAK_FAIL="$WEAK_FAIL
  $rel weak-imports $sym"
    done
done < "$MACHO_LIST"

# --- Contents/Frameworks file list ---
# Exactly what scripts/make_app.sh embeds: libsybdb for SQL Server, which the
# app links, libpq for psql and pg_restore, the OpenSSL pair both link, and
# LZ4 and Zstd for pg_restore. Sparkle.framework belongs there exactly when
# the main binary links it, which the Developer ID build does and the App
# Store build does not. Anything else would ship signed with the release
# identity without any check here having read it. The OpenSSL, LZ4 and Zstd
# file names carry the major release, which is read from the pins in deploy/,
# so moving a pin to another major release changes the expected name with it.
# The libpq and libsybdb names carry no release that deploy/ pins.
FRAMEWORKS_FAIL=""
# Prints the major release of the pin in deploy/$1, or nothing when the pin
# is missing or does not start with a number.
pin_major() {
    major="$(tr -d '[:space:]' 2>/dev/null < "deploy/$1" | cut -d. -f1 || true)"
    case "$major" in ''|*[!0-9]*) return 0 ;; esac
    printf '%s\n' "$major"
}
SSL_MAJOR="$(pin_major openssl-version.txt)"
LZ4_MAJOR="$(pin_major lz4-version.txt)"
ZSTD_MAJOR="$(pin_major zstd-version.txt)"
for pin in "openssl-version.txt:$SSL_MAJOR" "lz4-version.txt:$LZ4_MAJOR" "zstd-version.txt:$ZSTD_MAJOR"; do
    [ -n "${pin#*:}" ] || FRAMEWORKS_FAIL="$FRAMEWORKS_FAIL
  deploy/${pin%%:*} is missing or names no major release"
done
EXPECTED_FRAMEWORKS="libcrypto.$SSL_MAJOR.dylib liblz4.$LZ4_MAJOR.dylib libpq.5.dylib libssl.$SSL_MAJOR.dylib libsybdb.5.dylib libzstd.$ZSTD_MAJOR.dylib"
if dylib_loads "$BIN" | grep -q '^LC_[A-Z_]* @rpath/Sparkle\.framework/'; then
    EXPECTED_FRAMEWORKS="$EXPECTED_FRAMEWORKS Sparkle.framework"
fi
ACTUAL_FRAMEWORKS="$(ls -A "$APP/Contents/Frameworks" 2>/dev/null || true)"
# With --pull-request, a library whose only file in Contents/Frameworks
# carries another major release than its pin is expected under that file's
# name, and reported as a warning. A library with no file, or with files of
# two major releases, still fails below, as missing or unexpected.
MAJOR_WARN=""
if [ "$PULL_REQUEST" -eq 1 ]; then
    for pin in "libssl:$SSL_MAJOR:openssl" "libcrypto:$SSL_MAJOR:openssl" \
        "liblz4:$LZ4_MAJOR:lz4" "libzstd:$ZSTD_MAJOR:zstd"; do
        lib="${pin%%:*}"
        rest="${pin#*:}"
        major="${rest%%:*}"
        pin_file="deploy/${rest#*:}-version.txt"
        [ -n "$major" ] || continue
        found="$(printf '%s\n' "$ACTUAL_FRAMEWORKS" | grep -E "^$lib\.[0-9]+\.dylib\$" || true)"
        [ -n "$found" ] && [ "$(printf '%s\n' "$found" | grep -c .)" -eq 1 ] || continue
        [ "$found" != "$lib.$major.dylib" ] || continue
        expected=""
        for name in $EXPECTED_FRAMEWORKS; do
            [ "$name" = "$lib.$major.dylib" ] && name="$found"
            expected="$expected $name"
        done
        EXPECTED_FRAMEWORKS="${expected# }"
        MAJOR_WARN="$MAJOR_WARN
  Contents/Frameworks holds $found, but $pin_file pins major release $major ($lib.$major.dylib)"
    done
fi
for name in $EXPECTED_FRAMEWORKS; do
    printf '%s\n' "$ACTUAL_FRAMEWORKS" | grep -qxF "$name" || FRAMEWORKS_FAIL="$FRAMEWORKS_FAIL
  missing from Contents/Frameworks: $name"
done
while IFS= read -r name; do
    [ -n "$name" ] || continue
    case " $EXPECTED_FRAMEWORKS " in
        *" $name "*) ;;
        *) FRAMEWORKS_FAIL="$FRAMEWORKS_FAIL
  unexpected in Contents/Frameworks: $name" ;;
    esac
done <<EOF
$ACTUAL_FRAMEWORKS
EOF

FAIL=0
if [ -n "$LOAD_FAIL" ]; then
    echo "FAIL: library paths, install names or rpaths outside /usr/lib, /System/Library and the bundle:" >&2
    printf '%s\n' "$LOAD_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi
if [ -n "$WEAK_FAIL" ]; then
    echo "FAIL: weak imports in code built from C sources: each one must be confirmed as guarded, or the library rebuilt against its deployment target:" >&2
    printf '%s\n' "$WEAK_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi
if [ -n "$FRAMEWORKS_FAIL" ]; then
    echo "FAIL: Contents/Frameworks does not hold exactly what scripts/make_app.sh embeds:" >&2
    printf '%s\n' "$FRAMEWORKS_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi
if [ -n "$MAJOR_WARN" ]; then
    echo "WARNING: an embedded OpenSSL, LZ4 or Zstd is not the major release pinned in deploy/. Pull requests pass, but the release and App Store builds fail until the pin and the embedded library agree:" >&2
    printf '%s\n' "$MAJOR_WARN" | sed '/^$/d' >&2
    if [ "${GITHUB_ACTIONS:-}" = true ]; then
        echo "::warning title=Embedded library major release::An embedded OpenSSL, LZ4 or Zstd is not the major release pinned in deploy/; the release and App Store builds fail on it. See the step log."
    fi
fi
if [ "$FAIL" -eq 0 ]; then
    if [ -n "$MAJOR_WARN" ]; then
        echo "OK: library paths, weak imports and Contents/Frameworks, apart from the major releases warned about above"
    else
        echo "OK: library paths, weak imports and Contents/Frameworks"
    fi
fi
exit "$FAIL"
