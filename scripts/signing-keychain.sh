#!/bin/bash
# Makes the keychain a release job signs from, and removes it.
#
# Usage:
#   signing-keychain.sh create KEYCHAIN P12 PASSWORD [P12 PASSWORD ...]
#       Makes KEYCHAIN the default keychain and imports certificates into it.
#       P12 and PASSWORD are the names of environment variables: one holds a
#       .p12 file in base64, the other its password.
#   signing-keychain.sh delete KEYCHAIN
#
# Every process on the machine can read the arguments of every other one, so
# no password is an argument here. security takes a keychain or .p12 password
# only as an argument, but `security -i` reads whole commands from standard
# input. The keychain's own password is random, new for each keychain and
# known only to this script: codesign and productbuild reach the keys through
# the partition list, not through the password.
#
# Never `set -x` here: GitHub masks a secret's exact value in logs, but not
# the decoded bytes or anything derived from them.
set -euo pipefail

usage() { echo "usage: signing-keychain.sh create KEYCHAIN P12 PASSWORD [P12 PASSWORD ...] | delete KEYCHAIN" >&2; exit 2; }
fail() { echo "signing-keychain: $*" >&2; exit 1; }

# word <text>: the text as one word of a `security -i` command. Between double
# quotes it reads \" and \\ as the character and every other character as it
# is (observed with the security tool of macOS 27.3).
word() {
  local text="${1//\\/\\\\}"
  printf '"%s"' "${text//\"/\\\"}"
}
# run <command line>: printf is a shell builtin, so the line is in no
# process's arguments. The exit status is that of the command.
run() { printf '%s\n' "$1" | security -i; }

[ $# -ge 2 ] || usage
ACTION="$1"
KEYCHAIN="$2"
shift 2

case "$ACTION" in
  create)
    [ $# -ge 2 ] && [ $(($# % 2)) -eq 0 ] || usage
    for name in "$@"; do
      [ -n "${!name:-}" ] || fail "$name is empty or missing"
    done
    PASSWORD="$(head -c 32 /dev/urandom | od -An -v -tx1 | tr -d ' \n')"
    # security tells the format of the file from its name. mktemp uses TMPDIR
    # only in a path it is given (its manual page on macOS), and the caller may
    # have chosen a folder that ends with the run.
    WORK="$(mktemp -d "${TMPDIR:-/tmp}/signing-keychain.XXXXXX")"
    trap 'rm -rf "$WORK"' EXIT
    P12="$WORK/certificate.p12"
    umask 077
    run "create-keychain -p $PASSWORD $(word "$KEYCHAIN")"
    security default-keychain -s "$KEYCHAIN"
    run "unlock-keychain -p $PASSWORD $(word "$KEYCHAIN")"
    # Without this the keychain locks itself part-way through a long wait for
    # Apple's notary service or App Store Connect.
    security set-keychain-settings -lut 3600 "$KEYCHAIN"
    while [ $# -gt 0 ]; do
      printf '%s' "${!1}" | base64 --decode > "$P12"
      run "import $(word "$P12") -k $(word "$KEYCHAIN") -P $(word "${!2}") -T /usr/bin/codesign -T /usr/bin/productbuild"
      shift 2
    done
    # Without this, codesign and productbuild block on an authorization dialog
    # nobody can answer, and the job dies on its time limit with no error that
    # says why. The list it prints names every key's attributes.
    run "set-key-partition-list -S apple-tool:,apple: -s -k $PASSWORD $(word "$KEYCHAIN")" >/dev/null
    ;;
  delete)
    [ $# -eq 0 ] || usage
    security delete-keychain "$KEYCHAIN" 2>/dev/null || true
    ;;
  *) usage ;;
esac
