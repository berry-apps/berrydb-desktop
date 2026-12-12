#!/bin/bash
# Code signing helpers sourced by deploy/release.sh, kept apart so the exact
# signing a release performs can also run on a packaged bundle without the
# notarization secrets release.sh requires.
#
# The bundle is signed inside-out, each piece with its own options, instead of
# once with `codesign --deep`: --deep applies every option of the outer sign,
# entitlements included, to all nested code (`man codesign`), and the
# berrydb-mcp helper and the PostgreSQL tools need entitlements of their own,
# different from the app's. Nested code has to be signed before the code
# containing it, because a signature seals the signatures of what it
# contains.

# app_entitlements — the entitlements file the app is signed with: the Mac App
# Store set when BERRYDB_APP_STORE is 1, the variable scripts/make_app.sh
# builds the store variant with, and the Developer ID set otherwise.
app_entitlements() {
  if [ "${BERRYDB_APP_STORE:-}" = 1 ]; then
    echo deploy/BerryDB-AppStore.entitlements
  else
    echo deploy/BerryDB.entitlements
  fi
}

# sign_app <app> <identity> — signs every piece of code in <app> with
# <identity>, inner code first. Run from the repository root, which holds the
# entitlements files.
sign_app() {
  local app="$1" identity="$2" item
  local sign=(codesign --force --options runtime --timestamp --sign "$identity")

  # 1. Every Mach-O in Contents/Frameworks outside Sparkle, such as the
  #    dylibs scripts/make_app.sh embeds. Found by content, not by a list of
  #    names or extensions, so code added later cannot ship with the ad-hoc
  #    signature packaging left on it. A bundle other than Sparkle's has no
  #    signing order here, so it stops the signing instead of being signed
  #    file by file, which would leave its own seal invalid.
  # A bundle without Contents/Frameworks has nothing to sign here; without
  # this guard `find` exits 1 and `set -e` in the caller ends the release
  # with no message.
  local other=""
  if [ -d "$app/Contents/Frameworks" ]; then
    other="$(find "$app/Contents/Frameworks" -mindepth 1 -maxdepth 1 \
      \( -name '*.framework' -o -name '*.app' -o -name '*.xpc' -o -name '*.bundle' \) \
      ! -name Sparkle.framework)"
  fi
  if [ -n "$other" ]; then
    echo "✗ no signing order for ${other#"$app"/} in Contents/Frameworks" >&2
    return 1
  fi
  while IFS= read -r item; do
    case "$(file -b "$item")" in *Mach-O*) "${sign[@]}" "$item" || return 1 ;; esac
  done < <(find "$app/Contents/Frameworks" -path '*/Sparkle.framework' -prune -o -type f -print 2>/dev/null)

  # 2. Executables in Contents/Helpers other than berrydb-mcp, which is
  #    signed with its own entitlements below: psql, pg_restore and any tool
  #    added later. The sandboxed app runs them as child processes, so each
  #    carries the App Sandbox and the inherit entitlement and nothing else
  #    (deploy/pg-tool.entitlements).
  for item in "$app"/Contents/Helpers/*; do
    [ -f "$item" ] || continue
    [ "$(basename "$item")" = berrydb-mcp ] && continue
    "${sign[@]}" --entitlements deploy/pg-tool.entitlements "$item" || return 1
  done

  # 3. Sparkle, in the order the "Code Signing" section of its documentation
  #    lists: the XPC services, Autoupdate, Updater.app, then the framework
  #    (https://sparkle-project.org/documentation/sandboxing/). That section
  #    also keeps the Downloader service's own entitlements; they are not
  #    kept here, as the earlier deep sign did not keep them either, and the
  #    app sets no SUEnableDownloaderService key, so the service is unused.
  #    The version folder is the one Versions/Current points at, so a
  #    Sparkle release that moves past Versions/B is signed rather than
  #    skipped.
  local sparkle="$app/Contents/Frameworks/Sparkle.framework" current
  if [ -d "$sparkle" ]; then
    current="$sparkle/Versions/$(readlink "$sparkle/Versions/Current" 2>/dev/null)"
    if [ ! -L "$sparkle/Versions/Current" ] || [ ! -d "$current" ]; then
      echo "✗ Sparkle.framework/Versions/Current does not point at a version folder" >&2
      return 1
    fi
    for item in "$current"/XPCServices/*.xpc; do
      [ -d "$item" ] || continue
      "${sign[@]}" "$item" || return 1
    done
    if [ -f "$current/Autoupdate" ]; then "${sign[@]}" "$current/Autoupdate" || return 1; fi
    if [ -d "$current/Updater.app" ]; then "${sign[@]}" "$current/Updater.app" || return 1; fi
    "${sign[@]}" "$sparkle" || return 1
  fi

  # 4. The helper, under the identifier the app's relay requires of a
  #    connecting peer, with the sandbox and the group container.
  "${sign[@]}" -i dev.berrydb.mcp --entitlements deploy/berrydb-mcp.entitlements \
    "$app/Contents/Helpers/berrydb-mcp"

  # 5. The app itself, last, sealing everything above.
  "${sign[@]}" --entitlements "$(app_entitlements)" "$app"
}

# verify_app <app> <team id> — fails, naming the file, unless every Mach-O in
# <app> is signed by <team id> with the hardened runtime and a secure
# timestamp, the helper carries the identifier the relay depends on, and
# every piece carries exactly the entitlements verify_entitlements lists. Run
# after sign_app and before notarization, so a change to the sign step fails
# the release before a notarization round-trip.
verify_app() {
  local app="$1" team="$2" file signature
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
  verify_entitlements "$app" "$team" || return 1

  codesign --verify --strict --deep --verbose=2 "$app"
}

# entitlements_json <file> — the entitlements <file> is signed with, as JSON
# with sorted keys, or "{}" when it has none. plutil keeps the key order of
# the plist, so the keys are sorted to compare two sets.
entitlements_json() {
  local xml
  xml="$(codesign -d --entitlements - --xml "$1" 2>/dev/null)"
  [ -n "$xml" ] || { echo "{}"; return; }
  plutil -convert json -o - - <<<"$xml" \
    | python3 -I -c 'import json, sys; print(json.dumps(json.load(sys.stdin), sort_keys=True))'
}

# verify_entitlements <app> <team id> — fails unless:
# - the berrydb-mcp helper carries exactly the App Sandbox and the
#   <team id>.dev.berrydb group;
# - every other executable in Contents/Helpers carries exactly the App
#   Sandbox and the inherit entitlement;
# - the app carries exactly the set in app_entitlements' file, with the
#   group under <team id>: the sandbox, client and server networking,
#   user-selected files, app-scoped bookmarks, the group, and, outside the
#   Mac App Store, the two Sparkle installer services.
# An exact match, not a search for the expected keys, so an entitlement
# added to any file by mistake, such as a broader sandbox exception or a
# debugging entitlement, fails the release too.
verify_entitlements() {
  local app="$1" team="$2" actual item
  local group="[\"${team}.dev.berrydb\"]"
  local helper_expected="{\"com.apple.security.app-sandbox\": true, \"com.apple.security.application-groups\": ${group}}"
  local tool_expected="{\"com.apple.security.app-sandbox\": true, \"com.apple.security.inherit\": true}"
  local app_expected="{\"com.apple.security.app-sandbox\": true"
  app_expected+=", \"com.apple.security.application-groups\": ${group}"
  app_expected+=", \"com.apple.security.files.bookmarks.app-scope\": true"
  app_expected+=", \"com.apple.security.files.user-selected.read-write\": true"
  app_expected+=", \"com.apple.security.network.client\": true"
  app_expected+=", \"com.apple.security.network.server\": true"
  if [ "$(app_entitlements)" = deploy/BerryDB.entitlements ]; then
    app_expected+=", \"com.apple.security.temporary-exception.mach-lookup.global-name\""
    app_expected+=": [\"dev.berrydb.app-spks\", \"dev.berrydb.app-spki\"]"
  fi
  app_expected+="}"

  actual="$(entitlements_json "$app/Contents/Helpers/berrydb-mcp")"
  [ "$actual" = "$helper_expected" ] \
    || { echo "✗ Contents/Helpers/berrydb-mcp entitlements are $actual, expected $helper_expected" >&2; return 1; }
  for item in "$app"/Contents/Helpers/*; do
    [ -f "$item" ] || continue
    [ "$(basename "$item")" = berrydb-mcp ] && continue
    actual="$(entitlements_json "$item")"
    [ "$actual" = "$tool_expected" ] \
      || { echo "✗ Contents/Helpers/$(basename "$item") entitlements are $actual, expected $tool_expected" >&2; return 1; }
  done
  actual="$(entitlements_json "$app")"
  [ "$actual" = "$app_expected" ] \
    || { echo "✗ the app's entitlements are $actual, expected $app_expected" >&2; return 1; }
}
