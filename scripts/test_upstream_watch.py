#!/usr/bin/env python3
"""Tests for scripts/upstream-watch.py. Standard library only, no network.

Every HTTP call goes through an injected opener (FakeOpener) that answers from
scripts/testdata/upstream-watch: responses from the GitHub REST API, OSV and
the Homebrew formula API recorded on 2026-12-20, reduced to the fields the
script reads. Package.resolved there is the repository's file as of the same
day. The repository files the script reads (pin files, the vendored Mermaid
file, the sqlite-vec header) are written into a temporary tree per test, with
the versions that were pinned on that day unless a test changes them.

Comparisons of Mermaid tags with mermaid@11.17.2 were recorded the same way on
2026-12-20, for the release the repository pinned by then.
github/global-advisories.json holds the answers of the global GitHub Advisory
Database (GET /advisories/{ghsa_id}) recorded the same day for every advisory
the script looks up there; null stands for a 404.

Recorded on 2026-12-26, without a token: github/packages.json, the answers for
the Package.resolved pins that the configuration does not name, with the tags
reduced to the compared ones, and github/later.json, what FreeTDS, OpenSSL and
lz4 had published since. Only the tests that name them use them; for the
others those packages have no advisories.

Run: python3 scripts/test_upstream_watch.py

The hyphen in the script's file name makes it unimportable by name, so it is
loaded by path, the same way deploy/test_announce_release.py loads its script.
"""
import base64
import contextlib
import datetime
import functools
import hashlib
import importlib.util
import io
import json
import pathlib
import re
import shutil
import sys
import tempfile
import unittest
import urllib.error
import urllib.request
from urllib.parse import unquote, urlsplit

HERE = pathlib.Path(__file__).resolve().parent
REPO_ROOT = HERE.parent
FIXTURES = HERE / "testdata" / "upstream-watch"

spec = importlib.util.spec_from_file_location("upstream_watch", HERE / "upstream-watch.py")
watch = importlib.util.module_from_spec(spec)
# dataclasses looks the defining module up in sys.modules while it builds a
# class, and a module loaded by path is not registered there by default.
sys.modules[spec.name] = watch
spec.loader.exec_module(watch)

TODAY = datetime.date(2026, 12, 20)
# Deliberately distinctive so a leak shows up wherever it lands.
GH_TOKEN = "ghs_test_only_token_0123456789"
MERMAID_STAND_IN = b"/* stand-in for the vendored mermaid.min.js */\n"
MERMAID_RECORD = "Packages/BerryUI/Sources/Resources/mermaid-version.txt"

MERMAID_10_9_3_OSV = {
    "GHSA-2v8p-3f2j-5mp7",
    "GHSA-6m6c-36f7-fhxh",
    "GHSA-6x64-9x62-f2gx",
    "GHSA-7rqq-prvp-x9jh",
    "GHSA-87f9-hvmw-gh4p",
    "GHSA-c4c3-pg64-4m4v",
    "GHSA-ghcm-xqfw-q4vr",
    "GHSA-xcj9-5m2h-648r",
}

# What the recorded data asks a person to look at when nothing is acknowledged,
# keyed by item id with the pin each one was judged against.
DAY_ONE_REVIEW = {
    **{gid: "mermaid@10.9.3" for gid in MERMAID_10_9_3_OSV},
    "mermaid-js/mermaid@10.9.8": "mermaid@10.9.3",
    # "All". Like the FreeTDS advisories, GHSA-3x7w-j75x-ppq5 and
    # GHSA-4v99-qgq9-6pxp, it has no record in the global GitHub Advisory
    # Database.
    "GHSA-gcjm-h3jh-p2vc": "sparkle-project/Sparkle@2.11.0",
    # "1.7.dev (commit 012c42c)" and "<= 1.5.x and master before the fix".
    "GHSA-xf33-qhj9-w2pc": "freetds@1.6.6",
    "GHSA-ggxg-8qfh-jq86": "freetds@1.6.6",
    "GHSA-p7hq-f8v8-57jp": "freetds@1.6.6",
    # "<= 1.6" may stand for every 1.6 release, and no fix is named.
    "GHSA-vw5f-647m-rgx5": "freetds@1.6.6",
    # Fixed in 2.9.5 and 2.9.6 on Sparkle's 2.9 branch, which 2.11.0 does not
    # descend from (compare 2.9.6...2.11.0 answers "diverged"). The reviewed
    # record of GHSA-gmj2-gq3j-vqmj names the package
    # github.com/sparkle-project/Sparkle, the repository advisory
    # sparkle-project/Sparkle, so it is not read.
    "GHSA-3x7w-j75x-ppq5": "sparkle-project/Sparkle@2.11.0",
    "GHSA-4v99-qgq9-6pxp": "sparkle-project/Sparkle@2.11.0",
    "GHSA-gmj2-gq3j-vqmj": "sparkle-project/Sparkle@2.11.0",
}

# The SSH stack as Package.resolved pinned it before the in-process engine
# moved to apple/swift-nio-ssh: swift-nio-ssh from the Wellz26 fork at 0.3.8,
# and Citadel from a fork pinned by revision only. The recorded answers for
# both forks stay in testdata, so the handling of a forked pin is tested on
# real data.
FORKED_SSH_PINS = [
    {
        "identity": "citadel",
        "kind": "remoteSourceControl",
        "location": "https://github.com/quangtaned/Citadel.git",
        "state": {"revision": "aef7eebf90860a6abca4580c31e85b88ab9ce832"},
    },
    {
        "identity": "swift-nio-ssh",
        "kind": "remoteSourceControl",
        "location": "https://github.com/Wellz26/swift-nio-ssh.git",
        "state": {"revision": "053c2aaa300c8c5bca0f3ed39b2eacfa6de07615", "version": "0.3.8"},
    },
]
FORKED_SSH_SOURCES = [
    {
        "repo": "Wellz26/swift-nio-ssh",
        "pin": "swift-nio-ssh",
        "tag_pattern": "^([0-9]+)\\.([0-9]+)\\.([0-9]+)$",
        "why": "The swift-nio-ssh fork that Citadel resolves to.",
    },
    {
        "repo": "orlandos-nl/Citadel",
        "pin": "citadel",
        "tag_pattern": "^([0-9]+)\\.([0-9]+)\\.([0-9]+)$",
        "baseline": "0.12.1",
        "why": "Upstream of the Citadel fork; a release may carry the change the fork exists for.",
    },
]

# What deploy/upstreams.json says of the packages the tests pin from a fork.
ORIGINAL_PROJECTS = [
    {"identity": "citadel", "upstream": "https://github.com/orlandos-nl/Citadel"},
    {"identity": "swift-nio-ssh", "upstream": "https://github.com/apple/swift-nio-ssh"},
]


# GHSA-x3vm-38hw-55wf ("8+") and GHSA-p3rp-vmj9-gv6v ("8.13.6", no fix) cannot
# be decided from the repository advisory; their reviewed records in the global
# GitHub Advisory Database, ">= 8.0.0, < 9.1.2" and "< 8.13.8", exclude 10.9.3,
# 10.9.8 and 11.17.2, whose tags descend from both fixes.
MERMAID_REVIEWED_RECORDS = {"GHSA-x3vm-38hw-55wf", "GHSA-p3rp-vmj9-gv6v"}

# The same for Mermaid 11.17.2, the release the repository pinned by the end
# of 2026-12-20: it includes a fix of every Mermaid advisory.
MERMAID_11_17_2_REVIEW = {gid: pin for gid, pin in DAY_ONE_REVIEW.items() if not pin.startswith("mermaid@")}
# The versions the acknowledgments of these packages name, with OSV's answer of
# 2026-12-27, and of 2026-12-28 for swift-nio-ssl, which is empty for each.
# They are not read from the repository's Package.resolved: an update of a
# package then passes, and the acknowledgment it leaves behind has no effect.
ACKNOWLEDGED_PACKAGES = {"swift-crypto": "4.5.1", "swift-nio": "2.106.1", "swift-nio-ssl": "2.37.8"}
MERMAID_11_17_2_OSV = ({"package": {"ecosystem": "npm", "name": "mermaid"}, "version": "11.17.2"}, {})
PACKAGE_OSV = [
    ({"package": {"ecosystem": "SwiftURL", "name": f"github.com/apple/{identity}"}, "version": version}, {})
    for identity, version in ACKNOWLEDGED_PACKAGES.items()
]
SPARKLE_2_11_1_OSV = ({"package": {"ecosystem": "SwiftURL", "name": "github.com/sparkle-project/Sparkle"}, "version": "2.11.1"}, {})


# Libraries the fixture configuration compares with Homebrew, with the versions their
# pin files hold.
HOMEBREW_PINS = {"openssl": "4.1.1", "lz4": "1.11.1", "zstd": "1.6.0"}


def load_fixture(relative):
    return json.loads((FIXTURES / relative).read_text(encoding="utf-8"))


@functools.lru_cache(maxsize=None)
def openssl_records():
    """The recorded OpenSSL listing and records, read once: every run asks
    for each of the 313 records. Shared, so callers copy before changing."""
    return load_fixture("github/openssl_release-metadata.secjson.json")


def published_by_2026_12_26():
    """FakeOpener overrides that add github/later.json to the older
    recording."""
    later = load_fixture("github/later.json")
    api = "https://api.github.com/repos"
    overrides = {
        f"{api}/FreeTDS/freetds/security-advisories?per_page=100":
            later["freetds_advisories"] + load_fixture("github/FreeTDS_freetds.advisories.json"),
        f"{api}/FreeTDS/freetds/git/matching-refs/tags/v":
            load_fixture("github/FreeTDS_freetds.tags.json") + later["freetds_tags"],
        f"{api}/lz4/lz4/git/matching-refs/tags/v": load_fixture("github/lz4_lz4.tags.json") + later["lz4_tags"],
        f"{api}/sparkle-project/Sparkle/security-advisories?per_page=100":
            later["sparkle_advisories"] + load_fixture("github/sparkle-project_Sparkle.advisories.json"),
        f"{api}/sparkle-project/Sparkle/git/matching-refs/tags":
            load_fixture("github/sparkle-project_Sparkle.tags.json") + later["sparkle_tags"],
        f"{api}/openssl/release-metadata/contents/secjson": openssl_records()["listing"] + later["openssl_listing"],
    }
    for sha, record in later["openssl_blobs"].items():
        content = base64.b64encode(json.dumps(record).encode()).decode()
        overrides[f"{api}/openssl/release-metadata/git/blobs/{sha}"] = {"sha": sha, "encoding": "base64", "content": content}
    return overrides


class FakeResponse:
    def __init__(self, body, headers=None):
        self._body = body if isinstance(body, bytes) else json.dumps(body).encode()
        self.headers = headers or {}
        self.status = 200

    def read(self, *_):
        return self._body

    def __enter__(self):
        return self

    def __exit__(self, *_):
        return False


def http_error(url, code, body=b'{"message": "rate limited"}'):
    return urllib.error.HTTPError(url, code, "error", {}, io.BytesIO(body))


class FakeOpener:
    """Answers every request the script makes from the recorded fixtures.

    `overrides` maps a full URL to a value or to a callable taking the request;
    a callable may raise to simulate a failure. Requests with no fixture are
    collected in `unexpected` and answered with an error, so a test can tell a
    wrong URL from a deliberate failure. `packages` names the repositories in
    github/packages.json whose recorded advisories are answered; the others
    answer that they have none."""

    def __init__(self, overrides=None, osv_results=None, packages=()):
        self.requests = []
        self.unexpected = []
        self.overrides = overrides or {}
        self.packages = {
            repo: recorded if repo in packages else {"advisories": []}
            for repo, recorded in load_fixture("github/packages.json").items()
        }
        self.osv = {json.dumps(entry["query"], sort_keys=True): entry["result"] for entry in load_fixture("osv/querybatch.json")}
        if osv_results:
            self.osv.update({json.dumps(q, sort_keys=True): r for q, r in osv_results})

    def __call__(self, request, timeout=None):
        url = request.full_url
        self.requests.append(request)
        if url in self.overrides:
            answer = self.overrides[url]
            return FakeResponse(answer(request) if callable(answer) else answer)
        parts = urlsplit(url)
        path = unquote(parts.path)
        if parts.netloc == "api.github.com" and path.startswith("/advisories/") and not parts.query:
            recorded = load_fixture("github/global-advisories.json")
            gid = path[len("/advisories/"):]
            # An advisory made up for a test is in no database.
            if gid in recorded or gid.startswith("GHSA-test-"):
                if recorded.get(gid) is None:
                    raise http_error(url, 404, b'{"message": "Not Found"}')
                return FakeResponse(recorded[gid])
        if parts.netloc == "api.github.com" and path.startswith("/repos/"):
            owner, repo, rest = path[len("/repos/"):].split("/", 2)
            slug = f"{owner}_{repo}"
            package = self.packages.get(f"{owner}/{repo}")
            if package is not None:
                if rest == "security-advisories" and parts.query == "per_page=100":
                    return FakeResponse(package["advisories"])
                if rest == "git/matching-refs/tags" and "tags" in package:
                    return FakeResponse(package["tags"])
                if rest.startswith("compare/") and rest[len("compare/"):] in package.get("compare", {}):
                    return FakeResponse(package["compare"][rest[len("compare/"):]])
            if rest == "security-advisories" and parts.query == "per_page=100":
                return FakeResponse(load_fixture(f"github/{slug}.advisories.json"))
            if rest.startswith("git/matching-refs/tags"):
                return FakeResponse(load_fixture(f"github/{slug}.tags.json"))
            compare = (FIXTURES / f"github/{slug}.compare.json")
            if rest.startswith("compare/") and parts.query == "per_page=1" and compare.exists():
                answer = load_fixture(f"github/{slug}.compare.json").get(rest[len("compare/"):])
                if answer is not None:
                    return FakeResponse(answer)
            if slug == "openssl_release-metadata" and rest == "contents/secjson" and not parts.query:
                return FakeResponse(openssl_records()["listing"])
            if slug == "openssl_release-metadata" and rest.startswith("git/blobs/"):
                record = openssl_records()["blobs"].get(rest[len("git/blobs/"):])
                if record is not None:
                    content = base64.b64encode(json.dumps(record).encode()).decode()
                    return FakeResponse({"sha": rest[len("git/blobs/"):], "encoding": "base64", "content": content})
        if parts.netloc == "api.osv.dev" and path == "/v1/querybatch":
            queries = json.loads(request.data)["queries"]
            results = []
            for query in queries:
                key = json.dumps(query, sort_keys=True)
                if key not in self.osv:
                    self.unexpected.append(f"OSV query {key}")
                results.append(self.osv.get(key, {}))
            return FakeResponse({"results": results})
        if parts.netloc == "api.osv.dev" and path.startswith("/v1/vulns/"):
            return FakeResponse(load_fixture(f"osv/vulns/{path.rsplit('/', 1)[1]}.json"))
        if parts.netloc == "formulae.brew.sh" and path.startswith("/api/formula/"):
            return FakeResponse(load_fixture(f"homebrew/{path.rsplit('/', 1)[1]}"))
        self.unexpected.append(url)
        raise http_error(url, 404, b'{"message": "Not Found"}')

    def urls(self):
        return [r.full_url for r in self.requests]


