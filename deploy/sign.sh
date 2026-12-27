#!/bin/bash
# Code signing helpers sourced by deploy/release.sh (Developer ID) and
# deploy/app-store.sh (Mac App Store), kept apart so both builds are signed
# and checked the same way, and so the exact signing a release performs can
# also run on a packaged bundle without the notarization secrets release.sh
# requires.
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

# verify_helper_version <app> <version> — fails unless the berrydb-mcp helper
# in <app> embeds <version>, which it reports to agents. SwiftPM does not
# track the embedded Info.plist (scripts/stamp-helper-info-plist.sh) as a
# build input, so a helper left over from an earlier build could carry
# another version, or "dev". `launchctl plist` prints a Mach-O's
# __TEXT,__info_plist section (`man launchctl`).
verify_helper_version() {
  local app="$1" version="$2" info
  info="$(launchctl plist __TEXT,__info_plist "$app/Contents/Helpers/berrydb-mcp")" \
    || { echo "✗ cannot read the Info.plist embedded in Contents/Helpers/berrydb-mcp" >&2; return 1; }
  grep -qF "\"CFBundleShortVersionString\" = \"${version}\";" <<<"$info" \
    || { echo "✗ Contents/Helpers/berrydb-mcp does not embed version ${version}" >&2; return 1; }
}

# embed_profile <app> <profile> — copies the provisioning profile to
# Contents/embedded.provisionprofile. Run before sign_app: the app's seal
# covers the profile, so one added afterwards invalidates the signature. The
# profile is what lets macOS accept the restricted entitlements in
# deploy/BerryDB.entitlements (application identifier, team identifier,
# keychain access group); without it the app is killed at launch.
embed_profile() {
  local app="$1" profile="$2"
  [ -d "$app/Contents" ] || { echo "✗ $app is not an app bundle" >&2; return 1; }
  [ -f "$profile" ] || { echo "✗ the provisioning profile $profile does not exist" >&2; return 1; }
  cp "$profile" "$app/Contents/embedded.provisionprofile"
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
  #    signed with its own entitlements below. The sandboxed app runs them as
  #    child processes, so each carries the App Sandbox and the inherit
  #    entitlement and nothing else (deploy/pg-tool.entitlements). A file that
  #    is not on this list stops the signing, so nothing gets the release
  #    identity by lying in the folder. scripts/check-bundle-linkage.sh holds
  #    the same list and also fails when one is missing; change both together.
  #    Every name is read before the first signature, so an unknown one
  #    leaves none of them signed.
  local helpers
  helpers="$(ls -A "$app/Contents/Helpers")" || return 1
  while IFS= read -r item; do
    case "$item" in
      berrydb-mcp|berrydb-ssh-supervisor|pg_restore|psql) ;;
      *)
        echo "✗ Contents/Helpers/$item is not a program scripts/make_app.sh puts there" >&2
        return 1 ;;
    esac
  done <<<"$helpers"
  for item in $helpers; do
    [ "$item" = berrydb-mcp ] && continue
    "${sign[@]}" --entitlements deploy/pg-tool.entitlements "$app/Contents/Helpers/$item" || return 1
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
#   group under <team id>: the application and team identifiers, the
#   sandbox, client and server networking, printing, user-selected files,
#   app-scoped bookmarks, the group, the Keychain access group, and, outside
#   the Mac App Store, the two Sparkle installer services.
# An exact match, not a search for the expected keys, so an entitlement
# added to any file by mistake, such as a broader sandbox exception or a
# debugging entitlement, fails the release too.
verify_entitlements() {
  local app="$1" team="$2" actual item
  local group="[\"${team}.dev.berrydb\"]"
  local helper_expected="{\"com.apple.security.app-sandbox\": true, \"com.apple.security.application-groups\": ${group}}"
  local tool_expected="{\"com.apple.security.app-sandbox\": true, \"com.apple.security.inherit\": true}"
  local app_expected="{\"com.apple.application-identifier\": \"${team}.dev.berrydb.app\""
  app_expected+=", \"com.apple.developer.team-identifier\": \"${team}\""
  app_expected+=", \"com.apple.security.app-sandbox\": true"
  app_expected+=", \"com.apple.security.application-groups\": ${group}"
  app_expected+=", \"com.apple.security.files.bookmarks.app-scope\": true"
  app_expected+=", \"com.apple.security.files.user-selected.read-write\": true"
  app_expected+=", \"com.apple.security.network.client\": true"
  app_expected+=", \"com.apple.security.network.server\": true"
  app_expected+=", \"com.apple.security.print\": true"
  if [ "$(app_entitlements)" = deploy/BerryDB.entitlements ]; then
    app_expected+=", \"com.apple.security.temporary-exception.mach-lookup.global-name\""
    app_expected+=": [\"dev.berrydb.app-spks\", \"dev.berrydb.app-spki\"]"
  fi
  app_expected+=", \"keychain-access-groups\": ${group}}"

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
  actual="$(entitlements_json "$app")" \
    || { echo "✗ cannot read the app's entitlements" >&2; return 1; }
  [ "$actual" = "$app_expected" ] \
    || { echo "✗ the app's entitlements are $actual, expected $app_expected" >&2; return 1; }
}

# decode_profile <profile> — the plist inside a CMS-signed provisioning
# profile. A separate function so tests, which cannot obtain a profile signed
# by Apple, can replace only this step.
decode_profile() {
  security cms -D -i "$1"
}

