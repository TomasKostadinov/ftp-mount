#!/bin/zsh
set -euo pipefail

if (( $# > 2 )); then
  print -u2 'Usage: release-version.sh [git-ref] [YYYY.MM.DD]'
  exit 2
fi

release_date=${2:-$(date -u +%Y.%m.%d)}
date_pattern='^[0-9]{4}\.[0-9]{2}\.[0-9]{2}$'
if ! [[ "$release_date" =~ $date_pattern ]] ||
   [[ "$(date -u -j -f '%Y.%m.%d' "$release_date" +%Y.%m.%d 2>/dev/null)" != "$release_date" ]]; then
  print -u2 "Invalid release date: $release_date"
  exit 2
fi

short_commit=$(git rev-parse --verify --short=7 --end-of-options "${1:-HEAD}^{commit}")
print -r -- "$release_date-$short_commit"