class Sandbox:
    """A temporary repository tree holding the files the watch reads."""

    def __init__(self, tmp):
        self.root = pathlib.Path(tmp)
        self.write("deploy/upstream-watch.json", (FIXTURES / "config.json").read_text(encoding="utf-8"))
        shutil.copy(FIXTURES / "Package.resolved", self.root / "Package.resolved")
        self.write("deploy/upstreams.json", json.dumps({"swift_packages": ORIGINAL_PROJECTS}))
        self.set_acknowledged([])
        self.write("deploy/freetds-version.txt", "1.6.6\n")
        self.write("deploy/postgresql-version.txt", "# pinned source\n19.0 " + "a" * 64 + "\n")
        for name, version in HOMEBREW_PINS.items():
            self.write(f"deploy/{name}-version.txt", f"{version}\n")
        self.set_mermaid("10.9.3")
        self.write(
            "Packages/BerryStore/Sources/CSQLiteVec/include/sqlite-vec.h",
            '#ifndef SQLITE_VEC_H\n#define SQLITE_VEC_VERSION "v0.1.9"\n#endif\n',
        )

    def write(self, relative, text):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        if isinstance(text, bytes):
            path.write_bytes(text)
        else:
            path.write_text(text, encoding="utf-8")
        return path

    def set_mermaid(self, version, asset=MERMAID_STAND_IN, digest=None):
        """The vendored file and its provenance record, in the record's
        checked-in format."""
        self.write("Packages/BerryUI/Sources/Resources/mermaid.min.js", asset)
        digest = digest or hashlib.sha256(asset).hexdigest()
        self.write(MERMAID_RECORD, (
            "# vendored copy\n"
            f"version {version}\n"
            f"source https://registry.npmjs.org/mermaid/-/mermaid-{version}.tgz\n"
            "integrity sha512-test-only\n"
            f"sha256 {digest}\n"
        ))

    def set_acknowledged(self, entries):
        self.write("deploy/upstream-watch-acknowledged.json", json.dumps({"acknowledged": entries}, indent=1))

    def config(self):
        return json.loads((self.root / "deploy/upstream-watch.json").read_text(encoding="utf-8"))

    def set_config(self, config):
        self.write("deploy/upstream-watch.json", json.dumps(config, indent=1))

    def use_the_repositorys_release_pins(self):
        """Pins Sparkle and the libraries the app embeds as the repository
        does, and reads as many Homebrew formulas as its configuration."""
        real = json.loads((REPO_ROOT / "Package.resolved").read_text(encoding="utf-8"))
        pin = next(p for p in real["pins"] if p["identity"] == "sparkle")
        resolved = json.loads((self.root / "Package.resolved").read_text(encoding="utf-8"))
        resolved["pins"] = [pin if p["identity"] == "sparkle" else p for p in resolved["pins"]]
        self.write("Package.resolved", json.dumps(resolved, indent=2))
        config = self.config()
        config["homebrew"] = json.loads((REPO_ROOT / "deploy/upstream-watch.json").read_text(encoding="utf-8"))["homebrew"]
        self.write("deploy/upstream-watch.json", json.dumps(config))
        for name in ("freetds", *HOMEBREW_PINS):
            self.write(f"deploy/{name}-version.txt", (REPO_ROOT / f"deploy/{name}-version.txt").read_text(encoding="utf-8"))

    def pin_version(self, identity, version):
        """Gives a package of the recorded Package.resolved another version."""
        resolved = json.loads((self.root / "Package.resolved").read_text(encoding="utf-8"))
        next(p for p in resolved["pins"] if p["identity"] == identity)["state"]["version"] = version
        self.write("Package.resolved", json.dumps(resolved, indent=2))

    def use_the_repositorys_swift_nio_ssh_pin(self):
        """Pins swift-nio-ssh as the repository's Package.resolved does, and
        gives its upstream the baseline the repository's configuration
        records, which a pin that is not a version of the upstream needs."""
        real = json.loads((REPO_ROOT / "Package.resolved").read_text(encoding="utf-8"))
        pin = next(p for p in real["pins"] if p["identity"] == "swift-nio-ssh")
        resolved = json.loads((self.root / "Package.resolved").read_text(encoding="utf-8"))
        resolved["pins"] = [pin if p["identity"] == "swift-nio-ssh" else p for p in resolved["pins"]]
        self.write("Package.resolved", json.dumps(resolved, indent=2))
        real_config = json.loads((REPO_ROOT / "deploy/upstream-watch.json").read_text(encoding="utf-8"))
        real_source = next(s for s in real_config["github"] if s["repo"] == "apple/swift-nio-ssh")
        config = self.config()
        source = next(s for s in config["github"] if s["repo"] == "apple/swift-nio-ssh")
        source.pop("baseline", None)
        if "baseline" in real_source:
            source["baseline"] = real_source["baseline"]
        self.set_config(config)

    def use_forked_ssh_stack(self):
        """Pins swift-nio-ssh and Citadel from forks, and watches the forks
        and their upstreams. A forked pin needs a baseline for the upstream
        it was forked from, here apple/swift-nio-ssh at 0.15.5."""
        resolved = json.loads((self.root / "Package.resolved").read_text(encoding="utf-8"))
        pins = [p for p in resolved["pins"] if p["identity"] not in {p["identity"] for p in FORKED_SSH_PINS}]
        resolved["pins"] = sorted(pins + FORKED_SSH_PINS, key=lambda p: p["identity"])
        self.write("Package.resolved", json.dumps(resolved, indent=2))
        config = self.config()
        config["pins"]["citadel"] = {"resolved": "citadel"}
        apple = next(i for i, s in enumerate(config["github"]) if s["repo"] == "apple/swift-nio-ssh")
        config["github"][apple]["baseline"] = "0.15.5"
        config["github"][apple + 1:apple + 1] = [dict(source) for source in FORKED_SSH_SOURCES]
        self.set_config(config)


class Run:
    def __init__(self, code, stdout, stderr, summary, opener):
        self.code, self.stdout, self.stderr, self.summary, self.opener = code, stdout, stderr, summary, opener


def run(sandbox, opener=None, extra_args=(), environ=None):
    opener = opener if opener is not None else FakeOpener()
    summary = sandbox.root / "summary.md"
    if summary.exists():
        summary.unlink()
    out, err = io.StringIO(), io.StringIO()
    code = watch.main(
        ["--root", str(sandbox.root), "--summary-file", str(summary), *extra_args],
        environ={"GH_TOKEN": GH_TOKEN} if environ is None else environ,
        opener=opener,
        stdout=out,
        stderr=err,
        today=TODAY,
        sleep=lambda _: None,
    )
    text = summary.read_text(encoding="utf-8") if summary.exists() else ""
    return Run(code, out.getvalue(), err.getvalue(), text, opener)


def review_items(sandbox, opener=None):
    """The items the watch asks a person to review, as {id: pin}."""
    config = watch.load_config(sandbox.root / "deploy/upstream-watch.json")
    pins = watch.read_pins(sandbox.root, config)
    report = watch.collect(config, pins, watch.Client(opener or FakeOpener(), {"GH_TOKEN": GH_TOKEN}, sleep=lambda _: None))
    watch.apply_acknowledged(report, watch.load_acknowledged(sandbox.root / "deploy/upstream-watch-acknowledged.json"), TODAY)
    return report, {f.id: f.pin for f in report.findings if f.status == watch.REVIEW}


def ack(item_id, pin, reason="test-only reason", **extra):
    return {"id": item_id, "pin": pin, "reason": reason, **extra}


class TempCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.sandbox = Sandbox(self._tmp.name)


# ---------------------------------------------------------------------------
# Versions and ranges
# ---------------------------------------------------------------------------


class VersionTests(unittest.TestCase):
    def test_versions_compare_numerically_with_missing_parts_as_zero(self):
        v = watch.parse_version
        self.assertLess(v("1.6"), v("1.6.5"))
        self.assertEqual(v("1.6"), v("1.6.0"))
        self.assertLess(v("0.9.9"), v("0.15.0"))
        self.assertLess(v("11.0.0-alpha.1"), v("11.0.0"))
        self.assertIsNone(v("1.5.x"))
        self.assertIsNone(v("master"))

    def test_line_is_the_major_or_the_minor_below_1_0(self):
        self.assertEqual(watch.line_of(watch.parse_version("10.9.3")), (10,))
        self.assertEqual(watch.line_of(watch.parse_version("0.3.8")), (0, 3))

    def test_ranges_in_the_recorded_advisories(self):
        cases = [
            ("<= 0.14.0", "0.14.0", True),
            ("<= 0.14.0", "0.14.1", False),
            (">= 2.2.0, <= 2.9.5", "2.11.0", False),
            (">= 2.2.0, <= 2.9.5", "2.5.0", True),
            (">= 11.0.0-alpha.1, <= 11.16.0", "10.9.3", False),
            (">= 10.9.0-rc.1, < 10.9.4", "10.9.3", True),
            (">=10.6.0, <=10.9.7", "10.9.3", True),
            ("<= 1.6", "1.6", True),
            ("<= 1.6", "1.6.0", True),
            ("8.13.6", "10.9.3", False),
            ("= 1.2.3", "1.2.3", True),
        ]
        for text, version, expected in cases:
            with self.subTest(range=text, version=version):
                self.assertIs(watch.range_contains(text, watch.parse_version(version)), expected)

    def test_a_short_bound_that_may_stand_for_a_whole_series_is_undecided(self):
        # "<= 1.6" in FreeTDS GHSA-vw5f-647m-rgx5 covers 1.6.1 and 1.6.2: the
        # fix is the commit tagged v1.6.3.
        cases = [
            ("<= 1.6", "1.6.2", None),
            ("<= 1.6", "1.6.5", None),
            ("= 1.6", "1.6.2", None),
            ("> 1.6", "1.6.2", None),
            # Both readings agree for < and >=, and for a version that does
            # not continue the bound.
            ("< 1.6", "1.6.2", False),
            (">= 1.6", "1.6.2", True),
            ("<= 1.6", "1.7.0", False),
            ("<= 1.6", "1.5.9", True),
            # A comparator that excludes the version decides the range.
            (">= 2.0, <= 1.6", "1.6.2", False),
        ]
        for text, version, expected in cases:
            with self.subTest(range=text, version=version):
                self.assertIs(watch.range_contains(text, watch.parse_version(version)), expected)

    def test_an_advisory_excludes_a_version_above_its_range_only_with_a_fix_it_includes(self):
        v = watch.parse_version
        # Whether a fix's tag is an ancestor of the version's tag, as the
        # compare API answers. FreeTDS keeps a 1.5 branch beside 1.6 and
        # Sparkle a 2.9 branch beside 2.10 and 2.11; a pair not listed is
        # unknown.
        ancestry = {
            ("9.1.2", "10.9.3"): True,
            ("1.5.22", "1.6.1"): False,
            ("1.5.22", "1.6.2"): False,
            ("2.9.6", "2.11.0"): False,
            ("2.9.2", "2.11.0"): True,
            ("10.9.8", "11.16.1"): False,
            ("10.9.8", "11.17.2"): False,
            ("11.16.1", "11.17.2"): True,
        }

        def includes(fix, version):
            return ancestry.get((fix.text, version.text))

        cases = [
            # FreeTDS GHSA-vw5f-647m-rgx5 as published.
            ([("<= 1.6", "none")], "1.6.2", None),
            ([("<= 1.6", "none")], "1.6.5", None),
            ([("<= 1.6", "none")], "1.7.0", None),
            ([("<= 1.6", "1.6.3")], "1.6.5", None),
            ([("<= 1.6.2", "1.6.3")], "1.6.5", False),
            ([("<= 1.6.2", "1.6.3")], "1.6.2", True),
            # Mermaid GHSA-p3rp-vmj9-gv6v as published.
            ([("8.13.6", "")], "10.9.3", None),
            ([("8.13.6", None)], "10.9.3", None),
            # Below a lower bound needs no fix: the version predates the flaw.
            ([(">=11.1.0, <=11.9.0", "11.10.0")], "10.9.3", False),
            ([(">= 1.8.3, < 1.11.0", "")], "1.8.2", False),
            # One fix per release line: the one in the version's line counts.
            ([("<= 10.9.2", "10.9.3, 11.0.0")], "10.9.3", False),
            ([("< 1.5.22", "1.5.22, 1.6.3")], "1.6.2", None),
            ([("< 1.5.22", "1.5.22, 1.6.3")], "1.6.3", False),
            # A prerelease of the version's own series.
            ([("<= 2.10.1", "2.11.0-beta.2")], "2.11.0", False),
            # A fix in another series counts only when the version's tag
            # descends from the fix's tag: a fix backported to an older
            # maintenance branch says nothing about a newer branch.
            ([("<= 9.1.1", "9.1.2")], "10.9.3", False),
            ([("<= 9.1.1", "9.1.2")], "10.9.4", None),
            ([("< 1.5.22", "1.5.22")], "1.6.1", None),
            ([("<= 1.5.21", "1.5.22")], "1.6.2", None),
            ([("<= 0.15.4", "0.15.5")], "0.16.0", None),
            ([("<= 2.9.5", "2.9.6")], "2.11.0", None),
            ([("<= 2.9.1", "2.9.2")], "2.11.0", False),
            # One entry per release line, as Mermaid GHSA-2v8p-3f2j-5mp7 is
            # published: a fix named by any entry for the package counts for
            # every entry. 10.9.8 is not an ancestor of 11.17.2 (compare
            # answered "diverged"), but 11.16.1 is in the series of 11.16.1
            # and an ancestor of 11.17.2.
            ([(">= 11.0.0-alpha.1, <= 11.16.0", "11.16.1"), ("<= 10.9.7", "10.9.8")], "11.16.1", False),
            ([("<= 10.9.7", "10.9.8"), (">= 11.0.0-alpha.1, <= 11.16.0", "11.16.1")], "11.17.2", False),
            ([(">=10.6.0, <=10.9.7", "10.9.8"), (">= 11.0.0-alpha.1, <= 11.16.0", "11.16.1")], "11.17.2", False),
            # With only the 10.x fix known, the 10.x branch is no evidence.
            ([("<= 10.9.7", "10.9.8"), (">= 11.0.0-alpha.1, <= 11.16.0", "")], "11.17.2", None),
            # Every range still has to exclude the version.
            ([("<= 10.9.7", "10.9.8"), (">= 11.0.0-alpha.1, <= 11.17.2", "11.17.3")], "11.17.2", True),
            ([("<= 10.9.7", "10.9.8"), ("All", "11.16.1")], "11.17.2", None),
            # A fix of another package named in the same advisory does not
            # count: the repository also tags @mermaid-js/tiny releases.
            ([("<= 10.9.7", "10.9.8", ("npm", "mermaid")), ("<= 11.16.0", "11.16.1", ("npm", "@mermaid-js/tiny"))], "11.17.2", None),
            ([("<= 10.9.7", "10.9.8", ("npm", "mermaid")), ("<= 11.16.0", "11.16.1", ("npm", "mermaid"))], "11.17.2", False),
            # A fix newer than the version cannot be in it.
            ([("<= 10.9.2", "11.0.0")], "10.9.3", None),
            ([("<= 1.5.21", "master, 1.5.22")], "1.6.0", None),
            # Every entry has to exclude the version; any entry inside decides.
            ([("<= 10.9.5", "10.9.6"), (">= 11.0.0-alpha.1, <= 11.14.0", "11.15.0")], "10.9.3", True),
            ([("<= 10.9.5", "10.9.6"), (">= 11.0.0-alpha.1, <= 11.14.0", "11.15.0")], "10.9.6", False),
            ([("<= 10.9.5", "10.9.6"), ("All", "11.15.0")], "10.9.6", None),
            ([], "1.0.0", None),
        ]
        for vulnerabilities, version, expected in cases:
            with self.subTest(vulnerabilities=vulnerabilities, version=version):
                self.assertIs(watch.advisory_affects(vulnerabilities, v(version), includes), expected)
        # Without a way to tell ancestry, only a fix in the version's own
        # series is evidence.
        for vulnerabilities, version in (
            ([("<= 9.1.1", "9.1.2")], "10.9.3"),
            ([("< 1.5.22", "1.5.22")], "1.6.1"),
            ([("<= 1.5.21", "1.5.22")], "1.6.2"),
            ([("<= 0.15.4", "0.15.5")], "0.16.0"),
        ):
            with self.subTest(vulnerabilities=vulnerabilities, version=version, includes=None):
                self.assertIsNone(watch.advisory_affects(vulnerabilities, v(version)))
        self.assertIs(watch.advisory_affects([("<= 1.6.2", "1.6.3")], v("1.6.5")), False)

    def test_ranges_that_cannot_be_decided_are_none(self):
        for text in ("8+", "All", "<= 1.5.x and master before the fix", "1.7.dev (commit 012c42c)", "", None, "< 2 || > 3"):
            with self.subTest(range=text):
                self.assertIsNone(watch.range_contains(text, watch.parse_version("1.6.5")))


