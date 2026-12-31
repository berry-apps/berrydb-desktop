#!/usr/bin/env bash
# Fails when THIRD-PARTY-NOTICES.md does not list a third-party component the
# app ships, or lists it at another version than the one pinned.
#
# scripts/third-party/generate-notices.py writes the notices, and `make
# notices` runs it after a dependency update; this check reads the result on
# its own, without the generator's records. The app bundle carries them
# (scripts/make_app.sh). MIT, BSD and Apache-2.0 require the notice of each
# component in every copy, so a dependency added or moved without its entry
# is a release without the notice it owes. Checked, from committed files only:
#
#   Package.resolved     every pin has a table row in THIRD-PARTY-NOTICES.md
#                        that links the pin's repository and has a cell
#                        reading its version, or its full commit when the pin
#                        has no version. When deploy/upstreams.json records
#                        another repository as the package's upstream, the
#                        pin is a fork and the row links the upstream too.
#                        deploy/third-party-notices/NOTICE-SwiftPackages.txt,
#                        which holds the packages' licence and NOTICE texts,
#                        has a line starting `<identity> <version> (`, and
#                        names the package at no other version anywhere: it
#                        also says which package carries code from another
#                        project, and that is read again when a package moves.
#   deploy/upstreams.json
#                        every entry under `native` (embedded libraries, the
#                        PostgreSQL tools, vendored sources, Mermaid) has a
#                        section headed with the entry's name, and the
#                        section's `- **Version:**` line names the pinned
#                        version: the first word of the entry's
#                        *-version.txt pin file, the release in sqlite-vec's
#                        `source`, the tag in the OpenSSH files' README.
#   deploy/third-party-notices
#                        every text there is named in THIRD-PARTY-NOTICES.md,
#                        and every text named there exists.
#   Packages, App, MCP   every C-family source, script, stylesheet, font,
#                        image and prebuilt library outside Tests is a
#                        vendored file deploy/upstreams.json records, and so
#                        has a section, or is listed below as written for
#                        BerryDB. Those are the kinds of file that are
#                        usually copied from another project: sqlite-vec and
#                        the OpenSSH files are C sources, Mermaid a script.
#
# With --checkouts DIRECTORY (.build/checkouts after SwiftPM has resolved the
# packages) it also compares the texts with the pinned sources: each
# checkout is at the commit Package.resolved pins, and every LICENSE, NOTICE
# and COPYING file at its root or under its Sources appears unchanged, apart
# from trailing whitespace, in NOTICE-SwiftPackages.txt under a heading that
# names the package, its version and the file. A hash.txt under Sources
# records the BoringSSL revision a package vendors; that revision has to be
# named too, because BoringSSL's licence changed between revisions and the
# packages do not carry its text.
#
# --resolved FILE reads the pins from FILE instead of the root's
# Package.resolved. CI passes the committed file, because
# scripts/check-resolved-pins.sh leaves in place the one SwiftPM wrote, which
# on a toolchain older than Swift 6.2 adds packages that are not compiled.
# --allow-missing IDENTITY, with --checkouts, accepts a pinned package that
# has no checkout, for one such a toolchain does not fetch (OLD_SWIFT_REMOVED
# in scripts/check-resolved-pins.sh); a missing checkout fails otherwise.
#
# Usage:  scripts/check-third-party-notices.sh [--checkouts DIRECTORY] [--resolved FILE]
#             [--allow-missing IDENTITY]... [REPOSITORY_ROOT]
# Exit:   0 everything is listed, 1 a check failed, 2 usage error.
set -euo pipefail

usage() {
    echo "usage: check-third-party-notices.sh [--checkouts DIRECTORY] [--resolved FILE] [--allow-missing IDENTITY]... [REPOSITORY_ROOT]" >&2
    exit 2
}

CHECKOUTS=""
RESOLVED=""
ALLOW_MISSING=""
while [ "$#" -gt 0 ]; do
    case "$1" in
        --checkouts)
            [ "$#" -ge 2 ] || usage
            CHECKOUTS="$2"
            [ -d "$CHECKOUTS" ] || { echo "check-third-party-notices: no such directory: $CHECKOUTS" >&2; exit 2; }
            shift 2
            ;;
        --resolved)
            [ "$#" -ge 2 ] || usage
            RESOLVED="$2"
            [ -f "$RESOLVED" ] || { echo "check-third-party-notices: no such file: $RESOLVED" >&2; exit 2; }
            shift 2
            ;;
        --allow-missing)
            [ "$#" -ge 2 ] || usage
            ALLOW_MISSING="$ALLOW_MISSING $2"
            shift 2
            ;;
        -*) usage ;;
        *) break ;;
    esac
