#!/bin/sh
# Builds the C libraries the app embeds (OpenSSL, FreeTDS's libsybdb, LZ4 and
# Zstandard) from their official source releases into one prefix, then checks
# the result against what the bundle links. The release and App Store builds
# embed these libraries and no others: deploy/release.sh and
# deploy/app-store.sh run this script with --ensure and pass the prefix on as
# BERRYDB_NATIVE_LIBS, which Package.swift, scripts/build-pg-tools.sh and
# scripts/make_app.sh read. .github/workflows/native-libs-pilot.yml also
# builds them with other Xcode versions.
#
# Inputs, all pinned in deploy/:
#   <name>-version.txt     the release, as the bundle checks already read it
#   <name>-source.sha256   the SHA-256 of that release's tarball, one
#                          "<sha256>  <file>" line per version, as shasum
#                          prints it. A download with another digest is
#                          deleted and the script fails.
#   freetds-routing.patch  this project's one change to FreeTDS, applied to
#                          the verified source. Its header says why it is
#                          there and when it goes. The script fails where it
#                          does not apply exactly.
# Every pin is validated before anything is downloaded. A tarball that lies in
# the folder above scripts/ is taken instead of a download, under the same
# digest check. The App Store variant carries this script with such a tarball of
# FreeTDS, named freetds-<version>-library.tar.bz2: the release without its
# files under the GPL (scripts/fetch-freetds-source.sh), none of which this
# build compiles.
#
# The build:
#   - arm64 only, MACOSX_DEPLOYMENT_TARGET=15.0 (the app's minimum, Package.swift
#     platforms), and -Werror=unguarded-availability-new on every compile, so
#     an API newer than macOS 15 in the SDK fails the build instead of
#     becoming a weak import that crashes on macOS 15. PostgreSQL's configure
#     adds the same flag for the same reason (configure.ac of REL_19_0).
#   - runs under `env -i` with PATH=/usr/bin:/bin:/usr/sbin:/sbin and Xcode's
#     tools, so a Homebrew OpenSSL, pkg-config or perl on the runner cannot be
#     picked up; any /opt/homebrew path in a configure log fails the build.
#   - OpenSSL's openssldir and FreeTDS's sysconfdir point under /var/empty,
#     which macOS keeps empty and owned by root: neither library then reads
#     an openssl.cnf or freetds.conf another user or a package manager could
#     place on the machine. The script checks that before building.
#   - stages every install under a temporary DESTDIR and moves the prefix into
#     place only after all four built, so a failed build leaves no prefix.
#
# The checks after the build (also available alone with --check):
#   - otool -L of each library equals the 1.2.1 bundle's once the prefix is
#     read as @rpath (scripts/make_app.sh rewrites it so when it embeds):
#     libsybdb links Kerberos.framework, libssl, libcrypto, /usr/lib/libiconv.2
#     and libSystem; libssl links libcrypto and libSystem; the others libSystem.
#     FreeTDS always builds libct next to libsybdb (src/Makefile.am); the
#     bundle does not embed it, and it must link what libsybdb links;
#   - libsybdb converts character sets with the system iconv: it imports
#     iconv_open and does not carry the "Using trivial iconv" log message,
#     which only FreeTDS's built-in converter (src/replacements/iconv.c,
#     compiled when config.h lacks HAVE_ICONV) contains;
#   - every Mach-O is arm64 only, declares minos exactly 15.0 and has no weak
#     import (the 1.2.1 bundle has none);
#   - libsybdb exports _dbopen, which the app imports and FreeTDS compiles only
#     with --enable-sybase-compat (src/dblib/Makefile.am), and imports
#     gss_init_sec_context, which it does only when Kerberos is enabled;
#   - libsybdb exports _tds_refuses_routing, which freetds-routing.patch adds;
#   - the version strings equal the pins, read as
#     scripts/check-bundled-library-versions.sh and scripts/check-size.sh read
#     them from the bundle.
#
# Usage:  scripts/build-native-libs.sh <prefix>          build into a new prefix, then check it
#         scripts/build-native-libs.sh --ensure          print the prefix for the pins, built if needed
#         scripts/build-native-libs.sh --key             print what names that prefix
#         scripts/build-native-libs.sh --check <prefix>  only check an existing prefix
#         scripts/build-native-libs.sh --fetch <dir>     only download and verify the tarballs
#         scripts/build-native-libs.sh --check-pins      only validate the pins (offline)
# <prefix> is an absolute path that does not exist yet, of letters, digits and
# . _ + - / only: it becomes the libraries' install names and is passed to
# make, which splits words on spaces.
#
# --ensure uses .build-native-libs/<key> in the repository, where <key> is a
# digest of this script, of the patch and of every pinned version and SHA-256,
# so another pin is another prefix. After its checks a build writes the SHA-256 of each
# library to <prefix>/libraries.sha256. A prefix is used again only while the
# libraries match that list, and scripts/check-embed-source.sh compares each
# one with it again when it is copied into the app. The verified FreeTDS
# tarball stays beside the list, so that scripts/fetch-freetds-source.sh need
# not download it again. The key leaves out the
# compiler; delete the folder to build with another one.
# .build-native-libs/current points to the prefix used last (shim.h of
# CFreeTDS reads it).
#
# Environment: BERRYDB_NATIVE_JOBS sets make's parallelism (default: the
# number of CPUs). BERRYDB_NATIVE_LOG_DIR, when set, receives the configure
# and build logs, whether the build succeeds or not.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LIBS="openssl freetds lz4 zstd"
MIN_MACOS=15.0
AVAILABILITY_FLAG=-Werror=unguarded-availability-new
OPENSSLDIR=/var/empty/berrydb-openssl
FREETDS_SYSCONFDIR=/var/empty/berrydb-freetds
FREETDS_PATCH=deploy/freetds-routing.patch
CLEAN_PATH=/usr/bin:/bin:/usr/sbin:/sbin

