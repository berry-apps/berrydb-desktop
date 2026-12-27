#!/bin/sh
# Prints one SHA-256 over the names and the contents of every file in a
# directory. release.yml computes it in the job that signs and again in the
# job that publishes, so the second one works on exactly what the first one
# handed over.
#
# Usage: scripts/handover-digest.sh DIRECTORY
set -eu
cd "${1:?usage: handover-digest.sh DIRECTORY}"
find . -type f | LC_ALL=C sort | while IFS= read -r file; do shasum -a 256 "$file"; done | shasum -a 256 | cut -c1-64
