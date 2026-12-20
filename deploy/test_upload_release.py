#!/usr/bin/env python3
"""Tests for the history merge, build_appcast, generate_deltas, prepare,
render and publish in upload-release.py. Standard library only — no pytest, no boto3, no network.
Run: python3 deploy/test_upload_release.py

Why this exists: on a disposable CI runner the tracked deploy/releases.json is
whatever main holds, so merging into it and discarding the result drops every
intermediate version from the appcast. That failure is silent — the appcast is
still valid XML, just missing releases — so it needs a test rather than a review.

The generate_deltas tests stub scripts/extract-app-from-dmg.sh,
and scripts/build-delta.sh (via a temp scripts_dir) the same way
scripts/test-sign-update.sh stubs sign_update — no real DMG mounting, no real
BinaryDelta. publish gets a stand-in for the feed verifier; the real one,
scripts/sparkle-feed-signature.swift, and the signing step are covered by
scripts/test-sign-appcast.sh against real signatures. This file checks the
order of writes to R2: nothing before the feed is verified, the feed last.
"""
import importlib.util
import json
import os
import pathlib
import stat
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent

spec = importlib.util.spec_from_file_location("upload_release", HERE / "upload-release.py")
upload_release = importlib.util.module_from_spec(spec)
spec.loader.exec_module(upload_release)

FAILURES = []


def check(name, condition, detail=""):
    if condition:
        print(f"ok   - {name}")
    else:
        print(f"FAIL - {name}\n       {detail}")
        FAILURES.append(name)


class FakeS3:
    """Stands in for the boto3 S3 client, with only the calls we make.
    `writes` lists every key written, in order."""

    class _NoSuchKey(Exception):
        pass

    def __init__(self, objects=None):
        self.objects = dict(objects or {})
        self.exceptions = type("exceptions", (), {"NoSuchKey": FakeS3._NoSuchKey})
        self.uploaded = {}  # Key -> local path, for assertions
        self.downloaded = []  # Keys passed to download_file, in call order
        self.writes = []  # Keys written by put_object or upload_file, in call order

    def get_object(self, Bucket, Key):
        if Key not in self.objects:
            raise FakeS3._NoSuchKey(Key)
        body = self.objects[Key]
        return {"Body": type("Body", (), {"read": staticmethod(lambda: body)})}

    def put_object(self, Bucket, Key, Body, **kwargs):
        self.objects[Key] = Body if isinstance(Body, bytes) else Body.encode()
        self.writes.append(Key)

    def download_file(self, Bucket, Key, Filename):
        self.downloaded.append(Key)
        if Key not in self.objects:
            raise FakeS3._NoSuchKey(Key)
        pathlib.Path(Filename).write_bytes(self.objects[Key])

    def upload_file(self, Filename, Bucket, Key, **kwargs):
        self.objects[Key] = pathlib.Path(Filename).read_bytes()
        self.uploaded[Key] = Filename
        self.writes.append(Key)


def with_deploy_dir(last, tracked_history):
    """Point the module at a temp deploy/ holding these two files."""
    tmp = tempfile.mkdtemp()
    d = pathlib.Path(tmp)
    (d / "last-release.json").write_text(json.dumps(last))
    if tracked_history is not None:
        (d / "releases.json").write_text(json.dumps(tracked_history))
    upload_release.DEPLOY = d
    return d


V103 = {"version": "1.0.3", "file": "BerryDB-1.0.3.dmg", "path": "dist/BerryDB-1.0.3.dmg"}
V102 = {"version": "1.0.2", "file": "BerryDB-1.0.2.dmg", "path": "dist/BerryDB-1.0.2.dmg"}
V101 = {"version": "1.0.1", "file": "BerryDB-1.0.1.dmg", "path": "dist/BerryDB-1.0.1.dmg"}