fail() { echo "FAIL: $*" >&2; exit 1; }
usage() {
    echo "usage: scripts/build-native-libs.sh <prefix> | --ensure | --key | --check <prefix> | --fetch <dir> | --check-pins" >&2
    exit 2
}

# Sets R_VERSION, R_TARBALL, R_URL and R_DIGEST for library $1 from its pins,
# or fails. Every URL is the project's own release download.
resolve() {
    version_file="deploy/$1-version.txt"
    digest_file="deploy/$1-source.sha256"
    [ -s "$ROOT/$version_file" ] || fail "$version_file is missing or empty"
    R_VERSION="$(tr -d '[:space:]' < "$ROOT/$version_file")"
    printf '%s\n' "$R_VERSION" | grep -Eqx '[0-9]+(\.[0-9]+)+' \
        || fail "$version_file holds '$R_VERSION', not a dotted version number"
    case "$1" in
        openssl)
            R_TARBALL="openssl-$R_VERSION.tar.gz"
            R_URL="https://github.com/openssl/openssl/releases/download/openssl-$R_VERSION/$R_TARBALL" ;;
        freetds)
            R_TARBALL="freetds-$R_VERSION.tar.bz2"
            R_URL="https://www.freetds.org/files/stable/$R_TARBALL"
            [ ! -f "$ROOT/freetds-$R_VERSION-library.tar.bz2" ] || R_TARBALL="freetds-$R_VERSION-library.tar.bz2" ;;
        lz4)
            R_TARBALL="lz4-$R_VERSION.tar.gz"
            R_URL="https://github.com/lz4/lz4/releases/download/v$R_VERSION/$R_TARBALL" ;;
        zstd)
            R_TARBALL="zstd-$R_VERSION.tar.gz"
            R_URL="https://github.com/meta/zstd/releases/download/v$R_VERSION/$R_TARBALL" ;;
        *) fail "unknown library $1" ;;
    esac
    [ -f "$ROOT/$digest_file" ] || fail "$digest_file is missing; add the SHA-256 of $R_URL"
    R_DIGEST="$(awk -v f="$R_TARBALL" '$1 !~ /^#/ && $2 == f {print $1}' "$ROOT/$digest_file")"
    [ -n "$R_DIGEST" ] || fail "$digest_file has no digest for $R_TARBALL; add the SHA-256 of $R_URL"
    [ "$(printf '%s\n' "$R_DIGEST" | wc -l | tr -d ' ')" = 1 ] \
        || fail "$digest_file has more than one digest for $R_TARBALL"
    printf '%s\n' "$R_DIGEST" | grep -Eqx '[0-9a-f]{64}' \
        || fail "$digest_file has '$R_DIGEST' for $R_TARBALL, not a SHA-256 digest"
}

check_pins() {
    for lib in $LIBS; do resolve "$lib"; done
    [ -s "$ROOT/$FREETDS_PATCH" ] || fail "$FREETDS_PATCH is missing or empty"
}

pinned_version() { resolve "$1"; echo "$R_VERSION"; }

