#!/bin/zsh
set -euo pipefail

repo_dir="${0:A:h:h}"
cd "$repo_dir"

scripts/build.sh
scripts/test-platform.sh
scripts/test-release-version.sh
scripts/test-unit.sh
scripts/test-integration.sh
scripts/test-stress.sh
