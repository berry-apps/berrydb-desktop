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
#                        A remote `.binaryTarget` must match a binary_targets
#                        entry's URL and checksum, and a local one must be a
#                        vendored file listed under native; a `.systemLibrary`
#                        may not name `providers:`.
#   .github              every `uses:` is a local workflow or a listed action
#                        pinned by its full commit SHA, with the release tag in
#                        a trailing comment (the form Dependabot updates). A
#                        local action or workflow, wherever it is in the
#                        repository, is read the same way. Each file is also
#                        parsed as YAML (with Ruby's Psych), and a `uses` key
#                        in any other form fails.
#   deploy/requirements.in, deploy/requirements.txt
#                        every requirement and every locked package is a listed
#                        PyPI package; the lock pins each to one version with
#                        SHA-256 hashes; index options and URLs fail.
#   webapp/**/*.html     every script and stylesheet loaded from another host
#                        is listed under web with its exact URL and carries the
#                        recorded integrity value, or the entry records why it
#                        cannot; an external <base> or an inline import of an
#                        external URL fails.
#   vendored files       each recorded SHA-256 still matches, and each pin file
#                        exists.
#
# Owner and repository names compare case-insensitively and a trailing .git is
# optional, as on GitHub and in SwiftPM.
#
# With --verify-remote it also asks each action's upstream repository, with
# `git ls-remote`, which commit the tag in the version comment names, and fails
# unless that is the pinned SHA. Commits pushed to any repository in a fork
# network can be reached from the others in it, the upstream included
# (https://docs.github.com/en/pull-requests/reference/forks#permissions-of-forks),
# so a full SHA alone does not show the commit belongs to the listed upstream,
# and GitHub advises verifying that a pinned SHA is from the action's
# repository and not a fork
# (https://docs.github.com/en/actions/reference/security/secure-use#using-third-party-actions).
# The tag in the upstream repository ties the SHA to it. This needs network
# access to github.com; without the option nothing leaves the machine.
#
# Usage:  scripts/check-dependency-sources.sh [--verify-remote] [REPOSITORY_ROOT]
# Exit:   0 all sources allowed, 1 a check failed, 2 usage error.
set -euo pipefail

VERIFY_REMOTE=0
if [ "${1:-}" = "--verify-remote" ]; then
    VERIFY_REMOTE=1
    shift
fi
case "${1:-}" in -*) echo "check-dependency-sources: unknown option: $1" >&2; exit 2 ;; esac
[ "$#" -le 1 ] || { echo "usage: check-dependency-sources.sh [--verify-remote] [REPOSITORY_ROOT]" >&2; exit 2; }
ROOT="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
[ -d "$ROOT" ] || { echo "check-dependency-sources: no such directory: $ROOT" >&2; exit 2; }

exec python3 -I - "$ROOT" "$VERIFY_REMOTE" <<'PY'
import collections
import glob
import hashlib
import html.parser
import json
import os
import re
import subprocess
import sys

root = sys.argv[1]
verify_remote = sys.argv[2] == "1"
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
for section in ("swift_packages", "binary_targets", "github_actions", "python_packages", "web", "native"):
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
# it, but never records a root package's binary targets. Comments are blanked
# so prose about a dependency is not parsed. They are found by lexing the file
# as Swift does: a line-prefix rule would let `/*` on one line and `// */` on
# the next hide the code after `*/`, which the compiler reads. Each
# declaration is then found by its constructor name wherever it appears,
# whatever the spacing before its arguments, and an argument list this check
# cannot read in full fails rather than passing.
# SwiftPM reads Package@swift-<version>.swift instead of Package.swift when one
# matches the running toolchain, so such a file would declare dependencies this
# check never reads.
for path in sorted(glob.glob(os.path.join(root, "Package@swift*.swift"))):
    fail(f"{os.path.basename(path)}: SwiftPM would read this manifest instead of Package.swift; keep every declaration in Package.swift")


