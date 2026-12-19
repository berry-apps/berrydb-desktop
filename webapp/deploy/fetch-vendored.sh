#!/usr/bin/env bash
# Downloads the vendored files that are not committed, from the npm registry.
#
# GSAP's licence is not open source: it grants use on websites, not
# redistribution, so its files are not in this repository (see
# THIRD-PARTY-NOTICES.md). third-party-assets.tsv records each one's path,
# sha256 and npm tarball, and package-lock.json records the tarball's sha512.
# For every recorded file under public/vendor/ that is missing, this script
# downloads the tarball named in its source column from registry.npmjs.org,
# checks the tarball against package-lock.json's sha512 before extracting
# anything, extracts that one file, and checks it against the recorded sha256
# before putting it in place. Nothing is put in place unless every missing
# file passed. A file already present is left alone; test-third-party-assets.sh
# checks its sha256.
#
# Needs only curl, tar, base64, od and Perl without modules, so the deploy
# runner needs no Node.js.
#
# Usage:  webapp/deploy/fetch-vendored.sh [path/to/webapp]
set -euo pipefail

DEPLOY_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WEBAPP="$(cd "${1:-$(dirname "$DEPLOY_DIR")}" && pwd)"
MANIFEST="$WEBAPP/deploy/third-party-assets.tsv"
LOCK="$WEBAPP/deploy/package-lock.json"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# Prints the sha512 integrity package-lock.json records for a tarball URL. npm
# writes "integrity" right after "resolved" in every package entry. Plain
# Perl with no modules, as on a host with only perl-base.
lock_integrity() {
    URL="$1" perl -0777 -ne '
        print $1 if /"resolved":\s*"\Q$ENV{URL}\E",\s*"integrity":\s*"(sha512-[A-Za-z0-9+\/]+=*)"/;
    ' "$LOCK"
}

# Hex digests, with whichever tool the host has (GNU coreutils or macOS).
digest_hex() { # bits file
    if command -v "sha$1sum" >/dev/null 2>&1; then "sha$1sum" "$2" | cut -d' ' -f1
    else shasum -a "$1" "$2" | cut -d' ' -f1; fi
}

# An npm "sha512-<base64>" integrity value as hex.
sri_hex() { printf '%s' "${1#sha512-}" | base64 -d | od -An -v -tx1 | tr -d ' \n'; }

STAGED=()
while IFS=$'\t' read -r path sha component version licence source verified; do
    case "$path" in public/vendor/*) ;; *) continue ;; esac
    [ -f "$WEBAPP/$path" ] && continue

    # The manifest is committed, but its values still become a URL, a tar
    # member name and a destination path, so each must have the expected form.
    if ! [[ "$path" =~ ^public/vendor/[A-Za-z0-9._/-]+$ ]] || [[ "$path" == *..* ]]; then
        echo "fetch-vendored: refusing path '$path'" >&2; exit 1
    fi
    if ! [[ "$source" =~ ^(https://registry\.npmjs\.org/[A-Za-z0-9@._/-]+\.tgz)\ \(package/([A-Za-z0-9._/-]+)\)$ ]] \
        || [[ "$source" == *..* ]]; then
        echo "fetch-vendored: $path: source is not an npm registry tarball: '$source'" >&2; exit 1
    fi
    url="${BASH_REMATCH[1]}"
    member="package/${BASH_REMATCH[2]}"
    [[ "$sha" =~ ^[0-9a-f]{64}$ ]] || { echo "fetch-vendored: $path: no sha256 recorded" >&2; exit 1; }

    integrity="$(lock_integrity "$url")"
    [[ "$integrity" == sha512-* ]] || {
        echo "fetch-vendored: $path: package-lock.json has no sha512 for a package resolved from $url" >&2; exit 1; }

    tarball="$WORK/$(printf '%s' "${url#https://registry.npmjs.org/}" | tr '/@' '__')"
    if [ ! -f "$tarball" ]; then
        curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
            --retry 3 --max-time 120 --output "$tarball.part" "$url"
        actual="$(digest_hex 512 "$tarball.part")"
        if [ "$actual" != "$(sri_hex "$integrity")" ]; then
            echo "fetch-vendored: $url: sha512 $actual, package-lock.json records $integrity" >&2; exit 1
        fi
        mv "$tarball.part" "$tarball"
    fi

    extract="$(mktemp -d "$WORK/extract.XXXXXX")"
    tar -xzf "$tarball" -C "$extract" "$member"
    if [ ! -f "$extract/$member" ] || [ -L "$extract/$member" ]; then
        echo "fetch-vendored: $url has no regular file $member" >&2; exit 1
    fi
    actual="$(digest_hex 256 "$extract/$member")"
    if [ "$actual" != "$sha" ]; then
        echo "fetch-vendored: $path: sha256 $actual, third-party-assets.tsv records $sha" >&2; exit 1
    fi
    STAGED+=("$extract/$member" "$path")
    echo "verified $path ($component $version, sha256 $sha)"
done < "$MANIFEST"

for ((i = 0; i < ${#STAGED[@]}; i += 2)); do
    mkdir -p "$(dirname "$WEBAPP/${STAGED[i + 1]}")"
    cp "${STAGED[i]}" "$WEBAPP/${STAGED[i + 1]}"
done
echo "fetch-vendored: $(( ${#STAGED[@]} / 2 )) file(s) fetched"
