#!/usr/bin/env bash
# Fails when a third-party input comes from a source deploy/upstreams.json does
# not allow, or when deploy/upstreams.json lists an input nothing uses any more.
#
# Checked against deploy/upstreams.json:
#   Package.resolved     every pin is a remote source-control package at
#                        https://github.com/<owner>/<repo>, listed under its
#                        identity with that exact repository. A fork is allowed
#                        only for the one package whose entry carries an
#                        exception, and an exception must name the condition
#                        that removes it.
#   Package.swift        every dependency is a `.package(url:)` whose URL is a
#                        listed location; path and registry dependencies fail.
#   .github              every `uses:` is a local workflow or a listed action
#                        pinned by its full commit SHA, with the release tag in
#                        a trailing comment (the form Dependabot updates).
#   deploy/requirements.txt
#                        every requirement is a listed PyPI package; package
#                        index options and URL requirements fail.
#   vendored files       each recorded SHA-256 still matches, and each pin file
#                        exists.
#
# Owner and repository names compare case-insensitively and a trailing .git is
# optional, as on GitHub and in SwiftPM.
#
# Usage:  scripts/check-dependency-sources.sh [REPOSITORY_ROOT]
# Exit:   0 all sources allowed, 1 a check failed, 2 usage error.
set -euo pipefail

ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
[ -d "$ROOT" ] || { echo "check-dependency-sources: no such directory: $ROOT" >&2; exit 2; }

exec python3 -I - "$ROOT" <<'PY'
import glob
import hashlib
import json
import os
import re
import sys

root = sys.argv[1]
failures = []
notes = []


def fail(message):
    failures.append(message)


def load_json(relative):
    path = os.path.join(root, relative)
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as error:
        fail(f"{relative}: cannot read it as JSON ({error})")
        return None


# The only accepted form of a repository location. Anything else (another host,
# http, user information, scp syntax, a local path) fails closed.
GITHUB_URL = re.compile(
    r"^https://github\.com/([A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)/([A-Za-z0-9._-]+?)(?:\.git)?$"
)


def github_repo(url):
    match = GITHUB_URL.match(url) if isinstance(url, str) else None
    if not match or match.group(2) in (".", ".."):
        return None
    return match.group(1).lower(), match.group(2).lower()


def text(entry, key):
    value = entry.get(key)
    return value.strip() if isinstance(value, str) else ""


def require_fields(section, label, entry, keys):
    for key in keys:
        if not text(entry, key):
            fail(f"deploy/upstreams.json {section} '{label}': '{key}' is missing or empty")


upstreams = load_json("deploy/upstreams.json")
resolved = load_json("Package.resolved")
if upstreams is None or resolved is None:
    for message in failures:
        print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)

if upstreams.get("schema") != 1:
    fail(f"deploy/upstreams.json: unsupported schema {upstreams.get('schema')!r}; this check reads schema 1")
for section in ("swift_packages", "github_actions", "python_packages", "native"):
    if not isinstance(upstreams.get(section), list):
        fail(f"deploy/upstreams.json: '{section}' must be a list")
        upstreams[section] = []

# --- Swift packages -----------------------------------------------------------

allowed = {}           # identity -> entry
allowed_repos = set()  # (owner, repo) of every allowed location
for entry in upstreams["swift_packages"]:
    identity = text(entry, "identity").lower()
    require_fields("swift_packages", identity or "?", entry, ("identity", "location", "upstream", "owner", "pin"))
    if identity in allowed:
        fail(f"deploy/upstreams.json lists swift package '{identity}' twice")
        continue
    allowed[identity] = entry
    location = github_repo(entry.get("location"))
    upstream = github_repo(entry.get("upstream"))
    if location is None:
        fail(f"deploy/upstreams.json swift package '{identity}': location {entry.get('location')!r} is not https://github.com/<owner>/<repo>")
        continue
    if upstream is None:
        fail(f"deploy/upstreams.json swift package '{identity}': upstream {entry.get('upstream')!r} is not https://github.com/<owner>/<repo>")
        continue
    allowed_repos.add(location)
    if text(entry, "owner").lower() != location[0]:
        fail(f"deploy/upstreams.json swift package '{identity}': owner '{entry.get('owner')}' is not the owner of {entry['location']}")
    exception = entry.get("exception")
    if location != upstream:
        if not isinstance(exception, dict):
            fail(f"swift package '{identity}' resolves from {'/'.join(location)}, not its upstream {'/'.join(upstream)}, and deploy/upstreams.json records no exception for it")
        else:
            for key in ("reason", "removal_condition"):
                if not text(exception, key):
                    fail(f"deploy/upstreams.json swift package '{identity}': the exception has no '{key}'")
            notes.append(
                f"note: {identity} resolves from {entry['location'].removeprefix('https://github.com/').removesuffix('.git')}, "
                f"not its upstream {entry['upstream'].removeprefix('https://github.com/')} "
                f"(temporary exception. Removal condition: {text(exception, 'removal_condition')})"
            )
    elif exception is not None:
        fail(f"deploy/upstreams.json swift package '{identity}': an exception is recorded, but its location is the canonical upstream")

