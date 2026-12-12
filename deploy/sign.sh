#!/bin/bash
# Code signing helpers sourced by deploy/release.sh, kept apart so the exact
# signing a release performs can also run on a packaged bundle without the
# notarization secrets release.sh requires.
#
# The bundle is signed inside-out, each piece with its own options, instead of
# once with `codesign --deep`: --deep applies every option of the outer sign,
# entitlements included, to all nested code (`man codesign`), and the
# berrydb-mcp helper needs entitlements of its own (the App Sandbox and the
# application group), which the app must not get. Nested code has to be signed
# before the code containing it, because a signature seals the signatures of
# what it contains.

# sign_app <app> <identity> — signs every piece of code in <app> with
# <identity>, inner code first. Run from the repository root, which holds the
# entitlements files.
sign_app() {
  local app="$1" identity="$2" item
  local sign=(codesign --force --options runtime --timestamp --sign "$identity")

  # 1. Dylibs embedded by scripts/make_app.sh. Every file is signed, not a
  #    list of names, so a dylib added later cannot ship with the ad-hoc
  #    signature packaging left on it.
  for item in "$app"/Contents/Frameworks/*.dylib; do
    [ -f "$item" ] || continue
    "${sign[@]}" "$item"
  done

  # 2. Executables in Contents/Helpers other than berrydb-mcp, which is
  #    signed with its own entitlements below.
  for item in "$app"/Contents/Helpers/*; do
    [ -f "$item" ] || continue
    [ "$(basename "$item")" = berrydb-mcp ] && continue
    "${sign[@]}" "$item"
  done

  # 3. Sparkle, in the order the "Code Signing" section of its documentation
  #    lists: the XPC services, Autoupdate, Updater.app, then the framework
  #    (https://sparkle-project.org/documentation/sandboxing/). That section
  #    also keeps the Downloader service's own entitlements; they are not
  #    kept here, as the earlier deep sign did not keep them either, and the
  #    app sets no SUEnableDownloaderService key, so the service is unused.
  local sparkle="$app/Contents/Frameworks/Sparkle.framework"
  if [ -d "$sparkle" ]; then
    for item in "$sparkle"/Versions/B/XPCServices/*.xpc; do
      [ -d "$item" ] || continue
      "${sign[@]}" "$item"
    done
    [ -f "$sparkle/Versions/B/Autoupdate" ] && "${sign[@]}" "$sparkle/Versions/B/Autoupdate"
    [ -d "$sparkle/Versions/B/Updater.app" ] && "${sign[@]}" "$sparkle/Versions/B/Updater.app"
    "${sign[@]}" "$sparkle"
  fi

  # 4. The helper, under the identifier the app's relay requires of a
  #    connecting peer, with the sandbox and the group container.
  "${sign[@]}" -i dev.berrydb.mcp --entitlements deploy/berrydb-mcp.entitlements \
    "$app/Contents/Helpers/berrydb-mcp"

  # 5. The app itself, last, sealing everything above.
  "${sign[@]}" --entitlements deploy/BerryDB.entitlements "$app"
}

# verify_app <app> <team id> — fails, naming the file, unless every Mach-O in
# <app> is signed by <team id> with the hardened runtime and a secure
# timestamp, and the helper and the app carry the identifier and entitlements
# the relay depends on. Run after sign_app and before notarization, so a
# change to the sign step fails the release before a notarization round-trip.
verify_app() {
  local app="$1" team="$2" file signature entitlements
  local helper="$app/Contents/Helpers/berrydb-mcp"

  # `codesign --verify --deep` accepts nested code signed ad hoc or by
  # anyone else, so each Mach-O is checked on its own. Symbolic links, such
  # as Sparkle's Versions/Current, are skipped: they point at files the
  # search reaches anyway.
  while IFS= read -r file; do
    case "$(file -b "$file")" in *Mach-O*) ;; *) continue ;; esac
    signature="$(codesign -dvv "$file" 2>&1)" \
      || { echo "✗ cannot read the signature of ${file#"$app"/}" >&2; return 1; }
    grep -Eq '^CodeDirectory .*flags=0x[0-9a-f]+\([^)]*runtime' <<<"$signature" \
      || { echo "✗ ${file#"$app"/} is not signed with the hardened runtime" >&2; return 1; }
    grep -q '^Timestamp=' <<<"$signature" \
      || { echo "✗ ${file#"$app"/} carries no secure timestamp" >&2; return 1; }
    grep -qxF "TeamIdentifier=${team}" <<<"$signature" \
      || { echo "✗ ${file#"$app"/} is not signed by APPLE_TEAM_ID" >&2; return 1; }
  done < <(find "$app" -type f)

  # The relay admits only a peer whose identifier is dev.berrydb.mcp, and the
  # sandboxed helper reaches the relay's socket only through the group.
  signature="$(codesign -dvv "$helper" 2>&1)"
  grep -qxF "Identifier=dev.berrydb.mcp" <<<"$signature" \
    || { echo "✗ Contents/Helpers/berrydb-mcp is not signed with the identifier dev.berrydb.mcp" >&2; return 1; }
  entitlements="$(codesign -d --entitlements - --xml "$helper" 2>/dev/null)"
  # plutil reads a dot in a key path as a separator, hence the escapes.
  [ "$(plutil -extract 'com\.apple\.security\.app-sandbox' raw -o - - <<<"$entitlements" 2>/dev/null)" = true ] \
    || { echo "✗ Contents/Helpers/berrydb-mcp is not signed with the App Sandbox entitlement" >&2; return 1; }
  grep -qF "<string>${team}.dev.berrydb</string>" <<<"$entitlements" \
    || { echo "✗ Contents/Helpers/berrydb-mcp is not in the ${team}.dev.berrydb application group" >&2; return 1; }
  entitlements="$(codesign -d --entitlements - --xml "$app" 2>/dev/null)"
  grep -qF "<string>${team}.dev.berrydb</string>" <<<"$entitlements" \
    || { echo "✗ the app is not in the ${team}.dev.berrydb application group" >&2; return 1; }

  codesign --verify --strict --deep --verbose=2 "$app"
}
