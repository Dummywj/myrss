#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "$0")/.."
umask 077
mkdir -p data/backups
backup="data/backups/myrss-$(date -u +%Y%m%dT%H%M%SZ).dump"
temporary=$(mktemp data/backups/.backup.XXXXXX)
trap 'rm -f -- "$temporary"' EXIT
docker compose exec -T db pg_dump -U myrss -d myrss -Fc > "$temporary"
mv -n -- "$temporary" "$backup"
printf '%s\n' "$backup"