def without_swift_comments(source):
    """(source with every comment replaced by spaces, newlines kept, None) or
    (None, why it cannot be lexed). Only one-line "..." strings are read:
    interpolation, raw and multi-line strings and regex literals can each
    contain a quote or comment marker that a lexer this small would misplace,
    so they fail instead."""
    out = list(source)
    index = 0
    while index < len(source):
        char = source[index]
        if source.startswith("//", index):
            end = source.find("\n", index)
            end = len(source) if end < 0 else end
        elif source.startswith("/*", index):
            depth, end = 0, index
            while end < len(source):
                if source.startswith("/*", end):
                    depth, end = depth + 1, end + 2
                elif source.startswith("*/", end):
                    depth, end = depth - 1, end + 2
                    if depth == 0:
                        break
                else:
                    end += 1
            if depth:
                return None, f"line {source.count(chr(10), 0, index) + 1}: a block comment is never closed"
        elif char == "/":
            return None, f"line {source.count(chr(10), 0, index) + 1}: a `/` outside a comment or string (a regex literal or division) is not something this check reads"
        elif char == "#" and source[index + 1:index + 2] in ('"', "/", "#"):
            # `#"`, `##"` and `#/` open raw strings and extended regex
            # literals, whose content may hold `//` or `/*` without starting
            # a comment: `swiftc -dump-parse` (Swift 6.4) reads the code after
            # `let r = #//x/#;` as a declaration.
            return None, f"line {source.count(chr(10), 0, index) + 1}: a raw string or regex literal is not something this check reads; use a plain \"...\" string"
        elif source.startswith('"""', index):
            return None, f"line {source.count(chr(10), 0, index) + 1}: a multi-line string is not something this check reads; use a plain \"...\" string"
        elif char == '"':
            end = index + 1
            while end < len(source) and source[end] not in '"\n':
                if source.startswith("\\(", end):
                    return None, f"line {source.count(chr(10), 0, index) + 1}: string interpolation is not something this check reads; use a plain \"...\" string"
                if source[end] != "\\":
                    end += 1
                elif source[end + 1:end + 2] in ("", "\n"):
                    break
                else:
                    end += 2
            if end >= len(source) or source[end] != '"':
                return None, f"line {source.count(chr(10), 0, index) + 1}: a string is never closed on its line"
            index = end + 1
            continue
        else:
            index += 1
            continue
        for position in range(index, end):
            if out[position] != "\n":
                out[position] = " "
        index = end
    return "".join(out), None


try:
    with open(os.path.join(root, "Package.swift"), encoding="utf-8") as handle:
        manifest, lex_error = without_swift_comments(handle.read())
    if lex_error:
        fail(f"Package.swift {lex_error}")
        manifest = ""
except OSError as error:
    fail(f"Package.swift: cannot read it ({error})")
    manifest = ""


def call_arguments(start):
    """The text between the parenthesis at manifest[start] and its match."""
    depth = 0
    in_string = False
    index = start
    while index < len(manifest):
        char = manifest[index]
        if in_string:
            if char == "\\":
                index += 1
            elif char == '"':
                in_string = False
        elif char == '"':
            in_string = True
        elif char == "(":
            depth += 1
        elif char == ")":
            depth -= 1
            if depth == 0:
                return manifest[start + 1:index]
        index += 1
    return None


def literal_arguments(arguments):
    """The `label: "text"` arguments, or None when anything else is present."""
    pattern = re.compile(r'\s*([A-Za-z]+)\s*:\s*"([^"\\]*)"\s*(?:,|$)')
    values = {}
    position = 0
    while position < len(arguments):
        match = pattern.match(arguments, position)
        if not match or match.end() == position or match.group(1) in values:
            return None
        values[match.group(1)] = match.group(2)
        position = match.end()
    return values


def calls(name, allowed_other_use=None):
    """(position, argument text or None) for every use of the constructor.
    The argument text is None unless the use reads `.name(...)`. A use
    without a leading dot is not reported when allowed_other_use(position)
    says it is not a declaration at all."""
    found = []
    for match in re.finditer(r"\b" + name + r"\b", manifest):
        before = manifest[:match.start()].rstrip()
        after = len(manifest) - len(manifest[match.end():].lstrip())
        if not before.endswith("."):
            if allowed_other_use is None or not allowed_other_use(match.start(), match.end()):
                found.append((match.start(), None))
        elif manifest[after:after + 1] != "(":
            found.append((match.start(), None))
        else:
            found.append((match.start(), call_arguments(after)))
    return found


def line_of(position):
    return manifest.count("\n", 0, position) + 1


def package_word_is_not_a_declaration(start, end):
    """`package:` (the label of .product(name:package:)) and
    `let package = Package(`. Any other use of the word fails, so a quoted or
    commented spelling cannot hide a dependency."""
    if re.match(r"\s*:", manifest[end:]):
        return True
    return bool(re.search(r"\blet\s+$", manifest[:start])) and bool(re.match(r"\s*=\s*Package\s*\(", manifest[end:]))


