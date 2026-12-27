#!/usr/bin/env python3
"""Watch upstream security signals for what the app pins and ships.

Run weekly by .github/workflows/upstream-watch.yml. Reads the pins from the
repository and compares them with what the upstream projects publish:

  - security advisories published on each watched GitHub repository, read
    from the repository itself (GET /repos/{owner}/{repo}/security-advisories):
    the repositories deploy/upstream-watch.json names, and that of every other
    package in Package.resolved, so a new package is covered as soon as it is
    pinned. For a fork that deploy/upstreams.json records, the original
    project is read;
  - tags of each repository deploy/upstream-watch.json names: a newer release
    in the pinned line, or for an upstream tracked by a baseline version, any
    newer release;
  - CVE records an upstream publishes in a repository instead of as GitHub
    advisories, which OpenSSL does in openssl/release-metadata;
  - OSV, for every Package.resolved pin and the vendored npm packages;
  - the Homebrew formula API, for FreeTDS, the OpenSSL it links, lz4 and zstd,
    which the release build installs from Homebrew at build time.

Repository advisories are read directly because the shared databases missed
ones that mattered here, checked on 2026-12-19: GET /advisories/GHSA-998x-vgvp-xwpc
(apple/swift-nio-ssh, critical) and GHSA-rw5q-p75w-q253 (Sparkle) answered 404
on the global GitHub Advisory Database, OSV returned no match for
apple/swift-nio-ssh 0.14.0 although the advisory names it, and FreeTDS
publishes its advisories only on its repository.

Every item found is judged against the pin it applies to, or against the
baseline version recorded for an upstream that nothing pins. An item needs
review unless the advisory provably excludes that version, or
deploy/upstream-watch-acknowledged.json records it for that exact pin. An
advisory excludes a version that is below a lower bound of its range, or above
its range and known to include a fix it names for that package, on any release
line: a fix in the version's own series at or below it, or a fix whose tag the
version's tag descends from, as GitHub's compare API answers. An upper bound
alone is not trusted, because advisories have stated ranges that end too
early, and a higher version number alone does not show that a fix released on
another branch is included. When the advisory's own fields cannot decide, its
GitHub-reviewed record in the global GitHub Advisory Database, where there is
one, is judged by the same rules. A range the parser cannot read, a pin that
is a fork of the watched repository, and a revision-only pin all count as
"needs review": the point of this check is that advisory metadata has been
wrong before, so nothing unreadable is assumed to be harmless.

Exit status: 0 nothing needs review, 1 something needs review, 2 the check
could not complete (configuration, pin or fetch errors). The workflow relies on
a non-zero status to notify; it opens no issues and posts nothing. The two
kinds of failure print annotations with different titles, so the page of a run
tells them apart.

Standard library only. The HTTP opener is injectable so the tests never touch
a network, and the GitHub token goes to api.github.com and nowhere else.

CVE records are read with one request each, 313 for OpenSSL on 2026-12-20.
Each pair of tags compared costs one more, 11 on the same day, and so does each
advisory looked up in the global database, 10 that day. The packages that only
Package.resolved names cost 35 on 2026-12-26. That fits the 1,000 requests an
hour allowed to a workflow's GITHUB_TOKEN, but not the 60 an hour
of a run without a token:
https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api
"""
import argparse
import base64
import dataclasses
import datetime
import functools
import hashlib
import json
import os
import pathlib
import re
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from typing import Callable, Mapping, Optional, Sequence, TextIO

GITHUB_API = "https://api.github.com"
OSV_API = "https://api.osv.dev/v1"
HOMEBREW_API = "https://formulae.brew.sh/api/formula"
# GitHub rejects REST requests without a User-Agent:
# https://docs.github.com/en/rest/using-the-rest-api/getting-started-with-the-rest-api#user-agent
USER_AGENT = "berrydb-desktop-upstream-watch"
GITHUB_API_VERSION = "2022-11-28"

REQUEST_TIMEOUT = 30  # seconds, per request
ATTEMPTS = 3  # per request; only server errors and network failures are retried
MAX_PAGES = 10  # per listing; no watched listing comes near this
MAX_RECORDS = 1000  # CVE records per source, one request each

DEFAULT_CONFIG = "deploy/upstream-watch.json"
DEFAULT_ACKNOWLEDGED = "deploy/upstream-watch-acknowledged.json"
UPSTREAMS = "deploy/upstreams.json"

# The tags of a Swift package that deploy/upstream-watch.json does not name:
# SwiftPM resolves versions from tags of this form, with or without the v.
PACKAGE_TAGS = r"^v?([0-9]+)\.([0-9]+)\.([0-9]+)$"

REVIEW = "review"
NOT_AFFECTED = "not-affected"
ACKNOWLEDGED = "acknowledged"

_REPO = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")
_FORMULA = re.compile(r"^[A-Za-z0-9@._+-]+$")
_TAG_PREFIX = re.compile(r"^[A-Za-z0-9@._-]*$")
_ITEM_ID = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._:-]{0,99}$")
_RECORD_PATH = re.compile(r"^[A-Za-z0-9_-]+(?:/[A-Za-z0-9_-]+)*$")
_BLOB_SHA = re.compile(r"^[0-9a-f]{40}$")
_SHA256 = re.compile(r"^[0-9a-f]{64}$")
_SAFE_URL = re.compile(r"^https://(?:github\.com|osv\.dev|formulae\.brew\.sh)/[A-Za-z0-9._~:/?#@!$&'*+,;=%-]*$")

Opener = Callable[..., object]


class ConfigError(Exception):
    """The configuration, the acknowledgments or a pinned file is unusable."""


class FetchError(Exception):
    """An upstream could not be read. The text never carries the token.
    `status` is the HTTP status of an error answer, None for any other
    failure."""

    def __init__(self, message: str, status: Optional[int] = None):
        super().__init__(message)
        self.status = status


# ---------------------------------------------------------------------------
# Versions and ranges
# ---------------------------------------------------------------------------

_VERSION = re.compile(r"^(\d+(?:\.\d+)*)(?:-([0-9A-Za-z]+(?:\.[0-9A-Za-z]+)*))?$")


@functools.total_ordering
@dataclasses.dataclass(frozen=True, eq=False)
class Version:
    text: str
    numbers: tuple
    pre: Optional[str]

    def _key(self):
        numbers = list(self.numbers)
        while len(numbers) > 1 and numbers[-1] == 0:
            numbers.pop()
        # A prerelease sorts before the release with the same numbers.
        pre = tuple((0, int(p)) if p.isdigit() else (1, p) for p in self.pre.split(".")) if self.pre else ()
        return (tuple(numbers), 0 if self.pre else 1, pre)

    def __eq__(self, other):
        return isinstance(other, Version) and self._key() == other._key()

    def __lt__(self, other):
        return self._key() < other._key()

    def __hash__(self):
        return hash(self._key())

    def __str__(self):
        return self.text


def parse_version(text) -> Optional[Version]:
    if not isinstance(text, str):
        return None
    match = _VERSION.match(text.strip())
    if not match:
        return None
    return Version(text.strip(), tuple(int(n) for n in match.group(1).split(".")), match.group(2))


def line_of(version: Version) -> tuple:
    """The release line a version belongs to: its major version, or for 0.x
    its minor, since under semantic versioning a 0.x minor may break."""
    numbers = tuple(version.numbers) + (0,)
    return (0, numbers[1]) if numbers[0] == 0 else (numbers[0],)


_COMPARATOR = re.compile(r"^(<=|>=|<|>|=)?\s*(\S+)$")


def _comparators(text) -> Optional[list]:
    """The (operator, bound) pairs of a GitHub advisory range such as
    ">= 2.2.0, <= 2.9.5" or a bare "8.13.6", or None when the text is not
    made only of comparators the parser understands. GitHub's field is free
    text on repository advisories ("All", "8+", "<= 1.5.x and master before
    the fix" were all seen), and a guess there could hide an affected pin."""
    if not isinstance(text, str) or not text.strip():
        return None
    pairs = []
    for part in text.split(","):
        match = _COMPARATOR.match(part.strip())
        bound = parse_version(match.group(2)) if match else None
        if bound is None:
            return None
        pairs.append((match.group(1) or "=", bound))
    return pairs


def _compare(op: str, bound: Version, version: Version) -> Optional[bool]:
    """One comparator, or None when its answer depends on how a short bound
    is read. A bound with fewer parts than the version, "<= 1.6" against
    1.6.2, reads either as 1.6.0 or as the whole 1.6 series. For <=, = and >
    the two readings disagree whenever the version continues the bound with
    a part that is not zero, and the author's intent is not recorded: FreeTDS
    GHSA-vw5f-647m-rgx5 states "<= 1.6" for a flaw that every 1.6 release
    before 1.6.3 has. For < and >= both readings give the same answer."""
    width = len(bound.numbers)
    continues = (
        bound.pre is None
        and len(version.numbers) > width
        and version.numbers[:width] == bound.numbers
        and any(version.numbers[width:])
    )
    if continues and op in ("<=", "=", ">"):
        return None
    return {
        "<": version < bound,
        "<=": version <= bound,
        ">": version > bound,
        ">=": version >= bound,
        "=": version == bound,
    }[op]


