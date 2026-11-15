#!/usr/bin/env sh
# Print the body of one version's section of CHANGELOG.md.
# Usage: scripts/changelog_section.sh 0.0.1 [CHANGELOG.md]
set -eu
version="$1"
file="${2:-CHANGELOG.md}"
awk -v v="$version" '
  /^## \[/ { if (found) exit; if (index($0, "## [" v "]") == 1) { found = 1; next } }
  /^\[[^]]+\]: / { if (found) exit }
  found { print }
  END { if (!found) { print "no section for " v " in changelog" > "/dev/stderr"; exit 1 } }
' "$file" | sed -e '/./,$!d'
