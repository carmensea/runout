#!/bin/bash
# Runs one encrypted backup of Voyager's production database (docs/voyager-migration.md §6). Called
# by runout-backup.service as boss. Never prints a secret: the job logs step names and counts only.
set -euo pipefail
DIR=/srv/services/runout
BACKUP_PUBLIC_CERT=$(cat "$DIR/secrets/backup.crt")
BACKUP_DEPLOY_KEY=$(cat "$DIR/secrets/backup_deploy_key")
export BACKUP_PUBLIC_CERT BACKUP_DEPLOY_KEY
exec timeout --signal=TERM 1800 docker compose -f "$DIR/compose.yaml" --env-file "$DIR/instance.env" \
  --profile backup run --rm --no-deps -T backup < /dev/null
