#!/bin/sh
# Fails when an .app bundle meant for the Mac App Store carries anything of
# the Sparkle updater, or lacks the category the store requires. The store
# build updates through the store only, and a bundle that embeds Sparkle (or
# declares its feed keys) is rejected at review.
#
# Usage: check-app-store-bundle.sh <path/to/App.app>
set -eu

APP="${1:?usage: check-app-store-bundle.sh <path/to/App.app>}"
PLIST="$APP/Contents/Info.plist"
PROBLEMS=0

problem() { echo "error: $1" >&2; PROBLEMS=$((PROBLEMS + 1)); }

[ -d "$APP/Contents" ] || { echo "error: not an app bundle: $APP" >&2; exit 2; }
[ -f "$PLIST" ] || { echo "error: missing $PLIST" >&2; exit 2; }

if [ -e "$APP/Contents/Frameworks/Sparkle.framework" ]; then
    problem "Contents/Frameworks/Sparkle.framework is embedded"
fi

# Sparkle reads its configuration from SU-prefixed Info.plist keys
# (SUFeedURL, SUPublicEDKey, ...). Any of them means the updater is wired in.
SU_KEYS="$(plutil -p "$PLIST" | sed -n 's/^ *"\(SU[A-Za-z0-9_]*\)" =>.*/\1/p')"
if [ -n "$SU_KEYS" ]; then
    problem "Info.plist has Sparkle keys: $(echo "$SU_KEYS" | tr '\n' ' ')"
fi

if ! plutil -extract LSApplicationCategoryType raw -o - "$PLIST" >/dev/null 2>&1; then
    problem "Info.plist has no LSApplicationCategoryType"
fi

# A binary can link Sparkle without the framework folder being present, so
# every Mach-O file in the bundle is inspected, not only the main executable.
LIST="$(mktemp)"
trap 'rm -f "$LIST"' EXIT
find "$APP" -type f -print > "$LIST"
while IFS= read -r f; do
    case "$(file -b "$f")" in
        *Mach-O*)
            if otool -L "$f" 2>/dev/null | grep -qi 'sparkle'; then
                problem "otool -L names Sparkle: ${f#"$APP"/}"
            fi
            ;;
    esac
done < "$LIST"

if [ "$PROBLEMS" -ne 0 ]; then
    echo "$PROBLEMS problem(s) found in $APP" >&2
    exit 1
fi
echo "ok: $APP has no Sparkle and declares its category"