def range_contains(text, version: Version) -> Optional[bool]:
    """Whether `version` is inside a GitHub advisory range: False when any
    comparator excludes it, None when the text cannot be read or a
    comparator cannot be decided, else True."""
    pairs = _comparators(text)
    if pairs is None:
        return None
    verdicts = [_compare(op, bound, version) for op, bound in pairs]
    if any(v is False for v in verdicts):
        return False
    if any(v is None for v in verdicts):
        return None
    return True


def _below_range(text, version: Version) -> bool:
    """Whether a lower bound of the range excludes the version, that is, the
    version predates the flaw."""
    return any(
        op in (">", ">=") and _compare(op, bound, version) is False
        for op, bound in _comparators(text) or []
    )


def _series(version: Version) -> tuple:
    """The major and minor numbers: the patch releases of one series come
    from one branch, so a higher patch release carries a lower one's fixes."""
    return (tuple(version.numbers) + (0, 0))[:2]


# Whether the release tagged `version` descends from the release tagged
# `fix`, or None when that cannot be told.
Includes = Callable[[Version, Version], Optional[bool]]


def _fixes(text) -> list:
    """The fixed releases a patched-versions field names. The field is free
    text, like the range: "10.9.3, 11.0.0" lists a fix per release line, and
    "none", "" and null mean that no fixed release is named. A list with a
    part that is not a version names nothing, since "master, 1.5.22" says
    the fix is also somewhere no tag points to."""
    if not isinstance(text, str):
        return []
    fixes = [parse_version(part) for part in text.split(",")]
    return [] if any(fix is None for fix in fixes) else fixes


def _includes_a_fix(fixes: Sequence, version: Version, includes: Optional[Includes]) -> bool:
    """Whether the version is known to include one of `fixes`, the fixed
    releases of one flaw in one package.

    A fix in the version's own series counts when the version is at or above
    it, and when one is listed it is the only one that counts. A fix in
    another series counts only when `includes` shows the version's tag to
    descend from the fix's tag. A higher number is no evidence across
    series: projects keep maintenance branches, and a fix released on an
    older one may be missing from a newer branch. FreeTDS's v1.5.22, on its
    1.5 branch, is not an ancestor of v1.6.5, nor Sparkle's 2.9.6 of 2.11.0
    (the compare API answered "diverged" for both on 2026-12-20)."""
    if not fixes:
        return False
    same_series = [fix for fix in fixes if _series(fix) == _series(version)]
    if same_series:
        return all(version >= fix for fix in same_series)
    if includes is None:
        return False
    return any(fix < version and includes(fix, version) is True for fix in fixes)


def advisory_affects(vulnerabilities: Sequence, version: Version, includes: Optional[Includes] = None) -> Optional[bool]:
    """Judge an advisory from its affected package entries: (range, patched
    versions) pairs, or (range, patched versions, package) triples. True when
    any range contains the version. False only when every entry excludes it:
    the version is below a lower bound of the range, or above the range and
    known to include a fix (see _includes_a_fix). Otherwise None.

    The fixes an entry can be cleared by are the patched versions of every
    entry for the same package. An advisory states one flaw, and a project
    that fixes it on several release lines may list one entry per line:
    Mermaid's GHSA-2v8p-3f2j-5mp7 has "<= 10.9.7" patched in 10.9.8 and
    "<= 11.16.0" patched in 11.16.1. An 11.x release above both ranges
    cannot descend from 10.9.8, which is on the 10.x maintenance branch
    (compare v10.9.8...mermaid@11.17.2 answered "diverged" on 2026-12-20),
    but it includes the 11.16.1 fix when its tag descends from that one.
    That is the reading a single entry's "10.9.3, 11.0.0" already gets. A
    fix of another package named in the same advisory does not count.

    An upper bound alone is not trusted, because it is the advisory author's
    own text and has been written too tight: FreeTDS GHSA-vw5f-647m-rgx5
    gives "<= 1.6" with patched "none" for a flaw that 1.6.1 and 1.6.2 also
    have, and Mermaid GHSA-p3rp-vmj9-gv6v names only 8.13.6 where the GitHub
    Advisory Database records "< 8.13.8"."""
    entries = [(entry[0], entry[1], entry[2] if len(entry) > 2 else None) for entry in vulnerabilities]
    fixes = {}
    for _, patched, package in entries:
        fixes.setdefault(package, []).extend(_fixes(patched))
    verdicts = []
    for range_text, _, package in entries:
        inside = range_contains(range_text, version)
        if inside is True:
            return True
        excluded = inside is False and (_below_range(range_text, version) or _includes_a_fix(fixes[package], version, includes))
        verdicts.append(False if excluded else None)
    if verdicts and all(v is False for v in verdicts):
        return False
    return None


# ---------------------------------------------------------------------------
# CVE records
# ---------------------------------------------------------------------------

# OpenSSL numbered its releases before 3.0 with letters: 1.1.1, then 1.1.1a
# to 1.1.1zb in its CVE records. A lettered release sorts after its numbers
# and before any higher numbers, so it compares with a plain version without
# reading the letters.
_LETTERED = re.compile(r"^(\d+(?:\.\d+)*)[a-z]{1,2}$")
# A version in a separate numbering, such as fips-1.1.1 for the OpenSSL FIPS
# Object Module in CVE-2007-5502. Only the prefixes listed are known to be a
# different product's numbering; any other prefix, "openssl-4.1.0" say, may
# well name the product judged, so its entry is not read.
_SCHEME = re.compile(r"^([a-z]+)-\d")
_OTHER_SCHEMES = {"fips"}
_RECORD_ID = re.compile(r"^CVE-\d{4}-\d{4,}$")
# Files beside the records that are known not to be records.
_NOT_RECORDS = {"statements.json"}


def _other_scheme(text) -> Optional[str]:
    match = _SCHEME.match(text) if isinstance(text, str) else None
    return match.group(1) if match and match.group(1) in _OTHER_SCHEMES else None


def _record_compare(op: str, text, version: Version) -> Optional[bool]:
    """`version <op> text` for a version named in a CVE record."""
    if not isinstance(text, str):
        return None
    bound = parse_version(text)
    if bound is not None:
        return _compare(op, bound, version)
    lettered = _LETTERED.match(text)
    if lettered and op in ("<", "<=", ">", ">="):
        below = version <= parse_version(lettered.group(1))
        return below if op in ("<", "<=") else not below
    if lettered and op == "=":
        return False
    return None


def _record_range_contains(item: dict, version: Version) -> Optional[bool]:
    """Whether one entry of a CVE JSON 5 `versions` list covers the version.
    `version` alone names one version; with `lessThan` or `lessThanOrEqual`
    it starts a range, and an upper bound of "*" leaves the range open:
    https://github.com/CVEProject/cve-schema/blob/main/schema/docs/versions.md
    An entry with `changes` is not judged."""
    start = item.get("version")
    if "changes" in item or not isinstance(start, str):
        return None
    if "lessThan" in item:
        upper = ("<", item["lessThan"])
    elif "lessThanOrEqual" in item:
        upper = ("<=", item["lessThanOrEqual"])
    else:
        return False if _other_scheme(start) else _record_compare("=", start, version)
    if not isinstance(upper[1], str):
        return None
    if upper[1] == "*":
        upper = None
    scheme = _other_scheme(start)
    if scheme:
        # A plain version, which is all parse_version accepts, is not a
        # member of another product line's numbering, provided the range
        # stays inside that numbering.
        end = _other_scheme(upper[1]) if upper else scheme
        return False if end == scheme else None
    verdicts = [_record_compare(">=", start, version)]
    if upper is not None:
        verdicts.append(_record_compare(upper[0], upper[1], version))
    if any(v is False for v in verdicts):
        return False
    if any(v is None for v in verdicts):
        return None
    return True


def record_affects(record, products: Sequence[str], version: Version) -> Optional[bool]:
    """Judge a CVE JSON 5 record's `affected` list for a product that goes by
    any of the names in `products`. True when an entry lists the version as
    affected. False when every entry for the product leaves it unaffected, by
    an `unaffected` range or by a `defaultStatus` of unaffected. Otherwise
    None, which includes a record that does not name the product at all."""
    try:
        affected = record["containers"]["cna"]["affected"]
    except (KeyError, TypeError):
        return None
    if not isinstance(affected, list):
        return None
    entries = [a for a in affected if isinstance(a, dict) and str(a.get("product", "")).lower() in {p.lower() for p in products}]
    if not entries:
        return None
    verdict = False
    for entry in entries:
        versions = entry.get("versions") or []
        if not isinstance(versions, list):
            return None
        covering = set()
        for item in versions:
            status = item.get("status") if isinstance(item, dict) else None
            if status not in ("affected", "unaffected", "unknown"):
                return None
            contains = _record_range_contains(item, version)
            if contains is None:
                covering.add(None)
            elif contains:
                covering.add(status)
        if "affected" in covering:
            return True
        if None in covering or "unknown" in covering:
            verdict = None
        elif "unaffected" not in covering:
            default = entry.get("defaultStatus")
            if default == "affected":
                return True
            if default != "unaffected":
                verdict = None
    return verdict


# ---------------------------------------------------------------------------
# Configuration, pins and acknowledgments
# ---------------------------------------------------------------------------