done
[ "$#" -le 1 ] || usage
[ -z "$ALLOW_MISSING" ] || [ -n "$CHECKOUTS" ] || usage
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
[ -d "$ROOT" ] || { echo "check-third-party-notices: no such directory: $ROOT" >&2; exit 2; }

exec python3 -I - "$ROOT" "$CHECKOUTS" "$RESOLVED" "$ALLOW_MISSING" <<'PY'
import json
import os
import re
import subprocess
import sys

root, checkouts, resolved_path = sys.argv[1], sys.argv[2], sys.argv[3]
allow_missing = set(sys.argv[4].split())
NOTICES = "THIRD-PARTY-NOTICES.md"
TEXTS = "deploy/third-party-notices"
PACKAGE_TEXTS = TEXTS + "/NOTICE-SwiftPackages.txt"
# Files of the kinds below under Packages, App and MCP that are written for
# BerryDB. Anything else of these kinds has to be a vendored file
# deploy/upstreams.json records.
FIRST_PARTY = {
    # The page script that calls the vendored Mermaid bundle.
    "Packages/BerryUI/Sources/Resources/mermaid-renderer.js",
    # Compiles the vendored sqlite-vec.c with one warning turned off.
    "Packages/BerryStore/Sources/CSQLiteVec/build.c",
    # The module header that includes the FreeTDS headers of the installed
    # library; it carries no FreeTDS code.
    "Packages/BerryDriverSQLServer/Sources/CFreeTDS/shim.h",
    # The build environment and public interface of the vendored OpenSSH
    # files. Each says in its header that it is not part of OpenSSH.
    "Packages/BerryTunnel/Sources/CBcryptPBKDF/crypto_api.h",
    "Packages/BerryTunnel/Sources/CBcryptPBKDF/includes.h",
    "Packages/BerryTunnel/Sources/CBcryptPBKDF/include/CBcryptPBKDF.h",
}
ASSET_SUFFIXES = (
    # Scripts, stylesheets and fonts.
    ".js", ".mjs", ".css", ".wasm", ".ttf", ".otf", ".ttc", ".woff", ".woff2",
    # C-family sources and prebuilt libraries.
    ".c", ".h", ".cc", ".cpp", ".cxx", ".hpp", ".m", ".mm", ".s", ".asm", ".a", ".o", ".dylib", ".so",
    # Images.
    ".png", ".jpg", ".jpeg", ".gif", ".svg", ".pdf", ".icns", ".webp", ".heic", ".tiff",
)
failures = []


def fail(message):
    failures.append(message)


def read(relative):
    """The text of a file under the repository root, or of an absolute path."""
    try:
        with open(os.path.join(root, relative), encoding="utf-8") as handle:
            return handle.read()
    except (OSError, ValueError) as error:
        fail(f"{relative}: cannot read it ({error})")
        return None


def read_json(relative):
    text = read(relative)
    if text is None:
        return None
    try:
        return json.loads(text)
    except ValueError as error:
        fail(f"{relative}: cannot read it as JSON ({error})")
        return None


def repository(url):
    """A location without the trailing slash and .git that SwiftPM accepts."""
    url = url.strip().rstrip("/")
    return url[:-4] if url.endswith(".git") else url


def links(line, url):
    """Whether the line names exactly this repository, not one whose name
    only starts with it (swift-nio and swift-nio-ssl) or a page inside it."""
    return re.search(re.escape(url) + r"(?![A-Za-z0-9._/-])", line, re.IGNORECASE) is not None


resolved = read_json(os.path.abspath(resolved_path) if resolved_path else "Package.resolved")
upstreams = read_json("deploy/upstreams.json")
notices = read(NOTICES)
package_texts = read(PACKAGE_TEXTS)
if None in (resolved, upstreams, notices, package_texts):
    for message in failures:
        print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)

notice_lines = notices.split("\n")
pins = resolved.get("pins") or []
native = upstreams.get("native") or []

# --- Swift packages -----------------------------------------------------------

