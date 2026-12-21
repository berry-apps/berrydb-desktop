#!/bin/sh
# Records which OpenSSL, LZ4 and Zstandard releases a bundle embeds, and fails
# when one is not the release pinned in deploy/openssl-version.txt,
# deploy/lz4-version.txt or deploy/zstd-version.txt.
#
# These libraries come from Homebrew bottles on the build machine (OpenSSL
# through FreeTDS's libsybdb, which libpq is also built against; LZ4 and Zstd
# through pg_restore), and `brew update` moves them to whatever Homebrew holds
# that day. Without a pin, a release ships a patch level nobody chose and
# nobody recorded. A failure here means Homebrew moved: review that release's
# notes and security advisories, then update the pin in the same change.
#
# The version is read from the embedded file itself, never from Homebrew:
#   OpenSSL  the "OpenSSL <version> <date>" string libcrypto compiles in. Its
#            dylib version is only the major (4.0.0 for every OpenSSL 4.x).
#            libssl carries no version string. Its dylib version must equal
#            libcrypto's, which detects only a libssl from another major
#            release: a libssl 4.0.x beside a libcrypto 4.1.1 passes here.
#            What ties libssl to libcrypto's release is scripts/make_app.sh,
#            which fails unless both are copied from the same OpenSSL
#            directory (scripts/check-embed-source.sh).
# For each embedded file the log also records its SHA-256 and LC_UUID, which
# identify the exact build when a version number does not.
#   LZ4/Zstd the dylib's current version, which both projects set to the full
#            release number, and which must also appear as the version string
#            the library compiles in (LZ4_versionString, ZSTD_versionString).
# Verified against Homebrew's openssl@4 4.1.1, lz4 1.11.1 and zstd 1.6.0 with
# otool -l and strings.
#
# Each library is checked only when the bundle embeds it. Pins are read from
# deploy/ under the current directory, as scripts/check-size.sh reads the
# FreeTDS pin.
#
# Usage: scripts/check-bundled-library-versions.sh [path/to/Foo.app]   (default: dist/BerryDB.app)
set -eu

APP="${1:-dist/BerryDB.app}"
FW="$APP/Contents/Frameworks"
FAIL=0

problem() { echo "FAIL: $*" >&2; FAIL=1; }

# The files in Contents/Frameworks named <prefix>[.N...].dylib, one per line.
libs() {
    [ -d "$FW" ] || return 0
    for f in "$FW"/"$1"*.dylib; do
        [ -f "$f" ] || continue
        case "$(basename "$f")" in
            "$1".dylib) echo "$f" ;;
            "$1".*.dylib)
                rest="${f##*/}"; rest="${rest#"$1".}"; rest="${rest%.dylib}"
                printf '%s\n' "$rest" | grep -Eqx '[0-9]+(\.[0-9]+)*' && echo "$f" ;;
        esac
    done
}

count() { [ -z "$1" ] && echo 0 || printf '%s\n' "$1" | wc -l | tr -d ' '; }
names() { [ -z "$1" ] && echo none || printf '%s\n' "$1" | sed 's#.*/##' | tr '\n' ' ' | sed 's/ $//'; }

# The current version recorded in the dylib's own LC_ID_DYLIB.
dylib_version() {
    otool -l "$1" | awk '/cmd LC_ID_DYLIB/ { id = 1; next } id && /current version/ { print $3; exit }'
}

# Prints the library's load commands as otool -L shows them (its own install
# name and versions first, then what it links), its SHA-256 and its LC_UUID.
record() { # record <label> <file>
    echo "==> $1: ${2#"$APP"/}"
    otool -L "$2" | tail -n +2
    echo "    sha256: $(shasum -a 256 "$2" | cut -d' ' -f1)"
    echo "    uuid: $(otool -l "$2" | awk '/cmd LC_UUID/ { u = 1; next } u && /uuid/ { print $2; exit }')"
}

compare() { # compare <pin name> <label> <embedded version>
    pin_file="deploy/$1-version.txt"
    if [ ! -s "$pin_file" ]; then
        problem "$2 $3 is embedded, but $pin_file does not pin a version"
        return
    fi
    pinned="$(tr -d '[:space:]' < "$pin_file")"
    echo "EMBEDDED $1 $3 (pinned $pinned)"
    [ "$3" = "$pinned" ] \
        || problem "embedded $2 is $3; $pin_file pins $pinned. Review that release's notes and security advisories, then update $pin_file in the same change"
}

# --- OpenSSL --------------------------------------------------------------------
CRYPTO="$(libs libcrypto)"
SSL="$(libs libssl)"
if [ -z "$CRYPTO$SSL" ]; then
    echo "OpenSSL: not embedded"
else
    [ "$(count "$CRYPTO")" = 1 ] \
        || problem "expected one libcrypto in Contents/Frameworks, found: $(names "$CRYPTO")"
    [ "$(count "$SSL")" -le 1 ] \
        || problem "expected at most one libssl in Contents/Frameworks, found: $(names "$SSL")"
    if [ "$(count "$CRYPTO")" = 1 ]; then
        record OpenSSL "$CRYPTO"
        TEXTS="$(strings -a "$CRYPTO" | grep -E '^OpenSSL [0-9]+\.[0-9]+\.[0-9]+' || true)"
        printf '%s\n' "$TEXTS" | sed '/^$/d; s/^/    version string: /'
        VERSIONS="$(printf '%s\n' "$TEXTS" | sed -nE 's/^OpenSSL ([0-9]+\.[0-9]+\.[0-9]+[a-z]?)([^0-9].*)?$/\1/p' | sort -u)"
        if [ "$(count "$VERSIONS")" = 1 ]; then
            compare openssl OpenSSL "$VERSIONS"
        else
            problem "${CRYPTO#"$APP"/} carries no single \"OpenSSL <version>\" string (found: $(names "$VERSIONS")), so the embedded OpenSSL release is unknown"
        fi
        if [ "$(count "$SSL")" = 1 ]; then
            record OpenSSL "$SSL"
            [ "$(dylib_version "$SSL")" = "$(dylib_version "$CRYPTO")" ] \
                || problem "${SSL#"$APP"/} has dylib version $(dylib_version "$SSL") and ${CRYPTO#"$APP"/} $(dylib_version "$CRYPTO"); they come from different OpenSSL major releases"
        fi
    fi
fi

# --- LZ4 and Zstandard ----------------------------------------------------------
check_versioned() { # check_versioned <pin name> <label> <file prefix>
    found="$(libs "$3")"
    if [ -z "$found" ]; then
        echo "$2: not embedded"
        return
    fi
    if [ "$(count "$found")" != 1 ]; then
        problem "expected one $3 in Contents/Frameworks, found: $(names "$found")"
        return
    fi
    record "$2" "$found"
    version="$(dylib_version "$found")"
    echo "    dylib current version: ${version:-none}"
    if [ -z "$version" ] || ! strings -a "$found" | grep -qxF "$version"; then
        problem "${found#"$APP"/} has dylib version ${version:-none}, which it does not carry as its version string, so the embedded $2 release is unknown"
        return
    fi
    compare "$1" "$2" "$version"
}
check_versioned lz4 LZ4 liblz4
check_versioned zstd Zstd libzstd

if [ "$FAIL" -ne 0 ]; then
    exit 1
fi
echo "OK: embedded OpenSSL, LZ4 and Zstd are the pinned releases"