# ---------------------------------------------------------------------------
# The recorded state of 2026-12-20
# ---------------------------------------------------------------------------


class RecordedStateTests(TempCase):
    def test_day_one_items_needing_review(self):
        report, items = review_items(self.sandbox)
        self.assertEqual(items, DAY_ONE_REVIEW)
        self.assertEqual(report.errors, [])

    def test_mermaid_osv_and_repository_advisories_merge_into_one_item_each(self):
        report, _ = review_items(self.sandbox)
        mermaid = [f for f in report.findings if f.pin == "mermaid@10.9.3" and f.id in MERMAID_10_9_3_OSV]
        self.assertEqual(len(mermaid), len(MERMAID_10_9_3_OSV))
        for finding in mermaid:
            self.assertEqual(finding.sources, {"OSV", "mermaid-js/mermaid advisories"}, finding.id)

    def test_advisories_outside_the_stated_range_are_reported_without_review(self):
        report, items = review_items(self.sandbox)
        not_affected = {f.id: f.pin for f in report.findings if f.status == watch.NOT_AFFECTED}
        # "<= 10.9.2" patched in 10.9.3, and three ranges that start after it.
        for gid in ("GHSA-m4gq-x24j-jpmf", "GHSA-8gwm-58g9-j8pw", "GHSA-3rrr-jr9j-h3q3", "GHSA-rhh3-jpg6-66xh"):
            self.assertEqual(not_affected.get(gid), "mermaid@10.9.3")
            self.assertNotIn(gid, items)
        self.assertEqual(not_affected.get("GHSA-rw5q-p75w-q253"), "sparkle-project/Sparkle@2.11.0")
        # Fixed in 2.9.2, an ancestor of 2.11.0.
        self.assertEqual(not_affected.get("GHSA-hg88-v3cw-3qrh"), "sparkle-project/Sparkle@2.11.0")
        self.assertEqual(not_affected.get("GHSA-g3hp-f6mg-559v"), "sparkle-project/Sparkle@2.11.0")
        # An upstream that nothing pins is judged against its baseline.
        self.assertEqual(not_affected.get("GHSA-mp7c-mfw2-9h8h"), "lz4@1.11.1")
        self.assertNotIn("GHSA-vw5f-647m-rgx5", not_affected)
        for gid in MERMAID_REVIEWED_RECORDS:
            self.assertEqual(not_affected.get(gid), "mermaid@10.9.3")
            why = next(f.why for f in report.findings if f.id == gid)
            self.assertIn("of the reviewed record in the GitHub Advisory Database", why)

    def test_the_whole_run_fails_and_says_why(self):
        result = run(self.sandbox)
        self.assertEqual(result.code, 1, result.stderr)
        self.assertEqual(result.opener.unexpected, [])
        self.assertIn("17 items need review", result.summary)
        self.assertIn("deploy/upstream-watch-acknowledged.json", result.summary)
        self.assertIn("::error title=Upstream items need review::", result.stdout)
        self.assertNotIn("::error title=Upstream watch incomplete::", result.stdout)

    def test_an_upstream_advisory_against_a_forked_pin_needs_review(self):
        """No range of Apple's advisory can be compared with a fork's
        version, so it needs review even where the fork carries the fix."""
        self.sandbox.use_forked_ssh_stack()
        result = run(self.sandbox)
        self.assertEqual(result.code, 1, result.stderr)
        self.assertEqual(result.opener.unexpected, [])
        self.assertIn("18 items need review", result.summary)
        self.assertIn("GHSA-998x-vgvp-xwpc", result.summary)
        self.assertIn("`Wellz26/swift-nio-ssh@0.3.8`", result.summary)
        self.assertIn("is a fork", result.summary)
        self.assertIn("Wellz26/swift-nio-ssh 0.4.0", result.summary)
        self.assertIn("`quangtaned/Citadel@aef7eebf9086`", result.summary)

    def test_an_upstream_advisory_whose_fix_the_pin_descends_from_is_not_affected(self):
        """Apple's 0.14.1, the release that fixed GHSA-998x-vgvp-xwpc, is an
        ancestor of the pinned 0.15.5 (recorded compare 0.14.1...0.15.5)."""
        report, items = review_items(self.sandbox)
        self.assertNotIn("GHSA-998x-vgvp-xwpc", items)
        finding = next(f for f in report.findings if f.id == "GHSA-998x-vgvp-xwpc")
        self.assertEqual((finding.status, finding.pin), (watch.NOT_AFFECTED, "apple/swift-nio-ssh@0.15.5"))

    def test_everything_acknowledged_exits_zero(self):
        self.sandbox.set_acknowledged([ack(i, p) for i, p in DAY_ONE_REVIEW.items()])
        result = run(self.sandbox)
        self.assertEqual(result.code, 0, result.summary)
        self.assertIn("Nothing needs review", result.summary)
        self.assertIn("test-only reason", result.summary)
        self.assertNotIn("::error", result.stdout)

    def test_every_checked_in_acknowledgment_covers_a_recorded_item(self):
        """A typo in an id or pin would leave the item needing review and the
        acknowledgment stale; the recorded data shows both. Judged with the
        Mermaid release, the libraries and the package pins the repository
        has, which the acknowledgments name."""
        self.sandbox.use_the_repositorys_swift_nio_ssh_pin()
        self.sandbox.use_the_repositorys_release_pins()
        self.sandbox.write(
            "deploy/upstream-watch-acknowledged.json",
            (REPO_ROOT / "deploy/upstream-watch-acknowledged.json").read_text(encoding="utf-8"),
        )
        pinned = watch._record_fields(REPO_ROOT, MERMAID_RECORD, ("version",))["version"]
        self.assertEqual(pinned, "11.17.2", "record the new release's comparisons and OSV answer for these tests")
        self.sandbox.set_mermaid(pinned)
        for identity, version in ACKNOWLEDGED_PACKAGES.items():
            self.sandbox.pin_version(identity, version)
        opener = FakeOpener(
            overrides=published_by_2026_12_26(),
            osv_results=[MERMAID_11_17_2_OSV, SPARKLE_2_11_1_OSV, *PACKAGE_OSV],
            packages=load_fixture("github/packages.json"),
        )
        report, items = review_items(self.sandbox, opener)
        self.assertEqual(report.errors, [])
        self.assertEqual(opener.unexpected, [])
        # An entry for an older version of an embedded library has done its
        # work once the pin moves on. The watch names it for removal, and a
        # library is updated without editing the list.
        pinned = {name: (REPO_ROOT / f"deploy/{name}-version.txt").read_text(encoding="utf-8") for name in ("freetds", *HOMEBREW_PINS)}

        def outlived(entry):
            name, _, version = entry.pin.rpartition("@")
            judged = watch.parse_version(version)
            return name in pinned and judged is not None and judged.numbers < watch.parse_version(pinned[name]).numbers

        self.assertEqual([(a.id, a.pin) for a in report.stale if not outlived(a)], [])
        # The recorded data asks for nothing that is not acknowledged.
        self.assertEqual(items, {})

    def test_newer_release_lines_are_listed_without_review(self):
        result = run(self.sandbox)
        self.assertIn("mermaid-js/mermaid 13.0.0", result.summary)

    def test_osv_coverage_caveat_is_stated(self):
        self.assertIn("no record matched", run(self.sandbox).summary)

    def test_every_pin_is_listed_with_its_source(self):
        summary = run(self.sandbox).summary
        for text in ("`freetds@1.6.6`", "`postgresql@19.0`", "`sqlite-vec@0.1.9`", "`apple/swift-nio-ssh@0.15.5`"):
            self.assertIn(text, summary)


# ---------------------------------------------------------------------------
# Pins move
# ---------------------------------------------------------------------------


