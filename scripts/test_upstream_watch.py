#!/usr/bin/env python3
"""Tests for scripts/upstream-watch.py. Standard library only, no network.

Every HTTP call goes through an injected opener (FakeOpener) that answers from
scripts/testdata/upstream-watch: responses from the GitHub REST API, OSV and
the Homebrew formula API recorded on 2026-12-20, reduced to the fields the
script reads. Package.resolved there is the repository's file as of the same
day. The repository files the script reads (pin files, the vendored Mermaid
file, the sqlite-vec header) are written into a temporary tree per test, with
the versions that were pinned on that day unless a test changes them.

Run: python3 scripts/test_upstream_watch.py

The hyphen in the script's file name makes it unimportable by name, so it is
loaded by path, the same way deploy/test_announce_release.py loads its script.
"""
import contextlib
import datetime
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
    # "8+": not a range the parser accepts, so it is not assumed to be harmless.
    "GHSA-x3vm-38hw-55wf": "mermaid@10.9.3",
    "mermaid-js/mermaid@10.9.8": "mermaid@10.9.3",
    # "All".
    "GHSA-gcjm-h3jh-p2vc": "sparkle-project/Sparkle@2.11.0",
    # "1.7.dev (commit 012c42c)" and "<= 1.5.x and master before the fix".
    "GHSA-xf33-qhj9-w2pc": "freetds@1.6.5",
    "GHSA-ggxg-8qfh-jq86": "freetds@1.6.5",
    "GHSA-p7hq-f8v8-57jp": "freetds@1.6.5",
    # An Apple advisory judged against the fork the app resolves to.
    "GHSA-998x-vgvp-xwpc": "Wellz26/swift-nio-ssh@0.3.8",
}


