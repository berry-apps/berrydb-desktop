#!/usr/bin/env bash
# Fails when a resolved package brings something the build would use without
# compiling it from reviewed source, and deploy/upstreams.json does not list
# it: a ready-made binary, or a plugin or macro, which SwiftPM runs on the
# build machine.
#
# scripts/check-dependency-sources.sh reads the app's own Package.swift.
# Package.resolved pins the commit of every other package, but not what its
# manifest declares, so an update of a pin can add such a target. This script
# reads what `swift package resolve` left in the scratch directory:
#   - workspace-state.json, where SwiftPM records each binary it downloaded or
#     found in a package, with its address and checksum. Each must equal an
#     entry of package_binaries;
#   - the manifests in checkouts/, where every `.plugin(name:` and `.macro(name:`
#     must be an entry of package_plugins. They are read as text, without
#     running them, so one in a comment counts too.
#
# Every package has to be a checkout of its pinned commit. The one exception is
# a path dependency whose real path is this repository: its source is the code
# under review, and check-dependency-sources.sh reads its manifest.
#
# scripts/check-resolved-pins.sh runs it after resolving, which is when SwiftPM
# downloads the binaries. A listed binary that is not there fails while its
# package is resolved, since SwiftPM would then fetch it later, unread. The App
# Store manifest leaves Sparkle out, package and binary.
#
# Usage:  scripts/check-package-artifacts.sh [--scratch-path DIR]  (default .build)
# Exit:   0 everything found is listed, 1 a check failed, 2 usage error.
set -euo pipefail

SCRATCH=.build
case "$#:${1:-}" in
    0:) ;;
    2:--scratch-path) SCRATCH="$2" ;;
    *) echo "usage: check-package-artifacts.sh [--scratch-path DIR]" >&2; exit 2 ;;
esac
cd "$(dirname "${BASH_SOURCE[0]}")/.."

exec python3 -I - "$SCRATCH" <<'PY'
import glob
import json
import os
import re
import sys

scratch = sys.argv[1]
problems = []


def load(path):
    try:
        with open(path, encoding="utf-8") as handle:
            return json.load(handle)
    except (OSError, ValueError) as error:
        sys.exit(f"check-package-artifacts: cannot read {path}: {error}")


upstreams = load("deploy/upstreams.json")
state_file = os.path.join(scratch, "workspace-state.json")
state = load(state_file)
try:
    binaries = {(e["package"], e["name"]): (e["url"], e["checksum"]) for e in upstreams["package_binaries"]}
    plugins = {(e["package"], e["name"]) for e in upstreams["package_plugins"]}
    # Swift 6.1.2 writes version 7 (Sources/Workspace/Workspace+State.swift at
    # its release tag), and so does 6.4.4. Another layout could hold a binary
    # where this script does not look.
    if state["version"] != 7:
        sys.exit(f"check-package-artifacts: {state_file} has version {state['version']}; this script reads version 7")
    dependencies, artifacts = state["object"]["dependencies"], state["object"]["artifacts"]
    prebuilts = state["object"].get("prebuilts", [])
    if not dependencies:
        sys.exit(f"check-package-artifacts: {state_file} lists no package; run it after `swift package resolve`")

    for artifact in artifacts:
        package, name, source = artifact["packageRef"]["identity"], artifact["targetName"], artifact["source"]
        found = (source.get("url"), source.get("checksum"))
        if (package, name) not in binaries:
            problems.append(f"package '{package}' brings the binary '{name}' ({found[0] or source['type']}), which package_binaries does not list")
        elif found != binaries[package, name]:
            problems.append(f"the binary '{name}' of package '{package}' comes from {found[0]} with checksum {found[1]}, but package_binaries records {' with checksum '.join(binaries[package, name])}")
    resolved = {dependency["packageRef"]["identity"] for dependency in dependencies}
    present = {(artifact["packageRef"]["identity"], artifact["targetName"]) for artifact in artifacts}
    for package, name in binaries:
        if package in resolved and (package, name) not in present:
            problems.append(f"package '{package}' is resolved, but SwiftPM recorded no binary '{name}' for it")
    for prebuilt in prebuilts:
        problems.append(f"SwiftPM downloaded a prebuilt library: {json.dumps(prebuilt)[:200]}")

    DECLARATION = re.compile(r"\.(plugin|macro)\s*\(\s*(?:name\s*:\s*\"([^\"\\]*)\")?")
    for dependency in dependencies:
        package = dependency["packageRef"]["identity"]
        # Only a checkout of the pinned commit holds what was reviewed: not a
        # package under edit, from a directory or from a registry.
        # A path dependency is this repository or it is refused. samefile
        # follows symlinks, so only the directory itself counts.
        if dependency["state"]["name"] == "fileSystem":
            path = dependency["state"]["path"]
            if os.path.isabs(path) and os.path.isdir(path) and os.path.samefile(path, "."):
                continue
            problems.append(f"package '{package}' is read from the directory {path}, which is not this repository")
            continue
        if dependency["state"]["name"] != "sourceControlCheckout":
            problems.append(f"package '{package}' is in the state '{dependency['state']['name']}', not a checkout of its pinned commit")
            continue
        manifests = sorted(glob.glob(os.path.join(glob.escape(os.path.join(scratch, "checkouts", dependency["subpath"])), "Package*.swift")))
        if not manifests:
            problems.append(f"package '{package}' has no manifest in {scratch}/checkouts/{dependency['subpath']}")
        for manifest in manifests:
            with open(manifest, encoding="utf-8") as handle:
                text = handle.read()
            for match in DECLARATION.finditer(text):
                if (package, match.group(2)) not in plugins:
                    line = text.count("\n", 0, match.start()) + 1
                    problems.append(f"package '{package}' names the {match.group(1)} '{match.group(2) or 'without a plain name'}' ({os.path.basename(manifest)} line {line}), which package_plugins does not list")
except (KeyError, TypeError, AttributeError) as error:
    sys.exit(f"check-package-artifacts: {state_file} or deploy/upstreams.json does not have the expected fields ({error!r})")

if problems:
    print("check-package-artifacts: the resolved packages bring more than deploy/upstreams.json lists:", file=sys.stderr)
    for problem in problems:
        print(f"  {problem}", file=sys.stderr)
    sys.exit(1)
print(f"check-package-artifacts: OK, {len(artifacts)} binaries and the plugins of {len(dependencies)} packages are listed")
PY