PARTIAL=""
WORK=""
LOG_DIR="${BERRYDB_NATIVE_LOG_DIR:-}"
cleanup() {
    [ -z "$PARTIAL" ] || rm -f "$PARTIAL"
    [ -n "$WORK" ] || return 0
    if [ -n "$LOG_DIR" ] && [ -d "$WORK/logs" ]; then
        mkdir -p "$LOG_DIR"
        cp "$WORK"/logs/* "$LOG_DIR"/ 2>/dev/null || true
        for log in "$WORK"/src/*/config.log; do
            [ -f "$log" ] && cp "$log" "$LOG_DIR/$(basename "$(dirname "$log")")-config.log"
        done
    fi
    rm -rf "$WORK"
}
trap cleanup EXIT

# Puts each pinned tarball into $1, from $ROOT or else from its project, and
# keeps it only when its digest is the pinned one and every entry lies under the directory the release is named
# after. All pins are validated first, so a bad pin downloads nothing.
fetch_all() {
    check_pins
    for lib in $LIBS; do
        resolve "$lib"
        PARTIAL="$1/$R_TARBALL.partial"
        from="$ROOT/$R_TARBALL"
        if [ -f "$from" ]; then
            cp "$from" "$PARTIAL"
        else
            from="$R_URL"
            curl -fsSL --proto '=https' --proto-redir '=https' -o "$PARTIAL" "$R_URL" \
                || fail "downloading $R_URL failed"
        fi
        actual="$(shasum -a 256 "$PARTIAL" | awk '{print $1}')"
        [ "$actual" = "$R_DIGEST" ] \
            || fail "$R_TARBALL from $from has SHA-256 $actual, not the $R_DIGEST pinned in deploy/$lib-source.sha256"
        top="$lib-$R_VERSION"
        entries="$(tar -tf "$PARTIAL" 2>/dev/null)" || fail "$R_TARBALL is not a tar archive"
        [ -n "$entries" ] || fail "$R_TARBALL is an empty archive"
        outside="$(printf '%s\n' "$entries" | grep -v -e "^$top/" -e "^$top\$" || true)"
        [ -z "$outside" ] || fail "$R_TARBALL has entries outside $top/: $(printf '%s\n' "$outside" | head -3 | tr '\n' ' ')"
        ! printf '%s\n' "$entries" | grep -Eq '(^|/)\.\.(/|$)' || fail "$R_TARBALL has an entry with a .. component"
        mv "$PARTIAL" "$1/$R_TARBALL"
        PARTIAL=""
        echo "fetched $R_TARBALL from $from, SHA-256 $actual (pinned)"
    done
}

# --- Checks on a built prefix ---------------------------------------------------

# The pipes below send grep's output to /dev/null rather than use grep -q,
# which exits at the first match and makes strings or nm fail writing the rest.
PROBLEMS=0
problem() { echo "FAIL: $*" >&2; PROBLEMS=1; }

# Every LC_BUILD_VERSION / LC_VERSION_MIN_MACOSX minimum in a Mach-O, one per
# line, read as scripts/check-minos.sh reads them.
minos_values() {
    otool -l "$1" 2>/dev/null | awk '
        /LC_BUILD_VERSION/      { mode = "bv"; next }
        /LC_VERSION_MIN_MACOSX/ { mode = "vm"; next }
        mode == "bv" && /^ *minos/   { print $2; mode = ""; next }
        mode == "vm" && /^ *version/ { print $2; mode = ""; next }
    '
}

dylib_version() {
    otool -l "$1" | awk '/cmd LC_ID_DYLIB/ { id = 1; next } id && /current version/ { print $3; exit }'
}

# The libraries a dylib links, without its own install name, with the prefix's
# lib/ read as @rpath/, sorted.
linked() { # linked <prefix> <file>
    own="$(otool -D "$2" | tail -n +2)"
    otool -L "$2" | tail -n +2 | awk '{print $1}' | grep -vxF "$own" \
        | awk -v p="$1/lib/" 'index($0, p) == 1 { print "@rpath/" substr($0, length(p) + 1); next } { print }' \
        | sort
}

expect_links() { # expect_links <prefix> <file name> <expected library>...
    prefix="$1"; name="$2"; shift 2
    file="$prefix/lib/$name"
    actual="$(linked "$prefix" "$file")"
    expected="$(printf '%s\n' "$@" | sort)"
    echo "==> lib/$name links:"
    printf '%s\n' "$actual" | sed 's/^/    /'
    [ "$actual" = "$expected" ] \
        || problem "lib/$name links [$(printf '%s' "$actual" | tr '\n' ' ')], expected [$(printf '%s' "$expected" | tr '\n' ' ')]"
    own="$(otool -D "$file" | tail -n +2)"
    [ "$own" = "$prefix/lib/$name" ] || problem "lib/$name has install name $own, expected $prefix/lib/$name"
}