def _object(value, where, required=(), optional=()):
    if not isinstance(value, dict):
        raise ConfigError(f"{where}: expected an object")
    unknown = sorted(set(value) - set(required) - set(optional))
    if unknown:
        raise ConfigError(f"{where}: unknown key {', '.join(unknown)}")
    missing = [k for k in required if k not in value]
    if missing:
        raise ConfigError(f"{where}: missing {', '.join(missing)}")
    for key, item in value.items():
        if not isinstance(item, (str, list, dict)):
            raise ConfigError(f"{where}: {key} has the wrong type")
    return value


def _string(value, where, pattern=None):
    if not isinstance(value, str) or not value.strip() or (pattern and not pattern.match(value)):
        raise ConfigError(f"{where}: {value!r} is not a valid value")
    return value


def _regex(value, where):
    _string(value, where)
    try:
        return re.compile(value)
    except re.error as exc:
        raise ConfigError(f"{where}: {exc}") from None


def _version(value, where) -> Version:
    version = parse_version(value)
    if version is None:
        raise ConfigError(f"{where}: {value!r} is not a version")
    return version


def _relative(value, where) -> str:
    _string(value, where)
    path = pathlib.PurePosixPath(value)
    if path.is_absolute() or ".." in path.parts:
        raise ConfigError(f"{where}: {value!r} must be a path inside the repository")
    return value


def load_config(path: pathlib.Path) -> dict:
    where = path.name
    try:
        config = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise ConfigError(f"{path}: {exc}") from None
    _object(config, where, ("resolved_file", "pin_files", "pins", "github", "homebrew", "osv"))
    _relative(config["resolved_file"], f"{where}: resolved_file")
    _relative(config["pin_files"], f"{where}: pin_files")

    if not isinstance(config["pins"], dict) or not config["pins"]:
        raise ConfigError(f"{where}: pins must be a non-empty object")
    for name, pin in config["pins"].items():
        at = f"{where}: pins.{name}"
        _object(pin, at, optional=("resolved", "repo", "version_file", "version_if_file_absent", "record_file", "asset", "pattern_file", "pattern"))
        if "resolved" in pin:
            _object(pin, at, ("resolved",))
            _string(pin["resolved"], at)
        elif "record_file" in pin:
            _object(pin, at, ("repo", "record_file", "asset"))
            _relative(pin["record_file"], at)
            _relative(pin["asset"], at)
        elif "version_file" in pin:
            _object(pin, at, ("repo", "version_file"), ("asset", "version_if_file_absent"))
            _relative(pin["version_file"], at)
            if "asset" in pin:
                _relative(pin["asset"], at)
            if "version_if_file_absent" in pin:
                if "asset" in pin:
                    raise ConfigError(f"{at}: version_if_file_absent cannot stand in for the digest of {pin['asset']}")
                _version(pin["version_if_file_absent"], at)
        else:
            _object(pin, at, ("repo", "pattern_file", "pattern"))
            _relative(pin["pattern_file"], at)
            if _regex(pin["pattern"], at).groups != 1:
                raise ConfigError(f"{at}: pattern must have exactly one group, the version")
        if "repo" in pin:
            _string(pin["repo"], at, _REPO)

    if not isinstance(config["github"], list):
        raise ConfigError(f"{where}: github must be a list")
    for i, source in enumerate(config["github"]):
        at = f"{where}: github[{i}]"
        _object(source, at, ("repo", "tag_pattern"), ("pin", "tag_prefix", "baseline", "cve_records", "why"))
        at = f"{where}: github[{i}] ({source['repo']})"
        _string(source["repo"], at, _REPO)
        if "cve_records" in source:
            records = _object(source["cve_records"], f"{at}: cve_records", ("repo", "path", "products"))
            _string(records["repo"], f"{at}: cve_records", _REPO)
            _string(records["path"], f"{at}: cve_records", _RECORD_PATH)
            if not isinstance(records["products"], list) or not records["products"]:
                raise ConfigError(f"{at}: cve_records: products must list at least one name")
            for name in records["products"]:
                _string(name, f"{at}: cve_records")
        if _regex(source["tag_pattern"], at).groups < 1:
            raise ConfigError(f"{at}: tag_pattern needs at least one group")
        if "tag_prefix" in source and not (isinstance(source["tag_prefix"], str) and _TAG_PREFIX.match(source["tag_prefix"])):
            raise ConfigError(f"{at}: tag_prefix {source['tag_prefix']!r} is not a valid prefix")
        if "pin" in source and source["pin"] not in config["pins"]:
            raise ConfigError(f"{at}: no pin named {source['pin']!r}")
        if "baseline" in source:
            _version(source["baseline"], at)

    if not isinstance(config["homebrew"], list):
        raise ConfigError(f"{where}: homebrew must be a list")
    for i, entry in enumerate(config["homebrew"]):
        at = f"{where}: homebrew[{i}]"
        if isinstance(entry, dict) and "dependency_of" in entry:
            _object(entry, at, ("dependency_of", "dependency_pattern"), ("pin", "baseline", "why"))
            _string(entry["dependency_of"], at, _FORMULA)
            _regex(entry["dependency_pattern"], at)
        else:
            _object(entry, at, ("formula",), ("pin", "baseline", "why"))
            _string(entry["formula"], at, _FORMULA)
        if ("pin" in entry) == ("baseline" in entry):
            raise ConfigError(f"{at}: needs exactly one of pin and baseline")
        if "pin" in entry and entry["pin"] not in config["pins"]:
            raise ConfigError(f"{at}: no pin named {entry['pin']!r}")
        if "baseline" in entry:
            _version(entry["baseline"], at)

    _object(config["osv"], f"{where}: osv", ("packages",))
    if not isinstance(config["osv"]["packages"], list):
        raise ConfigError(f"{where}: osv.packages must be a list")
    for i, package in enumerate(config["osv"]["packages"]):
        at = f"{where}: osv.packages[{i}]"
        _object(package, at, ("ecosystem", "name", "pin"), ("why",))
        _string(package["ecosystem"], at)
        _string(package["name"], at)
        if package["pin"] not in config["pins"]:
            raise ConfigError(f"{at}: no pin named {package['pin']!r}")
    return config


@dataclasses.dataclass
class Pin:
    label: str  # how items name the pin they were judged against, e.g. freetds@1.6.5
    repo: Optional[str]  # owner/repo the pinned code comes from, when known
    version: Optional[Version]
    revision: Optional[str]
    source: str  # the repository file it was read from
    osv_name: Optional[str] = None  # SwiftURL package name, for Package.resolved pins
    upstream: Optional[str] = None  # owner/repo of the original project, for Package.resolved pins


@dataclasses.dataclass
class PinSet:
    named: dict  # config pin name -> Pin
    resolved: list  # every Package.resolved pin


