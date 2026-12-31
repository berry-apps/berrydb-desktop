#!/bin/sh
# Fails when an .app bundle meant for the Mac App Store carries anything of
# the Sparkle updater, lacks the category the store requires, nests a
# bundle without a CFBundleIdentifier of its own, or embeds FreeTDS without
# its source or without this project's change to it. The store build updates
# through the store only, and a bundle that embeds Sparkle (or declares its
# feed keys) is rejected at review.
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

# LGPL-2.1 section 6(a): scripts/make_app.sh puts the source of the embedded
# libsybdb into the bundle, since the store has no place to offer it beside
# the app. It is the source of that library only when it was built with the
# change, which adds tds_refuses_routing. The copied script reads all of its
# inputs with --check-pins.
if ls "$APP"/Contents/Frameworks/libsybdb* >/dev/null 2>&1; then
    HERE="$(cd "$(dirname "$0")" && pwd)"
    SOURCE="$APP/Contents/Resources/FreeTDS-source"
    sh "$HERE/fetch-freetds-source.sh" --check-library "$SOURCE" >/dev/null \
        || problem "libsybdb is embedded without its source release in Contents/Resources/FreeTDS-source"
    if ! cmp -s "$HERE/build-native-libs.sh" "$SOURCE/scripts/build-native-libs.sh"; then
        problem "Contents/Resources/FreeTDS-source lacks scripts/build-native-libs.sh of this repository"
    elif ! sh "$SOURCE/scripts/build-native-libs.sh" --check-pins >/dev/null; then
        problem "Contents/Resources/FreeTDS-source lacks what scripts/build-native-libs.sh reads"
    elif ! cmp -s "$HERE/../deploy/freetds-routing.patch" "$SOURCE/deploy/freetds-routing.patch"; then
        problem "Contents/Resources/FreeTDS-source has another freetds-routing.patch than this repository"
    fi
    nm -gU "$APP/Contents/Frameworks/libsybdb.5.dylib" | awk '$NF == "_tds_refuses_routing" { found = 1 } END { exit !found }' \
        || problem "Contents/Frameworks/libsybdb.5.dylib is not the one that scripts/build-native-libs.sh builds"
fi

LIST="$(mktemp)"
IDS="$(mktemp)"
trap 'rm -f "$LIST" "$IDS"' EXIT

# App Store Connect rejects a package in which any nested bundle's Info.plist
# lacks CFBundleIdentifier ("Validation failed (409) Missing Bundle
# Identifier" from `xcrun altool --validate-app`), so every nested bundle must
# carry a valid one, and no two may share it. The Info.plist sits in Contents/
# (app, plug-in and Xcode-built resource bundles), in Resources/ (a
# framework), or at the root (a SwiftPM resource bundle).
for dir in Resources Frameworks PlugIns; do
    [ -d "$APP/Contents/$dir" ] || continue
    find "$APP/Contents/$dir" -type d \( -name '*.bundle' -o -name '*.framework' \
        -o -name '*.appex' -o -name '*.app' -o -name '*.xpc' -o -name '*.plugin' \) -print
done > "$LIST"
while IFS= read -r b; do
    rel="${b#"$APP"/}"
    nested_plist=""
    for candidate in "$b/Contents/Info.plist" "$b/Resources/Info.plist" "$b/Info.plist"; do
        if [ -f "$candidate" ]; then nested_plist="$candidate"; break; fi
    done
    if [ -z "$nested_plist" ]; then
        problem "$rel has no Info.plist"
        continue
    fi
    if ! nested_id="$(plutil -extract CFBundleIdentifier raw -o - "$nested_plist" 2>/dev/null)" || [ -z "$nested_id" ]; then
        problem "$rel has no CFBundleIdentifier in its Info.plist"
        continue
    fi
    # Only A-Z, a-z, 0-9, period and hyphen are allowed
    # (https://developer.apple.com/documentation/bundleresources/information-property-list/cfbundleidentifier).
    case "$nested_id" in
        *[!A-Za-z0-9.-]*) problem "$rel has CFBundleIdentifier '$nested_id' with characters other than A-Z, a-z, 0-9, period and hyphen" ;;
    esac
    echo "$nested_id" >> "$IDS"
done < "$LIST"
DUPLICATES="$(sort "$IDS" | uniq -d)"
if [ -n "$DUPLICATES" ]; then
    problem "nested bundles share a CFBundleIdentifier: $(echo "$DUPLICATES" | tr '\n' ' ')"
fi

# A binary can link Sparkle without the framework folder being present, so
# every Mach-O file in the bundle is inspected, not only the main executable.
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
echo "ok: $APP has no Sparkle, declares its category, carries the source of FreeTDS if it embeds it, and every nested bundle has its own identifier"