# app_certificate_sha1 <app> — the SHA-1 of the leaf certificate <app> is
# signed with, in the form `shasum` prints it. A separate function so tests,
# which sign ad hoc and have no certificate, can replace it. codesign writes
# the chain as <prefix>0 (the leaf), <prefix>1 and so on
# (`man codesign`, --extract-certificates).
app_certificate_sha1() {
  local dir sha
  dir="$(mktemp -d)" || return 1
  if codesign -d --extract-certificates="$dir/cert" "$1" >/dev/null 2>&1 && [ -f "$dir/cert0" ]; then
    sha="$(shasum -a 1 < "$dir/cert0" | cut -d' ' -f1)"
    rm -rf "$dir"
    echo "$sha"
  else
    rm -rf "$dir"
    return 1
  fi
}

# verify_profile <app> <team id> — fails, naming the cause, unless the
# profile embedded in <app> is usable for the app's entitlements:
# - it has an expiration date and has not expired;
# - it is of the type the build needs: a Developer ID profile (all devices,
#   no device list) for the Developer ID build, a Mac App Store distribution
#   profile (neither key) when BERRYDB_APP_STORE is 1; a development
#   profile lists devices and is neither;
# - it includes the certificate the app is signed with, which macOS
#   requires or kills the app at launch;
# - its team is <team id> and its application identifier is
#   <team id>.dev.berrydb.app, so a profile of another app or team stops the
#   release instead of an app that is killed at launch;
# - it allows every entitlement of the app other than the sandbox ones. The
#   com.apple.security.* keys are not restricted by a profile and real
#   profiles do not list them (the application group is absent from both
#   profiles the release uses). A value matches a profile value equal to it
#   or a pattern ending in * that is its prefix, how a profile writes
#   keychain-access-groups as <team id>.*.
# Run after sign_app and before notarization.
verify_profile() {
  local app="$1" team="$2" profile="$1/Contents/embedded.provisionprofile" decoded
  [ -f "$profile" ] \
    || { echo "✗ Contents/embedded.provisionprofile is missing from the bundle" >&2; return 1; }
  decoded="$(decode_profile "$profile")" \
    || { echo "✗ cannot decode Contents/embedded.provisionprofile" >&2; return 1; }
  local app_ents cert variant=devid
  app_ents="$(entitlements_json "$app")" \
    || { echo "✗ cannot read the app's entitlements" >&2; return 1; }
  cert="$(app_certificate_sha1 "$app")" \
    || { echo "✗ cannot read the certificate the app is signed with" >&2; return 1; }
  [ "$(app_entitlements)" = deploy/BerryDB.entitlements ] || variant=store
  PROFILE_PLIST="$decoded" APP_ENTITLEMENTS="$app_ents" APP_CERT_SHA1="$cert" VARIANT="$variant" \
    python3 -I -c '
import datetime, hashlib, json, os, plistlib, sys

team = sys.argv[1]
profile = plistlib.loads(os.environ["PROFILE_PLIST"].encode())
app = json.loads(os.environ["APP_ENTITLEMENTS"])
allowed = profile.get("Entitlements", {})
errors = []

expires = profile.get("ExpirationDate")
if expires is None:
    errors.append("the provisioning profile has no expiration date")
elif expires.replace(tzinfo=datetime.timezone.utc) <= datetime.datetime.now(datetime.timezone.utc):
    errors.append("the provisioning profile expired on %s" % expires.isoformat())
has_devices = "ProvisionedDevices" in profile
all_devices = profile.get("ProvisionsAllDevices") is True
if os.environ["VARIANT"] == "devid":
    if not all_devices or has_devices:
        errors.append("the provisioning profile is not a Developer ID profile")
elif all_devices or has_devices or "ProvisionsAllDevices" in profile:
    errors.append("the provisioning profile is not a Mac App Store distribution profile")
certs = [hashlib.sha1(bytes(c)).hexdigest() for c in profile.get("DeveloperCertificates", [])]
if os.environ["APP_CERT_SHA1"] not in certs:
    errors.append("the provisioning profile does not include the certificate the app is signed with")
teams = profile.get("TeamIdentifier", [])
if team not in teams:
    errors.append("the provisioning profile is for team %s, not %s" % (", ".join(teams) or "none", team))
app_id = allowed.get("com.apple.application-identifier")
if app_id != team + ".dev.berrydb.app":
    errors.append("the provisioning profile is for application identifier %s, not %s.dev.berrydb.app" % (app_id, team))

def matches(value, pattern):
    if not isinstance(pattern, str) or not isinstance(value, str):
        return value == pattern
    return value == pattern or (pattern.endswith("*") and value.startswith(pattern[:-1]))

def covered(value, patterns):
    if isinstance(value, list):
        return isinstance(patterns, list) and all(any(matches(v, p) for p in patterns) for v in value)
    return any(matches(value, p) for p in (patterns if isinstance(patterns, list) else [patterns]))

for key, value in sorted(app.items()):
    if key.startswith("com.apple.security."):
        continue
    if key not in allowed or not covered(value, allowed[key]):
        errors.append("the entitlement %s = %s is not allowed by the provisioning profile" % (key, json.dumps(value)))

for error in errors:
    print("✗ " + error, file=sys.stderr)
sys.exit(1 if errors else 0)
' "$team"
}
