#!/usr/bin/env python3
"""Tests for the history merge, the HTTPS downloads, build_appcast,
generate_deltas, prepare, render and publish in upload-release.py. Standard
library only — no pytest, no boto3, no network.
Run: python3 -I deploy/test_upload_release.py

Why this exists: on a disposable CI runner the tracked deploy/releases.json is
whatever main holds, so merging into it and discarding the result drops every
intermediate version from the appcast. That failure is silent — the appcast is
still valid XML, just missing releases — so it needs a test rather than a review.

prepare reads the history and the old DMGs over HTTPS from the download base
URL, through an urlopen stand-in (FakeHTTP), the way FakeS3 stands in for the
boto3 client publish writes with. The generate_deltas tests stub
scripts/extract-app-from-dmg.sh and scripts/build-delta.sh (via a temp
scripts_dir) the same way scripts/test-sign-update.sh stubs sign_update — no
real DMG mounting, no real BinaryDelta. publish gets a stand-in for the feed
verifier; the real one, scripts/sparkle-feed-signature.swift, and the signing
step are covered by scripts/test-appcast-signing.sh against real signatures.
This file checks the order of writes to R2: nothing before the feed and the
history are checked, the feed last.
"""
import email.message
import importlib.util
import io
import json
import os
import pathlib
import stat
import sys
import tempfile
import urllib.error
import urllib.request
import urllib.response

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
        self.writes = []  # Keys written by put_object or upload_file, in call order

    def get_object(self, Bucket, Key):
        if Key not in self.objects:
            raise FakeS3._NoSuchKey(Key)
        body = self.objects[Key]
        return {"Body": type("Body", (), {"read": staticmethod(lambda: body)})}

    def put_object(self, Bucket, Key, Body, **kwargs):
        self.objects[Key] = Body if isinstance(Body, bytes) else Body.encode()
        self.writes.append(Key)

    def upload_file(self, Filename, Bucket, Key, **kwargs):
        self.objects[Key] = pathlib.Path(Filename).read_bytes()
        self.uploaded[Key] = Filename
        self.writes.append(Key)


BASE = "https://dl.example.com"


class _DropsMidway(io.BytesIO):
    """A response body whose connection breaks after the first few bytes."""

    def read(self, size=-1):
        if self.tell() > 0:
            raise ConnectionResetError("stub: connection reset mid-download")
        return super().read(4)


class FakeHTTP:
    """Stands in for urllib.request.urlopen, with only what prepare uses.
    `files` maps a URL to its body; any other URL is a 404, as for an object
    that is not in the bucket. `errors` maps a URL to the exception to raise,
    and a URL in `broken` returns a body that fails part-way. `requested`
    lists every URL in call order."""

    def __init__(self, files=None, errors=None, broken=()):
        self.files = dict(files or {})
        self.errors = dict(errors or {})
        self.broken = set(broken)
        self.requested = []
        self.requests = []
        self.timeouts = []

    def __call__(self, request, timeout=None):
        url = request.full_url
        self.requested.append(url)
        self.requests.append(request)
        self.timeouts.append(timeout)
        if url in self.errors:
            raise self.errors[url]
        if url in self.broken:
            return _DropsMidway(b"partial-dmg-bytes")
        if url not in self.files:
            raise urllib.error.HTTPError(url, 404, "Not Found", {}, None)
        return io.BytesIO(self.files[url])

    def downloads(self):
        return upload_release.PublicDownloads(BASE, urlopen=self)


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

# 1. The bucket already holds a history: it is the source, read over HTTPS
#    from the download base URL with no credential.
with_deploy_dir(V103, tracked_history=[V101])
http = FakeHTTP({f"{BASE}/releases.json": json.dumps([V102, V101]).encode()})
result = upload_release.merge_release(http.downloads())
versions = [r["version"] for r in result["history"]]
check("the published history is used, not the tracked file",
      versions == ["1.0.3", "1.0.2", "1.0.1"], f"got {versions}")
check("the history is read from the download base URL",
      http.requested == [f"{BASE}/releases.json"], f"requested: {http.requested}")
check("downloads name their client and set a timeout",
      http.requests[0].get_header("User-agent") == upload_release.USER_AGENT
      and http.timeouts[0] == upload_release.HTTP_TIMEOUT,
      f"headers {http.requests[0].header_items()}, timeout {http.timeouts[0]}")