# 1. R2 already holds a history: it is the source. Merging only reads.
with_deploy_dir(V103, tracked_history=[V101])
s3 = FakeS3({"releases.json": json.dumps([V102, V101]).encode()})
result = upload_release.merge_release(s3, "bucket")
versions = [r["version"] for r in result["history"]]
check("R2 history is used, not the tracked file",
      versions == ["1.0.3", "1.0.2", "1.0.1"], f"got {versions}")
check("merging the history writes nothing to R2", s3.writes == [], f"writes: {s3.writes}")
upload_release.write_history(s3, "bucket", result["history"])
written = [r["version"] for r in json.loads(s3.objects["releases.json"])]
check("what write_history stores matches the merge",
      written == versions, f"written {written} vs merged {versions}")

# 2. First run: no R2 object yet, so the tracked file seeds the history.
#    Without this the four already-published versions vanish from the appcast.
with_deploy_dir(V103, tracked_history=[V102, V101])
s3 = FakeS3()
result = upload_release.merge_release(s3, "bucket")
versions = [r["version"] for r in result["history"]]
check("missing R2 object falls back to the tracked file",
      versions == ["1.0.3", "1.0.2", "1.0.1"], f"got {versions}")

# 3. Re-releasing a version replaces it rather than duplicating it.
with_deploy_dir(V103, tracked_history=None)
s3 = FakeS3({"releases.json": json.dumps([V103, V102]).encode()})
result = upload_release.merge_release(s3, "bucket")
versions = [r["version"] for r in result["history"]]
check("a repeated version is deduplicated",
      versions == ["1.0.3", "1.0.2"], f"got {versions}")

# 4. Neither source exists: the new release is still the whole history.
with_deploy_dir(V103, tracked_history=None)
s3 = FakeS3()
result = upload_release.merge_release(s3, "bucket")
check("no history anywhere still yields the new release",
      [r["version"] for r in result["history"]] == ["1.0.3"],
      f"got {result['history']}")

# 5. `last` is the entry just read, unchanged.
check("last is the new release", result["last"]["version"] == "1.0.3",
      f"got {result['last']}")


# ---- build_appcast: sparkle:deltaFrom items --------------------------------

APPCAST_HISTORY = [
    {"version": "1.0.4", "file": "BerryDB-1.0.4.dmg", "length": 100, "edSignature": "sigNEW",
     "pubDate": "Mon, 01 Jan 2026 00:00:00 +0000"},
    {"version": "1.0.3", "file": "BerryDB-1.0.3.dmg", "length": 90, "edSignature": "sigOLD",
     "pubDate": "Sun, 31 Dec 2025 00:00:00 +0000", "minimumSystemVersion": "14.0"},
]

# 6. No deltas passed at all (the pre-existing call signature): unchanged output,
#    no stray <sparkle:deltas> anywhere. Guards the plain-DMG path this project
#    has shipped since before deltas existed.
appcast = upload_release.build_appcast(APPCAST_HISTORY, "https://dl.example.com")
check("no deltas arg: no sparkle:deltas element appears",
      "sparkle:deltas" not in appcast, appcast)
check("new releases default to the macOS 15 floor",
      "<sparkle:minimumSystemVersion>15.0</sparkle:minimumSystemVersion>" in appcast,
      appcast)
check("historical release minimums remain unchanged",
      "<sparkle:minimumSystemVersion>14.0</sparkle:minimumSystemVersion>" in appcast,
      appcast)

# 7. Deltas for the newest version only: its item gets a <sparkle:deltas> block
#    with sparkle:deltaFrom/url/length/edSignature; the older item is untouched.
deltas_by_version = {
    "1.0.4": [
        {"deltaFrom": "1.0.3", "file": "BerryDB-1.0.3-1.0.4.delta", "length": 12345, "edSignature": "sigDELTA"},
    ]
}
appcast = upload_release.build_appcast(APPCAST_HISTORY, "https://dl.example.com", deltas_by_version)
check("delta enclosure carries sparkle:deltaFrom",
      'sparkle:deltaFrom="1.0.3"' in appcast, appcast)