recorded_upstream = {
    str(entry.get("identity", "")).lower(): repository(str(entry.get("upstream", "")))
    for entry in upstreams.get("swift_packages") or []
}
rows = [line for line in notice_lines if line.lstrip().startswith("|")]
labels = {}  # identity -> the version, or the commit of a pin without one
for pin in pins:
    identity = str(pin.get("identity", ""))
    state = pin.get("state") or {}
    label = state.get("version") or state.get("revision") or ""
    url = repository(str(pin.get("location", "")))
    labels[identity] = label
    matching = [
        row for row in rows
        if links(row, url) and label in [cell.strip().strip("`") for cell in row.strip().strip("|").split("|")]
    ]
    if not matching:
        fail(
            f"{identity} {label} ({url}): {NOTICES} has no table row that links this repository and has a cell "
            f"reading {label}; add the package's row, or correct its version, licence and copyright for this release"
        )
    upstream = recorded_upstream.get(identity.lower(), "")
    if matching and upstream and upstream.lower() != url.lower() and not any(links(row, upstream) for row in matching):
        fail(
            f"{identity}: its row in {NOTICES} does not link the upstream {upstream}, which "
            f"deploy/upstreams.json records for this fork"
        )
    if not re.search(r"^" + re.escape(f"{identity} {label} ("), package_texts, re.MULTILINE):
        fail(
            f"{identity} {label}: {PACKAGE_TEXTS} has no line starting '{identity} {label} ('; list the package "
            f"there and bring its licence and NOTICE texts to the ones of this version"
        )
    # The texts name a package's version again wherever they say which
    # package carries code from another project. A mention left at an earlier
    # version means that list was not read again for the version now pinned.
    if state.get("version"):
        mention = re.compile(r"(?<![\w./-])" + re.escape(identity) + r" (\d+(?:\.\d+)+)(?![\w.-]*\w)")
        for number, line in enumerate((package_texts or "").split("\n"), 1):
            for other in mention.findall(line):
                if other != label:
                    fail(
                        f"{identity} {label}: {PACKAGE_TEXTS} names {identity} {other} on line {number}; "
                        f"check what that line says against version {label} and correct it"
                    )

# --- Libraries, tools and vendored files --------------------------------------

HEADING = re.compile(r"^#{1,6}\s+(?:\d+\.\s+)?(.+?)\s*$")
sections = {}  # heading text, without its number -> the lines under it
current = None
for line in notice_lines:
    heading = HEADING.match(line)
    if heading:
        current = sections.setdefault(heading.group(1), [])
    elif current is not None:
        current.append(line)


def release_in_source(entry):
    match = re.search(r"\brelease (v[0-9]+(?:\.[0-9]+)+)", str(entry.get("source", "")))
    return (match.group(1), "deploy/upstreams.json") if match else None


def tag_in_readme(entry):
    for relative in entry.get("pin_files") or []:
        text = read(relative)
        match = re.search(r"Tag: `([A-Za-z0-9_.-]+)`", text or "")
        if match:
            return match.group(1), relative
    return None


# Inputs pinned by the digest of each vendored file, whose release is
# written in prose. Every other input has a *-version.txt pin file.
VERSION_READERS = {
    "sqlite-vec": release_in_source,
    "OpenSSH bcrypt_pbkdf and Blowfish": tag_in_readme,
}


def pinned_version(entry):
    """(version, the file it was read from), or None after reporting why."""
    name = entry["name"]
    if name in VERSION_READERS:
        found = VERSION_READERS[name](entry)
        if found is None:
            fail(f"'{name}': its release is no longer written where this check reads it; update VERSION_READERS in scripts/check-third-party-notices.sh")
        return found
    for relative in entry.get("pin_files") or []:
        if not relative.endswith("-version.txt"):
            continue
        text = read(relative)
        words = next((line.split() for line in (text or "").split("\n") if line.strip() and not line.startswith("#")), [])
        if words[:1] == ["version"]:
            words = words[1:]
        if not words:
            fail(f"'{name}': {relative} names no version")
            return None
        return words[0], relative
    fail(
        f"'{name}': no pin file named *-version.txt, and this check has no other reader for its version; "
        f"add one to VERSION_READERS in scripts/check-third-party-notices.sh"
    )
    return None


for entry in native:
    name = str(entry.get("name", ""))
    if name not in sections:
        fail(
            f"'{name}': {NOTICES} has no section headed '{name}', the name deploy/upstreams.json records; "
            f"add the section with its version, licence, copyright and licence text"
        )
        continue
    found = pinned_version(entry)
    if found is None:
        continue
    version, source = found
    version_lines = [line for line in sections[name] if line.startswith("- **Version:**")]
    if not version_lines:
        fail(f"'{name}': its section in {NOTICES} has no line starting '- **Version:**'")
    elif not any(version in [word.rstrip(".") for word in re.findall(r"[A-Za-z0-9_.-]+", line)] for line in version_lines):
        fail(
            f"'{name}': the Version line of its section does not name {version} ({source}); "
            f"check the licence and copyright of that release and correct the section in {NOTICES}"
        )

# --- Licence texts ------------------------------------------------------------

texts_directory = os.path.join(root, TEXTS)
present = sorted(name for name in os.listdir(texts_directory) if name.endswith(".txt")) if os.path.isdir(texts_directory) else []
for name in present:
    if f"{TEXTS}/{name}" not in notices:
        fail(f"{TEXTS}/{name} is not named in {NOTICES}; link it from the section of the component it belongs to")
