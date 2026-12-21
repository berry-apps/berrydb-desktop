#!/bin/sh
# App size + runtime-dependency guard.
# The release .app must stay under the size limit below and link ONLY system
# frameworks and the Swift runtime — no bundled Electron/JVM/Qt or other foreign runtime
# (principle: native, zero runtime deps). Fails the build otherwise.
set -eu

# 200 MB for the app itself, plus 3 MB for the PostgreSQL client tools.
# Measured with `du -k` on the packaged bundle: psql 556 KB, pg_restore 268 KB,
# libpq 344 KB, liblz4 164 KB, libzstd 792 KB and three licence texts at 4 KB
# each, 2136 KB in all, rounded up to whole MB. The OpenSSL pair libpq links
# was already in Contents/Frameworks for FreeTDS.
LIMIT_MB=203
CONFIG=release
APP="dist/BerryDB.app"
BIN="$APP/Contents/MacOS/BerryDB"
HELPER="$APP/Contents/Helpers/berrydb-mcp"

# SKIP_BUILD=1 checks the bundle already on disk. The release pipeline sets it
# because release.sh has just built and signed that exact bundle, and rebuilding
# would both waste a full release compile and check a different artifact from the
# one being published.
if [ -n "${SKIP_BUILD:-}" ]; then
    echo "==> Checking the existing $APP (SKIP_BUILD=1)"
    [ -d "$APP" ] || { echo "FAIL: $APP does not exist — nothing to check" >&2; exit 1; }
else
    echo "==> Building release + packaging"
    # Only the versions Package.resolved pins (see check-resolved-pins.sh).
    bash "$(dirname "$0")/check-resolved-pins.sh"
    swift build -c "$CONFIG" --product BerryApp
    # make_app.sh requires the helpers; --product above builds only the app.
    swift build -c "$CONFIG" --product berrydb-mcp
    swift build -c "$CONFIG" --product berrydb-ssh-supervisor
    sh scripts/make_app.sh "$CONFIG"
fi

# --- Size ---
SIZE_KB=$(du -sk "$APP" | cut -f1)
SIZE_MB=$(( SIZE_KB / 1024 ))
echo "SIZE app=${SIZE_MB} MB (limit ${LIMIT_MB} MB)"

# --- Runtime dependencies ---
# Allow system dylibs (/usr/lib, /System/Library) and the Swift runtime
# (libswift*, including @rpath back-deploy shims). Anything else is a bundled
# foreign runtime and fails the guard.
# Strip the allowed lines (system dylibs + Swift runtime); whatever remains is
# a bundled foreign runtime. `|| true`: grep -v exits 1 when nothing remains.
# Sparkle (auto-update) and libsybdb (FreeTDS DB-Library, SQL Server,
# LGPL requires dynamic linking, not static) are the two sanctioned
# embedded exceptions, both signed and shipped inside the bundle; everything
# else still fails the guard.
FOREIGN=$(otool -L "$BIN" | tail -n +2 | awk '{print $1}' \
    | grep -v -e '^/usr/lib/' -e '^/System/Library/' -e 'libswift' -e 'Sparkle' -e 'libsybdb' || true)

# --- Bundled berrydb-mcp helper ---
# The settings pane offers agent setup only for a bundled helper, so a bundle
# without one ships a pane that cannot connect any agent. The helper only
# relays bytes to the app and runs in the App Sandbox, so it may link system
# libraries and nothing else: no driver, no embedded dylib from
# Contents/Frameworks, and no Homebrew path, which resolves only on the build
# machine. The Swift runtime in /usr/lib/swift is part of the OS and passes;
# a Swift back-deployment library loaded through @rpath does not, because the
# helper ships no copy of it. Swift 6.4.2 links one,
# @rpath/libswiftCompatibilitySpan.dylib, into the app for its macOS 15
# target (observed with otool -L); the helper links none.
HELPER_FAIL=""
if [ ! -f "$HELPER" ]; then
    HELPER_FAIL="  missing: Contents/Helpers/berrydb-mcp"
else
    HELPER_FOREIGN=$(otool -L "$HELPER" | tail -n +2 | awk '{print $1}' \
        | grep -v -e '^/usr/lib/' -e '^/System/Library/' || true)
    for dep in $HELPER_FOREIGN; do
        HELPER_FAIL="$HELPER_FAIL
  links $dep"
    done
