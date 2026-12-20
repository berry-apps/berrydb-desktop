#!/usr/bin/env python3
"""Publish a BerryDB release to Cloudflare R2 with a signed Sparkle appcast.

Three subcommands, run in order (`make upload` runs all three with
scripts/sign-appcast.sh between them; release.yml runs each in a step of its
own, so the Sparkle private key never shares a step's environment with the R2
credentials, and boto3 is installed only after the signing step):

  prepare   reads deploy/last-release.json (written by deploy/release.sh), and
            the release history and the older DMGs over HTTPS from
            DOWNLOAD_BASE_URL, where publish put them and clients download
            them; builds binary deltas against older releases and writes
            dist/appcast/plan.json. Standard library only, and no credential.
            With --local it reads nothing over the network: the history is the
            tracked deploy/releases.json and no delta is built. The release
            workflow never passes it, dry runs included; the signing tests
            do.
  render    turns plan.json and the delta signatures into appcast.xml.
            Standard library only, and reads nothing from deploy/.env, so the
            signing step runs it with neither boto3 nor a credential.
  publish   refuses an appcast.xml whose signature does not verify with
            SU_PUBLIC_ED_KEY, or a plan whose history is not the one in R2,
            then uploads the DMG, the deltas and the history, keeps the live
            feed as appcast.prev.xml, uploads the signed feed and purges the
            CDN cache. Needs boto3 (see requirements.in; install the
            hash-locked requirements.txt).

The history lives in releases.json IN R2, which is the source of truth for the
appcast. The tracked deploy/releases.json only seeds the very first run and is
frozen after that — editing it changes nothing. Secrets come from deploy/.env
(gitignored) — see deploy/.env.example.

Nothing here holds the Sparkle private key. The DMG's EdDSA signature is
produced by release.sh and carried in last-release.json; the deltas and the
feed are signed by scripts/sign-appcast.sh.
"""
from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from xml.sax.saxutils import escape

ROOT = Path(__file__).resolve().parent.parent
DEPLOY = ROOT / "deploy"
SCRIPTS = ROOT / "scripts"

# Sparkle's own generate_appcast tool defaults to building binary deltas from
# only the most recent 5 versions up to the latest one (DEFAULT_MAXIMUM_DELTAS
# in generate_appcast/main.swift, sparkle-project/Sparkle @ 2.x — checked
# 2026-09), not the entire release history. We don't use generate_appcast (see
# build_appcast's docstring for why), but there's no reason to pick a
# different number than the tool designed for this: an appcast is re-fetched
# on every launch, and an unbounded fan of stale deltas nobody will ever apply
# just grows that download and the count of extra files kept on R2 forever,
# for versions almost nobody is still running.
DELTA_WINDOW = 5

# Everything prepare hands to the signing step and the signing step hands to
# publish. Under dist/, which is not tracked.
STAGING = ROOT / "dist" / "appcast"
PLAN_NAME = "plan.json"
DELTAS_DIR_NAME = "deltas"
# One "<delta file name>\t<signature>" line per delta, written by
# scripts/sign-appcast.sh.
DELTA_SIGNATURES_NAME = "delta-signatures.tsv"
APPCAST_NAME = "appcast.xml"
APPCAST_KEY = "appcast.xml"
# The feed that was live before this release, for rollback: deploy/README.md
# says how to restore it.
PREVIOUS_APPCAST_KEY = "appcast.prev.xml"
FEED_VERIFIER = SCRIPTS / "sparkle-feed-signature.swift"

# prepare reads over HTTPS what publish wrote to the bucket. The timeout
# applies to each connect and read, not to a whole DMG download. The
# User-Agent names this client instead of urllib's default.
HTTP_TIMEOUT = 60
USER_AGENT = "berrydb-release-prepare"
# What publish uploads is named BerryDB-<version>.dmg, BerryDB-<a>-<b>.delta or
# releases.json. Every name prepare requests or creates on disk must match:
# the file it fetches, and the extracted app and the delta it names after the
# versions in the history. A delta's name is also its key on R2.
_BARE_NAME = re.compile(r"[A-Za-z0-9][A-Za-z0-9._-]*")


