#!/usr/bin/env python3
"""Generate the third-party notices, and check them.

After a dependency update, Dependabot pull requests included, one command
brings every notice up to date; commit what it changes:

    make notices

That is `swift package resolve` followed by this script with --update. The
modes:

  --update          Read the packages Package.resolved pins from their
                    checkouts (--checkouts, default .build/checkouts) and
                    write collected.json and the three notice files. Needs the
                    network only for a text a package does not carry, such as
                    BoringSSL's license, and only when its revision moved.
  --update-mermaid  Read the packages bundled into mermaid.min.js from the
                    npm registry, for the release mermaid-version.txt records,
                    and write components.json and the notice files. Run it after
                    scripts/vendor-mermaid.py. Installs and runs nothing.
  --write           Write the notice files again from the committed records,
                    after editing the manifest or a template. No network.
  --check           Fail when a notice is missing or out of date. No network.
                    With --checkouts it also reads the packages again.
  --bundle DIR      Write the notices of one app bundle. DIR is the bundle's
                    Contents/Resources/Acknowledgements. scripts/make_app.sh
                    calls it. No network.
  --check-bundle DIR
                    Fail when that folder is not what --bundle writes.

BERRYDB_PACKAGE_PATH is the root package, default this repository; a relative
path starts at its root. Package.resolved and .build/checkouts are read there.

Inputs, all under deploy/third-party unless named otherwise:

  manifest.json     Written by hand: what has to be known about a component
                    and cannot be read from it.
  templates/        The prose of the three notice files.
  collected.json    Written by --update: the version, revision, copyright
                    lines and text digests of every Swift package.
  mermaid/components.json
                    Written by --update-mermaid: the same for each npm package.

Outputs: THIRD-PARTY-NOTICES.md, and NOTICE-SwiftPackages.txt and
NOTICE-Mermaid.txt in deploy/third-party-notices. Those two are also where the
collected texts are kept; the records name each text by its SHA-256.

An update stops, and nothing is written, when something needs a person to read
it. The message names the file to read and the manifest entry to change:

  - a license text whose terms `terms` in the manifest does not list. The SPDX
    expression of a package comes from that table, never from a guess;
  - a license file or a vendored BoringSSL nobody has classified;
  - a copyright holder, or a link into another project's sources, that a
    package's sources did not have when they were last read;
  - ignored code whose lines in the package's Package.swift changed, so that
    the app may link it now;
  - code listed as contained in a package that is no longer found there;
  - a native library whose pin moved past the release that was read;
  - an npm package in Mermaid's lockfile that is neither in the bundle nor
    excluded with a reason.

Standard library only. It has to run with the Python 3.9 of the Xcode command
line tools, because scripts/make_app.sh calls it. Run it with python3 -I.
"""
from __future__ import annotations

import argparse
import base64
import hashlib
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import tarfile
import textwrap
import urllib.parse
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent.parent
DATA = "deploy/third-party"
MANIFEST = DATA + "/manifest.json"
COLLECTED = DATA + "/collected.json"
COMPONENTS = DATA + "/mermaid/components.json"
TEMPLATES = DATA + "/templates"
TEXTS = "deploy/third-party-notices"
NOTICES = "THIRD-PARTY-NOTICES.md"
PACKAGE_TEXTS = TEXTS + "/NOTICE-SwiftPackages.txt"
MERMAID_TEXTS = TEXTS + "/NOTICE-Mermaid.txt"
FREETDS_NOTICE = "NOTICE-FreeTDS.txt"
UPSTREAMS = "deploy/upstreams.json"
MERMAID_SCRIPT = "Packages/BerryUI/Sources/Resources/mermaid.min.js"
MERMAID_RECORD = "Packages/BerryUI/Sources/Resources/mermaid-version.txt"
UPDATE_COMMAND = "make notices"

VARIANTS = ("appstore", "developer-id")
# The only hosts a text is ever read from.
HOSTS = ("registry.npmjs.org", "raw.githubusercontent.com", "boringssl.googlesource.com")
LICENSE_LIKE = re.compile(
    r"^(licen[cs]e|notice|copying|third-?party-?notices?)[\w-]*(\.(txt|md|markdown|rst|terms|html))?$", re.IGNORECASE
)
LICENSE_WORD = re.compile(r"^(licen[cs]e|notice|copying|copyright)\b", re.IGNORECASE)
# Folders of a package that no app target compiles.
NOT_COMPILED = {
    ".git", ".github", "Tests", "IntegrationTests", "Benchmarks", "benchmarks", "Examples", "Samples",
    "Documentation", "docs", "Docs", "dev", "scripts", "Snippets",
}
SOURCE_SUFFIXES = (".swift", ".c", ".h", ".cc", ".cpp", ".hpp", ".m", ".mm", ".S", ".inc")
RULE = "-" * 78


class NoticeError(Exception):
    """One or more problems, each a line for the reader."""

    def __init__(self, problems):
        self.problems = [problems] if isinstance(problems, str) else list(problems)
        super().__init__("\n".join(self.problems))


# --- Text ---------------------------------------------------------------------


def normalise(text):
    """A text as the notice files hold it: unchanged apart from line ends,
    trailing whitespace and blank lines around it."""
    return "\n".join(line.rstrip() for line in text.replace("\r\n", "\n").split("\n")).strip("\n")