def _read_text(root: pathlib.Path, relative: str) -> str:
    try:
        return (root / relative).read_text(encoding="utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise ConfigError(f"{relative}: {exc.strerror if isinstance(exc, OSError) else exc}") from None


def _github_repo(url) -> Optional[str]:
    match = re.match(r"^https://github\.com/([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?/?$", url) if isinstance(url, str) else None
    return match.group(1) if match else None


def _original_projects(root: pathlib.Path) -> dict:
    """identity -> the original project's URL, for the packages that
    deploy/upstreams.json lists. scripts/check-dependency-sources.sh checks
    that file against Package.resolved; a package it does not list yet is
    read from its own address."""
    try:
        entries = json.loads(_read_text(root, UPSTREAMS))["swift_packages"]
        return {entry["identity"]: entry["upstream"] for entry in entries}
    except (ValueError, KeyError, TypeError):
        raise ConfigError(f"{UPSTREAMS}: not a list of swift_packages with an identity and an upstream each") from None


def _resolved_pins(root: pathlib.Path, relative: str) -> dict:
    originals = _original_projects(root)
    try:
        data = json.loads(_read_text(root, relative))
        entries = data["pins"]
    except (ValueError, KeyError, TypeError):
        raise ConfigError(f"{relative}: not a Package.resolved file with a pins list") from None
    pins = {}
    for entry in entries:
        try:
            identity, location, state = entry["identity"], entry["location"], entry["state"]
        except (KeyError, TypeError):
            raise ConfigError(f"{relative}: a pin lacks identity, location or state") from None
        repo = _github_repo(location)
        osv_name = re.sub(r"^https?://", "", location)
        osv_name = osv_name[:-4] if osv_name.endswith(".git") else osv_name
        version = parse_version(state.get("version")) if state.get("version") else None
        revision = state.get("revision")
        if version is None and not (isinstance(revision, str) and re.match(r"^[0-9a-f]{40}$", revision)):
            raise ConfigError(f"{relative}: {identity} has neither a version nor a revision")
        label = f"{repo or osv_name}@{version.text if version else revision[:12]}"
        pins[identity] = Pin(label, repo, version, revision, relative, osv_name, _github_repo(originals.get(identity, location)))
    return pins


def _version_file(root: pathlib.Path, relative: str) -> list:
    """The fields of the first line that is neither blank nor a # comment."""
    for line in _read_text(root, relative).splitlines():
        line = line.strip()
        if line and not line.startswith("#"):
            return line.split()
    raise ConfigError(f"{relative}: no version line")


def _record_fields(root: pathlib.Path, relative: str, keys: Sequence) -> dict:
    """The value of each of `keys` in a record of `key value` lines, where #
    lines are comments, the format MermaidVendoredScriptTests reads. Each key
    has to occur exactly once: with two, the tests and this script could
    each read a different one."""
    found = {key: [] for key in keys}
    for line in _read_text(root, relative).splitlines():
        parts = line.strip().split()
        if len(parts) == 2 and parts[0] in found:
            found[parts[0]].append(parts[1])
    for key, values in found.items():
        if len(values) != 1:
            raise ConfigError(f"{relative}: expected one `{key} <value>` line, found {len(values)}")
    return {key: values[0] for key, values in found.items()}


def _check_digest(root: pathlib.Path, asset: str, digest: str, relative: str):
    if not _SHA256.match(digest):
        raise ConfigError(f"{relative}: {digest!r} is not a sha256 of {asset}")
    try:
        actual = hashlib.sha256((root / asset).read_bytes()).hexdigest()
    except OSError as exc:
        raise ConfigError(f"{asset}: {exc.strerror}") from None
    if actual != digest:
        raise ConfigError(
            f"{asset} has sha256 {actual}, but {relative} records {digest}; "
            f"a new copy of the file must update the version and digest there"
        )


def _present(path: pathlib.Path) -> bool:
    """False only when nothing is at the path: a dangling link or an entry
    that cannot be inspected counts as present, so reading it reports why."""
    try:
        path.lstat()
    except FileNotFoundError:
        return False
    except OSError:
        pass
    return True


def read_pins(root: pathlib.Path, config: dict, notes: Optional[list] = None) -> PinSet:
    """The pins the configuration names. A version file pin may give
    version_if_file_absent, the version to use while its file does not exist
    yet, so the configuration can name a pin file before the change that adds
    it is merged. Only a missing file falls back: one that is unreadable or
    has no version line still stops the run. When the file exists the field is
    unused, and a note saying so is appended to `notes`."""
    notes = [] if notes is None else notes
    resolved = _resolved_pins(root, config["resolved_file"])
    named = {}
    version_files = set()
    for name, spec in config["pins"].items():
        if "resolved" in spec:
            if spec["resolved"] not in resolved:
                raise ConfigError(f"pins.{name}: {config['resolved_file']} has no pin {spec['resolved']!r}")
            named[name] = resolved[spec["resolved"]]
        elif "version_file" in spec:
            relative = spec["version_file"]
            version_files.add(relative)
            if "version_if_file_absent" in spec and not _present(root / relative):
                version = parse_version(spec["version_if_file_absent"])
                named[name] = Pin(f"{name}@{version.text}", spec["repo"], version, None, f"{DEFAULT_CONFIG}, while {relative} is absent")
                continue
            if "version_if_file_absent" in spec:
                notes.append(f"pins.{name}.version_if_file_absent is unused now that {relative} exists; remove it")
            fields = _version_file(root, relative)
            version = parse_version(fields[0])
            if version is None:
                raise ConfigError(f"{relative}: {fields[0]!r} is not a version")
            if "asset" in spec:
                _check_digest(root, spec["asset"], fields[1] if len(fields) > 1 else "", relative)
            named[name] = Pin(f"{name}@{version.text}", spec["repo"], version, None, relative)
        elif "record_file" in spec:
            # A vendored file's own provenance record, which the Swift tests
            # also check, rather than a second copy of its version and digest
            # under deploy/ that could disagree with it.
            relative = spec["record_file"]
            fields = _record_fields(root, relative, ("version", "sha256"))
            version = parse_version(fields["version"])
            if version is None:
                raise ConfigError(f"{relative}: {fields['version']!r} is not a version")
            _check_digest(root, spec["asset"], fields["sha256"], relative)
            named[name] = Pin(f"{name}@{version.text}", spec["repo"], version, None, relative)
        else:
            relative = spec["pattern_file"]
            found = sorted(set(re.findall(spec["pattern"], _read_text(root, relative))))
            if len(found) != 1 or parse_version(found[0]) is None:
                raise ConfigError(f"{relative}: expected one version matching {spec['pattern']!r}, found {found or 'none'}")
            version = parse_version(found[0])
            named[name] = Pin(f"{name}@{version.text}", spec["repo"], version, None, relative)

    for path in sorted(root.glob(config["pin_files"])):
        relative = path.relative_to(root).as_posix()
        if relative not in version_files:
            raise ConfigError(f"{relative} is a pin file that no pin in {DEFAULT_CONFIG} reads, so nothing would watch it")

    for source in config["github"]:
        pin = named.get(source.get("pin"))
        direct = bool(pin and pin.repo and pin.repo.lower() == source["repo"].lower() and pin.version)
        if direct and "baseline" in source:
            raise ConfigError(f"{source['repo']}: the pin `{pin.label}` is this repository, so its baseline is unused; remove it")
        if not direct and "baseline" not in source:
            reason = f"the pin `{pin.label}` is not a version of this repository" if pin else "nothing pins it"
            raise ConfigError(f"{source['repo']}: {reason}, so a baseline version is needed to compare its releases with")
        if "cve_records" in source and pin and not direct:
            # Hundreds of records would each need review against a fork or a
            # revision, which no range can be compared with.
            raise ConfigError(f"{source['repo']}: cve_records needs the pin to be a version of this repository, or no pin and a baseline")
    return PinSet(named, list(resolved.values()))


@dataclasses.dataclass
class Acknowledgment:
    id: str
    pin: str
    reason: str
    expires: Optional[datetime.date]


def load_acknowledged(path: pathlib.Path, shown: Optional[str] = None) -> list:
    shown = shown or path.name
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        raise ConfigError(f"{shown}: {exc}") from None
    _object(data, shown, ("acknowledged",))
    if not isinstance(data["acknowledged"], list):
        raise ConfigError(f"{shown}: acknowledged must be a list")
    entries, seen = [], set()
    for i, entry in enumerate(data["acknowledged"]):
        at = f"{shown}: acknowledged[{i}]"
        _object(entry, at, ("id", "pin", "reason"), ("expires",))
        _string(entry["id"], at)
        _string(entry["pin"], at)
        _string(entry["reason"], at)
        expires = None
        if "expires" in entry:
            try:
                expires = datetime.date.fromisoformat(entry["expires"])
            except (TypeError, ValueError):
                raise ConfigError(f"{at}: expires {entry['expires']!r} is not a YYYY-MM-DD date") from None
        key = (entry["id"], entry["pin"])
        if key in seen:
            raise ConfigError(f"{at}: {entry['id']} for {entry['pin']} is listed twice")
        seen.add(key)
        entries.append(Acknowledgment(entry["id"], entry["pin"], entry["reason"].strip(), expires))
    return entries


# ---------------------------------------------------------------------------
# HTTP
# ---------------------------------------------------------------------------


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    """urllib re-sends request headers, Authorization included, to a redirect
    target (see deploy/announce-release.py). Every endpoint used here answers
    directly; a redirect, such as one from a renamed repository, is reported
    as an error so the configuration gets updated rather than followed."""

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


def default_opener() -> Opener:
    return urllib.request.build_opener(_NoRedirect).open


def _error_detail(raw: bytes) -> str:
    text = raw.decode("utf-8", "replace").strip()
    try:
        data = json.loads(text)
    except ValueError:
        return text
    if isinstance(data, dict) and isinstance(data.get("message"), str):
        return data["message"]
    return text


class Client:
    def __init__(self, opener: Opener, environ: Mapping[str, str], sleep: Callable[[float], None] = time.sleep):
        self.opener = opener
        self.token = (environ.get("GH_TOKEN") or "").strip()
        self.sleep = sleep

    def _scrub(self, text: str) -> str:
        return text.replace(self.token, "***") if self.token else text

    def request(self, url: str, body: Optional[dict] = None):
        """The response body and headers. Only a 5xx answer or a network
        failure is retried: a 4xx, a rate limit included, would answer the
        same within the few seconds a retry waits."""
        if not url.startswith("https://"):
            raise FetchError(f"refused a non-HTTPS URL {url}")
        headers = {"User-Agent": USER_AGENT, "Accept": "application/json"}
        if urllib.parse.urlsplit(url).netloc == "api.github.com":
            headers["Accept"] = "application/vnd.github+json"
            headers["X-GitHub-Api-Version"] = GITHUB_API_VERSION
            if self.token:
                headers["Authorization"] = f"Bearer {self.token}"
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        for attempt in range(1, ATTEMPTS + 1):
            request = urllib.request.Request(url, data=data, headers=headers, method="POST" if data else "GET")
            try:
                with self.opener(request, timeout=REQUEST_TIMEOUT) as response:
                    return response.read(), response.headers
            except urllib.error.HTTPError as exc:
                with exc:
                    detail = _error_detail(exc.read(2000))
                if exc.code >= 500 and attempt < ATTEMPTS:
                    self.sleep(2 ** attempt)
                    continue
                raise FetchError(self._scrub(f"HTTP {exc.code}: {detail}")[:300], exc.code) from None
            except Exception as exc:  # noqa: BLE001 - any failure is reported, scrubbed
                if attempt < ATTEMPTS:
                    self.sleep(2 ** attempt)
                    continue
                raise FetchError(self._scrub(f"{type(exc).__name__}: {exc}")[:300]) from None
        raise AssertionError("unreachable")

    def json(self, url: str, body: Optional[dict] = None):
        raw, _ = self.request(url, body)
        try:
            return json.loads(raw)
        except ValueError:
            raise FetchError("the response was not JSON") from None

    def github_list(self, path: str) -> list:
        """Every page of a GitHub listing, following Link rel="next" while it
        stays on api.github.com:
        https://docs.github.com/en/rest/using-the-rest-api/using-pagination-in-the-rest-api"""
        url, items = GITHUB_API + path, []
        for _ in range(MAX_PAGES):
            raw, headers = self.request(url)
            try:
                page = json.loads(raw)
            except ValueError:
                raise FetchError("the response was not JSON") from None
            if not isinstance(page, list):
                raise FetchError("expected a JSON array")
            items.extend(page)
            link = headers.get("Link") if headers is not None else None
            following = None
            for part in (link or "").split(","):
                match = re.match(r'\s*<([^>]+)>\s*;\s*rel="next"', part)
                if match:
                    following = match.group(1)
            if not following:
                return items
            if not following.startswith(GITHUB_API + "/"):
                raise FetchError("a next-page link pointed outside the GitHub API")
            url = following
        raise FetchError(f"more than {MAX_PAGES} pages")


# ---------------------------------------------------------------------------
# Collecting
# ---------------------------------------------------------------------------


@dataclasses.dataclass
class Finding:
    id: str
    pin: str  # label of the pin it was judged against
    title: str
    why: str
    status: str
    url: Optional[str] = None
    severity: Optional[str] = None
    aliases: set = dataclasses.field(default_factory=set)
    sources: set = dataclasses.field(default_factory=set)
    acknowledgment: Optional[Acknowledgment] = None
    note: str = ""


@dataclasses.dataclass
class Report:
    pins: PinSet
    findings: list = dataclasses.field(default_factory=list)
    errors: list = dataclasses.field(default_factory=list)
    unread_records: list = dataclasses.field(default_factory=list)  # advisory ids whose reviewed record the token may not read
    newer_lines: list = dataclasses.field(default_factory=list)  # (repo, version, pin label)
    records: list = dataclasses.field(default_factory=list)  # (source, read, outside the affected versions, pin label)
    stale: list = dataclasses.field(default_factory=list)

    def add(self, new: Finding):
        """Record a finding, merging it into one already found for the same
        pin under the same id or an alias (a GitHub advisory and its OSV
        record). The merged item needs review if either source says so."""
        names = {new.id} | new.aliases
        for old in self.findings:
            if old.pin == new.pin and names & ({old.id} | old.aliases):
                old.aliases |= names - {old.id}
                old.sources |= new.sources
                if new.status == REVIEW and old.status != REVIEW:
                    old.status, old.why = REVIEW, new.why
                old.url = old.url or new.url
                old.severity = old.severity or new.severity
                return
        self.findings.append(new)


def _safe_url(url) -> Optional[str]:
    return url if isinstance(url, str) and _SAFE_URL.match(url) else None


def _item_id(value) -> Optional[str]:
    return value if isinstance(value, str) and _ITEM_ID.match(value) else None


def _judged_against(source, pin: Optional[Pin]):
    """The label and version a source's advisories are judged against, or
    the label, None and the reason they cannot be compared. read_pins makes
    sure that a source without a pin has a baseline."""
    repo = source["repo"]
    if pin is None:
        return f"{repo} baseline {source['baseline']}", parse_version(source["baseline"]), None
    if not (pin.repo and pin.repo.lower() == repo.lower()):
        return pin.label, None, f"the pin is a fork ({pin.repo})"
    if pin.version is None:
        return pin.label, None, "the pin is a revision"
    return pin.label, pin.version, None


def _undecided_why(vulnerabilities, version: Version, shown: str, patched: str) -> str:
    ranges = [entry[0] for entry in vulnerabilities]
    if not ranges or any(_comparators(r) is None for r in ranges):
        return f"the range \"{shown}\" cannot be read, so it is not assumed to exclude {version}"
    if any(range_contains(r, version) is None for r in ranges):
        return f"the range \"{shown}\" ends at a shorter version that may stand for its whole series, which includes {version}"
    return (
        f"{version} is above the affected range \"{shown}\", but the patched versions \"{patched}\" "
        f"name no fix it is known to include, so the range is not trusted to exclude it: a fix counts when it "
        f"is in the series of {version} at or below it, or when the tag of {version} descends from its tag"
    )


class _Tags:
    """A repository's release tags, {version: tag name}, listed once per run
    when first needed. A failed listing is raised again on every use, and
    reported by the tags step."""

    def __init__(self, source, client: Client):
        self.source, self.client = source, client
        self._tags, self._error = None, None

    def get(self) -> dict:
        if self._tags is None and self._error is None:
            try:
                self._tags = self._list()
            except FetchError as exc:
                self._error = exc
        if self._error is not None:
            raise self._error
        return self._tags

    def _list(self) -> dict:
        source = self.source
        prefix = source.get("tag_prefix", "")
        path = f"/repos/{source['repo']}/git/matching-refs/tags" + (f"/{urllib.parse.quote(prefix, safe='@')}" if prefix else "")
        pattern = re.compile(source["tag_pattern"])
        tags = {}
        for ref in self.client.github_list(path):
            name = ref.get("ref", "") if isinstance(ref, dict) else ""
            name = name[len("refs/tags/"):] if name.startswith("refs/tags/") else ""
            match = pattern.match(name)
            version = parse_version(".".join(g for g in match.groups() if g is not None)) if match else None
            if version is not None:
                tags[version] = name
        if not tags:
            raise FetchError(f"no tag matches {source['tag_pattern']}")
        return tags

    def check(self):
        """Raises the error of a listing that was needed and failed."""
        if self._error is not None:
            raise self._error


def _ancestry(repo: str, tags: _Tags, client: Client, report: Report) -> Includes:
    """An `Includes` that asks GitHub's compare API whether the version's tag
    descends from the fix's tag: "ahead" or "identical" when the head
    contains the base, "behind" or "diverged" otherwise:
    https://docs.github.com/en/rest/commits/commits#compare-two-commits
    Each pair is asked once per run. A tag that is not listed, or a
    comparison that cannot be read, leaves the answer unknown; a failed
    comparison is also reported, so the run does not pass as complete."""
    answers = {}

    def includes(fix: Version, version: Version) -> Optional[bool]:
        try:
            listed = tags.get()
        except FetchError:
            return None
        if fix not in listed or version not in listed:
            return None
        pair = f"{listed[fix]}...{listed[version]}"
        if pair not in answers:
            try:
                answer = client.json(f"{GITHUB_API}/repos/{repo}/compare/{urllib.parse.quote(pair, safe='@')}?per_page=1")
                status = answer.get("status") if isinstance(answer, dict) else None
                status = status if isinstance(status, str) else None
                answers[pair] = {"ahead": True, "identical": True, "behind": False, "diverged": False}.get(status)
                if answers[pair] is None:
                    raise FetchError(f"unexpected status {status!r}")
            except FetchError as exc:
                answers[pair] = None
                report.errors.append(f"{repo} compare {pair}: {exc}")
        return answers[pair]

    return includes


def _package(package) -> Optional[tuple]:
    """An advisory entry's package as (ecosystem, name), compared without
    case or surrounding spaces: Mermaid's GHSA-xcj9-5m2h-648r names npm
    package " mermaid"."""
    if not isinstance(package, dict):
        return None
    return tuple(str(package.get(key) or "").strip().lower() for key in ("ecosystem", "name"))


# What GitHub answers a workflow's GITHUB_TOKEN, with status 403, for an
# advisory the global database does not hold. In the run of 2026-12-21 it did
# so for seven advisories for which another token got 404, and answered for the
# Mermaid advisories the database holds.
_NOT_ACCESSIBLE = "Resource not accessible by integration"


def _second_reading(gid, vulnerabilities, version: Version, includes: Includes, client: Client, report: Report, repo: str, why: str):
    """The status and reason for an advisory whose own fields cannot decide,
    judged again by its reviewed record (see _reviewed_entries). Anything
    short of the record excluding the version leaves it needing review. So a
    record that the token may not read is noted rather than reported as an
    error: reading it could only have cleared the advisory. Any other failure,
    a rate limit included, is an error."""
    packages = {package for _, _, package in vulnerabilities if package is not None}
    try:
        entries, absent = _reviewed_entries(gid, packages, client)
    except FetchError as exc:
        if exc.status == 403 and _NOT_ACCESSIBLE in str(exc):
            report.unread_records.append(gid)
            return REVIEW, f"{why}; the token may not read its record in the GitHub Advisory Database, if there is one"
        report.errors.append(f"{repo} advisory {gid} in the GitHub Advisory Database: {exc}")
        return REVIEW, why
    if absent:
        return REVIEW, f"{why}; {absent}"
    shown = "; ".join(str(r) for r, _, _ in entries if r) or "none given"
    patched = "; ".join(str(p) for _, p, _ in entries if p) or "none given"
    verdict = advisory_affects(entries, version, includes)
    if verdict is False:
        stated = "; ".join(f"{r} (patched: {p or 'none given'})" for r, p, _ in vulnerabilities) or "nothing"
        return NOT_AFFECTED, (
            f"{version} is outside the affected range \"{shown}\" (patched: {patched}) of the reviewed record in the "
            f"GitHub Advisory Database; the advisory itself states {stated}, which does not decide it"
        )
    if verdict is True:
        return REVIEW, f"{why}; the reviewed record in the GitHub Advisory Database places {version} inside \"{shown}\""
    return REVIEW, f"{why}; the reviewed record in the GitHub Advisory Database, \"{shown}\" (patched: {patched}), does not decide it either"


def _reviewed_entries(gid: str, packages: set, client: Client) -> tuple:
    """The entries of the GitHub-reviewed record of an advisory in the global
    GitHub Advisory Database, as advisory_affects reads them, limited to the
    packages the repository advisory names, and the reason when there are
    none to judge by:
    https://docs.github.com/en/rest/security-advisories/global-advisories#get-a-global-security-advisory

    The reviewed record is a second reading of an advisory whose own fields
    cannot decide, written by GitHub's curators rather than the upstream
    project, and it has corrected some: Mermaid GHSA-x3vm-38hw-55wf states
    "8+" with the fix 9.1.2, and its reviewed record ">= 8.0.0, < 9.1.2";
    GHSA-p3rp-vmj9-gv6v states "8.13.6" and no fix, and its reviewed record
    "< 8.13.8" with the fix 8.13.8. It is judged by the same rules, so it
    clears a version only above its ranges with a fix the version includes.
    Many repository advisories never reach the database (404), which is why
    it is not read first. A failure other than 404 is raised."""
    try:
        record = client.json(f"{GITHUB_API}/advisories/{urllib.parse.quote(gid, safe='')}")
    except FetchError as exc:
        if exc.status == 404:
            return [], "the GitHub Advisory Database has no record of it"
        raise
    if not isinstance(record, dict) or record.get("ghsa_id") != gid:
        raise FetchError(f"the GitHub Advisory Database answered for {gid} with another record")
    if record.get("type") != "reviewed" or record.get("withdrawn_at"):
        return [], "the GitHub Advisory Database has no reviewed record of it"
    entries = [
        (v.get("vulnerable_version_range"), v.get("first_patched_version"), _package(v.get("package")))
        for v in record.get("vulnerabilities") or [] if isinstance(v, dict)
    ]
    entries = [entry for entry in entries if entry[2] is not None and entry[2] in packages]
    if not entries:
        return [], "the reviewed record in the GitHub Advisory Database names none of its packages"
    return entries, None


def _github_advisories(source, pin: Optional[Pin], client: Client, report: Report, tags: _Tags):
    repo = source["repo"]
    advisories = client.github_list(f"/repos/{repo}/security-advisories?per_page=100")
    label, version, incomparable = _judged_against(source, pin)
    includes = _ancestry(repo, tags, client, report)
    for advisory in advisories:
        if not isinstance(advisory, dict) or advisory.get("withdrawn_at"):
            continue
        # A token of someone who maintains the repository is also shown its
        # drafts. Only what everyone can read belongs in the report.
        if advisory.get("state", "published") != "published":
            continue
        gid = _item_id(advisory.get("ghsa_id"))
        if not gid:
            raise FetchError("an advisory has no usable ghsa_id")
        vulnerabilities = [
            (v.get("vulnerable_version_range"), v.get("patched_versions"), _package(v.get("package")))
            for v in advisory.get("vulnerabilities") or [] if isinstance(v, dict)
        ]
        shown = "; ".join(str(r) for r, _, _ in vulnerabilities if r) or "none given"
        patched = "; ".join(str(p) for _, p, _ in vulnerabilities if p) or "none given"
        if incomparable:
            status = REVIEW
            why = f"{incomparable}, so the range \"{shown}\" cannot be compared with it"
            if incomparable.startswith("the pin is a fork"):
                why += "; check whether the fix is in the pinned code"
        else:
            verdict = advisory_affects(vulnerabilities, version, includes)
            if verdict is True:
                status, why = REVIEW, f"{version} is inside the affected range \"{shown}\""
            elif verdict is False:
                status, why = NOT_AFFECTED, f"{version} is outside the affected range \"{shown}\" (patched: {patched})"
            else:
                status, why = REVIEW, _undecided_why(vulnerabilities, version, shown, patched)
                status, why = _second_reading(gid, vulnerabilities, version, includes, client, report, repo, why)
        aliases = {a for a in [_item_id(advisory.get("cve_id"))] if a}
        report.add(Finding(
            id=gid, pin=label, title=str(advisory.get("summary") or ""), why=why, status=status,
            url=_safe_url(advisory.get("html_url")), severity=advisory.get("severity") if isinstance(advisory.get("severity"), str) else None,
            aliases=aliases, sources={f"{repo} advisories"},
        ))


def _github_releases(source, pin: Optional[Pin], client: Client, report: Report, tags: _Tags):
    repo = source["repo"]
    tags = tags.get()
    if "baseline" in source:
        # A baseline records the last upstream release someone looked at,
        # for an upstream whose fixes a fork has to take or whose version
        # nothing in the repository pins. Every newer release needs a look,
        # whatever its line: apple/swift-nio-ssh fixed GHSA-998x-vgvp-xwpc in
        # a release that no shared advisory database connected to it.
        reference, label = parse_version(source["baseline"]), f"{repo} baseline {source['baseline']}"
        candidates, why = list(tags), f"a newer release than the baseline {reference}"
    else:
        # A pin follows one release line. A newer line is an upgrade
        # decision rather than a fix, so it is listed without failing the run.
        reference, label = pin.version, pin.label
        candidates, why = [v for v in tags if line_of(v) == line_of(reference)], f"a newer release in the line of {reference}"
        newest_overall = max(tags)
        if line_of(newest_overall) > line_of(reference):
            report.newer_lines.append((repo, str(newest_overall), label))
    newest = max(candidates) if candidates else None
    if newest is not None and newest > reference:
        report.add(Finding(
            id=f"{repo}@{newest}", pin=label, title=f"{repo} {newest} is out", status=REVIEW, why=why,
            url=_safe_url(f"https://github.com/{repo}/releases/tag/{urllib.parse.quote(tags[newest], safe='@')}"),
            sources={f"{repo} tags"},
        ))


def _record_title(cna: dict) -> str:
    """The record's title, or for records without one, the first line of the
    English description, which OpenSSL starts with "Issue summary:"."""
    if isinstance(cna.get("title"), str) and cna["title"].strip():
        return cna["title"]
    for description in cna.get("descriptions") or []:
        if isinstance(description, dict) and isinstance(description.get("value"), str):
            first = description["value"].strip().split("\n", 1)[0]
            return re.sub(r"^Issue summary:\s*", "", first)
    return ""


def _record_severity(cna: dict) -> Optional[str]:
    """OpenSSL states its own severity (Low to Critical) as a metric of
    format "other"; older records say "unknown"."""
    for metric in cna.get("metrics") or []:
        text = metric
        for key in ("other", "content", "text"):
            text = text.get(key) if isinstance(text, dict) else None
        if isinstance(text, str) and text.strip() and text.strip().lower() != "unknown":
            return text.strip().lower()
    return None


def _cve_records(source, pin: Optional[Pin], client: Client, report: Report, tags: _Tags):
    """CVE JSON 5 records that an upstream publishes in a repository instead
    of as GitHub advisories. Every record is read on every run: the listing
    carries no dates to read only the new ones by, and records are edited
    after publication (openssl/release-metadata corrected CVE-2026-88822 on
    2026-11-10)."""
    spec = source["cve_records"]
    repo, path, products = spec["repo"], spec["path"], spec["products"]
    product = products[0]
    label, version, _ = _judged_against(source, pin)
    listing = client.json(f"{GITHUB_API}/repos/{repo}/contents/{path}")
    if not isinstance(listing, list):
        raise FetchError(f"{path} is not a directory")
    # The contents API lists at most 1,000 entries of a directory:
    # https://docs.github.com/en/rest/repos/contents#get-repository-content
    if len(listing) >= MAX_RECORDS:
        raise FetchError(f"{path} lists {len(listing)} entries, so the listing may be cut short")
    # Every entry is accounted for before any record is read. A record moved
    # into a subdirectory or renamed would otherwise never be judged, and the
    # run would still pass on the records left where they were.
    records = []
    for entry in listing:
        name = entry.get("name") if isinstance(entry, dict) else None
        if not isinstance(name, str):
            raise FetchError(f"{path} lists an entry without a name")
        if entry.get("type") != "file":
            raise FetchError(f"{path}/{name} is not a file, so records may have moved out of {path}")
        if not name.endswith(".json") or name in _NOT_RECORDS:
            continue
        if not _RECORD_ID.match(name[:-5]):
            raise FetchError(f"{path}/{name} is named neither as a CVE record nor as a known other file")
        records.append((name, entry.get("sha")))

    read = outside = 0
    for name, sha in records:
        if not (isinstance(sha, str) and _BLOB_SHA.match(sha)):
            raise FetchError(f"{name} has no usable blob sha")
        blob = client.json(f"{GITHUB_API}/repos/{repo}/git/blobs/{sha}")
        try:
            record = json.loads(base64.b64decode(blob["content"], validate=False))
        except (KeyError, TypeError, ValueError):
            raise FetchError(f"{name} is not a base64 JSON blob") from None
        try:
            metadata = record.get("cveMetadata") if isinstance(record, dict) else None
            cve = _item_id(metadata.get("cveId")) if isinstance(metadata, dict) else None
            if not (cve and _RECORD_ID.match(cve)):
                raise FetchError(f"{name} has no usable cveId")
            if metadata.get("state") == "REJECTED":
                continue
            read += 1
            containers = record.get("containers")
            cna = containers.get("cna") if isinstance(containers, dict) else None
            cna = cna if isinstance(cna, dict) else {}
            verdict = record_affects(record, products, version)
            if verdict is False:
                outside += 1
                continue
            why = (
                f"the record lists {version} as affected" if verdict
                else f"the record's affected versions for {product} cannot be read, so they are not assumed to exclude {version}"
            )
            finding = Finding(
                id=cve, pin=label, title=_record_title(cna), why=why, status=REVIEW,
                url=_safe_url(f"https://github.com/{repo}/blob/HEAD/{path}/{name}"),
                severity=_record_severity(cna),
                sources={f"{repo} CVE records"},
            )
        except (AttributeError, TypeError, KeyError):
            # The records are third-party JSON: a shape not read above is
            # reported as a source that could not be checked, not a crash
            # that would lose every other source's result.
            raise FetchError(f"{name} has an unexpected shape") from None
        report.add(finding)
    if read == 0:
        raise FetchError(f"{path} holds no published CVE record")
    report.records.append((f"{product} CVE records in {repo}", read, outside, label))


def _osv(config, pins: PinSet, client: Client, report: Report):
    queries = []
    for pin in pins.resolved:
        if pin.version is not None:
            queries.append(({"package": {"ecosystem": "SwiftURL", "name": pin.osv_name}, "version": pin.version.text}, pin))
        else:
            queries.append(({"commit": pin.revision}, pin))
    for package in config["osv"]["packages"]:
        pin = pins.named[package["pin"]]
        queries.append(({"package": {"ecosystem": package["ecosystem"], "name": package["name"]}, "version": pin.version.text}, pin))

    # querybatch answers ids only, and pages each query separately:
    # https://google.github.io/osv.dev/post-v1-querybatch/
    hits, pending = [], queries
    for _ in range(MAX_PAGES):
        if not pending:
            break
        answer = client.json(f"{OSV_API}/querybatch", {"queries": [q for q, _ in pending]})
        results = answer.get("results") if isinstance(answer, dict) else None
        if not isinstance(results, list) or len(results) != len(pending):
            raise FetchError("querybatch answered with a different number of results")
        following = []
        for (query, pin), result in zip(pending, results):
            for vuln in (result or {}).get("vulns") or []:
                vid = _item_id(vuln.get("id") if isinstance(vuln, dict) else None)
                if not vid:
                    raise FetchError("a result has no usable id")
                hits.append((vid, pin))
            token = (result or {}).get("next_page_token")
            if token:
                base = {k: v for k, v in query.items() if k != "page_token"}
                following.append(({**base, "page_token": token}, pin))
        pending = following
    else:
        if pending:
            raise FetchError(f"more than {MAX_PAGES} pages")

    details = {}
    for vid, pin in hits:
        if vid not in details:
            details[vid] = client.json(f"{OSV_API}/vulns/{urllib.parse.quote(vid, safe='')}")
        vuln = details[vid] if isinstance(details[vid], dict) else {}
        if vuln.get("withdrawn"):
            continue
        severity = (vuln.get("database_specific") or {}).get("severity")
        report.add(Finding(
            id=vid, pin=pin.label, title=str(vuln.get("summary") or ""), status=REVIEW,
            why=f"OSV lists {pin.version or pin.revision[:12]} as affected",
            url=_safe_url(f"https://osv.dev/vulnerability/{vid}"),
            severity=severity.lower() if isinstance(severity, str) else None,
            aliases={a for a in (_item_id(x) for x in vuln.get("aliases") or []) if a},
            sources={"OSV"},
        ))


def _homebrew(config, pins: PinSet, client: Client, report: Report):
    formulae = {}

    def formula(name):
        if name not in formulae:
            data = client.json(f"{HOMEBREW_API}/{urllib.parse.quote(name, safe='@')}.json")
            if not isinstance(data, dict):
                raise FetchError("expected a JSON object")
            formulae[name] = data
        return formulae[name]

    for entry in config["homebrew"]:
        try:
            if "formula" in entry:
                name = shown = entry["formula"]
            else:
                parent = entry["dependency_of"]
                matches = [d for d in formula(parent).get("dependencies") or [] if isinstance(d, str) and re.match(entry["dependency_pattern"], d)]
                if len(matches) != 1 or not _FORMULA.match(matches[0]):
                    raise FetchError(f"{parent} has {len(matches)} dependencies matching {entry['dependency_pattern']}, expected one")
                name = matches[0]
                shown = name.split("@", 1)[0]
            data = formula(name)
            stable = (data.get("versions") or {}).get("stable")
            current = parse_version(stable)
            if current is None:
                raise FetchError(f"{name} has no readable stable version")
            if "pin" in entry:
                pin = pins.named[entry["pin"]]
                reference, label = pin.version, pin.label
            else:
                reference, label = parse_version(entry["baseline"]), f"homebrew {shown} baseline {entry['baseline']}"
            url = _safe_url(f"https://formulae.brew.sh/formula/{name}")
            if current != reference:
                report.add(Finding(
                    id=f"homebrew:{name}@{current}", pin=label, title=f"Homebrew {name} is {current}", status=REVIEW,
                    why=f"the release build installs Homebrew's current {name}, now {current}; the recorded version is {reference}",
                    url=url, sources={"Homebrew"},
                ))
            for state in ("deprecated", "disabled"):
                if data.get(state):
                    reason = data.get("deprecation_reason" if state == "deprecated" else "disable_reason")
                    report.add(Finding(
                        id=f"homebrew:{name}:{state}", pin=label, title=f"Homebrew {name} is {state}", status=REVIEW,
                        why=f"Homebrew marks it {state}" + (f" ({reason})" if isinstance(reason, str) and reason else ""),
                        url=url, sources={"Homebrew"},
                    ))
        except FetchError as exc:
            report.errors.append(f"Homebrew {entry.get('formula') or entry.get('dependency_of')}: {exc}")


def _package_advisories(config, pins: PinSet, client: Client, report: Report):
    """The advisories of every Package.resolved pin whose project the
    configuration does not name. Their newer releases are not listed: a
    package is named in the configuration when its releases matter too."""
    named = {source["repo"].lower() for source in config["github"]}
    for pin in pins.resolved:
        if pin.upstream is None:
            report.errors.append(f"{pin.label}: its project is not on GitHub, so its advisories cannot be read")
            continue
        if pin.upstream.lower() in named:
            continue
        source = {"repo": pin.upstream, "tag_pattern": PACKAGE_TAGS}
        tags = _Tags(source, client)
        for kind, step in (("advisories", lambda: _github_advisories(source, pin, client, report, tags)), ("tags", tags.check)):
            try:
                step()
            except FetchError as exc:
                report.errors.append(f"{pin.upstream} {kind}: {exc}")


def collect(config: dict, pins: PinSet, client: Client) -> Report:
    report = Report(pins)
    for source in config["github"]:
        pin = pins.named.get(source.get("pin"))
        tags = _Tags(source, client)
        steps = [("advisories", _github_advisories), ("tags", _github_releases)]
        if "cve_records" in source:
            steps.append(("CVE records", _cve_records))
        for kind, step in steps:
            try:
                step(source, pin, client, report, tags)
            except FetchError as exc:
                report.errors.append(f"{source['repo']} {kind}: {exc}")
    _package_advisories(config, pins, client, report)
    try:
        _osv(config, pins, client, report)
    except FetchError as exc:
        report.errors.append(f"OSV: {exc}")
    _homebrew(config, pins, client, report)
    return report


def apply_acknowledged(report: Report, acknowledgments: Sequence[Acknowledgment], today: datetime.date):
    """Mark every item needing review that an acknowledgment covers: same id
    or alias, same pin, not expired. An acknowledgment that covers nothing is
    stale; that is only judged when every source was read, since a source that
    failed would make every acknowledgment for it look stale."""
    used = set()
    for finding in report.findings:
        if finding.status != REVIEW:
            continue
        names = {finding.id} | finding.aliases
        matching = [a for a in acknowledgments if a.id in names and a.pin == finding.pin]
        used.update(id(a) for a in matching)
        valid = [a for a in matching if a.expires is None or a.expires >= today]
        if valid:
            finding.status, finding.acknowledgment = ACKNOWLEDGED, valid[0]
        elif matching:
            finding.note = f"acknowledgment expired on {matching[0].expires.isoformat()}"
    report.stale = [] if report.errors else [a for a in acknowledgments if id(a) not in used]


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------


def _plain(text, limit) -> str:
    text = re.sub(r"[\x00-\x1f\x7f\u2028\u2029\s]+", " ", str(text)).strip()
    return text if len(text) <= limit else text[: limit - 1].rstrip() + "…"


def _cell(text, limit=300) -> str:
    """Text made inert for a Markdown table cell or list item: one line, no
    HTML, and every character that could open a link, an image, emphasis or a
    code span, or end the cell, escaped. Advisory summaries and ranges are
    written by third parties, and the job summary renders GitHub Flavored
    Markdown, which also turns bare text into links.

    Rendered through the GitHub Markdown API (POST /markdown, mode gfm) on
    2026-12-20: an escaped colon stops "https://" and any other scheme from
    becoming a link, and an escaped dot does the same for "www.". An escaped
    "@" or "#" did not stop an email address, an xmpp: address, a @mention
    or an issue number from becoming one, since those are linked after the
    Markdown is parsed; a zero-width space after the character does."""
    return re.sub(r"([@#])", "\\1\u200b", _escaped(text, limit))


def _escaped(text, limit=300) -> str:
    """`_cell` without the zero-width spaces, for the text of a link the
    script builds, where no other link can form. An item id shown there
    stays exactly as typed in the acknowledgments file when copied."""
    text = _plain(text, limit).replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")
    text = re.sub(r"([\\`*_~\[\]()!|#:])", r"\\\1", text)
    return re.sub(r"(?i)\b(www)\.", r"\1\\.", text)


def _code(text) -> str:
    """A code span for a pin label or item id. Backslash escapes do not work
    inside a code span, so a backtick is dropped; a pipe still has to be
    escaped because the table is split into cells before the span is read."""
    return "`" + _plain(text, 200).replace("`", "").replace("|", "\\|") + "`"


def _item(finding: Finding) -> str:
    name = f"[{_escaped(finding.id)}]({finding.url})" if finding.url else _code(finding.id)
    severity = f" ({_cell(finding.severity)})" if finding.severity else ""
    return f"{name}{severity}: {_cell(finding.title)}"


def _count(n: int, one: str, many: str) -> str:
    return f"{n} {one if n == 1 else many}"


def render_markdown(report: Report, acknowledged_file: str, config_file: str) -> str:
    review = [f for f in report.findings if f.status == REVIEW]
    acknowledged = [f for f in report.findings if f.status == ACKNOWLEDGED]
    clear = [f for f in report.findings if f.status == NOT_AFFECTED]
    lines = ["## Upstream watch", ""]
    if review:
        lines.append(f"**{_count(len(review), 'item needs review', 'items need review')}.**")
    else:
        lines.append("**Nothing needs review.**")
    if report.errors:
        lines.append(f"**{_count(len(report.errors), 'source could not be checked', 'sources could not be checked')}**, so this result is incomplete.")
    lines += [
        "",
        f"An item is resolved by moving the pin past it, or by adding it to `{acknowledged_file}` with the pin it was "
        f"judged against, the reason it does not apply or is accepted, and optionally an `expires` date. A release newer "
        f"than a baseline in `{config_file}` is resolved by moving that baseline once the release has been looked at.",
        "",
    ]
    if review:
        lines += ["### Needs review", "", "| Item | Judged against | Why | Seen in |", "|---|---|---|---|"]
        for f in review:
            why = f.why + (f"; {f.note}" if f.note else "")
            lines.append(f"| {_item(f)} | {_code(f.pin)} | {_cell(why, 500)} | {_cell(', '.join(sorted(f.sources)))} |")
        lines.append("")
    if report.errors:
        lines += ["### Could not check", ""] + [f"- {_cell(e, 500)}" for e in report.errors] + [""]
    if report.unread_records:
        lines += [
            "### Reviewed records not read",
            "",
            f"GitHub did not let this run's token read a record in the GitHub Advisory Database for "
            f"{', '.join(_code(gid) for gid in report.unread_records)}. It answers so when it has no record. The repository "
            f"advisory was read, and stays listed unless it is acknowledged.",
            "",
        ]
    if acknowledged:
        lines += ["### Acknowledged", "", "| Item | Judged against | Reason | Expires |", "|---|---|---|---|"]
        for f in acknowledged:
            a = f.acknowledgment
            lines.append(f"| {_item(f)} | {_code(f.pin)} | {_cell(a.reason, 500)} | {a.expires.isoformat() if a.expires else ''} |")
        lines.append("")
    if clear:
        lines += [
            "<details><summary>" + _count(len(clear), "advisory excludes", "advisories exclude")
            + " the version judged: it is below the range stated, or above it and includes a fix named</summary>",
            "",
            "| Item | Judged against | Why |",
            "|---|---|---|",
        ]
        lines += [f"| {_item(f)} | {_code(f.pin)} | {_cell(f.why, 500)} |" for f in clear]
        lines += ["", "</details>", ""]
    if report.records:
        lines += ["### CVE records", ""]
        for name, read, outside, label in report.records:
            others = f"; {_count(read - outside, 'other is', 'others are')} listed above" if read > outside else ""
            lines.append(
                f"- {_cell(name)}: {_count(read, 'published record', 'published records')} read, {outside} of them "
                f"outside the versions they list as affected for {_code(label)}{others}."
            )
        lines.append("")
    if report.newer_lines:
        lines += ["### Newer release lines", ""]
        lines += [f"- {_cell(repo)} {_cell(version)}, while {_code(label)} follows an older line." for repo, version, label in report.newer_lines]
        lines.append("")
    if report.stale:
        lines += ["### Stale acknowledgments", ""]
        lines += [f"- {_code(a.id)} for {_code(a.pin)} matched no item that needs review; the entry can be removed." for a in report.stale]
        lines.append("")
    lines += ["### Pins", "", "| Pin | Read from |", "|---|---|"]
    lines += [f"| {_code(p.label)} | {_cell(p.source)} |" for p in _unique_pins(report.pins)]
    lines += [
        "",
        "OSV results are matches only: no record for a pin means no record matched, not that the version is known to be "
        "safe. The shared advisory databases have missed advisories that the upstream repositories published, which is "
        "why the repositories are read directly.",
        "",
    ]
    return "\n".join(lines)


def _unique_pins(pins: PinSet) -> list:
    seen, ordered = set(), []
    for pin in list(pins.named.values()) + pins.resolved:
        if pin.label not in seen:
            seen.add(pin.label)
            ordered.append(pin)
    return ordered


def _inert(text: str) -> str:
    """`text` between stop-commands markers: the runner executes a workflow
    command found at the start of a stdout line, and advisory text is written
    by third parties. GitHub requires the end token to be unique per run:
    https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands#stopping-and-starting-workflow-commands
    """
    token = uuid.uuid4().hex
    return f"::stop-commands::{token}\n{text.rstrip()}\n::{token}::"


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------


def _parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Report upstream advisories and releases that affect the pinned dependencies.")
    parser.add_argument("--root", default=str(pathlib.Path(__file__).resolve().parent.parent), help="repository root")
    parser.add_argument("--config", default=DEFAULT_CONFIG, help=f"watch configuration, relative to the root (default {DEFAULT_CONFIG})")
    parser.add_argument("--acknowledged", default=DEFAULT_ACKNOWLEDGED, help=f"acknowledged items, relative to the root (default {DEFAULT_ACKNOWLEDGED})")
    parser.add_argument("--summary-file", help="append the Markdown report here (the Actions job summary)")
    parser.add_argument("--offline", action="store_true", help="only read and check the configuration and pins; no network")
    return parser


def main(
    argv: Optional[Sequence[str]] = None,
    environ: Optional[Mapping[str, str]] = None,
    opener: Optional[Opener] = None,
    stdout: Optional[TextIO] = None,
    stderr: Optional[TextIO] = None,
    today: Optional[datetime.date] = None,
    sleep: Callable[[float], None] = time.sleep,
) -> int:
    args = _parser().parse_args(argv)
    env = os.environ if environ is None else environ
    out, err = stdout or sys.stdout, stderr or sys.stderr
    root = pathlib.Path(args.root)

    try:
        config_file = _relative(args.config, "--config")
        acknowledged_file = _relative(args.acknowledged, "--acknowledged")
        config = load_config(root / config_file)
        acknowledgments = load_acknowledged(root / acknowledged_file, acknowledged_file)
        notes = []
        pins = read_pins(root, config, notes)
    except ConfigError as exc:
        print(f"✗ {exc}", file=err)
        return 2
    for note in notes:
        print(f"note: {note}", file=err)

    if args.offline:
        print(f"✓ {config_file} and {acknowledged_file} are valid; pins read:", file=out)
        for pin in _unique_pins(pins):
            print(f"  {pin.label}  ({pin.source})", file=out)
        return 0

    report = collect(config, pins, Client(opener or default_opener(), env, sleep))
    apply_acknowledged(report, acknowledgments, today or datetime.datetime.now(datetime.timezone.utc).date())
    markdown = render_markdown(report, acknowledged_file, config_file)
    print(_inert(markdown), file=out)
    if args.summary_file:
        with open(args.summary_file, "a", encoding="utf-8") as summary:
            summary.write(markdown)

    review = sum(1 for f in report.findings if f.status == REVIEW)
    if review:
        print(f"::error title=Upstream items need review::{_count(review, 'item needs review', 'items need review')}; see the job summary.", file=out)
    if report.errors:
        print(f"::error title=Upstream watch incomplete::{_count(len(report.errors), 'source', 'sources')} could not be checked; see the job summary.", file=out)
    return 2 if report.errors else 1 if review else 0


if __name__ == "__main__":
    sys.exit(main())