s3 = FakeS3()
upload_release.write_history(s3, "bucket", result["history"])
written = [r["version"] for r in json.loads(s3.objects["releases.json"])]
check("what write_history stores matches the merge",
      written == versions, f"written {written} vs merged {versions}")

# 2. First run: no history published yet (a 404), so the tracked file seeds
#    it. Without this the four already-published versions vanish from the
#    appcast.
with_deploy_dir(V103, tracked_history=[V102, V101])
result = upload_release.merge_release(FakeHTTP().downloads())
versions = [r["version"] for r in result["history"]]
check("a 404 for the history falls back to the tracked file",
      versions == ["1.0.3", "1.0.2", "1.0.1"], f"got {versions}")

# 3. Re-releasing a version replaces it rather than duplicating it.
with_deploy_dir(V103, tracked_history=None)
http = FakeHTTP({f"{BASE}/releases.json": json.dumps([V103, V102]).encode()})
result = upload_release.merge_release(http.downloads())
versions = [r["version"] for r in result["history"]]
check("a repeated version is deduplicated",
      versions == ["1.0.3", "1.0.2"], f"got {versions}")

# 4. Neither source exists: the new release is still the whole history.
with_deploy_dir(V103, tracked_history=None)
result = upload_release.merge_release(FakeHTTP().downloads())
check("no history anywhere still yields the new release",
      [r["version"] for r in result["history"]] == ["1.0.3"],
      f"got {result['history']}")

# 5. `last` is the entry just read, unchanged.
check("last is the new release", result["last"]["version"] == "1.0.3",
      f"got {result['last']}")


def raises(fn, *exceptions):
    try:
        fn()
    except exceptions:
        return True
    return False


# 5b. Only a 404 means "no history yet". Any other failure stops prepare:
#     seeding from the tracked file then would publish a feed without every
#     release since the seed.
with_deploy_dir(V103, tracked_history=[V101])
for label, error in [
    ("a 503", urllib.error.HTTPError(f"{BASE}/releases.json", 503, "Service Unavailable", {}, None)),
    ("a 403", urllib.error.HTTPError(f"{BASE}/releases.json", 403, "Forbidden", {}, None)),
    ("a network error", urllib.error.URLError("stub: connection refused")),
]:
    http = FakeHTTP(errors={f"{BASE}/releases.json": error})
    check(f"{label} for the history fails instead of seeding",
          raises(lambda: upload_release.merge_release(http.downloads()), OSError), label)

# 5c. A history that is not a JSON list stops prepare too.
for body in (b"<html>not json</html>", b'{"version": "1.0.2"}'):
    http = FakeHTTP({f"{BASE}/releases.json": body})
    check(f"a history body of {body[:12]!r} fails",
          raises(lambda: upload_release.merge_release(http.downloads()), ValueError, SystemExit), "accepted")

# 5d. Only HTTPS, and only bare file names under the base URL.
check("a download base that is not https:// is refused",
      raises(lambda: upload_release.PublicDownloads("http://dl.example.com"), SystemExit), "accepted")
for name in ("../secret.dmg", "sub/BerryDB.dmg", ".hidden.dmg", "", "a b.dmg"):
    http = FakeHTTP()
    check(f"the file name {name!r} is refused before any request",
          raises(lambda: http.downloads().read(name), ValueError) and http.requested == [],
          f"requested: {http.requested}")

# 5e. A redirect to anything but https:// is refused. urllib's stock redirect
#     handler (Python 3.12, HTTPRedirectHandler.http_error_302) follows a
#     redirect to http:// or ftp://, so a CDN rule answering 302 to http://
#     would otherwise serve the history or an old DMG, which is then mounted,
#     over plain HTTP. This drives the opener PublicDownloads builds when no
#     urlopen is passed, with the network replaced by two local handlers.
class _RedirectingHTTPS(urllib.request.BaseHandler):
    """Answers every https:// request with a 302 to `location`."""
    handler_order = 100  # ahead of the stock HTTPSHandler (500)

    def __init__(self, location):
        self.location = location

    def https_open(self, req):
        headers = email.message.Message()
        headers["Location"] = self.location
        response = urllib.response.addinfourl(io.BytesIO(b""), headers, req.full_url, 302)
        response.msg = "Found"
        return response