def load_env(only: set[str] | None = None) -> None:
    """Set the variables deploy/.env holds, or only those named in `only`,
    unless the environment already has them."""
    env = DEPLOY / ".env"
    if not env.exists():
        return
    for line in env.read_text().splitlines():
        line = line.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, _, value = line.partition("=")
        if only is None or key.strip() in only:
            os.environ.setdefault(key.strip(), value.strip())


def require(name: str) -> str:
    value = os.environ.get(name)
    if not value:
        sys.exit(f"✗ Missing required env: {name} (set it in .env)")
    return value


def r2_client():
    import boto3  # deferred so --help works without the dep

    account = require("R2_ACCOUNT_ID")
    return boto3.client(
        "s3",
        endpoint_url=f"https://{account}.r2.cloudflarestorage.com",
        aws_access_key_id=require("R2_ACCESS_KEY_ID"),
        aws_secret_access_key=require("R2_SECRET_ACCESS_KEY"),
        region_name="auto",
    )


HISTORY_KEY = "releases.json"


class _HttpsOnlyRedirects(urllib.request.HTTPRedirectHandler):
    """Follows a redirect only to another https:// URL.

    The stock handler follows a redirect to http:// or ftp:// as well
    (HTTPRedirectHandler.http_error_302, Python 3.12.16), so one CDN rule
    answering with such a redirect would serve the history, or an old DMG that
    prepare then mounts, over plain HTTP. The refusal is an HTTPError with the
    redirect's 3xx code: read() treats only a 404 as no history, so a refused
    redirect stops prepare instead of seeding from the tracked file.
    """

    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise urllib.error.HTTPError(
                newurl, code, f"{msg} - refusing a redirect to a non-https URL: {newurl}", headers, fp)
        return super().redirect_request(req, fp, code, msg, headers, newurl)


class PublicDownloads:
    """Reads files publish put in the bucket, over HTTPS from the download
    base URL, with the standard library and no credential.

    `urlopen` defaults to an opener that follows redirects only to https://
    URLs; the tests pass a stand-in.
    """

    def __init__(self, base_url: str, urlopen=None):
        if not base_url.startswith("https://"):
            sys.exit(f"✗ DOWNLOAD_BASE_URL must be an https:// URL, got {base_url!r}")
        self.base = base_url.rstrip("/")
        # A subclass of HTTPRedirectHandler passed to build_opener replaces
        # the stock one.
        self._urlopen = urlopen or urllib.request.build_opener(_HttpsOnlyRedirects).open

    def _open(self, name: str):
        if not _BARE_NAME.fullmatch(name):
            raise ValueError(f"not a bare file name: {name!r}")
        request = urllib.request.Request(f"{self.base}/{urllib.parse.quote(name)}",
                                         headers={"User-Agent": USER_AGENT})
        return self._urlopen(request, timeout=HTTP_TIMEOUT)

    def read(self, name: str) -> bytes | None:
        """The file's bytes, or None when the server answers 404. Any other
        status or a network error raises."""
        try:
            with self._open(name) as response:
                return response.read()
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                return None
            raise

    def download(self, name: str, dest: Path) -> None:
        """Stream the file to dest. On any failure dest is removed, so a
        partial download is never diffed."""
        try:
            with self._open(name) as response, dest.open("wb") as out:
                shutil.copyfileobj(response, out, 1 << 20)
        except BaseException:
            dest.unlink(missing_ok=True)
            raise


def _history_or_seed(body: bytes | None, where: str) -> list[dict]:
    """The release history from `body`, or the tracked seed when there is none.

    R2 holds the history because a CI runner's checkout is whatever main holds:
    merging into the tracked file and letting the VM be destroyed would drop
    every intermediate version from the appcast, silently. The tracked
    deploy/releases.json seeds the very first run and is frozen after that.
    """
    if body is None:
        local = DEPLOY / HISTORY_KEY
        if local.exists():
            print(f"• No {HISTORY_KEY} at {where} yet — seeding from the tracked copy")
            return json.loads(local.read_text())
        print(f"• No {HISTORY_KEY} at {where} and none tracked — starting a new history")
        return []
    history = json.loads(body)
    if not isinstance(history, list):
        sys.exit(f"✗ {HISTORY_KEY} at {where} is not a JSON list")
    return history


