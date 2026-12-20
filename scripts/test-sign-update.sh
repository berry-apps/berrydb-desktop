#!/bin/sh
# Tests for scripts/sign-update.sh. Runs in about a second: every case uses a stub
# sign_update, so nothing here signs, builds or reaches the network.
set -eu

# GitHub Actions sets CI for every step. Each case below that wants CI
# behaviour sets it itself, so the local-run cases must not inherit it.
unset CI

SCRIPT="$(cd "$(dirname "$0")" && pwd)/sign-update.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
FAILURES=0

pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; echo "       $2"; FAILURES=$((FAILURES + 1)); }

# The real sign_update, for the last cases. Without it they print "skip" and
# the run still passes, which is right on a checkout that has not been built.
# ci.yml runs this after `swift build` and sets REQUIRE_REAL_SIGN_UPDATE=1, so
# that a binary missing from the expected path (the release step's SPARKLE_BIN)
# fails there instead of leaving those cases unrun.
REAL="${SPARKLE_REAL_SIGN_UPDATE:-.build/artifacts/sparkle/Sparkle/bin/sign_update}"
if [ "${REQUIRE_REAL_SIGN_UPDATE:-}" = 1 ] && [ ! -x "$REAL" ]; then
  echo "FAIL - REQUIRE_REAL_SIGN_UPDATE=1 but no executable sign_update at $REAL"
  exit 1
fi

DMG="$TMP/BerryDB-1.0.0.dmg"
echo "not really a dmg" > "$DMG"

# A stub standing in for Sparkle's sign_update. Echoes the arguments it was given
# to $TMP/args so the tests can assert how it was invoked, then prints a signature
# the way `sign_update -p` does: the bare signature, no XML around it.
STUB="$TMP/sign_update"
cat > "$STUB" <<'STUB_EOF'
#!/bin/sh
printf '%s\n' "$*" > "$(dirname "$0")/args"
cat > "$(dirname "$0")/stdin" 2>/dev/null || true
echo "SIGNATURE_FROM_STUB"
STUB_EOF
chmod +x "$STUB"

# 1. Signs with an explicit key and prints ONLY the signature.
OUT="$(SPARKLE_BIN="$STUB" SPARKLE_PRIVATE_ED_KEY="testkey123" sh "$SCRIPT" "$DMG")"
[ "$OUT" = "SIGNATURE_FROM_STUB" ] \
  && pass "prints only the signature" \
  || fail "prints only the signature" "got: $OUT"

# 2. The key arrives on stdin, never in the argument list. `-s <key>` was how
#    this used to work; Sparkle 2.9.4 exits 1 and prints nothing for it, and
#    arguments are readable by every process on the machine besides.
ARGS="$(cat "$TMP/args")"
case "$ARGS" in
  *"--ed-key-file -"*) pass "reads the key from stdin via --ed-key-file -" ;;
  *) fail "reads the key from stdin via --ed-key-file -" "args were: $ARGS" ;;
esac
case "$ARGS" in
  *testkey123*) fail "keeps the key out of the argument list" "args were: $ARGS" ;;
  *) pass "keeps the key out of the argument list" ;;
esac
case "$(cat "$TMP/stdin" 2>/dev/null)" in
  *testkey123*) pass "the key actually reaches stdin" ;;
  *) fail "the key actually reaches stdin" "stdin was: $(cat "$TMP/stdin" 2>/dev/null)" ;;
esac
case "$ARGS" in
  *-p*) pass "asks sign_update for print-only output" ;;
  *) fail "asks sign_update for print-only output" "args were: $ARGS" ;;
esac

# 3. With no key set it must NOT pass --ed-key-file, so sign_update falls back
#    to the Keychain. That is the path a local release uses.
SPARKLE_BIN="$STUB" sh "$SCRIPT" "$DMG" >/dev/null </dev/null
ARGS="$(cat "$TMP/args")"
case "$ARGS" in
  *--ed-key-file*) fail "omits --ed-key-file when no key is set" "args were: $ARGS" ;;
  *) pass "omits --ed-key-file when no key is set" ;;
esac

