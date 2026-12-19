#!/usr/bin/env bash
# Tests that the website loads nothing from another origin and that every
# third-party file it serves is the one recorded in third-party-assets.tsv.
#
# The pages used to load Tailwind's in-browser compiler from cdn.tailwindcss.com,
# GSAP from cdn.jsdelivr.net and the fonts from fonts.googleapis.com, with no
# Subresource Integrity, so whoever controlled those hosts controlled the code
# and styles of db.berryhub.app, and every visit sent the visitor's address to
# them. Everything is now served from this repository; this test keeps it so.
#
# Checks, in order:
#   1. no page or stylesheet loads a script, style, font, image or frame from
#      another origin, and no page carries the in-browser Tailwind compiler;
#   2. every file listed in third-party-assets.tsv has its recorded sha256, and
#      every file under public/vendor/ and public/fonts/ is listed;
#   3. the compiled stylesheet's and every font file's name carries the start
#      of its own sha256, which is what makes nginx's 30-day "immutable" cache
#      safe for them;
#   4. package-lock.json resolves every package from registry.npmjs.org with a
#      sha512 integrity hash;
#   5. after the real deploy.sh runs against a copy of webapp/, every local file
#      a page or stylesheet references exists in the deployed slot, and none of
#      the build tooling was published. deploy.sh rewrites every "v<x.y.z>" in
#      the pages, so an asset path spelled that way would deploy as a 404.
#   With --rebuild (needs `npm ci` in webapp/deploy first):
#   6. rebuilding the stylesheet and the vendored scripts from package-lock.json
#      reproduces the committed files byte for byte, so the stylesheet cannot
#      fall behind a class added to a page.
#
# Usage:  webapp/deploy/test-third-party-assets.sh [--rebuild] [path/to/webapp]
set -uo pipefail

REBUILD=0
if [ "${1:-}" = "--rebuild" ]; then REBUILD=1; shift; fi
WEBAPP="${1:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
WEBAPP="$(cd "$WEBAPP" && pwd)"
PAGES="index.html docs.html privacy.html"
MANIFEST="$WEBAPP/deploy/third-party-assets.tsv"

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

# Prints one "kind<TAB>reference<TAB>file" line for every URL in the given HTML
# or CSS files that makes a browser fetch something. Links that only name a URL
# (<a href>, rel=canonical, og:image metadata, JSON-LD) are not fetches and are
# not printed. Tags are matched across line breaks.
resource_refs() {
    perl -0777 -ne '
        my $file = $ARGV;
        my $text = $_;
        my $css  = $file =~ /\.css$/;
        my @styles = $css ? ($text) : ();
        unless ($css) {
            while ($text =~ /<style\b[^>]*>(.*?)<\/style>/gsi) { push @styles, $1 }
            while ($text =~ /\sstyle\s*=\s*"([^"]*)"/gsi)      { push @styles, $1 }
            while ($text =~ /<script\b([^>]*)>/gsi) {
                my $attrs = $1;
                print "script\t$2\t$file\n" if $attrs =~ /\bsrc\s*=\s*(["\x27]?)([^"\x27\s>]+)\1/i;
            }
            while ($text =~ /<link\b([^>]*)>/gsi) {
                my $attrs = $1;
                my ($rel)  = $attrs =~ /\brel\s*=\s*["\x27]?([^"\x27>]+)/i;
                my ($href) = $attrs =~ /\bhref\s*=\s*["\x27]?([^"\x27\s>]+)/i;
                next unless defined $href;
                $rel = lc($rel // "");
                next if $rel =~ /^\s*(?:canonical|alternate|author|license|me)\s*$/;
                print "link:$rel\t$href\t$file\n";
            }
            while ($text =~ /<(img|iframe|source|video|audio|embed|track|input)\b([^>]*)>/gsi) {
                my ($tag, $attrs) = ($1, $2);
                print "$tag\t$2\t$file\n" if $attrs =~ /\b(?:src|poster)\s*=\s*(["\x27]?)([^"\x27\s>]+)\1/i;
                if ($attrs =~ /\bsrcset\s*=\s*"([^"]*)"/i) {
                    for my $c (split /,/, $1) { my ($u) = $c =~ /^\s*(\S+)/; print "$tag:srcset\t$u\t$file\n" if $u }
                }
            }
            while ($text =~ /<object\b[^>]*\bdata\s*=\s*["\x27]?([^"\x27\s>]+)/gsi) { print "object\t$1\t$file\n" }
        }
        for my $s (@styles) {
            while ($s =~ /\burl\(\s*(["\x27]?)([^"\x27)]+)\1\s*\)/gi) { print "css:url\t$2\t$file\n" }
            while ($s =~ /\@import\s+(?:url\()?\s*["\x27]?([^"\x27)\s;]+)/gi) { print "css:import\t$1\t$file\n" }
        }
    ' "$@"
}

is_remote() { case "$1" in http:*|https:*|//*) return 0 ;; *) return 1 ;; esac; }
is_inline() { case "$1" in data:*|\#*|about:*) return 0 ;; *) return 1 ;; esac; }

stylesheets() { find "$1/public/css" -type f -name '*.css' 2>/dev/null | sort; }

page_paths() { local p; for p in $PAGES; do printf '%s\n' "$1/$p"; done; }

echo "testing $WEBAPP"

# ── 1. Nothing loads from another origin ──────────────────────────────────────
REMOTE=""
while IFS=$'\t' read -r kind ref file; do
    [ -n "$ref" ] || continue
    is_remote "$ref" && REMOTE="$REMOTE${REMOTE:+
}${file#"$WEBAPP"/}: $kind $ref"
done < <(resource_refs $(page_paths "$WEBAPP") $(stylesheets "$WEBAPP"))
check "no page or stylesheet loads from another origin" "" "$REMOTE"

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
}$path: missing"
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
        printf '%s\n' "$LISTED" | grep -qxF "$rel" || UNLISTED="$UNLISTED${UNLISTED:+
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
    for p in $PAGES; do
        check "$p links the compiled stylesheet" "1" \
            "$(grep -cF "href=\"public/css/$(basename "$SHEET")\"" "$WEBAPP/$p" || true)"
    done
fi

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

# ── 5. After a real deploy, every local reference resolves ────────────────────
SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT
mkdir -p "$SANDBOX/root/deploy" "$SANDBOX/live"
rsync -a --exclude node_modules "$WEBAPP/" "$SANDBOX/root/webapp/"
DEPLOY_OUT="$(cd "$SANDBOX/root/webapp/deploy" && BERRYDB_VERSION=9.9.9 DEPLOY_PATH="$SANDBOX/live" \
    SUDO_CMD=true NGINX_CONF_DST="$SANDBOX/nginx.conf" NGINX_CONF_LINK="$SANDBOX/nginx-link.conf" \
    bash ./deploy.sh 2>&1)"
check "deploy.sh succeeds on a copy of webapp/" "0" "$?"
SLOT="$SANDBOX/live/current"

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

# ── 6. The committed build output is reproducible ─────────────────────────────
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

echo
if [ "$FAIL" -eq 0 ]; then echo "all $PASS passed"; else echo "$FAIL failed, $PASS passed"; exit 1; fi
