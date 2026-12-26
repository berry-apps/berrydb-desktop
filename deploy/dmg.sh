#!/bin/bash
# DMG helper sourced by deploy/release.sh. `hdiutil create` fails now and
# then on GitHub's macOS runners with "hdiutil: create failed - Resource
# busy" (error 49168): a release dry run hit it after the app had been
# notarized and stapled. The runner image maintainers trace it to macOS
# holding the disk briefly for security scanning, indexing or a delayed
# flush, and suggest retrying:
# https://github.com/actions/runner-images/issues/7522
# Only that error is retried; any other failure ends the release at once.
#
# DMG_ATTEMPTS (default 5) and DMG_RETRY_DELAY seconds (default 15) exist
# so deploy/test-dmg.sh can run in a second.

# create_dmg <staging folder> <dmg path> — builds a compressed DMG named
# BerryDB from the folder, retrying while hdiutil reports the disk busy.
create_dmg() {
  attempts="${DMG_ATTEMPTS:-5}"
  delay="${DMG_RETRY_DELAY:-15}"
  attempt=1
  while true; do
    rm -f "$2"
    if output="$(hdiutil create -volname "BerryDB" -srcfolder "$1" -ov -format UDZO "$2" 2>&1)"; then
      return 0
    fi
    echo "$output" >&2
    case "$output" in
      *"Resource busy"*) ;;
      *) return 1 ;;
    esac
    if [ "$attempt" -ge "$attempts" ]; then
      echo "✗ hdiutil reported the disk busy $attempt times" >&2
      return 1
    fi
    echo "▸ hdiutil reported the disk busy (attempt $attempt of $attempts), retrying in ${delay}s…"
    attempt=$((attempt + 1))
    sleep "$delay"
  done
}
