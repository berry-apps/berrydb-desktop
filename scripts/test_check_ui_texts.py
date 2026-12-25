#!/usr/bin/env python3
"""Tests for scripts/check-ui-texts.py: what it reports and what it accepts.

Run: python3 -I scripts/test_check_ui_texts.py
"""
import pathlib
import subprocess
import sys
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parent / "check-ui-texts.py"


class CheckUITextsTests(unittest.TestCase):
    def check(self, code):
        """The lines of the findings, and what they say."""
        with tempfile.TemporaryDirectory() as folder:
            sources = pathlib.Path(folder) / "Packages/BerryUI/Sources"
            sources.mkdir(parents=True)
            (sources / "View.swift").write_text(code, encoding="utf-8")
            run = subprocess.run([sys.executable, "-I", SCRIPT, folder], capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(run.stderr, "")
        findings = [line for line in run.stdout.splitlines() if "View.swift" in line]
        self.assertEqual(run.returncode, 1 if findings else 0)
        return findings

    def test_a_control_with_only_an_icon_needs_a_name(self):
        for code in (
            'Button { run() } label: { Image(systemName: "trash") }',
            'Button(action: run) { Image(systemName: "trash") }.help(title).buttonStyle(.plain)',
            'Button(role: .destructive) {\n    run()\n} label: {\n    Image(systemName: isOn ? "a" : "b")\n}\n.font(.body)',
            'Menu { Button { run() } label: { Text(title) } } label: { Image(systemName: "chevron.down") }',
            '// .iconName("said in a comment only")\nToggle(isOn: $on) { Image(systemName: "pin") }',
        ):
            with self.subTest(code):
                findings = self.check(code)
                self.assertEqual(len(findings), 1)
                self.assertIn("shows only an icon", findings[0])

    def test_a_named_control_passes(self):
        for code in (
            'Button { run() } label: { Image(systemName: "trash") }.buttonStyle(.plain).iconName(title)',
            'Button { run() } label: { Image(systemName: "trash").accessibilityLabel(title) }',
            'Button { run() } label: { Label(title, systemImage: "trash") }',
            'Button { run() } label: { HStack { Image(systemName: "trash").accessibilityHidden(true); Text(title) } }',
            'Button(title, systemImage: "trash") { run() }',
            'Button { run() } label: { Image(systemName: "trash") } // ui-texts: named by the row',
        ):
            with self.subTest(code):
                self.assertEqual(self.check(code), [])

    def test_any_other_symbol_is_named_or_hidden(self):
        self.assertIn("View.swift:2:", self.check('HStack {\n    Image(systemName: "bolt").font(.body)\n    Text(title)\n}')[0])
        beside_a_title = 'Button { run() } label: { HStack { Image(systemName: "bolt"); Text(title) } }'
        self.assertIn("neither named nor hidden", self.check(beside_a_title)[0])
        self.assertEqual(self.check('Image(systemName: "bolt").font(.body).accessibilityHidden(true)'), [])
        self.assertEqual(self.check('Image(systemName: "bolt").accessibilityLabel(title)'), [])
        self.assertEqual(self.check('Label { Text(title) } icon: { Image(systemName: "bolt").font(.body) }'), [])


if __name__ == "__main__":
    unittest.main()