def load_fixture(relative):
    return json.loads((FIXTURES / relative).read_text(encoding="utf-8"))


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
    wrong URL from a deliberate failure."""

    def __init__(self, overrides=None, osv_results=None):
        self.requests = []
        self.unexpected = []
        self.overrides = overrides or {}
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
        if parts.netloc == "api.github.com" and path.startswith("/repos/"):
            owner, repo, rest = path[len("/repos/"):].split("/", 2)
            slug = f"{owner}_{repo}"
            if rest == "security-advisories" and parts.query == "per_page=100":
                return FakeResponse(load_fixture(f"github/{slug}.advisories.json"))
            if rest.startswith("git/matching-refs/tags"):
                return FakeResponse(load_fixture(f"github/{slug}.tags.json"))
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
        self.set_acknowledged([])
        self.write("deploy/freetds-version.txt", "1.6.5\n")
        self.write("deploy/postgresql-version.txt", "# pinned source\n19.0 " + "a" * 64 + "\n")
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
        self.write("Packages/BerryUI/Sources/Resources/mermaid.min.js", asset)
        digest = digest or hashlib.sha256(asset).hexdigest()
        self.write("deploy/mermaid-version.txt", f"# vendored copy\n{version} {digest}\n")

    def set_acknowledged(self, entries):
        self.write("deploy/upstream-watch-acknowledged.json", json.dumps({"acknowledged": entries}, indent=1))

    def config(self):
        return json.loads((self.root / "deploy/upstream-watch.json").read_text(encoding="utf-8"))

    def set_config(self, config):
        self.write("deploy/upstream-watch.json", json.dumps(config, indent=1))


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
            ("<= 1.6", "1.6.5", False),
            ("8.13.6", "10.9.3", False),
            ("= 1.2.3", "1.2.3", True),
        ]
        for text, version, expected in cases:
            with self.subTest(range=text, version=version):
                self.assertIs(watch.range_contains(text, watch.parse_version(version)), expected)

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
        # <= 10.9.2, >= 11.1.0, <= 11.9.0, and the exact 8.13.6.
        for gid in ("GHSA-m4gq-x24j-jpmf", "GHSA-8gwm-58g9-j8pw", "GHSA-p3rp-vmj9-gv6v"):
            self.assertEqual(not_affected.get(gid), "mermaid@10.9.3")
            self.assertNotIn(gid, items)
        self.assertEqual(not_affected.get("GHSA-vw5f-647m-rgx5"), "freetds@1.6.5")
        self.assertEqual(not_affected.get("GHSA-rw5q-p75w-q253"), "sparkle-project/Sparkle@2.11.0")

    def test_the_whole_run_fails_and_says_why(self):
        result = run(self.sandbox)
        self.assertEqual(result.code, 1, result.stderr)
        self.assertEqual(result.opener.unexpected, [])
        self.assertIn("15 items need review", result.summary)
        self.assertIn("GHSA-998x-vgvp-xwpc", result.summary)
        self.assertIn("`Wellz26/swift-nio-ssh@0.3.8`", result.summary)
        self.assertIn("is a fork", result.summary)
        self.assertIn("deploy/upstream-watch-acknowledged.json", result.summary)
        self.assertIn("::error title=Upstream watch::", result.stdout)

    def test_everything_acknowledged_exits_zero(self):
        self.sandbox.set_acknowledged([ack(i, p) for i, p in DAY_ONE_REVIEW.items()])
        result = run(self.sandbox)
        self.assertEqual(result.code, 0, result.summary)
        self.assertIn("Nothing needs review", result.summary)
        self.assertIn("test-only reason", result.summary)
        self.assertNotIn("::error", result.stdout)

    def test_newer_release_lines_are_listed_without_review(self):
        result = run(self.sandbox)
        self.assertIn("mermaid-js/mermaid 13.0.0", result.summary)
        self.assertIn("Wellz26/swift-nio-ssh 0.4.0", result.summary)

    def test_osv_coverage_caveat_is_stated(self):
        self.assertIn("no record matched", run(self.sandbox).summary)

    def test_every_pin_is_listed_with_its_source(self):
        summary = run(self.sandbox).summary
        for text in ("`freetds@1.6.5`", "`postgresql@19.0`", "`sqlite-vec@0.1.9`", "`quangtaned/Citadel@aef7eebf9086`"):
            self.assertIn(text, summary)


# ---------------------------------------------------------------------------
# Pins move
# ---------------------------------------------------------------------------


class PinTests(TempCase):
    def test_freetds_1_6_is_inside_the_heap_overflow_range(self):
        self.sandbox.write("deploy/freetds-version.txt", "1.6\n")
        _, items = review_items(self.sandbox)
        self.assertEqual(items.get("GHSA-vw5f-647m-rgx5"), "freetds@1.6")
        # Homebrew has moved past the pin, and the release build would ship 1.6.5.
        self.assertEqual(items.get("homebrew:freetds@1.6.5"), "freetds@1.6")
        # The newest 1.x tag is newer than the pin.
        self.assertEqual(items.get("FreeTDS/freetds@1.6.5"), "freetds@1.6")

    def test_an_acknowledgment_lapses_when_the_pin_moves(self):
        self.sandbox.set_acknowledged([ack("GHSA-ggxg-8qfh-jq86", "freetds@1.6.5")])
        _, items = review_items(self.sandbox)
        self.assertNotIn("GHSA-ggxg-8qfh-jq86", items)
        self.sandbox.write("deploy/freetds-version.txt", "1.6.3\n")
        _, items = review_items(self.sandbox)
        self.assertEqual(items.get("GHSA-ggxg-8qfh-jq86"), "freetds@1.6.3")

    def test_upgrading_mermaid_clears_every_item_with_a_readable_range(self):
        self.sandbox.set_mermaid("10.9.8")
        _, items = review_items(self.sandbox, FakeOpener(osv_results=[
            ({"package": {"ecosystem": "npm", "name": "mermaid"}, "version": "10.9.8"}, {}),
        ]))
        # "8+" stays undecidable, so its acknowledgment has to be renewed for
        # the new pin; everything else, the 10.9.8 release included, is gone.
        self.assertEqual({i: p for i, p in items.items() if p.startswith("mermaid@")}, {"GHSA-x3vm-38hw-55wf": "mermaid@10.9.8"})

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
        self.assertEqual(items.get("homebrew:openssl@5@5.0.0"), "homebrew openssl baseline 4.1.1")
        self.assertNotIn("https://formulae.brew.sh/api/formula/openssl@4.json", opener.urls())

    def test_a_deprecated_formula_needs_review(self):
        lz4 = {**load_fixture("homebrew/lz4.json"), "deprecated": True, "deprecation_reason": "unmaintained"}
        _, items = review_items(self.sandbox, FakeOpener(overrides={"https://formulae.brew.sh/api/formula/lz4.json": lz4}))
        self.assertEqual(items.get("homebrew:lz4:deprecated"), "homebrew lz4 baseline 1.11.1")


# ---------------------------------------------------------------------------
# Acknowledgments
# ---------------------------------------------------------------------------


class AcknowledgmentTests(TempCase):
    def test_an_expired_acknowledgment_no_longer_hides_the_item(self):
        self.sandbox.set_acknowledged([ack("GHSA-998x-vgvp-xwpc", "Wellz26/swift-nio-ssh@0.3.8", expires="2026-12-19")])
        result = run(self.sandbox)
        self.assertIn("GHSA-998x-vgvp-xwpc", review_items(self.sandbox)[1])
        self.assertIn("expired on 2026-12-19", result.summary)

    def test_an_acknowledgment_valid_through_today_still_applies(self):
        self.sandbox.set_acknowledged([ack("GHSA-998x-vgvp-xwpc", "Wellz26/swift-nio-ssh@0.3.8", expires="2026-12-20")])
        self.assertNotIn("GHSA-998x-vgvp-xwpc", review_items(self.sandbox)[1])

    def test_an_alias_acknowledges_the_item(self):
        self.sandbox.set_acknowledged([ack("CVE-2025-54881", "mermaid@10.9.3")])
        self.assertNotIn("GHSA-7rqq-prvp-x9jh", review_items(self.sandbox)[1])

    def test_a_stale_acknowledgment_is_reported(self):
        self.sandbox.set_acknowledged([ack("GHSA-0000-0000-0000", "freetds@1.6.5")])
        result = run(self.sandbox)
        self.assertIn("Stale acknowledgments", result.summary)
        self.assertIn("GHSA-0000-0000-0000", result.summary)

    def test_an_acknowledgment_of_an_item_now_outside_the_range_is_stale(self):
        self.sandbox.set_acknowledged([ack("GHSA-vw5f-647m-rgx5", "freetds@1.6.5")])
        self.assertIn("GHSA-vw5f-647m-rgx5", run(self.sandbox).summary.split("Stale acknowledgments", 1)[-1])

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
        self.assertIn("Could not check", result.summary)
        self.assertIn("FreeTDS/freetds", result.summary)
        self.assertIn("HTTP 403", result.summary)
        # Stale acknowledgments are not judged on incomplete data.
        self.assertNotIn("Stale acknowledgments", result.summary)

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
        self.assertIn("deploy/mermaid-version.txt", result.stderr)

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
        _, items = review_items(self.sandbox, FakeOpener(overrides={url: advisories}))
        self.assertNotIn("GHSA-998x-vgvp-xwpc", items)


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

        _, items = review_items(self.sandbox, call)
        self.assertIn("GHSA-test-page-two0", items)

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
        self.assertEqual(commands[2:], ["::error title=Upstream watch::15 items need review; see the job summary."])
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
        self.assertEqual(opener.requests, [])

    def test_the_fixture_configuration_matches_the_checked_in_one_in_shape(self):
        real = json.loads((REPO_ROOT / "deploy/upstream-watch.json").read_text(encoding="utf-8"))
        fixture = json.loads((FIXTURES / "config.json").read_text(encoding="utf-8"))
        self.assertEqual(sorted(real["pins"]), sorted(fixture["pins"]))
        self.assertEqual([s["repo"] for s in real["github"]], [s["repo"] for s in fixture["github"]])


if __name__ == "__main__":
    unittest.main()