check_prefix() {
    prefix="$1"
    check_pins
    v_openssl="$(pinned_version openssl)"; v_freetds="$(pinned_version freetds)"
    v_lz4="$(pinned_version lz4)"; v_zstd="$(pinned_version zstd)"
    ssl_major="${v_openssl%%.*}"; lz4_major="${v_lz4%%.*}"; zstd_major="${v_zstd%%.*}"
    crypto="libcrypto.$ssl_major.dylib"; ssl="libssl.$ssl_major.dylib"
    sybdb=libsybdb.5.dylib; ct=libct.4.dylib
    lz4="liblz4.$lz4_major.dylib"; zstd="libzstd.$zstd_major.dylib"

    for name in "$crypto" "$ssl" "$sybdb" "$ct" "$lz4" "$zstd"; do
        [ -f "$prefix/lib/$name" ] || fail "$prefix/lib/$name was not built"
    done

    for name in "$sybdb" "$ct"; do
        expect_links "$prefix" "$name" \
            /System/Library/Frameworks/Kerberos.framework/Versions/A/Kerberos \
            "@rpath/$ssl" "@rpath/$crypto" /usr/lib/libiconv.2.dylib /usr/lib/libSystem.B.dylib
    done
    expect_links "$prefix" "$ssl" "@rpath/$crypto" /usr/lib/libSystem.B.dylib
    expect_links "$prefix" "$crypto" /usr/lib/libSystem.B.dylib
    expect_links "$prefix" "$lz4" /usr/lib/libSystem.B.dylib
    expect_links "$prefix" "$zstd" /usr/lib/libSystem.B.dylib

    machos=0
    for file in $(find "$prefix" -type f | sort); do
        file -b "$file" | grep -q '^Mach-O' || continue
        machos=$((machos + 1))
        rel="${file#"$prefix"/}"
        archs="$(lipo -archs "$file" 2>/dev/null || true)"
        [ "$archs" = arm64 ] || problem "$rel has architectures '$archs', expected arm64 only"
        minos="$(minos_values "$file" | sort -u | tr '\n' ' ' | sed 's/ $//')"
        [ "$minos" = "$MIN_MACOS" ] || problem "$rel declares minos '${minos:-none}', expected $MIN_MACOS"
        # The tools' output is captured first, so a failing nm or strings
        # is a problem rather than an empty, passing result.
        if undefined="$(nm -m -u "$file")"; then
            weak="$(printf '%s\n' "$undefined" | grep '(undefined) weak external' || true)"
            [ -z "$weak" ] || problem "$rel has weak imports: $(printf '%s\n' "$weak" | awk '{print $4}' | tr '\n' ' ')"
        else
            problem "nm -m -u failed on $rel"
        fi
        if text="$(strings -a "$file")"; then
            ! printf '%s\n' "$text" | grep -F /opt/homebrew >/dev/null || problem "$rel contains a /opt/homebrew path"
        else
            problem "strings failed on $rel"
        fi
        echo "    $rel: arm64, minos $minos, checked for weak imports and /opt/homebrew paths"
    done
    [ "$machos" -gt 0 ] || problem "no Mach-O file under $prefix"

    nm -gU "$prefix/lib/$sybdb" | awk '$NF == "_dbopen" { found = 1 } END { exit !found }' \
        || problem "lib/$sybdb does not export _dbopen; FreeTDS was configured without --enable-sybase-compat"
    nm -u "$prefix/lib/$sybdb" | grep -x '_gss_init_sec_context' >/dev/null \
        || problem "lib/$sybdb does not import gss_init_sec_context; FreeTDS was built without Kerberos (ENABLE_KRB5)"
    nm -gU "$prefix/lib/$sybdb" | awk '$NF == "_tds_refuses_routing" { found = 1 } END { exit !found }' \
        || problem "lib/$sybdb does not export _tds_refuses_routing; FreeTDS was built without $FREETDS_PATCH"
    # With HAVE_ICONV, FreeTDS's tds_sys_iconv_open is a macro for iconv_open
    # (include/freetds/tds/iconv.h); without it, src/replacements/iconv.c
    # defines its own and logs "Using trivial iconv" on first use.
    nm -u "$prefix/lib/$sybdb" | grep -x '_iconv_open' >/dev/null \
        || problem "lib/$sybdb does not import iconv_open; FreeTDS was built with its own iconv instead of /usr/lib/libiconv.2"
    sybdb_text="$(strings -a "$prefix/lib/$sybdb")" || problem "strings failed on lib/$sybdb"
    ! printf '%s\n' "$sybdb_text" | grep -F 'Using trivial iconv' >/dev/null \
        || problem "lib/$sybdb contains FreeTDS's built-in iconv (src/replacements/iconv.c); configure did not define HAVE_ICONV"

    freetds="$(strings -a "$prefix/lib/$sybdb" | grep -oE 'freetds v[0-9]+\.[0-9]+(\.[0-9]+)?' | sed 's/freetds v//' | sort -u | tr '\n' ' ' | sed 's/ $//')"
    echo "    FreeTDS version string: ${freetds:-none} (pinned $v_freetds)"
    [ "$freetds" = "$v_freetds" ] || problem "lib/$sybdb carries FreeTDS version '${freetds:-none}', pinned $v_freetds"
    strings -a "$prefix/lib/$sybdb" | grep -F "$FREETDS_SYSCONFDIR" >/dev/null \
        || problem "lib/$sybdb does not name $FREETDS_SYSCONFDIR as its configuration directory"

    openssl="$(strings -a "$prefix/lib/$crypto" | sed -nE 's/^OpenSSL ([0-9]+\.[0-9]+\.[0-9]+[a-z]?)([^0-9].*)?$/\1/p' | sort -u | tr '\n' ' ' | sed 's/ $//')"
    echo "    OpenSSL version string: ${openssl:-none} (pinned $v_openssl)"
    [ "$openssl" = "$v_openssl" ] || problem "lib/$crypto carries OpenSSL version '${openssl:-none}', pinned $v_openssl"
    strings -a "$prefix/lib/$crypto" | grep -xF "OPENSSLDIR: \"$OPENSSLDIR\"" >/dev/null \
        || problem "lib/$crypto does not report OPENSSLDIR \"$OPENSSLDIR\""
    [ "$(dylib_version "$prefix/lib/$ssl")" = "$(dylib_version "$prefix/lib/$crypto")" ] \
        || problem "lib/$ssl and lib/$crypto have different dylib versions"

    for pair in "$lz4 $v_lz4" "$zstd $v_zstd"; do
        name="${pair% *}"; pinned="${pair#* }"
        version="$(dylib_version "$prefix/lib/$name")"
        echo "    $name current version: ${version:-none} (pinned $pinned)"
        [ "$version" = "$pinned" ] || problem "lib/$name has dylib version '${version:-none}', pinned $pinned"
        strings -a "$prefix/lib/$name" | grep -xF "$pinned" >/dev/null \
            || problem "lib/$name does not carry $pinned as its version string"
    done

    [ "$PROBLEMS" -eq 0 ] || exit 1
    echo "OK: under $prefix, $sybdb, $ssl, $crypto, $lz4 and $zstd link what the bundle links and $ct links what $sybdb links; all $machos Mach-O files are arm64 with minos $MIN_MACOS and no weak imports; the libraries carry the pinned versions"
}