if resolved.get("version") not in (2, 3) or not isinstance(resolved.get("pins"), list):
    fail(f"Package.resolved: unsupported format version {resolved.get('version')!r}; this check reads versions 2 and 3")
    resolved["pins"] = []

seen = set()
for pin in resolved["pins"]:
    identity = str(pin.get("identity", "")).lower()
    location = pin.get("location")
    seen.add(identity)
    if pin.get("kind") != "remoteSourceControl":
        fail(f"Package.resolved pin '{identity}' is a {pin.get('kind')} package; only remote source-control packages from GitHub are allowed")
        continue
    repo = github_repo(location)
    if repo is None:
        fail(f"Package.resolved pin '{identity}' resolves from {location!r}, which is not https://github.com/<owner>/<repo>")
        continue
    entry = allowed.get(identity)
    if entry is None:
        fail(f"Package.resolved pin '{identity}' ({location}) is not listed in deploy/upstreams.json; add it with its canonical upstream, or drop the dependency")
        continue
    if repo != github_repo(entry.get("location")):
        fail(f"Package.resolved pin '{identity}' resolves from {'/'.join(repo)}, but deploy/upstreams.json allows only {entry.get('location')}")

for identity in allowed:
    if identity not in seen:
        fail(f"deploy/upstreams.json lists swift package '{identity}', which Package.resolved no longer resolves; remove the entry")

# Package.swift is where a new source is introduced; Package.resolved follows
# it. Comment lines are skipped so prose about a dependency is not parsed.
try:
    with open(os.path.join(root, "Package.swift"), encoding="utf-8") as handle:
        manifest = "\n".join(line for line in handle.read().splitlines() if not line.lstrip().startswith("//"))
except OSError as error:
    fail(f"Package.swift: cannot read it ({error})")
    manifest = ""
for match in re.finditer(r"\.package\(\s*", manifest):
    rest = manifest[match.end():]
    url = re.match(r'url:\s*"([^"]*)"', rest)
    if not url:
        snippet = rest.split(")", 1)[0].strip().replace("\n", " ")
        fail(f"Package.swift declares .package({snippet}); only .package(url:) dependencies from GitHub are allowed")
        continue
    repo = github_repo(url.group(1))
    if repo is None or repo not in allowed_repos:
        fail(f"Package.swift depends on {url.group(1)}, which is not a location deploy/upstreams.json allows")

# --- GitHub Actions -------------------------------------------------------------

actions = {}
for entry in upstreams["github_actions"]:
    name = text(entry, "repository").lower()
    require_fields("github_actions", name or "?", entry, ("repository", "owner", "upstream", "pin"))
    if name in actions:
        fail(f"deploy/upstreams.json lists action '{name}' twice")
        continue
    actions[name] = entry
    if github_repo(entry.get("upstream")) != tuple(name.split("/", 1)) or text(entry, "owner").lower() != name.split("/", 1)[0]:
        fail(f"deploy/upstreams.json action '{name}': owner and upstream must name {name} itself")
    if entry.get("exception") is not None:
        fail(f"deploy/upstreams.json action '{name}': exceptions are not allowed for actions")

USES = re.compile(r"^\s*(?:-\s+)?uses:\s*(.*)$")
REFERENCE = re.compile(r"^([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)(/[^@\s]*)?@([^\s]+)$")
SHA = re.compile(r"^[0-9a-f]{40}$")
VERSION_COMMENT = re.compile(r"^#\s*v?\d+(?:\.\d+)*\S*\s*$")
used_actions = set()
workflow_files = sorted(
    glob.glob(os.path.join(root, ".github", "workflows", "*.y*ml"))
    + glob.glob(os.path.join(root, ".github", "actions", "**", "action.y*ml"), recursive=True)
)
for path in workflow_files:
    relative = os.path.relpath(path, root)
    with open(path, encoding="utf-8") as handle:
        for number, line in enumerate(handle, 1):
            match = USES.match(line)
            if not match:
                continue
            value = match.group(1).strip()
            if value[:1] in ("'", '"'):
                quote = value[0]
                end = value.find(quote, 1)
                reference, rest = (value[1:end], value[end + 1:].strip()) if end > 0 else (value, "")
            else:
                reference, _, rest = value.partition(" ")
                rest = rest.strip()
            where = f"{relative}:{number}"
            if reference.startswith("./"):
                continue
            parsed = REFERENCE.match(reference)
            if not parsed:
                fail(f"{where}: uses: {reference} is neither a local workflow nor <owner>/<repo>@<commit SHA>")
                continue
            name = f"{parsed.group(1)}/{parsed.group(2)}".lower()
            used_actions.add(name)
            if name not in actions:
                fail(f"{where}: action {parsed.group(1)}/{parsed.group(2)} is not listed in deploy/upstreams.json")
            if not SHA.match(parsed.group(4)):
                fail(f"{where}: uses: {reference} must be pinned by a full 40-character commit SHA")
            elif not VERSION_COMMENT.match(rest):
                fail(f"{where}: uses: {reference} needs a version comment naming the release tag, e.g. '# v1.2.3'")
