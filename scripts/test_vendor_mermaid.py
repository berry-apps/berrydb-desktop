#!/usr/bin/env python3
"""Tests for scripts/vendor-mermaid.py. Standard library and openssl, no
network.

Each test writes a registry into a temporary directory and runs the real
script against it through file:// URLs, with a repository tree holding only
the vendored file and its record: release metadata, a tarball, the registry's
key list with a P-256 key made for the test, a signature made with that key,
and an attestation document shaped like the registry's (an in-toto statement
in a DSSE envelope). A test then breaks one of them and checks that the
script refuses and leaves the tree alone.

Run: python3 -I scripts/test_vendor_mermaid.py
"""
import base64
import copy
import hashlib
import io
import json
import pathlib
import subprocess
import sys
import tarfile
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "vendor-mermaid.py"
VERSION = "11.99.0"
RECORD = """# header comment kept as is
# version 0.0.0 in a comment is not a field
version 11.17.2
source https://registry.npmjs.org/mermaid/-/mermaid-11.17.2.tgz
integrity sha512-old
sha256 0000000000000000000000000000000000000000000000000000000000000000
"""


def tarball(members):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode="w:gz") as archive:
        for name, data in members.items():
            info = tarfile.TarInfo(name)
            if data is None:
                info.type = tarfile.SYMTYPE
                info.linkname = "elsewhere"
                archive.addfile(info)
            else:
                info.size = len(data)
                archive.addfile(info, io.BytesIO(data))
    return buffer.getvalue()


class Sandbox:
    def __init__(self, directory):
        self.base = pathlib.Path(directory)
        self.registry = self.base / "registry"
        self.root = self.base / "repo"
        self.resources = self.root / "Packages/BerryUI/Sources/Resources"
        self.resources.mkdir(parents=True)
        (self.resources / "mermaid.min.js").write_bytes(b"old script\n")
        (self.resources / "mermaid-version.txt").write_text(RECORD)
        self.script = b"/* mermaid 11.99.0 stand-in */\n"
        self.tarball = tarball({"package/package.json": b"{}", "package/dist/mermaid.min.js": self.script})
        self.key = self.base / "key.pem"
        subprocess.run(
            ["openssl", "ecparam", "-name", "prime256v1", "-genkey", "-noout", "-out", str(self.key)],
            check=True, capture_output=True,
        )
        public = subprocess.run(
            ["openssl", "ec", "-in", str(self.key), "-pubout", "-outform", "DER"],
            check=True, capture_output=True,
        ).stdout
        self.keys = {"keys": [{"keyid": "SHA256:test", "keytype": "ecdsa-sha2-nistp256",
                               "key": base64.b64encode(public).decode(), "expires": None}]}
        self.repository = "https://github.com/mermaid-js/mermaid"
        self.publish()

    @property
    def url(self):
        return self.registry.as_uri()

    def sign(self, message):
        path = self.base / "message"
        path.write_bytes(message.encode())
        return base64.b64encode(subprocess.run(
            ["openssl", "dgst", "-sha256", "-sign", str(self.key), str(path)], check=True, capture_output=True,
        ).stdout).decode()

    def publish(self, tarball_url=None, signed_integrity=None, subject_digest=None):
        digest = hashlib.sha512(self.tarball).digest()
        integrity = "sha512-" + base64.b64encode(digest).decode()
        statement = {
            "_type": "https://in-toto.io/Statement/v1",
            "subject": [{"name": f"pkg:npm/mermaid@{VERSION}", "digest": {"sha512": subject_digest or digest.hex()}}],
            "predicateType": "https://slsa.dev/provenance/v1",
            "predicate": {"buildDefinition": {"externalParameters": {"workflow": {
                "ref": "refs/heads/master", "repository": self.repository, "path": ".github/workflows/release.yml",
            }}}},
        }
        envelope = {"payload": base64.b64encode(json.dumps(statement).encode()).decode(),
                    "payloadType": "application/vnd.in-toto+json", "signatures": []}
        attestations = {"attestations": [
            {"predicateType": "https://github.com/npm/attestation/tree/main/specs/publish/v0.1",
             "bundle": {"dsseEnvelope": envelope}},
            {"predicateType": "https://slsa.dev/provenance/v1", "bundle": {"dsseEnvelope": envelope}},
        ]}
        metadata = {"name": "mermaid", "version": VERSION, "dist": {
            "tarball": tarball_url or f"{self.url}/mermaid/-/mermaid-{VERSION}.tgz",
            "integrity": integrity,
            "signatures": [{"keyid": "SHA256:test",
                            "sig": self.sign(f"mermaid@{VERSION}:{signed_integrity or integrity}")}],
            "attestations": {"url": f"{self.url}/-/npm/v1/attestations/mermaid@{VERSION}",
                             "provenance": {"predicateType": "https://slsa.dev/provenance/v1"}},
        }}
        files = {
            f"mermaid/{VERSION}": json.dumps(metadata).encode(),
            f"mermaid/-/mermaid-{VERSION}.tgz": self.tarball,
            "-/npm/v1/keys": json.dumps(self.keys).encode(),
            f"-/npm/v1/attestations/mermaid@{VERSION}": json.dumps(attestations).encode(),
        }
        for path, data in files.items():
            target = self.registry / path
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
        self.integrity = integrity

    def run(self, version=VERSION):
        return subprocess.run(
            [sys.executable, "-I", str(SCRIPT), version, "--registry", self.url, "--root", str(self.root)],
            capture_output=True, text=True,
        )

    def unchanged(self):
        return ((self.resources / "mermaid.min.js").read_bytes() == b"old script\n"
                and (self.resources / "mermaid-version.txt").read_text() == RECORD)