# --- Build ----------------------------------------------------------------------

# Runs a build command with only the variables it needs, logging to $1.
run_logged() { # run_logged <log name> [NAME=value...] <command>...
    log="$WORK/logs/$1"; shift
    env -i HOME="$HOME" PATH="$CLEAN_PATH" TMPDIR="$WORK/tmp" LC_ALL=C \
        DEVELOPER_DIR="$DEVELOPER" MACOSX_DEPLOYMENT_TARGET="$MIN_MACOS" "$@" >>"$log" 2>&1 \
        || { tail -40 "$log" >&2; fail "$(basename "$log"): $* failed"; }
}

# Fails unless a compile in the log used the availability flag and an
# optimisation level; prints one such line as the record of the flags used.
compile_flags() { # compile_flags <library> <log name>
    line="$(awk -v flag="$AVAILABILITY_FLAG" '
        !found && / -c / && index($0, flag) && / -O[23s]( |$)/ { print; found = 1 }' "$WORK/logs/$2")"
    [ -n "$line" ] || fail "$1: no compile in $2 used both $AVAILABILITY_FLAG and an optimisation level"
    echo "$1 compile: $(printf '%s' "$line" | cut -c1-400)"
}

source_dir() { resolve "$1"; echo "$WORK/src/$1-$R_VERSION"; }

no_homebrew() { # no_homebrew <library> <file>
    ! grep -q /opt/homebrew "$2" || fail "$1: $(basename "$2") mentions /opt/homebrew: $(grep -m3 /opt/homebrew "$2" | tr '\n' ' ')"
}

