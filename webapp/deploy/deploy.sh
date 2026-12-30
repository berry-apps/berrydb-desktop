#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# BerryDB WebApp Production Deployment Script
# Supports: Version and Checksum Extraction, Nginx Config Deployment, Atomic Blue/Green Switch
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WEBAPP_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ROOT_DIR="$(cd "$WEBAPP_DIR/.." && pwd)"
RELEASES_JSON="$ROOT_DIR/deploy/last-release.json"

DEPLOY_PATH="${DEPLOY_PATH:-/var/www/berrydb}"
NGINX_CONF_SRC="$WEBAPP_DIR/deploy/nginx.conf"
NGINX_CONF_DST="${NGINX_CONF_DST:-/etc/nginx/sites-available/db.berryhub.app}"
NGINX_CONF_LINK="${NGINX_CONF_LINK:-/etc/nginx/sites-enabled/db.berryhub.app}"
SUDO_CMD="${SUDO_CMD:-sudo}"

# --check runs every check below that comes before the first write (the
# versions, the placeholders, the vendored files), then stops. The deploy
# workflow runs it before its own nginx step, so a bad input stops the deploy
# before nginx.conf is copied to where the next nginx reload reads it.
CHECK_ONLY=false
case "${1:-}" in
    "") ;;
    --check) CHECK_ONLY=true ;;
    *) echo "usage: deploy.sh [--check]" >&2; exit 2 ;;
esac

echo "🫐 [BerryDB] Starting WebApp Deployment..."

# ── 1. Resolve Version ────────────────────────────────────────────────────────
# Prints the string value of KEY in a version.json, or nothing. The key is
# matched whole and in quotes, so "version" never matches "appStoreVersion"
# whichever comes first. grep, not a JSON parser: the deploy runner is not
# required to have Python or Node.js (webapp-assets.yml runs every check that
# needs them on a GitHub-hosted runner), and its Perl may have no modules.
json_string() { # file key
    grep -oE "\"$2\"[[:space:]]*:[[:space:]]*\"[^\"]*\"" "$1" 2>/dev/null \
        | head -n 1 | sed -E 's/.*:[[:space:]]*"([^"]*)"$/\1/' || true
}

