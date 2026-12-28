#!/bin/zsh
set -euo pipefail
repo_dir="${0:A:h:h}"
cd "$repo_dir"
trap 'docker compose down --volumes --remove-orphans' EXIT
docker compose up --detach --build --wait
docker compose exec -T protocol-server sh -s < docker/protocol-server/stress-fixtures.sh
RUN_STRESS_TESTS=1 swift test --configuration release --filter "${1:-DockerStressTests}"
