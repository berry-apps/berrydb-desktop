#!/usr/bin/env python3
"""Tests for scripts/list-warnings.py on logs written here."""
import os
import subprocess
import sys
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "list-warnings.py")


class ListWarnings(unittest.TestCase):
    def run_on(self, *logs, **environment):
        with tempfile.TemporaryDirectory() as folder:
            root = os.path.realpath(folder)
            names = []
            for index, text in enumerate(logs):
                names.append(os.path.join(root, f"{index}.log"))
                with open(names[-1], "w") as log:
                    log.write(text.replace("ROOT", root))
            page = os.path.join(root, "summary")
            result = subprocess.run(
                [sys.executable, "-I", SCRIPT, *names], cwd=root, capture_output=True, text=True,
                env={"PATH": os.environ["PATH"], "GITHUB_STEP_SUMMARY": page, **environment})
            self.assertEqual(result.returncode, 0, result.stderr)
            with open(page) as summary:
                return result.stdout, summary.read()

    def test_a_warning_shows_once(self):
        line = "ROOT/Packages/A/B.swift:12:5: warning: 'old' is deprecated\n"
        out, page = self.run_on("[1/2] Compiling A B.swift\n" + line + line, line)
        self.assertEqual(out, "Compiler warnings: 1\nPackages/A/B.swift:12:5: 'old' is deprecated\n")
        self.assertIn("Packages/A/B.swift:12:5: 'old' is deprecated", page)

    def test_colors_do_not_hide_one(self):
        out, _ = self.run_on("ROOT/App/B.swift:1:2: \x1b[1;35mwarning: \x1b[0mnever read\n")
        self.assertIn("App/B.swift:1:2: never read", out)

    def test_other_code_errors_and_quotes_are_left_out(self):
        out, _ = self.run_on(
            "ROOT/.build/checkouts/x/X.swift:1:2: warning: of a package\n"
            "/usr/include/x.h:1:2: warning: of the system\n"
            "ROOT/App/B.swift:1:2: error: broken\n"
            "ROOT/App/B.swift:1:2: note: here\n"
            " 12 | // App/B.swift:1:2: warning: in a source line\n")
        self.assertEqual(out, "Compiler warnings: 0\n")

    def test_an_annotation_only_on_github(self):
        log = "ROOT/App/B.swift:1:2: warning: 100% unused\n"
        self.assertNotIn("::warning", self.run_on(log)[0])
        self.assertIn(
            "::warning file=App/B.swift,line=1,col=2::100%25 unused\n", self.run_on(log, GITHUB_ACTIONS="true")[0])


if __name__ == "__main__":
    unittest.main()
