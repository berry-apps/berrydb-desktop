#!/usr/bin/env bash
# Tests the website the way a visitor gets it: deploy.sh publishes a copy of
# webapp/ into a throwaway slot, the official nginx image serves that slot
# with nginx.conf unchanged, and
#   1. curl reads the headers of every kind of path. nginx decides which
#      add_header applies from the location that answers, which reading the
#      file alone does not show;
#   2. test-site-browser.mjs opens every page in headless Chrome, uses its
#      controls and fails on anything the browser reports.
#
# Needs Docker, openssl, curl, Node.js (webapp/deploy/.node-version) and
# Chrome, and the files of fetch-vendored.sh. It starts one container on a
# free port of 127.0.0.1 and removes that container only.
#
# Usage:  webapp/deploy/test-site-headers.sh [path/to/webapp]
# CHROME names the browser when it is not in one of the usual places.
set -uo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WEBAPP="$(cd "${1:-$DEPLOY_DIR/..}" && pwd)"
# https://hub.docker.com/_/nginx, stable-alpine, by digest so a run is
# repeatable.
IMAGE="nginx:1.28-alpine@sha256:a8b39bd9cf0f83869a2162827a0caf6137ddf759d50a171451b335cecc87d236"
HOST=db.berryhub.app

PASS=0; FAIL=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then
        printf '  ok   %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf '  FAIL %s\n       expected: %s\n       got:      %s\n' "$1" "$2" "$3"; FAIL=$((FAIL + 1))
    fi
}

SANDBOX="$(cd "$(mktemp -d)" && pwd -P)"
CONTAINER=""
cleanup() {
    [ -n "$CONTAINER" ] && docker rm -f "$CONTAINER" >/dev/null 2>&1
    rm -rf "$SANDBOX"
}
trap cleanup EXIT

mkdir -p "$SANDBOX/root/deploy" "$SANDBOX/live" "$SANDBOX/ssl"
rsync -a --exclude node_modules "$WEBAPP/" "$SANDBOX/root/webapp/"
if ! OUT="$(cd "$SANDBOX/root/webapp/deploy" && BERRYDB_VERSION=9.9.9 \
    BERRYDB_DMG_SHA256="$(printf '0%.0s' {1..64})" BERRYDB_FREETDS_VERSION=9.9 DEPLOY_PATH="$SANDBOX/live" \
    SUDO_CMD=true NGINX_CONF_DST="$SANDBOX/unused.conf" NGINX_CONF_LINK="$SANDBOX/unused-link.conf" \
    bash ./deploy.sh 2>&1)"; then
    printf 'deploy.sh failed:\n%s\n' "$OUT" >&2; exit 1
fi
SLOT="$(cd "$SANDBOX/live/current" && pwd -P)"
openssl req -x509 -newkey rsa:2048 -nodes -days 2 -subj "/CN=$HOST" \
    -keyout "$SANDBOX/ssl/cloudflare.key" -out "$SANDBOX/ssl/cloudflare.crt" 2>/dev/null
chmod -R a+rX "$SANDBOX"

CONTAINER="$(docker run -d -p 127.0.0.1::443 \
    -v "$WEBAPP/deploy/nginx.conf:/etc/nginx/conf.d/default.conf:ro" \
    -v "$SANDBOX/ssl:/etc/nginx/ssl:ro" \
    -v "$SLOT:/var/www/berrydb/current:ro" "$IMAGE")" || exit 1
PORT="$(docker port "$CONTAINER" 443/tcp | head -n 1 | sed 's/.*://')"
request() { # path
    curl -sk --max-time 10 --resolve "$HOST:$PORT:127.0.0.1" -D - -o /dev/null "https://$HOST:$PORT$1" | tr -d '\r'
}
tries=0
until request / | grep -q '^HTTP/2 200'; do
    tries=$((tries + 1))
    if [ "$tries" -ge 40 ]; then
        echo "nginx did not answer:" >&2; docker logs "$CONTAINER" >&2; exit 1
    fi
    sleep 0.25
done

echo "testing $WEBAPP on 127.0.0.1:$PORT"

# ── 1. Headers ────────────────────────────────────────────────────────────────
header() { # response name; every value, joined with " | " when sent twice
    printf '%s\n' "$1" | awk -v want="$2" -F': ' 'tolower($1) == want { sub(/^[^:]*: /, ""); printf "%s%s", sep, $0; sep = " | " }'
}
STYLESHEET="/public/css/$(basename "$(find "$SLOT/public/css" -name 'site.*.css')")"
SCRIPT="/public/js/$(basename "$(find "$SLOT/public/js" -name 'home.*.js')")"
FONT="$(find "$SLOT/public/fonts" -name '*.woff2' | sort | head -n 1)"; FONT="${FONT#"$SLOT"}"

# path, status, Cache-Control. "/no/such/page" is answered with the home page.
PAGE_CACHE="no-cache"
FILE_CACHE="public, max-age=2592000, immutable"
while IFS='|' read -r path status cache; do
    RESPONSE="$(request "$path")"
    check "$path answers $status" "$status" "$(printf '%s\n' "$RESPONSE" | awk 'NR == 1 { print $2 }')"
    check "$path Cache-Control" "$cache" "$(header "$RESPONSE" cache-control)"
    check "$path runs scripts from files of the site and the statistics host only" \
        "script-src 'self' https://static.cloudflareinsights.com" \
        "$(header "$RESPONSE" content-security-policy | tr ';' '\n' | sed 's/^ *//' | grep '^script-src')"
    check "$path keeps the browser on HTTPS, for this host only" "yes" \
        "$(header "$RESPONSE" strict-transport-security | grep -qxE 'max-age=[1-9][0-9]+' && echo yes)"
    check "$path sends the other security headers" \
        "nosniff SAMEORIGIN strict-origin-when-cross-origin camera=(), microphone=(), geolocation=()" \
        "$(header "$RESPONSE" x-content-type-options) $(header "$RESPONSE" x-frame-options) $(header "$RESPONSE" referrer-policy) $(header "$RESPONSE" permissions-policy)"
    WANT_ORIGIN=""; [ "$path" = /version.json ] && WANT_ORIGIN="*"
    check "$path Access-Control-Allow-Origin" "$WANT_ORIGIN" "$(header "$RESPONSE" access-control-allow-origin)"
done <<ROWS
/|200|$PAGE_CACHE
/index.html|200|$PAGE_CACHE
/docs|200|$PAGE_CACHE
/docs.html|200|$PAGE_CACHE
/privacy|200|$PAGE_CACHE
/no/such/page|200|$PAGE_CACHE
/version.json|200|no-cache, no-store, must-revalidate
$STYLESHEET|200|$FILE_CACHE
$SCRIPT|200|$FILE_CACHE
$FONT|200|$FILE_CACHE
/public/images/favicon.png|200|$FILE_CACHE
/public/js/gone.js|404|
/appcast.xml|404|
ROWS

# ── 2. The pages in a browser ─────────────────────────────────────────────────
if node "$DEPLOY_DIR/test-site-browser.mjs" "$HOST" "$PORT"; then
    check "every page works in Chrome without a message" "" ""
else
    check "every page works in Chrome without a message" "" "see above"
fi

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