def digest(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def one_line(text):
    """Without comment markers and line breaks, to find a sentence in it."""
    text = re.sub(r"(?m)^\s*(///?|/?\*+/?|#)\s?", "", text)
    return re.sub(r"\s+", " ", text).strip()


YEAR = r"(?:19|20)\d\d"
# A sentence of a license about copyright, which names no holder. A holder is
# named after the word, with a year or as authors or contributors.
ABOUT_COPYRIGHT = re.compile(
    r"\[yyyy\]|\[name|copyright (?:licenses?|notices?|owners?|holders?|statements?|interests?|laws?|ownership|and|or|in|to|status)\b",
    re.IGNORECASE,
)


def plain(line):
    """A line of a license or of a comment, without the comment marks."""
    return re.sub(r"\s*\*/$", "", re.sub(r"^[\s*/#>-]+", "", line).strip())


def is_copyright(line):
    if ABOUT_COPYRIGHT.search(line) or line.isupper():
        return False
    named = re.search(YEAR + r"|\bauthors\b|\bcontributors\b", line, re.IGNORECASE)
    if re.match(r"\(c\) |© ", line):
        return named is not None
    start = re.search(r"\bcopyright\b", line, re.IGNORECASE)
    return start is not None and start.start() <= 40 and (named or re.search(r"\(c\)|©", line, re.IGNORECASE)) is not None


def copyright_lines(text):
    """The copyright statements of a license text, in order, each once."""
    lines = [re.sub(r"[ .]*all rights reserved\.?$", "", line, flags=re.IGNORECASE) for line in map(plain, text.split("\n")) if is_copyright(line)]
    return list(dict.fromkeys(lines))


def terms_digest(text):
    """Identifies license terms whoever the holder is: a digest of the text
    without its copyright lines, a title line, case and line breaks."""
    kept = []
    for line in map(plain, text.split("\n")):
        if is_copyright(line):
            continue
        if re.fullmatch(r"\(?(the )?(mit|isc|bsd)[\w -]* licen[cs]e( \(\w+\))?\)?[.:]?", line, re.IGNORECASE):
            continue
        kept.append(line)
    return digest(re.sub(r"\s+", " ", " ".join(kept)).strip().lower())


def license_file(name):
    """Whether a file of a Swift package holds terms or notices, whatever its
    suffix, as in LICENSE.BSD. A source file does not."""
    return LICENSE_LIKE.match(name) or (LICENSE_WORD.match(name) and not name.endswith(SOURCE_SUFFIXES))


def excerpt(text, bounds, where):
    """The lines from the one holding bounds["from"] to the one holding
    bounds["to"], without comment markers."""
    lines = [re.sub(r"^\s*(?:///?|\*(?!/)) ?", "", line) for line in text.replace("\r\n", "\n").split("\n")]
    first = next((i for i, line in enumerate(lines) if bounds["from"] in line), None)
    last = None if first is None else next((i for i in range(first, len(lines)) if bounds["to"] in lines[i]), None)
    if last is None:
        raise NoticeError(f"{where}: no passage from '{bounds['from']}' to '{bounds['to']}'")
    return normalise("\n".join(lines[first : last + 1]))


def wrapped(prefix, items):
    """`prefix a; b; c` over as many lines as it needs."""
    return textwrap.fill(
        prefix + "; ".join(items), width=78, subsequent_indent="    ", break_long_words=False, break_on_hyphens=False
    )


HEADING = re.compile(r"^" + RULE + r"\n((?:NOTICE of|Applies to): (?:.+\n)+?)" + RULE + r"\n", re.MULTILINE)
SECTIONS = re.compile(r"^(?:NOTICE files|License texts)\n=+\n", re.MULTILINE)


def read_texts(relative):
    """The texts a notice file holds, by digest."""
    path = ROOT / relative
    if not path.is_file():
        return {}
    texts = {}
    for section in SECTIONS.split(path.read_text(encoding="utf-8"))[1:]:
        headings = list(HEADING.finditer(section))
        for heading, following in zip(headings, headings[1:] + [None]):
            text = normalise(section[heading.end() : following.start() if following else len(section)])
            texts[digest(text)] = text
    return texts


def text_blocks(prefix, uses, texts):
    """The section listing each text once, under every component it is for.
    `uses` is a list of (label, digest)."""
    by_digest = {}
    for label, key in uses:
        by_digest.setdefault(key, []).append(label)
    blocks = []
    for key, labels in by_digest.items():
        text = texts[key]
        if HEADING.search(text + "\n") or SECTIONS.search(text + "\n"):
            raise NoticeError(f"the text of {labels[0]} holds a line this file format uses as a heading")
        blocks.append(f"{RULE}\n{wrapped(prefix, labels)}\n{RULE}\n{text}\n")
    return "\n".join(blocks)


# --- Files --------------------------------------------------------------------


def read(relative):
    try:
        return (ROOT / relative).read_text(encoding="utf-8")
    except (OSError, ValueError) as error:
        raise NoticeError(f"{relative}: cannot read it ({error})")


def of_root_package(relative):
    """`relative` in the root package, which BERRYDB_PACKAGE_PATH names."""
    return str(pathlib.Path(os.environ.get("BERRYDB_PACKAGE_PATH") or ".") / relative)


def read_json(relative):
    try:
        return json.loads(read(relative))
    except ValueError as error:
        raise NoticeError(f"{relative}: cannot read it as JSON ({error})")


def as_json(data):
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def write_all(files):
    """Write each file that changes, and say which."""
    for relative, content in files.items():
        path = ROOT / relative
        if path.is_file() and path.read_text(encoding="utf-8") == content:
            continue
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
        print(f"wrote {relative}")


def repository(url):
    url = str(url).strip().rstrip("/")
    return url[:-4] if url.endswith(".git") else url


def label_of(entry):
    return entry.get("version") or entry.get("revision") or ""


def fetch(url):
    parts = urllib.parse.urlsplit(url)
    if parts.scheme != "https" or parts.hostname not in HOSTS:
        raise NoticeError(f"refusing to read {url}: not https on one of {', '.join(HOSTS)}")
    try:
        with urllib.request.urlopen(url, timeout=120) as response:
            final = urllib.parse.urlsplit(response.geturl())
            if final.scheme != "https" or final.hostname not in HOSTS:
                raise NoticeError(f"{url} redirects to {response.geturl()}, which is not an allowed source")
            return response.read()
    except OSError as error:
        raise NoticeError(f"cannot read {url} ({error})")


# --- Swift packages -----------------------------------------------------------


def compiled_files(root, skip):
    """Paths, relative to a checkout, of the files outside the folders no app
    target compiles and outside `skip`."""
    for directory, subdirectories, files in os.walk(root):
        here = os.path.relpath(directory, root).replace(os.sep, "/")
        here = "" if here == "." else here + "/"
        subdirectories[:] = sorted(
            name for name in subdirectories if name not in NOT_COMPILED and here + name not in skip
        )
        for name in sorted(files):
            if here + name not in skip:
                yield here + name


HOLDER_YEARS = re.compile(
    r"copyright\b|\(c\)|©|\b" + YEAR + r"\b(\s*[-–,]\s*(present|\d{2,4})\b)?|all rights reserved\.?", re.IGNORECASE
)
# A proposal is a document, so a link to one says nothing about code.
LINK = re.compile(r"\b(?!github\.com/[\w.-]+/swift-evolution/)((?:github|gitlab)\.com/[\w.-]+/[\w.-]+)/(?:-/)?(?:blob|tree|commit|raw|blame)/")


def origins(root, skip):
    """{copyright holder or linked repository: {file: years}} over the
    sources of a checkout. A copyright line names whoever wrote a file, and
    code taken from another project usually links the file it came from. The
    package's manifest is not code of the app."""
    found = {}
    for relative in compiled_files(root, skip):
        if not relative.endswith(SOURCE_SUFFIXES) or re.fullmatch(r"Package(@swift-[\d.]+)?\.swift", relative):
            continue
        text = (pathlib.Path(root) / relative).read_text(encoding="utf-8", errors="replace")
        for match in re.finditer(r"copyright\b[^\n]*", text, re.IGNORECASE):
            line = match.group(0)
            dated = re.search(r"\(c\)|©|\b" + YEAR + r"\b", line, re.IGNORECASE)
            # Newer headers name the authors without a year.
            named = re.search(r"\b(?:[Aa]uthors|[Cc]ontributors)\b", line) and not ABOUT_COPYRIGHT.search(line)
            if not dated and not named:
                continue
            holder = re.sub(r"\s+", " ", HOLDER_YEARS.sub("", line)).strip(" ,-–.*/")
            holder = re.sub(r"^YEARS ", "", holder)
            if holder and not re.search(r"[<>]", holder):
                years = found.setdefault(holder, {}).setdefault(relative, set())
                years.update(int(year) for year in re.findall(r"\b(" + YEAR + r")\b", line))
        for match in LINK.finditer(text):
            found.setdefault(match.group(1), {}).setdefault(relative, set())
    return found


def span(holder, years):
    first, last = min(years), max(years)
    return f"Copyright (c) {first if first == last else f'{first}-{last}'} {holder}"


def matched(checkout, reader, what):
    """The value a file of the checkout states, from {"file", "pattern"}."""
    path = checkout / reader["file"]
    found = re.search(reader["pattern"], path.read_text(encoding="utf-8", errors="replace"), re.DOTALL) if path.is_file() else None
    if found is None:
        raise NoticeError(f"{what}: {reader['file']} no longer states it where the manifest says ({reader['pattern']})")
    return ".".join(found.groups())


class Package:
    """Reads one pinned package from its checkout."""

    def __init__(self, identity, entry, checkout, state, terms, texts, previous, online):
        self.identity, self.entry, self.checkout = identity, entry, checkout
        self.state, self.terms, self.texts = state, terms, texts
        self.previous, self.online = previous, online
        self.problems = []
        self.label = label_of(state)
        contains = entry.get("contains", [])
        # A vendored library with a license of its own is described by that
        # license, not by the headers of its files.
        self.opaque = {path for part in contains if part.get("headersNotRead") for path in part["paths"]}
        self.ignored = set(entry.get("ignored", {}))
        self.origins = origins(checkout, self.opaque | self.ignored)

    def problem(self, message):
        self.problems.append(f"{self.identity} {self.label}: {message}")

    def keep(self, text):
        text = normalise(text)
        self.texts[digest(text)] = text
        return digest(text)

    def file_text(self, relative):
        path = self.checkout / relative
        if not path.is_file():
            raise NoticeError(f"{relative} is not in the package")
        return path.read_text(encoding="utf-8", errors="replace")

    def spdx(self, used, stated, what):
        """The SPDX expression of the license texts, from the terms the
        manifest lists. `stated` is the manifest entry, which may give one
        itself, with the reason."""
        if stated.get("spdx"):
            return stated["spdx"]
        known = []
        for text in used:
            if text["role"] != "license":
                continue
            terms = terms_digest(self.texts[text["sha256"]])
            if terms not in self.terms:
                self.problem(
                    f"{what}: the terms of {text['file']} are not ones that were read before. Read that text, then "
                    f'add {{"spdx": "<expression>", "sha256": "{terms}"}} to `terms` in {MANIFEST}'
                )
            elif self.terms[terms] not in known:
                known.append(self.terms[terms])
        if not known:
            self.problem(f"{what}: no license is established")
        return " AND ".join(known)

    def copyright(self, stated, used, files, what):
        """The lines the manifest asks for: "texts" for those of the texts,
        {"headers": holder} for the years of a holder over the source files,
        a line that has to be in the files or the texts, {"line", "pattern"}
        for one the files state in several forms, {"line", "reason"} for one
        that is in neither, or {"oneOf": [...]} for such lines of which a
        release has some and at least one."""

        def stated_by(item):
            if isinstance(item, dict):
                return any(re.search(item["pattern"], self.file_text(name)) for name in files or [])
            return any(one_line(item) in one_line(self.texts[text["sha256"]]) for text in used) or any(
                item in one_line(self.file_text(name)) for name in files or []
            )

        lines = []
        for item in stated.get("copyright", ["texts"]):
            if item == "texts":
                for text in used:
                    lines += copyright_lines(self.texts[text["sha256"]])
            elif isinstance(item, str) or "line" in item:
                if (isinstance(item, str) or "pattern" in item) and not stated_by(item):
                    self.problem(f"{what}: neither its files nor its texts say '{item if isinstance(item, str) else item['pattern']}' any more")
                lines.append(item if isinstance(item, str) else item["line"])
            elif "oneOf" in item:
                there = [line for line in item["oneOf"] if stated_by(line)]
                if not there:
                    self.problem(f"{what}: it states none of the copyright lines the manifest lists")
                lines += [line if isinstance(line, str) else line["line"] for line in there]
            else:
                seen = self.origins.get(item["headers"], {})
                inside = files if files is not None else [name for name in seen if name.startswith("Sources/")] or list(seen)
                years = set().union(*(seen.get(name, set()) for name in inside))
                if years:
                    lines.append(span(item["headers"], years))
                else:
                    self.problem(f"{what}: no source file names '{item['headers']}' as a copyright holder any more")
        lines = list(dict.fromkeys(lines))
        notes = stated.get("copyrightNotes", {})
        return [next((f"{line} ({note})" for part, note in notes.items() if part in line), line) for line in lines]

    def covered(self, used):
        """The nested license files the root license repeats, so that they need
        no entry of their own. The manifest names them; the text is compared."""
        root = one_line("\n".join(self.texts[text["sha256"]] for text in used))
        paths = set()
        for path in self.entry.get("repeatedInLicense", []):
            if (self.checkout / path).is_file() and one_line(self.file_text(path)) in root:
                paths.add(path)
        return paths

    def still_ignored(self):
        """An ignored folder is code the app does not link, as Package.swift
        says. `packageManifest` holds every line there that mentions it, so
        that a release which links it stops the update."""
        lines = [line.strip() for line in self.file_text("Package.swift").split("\n")] if (self.checkout / "Package.swift").is_file() else []
        for path, stated in self.entry.get("ignored", {}).items():
            expected = stated.get("packageManifest")
            if expected is None or not (self.checkout / path).exists():
                continue
            if [line for line in lines if expected["mentions"] in line] != expected["lines"]:
                self.problem(
                    f"{path} is ignored in {MANIFEST}, but the lines of Package.swift that mention {expected['mentions']} "
                    f"changed. Read whether an app for macOS links it now: then list it under `contains`, or else "
                    f"correct `packageManifest`"
                )

    def role(self, name):
        return "notice" if re.match(r"notice|third", name.rsplit("/", 1)[-1], re.IGNORECASE) else "license"

    def files_under(self, paths):
        """The source files of a contained part, or None for a folder whose
        headers are not read."""
        files = []
        for path in paths:
            full = self.checkout / path
            if full.is_dir():
                files += [f"{path}/{name}" for name in compiled_files(full, set()) if name.endswith(SOURCE_SUFFIXES)]
            elif full.is_file():
                files.append(path)
            else:
                raise NoticeError(f"{path} is no longer in the package")
        return files

    def contained(self, part):
        what = part["name"]
        files = self.files_under(part["paths"])
        record = {"id": part["id"]}
        for field in ("version", "revision"):
            stated = part.get(field)
            if stated is not None:
                record[field] = matched(self.checkout, stated, f"its {field}") if isinstance(stated, dict) else stated
        for item in part.get("evidence", []):
            if one_line(item["text"]) not in one_line(self.file_text(item["file"])):
                raise NoticeError(
                    f"{item['file']} no longer says '{item['text']}'. Read where the code comes from now, and correct "
                    f"or remove the entry in {MANIFEST}"
                )
        before = next((old for old in self.previous.get("contains", []) if old["id"] == part["id"]), {})
        used = []
        for text in part.get("texts", []):
            used.append(self.contained_text(text, record, before))
        if used:
            record["texts"] = used
        if part.get("textsOf") is None:
            record["spdx"] = self.spdx(used, part, what)
        record["copyright"] = self.copyright(part, used, files, what)
        return record

    def contained_text(self, text, record, before):
        role = text.get("role", "license")
        if "url" not in text:
            body = self.file_text(text["file"])
            source = text["file"]
            if "excerpt" in text:
                body, source = excerpt(body, text["excerpt"], source), "header of " + source
            return {"file": source, "role": role, "sha256": self.keep(body)}
        url = text["url"].replace("{revision}", record.get("revision") or text.get("revision", ""))
        source = text["file"]
        old = next((item for item in before.get("texts", []) if item.get("url") == url and item["file"] == source), None)
        if old is not None and old["sha256"] in self.texts:
            return old
        if not self.online:
            raise NoticeError(f"the text at {url} was not collected; run `{UPDATE_COMMAND}`")
        body = fetch(url)
        if text.get("base64"):
            body = base64.b64decode(body)
        body = body.decode("utf-8")
        if "excerpt" in text:
            body = excerpt(body, text["excerpt"], url)
        print(f"read {url}")
        return {"file": source, "role": role, "url": url, "sha256": self.keep(body)}

    def collect(self):
        record = dict(self.state)
        parts = self.entry.get("contains", [])
        claimed = {text.get("file") for part in parts for text in part.get("texts", []) if "url" not in text}
        claimed |= {part[field]["file"] for part in parts for field in ("version", "revision") if isinstance(part.get(field), dict)}
        used, nested = [], []
        self.still_ignored()
        for relative in compiled_files(self.checkout, self.ignored):
            if "/" in relative:
                nested.append(relative)
            elif license_file(relative) and normalise(self.file_text(relative)):
                used.append({"file": relative, "role": self.role(relative), "sha256": self.keep(self.file_text(relative))})
        claimed |= self.covered(used)
        for relative in nested:
            name = relative.rsplit("/", 1)[-1]
            if relative not in claimed and (
                license_file(name) or name in ("hash.txt", "vendored-sources.txt")
            ):
                self.problem(
                    f"{relative} is not classified. Read it, then list the code it belongs to under `contains` in "
                    f"{MANIFEST}, or it or its folder under `ignored` with the reason"
                )
        used.sort(key=lambda text: (text["role"], text["file"]))
        if not any(text["role"] == "license" for text in used):
            self.problem("its checkout has no LICENSE or COPYING file; find the license the project states for this version")
            record.update(spdx="", copyright=[], texts=used)
        else:
            record["spdx"] = self.spdx(used, self.entry, "its license")
            record["copyright"] = self.copyright(self.entry, used, None, "its copyright")
            record["texts"] = used
        reviewed = set(self.entry.get("reviewed", []))
        for name, places in sorted(self.origins.items()):
            if name not in reviewed:
                self.problem(
                    f"{next(iter(places))} names '{name}', which its sources did not when they were last read. Read that file. "
                    f"Code from another project goes under `contains` in {MANIFEST}; then add the name to `reviewed`"
                )
        contains = []
        for part in parts:
            try:
                contains.append(self.contained(part))
            except NoticeError as error:
                for message in error.problems:
                    self.problem(f"{part['name']}: {message}")
        if contains:
            record["contains"] = contains
        return record


def in_variant(entry, variant):
    return variant is None or variant in entry.get("variants", VARIANTS)


def reason_problems(manifest):
    """What the manifest states and no file confirms needs its reason."""
    problems = []

    def need(entry, field, message):
        if not str(entry.get(field) or "").strip():
            problems.append(f"{message} without `{field}` in {MANIFEST}")

    for identity, package in manifest["packages"].items():
        for path, stated in package.get("ignored", {}).items():
            need(stated, "reason", f"{identity}: ignores {path}")
        for part in [package] + package.get("contains", []):
            where = identity if part is package else f"{identity}, {part['name']}"
            if part.get("spdx"):
                need(part, "spdxReason", f"{where}: states an SPDX expression")
            for source in [part] + part.get("texts", []):
                if isinstance(source.get("revision"), str):
                    need(source, "revisionReason", f"{where}: states a revision")
            for line in part.get("copyright", []):
                if isinstance(line, dict) and "line" in line and "pattern" not in line:
                    need(line, "reason", f"{where}: states '{line['line']}'")
    mermaid = manifest.get("mermaid", {})
    for name, rule in mermaid.get("packages", {}).items():
        need(rule, "reason", f"mermaid: has a rule for {name}")
    for rule in mermaid.get("excluded", []):
        need(rule, "reason", f"mermaid: excludes {', '.join(rule['packages'])}")
    for rule in mermaid.get("inlined", []):
        need(rule, "source", f"mermaid: lists packages inside {rule['inside']}")
    return problems


def pin_problems(manifest, collected, resolved, variant):
    """Whether Package.resolved, the manifest and collected.json name the same
    packages, from the same repositories."""
    problems = []
    pins = {str(pin["identity"]): pin for pin in resolved.get("pins") or []}
    packages = manifest["packages"]
    recorded = {
        str(entry.get("identity")): repository(entry.get("upstream", ""))
        for entry in read_json(UPSTREAMS).get("swift_packages") or []
    }
    for identity, pin in pins.items():
        location = repository(pin.get("location", ""))
        entry = packages.get(identity)
        if entry is None:
            problems.append(
                f"{identity} ({location}): {MANIFEST} has no entry for this package. Read its license and sources, "
                f"then add one"
            )
            continue
        if repository(entry["location"]).lower() != location.lower():
            problems.append(
                f"{identity}: Package.resolved takes it from {location}, but {MANIFEST} describes "
                f"{repository(entry['location'])}. Read the package at its new location, then correct `location` and "
                f"`upstream`"
            )
        upstream = recorded.get(identity, "")
        if upstream and upstream.lower() != location.lower() and repository(entry.get("upstream", "")).lower() != upstream.lower():
            problems.append(f"{identity}: a fork of {upstream} ({UPSTREAMS}), which `upstream` in {MANIFEST} does not say")
        state = {key: pin["state"][key] for key in ("version", "revision") if pin.get("state", {}).get(key)}
        record = (collected or {}).get("packages", {}).get(identity)
        if collected is not None and (record is None or {key: record.get(key) for key in ("version", "revision") if record.get(key)} != state):
            problems.append(
                f"{identity} {label_of(state)}: the notices were written for {label_of(record) if record else 'no version of it'}. "
                f"Run `{UPDATE_COMMAND}` and commit what it changes"
            )
    for identity, entry in packages.items():
        if identity not in pins and in_variant(entry, variant):
            hint = "" if entry.get("variants") is None else (
                ". An App Store build rewrites Package.resolved without it: git checkout Package.resolved"
            )
            problems.append(f"{identity}: {MANIFEST} describes it, but Package.resolved does not pin it{hint}")
    if collected is not None:
        for identity in collected.get("packages", {}):
            if identity not in packages:
                problems.append(f"{identity}: {COLLECTED} still lists it; run `{UPDATE_COMMAND}`")
    return problems


def collect_packages(manifest, collected, resolved, checkouts, texts, variant, allow_missing, online):
    """What --update writes to collected.json, read from the checkouts. A
    package that needs none keeps its record."""
    problems, packages = [], {}
    terms = {item["sha256"]: item["spdx"] for item in manifest["terms"]}
    directories = {path.name.lower(): path for path in checkouts.iterdir() if path.is_dir()} if checkouts.is_dir() else {}
    pins = {str(pin["identity"]): pin for pin in resolved.get("pins") or []}
    for identity in sorted(manifest["packages"]):
        entry = manifest["packages"][identity]
        previous = collected.get("packages", {}).get(identity, {})
        pin = pins.get(identity)
        checkout = directories.get(repository(entry["location"]).rsplit("/", 1)[-1].lower())
        if pin is None or not in_variant(entry, variant) or (checkout is None and identity in allow_missing):
            if previous:
                packages[identity] = previous
            continue
        if checkout is None:
            problems.append(f"{identity}: no checkout in {checkouts}; resolve the packages first (swift package resolve)")
            continue
        state = {key: pin["state"][key] for key in ("version", "revision") if pin["state"].get(key)}
        head = subprocess.run(
            ["git", "-C", str(checkout), "rev-parse", "HEAD"], capture_output=True, text=True, check=False
        ).stdout.strip()
        if head != state["revision"]:
            problems.append(
                f"{identity}: {checkout} is at {head or 'no commit'}, but Package.resolved pins {state['revision']}; "
                f"resolve the packages again (swift package resolve)"
            )
            continue
        package = Package(identity, entry, checkout, state, terms, texts, previous, online)
        packages[identity] = package.collect()
        problems += package.problems
    return {"description": "Written by scripts/third-party/generate-notices.py --update.", "packages": packages}, problems


# --- Mermaid ------------------------------------------------------------------


def registry_package(name, version):
    """(metadata, tarball bytes) of a release, checked against the registry's
    SHA-512 of the tarball."""
    base = "https://registry.npmjs.org/"
    metadata = json.loads(fetch(f"{base}{name.replace('/', '%2F')}/{version}"))
    dist = metadata.get("dist", {})
    url, integrity = dist.get("tarball", ""), dist.get("integrity", "")
    if metadata.get("name") != name or metadata.get("version") != version or not url.startswith(f"{base}{name}/-/"):
        raise NoticeError(f"{name} {version}: the registry describes another package or tarball")
    tarball = fetch(url)
    if integrity != "sha512-" + base64.b64encode(hashlib.sha512(tarball).digest()).decode():
        raise NoticeError(f"{name} {version}: the tarball does not match the registry's integrity value {integrity}")
    return metadata, tarball


def tar_member(archive, name):
    try:
        member = archive.getmember(name)
    except KeyError:
        raise NoticeError(f"the tarball has no {name}")
    if not member.isreg():
        raise NoticeError(f"{name} in the tarball is not a regular file")
    return archive.extractfile(member).read()


def npm_texts(name, version, tarball, rule, texts):
    """The license and notice files at the root of a package. Members are
    read into memory; nothing is extracted. `rule` is what the manifest says
    about the package: `files` to take instead of all, for one offered under
    a choice of licenses, or `licenseIn` a passage of another file."""
    override = rule.get("licenseIn")
    used = []
    with tarfile.open(fileobj=io.BytesIO(tarball), mode="r:gz") as archive:
        for member in archive.getmembers():
            folder, _, file = member.name.rpartition("/")
            if member.isreg() and folder.count("/") == 0 and LICENSE_LIKE.match(file) and file in rule.get("files", [file]):
                text = normalise(archive.extractfile(member).read().decode("utf-8"))
                texts[digest(text)] = text
                role = "notice" if re.match(r"notice|third", file, re.IGNORECASE) else "license"
                used.append({"file": file, "role": role, "sha256": digest(text)})
        if override is not None:
            root = archive.getmembers()[0].name.split("/", 1)[0]
            body = tar_member(archive, f"{root}/{override['file']}").decode("utf-8")
            text = excerpt(body, override["excerpt"], f"{name} {version} {override['file']}")
            texts[digest(text)] = text
            used.append({"file": f"passage of {override['file']}", "role": "license", "sha256": digest(text)})
    used.sort(key=lambda text: (text["role"], text["file"].lower()))
    if not any(text["role"] == "license" for text in used):
        raise NoticeError(
            f"{name} {version}: its tarball has no license file. Find where the package states its license and add it "
            f"to mermaid.packages in {MANIFEST}"
        )
    return used


def npm_component(name, version, manifest, texts, lock_integrity=None):
    """The record of one npm release, and its tarball. The SPDX expression is
    the registry's; for a package that states none there, the terms of its
    license file decide, from the same table as for Swift packages."""
    rule = manifest["mermaid"].get("packages", {}).get(name, {})
    metadata, tarball = registry_package(name, version)
    if lock_integrity and lock_integrity != metadata["dist"]["integrity"]:
        raise NoticeError(f"{name} {version}: Mermaid's lockfile pins another tarball than the registry serves")
    used = npm_texts(name, version, tarball, rule, texts)
    terms = {item["sha256"]: item["spdx"] for item in manifest["terms"]}
    digests = [terms_digest(texts[text["sha256"]]) for text in used if text["role"] == "license"]
    read_before = " AND ".join(dict.fromkeys(terms[key] for key in digests if key in terms))
    spdx = metadata.get("license")
    if not isinstance(spdx, str) or not spdx or spdx.upper().startswith("SEE "):
        if not read_before or any(key not in terms for key in digests):
            raise NoticeError(
                f"{name} {version}: the registry states no SPDX license ({spdx!r}). Read its license file, then add "
                f'{{"spdx": "<expression>", "sha256": "{digests[0]}"}} to `terms` in {MANIFEST}'
            )
        spdx = read_before
    elif read_before and all(key in terms for key in digests) and read_before not in spdx:
        raise NoticeError(f"{name} {version}: the registry states {spdx}, but its license file is {read_before}")
    record = {"name": name, "version": version, "spdx": spdx.strip("()"), "integrity": metadata["dist"]["integrity"]}
    record["copyright"] = list(rule.get("copyright", []))
    for text in used:
        if text["role"] == "license":
            record["copyright"] += [line for line in copyright_lines(texts[text["sha256"]]) if line not in record["copyright"]]
    if not record["copyright"]:
        author = metadata.get("author") or {}
        author = author.get("name", "") if isinstance(author, dict) else str(author)
        if author:
            record["author"] = author
    record["texts"] = used
    return record, tarball


def unquote(value):
    return value[1:-1] if value[:1] in "'\"" and value[:1] == value[-1:] else value


def read_lockfile(text):
    """(importers, snapshots, integrity) of a pnpm lockfile. It is YAML in one
    fixed layout, so indentation is enough to read the parts used here."""
    importers, snapshots, integrity = {}, {}, {}
    section = key = group = name = None
    for line in text.split("\n"):
        if not line.strip():
            continue
        indent, content = len(line) - len(line.lstrip()), line.strip()
        entry = re.match(r"('[^']+'|[^\s'][^\s]*?):(?: (.*))?$", content)
        if indent == 0:
            section = content.rstrip(":").split(":")[0]
        elif entry is None:
            continue
        elif indent == 2:
            key, group = unquote(entry.group(1)), None
            {"importers": importers, "snapshots": snapshots}.get(section, {})[key] = {}
        elif indent == 4:
            group = entry.group(1)
            if section == "packages" and group == "resolution":
                found = re.search(r"integrity: ([\w+/=-]+)", content)
                if found:
                    integrity[key] = found.group(1)
        elif section == "importers" and indent == 6:
            name = unquote(entry.group(1))
        elif section == "importers" and indent == 8 and entry.group(1) == "version":
            importers[key].setdefault(group, {})[name] = unquote(entry.group(2))
        elif section == "snapshots" and indent == 6 and group == "dependencies":
            snapshots[key][unquote(entry.group(1))] = unquote(entry.group(2))
    return importers, snapshots, integrity


PNPM_SOURCE = re.compile(r"\.pnpm/([^/]+)/node_modules/((?:@[^/]+/)?[^/]+)/")


def mapped_packages(source_map):
    """(name, version) of every npm package with a file in a source map."""
    found = set()
    for source in source_map["sources"]:
        match = PNPM_SOURCE.search(source)
        if match:
            name = match.group(2)
            found.add((name, match.group(1)[len(name) + 1 :].split("_", 1)[0]))
    return found


def exclusion(name, version, rules):
    for rule in rules:
        for pattern in rule["packages"]:
            if pattern in (name, f"{name}@{version}") or (pattern.endswith("/*") and name.startswith(pattern[:-1])):
                return rule
    return None


def lockfile_closure(importers, snapshots, start):
    """Every (name, version) reached from Mermaid's dependencies and from
    `start`, through dependencies only."""
    seen, queue = set(), []
    for name, version in importers.get("packages/mermaid", {}).get("dependencies", {}).items():
        if not version.startswith("link:"):
            queue.append((name, version))
    for name, version in start:
        key = next((key for key in snapshots if re.sub(r"\(.*$", "", key) == f"{name}@{version}"), None)
        if key is not None:
            queue.append((name, key[len(name) + 1 :]))
    while queue:
        name, version = queue.pop()
        plain = re.sub(r"\(.*$", "", version)
        if (name, plain) not in seen:
            seen.add((name, plain))
            queue += snapshots.get(f"{name}@{version}", {}).items()
    return seen


def mermaid_record():
    lines = (line.split(None, 1) for line in read(MERMAID_RECORD).split("\n") if line and not line.startswith("#"))
    return {words[0]: words[1].strip() for words in lines if len(words) == 2}


def classify_mermaid(rules, bundled, prebuilt, lockfile, sources):
    """(groups, excluded): which npm packages are in the bundle, each group
    with the reason it is known, and which the lockfile names but the bundle
    does not hold."""
    importers, snapshots, _ = lockfile
    problems, groups = [], [("bundle", None, sorted(bundled))]
    groups.append(("prebuilt", "@mermaid-js/parser", sorted(prebuilt - bundled)))
    present = bundled | prebuilt
    for rule in rules.get("inlined", []):
        inside = {version for name, version in present if name == rule["inside"]}
        parser = rule["inside"] == "@mermaid-js/parser"
        if not parser and inside != {rule["readAt"]}:
            problems.append(
                f"{rule['inside']} is at {', '.join(sorted(inside)) or 'no version'}, but the packages inside its own "
                f"build were read at {rule['readAt']}. Read that build again and correct mermaid.inlined in {MANIFEST}"
            )
        names = [tuple(item.rsplit("@", 1)) for item in rule["packages"]]
        groups.append(("prebuilt" if parser else "inlined", rule["inside"], names))
        present = present | set(names)
    for source, _ in sources:
        # A package that ships its own bundle leaves its parts without a version.
        match = re.search(r"node_modules/((?:@[^/]+/)?[^/]+)/", source)
        if match and not PNPM_SOURCE.search(source) and match.group(1) not in {name for name, _ in present}:
            problems.append(f"{source} is in the bundle, but no package {match.group(1)} is listed; add it to mermaid.inlined in {MANIFEST}")
    excluded = []
    for name, version in sorted(lockfile_closure(importers, snapshots, present) - present):
        rule = exclusion(name, version, rules.get("excluded", []))
        if rule is None:
            problems.append(
                f"{name} {version} is in Mermaid's lockfile and not in the bundle's source maps. Find out why and list "
                f"it under mermaid.excluded in {MANIFEST} with the reason, or under mermaid.inlined"
            )
            continue
        importing = re.compile(r"(?:from|import|require\()\s*[\"']" + re.escape(name) + r"(?:/[^\"']*)?[\"']")
        importer = None if rule.get("importIsNoCode") else next((source for source, content in sources if importing.search(content or "")), None)
        if importer is not None:
            problems.append(f"{name} {version} is excluded in {MANIFEST}, but the bundled file {importer} imports it")
        excluded.append({"name": name, "version": version, "reason": rule["reason"]})
    if problems:
        raise NoticeError(problems)
    return groups, excluded


def collect_mermaid(manifest, texts):
    rules, record = manifest["mermaid"], mermaid_record()
    version = record["version"]
    bundle, tarball = npm_component("mermaid", version, manifest, texts)
    if bundle["integrity"] != record["integrity"]:
        raise NoticeError(f"{MERMAID_RECORD} records another tarball than the registry serves")
    with tarfile.open(fileobj=io.BytesIO(tarball), mode="r:gz") as archive:
        if hashlib.sha256(tar_member(archive, "package/dist/mermaid.min.js")).hexdigest() != record["sha256"]:
            raise NoticeError(f"{MERMAID_RECORD} records another mermaid.min.js than the tarball holds")
        source_map = json.loads(tar_member(archive, "package/dist/mermaid.min.js.map"))
    tag = urllib.parse.quote(f"mermaid@{version}")
    lockfile = read_lockfile(
        fetch(f"https://raw.githubusercontent.com/mermaid-js/mermaid/{tag}/pnpm-lock.yaml").decode("utf-8")
    )
    sources = list(zip(source_map["sources"], source_map.get("sourcesContent") or []))
    # The bundle includes the published chunks of Mermaid's own parser
    # package, which hold further packages; its own source maps name them.
    chunks = [match.group(1) for match in (re.search(r"/parser/(dist/.+)$", name) for name in source_map["sources"]) if match]
    prebuilt, parser = set(), None
    if chunks:
        parser, tarball = npm_component("@mermaid-js/parser", rules["parserVersion"], manifest, texts)
        with tarfile.open(fileobj=io.BytesIO(tarball), mode="r:gz") as archive:
            for chunk in chunks:
                part = json.loads(tar_member(archive, f"package/{chunk}.map"))
                prebuilt |= mapped_packages(part)
                sources += list(zip(part["sources"], part.get("sourcesContent") or []))
                # The chunk in the tarball has to be the one in the bundle.
                content = next((body for name, body in sources if name.endswith("/parser/" + chunk)), None)
                if content is not None and content != tar_member(archive, f"package/{chunk}").decode("utf-8"):
                    raise NoticeError(f"@mermaid-js/parser {rules['parserVersion']} is not the one in the bundle ({chunk} differs)")
    groups, excluded = classify_mermaid(rules, mapped_packages(source_map), prebuilt, lockfile, sources)
    components, problems = [], []
    for group, inside, packages in groups:
        if group == "bundle" and parser is not None:
            components.append({**parser, "group": "bundle"})
        for name, number in packages:
            print(f"reading {name} {number}")
            try:
                component, _ = npm_component(name, number, manifest, texts, lockfile[2].get(f"{name}@{number}"))
            except NoticeError as error:
                problems += error.problems
                continue
            component["group"] = group
            if inside:
                component["inside"] = inside
            components.append(component)
    if problems:
        raise NoticeError(problems)
    return {
        "description": "Written by scripts/third-party/generate-notices.py --update-mermaid.",
        "bundle": {**bundle, "source": record["source"], "sha256": record["sha256"]},
        "components": components,
        "excluded": excluded,
    }


BANNER = re.compile(r"/\*[*!].*?\*/", re.DOTALL)
LICENSE_WORDS = re.compile(r"@license|licen[cs]ed? |copyright|\(c\)|©", re.IGNORECASE)


def banner_problems(script, components, credits, texts):
    """Whether everything the license comments of the bundle name is in the
    notices. esbuild keeps one kind at its place in the file and gathers the
    others in "Bundled license information" blocks at the end, under the file
    each came from."""
    problems = []
    versions = {}
    for component in components:
        versions.setdefault(component["name"].lower(), set()).add(component["version"])
    known = one_line("\n".join(list(texts) + [line for component in components for line in component["copyright"]] + credits)).lower()
    for banner in BANNER.findall(script):
        if not LICENSE_WORDS.search(banner):
            continue
        for path in re.findall(r"^((?:@[\w.-]+/)?[\w.-]+)/[^\s:]+:$", banner, re.MULTILINE):
            if path.lower() not in versions:
                problems.append(f"{MERMAID_SCRIPT} has a license comment of '{path}', which {COMPONENTS} does not list")
        for name, version in re.findall(r"@license\s+(@?[\w./-]+)\s+v?(\d+\.\d+\.\d+)", banner):
            if version not in versions.get(name.lower(), set()):
                problems.append(f"{MERMAID_SCRIPT} has the license comment of {name} {version}, which {COMPONENTS} does not list")
        for raw in banner.split("\n"):
            line = re.sub(r"^[\s*/!(]+|\s*\*+[/)]?$", "", raw).strip()
            # One line may hold the name, the copyright and the license.
            for part in map(str.strip, line.split("|")):
                if re.search(r"copyright\b|\(c\)\s|©", part, re.IGNORECASE) and one_line(part).lower() not in known:
                    problems.append(f"{MERMAID_SCRIPT} carries '{part}', which neither the notices nor mermaid.credits in {MANIFEST} name")
    return problems


def mermaid_problems(manifest, components, texts):
    if "mermaid" not in manifest:
        return []
    problems, record = [], mermaid_record()
    bundle = components["bundle"]
    script = (ROOT / MERMAID_SCRIPT).read_bytes()
    actual = hashlib.sha256(script).hexdigest()
    if (bundle["version"], bundle["sha256"]) != (record.get("version"), actual):
        problems.append(
            f"Mermaid: {COMPONENTS} describes {bundle['version']} (sha256 {bundle['sha256'][:12]}), but {MERMAID_SCRIPT} "
            f"is {record.get('version')} (sha256 {actual[:12]}). Run scripts/third-party/generate-notices.py --update-mermaid"
        )
    stated = manifest["native"]["mermaid"]
    if (stated["spdx"], stated["copyright"]) != (bundle["spdx"], bundle["copyright"]):
        problems.append(
            f"Mermaid: native.mermaid in {MANIFEST} states {stated['spdx']}, {'; '.join(stated['copyright'])}, but the "
            f"license of {bundle['version']} is {bundle['spdx']}, {'; '.join(bundle['copyright'])}"
        )
    everything = [bundle] + components["components"]
    for component in everything:
        if not component.get("spdx") or not any(text["role"] == "license" for text in component["texts"]):
            problems.append(f"{component['name']} {component['version']}: {COMPONENTS} gives no license or no license text")
    listed = {(component["name"], component["version"]) for component in everything}
    for item in components["excluded"]:
        if not item.get("reason"):
            problems.append(f"{item['name']} {item['version']}: excluded in {COMPONENTS} without a reason")
        if (item["name"], item["version"]) in listed:
            problems.append(f"{item['name']} {item['version']}: {COMPONENTS} both lists and excludes it")
    credits = [line for credit in manifest["mermaid"].get("credits", []) for line in credit["lines"]]
    comments = one_line("\n".join(banner for banner in BANNER.findall(script.decode("utf-8"))))
    for line in credits + [line for rule in manifest["mermaid"].get("packages", {}).values() for line in rule.get("copyright", [])]:
        if one_line(line) not in comments:
            problems.append(f"mermaid in {MANIFEST} has '{line}', which {MERMAID_SCRIPT} does not carry")
    return problems + banner_problems(script.decode("utf-8"), everything, credits, [texts[key] for component in everything for key in (text["sha256"] for text in component["texts"]) if key in texts])


# --- Libraries, tools and vendored files --------------------------------------


def native_versions(manifest):
    """{id: {"version", "revision"?}} from the pin files, with the problems."""
    problems, versions = [], {}
    recorded = {entry["name"]: entry for entry in read_json(UPSTREAMS).get("native") or []}
    for identity, entry in manifest["native"].items():
        name = entry["name"]
        source = recorded.pop(name, None)
        if source is None:
            problems.append(f"'{name}': {MANIFEST} describes it, but {UPSTREAMS} does not record it")
        for item in (source or {}).get("files") or []:
            path = ROOT / item["path"]
            if not path.is_file():
                problems.append(f"'{name}': the vendored file {item['path']} is missing")
                continue
            actual = hashlib.sha256(path.read_bytes()).hexdigest()
            if actual not in (item.get("sha256") or read(item["sha256_record"])):
                problems.append(f"'{name}': {item['path']} is not the vendored file on record (sha256 {actual})")
        found = {}
        for field in ("version", "revision"):
            if field in entry:
                match = re.search(entry[field]["pattern"], read(entry[field]["file"]), re.MULTILINE)
                if match is None:
                    problems.append(f"'{name}': {entry[field]['file']} no longer states the {field} where {MANIFEST} says")
                else:
                    found[field] = match.group(1)
        versions[identity] = found
        if "reviewed" in entry and found.get("version") != entry["reviewed"]:
            problems.append(
                f"'{name}': pinned at {found.get('version')}, but its license and notices were read at {entry['reviewed']}. "
                f"Read the license headers of the pinned release, bring its texts and its entry in {MANIFEST} up to date, "
                f"then set `reviewed`"
            )
        if not entry.get("spdx"):
            problems.append(f"'{name}': {MANIFEST} establishes no license")
        for text in entry["texts"]:
            if not (ROOT / text["file"]).is_file() or not read(text["file"]).strip():
                problems.append(f"'{name}': its license text {text['file']} is missing")
    for name in recorded:
        problems.append(f"'{name}': {UPSTREAMS} records it, but {MANIFEST} has no entry for it. Read its license, then add one")
    return versions, problems


# --- Notice files -------------------------------------------------------------


def template(name, values):
    text = read(f"{TEMPLATES}/{name}")
    used = set()

    def value(match):
        used.add(match.group(1))
        if match.group(1) not in values:
            raise NoticeError(f"{TEMPLATES}/{name}: unknown placeholder {match.group(0)}")
        return str(values[match.group(1)])

    text = re.sub(r"\{\{([^{}]+)\}\}", value, text)
    return text, used


def text_file(name, version):
    return f"{name} {version}"


class Model:
    """Everything the outputs are written from."""

    def __init__(self, manifest, collected, components, texts):
        self.manifest, self.collected, self.components, self.texts = manifest, collected, components, texts
        self.native, self.native_problems = native_versions(manifest)
        missing = []
        for owner, text in self.used_texts():
            if text["sha256"] not in texts:
                missing.append(f"{owner}: the text of {text['file']} is not in the notices, or was changed there; run `{UPDATE_COMMAND}`")
        if missing:
            raise NoticeError(missing)

    def packages(self):
        """(identity, manifest entry, record) of each package."""
        for identity, entry in sorted(self.manifest["packages"].items()):
            if identity in self.collected.get("packages", {}):
                yield identity, entry, self.collected["packages"][identity]

    def parts(self, entry, record):
        """(manifest entry, record) of the code a package contains."""
        records = {part["id"]: part for part in record.get("contains", [])}
        for part in entry.get("contains", []):
            if part["id"] in records:
                yield part, records[part["id"]]

    def used_texts(self):
        for identity, entry, record in self.packages():
            for text in record["texts"]:
                yield identity, text
            for part, part_record in self.parts(entry, record):
                for text in part_record.get("texts", []):
                    yield f"{identity}, {part['name']}", text
        if self.components:
            for component in [self.components["bundle"]] + self.components["components"]:
                for text in component["texts"]:
                    yield text_file(component["name"], component["version"]), text

    def part_spdx(self, part, record):
        if part.get("spdx"):
            return part["spdx"]
        if part.get("textsOf"):
            return self.collected["packages"][part["textsOf"]]["spdx"]
        return record["spdx"]

    def part_copyright(self, part, record):
        """Its own copyright lines, or those of the license it is under."""
        if record["copyright"]:
            return record["copyright"]
        texts = [text for text in self.part_texts(part, record) if text["role"] == "license"]
        return list(dict.fromkeys(line for text in texts for line in copyright_lines(self.texts[text["sha256"]])))

    def part_texts(self, part, record):
        """The texts of a contained part, with those of the package whose
        license is also its own."""
        texts = list(record.get("texts", []))
        if part.get("textsOf"):
            roles = part.get("textRoles", ["license", "notice"])
            texts += [text for text in self.collected["packages"][part["textsOf"]]["texts"] if text["role"] in roles]
        return texts

    # NOTICE-SwiftPackages.txt

    def package_notice(self):
        listing, contained, notices, licenses = [], [], [], []
        for identity, entry, record in self.packages():
            label = label_of(record)
            address = repository(entry["location"])
            if record.get("version"):
                address += f" at {record['revision']}"
            listing.append(f"{identity} {label} ({record['spdx']})\n    {address}")
            listing += [f"    {line}" for line in record["copyright"]]
            for text in record["texts"]:
                (notices if text["role"] == "notice" else licenses).append((f"{identity} {label} ({text['file']})", text["sha256"]))
        extra = []
        for identity, entry, record in self.packages():
            for part, found in self.parts(entry, record):
                title = " ".join(filter(None, [part["name"], label_of(found)]))
                contained.append(f"{title} ({self.part_spdx(part, found)})")
                contained.append(
                    textwrap.fill(
                        f"in {identity} {label_of(record)} as {', '.join(part['paths'])}", width=78, initial_indent="    ",
                        subsequent_indent="    ", break_long_words=False, break_on_hyphens=False,
                    )
                )
                contained.append(f"    {part['url']}")
                contained += [f"    {line}" for line in self.part_copyright(part, found)]
                if part.get("textsOf"):
                    roles = {text["role"] for text in self.part_texts(part, {})}
                    what = "text and NOTICE" if "notice" in roles else "text"
                    contained.append(f"    License {what}: see {part['textsOf']} below")
                for text in found.get("texts", []):
                    at = f" at {text['url']}" if text.get("url") and not label_of(found) else ""
                    item = (f"{title} in {identity} {label_of(record)} ({text['file']}{at})", text["sha256"])
                    extra.append((text["role"], item))
        notices += [item for role, item in extra if role == "notice"]
        licenses += [item for role, item in extra if role != "notice"]
        return template(
            "NOTICE-SwiftPackages.txt",
            {
                "packages": "\n".join(listing),
                "contained": "\n".join(contained),
                "notices": text_blocks("NOTICE of: ", notices, self.texts).rstrip("\n"),
                "licenses": text_blocks("Applies to: ", licenses, self.texts).rstrip("\n"),
            },
        )[0]

    # NOTICE-Mermaid.txt

    def mermaid_notice(self):
        bundle, components = self.components["bundle"], self.components["components"]
        titles, groups = [], {}
        for component in components:
            key = (component["group"], component.get("inside"))
            groups.setdefault(key, []).append(component)
        names = {component["name"]: component["version"] for component in components}
        listing = []

        def entries(items):
            for component in items:
                listing.append(f"{component['name']} {component['version']} ({component['spdx']})")
                listing.extend(f"    {line}" for line in component["copyright"])
                if not component["copyright"]:
                    author = f"; package author {component['author']}" if component.get("author") else ""
                    listing.append(f"    no copyright line in the license file{author}")

        for (group, inside), items in groups.items():
            title = "Bundled into dist/mermaid.min.js by Mermaid's build"
            if group == "prebuilt":
                title = f"Included in the prebuilt chunks of {inside} {names[inside]}"
            elif group == "inlined":
                title = f"Included in the build {inside} {names[inside]} ships"
            titles.append(title)
            listing += ["", title, "-" * len(title)]
            entries(items)
        for credit in self.manifest["mermaid"].get("credits", []):
            title = f"Code credited inside the build {credit['inside']} {names.get(credit['inside'], '')} ships"
            listing += ["", title, "-" * len(title), "That build has code adapted into it, under these notices. mermaid.min.js keeps", "them.", ""]
            listing += [f"    {line}".rstrip() for line in credit["lines"]]
        uses = [
            (f"{component['name']} {component['version']} ({text['file']})", text["sha256"])
            for component in [bundle] + components
            for text in component["texts"]
        ]
        return template(
            "NOTICE-Mermaid.txt",
            {
                "version": bundle["version"],
                "source": bundle["source"],
                "spdx": bundle["spdx"],
                "copyright": "\n    ".join(bundle["copyright"]),
                "parserVersion": names.get("@mermaid-js/parser", ""),
                "components": "\n".join(listing).strip("\n"),
                "licenses": text_blocks("Applies to: ", uses, self.texts).rstrip("\n"),
            },
        )[0]

    # THIRD-PARTY-NOTICES.md

    @staticmethod
    def cell(text):
        return text.replace("|", "\\|")

    @staticmethod
    def holders(lines):
        return "; ".join(re.sub(r"^Copyright\s+", "", line, flags=re.IGNORECASE).rstrip(".") for line in lines)

    def notices(self):
        values = {}
        packages = ["| Package | Version | License | Copyright |", "| :--- | :--- | :--- | :--- |"]
        contained = ["| Code | Version | Inside | License | Copyright |", "| :--- | :--- | :--- | :--- | :--- |"]
        for identity, entry, record in self.packages():
            name = f"[{entry['name']}]({repository(entry['location'])})"
            if entry.get("upstream"):
                upstream = repository(entry["upstream"])
                name += f", a fork of [{upstream.split('/', 3)[-1]}]({upstream}); see the note below"
            if entry.get("variants") == ["developer-id"]:
                name += ", direct download build only"
            license_cell = record["spdx"]
            if entry.get("licenseNote"):
                license_cell += "; " + entry["licenseNote"]
            if entry.get("contains"):
                license_cell += "; contains other code, see section 10"
            version = record.get("version") or f"`{record['revision']}`"
            packages.append(f"| {name} | {version} | {self.cell(license_cell)} | {self.cell(self.holders(record['copyright']))} |")
            values[f"{identity}.version"] = record.get("version", "")
            values[f"{identity}.revision"] = record["revision"]
            for part, found in self.parts(entry, record):
                version = found.get("version") or (f"commit `{found['revision']}`" if found.get("revision") else "not stated by the package")
                paths = ", ".join(f"`{path}`" for path in part["paths"])
                contained.append(
                    f"| [{self.cell(part['name'])}]({part['url']}) | {version} | {entry['name']}: {paths} "
                    f"| {self.cell(self.part_spdx(part, found))} | {self.cell(self.holders(self.part_copyright(part, found)))} |"
                )
        values["packages"] = "\n".join(packages)
        values["contained"] = "\n".join(contained)
        for identity, entry in self.manifest["native"].items():
            values[f"{identity}.version"] = self.native[identity].get("version", "")
            values[f"{identity}.revision"] = self.native[identity].get("revision", "")
            values[f"{identity}.copyright"] = self.holders(entry["copyright"])
        if self.components:
            by_license = {}
            for component in self.components["components"]:
                by_license.setdefault(component["spdx"], []).append(f"{component['name']} {component['version']}")
            values["mermaid.components"] = "\n".join(
                f"  - {spdx}: {', '.join(names)}." for spdx, names in sorted(by_license.items(), key=lambda item: (-len(item[1]), item[0]))
            )
            values["mermaid.count"] = len(self.components["components"])
        text, used = template(NOTICES, values)
        unused = [identity for identity in self.manifest["native"] if f"{identity}.version" not in used]
        if unused:
            raise NoticeError(f"{TEMPLATES}/{NOTICES} has no section with {{{{{unused[0]}.version}}}}, so the notices do not list {unused[0]}")
        return text

    def outputs(self):
        files = {NOTICES: self.notices(), PACKAGE_TEXTS: self.package_notice()}
        if self.components:
            files[MERMAID_TEXTS] = self.mermaid_notice()
        return files

    # Acknowledgements.json

    def acknowledgements(self, variant, embedded, freetds_version):
        """(index, {path under Acknowledgements: text}) for one bundle."""
        components, files, paths = [], {}, {}

        users = {}
        for owner, text in self.used_texts():
            users.setdefault(text["sha256"], set()).add(owner)

        def path_of(owner, text):
            """One file per text. It has the name of its component, or its
            digest when several components have the same text."""
            key = text["sha256"]
            if key not in paths:
                if len(users[key]) > 1:
                    owner, text = "shared", {"file": f"{text['role']}-{key[:12]}"}
                name = re.sub(r"[^A-Za-z0-9@._+-]+", "-", f"{owner}-{text['file']}")
                name = name if name.lower().endswith(".txt") else name + ".txt"
                if f"licenses/{name}" in files:
                    raise NoticeError(f"two texts would be licenses/{name}")
                paths[key] = f"licenses/{name}"
                files[paths[key]] = self.texts[key] + "\n"
            return paths[key]

        def add(identity, name, kind, source, spdx, url, texts, **more):
            item = {"id": identity, "name": name, "kind": kind}
            for field in ("version", "revision"):
                if source.get(field):
                    item[field] = source[field]
            item.update(spdx=spdx, url=url)
            item.update({key: value for key, value in more.items() if value})
            item["texts"] = texts
            components.append(item)

        def shared(owner, texts):
            return [{"role": text["role"], "path": path_of(owner, text), "sha256": digest(self.texts[text["sha256"]] + "\n")} for text in texts]

        # First, so that a text of a package has the package's name and not that
        # of code in another package under the same text.
        for identity, entry, record in self.packages():
            if in_variant(entry, variant):
                shared(identity, record["texts"])
        for identity, entry in self.manifest["native"].items():
            if entry.get("embeddedAs") and entry["embeddedAs"] not in embedded:
                continue
            source = dict(self.native[identity])
            if entry.get("embeddedAs") == "freetds" and freetds_version:
                source["version"] = freetds_version
            offer = entry.get("sourceOffer")
            if offer:
                offer = offer.replace("{version}", source.get("version", ""))
            # scripts/make_app.sh puts the source into this variant.
            in_app = entry.get("appStoreSource") if variant == "appstore" else None
            place = f"{in_app} in this app, and the complete release at {offer}" if in_app else offer
            texts = []
            for text in entry["texts"]:
                name = text.get("bundleName") or text["file"].rsplit("/", 1)[-1]
                body = self.native_text(text["file"], freetds_version if entry.get("embeddedAs") == "freetds" else None, place)
                files[f"licenses/{name}"] = body
                texts.append({"role": text["role"], "path": f"licenses/{name}", "sha256": digest(body)})
            if identity == "mermaid":
                bundle = self.components["bundle"]
                texts = shared("mermaid", bundle["texts"])
            add(identity, entry["name"], entry["kind"], source, entry["spdx"], entry["url"], texts,
                linkage=entry.get("linkage"), copyright=entry["copyright"], sourceInApp=in_app, sourceOffer=offer)
        for component in (self.components or {}).get("components", []):
            identity = f"npm/{component['name']}@{component['version']}"
            add(identity, component["name"], "npm", component, component["spdx"],
                f"https://www.npmjs.com/package/{component['name']}/v/{component['version']}",
                shared(f"npm-{component['name'].replace('/', '-')}-{component['version']}", component["texts"]),
                parent="mermaid", copyright=component["copyright"])
        for identity, entry, record in self.packages():
            if not in_variant(entry, variant):
                continue
            add(identity, entry["name"], "swiftpm", record, record["spdx"], repository(entry["location"]), shared(identity, record["texts"]),
                linkage=entry.get("linkage", "static"), upstream=repository(entry.get("upstream", "")), copyright=record["copyright"])
            for part, found in self.parts(entry, record):
                add(f"{identity}/{part['id']}", part["name"], "embedded-source", found, self.part_spdx(part, found), part["url"],
                    shared(f"{identity}-{part['id']}", self.part_texts(part, found)), parent=identity, copyright=self.part_copyright(part, found))
        return {"schemaVersion": 1, "variant": variant, "components": components}, files

    @staticmethod
    def native_text(relative, freetds_version, offer):
        body = read(relative)
        if relative.endswith("/" + FREETDS_NOTICE) and freetds_version:
            # LGPL-2.1 section 6 is met by offering the source of the exact
            # version shipped, so the notice names the embedded library's.
            body += (
                f"\nVERSION SHIPPED WITH THIS BUILD: FreeTDS {freetds_version}\n"
                f"Source: https://www.freetds.org/files/stable/freetds-{freetds_version}.tar.bz2\n"
                f"BerryDB's copy: {offer}\n"
            )
        return body


# --- App bundle ---------------------------------------------------------------


def bundle_files(model, variant, embedded, freetds_version):
    """{path relative to Acknowledgements: content}."""
    if "freetds" in embedded and not re.fullmatch(r"[0-9][0-9A-Za-z.]*|unknown", freetds_version or ""):
        raise NoticeError("--embedded freetds needs --freetds-version, as read from the embedded library")
    index, files = model.acknowledgements(variant, embedded, freetds_version if "freetds" in embedded else None)
    # The files people read, whichever libraries this bundle embeds.
    files[NOTICES] = read(NOTICES)
    for path in sorted((ROOT / TEXTS).glob("*.txt")):
        files.setdefault(f"licenses/{path.name}", path.read_text(encoding="utf-8"))
    files["Acknowledgements.json"] = as_json(index)
    # Copies beside the folder, where earlier releases have them;
    # scripts/check-size.sh requires the two of FreeTDS there.
    for entry in model.manifest["native"].values():
        if entry.get("embeddedAs") and entry["embeddedAs"] not in embedded:
            continue
        for text in entry["texts"]:
            if text.get("resourceName"):
                name = text.get("bundleName") or text["file"].rsplit("/", 1)[-1]
                files[f"../{text['resourceName']}"] = files[f"licenses/{name}"]
    return files


def bundle_folder(argument):
    folder = pathlib.Path(argument)
    if folder.name != "Acknowledgements" or folder.parent.name != "Resources":
        raise NoticeError(f"{argument} is not the Contents/Resources/Acknowledgements folder of an app bundle")
    if not folder.parent.is_dir():
        raise NoticeError(f"{folder.parent} does not exist")
    return folder


def write_bundle(model, argument, variant, embedded, freetds_version):
    folder = bundle_folder(argument)
    files = bundle_files(model, variant, embedded, freetds_version)
    for relative, content in files.items():
        path = folder / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content, encoding="utf-8")
    print(f"OK: {len(files)} notice files for the {variant} build in {folder}")


