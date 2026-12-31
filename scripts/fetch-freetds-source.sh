#!/bin/sh
# Downloads the FreeTDS source release that every BerryDB release publishes
# next to the app (LGPL-2.1 sections 6(a) and 6(d)), and refuses it unless it
# is byte-for-byte the release the shipped libsybdb was built from. With
# --library it makes from that release the archive that the App Store variant
# carries inside (6(a)): the same files without those under the GPL, which
# belong to programs and tests that the library does not need.
#
# The version comes from deploy/freetds-version.txt, which scripts/check-size.sh
# compares with the embedded library, and the SHA-256 of both archives from
# deploy/freetds-source.sha256. scripts/build-native-libs.sh builds the shipped
# libsybdb from the tarball with the same two pins and one change,
# deploy/freetds-routing.patch, which every bundle carries. The published file
# and that change are the complete source of the shipped library.
# With BERRYDB_NATIVE_LIBS set, the tarball that build kept is taken instead of
# a download, unless its digest is another one.
# Either file is written under a temporary name and renamed only after its digest
# matches and it reads as a bzip2 tar, so a refused download never sits in the
# release directory.
#
# Usage:  scripts/fetch-freetds-source.sh <directory>
#         scripts/fetch-freetds-source.sh --library <directory>
#         scripts/fetch-freetds-source.sh --check-library <directory>
#             downloads nothing: checks that the directory holds the archive
#             that --library makes, and not the whole release.
#         scripts/fetch-freetds-source.sh --check-pin
#             only checks that both archives of the pinned version have a digest.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
fail() { echo "FAIL: $*" >&2; exit 1; }

MODE=""
if [ "$#" -eq 2 ]; then
    case "$1" in --library|--check-library) MODE="$1"; shift ;; esac
fi
[ "$#" -eq 1 ] || fail "usage: scripts/fetch-freetds-source.sh [--library | --check-library] <directory> | --check-pin"

VERSION="$(tr -d '[:space:]' < "$ROOT/deploy/freetds-version.txt")"
printf '%s\n' "$VERSION" | grep -Eqx '[0-9]+(\.[0-9]+)+' \
    || fail "deploy/freetds-version.txt holds '$VERSION', not a dotted version number"
TARBALL="freetds-$VERSION.tar.bz2"
URL="https://www.freetds.org/files/stable/$TARBALL"

# Prints the pinned digest of archive $1; $2 says what to take a missing one of.
pin_of() {
    pin="$(awk -v f="$1" '$1 !~ /^#/ && $2 == f {print $1}' "$ROOT/deploy/freetds-source.sha256")"
    [ -n "$pin" ] || fail "deploy/freetds-source.sha256 has no digest for $1; add the SHA-256 of $2"
    [ "$(printf '%s\n' "$pin" | wc -l | tr -d ' ')" = 1 ] \
        || fail "deploy/freetds-source.sha256 has more than one digest for $1"
    printf '%s\n' "$pin" | grep -Eqx '[0-9a-f]{64}' \
        || fail "deploy/freetds-source.sha256 has '$pin' for $1, not a SHA-256 digest"
    echo "$pin"
}
sha_of() { shasum -a 256 "$1" | awk '{print $1}'; }

PINNED="$(pin_of "$TARBALL" "$URL")"
LIBRARY="freetds-$VERSION-library.tar.bz2"
if [ "$MODE" = "--check-library" ] || [ "$1" = "--check-pin" ]; then
    LIBRARY_PINNED="$(pin_of "$LIBRARY" "the archive that --library makes")"
fi

if [ "$1" = "--check-pin" ]; then
    echo "OK: $TARBALL is pinned to $PINNED"
    echo "OK: $LIBRARY is pinned to $LIBRARY_PINNED"
    exit 0
fi

DEST="$1"
[ -d "$DEST" ] || fail "$DEST is not a directory"

if [ "$MODE" = "--check-library" ]; then
    [ ! -e "$DEST/$TARBALL" ] || fail "$DEST holds $TARBALL, which has files under the GPL"
    [ -f "$DEST/$LIBRARY" ] || fail "$LIBRARY is not in $DEST"
    ACTUAL="$(sha_of "$DEST/$LIBRARY")"
    [ "$ACTUAL" = "$LIBRARY_PINNED" ] || fail "$DEST/$LIBRARY has SHA-256 $ACTUAL, not the pinned $LIBRARY_PINNED"
    echo "OK: $DEST/$LIBRARY has the pinned SHA-256"
    exit 0
fi

