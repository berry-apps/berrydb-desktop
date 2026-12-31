#!/usr/bin/env bash
# Tests that the website loads nothing from another origin and that every
# third-party file it serves is the one recorded in third-party-assets.tsv.
#
# The pages used to load Tailwind's in-browser compiler from cdn.tailwindcss.com,
# GSAP from cdn.jsdelivr.net and the fonts from fonts.googleapis.com, with no
# Subresource Integrity, so whoever controlled those hosts controlled the code
# and styles of db.berryhub.app, and every visit sent the visitor's address to
# them. Everything is now served from the site itself; this test keeps it so.
# The one script from another host, Cloudflare Web Analytics, is not in these
# files: the proxy adds it to the pages, and check 5 pins its host.
#
# The pages are every *.html file in webapp/, so a new page is checked too.
# The site scripts are every *.js and *.mjs file the deploy publishes that
# third-party-assets.tsv does not record; the recorded ones are pinned by
# their sha256 instead.
#
# Checks, in order:
#   1. no page, stylesheet or site script names another origin anywhere a
#      browser could fetch from it (scan-asset-urls.pl lists the contexts that
#      only name a URL, such as links and metadata; every other absolute URL
#      fails), and no page carries the in-browser Tailwind compiler;
#   2. every file listed in third-party-assets.tsv has its recorded sha256, and
#      every file under public/vendor/ and public/fonts/ is listed. Files that
#      are not committed (GSAP) must have been fetched first;
#   3. the compiled stylesheet's, every site script's and every font file's
#      name carries the start of its own sha256, which is what makes nginx's 30-day "immutable" cache
#      safe for them; every page links that stylesheet, and loads it, its
#      scripts, icons and images from the site root, because nginx answers an
#      unknown path such as /docs/ with index.html and a relative reference
#      would then resolve under that path and 404. No page or markup built by a
#      script holds JavaScript, in a script element or an on... attribute: the
#      policy in nginx.conf lets a browser run scripts from files only;
#   4. package-lock.json resolves every package from registry.npmjs.org with a
#      sha512 integrity hash;
#   5. nginx.conf makes browsers revalidate every page, so a cached page never
#      asks for a stylesheet, script or font that a later deploy removed, sends
#      an enforced Content-Security-Policy whose sources are only the site
#      itself and, for scripts, the host of the visitor statistics, with
#      scripts from files only, and keeps browsers on HTTPS;
#   6. after the real deploy.sh runs against a copy of webapp/, every local file
#      a page or stylesheet references exists in the deployed slot, and none of
#      the build tooling was published. The check reads the deployed slot, not
#      webapp/, because deploy.sh fills the version into the pages before it
#      publishes them. When deploy.sh fails, it has rewritten nothing in
#      webapp/, because it checks the recorded files, the versions and the
#      placeholders before it writes anything.
#   7. every image under public/images/ is named by a page, a stylesheet or a
#      site script. deploy.sh publishes the whole folder, so a forgotten
#      capture stays readable on the site although nothing links to it.
#   With --rebuild (needs `npm ci` in webapp/deploy first):
#   8. rebuilding the stylesheet and the vendored scripts from package-lock.json
#      reproduces the committed files byte for byte, so the stylesheet cannot
#      fall behind a class added to a page.
#
# Usage:  webapp/deploy/test-third-party-assets.sh [--rebuild] [path/to/webapp]
set -uo pipefail

REBUILD=0
if [ "${1:-}" = "--rebuild" ]; then REBUILD=1; shift; fi
WEBAPP="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
WEBAPP="$(cd "$WEBAPP" && pwd)"
SCAN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/scan-asset-urls.pl"
MANIFEST="$WEBAPP/deploy/third-party-assets.tsv"
NGINX_CONF="$WEBAPP/deploy/nginx.conf"