class VendorMermaidTests(unittest.TestCase):
    def setUp(self):
        self.directory = tempfile.TemporaryDirectory()
        self.sandbox = Sandbox(self.directory.name)

    def tearDown(self):
        self.directory.cleanup()

    def refuses(self, message):
        result = self.sandbox.run()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertTrue(self.sandbox.unchanged(), "the tree changed although the script refused")

    def test_vendors_the_script_and_updates_the_record(self):
        result = self.sandbox.run()
        self.assertEqual(result.returncode, 0, result.stderr)
        resources = self.sandbox.resources
        self.assertEqual((resources / "mermaid.min.js").read_bytes(), self.sandbox.script)
        record = (resources / "mermaid-version.txt").read_text()
        self.assertEqual(record, RECORD
                         .replace("version 11.17.2", f"version {VERSION}")
                         .replace("https://registry.npmjs.org/mermaid/-/mermaid-11.17.2.tgz",
                                  f"{self.sandbox.url}/mermaid/-/mermaid-{VERSION}.tgz")
                         .replace("sha512-old", self.sandbox.integrity)
                         .replace("0" * 64, hashlib.sha256(self.sandbox.script).hexdigest()))
        self.assertIn("NOTICE-Mermaid.txt", result.stdout)

    def test_refuses_a_tarball_that_differs_from_its_integrity_value(self):
        good = self.sandbox.tarball
        (self.sandbox.registry / f"mermaid/-/mermaid-{VERSION}.tgz").write_bytes(good[:-1] + bytes([good[-1] ^ 1]))
        self.refuses("does not match the integrity value")

    def test_refuses_a_signature_over_another_integrity_value(self):
        self.sandbox.publish(signed_integrity="sha512-other")
        self.refuses("no registry signature")

    def test_refuses_a_signature_by_an_unpublished_key(self):
        keys = self.sandbox.registry / "-/npm/v1/keys"
        listing = json.loads(keys.read_text())
        listing["keys"][0]["keyid"] = "SHA256:other"
        keys.write_text(json.dumps(listing))
        self.refuses("no registry signature")

    def test_refuses_a_tarball_outside_the_registry(self):
        self.sandbox.publish(tarball_url="https://example.com/mermaid.tgz")
        self.refuses("not " + f"{self.sandbox.url}/mermaid/-/mermaid-{VERSION}.tgz")

    def test_refuses_provenance_for_another_tarball(self):
        self.sandbox.publish(subject_digest="00" * 64)
        self.refuses("the provenance subject is not this tarball")

    def test_refuses_provenance_from_another_repository(self):
        self.sandbox.repository = "https://github.com/someone/mermaid"
        self.sandbox.publish()
        self.refuses("the provenance names another repository")

    def test_refuses_a_release_without_provenance(self):
        path = self.sandbox.registry / f"-/npm/v1/attestations/mermaid@{VERSION}"
        listing = json.loads(path.read_text())
        listing["attestations"] = [a for a in listing["attestations"]
                                   if a["predicateType"] != "https://slsa.dev/provenance/v1"]
        path.write_text(json.dumps(listing))
        self.refuses("has no https://slsa.dev/provenance/v1 attestation")

    def test_refuses_a_script_that_is_not_a_regular_file(self):
        self.sandbox.tarball = tarball({"package/dist/mermaid.min.js": None})
        self.sandbox.publish()
        self.refuses("is not a regular file")

    def test_refuses_a_version_that_is_not_a_release(self):
        result = self.sandbox.run(version="11.99.0/../../x")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("not a release version", result.stderr)
        self.assertTrue(self.sandbox.unchanged())


if __name__ == "__main__":
    unittest.main()
