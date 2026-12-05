#!/bin/bash
# Run on the owner's own machine, where the backup private key lives (docs/voyager-migration.md §9). It
# never leaves this machine; the decrypted dump exists here only until it is copied, and is deleted on
# exit, whatever happens.
#
#   fetch-backup.sh rehearsal --voyager boss@<voyager>.<tailnet>.ts.net            newest backup → rehearsal.dump (§4)
#   fetch-backup.sh proof --voyager boss@<voyager>.<tailnet>.ts.net                newest backup → the proof run's proof.dump (§4b)
#   fetch-backup.sh final --after <ISO time> --voyager boss@<voyager>.<tailnet>.ts.net
#                                        waits (up to 90 min) for a backup made after the freeze → final.dump (C2, C3)
#   fetch-backup.sh check                newest backup: decrypt and check its hash, copy nothing (Gate B: backups verified)
#
# Options: --repo <git URL of the backups repository> (or BACKUP_REPO), --key <private key> (or
# BACKUP_KEY, default ./runout-backup.key). Stops at the first failed check.
set -euo pipefail
umask 077

MODE=${1:-}
shift || true
AFTER="" VOYAGER="" REPO=${BACKUP_REPO:-} KEY=${BACKUP_KEY:-./runout-backup.key}
while [ $# -gt 0 ]; do
  case "$1" in
    --after) AFTER=$2; shift 2 ;;
    --voyager) VOYAGER=$2; shift 2 ;;
    --repo) REPO=$2; shift 2 ;;
    --key) KEY=$2; shift 2 ;;
    *) echo "unknown option $1" >&2; exit 2 ;;
  esac
done
case "$MODE" in rehearsal|final|check|proof) ;; *) sed -n '2,15p' "$0" >&2; exit 2 ;; esac
[ -n "$REPO" ] || { echo "STOPPED: give --repo or BACKUP_REPO" >&2; exit 1; }
[ -r "$KEY" ] || { echo "STOPPED: private key $KEY not readable" >&2; exit 1; }
[ "$MODE" = check ] || [ -n "$VOYAGER" ] || { echo "STOPPED: give --voyager boss@<host>" >&2; exit 1; }
[ "$MODE" != final ] || [ -n "$AFTER" ] || { echo "STOPPED: final needs --after <the freeze time cutover.sh printed>" >&2; exit 1; }

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
log() { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
stop() { echo "STOPPED: $*" >&2; exit 1; }
sha() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }
newest() { git ls-remote --heads "$REPO" 'refs/heads/backup/*' | sed 's|.*refs/heads/||' | sort | tail -n 1; }

BRANCH=$(newest)
if [ "$MODE" = final ]; then
  want=$(printf '%s' "$AFTER" | tr -d ':-')
  waited=0
  until [ -n "$BRANCH" ] && [[ "${BRANCH#backup/}" > "${want%Z}" ]]; do
    [ "$waited" -ge 5400 ] && stop "no backup made after $AFTER within 90 minutes (start the backup cron run in Railway's dashboard)"
    log "waiting for a backup after $AFTER (newest: ${BRANCH:-none})"
    sleep 60
    waited=$((waited + 60))
    BRANCH=$(newest)
  done
fi
[ -n "$BRANCH" ] || stop "no backup branch in the repository"
log "using $BRANCH"

git clone -q --depth 1 --single-branch --branch "$BRANCH" "$REPO" "$WORK/bk" > /dev/null 2>&1 || stop "could not clone $BRANCH"
[ "$(sha "$WORK/bk/db.dump.cms")" = "$(sed -n 's/^encrypted_sha256=//p' "$WORK/bk/manifest.txt")" ] || stop "the ciphertext's hash doesn't match the manifest"
openssl cms -decrypt -binary -inform DER -inkey "$KEY" -in "$WORK/bk/db.dump.cms" -out "$WORK/db.dump" 2> /dev/null || stop "decryption failed"
DUMP_SHA=$(sha "$WORK/db.dump")
[ "$DUMP_SHA" = "$(sed -n 's/^dump_sha256=//p' "$WORK/bk/manifest.txt")" ] || stop "the decrypted dump's hash doesn't match the manifest"
log "PASS decrypted; SHA-256 matches the manifest ($(grep -E '^(created_at|rows|tables)=' "$WORK/bk/manifest.txt" | tr '\n' ' '))"

if [ "$MODE" = check ]; then
  log "RESULT: PASS $BRANCH decrypts and matches; nothing copied"
  exit 0
fi

DEST=/srv/services/runout/migration
if [ "$MODE" = proof ]; then
  DEST=/srv/services/runout-proof/migration
  ssh "$VOYAGER" "test -d $DEST && test -f /srv/services/runout-proof/prove.state" || stop "run prove.sh init on Voyager before copying the proof backup"
fi
scp -q "$WORK/bk/manifest.txt" "$VOYAGER:$DEST/$MODE.manifest" || stop "copy failed"
scp -q "$WORK/db.dump" "$VOYAGER:$DEST/$MODE.dump" || stop "copy failed"
# shellcheck disable=SC2029  # the path is meant to expand here
REMOTE_SHA=$(ssh "$VOYAGER" "sha256sum $DEST/$MODE.dump" | cut -d' ' -f1)
[ "$REMOTE_SHA" = "$DUMP_SHA" ] || stop "the copy on Voyager doesn't match"
log "RESULT: PASS $BRANCH copied to $DEST/$MODE.dump, hash checked on Voyager; local plaintext deleted"