PASS=0; FAIL=0
check() { # name expected actual
    if [ "$2" = "$3" ]; then
        printf '  ok   %s\n' "$1"; PASS=$((PASS + 1))
    else
        printf '  FAIL %s\n' "$1"
        printf '       expected: %s\n' "$2"
        printf '%s\n' "$3" | sed 's/^/       got:      /'
        FAIL=$((FAIL + 1))
    fi
}

sha256_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d' ' -f1
    else
        shasum -a 256 "$1" | cut -d' ' -f1
    fi
}

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT

# Runs scan-asset-urls.pl and prints its "kind<TAB>url<TAB>file" lines. The
# callers read it through process substitution, which discards the exit
# status, so a scanner failure (an unreadable page, a file name the shell
# split) is written to a file that the last check reports; otherwise the
# checks that read its output would pass on no output.
scan() { # mode file...
    local out="$SANDBOX/scan.out" err="$SANDBOX/scan.err"
    if perl "$SCAN" "$@" > "$out" 2> "$err"; then
        cat "$out"
    else
        { printf 'scan-asset-urls.pl %s failed:\n' "$1"; cat "$err"; } >> "$SANDBOX/scan-failures"
    fi
}

# Every URL a browser fetches from the given pages and stylesheets.
resource_refs() { scan refs "$@"; }

is_remote() { case "$1" in http:*|https:*|//*) return 0 ;; *) return 1 ;; esac; }
is_inline() { case "$1" in data:*|\#*|about:*) return 0 ;; *) return 1 ;; esac; }

stylesheets() { find "$1/public/css" -type f -name '*.css' 2>/dev/null | sort; }

page_paths() { find -H "$1" -maxdepth 1 -type f -name '*.html' 2>/dev/null | sort; }
PAGES="$(page_paths "$WEBAPP" | sed 's|.*/||')"

# Paths recorded in third-party-assets.tsv, relative to webapp/.
recorded_paths() { [ -f "$MANIFEST" ] && awk -F'\t' '$1 != "" && $1 !~ /^#/ && $1 != "path" { print $1 }' "$MANIFEST"; }

# deploy.sh publishes everything in webapp/ except deploy/, so a script
# anywhere else can be loaded, directly or by another script.
site_scripts() {
    local recorded; recorded="$(recorded_paths)"
    find -H "$1" -path "$1/deploy" -prune -o -type f \( -name '*.js' -o -name '*.mjs' \) -print 2>/dev/null \
        | sort | while IFS= read -r f; do
            grep -qxF "${f#"$1"/}" <<<"$recorded" || printf '%s\n' "$f"
        done
}

echo "testing $WEBAPP"

# ── 1. Nothing loads from another origin ──────────────────────────────────────
check "at least one page found" "yes" "$([ -n "$PAGES" ] && echo yes || echo no)"
REMOTE=""
while IFS=$'\t' read -r kind ref file; do
    REMOTE="$REMOTE${REMOTE:+
}${file#"$WEBAPP"/}: $kind $ref"
done < <(scan remote $(page_paths "$WEBAPP") $(stylesheets "$WEBAPP") $(site_scripts "$WEBAPP"))
check "no page, stylesheet or site script loads from another origin" "" "$REMOTE"

COMPILER=""
for p in $PAGES; do
    grep -qE 'tailwind\.config[[:space:]]*=|cdn\.tailwindcss\.com|type="text/tailwindcss"' "$WEBAPP/$p" \
        && COMPILER="$COMPILER $p"
done
check "no page compiles Tailwind in the browser" "" "$COMPILER"

# ── 2. Every third-party file is the recorded one ─────────────────────────────
if [ -f "$MANIFEST" ]; then
    WRONG=""
    LISTED=""
    while IFS=$'\t' read -r path sha component version licence source verified; do
        case "$path" in ''|'#'*|path) continue ;; esac
        LISTED="$LISTED
$path"
        if [ ! -f "$WEBAPP/$path" ]; then
            WRONG="$WRONG${WRONG:+
}$path: missing (files not in git come from deploy/fetch-vendored.sh)"
        elif [ "$(sha256_of "$WEBAPP/$path")" != "$sha" ]; then
            WRONG="$WRONG${WRONG:+
}$path: sha256 $(sha256_of "$WEBAPP/$path"), recorded $sha"
        fi
        [ -n "$component" ] && [ -n "$version" ] && [ -n "$licence" ] && [ -n "$source" ] && [ -n "$verified" ] \
            || WRONG="$WRONG${WRONG:+
}$path: incomplete provenance"
    done < "$MANIFEST"
    check "every recorded third-party file has its recorded sha256" "" "$WRONG"

    UNLISTED=""
    while IFS= read -r f; do
        rel="${f#"$WEBAPP"/}"
        # Not a pipe: grep -q stops at the first match, and with pipefail a
        # printf that is still writing then fails the whole pipeline.
        grep -qxF "$rel" <<<"$LISTED" || UNLISTED="$UNLISTED${UNLISTED:+
}$rel"
    done < <(find "$WEBAPP/public/vendor" "$WEBAPP/public/fonts" -type f ! -name '.DS_Store' 2>/dev/null | sort)
    check "every file under public/vendor and public/fonts is recorded" "" "$UNLISTED"