for position, arguments in calls("package", package_word_is_not_a_declaration):
    if arguments is None:
        fail(f"Package.swift line {line_of(position)}: cannot read this use of `package`; declare dependencies as .package(url: \"https://github.com/<owner>/<repo>.git\", ...)")
        continue
    url = re.match(r'\s*url:\s*"([^"]*)"', arguments)
    if not url:
        snippet = " ".join(arguments.split())[:120]
        fail(f"Package.swift declares .package({snippet}); only .package(url:) dependencies from GitHub are allowed")
        continue
    repo = github_repo(url.group(1))
    if repo is None or repo not in allowed_repos:
        fail(f"Package.swift depends on {url.group(1)}, which is not a location deploy/upstreams.json allows")

# A binary target downloads a prebuilt archive (or uses a committed one) that
# Package.resolved never records. A remote one must be listed with its exact
# URL and checksum; a local one must be a vendored file whose SHA-256 this
# check recomputes.
binary_allowed = {}
for entry in upstreams["binary_targets"]:
    name = text(entry, "name")
    require_fields("binary_targets", name or "?", entry, ("name", "url", "checksum", "upstream", "owner", "pin"))
    if name in binary_allowed:
        fail(f"deploy/upstreams.json lists binary target '{name}' twice")
        continue
    binary_allowed[name] = entry
    if not text(entry, "url").startswith("https://"):
        fail(f"deploy/upstreams.json binary target '{name}': url must be an https URL")
    if not re.fullmatch(r"[0-9a-f]{64}", text(entry, "checksum")):
        fail(f"deploy/upstreams.json binary target '{name}': checksum must be the 64-character SHA-256 SwiftPM verifies")
    upstream = github_repo(entry.get("upstream"))
    if upstream is None or text(entry, "owner").lower() != upstream[0]:
        fail(f"deploy/upstreams.json binary target '{name}': upstream must be https://github.com/<owner>/<repo> of the listed owner")
    if entry.get("exception") is not None:
        fail(f"deploy/upstreams.json binary target '{name}': exceptions are not allowed for binary targets")
vendored_paths = {item.get("path") for entry in upstreams["native"] for item in entry.get("files", [])}
declared_binaries = set()
for position, arguments in calls("binaryTarget"):
    where = f"Package.swift line {line_of(position)}"
    values = literal_arguments(arguments) if arguments is not None else None
    if values is None or "name" not in values:
        fail(f"{where}: cannot read this binaryTarget; write .binaryTarget(name: \"...\", url: \"...\", checksum: \"...\") or .binaryTarget(name: \"...\", path: \"...\") with plain strings")
        continue
    if set(values) == {"name", "url", "checksum"}:
        entry = binary_allowed.get(values["name"])
        declared_binaries.add(values["name"])
        if entry is None:
            fail(f"{where}: binary target '{values['name']}' downloads {values['url']}, which deploy/upstreams.json does not list under binary_targets")
        elif values["url"] != text(entry, "url"):
            fail(f"{where}: binary target '{values['name']}' downloads {values['url']}, but deploy/upstreams.json allows only {text(entry, 'url')}")
        elif values["checksum"] != text(entry, "checksum"):
            fail(f"{where}: binary target '{values['name']}' has checksum {values['checksum']}, but deploy/upstreams.json records {text(entry, 'checksum')}")
    elif set(values) == {"name", "path"}:
        if values["path"] not in vendored_paths:
            fail(f"{where}: binary target '{values['name']}' uses {values['path']}, which no deploy/upstreams.json native entry records under files")
    else:
        fail(f"{where}: binary target '{values['name']}' has arguments {sorted(values)}; expected name, url and checksum, or name and path")
for name in binary_allowed:
    if name not in declared_binaries:
        fail(f"deploy/upstreams.json lists binary target '{name}', which Package.swift no longer declares; remove the entry")

# A system library links what the build machine has installed; the native
# entries record where that comes from. `providers:` would name packages from
# brew or apt instead, so it is not allowed.
for position, arguments in calls("systemLibrary"):
    where = f"Package.swift line {line_of(position)}"
    if arguments is None:
        fail(f"{where}: cannot read this use of `systemLibrary`")
    elif re.search(r"\bproviders\b", arguments):
        fail(f"{where}: a systemLibrary with providers names packages from a system package manager; record the library's source as a native entry in deploy/upstreams.json instead")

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