# 4. Signing unavailable, running locally: warn, print nothing, succeed.
#    Releasing an unsigned build by hand while testing is legitimate.
set +e
OUT="$(SPARKLE_BIN="$TMP/does-not-exist" sh "$SCRIPT" "$DMG" 2>"$TMP/err" </dev/null)"
CODE=$?
set -e
[ "$CODE" -eq 0 ] && [ -z "$OUT" ] \
  && pass "unavailable + no CI: exits 0 with empty output" \
  || fail "unavailable + no CI: exits 0 with empty output" "exit=$CODE out=$OUT"
grep -q "UNSIGNED" "$TMP/err" \
  && pass "unavailable + no CI: warns on stderr" \
  || fail "unavailable + no CI: warns on stderr" "stderr: $(cat "$TMP/err")"

# 5. Signing unavailable under CI: fatal. An unsigned appcast entry published by
#    automation is a release users cannot install, discovered only by report.
set +e
CI=1 SPARKLE_BIN="$TMP/does-not-exist" sh "$SCRIPT" "$DMG" >/dev/null 2>"$TMP/err" </dev/null
CODE=$?
set -e
[ "$CODE" -ne 0 ] \
  && pass "unavailable + CI: exits non-zero" \
  || fail "unavailable + CI: exits non-zero" "exit=$CODE"

# 6. A stub that prints nothing must also be fatal under CI — an empty signature is
#    just as unusable as no signing at all.
EMPTY="$TMP/sign_update_empty"
printf '#!/bin/sh\nexit 0\n' > "$EMPTY"
chmod +x "$EMPTY"
set +e
CI=1 SPARKLE_BIN="$EMPTY" SPARKLE_PRIVATE_ED_KEY="k" sh "$SCRIPT" "$DMG" >/dev/null 2>&1 </dev/null
CODE=$?
set -e
[ "$CODE" -ne 0 ] \
  && pass "empty signature + CI: exits non-zero" \
  || fail "empty signature + CI: exits non-zero" "exit=$CODE"

# 7. A feed is signed in place, without -p, and the script prints nothing.
#    `-p` made sign_update print nothing for a feed, which read as an empty
#    signature; the stub below appends a block the way sign_update does.
FEED_STUB="$TMP/sign_update_feed"
cat > "$FEED_STUB" <<'STUB_EOF'
#!/bin/sh
printf '%s\n' "$*" > "$(dirname "$0")/args"
cat > "$(dirname "$0")/stdin" 2>/dev/null || true
for last; do :; done
printf '<!-- sparkle-signatures:\nedSignature: STUB\nlength: 1\n-->\n' >> "$last"
echo "<!-- Updated signature inside appcast.xml -->"
STUB_EOF
chmod +x "$FEED_STUB"
FEED="$TMP/appcast.xml"
printf '<rss/>\n' > "$FEED"
set +e
OUT="$(CI=1 SPARKLE_BIN="$FEED_STUB" SPARKLE_PRIVATE_ED_KEY="testkey123" sh "$SCRIPT" "$FEED" 2>/dev/null)"
CODE=$?
set -e
ARGS="$(cat "$TMP/args")"
[ "$CODE" -eq 0 ] && [ -z "$OUT" ] \
  && pass "feed: exits 0 and prints nothing on stdout" \
  || fail "feed: exits 0 and prints nothing on stdout" "exit=$CODE out=$OUT"
case " $ARGS " in
  *" -p "*) fail "feed: signed without -p" "args were: $ARGS" ;;
  *) pass "feed: signed without -p" ;;
esac
case "$ARGS" in
  *testkey123*) fail "feed: keeps the key out of the argument list" "args were: $ARGS" ;;
  *"--ed-key-file -"*) pass "feed: keeps the key out of the argument list" ;;
  *) fail "feed: keeps the key out of the argument list" "args were: $ARGS" ;;
esac
grep -q '^<!-- sparkle-signatures:$' "$FEED" \
  && pass "feed: the signature block is in the file" \
  || fail "feed: the signature block is in the file" "$(cat "$FEED")"

# 8. A sign_update that leaves the feed without a block fails, whatever it
#    printed and whatever its exit status: 2.11.0 exits 0 after "failed to
#    parse XML data" too.
printf '<rss/>\n' > "$FEED"
set +e
SPARKLE_BIN="$STUB" SPARKLE_PRIVATE_ED_KEY="k" sh "$SCRIPT" "$FEED" >/dev/null 2>&1 </dev/null
CODE=$?
set -e
[ "$CODE" -ne 0 ] \
  && pass "feed: no signature block left behind exits non-zero" \
  || fail "feed: no signature block left behind exits non-zero" "exit=$CODE"

