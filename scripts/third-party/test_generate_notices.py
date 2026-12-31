#!/usr/bin/env python3
"""Tests of generate-notices.py: run the real script on a small repository in
a temporary directory, with packages that are git checkouts. Standard library
only and no network; the registry and the source hosts are replaced.

Run: python3 scripts/third-party/test_generate_notices.py
"""
import ast
import base64
import hashlib
import importlib.util
import io
import json
import os
import pathlib
import shutil
import socket
import subprocess
import sys
import tarfile
import tempfile
import unittest
from contextlib import redirect_stderr, redirect_stdout
from unittest import mock

HERE = pathlib.Path(__file__).resolve().parent
SCRIPT = HERE / "generate-notices.py"
REPOSITORY = HERE.parent.parent
# What the app's own tests read as a bundle's Acknowledgements folder.
APP_FIXTURE = REPOSITORY / "Packages/BerryUI/Tests/Fixtures/Acknowledgements"
UPDATE_APP_FIXTURE = "UPDATE_APP_FIXTURE"

MIT = """MIT License

Copyright (c) {who}

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software. THE SOFTWARE IS PROVIDED "AS IS".
"""
ISC = "Copyright 2015 {who}\n\nPermission to use, copy, modify, and/or distribute this software is granted.\n"
HEADER = "// Copyright (c) {years} Alpha Authors\n"


