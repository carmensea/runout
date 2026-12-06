#!/bin/bash
# The rehearsal (docs/voyager-migration.md §4): restore a real backup into a throwaway instance with
# production's keys, no Spotify credentials and every switch off, and check it the way C4 to C6 will.
# Run by boss on Voyager after fetch-backup.sh rehearsal (on your machine) and §2.3. Ends with a pass/fail
# summary in /srv/services/runout/migration/rehearsal.result. It holds real data: delete it afterwards.
#
#   rehearsal.sh            restore, check, start; leaves it running for your sign-in on port 8444
#   rehearsal.sh cleanup    deletes the instance and the copied dump (KEEP_DUMP=1 keeps the dump for a rerun)
set -euo pipefail
[ -z "${RUNOUT_TARGET:-}" ] || { echo "$(basename "$0") takes no target profile: unset RUNOUT_TARGET" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"
# shellcheck source=/dev/null
. "$PROD/cutover.conf"
[ "$REHEARSAL" = /srv/services/runout-rehearsal ] || fail "unexpected rehearsal root"
: "${SHA:?set SHA in $PROD/cutover.conf}"
RESULT=$MIGRATION/rehearsal.result
instance_paths "$MIGRATION" "$RESULT" "$RESULT.tmp" "$MIGRATION"/{rehearsal.dump,rehearsal.manifest,rehearsal.fp} || exit 2

rehearsal_env_pinned() {
  local_path "$REHEARSAL" "$REHEARSAL/instance.env" &&
    [ "$(sed -n 's/^RUNOUT_PROJECT=//p' "$REHEARSAL/instance.env")" = runout-rehearsal ] &&
    [ "$(sed -n 's/^RUNOUT_DIR=//p' "$REHEARSAL/instance.env")" = "$REHEARSAL" ]
}

rehearsal_db_id() {
  rcr exec -T db psql -U runout -d runout -X -A -t -v ON_ERROR_STOP=1 -c 'select system_identifier::text from pg_control_system()'
}

rehearsal_db_owned() {
  local cid pin running recorded_cid
  cid=$(rcr ps -a -q --no-trunc db) || return 1
  [ -n "$cid" ] || return 0
  db_container_mount "$cid" runout-rehearsal "$REHEARSAL" &&
    local_path "$REHEARSAL" "$REHEARSAL/.db-identity" || return 1
  read -r pin recorded_cid < "$REHEARSAL/.db-identity" || return 1
  [[ "$pin" =~ ^[0-9]+$ && "$cid" = "$recorded_cid" ]] || return 1
  running=$(local_docker inspect --format '{{.State.Running}}' "$cid") || return 1
  [ "$running" = false ] || [ "$(rehearsal_db_id)" = "$pin" ]
}

if [ "${1:-}" = cleanup ]; then
  instance_paths "$REHEARSAL" "$REHEARSAL/instance.env" || fail "unsafe rehearsal paths"
  if [ -d "$REHEARSAL" ]; then
    rehearsal_env_pinned && rehearsal_db_owned || fail "rehearsal project, path or database identity is unverified"
    rcr down > /dev/null 2>&1 || fail "could not stop the rehearsal containers"
  fi
  local_path "$REHEARSAL" "$REHEARSAL" || fail "unsafe rehearsal cleanup path"
  sudo rm -rf -- "$REHEARSAL" && [ ! -e "$REHEARSAL" ] || fail "could not remove the rehearsal directory"
  # KEEP_DUMP=1 keeps the hash-checked dump and its manifest for a rerun (no new fetch from your machine).
  files=(rehearsal.fp)
  [ "${KEEP_DUMP:-}" = 1 ] || files+=(rehearsal.dump rehearsal.manifest)
  for f in "${files[@]}"; do rm -f "$MIGRATION/$f"; done
  for f in "${files[@]}"; do
    [ ! -e "$MIGRATION/$f" ] && [ ! -L "$MIGRATION/$f" ] || fail "rehearsal file $f remains"
  done
  sudo tailscale serve --https=8444 off > /dev/null 2>&1 || fail "could not turn off Tailscale Serve on 8444"
  serve=$(sudo tailscale serve status --json) || fail "could not verify Tailscale Serve cleanup"
  python3 -c 'import json, sys; c = json.load(sys.stdin) or {}; sys.exit("8444" in (c.get("TCP") or {}))' <<< "$serve" ||
    fail "Tailscale Serve still listens on 8444"
  if [ "${KEEP_DUMP:-}" = 1 ]; then echo "Rehearsal deleted; the dump and its manifest kept for a rerun (the result file stays: $RESULT)."
  else echo "Rehearsal deleted (the result file stays: $RESULT)."; fi
  exit 0
fi

on_exit() {
  local status=$?
  trap - EXIT
  print_summary
  # Bound to the release and the backup it proved: cutover's A0 accepts a PASS for this SHA only.
  { [ "$status" -eq 0 ] && echo "result=PASS" || echo "result=FAIL"; echo "sha=$SHA"
    echo "dump_sha256=$(sed -n 's/^dump_sha256=//p' "$MIGRATION/rehearsal.manifest" 2> /dev/null)"
    printf '%s\n' "${SUMMARY[@]}"; } > "$RESULT.tmp" && mv -f "$RESULT.tmp" "$RESULT"   # replaced whole, never half-written
  [ "$status" -eq 0 ] || echo "STOPPED: ${STOP_REASON:-a command failed (exit $status)}. Delete with '$0 cleanup', then run again."
  exit "$status"
}
trap on_exit EXIT

require docker curl sha256sum awk openssl
for f in rehearsal.dump rehearsal.manifest; do [ -f "$MIGRATION/$f" ] || fail "missing $MIGRATION/$f: run fetch-backup.sh rehearsal on your machine"; done
[ "$(sha256sum "$MIGRATION/rehearsal.dump" | cut -d' ' -f1)" = "$(sed -n 's/^dump_sha256=//p' "$MIGRATION/rehearsal.manifest")" ] || fail "the dump's SHA-256 doesn't match its manifest"
[ -f "$PROD/runout.env" ] || fail "production's runout.env (§2.3) is needed for its keys"
pass "dump present and matching its manifest"

# The instance: production's keys, a new database password, every switch off, never a spotify.env.
instance_paths "$REHEARSAL" "$REHEARSAL"/{postgres,secrets,runout.env,spotify.env,instance.env} \
  "$REHEARSAL/secrets/db_password" || fail "unsafe rehearsal paths"
if [ -e "$REHEARSAL/instance.env" ]; then
  rehearsal_env_pinned && rehearsal_db_owned || fail "rehearsal project, path or database identity is unverified"
fi
local_path "$REHEARSAL" "$REHEARSAL/.db-identity" && local_path "$REHEARSAL" "$REHEARSAL/compose.yaml" ||
  fail "unsafe rehearsal identity or Compose path"
mkdir -p "$REHEARSAL/secrets"
local_path "$PROD" "$PROD/compose.yaml" || fail "unsafe Compose source"
cp "$PROD/compose.yaml" "$REHEARSAL/compose.yaml"
chmod 700 "$REHEARSAL" "$REHEARSAL/secrets"
[ ! -e "$REHEARSAL/spotify.env" ] || fail "$REHEARSAL/spotify.env must never exist"
printf '%s\n' RUNOUT_PROJECT=runout-rehearsal "RUNOUT_DIR=$REHEARSAL" "RUNOUT_TAG=$SHA" RUNOUT_PORT=3002 RUNOUT_ALIAS=runout-rehearsal > "$REHEARSAL/instance.env"
[ -s "$REHEARSAL/secrets/db_password" ] || openssl rand -hex 32 | tr -d '\n' > "$REHEARSAL/secrets/db_password"
TAILNET=$(tailscale status --self --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
PW=$(cat "$REHEARSAL/secrets/db_password")
KEYS=(SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT)
for key in "${KEYS[@]}"; do
  [ "$(grep -c "^$key=" "$PROD/runout.env")" = 1 ] && grep -q "^$key=." "$PROD/runout.env" || fail "missing or duplicate $key"
done
grep -E "^($(IFS='|'; echo "${KEYS[*]}"))=." "$PROD/runout.env" > "$REHEARSAL/runout.env"
printf '%s\n' "DATABASE_URL=postgres://runout:$PW@db:5432/runout" "QUEUE_DATABASE_URL=postgres://runout:$PW@db:5432/runout_queue" \
  "APP_ORIGIN=https://$TAILNET:8444" SPOTIFY_INGESTION_ENABLED=false LISTENBRAINZ_INGESTION_ENABLED=false NAVIDROME_INGESTION_ENABLED=false \
  LASTFM_HISTORY_STORAGE_ENABLED=false LASTFM_SYNC_ENABLED=false LASTFM_SYNC_AUTOMATIC=false LASTFM_LOVED_IMPORT_ENABLED=false \
  METADATA_ENRICHMENT_ENABLED=false RUNOUT_PASSKEYS_ENABLED=false CATALOGUE_DECISIONS_ENABLED=false >> "$REHEARSAL/runout.env"
unset PW
chmod 600 "$REHEARSAL/runout.env" "$REHEARSAL/secrets/db_password"
rcr config --quiet || fail "compose configuration invalid"
pass "instance configured: production's keys, every switch off, no Spotify credentials"

rcr up -d db
rcr_db_ready() { rcr exec -T db pg_isready -U runout -d runout > /dev/null 2>&1; }
wait_for 120 5 "the database" rcr_db_ready || fail "the database did not start"
CID=$(rcr ps -q --no-trunc db)
db_container_mount "$CID" runout-rehearsal "$REHEARSAL" || fail "unexpected rehearsal database mount"
DB_ID=$(rehearsal_db_id)
[[ "$DB_ID" =~ ^[0-9]+$ ]] || fail "could not identify the rehearsal database"
if [ -e "$REHEARSAL/.db-identity" ]; then
  rehearsal_db_owned || fail "rehearsal database identity changed"
else
  (set -o noclobber; printf '%s %s\n' "$DB_ID" "$CID" > "$REHEARSAL/.db-identity")
fi
[ "$(rcr exec -T db psql -v ON_ERROR_STOP=1 -U runout -d runout -X -A -t -c "select count(*) from pg_tables where schemaname = 'public'")" = "0" ] ||
  fail "the rehearsal database isn't empty (an earlier run?)"
T0=$(date +%s)
rcr exec -T db pg_restore -U runout -d runout --no-owner --no-privileges --exit-on-error < "$MIGRATION/rehearsal.dump" > /dev/null 2>&1 || fail "pg_restore failed"
T1=$(date +%s)
pass "restored in $((T1 - T0)) s"

rcr exec -T db psql -v ON_ERROR_STOP=1 -U runout -d runout -X -A -t -q < "$PROD/archive_fingerprint.sql" > "$MIGRATION/rehearsal.fp" || fail "fingerprint failed"
ROWS=$(awk -F'|' '/^rows /{s+=$2} END{print s}' "$MIGRATION/rehearsal.fp")
[ "$ROWS" = "$(sed -n 's/^rows=//p' "$MIGRATION/rehearsal.manifest")" ] || fail "$ROWS rows restored, the manifest says otherwise"
# pg_amcheck needs the amcheck extension, which a restored backup doesn't have: without it pg_amcheck skips the
# database and exits 1 ("amcheck is not installed"; rehearsal 2026-12-06). Installed for the check, removed after
# unless the backup had it, as cutover.sh's C5 does. A real problem prints its last lines.
had_amcheck=$(rcr exec -T db psql -U runout -d runout -X -A -t -v ON_ERROR_STOP=1 -c "select count(*) from pg_extension where extname = 'amcheck'" | tr -d '\r') &&
  [[ "$had_amcheck" =~ ^[01]$ ]] || fail "could not read the restored database's extensions"
problems=$(rcr exec -T db pg_amcheck -U runout -d runout --install-missing --heapallindexed 2>&1) ||
  { printf '%s\n' "$problems" | tail -n 5; fail "pg_amcheck found a problem (lines above)"; }
if [ "$had_amcheck" = 0 ]; then
  rcr exec -T db psql -U runout -d runout -X -q -v ON_ERROR_STOP=1 -c 'drop extension if exists amcheck' > /dev/null ||
    fail "could not remove the amcheck extension it installed"
fi
pass "$ROWS rows as in the manifest; $(grep -c '^users|' "$MIGRATION/rehearsal.fp") users; per-user plays: $(grep -c '^user_plays|' "$MIGRATION/rehearsal.fp") lines; amcheck clean"

rcr up -d app
wait_for 300 10 "the app" curl -q --noproxy '*' -fsS -o /dev/null http://127.0.0.1:3002/up || fail "the app did not answer /up within 5 minutes"
T2=$(date +%s)
pass "app up $((T2 - T1)) s after the restore"
migrations_all_up rcr exec -T app bin/rails db:migrate:status || fail "migration status unreadable, or a migration is still down"
rcr exec -T app bin/rails deploy:verify_credentials > /dev/null 2>&1 || fail "credentials don't decrypt with production's keys"
pass "migrations applied; every stored credential decrypts (all users)"
log "Waiting 6 minutes to confirm nothing polls"
sleep 360
[ "$(rcr exec -T app bin/rails runner 'puts ListeningPoll.where("started_at > ?", 10.minutes.ago).count' 2> /dev/null | tail -n 1)" = "0" ] || fail "the rehearsal polled"
pass "no poll (no Spotify credentials, switches off)"

cat << EOF

Optional sign-in check: sudo tailscale serve --bg --https=8444 http://127.0.0.1:3002, then sign in with Last.fm
at https://$TAILNET:8444 (Overview, Time Machine, Search, Loved, Settings). Then delete it: $0 cleanup
EOF