def check_bundle(model, argument, variant, embedded):
    folder = bundle_folder(argument)
    try:
        index = json.loads((folder / "Acknowledgements.json").read_text(encoding="utf-8"))
        listed = {item["id"]: item for item in index["components"]}
    except (OSError, ValueError, KeyError, TypeError) as error:
        raise NoticeError(f"{folder}/Acknowledgements.json: missing or not readable ({error})")
    freetds_version = listed.get("freetds", {}).get("version", "unknown")
    problems = []
    files = bundle_files(model, variant, embedded, freetds_version)
    expected = {item["id"] for item in json.loads(files["Acknowledgements.json"])["components"]}
    problems += [f"Acknowledgements.json does not list {name}, which is in the {variant} build" for name in sorted(expected - set(listed))]
    problems += [f"Acknowledgements.json lists {name}, which is not in the {variant} build" for name in sorted(set(listed) - expected)]
    for relative, content in files.items():
        path = folder / relative
        if not path.is_file():
            problems.append(f"missing: {relative}")
        elif path.read_text(encoding="utf-8", errors="replace") != content:
            problems.append(f"{relative} is not what the repository generates for the {variant} build")
    if problems:
        raise NoticeError(problems)
    print(f"OK: Acknowledgements.json lists the {len(expected)} components of the {variant} build, each with its license text")


