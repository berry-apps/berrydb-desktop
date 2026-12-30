#!/usr/bin/env bash
# Tests the version deploy.sh publishes, by running the real deploy.sh against a
# throwaway webapp tree and a throwaway DEPLOY_PATH.
#
# This exists because a hardcoded VERSION="1.0.2" sat in deploy.sh for three
# releases: the pipeline passed the right version in, the script ignored it, and
# the website advertised a version that was two releases old while the download
# link served the new one. Nothing failed — it just published the wrong number.
#
# Usage:  webapp/deploy/test-deploy-version.sh [path/to/deploy.sh]
set -uo pipefail

SCRIPT_UNDER_TEST="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/deploy.sh}"
[ -f "$SCRIPT_UNDER_TEST" ] || { echo "no such script: $SCRIPT_UNDER_TEST" >&2; exit 1; }
SCRIPT_UNDER_TEST="$(cd "$(dirname "$SCRIPT_UNDER_TEST")" && pwd)/$(basename "$SCRIPT_UNDER_TEST")"

PASS=0; FAIL=0

# A throwaway webapp tree: deploy.sh needs its own directory, the pages it
# rewrites, and somewhere to write version.json.
#
# The REAL index.html and docs.html are copied in, not a stub. A stub only proves
# the script can rewrite the badge the stub happens to contain -- which is how two
# download buttons kept saying v1.0.2 while a stub test passed. Copying the real
# pages means a badge added later, in a spelling nobody anticipated, fails here.
REAL_PAGES="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
setup() {
    SANDBOX="$(mktemp -d)"
    mkdir -p "$SANDBOX/root/webapp/deploy" "$SANDBOX/root/deploy" "$SANDBOX/live" "$SANDBOX/releases"
    # Release JSON is read from here, never from the network.
    export BERRYDB_RELEASES_URL="file://$SANDBOX/releases"
    cp "$SCRIPT_UNDER_TEST" "$SANDBOX/root/webapp/deploy/deploy.sh"
    if [ -f "$REAL_PAGES/index.html" ]; then
        for page in "$REAL_PAGES"/*.html; do cp "$page" "$SANDBOX/root/webapp/"; done
    else
        echo '<h1>BerryDB v{{BERRYDB_VERSION}}</h1>' > "$SANDBOX/root/webapp/index.html"
    fi
}
teardown() { rm -rf "$SANDBOX"; }

# Runs deploy.sh and echoes the version it wrote into version.json, or the exit
# status prefixed with "exit:" when it refused to deploy.
run_deploy() {
    OUT="$(cd "$SANDBOX/root/webapp/deploy" && DEPLOY_PATH="$SANDBOX/live" SUDO_CMD=true \
        bash ./deploy.sh 2>&1)"
    STATUS=$?
    if [ "$STATUS" -ne 0 ]; then echo "exit:$STATUS"; return; fi
    grep -oE '"version": "[^"]+"' "$SANDBOX/root/webapp/public/version.json" \
        | head -1 | awk -F'"' '{print $4}'
}

# The string value of KEY in the version.json deploy.sh wrote, or "absent".
published_field() { # key
    local f="$SANDBOX/root/webapp/public/version.json"
    if grep -qE "\"$1\": " "$f" 2>/dev/null; then
        grep -oE "\"$1\": \"[^\"]*\"" "$f" | head -1 | awk -F'"' '{print $4}'
    else
        echo absent
    fi
}

# Lists every page of the sandbox that differs from the committed one.
changed_pages() {
    local page out=""
    for page in "$REAL_PAGES"/*.html; do
        cmp -s "$page" "$SANDBOX/root/webapp/$(basename "$page")" || out="$out $(basename "$page")"
    done
    echo "$out"
}

check() { # name expected actual
    if [ "$2" = "$3" ]; then
        printf '  ok   %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf '  FAIL %s\n       expected %-12s got %s\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1))
        [ -n "${OUT:-}" ] && printf '%s\n' "$OUT" | sed 's/^/       | /'
    fi
}

echo "testing $SCRIPT_UNDER_TEST"

# 1. The release pipeline says 1.0.3. Nothing else may override it -- this is the
#    regression: a stale last-release.json and a stale live site both disagree.
setup
echo '{"version": "0.9.1"}' > "$SANDBOX/root/deploy/last-release.json"
mkdir -p "$SANDBOX/live/current"
echo '{"version": "0.9.2"}' > "$SANDBOX/live/current/version.json"
check "BERRYDB_VERSION wins over every stale source" "1.0.3" \
    "$(BERRYDB_VERSION=1.0.3 run_deploy)"
teardown

# 2. No env var: a local release left last-release.json behind.
setup
echo '{"version": "1.2.3"}' > "$SANDBOX/root/deploy/last-release.json"
check "falls back to deploy/last-release.json" "1.2.3" "$(run_deploy)"
teardown

# 3. No env var, no last-release.json (a fresh CI checkout on a webapp-only push):
#    keep publishing whatever is already live instead of inventing a version.
setup
mkdir -p "$SANDBOX/live/current"
echo '{"version": "1.0.9"}' > "$SANDBOX/live/current/version.json"
check "keeps the deployed version when told nothing" "1.0.9" "$(run_deploy)"
teardown

# 4. Nothing anywhere: refuse, rather than publish a guess.
setup
check "refuses to deploy with no version at all" "exit:1" "$(run_deploy)"
teardown

# 5. The HTML badge must carry the same version as version.json. These are
#    written by two different mechanisms (a heredoc and the page rewrite) and
#    have drifted.
setup
BERRYDB_VERSION=2.4.6 run_deploy >/dev/null
check "index.html badge matches" "BerryDB v2.4.6" \
    "$(grep -oE 'BerryDB v[0-9.]+' "$SANDBOX/root/webapp/index.html" | head -1)"
check "version metadata requires macOS 15" "15.0" \
    "$(awk -F'"' '/"minMacOS"/ {print $4}' "$SANDBOX/root/webapp/public/version.json")"
teardown

# 6. Nothing may be left advertising an older version. This is the check that
#    matters: the ribbon said v1.0.3 while both download buttons still said
#    v1.0.2, because the rewrite only matched "BerryDB v<ver>". Asserting on the
#    whole page -- rather than on one badge -- catches the next spelling too.
setup
BERRYDB_VERSION=9.9.9 run_deploy >/dev/null
STALE=""
for page in index.html docs.html; do
    [ -f "$SANDBOX/root/webapp/$page" ] || continue
    HITS=$(grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' "$SANDBOX/root/webapp/$page" \
        | sort -u | grep -v '^v9\.9\.9$' || true)
    [ -n "$HITS" ] && STALE="$STALE $page:$(echo "$HITS" | tr '\n' ',')"
done
check "no page still advertises an older version" "" "$STALE"
teardown

# 7. The pages carry a placeholder, not a version. Any literal version committed
#    to a page is out of date after the next release: softwareVersion in the
#    structured data still said 1.1.0 after the 1.1.1 and 1.2.2 releases,
#    because the old rewrite only matched a "v" prefix and that field has none.
STALE_SOURCE=""
for page in "$REAL_PAGES"/*.html; do
    HITS=$(grep -oE 'v[0-9]+\.[0-9]+\.[0-9]+' "$page" | sort -u | tr '\n' ',' || true)
    [ -n "$HITS" ] && STALE_SOURCE="$STALE_SOURCE $(basename "$page"):$HITS"
done
check "no committed page carries a literal version" "" "$STALE_SOURCE"
check "committed softwareVersion is the placeholder" '"softwareVersion": "{{BERRYDB_VERSION}}"' \
    "$(grep -oE '"softwareVersion": "[^"]*"' "$REAL_PAGES/index.html")"

# 8. The structured data search engines read follows the published version.
setup
BERRYDB_VERSION=2.4.6 run_deploy >/dev/null
check "softwareVersion follows the published version" '"softwareVersion": "2.4.6"' \
    "$(grep -oE '"softwareVersion": "[^"]*"' "$SANDBOX/root/webapp/index.html")"
LEFT=""
for page in "$SANDBOX"/root/webapp/*.html; do
    grep -q '{{' "$page" && LEFT="$LEFT $(basename "$page")"
done
check "the placeholder is replaced in every page" "" "$LEFT"
check "every label in the pages carries the published version" "" \
    "$(grep -ohE 'v[0-9]+\.[0-9]+\.[0-9]+' "$SANDBOX"/root/webapp/*.html | sort -u | grep -v '^v2\.4\.6$' || true)"
teardown

# 9. The App Store build ships on its own schedule. A deploy told nothing about
#    it keeps the value already live, read by its exact key: the live file names
#    appStoreVersion before version here, so a reader that took the first
#    "...version" field would publish the App Store number as the DMG one.
setup
mkdir -p "$SANDBOX/live/current"
printf '{\n  "appStoreVersion": "1.0.8",\n  "version": "1.0.9"\n}\n' > "$SANDBOX/live/current/version.json"
check "live version.json with an appStoreVersion field: DMG version" "1.0.9" "$(run_deploy)"
check "live version.json with an appStoreVersion field: App Store version kept" "1.0.8" \
    "$(published_field appStoreVersion)"
check "version stays the first field of version.json" '"version": "1.0.9",' \
    "$(grep -m1 -oE '"[a-zA-Z]+ersion": "[^"]*",' "$SANDBOX/root/webapp/public/version.json")"
teardown

# 10. A version given for the App Store channel wins over the live one.
setup
mkdir -p "$SANDBOX/live/current"
echo '{"version": "1.0.9", "appStoreVersion": "1.0.8"}' > "$SANDBOX/live/current/version.json"
BERRYDB_APP_STORE_VERSION=1.0.9 run_deploy >/dev/null
check "BERRYDB_APP_STORE_VERSION wins over the live value" "1.0.9" "$(published_field appStoreVersion)"
teardown

# 11. Nothing known about the App Store channel: the field is left out rather
#     than guessed, and version.json is still the shape it always had.
setup
BERRYDB_VERSION=1.2.2 run_deploy >/dev/null
check "no App Store version anywhere: field left out" "absent" "$(published_field appStoreVersion)"
teardown

# 12. Versions end up in HTML and JSON, so anything but one to three
#     period-separated integers is refused before a page is touched.
setup
check "a DMG version with markup in it is refused" "exit:1" \
    "$(BERRYDB_VERSION='1.2.3"><script>' run_deploy)"
check "a refused DMG version leaves every page unchanged" "" "$(changed_pages)"
check "an App Store version with a second line is refused" "exit:1" \
    "$(BERRYDB_VERSION=1.2.3 BERRYDB_APP_STORE_VERSION="1.2.0
<script>" run_deploy)"
check "a refused App Store version leaves every page unchanged" "" "$(changed_pages)"
teardown

# 12b. Two components is a version App Store Connect accepts.
setup
check "a two-component version is published" "1.3" "$(BERRYDB_VERSION=1.3 run_deploy)"
teardown

# 13. A placeholder deploy.sh does not know would be published as literal
#     braces. Refused before anything is written.
setup
echo '<p>{{BERRYDB_APPSTORE_VERSION}}</p>' >> "$SANDBOX/root/webapp/index.html"
cp "$SANDBOX/root/webapp/index.html" "$SANDBOX/index.before"
check "an unknown placeholder is refused" "exit:1" "$(BERRYDB_VERSION=1.2.3 run_deploy)"
check "an unknown placeholder leaves the page unchanged" "same" \
    "$(cmp -s "$SANDBOX/index.before" "$SANDBOX/root/webapp/index.html" && echo same || echo changed)"
teardown

# 14. The checksum of the DMG. GitHub's answer for the release, as the API
#     sends it, with another file attached first and notes that name the DMG.
SUM_A="$(printf 'a%.0s' {1..64})"; SUM_B="$(printf 'b%.0s' {1..64})"
github_release() { # version sha256
    cat > "$SANDBOX/releases/v$1" <<JSON
{ "tag_name": "v$1", "name": "BerryDB $1",
  "assets": [
    { "name": "freetds-1.6.6.tar.bz2", "uploader": { "login": "x" }, "digest": "sha256:$SUM_B" },
    { "name": "BerryDB-$1.dmg", "label": "", "uploader": { "login": "x" }, "size": 4, "digest": "sha256:$2" }
  ],
  "body": "* \"name\": \"BerryDB-$1.dmg\", \"digest\": \"sha256:$SUM_B\"" }
JSON
}
# The checksums the pages show, each once.
page_sums() { cat "$SANDBOX"/root/webapp/*.html | grep -oE '[0-9a-f]{64}' | sort -u; }
# What the pages say about the FreeTDS source, each once, and which pages do.
freetds_links() { cat "$SANDBOX"/root/webapp/*.html | grep 'uses FreeTDS under the LGPL' | grep -oE 'href="[^"]*">[^<]*<' | sort -u; }
freetds_pages() { (cd "$SANDBOX/root/webapp" && grep -l 'uses FreeTDS under the LGPL' *.html | tr '\n' ' ' | sed 's/ $//'); }
setup
echo 9.9.9 > "$SANDBOX/root/deploy/freetds-version.txt"
github_release 1.2.3 "$SUM_A"
BERRYDB_VERSION=1.2.3 run_deploy >/dev/null
check "the pages show GitHub's checksum of this version's DMG" "$SUM_A" "$(page_sums)"
check "version.json carries the same checksum" "$SUM_A" "$(published_field downloadSha256)"
check "the home page and the docs both show it" "docs.html index.html" \
    "$(cd "$SANDBOX/root/webapp" && grep -l "$SUM_A" *.html | tr '\n' ' ' | sed 's/ $//')"
check "the checksum's link opens this version's release" "releases/tag/v1.2.3" \
    "$(cat "$SANDBOX"/root/webapp/*.html | grep -oE 'releases/tag/[^"]*' | sort -u)"

# The source of the FreeTDS in this DMG is offered beside each download button,
# in the version attached to the release and not the one pinned in this checkout.
check "the home page and the docs both link the FreeTDS source of this release" "docs.html index.html" "$(freetds_pages)"
check "every FreeTDS link names the file of this release" \
    'href="https://download-db.berryhub.app/freetds-1.6.6.tar.bz2">freetds-1.6.6.tar.bz2<' "$(freetds_links)"
check "version.json carries the FreeTDS version" "1.6.6" "$(published_field freetdsVersion)"

# 14b. GitHub does not answer: an earlier deploy's checksum holds for the same
#      version only. For another one the pages point to the release.
rm "$SANDBOX/releases/v1.2.3"
cp "$REAL_PAGES"/*.html "$SANDBOX/root/webapp/"
run_deploy >/dev/null
check "without GitHub, the live checksum of the same version is kept" "$SUM_A" "$(page_sums)"
check "without GitHub, the live FreeTDS version of the same version is kept" "1.6.6" "$(published_field freetdsVersion)"
cp "$REAL_PAGES"/*.html "$SANDBOX/root/webapp/"
check "without GitHub, a new version is still published" "1.2.4" "$(BERRYDB_VERSION=1.2.4 run_deploy)"
check "a new version never shows the previous checksum" "" "$(page_sums)"
check "the pages point to the release instead" "yes" \
    "$(grep -q '>see the GitHub release<' "$SANDBOX/root/webapp/docs.html" && echo yes || echo no)"
check "version.json leaves the checksum out" "absent" "$(published_field downloadSha256)"
check "a new version never offers the previous FreeTDS" \
    'href="https://github.com/berry-apps/berrydb-desktop/releases/tag/v1.2.4">see the GitHub release<' "$(freetds_links)"
check "version.json leaves the FreeTDS version out" "absent" "$(published_field freetdsVersion)"
teardown

# 14c. A release whose DMG has no usable digest, and a checksum given by hand.
setup
github_release 1.2.3 'x"><script>'
BERRYDB_VERSION=1.2.3 run_deploy >/dev/null
check "anything but 64 hex digits is not shown" "absent" "$(published_field downloadSha256)"
teardown
setup
github_release 1.2.3 "$SUM_A"
BERRYDB_DMG_SHA256="$SUM_B" BERRYDB_VERSION=1.2.3 run_deploy >/dev/null
check "BERRYDB_DMG_SHA256 wins over the lookup" "$SUM_B" "$(page_sums)"
teardown
setup
check "a malformed BERRYDB_DMG_SHA256 is refused" "exit:1" \
    "$(BERRYDB_DMG_SHA256="$SUM_A<script>" BERRYDB_VERSION=1.2.3 run_deploy)"
check "a refused checksum leaves every page unchanged" "" "$(changed_pages)"
check "a malformed BERRYDB_FREETDS_VERSION is refused" "exit:1" \
    "$(BERRYDB_FREETDS_VERSION='1.6.6"><script>' BERRYDB_VERSION=1.2.3 run_deploy)"
check "a refused FreeTDS version leaves every page unchanged" "" "$(changed_pages)"
teardown

# 15. --check, which the workflow runs before its nginx step, refuses what a
#     deploy refuses and writes nothing either way.
check_only() {
    (cd "$SANDBOX/root/webapp/deploy" && DEPLOY_PATH="$SANDBOX/live" SUDO_CMD=true \
        bash ./deploy.sh --check >/dev/null 2>&1)
    echo "exit:$?"
}
setup
check "--check refuses an App Store version with a leading v" "exit:1" \
    "$(BERRYDB_VERSION=1.2.2 BERRYDB_APP_STORE_VERSION=v1.2.0 check_only)"
check "--check refuses a deploy with no version" "exit:1" "$(check_only)"
check "--check passes valid versions" "exit:0" \
    "$(BERRYDB_VERSION=1.2.2 BERRYDB_APP_STORE_VERSION=1.2.0 check_only)"
check "--check leaves every page unchanged" "" "$(changed_pages)"
check "--check writes no version.json" "absent" \
    "$([ -e "$SANDBOX/root/webapp/public/version.json" ] && echo present || echo absent)"
check "--check publishes no slot" "absent" \
    "$([ -e "$SANDBOX/live/current" ] && echo present || echo absent)"
teardown

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