class PinTests(TempCase):
    def test_freetds_1_6_is_inside_the_heap_overflow_range(self):
        self.sandbox.write("deploy/freetds-version.txt", "1.6\n")
        _, items = review_items(self.sandbox)
        self.assertEqual(items.get("GHSA-vw5f-647m-rgx5"), "freetds@1.6")
        # Homebrew has moved past the pin, and the release build would ship 1.6.6.
        self.assertEqual(items.get("homebrew:freetds@1.6.6"), "freetds@1.6")
        # The newest 1.x tag is newer than the pin.
        self.assertEqual(items.get("FreeTDS/freetds@1.6.6"), "freetds@1.6")

    def test_freetds_1_6_2_needs_review_for_the_heap_overflow(self):
        # The fix, commit b90e181b, is the commit tagged v1.6.3; the advisory
        # states "<= 1.6" and patched "none".
        self.sandbox.write("deploy/freetds-version.txt", "1.6.2\n")
        report, items = review_items(self.sandbox)
        self.assertEqual(items.get("GHSA-vw5f-647m-rgx5"), "freetds@1.6.2")
        why = next(f.why for f in report.findings if f.id == "GHSA-vw5f-647m-rgx5")
        self.assertIn("whole series", why)
        self.assertEqual(run(self.sandbox).code, 1)

    def test_a_fix_backported_to_an_older_branch_does_not_clear_a_newer_release(self):
        # v1.5.22 is on FreeTDS's 1.5 branch, which v1.6.6 does not descend from.
        url = "https://api.github.com/repos/FreeTDS/freetds/security-advisories?per_page=100"
        advisory = {"ghsa_id": "GHSA-test-back-port", "summary": "test-only", "vulnerabilities": [
            {"vulnerable_version_range": "< 1.5.22", "patched_versions": "1.5.22"},
        ]}
        opener = FakeOpener(overrides={url: [advisory]})
        report, items = review_items(self.sandbox, opener)
        self.assertEqual(items.get("GHSA-test-back-port"), "freetds@1.6.6")
        self.assertIn("known to include", next(f.why for f in report.findings if f.id == "GHSA-test-back-port"))
        self.assertIn("https://api.github.com/repos/FreeTDS/freetds/compare/v1.5.22...v1.6.6?per_page=1", opener.urls())
        self.assertEqual(report.errors, [])
        self.assertEqual(opener.unexpected, [])

    def test_a_fix_with_no_tag_is_no_evidence(self):
        url = "https://api.github.com/repos/sparkle-project/Sparkle/security-advisories?per_page=100"
        advisory = {"ghsa_id": "GHSA-test-no-tag-fix", "summary": "test-only", "vulnerabilities": [
            {"vulnerable_version_range": "<= 2.8.0", "patched_versions": "2.8.99"},
        ]}
        opener = FakeOpener(overrides={url: [advisory]})
        report, items = review_items(self.sandbox, opener)
        self.assertEqual(items.get("GHSA-test-no-tag-fix"), "sparkle-project/Sparkle@2.11.0")
        self.assertFalse([u for u in opener.urls() if "/Sparkle/compare/" in u and "2.8.99" in u])
        self.assertEqual(report.errors, [])

    def test_each_comparison_is_requested_once(self):
        opener = FakeOpener()
        review_items(self.sandbox, opener)
        # GHSA-hg88-v3cw-3qrh and GHSA-g3hp-f6mg-559v both name 2.9.2.
        compares = [u for u in opener.urls() if "/compare/" in u]
        self.assertEqual(sorted(compares), sorted(set(compares)))
        self.assertIn("https://api.github.com/repos/sparkle-project/Sparkle/compare/2.9.2...2.11.0?per_page=1", compares)

    def test_an_acknowledgment_lapses_when_the_pin_moves(self):
        self.sandbox.set_acknowledged([ack("GHSA-ggxg-8qfh-jq86", "freetds@1.6.6")])
        _, items = review_items(self.sandbox)
        self.assertNotIn("GHSA-ggxg-8qfh-jq86", items)
        self.sandbox.write("deploy/freetds-version.txt", "1.6.3\n")
        _, items = review_items(self.sandbox)
        self.assertEqual(items.get("GHSA-ggxg-8qfh-jq86"), "freetds@1.6.3")

    def test_mermaid_11_17_2_includes_a_fix_of_every_advisory(self):
        # Eight advisories list a 10.x entry whose fix is on the 10.x branch,
        # which 11.17.2 does not descend from, beside an 11.x entry whose fix
        # it does descend from. Two are decided by their reviewed records.
        self.sandbox.set_mermaid("11.17.2")
        opener = FakeOpener(osv_results=[MERMAID_11_17_2_OSV])
        report, items = review_items(self.sandbox, opener)
        self.assertEqual(items, MERMAID_11_17_2_REVIEW)
        self.assertEqual(report.errors, [])
        self.assertEqual(opener.unexpected, [])
        not_affected = {f.id for f in report.findings if f.status == watch.NOT_AFFECTED and f.pin == "mermaid@11.17.2"}
        self.assertEqual(not_affected, MERMAID_10_9_3_OSV | MERMAID_REVIEWED_RECORDS | {
            "GHSA-3rrr-jr9j-h3q3", "GHSA-rhh3-jpg6-66xh", "GHSA-8gwm-58g9-j8pw", "GHSA-m4gq-x24j-jpmf",
        })
        compares = [u for u in opener.urls() if "/mermaid/compare/" in u]
        self.assertIn("https://api.github.com/repos/mermaid-js/mermaid/compare/mermaid@11.16.1...mermaid@11.17.2?per_page=1", compares)
        self.assertEqual(sorted(compares), sorted(set(compares)))

    def test_a_fix_tagged_without_a_prefix_is_found(self):
        # Mermaid tagged releases up to 9.1.6 with the bare version.
        self.sandbox.set_mermaid("11.17.2")
        url = "https://api.github.com/repos/mermaid-js/mermaid/security-advisories?per_page=100"
        advisory = {"ghsa_id": "GHSA-test-bare-tag", "summary": "test-only", "vulnerabilities": [
            {"package": {"ecosystem": "npm", "name": "mermaid"}, "vulnerable_version_range": ">= 8.0.0, < 9.1.2", "patched_versions": "9.1.2"},
        ]}
        opener = FakeOpener(overrides={url: [advisory]}, osv_results=[MERMAID_11_17_2_OSV])
        report, items = review_items(self.sandbox, opener)
        self.assertNotIn("GHSA-test-bare-tag", items)
        self.assertIn("https://api.github.com/repos/mermaid-js/mermaid/compare/9.1.2...mermaid@11.17.2?per_page=1", opener.urls())
        self.assertEqual(report.errors, [])

    def test_upgrading_mermaid_clears_every_item_with_a_readable_range(self):
        self.sandbox.set_mermaid("10.9.8")
        _, items = review_items(self.sandbox, FakeOpener(osv_results=[
            ({"package": {"ecosystem": "npm", "name": "mermaid"}, "version": "10.9.8"}, {}),
        ]))
        # Every Mermaid item, the 10.9.8 release included, is gone.
        self.assertEqual({i: p for i, p in items.items() if p.startswith("mermaid@")}, {})

    def test_a_new_postgresql_minor_needs_review_and_a_new_major_does_not(self):
        tags = load_fixture("github/postgres_postgres.tags.json") + [
            {"ref": "refs/tags/REL_19_1"},
            {"ref": "refs/tags/REL_20_BETA1"},
            {"ref": "refs/tags/REL_20_0"},
        ]
        url = "https://api.github.com/repos/postgres/postgres/git/matching-refs/tags/REL_"
        report, items = review_items(self.sandbox, FakeOpener(overrides={url: tags}))
        self.assertEqual(items.get("postgres/postgres@19.1"), "postgresql@19.0")
        self.assertNotIn("postgres/postgres@20.0", items)
        self.assertIn(("postgres/postgres", "20.0", "postgresql@19.0"), report.newer_lines)

    def test_a_baseline_upstream_release_needs_review_until_the_baseline_moves(self):
        self.sandbox.use_forked_ssh_stack()
        tags = load_fixture("github/apple_swift-nio-ssh.tags.json") + [{"ref": "refs/tags/0.15.6"}]
        url = "https://api.github.com/repos/apple/swift-nio-ssh/git/matching-refs/tags"
        opener = lambda: FakeOpener(overrides={url: tags})
        _, items = review_items(self.sandbox, opener())
        self.assertEqual(items.get("apple/swift-nio-ssh@0.15.6"), "apple/swift-nio-ssh baseline 0.15.5")
        config = self.sandbox.config()
        next(s for s in config["github"] if s["repo"] == "apple/swift-nio-ssh")["baseline"] = "0.15.6"
        self.sandbox.set_config(config)
        _, items = review_items(self.sandbox, opener())
        self.assertNotIn("apple/swift-nio-ssh@0.15.6", items)

    def test_a_baseline_upstream_release_in_a_new_line_needs_review_too(self):
        # A 0.x minor is a new release line, and a fix the fork has to take
        # can ship in one with no advisory published.
        self.sandbox.use_forked_ssh_stack()
        tags = load_fixture("github/apple_swift-nio-ssh.tags.json") + [{"ref": "refs/tags/0.16.0"}, {"ref": "refs/tags/1.0.0"}]
        url = "https://api.github.com/repos/apple/swift-nio-ssh/git/matching-refs/tags"
        opener = lambda: FakeOpener(overrides={url: tags})
        report, items = review_items(self.sandbox, opener())
        self.assertEqual(items.get("apple/swift-nio-ssh@1.0.0"), "apple/swift-nio-ssh baseline 0.15.5")
        self.assertFalse(any(repo == "apple/swift-nio-ssh" for repo, _, _ in report.newer_lines), report.newer_lines)
        config = self.sandbox.config()
        next(s for s in config["github"] if s["repo"] == "apple/swift-nio-ssh")["baseline"] = "1.0.0"
        self.sandbox.set_config(config)
        _, items = review_items(self.sandbox, opener())
        self.assertFalse([i for i in items if i.startswith("apple/swift-nio-ssh@")], items)

    def test_any_swift_nio_ssh_release_after_the_repositorys_fork_needs_review(self):
        """The repository pins a fork of apple/swift-nio-ssh 0.15.5 by
        commit. Any newer release, in the 0.15 line or a later one, may
        include the pull requests the fork adds, so it needs a look."""
        self.sandbox.use_the_repositorys_swift_nio_ssh_pin()
        url = "https://api.github.com/repos/apple/swift-nio-ssh/git/matching-refs/tags"
        recorded = load_fixture("github/apple_swift-nio-ssh.tags.json")
        _, items = review_items(self.sandbox, FakeOpener(overrides={url: recorded}))
        self.assertFalse([i for i in items if i.startswith("apple/swift-nio-ssh@")], items)
        for release in ("0.15.6", "0.16.0"):
            tags = recorded + [{"ref": f"refs/tags/{release}"}]
            _, items = review_items(self.sandbox, FakeOpener(overrides={url: tags}))
            self.assertEqual(items.get(f"apple/swift-nio-ssh@{release}"), "apple/swift-nio-ssh baseline 0.15.5")

    def test_a_new_citadel_minor_needs_review(self):
        self.sandbox.use_forked_ssh_stack()
        tags = load_fixture("github/orlandos-nl_Citadel.tags.json") + [{"ref": "refs/tags/0.13.0"}]
        url = "https://api.github.com/repos/orlandos-nl/Citadel/git/matching-refs/tags"
        _, items = review_items(self.sandbox, FakeOpener(overrides={url: tags}))
        self.assertEqual(items.get("orlandos-nl/Citadel@0.13.0"), "orlandos-nl/Citadel baseline 0.12.1")

    def test_a_pinned_upstream_in_a_new_major_line_is_only_listed(self):
        report, items = review_items(self.sandbox)
        self.assertNotIn("mermaid-js/mermaid@13.0.0", items)
        self.assertIn(("mermaid-js/mermaid", "13.0.0", "mermaid@10.9.3"), report.newer_lines)

    def test_lz4_and_zstd_repository_advisories_and_releases_are_read(self):
        lz4 = load_fixture("github/lz4_lz4.advisories.json")
        lz4.append({
            **lz4[0], "ghsa_id": "GHSA-test-lz4a-0001", "severity": "high",
            "vulnerabilities": [{"package": {"ecosystem": "other", "name": "lz4"}, "vulnerable_version_range": "<= 1.11.1", "patched_versions": ""}],
        })
        zstd_tags = load_fixture("github/meta_zstd.tags.json") + [{"ref": "refs/tags/v1.6.1"}]
        report, items = review_items(self.sandbox, FakeOpener(overrides={
            "https://api.github.com/repos/lz4/lz4/security-advisories?per_page=100": lz4,
            "https://api.github.com/repos/meta/zstd/git/matching-refs/tags/v": zstd_tags,
        }))
        self.assertEqual(items.get("GHSA-test-lz4a-0001"), "lz4@1.11.1")
        self.assertEqual(items.get("meta/zstd@1.6.1"), "zstd@1.6.0")
        self.assertEqual(report.errors, [])

    def test_the_zstd_tag_pattern_ignores_kernel_and_placeholder_tags(self):
        tags = {t["ref"] for t in load_fixture("github/meta_zstd.tags.json")}
        self.assertIn("refs/tags/v1.5.7-kernel", tags)
        self.assertIn("refs/tags/vxyz", tags)
        _, items = review_items(self.sandbox)
        self.assertFalse([i for i in items if i.startswith("meta/zstd")], items)

    def test_the_openssl_formula_is_the_one_freetds_depends_on(self):
        freetds = load_fixture("homebrew/freetds.json")
        freetds["dependencies"] = ["openssl@5", "unixodbc"]
        openssl5 = {**load_fixture("homebrew/openssl@4.json"), "name": "openssl@5", "versions": {"stable": "5.0.0"}}
        overrides = {
            "https://formulae.brew.sh/api/formula/freetds.json": freetds,
            "https://formulae.brew.sh/api/formula/openssl@5.json": openssl5,
        }
        opener = FakeOpener(overrides=overrides)
        _, items = review_items(self.sandbox, opener)
        self.assertEqual(items.get("homebrew:openssl@5@5.0.0"), "openssl@4.1.1")
        self.assertNotIn("https://formulae.brew.sh/api/formula/openssl@4.json", opener.urls())

    def test_a_deprecated_formula_needs_review(self):
        lz4 = {**load_fixture("homebrew/lz4.json"), "deprecated": True, "deprecation_reason": "unmaintained"}
        _, items = review_items(self.sandbox, FakeOpener(overrides={"https://formulae.brew.sh/api/formula/lz4.json": lz4}))
        self.assertEqual(items.get("homebrew:lz4:deprecated"), "lz4@1.11.1")


# ---------------------------------------------------------------------------
# Pin files a configuration names before they exist
# ---------------------------------------------------------------------------