for named in sorted({match.rstrip(".") for match in re.findall(re.escape(TEXTS) + r"/[A-Za-z0-9._-]+", notices)}):
    if not os.path.isfile(os.path.join(root, named)):
        fail(f"{NOTICES} names {named}, which does not exist")

# --- Sources and assets usually copied from another project -------------------

recorded_files = {item.get("path") for entry in native for item in entry.get("files") or []}
for top in ("Packages", "App", "MCP"):
    for directory, subdirectories, files in os.walk(os.path.join(root, top)):
        subdirectories[:] = sorted(name for name in subdirectories if name not in ("Tests", ".build"))
        for name in sorted(files):
            relative = os.path.relpath(os.path.join(directory, name), root).replace(os.sep, "/")
            if name.lower().endswith(ASSET_SUFFIXES) and relative not in recorded_files | FIRST_PARTY:
                fail(
                    f"{relative}: a C-family source, script, stylesheet, font, image or prebuilt library that "
                    f"deploy/upstreams.json does not record as a vendored file. Record its upstream there and give "
                    f"it a section in {NOTICES}; if it is written for BerryDB, add it to FIRST_PARTY in "
                    f"scripts/check-third-party-notices.sh"
                )

# --- Texts against the pinned sources -----------------------------------------


def normalise(text):
    return "\n".join(line.rstrip() for line in text.replace("\r\n", "\n").split("\n")).strip("\n")


def license_like(name):
    return name.lower().startswith(("license", "licence", "notice", "copying"))


compared = 0
if checkouts:
    texts_normalised = normalise(package_texts)
    texts_on_one_line = re.sub(r"\s+", " ", package_texts)
    directories = {name.lower(): name for name in os.listdir(checkouts) if os.path.isdir(os.path.join(checkouts, name))}
    for pin in pins:
        identity = str(pin.get("identity", ""))
        url = repository(str(pin.get("location", "")))
        revision = (pin.get("state") or {}).get("revision", "")
        directory = directories.get(url.rsplit("/", 1)[-1].lower())
        if directory is None:
            if identity not in allow_missing:
                fail(f"{identity}: no checkout of {url} in {checkouts}; resolve the packages first (swift package resolve)")
            continue
        path = os.path.join(checkouts, directory)
        head = subprocess.run(["git", "-C", path, "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
        if head != revision:
            fail(f"{identity}: {path} is at {head or 'no commit'}, but Package.resolved pins {revision}; resolve the packages again")
            continue
        found = [name for name in sorted(os.listdir(path)) if license_like(name) and os.path.isfile(os.path.join(path, name))]
        if not found:
            fail(
                f"{identity}: its checkout has no LICENSE, NOTICE or COPYING file; find the licence the "
                f"project states for this version before shipping it"
            )
        revisions = []
        for parent, subdirectories, files in os.walk(os.path.join(path, "Sources")):
            subdirectories.sort()
            for name in sorted(files):
                relative = os.path.relpath(os.path.join(parent, name), path).replace(os.sep, "/")
                if license_like(name):
                    found.append(relative)
                elif name == "hash.txt":
                    revisions.append(relative)
        for relative in found:
            with open(os.path.join(path, relative), encoding="utf-8", errors="replace") as handle:
                text = normalise(handle.read())
            if not text:
                continue
            compared += 1
            if text not in texts_normalised:
                fail(
                    f"{identity}: the text of {directory}/{relative} at the pinned commit is not in {PACKAGE_TEXTS}; "
                    f"copy it there unchanged, in place of the text of the earlier version"
                )
            heading = f"{identity} {labels[identity]} ({relative})"
            if heading not in texts_on_one_line:
                fail(f"{identity}: {PACKAGE_TEXTS} has no heading that names '{heading}' above that text")
        for relative in revisions:
            with open(os.path.join(path, relative), encoding="utf-8", errors="replace") as handle:
                match = re.search(r"at revision ([0-9a-f]{40})", handle.read())
            if match and match.group(1) not in package_texts:
                fail(
                    f"{identity}: {directory}/{relative} names revision {match.group(1)}, which {PACKAGE_TEXTS} "
                    f"does not name; add the LICENSE file of the vendored code at that revision"
                )

if failures:
    for message in failures:
        print(f"FAIL: {message}", file=sys.stderr)
    print("After a change of a Swift package, `make notices` writes its entries and texts.", file=sys.stderr)
    sys.exit(1)
summary = f"OK: {NOTICES} lists {len(pins)} Swift packages and {len(native)} other components at their pinned versions"
if checkouts:
    summary += f", and {compared} licence and NOTICE texts match the checkouts"
print(summary)
PY