else
    check "third-party-assets.tsv exists" "present" "missing"
fi

# ── 3. The stylesheet name carries its own hash ───────────────────────────────
SHEETS="$(stylesheets "$WEBAPP" | grep -E '/site\.[0-9a-f]{16}\.css$' || true)"
check "exactly one compiled stylesheet" "1" "$(printf '%s' "$SHEETS" | grep -c . || true)"
if [ -n "$SHEETS" ]; then
    SHEET="$(printf '%s\n' "$SHEETS" | head -1)"
    NAME_HASH="$(basename "$SHEET" | sed -E 's/^site\.([0-9a-f]{16})\.css$/\1/')"
    check "stylesheet name matches its content" "$NAME_HASH" "$(sha256_of "$SHEET" | cut -c1-16)"
    UNLINKED=""
    for p in $PAGES; do
        [ "$(grep -cF "href=\"/public/css/$(basename "$SHEET")\"" "$WEBAPP/$p" || true)" = 1 ] \
            || UNLINKED="$UNLINKED${UNLINKED:+ }$p"
    done
    check "every page links the compiled stylesheet" "" "$UNLINKED"
fi

# Every reference a page fetches, and every quoted "public/..." path, which a
# script would hand to the browser (an image's src) relative to the page.
RELATIVE=""
while IFS=$'\t' read -r kind ref file; do
    { [ -z "$ref" ] || is_remote "$ref" || is_inline "$ref"; } && continue
    case "$ref" in *'${'*) continue ;; esac
    case "$ref" in /*) ;; *) RELATIVE="$RELATIVE${RELATIVE:+
}${file#"$WEBAPP"/}: $kind $ref" ;; esac
done < <(resource_refs $(page_paths "$WEBAPP"))
while IFS= read -r f; do
    HITS="$(grep -nE "[\"'\`(]public/" "$f" | cut -c1-120 || true)"
    [ -n "$HITS" ] && RELATIVE="$RELATIVE${RELATIVE:+
}$(printf '%s\n' "$HITS" | sed "s|^|${f#"$WEBAPP"/}:|")"
done < <(page_paths "$WEBAPP"; site_scripts "$WEBAPP")
check "every page loads its assets from the site root" "" "$RELATIVE"

# A browser under the site's policy ignores inline scripts, on... attributes,
# javascript: URLs and code made from text, so any of them would be a control
# that silently does nothing. A property set by a script (row.ondblclick = ...)
# is allowed and not reported.
INLINE="$(perl -0777 -ne '
    s/<!--.*?-->//gs if $ARGV =~ /\.html$/;
    my @hits;
    if ($ARGV =~ /\.html$/) {
        while (/<script\b([^>]*)>/gi) {
            my $attrs = $1;
            push @hits, "<script$attrs>" unless $attrs =~ /\bsrc=/i || $attrs =~ m{type="application/ld\+json"}i;
        }
    }
    push @hits, $1 while /<[a-z][^<>]*?\s(on[a-z]+\s*=\s*[^\s>]{0,40})/gi;
    push @hits, $1 while /(["\x27`]\s*javascript:[^\s>]{0,40})/gi;
    push @hits, $1 while /\b(eval\s*\(|new\s+Function\b)/g;
    print "$ARGV: $_\n" for @hits;
' $(page_paths "$WEBAPP") $(site_scripts "$WEBAPP") 2>&1 | sed "s|^$WEBAPP/||")"
check "no page or generated markup holds inline JavaScript" "" "$INLINE"

# The names data-click attributes use are the keys of home.js's CLICK_ACTIONS.
UNBOUND="$(perl -0777 -ne '
    $names{$1} = 1 while /\bdata-click="([^"]*)"/g;
    if (/const CLICK_ACTIONS = \{\n(.*?)\n\};/s) { my $b = $1; $known{$1} = 1 while $b =~ /^  (\w+)[,:]/mg }
    END { print "$_\n" for grep { !$known{$_} } sort keys %names }
' $(page_paths "$WEBAPP") $(site_scripts "$WEBAPP"))"
check "every data-click names an action the page's script has" "" "$UNBOUND"

BAD_SCRIPTS=""
while IFS= read -r f; do
    rel="${f#"$WEBAPP"/}"
    want="$(sha256_of "$f" | cut -c1-16)"
    case "$rel" in public/js/*".$want.js") ;; *) BAD_SCRIPTS="$BAD_SCRIPTS${BAD_SCRIPTS:+
}$rel: expected public/js/<name>.$want.js (run build-assets.mjs)" ;; esac
    grep -qF "\"/$rel\"" $(page_paths "$WEBAPP") || BAD_SCRIPTS="$BAD_SCRIPTS${BAD_SCRIPTS:+
}$rel: no page loads it"
    # deploy.sh fills placeholders in the pages only.
    grep -qF '{{' "$f" && BAD_SCRIPTS="$BAD_SCRIPTS${BAD_SCRIPTS:+
}$rel: holds a placeholder that no deploy fills"
done < <(site_scripts "$WEBAPP")
check "every site script is named after its content, loaded and complete" "" "$BAD_SCRIPTS"

# The font files change with the subsetting tools, not only with the font
# version in their directory name, so they carry their own hash too.
MISNAMED=""
while IFS= read -r f; do
    name="$(basename "$f")"
    want="$(sha256_of "$f" | cut -c1-16)"
    case "$name" in *".$want.woff2") ;; *) MISNAMED="$MISNAMED${MISNAMED:+
}${f#"$WEBAPP"/} (sha256 starts $want)" ;; esac
done < <(find "$WEBAPP/public/fonts" -type f -name '*.woff2' 2>/dev/null | sort)
check "every font file name carries its content hash" "" "$MISNAMED"

# ── 4. The lockfile only names the official registry ──────────────────────────
LOCK="$WEBAPP/deploy/package-lock.json"
if [ -f "$LOCK" ]; then
    check "every package resolves from registry.npmjs.org" "" \
        "$(grep -E '"resolved":' "$LOCK" | grep -vE '"resolved": "https://registry\.npmjs\.org/' || true)"
    check "every resolved package has a sha512 integrity hash" \
        "$(grep -cE '"resolved":' "$LOCK")" "$(grep -cE '"integrity": "sha512-' "$LOCK")"
else
    check "package-lock.json exists" "present" "missing"
fi

# ── 5. nginx sends one set of headers with every answer ───────────────────────
# Reads the server block that serves the pages (the one with a root). An
# add_header or expires in a location would replace every server-level header
# for it, the policy included, so no location may have one: the values that
# depend on the path come from maps. test-site-headers.sh checks the headers
# nginx then sends; this part needs no Docker, so it also runs before a deploy.
NGINX_REPORT="$(perl -ne '
    BEGIN { $depth = 0 }
    s/^\s*#.*//;
    if ($depth == 0 && /^\s*map\s+\S+\s+(\S+)\s*\{/) { $map = $1 }
    if ($depth == 1 && $map && /^\s*default\s+"([^"]*)"/) { $default{$map} = $1 }
    if ($depth == 1 && /^\s*root\s/) { $main = 1 }
    if ($depth == 1 && /^\s*location\s+(.*?)\s*\{/) { $loc = $1 }
    if (defined $loc && /(?:^|[{;])\s*(add_header|expires)\b/) { push @found, "own-header\t$loc: $1" }
    if ($depth == 1 && /^\s*add_header\s+(\S+)\s+(?:"([^"]*)"|(\S+?))(\s+always)?\s*;/) {
        push @found, "header\t" . lc($1) . "\t" . (defined $2 ? $2 : $default{$3} // $3);
    }
    $depth += () = /\{/g; $depth -= () = /\}/g;
    undef $loc if $depth == 1;
    if ($depth == 0) { print map { "$_\n" } @found if $main; $main = 0; @found = (); undef $map }
' "$NGINX_CONF" 2>/dev/null)"
nginx_header() { printf '%s\n' "$NGINX_REPORT" | awk -F'\t' -v name="$1" '$1 == "header" && $2 == name { print $3 }'; }

check "no nginx location replaces the server's headers" "" \
    "$(printf '%s\n' "$NGINX_REPORT" | sed -n 's/^own-header\t//p')"
# With no-transform the proxy in front of the site could not add the script of
# the visitor statistics.
check "nginx makes browsers revalidate every page" "no-cache" "$(nginx_header cache-control)"

# Every source in the policy must be the site itself or inline content; a
# host name, scheme or wildcard would let a page load from another origin.
# script-src also names a host, so it is compared as a whole below.
CSP="$(nginx_header content-security-policy)"
CSP_BAD=""
if [ "$(printf '%s' "$CSP" | grep -c .)" != 1 ]; then
    CSP_BAD="not exactly one enforced Content-Security-Policy header at server level"
else
    BAD_SOURCES="$(printf '%s\n' "$CSP" | tr ';' '\n' | awk '$1 != "script-src" { for (i = 2; i <= NF; i++) print $i }' \
        | grep -vxE "'self'|'none'|'unsafe-inline'|data:" || true)"
    [ -z "$BAD_SOURCES" ] || CSP_BAD="sources other than the site: $(printf '%s' "$BAD_SOURCES" | tr '\n' ' ')"
    printf '%s\n' "$CSP" | grep -qE "(^|;)[[:space:]]*default-src 'self'[[:space:]]*(;|$)" \
        || CSP_BAD="$CSP_BAD${CSP_BAD:+
}default-src is not only 'self'"
fi
check "nginx sends a Content-Security-Policy that allows only the site itself outside script-src" "" "$CSP_BAD"
check "the policy runs scripts from files of the site and the statistics host only" \
    "script-src 'self' https://static.cloudflareinsights.com" \
    "$(printf '%s\n' "$CSP" | tr ';' '\n' | sed 's/^ *//; s/ *$//' | grep '^script-src')"
# This host is one of several under its domain and must not decide for them.
check "nginx keeps browsers on HTTPS, for this host only" "yes" \
    "$(nginx_header strict-transport-security | grep -qxE 'max-age=[1-9][0-9]+' && echo yes)"

# ── 6. After a real deploy, every local reference resolves ────────────────────
mkdir -p "$SANDBOX/root/deploy" "$SANDBOX/live"
rsync -a --exclude node_modules "$WEBAPP/" "$SANDBOX/root/webapp/"
DEPLOY_OUT="$(cd "$SANDBOX/root/webapp/deploy" && BERRYDB_VERSION=9.9.9 \
    BERRYDB_DMG_SHA256="$(printf '0%.0s' {1..64})" BERRYDB_FREETDS_VERSION=9.9 DEPLOY_PATH="$SANDBOX/live" \
    SUDO_CMD=true NGINX_CONF_DST="$SANDBOX/nginx.conf" NGINX_CONF_LINK="$SANDBOX/nginx-link.conf" \
    bash ./deploy.sh 2>&1)"
DEPLOY_STATUS=$?
check "deploy.sh succeeds on a copy of webapp/" "0" "$DEPLOY_STATUS"
SLOT="$SANDBOX/live/current"

# deploy.sh rewrites the pages and version.json in webapp/, then copies
# nginx.conf into /etc/nginx, before it publishes a slot. A check that stops
# the deploy has to run before both, or the next nginx reload loads the
# configuration of a deploy that never happened. Off the deploy host the
# nginx copy is skipped, so the rewritten pages stand in for it.
REWRITTEN=""
if [ "$DEPLOY_STATUS" -ne 0 ]; then
    REWRITTEN="$(diff -rq -x node_modules "$WEBAPP" "$SANDBOX/root/webapp" 2>&1 || true)"
fi
check "a failed deploy.sh leaves webapp/ unchanged" "" "$REWRITTEN"

MISSING=""
if [ -f "$SLOT/index.html" ]; then
    while IFS=$'\t' read -r kind ref file; do
        { [ -z "$ref" ] || is_remote "$ref" || is_inline "$ref"; } && continue
        # A tag inside a script's template literal, e.g. <img src="${g.src}">,
        # names its file only at run time.
        case "$ref" in *'${'*) continue ;; esac
        target="${ref%%[?#]*}"
        case "$target" in
            /*) resolved="$SLOT$target" ;;
            *)  resolved="$(dirname "$file")/$target" ;;
        esac
        [ -f "$resolved" ] || MISSING="$MISSING${MISSING:+
}${file#"$SLOT"/}: $kind $ref"
    done < <(resource_refs $(page_paths "$SLOT") $(stylesheets "$SLOT"))
else
    MISSING="no deployed index.html"
    printf '%s\n' "$DEPLOY_OUT" | sed 's/^/       | /'
fi
check "every local asset a deployed page or stylesheet references exists" "" "$MISSING"

LEAKED=""
for f in deploy node_modules package.json package-lock.json tailwind.config.js; do
    [ -e "$SLOT/$f" ] && LEAKED="$LEAKED $f"
done
check "no build tooling is published" "" "$LEAKED"

# ── 7. No published image is unused ───────────────────────────────────────────
UNUSED=""
while IFS= read -r f; do
    grep -qF "/public/images/${f##*/}" $(page_paths "$WEBAPP") $(stylesheets "$WEBAPP") $(site_scripts "$WEBAPP") \
        || UNUSED="$UNUSED${UNUSED:+
}${f#"$WEBAPP"/}"
done < <(find "$WEBAPP/public/images" -type f ! -name '.DS_Store' 2>/dev/null | sort)
check "every image under public/images is used by the site" "" "$UNUSED"

# ── 8. The committed build output is reproducible ─────────────────────────────
if [ "$REBUILD" -eq 1 ]; then
    if [ ! -d "$WEBAPP/deploy/node_modules" ]; then
        check "node_modules installed for --rebuild (run npm ci in webapp/deploy)" "present" "missing"
    else
        rm -rf "$SANDBOX/rebuild"
        rsync -a "$WEBAPP/" "$SANDBOX/rebuild/"
        REBUILD_OUT="$(node "$SANDBOX/rebuild/deploy/build-assets.mjs" 2>&1)"
        check "build-assets.mjs succeeds" "0" "$?"
        DRIFT="$(diff -r -x node_modules "$WEBAPP" "$SANDBOX/rebuild" 2>&1 || true)"
        [ -n "$DRIFT" ] && DRIFT="$DRIFT
$REBUILD_OUT"
        check "rebuilding from package-lock.json reproduces the committed files" "" "$DRIFT"
    fi
fi

check "scan-asset-urls.pl read every page, stylesheet and site script" "" "$(cat "$SANDBOX/scan-failures" 2>/dev/null)"

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
