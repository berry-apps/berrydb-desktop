#!/usr/bin/env python3
"""Checks that recorded calls of swift test run every test exactly once.

Usage: check-test-division.py <file with one call per line>

A line is the arguments of one call, `test ...`; other lines are ignored.
swift test compares the patterns with names such as
`BerryUITests.WindowFitTests/aTest()`, and `BerryUITests.aTest()` for a test
without a suite. The names here are those of every test target and every type
in its folder, and for each target some that no filter can know: one for each
letter, also with SQLServer in it, and tests without a suite.
"""

import pathlib, re, string, sys

calls = []
for line in open(sys.argv[1]):
    words = line.split()
    if words[:1] != ["test"]:
        continue
    given = {"--filter": [], "--skip": []}
    for option, value in zip(words, words[1:]):
        if option in given:
            given[option].append(re.compile(value))
    calls.append(given)

root = pathlib.Path(__file__).resolve().parent.parent
targets = re.findall(r'\.testTarget\(\s*name: "(\w+)"(?:(?!\.testTarget\()[\s\S])*?path: "([^"]+)"', (root / "Package.swift").read_text())
names = set()
for target, folder in targets:
    found = {letter + end for letter in string.ascii_letters + "_" for end in ("newTests/aTest()", "newSQLServerTests/aTest()")}
    found |= {"aTest()", "ATest()", "`a test`()", "onSQLServer()"}
    for file in (root / folder).rglob("*.swift"):
        types = re.findall(r"^(?:[@\w(). ]+ )?(?:struct|class|enum|actor|extension) (\w+)", file.read_text(), re.M)
        found |= {name + "/aTest()" for name in types}
    names |= {target + "." + name for name in found}

def runs(call, name):
    chosen = not call["--filter"] or any(pattern.search(name) for pattern in call["--filter"])
    return chosen and not any(pattern.search(name) for pattern in call["--skip"])

wrong = 0
for name in sorted(names):
    count = sum(runs(call, name) for call in calls)
    if count != 1:
        wrong += 1
        print(f"{name} runs {count} times")
for alone in ("BerryUITests.WindowFitTests/", "BerryDBMCPTests.BerryMCPStdioTests/"):
    own = {name for name in names if name.startswith(alone)}
    beside = {name for call in calls if any(runs(call, name) for name in own) for name in names - own if runs(call, name)}
    if not own or beside:
        wrong += 1
        print(f"{alone}: {len(own)} names, with {len(beside)} others in the same call")
print(f"{len(names)} names of {len(targets)} test targets in {len(calls)} calls")
sys.exit(1 if wrong else 0)