build() {
    PREFIX="$1"
    STAGE="$WORK/stage"
    S="$STAGE$PREFIX"
    mkdir -p "$WORK/tarballs" "$WORK/src" "$WORK/tmp" "$WORK/logs" "$STAGE"
    fetch_all "$WORK/tarballs"
    for lib in $LIBS; do
        resolve "$lib"
        tar -xf "$WORK/tarballs/$R_TARBALL" -C "$WORK/src"
    done
    # Before the first compile, so that a patch which no longer fits fails at
    # once. -F 0 takes no hunk whose surrounding lines differ, and -N none
    # that is in the source already.
    cd "$(source_dir freetds)"
    run_logged freetds-patch.log /usr/bin/patch -p1 -F 0 -N -i "$ROOT/$FREETDS_PATCH"

    # OpenSSL. /usr/bin/perl, not a Homebrew perl, runs Configure; the flags
    # go to Configure as arguments because a CFLAGS variable would replace the
    # target's -O3. no-legacy and no-module: the bundle embeds no provider
    # module, so the legacy algorithms and module loading are left out.
    # enable-ec_nistp_64_gcc_128 is in Homebrew's openssl@4 formula, which
    # built the libcrypto shipped up to 1.3.0; dropping it would slow P-224 and
    # P-521 (P-256 uses the nistz256 assembly on arm64 either way,
    # crypto/ec/ec_curve.c of openssl-4.1.1).
    cd "$(source_dir openssl)"
    run_logged openssl-configure.log /usr/bin/perl ./Configure darwin64-arm64 \
        shared no-apps no-docs no-tests no-legacy no-module enable-ec_nistp_64_gcc_128 \
        --prefix="$PREFIX" --openssldir="$OPENSSLDIR" --libdir=lib "$AVAILABILITY_FLAG"
    run_logged openssl-configdata.log /usr/bin/perl configdata.pm -d
    no_homebrew OpenSSL "$WORK/logs/openssl-configdata.log"
    run_logged openssl-build.log make -j "$JOBS"
    compile_flags OpenSSL openssl-build.log
    # install_sw: libraries and headers only. `install` would also write
    # openssl.cnf into openssldir.
    run_logged openssl-install.log make install_sw DESTDIR="$STAGE"

    # FreeTDS. --with-openssl makes a failed OpenSSL link test an error
    # instead of a build without TLS; OPENSSL_CFLAGS and OPENSSL_LIBS take the
    # place of pkg-config, and PKG_CONFIG_LIBDIR keeps any pkg-config that is
    # found to this OpenSSL. --enable-krb5 only searches for GSSAPI and
    # builds without it when the search fails, so config.h is checked.
    # CFLAGS keeps autoconf's default -O2, which setting it would drop.
    #
    # am_cv_func_iconv_works=yes works around a configure check that rejects
    # the iconv of macOS 14.4 and later. FreeTDS 1.6.5's configure takes the
    # "checking for working iconv" test from gnulib's m4/iconv.m4, which
    # since gnulib commit bab130878fe57086921fa7024d328341758ed453
    # ("iconv: Reject the broken macOS 14.4 iconv implementation") fails when
    # converting U+0142 from UTF-8 to ISO-8859-1 returns 0: Apple's iconv
    # writes "l" instead of failing with EILSEQ. The gnulib maintainer
    # rejects that iconv on purpose and recommends GNU libiconv instead
    # (https://lists.gnu.org/archive/html/bug-gnulib/2024-05/msg00375.html).
    # configure then leaves HAVE_ICONV undefined without an error, and
    # FreeTDS compiles its own converter (src/replacements/iconv.c), which
    # handles only ISO-8859-1, ASCII, CP1252, UTF-16, UCS-4 and UTF-8, so
    # text in a server collation on another code page could not be read.
    # Homebrew sets the same variable for every formula on macOS 14 and later
    # (https://github.com/Homebrew/brew/blob/bc9d20f4fef149e83bb30406d5c95d22a49511bd/Library/Homebrew/extend/os/mac/extend/ENV/super.rb#L133-L140),
    # which is why the libsybdb shipped up to 1.3.0 links /usr/lib/libiconv.2.
    # Reported upstream as https://github.com/FreeTDS/freetds/issues/766.
    # Trade-off: Apple's iconv transliterates some characters the target
    # code page lacks and reports success. That affects only conversion on
    # the client into the server's code page, that is char and varchar RPC
    # parameters and bulk copy; the app sends SQL text with dbcmd, which
    # TDS 7.3 carries as UTF-16, and uses neither dbrpcparam nor bcp.
    # check_prefix fails if libsybdb still contains the built-in converter.
    # Remove the variable when the build switches to GNU libiconv with
    # --with-libiconv-prefix, or when configure without it prints
    # "checking for working iconv... yes" on the oldest macOS the build
    # images run.
    cd "$(source_dir freetds)"
    run_logged freetds-configure.log ./configure --prefix="$PREFIX" --sysconfdir="$FREETDS_SYSCONFDIR" \
        --with-tdsver=7.3 --enable-krb5 --enable-sybase-compat \
        --disable-odbc --disable-apps --disable-server --disable-pool \
        --with-openssl="$S" \
        CFLAGS="-O2 $AVAILABILITY_FLAG" \
        OPENSSL_CFLAGS="-I$S/include" OPENSSL_LIBS="-L$S/lib -lssl -lcrypto" \
        PKG_CONFIG_LIBDIR="$S/lib/pkgconfig" am_cv_func_iconv_works=yes
    no_homebrew FreeTDS config.log
    for define in ENABLE_KRB5 HAVE_OPENSSL TDS_SYBASE_COMPAT HAVE_ICONV; do
        grep -Eq "^#define $define 1\$" include/config.h \
            || fail "FreeTDS: include/config.h does not define $define; see $(basename "$(source_dir freetds)")-config.log"
    done
    run_logged freetds-build.log make -j "$JOBS" V=1
    compile_flags FreeTDS freetds-build.log
    # Into the stage: install-data-local also writes freetds.conf into
    # sysconfdir, which is outside the prefix and discarded with the stage.
    run_logged freetds-install.log make install DESTDIR="$STAGE"

    # LZ4: the shared library only. Its Makefile appends a CFLAGS variable
    # from the environment to its own -O3.
    cd "$(source_dir lz4)"
    run_logged lz4-build.log CFLAGS="$AVAILABILITY_FLAG" \
        make -C lib -j "$JOBS" lib-release BUILD_STATIC=no PREFIX="$PREFIX" V=1
    compile_flags LZ4 lz4-build.log
    run_logged lz4-install.log CFLAGS="$AVAILABILITY_FLAG" \
        make -C lib install BUILD_STATIC=no PREFIX="$PREFIX" DESTDIR="$STAGE"

    # Zstandard, single-threaded: ZSTD_MULTITHREAD only adds multithreaded
    # compression (ZSTD_c_nbWorkers in lib/zstd.h: "how many threads will be
    # spawned to compress in parallel"), and of the PostgreSQL tools the
    # bundle ships pg_restore, which only decompresses. pg_dump does not
    # support the zstd "workers" option either (src/bin/pg_dump/pg_dump.c of
    # REL_19_0 warns that it "is not currently supported by pg_dump").
    # MOREFLAGS, not CFLAGS, which would replace the library's -O3.
    cd "$(source_dir zstd)"
    run_logged zstd-build.log make -C lib -j "$JOBS" lib-nomt PREFIX="$PREFIX" MOREFLAGS="$AVAILABILITY_FLAG" V=1
    compile_flags Zstd zstd-build.log
    run_logged zstd-install.log make -C lib install-shared install-includes install-pc \
        PREFIX="$PREFIX" MOREFLAGS="$AVAILABILITY_FLAG" DESTDIR="$STAGE"

    cd "$ROOT"
    mkdir -p "$(dirname "$PREFIX")"
    resolve freetds
    cp "$WORK/tarballs/$R_TARBALL" "$S/"
    mv "$S" "$PREFIX"
    echo "built OpenSSL, FreeTDS, LZ4 and Zstd into $PREFIX"
}

