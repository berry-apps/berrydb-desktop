#!/usr/bin/env python3
"""Vendor package/dist/mermaid.min.js of one mermaid release from the npm
registry, after checking that the registry published that tarball and that
the mermaid-js/mermaid release workflow built it.

    scripts/vendor-mermaid.py 11.17.2

Steps, each fatal on failure:

1. Read the release's metadata from the registry. The tarball must be the
   registry's own URL for that release.
2. Check the registry's ECDSA signature over "mermaid@<version>:<integrity>"
   with a current key from the registry's key list
   (https://docs.npmjs.com/about-registry-signatures). openssl does the
   check; nothing from the package runs.
3. Download the tarball and compare its SHA-512 with the integrity value.
4. Read the release's SLSA provenance attestation
   (https://docs.npmjs.com/generating-provenance-statements): its subject
   must be this release with the tarball's SHA-512, and the build must come
   from a workflow of https://github.com/mermaid-js/mermaid. The Sigstore
   signature over the attestation is not checked here; `npm audit
   signatures` checks it in a project that installs the package.
5. Extract only package/dist/mermaid.min.js, as a regular file.
6. Write it over Packages/BerryUI/Sources/Resources/mermaid.min.js and
   update the version, source, integrity and sha256 lines of
   mermaid-version.txt beside it, keeping the comment header.

Nothing is written unless every check passes. The license notice,
deploy/third-party-notices/NOTICE-Mermaid.txt, lists the packages bundled
into the file per release; scripts/third-party/generate-notices.py
--update-mermaid writes it afterwards, and MermaidVendoredScriptTests fails
until it has.

Standard library and the openssl command only. --registry and --root exist
for scripts/test_vendor_mermaid.py, which runs this script against a
registry written to a temporary directory.
"""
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
import tempfile
import urllib.request

PACKAGE = "mermaid"
MEMBER = "package/dist/mermaid.min.js"
SOURCE_REPOSITORY = "https://github.com/mermaid-js/mermaid"
SLSA_PROVENANCE = "https://slsa.dev/provenance/v1"
SCRIPT_PATH = "Packages/BerryUI/Sources/Resources/mermaid.min.js"
RECORD_PATH = "Packages/BerryUI/Sources/Resources/mermaid-version.txt"
VERSION = re.compile(r"^\d+\.\d+\.\d+$")


class VendorError(Exception):
    pass


def fetch(url):
    with urllib.request.urlopen(url, timeout=60) as response:
        return response.read()


def fetch_json(url):
    try:
        return json.loads(fetch(url))
    except ValueError as error:
        raise VendorError(f"{url} is not JSON: {error}")


def check_signature(registry, version, integrity, signatures):
    keys = {key["keyid"]: key for key in fetch_json(f"{registry}/-/npm/v1/keys").get("keys", [])}
    message = f"{PACKAGE}@{version}:{integrity}".encode()
    with tempfile.TemporaryDirectory() as scratch:
        scratch = pathlib.Path(scratch)
        (scratch / "message").write_bytes(message)
        for signature in signatures:
            key = keys.get(signature.get("keyid"))
            if key is None:
                continue
            pem = "-----BEGIN PUBLIC KEY-----\n" + key["key"] + "\n-----END PUBLIC KEY-----\n"
            (scratch / "key.pem").write_text(pem)
            (scratch / "signature").write_bytes(base64.b64decode(signature["sig"]))
            result = subprocess.run(
                ["openssl", "dgst", "-sha256", "-verify", str(scratch / "key.pem"),
                 "-signature", str(scratch / "signature"), str(scratch / "message")],
                capture_output=True,
            )
            if result.returncode == 0:
                return key["keyid"]
    raise VendorError(f"no registry signature over {message.decode()} verifies with a published key")