check("delta enclosure points at the delta file under the download base",
      'url="https://dl.example.com/BerryDB-1.0.3-1.0.4.delta"' in appcast, appcast)
check("delta enclosure carries its own length and signature",
      'length="12345"' in appcast and 'sparkle:edSignature="sigDELTA"' in appcast, appcast)
# The older item (1.0.3) has no deltas of its own in this run — only ONE
# <sparkle:deltas> block should exist in the whole feed.
check("only the version with deltas gets a <sparkle:deltas> block",
      appcast.count("<sparkle:deltas>") == 1, appcast)


# ---- generate_deltas --------------------------------------------------------

def make_stub_scripts(tmp, *, extract_fails_for=(), build_delta_rc=0):
    """A throwaway scripts/ dir with stand-ins for the two shell helpers
    generate_deltas shells out to. Mirrors how scripts/test-sign-update.sh
    stubs sign_update — no real DMG mounting, no real BinaryDelta binary.
    """
    d = pathlib.Path(tmp) / "scripts"
    d.mkdir(parents=True, exist_ok=True)

    fail_cases = "\n".join(f'  *{needle}*) echo "stub: forced failure" >&2; exit 1 ;;' for needle in extract_fails_for)
    (d / "extract-app-from-dmg.sh").write_text(
        "#!/bin/sh\n"
        "case \"$1\" in\n"
        f"{fail_cases}\n"
        "esac\n"
        "mkdir -p \"$2\"\n"
    )

    if build_delta_rc == 0:
        (d / "build-delta.sh").write_text("#!/bin/sh\necho fake-delta-bytes > \"$3\"\n")
    else:
        (d / "build-delta.sh").write_text(
            f"#!/bin/sh\necho 'stub: BinaryDelta unavailable or failed' >&2\nexit {build_delta_rc}\n"
        )

    for name in ("extract-app-from-dmg.sh", "build-delta.sh"):
        path = d / name
        path.chmod(path.stat().st_mode | stat.S_IEXEC | stat.S_IXGRP | stat.S_IXOTH)
    return d


def make_new_app(tmp):
    app = pathlib.Path(tmp) / "New.app"
    app.mkdir(parents=True, exist_ok=True)
    return app


LAST = {"version": "1.0.6", "file": "BerryDB-1.0.6.dmg", "path": "dist/BerryDB-1.0.6.dmg"}
# Ordered newest-first, as merge_release produces. 1.0.4 is a .zip (an old
# pre-DMG release) and must never be attempted as a delta source. 1.0.0 sits
# past the DELTA_WINDOW (5 candidates after `last`) and must never be attempted
# either.
FULL_HISTORY_AFTER_LAST = [
    {"version": "1.0.5", "file": "BerryDB-1.0.5.dmg", "path": "dist/BerryDB-1.0.5.dmg"},
    {"version": "1.0.4", "file": "BerryDB-1.0.4.zip", "path": "dist/BerryDB-1.0.4.zip"},
    {"version": "1.0.3", "file": "BerryDB-1.0.3.dmg", "path": "dist/BerryDB-1.0.3.dmg"},
    {"version": "1.0.2", "file": "BerryDB-1.0.2.dmg", "path": "dist/BerryDB-1.0.2.dmg"},
    {"version": "1.0.1", "file": "BerryDB-1.0.1.dmg", "path": "dist/BerryDB-1.0.1.dmg"},
    {"version": "1.0.0", "file": "BerryDB-1.0.0.dmg", "path": "dist/BerryDB-1.0.0.dmg"},
]
FULL_HISTORY = [LAST] + FULL_HISTORY_AFTER_LAST

