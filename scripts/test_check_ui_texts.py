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
    def check(self, code, english='"Known %@" = "Known %@";\n', vietnamese='"Known %@" = "Quen %@";\n'):
        """The lines of the findings, and what they say."""
        with tempfile.TemporaryDirectory() as folder:
            sources = pathlib.Path(folder) / "Packages/BerryUI/Sources"
            for language, table in (("en", english), ("vi", vietnamese)):
                (sources / f"Resources/{language}.lproj").mkdir(parents=True)
                (sources / f"Resources/{language}.lproj/Localizable.strings").write_text(table, encoding="utf-8")
            (sources / "View.swift").write_text(code, encoding="utf-8")
            run = subprocess.run([sys.executable, "-I", SCRIPT, folder], capture_output=True, text=True, encoding="utf-8")
        self.assertEqual(run.stderr, "")
        findings = [line for line in run.stdout.splitlines() if "View.swift" in line or ".lproj" in line]
        self.assertEqual(run.returncode, 1 if findings else 0)
        return findings

    def test_a_control_with_only_an_icon_needs_a_name(self):
        for code in (
            'Button { run() } label: { Image(systemName: "trash") }',
            'Button(action: run) { Image(systemName: "trash") }.help(title).buttonStyle(.plain)',
            'KeyValueWriteButton(role: .destructive) { await run() } label: { Image(systemName: "trash") }.help(title)',
            'Button(role: .destructive) {\n    run()\n} label: {\n    Image(systemName: isOn ? "a" : "b")\n}\n.font(.body)',
            'Menu { Button { run() } label: { Text(title) } } label: { Image(systemName: "chevron.down") }',
            'Button { run() } label: { Image(systemName: "trash").accessibilityHidden(true) }',
            'Button(action: run, label: { Image(systemName: "trash").accessibilityHidden(true) })',
            'Button { run() } label: { HStack(spacing: 4) { Image(systemName: "trash").accessibilityHidden(true) } }',
            'Row { Button { run() } label: { Image(systemName: "trash") } }.accessibilityElement(children: .ignore)',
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
            'Button { run() } label: { HStack { Image(systemName: "trash").accessibilityHidden(true); label } }',
            'Button(title, systemImage: "trash") { run() }',
            'Button { run() } label: { Image(systemName: "trash") } // ui-texts: named by the row',
            'Button { run() } label: { Image(systemName: "trash") }.buttonStyle(.plain).accessibilityHidden(true)',
            'HStack { Button { run() } label: { Image(systemName: "trash") } }\n    .padding(4)\n'
            '    .accessibilityElement(children: .ignore)\n    .accessibilityLabel(title)',
            'HStack { Button { run() } label: { Image(systemName: "trash") } }.accessibilityRepresentation { Text(title) }',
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

    # texts

    def test_a_text_is_in_every_table(self):
        self.assertEqual(self.check('Text(L("Known \\(name)"))'), [])
        self.assertIn("string table of en, vi", self.check('Text(L("New"))')[0])
        only_english = self.check('Text(L("New"))', english='"New" = "New";\n', vietnamese="")
        self.assertEqual([finding.split(": ")[0] for finding in only_english][0], "vi.lproj")
        self.assertIn("string table of vi", only_english[1])

    def test_a_key_is_in_a_table_once(self):
        twice = self.check("", vietnamese='"Known %@" = "Quen %@";\n"Known %@" = "Nho %@";\n')
        self.assertEqual(twice, ["vi.lproj: “Known %@” is there more than once"])

    def test_what_a_key_can_hold(self):
        code = 'L("\\(count) of \\(total(of: "all")) rows at 100%, \\"so far\\"")'
        self.assertEqual(self.check(code, *['"%1$lld of %2$@ rows at 100%%, \\"so far\\"" = "x";'] * 2), [])
        lines = 'String(localized: """\n    One \\\n    two.\n\n    Three\n    """)'
        self.assertEqual(self.check(lines, *['"One two.\\n\\nThree" = "x";'] * 2), [])

    def test_a_text_that_is_not_looked_up(self):
        self.assertIn("without being looked up", self.check('Text("Hello")')[0])
        self.assertIn("without being looked up", self.check('row.help("Drag \\(name) here")')[0])
        self.assertIn("reads as Markdown", self.check('Text("\\(count)")')[0])
        for code in ('Text(verbatim: "Hello")', 'Text(verbatim: "\\(count)")', 'Text("·")', 'Button("NULL") {}', 'Button(L("Known \\(name)")) {}', 'print("Text(")'):
            with self.subTest(code):
                self.assertEqual(self.check(code), [])


if __name__ == "__main__":
    unittest.main()