def merge_history(last: dict, history: list[dict]) -> list[dict]:
    """`last` first, then every other release in `history` (deduplicated by version)."""
    return [last] + [r for r in history if r.get("version") != last["version"]]


def merge_release(downloads: PublicDownloads) -> dict:
    """Merge last-release.json into the published history (newest first, deduped).

    Only a 404 counts as no history yet. Any other status or a network error
    raises: seeding from the tracked file then would drop every release
    published since the seed. publish checks the result against R2 before it
    writes it back, after the files it lists are on R2.
    """
    last = json.loads((DEPLOY / "last-release.json").read_text())
    body = downloads.read(HISTORY_KEY)
    return {"last": last, "history": merge_history(last, _history_or_seed(body, downloads.base))}


def _r2_history(s3, bucket: str) -> list[dict]:
    try:
        body = s3.get_object(Bucket=bucket, Key=HISTORY_KEY)["Body"].read()
    except s3.exceptions.NoSuchKey:
        body = None
    return _history_or_seed(body, f"r2://{bucket}")


def write_history(s3, bucket: str, history: list[dict]) -> None:
    s3.put_object(
        Bucket=bucket,
        Key=HISTORY_KEY,
        Body=(json.dumps(history, indent=2) + "\n").encode(),
        ContentType="application/json",
        CacheControl="no-cache",
    )


class _BinaryDeltaUnavailable(Exception):
    """BinaryDelta isn't available at all — a fact about the environment, not
    about any one version pair. Raised to stop trying further candidates
    instead of repeating the same failure for each one."""


def _build_one_delta(
    downloads: PublicDownloads, scripts_dir: Path, work_dir: Path, deltas_dir: Path, new_app: Path,
    old: dict, last: dict,
) -> dict:
    old_file = old["file"]
    app_name = f"old-{old['version']}.app"
    delta_name = f"BerryDB-{old['version']}-{last['version']}.delta"
    for name in (old_file, app_name, delta_name):
        if not _BARE_NAME.fullmatch(name):
            raise ValueError(f"not a bare file name: {name!r}")
    old_dmg = work_dir / old_file
    downloads.download(old_file, old_dmg)
    # The history records the size publish uploaded. A copy of another size is
    # stale or cut short, and a delta from it would not apply on any client.
    if "length" in old and old_dmg.stat().st_size != int(old["length"]):
        raise RuntimeError(f"{old_file} is {old_dmg.stat().st_size} bytes; the history records {old['length']}")

    old_app = work_dir / app_name
    extract = subprocess.run(
        [str(scripts_dir / "extract-app-from-dmg.sh"), str(old_dmg), str(old_app)],
        capture_output=True, text=True,
    )
    if extract.returncode != 0:
        raise RuntimeError(f"could not extract .app from {old_file}: {extract.stderr.strip()}")

    delta_path = deltas_dir / delta_name
    built = subprocess.run(
        [str(scripts_dir / "build-delta.sh"), str(old_app), str(new_app), str(delta_path)],
        capture_output=True, text=True,
    )
    if built.returncode == 2:
        raise _BinaryDeltaUnavailable(built.stderr.strip())
    if built.returncode != 0:
        delta_path.unlink(missing_ok=True)
        raise RuntimeError(f"BinaryDelta failed for {old['version']} -> {last['version']}: {built.stderr.strip()}")

    # Sparkle 2.11.0 picks a delta with appcastItem.deltaUpdates[host.version]
    # (SUAppcastDriver.m, deltaUpdateFromAppcastItem:hostVersion:), and
    # host.version is the installed copy's CFBundleVersion (SUHost.m), which
    # make_app.sh sets to the build number. deltaFrom therefore carries the old
    # release's build, the value build_appcast writes as its sparkle:version;
    # the short version would match no installed copy.
    return {"deltaFrom": str(old.get("build", old["version"])), "file": delta_name, "length": delta_path.stat().st_size}