class PinFileFallbackTests(TempCase):
    def setUp(self):
        # The checked-in configuration needs no fallback now that every pin
        # file exists; these tests give one to each Homebrew pin, as a change
        # that names a pin file before adding it would.
        super().setUp()
        config = self.sandbox.config()
        for name, version in HOMEBREW_PINS.items():
            config["pins"][name]["version_if_file_absent"] = version
        self.sandbox.set_config(config)

    def remove_homebrew_pin_files(self):
        for name in HOMEBREW_PINS:
            (self.sandbox.root / f"deploy/{name}-version.txt").unlink()

    def test_without_the_pin_files_their_fallback_versions_are_judged(self):
        _, with_files = review_items(self.sandbox)
        self.remove_homebrew_pin_files()
        report, without_files = review_items(self.sandbox)
        self.assertEqual(without_files, with_files)
        self.assertEqual(report.errors, [])
        self.assertEqual(report.records[0][3], "openssl@4.1.1")
        result = run(self.sandbox, FakeOpener(), ["--offline"])
        self.assertEqual(result.code, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        for name, version in HOMEBREW_PINS.items():
            self.assertIn(f"{name}@{version}  (deploy/upstream-watch.json, while deploy/{name}-version.txt is absent)", result.stdout)

    def test_a_pin_file_overrides_its_fallback_and_the_fallback_is_noted_as_unused(self):
        self.sandbox.write("deploy/lz4-version.txt", "1.11.0\n")
        _, items = review_items(self.sandbox)
        # Homebrew's lz4 is 1.11.1 in the recorded formula.
        self.assertEqual(items.get("homebrew:lz4@1.11.1"), "lz4@1.11.0")
        self.assertEqual(items.get("lz4/lz4@1.11.1"), "lz4@1.11.0")
        result = run(self.sandbox, FakeOpener(), ["--offline"])
        self.assertEqual(result.code, 0, result.stderr)
        self.assertIn("lz4@1.11.0  (deploy/lz4-version.txt)", result.stdout)
        for name in HOMEBREW_PINS:
            self.assertIn(f"note: pins.{name}.version_if_file_absent is unused now that deploy/{name}-version.txt exists", result.stderr)

    def test_a_pin_file_that_exists_but_cannot_be_read_is_not_replaced_by_its_fallback(self):
        self.sandbox.write("deploy/zstd-version.txt", "# no version yet\n")
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("deploy/zstd-version.txt: no version line", result.stderr)
        (self.sandbox.root / "deploy/zstd-version.txt").unlink()
        (self.sandbox.root / "deploy/zstd-version.txt").symlink_to("zstd-version-elsewhere.txt")
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("deploy/zstd-version.txt", result.stderr)

    def test_a_missing_pin_file_without_a_fallback_stops_the_run(self):
        (self.sandbox.root / "deploy/freetds-version.txt").unlink()
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("deploy/freetds-version.txt", result.stderr)

    def test_a_pin_file_with_no_pin_still_stops_the_run_when_the_pins_lack_it(self):
        # The configuration before these pins were added, on a tree that has
        # the pin files: nothing would watch lz4, so the run refuses.
        config = self.sandbox.config()
        del config["pins"]["lz4"]
        for entry in (
            next(s for s in config["github"] if s["repo"] == "lz4/lz4"),
            next(e for e in config["homebrew"] if e.get("formula") == "lz4"),
        ):
            del entry["pin"]
            entry["baseline"] = "1.11.1"
        self.sandbox.set_config(config)
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("deploy/lz4-version.txt is a pin file that no pin", result.stderr)

    def test_a_fallback_must_be_a_version_and_cannot_stand_in_for_a_digest(self):
        for name, value in (("lz4", "latest"), ("mermaid", "10.9.3")):
            config = self.sandbox.config()
            config["pins"][name]["version_if_file_absent"] = value
            self.sandbox.set_config(config)
            result = run(self.sandbox)
            self.assertEqual(result.code, 2, name)
            self.assertIn(f"pins.{name}", result.stderr)
            self.sandbox.write("deploy/upstream-watch.json", (FIXTURES / "config.json").read_text(encoding="utf-8"))


# ---------------------------------------------------------------------------
# CVE records
# ---------------------------------------------------------------------------

SECJSON = "https://api.github.com/repos/openssl/release-metadata/contents/secjson"
BLOBS = "https://api.github.com/repos/openssl/release-metadata/git/blobs/"


def openssl_record(cve, versions, default="unaffected", product="OpenSSL", state="PUBLISHED", **cna):
    return {
        "cveMetadata": {"cveId": cve, "state": state},
        "containers": {"cna": {
            "title": f"test-only record {cve}",
            "affected": [{"vendor": "OpenSSL", "product": product, "defaultStatus": default, "versions": versions}],
            "metrics": [{"format": "other", "other": {"content": {"text": "Low"}}}],
            **cna,
        }},
    }


def affected(start, less_than=None, status="affected", **extra):
    item = {"version": start, "status": status, "versionType": "semver", **extra}
    if less_than is not None:
        item["lessThan"] = less_than
    return item


def with_records(*records, listing=None, names=None):
    """An opener whose OpenSSL record listing holds the recorded records plus
    `records`, each served as a base64 blob the way the API answers, and
    listed under its cveId or the matching entry of `names`."""
    entries = list(openssl_records()["listing"]) if listing is None else listing
    overrides = {}
    for i, record in enumerate(records):
        sha = f"{i + 1:040x}"
        name = names[i] if names else record["cveMetadata"]["cveId"]
        entries.append({"name": name + ".json", "type": "file", "sha": sha})
        overrides[BLOBS + sha] = {"sha": sha, "encoding": "base64", "content": base64.b64encode(json.dumps(record).encode()).decode()}
    overrides[SECJSON] = entries
    return FakeOpener(overrides=overrides)


class CveRecordTests(TempCase):
    def test_every_recorded_openssl_record_is_read_and_none_affects_4_1_1(self):
        report, items = review_items(self.sandbox)
        self.assertEqual(report.records, [("OpenSSL CVE records in openssl/release-metadata", 313, 313, "openssl@4.1.1")])
        self.assertFalse([i for i in items if i.startswith("CVE-")], items)
        self.assertIn("313 published records read, 313 of them outside", run(self.sandbox).summary)

    def test_records_fixed_in_4_1_1_need_review_for_4_1_0(self):
        self.sandbox.write("deploy/openssl-version.txt", "4.1.0\n")
        report, items = review_items(self.sandbox)
        # CVE-2026-95692: affected from 4.1.0 to before 4.1.1.
        self.assertEqual(items.get("CVE-2026-95692"), "openssl@4.1.0")
        finding = next(f for f in report.findings if f.id == "CVE-2026-95692")
        self.assertEqual(finding.severity, "low")
        self.assertEqual(finding.url, "https://github.com/openssl/release-metadata/blob/HEAD/secjson/CVE-2026-95692.json")
        self.assertIn("AES-GCM-SIV", finding.title)
        self.assertGreater(report.records[0][1], report.records[0][2])

    def test_a_low_severity_record_published_before_its_release_needs_review(self):
        # The OpenSSL security policy fixes a Low issue in public and records
        # it before the release that carries the fix.
        record = openssl_record("CVE-2026-99001", [affected("4.1.0", "4.1.2"), affected("4.0.0", "4.0.5")])
        _, items = review_items(self.sandbox, with_records(record))
        self.assertEqual(items.get("CVE-2026-99001"), "openssl@4.1.1")

    def test_a_record_that_cannot_be_read_needs_review(self):
        records = [
            openssl_record("CVE-2026-99002", [{"version": "4.1.0", "status": "affected", "changes": [{"at": "4.1.2", "status": "unaffected"}], "lessThan": "4.2.0"}]),
            openssl_record("CVE-2026-99003", [affected("4.x", "4.1.2")]),
            openssl_record("CVE-2026-99004", [affected("4.0.0", "4.0.5")], product="libcrypto"),
            openssl_record("CVE-2026-99005", [affected("4.0.0", "4.0.5", status="fixed")]),
            openssl_record("CVE-2026-99006", [affected("3.0.0", "3.0.9")], default="unknown"),
        ]
        report, items = review_items(self.sandbox, with_records(*records))
        for record in records:
            cve = record["cveMetadata"]["cveId"]
            self.assertEqual(items.get(cve), "openssl@4.1.1", cve)
            self.assertIn("cannot be read", next(f.why for f in report.findings if f.id == cve))

    def test_rejected_records_and_other_files_are_skipped(self):
        listing = [{"name": "statements.json", "type": "file", "sha": "f" * 40}, {"name": "README.md", "type": "file", "sha": "e" * 40}]
        record = openssl_record("CVE-2026-99007", [affected("4.1.0", "4.1.2")], state="REJECTED")
        accepted = openssl_record("CVE-2026-99008", [affected("3.0.0", "3.0.9")])
        report, items = review_items(self.sandbox, with_records(record, accepted, listing=listing))
        self.assertNotIn("CVE-2026-99007", items)
        self.assertEqual(report.records[0][1:3], (1, 1))
        self.assertEqual(report.errors, [])

    def test_a_listing_with_entries_that_are_not_records_is_an_error(self):
        # A record moved into a subdirectory, or renamed, would otherwise
        # never be read while the run still passed.
        for entry in (
            {"name": "2027", "type": "dir", "sha": "d" * 40},
            {"name": "CVE-2027-0001", "type": "symlink", "sha": "d" * 40},
            {"name": "CVE-2027-0001-v2.json", "type": "file", "sha": "d" * 40},
            {"type": "file", "sha": "d" * 40},
        ):
            with self.subTest(entry=entry):
                listing = list(openssl_records()["listing"]) + [entry]
                opener = FakeOpener(overrides={SECJSON: listing})
                report, _ = review_items(self.sandbox, opener)
                self.assertTrue(any("CVE records" in e for e in report.errors), report.errors)
                self.assertFalse([u for u in opener.urls() if u.startswith(BLOBS)])

    def test_a_record_of_an_unexpected_shape_is_an_error(self):
        listed = openssl_record("CVE-2026-99011", [affected("3.0.0", "3.0.9")])
        listed["cveMetadata"] = [listed["cveMetadata"]]
        metric = openssl_record("CVE-2026-99012", [affected("4.1.0", "4.1.2")])
        metric["containers"]["cna"]["metrics"] = 7
        descriptions = openssl_record("CVE-2026-99013", [affected("4.1.0", "4.1.2")])
        del descriptions["containers"]["cna"]["title"]
        descriptions["containers"]["cna"]["descriptions"] = 7
        for record, name in ((listed, "CVE-2026-99011"), (metric, "CVE-2026-99012"), (descriptions, "CVE-2026-99013")):
            with self.subTest(record=name):
                result = run(self.sandbox, with_records(record, names=[name]))
                self.assertEqual(result.code, 2, result.stderr)
                self.assertIn("Could not check", result.summary)
                self.assertIn(f"{name}.json", result.summary)
                # The other sources are still reported.
                self.assertIn("GHSA-vw5f-647m-rgx5", result.summary)

    def test_a_severity_of_an_unexpected_shape_is_left_out(self):
        record = openssl_record("CVE-2026-99014", [affected("4.1.0", "4.1.2")])
        record["containers"]["cna"]["metrics"] = [{"format": "other", "other": "Low"}, {"other": {"content": ["High"]}}, "Medium"]
        report, items = review_items(self.sandbox, with_records(record))
        self.assertEqual(items.get("CVE-2026-99014"), "openssl@4.1.1")
        self.assertIsNone(next(f.severity for f in report.findings if f.id == "CVE-2026-99014"))
        self.assertEqual(report.errors, [])

    def test_a_listing_that_may_be_cut_short_is_an_error(self):
        listing = [{"name": f"CVE-2026-{n:05d}.json", "type": "file", "sha": f"{n:040x}"} for n in range(1000)]
        report, _ = review_items(self.sandbox, FakeOpener(overrides={SECJSON: listing}))
        self.assertTrue(any("CVE records" in e and "cut short" in e for e in report.errors), report.errors)

    def test_a_listing_without_records_is_an_error(self):
        report, _ = review_items(self.sandbox, FakeOpener(overrides={SECJSON: []}))
        self.assertTrue(any("CVE records" in e and "no published CVE record" in e for e in report.errors), report.errors)

    def test_a_blob_that_is_not_json_is_an_error(self):
        opener = with_records(openssl_record("CVE-2026-99009", [affected("3.0.0", "3.0.9")]))
        opener.overrides[BLOBS + f"{1:040x}"] = {"encoding": "base64", "content": base64.b64encode(b"<html>").decode()}
        report, _ = review_items(self.sandbox, opener)
        self.assertTrue(any("CVE-2026-99009.json" in e for e in report.errors), report.errors)

    def test_versions_named_in_openssl_records(self):
        v = watch.parse_version("4.1.1")
        cases = [
            ([affected("4.1.0", "4.1.1")], False),
            ([affected("4.1.0", "4.1.2")], True),
            ([affected("0", "4.1.2")], True),
            ([{"version": "3.0.0", "lessThanOrEqual": "4.1.1", "status": "affected", "versionType": "semver"}], True),
            ([{"version": "3.0.0", "lessThanOrEqual": "4.1.0", "status": "affected", "versionType": "semver"}], False),
            ([{"version": "4.0.0", "lessThan": "*", "status": "affected", "versionType": "semver"}], True),
            ([{"version": "4.1.1", "status": "affected"}], True),
            # Lettered releases sort after their numbers, before higher ones.
            ([affected("1.0.2", "1.0.2zg"), affected("1.1.1", "1.1.1zb")], False),
            ([affected("1.1.1a", "1.1.1h")], False),
            ([{"version": "1.1.1h", "status": "affected"}], False),
            # The FIPS Object Module's own numbering, CVE-2007-5502.
            ([affected("fips-1.1.1", "fips-1.1.2")], False),
            ([{"version": "fips-1.1.1", "status": "affected"}], False),
            ([affected("fips-1.1.1", "4.2.0")], None),
            # Any other prefix is not known to be a separate numbering.
            ([affected("openssl-4.1.0", "openssl-4.1.2")], None),
            ([{"version": "openssl-4.1.1", "status": "affected"}], None),
            # A range of unknown status that covers the version is not
            # settled by defaultStatus.
            ([affected("4.1.0", "4.1.2", status="unknown")], None),
            # An unaffected range covering the version decides it.
            ([affected("4.0.0", "4.2.0", status="unaffected")], False),
        ]
        for versions, expected in cases:
            with self.subTest(versions=versions):
                self.assertIs(watch.record_affects(openssl_record("CVE-2026-1", versions), ["OpenSSL"], v), expected)
        self.assertIs(watch.record_affects(openssl_record("CVE-2026-1", [], default="affected"), ["OpenSSL"], v), True)
        self.assertIsNone(watch.record_affects(openssl_record("CVE-2026-1", [], default="unknown"), ["OpenSSL"], v))
        self.assertIsNone(watch.record_affects({"containers": {}}, ["OpenSSL"], v))
        # The records of December 2026 call the product "OpenSSL Library".
        renamed = openssl_record("CVE-2026-1", [affected("4.1.0", "4.1.2")], product="OpenSSL Library")
        names = json.loads((REPO_ROOT / "deploy/upstream-watch.json").read_text(encoding="utf-8"))
        names = next(s["cve_records"]["products"] for s in names["github"] if "cve_records" in s)
        self.assertIs(watch.record_affects(renamed, names, v), True)
        self.assertIs(watch.record_affects(renamed, names, watch.parse_version("4.1.2")), False)
        self.assertIsNone(watch.record_affects(renamed, ["OpenSSL"], v))

    def test_a_record_without_a_title_is_named_by_its_issue_summary(self):
        record = openssl_record("CVE-2026-99010", [affected("4.1.0", "4.1.2")])
        del record["containers"]["cna"]["title"]
        record["containers"]["cna"]["descriptions"] = [{"lang": "en", "value": "Issue summary: test-only first line.\nMore text."}]
        report, _ = review_items(self.sandbox, with_records(record))
        self.assertEqual(next(f.title for f in report.findings if f.id == "CVE-2026-99010"), "test-only first line.")

    def test_cve_records_cannot_be_judged_against_a_fork(self):
        self.sandbox.use_forked_ssh_stack()
        config = self.sandbox.config()
        source = next(s for s in config["github"] if s["repo"] == "apple/swift-nio-ssh")
        source["cve_records"] = {"repo": "openssl/release-metadata", "path": "secjson", "products": ["OpenSSL"]}
        self.sandbox.set_config(config)
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("cve_records", result.stderr)

    def test_a_cve_records_path_outside_a_plain_directory_name_is_refused(self):
        for path in ("../secret", "secjson?ref=x", "/abs"):
            with self.subTest(path=path):
                config = self.sandbox.config()
                next(s for s in config["github"] if s["repo"] == "openssl/openssl")["cve_records"]["path"] = path
                self.sandbox.set_config(config)
                result = run(self.sandbox)
                self.assertEqual(result.code, 2)
                self.assertEqual(result.opener.requests, [])


# ---------------------------------------------------------------------------
# Acknowledgments
# ---------------------------------------------------------------------------


class AcknowledgmentTests(TempCase):
    def test_an_expired_acknowledgment_no_longer_hides_the_item(self):
        self.sandbox.set_acknowledged([ack("GHSA-vw5f-647m-rgx5", "freetds@1.6.6", expires="2026-12-19")])
        result = run(self.sandbox)
        self.assertIn("GHSA-vw5f-647m-rgx5", review_items(self.sandbox)[1])
        self.assertIn("expired on 2026-12-19", result.summary)

    def test_an_acknowledgment_valid_through_today_still_applies(self):
        self.sandbox.set_acknowledged([ack("GHSA-vw5f-647m-rgx5", "freetds@1.6.6", expires="2026-12-20")])
        self.assertNotIn("GHSA-vw5f-647m-rgx5", review_items(self.sandbox)[1])

    def test_an_alias_acknowledges_the_item(self):
        self.sandbox.set_acknowledged([ack("CVE-2025-54881", "mermaid@10.9.3")])
        self.assertNotIn("GHSA-7rqq-prvp-x9jh", review_items(self.sandbox)[1])

    def test_a_stale_acknowledgment_is_reported(self):
        self.sandbox.set_acknowledged([ack("GHSA-0000-0000-0000", "freetds@1.6.6")])
        result = run(self.sandbox)
        self.assertIn("Stale acknowledgments", result.summary)
        self.assertIn("GHSA-0000-0000-0000", result.summary)

    def test_an_acknowledgment_of_an_item_now_outside_the_range_is_stale(self):
        self.sandbox.set_acknowledged([ack("GHSA-rw5q-p75w-q253", "sparkle-project/Sparkle@2.11.0")])
        self.assertIn("GHSA-rw5q-p75w-q253", run(self.sandbox).summary.split("Stale acknowledgments", 1)[-1])

    def test_malformed_acknowledgments_stop_the_run(self):
        bad = [
            [{"id": "GHSA-1", "pin": "x@1"}],
            [{"id": "GHSA-1", "pin": "x@1", "reason": " "}],
            [ack("GHSA-1", "x@1", expires="soon")],
            [ack("GHSA-1", "x@1", until="2027-01-01")],
            [ack("GHSA-1", "x@1"), ack("GHSA-1", "x@1")],
        ]
        for entries in bad:
            with self.subTest(entries=entries):
                self.sandbox.set_acknowledged(entries)
                result = run(self.sandbox)
                self.assertEqual(result.code, 2)
                self.assertIn("upstream-watch-acknowledged.json", result.stderr)
                self.assertEqual(result.opener.requests, [])


# ---------------------------------------------------------------------------
# Reviewed records in the global GitHub Advisory Database
# ---------------------------------------------------------------------------


class ReviewedRecordTests(TempCase):
    """The global GitHub Advisory Database is read for an advisory whose own
    fields cannot decide, and judged by the same rules."""

    ADVISORIES = "https://api.github.com/repos/mermaid-js/mermaid/security-advisories?per_page=100"
    RECORD = "https://api.github.com/advisories/GHSA-test-reviewed"

    def setUp(self):
        super().setUp()
        self.sandbox.set_mermaid("11.17.2")

    def judge(self, record=None, record_answer=None, range_text="All", patched=""):
        """The finding for one made-up Mermaid advisory, the opener, and the
        report. `record` is the reviewed record's vulnerabilities; without it
        the database answers 404."""
        advisory = {"ghsa_id": "GHSA-test-reviewed", "summary": "test-only", "vulnerabilities": [
            {"package": {"ecosystem": "npm", "name": "mermaid"}, "vulnerable_version_range": range_text, "patched_versions": patched},
        ]}
        overrides = {self.ADVISORIES: [advisory]}
        if record_answer is not None:
            overrides[self.RECORD] = record_answer
        elif record is not None:
            overrides[self.RECORD] = {"ghsa_id": "GHSA-test-reviewed", "type": "reviewed", "withdrawn_at": None, "vulnerabilities": record}
        opener = FakeOpener(overrides=overrides, osv_results=[MERMAID_11_17_2_OSV])
        report, _ = review_items(self.sandbox, opener)
        finding = next(f for f in report.findings if f.id == "GHSA-test-reviewed")
        return finding, opener, report

    @staticmethod
    def entry(range_text, first_patched, name="mermaid"):
        return {"package": {"ecosystem": "npm", "name": name}, "vulnerable_version_range": range_text, "first_patched_version": first_patched}

    def test_a_reviewed_record_with_a_fix_the_pin_descends_from_clears_it(self):
        finding, opener, report = self.judge([self.entry(">= 8.0.0, < 9.1.2", "9.1.2")])
        self.assertEqual(finding.status, watch.NOT_AFFECTED)
        self.assertIn("of the reviewed record in the GitHub Advisory Database", finding.why)
        self.assertIn("the advisory itself states All", finding.why)
        self.assertIn(self.RECORD, opener.urls())
        self.assertIn("https://api.github.com/repos/mermaid-js/mermaid/compare/9.1.2...mermaid@11.17.2?per_page=1", opener.urls())
        self.assertEqual(report.errors, [])
        self.assertEqual(opener.unexpected, [])

    def test_a_package_name_is_compared_without_case_or_spaces(self):
        finding, _, _ = self.judge([self.entry("< 9.1.2", "9.1.2", name=" Mermaid")])
        self.assertEqual(finding.status, watch.NOT_AFFECTED)

    def test_without_a_record_the_advisory_needs_review(self):
        finding, opener, report = self.judge()
        self.assertEqual(finding.status, watch.REVIEW)
        self.assertIn("the GitHub Advisory Database has no record of it", finding.why)
        self.assertIn(self.RECORD, opener.urls())
        self.assertEqual(report.errors, [])

    def test_an_unreviewed_or_withdrawn_record_is_not_read(self):
        record = {"ghsa_id": "GHSA-test-reviewed", "vulnerabilities": [self.entry("< 9.1.2", "9.1.2")]}
        for extra in ({"type": "unreviewed", "withdrawn_at": None}, {"type": "malware", "withdrawn_at": None},
                      {"type": "reviewed", "withdrawn_at": "2026-12-01T00:00:00Z"}):
            with self.subTest(**extra):
                finding, _, report = self.judge(record_answer={**record, **extra})
                self.assertEqual(finding.status, watch.REVIEW)
                self.assertIn("has no reviewed record of it", finding.why)
                self.assertEqual(report.errors, [])

    def test_a_record_that_cannot_decide_either_leaves_the_advisory_needing_review(self):
        cases = [
            # No fix named.
            [self.entry(">= 8.0.0, < 9.1.2", None)],
            # A range the parser cannot read.
            [self.entry("8+", "9.1.2")],
            # An upper bound alone: 10.9.8 is on the 10.x branch, which
            # mermaid@11.17.2 does not descend from.
            [self.entry("< 10.9.8", "10.9.8")],
            # A fix with no tag.
            [self.entry("< 9.1.99", "9.1.99")],
        ]
        for record in cases:
            with self.subTest(record=record):
                finding, opener, report = self.judge(record)
                self.assertEqual(finding.status, watch.REVIEW)
                self.assertIn("does not decide it either", finding.why)
                self.assertEqual(report.errors, [])
                self.assertEqual(opener.unexpected, [])

    def test_a_record_that_places_the_pin_inside_its_range_needs_review(self):
        finding, _, _ = self.judge([self.entry(">= 8.0.0, < 11.17.3", "11.17.3")])
        self.assertEqual(finding.status, watch.REVIEW)
        self.assertIn("places 11.17.2 inside", finding.why)

    def test_a_record_for_another_package_is_not_read(self):
        finding, _, _ = self.judge([self.entry("< 9.1.2", "9.1.2", name="@mermaid-js/tiny")])
        self.assertEqual(finding.status, watch.REVIEW)
        self.assertIn("names none of its packages", finding.why)

    def test_a_record_for_another_advisory_is_an_error(self):
        answer = {"ghsa_id": "GHSA-test-other", "type": "reviewed", "vulnerabilities": [self.entry("< 9.1.2", "9.1.2")]}
        finding, _, report = self.judge(record_answer=answer)
        self.assertEqual(finding.status, watch.REVIEW)
        self.assertEqual(len(report.errors), 1)
        self.assertIn("another record", report.errors[0])

    def test_a_failed_lookup_is_reported_and_the_other_advisories_are_still_judged(self):
        def refuse(request):
            raise http_error(request.full_url, 403, b'{"message": "rate limited"}')
        advisory = {"ghsa_id": "GHSA-test-reviewed", "summary": "test-only", "vulnerabilities": [
            {"package": {"ecosystem": "npm", "name": "mermaid"}, "vulnerable_version_range": "All", "patched_versions": ""},
        ]}
        advisories = [advisory] + load_fixture("github/mermaid-js_mermaid.advisories.json")
        opener = FakeOpener(overrides={self.ADVISORIES: advisories, self.RECORD: refuse}, osv_results=[MERMAID_11_17_2_OSV])
        report, items = review_items(self.sandbox, opener)
        self.assertEqual(items.get("GHSA-test-reviewed"), "mermaid@11.17.2")
        self.assertEqual(len(report.errors), 1)
        self.assertIn("GHSA-test-reviewed", report.errors[0])
        self.assertIn("HTTP 403", report.errors[0])
        self.assertNotIn(GH_TOKEN, report.errors[0])
        self.assertEqual(report.unread_records, [])
        self.assertEqual(
            {f.id for f in report.findings if f.status == watch.NOT_AFFECTED and f.pin == "mermaid@11.17.2"},
            MERMAID_10_9_3_OSV | MERMAID_REVIEWED_RECORDS | {
                "GHSA-3rrr-jr9j-h3q3", "GHSA-rhh3-jpg6-66xh", "GHSA-8gwm-58g9-j8pw", "GHSA-m4gq-x24j-jpmf",
            },
        )

    def refused_run(self, message, acknowledged):
        """A run in which GitHub refuses the token the reviewed record of
        every FreeTDS and Sparkle advisory with a 403 and `message`."""
        def refuse(request):
            raise http_error(request.full_url, 403, json.dumps({"message": message}).encode())
        pending = {i: p for i, p in DAY_ONE_REVIEW.items() if not p.startswith("mermaid@")}
        self.sandbox.set_acknowledged([ack(i, p) for i, p in pending.items()] if acknowledged else [])
        overrides = {f"https://api.github.com/advisories/{gid}": refuse for gid in pending}
        return pending, run(self.sandbox, FakeOpener(overrides=overrides, osv_results=[MERMAID_11_17_2_OSV]))

    def test_a_record_the_token_may_not_read_is_a_note(self):
        pending, result = self.refused_run("Resource not accessible by integration", acknowledged=True)
        self.assertEqual(result.code, 0, result.summary)
        self.assertNotIn("Could not check", result.summary)
        self.assertIn("### Reviewed records not read", result.summary)
        for gid in pending:
            self.assertIn(gid, result.summary.split("### Reviewed records not read")[1].split("###")[0])

    def test_a_record_the_token_may_not_read_does_not_clear_the_advisory(self):
        pending, result = self.refused_run("Resource not accessible by integration", acknowledged=False)
        self.assertEqual(result.code, 1, result.summary)
        self.assertIn(f"{len(pending)} items need review", result.summary)

    def test_a_rate_limit_on_a_record_is_an_error(self):
        _, result = self.refused_run("API rate limit exceeded for installation ID 1.", acknowledged=True)
        self.assertEqual(result.code, 2)
        self.assertIn("rate limit exceeded", result.summary)
        self.assertNotIn("### Reviewed records not read", result.summary)

    def test_a_repository_the_token_may_not_read_is_an_error(self):
        def refuse(request):
            raise http_error(request.full_url, 403, b'{"message": "Resource not accessible by integration"}')
        report, _ = review_items(self.sandbox, FakeOpener(overrides={self.ADVISORIES: refuse}, osv_results=[MERMAID_11_17_2_OSV]))
        self.assertEqual(report.errors, ["mermaid-js/mermaid advisories: HTTP 403: Resource not accessible by integration"])

    def test_only_advisories_that_cannot_be_decided_are_looked_up(self):
        opener = FakeOpener(osv_results=[MERMAID_11_17_2_OSV])
        review_items(self.sandbox, opener)
        looked_up = sorted(u.rsplit("/", 1)[1] for u in opener.urls() if u.startswith("https://api.github.com/advisories/"))
        # Not the Apple advisory, which the recorded compare of its fix tag
        # with the pin decides, nor any other advisory the repository decides.
        self.assertEqual(looked_up, sorted([
            "GHSA-x3vm-38hw-55wf", "GHSA-p3rp-vmj9-gv6v",
            "GHSA-gcjm-h3jh-p2vc", "GHSA-3x7w-j75x-ppq5", "GHSA-4v99-qgq9-6pxp", "GHSA-gmj2-gq3j-vqmj",
            "GHSA-vw5f-647m-rgx5", "GHSA-xf33-qhj9-w2pc", "GHSA-ggxg-8qfh-jq86", "GHSA-p7hq-f8v8-57jp",
        ]))
        self.assertEqual(opener.unexpected, [])


# ---------------------------------------------------------------------------
# Every package of Package.resolved
# ---------------------------------------------------------------------------


class PackageTests(TempCase):
    """Packages the configuration does not name are read from the project
    their address or deploy/upstreams.json gives."""

    def pin(self, identity, location, **state):
        resolved = json.loads((self.sandbox.root / "Package.resolved").read_text(encoding="utf-8"))
        resolved["pins"] = [p for p in resolved["pins"] if p["identity"] != identity]
        resolved["pins"].append({"identity": identity, "kind": "remoteSourceControl", "location": location, "state": state})
        self.sandbox.write("Package.resolved", json.dumps(resolved, indent=2))

    @staticmethod
    def url(repo):
        return f"https://api.github.com/repos/{repo}/security-advisories?per_page=100"

    def test_the_recorded_advisories_of_every_package_are_judged(self):
        opener = FakeOpener(packages=load_fixture("github/packages.json"))
        report, items = review_items(self.sandbox, opener)
        self.assertEqual((report.errors, opener.unexpected), ([], []))
        self.assertEqual({i: p for i, p in items.items() if i not in DAY_ONE_REVIEW}, {
            "GHSA-8q93-f6xh-4f6f": "apple/swift-crypto@3.15.1",
            "GHSA-jwv7-rv4f-rff2": "apple/swift-crypto@3.15.1",
            "GHSA-rch3-xxjq-365j": "apple/swift-crypto@3.15.1",
            # "4.0.0 - 4.3.0", and the reviewed record names another package.
            "GHSA-9m44-rr2w-ppp7": "apple/swift-crypto@3.15.1",
            "GHSA-f9ww-2gg7-g965": "apple/swift-nio@2.101.3",
            "GHSA-jxv2-8c92-h44j": "apple/swift-nio@2.101.3",
            # "2.0.0<=2.4.0", with no reviewed record.
            "GHSA-9556-94c5-c3j8": "apple/swift-nio-ssl@2.37.2",
        })

    def test_every_pinned_package_is_asked_about_once(self):
        opener = FakeOpener()
        review_items(self.sandbox, opener)
        asked = [u for u in opener.urls() if u.endswith("/security-advisories?per_page=100")]
        self.assertEqual(len(asked), len(set(asked)))
        pinned = json.loads((FIXTURES / "Package.resolved").read_text(encoding="utf-8"))["pins"]
        self.assertLessEqual({self.url(p["location"][len("https://github.com/"):-len(".git")]) for p in pinned}, set(asked))

    def test_a_package_added_to_the_resolved_file_is_checked(self):
        self.pin("added", "https://github.com/example/added.git", revision="a" * 40, version="1.2.3")
        advisory = {"ghsa_id": "GHSA-test-added", "summary": "test-only", "vulnerabilities": [
            {"package": {"ecosystem": "swift", "name": "added"}, "vulnerable_version_range": "< 1.3.0", "patched_versions": "1.3.0"},
        ]}
        query = {"package": {"ecosystem": "SwiftURL", "name": "github.com/example/added"}, "version": "1.2.3"}
        _, items = review_items(self.sandbox, FakeOpener(overrides={self.url("example/added"): [advisory]}, osv_results=[(query, {})]))
        self.assertEqual(items.get("GHSA-test-added"), "example/added@1.2.3")

    def test_a_fork_is_read_from_its_original_project(self):
        self.pin("swift-crypto", "https://github.com/example/swift-crypto.git", revision="b" * 40)
        self.sandbox.write("deploy/upstreams.json", json.dumps({"swift_packages": [
            {"identity": "swift-crypto", "upstream": "https://github.com/apple/swift-crypto"},
        ]}))
        opener = FakeOpener(packages=["apple/swift-crypto"])
        _, items = review_items(self.sandbox, opener)
        self.assertEqual(items.get("GHSA-8q93-f6xh-4f6f"), f"example/swift-crypto@{'b' * 12}")
        self.assertNotIn(self.url("example/swift-crypto"), opener.urls())

    def test_a_package_outside_github_is_an_error(self):
        self.pin("elsewhere", "https://example.com/elsewhere.git", revision="c" * 40, version="1.0.0")
        query = {"package": {"ecosystem": "SwiftURL", "name": "example.com/elsewhere"}, "version": "1.0.0"}
        report, _ = review_items(self.sandbox, FakeOpener(osv_results=[(query, {})]))
        self.assertEqual(report.errors, ["example.com/elsewhere@1.0.0: its project is not on GitHub, so its advisories cannot be read"])

    def test_a_failed_listing_is_an_error(self):
        def fail(request):
            raise http_error(request.full_url, 403)
        tags = "https://api.github.com/repos/apple/swift-nio/git/matching-refs/tags"
        opener = FakeOpener(overrides={self.url("groue/GRDB.swift"): fail, tags: fail}, packages=["apple/swift-nio"])
        report, _ = review_items(self.sandbox, opener)
        self.assertEqual(report.errors, [
            "groue/GRDB.swift advisories: HTTP 403: rate limited",
            "apple/swift-nio tags: HTTP 403: rate limited",
        ])

    def test_an_advisory_that_is_not_published_is_left_out(self):
        recorded = load_fixture("github/packages.json")["apple/swift-crypto"]["advisories"]
        drafts = [{**advisory, "state": "draft"} for advisory in recorded]
        result = run(self.sandbox, FakeOpener(overrides={self.url("apple/swift-crypto"): drafts}))
        self.assertNotIn("swift-crypto/security", result.summary)
        self.assertNotIn("GHSA-8q93-f6xh-4f6f", result.stdout)

    def test_an_unreadable_list_of_original_projects_stops_the_run(self):
        for text in ("{", "{}", '{"swift_packages": [{"identity": "x"}]}'):
            with self.subTest(text=text):
                self.sandbox.write("deploy/upstreams.json", text)
                result = run(self.sandbox)
                self.assertEqual(result.code, 2)
                self.assertIn("deploy/upstreams.json", result.stderr)
                self.assertEqual(result.opener.requests, [])


# ---------------------------------------------------------------------------
# Failing closed
# ---------------------------------------------------------------------------


class FailureTests(TempCase):
    def test_a_failed_fetch_is_not_a_clean_run(self):
        self.sandbox.set_acknowledged([ack(i, p) for i, p in DAY_ONE_REVIEW.items()])
        url = "https://api.github.com/repos/FreeTDS/freetds/security-advisories?per_page=100"

        def fail(request):
            raise http_error(request.full_url, 403)

        result = run(self.sandbox, FakeOpener(overrides={url: fail}))
        self.assertEqual(result.code, 2)
        self.assertIn("::error title=Upstream watch incomplete::", result.stdout)
        self.assertNotIn("::error title=Upstream items need review::", result.stdout)
        self.assertIn("Could not check", result.summary)
        self.assertIn("FreeTDS/freetds", result.summary)
        self.assertIn("HTTP 403", result.summary)
        # Stale acknowledgments are not judged on incomplete data.
        self.assertNotIn("Stale acknowledgments", result.summary)

    def test_a_comparison_that_cannot_be_read_is_reported_and_its_item_needs_review(self):
        url = "https://api.github.com/repos/sparkle-project/Sparkle/compare/2.9.2...2.11.0?per_page=1"
        for answer in (lambda request: (_ for _ in ()).throw(http_error(request.full_url, 403)), {"status": "unexpected"}, {"status": ["ahead"]}, ["ahead"]):
            with self.subTest(answer=answer):
                report, items = review_items(self.sandbox, FakeOpener(overrides={url: answer}))
                self.assertEqual(items.get("GHSA-hg88-v3cw-3qrh"), "sparkle-project/Sparkle@2.11.0")
                self.assertEqual(items.get("GHSA-g3hp-f6mg-559v"), "sparkle-project/Sparkle@2.11.0")
                self.assertTrue(any("sparkle-project/Sparkle" in e and "2.9.2...2.11.0" in e for e in report.errors), report.errors)

    def test_a_tag_listing_that_fails_is_reported_once(self):
        url = "https://api.github.com/repos/sparkle-project/Sparkle/git/matching-refs/tags"

        def fail(request):
            raise http_error(request.full_url, 403)

        report, items = review_items(self.sandbox, FakeOpener(overrides={url: fail}))
        self.assertEqual([e for e in report.errors if "Sparkle" in e], ["sparkle-project/Sparkle tags: HTTP 403: rate limited"])
        # Without tags no fix in another series can be shown to be included.
        self.assertEqual(items.get("GHSA-hg88-v3cw-3qrh"), "sparkle-project/Sparkle@2.11.0")
        self.assertNotIn("GHSA-rw5q-p75w-q253", items)

    def test_server_errors_are_retried(self):
        url = "https://formulae.brew.sh/api/formula/zstd.json"
        calls = []

        def flaky(request):
            calls.append(1)
            if len(calls) < 3:
                raise http_error(request.full_url, 502)
            return load_fixture("homebrew/zstd.json")

        report, _ = review_items(self.sandbox, FakeOpener(overrides={url: flaky}))
        self.assertEqual(len(calls), 3)
        self.assertEqual(report.errors, [])

    def test_a_response_that_is_not_json_is_an_error(self):
        url = "https://formulae.brew.sh/api/formula/lz4.json"
        report, _ = review_items(self.sandbox, FakeOpener(overrides={url: lambda _: b"<html>maintenance</html>"}))
        self.assertTrue(any("lz4" in e and "not JSON" in e for e in report.errors), report.errors)

    def test_a_tag_pattern_matching_nothing_is_an_error(self):
        url = "https://api.github.com/repos/asg017/sqlite-vec/git/matching-refs/tags/v"
        report, _ = review_items(self.sandbox, FakeOpener(overrides={url: [{"ref": "refs/tags/v0.2.0-alpha.1"}]}))
        self.assertTrue(any("asg017/sqlite-vec" in e and "no tag" in e for e in report.errors), report.errors)

    def test_the_mermaid_file_must_match_its_recorded_digest(self):
        self.sandbox.set_mermaid("10.9.3", digest="0" * 64)
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("mermaid.min.js", result.stderr)
        self.assertIn(MERMAID_RECORD, result.stderr)

    def test_the_mermaid_record_needs_exactly_one_version_and_one_digest(self):
        digest = hashlib.sha256(MERMAID_STAND_IN).hexdigest()
        for text, message in (
            ("version 10.9.3\n", "one `sha256 <value>` line, found 0"),
            (f"version 10.9.3\nsha256 {digest}\nsha256 {digest}\n", "one `sha256 <value>` line, found 2"),
            (f"version 10.9.3\nversion 10.9.8\nsha256 {digest}\n", "one `version <value>` line, found 2"),
            (f"# version 10.9.8\nsha256 {digest}\n", "one `version <value>` line, found 0"),
            (f"version 10.x\nsha256 {digest}\n", "'10.x' is not a version"),
            (f"version 10.9.3\nsha256 {'0' * 63}\n", "is not a sha256 of"),
        ):
            with self.subTest(record=text):
                self.sandbox.write(MERMAID_RECORD, text)
                result = run(self.sandbox)
                self.assertEqual(result.code, 2)
                self.assertIn(MERMAID_RECORD, result.stderr)
                self.assertIn(message, result.stderr)

    def test_a_second_mermaid_version_file_under_deploy_stops_the_run(self):
        # The version and digest are kept once, beside the vendored file.
        self.sandbox.write("deploy/mermaid-version.txt", f"10.9.3 {hashlib.sha256(MERMAID_STAND_IN).hexdigest()}\n")
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("deploy/mermaid-version.txt is a pin file that no pin", result.stderr)

    def test_a_pin_file_no_pin_reads_stops_the_run(self):
        self.sandbox.write("deploy/libssh2-version.txt", "1.11.1\n")
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("deploy/libssh2-version.txt", result.stderr)

    def test_an_unreadable_version_file_stops_the_run(self):
        self.sandbox.write("deploy/freetds-version.txt", "# nothing here\n")
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("deploy/freetds-version.txt", result.stderr)

    def test_a_github_source_whose_pin_is_a_fork_needs_a_baseline(self):
        self.sandbox.use_forked_ssh_stack()
        config = self.sandbox.config()
        del next(s for s in config["github"] if s["repo"] == "orlandos-nl/Citadel")["baseline"]
        self.sandbox.set_config(config)
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("orlandos-nl/Citadel", result.stderr)
        self.assertIn("baseline", result.stderr)

    def test_unknown_config_keys_stop_the_run(self):
        config = self.sandbox.config()
        config["github"][0]["tag_patern"] = "^x$"
        self.sandbox.set_config(config)
        result = run(self.sandbox)
        self.assertEqual(result.code, 2)
        self.assertIn("tag_patern", result.stderr)

    def test_withdrawn_advisories_are_skipped(self):
        advisories = load_fixture("github/apple_swift-nio-ssh.advisories.json")
        advisories[0]["withdrawn_at"] = "2026-12-01T00:00:00Z"
        url = "https://api.github.com/repos/apple/swift-nio-ssh/security-advisories?per_page=100"
        report, _ = review_items(self.sandbox, FakeOpener(overrides={url: advisories}))
        self.assertNotIn("GHSA-998x-vgvp-xwpc", {f.id for f in report.findings})


# ---------------------------------------------------------------------------
# Paging
# ---------------------------------------------------------------------------


class PagingTests(TempCase):
    def test_github_link_pages_are_followed(self):
        first = "https://api.github.com/repos/apple/swift-nio-ssh/security-advisories?per_page=100"
        second = "https://api.github.com/repositories/1/security-advisories?per_page=100&after=abc"
        # A different advisory: without its own ids it would merge into the first.
        page_two = [{**load_fixture("github/apple_swift-nio-ssh.advisories.json")[0], "ghsa_id": "GHSA-test-page-two0", "cve_id": None}]
        opener = FakeOpener()
        original = opener.__call__

        def call(request, timeout=None):
            if request.full_url == first:
                opener.requests.append(request)
                return FakeResponse(load_fixture("github/apple_swift-nio-ssh.advisories.json"), {"Link": f'<{second}>; rel="next"'})
            if request.full_url == second:
                opener.requests.append(request)
                return FakeResponse(page_two)
            return original(request, timeout)

        report, _ = review_items(self.sandbox, call)
        self.assertIn("GHSA-test-page-two0", {f.id for f in report.findings})

    def test_a_link_to_another_host_is_not_followed(self):
        first = "https://api.github.com/repos/apple/swift-nio-ssh/security-advisories?per_page=100"
        opener = FakeOpener()
        original = opener.__call__

        def call(request, timeout=None):
            if request.full_url == first:
                opener.requests.append(request)
                return FakeResponse([], {"Link": '<https://evil.example/next>; rel="next"'})
            return original(request, timeout)

        report, _ = review_items(self.sandbox, call)
        self.assertNotIn("https://evil.example/next", opener.urls())
        self.assertTrue(any("apple/swift-nio-ssh" in e for e in report.errors), report.errors)

    def test_osv_page_tokens_are_followed(self):
        query = {"package": {"ecosystem": "SwiftURL", "name": "github.com/apple/swift-nio"}, "version": "2.101.3"}
        opener = FakeOpener()
        original = opener.__call__
        seen = []

        def call(request, timeout=None):
            if request.full_url == "https://api.osv.dev/v1/querybatch":
                queries = json.loads(request.data)["queries"]
                seen.append(queries)
                opener.requests.append(request)
                results = []
                for q in queries:
                    if q == {**query, "page_token": "next"}:
                        results.append({"vulns": [{"id": "GHSA-test-osv-page2"}]})
                    elif q == query:
                        results.append({"vulns": [{"id": "GHSA-test-osv-page1"}], "next_page_token": "next"})
                    else:
                        results.append(opener.osv.get(json.dumps(q, sort_keys=True), {}))
                return FakeResponse({"results": results})
            if request.full_url.startswith("https://api.osv.dev/v1/vulns/GHSA-test-osv-page"):
                opener.requests.append(request)
                return FakeResponse({"id": request.full_url.rsplit("/", 1)[1], "summary": "test-only", "aliases": []})
            return original(request, timeout)

        _, items = review_items(self.sandbox, call)
        self.assertEqual(items.get("GHSA-test-osv-page1"), "apple/swift-nio@2.101.3")
        self.assertEqual(items.get("GHSA-test-osv-page2"), "apple/swift-nio@2.101.3")
        self.assertEqual(seen[1], [{**query, "page_token": "next"}])


# ---------------------------------------------------------------------------
# Untrusted text and credentials
# ---------------------------------------------------------------------------


class SafetyTests(TempCase):
    def test_the_token_goes_to_the_github_api_only(self):
        opener = FakeOpener()
        run(self.sandbox, opener)
        github = [r for r in opener.requests if urlsplit(r.full_url).netloc == "api.github.com"]
        others = [r for r in opener.requests if urlsplit(r.full_url).netloc != "api.github.com"]
        self.assertTrue(github and others)
        for request in github:
            self.assertEqual(request.get_header("Authorization"), f"Bearer {GH_TOKEN}")
        for request in others:
            self.assertIsNone(request.get_header("Authorization"), request.full_url)
            self.assertNotIn(GH_TOKEN, json.dumps(dict(request.header_items())))

    def test_every_request_is_https(self):
        opener = FakeOpener()
        run(self.sandbox, opener)
        self.assertTrue(all(u.startswith("https://") for u in opener.urls()))

    def test_without_a_token_github_is_called_anonymously(self):
        opener = FakeOpener()
        run(self.sandbox, opener, environ={})
        self.assertTrue(all(r.get_header("Authorization") is None for r in opener.requests))

    def test_the_token_never_appears_in_output(self):
        url = "https://api.github.com/repos/FreeTDS/freetds/security-advisories?per_page=100"

        def fail(request):
            raise http_error(request.full_url, 401, json.dumps({"message": f"bad credentials {GH_TOKEN}"}).encode())

        result = run(self.sandbox, FakeOpener(overrides={url: fail}))
        for text in (result.stdout, result.stderr, result.summary):
            self.assertNotIn(GH_TOKEN, text)

    def test_advisory_text_cannot_issue_workflow_commands_or_break_the_table(self):
        advisories = load_fixture("github/apple_swift-nio-ssh.advisories.json")
        advisories[0]["summary"] = "line one\n::add-mask::x | <img src=x onerror=alert(1)> `tick`"
        advisories[0]["html_url"] = "javascript:alert(1)"
        url = "https://api.github.com/repos/apple/swift-nio-ssh/security-advisories?per_page=100"
        result = run(self.sandbox, FakeOpener(overrides={url: advisories}))
        # Upstream text only reaches stdout between stop-commands markers, and
        # the only workflow command outside them is the script's own.
        commands = [line for line in result.stdout.splitlines() if line.startswith("::")]
        self.assertTrue(commands[0].startswith("::stop-commands::"))
        token = commands[0].split("::")[2]
        self.assertEqual(commands[1], f"::{token}::")
        self.assertEqual(commands[2:], ["::error title=Upstream items need review::17 items need review; see the job summary."])
        row = next(line for line in result.summary.splitlines() if "line one" in line)
        self.assertNotIn("\n::add-mask", result.summary)
        self.assertNotIn("<img", row)
        self.assertIn("\\|", row)
        self.assertNotIn("javascript:", result.summary)

    def test_advisory_text_cannot_add_links_images_or_code_spans_to_the_summary(self):
        advisories = load_fixture("github/apple_swift-nio-ssh.advisories.json")
        advisories[0]["summary"] = "see [the fix](https://evil.example/a) ![pixel](https://evil.example/p.png) **now**"
        advisories[0]["vulnerabilities"][0]["vulnerable_version_range"] = "`</code> [x](https://evil.example/r)"
        url = "https://api.github.com/repos/apple/swift-nio-ssh/security-advisories?per_page=100"
        summary = run(self.sandbox, FakeOpener(overrides={url: advisories})).summary
        row = next(line for line in summary.splitlines() if "the fix" in line)
        cells = row.split(" | ")
        # The item cell keeps the script's own advisory link and nothing else
        # clickable; the why cell has no link and no code span to break out of.
        self.assertEqual(cells[0].count("]("), 1, row)
        self.assertNotIn("![", row)
        self.assertNotIn("**now**", row)
        self.assertIsNone(re.search(r"(?<!\\)`", cells[2]), cells[2])
        self.assertNotIn("](", cells[2])

    def test_bare_urls_and_addresses_in_advisory_text_are_not_linked(self):
        """GitHub links these in rendered text. Checked through the GitHub
        Markdown API (POST /markdown, mode gfm) on 2026-12-20: a backslash
        before the colon of a scheme or the dot after www stops the link, and
        for @ and # only a zero-width space after the character does."""
        advisories = load_fixture("github/apple_swift-nio-ssh.advisories.json")
        advisories[0]["summary"] = (
            "bare https://evil.example/a HTTP://EVIL.EXAMPLE/b ftp://evil.example/c www.evil.example/d "
            "WWW.evil.example/e x@evil.example xmpp:x@evil.example @someone #123"
        )
        url = "https://api.github.com/repos/apple/swift-nio-ssh/security-advisories?per_page=100"
        summary = run(self.sandbox, FakeOpener(overrides={url: advisories})).summary
        row = next(line for line in summary.splitlines() if "bare " in line)
        text = row.split(" | ")[0].split("): ", 1)[1]
        self.assertNotRegex(text, r"(?i)[a-z]://")
        self.assertNotRegex(text, r"(?i)www\.")
        self.assertNotRegex(text, r"[@#][^\u200b]")
        self.assertIn("https\\://evil.example/a", text)
        self.assertIn("www\\.evil.example/d", text)
        self.assertIn("x@\u200bevil.example", text)

    def test_an_item_id_copied_from_the_summary_acknowledges_the_item(self):
        """Ids are shown without the zero-width space that keeps advisory
        text from becoming links, so a copied id matches."""
        summary = run(self.sandbox).summary
        shown = {}
        for line in summary.splitlines():
            match = re.match(r"^\| \[((?:\\.|[^\]\\])+)\]\(", line) or re.match(r"^\| `([^`]+)`", line)
            if match:
                shown[re.sub(r"\\(.)", r"\1", match.group(1))] = line
        for item in ("mermaid-js/mermaid@10.9.8", "GHSA-vw5f-647m-rgx5"):
            self.assertIn(item, shown)
        self.assertNotIn("\u200b", "".join(shown))
        self.sandbox.set_acknowledged([ack("mermaid-js/mermaid@10.9.8", "mermaid@10.9.3")])
        self.assertNotIn("mermaid-js/mermaid@10.9.8", review_items(self.sandbox)[1])

    def test_an_item_without_a_link_is_shown_as_code(self):
        advisories = load_fixture("github/apple_swift-nio-ssh.advisories.json")
        advisories[0]["html_url"] = "https://evil.example/advisory"
        url = "https://api.github.com/repos/apple/swift-nio-ssh/security-advisories?per_page=100"
        summary = run(self.sandbox, FakeOpener(overrides={url: advisories})).summary
        self.assertIn("| `GHSA-998x-vgvp-xwpc` (critical): ", summary)
        self.assertNotIn("evil.example", summary)

    def test_the_default_opener_refuses_redirects(self):
        handler = watch._NoRedirect()
        request = urllib.request.Request("https://api.github.com/repos/a/b")
        self.assertIsNone(handler.redirect_request(request, None, 301, "Moved", {}, "http://example.invalid/"))


# ---------------------------------------------------------------------------
# Offline mode and the checked-in configuration
# ---------------------------------------------------------------------------


class OfflineTests(TempCase):
    def test_offline_reads_pins_and_makes_no_request(self):
        opener = FakeOpener()
        result = run(self.sandbox, opener, ["--offline"])
        self.assertEqual(result.code, 0, result.stderr)
        self.assertEqual(opener.requests, [])
        self.assertIn("mermaid@10.9.3", result.stdout)

    def test_the_checked_in_configuration_and_pins_are_consistent(self):
        """The real deploy/upstream-watch.json, its acknowledgments and every
        file they name, read the way the weekly run reads them."""
        opener = FakeOpener()
        out, err = io.StringIO(), io.StringIO()
        code = watch.main(["--root", str(REPO_ROOT), "--offline"], environ={}, opener=opener, stdout=out, stderr=err, today=TODAY)
        self.assertEqual(code, 0, err.getvalue())
        # A note, such as a fallback version left behind once its pin file
        # exists, is something to remove from the configuration.
        self.assertEqual(err.getvalue(), "")
        self.assertEqual(opener.requests, [])
        self.assertRegex(out.getvalue(), r"mermaid@[0-9.]+  \(" + re.escape(MERMAID_RECORD) + r"\)")

    def test_each_embedded_library_is_judged_by_its_pin_file(self):
        """The app embeds what scripts/build-native-libs.sh builds from the
        versions in these files, and nothing from Homebrew."""
        config = json.loads((REPO_ROOT / "deploy/upstream-watch.json").read_text(encoding="utf-8"))
        github = {s["repo"]: s.get("pin") for s in config["github"]}
        for repo, name in {"FreeTDS/freetds": "freetds", "openssl/openssl": "openssl", "lz4/lz4": "lz4", "meta/zstd": "zstd"}.items():
            self.assertEqual(github[repo], name)
            self.assertEqual(config["pins"][name]["version_file"], f"deploy/{name}-version.txt")
        self.assertEqual(config["homebrew"], [])

    def test_the_fixture_configuration_matches_the_checked_in_one_in_shape(self):
        real = json.loads((REPO_ROOT / "deploy/upstream-watch.json").read_text(encoding="utf-8"))
        fixture = json.loads((FIXTURES / "config.json").read_text(encoding="utf-8"))
        self.assertEqual(sorted(real["pins"]), sorted(fixture["pins"]))
        self.assertEqual([s["repo"] for s in real["github"]], [s["repo"] for s in fixture["github"]])


if __name__ == "__main__":
    unittest.main()