class _RecordingHTTP(urllib.request.BaseHandler):
    """Answers every http:// and ftp:// request with a body, and records it."""
    handler_order = 100

    def __init__(self):
        self.opened = []

    def _answer(self, req):
        self.opened.append(req.full_url)
        response = urllib.response.addinfourl(io.BytesIO(b"[]"), email.message.Message(), req.full_url, 200)
        response.msg = "OK"
        return response

    http_open = ftp_open = _answer


for target in ("http://dl.example.com/releases.json", "ftp://dl.example.com/releases.json"):
    downloads = upload_release.PublicDownloads(BASE)
    plain = _RecordingHTTP()
    opener = downloads._urlopen.__self__
    opener.add_handler(_RedirectingHTTPS(target))
    opener.add_handler(plain)
    error = None
    try:
        downloads.read("releases.json")
    except urllib.error.HTTPError as exc:
        error = exc
    check(f"a redirect to {target.split(':')[0]}:// is refused, not followed",
          plain.opened == [] and error is not None and error.code == 302,
          f"followed to {plain.opened}, error {error!r}")

request = urllib.request.Request(f"{BASE}/releases.json")
followed = upload_release._HttpsOnlyRedirects().redirect_request(
    request, io.BytesIO(b""), 302, "Found", email.message.Message(), "https://cdn.example.com/releases.json")
