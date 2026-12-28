#!/bin/zsh
set -euo pipefail

repo_dir="${0:A:h:h}"
version_script="$repo_dir/scripts/release-version.sh"
scratch=$(mktemp -d)
trap 'rm -rf -- "$scratch"' EXIT

git -C "$scratch" init --quiet
git -C "$scratch" -c user.name='Release Test' -c user.email='test@example.invalid' \
  commit --quiet --allow-empty -m 'First release'
first=$(git -C "$scratch" rev-parse --short=7 HEAD)
git -C "$scratch" -c user.name='Release Test' -c user.email='test@example.invalid' \
  commit --quiet --allow-empty -m 'Second release'
second=$(git -C "$scratch" rev-parse --short=7 HEAD)
cd "$scratch"

[[ "$(zsh "$version_script" HEAD 2026.01.09)" == "2026.01.09-$second" ]]
[[ "$(zsh "$version_script" HEAD~1 2026.01.09)" == "2026.01.09-$first" ]]
[[ "$(zsh "$version_script" | cut -d- -f1)" == "$(date -u +%Y.%m.%d)" ]]
if zsh "$version_script" HEAD 2026.02.30 >/dev/null 2>&1 ||
   zsh "$version_script" unknown-ref 2026.01.09 >/dev/null 2>&1; then
  print -u2 'Expected invalid dates and missing commits to fail.'
  exit 1
fi

print 'Release version tests passed.'
