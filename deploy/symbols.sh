#!/bin/bash
# Keeps the debug symbols of a release, sourced by deploy/release.sh and
# deploy/app-store.sh. A crash report names a place in the app only as an
# offset and the UUID of the build. A dSYM turns that into a function, a file
# and a line, and it can be made only while the object files of that very
# build exist: a second build of the same commit has another UUID or none of
# these files.
#
# Neither function writes to the binary or to the bundle. The dSYM and its zip
# lie beside the bundle in dist/, which no step packages as a whole.

# make_symbols <binary> <dSYM> — collects the debug information of <binary>,
# as `swift build` left it, into <dSYM>. dsymutil only warns when it finds
# none, exits 0 and writes a dSYM with the right UUID (observed with a binary
# built without -g, and with one whose object file was gone), so the content
# is checked too.
make_symbols() {
  local binary="$1" dsym="$2" sections
  rm -rf "$dsym"
  mkdir -p "$(dirname "$dsym")" || return 1
  dsymutil "$binary" -o "$dsym" || { echo "✗ dsymutil failed for $binary" >&2; return 1; }
  sections="$(size -m "$dsym/Contents/Resources/DWARF/$(basename "$binary")")" || sections=""
  grep '__debug_info: [1-9]' <<<"$sections" >/dev/null \
    || { echo "✗ $binary has no debug information, so its crash reports could not be resolved" >&2; return 1; }
}

# keep_symbols <dSYM> <binary> — fails unless <dSYM> belongs to <binary>, the
# signed one in the bundle, and leaves it as <dSYM>.zip.
keep_symbols() {
  local dsym="$1" binary="$2" kept shipped
  kept="$(dwarfdump --uuid "$dsym" | awk '{print $2, $3}')" || kept=""
  shipped="$(dwarfdump --uuid "$binary" | awk '{print $2, $3}')" || shipped=""
  if [ -z "$shipped" ] || [ "$kept" != "$shipped" ]; then
    echo "✗ the debug symbols are of build '$kept', the app is build '$shipped'" >&2
    return 1
  fi
  rm -f "$dsym.zip"
  ditto -c -k --keepParent "$dsym" "$dsym.zip" || return 1
  rm -rf "$dsym"
  echo "✓ Debug symbols of $shipped: $dsym.zip"
}
