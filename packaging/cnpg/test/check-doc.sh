#!/usr/bin/env bash
# Copyright (c) 2026 dataStone Inc.
# SPDX-License-Identifier: MIT
#
# Check that each manifest doc/kubernetes.md shows is the file e2e.sh
# deploys. A code block that shows a file follows a line
# "<!-- packaging/cnpg/NAME.yaml -->"; its text, unindented, must equal the
# file without its header comment.
#
# Usage: packaging/cnpg/test/check-doc.sh

set -euo pipefail

repo=$(cd "$(dirname "$0")/../../.." && pwd)
doc="$repo/doc/kubernetes.md"
status=0
files=$(sed -n 's/^ *<!-- \(packaging\/[^ ]*\.yaml\) -->$/\1/p' "$doc")

[ -n "$files" ] || { echo "no manifest in $doc"; exit 1; }
for file in $files
do
  # The block after the marker, with the fence's indentation removed.
  if ! diff -u --label "$file" --label "$doc" \
    <(grep -v '^#' "$repo/$file") \
    <(awk -v marker="<!-- $file -->" '
        index($0, marker) { found = 1; next }
        found && /^ *```/ {
          if (inBlock) exit
          inBlock = 1; indent = match($0, /[^ ]/) - 1; next
        }
        inBlock { print substr($0, indent + 1) }' "$doc")
  then
    status=1
  fi
done
[ "$status" = 0 ] && echo "doc/kubernetes.md shows: $(echo $files)"
exit "$status"
