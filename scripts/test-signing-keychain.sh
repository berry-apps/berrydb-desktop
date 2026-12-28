#!/bin/bash
# Tests for scripts/signing-keychain.sh. The security tool is a stub: it
# records the arguments it is started with, which any process on the machine
# can read, apart from the commands it reads from standard input, and splits
# those as `security -i` does. No keychain of this machine is touched.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

mkdir "$TMP/bin" "$TMP/temp"
cat > "$TMP/bin/security" <<'STUB'
#!/usr/bin/python3 -I
# Double quotes hold a backslash escape, which is what the script writes and
# what `security -i` was observed to read.
import json, os, shlex, sys
arguments = sys.argv[1:]
with open(os.environ["LOG"] + ".arguments", "a") as log:
    log.write(" ".join(arguments) + "\n")
commands = [arguments]
if arguments == ["-i"]:
    commands = [shlex.split(line) for line in sys.stdin]
for command in commands:
    if command[0] == "import":
        with open(command[1], "rb") as file:
            command = command + ["content:" + file.read().decode(), "mode:%o" % (os.stat(command[1]).st_mode & 0o777)]
    with open(os.environ["LOG"], "a") as log:
        log.write(json.dumps(command) + "\n")
    if command[0] == os.environ.get("FAKE_FAILS"):
        sys.exit(50)
STUB
chmod +x "$TMP/bin/security"

# run <argument...>: the script with two certificates in its environment, the
# passwords as awkward as a password generator makes them.
PASSWORD_A='a "quoted" \ back$(slash) `tick` '"'"'single'"'"' #1'
PASSWORD_B='plain-B'
run() {
  : > "$TMP/log"; : > "$TMP/log.arguments"
  env -i PATH="$TMP/bin:/usr/bin:/bin" LOG="$TMP/log" TMPDIR="$TMP/temp" ${FAKE_FAILS:+FAKE_FAILS="$FAKE_FAILS"} \
    A_P12="$(printf 'certificate A' | base64)" A_PASSWORD="$PASSWORD_A" \
    B_P12="$(printf 'certificate B' | base64)" B_PASSWORD="$PASSWORD_B" \
    bash "$ROOT/scripts/signing-keychain.sh" "$@" > "$TMP/out" 2>&1
}
# column <command> <expression over the command's words c>: from the log.
column() { python3 -I -c 'import json, sys
for line in open(sys.argv[1]):
    c = json.loads(line)
    if c[0] == sys.argv[2]: print(eval(sys.argv[3]))' "$TMP/log" "$1" "$2"; }

if run create test.keychain A_P12 A_PASSWORD B_P12 B_PASSWORD; then
  pass "the keychain is made"
else
  fail "the keychain is made" "$(cat "$TMP/out")"
fi
[ "$(column import 'c[c.index("-P") + 1]')" = "$PASSWORD_A"$'\n'"$PASSWORD_B" ] \
  && pass "each certificate is imported with its password, character for character" \
  || fail "each certificate is imported with its password, character for character" "$(cat "$TMP/log")"
[ "$(column import 'c[-2] + " " + c[-1]')" = $'content:certificate A mode:600\ncontent:certificate B mode:600' ] \
  && pass "each certificate is decoded into a file only its owner reads" \
  || fail "each certificate is decoded into a file only its owner reads" "$(cat "$TMP/log")"
[ -z "$(column import 'c[1]' | grep -vF "$TMP/temp/")" ] \
  && pass "each certificate is decoded in the temporary folder the caller chose" \
  || fail "each certificate is decoded in the temporary folder the caller chose" "$(cat "$TMP/log")"
KEYCHAIN_PASSWORD="$(column create-keychain 'c[c.index("-p") + 1]')"
[[ "$KEYCHAIN_PASSWORD" =~ ^[0-9a-f]{64}$ ]] \
  && [ "$(column unlock-keychain 'c[c.index("-p") + 1]')" = "$KEYCHAIN_PASSWORD" ] \
  && [ "$(column set-key-partition-list 'c[c.index("-k") + 1]')" = "$KEYCHAIN_PASSWORD" ] \
  && pass "the keychain has a random password, used for all of it" \
  || fail "the keychain has a random password, used for all of it" "$(cat "$TMP/log")"
leaked=""
for secret in "$PASSWORD_A" "$PASSWORD_B" "$KEYCHAIN_PASSWORD"; do
  if grep -qF -- "$secret" "$TMP/log.arguments" "$TMP/out"; then leaked="$leaked [$secret]"; fi
done
[ -z "$leaked" ] && grep -qx -- "-i" "$TMP/log.arguments" \
  && pass "no password is in an argument or in the output" \
  || fail "no password is in an argument or in the output" "$leaked $(cat "$TMP/log.arguments")"
[ -z "$(ls -A "$TMP/temp")" ] \
  && pass "no certificate file is left behind" || fail "no certificate file is left behind" "$(ls -A "$TMP/temp")"
first="$KEYCHAIN_PASSWORD"
run create test.keychain A_P12 A_PASSWORD
[ "$(column create-keychain 'c[c.index("-p") + 1]')" != "$first" ] \
  && pass "the next keychain has another password" || fail "the next keychain has another password" "$first"

for command in create-keychain import set-key-partition-list; do
  if ! FAKE_FAILS="$command" run create test.keychain A_P12 A_PASSWORD && [ -z "$(ls -A "$TMP/temp")" ]; then
    pass "a failure of $command stops the script, with no file left"
  else
    fail "a failure of $command stops the script, with no file left" "$(cat "$TMP/out"; ls -A "$TMP/temp")"
  fi
done
if ! run create test.keychain A_P12 MISSING_PASSWORD && grep -q "MISSING_PASSWORD" "$TMP/out" && [ ! -s "$TMP/log" ]; then
  pass "a missing secret is named before anything is made"
else
  fail "a missing secret is named before anything is made" "$(cat "$TMP/out" "$TMP/log")"
fi

run delete test.keychain && [ "$(column delete-keychain 'c[1]')" = test.keychain ] \
  && pass "delete removes the keychain" || fail "delete removes the keychain" "$(cat "$TMP/out" "$TMP/log")"
FAKE_FAILS=delete-keychain run delete test.keychain \
  && pass "delete passes when there is no keychain" || fail "delete passes when there is no keychain" "$(cat "$TMP/out")"

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "All signing-keychain.sh tests passed."
else
  echo "$FAILURES test(s) failed."
  exit 1
fi