# --- The prefix for the pins -----------------------------------------------------

prefix_key() {
    {
        cat "$ROOT/scripts/build-native-libs.sh" "$ROOT/$FREETDS_PATCH"
        for lib in $LIBS; do
            resolve "$lib"
            echo "$R_TARBALL $R_DIGEST"
        done
    } | shasum -a 256 | cut -c1-16
}

# The libraries themselves, without the symbolic links that name them.
library_digests() { (cd "$1/lib" && find . -maxdepth 1 -type f -name '*.dylib' | sed 's#^\./##' | sort | xargs shasum -a 256); }

# --- Arguments ------------------------------------------------------------------

[ "$#" -ge 1 ] || usage
ENSURE=0
case "$1" in
    --key)
        [ "$#" -eq 1 ] || usage
        check_pins
        prefix_key
        exit 0 ;;
    --ensure)
        [ "$#" -eq 1 ] || usage
        check_pins
        ENSURE=1
        KEY="$(prefix_key)"
        PREFIX="$ROOT/.build-native-libs/$KEY"
        # Standard output carries the prefix alone; the rest is the log.
        exec 3>&1 1>&2
        if [ -f "$PREFIX/libraries.sha256" ] && [ "$(library_digests "$PREFIX")" = "$(cat "$PREFIX/libraries.sha256")" ]; then
            echo "note: the native libraries are already built in $PREFIX and match their digests"
            ln -sfn "$KEY" "$ROOT/.build-native-libs/current"
            echo "$PREFIX" >&3
            exit 0
        fi
        [ ! -e "$PREFIX" ] || echo "note: $PREFIX is incomplete or was changed; building it again"
        rm -rf "$PREFIX"
        set -- "$PREFIX" ;;
    --check-pins)
        [ "$#" -eq 1 ] || usage
        check_pins
        for lib in $LIBS; do
            resolve "$lib"
            echo "OK: $R_TARBALL is pinned to $R_DIGEST"
        done
        exit 0 ;;
    --fetch)
        [ "$#" -eq 2 ] || usage
        [ -d "$2" ] || fail "$2 is not a directory"
        fetch_all "$2"
        exit 0 ;;
    --check)
        [ "$#" -eq 2 ] || usage
        [ -d "$2" ] || fail "$2 is not a directory"
        printf '%s\n' "$2" | grep -Eqx '[A-Za-z0-9._+/-]+' \
            || fail "the prefix '$2' may hold only letters, digits and . _ + - /"
        check_prefix "$(cd "$2" && pwd)"
        exit 0 ;;
    -*) usage ;;