# leave_out_gpl <archive>: replaces the release by one without the files of
# LEFT_OUT, and fails where another file would still be under the GPL. The
# result depends on the release alone: entries sorted, no owners, and one time,
# that of the newest entry, so that make finds nothing to generate again.
leave_out_gpl() {
    python3 -I - "$1" "$1" "freetds-$VERSION" <<'PYTHON'
import io
import re
import sys
import tarfile

# What the library does not need and what is under the GPL, or shows such
# source. Read this list again for a new FreeTDS version.
LEFT_OUT = """
doc/reference
src/apps/defncopy.c
src/apps/fisql/edit.c
src/apps/fisql/edit.h
src/apps/fisql/fisql.c
src/apps/fisql/handlers.c
src/apps/fisql/handlers.h
src/apps/fisql/interrupt.c
src/apps/fisql/interrupt.h
src/apps/fisql/terminal.c
src/apps/fisql/terminal.h
src/dblib/unittests/strbuild.c
src/odbc/unittests/fake_thread.c
src/odbc/unittests/fake_thread.h
src/pool/BUGS
src/pool/README
src/pool/TODO
src/pool/config.c
src/pool/main.c
src/pool/member.c
src/pool/pool.conf
src/pool/pool.h
src/pool/user.c
src/pool/util.c
""".split()

# Files of autoconf, automake and libtool, and two macros. Their GPL has an
# exception for a program that is configured with them.
BUILD_SYSTEM = """
aclocal.m4 compile config.guess config.sub configure depcomp ltmain.sh missing
test-driver m4/ax_cflags_gcc_option.m4 m4/ax_pthread.m4 m4/libtool.m4
""".split()

# These only name the GPL: the texts of the licenses, the history, the
# package description, the user guide (under the GFDL; make reads
# userguide.xml) and the manual page of fisql, which configure reads.
NAMES_ONLY = """
COPYING.txt COPYING_LIB.txt NEWS.md freetds.spec freetds.spec.in
doc/fisql.1 doc/fisql.1.in doc/userguide.xml doc/userguide/domains.html
doc/userguide/gfdl.html doc/userguide/gfdl-11.html
""".split()

# GPL in any spelling but LGPL, and the name in full but for the Library and
# the Lesser one. A file that names both counts.
GPL = re.compile(r"(?<![a-z])a?gpl|(?<!library )(?<!lesser )general public licen", re.I)
EXCEPTION = re.compile(r"special exception|GPLWithACException", re.I)

source, result, top = sys.argv[1:]


def words(data):
    """The text on one line, without comment signs."""
    return re.sub(r"[\s*#;/\\\"]+", " ", data.decode("latin-1"))


def is_left_out(path):
    return any(path == entry or path.startswith(entry + "/") for entry in LEFT_OUT)


files = {}
with tarfile.open(source, "r:bz2") as archive:
    for member in archive:
        name = member.name.rstrip("/")
        if (name != top and not name.startswith(top + "/")) or ".." in name.split("/"):
            sys.exit(f"FAIL: {name} is outside {top}/")
        if not (member.isfile() or member.isdir()) or name in files:
            sys.exit(f"FAIL: {name} is a link or a special file, or is there twice")
        files[name] = (member, archive.extractfile(member).read() if member.isfile() else b"")

paths = {name[len(top) + 1:]: data for name, (_, data) in files.items()}
kept = {path: data for path, data in paths.items() if not is_left_out(path)}
problems = [f"{entry} is not in the release; read LEFT_OUT again" for entry in LEFT_OUT if entry not in paths]

# configure stops where the input of a file that it writes is missing.
written = re.search(rb'^ac_config_files="\$ac_config_files ([^"]+)"$', kept.get("configure", b""), re.M)
if not written:
    problems.append("configure does not say which files it writes")
for path in written[1].decode().split() if written else []:
    if path + ".in" not in kept:
        problems.append(f"configure needs {path}.in")

for path, data in sorted(kept.items()):
    text = words(data)
    if GPL.search(text) and path not in NAMES_ONLY and not (path in BUILD_SYSTEM and EXCEPTION.search(text)):
        problems.append(f"{path} names the GPL; leave it out, or say in this script why it stays")
if problems:
    sys.exit("\n".join(f"FAIL: {problem}" for problem in problems))

newest = max(int(member.mtime) for member, _ in files.values())
with tarfile.open(result, "w:bz2", format=tarfile.USTAR_FORMAT, compresslevel=9) as archive:
    for name, (member, data) in sorted(files.items()):
        if is_left_out(name[len(top) + 1:]):
            continue
        entry = tarfile.TarInfo(name)
        entry.type = tarfile.DIRTYPE if member.isdir() else tarfile.REGTYPE
        entry.mode = 0o755 if member.isdir() or member.mode & 0o100 else 0o644
        entry.mtime = newest
        entry.size = len(data)
        archive.addfile(entry, io.BytesIO(data))
PYTHON
}

PARTIAL="$DEST/$TARBALL.partial"
trap 'rm -f "$PARTIAL"' EXIT
FROM="${BERRYDB_NATIVE_LIBS:-}/$TARBALL"
if [ -f "$FROM" ] && [ "$(sha_of "$FROM")" = "$PINNED" ]; then
    cp "$FROM" "$PARTIAL"
else
    FROM="$URL"
    curl -fsSL --proto '=https' --proto-redir '=https' -o "$PARTIAL" "$URL" \
        || fail "downloading $URL failed"
fi
ACTUAL="$(sha_of "$PARTIAL")"
[ "$ACTUAL" = "$PINNED" ] \
    || fail "$TARBALL from $FROM has SHA-256 $ACTUAL, not the pinned $PINNED"
tar -tjf "$PARTIAL" >/dev/null 2>&1 || fail "$TARBALL is not a bzip2 tar archive"
if [ "$MODE" = "--library" ]; then
    leave_out_gpl "$PARTIAL"
    ACTUAL="$(sha_of "$PARTIAL")"
    # Asked for only now, so that a new version's digest is reported.
    LIBRARY_PINNED="$(pin_of "$LIBRARY" "the archive made from $FROM: $ACTUAL")"
    [ "$ACTUAL" = "$LIBRARY_PINNED" ] \
        || fail "$LIBRARY, made from $FROM, has SHA-256 $ACTUAL, not the pinned $LIBRARY_PINNED"
    TARBALL="$LIBRARY"
fi
mv "$PARTIAL" "$DEST/$TARBALL"
echo "took $TARBALL from $FROM ($(du -h "$DEST/$TARBALL" | cut -f1)), SHA-256 $ACTUAL, the pinned digest"
