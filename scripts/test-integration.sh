#!/bin/zsh
set -euo pipefail

repo_dir="${0:A:h:h}"
cd "$repo_dir"

cleanup() {
  docker compose down --volumes --remove-orphans
}
trap cleanup EXIT INT TERM

docker compose up --detach --build --wait
mkdir -p .context
docker compose cp protocol-server:/tmp/ftpmount_test_key .context/sftp-test-key
chmod 0600 .context/sftp-test-key
RUN_DOCKER_TESTS=1 SFTP_TEST_KEY_PATH="$repo_dir/.context/sftp-test-key" \
  swift test --filter DockerProtocolIntegrationTests
zsh scripts/test-sftp-sandbox.sh
scripts/test-mount.sh