fi

# --- Bundled berrydb-ssh-supervisor helper ---
# Tunnel routes that sign in with an RSA key, or reach a server that shares
# no algorithm with the in-process SwiftNIO SSH client, run /usr/bin/ssh
# under it. Without it such a route fails with an error naming the missing
# helper. It runs in the App Sandbox, inherited from the app, and is held to
# the same rule as berrydb-mcp: system libraries only.
SSH_SUPERVISOR="$APP/Contents/Helpers/berrydb-ssh-supervisor"
SSH_SUPERVISOR_FAIL=""
if [ ! -f "$SSH_SUPERVISOR" ]; then
    SSH_SUPERVISOR_FAIL="  missing: Contents/Helpers/berrydb-ssh-supervisor"
else
    for dep in $(otool -L "$SSH_SUPERVISOR" | tail -n +2 | awk '{print $1}' \
        | grep -v -e '^/usr/lib/' -e '^/System/Library/' || true); do
        SSH_SUPERVISOR_FAIL="$SSH_SUPERVISOR_FAIL
  links $dep"
    done
fi

# --- Bundled PostgreSQL client tools ---
# psql and pg_restore run inside the App Sandbox, where nothing outside the
# bundle is loadable, and a Homebrew path resolves only on the build machine.
# They may link system libraries and libpq/OpenSSL from Contents/Frameworks,
# nothing else. libreadline is named on its own because Homebrew's psql links
# it: GNU readline is GPL-3.0 and cannot ship in this app, so the tools are
# built from source without it (scripts/build-pg-tools.sh). Every other
# Mach-O in Helpers and Frameworks is held to the no-readline rule; where any
# of them may load a library from is checked further down.
PG_FAIL=""
for tool in psql pg_restore; do
    path="$APP/Contents/Helpers/$tool"
    if [ ! -f "$path" ]; then
        PG_FAIL="$PG_FAIL
  missing: Contents/Helpers/$tool"
        continue
    fi
    deps=$(otool -L "$path" | tail -n +2 | awk '{print $1}')
    for dep in $(printf '%s\n' "$deps" \
        | grep -v -e '^/usr/lib/' -e '^/System/Library/' -e '^@rpath/libpq\.' -e '^@rpath/libssl\.' -e '^@rpath/libcrypto\.' -e '^@rpath/liblz4\.' -e '^@rpath/libzstd\.' || true); do
        PG_FAIL="$PG_FAIL
  $tool links $dep"
    done
    for dep in $(printf '%s\n' "$deps" | grep '^@rpath/' || true); do
        [ -f "$APP/Contents/Frameworks/${dep#@rpath/}" ] || PG_FAIL="$PG_FAIL
  $tool links $dep, which is not in Contents/Frameworks"
    done
    otool -l "$path" | grep -qF 'path @executable_path/../Frameworks ' || PG_FAIL="$PG_FAIL
  $tool has no LC_RPATH @executable_path/../Frameworks"