# Every `uses` key in each file, as GitHub's YAML parser sees it: in a flow
# mapping, as an explicit key, spelled with escapes or inside an anchor. Python
# has no YAML parser in its standard library; Ruby's Psych is part of Ruby's.
# The walk reads the syntax tree, so an alias is never expanded.
YAML_USES = r"""
require "yaml"
require "json"
def walk(node, found)
  case node
  when Psych::Nodes::Mapping
    node.children.each_slice(2) do |key, value|
      if key.is_a?(Psych::Nodes::Scalar) && key.value.downcase == "uses"
        found << (value.is_a?(Psych::Nodes::Scalar) ? value.value : nil)
      end
      walk(key, found)
      walk(value, found)
    end
  when Psych::Nodes::Alias
  else
    (node.children || []).each { |child| walk(child, found) }
  end
end
result = {}
ARGV.each do |path|
  begin
    stream = Psych.parse_stream(File.read(path))
    if stream.children.size > 1
      result[path] = { "error" => "holds #{stream.children.size} YAML documents; a workflow is one" }
    else
      found = []
      walk(stream, found)
      result[path] = { "uses" => found }
    end
  rescue Psych::Exception => error
    result[path] = { "error" => "is not valid YAML (#{error.message})" }
  end
end
puts JSON.generate(result)
"""


def yaml_uses(paths):
    """{path: (list of uses values, None for a value that is not a string) or an error string}"""
    environment = {key: value for key, value in os.environ.items() if key not in ("RUBYOPT", "RUBYLIB")}
    try:
        completed = subprocess.run(
            ["ruby", "-e", YAML_USES, "--", *paths],
            capture_output=True, text=True, timeout=120, env=environment,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return f"cannot run ruby to read the workflows as YAML ({error})"
    if completed.returncode != 0:
        return f"ruby could not read the workflows as YAML: {completed.stderr.strip()}"
    try:
        return json.loads(completed.stdout)
    except ValueError:
        return "ruby printed no readable result for the workflows"


USES = re.compile(r"^\s*(?:-\s+)?uses:\s*(.*)$")
REFERENCE = re.compile(r"^([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)(/[^@\s]*)?@([^\s]+)$")
SHA = re.compile(r"^[0-9a-f]{40}$")
VERSION_COMMENT = re.compile(r"^#\s*v?\d+(?:\.\d+)*\S*\s*$")
used_actions = set()
pinned_tags = {}  # (owner, repo, tag) -> [(pinned SHA, where)]
real_root = os.path.realpath(root)


def local_target(reference):
    """The file a local `uses:` reference runs, or None when it is not a file
    inside the repository. `./path` resolves against the checked-out
    workspace and `$/path` against the running commit of this repository
    (https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-syntax#jobsjob_idstepsuses);
    both are read here as paths from the repository root. A path ending in
    .yml or .yaml is a reusable workflow; any other path is an action
    directory, which GitHub runs from its action.yml or action.yaml
    (https://docs.github.com/en/actions/reference/workflows-and-actions/metadata-syntax)."""
    path = os.path.realpath(os.path.join(root, reference[2:]))
    if os.path.commonpath([path, real_root]) != real_root:
        return None
    if reference.endswith((".yml", ".yaml")):
        candidates = [path]
    else:
        candidates = [os.path.join(path, "action.yml"), os.path.join(path, "action.yaml")]
    for candidate in candidates:
        if os.path.isfile(candidate):
            return os.path.join(root, os.path.relpath(candidate, real_root))
    return None


def scan_workflow(path, parsed_uses):
    relative = os.path.relpath(path, root)
    scanned = collections.Counter()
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
            scanned[reference] += 1
            if reference.startswith(("./", "$/")):
                target = local_target(reference)
                if target is None:
                    fail(f"{where}: uses: {reference} names no action.yml, action.yaml or workflow file inside the repository")
                elif os.path.realpath(target) not in queued:
                    queued.add(os.path.realpath(target))
                    pending.append(target)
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
            else:
                tag = rest[1:].strip()
                key = (parsed.group(1).lower(), parsed.group(2).lower(), tag)
                pinned_tags.setdefault(key, []).append((parsed.group(4), where))
    # Anything the parser sees that the line scan did not read is written in
    # a form this check does not read, and fails.
    result = parsed_uses.get(path)
    if result is None:
        if parsed_uses:
            fail(f"{relative}: ruby returned no result for it")
        return
    if "error" in result:
        fail(f"{relative} {result['error']}")
        return
    for value in result["uses"]:
        if value is None:
            fail(f"{relative}: a uses key whose value is not a plain string (an alias, list or mapping); write `uses: <owner>/<repo>@<commit SHA> # <tag>` on one line")
        elif scanned[value] > 0:
            scanned[value] -= 1
        else:
            fail(f"{relative}: uses: {value} is not written as a one-line block `uses:` entry; write `- uses: <owner>/<repo>@<commit SHA> # <tag>` so this check reads it")


# The workflows, every action under .github/actions, and every file a local
# `uses: ./...` reference runs, wherever in the repository it is, followed
# until no new file turns up: a local action runs the actions it uses in the
# same job as the workflow that calls it.
pending = sorted(
    glob.glob(os.path.join(root, ".github", "workflows", "*.y*ml"))
    + glob.glob(os.path.join(root, ".github", "actions", "**", "action.y*ml"), recursive=True)
)
queued = {os.path.realpath(path) for path in pending}
while pending:
    workflow_files, pending = pending, []
    parsed_uses = yaml_uses(workflow_files)
    if isinstance(parsed_uses, str):
        fail(parsed_uses)
        parsed_uses = {}
    for path in workflow_files:
        scan_workflow(path, parsed_uses)


for name in actions:
    if name not in used_actions:
        fail(f"deploy/upstreams.json lists action '{name}', which no workflow uses; remove the entry")

TAG = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._+-]*$")