def check_provenance(registry_metadata, version, digest_hex):
    attestations = registry_metadata.get("dist", {}).get("attestations", {})
    url = attestations.get("url")
    if not url:
        raise VendorError(f"{PACKAGE}@{version} publishes no attestations")
    for attestation in fetch_json(url).get("attestations", []):
        if attestation.get("predicateType") != SLSA_PROVENANCE:
            continue
        payload = attestation["bundle"]["dsseEnvelope"]["payload"]
        statement = json.loads(base64.b64decode(payload))
        subjects = statement.get("subject", [])
        if not any(
            subject.get("name") == f"pkg:npm/{PACKAGE}@{version}"
            and subject.get("digest", {}).get("sha512") == digest_hex
            for subject in subjects
        ):
            raise VendorError(f"the provenance subject is not this tarball: {subjects}")
        workflow = (
            statement.get("predicate", {}).get("buildDefinition", {})
            .get("externalParameters", {}).get("workflow", {})
        )
        if workflow.get("repository") != SOURCE_REPOSITORY:
            raise VendorError(f"the provenance names another repository: {workflow.get('repository')}")
        return workflow
    raise VendorError(f"{PACKAGE}@{version} has no {SLSA_PROVENANCE} attestation")


def extract_script(tarball):
    with tarfile.open(fileobj=io.BytesIO(tarball), mode="r:gz") as archive:
        try:
            member = archive.getmember(MEMBER)
        except KeyError:
            raise VendorError(f"the tarball has no {MEMBER}")
        if not member.isreg():
            raise VendorError(f"{MEMBER} in the tarball is not a regular file")
        return archive.extractfile(member).read()


def updated_record(record, version, source, integrity, sha256):
    values = {"version": version, "source": source, "integrity": integrity, "sha256": sha256}
    lines = []
    for line in record.splitlines():
        key = line.split(" ", 1)[0]
        if not line.startswith("#") and key in values:
            lines.append(f"{key} {values.pop(key)}")
        else:
            lines.append(line)
    if values:
        raise VendorError(f"{RECORD_PATH} has no line for {', '.join(sorted(values))}")
    return "\n".join(lines) + "\n"


def vendor(version, registry, root):
    if not VERSION.match(version):
        raise VendorError(f"not a release version: {version}")
    metadata = fetch_json(f"{registry}/{PACKAGE}/{version}")
    dist = metadata.get("dist", {})
    source = f"{registry}/{PACKAGE}/-/{PACKAGE}-{version}.tgz"
    if dist.get("tarball") != source:
        raise VendorError(f"the tarball is {dist.get('tarball')}, not {source}")
    integrity = dist.get("integrity", "")
    if not integrity.startswith("sha512-"):
        raise VendorError(f"no sha512 integrity value: {integrity}")
    keyid = check_signature(registry, version, integrity, dist.get("signatures", []))

    tarball = fetch(source)
    digest = hashlib.sha512(tarball).digest()
    if "sha512-" + base64.b64encode(digest).decode() != integrity:
        raise VendorError("the tarball does not match the integrity value")
    workflow = check_provenance(metadata, version, digest.hex())

    script = extract_script(tarball)
    sha256 = hashlib.sha256(script).hexdigest()
    record_path = root / RECORD_PATH
    record = updated_record(record_path.read_text(), version, source, integrity, sha256)
    (root / SCRIPT_PATH).write_bytes(script)
    record_path.write_text(record)
    print(f"mermaid {version}: registry signature {keyid}, integrity matches, built by "
          f"{workflow.get('repository')} {workflow.get('path')} at {workflow.get('ref')}")
    print(f"wrote {SCRIPT_PATH} (sha256 {sha256}) and {RECORD_PATH}")
    print("next: run python3 -I scripts/third-party/generate-notices.py --update-mermaid, which writes "
          "deploy/third-party-notices/NOTICE-Mermaid.txt for this release, then "
          "MermaidCorpusTests and MermaidVendoredScriptTests")


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("version")
    parser.add_argument("--registry", default="https://registry.npmjs.org")
    parser.add_argument("--root", default=os.fspath(pathlib.Path(__file__).resolve().parent.parent))
    args = parser.parse_args(argv)
    try:
        vendor(args.version, args.registry.rstrip("/"), pathlib.Path(args.root))
    except (VendorError, OSError) as error:
        print(f"vendor-mermaid: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