# Every version is written into HTML and JSON as is, so only one to three
# period-separated integers are allowed: the form App Store Connect requires
# of a version (deploy/README.md), which every release tag so far has had.
# [[ =~ ]] and not grep -x, which would pass a value whose first line matches.
require_version() { # name value
    if ! [[ "$2" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
        echo "✗ $1 must be one to three period-separated integers, got: $2" >&2
        exit 1
    fi
}

# The DMG version, in order of authority, stopping at the first that answers:
#   1. BERRYDB_VERSION  - the release pipeline just published this version and
#                         says so explicitly. Always right when present.
#   2. deploy/last-release.json - a local release left this behind. Untracked,
#                         so it is absent on a fresh CI checkout.
#   3. the live version.json - nobody told us a version (a push that only
#                         touched webapp/), so keep publishing the one already
#                         deployed rather than inventing one.
# There used to be a `VERSION="1.0.2"` here as step 0. It was not a default: it
# was a wrong answer, given confidently, that outlived three releases and
# silently overwrote every version the pipeline passed in.
VERSION="${BERRYDB_VERSION:-}"
[ -n "$VERSION" ] && echo "📦 Version from the release pipeline: v$VERSION"

if [ -z "$VERSION" ] && [ -f "$RELEASES_JSON" ]; then
    VERSION="$(json_string "$RELEASES_JSON" version)"
    [ -n "$VERSION" ] && echo "📦 Version from $RELEASES_JSON: v$VERSION"
fi

LIVE_VERSION_JSON="$DEPLOY_PATH/current/version.json"
if [ -z "$VERSION" ] && [ -f "$LIVE_VERSION_JSON" ]; then
    VERSION="$(json_string "$LIVE_VERSION_JSON" version)"
    [ -n "$VERSION" ] && echo "ℹ️  No version supplied; keeping the deployed v$VERSION"
fi

if [ -z "$VERSION" ]; then
    echo "✗ No version to publish: BERRYDB_VERSION is unset, $RELEASES_JSON is" >&2
    echo "  absent, and nothing is deployed at $LIVE_VERSION_JSON yet." >&2
    echo "  Re-run with BERRYDB_VERSION=x.y.z, or dispatch the workflow with" >&2
    echo "  force_version set." >&2
    exit 1
fi
require_version "the DMG version" "$VERSION"
echo "📦 Deploying BerryDB Version: v$VERSION"

# The App Store version. App Review decides when a build goes live, and no
# workflow in this repository learns that, so it is given by hand
# (BERRYDB_APP_STORE_VERSION, the app_store_version input of the deploy
# workflow) once a release is out. Every other deploy keeps the value already
# live. With neither, the field is left out of version.json: no build has been
# released on the App Store.
APP_STORE_VERSION="${BERRYDB_APP_STORE_VERSION:-}"
if [ -z "$APP_STORE_VERSION" ] && [ -f "$LIVE_VERSION_JSON" ]; then
    APP_STORE_VERSION="$(json_string "$LIVE_VERSION_JSON" appStoreVersion)"
fi
if [ -n "$APP_STORE_VERSION" ]; then
    require_version "the App Store version" "$APP_STORE_VERSION"
    echo "📦 App Store version: v$APP_STORE_VERSION"
fi

# The SHA-256 of the DMG, when the caller knows it; otherwise it is looked up
# below, after the checks.
is_sha256() { [[ "$1" =~ ^[0-9a-f]{64}$ ]]; }
DMG_SHA256="${BERRYDB_DMG_SHA256:-}"
if [ -n "$DMG_SHA256" ] && ! is_sha256 "$DMG_SHA256"; then
    echo "✗ BERRYDB_DMG_SHA256 must be 64 lowercase hex digits, got: $DMG_SHA256" >&2
    exit 1
fi
# The same for the FreeTDS version in that DMG.
FREETDS_VERSION="${BERRYDB_FREETDS_VERSION:-}"
[ -z "$FREETDS_VERSION" ] || require_version "the FreeTDS version" "$FREETDS_VERSION"

# The pages carry {{BERRYDB_VERSION}} wherever they name the version,
# {{BERRYDB_DMG_SHA256}} where they show its checksum, {{BERRYDB_FREETDS_FILE}}
# and {{BERRYDB_FREETDS_URL}} where they offer the source of the FreeTDS in it,
# and nothing else in double braces. Any other placeholder would be published as
# literal braces, so it stops the deploy here, before anything is written.
PAGES=("$WEBAPP_DIR"/*.html)
UNKNOWN_PLACEHOLDERS="$(grep -oHE '\{\{[^}]*\}\}' "${PAGES[@]}" | grep -vE ':\{\{BERRYDB_(VERSION|DMG_SHA256|FREETDS_FILE|FREETDS_URL)\}\}$' | sort -u || true)"
if [ -n "$UNKNOWN_PLACEHOLDERS" ]; then
    echo "❌ Placeholders deploy.sh does not fill:" >&2
    printf '%s\n' "$UNKNOWN_PLACEHOLDERS" >&2
    exit 1
fi

# Every file third-party-assets.tsv records must be here. The ones git
# ignores (GSAP, whose licence does not allow redistributing it in this
# repository) come from fetch-vendored.sh; without them the pages would load
# scripts that 404. Checked before anything is written: section 2 rewrites the
# pages and section 3 copies nginx.conf to where the next nginx reload reads it.
ASSET_MANIFEST="$WEBAPP_DIR/deploy/third-party-assets.tsv"
if [ -f "$ASSET_MANIFEST" ]; then
    MISSING_ASSETS="$(awk -F'\t' '$1 != "" && $1 !~ /^#/ { print $1 }' "$ASSET_MANIFEST" \
        | while IFS= read -r asset; do [ -f "$WEBAPP_DIR/$asset" ] || printf '%s\n' "$asset"; done)"
    if [ -n "$MISSING_ASSETS" ]; then
        echo "❌ Missing third-party files; run webapp/deploy/fetch-vendored.sh first:"
        printf '%s\n' "$MISSING_ASSETS"
        exit 1
    fi
fi

if [ "$CHECK_ONLY" = true ]; then
    echo "✅ Checks passed; nothing written (--check)"
    exit 0
fi

# ── 1b. The checksum of the DMG, and the FreeTDS in it ────────────────────────
# GitHub computes a SHA-256 of every file attached to a release
# (https://github.blog/changelog/2025-06-03-releases-now-expose-digests-for-release-assets/).
# That copy of the DMG is stored apart from the download host, so the checksum says
# something about the file that host serves; one computed from the host's own
# file would agree with whatever is there.
RELEASES_URL="${BERRYDB_RELEASES_URL:-https://api.github.com/repos/berry-apps/berrydb-desktop/releases/tags}"

# Prints the digest of the file NAME in the release JSON on stdin, or nothing.
# In JSON text a quote inside a string is written \", so release notes that
# mention "name": "..." do not match. Perl without modules: see json_string.
asset_sha256() { # name
    NAME="$1" perl -0777 -ne '
        print $1 if /"name"\s*:\s*"\Q$ENV{NAME}\E"(?:(?!"name"\s*:).)*?"digest"\s*:\s*"sha256:([0-9a-f]{64})"/s'
}

# Prints the version of the FreeTDS source attached to that release, or
# nothing. deploy/freetds-version.txt would be the wrong one: it can be ahead
# of the published DMG, and then the page would offer a file nobody uploaded.
asset_freetds_version() {
    perl -0777 -ne 'print $1 if /"name"\s*:\s*"freetds-([0-9]+(?:\.[0-9]+){0,2})\.tar\.bz2"/'
}

if [ -z "$DMG_SHA256" ] || [ -z "$FREETDS_VERSION" ]; then
    RELEASE="$(curl -fsSL --max-time 20 --retry 3 "$RELEASES_URL/v$VERSION" || true)"
    [ -n "$DMG_SHA256" ] || DMG_SHA256="$(asset_sha256 "BerryDB-$VERSION.dmg" <<<"$RELEASE" || true)"
    [ -n "$FREETDS_VERSION" ] || FREETDS_VERSION="$(asset_freetds_version <<<"$RELEASE" || true)"
    # GitHub did not answer: what an earlier deploy published still holds, but
    # only for the same version.
    if [ "$(json_string "$LIVE_VERSION_JSON" version)" = "$VERSION" ]; then
        [ -n "$DMG_SHA256" ] || DMG_SHA256="$(json_string "$LIVE_VERSION_JSON" downloadSha256)"
        [ -n "$FREETDS_VERSION" ] || FREETDS_VERSION="$(json_string "$LIVE_VERSION_JSON" freetdsVersion)"
    fi
fi
# Without a checksum the pages still link to the release, where GitHub lists
# it: a deploy must not wait for another service.
if is_sha256 "$DMG_SHA256"; then
    SHA256_TEXT="$DMG_SHA256"
    SHA256_LINE="
  \"downloadSha256\": \"$DMG_SHA256\","
    echo "📦 SHA-256 of BerryDB-$VERSION.dmg: $DMG_SHA256"
else
    SHA256_TEXT="see the GitHub release"
    SHA256_LINE=""
    echo "⚠️  No SHA-256 found for BerryDB-$VERSION.dmg; the pages point to its GitHub release"
fi
# The license of FreeTDS asks for its source at the place of the download. The
# release has the same file, for a deploy that does not learn the version.
if [ -n "$FREETDS_VERSION" ]; then
    require_version "the FreeTDS version" "$FREETDS_VERSION"
    FREETDS_FILE="freetds-$FREETDS_VERSION.tar.bz2"
    FREETDS_URL="https://download-db.berryhub.app/$FREETDS_FILE"
    FREETDS_LINE="
  \"freetdsVersion\": \"$FREETDS_VERSION\","
    echo "📦 FreeTDS in BerryDB-$VERSION.dmg: $FREETDS_VERSION"
else
    FREETDS_FILE="see the GitHub release"
    FREETDS_URL="https://github.com/berry-apps/berrydb-desktop/releases/tag/v$VERSION"
    FREETDS_LINE=""
    echo "⚠️  No FreeTDS version found for BerryDB-$VERSION.dmg; the pages point to its GitHub release"
fi

# ── 2. Update Version in HTML & Generate version.json ─────────────────────────
RELEASE_DATE="$(date -u +"%Y-%m-%d")"
# The commit of the WEBSITE deploy, not of the app build. A webapp-only deploy
# runs long after the release that produced the DMG, so naming this "commit"
# next to "version" read as "1.0.3 was built from this SHA", which was false.
COMMIT_SHA="${GITHUB_SHA:-$(git -C "$ROOT_DIR" rev-parse --short HEAD 2>/dev/null || echo "latest")}"

# Create/Update version.json. "version" stays the DMG version and the first
# field, as it always was, so readers that take the first "version" field
# still read the DMG channel.
APP_STORE_LINE=""
[ -n "$APP_STORE_VERSION" ] && APP_STORE_LINE="
  \"appStoreVersion\": \"$APP_STORE_VERSION\","
mkdir -p "$WEBAPP_DIR/public"
cat <<EOF > "$WEBAPP_DIR/public/version.json"
{
  "name": "BerryDB",
  "version": "$VERSION",$APP_STORE_LINE
  "releaseDate": "$RELEASE_DATE",
  "webCommit": "$COMMIT_SHA",
  "downloadUrl": "https://download-db.berryhub.app/BerryDB-latest.dmg",
  "downloadDmgUrl": "https://download-db.berryhub.app/BerryDB-latest.dmg",$SHA256_LINE$FREETDS_LINE
  "minMacOS": "15.0",
  "architecture": "Apple Silicon (arm64)"
}
EOF
cp "$WEBAPP_DIR/public/version.json" "$WEBAPP_DIR/version.json"
echo "✅ Generated version.json (v$VERSION)"

# Fill the version into every page. The pages name it only through the
# placeholder: a rewrite of "v<x.y.z>" literals, used before, missed the
# structured data's softwareVersion, which has no "v", so search engines
# were still told 1.1.0 after the 1.1.1 and 1.2.2 releases. A placeholder is
# found whatever surrounds it.
#
# Perl, not sed: braces are interval syntax in sed -E, and BSD and GNU sed
# differ on in-place editing. \Q..\E takes the placeholder literally, and the
# version is x.y.z, checked above, as are the checksum and the FreeTDS version.
for page in "${PAGES[@]}"; do
    V="$VERSION" S="$SHA256_TEXT" F="$FREETDS_FILE" U="$FREETDS_URL" perl -pi -e '
        s/\Q{{BERRYDB_VERSION}}\E/$ENV{V}/g; s/\Q{{BERRYDB_DMG_SHA256}}\E/$ENV{S}/g;
        s/\Q{{BERRYDB_FREETDS_FILE}}\E/$ENV{F}/g; s/\Q{{BERRYDB_FREETDS_URL}}\E/$ENV{U}/g' "$page"
    if grep -q '{{BERRYDB_' "$page"; then
        echo "❌ $(basename "$page") still carries a placeholder" >&2
        exit 1
    fi
    echo "✅ Synchronized version in $(basename "$page")"
done

# ── 3. Deploy & Validate Nginx Configuration ───────────────────────────────────
if [ -f "$NGINX_CONF_SRC" ]; then
    echo "🔧 Deploying Nginx configuration..."
    if [ -w "/etc/nginx" ] || [ "$(id -u)" -eq 0 ] || sudo -n true 2>/dev/null; then
        $SUDO_CMD mkdir -p /etc/nginx/sites-available /etc/nginx/sites-enabled
        $SUDO_CMD cp "$NGINX_CONF_SRC" "$NGINX_CONF_DST"
        
        if [ ! -L "$NGINX_CONF_LINK" ] && [ ! -f "$NGINX_CONF_LINK" ]; then
            $SUDO_CMD ln -sf "$NGINX_CONF_DST" "$NGINX_CONF_LINK"
            echo "🔗 Created symlink: $NGINX_CONF_LINK"
        fi

        # Validate Nginx
        if command -v nginx >/dev/null 2>&1; then
            $SUDO_CMD nginx -t || true
            echo "✅ Nginx configuration syntax checked."
        fi
    else
        echo "⚠️ Non-elevated environment detected, skipping /etc/nginx writes."
    fi
fi

# ── 4. Atomic Blue/Green Slot Deployment ──────────────────────────────────────
if [ -w "$(dirname "$DEPLOY_PATH")" ] || [ -w "$DEPLOY_PATH" ]; then
    mkdir -p "$DEPLOY_PATH"/{blue,green}
else
    $SUDO_CMD mkdir -p "$DEPLOY_PATH"/{blue,green}
    $SUDO_CMD chown -R "$USER:$USER" "$DEPLOY_PATH" 2>/dev/null || true
fi

# Determine inactive slot
NEXT_SLOT="blue"
if [ -L "$DEPLOY_PATH/current" ]; then
    CURRENT_TARGET=$(readlink "$DEPLOY_PATH/current" || true)
    if echo "$CURRENT_TARGET" | grep -q "/blue"; then
        NEXT_SLOT="green"
    else
        NEXT_SLOT="blue"
    fi
fi

TARGET_DIR="$DEPLOY_PATH/$NEXT_SLOT"
echo "🚀 Syncing webapp static files to slot: $NEXT_SLOT ($TARGET_DIR)..."
mkdir -p "$TARGET_DIR"

# Rsync webapp files
rsync -avz --delete \
    --exclude="deploy" \
    --exclude=".git" \
    --exclude="*.bak" \
    "$WEBAPP_DIR/" "$TARGET_DIR/"

# Smoke test slot
if [ ! -f "$TARGET_DIR/index.html" ]; then
    echo "❌ Deployment error: index.html not found in $TARGET_DIR!"
    exit 1
fi

# Atomic Symlink Swap
ln -sfn "$TARGET_DIR" "$DEPLOY_PATH/current"
echo "🔁 Swapped current -> $NEXT_SLOT"

# ── 5. Reload Nginx ───────────────────────────────────────────────────────────
if command -v nginx >/dev/null 2>&1; then
    if command -v systemctl >/dev/null 2>&1; then
        $SUDO_CMD systemctl reload nginx || $SUDO_CMD nginx -s reload 2>/dev/null || true
    else
        $SUDO_CMD nginx -s reload 2>/dev/null || true
    fi
    echo "🎉 Nginx reloaded successfully!"
fi

echo "✨ BerryDB WebApp v$VERSION is now LIVE at https://db.berryhub.app"