def tag_commit(owner, repo, tag):
    """(commit the tag names in the upstream repository, None) or (None, error)."""
    url = f"https://github.com/{owner}/{repo}"
    reference = f"refs/tags/{tag}"
    environment = dict(os.environ, GIT_TERMINAL_PROMPT="0")
    try:
        completed = subprocess.run(
            ["git", "ls-remote", url, reference, reference + "^{}"],
            capture_output=True, text=True, timeout=60, env=environment,
        )
    except (OSError, subprocess.TimeoutExpired) as error:
        return None, f"cannot list the tags of {url} ({error})"
    if completed.returncode != 0:
        return None, f"cannot list the tags of {url}: {completed.stderr.strip()}"
    refs = {}
    for line in completed.stdout.splitlines():
        sha, _, name = line.partition("\t")
        refs[name.strip()] = sha.strip()
    # An annotated tag lists the tag object and, under ^{}, the commit it
    # names; a lightweight tag lists the commit only.
    commit = refs.get(reference + "^{}") or refs.get(reference)
    if commit is None:
        return None, f"{url} has no tag {tag}"
    return commit, None


if verify_remote:
    for (owner, repo, tag), pins in sorted(pinned_tags.items()):
        if not TAG.match(tag):
            for _, where in pins:
                fail(f"{where}: the version comment '# {tag}' is not a tag name this check can look up")
            continue
        commit, error = tag_commit(owner, repo, tag)
        for sha, where in pins:
            if error:
                fail(f"{where}: {error}")
            elif sha != commit:
                fail(
                    f"{where}: {owner}/{repo}@{sha} is not the commit tag {tag} names in "
                    f"https://github.com/{owner}/{repo} ({commit}); a SHA from a fork resolves under "
                    f"the upstream's name, so pin the tag's own commit"
                )

# --- Python packages ----------------------------------------------------------
# deploy/requirements.in names what the release needs; deploy/requirements.txt
# is pip-compile's lock of it and everything it pulls in, each at an exact
# version with the SHA-256 of every file PyPI publishes for that version. The
# release installs with `pip install --require-hashes`, and pip is what
# refuses a package or file outside the lock. This check makes sure every
# locked package is listed here, so each has a recorded upstream, and that
# neither file names another index or a URL.


def normalize(name):
    return re.sub(r"[-_.]+", "-", name.lower())


python_allowed = {}
for entry in upstreams["python_packages"]:
    name = normalize(text(entry, "name"))
    require_fields("python_packages", name or "?", entry, ("name", "index", "upstream", "owner", "pin"))
    if text(entry, "index") != "https://pypi.org/simple":
        fail(f"deploy/upstreams.json python package '{name}': index must be https://pypi.org/simple")
    upstream = github_repo(entry.get("upstream"))
    if upstream is None or text(entry, "owner").lower() != upstream[0]:
        fail(f"deploy/upstreams.json python package '{name}': upstream must be https://github.com/<owner>/<repo> of the listed owner")
    if entry.get("exception") is not None:
        fail(f"deploy/upstreams.json python package '{name}': exceptions are not allowed for Python packages")
    if name in python_allowed:
        fail(f"deploy/upstreams.json lists Python package '{name}' twice")
    python_allowed[name] = entry


def read_lines(relative):
    try:
        with open(os.path.join(root, relative), encoding="utf-8") as handle:
            return handle.read().splitlines()
    except OSError as error:
        fail(f"{relative}: cannot read it ({error})")
        return []