done
for f in "$APP"/Contents/Helpers/* "$APP"/Contents/Frameworks/lib*.dylib; do
    [ -f "$f" ] || continue
    for dep in $(otool -L "$f" 2>/dev/null | tail -n +2 | awk '{print $1}' \
        | grep -e 'libreadline' || true); do
        PG_FAIL="$PG_FAIL
  ${f#"$APP"/} links $dep"
    done
done

# --- Load commands of every Mach-O in MacOS, Helpers and Frameworks ---
# Every library loaded as "<load command> <path>", one per line, read from
# otool -l. otool -L is not used here: for a universal binary, such as the
# ones Sparkle ships, it prints a header per architecture whose first field
# is the file's own absolute path.
dylib_loads() {
    otool -l "$1" | awk '
        /^ *cmd LC_(LOAD|LOAD_WEAK|REEXPORT|LAZY_LOAD|LOAD_UPWARD)_DYLIB$/ { cmd = $2; next }
        cmd != "" && /^ *name / { print cmd, $2; cmd = "" }'
}

MACHO_LIST="$(mktemp)"
trap 'rm -f "$MACHO_LIST"' EXIT
for dir in "$APP/Contents/MacOS" "$APP/Contents/Helpers" "$APP/Contents/Frameworks"; do
    [ -d "$dir" ] || continue
    find "$dir" -type f -print
done | while IFS= read -r f; do
    case "$(file -b "$f")" in *Mach-O*) printf '%s\n' "$f" ;; esac
done > "$MACHO_LIST"

# A library path outside the OS and the bundle resolves on the build machine
# only: a Homebrew prefix, /usr/local, or the prefix a library was built into
# from source. Paths are allowed, not refused, so a new prefix cannot slip
# through. @rpath and @loader_path resolve inside the bundle. No embedded code
# loads a library through @executable_path, which would resolve against
# whichever executable loaded the dylib (otool -l on the 1.2.1 App Store and
# 1.2.2 Developer ID bundles). LC_RPATH is not checked: the Swift toolchain
# writes an absolute rpath into its executables, after /usr/lib/swift.
LOAD_FAIL=""
# Code built here from C sources must not weak-import anything. Built against
# a newer SDK than its deployment target, a call to an API the older macOS
# lacks becomes a weak import: the symbol is null there, and calling it
# crashes (https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPFrameworks/Concepts/WeakLinking.html).
# None of these files carries one in the 1.2.1 and 1.2.2 bundles.
# The Swift executables and Sparkle.framework are exempt: the Swift compiler
# weak-links its overlays and weak-imports newer runtime entry points, and
# Sparkle weak-imports two libSystem symbols, all for code that checks
# availability before calling (nm -m on the same bundles). The weak symbols
# are read with nm -m, which reports every undefined symbol whose N_WEAK_REF
# flag ld set in the symbol table, and ships with every Xcode toolchain.
WEAK_FAIL=""
while IFS= read -r f; do
    rel="${f#"$APP"/}"
    loads="$(dylib_loads "$f")"
    for dep in $(printf '%s\n' "$loads" | awk 'NF {print $2}' | sort -u); do
        case "$dep" in
            /usr/lib/*|/System/Library/*|@rpath/*|@loader_path/*) ;;
            *) LOAD_FAIL="$LOAD_FAIL
  $rel links $dep" ;;
        esac
    done
    case "$rel" in
        Contents/MacOS/*|Contents/Helpers/berrydb-mcp|Contents/Helpers/berrydb-ssh-supervisor) continue ;;
        Contents/Frameworks/Sparkle.framework/*) continue ;;
    esac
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
# app links, libpq for psql and pg_restore, the OpenSSL pair both link,
# and LZ4 and Zstd for pg_restore. Sparkle.framework belongs there exactly
# when the main binary links it, which the Developer ID build does and the
# App Store build does not. Anything else would ship signed with the release
# identity without any check here having read it. The OpenSSL names carry
# the major release, so moving deploy/openssl-version.txt to another major
# changes them here too.
EXPECTED_FRAMEWORKS="libcrypto.4.dylib liblz4.1.dylib libpq.5.dylib libssl.4.dylib libsybdb.5.dylib libzstd.1.dylib"
if dylib_loads "$BIN" | grep -q ' @rpath/Sparkle\.framework/'; then
    EXPECTED_FRAMEWORKS="$EXPECTED_FRAMEWORKS Sparkle.framework"
fi
FRAMEWORKS_FAIL=""
ACTUAL_FRAMEWORKS="$(ls -A "$APP/Contents/Frameworks" 2>/dev/null || true)"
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

# --- LGPL notices ---
# libsybdb (FreeTDS DB-Library) is LGPL-2.1 and dynamically linked. Shipping the
# bundle without its licence texts is a licence violation, so this is a hard gate,
# not a warning. Conditional on the library actually being embedded: a build
# without FreeTDS linked owes no notice.
NOTICE_MISSING=""
FREETDS_MISMATCH=""
if otool -L "$BIN" | grep -q 'libsybdb'; then
    for notice in LGPL-2.1.txt NOTICE-FreeTDS.txt; do
        [ -f "$APP/Contents/Resources/$notice" ] || NOTICE_MISSING="$NOTICE_MISSING $notice"
    done

    # LGPL 6(a)/6(d) require offering the source of the exact version shipped, so
    # the version must be the one we publish a tarball for — not whatever Homebrew
    # happened to have linked on the build machine. Without this the shipped
    # version drifts silently every time upstream releases.
    PINNED="$(cat deploy/freetds-version.txt 2>/dev/null | tr -d '[:space:]')"
    EMBEDDED="$(strings "$APP/Contents/Frameworks/libsybdb.5.dylib" 2>/dev/null \
        | grep -oE 'freetds v[0-9]+\.[0-9]+(\.[0-9]+)?' | sed 's/freetds v//' | sort -u | head -1)"
    if [ -n "$PINNED" ] && [ "$PINNED" != "$EMBEDDED" ]; then
        FREETDS_MISMATCH="pinned=$PINNED embedded=${EMBEDDED:-none}"
    fi
fi

# --- Embedded dylib minimum-OS drift (see scripts/check-minos.sh) ---
# A dependency's bottle (freetds/libsybdb today, potentially others later) gets
# rebuilt by Homebrew against whatever macOS the build machine runs, which only
# ever moves forward, and can end up declaring a higher minimum OS than the app
# itself without anyone noticing (issue #8: `ld` warned about exactly this at
# build time and nothing failed the build on it).
MINOS_FAIL=0
sh "$(dirname "$0")/check-minos.sh" "$APP" || MINOS_FAIL=1

# --- Embedded OpenSSL, LZ4 and Zstd releases (see check-bundled-library-versions.sh) ---
# They come from Homebrew bottles that `brew update` moves, so each must be the
# release pinned in deploy/. The script also prints what it read, which puts
# the shipped versions in the build log.
LIBRARY_VERSIONS_FAIL=0
sh "$(dirname "$0")/check-bundled-library-versions.sh" "$APP" || LIBRARY_VERSIONS_FAIL=1

FAIL=0
if [ "$SIZE_KB" -gt $(( LIMIT_MB * 1024 )) ]; then
    echo "FAIL: app is ${SIZE_MB} MB, over the ${LIMIT_MB} MB target" >&2
    FAIL=1
fi
if [ -n "$FOREIGN" ]; then
    echo "FAIL: non-system runtime dependency linked (no Electron/JVM/Qt):" >&2
    echo "$FOREIGN" | sed 's/^/  /' >&2
    FAIL=1
fi
if [ -n "$HELPER_FAIL" ]; then
    echo "FAIL: the berrydb-mcp helper is missing or would not run on a user's Mac:" >&2
    printf '%s\n' "$HELPER_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi

if [ -n "$SSH_SUPERVISOR_FAIL" ]; then
    echo "FAIL: the berrydb-ssh-supervisor helper is missing or would not run on a user's Mac:" >&2
    printf '%s\n' "$SSH_SUPERVISOR_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi

if [ -n "$PG_FAIL" ]; then
    echo "FAIL: the bundled PostgreSQL tools are missing or would not run in the App Sandbox:" >&2
    printf '%s\n' "$PG_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi

if [ -n "$LOAD_FAIL" ]; then
    echo "FAIL: libraries loaded from outside /usr/lib, /System/Library, @rpath and @loader_path:" >&2
    printf '%s\n' "$LOAD_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi

if [ -n "$WEAK_FAIL" ]; then
    echo "FAIL: weak imports in code built from C sources, which crash on a macOS without the symbol:" >&2
    printf '%s\n' "$WEAK_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi

if [ -n "$FRAMEWORKS_FAIL" ]; then
    echo "FAIL: Contents/Frameworks does not hold exactly what scripts/make_app.sh embeds:" >&2
    printf '%s\n' "$FRAMEWORKS_FAIL" | sed '/^$/d' >&2
    FAIL=1
fi

if [ -n "$NOTICE_MISSING" ]; then
    echo "FAIL: bundle links libsybdb (LGPL-2.1) but is missing licence texts:" >&2
    for n in $NOTICE_MISSING; do echo "  Contents/Resources/$n" >&2; done
    FAIL=1
fi

if [ -n "$FREETDS_MISMATCH" ]; then
    echo "FAIL: shipped FreeTDS is not the pinned version ($FREETDS_MISMATCH)." >&2
    echo "  Either 'brew upgrade freetds' to match, or bump deploy/freetds-version.txt" >&2
    echo "  and publish the matching source tarball with the next release." >&2
    FAIL=1
fi

if [ "$MINOS_FAIL" -ne 0 ]; then
    FAIL=1
fi

if [ "$LIBRARY_VERSIONS_FAIL" -ne 0 ]; then
    FAIL=1
fi

if [ "$FAIL" -eq 0 ]; then
    echo "OK: size + runtime deps within targets"
else
    exit 1
fi
