#!/bin/sh
# Reads deploy/release-values.txt, the public values of a release: the update
# key, the feed, download and backend addresses and the licence key. Every
# workflow and script takes them from there through this script.
#
# Usage:
#   release-values.sh get NAME
#       Prints one value.
#   release-values.sh export NAME...
#       Prints `export NAME='value'` lines for a script to eval. Fails when
#       the environment already holds another value for one of them, so a
#       leftover line in deploy/.env cannot decide what a release embeds.
#   release-values.sh exec COMMAND [ARGUMENT...]
#       Runs the command with every value in its environment, in place of
#       whatever the environment held.
#   release-values.sh check-app APP developer-id|app-store
#       Reads the values back from the app's Info.plist and fails unless they
#       are those of the file. A release build takes the backend address and
#       the licence key from there only, so a missing one would leave it
#       without its service. A Developer ID app must also ask for a signed
#       feed that names it. An App Store build has no updater, so there every
#       key that starts with SU fails too.
#
# Every call checks the whole file first: each name once, no other name, keys
# of 32 bytes in base64, none of them the development key, and https://
# addresses. The allowed characters need
# no quoting in a shell or in XML.
#
# Exit: 0 done, 1 a value is missing, malformed or different, 2 usage error.
set -eu

FILE="$(cd "$(dirname "$0")/.." && pwd)/deploy/release-values.txt"
NAMES="SU_PUBLIC_ED_KEY SU_PREVIOUS_PUBLIC_ED_KEY SU_FEED_URL DOWNLOAD_BASE_URL BERRYDB_BACKEND_URL BERRYDB_LICENSE_PUBLIC_KEY"
# The licence key of local builds (Packages/BerryLicense/Sources).
DEV_KEY="QO61pbhIAIDcPXg6qAfoNzLXZWIozEEJ9offnvoc1Xk="

fail() { echo "release-values: $*" >&2; exit 1; }
usage() { echo "usage: release-values.sh get NAME | export NAME... | exec COMMAND... | check-app APP developer-id|app-store" >&2; exit 2; }

value() { sed -n "s/^$1=//p" "$FILE"; }
known() { case " $NAMES " in *" $1 "*) ;; *) fail "$1 is not a value of deploy/release-values.txt" ;; esac; }

[ -f "$FILE" ] || fail "deploy/release-values.txt is missing"
for name in $NAMES; do
    [ "$(grep -c "^$name=" "$FILE")" = 1 ] || fail "deploy/release-values.txt must hold $name exactly once"
    case "$name" in
        *_KEY) pattern='[A-Za-z0-9+/]{43}=' ;;
        *) pattern='https://[A-Za-z0-9.-]+(/[A-Za-z0-9._-]+)*' ;;
    esac
    [ "$name" = SU_PREVIOUS_PUBLIC_ED_KEY ] && [ -z "$(value "$name")" ] && continue
    value "$name" | grep -Eqx "$pattern" || fail "$name in deploy/release-values.txt is empty or malformed"
    [ "$(value "$name")" != "$DEV_KEY" ] || fail "$name in deploy/release-values.txt is the development key"
done
others="$(grep -vE "^(#.*|$(echo "$NAMES" | sed 's/ /=.*|/g')=.*)?\$" "$FILE" || true)"
[ -z "$others" ] || fail "deploy/release-values.txt holds a line this script does not read: $others"

# info <plist> <key>: the key's value, or nothing. Some plutil versions
# report a missing key on standard output with exit status 0.
info() {
    out="$(plutil -extract "$2" raw -o - "$1" 2>/dev/null)" || return 0
    case "$out" in *"Could not extract value"*) return 0 ;; esac
    printf '%s\n' "$out"
}

command="${1:-}"
[ $# -eq 0 ] || shift
case "$command" in
    get)
        [ $# -eq 1 ] || usage
        known "$1"
        value "$1"
        ;;
    export)
        [ $# -ge 1 ] || usage
        for name in "$@"; do
            known "$name"
            held="$(printenv "$name" || true)"
            [ -z "$held" ] || [ "$held" = "$(value "$name")" ] \
                || fail "the environment or deploy/.env sets $name to another value than deploy/release-values.txt; remove it there"
            printf "export %s='%s'\n" "$name" "$(value "$name")"
        done
        ;;
    exec)
        [ $# -ge 1 ] || usage
        for name in $NAMES; do
            export "$name=$(value "$name")"
        done
        exec "$@"
        ;;
    check-app)
        [ $# -eq 2 ] || usage
        plist="$1/Contents/Info.plist"
        plutil -lint "$plist" >/dev/null || fail "$plist is missing or unreadable"
        pairs="BERRYDB_BACKEND_URL:BERRYDB_BACKEND_URL BERRYDB_LICENSE_PUBLIC_KEY:BERRYDB_LICENSE_PUBLIC_KEY"
        case "$2" in
            developer-id)
                pairs="$pairs SUFeedURL:SU_FEED_URL SUPublicEDKey:SU_PUBLIC_ED_KEY"
                for key in SUVerifyUpdateBeforeExtraction SURequireSignedFeed SURequireFeedBundleIdentifier; do
                    [ "$(info "$plist" "$key")" = true ] || fail "$plist does not set $key, so the app would take a feed without a valid signature"
                done
                ;;
            app-store)
                ! plutil -convert xml1 -o - "$plist" | grep -q '<key>SU' \
                    || fail "$plist holds an updater key, but the App Store build has no updater"
                ;;
            *) usage ;;
        esac
        for pair in $pairs; do
            found="$(info "$plist" "${pair%%:*}")"
            [ "$found" != "$DEV_KEY" ] || fail "$plist holds the development key as ${pair%%:*}"
            [ "$found" = "$(value "${pair#*:}")" ] \
                || fail "$plist has ${pair%%:*} '${found:-nothing}', not the ${pair#*:} of deploy/release-values.txt"
        done
        echo "release-values: $plist holds the values of deploy/release-values.txt"
        ;;
    *) usage ;;
esac