def requirement_name(requirement, where):
    """The normalized package name, or None after reporting why not."""
    if "://" in requirement or re.search(r"\s@\s|^(git|hg|svn|bzr)\+", requirement):
        fail(f"{where}: '{requirement}' names a URL; packages come from PyPI only")
        return None
    match = re.match(r"^([A-Za-z0-9][A-Za-z0-9._-]*)", requirement)
    if not match:
        fail(f"{where}: cannot read a package name from '{requirement}'")
        return None
    return normalize(match.group(1))


required = set()
for number, line in enumerate(read_lines("deploy/requirements.in"), 1):
    requirement = re.sub(r"(^|\s)#.*$", "", line).strip()
    where = f"deploy/requirements.in:{number}"
    if not requirement:
        continue
    if requirement.startswith("-"):
        fail(f"{where}: option '{requirement}' is not allowed; packages come from PyPI only")
        continue
    name = requirement_name(requirement, where)
    if name is not None:
        required.add(name)

# The lock: comment lines, and one entry per package joined across its
# backslash continuations, `name==version --hash=sha256:<digest> ...`.
locked = {}
entries = []
current = None
for number, line in enumerate(read_lines("deploy/requirements.txt"), 1):
    stripped = line.strip()
    if current is None:
        if not stripped or stripped.startswith("#"):
            continue
        current = [number, ""]
    content = re.sub(r"(^|\s)#.*$", "", stripped)
    continued = content.endswith("\\")
    current[1] += " " + content.rstrip("\\").strip()
    if not continued:
        entries.append(current)
        current = None
if current is not None:
    entries.append(current)
for number, entry_text in entries:
    where = f"deploy/requirements.txt:{number}"
    words = entry_text.split()
    requirement = words[0]
    options = words[1:]
    if requirement.startswith("-"):
        fail(f"{where}: option '{entry_text.strip()}' is not allowed; the lock holds only `name==version --hash=sha256:...` entries")
        continue
    name = requirement_name(entry_text.strip(), where)
    if name is None:
        continue
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*==[A-Za-z0-9.+!_-]+", requirement):
        fail(f"{where}: '{requirement}' is not pinned to one exact version (name==version)")
    hashes = [option for option in options if re.fullmatch(r"--hash=sha256:[0-9a-f]{64}", option)]
    others = [option for option in options if option not in hashes]
    if others:
        fail(f"{where}: {name} carries {' '.join(others)}; only --hash=sha256:<digest> options are allowed")
    if not hashes:
        fail(f"{where}: {name} has no --hash=sha256 digest; regenerate the lock with pip-compile --generate-hashes")
    if name in locked:
        fail(f"{where}: {name} is locked twice (also at deploy/requirements.txt:{locked[name]})")
        continue
    locked[name] = number
    if name not in python_allowed:
        fail(f"{where}: Python package '{name}' is not listed in deploy/upstreams.json; add it with its canonical upstream")
for name in sorted(required):
    if name not in locked:
        fail(f"deploy/requirements.in requires '{name}', which deploy/requirements.txt does not lock; regenerate the lock")
for name in python_allowed:
    if name not in locked:
        fail(f"deploy/upstreams.json lists Python package '{name}', which deploy/requirements.txt no longer locks; remove the entry")
if locked and not required:
    fail(f"deploy/requirements.txt locks {', '.join(sorted(locked))}, but deploy/requirements.in requires nothing; regenerate the lock")

# --- Website pages --------------------------------------------------------------
# Every script and stylesheet a page under webapp/ loads from another host must
# be listed in "web" with its exact URL. A listed input carries the integrity
# value its tags must have (with crossorigin, without which the browser does
# not check it), or a no_integrity record of why it cannot, with the condition
# that removes it.

web_allowed = {}
for entry in upstreams["web"]:
    url = text(entry, "url")
    require_fields("web", url or "?", entry, ("name", "version", "url", "kind", "upstream", "owner", "source", "pin"))
    if url in web_allowed:
        fail(f"deploy/upstreams.json lists web input {url} twice")
        continue
    web_allowed[url] = entry
    if not url.startswith("https://"):
        fail(f"deploy/upstreams.json web input {url}: url must be an https URL")
    if text(entry, "kind") not in ("script", "stylesheet"):
        fail(f"deploy/upstreams.json web input {url}: kind must be script or stylesheet")
    upstream = github_repo(entry.get("upstream"))
    if upstream is None or text(entry, "owner").lower() != upstream[0]:
        fail(f"deploy/upstreams.json web input {url}: upstream must be https://github.com/<owner>/<repo> of the listed owner")
    integrity = text(entry, "integrity")
    missing = entry.get("no_integrity")
    if integrity and missing is not None:
        fail(f"deploy/upstreams.json web input {url}: records both an integrity value and no_integrity")
    elif integrity:
        if not re.fullmatch(r"sha(256|384|512)-[A-Za-z0-9+/]+={0,2}", integrity):
            fail(f"deploy/upstreams.json web input {url}: integrity {integrity!r} is not a sha256, sha384 or sha512 integrity value")
    elif isinstance(missing, dict):
        for key in ("reason", "removal_condition"):
            if not text(missing, key):
                fail(f"deploy/upstreams.json web input {url}: no_integrity has no '{key}'")
        notes.append(f"note: {url} loads without an integrity check ({text(missing, 'reason')} Removal condition: {text(missing, 'removal_condition')})")
    else:
        fail(f"deploy/upstreams.json web input {url}: record its integrity value, or no_integrity with a reason and a removal condition")

