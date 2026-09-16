#!/bin/zsh
set -euo pipefail

repo_dir="${0:A:h:h}"
cd "$repo_dir"

case "${1:-up}" in
  up)
    docker compose up --detach --build --wait
    echo "FTP:          ftp://ftpuser:ftppass@127.0.0.1:2121"
    echo "Explicit TLS: ftp://ftpuser:ftppass@127.0.0.1:2121 (disable certificate verification)"
    echo "Implicit TLS: ftps://ftpuser:ftppass@127.0.0.1:2990 (disable certificate verification)"
    echo "SFTP:         sftp://ftpuser:ftppass@127.0.0.1:2222/data"
    ;;
  down)
    docker compose down --volumes --remove-orphans
    ;;
  reset)
    docker compose down --volumes --remove-orphans
    docker compose up --detach --build --wait
    ;;
  logs)
    docker compose logs --follow
    ;;
  status)
    docker compose ps
    ;;
  *)
    echo "Usage: scripts/dev-server.sh [up|down|reset|logs|status]" >&2
    exit 2
    ;;
esac