def generate_deltas(
    downloads: PublicDownloads, new_app: Path, last: dict, history: list[dict], deltas_dir: Path,
    scripts_dir: Path = SCRIPTS,
) -> list[dict]:
    """Build binary deltas from up to DELTA_WINDOW versions preceding `last` to
    `last` itself, into deltas_dir. Returns their records (deltaFrom, file,
    length) for the plan. Signing them is scripts/sign-appcast.sh's job and
    uploading them publish's.

    Never raises: a delta that can't be built (old DMG missing or failing to
    download, BinaryDelta unavailable or failing, the source .app
    unreconstructable) is
    logged and skipped. Deltas are strictly additive on top of the full-DMG
    item, which is what every client without a matching delta falls back to.
    A delta that was built but cannot be signed is a different matter: that
    fails the signing step, because it means the key or sign_update is broken.
    """
    if not new_app.is_dir():
        print(f"• Skipping deltas ({new_app} not found — nothing to diff the old versions against)")
        return []

    candidates = [r for r in history if r["version"] != last["version"]][:DELTA_WINDOW]
    deltas = []
    if not candidates:
        return deltas

    deltas_dir.mkdir(parents=True, exist_ok=True)
    work_dir = Path(tempfile.mkdtemp(prefix="berrydb-delta-"))
    try:
        for old in candidates:
            if not old.get("file", "").endswith(".dmg"):
                print(f"• Skipping delta from {old['version']} (not a .dmg release)")
                continue
            try:
                deltas.append(_build_one_delta(downloads, scripts_dir, work_dir, deltas_dir, new_app, old, last))
            except _BinaryDeltaUnavailable as exc:
                print(f"• Skipping all remaining deltas (BinaryDelta unavailable): {exc}")
                break
            except Exception as exc:  # noqa: BLE001 - a delta failure must never fail the release
                print(f"• Skipping delta from {old['version']}: {exc}")
    finally:
        shutil.rmtree(work_dir, ignore_errors=True)
    return deltas


def _quoted(value: str) -> str:
    return escape(value, {chr(34): "&quot;"})


def build_appcast(history: list[dict], download_base: str, deltas_by_version: dict[str, list[dict]] | None = None) -> str:
    """Render the Sparkle appcast. Not generate_appcast — see the module
    docstring for why this project writes the XML itself.

    deltas_by_version maps a release's version string to the list of delta
    records generate_deltas produced for it (each: deltaFrom, file, length,
    edSignature). In practice only the newest release in `history` ever has
    entries here — see generate_deltas — but any version present here gets a
    <sparkle:deltas> block, so an older entry that already has one (e.g. a
    rebuild of a stale appcast.xml) is preserved rather than special-cased.
    """
    deltas_by_version = deltas_by_version or {}
    items = []
    for r in history:
        url = f"{download_base.rstrip('/')}/{r['file']}"
        # Sparkle 2 installs from a .dmg or a .zip; set the enclosure type so the
        # feed is explicit about which.
        mime = "application/x-apple-diskimage" if r["file"].endswith(".dmg") else "application/octet-stream"
        sig = f' sparkle:edSignature="{_quoted(r["edSignature"])}"' if r.get("edSignature") else ""

        deltas_block = ""
        version_deltas = deltas_by_version.get(r["version"]) or []
        if version_deltas:
            delta_enclosures = []
            for d in version_deltas:
                delta_url = f"{download_base.rstrip('/')}/{d['file']}"
                delta_sig = f' sparkle:edSignature="{_quoted(d["edSignature"])}"' if d.get("edSignature") else ""
                delta_enclosures.append(
                    f'        <enclosure url="{escape(delta_url)}" '
                    f'sparkle:deltaFrom="{_quoted(d["deltaFrom"])}" '
                    f'length="{int(d["length"])}" type="application/octet-stream"{delta_sig} />'
                )
            deltas_block = "\n      <sparkle:deltas>\n" + "\n".join(delta_enclosures) + "\n      </sparkle:deltas>"

        items.append(f"""    <item>
      <title>Version {escape(r['version'])}</title>
      <pubDate>{escape(r.get('pubDate', ''))}</pubDate>
      <sparkle:version>{escape(str(r.get('build', r['version'])))}</sparkle:version>
      <sparkle:shortVersionString>{escape(r['version'])}</sparkle:shortVersionString>
      <sparkle:minimumSystemVersion>{escape(r.get('minimumSystemVersion', '15.0'))}</sparkle:minimumSystemVersion>
      <enclosure url="{escape(url)}" length="{int(r['length'])}" type="{mime}"{sig} />{deltas_block}
    </item>""")
    return f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
  <channel>
    <title>BerryDB</title>
    <link>{escape(download_base.rstrip('/'))}/appcast.xml</link>
    <description>BerryDB updates</description>
    <language>en</language>
{chr(10).join(items)}
  </channel>
