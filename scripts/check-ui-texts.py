#!/usr/bin/env python3
"""Finds controls without a name.

VoiceOver reads the name of a control and Voice Control listens for it. A
button that shows only an icon has none unless the code gives it one: its
tooltip is no name, and what is read instead is the name of the symbol.

Checked in the Swift sources of the app:
  1. a control that shows only an icon has `.iconName(…)` or
     `.accessibilityLabel(…)`;
  2. any other symbol has such a name or `.accessibilityHidden(true)`.

This reads calls and closures, not types: a label built elsewhere counts as a
name. `// ui-texts: <reason>` on the line of a finding accepts it.

Run: python3 -I scripts/check-ui-texts.py [repository]
"""
import pathlib
import re
import sys

CONTROLS = r"Button|Menu|Toggle|Picker|Link|NavigationLink|ShareLink"
NAME = re.compile(r"\.(accessibilityLabel|iconName)\(")
SHOWN_TEXT = re.compile(r"(?<!\w)(Text|Label|TextField)\(")
ESCAPES = {"n": "\n", "t": "\t", "r": "\r", "0": "\0", '"': '"', "'": "'", "\\": "\\"}
GAP = "\N{REPLACEMENT CHARACTER}"  # Stands for a value put into a text.


class Source:
    """Swift code with its texts and comments blanked out, and the texts."""

    def __init__(self, text):
        self.text = text
        self.code = list(text)
        self.literals = {}  # Where one starts: what it says, None in the gaps.
        self._read(0, None)
        self.code = "".join(self.code)
        self.accepted = {
            number for number, line in enumerate(text.split("\n"), 1) if re.search(r"// ui-texts: \S", line)
        }

    def line(self, index):
        return self.text.count("\n", 0, index) + 1

    def _blank(self, start, end):
        for index in range(start, min(end, len(self.code))):
            if self.code[index] != "\n":
                self.code[index] = " "

    def _read(self, index, closing):
        depth = 0
        while index < len(self.text):
            if self.text.startswith("//", index):
                end = self.text.find("\n", index)
                end = len(self.text) if end < 0 else end
                self._blank(index, end)
                index = end
            elif self.text.startswith("/*", index):
                end = self.text.find("*/", index)
                end = len(self.text) if end < 0 else end + 2
                self._blank(index, end)
                index = end
            elif re.match(r'#*"', self.text[index:index + 5]):
                index = self._literal(index)
            else:
                character = self.text[index]
                if closing and character == "(":
                    depth += 1
                if closing and character == closing:
                    if depth == 0:
                        return index + 1
                    depth -= 1
                index += 1
        return index

    def _literal(self, start):
        marks = re.match(r"#*", self.text[start:]).group()
        index = start + len(marks)
        quote = '"""' if self.text.startswith('"""', index) else '"'
        index += len(quote)
        end, escape = quote + marks, "\\" + marks
        said, blank = [], index
        while index < len(self.text) and not self.text.startswith(end, index):
            if not self.text.startswith(escape, index):
                said.append(self.text[index])
                index += 1
                continue
            index += len(escape)
            mark = self.text[index]
            if mark == "(":
                self._blank(blank, index)
                said.append(GAP)
                index = blank = self._read(index + 1, ")")
            elif mark == "u":
                close = self.text.index("}", index)
                said.append(chr(int(self.text[index + 2:close], 16)))
                index = close + 1
            elif mark == "\n":
                index += 1
                index += len(re.match(r"[ \t]*", self.text[index:]).group())
            else:
                said.append(ESCAPES.get(mark, mark))
                index += 1
        self._blank(blank, index)
        said = "".join(said)
        if quote == '"""':
            indent = re.search(r"\n([ \t]*)$", said)
            indent = indent.group(1) if indent else ""
            said = re.sub(r"\n[ \t]*$", "", said).removeprefix("\n")
            said = said.removeprefix(indent).replace("\n" + indent, "\n")
        self.literals[start] = said
        return index + len(end)

    # Calls, with the closures and the modifiers that follow them.

    def _space(self, index):
        return index + len(re.match(r"\s*", self.code[index:index + 400]).group())

    def _close(self, index):
        depth = 0
        for match in re.compile(r"[(){}\[\]]").finditer(self.code, index):
            depth += 1 if match.group() in "({[" else -1
            if depth == 0:
                return match.end()
        return len(self.code)

    def _end_of_call(self, name):
        end = name
        opening = self._space(name)
        if self.code.startswith("(", opening):
            end = self._close(opening)
        while True:
            closure = re.compile(r"\s*(\w+:\s*)?\{").match(self.code, end)
            if not closure or (closure.group(1) and end == name):
                return end
            end = self._close(closure.end() - 1)

    def _end_of_modifiers(self, end):
        while True:
            modifier = re.compile(r"\s*\.\w+").match(self.code, end)
            if not modifier:
                return end
            end = self._end_of_call(modifier.end())

    def calls(self, names):
        for match in re.finditer(rf"(?<![\w.])({names})(?=\s*[({{])", self.code):
            end = self._end_of_call(match.end())
            yield match.start(), end, self._end_of_modifiers(end)

    def first_argument(self, start):
        return self._space(self.code.index("(", start) + 1) if "(" in self.code[start:start + 60] else None


def nameless(source):
    """Rules 1 and 2."""
    icons = [icon for icon in source.calls("Image") if re.match(r"Image\(\s*systemName", source.code[icon[0]:])]
    icons = [icon for icon in icons if ".accessibilityHidden(true)" not in source.code[icon[1]:icon[2]]]
    controls = list(source.calls(CONTROLS))
    for start, end, last in controls:
        # `Button(title)`, and not `Button(action: …)` or `Button { … }`.
        has_title = re.match(r'\w+\(\s*(?!role:|action:|isOn:|selection:)[\w".#]', source.code[start:end])
        # What a menu lists does not name the menu.
        labels = [label.end() - 1 for label in re.finditer(r"\blabel:\s*\{", source.code[start:end])]
        label = next((start + index for index in labels if source._close(start + index) == end), start)
        inside = [icon for icon in icons if label < icon[0] < end]
        has_text = has_title or SHOWN_TEXT.search(source.code, label, end)
        if inside and not has_text and not NAME.search(source.code, label, last):
            yield source.line(start), "a control that shows only an icon has no name"
            icons = [icon for icon in icons if icon not in inside]
    icon_closures = [
        (match.end(), source._close(match.end() - 1)) for match in re.finditer(r"\bicon:\s*\{", source.code)
    ]
    for start, end, last in icons:
        # The name of a control replaces what is in it, also the symbols.
        named = any(a < start < b and NAME.search(source.code, b, c) for a, b, c in controls)
        if not named and not any(a <= start < b for a, b in icon_closures) and not NAME.search(source.code, end, last):
            yield source.line(start), "a symbol is neither named nor hidden from VoiceOver"


def main(root):
    findings = []
    for folder in ("Packages/BerryUI/Sources", "App/Sources"):
        for path in sorted((root / folder).rglob("*.swift")):
            source = Source(path.read_text(encoding="utf-8"))
            for line, problem in nameless(source):
                if line not in source.accepted:
                    findings.append(f"{path.relative_to(root)}:{line}: {problem}")
    print("\n".join(findings) or "Every control has a name.")
    return 1 if findings else 0


if __name__ == "__main__":
    sys.exit(main(pathlib.Path(sys.argv[1] if len(sys.argv) > 1 else pathlib.Path(__file__).parent.parent)))
