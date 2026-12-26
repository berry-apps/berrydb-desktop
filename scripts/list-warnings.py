#!/usr/bin/env python3
"""Lists each compiler warning of this repository's own code once.

    list-warnings.py <build log>...

A build log repeats a warning for every file compiled with it, among
thousands of other lines. Warnings of the packages in .build are left out. On
GitHub each one also becomes an annotation, and the list goes to the page of
the run. A warning never fails the build: another compiler finds others.
"""
import os
import re
import sys

LINE = re.compile(r"^(?P<file>/\S.*?\.(?:swift|c|h|m)):(?P<line>\d+):(?P<column>\d+): warning: (?P<text>.*)$")
COLOR = re.compile(r"\x1b\[[0-9;]*m")


def warnings(lines, root):
    found = set()
    for line in lines:
        match = LINE.match(COLOR.sub("", line.rstrip()))
        if not match:
            continue
        path = os.path.relpath(match["file"], root)
        if path.startswith("..") or path.startswith(".build"):
            continue
        found.add((path, int(match["line"]), int(match["column"]), match["text"]))
    return sorted(found)


def escaped(text):
    return text.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")


def main(logs):
    found = set()
    for log in logs:
        with open(log, errors="replace") as lines:
            found.update(warnings(lines, os.getcwd()))
    listed = [f"{path}:{line}:{column}: {text}" for path, line, column, text in sorted(found)]
    title = f"Compiler warnings: {len(listed)}"
    print("\n".join([title] + listed))
    if os.environ.get("GITHUB_ACTIONS") == "true":
        for path, line, column, text in sorted(found):
            print(f"::warning file={path},line={line},col={column}::{escaped(text)}")
    summary = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary:
        with open(summary, "a") as page:
            page.write("\n".join([f"### {title}", ""] + [f"    {line}" for line in listed]) + "\n")


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    main(sys.argv[1:])