# 9. A feed is never left unsigned silently, even outside CI.
set +e
SPARKLE_BIN="$TMP/does-not-exist" sh "$SCRIPT" "$FEED" >/dev/null 2>&1 </dev/null
CODE=$?
set -e
[ "$CODE" -ne 0 ] \
  && pass "feed: unavailable sign_update exits non-zero without CI" \
  || fail "feed: unavailable sign_update exits non-zero without CI" "exit=$CODE"

# 10. Without SPARKLE_BIN the script uses the exact artifact path, never
#     old_dsa_scripts/sign_update from the same artifact. The decoy sits
#     where `find .build | head -1` used to pick it up first.
SANDBOX="$TMP/sandbox"
mkdir -p "$SANDBOX/.build/artifacts/sparkle/Sparkle/bin/old_dsa_scripts"
printf '#!/bin/sh\necho DSA_DECOY\n' > "$SANDBOX/.build/artifacts/sparkle/Sparkle/bin/old_dsa_scripts/sign_update"
printf '#!/bin/sh\necho EDDSA_SIGNATURE\n' > "$SANDBOX/.build/artifacts/sparkle/Sparkle/bin/sign_update"
chmod +x "$SANDBOX/.build/artifacts/sparkle/Sparkle/bin/old_dsa_scripts/sign_update" \
         "$SANDBOX/.build/artifacts/sparkle/Sparkle/bin/sign_update"
OUT="$(cd "$SANDBOX" && env -u SPARKLE_BIN sh "$SCRIPT" "$DMG" </dev/null)"
[ "$OUT" = "EDDSA_SIGNATURE" ] \
  && pass "default path is the artifact's bin/sign_update" \
  || fail "default path is the artifact's bin/sign_update" "got: $OUT"
rm "$SANDBOX/.build/artifacts/sparkle/Sparkle/bin/sign_update"
set +e
OUT="$(cd "$SANDBOX" && CI=1 env -u SPARKLE_BIN sh "$SCRIPT" "$DMG" 2>/dev/null </dev/null)"
CODE=$?
set -e
[ "$CODE" -ne 0 ] && [ "$OUT" != "DSA_DECOY" ] \
  && pass "never falls back to old_dsa_scripts/sign_update" \
  || fail "never falls back to old_dsa_scripts/sign_update" "exit=$CODE out=$OUT"

# 11. Against the REAL sign_update. Every case above uses a stub, and a stub
#     accepts whatever it is handed -- which is exactly how `-s <key>` survived
#     here after Sparkle stopped honouring it. Deliberately no Keychain:
#     generate_keys prompts for access, and a prompt in a test is a hang. A
#     bogus key is enough to tell "option removed" from "key rejected".
#     SPARKLE_REAL_SIGN_UPDATE points at another build's binary when this
#     checkout has not been built.
if [ -x "$REAL" ]; then
  set +e
  printf 'not-a-real-key\n' | "$REAL" --ed-key-file - -p "$DMG" >/dev/null 2>"$TMP/real"
  set -e
  if grep -qiE 'unknown option|unexpected argument|invalid option' "$TMP/real"; then
    fail "real sign_update still accepts --ed-key-file" "$(head -c 160 "$TMP/real")"
  else
    pass "real sign_update still accepts --ed-key-file"
  fi
  set +e
  printf 'not-a-real-key\n' | "$REAL" -s dummy -p "$DMG" >/dev/null 2>"$TMP/real2"
  set -e
  if grep -qi 'deprecated' "$TMP/real2"; then
    pass "real sign_update confirms -s is deprecated (why we moved off it)"
  else
    echo "note - -s no longer warns; the reason for --ed-key-file may have changed"
  fi
else
  echo "skip - real sign_update unavailable (build first, or set SPARKLE_REAL_SIGN_UPDATE)"
fi

echo
if [ "$FAILURES" -eq 0 ]; then
  echo "All sign-update tests passed."
else
  echo "$FAILURES test(s) failed."
  exit 1
fi