check("DELTA_WINDOW is a small, documented, bounded number",
      isinstance(upload_release.DELTA_WINDOW, int) and 0 < upload_release.DELTA_WINDOW <= 10,
      f"got {upload_release.DELTA_WINDOW!r}")

# 8. new_app missing entirely (e.g. running upload-release.py without a fresh
#    release.sh run, or in a test): skip everything, no exception, no S3 calls.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
s3 = FakeS3()
result = upload_release.generate_deltas(
    s3, "bucket", pathlib.Path(tmp) / "does-not-exist.app", LAST, FULL_HISTORY,
    pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
check("missing new .app: no deltas, no crash", result == [], f"got {result}")
check("missing new .app: never touches S3", s3.downloaded == [] and s3.uploaded == {}, "S3 was touched")

# 9. Happy path + the three skip rules at once: 1.0.4 (.zip) is skipped without
#    a download attempt, 1.0.0 is outside DELTA_WINDOW and never attempted, and
#    the eligible .dmg versions (1.0.5, 1.0.3, 1.0.2, 1.0.1 -- four, because
#    DELTA_WINDOW=5 counts 1.0.4 among the 5 candidates even though it's
#    skipped for being a .zip) each produce a delta file in deltas_dir.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
new_app = make_new_app(tmp)
s3 = FakeS3({
    "BerryDB-1.0.5.dmg": b"old-dmg-1.0.5",
    "BerryDB-1.0.3.dmg": b"old-dmg-1.0.3",
    "BerryDB-1.0.2.dmg": b"old-dmg-1.0.2",
    "BerryDB-1.0.1.dmg": b"old-dmg-1.0.1",
    "BerryDB-1.0.0.dmg": b"old-dmg-1.0.0",
})
result = upload_release.generate_deltas(s3, "bucket", new_app, LAST, FULL_HISTORY,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
result_versions = sorted(d["deltaFrom"] for d in result)
check("builds a delta from every eligible .dmg version inside the window",
      result_versions == ["1.0.1", "1.0.2", "1.0.3", "1.0.5"], f"got {result_versions}")
check("skips the .zip release without downloading it",
      "BerryDB-1.0.4.zip" not in s3.downloaded, f"downloaded: {s3.downloaded}")
check("never attempts a version outside DELTA_WINDOW",
      "BerryDB-1.0.0.dmg" not in s3.downloaded, f"downloaded: {s3.downloaded}")
check("every produced delta is a file in deltas_dir with its length recorded",
      all((pathlib.Path(tmp) / "deltas" / d["file"]).stat().st_size == d["length"] for d in result),
      f"got {result}")
check("building deltas neither signs nor uploads anything",
      s3.writes == [] and all("edSignature" not in d for d in result),
      f"writes: {s3.writes}, records: {result}")

# 10. One candidate's extraction fails: that one is skipped, the rest still
#     succeed, and the release-breaking exception never escapes.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp, extract_fails_for=["1.0.2"])
new_app = make_new_app(tmp)
s3 = FakeS3({
    "BerryDB-1.0.5.dmg": b"x", "BerryDB-1.0.3.dmg": b"x",
    "BerryDB-1.0.2.dmg": b"x", "BerryDB-1.0.1.dmg": b"x", "BerryDB-1.0.0.dmg": b"x",
})
result = upload_release.generate_deltas(s3, "bucket", new_app, LAST, FULL_HISTORY,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
result_versions = sorted(d["deltaFrom"] for d in result)
check("a single failed extraction is skipped, others still succeed",
      result_versions == ["1.0.1", "1.0.3", "1.0.5"], f"got {result_versions}")

# 11. BinaryDelta itself is unavailable (exit code 2, per build-delta.sh):
#     every remaining candidate is abandoned rather than retried one-by-one --
#     the tool being missing is a global fact, not a per-pair one.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp, build_delta_rc=2)
new_app = make_new_app(tmp)
s3 = FakeS3({"BerryDB-1.0.5.dmg": b"x", "BerryDB-1.0.3.dmg": b"x"})
result = upload_release.generate_deltas(s3, "bucket", new_app, LAST, FULL_HISTORY,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
check("BinaryDelta unavailable: no deltas produced", result == [], f"got {result}")
check("BinaryDelta unavailable: abandons the whole run after the first failure, doesn't retry every candidate",
      len(s3.downloaded) <= 1, f"downloaded: {s3.downloaded}")

# 12. sparkle:deltaFrom must name the old release's build, not its short
#     version. Sparkle 2.11.0 picks a delta with
#     appcastItem.deltaUpdates[host.version] (SUAppcastDriver.m), and
#     host.version is CFBundleVersion, which make_app.sh sets to BUILD and
#     build_appcast writes as sparkle:version. A short version there matches
#     no installed copy, so no client would ever apply the delta.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
new_app = make_new_app(tmp)
s3 = FakeS3({"BerryDB-1.0.5.dmg": b"old-dmg-1.0.5"})
built_last = dict(LAST, build="202612010000", length=11)
built_history = [built_last, {"version": "1.0.5", "build": "202611010000",
                              "file": "BerryDB-1.0.5.dmg", "path": "dist/BerryDB-1.0.5.dmg", "length": 13}]
result = upload_release.generate_deltas(s3, "bucket", new_app, built_last, built_history,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
check("deltaFrom is the old release's build (its CFBundleVersion)",
      [d["deltaFrom"] for d in result] == ["202611010000"], f"got {result}")
check("the delta file is still named after the short versions",
      [d["file"] for d in result] == ["BerryDB-1.0.5-1.0.6.delta"], f"got {result}")
rendered = upload_release.build_appcast(
    built_history, "https://dl.example.com",
    {built_last["version"]: [dict(d, edSignature="sigD") for d in result]})
check("the rendered delta enclosure's deltaFrom equals the old item's sparkle:version",
      'sparkle:deltaFrom="202611010000"' in rendered
      and "<sparkle:version>202611010000</sparkle:version>" in rendered, rendered)


# ---- prepare, render, publish ------------------------------------------------

SIGNED_HISTORY = [
    {"version": "1.0.6", "build": "6", "file": "BerryDB-1.0.6.dmg", "path": "dist/BerryDB-1.0.6.dmg",
     "length": 11, "edSignature": "sigDMG106", "pubDate": "Tue, 01 Dec 2026 00:00:00 +0000"},
    {"version": "1.0.5", "build": "5", "file": "BerryDB-1.0.5.dmg", "path": "dist/BerryDB-1.0.5.dmg",
     "length": 10, "edSignature": "sigDMG105", "pubDate": "Mon, 30 Nov 2026 00:00:00 +0000"},
]


def release_tree():
    """A throwaway repository root: deploy/last-release.json, the DMG it
    names, and the FreeTDS tarball publish offers beside it."""
    root = pathlib.Path(tempfile.mkdtemp())
    deploy = root / "deploy"
    deploy.mkdir()
    (deploy / "last-release.json").write_text(json.dumps(SIGNED_HISTORY[0]))
    (deploy / "releases.json").write_text(json.dumps(SIGNED_HISTORY[1:]))
    (deploy / "freetds-version.txt").write_text("1.6\n")
    (root / "dist").mkdir()
    (root / "dist" / "BerryDB-1.0.6.dmg").write_bytes(b"new-dmg-106")
    (root / "dist" / "freetds-1.6.tar.bz2").write_bytes(b"tarball")
    upload_release.ROOT = root
    upload_release.DEPLOY = deploy
    return root


os.environ["DOWNLOAD_BASE_URL"] = "https://dl.example.com"

# 13. prepare --local (the dry run): no R2 at all, the tracked history, no deltas.
root = release_tree()
staging = root / "dist" / "appcast"
plan = upload_release.prepare(staging, local=True)
check("prepare --local takes the history from the tracked seed",
      [r["version"] for r in plan["history"]] == ["1.0.6", "1.0.5"], f"got {plan['history']}")
check("prepare --local builds no delta", plan["deltas"] == [], f"got {plan['deltas']}")
check("prepare writes plan.json", (staging / "plan.json").exists(), "no plan.json")

# 14. prepare from R2 reads the history and writes nothing back.
root = release_tree()
staging = root / "dist" / "appcast"
s3 = FakeS3({"releases.json": json.dumps(SIGNED_HISTORY[1:]).encode()})
plan = upload_release.prepare(staging, local=False, s3=s3, bucket="bucket")
check("prepare never writes to R2", s3.writes == [], f"writes: {s3.writes}")
check("prepare records the merged history in the plan",
      [r["version"] for r in plan["history"]] == ["1.0.6", "1.0.5"], f"got {plan['history']}")

# 15. render: deltas get their signatures from delta-signatures.tsv.
plan["deltas"] = [{"deltaFrom": "1.0.5", "file": "BerryDB-1.0.5-1.0.6.delta", "length": 5}]
(staging / "plan.json").write_text(json.dumps(plan))
(staging / "deltas").mkdir()
(staging / "deltas" / "BerryDB-1.0.5-1.0.6.delta").write_bytes(b"delta")
(staging / "delta-signatures.tsv").write_text("BerryDB-1.0.5-1.0.6.delta\tsigDELTA\n")
upload_release.render(staging, staging / "appcast.xml")
rendered = (staging / "appcast.xml").read_text()
check("render puts the delta signature on its enclosure",
      'sparkle:deltaFrom="1.0.5"' in rendered and 'sparkle:edSignature="sigDELTA"' in rendered, rendered)

# 16. render refuses a delta that was built but has no signature.
(staging / "delta-signatures.tsv").write_text("")
try:
    upload_release.render(staging, staging / "unsigned.xml")
    refused = False
except SystemExit:
    refused = True
check("render refuses a delta without a signature", refused and not (staging / "unsigned.xml").exists(),
      "rendered an appcast with an unsigned delta")
(staging / "delta-signatures.tsv").write_text("BerryDB-1.0.5-1.0.6.delta\tsigDELTA\n")

# 17. render refuses a release without an edSignature in the history.
saved_plan = (staging / "plan.json").read_text()
bad = json.loads(saved_plan)
bad["history"][1] = {k: v for k, v in bad["history"][1].items() if k != "edSignature"}
(staging / "plan.json").write_text(json.dumps(bad))
try:
    upload_release.render(staging, staging / "unsigned.xml")
    refused = False
except SystemExit:
    refused = True
check("render refuses a release without an edSignature", refused, "rendered it")
(staging / "plan.json").write_text(saved_plan)


def stand_in_verifier(valid):
    seen = []

    def verify(data):
        seen.append(data)
        if not valid:
            raise SystemExit("stand-in verifier: invalid signature")
    verify.seen = seen
    return verify


# 18. A feed that does not verify: publish writes nothing at all.
upload_release.render(staging, staging / "appcast.xml")
s3 = FakeS3({"appcast.xml": b"old-live-feed"})
try:
    upload_release.publish(s3, "bucket", staging, verify=stand_in_verifier(False))
    refused = False
except SystemExit:
    refused = True
check("publish refuses a feed that does not verify", refused, "it published")
check("a refused feed leaves R2 untouched", s3.writes == [], f"writes: {s3.writes}")

# 19. A missing appcast.xml (the signing step failed and removed it): nothing written.
moved = (staging / "appcast.xml").rename(staging / "appcast.keep")
s3 = FakeS3()
try:
    upload_release.publish(s3, "bucket", staging, verify=stand_in_verifier(True))
    refused = False
except SystemExit:
    refused = True
check("publish without a signed appcast.xml writes nothing", refused and s3.writes == [],
      f"refused={refused} writes={s3.writes}")
moved.rename(staging / "appcast.xml")

# 20. A verified feed: the verifier sees the file's bytes, the same bytes go up,
#     appcast.xml is the last write, after the files it lists and the history,
#     and the previous live feed is kept.
os.environ.pop("CF_ZONE_ID", None)
s3 = FakeS3({"appcast.xml": b"old-live-feed"})
verifier = stand_in_verifier(True)
upload_release.publish(s3, "bucket", staging, verify=verifier)
on_disk = (staging / "appcast.xml").read_bytes()
check("the verifier checks the bytes on disk", verifier.seen == [on_disk], "different bytes")
check("the uploaded feed is the signed file's bytes", s3.objects["appcast.xml"] == on_disk, "different bytes")
check("appcast.xml is the last write", s3.writes[-1] == "appcast.xml", f"writes: {s3.writes}")
for key in ("BerryDB-1.0.6.dmg", "BerryDB-latest.dmg", "freetds-1.6.tar.bz2",
            "BerryDB-1.0.5-1.0.6.delta", "releases.json", "appcast.prev.xml"):
    check(f"{key} is written before appcast.xml",
          key in s3.writes and s3.writes.index(key) < s3.writes.index("appcast.xml"), f"writes: {s3.writes}")
check("the previous live feed is kept as appcast.prev.xml",
      s3.objects.get("appcast.prev.xml") == b"old-live-feed", f"got {s3.objects.get('appcast.prev.xml')}")
check("the history goes to R2 with the new release first",
      [r["version"] for r in json.loads(s3.objects["releases.json"])] == ["1.0.6", "1.0.5"],
      s3.objects["releases.json"])

# 21. A rerun after a complete publish keeps the rollback copy: the live feed
#     is already this one, so appcast.prev.xml must not become it.
upload_release.publish(s3, "bucket", staging, verify=stand_in_verifier(True))
check("a rerun does not overwrite appcast.prev.xml with the new feed",
      s3.objects.get("appcast.prev.xml") == b"old-live-feed", f"got {s3.objects.get('appcast.prev.xml')}")

# 21b. A rerun of the whole job re-signs the DMG, so the new feed differs
#      from the live one, but the live one already lists this release: the
#      rollback copy still stays the feed from before the release.
s3.objects["appcast.xml"] = s3.objects["appcast.xml"].replace(b"sigDMG106", b"sigFirstAttempt")
upload_release.publish(s3, "bucket", staging, verify=stand_in_verifier(True))
check("a rerun with a re-signed DMG does not overwrite appcast.prev.xml",
      s3.objects.get("appcast.prev.xml") == b"old-live-feed", f"got {s3.objects.get('appcast.prev.xml')}")

# 22. The first feed ever: no live feed, so no appcast.prev.xml.
s3 = FakeS3()
upload_release.publish(s3, "bucket", staging, verify=stand_in_verifier(True))
check("no live feed means no appcast.prev.xml", "appcast.prev.xml" not in s3.objects, f"writes: {s3.writes}")

# 23. A feed that verifies but does not list this release is refused.
s3 = FakeS3()
other = staging.parent / "other"
other.mkdir()
(other / "appcast.xml").write_text(upload_release.build_appcast(SIGNED_HISTORY[1:], "https://dl.example.com"))
other_plan = json.loads((staging / "plan.json").read_text())
other_plan["deltas"] = []
(other / "plan.json").write_text(json.dumps(other_plan))
try:
    upload_release.publish(s3, "bucket", other, verify=stand_in_verifier(True))
    refused = False
except SystemExit:
    refused = True
check("publish refuses a feed that does not list the release", refused and s3.writes == [],
      f"refused={refused} writes={s3.writes}")

print()
if FAILURES:
    print(f"{len(FAILURES)} test(s) failed.")
    sys.exit(1)
print("All upload-release tests passed.")