# --- Command line -------------------------------------------------------------


def load_model(manifest, collected, components):
    texts = {**read_texts(PACKAGE_TEXTS), **read_texts(MERMAID_TEXTS)}
    return Model(manifest, collected, components, texts)


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0], epilog="The header of this file explains each mode.")
    mode = parser.add_mutually_exclusive_group(required=True)
    for name in ("--update", "--update-mermaid", "--write", "--check"):
        mode.add_argument(name, action="store_true")
    mode.add_argument("--bundle", metavar="DIR")
    mode.add_argument("--check-bundle", metavar="DIR")
    parser.add_argument("--checkouts", metavar="DIR", help="the packages' checkouts (--update: .build/checkouts)")
    parser.add_argument("--resolved", metavar="FILE", help="read the pins from another file")
    parser.add_argument("--allow-missing", metavar="IDENTITY", action="append", default=[], help="a package without a checkout")
    parser.add_argument("--variant", choices=VARIANTS)
    parser.add_argument("--embedded", default="", metavar="NAMES", help="which of freetds,openssl the bundle holds")
    parser.add_argument("--freetds-version", metavar="VERSION")
    args = parser.parse_args(argv)
    embedded = {name for name in args.embedded.split(",") if name}
    if embedded - {"freetds", "openssl"}:
        parser.error("--embedded takes freetds and openssl")
    if (args.bundle or args.check_bundle) and not args.variant:
        parser.error("--bundle and --check-bundle need --variant")

    try:
        manifest = read_json(MANIFEST)
        components = read_json(COMPONENTS) if "mermaid" in manifest and (ROOT / COMPONENTS).is_file() else None
        collected = read_json(COLLECTED) if (ROOT / COLLECTED).is_file() else {"packages": {}}

        if args.bundle or args.check_bundle:
            model = load_model(manifest, collected, components)
            if args.bundle:
                write_bundle(model, args.bundle, args.variant, embedded, args.freetds_version)
            else:
                check_bundle(model, args.check_bundle, args.variant, embedded)
            return 0

        problems = reason_problems(manifest)
        if problems:
            raise NoticeError(problems)

        if args.write:
            write_all(load_model(manifest, collected, components).outputs())
            return 0

        if args.update_mermaid:
            texts = {**read_texts(PACKAGE_TEXTS), **read_texts(MERMAID_TEXTS)}
            components = collect_mermaid(manifest, texts)
            problems = mermaid_problems(manifest, components, texts)
            if problems:
                raise NoticeError(problems)
            write_all({COMPONENTS: as_json(components), **Model(manifest, collected, components, texts).outputs()})
            return 0

        if args.resolved is None:
            resolved = read_json(of_root_package("Package.resolved"))
        else:
            resolved = read_json(os.path.abspath(args.resolved) if args.resolved != "Package.resolved" else args.resolved)
        if args.update:
            texts = {**read_texts(PACKAGE_TEXTS), **read_texts(MERMAID_TEXTS)}
            problems = pin_problems(manifest, None, resolved, args.variant)
            if problems:
                raise NoticeError(problems)
            checkouts = ROOT / of_root_package(".build/checkouts") if args.checkouts is None else pathlib.Path(args.checkouts)
            updated, problems = collect_packages(
                manifest, collected, resolved, checkouts, texts, args.variant, args.allow_missing, online=True
            )
            if problems:
                raise NoticeError(problems)
            for identity, record in updated["packages"].items():
                before = collected["packages"].get(identity)
                if before is not None and label_of(before) != label_of(record):
                    print(f"{identity} {label_of(before)} -> {label_of(record)}")
            write_all({COLLECTED: as_json(updated), **Model(manifest, updated, components, texts).outputs()})
            return 0

        # --check
        problems = pin_problems(manifest, collected, resolved, args.variant)
        model = None
        try:
            model = load_model(manifest, collected, components)
            problems += model.native_problems
            for relative, content in model.outputs().items():
                if not (ROOT / relative).is_file() or read(relative) != content:
                    problems.append(
                        f"{relative} is not what this script generates. Edit {MANIFEST} or {TEMPLATES}, not the file, then "
                        f"run scripts/third-party/generate-notices.py --write"
                    )
            if "mermaid" in manifest:
                if components is None:
                    problems.append(f"{COMPONENTS} is missing; run scripts/third-party/generate-notices.py --update-mermaid")
                else:
                    problems += mermaid_problems(manifest, components, model.texts)
        except NoticeError as error:
            problems += error.problems
        if args.checkouts is not None and model is not None:
            again, found = collect_packages(
                manifest, collected, resolved, pathlib.Path(args.checkouts), dict(model.texts), args.variant,
                args.allow_missing, online=False,
            )
            problems += found
            for identity, record in again["packages"].items():
                if not found and record != collected["packages"].get(identity):
                    problems.append(f"{identity} {label_of(record)}: its checkout holds other texts or notices than the ones collected; run `{UPDATE_COMMAND}`")
        if problems:
            raise NoticeError(dict.fromkeys(problems))
        count = len(collected["packages"])
        print(
            f"OK: the notices are up to date for {count} Swift packages, {len(manifest['native'])} other components and "
            f"{len(components['components']) if components else 0} npm packages"
            + (", and match the checkouts" if args.checkouts is not None else "")
        )
        return 0
    except NoticeError as error:
        for problem in error.problems:
            print(f"FAIL: {problem}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