esac
[ "$#" -eq 1 ] || usage

PREFIX="$1"
case "$PREFIX" in
    /*) ;;
    *) fail "the prefix '$PREFIX' is not an absolute path" ;;
esac
printf '%s\n' "$PREFIX" | grep -Eqx '/[A-Za-z0-9._+/-]+' \
    || fail "the prefix '$PREFIX' may hold only letters, digits and . _ + - /"
[ ! -e "$PREFIX" ] || fail "$PREFIX already exists; the build creates a new prefix"
check_pins

[ "$(uname -s)" = Darwin ] && [ "$(uname -m)" = arm64 ] \
    || fail "builds only on arm64 macOS, which the app ships for; this is $(uname -s) $(uname -m)"
[ -x /usr/bin/perl ] || fail "/usr/bin/perl is missing; OpenSSL's Configure needs the system perl"
# /var/empty must be root's and writable by nobody else, or a user could
# create the configuration directories the libraries are built to read.
[ "$(stat -f '%u' /var/empty)" = 0 ] || fail "/var/empty is not owned by root"
case "$(stat -f '%Sp' /var/empty)" in
    d????-??-?) ;;
    *) fail "/var/empty is writable by its group or others ($(stat -f '%Sp' /var/empty))" ;;
esac
for dir in "$OPENSSLDIR" "$FREETDS_SYSCONFDIR"; do
    [ ! -e "$dir" ] || fail "$dir exists; it must not, so that no configuration is read from it"
done

DEVELOPER="$(xcode-select -p)"
JOBS="${BERRYDB_NATIVE_JOBS:-$(sysctl -n hw.ncpu)}"
printf '%s\n' "$JOBS" | grep -Eqx '[1-9][0-9]*' || fail "BERRYDB_NATIVE_JOBS is '$JOBS', not a positive number"
echo "developer directory: $DEVELOPER"
DEVELOPER_DIR="$DEVELOPER" xcodebuild -version | sed 's/^/    /'
echo "    SDK $(DEVELOPER_DIR="$DEVELOPER" xcrun --sdk macosx --show-sdk-version) at $(DEVELOPER_DIR="$DEVELOPER" xcrun --sdk macosx --show-sdk-path)"
echo "    $(DEVELOPER_DIR="$DEVELOPER" PATH="$CLEAN_PATH" cc --version | head -1)"
echo "    $(/usr/bin/perl -e 'print "perl $^V"')"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/berrydb-native.XXXXXX")"
build "$PREFIX"
check_prefix "$PREFIX"
library_digests "$PREFIX" > "$PREFIX/libraries.sha256"
if [ "$ENSURE" = 1 ]; then
    ln -sfn "$KEY" "$ROOT/.build-native-libs/current"
    echo "$PREFIX" >&3
fi