# A browser parses a URL by the WHATWG URL Standard
# (https://url.spec.whatwg.org/#concept-basic-url-parser): it removes tab, LF
# and CR anywhere, trims leading and trailing spaces and control characters,
# and reads a backslash as a slash in http and https URLs, so `\\host/x.js`,
# `/\host/x.js` and `ht<tab>tps://host/x.js` all load from another host. Rather
# than follow those rules, only a plain relative or root-relative path counts
# as local, and every other value must be a listed URL exactly.
LOCAL_PATH = re.compile(r"(?!//)[A-Za-z0-9._~/-]+(?:\?[^#]*)?(?:#.*)?")
LOADING_RELS = {"stylesheet", "preload", "modulepreload", "prefetch", "import"}
# <script src> in HTML; <script href> and <script xlink:href> in SVG
# (https://www.w3.org/TR/SVG2/interact.html#ScriptElement).
SCRIPT_SOURCES = ("src", "href", "xlink:href")
SKIP = re.compile(r"(?:\s+|/\*.*?\*/)*", re.S)                 # CSS spaces and comments
SKIP_JS = re.compile(r"(?:\s+|/\*.*?\*/|//[^\n]*)*", re.S)    # JavaScript spaces and comments
CSS_IMPORT_TARGET = re.compile(r"""(?i:url\()?(?:\s*)(?:"([^"]*)"|'([^']*)'|([^\s"'();]+))""")
JS_STRING = re.compile(r""""([^"]*)"|'([^']*)'|`([^`]*)`""")


def is_local(value):
    return bool(LOCAL_PATH.fullmatch(value))


def shown(value):
    """The value with control characters written as escapes."""
    return re.sub(r"[\x00-\x1f\x7f]", lambda match: f"\\x{ord(match.group()):02x}", value)


CSS_ESCAPE = re.compile(r"\\(?:([0-9A-Fa-f]{1,6})[ \t\n\r\f]?|(.))", re.S)


def css_unescaped(text):
    """The text with CSS escapes (https://www.w3.org/TR/css-syntax-3/#consume-escaped-code-point)
    decoded, so `@\69mport` reads as `@import`. An escaped quote, backslash
    or control character becomes U+FFFD, which no local path contains."""
    def decode(match):
        if match.group(1):
            point = int(match.group(1), 16)
            char = chr(point) if 0 < point <= 0x10FFFF and not 0xD800 <= point <= 0xDFFF else "\ufffd"
        else:
            char = match.group(2)
        return "\ufffd" if char in "\"'\\" or ord(char) < 0x20 or char == "\x7f" else char
    return CSS_ESCAPE.sub(decode, text)


def css_imports(text):
    """(target, None) for each @import whose target this check reads, or (None,
    why not). Every `@import` is read, even one inside a comment or string,
    so no lexer state can hide one."""
    text = css_unescaped(text)
    for match in re.finditer(r"@import", text, re.I):
        position = SKIP.match(text, match.end()).end()
        target = CSS_IMPORT_TARGET.match(text, position)
        value = next((group for group in target.groups() if group is not None), None) if target else None
        if not value:
            yield None, "has an @import whose target this check cannot read"
        else:
            yield value, None


def js_imports(text):
    """(specifier, None) for each import or re-export of a string literal, or
    (None, why not) for an import() of anything else. A specifier needs a
    quote: prose such as "adapted from https://..." in a comment is not an
    import."""
    for match in re.finditer(r"\b(import|from)\b", text):
        position = SKIP_JS.match(text, match.end()).end()
        dynamic = match.group(1) == "import" and text.startswith("(", position)
        if dynamic:
            position = SKIP_JS.match(text, position + 1).end()
        literal = JS_STRING.match(text, position)
        if literal:
            yield next(group for group in literal.groups() if group is not None), None
        elif dynamic:
            yield None, "imports a computed URL with import(), which this check cannot read"