def load(path):
    spec = importlib.util.spec_from_file_location("generate_notices", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def sha256(text):
    return hashlib.sha256(text.encode("utf-8")).hexdigest()


def git(directory, *arguments):
    """Runs git with a fixed author and date, so a package has the same
    revision in every run and the index that names it can be compared."""
    identity = ["-c", "user.name=test", "-c", "user.email=test@example.invalid", "-c", "commit.gpgsign=false"]
    dates = {"GIT_AUTHOR_DATE": "2020-01-01T00:00:00Z", "GIT_COMMITTER_DATE": "2020-01-01T00:00:00Z"}
    return subprocess.run(
        ["git", "-C", str(directory), *identity, *arguments], check=True, capture_output=True, text=True, env={**os.environ, **dates}
    ).stdout.strip()


BUNDLE = """/*! kept: starts the page */
/*! @license DOMPurify 3.4.12 | (c) Cure and other contributors | see the project */
var a = 1;
/*! Bundled license information:

lodash-es/lodash.js:
  (**
   * @license
   * Lodash (Custom Build)
   * Copyright OpenJS Foundation and other contributors
   *)
*/
"""


def npm(name, version, who, **more):
    text = ISC.format(who=who).strip()
    return {
        "name": name, "version": version, "spdx": "ISC", "integrity": "sha512-x", "copyright": [f"Copyright 2015 {who}"],
        "texts": [{"file": "LICENSE", "role": "license", "sha256": sha256(text)}], **more,
    }


class Tree:
    """A repository with two Swift packages, FreeTDS and a Mermaid bundle."""

    def __init__(self, root):
        self.root = pathlib.Path(root)
        self.script = self.root / "scripts/third-party/generate-notices.py"

    def path(self, relative):
        return self.root / relative

    def write(self, relative, content):
        path = self.path(relative)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(content if isinstance(content, str) else json.dumps(content, indent=2), encoding="utf-8")

    def read(self, relative):
        return self.path(relative).read_text(encoding="utf-8")

    def edit_json(self, relative, change):
        data = json.loads(self.read(relative))
        change(data)
        self.write(relative, data)

    def replace(self, relative, old, new):
        text = self.read(relative)
        assert old in text, f"{relative} has no {old!r}"
        self.write(relative, text.replace(old, new))

    def commit(self, name, version):
        """Commit a checkout and pin it."""
        checkout = self.path(f".build/checkouts/{name}")
        if not (checkout / ".git").exists():
            git(checkout, "init", "-q")
        git(checkout, "add", "-A")
        git(checkout, "commit", "-q", "-m", version)
        revision = git(checkout, "rev-parse", "HEAD")

        def pin(resolved):
            for item in resolved["pins"]:
                if item["identity"] == name.lower():
                    item["state"] = {"revision": revision, "version": version}

        self.edit_json("Package.resolved", pin)

    def run(self, *arguments, **variables):
        # A package path in the caller's environment is not this tree.
        environment = {k: v for k, v in os.environ.items() if k != "BERRYDB_PACKAGE_PATH"}
        result = subprocess.run(
            [sys.executable, "-I", str(self.script), *arguments], cwd=self.root, capture_output=True, text=True, check=False,
            env={**environment, **variables},
        )
        return result.returncode, result.stdout + result.stderr

    def build(self):
        self.script.parent.mkdir(parents=True)
        shutil.copy(SCRIPT, self.script)
        module = load(self.script)
        self.write("Package.resolved", {"version": 3, "pins": [
            {"identity": "alpha", "location": "https://github.com/example/alpha.git", "state": {}},
            {"identity": "sparkle", "location": "https://github.com/example/Sparkle.git", "state": {}},
        ]})
        self.write(".build/checkouts/alpha/LICENSE", MIT.format(who="2020 Alpha Authors"))
        self.write(".build/checkouts/alpha/NOTICE.txt", "The Alpha project\n")
        self.write(".build/checkouts/alpha/Sources/Alpha/a.swift", HEADER.format(years="2020-2021"))
        self.write(".build/checkouts/alpha/Sources/CWidget/LICENSE", ISC.format(who="Widget Maker"))
        self.write(".build/checkouts/alpha/Sources/CWidget/widget.h", "#define WIDGET_VERSION 2.5\n// from the widget project\n")
        self.write(".build/checkouts/alpha/Tests/Fixtures/LICENSE", "a fixture\n")
        self.write(".build/checkouts/Sparkle/LICENSE", MIT.format(who="2006 Sparkle Maker"))
        self.commit("alpha", "1.0.0")
        self.commit("Sparkle", "2.0.0")
        self.write("deploy/freetds-version.txt", "1.6.5\n")
        self.write("deploy/third-party-notices/LGPL-2.1.txt", "The LGPL text\n")
        self.write("deploy/third-party-notices/NOTICE-FreeTDS.txt", "FreeTDS is used unmodified.\n")
        self.write(module.MERMAID_SCRIPT, BUNDLE)
        self.write(module.MERMAID_RECORD, f"version 11.0.0\nsource https://example.invalid/m.tgz\nintegrity sha512-x\nsha256 {sha256(BUNDLE)}\n")
        self.write(module.UPSTREAMS, {
            "swift_packages": [{"identity": "alpha", "upstream": "https://github.com/example/alpha"}],
            "native": [
                {"name": "FreeTDS", "pin_files": ["deploy/freetds-version.txt"]},
                {"name": "Mermaid", "files": [{"path": module.MERMAID_SCRIPT, "sha256_record": module.MERMAID_RECORD}]},
            ],
        })
        self.write(module.MANIFEST, {
            "terms": [
                {"spdx": "MIT", "sha256": module.terms_digest(MIT.format(who="2020 Anyone"))},
                {"spdx": "ISC", "sha256": module.terms_digest(ISC.format(who="Anyone"))},
            ],
            "packages": {
                "alpha": {
                    "name": "Alpha", "location": "https://github.com/example/alpha", "reviewed": ["Alpha Authors"],
                    "contains": [{
                        "id": "widget", "name": "widget", "url": "https://github.com/example/widget", "paths": ["Sources/CWidget"],
                        "version": {"file": "Sources/CWidget/widget.h", "pattern": r"WIDGET_VERSION (\S+)"},
                        "evidence": [{"file": "Sources/CWidget/widget.h", "text": "from the widget project"}],
                        "texts": [{"file": "Sources/CWidget/LICENSE"}],
                    }],
                },
                "sparkle": {
                    "name": "Sparkle", "location": "https://github.com/example/Sparkle", "variants": ["developer-id"], "linkage": "dynamic",
                },
            },
            "native": {
                "freetds": {
                    "name": "FreeTDS", "kind": "c-library", "linkage": "dynamic", "embeddedAs": "freetds", "reviewed": "1.6.5",
                    "version": {"file": "deploy/freetds-version.txt", "pattern": r"^(\S+)"}, "spdx": "LGPL-2.0-or-later",
                    "url": "https://www.freetds.org/", "copyright": ["Copyright (C) 1998 Brian Bruns"],
                    "sourceOffer": "https://download.example.com/freetds-{version}.tar.bz2",
                    "appStoreSource": "Contents/Resources/FreeTDS-source",
                    "texts": [
                        {"role": "license", "file": "deploy/third-party-notices/LGPL-2.1.txt", "resourceName": "LGPL-2.1.txt"},
                        {"role": "notice", "file": "deploy/third-party-notices/NOTICE-FreeTDS.txt", "resourceName": "NOTICE-FreeTDS.txt"},
                    ],
                },
                "mermaid": {
                    "name": "Mermaid", "kind": "asset", "version": {"file": module.MERMAID_RECORD, "pattern": r"^version (\S+)$"},
                    "spdx": "ISC", "url": "https://github.com/mermaid-js/mermaid", "copyright": ["Copyright 2015 Mermaid Maker"],
                    "texts": [{"role": "license", "file": module.MERMAID_TEXTS, "resourceName": "NOTICE-Mermaid.txt"}],
                },
            },
            "mermaid": {"parserVersion": "1.0.0", "excluded": [], "credits": [], "packages": {}},
        })
        components = [
            npm("dompurify", "3.4.12", "DOMPurify Maker", group="bundle"),
            npm("lodash-es", "4.18.1", "Lodash Maker", group="bundle"),
        ]
        components[0]["copyright"].append("(c) Cure and other contributors")
        components[1]["copyright"].append("Copyright OpenJS Foundation and other contributors")
        self.write(module.COMPONENTS, {
            "bundle": {**npm("mermaid", "11.0.0", "Mermaid Maker"), "source": "https://example.invalid/m.tgz", "sha256": sha256(BUNDLE)},
            "components": components,
            "excluded": [{"name": "@types/d3", "version": "7.4.3", "reason": "Type declarations only."}],
        })
        blocks = "".join(
            f"{module.RULE}\nApplies to: {who}\n{module.RULE}\n{ISC.format(who=who)}\n"
            for who in ("DOMPurify Maker", "Lodash Maker", "Mermaid Maker")
        )
        self.write(module.MERMAID_TEXTS, f"License texts\n=============\n\n{blocks}")
        self.write(f"{module.TEMPLATES}/{module.NOTICES}", "Generated file\n\n### FreeTDS\n{{freetds.version}}\n\n### Mermaid\n{{mermaid.version}}\n{{mermaid.components}}\n\n{{packages}}\n\n{{contained}}\n")
        self.write(f"{module.TEMPLATES}/NOTICE-SwiftPackages.txt", "Packages\n{{packages}}\n\n{{contained}}\n\nNOTICE files\n============\n\n{{notices}}\n\nLicense texts\n=============\n\n{{licenses}}\n")
        self.write(f"{module.TEMPLATES}/NOTICE-Mermaid.txt", "Mermaid {{version}}\n{{components}}\n\nLicense texts\n=============\n\n{{licenses}}\n")
        code, output = self.run("--update")
        assert code == 0, output


class NoticesTest(unittest.TestCase):
    maxDiff = None

    @classmethod
    def setUpClass(cls):
        cls.base = tempfile.TemporaryDirectory()
        cls.addClassCleanup(cls.base.cleanup)
        Tree(pathlib.Path(cls.base.name) / "tree").build()

    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        root = pathlib.Path(temporary.name) / "tree"
        shutil.copytree(pathlib.Path(self.base.name) / "tree", root)
        self.tree = Tree(root)
        self.module = load(self.tree.script)

    def passes(self, *arguments):
        code, output = self.tree.run(*arguments)
        self.assertEqual(code, 0, output)
        return output

    def fails(self, *arguments, saying):
        code, output = self.tree.run(*arguments)
        self.assertEqual(code, 1, output)
        for text in [saying] if isinstance(saying, str) else saying:
            self.assertIn(text, output)
        return output

    def check_checkouts(self):
        return ("--check", "--checkouts", str(self.tree.path(".build/checkouts")))

    def collected(self, identity):
        return json.loads(self.tree.read(self.module.COLLECTED))["packages"][identity]

    def snapshot(self):
        return {
            str(path.relative_to(self.tree.root)): path.read_bytes()
            for path in self.tree.root.rglob("*") if path.is_file() and ".build" not in path.parts
        }

    def bundle(self, variant, embedded="", freetds=None, app="App.app"):
        folder = self.tree.path(f"{app}/Contents/Resources/Acknowledgements")
        folder.parent.mkdir(parents=True, exist_ok=True)
        arguments = ["--bundle", str(folder), "--variant", variant]
        arguments += ["--embedded", embedded] if embedded else []
        arguments += ["--freetds-version", freetds] if freetds else []
        self.passes(*arguments)
        index = json.loads((folder / "Acknowledgements.json").read_text(encoding="utf-8"))
        return folder, {item["id"]: item for item in index["components"]}

    # --- --check ---------------------------------------------------------------

    def test_up_to_date_tree_passes(self):
        self.passes("--check")
        self.passes(*self.check_checkouts())

    def test_pins_and_checkouts_come_from_the_package_path(self):
        package = self.tree.path("a package")
        package.mkdir()
        shutil.move(self.tree.path("Package.resolved"), package / "Package.resolved")
        shutil.move(self.tree.path(".build"), package / ".build")
        named = {"BERRYDB_PACKAGE_PATH": "a package"}
        for arguments in (("--check",), ("--update",)):
            code, output = self.tree.run(*arguments, **named)
            self.assertEqual(code, 0, output)
        self.fails("--check", saying="Package.resolved: cannot read it")

    def test_fork_location_change_fails_check(self):
        self.tree.replace("Package.resolved", "github.com/example/alpha.git", "github.com/someone/alpha.git")
        self.fails("--check", saying=["alpha", "https://github.com/someone/alpha", "https://github.com/example/alpha"])
        # Nor does an update accept it on its own.
        before = self.snapshot()
        self.fails("--update", saying="https://github.com/someone/alpha")
        self.assertEqual(self.snapshot(), before)

    def test_fork_without_its_upstream_fails_check(self):
        self.tree.replace(self.module.UPSTREAMS, "https://github.com/example/alpha", "https://github.com/original/alpha")
        self.fails("--check", saying="a fork of https://github.com/original/alpha")
        self.tree.edit_json(self.module.MANIFEST, lambda m: m["packages"]["alpha"].update(upstream="https://github.com/original/alpha"))
        self.passes("--write")
        self.passes("--check")
        self.assertIn("a fork of [original/alpha](https://github.com/original/alpha)", self.tree.read(self.module.NOTICES))

    def test_new_package_without_an_entry_fails_check(self):
        self.tree.edit_json("Package.resolved", lambda r: r["pins"].append(
            {"identity": "beta", "location": "https://github.com/example/beta", "state": {"version": "1.0", "revision": "0" * 40}}
        ))
        self.fails("--check", saying=["beta", "has no entry for this package"])

    def test_moved_pin_names_the_command_and_one_update_fixes_it(self):
        self.tree.write(".build/checkouts/alpha/NOTICE.txt", "The Alpha project, second notice\n")
        self.tree.write(".build/checkouts/alpha/Sources/CWidget/widget.h", "#define WIDGET_VERSION 2.6\n// from the widget project\n")
        self.tree.commit("alpha", "1.1.0")
        self.fails("--check", saying=["alpha 1.1.0", "written for 1.0.0", "Run `make notices`"])
        self.assertIn("alpha 1.0.0 -> 1.1.0", self.passes("--update"))
        self.passes(*self.check_checkouts())
        notices, texts = self.tree.read(self.module.NOTICES), self.tree.read(self.module.PACKAGE_TEXTS)
        self.assertIn("| [Alpha](https://github.com/example/alpha) | 1.1.0 | MIT;", notices)
        self.assertIn("| 2.6 | Alpha:", notices)
        self.assertIn("The Alpha project, second notice", texts)
        self.assertNotIn("1.0.0", texts)

    def test_missing_license_file_fails_check(self):
        self.tree.path("deploy/third-party-notices/LGPL-2.1.txt").unlink()
        self.fails("--check", saying=["FreeTDS", "LGPL-2.1.txt is missing"])

    def test_package_without_a_license_file_fails_update(self):
        self.tree.path(".build/checkouts/alpha/LICENSE").unlink()
        self.tree.commit("alpha", "1.1.0")
        self.fails("--update", saying=["alpha 1.1.0", "has no LICENSE or COPYING file"])

    def test_text_removed_from_the_notices_fails_check(self):
        self.tree.replace(self.module.PACKAGE_TEXTS, "Widget Maker", "Another Maker")
        self.fails("--check", saying=["alpha, widget", "make notices"])

    def test_hand_edited_notices_fail_check(self):
        self.tree.replace(self.module.NOTICES, "| 1.0.0 |", "| 1.0.1 |")
        self.fails("--check", saying=[self.module.NOTICES, "is not what this script generates"])

    def test_changed_vendored_asset_fails_check(self):
        self.tree.write(self.module.MERMAID_SCRIPT, BUNDLE + "// changed\n")
        self.fails("--check", saying=[f"{self.module.MERMAID_SCRIPT} is not the vendored file on record", "--update-mermaid"])

    def test_native_release_has_to_be_read_again(self):
        self.tree.write("deploy/freetds-version.txt", "1.6.6\n")
        self.fails("--check", saying=["'FreeTDS': pinned at 1.6.6", "were read at 1.6.5"])

    def test_native_component_without_an_entry_fails_check(self):
        self.tree.edit_json(self.module.UPSTREAMS, lambda u: u["native"].append({"name": "LZ4"}))
        self.fails("--check", saying="'LZ4'")

    def test_checkout_that_differs_from_the_record_fails_check(self):
        self.tree.edit_json(self.module.COLLECTED, lambda c: c["packages"]["alpha"].update(copyright=["Copyright 1999 Nobody"]))
        self.passes("--write")
        self.passes("--check")
        self.fails(*self.check_checkouts(), saying="alpha 1.0.0: its checkout holds other")

    def test_checkout_at_another_commit_fails(self):
        self.tree.write(".build/checkouts/alpha/new.txt", "x")
        git(self.tree.path(".build/checkouts/alpha"), "add", "-A")
        git(self.tree.path(".build/checkouts/alpha"), "commit", "-q", "-m", "x")
        self.fails(*self.check_checkouts(), saying="but Package.resolved pins")

    def test_missing_checkout_is_accepted_only_when_named(self):
        shutil.rmtree(self.tree.path(".build/checkouts/alpha"))
        self.fails(*self.check_checkouts(), saying="alpha: no checkout")
        self.passes(*self.check_checkouts(), "--allow-missing", "alpha")

    def test_app_store_resolution_passes_without_sparkle(self):
        self.tree.edit_json("Package.resolved", lambda r: r["pins"].pop())
        shutil.rmtree(self.tree.path(".build/checkouts/Sparkle"))
        self.fails("--check", saying="sparkle")
        self.passes(*self.check_checkouts(), "--variant", "appstore")

    def test_check_opens_no_connection(self):
        def refuse(*_arguments, **_keywords):
            raise AssertionError("--check opened a connection")

        with mock.patch.object(socket, "socket", refuse), mock.patch.object(self.module.urllib.request, "urlopen", refuse):
            with redirect_stdout(io.StringIO()):
                self.assertEqual(self.module.main(list(self.check_checkouts())), 0)

    # --- What an update asks a person to read ----------------------------------

    def refused_update(self, saying):
        self.tree.commit("alpha", "1.1.0")
        before = self.snapshot()
        output = self.fails("--update", saying=saying)
        self.assertEqual(self.snapshot(), before, "a refused update wrote a file")
        return output

    def test_unknown_license_terms_stop_the_update(self):
        self.tree.write(".build/checkouts/alpha/LICENSE", "Copyright 2020 Alpha\n\nAll use needs a fee.\n")
        self.refused_update(["the terms of LICENSE are not ones that were read before", '"sha256": "'])

    def test_unclassified_nested_license_stops_the_update(self):
        self.tree.write(".build/checkouts/alpha/Sources/Other/COPYING", "terms\n")
        self.refused_update("Sources/Other/COPYING is not classified")

    def test_new_copyright_holder_stops_the_update(self):
        self.tree.write(".build/checkouts/alpha/Sources/Alpha/b.swift", "// Copyright (c) 2024 Someone Else\n")
        self.refused_update("Sources/Alpha/b.swift names 'Someone Else'")

    def test_link_to_other_sources_stops_the_update(self):
        self.tree.write(".build/checkouts/alpha/Sources/Alpha/b.swift", "// see https://github.com/other/thing/blob/main/x.swift\n")
        self.refused_update("names 'github.com/other/thing'")

    def test_contained_code_that_moved_stops_the_update(self):
        self.tree.write(".build/checkouts/alpha/Sources/CWidget/widget.h", "#define WIDGET_VERSION 3\n")
        self.refused_update("no longer says 'from the widget project'")

    def test_list_of_vendored_sources_stops_the_update_until_it_is_explained(self):
        self.tree.write(".build/checkouts/alpha/Sources/Alpha/vendored-sources.txt", "a.swift\n")
        self.refused_update("Sources/Alpha/vendored-sources.txt is not classified")
        self.tree.edit_json(self.module.MANIFEST, lambda m: m["packages"]["alpha"].update(
            ignored={"Sources/Alpha/vendored-sources.txt": {"reason": "Its own files."}}
        ))
        self.passes("--update")

    def test_ignored_code_that_the_package_links_now_stops_the_update(self):
        line = '.target(name: "CHash", condition: .when(platforms: [.linux])),'
        self.tree.edit_json(self.module.MANIFEST, lambda m: m["packages"]["alpha"].update(
            ignored={"Sources/CHash": {"reason": "Linked on Linux only.", "packageManifest": {"mentions": "CHash", "lines": [line]}}}
        ))
        # The manifest may describe code that only a later release carries.
        self.passes("--update")
        self.tree.write(".build/checkouts/alpha/Sources/CHash/LICENSE", "terms\n")
        self.tree.write(".build/checkouts/alpha/Package.swift", f"let package = [\n    {line}\n]\n")
        self.tree.commit("alpha", "1.1.0")
        self.passes("--update")
        self.tree.write(".build/checkouts/alpha/Package.swift", 'let package = [\n    "CHash",\n]\n')
        self.refused_update(["Sources/CHash is ignored", "Package.swift"])

    def test_license_file_with_another_suffix_is_not_passed_over(self):
        self.tree.write(".build/checkouts/alpha/LICENSE.commercial", "All use needs a fee.\n")
        self.tree.write(".build/checkouts/alpha/Sources/Alpha/license.swift", "let license = 1\n")
        output = self.refused_update("the terms of LICENSE.commercial are not ones that were read before")
        self.assertNotIn("license.swift", output)

    def test_copyright_holder_without_a_year_stops_the_update(self):
        self.tree.write(".build/checkouts/alpha/Sources/Alpha/b.swift", "// Copyright The Other Authors.\n// THE COPYRIGHT HOLDERS AND CONTRIBUTORS\n")
        output = self.refused_update("Sources/Alpha/b.swift names 'The Other Authors'")
        self.assertNotIn("CONTRIBUTORS", output)

    def test_what_a_person_states_needs_a_reason(self):
        original = self.tree.read(self.module.MANIFEST)
        widget = lambda manifest: manifest["packages"]["alpha"]["contains"][0]
        cases = [
            (lambda m: m["packages"]["alpha"].update(ignored={"Sources/CHash": {}}), "alpha: ignores Sources/CHash without"),
            (lambda m: widget(m).update(revision="0" * 40), "alpha, widget: states a revision without"),
            (lambda m: widget(m)["texts"][0].update(revision="0" * 40), "alpha, widget: states a revision without"),
            (lambda m: widget(m).update(copyright=[{"line": "Copyright 2015 Widget"}]), "alpha, widget: states 'Copyright 2015 Widget' without"),
            (lambda m: widget(m).update(spdx="ISC"), "alpha, widget: states an SPDX expression without"),
            (lambda m: m["mermaid"].update(excluded=[{"packages": ["rw"], "reason": " "}]), "mermaid: excludes rw without"),
            (lambda m: m["mermaid"].update(packages={"dompurify": {"files": ["LICENSE"]}}), "mermaid: has a rule for dompurify without"),
        ]
        for change, saying in cases:
            with self.subTest(saying):
                self.tree.write(self.module.MANIFEST, original)
                self.tree.edit_json(self.module.MANIFEST, change)
                self.fails("--check", saying=saying)
                self.fails("--update", saying=saying)

    def test_package_manifest_is_not_read_for_origins(self):
        self.tree.write(".build/checkouts/alpha/Package.swift", "// https://github.com/other/thing/blob/main/x.swift\n")
        self.tree.write(".build/checkouts/alpha/Package@swift-6.0.swift", "// Copyright (c) 2024 Someone Else\n")
        self.tree.commit("alpha", "1.1.0")
        self.passes("--update")

    def test_copyright_lines_of_which_a_release_has_some(self):
        def lines(*values):
            self.tree.edit_json(self.module.MANIFEST, lambda m: m["packages"]["alpha"]["contains"][0].update(copyright=[{"oneOf": list(values)}]))

        lines("Copyright 1999 Gone", "Copyright 2015 Widget Maker", {"line": "Copyright Widget", "pattern": r"from the wid\w+"})
        self.passes("--update")
        self.assertEqual(self.collected("alpha")["contains"][0]["copyright"], ["Copyright 2015 Widget Maker", "Copyright Widget"])
        lines("Copyright 1999 Gone")
        self.fails("--update", saying="states none of the copyright lines")

    def test_nested_license_is_collected(self):
        widget = self.collected("alpha")["contains"][0]
        self.assertEqual((widget["id"], widget["version"], widget["spdx"]), ("widget", "2.5", "ISC"))
        self.assertEqual(widget["copyright"], ["Copyright 2015 Widget Maker"])
        texts = self.tree.read(self.module.PACKAGE_TEXTS)
        self.assertIn("Applies to: widget 2.5 in alpha 1.0.0 (Sources/CWidget/LICENSE)", texts)
        self.assertIn(ISC.format(who="Widget Maker"), texts)
        self.assertNotIn("a fixture", texts)

    # --- Mermaid ---------------------------------------------------------------

    def rebundle(self, script):
        """Another bundle on record, with the components left as they are."""
        self.tree.write(self.module.MERMAID_SCRIPT, script)
        self.tree.replace(self.module.MERMAID_RECORD, sha256(BUNDLE), sha256(script))
        self.tree.replace(self.module.COMPONENTS, sha256(BUNDLE), sha256(script))

    def test_unlisted_js_banner_fails_check(self):
        self.rebundle(BUNDLE + "/*! @license Pele 2.0.1 | MIT */\n")
        self.fails("--check", saying="the license comment of Pele 2.0.1")

    def test_banner_of_another_version_fails_check(self):
        self.rebundle(BUNDLE.replace("DOMPurify 3.4.12", "DOMPurify 3.5.0"))
        self.fails("--check", saying="DOMPurify 3.5.0")

    def test_unlisted_copyright_in_a_banner_fails_check(self):
        self.rebundle(BUNDLE + "/*! Copyright (c) 2019 Hidden Author */\n")
        self.fails("--check", saying="Copyright (c) 2019 Hidden Author")

    def test_unlisted_copyright_on_a_line_with_the_license_fails_check(self):
        self.rebundle(BUNDLE + "/*! hidden v1.2.0 | (c) 2019 Hidden Author | MIT License */\n")
        output = self.fails("--check", saying="(c) 2019 Hidden Author")
        self.assertNotIn("Cure", output)

    def test_mermaid_license_in_the_manifest_has_to_be_the_collected_one(self):
        self.tree.edit_json(self.module.MANIFEST, lambda m: m["native"]["mermaid"].update(copyright=["Copyright 1999 Mermaid Maker"]))
        self.passes("--write")
        self.fails("--check", saying=["Mermaid", "Copyright 1999 Mermaid Maker", "Copyright 2015 Mermaid Maker"])

    def test_trailer_banner_block_is_parsed(self):
        block = "/*! Bundled license information:\n\n@scope/hidden/dist/index.js:\n  (*! no version here *)\n\nlodash-es/lodash.js:\n  (*! again *)\n*/\n"
        self.rebundle(BUNDLE + block)
        output = self.fails("--check", saying="a license comment of '@scope/hidden'")
        self.assertNotIn("'lodash-es'", output)

    def test_components_exclude_tiny_build_exclusions_with_reason(self):
        """A package Mermaid's lockfile names but its browser build leaves out
        is accepted only with a reason."""
        lockfile = self.module.read_lockfile(
            "lockfileVersion: '9.0'\n\nimporters:\n\n  packages/mermaid:\n    dependencies:\n"
            "      '@types/d3':\n        specifier: ^7\n        version: 7.4.3\n      d3:\n        specifier: ^7\n        version: 7.9.0\n"
            "      parser:\n        specifier: workspace:^\n        version: link:../parser\n    devDependencies:\n"
            "      vite:\n        specifier: ^7\n        version: 7.0.0(a@1.0.0)\n\npackages:\n\n  d3@7.9.0:\n"
            "    resolution: {integrity: sha512-abc+/=}\n\nsnapshots:\n\n  '@types/d3@7.4.3': {}\n\n  d3@7.9.0:\n    dependencies:\n"
            "      commander: 7.2.0\n\n  commander@7.2.0: {}\n"
        )
        self.assertEqual(lockfile[2], {"d3@7.9.0": "sha512-abc+/="})
        types = {"packages": ["@types/*"], "reason": "Type declarations only."}
        with self.assertRaises(self.module.NoticeError) as raised:
            self.module.classify_mermaid({"excluded": [types]}, {("d3", "7.9.0")}, set(), lockfile, [])
        self.assertEqual(len(raised.exception.problems), 1)
        self.assertIn("commander 7.2.0", raised.exception.problems[0])
        rules = {"excluded": [types, {"packages": ["commander"], "reason": "Command line only."}]}
        _, excluded = self.module.classify_mermaid(rules, {("d3", "7.9.0")}, set(), lockfile, [("d3/a.js", "let x = 1")])
        self.assertEqual({item["name"]: item["reason"] for item in excluded}, {"@types/d3": "Type declarations only.", "commander": "Command line only."})
        with self.assertRaises(self.module.NoticeError) as raised:
            self.module.classify_mermaid(rules, {("d3", "7.9.0")}, set(), lockfile, [("d3/a.js", 'import x from "commander"')])
        self.assertIn("d3/a.js imports it", raised.exception.problems[0])

        self.tree.edit_json(self.module.COMPONENTS, lambda c: c["excluded"][0].update(reason=""))
        self.fails("--check", saying="@types/d3 7.4.3: excluded")

    def test_committed_exclusions_have_reasons_and_are_not_listed(self):
        components = json.loads((REPOSITORY / self.module.COMPONENTS).read_text(encoding="utf-8"))
        listed = {(item["name"], item["version"]) for item in components["components"]}
        self.assertTrue(any(name.startswith("@types/") for name in (item["name"] for item in components["excluded"])))
        for item in components["excluded"]:
            self.assertTrue(item["reason"].strip(), item["name"])
            self.assertNotIn((item["name"], item["version"]), listed)

    def test_update_mermaid_reads_the_registry_and_the_lockfile(self):
        served = {}

        def release(name, version, files, **metadata):
            data = io.BytesIO()
            with tarfile.open(fileobj=data, mode="w:gz") as archive:
                for path, content in files.items():
                    member = tarfile.TarInfo("package/" + path)
                    member.size = len(content.encode("utf-8"))
                    archive.addfile(member, io.BytesIO(content.encode("utf-8")))
            tarball = data.getvalue()
            integrity = "sha512-" + base64.b64encode(hashlib.sha512(tarball).digest()).decode()
            url = f"https://registry.npmjs.org/{name}/-/{name}-{version}.tgz"
            served[url] = tarball
            served[f"https://registry.npmjs.org/{name}/{version}"] = json.dumps(
                {"name": name, "version": version, "dist": {"tarball": url, "integrity": integrity}, **metadata}
            ).encode("utf-8")
            return integrity

        source_map = {
            "sources": ["../src/a.ts", "../../../node_modules/.pnpm/d3-array@2.0.0/node_modules/d3-array/src/index.js"],
            "sourcesContent": ["export {}", "export {}"],
        }
        script = "var mermaid;\n"
        integrity = release("mermaid", "12.0.0", {
            "LICENSE": ISC.format(who="Mermaid Maker"), "dist/mermaid.min.js": script, "dist/mermaid.min.js.map": json.dumps(source_map),
        }, license="ISC")
        array = release("d3-array", "2.0.0", {"LICENSE": ISC.format(who="Array Maker"), "license-tool.mjs": "code"})
        lockfile = (
            "importers:\n\n  packages/mermaid:\n    dependencies:\n      d3-array:\n        specifier: ^2\n        version: 2.0.0\n\n"
            f"packages:\n\n  d3-array@2.0.0:\n    resolution: {{integrity: {array}}}\n\nsnapshots:\n\n  d3-array@2.0.0: {{}}\n"
        )
        served["https://raw.githubusercontent.com/mermaid-js/mermaid/mermaid%4012.0.0/pnpm-lock.yaml"] = lockfile.encode("utf-8")
        self.tree.write(self.module.MERMAID_SCRIPT, script)
        self.tree.write(self.module.MERMAID_RECORD, f"version 12.0.0\nsource https://registry.npmjs.org/m.tgz\nintegrity {integrity}\nsha256 {sha256(script)}\n")

        def update():
            output = io.StringIO()
            with mock.patch.object(self.module, "fetch", lambda url: served[url]), redirect_stdout(output), redirect_stderr(output):
                return self.module.main(["--update-mermaid"]), output.getvalue()

        code, output = update()
        self.assertEqual(code, 0, output)
        self.passes("--check")
        components = json.loads(self.tree.read(self.module.COMPONENTS))
        self.assertEqual([(c["name"], c["version"], c["spdx"]) for c in components["components"]], [("d3-array", "2.0.0", "ISC")])
        self.assertIn("Copyright 2015 Array Maker", self.tree.read(self.module.MERMAID_TEXTS))
        self.assertNotIn("DOMPurify", self.tree.read(self.module.MERMAID_TEXTS))

        served["https://registry.npmjs.org/d3-array/-/d3-array-2.0.0.tgz"] += b"x"
        code, output = update()
        self.assertEqual(code, 1)
        self.assertIn("does not match the registry's integrity", output)

    def test_texts_come_only_from_the_known_hosts(self):
        for url in ("http://registry.npmjs.org/a", "https://example.invalid/a", "file:///etc/passwd", "https://registry.npmjs.org.example.invalid/a"):
            with self.assertRaises(self.module.NoticeError):
                self.module.fetch(url)

    # --- App bundle ------------------------------------------------------------

    def test_appstore_variant_omits_sparkle(self):
        folder, listed = self.bundle("appstore")
        self.assertNotIn("sparkle", listed)
        self.assertIn("alpha", listed)
        self.assertFalse(list(folder.glob("licenses/*parkle*")))
        _, listed = self.bundle("developer-id", app="Direct.app")
        self.assertEqual(listed["sparkle"]["linkage"], "dynamic")

    def test_every_component_of_a_bundle_has_its_license_text(self):
        folder, listed = self.bundle("developer-id", "freetds", "1.6.5")
        self.assertLessEqual({"alpha", "alpha/widget", "sparkle", "freetds", "mermaid", "npm/dompurify@3.4.12"}, set(listed))
        for item in listed.values():
            self.assertTrue(item["spdx"] and item["url"], item["id"])
            self.assertIn("license", [text["role"] for text in item["texts"]], item["id"])
            for text in item["texts"]:
                data = (folder / text["path"]).read_bytes()
                self.assertEqual(hashlib.sha256(data).hexdigest(), text["sha256"], text["path"])
        widget = (folder / listed["alpha/widget"]["texts"][0]["path"]).read_text(encoding="utf-8")
        self.assertEqual(widget, ISC.format(who="Widget Maker"))
        self.assertEqual((folder / self.module.NOTICES).read_text(encoding="utf-8"), self.tree.read(self.module.NOTICES))

    def test_text_shared_with_contained_code_is_named_after_its_package(self):
        self.tree.edit_json(self.module.MANIFEST, lambda m: m["packages"]["alpha"]["contains"].append({
            "id": "part", "name": "part", "url": "https://github.com/example/Sparkle", "paths": ["Sources/Alpha/a.swift"], "textsOf": "sparkle",
        }))
        self.passes("--update")
        folder, listed = self.bundle("developer-id")
        for identity in ("alpha/part", "sparkle"):
            self.assertEqual([text["path"] for text in listed[identity]["texts"]], ["licenses/sparkle-LICENSE.txt"])
        self.assertTrue((folder / "licenses/sparkle-LICENSE.txt").is_file())

    def test_freetds_notice_only_when_embedded(self):
        folder, listed = self.bundle("appstore")
        self.assertNotIn("freetds", listed)
        self.assertFalse((folder.parent / "NOTICE-FreeTDS.txt").exists())
        self.assertFalse((folder.parent / "LGPL-2.1.txt").exists())
        folder, listed = self.bundle("appstore", "freetds", "1.6.5", app="With.app")
        self.assertIn("freetds", listed)
        self.assertEqual((folder.parent / "LGPL-2.1.txt").read_text(encoding="utf-8"), "The LGPL text\n")
        self.assertTrue((folder.parent / "NOTICE-FreeTDS.txt").exists())

    def test_freetds_notice_carries_embedded_version(self):
        folder, listed = self.bundle("developer-id", "freetds", "1.6.7")
        # The license asks for the source at the place of the download, so the
        # notice names that copy as well as the project's own.
        offer = "https://download.example.com/freetds-1.6.7.tar.bz2"
        for path in (folder.parent / "NOTICE-FreeTDS.txt", folder / "licenses/NOTICE-FreeTDS.txt"):
            self.assertTrue(path.read_text(encoding="utf-8").endswith(
                "\nVERSION SHIPPED WITH THIS BUILD: FreeTDS 1.6.7\n"
                "Source: https://www.freetds.org/files/stable/freetds-1.6.7.tar.bz2\n"
                f"BerryDB's copy: {offer}\n"
            ), path)
        self.assertEqual(listed["freetds"]["version"], "1.6.7")
        self.assertEqual(listed["freetds"]["sourceOffer"], offer)
        self.assertNotIn("sourceInApp", listed["freetds"])
        folder, listed = self.bundle("appstore", "freetds", "1.6.7", app="Store.app")
        self.assertEqual(listed["freetds"]["sourceOffer"], offer)
        self.assertEqual(listed["freetds"]["sourceInApp"], "Contents/Resources/FreeTDS-source")
        self.assertIn(f"BerryDB's copy: Contents/Resources/FreeTDS-source in this app, and the complete release at {offer}\n", (folder / "licenses/NOTICE-FreeTDS.txt").read_text(encoding="utf-8"))
        code, output = self.tree.run("--bundle", str(folder), "--variant", "appstore", "--embedded", "freetds")
        self.assertEqual(code, 1)
        self.assertIn("--freetds-version", output)

    def test_check_bundle(self):
        folder, _ = self.bundle("developer-id", "freetds", "1.6.5")
        check = ("--check-bundle", str(folder), "--variant", "developer-id", "--embedded", "freetds")
        self.passes(*check)
        self.fails("--check-bundle", str(folder), "--variant", "appstore", "--embedded", "freetds", saying="lists sparkle, which is not in")
        index = folder / "Acknowledgements.json"
        data = json.loads(index.read_text(encoding="utf-8"))
        text = next(item for item in data["components"] if item["id"] == "alpha/widget")["texts"][0]["path"]
        (folder / text).unlink()
        self.fails(*check, saying=f"missing: {text}")
        data["components"] = [item for item in data["components"] if item["id"] != "alpha"]
        index.write_text(json.dumps(data), encoding="utf-8")
        self.fails(*check, saying="does not list alpha, which is in")
        index.unlink()
        self.fails(*check, saying="Acknowledgements.json: missing")

    def test_bundle_writes_only_into_an_app(self):
        self.fails("--bundle", str(self.tree.path("deploy")), "--variant", "appstore", saying="is not the Contents/Resources/Acknowledgements")

    def test_app_fixture_is_what_the_script_writes(self):
        """The app's decoder is tested on files this script wrote: an index
        and the texts it names. After a change of the format, write them again
        with UPDATE_APP_FIXTURE=1 and run the app's tests."""
        def change(manifest):
            alpha = manifest["packages"]["alpha"]
            alpha["upstream"] = "https://github.com/original/alpha"
            # Code without a version of its own, under the license of a package.
            alpha["contains"].append({
                "id": "part", "name": "part", "url": "https://github.com/example/Sparkle", "paths": ["Sources/Alpha/a.swift"], "textsOf": "sparkle",
            })

        self.tree.edit_json(self.module.MANIFEST, change)
        self.passes("--update")
        folder, listed = self.bundle("developer-id", "freetds", "1.6.5")
        named = {"Acknowledgements.json"} | {text["path"] for item in listed.values() for text in item["texts"]}
        written = {name: (folder / name).read_text(encoding="utf-8") for name in named}
        if os.environ.get(UPDATE_APP_FIXTURE) == "1":
            shutil.rmtree(APP_FIXTURE, ignore_errors=True)
            for name, content in written.items():
                (APP_FIXTURE / name).parent.mkdir(parents=True, exist_ok=True)
                (APP_FIXTURE / name).write_text(content, encoding="utf-8")
        committed = {
            path.relative_to(APP_FIXTURE).as_posix(): path.read_text(encoding="utf-8") for path in APP_FIXTURE.rglob("*") if path.is_file()
        }
        self.assertEqual(committed, written, f"run {UPDATE_APP_FIXTURE}=1 python3 scripts/third-party/{pathlib.Path(__file__).name}")

    # --- Output ----------------------------------------------------------------

    def test_generated_markdown_is_stable(self):
        before = self.snapshot()
        self.assertIn("Generated", before[self.module.NOTICES].decode("utf-8").split("\n", 1)[0])
        self.assertEqual(self.passes("--write"), "")
        self.assertEqual(self.passes("--update"), "")
        self.tree.edit_json("Package.resolved", lambda r: r["pins"].reverse())
        self.assertEqual(self.passes("--update"), "")
        after = self.snapshot()
        del before["Package.resolved"], after["Package.resolved"]
        self.assertEqual(before, after)

    def test_script_runs_on_the_python_of_the_command_line_tools(self):
        ast.parse(SCRIPT.read_text(encoding="utf-8"), feature_version=(3, 9))


class CopyrightTest(unittest.TestCase):
    def setUp(self):
        self.module = load(SCRIPT)

    def test_statements_are_told_from_sentences_about_copyright(self):
        text = "\n".join([
            " * Copyright (c) 1998-2011 The Project.  All rights reserved.", "Copyright The Project Authors", "(c) Cure53 and other contributors",
            "Copyright OpenJS Foundation and other contributors <https://openjsf.org/>", "Copyright © 2004, John Gruber", "/* Copyright 2010 One */",
            "Original copyright: Copyright (c) 2013 Chris", "Copyright [yyyy] [name of copyright owner]", "(c) You must retain, in the Source form of any Derivative Works",
            "AUTHORS OR COPYRIGHT HOLDERS BE LIABLE", "The above copyright notice and this permission notice", "the copyright owner or contributors",
            "2. Grant of Copyright License. Subject to the terms",
        ])
        self.assertEqual(self.module.copyright_lines(text), [
            "Copyright (c) 1998-2011 The Project", "Copyright The Project Authors", "(c) Cure53 and other contributors",
            "Copyright OpenJS Foundation and other contributors <https://openjsf.org/>", "Copyright © 2004, John Gruber", "Copyright 2010 One",
            "Original copyright: Copyright (c) 2013 Chris",
        ])

    def test_terms_do_not_depend_on_the_holder(self):
        digest = self.module.terms_digest
        self.assertEqual(digest(MIT.format(who="2020 One")), digest(MIT.format(who="1999-2004 Two")))
        self.assertNotEqual(digest(MIT.format(who="2020 One")), digest(MIT.format(who="2020 One").replace("free of charge", "for a fee")))


if __name__ == "__main__":
    unittest.main()