</rss>
"""


def purge_cache(urls: list[str]) -> None:
    zone = os.environ.get("CF_ZONE_ID")
    token = os.environ.get("CF_API_TOKEN")
    if not (zone and token):
        print("• Skipping CDN purge (CF_ZONE_ID / CF_API_TOKEN not set)")
        return
    body = json.dumps({"files": urls}).encode()
    req = urllib.request.Request(
        f"https://api.cloudflare.com/client/v4/zones/{zone}/purge_cache",
        data=body,
        method="POST",
        headers={"Authorization": f"Bearer {token}", "Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req) as resp:
        ok = json.load(resp).get("success")
        print(f"• CDN purge: {'ok' if ok else 'FAILED'}")


def _latest_key(last: dict) -> str:
    # A stable "always latest" alias for direct-download links (e.g. the
    # website's download button), uploaded ALONGSIDE the versioned object —
    # never replacing it. Sparkle's appcast items each carry a
    # signature/length tied to their OWN versioned filename (build_appcast
    # above); collapsing every release onto one shared key would leave every
    # older appcast entry pointing at content whose signature no longer
    # matches, and a user mid-download during a release could get served a
    # half-old/half-new file if a fixed key were the ONLY one ever written.
    return f"BerryDB-latest{Path(last['file']).suffix}"


def prepare(staging: Path, *, local: bool, downloads: PublicDownloads | None = None) -> dict:
    """Write staging/plan.json and staging/deltas/. Holds no credential and
    writes nothing but the staging directory."""
    download_base = require("DOWNLOAD_BASE_URL")
    if staging.exists():
        shutil.rmtree(staging)
    staging.mkdir(parents=True)

    if local:
        # Nothing is read over the network, so the history is the tracked
        # seed and there is nothing to diff against. scripts/test-appcast-signing.sh
        # uses this to render a feed without a download base that serves
        # anything.
        last = json.loads((DEPLOY / "last-release.json").read_text())
        tracked = DEPLOY / HISTORY_KEY
        seed = json.loads(tracked.read_text()) if tracked.exists() else []
        history, deltas = merge_history(last, seed), []
    else:
        downloads = downloads or PublicDownloads(download_base)
        merged = merge_release(downloads)
        last, history = merged["last"], merged["history"]
        deltas = []

    artifact = ROOT / last["path"]
    if not artifact.exists():
        sys.exit(f"✗ Release artifact missing: {artifact} (run deploy/release.sh first)")

    if not local:
        # Deltas are pure optimization on top of the full-DMG item. generate_deltas
        # already catches per-pair failures internally; this catches anything else
        # (e.g. a scripts/ helper missing outright) so a bug in delta generation
        # degrades to "no deltas this release" instead of an unpublished release.
        try:
            deltas = generate_deltas(downloads, ROOT / "dist" / "BerryDB.app", last, history,
                                     staging / DELTAS_DIR_NAME)
        except Exception as exc:  # noqa: BLE001 - see comment above
            print(f"• Skipping deltas entirely: {exc}")
            deltas = []

    plan = {
        "downloadBase": download_base,
        "last": last,
        "history": history,
        "deltas": deltas,
        "latestKey": _latest_key(last),
    }
    (staging / PLAN_NAME).write_text(json.dumps(plan, indent=2) + "\n")
    print(f"• Prepared {staging / PLAN_NAME}: {len(history)} releases, {len(deltas)} deltas to sign")
    return plan


def _read_delta_signatures(staging: Path) -> dict[str, str]:
    path = staging / DELTA_SIGNATURES_NAME
    if not path.exists():
        return {}
    signatures = {}
    for line in path.read_text().splitlines():
        if not line.strip():
            continue
        name, _, sig = line.partition("\t")
        signatures[name] = sig.strip()
    return signatures


def render(staging: Path, output: Path) -> None:
    """Write the unsigned appcast from plan.json and the delta signatures.

    Every delta in the plan must have a signature: one that does not was built
    and then not signed, and a feed carrying it unsigned would be refused by
    the client, so this stops rather than drop it quietly.
    """
    plan = json.loads((staging / PLAN_NAME).read_text())
    signatures = _read_delta_signatures(staging)
    deltas = []
    for d in plan["deltas"]:
        sig = signatures.get(d["file"], "")
        if not sig:
            sys.exit(f"✗ Delta {d['file']} has no signature; refusing to render the appcast")
        deltas.append({**d, "edSignature": sig})
    unsigned = [r["version"] for r in plan["history"] if not r.get("edSignature")]
    if unsigned:
        sys.exit(f"✗ Releases without an edSignature: {', '.join(unsigned)}; refusing to render the appcast")
    deltas_by_version = {plan["last"]["version"]: deltas} if deltas else {}
    output.write_text(build_appcast(plan["history"], plan["downloadBase"], deltas_by_version))


def verify_feed(data: bytes) -> None:
    """Exit unless `data` is a feed signed with SU_PUBLIC_ED_KEY whose every
    enclosure carries an edSignature (scripts/sparkle-feed-signature.swift)."""
    require("SU_PUBLIC_ED_KEY")
    result = subprocess.run(["swift", str(FEED_VERIFIER), "verify-feed", "-"], input=data, capture_output=True)
    if result.returncode != 0:
        sys.exit(f"✗ Refusing to publish appcast.xml: {result.stderr.decode(errors='replace').strip()}")
    print(f"• {result.stdout.decode(errors='replace').strip()}")


def publish(s3, bucket: str, staging: Path, verify=verify_feed) -> None:
    """Upload what prepare planned and the signing step signed.

    The feed and the history are checked before anything is written, and the
    feed goes up last, so a failure at any point leaves the live feed pointing
    only at files that are already on R2. A rerun uploads the same objects
    again.
    """
    plan = json.loads((staging / PLAN_NAME).read_text())
    last, history, download_base = plan["last"], plan["history"], plan["downloadBase"].rstrip("/")
    latest_key = plan["latestKey"]

    signed = staging / APPCAST_NAME
    if not signed.exists():
        sys.exit(f"✗ {signed} not found: run scripts/sign-appcast.sh first")
    # The bytes uploaded below are these bytes, read back from the signed file.
    appcast = signed.read_bytes()
    verify(appcast)
    if f"{download_base}/{last['file']}".encode() not in appcast:
        sys.exit(f"✗ Refusing to publish appcast.xml: it does not list {last['file']}")
    # prepare read the history over HTTPS, through the CDN, and treated a 404
    # as no history. R2 is the source of truth: a stale cached copy, or a 404
    # from a wrong DOWNLOAD_BASE_URL, would otherwise write a history missing
    # releases back to R2 and publish a feed without them.
    if merge_history(last, _r2_history(s3, bucket)) != history:
        sys.exit(f"✗ Refusing to publish: the history in the plan is not {HISTORY_KEY} in r2://{bucket} "
                 "with this release merged in; run prepare again")

    artifact = ROOT / last["path"]
    if not artifact.exists():
        sys.exit(f"✗ Release artifact missing: {artifact} (run deploy/release.sh first)")
    for d in plan["deltas"]:
        if not (staging / DELTAS_DIR_NAME / d["file"]).exists():
            sys.exit(f"✗ Delta {d['file']} is in the appcast but missing from {staging / DELTAS_DIR_NAME}")

    print(f"▸ Uploading {last['file']} → r2://{bucket}/")
    s3.upload_file(str(artifact), bucket, last["file"], ExtraArgs={"ContentType": "application/octet-stream"})
    print(f"▸ Uploading {latest_key} → r2://{bucket}/")
    s3.upload_file(str(artifact), bucket, latest_key, ExtraArgs={"ContentType": "application/octet-stream"})

    # LGPL 6(a)/6(d): the source of the exact FreeTDS version we ship has to be
    # offered from the same place as the download, so it goes to R2 beside the DMG.
    version_file = DEPLOY / "freetds-version.txt"
    if version_file.exists():
        freetds_version = version_file.read_text().strip()
        tarball = ROOT / "dist" / f"freetds-{freetds_version}.tar.bz2"
        if tarball.exists():
            print(f"▸ Uploading {tarball.name} → r2://{bucket}/")
            s3.upload_file(str(tarball), bucket, tarball.name,
                           ExtraArgs={"ContentType": "application/x-bzip2"})
        elif os.environ.get("CI"):
            # Fatal under automation: a release whose licence obligation quietly
            # went unmet is not something to discover from a log nobody read.
            sys.exit(f"✗ Missing {tarball} — LGPL source offer would not be published")
        else:
            print(f"• Skipping FreeTDS source upload ({tarball.name} not built)")

    for d in plan["deltas"]:
        print(f"▸ Uploading {d['file']} → r2://{bucket}/")
        s3.upload_file(str(staging / DELTAS_DIR_NAME / d["file"]), bucket, d["file"],
                       ExtraArgs={"ContentType": "application/octet-stream"})

    write_history(s3, bucket, history)

    try:
        live = s3.get_object(Bucket=bucket, Key=APPCAST_KEY)["Body"].read()
    except s3.exceptions.NoSuchKey:
        live = None
    # Only a feed from before this release is worth keeping. On a rerun the
    # live feed already lists this release, either byte for byte or, after a
    # rerun of the whole job rebuilt and re-signed the DMG, with other bytes;
    # copying it would overwrite the copy of the feed that was live before.
    release_url = f"{download_base}/{last['file']}".encode()
    if live is not None and live != appcast and release_url not in live:
        print(f"▸ Keeping the live feed as {PREVIOUS_APPCAST_KEY}")
        s3.put_object(Bucket=bucket, Key=PREVIOUS_APPCAST_KEY, Body=live,
                      ContentType="application/xml", CacheControl="no-cache")

    print("▸ Uploading appcast.xml")
    s3.put_object(Bucket=bucket, Key=APPCAST_KEY, Body=appcast,
                  ContentType="application/xml", CacheControl="max-age=300")

    # releases.json too: the next prepare reads it through the CDN, and the
    # history check above refuses a plan built from a stale cached copy.
    purge_cache([
        f"{download_base}/appcast.xml",
        f"{download_base}/{last['file']}",
        f"{download_base}/{latest_key}",
        f"{download_base}/{HISTORY_KEY}",
    ])
    print(f"✓ Published BerryDB {last['version']}: {download_base}/{last['file']}")
    print(f"  Latest alias: {download_base}/{latest_key}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--staging", type=Path, default=STAGING, help=f"default: {STAGING}")
    sub = parser.add_subparsers(dest="command", required=True)
    prep = sub.add_parser("prepare", help="build deltas and the plan; reads over HTTPS, no credential")
    prep.add_argument("--local", action="store_true", help="no network at all: tracked history, no deltas")
    rend = sub.add_parser("render", help="write the unsigned appcast (standard library only)")
    rend.add_argument("output", type=Path)
    sub.add_parser("publish", help="verify the signed appcast and upload everything")
    args = parser.parse_args()

    if args.command == "render":
        # Runs in the signing step, which holds no R2 or Cloudflare
        # credential; locally deploy/.env holds the R2 ones.
        render(args.staging, args.output)
    elif args.command == "prepare":
        # Locally deploy/.env holds the R2 credentials; prepare needs none, and
        # the extraction and delta scripts it runs inherit its environment.
        load_env(only={"DOWNLOAD_BASE_URL"})
        prepare(args.staging, local=args.local)
    else:
        load_env()
        publish(r2_client(), require("R2_BUCKET"), args.staging)


if __name__ == "__main__":
    main()