class PageScan(html.parser.HTMLParser):
    def __init__(self):
        super().__init__(convert_charrefs=True)
        self.loads = []        # (line, kind, url, attributes)
        self.problems = []     # (line, message)
        self.inline = None

    def handle_starttag(self, tag, attribute_list):
        line = self.getpos()[0]
        names = collections.Counter(name for name, _ in attribute_list)
        if tag in ("script", "link", "base", "style"):
            # The first of two same-named attributes is the one a browser
            # uses, and a dict would keep the last.
            for name, count in sorted(names.items()):
                if count > 1:
                    self.problems.append((line, f"a <{tag}> tag has more than one {name} attribute"))
        attributes = {}
        for name, value in attribute_list:
            attributes.setdefault(name, value or "")
        if tag == "base" and "href" in attributes and not is_local(attributes["href"]):
            self.problems.append((line, f"<base href=\"{shown(attributes['href'])}\"> would load every relative script from another host"))
        elif tag == "script":
            if attributes.get("type", "").strip().lower() == "importmap":
                self.problems.append((line, "an import map can map a module name to any URL, and this check does not read import maps"))
            for name in SCRIPT_SOURCES:
                if name in attributes and not is_local(attributes[name]):
                    self.loads.append((line, "script", attributes[name], attributes))
        elif tag == "link" and LOADING_RELS & set(attributes.get("rel", "").lower().split()):
            if "href" in attributes and not is_local(attributes["href"]):
                self.loads.append((line, "stylesheet" if "stylesheet" in attributes["rel"].lower().split() else "script", attributes["href"], attributes))
        if tag in ("script", "style"):
            self.inline = (tag, line)

    def handle_endtag(self, tag):
        if tag in ("script", "style"):
            self.inline = None

    def handle_data(self, data):
        if not self.inline:
            return
        tag, line = self.inline
        for value, problem in (css_imports(data) if tag == "style" else js_imports(data)):
            if problem:
                self.problems.append((line, f"an inline <{tag}> {problem}"))
            elif not is_local(value):
                self.problems.append((line, f"an inline <{tag}> imports {shown(value)}; load it with a listed <script> or <link> tag instead"))


# This is an inventory of what the pages load, not a boundary: an inline
# script can still add a script element at run time. Only a
# Content-Security-Policy header sent with the pages would enforce the list.
used_web = set()
for path in sorted(glob.glob(os.path.join(root, "webapp", "**", "*.html"), recursive=True)):
    relative = os.path.relpath(path, root)
    scan = PageScan()
    with open(path, encoding="utf-8") as handle:
        scan.feed(handle.read())
    scan.close()
    for line, message in scan.problems:
        fail(f"{relative}:{line}: {message}")
    for line, kind, url, attributes in scan.loads:
        where = f"{relative}:{line}"
        if url.startswith("//"):
            fail(f"{where}: {shown(url)} has no scheme; load it from a listed https:// URL")
            continue
        entry = web_allowed.get(url)
        if entry is None:
            fail(f"{where}: {kind} {shown(url)} is not listed under web in deploy/upstreams.json")
            continue
        used_web.add(url)
        if text(entry, "kind") != kind:
            fail(f"{where}: {url} is loaded as a {kind}, but deploy/upstreams.json lists it as a {text(entry, 'kind')}")
        expected = text(entry, "integrity")
        found = attributes.get("integrity", "").strip()
        if expected:
            if found != expected:
                fail(f"{where}: {url} has integrity {found or 'none'}, but deploy/upstreams.json records {expected}")
            if attributes.get("crossorigin", None) not in ("", "anonymous"):
                fail(f"{where}: {url} needs crossorigin=\"anonymous\", or the browser does not check its integrity")
        elif found:
            fail(f"{where}: {url} carries an integrity attribute, but deploy/upstreams.json records why it cannot have one")
for url in web_allowed:
    if url not in used_web:
        fail(f"deploy/upstreams.json lists web input {url}, which no page under webapp/ loads; remove the entry")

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
if verify_remote:
    print(f"verified {len(pinned_tags)} action tags against their upstream repositories")
print(
    f"OK: {len(allowed)} Swift packages, {len(binary_allowed)} binary targets, {len(actions)} actions, {len(python_allowed)} Python packages, {len(web_allowed)} website scripts and stylesheets "
    f"and {len(upstreams['native'])} other inputs come from the sources deploy/upstreams.json allows"
)
PY
