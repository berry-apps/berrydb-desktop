#!/bin/sh
# Sign a release file with the Sparkle EdDSA key.
#
#   sign-update.sh <file>          print the signature of a DMG or a delta,
#                                  and nothing else
#   sign-update.sh <appcast.xml>   embed the signature in the feed, in place;
#                                  prints nothing
#
# Extracted from release.sh so the "cannot sign" path can be tested without
# running a build and two notarization round-trips. See
# scripts/test-sign-update.sh.
#
# The key comes from one of two places. Locally it stays in the login Keychain,
# where `generate_keys` put it, and sign_update finds it by itself. On a CI runner
# there is no such Keychain, so SPARKLE_PRIVATE_ED_KEY carries it instead.
set -eu

FILE="${1:?usage: sign-update.sh <dmg|delta|appcast.xml>}"

# The one sign_update SwiftPM unpacks from the pinned Sparkle release. A
# search of .build is not used: the same artifact also holds
# old_dsa_scripts/sign_update, a DSA script that takes other arguments, and
# `find | head -1` returned whichever the file system listed first.
SPARKLE_BIN="${SPARKLE_BIN:-.build/artifacts/sparkle/Sparkle/bin/sign_update}"

# The key goes in on stdin, which is what Sparkle documents:
#   echo "$PRIVATE_KEY_SECRET" | ./sign_update --ed-key-file -
# The older `-s <key>` is not merely deprecated, it now exits 1 and prints
# nothing (checked against Sparkle 2.9.4). Passing it this way also keeps the
# key out of the argument list, which every process on the machine can read;
# printf is a shell builtin, so the key is not in its argument list either.
run_sign_update() {
    if [ -n "${SPARKLE_PRIVATE_ED_KEY:-}" ]; then
        printf '%s\n' "$SPARKLE_PRIVATE_ED_KEY" | "$SPARKLE_BIN" --ed-key-file - "$@"
    else
        "$SPARKLE_BIN" "$@" </dev/null
    fi
}

if [ -x "$SPARKLE_BIN" ]; then
    case "$FILE" in
        *.xml)
            # sign_update treats a .xml path as a feed: it signs every byte,
            # appends a sparkle-signatures comment and rewrites the file. -p
            # is not passed: for a feed it prints nothing either way, and an
            # empty output must not read as an empty signature. Whether the
            # file now carries a valid signature is for the caller to check
            # with scripts/sparkle-feed-signature.swift, which knows the
            # public key; here only the block's presence is checked, not
            # anchored to a line start: 2.11.0 rewrites the feed through
            # XMLDocument when it adds its warning comment, the result has no
            # final newline, and the block follows </rss> on the same line.
            # stdout goes to stderr so this script's own output stays empty.
            run_sign_update "$FILE" >&2
            if ! grep -q '<!-- sparkle-signatures:$' "$FILE"; then
                echo "sign_update left no signature in $FILE. Refusing to publish an unsigned feed." >&2
                exit 1
            fi
            exit 0
            ;;
    esac
    # -p prints the bare signature instead of a full appcast enclosure attribute.
    SIG="$(run_sign_update -p "$FILE")"
    if [ -z "$SIG" ] && [ -n "${CI:-}" ]; then
        echo "sign_update produced an empty signature. Refusing to publish an unsigned update." >&2
        exit 1
    fi
    printf '%s' "$SIG"
    exit 0
fi

# Under automation this must be fatal. An unsigned appcast entry is a release the
# updater will refuse, and nobody reads a warning in a log that scrolled past —
# it surfaces weeks later as "updates stopped working". By hand it stays a
# warning, because producing an unsigned build while testing is legitimate.
if [ -n "${CI:-}" ]; then
    echo "sign_update not found at $SPARKLE_BIN and CI is set. Refusing to publish an unsigned update." >&2
    exit 1
fi
case "$FILE" in
    *.xml)
        # A feed is never published unsigned, by hand or not: upload-release.py
        # refuses one, so failing here is earlier, not stricter.
        echo "sign_update not found at $SPARKLE_BIN; cannot sign $FILE. Set SPARKLE_BIN." >&2
        exit 1
        ;;
esac
echo "sign_update not found at $SPARKLE_BIN — appcast entry will be UNSIGNED. Set SPARKLE_BIN." >&2
exit 0