for name in actions:
    if name not in used_actions:
        fail(f"deploy/upstreams.json lists action '{name}', which no workflow uses; remove the entry")

# --- Python packages ----------------------------------------------------------

python_allowed = {}
for entry in upstreams["python_packages"]:
    name = re.sub(r"[-_.]+", "-", text(entry, "name").lower())
    require_fields("python_packages", name or "?", entry, ("name", "index", "upstream", "owner", "pin"))
    if text(entry, "index") != "https://pypi.org/simple":
        fail(f"deploy/upstreams.json python package '{name}': index must be https://pypi.org/simple")
    if entry.get("exception") is not None:
        fail(f"deploy/upstreams.json python package '{name}': exceptions are not allowed for Python packages")
    python_allowed[name] = entry
required = set()
try:
    with open(os.path.join(root, "deploy", "requirements.txt"), encoding="utf-8") as handle:
        requirement_lines = handle.read().splitlines()
except OSError as error:
    fail(f"deploy/requirements.txt: cannot read it ({error})")
    requirement_lines = []
for number, line in enumerate(requirement_lines, 1):
    requirement = re.sub(r"(^|\s)#.*$", "", line).strip()
    where = f"deploy/requirements.txt:{number}"
    if not requirement:
        continue
    if requirement.startswith("-"):
        fail(f"{where}: option '{requirement}' is not allowed; packages come from PyPI only")
        continue
    if "://" in requirement or re.search(r"\s@\s|^(git|hg|svn|bzr)\+", requirement):
        fail(f"{where}: '{requirement}' names a URL; packages come from PyPI only")
        continue
    match = re.match(r"^([A-Za-z0-9][A-Za-z0-9._-]*)", requirement)
    if not match:
        fail(f"{where}: cannot read a package name from '{requirement}'")
        continue
    name = re.sub(r"[-_.]+", "-", match.group(1).lower())
    required.add(name)
    if name not in python_allowed:
        fail(f"{where}: Python package '{name}' is not listed in deploy/upstreams.json")
for name in python_allowed:
    if name not in required:
        fail(f"deploy/upstreams.json lists Python package '{name}', which deploy/requirements.txt no longer requires; remove the entry")

# --- Inputs outside the package managers ----------------------------------------

for entry in upstreams["native"]:
    name = text(entry, "name") or "?"
    require_fields("native", name, entry, ("name", "upstream", "owner", "source", "pin"))
    pin_files = entry.get("pin_files", [])
    files = entry.get("files", [])
    if not pin_files and not files:
        fail(f"deploy/upstreams.json input '{name}' has neither pin_files nor files, so nothing ties it to this repository")
    for relative in pin_files:
        path = os.path.join(root, relative)
        if not os.path.isfile(path) or os.path.getsize(path) == 0:
            fail(f"deploy/upstreams.json input '{name}': pin file {relative} is missing or empty")
    for item in files:
        relative = item.get("path", "")
        path = os.path.join(root, relative)
        if not os.path.isfile(path):
            fail(f"deploy/upstreams.json input '{name}': vendored file {relative} is missing")
            continue
        with open(path, "rb") as handle:
            digest = hashlib.sha256(handle.read()).hexdigest()
        if digest != item.get("sha256"):
            fail(
                f"vendored file {relative} has SHA-256 {digest}, but deploy/upstreams.json records "
                f"{item.get('sha256')} for '{name}'; vendor files only from the recorded upstream release and update the entry with them"
            )

for note in notes:
    print(note)
if failures:
    for message in failures:
        print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)
print(
    f"OK: {len(allowed)} Swift packages, {len(actions)} actions, {len(python_allowed)} Python packages "
    f"and {len(upstreams['native'])} other inputs come from the sources deploy/upstreams.json allows"
)
PY