check("a redirect to another https:// URL is still followed",
      followed is not None and followed.full_url == "https://cdn.example.com/releases.json",
      f"got {followed!r}")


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
#    release.sh run, or in a test): skip everything, no exception, no download.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
http = FakeHTTP()
result = upload_release.generate_deltas(
    http.downloads(), pathlib.Path(tmp) / "does-not-exist.app", LAST, FULL_HISTORY,
    pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
check("missing new .app: no deltas, no crash", result == [], f"got {result}")
check("missing new .app: downloads nothing", http.requested == [], f"requested: {http.requested}")


def dmgs(*versions, body=b"x"):
    return {f"{BASE}/BerryDB-{v}.dmg": body for v in versions}

# 9. Happy path + the three skip rules at once: 1.0.4 (.zip) is skipped without
#    a download attempt, 1.0.0 is outside DELTA_WINDOW and never attempted, and
#    the eligible .dmg versions (1.0.5, 1.0.3, 1.0.2, 1.0.1 -- four, because
#    DELTA_WINDOW=5 counts 1.0.4 among the 5 candidates even though it's
#    skipped for being a .zip) each produce a delta file in deltas_dir.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
new_app = make_new_app(tmp)
http = FakeHTTP(dmgs("1.0.5", "1.0.3", "1.0.2", "1.0.1", "1.0.0"))
result = upload_release.generate_deltas(http.downloads(), new_app, LAST, FULL_HISTORY,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
result_versions = sorted(d["deltaFrom"] for d in result)
check("builds a delta from every eligible .dmg version inside the window",
      result_versions == ["1.0.1", "1.0.2", "1.0.3", "1.0.5"], f"got {result_versions}")
check("downloads each old DMG from the download base URL",
      sorted(http.requested) == sorted(f"{BASE}/BerryDB-{v}.dmg" for v in ("1.0.5", "1.0.3", "1.0.2", "1.0.1")),
      f"requested: {http.requested}")
check("skips the .zip release without downloading it",
      f"{BASE}/BerryDB-1.0.4.zip" not in http.requested, f"requested: {http.requested}")
check("never attempts a version outside DELTA_WINDOW",
      f"{BASE}/BerryDB-1.0.0.dmg" not in http.requested, f"requested: {http.requested}")
check("every produced delta is a file in deltas_dir with its length recorded",
      all((pathlib.Path(tmp) / "deltas" / d["file"]).stat().st_size == d["length"] for d in result),
      f"got {result}")
check("building deltas does not sign anything",
      all("edSignature" not in d for d in result), f"records: {result}")

# 10. One candidate's extraction fails: that one is skipped, the rest still
#     succeed, and the release-breaking exception never escapes.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp, extract_fails_for=["1.0.2"])
new_app = make_new_app(tmp)
http = FakeHTTP(dmgs("1.0.5", "1.0.3", "1.0.2", "1.0.1", "1.0.0"))
result = upload_release.generate_deltas(http.downloads(), new_app, LAST, FULL_HISTORY,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
result_versions = sorted(d["deltaFrom"] for d in result)
check("a single failed extraction is skipped, others still succeed",
      result_versions == ["1.0.1", "1.0.3", "1.0.5"], f"got {result_versions}")

# 10b. A history entry whose DMG is not at the download URL (a 404): that
#      delta is skipped, the rest are still built.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
new_app = make_new_app(tmp)
http = FakeHTTP(dmgs("1.0.5", "1.0.2", "1.0.1"))
result = upload_release.generate_deltas(http.downloads(), new_app, LAST, FULL_HISTORY,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
result_versions = sorted(d["deltaFrom"] for d in result)
check("a DMG missing from the download URL is skipped, others still succeed",
      result_versions == ["1.0.1", "1.0.2", "1.0.5"] and f"{BASE}/BerryDB-1.0.3.dmg" in http.requested,
      f"got {result_versions}, requested {http.requested}")

# 10c. Downloads that fail (a 500, a network error, a connection that drops
#      part-way) skip only their own delta.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
new_app = make_new_app(tmp)
http = FakeHTTP(dmgs("1.0.5", "1.0.1"),
                errors={f"{BASE}/BerryDB-1.0.3.dmg": urllib.error.HTTPError(
                            f"{BASE}/BerryDB-1.0.3.dmg", 500, "Internal Server Error", {}, None),
                        f"{BASE}/BerryDB-1.0.2.dmg": urllib.error.URLError("stub: timed out")},
                broken={f"{BASE}/BerryDB-1.0.1.dmg"})
result = upload_release.generate_deltas(http.downloads(), new_app, LAST, FULL_HISTORY,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
check("failed downloads are skipped, the delta from a good download is still built",
      [d["deltaFrom"] for d in result] == ["1.0.5"], f"got {result}")

# 10d. download() removes what it wrote when the connection drops part-way.
dest = pathlib.Path(tempfile.mkdtemp()) / "BerryDB-1.0.1.dmg"
http = FakeHTTP(broken={f"{BASE}/BerryDB-1.0.1.dmg"})
check("a download that fails part-way raises",
      raises(lambda: http.downloads().download("BerryDB-1.0.1.dmg", dest), OSError), "no error")
check("a download that fails part-way leaves no partial file", not dest.exists(), f"{dest} exists")

# 10e. A DMG whose size is not the length the history records (a stale or
#      truncated copy) is not diffed.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
new_app = make_new_app(tmp)
sized = [LAST, dict(FULL_HISTORY_AFTER_LAST[0], length=3), dict(FULL_HISTORY_AFTER_LAST[2], length=1)]
http = FakeHTTP(dmgs("1.0.5", "1.0.3", body=b"x"))
result = upload_release.generate_deltas(http.downloads(), new_app, LAST, sized,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
check("a DMG whose size differs from the history's length is skipped",
      [d["deltaFrom"] for d in result] == ["1.0.3"], f"got {result}")

# 10f. A history entry whose file is not a bare name is never requested.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
new_app = make_new_app(tmp)
http = FakeHTTP(dmgs("1.0.5"))
odd = [LAST, {"version": "1.0.5", "file": "../BerryDB-1.0.5.dmg", "path": "x"}]
result = upload_release.generate_deltas(http.downloads(), new_app, LAST, odd,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
check("a history file name with a path is skipped without a request",
      result == [] and http.requested == [], f"got {result}, requested {http.requested}")

# 10g. A version is part of the extracted app's path and of the delta's name,
#      which becomes a local path, a signing input and an R2 key. One that
#      is not a bare name is skipped before any request, and nothing is
#      created outside the work directory. The work directory is placed under
#      this test's temp directory, so the escape the check guards against
#      stays inside it.
for label, old_version, new_version in [("an old", "1.0.5/../../escaped", "1.0.6"),
                                        ("the new", "1.0.5", "1.0.6/../../escaped")]:
    tmp = tempfile.mkdtemp()
    scripts_dir = make_stub_scripts(tmp)
    new_app = make_new_app(tmp)
    http = FakeHTTP(dmgs("1.0.5"))
    new = dict(LAST, version=new_version)
    odd = [new, {"version": old_version, "file": "BerryDB-1.0.5.dmg", "path": "x"}]
    saved_tempdir, tempfile.tempdir = tempfile.tempdir, tmp
    try:
        result = upload_release.generate_deltas(http.downloads(), new_app, new, odd,
                                               pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
    finally:
        tempfile.tempdir = saved_tempdir
    escaped = sorted(p.name for p in pathlib.Path(tmp).iterdir() if p.name.startswith("escaped"))
    check(f"{label} version with a path is skipped without a request",
          result == [] and http.requested == [] and escaped == [],
          f"got {result}, requested {http.requested}, created {escaped}")

# 11. BinaryDelta itself is unavailable (exit code 2, per build-delta.sh):
#     every remaining candidate is abandoned rather than retried one-by-one --
#     the tool being missing is a global fact, not a per-pair one.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp, build_delta_rc=2)
new_app = make_new_app(tmp)
http = FakeHTTP(dmgs("1.0.5", "1.0.3"))
result = upload_release.generate_deltas(http.downloads(), new_app, LAST, FULL_HISTORY,
                                       pathlib.Path(tmp) / "deltas", scripts_dir=scripts_dir)
check("BinaryDelta unavailable: no deltas produced", result == [], f"got {result}")
check("BinaryDelta unavailable: abandons the whole run after the first failure, doesn't retry every candidate",
      len(http.requested) <= 1, f"requested: {http.requested}")

# 12. sparkle:deltaFrom must name the old release's build, not its short
#     version. Sparkle 2.11.0 picks a delta with
#     appcastItem.deltaUpdates[host.version] (SUAppcastDriver.m), and
#     host.version is CFBundleVersion, which make_app.sh sets to BUILD and
#     build_appcast writes as sparkle:version. A short version there matches
#     no installed copy, so no client would ever apply the delta.
tmp = tempfile.mkdtemp()
scripts_dir = make_stub_scripts(tmp)
new_app = make_new_app(tmp)
http = FakeHTTP({f"{BASE}/BerryDB-1.0.5.dmg": b"old-dmg-1.0.5"})
built_last = dict(LAST, build="202612010000", length=11)
built_history = [built_last, {"version": "1.0.5", "build": "202611010000",
                              "file": "BerryDB-1.0.5.dmg", "path": "dist/BerryDB-1.0.5.dmg", "length": 13}]
result = upload_release.generate_deltas(http.downloads(), new_app, built_last, built_history,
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


os.environ["DOWNLOAD_BASE_URL"] = BASE

# 13. prepare --local (the dry run): no network at all, the tracked history, no deltas.
root = release_tree()
staging = root / "dist" / "appcast"
plan = upload_release.prepare(staging, local=True)
check("prepare --local takes the history from the tracked seed",
      [r["version"] for r in plan["history"]] == ["1.0.6", "1.0.5"], f"got {plan['history']}")
check("prepare --local builds no delta", plan["deltas"] == [], f"got {plan['deltas']}")
check("prepare writes plan.json", (staging / "plan.json").exists(), "no plan.json")

# 14. prepare reads the published history over HTTPS, with no R2 client and
#     no credential.
root = release_tree()
staging = root / "dist" / "appcast"
http = FakeHTTP({f"{BASE}/releases.json": json.dumps(SIGNED_HISTORY[1:]).encode()})
plan = upload_release.prepare(staging, local=False, downloads=http.downloads())
check("prepare reads only under the download base URL",
      http.requested and all(u.startswith(BASE + "/") for u in http.requested), f"requested: {http.requested}")
check("prepare records the merged history in the plan",
      [r["version"] for r in plan["history"]] == ["1.0.6", "1.0.5"], f"got {plan['history']}")

# 14b. A history that cannot be read stops prepare without a plan, so the
#      signing step has nothing to sign and publish nothing to upload.
failing_root = release_tree()
failing_staging = failing_root / "dist" / "appcast"
http = FakeHTTP(errors={f"{BASE}/releases.json": urllib.error.HTTPError(
    f"{BASE}/releases.json", 502, "Bad Gateway", {}, None)})
check("prepare fails when the history cannot be read",
      raises(lambda: upload_release.prepare(failing_staging, local=False, downloads=http.downloads()), OSError),
      "no error")
check("a failed prepare leaves no plan.json", not (failing_staging / "plan.json").exists(), "plan.json written")
root = release_tree()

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

# 22b. The history prepare read over HTTPS must be the one R2 holds. A CDN
#      that served an older releases.json, or a 404 from a wrong base URL that
#      made prepare seed from the tracked file, would otherwise write a short
#      history back to R2 and publish a feed without those releases.
s3 = FakeS3({"releases.json": json.dumps(SIGNED_HISTORY[1:] + [
    {"version": "1.0.4", "build": "4", "file": "BerryDB-1.0.4.dmg", "length": 9, "edSignature": "sig104"}]).encode()})
try:
    upload_release.publish(s3, "bucket", staging, verify=stand_in_verifier(True))
    refused = False
except SystemExit:
    refused = True
check("publish refuses a plan whose history is not the one on R2", refused and s3.writes == [],
      f"refused={refused} writes={s3.writes}")
s3 = FakeS3({"releases.json": json.dumps(SIGNED_HISTORY[1:]).encode()})
upload_release.publish(s3, "bucket", staging, verify=stand_in_verifier(True))
check("publish accepts a plan whose history matches R2's", s3.writes[-1] == "appcast.xml", f"writes: {s3.writes}")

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

# 24. render reads nothing from deploy/.env: locally that file holds the R2
#     credentials, and render runs in the signing step.
root = release_tree()
(root / "deploy" / ".env").write_text("R2_SECRET_ACCESS_KEY=from-dot-env\nDOWNLOAD_BASE_URL=https://dl.example.com\n")
os.environ.pop("R2_SECRET_ACCESS_KEY", None)
upload_release.prepare(root / "dist" / "appcast", local=True)
saved_argv = sys.argv
sys.argv = ["upload-release.py", "--staging", str(root / "dist" / "appcast"), "render", str(root / "out.xml")]
try:
    upload_release.main()
finally:
    sys.argv = saved_argv
check("render does not load deploy/.env",
      (root / "out.xml").exists() and "R2_SECRET_ACCESS_KEY" not in os.environ,
      f"R2_SECRET_ACCESS_KEY={os.environ.get('R2_SECRET_ACCESS_KEY')!r}")

# 25. prepare takes only DOWNLOAD_BASE_URL from deploy/.env, so the R2
#     credentials there never reach it or the scripts it runs.
root = release_tree()
(root / "deploy" / ".env").write_text("R2_SECRET_ACCESS_KEY=from-dot-env\nDOWNLOAD_BASE_URL=https://dl.example.com\n")
os.environ.pop("R2_SECRET_ACCESS_KEY", None)
os.environ.pop("DOWNLOAD_BASE_URL", None)
sys.argv = ["upload-release.py", "--staging", str(root / "dist" / "appcast"), "prepare", "--local"]
try:
    upload_release.main()
finally:
    sys.argv = saved_argv
check("prepare reads DOWNLOAD_BASE_URL from deploy/.env and nothing else",
      os.environ.get("DOWNLOAD_BASE_URL") == "https://dl.example.com" and "R2_SECRET_ACCESS_KEY" not in os.environ,
      f"DOWNLOAD_BASE_URL={os.environ.get('DOWNLOAD_BASE_URL')!r}, "
      f"R2_SECRET_ACCESS_KEY={os.environ.get('R2_SECRET_ACCESS_KEY')!r}")
os.environ["DOWNLOAD_BASE_URL"] = BASE

# 26. publish purges releases.json with the feed: prepare reads it through
#     the CDN, and publish refuses a plan built from a stale cached copy.
purged = []
saved_purge = upload_release.purge_cache
upload_release.purge_cache = purged.extend
try:
    upload_release.publish(FakeS3(), "bucket", staging, verify=stand_in_verifier(True))
finally:
    upload_release.purge_cache = saved_purge
check("publish purges releases.json from the CDN", f"{BASE}/releases.json" in purged, f"purged: {purged}")

print()
if FAILURES:
    print(f"{len(FAILURES)} test(s) failed.")
    sys.exit(1)
print("All upload-release tests passed.")
