#!/bin/bash
# Gate A, the cutover (docs/voyager-migration.md §5 and §9). Run by boss on Voyager, where the Railway CLI
# is logged in and linked to the Runout project. Three owner invocations in all:
#
#   1. cutover.sh freeze     C0 checks, C1 freeze Railway's writers and confirm, then hand over for C2
#   2. fetch-backup.sh final ...   on the owner's own machine (C2 wait for the backup, C3 decrypt, copy)
#   3. cutover.sh finish     C3 check, C4 restore, C5 compare, C6 start, C7 Spotify, C8 Navidrome,
#                            C9 backups, and P (the public domain) if PUBLIC=1 in cutover.conf
#
# Also: `cutover.sh status` (read-only), `cutover.sh public` (step P alone, after finish), and
# `cutover.sh reset-db` (empties Voyager's copy before a new attempt; refused once any attempt reached C7).
#
# Stops at the first failed check, with the reason. Before C7 (Voyager has never polled) a stop
# restores Railway's switches as they were and stops Voyager's app: the pre-cutover state. From C7 on, a
# stop changes nothing and prints the rollback command (R2, rollback.sh). Each step is recorded in
# /srv/services/runout/cutover.state; running a command again skips what is done.
#
# Configuration, /srv/services/runout/cutover.conf (boss, 0600, no secrets):
#   SHA=<full SHA of the reviewed commit on main, also deployed on Railway>
#   NAVIDROME_USER=<UUID of the Runout account Navidrome scrobbles to, or empty to skip C8>
#   PUBLIC=0|1            step P: serve the public domain from Voyager through the tunnel (§2.5)
#   PUBLIC_HOST=runout.idlewinny.com
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

STATE=$PROD/cutover.state
CONF=$PROD/cutover.conf
[ -f "$CONF" ] || { echo "Missing $CONF (see the header of this script)." >&2; exit 1; }
# shellcheck source=/dev/null
. "$CONF"
: "${SHA:?set SHA in cutover.conf}"
NAVIDROME_USER=${NAVIDROME_USER:-}
PUBLIC=${PUBLIC:-0}
PUBLIC_HOST=${PUBLIC_HOST:-runout.idlewinny.com}
SWITCHES=(SPOTIFY_INGESTION_ENABLED LISTENBRAINZ_INGESTION_ENABLED METADATA_ENRICHMENT_ENABLED)

# --- stopping ---

restore_railway() {
  local args=() name value
  for name in "${SWITCHES[@]}"; do
    value=$(state_get "railway_$name")
    [ -n "$value" ] && args+=("$name=$value")
  done
  [ ${#args[@]} -gt 0 ] || { log "No recorded Railway switches: nothing to restore."; return 0; }
  log "Restoring Railway's switches: ${args[*]}"
  railway variable set --service runout "${args[@]}"
  rc stop app > /dev/null 2>&1 || true
  state_set restored_railway "$(now_utc)"
  # A new attempt starts from a new freeze and a new dump: this attempt's record is kept aside.
  mv "$STATE" "$STATE.aborted-$(date -u +%Y%m%dT%H%M%SZ)"
  log "Restored. Railway redeploys in about 2 minutes and resumes polling from Spotify's last 50 plays per account."
}

on_exit() {
  local status=$?
  trap - EXIT
  [ "$status" -eq 0 ] && { print_summary; return; }
  print_summary
  echo
  echo "STOPPED: ${STOP_REASON:-a command failed (exit $status)}"
  if [ -n "$(state_get started_C1)" ] && [ -z "$(state_get started_C7)" ]; then
    echo "Before C7: Voyager has never polled. Restoring the pre-cutover state automatically."
    restore_railway || echo "RESTORE FAILED: set Railway's switches back by hand: $(grep '^railway_' "$STATE" | tr '\n' ' ')"
    echo "Fix the cause, then start again with: $0 freeze"
  elif [ -n "$(state_get started_C7)" ]; then
    echo "After C7: nothing was rolled back automatically. Voyager keeps running."
    echo "To return production to Railway, carrying everything Voyager recorded: $HERE/rollback.sh"
    echo "To resume after fixing the cause: $0 finish"
  fi
  exit "$status"
}
trap on_exit EXIT

# --- checks shared by the commands ---

preflight() {
  require docker railway python3 curl sha256sum awk
  check_private "$PROD"
  check_private "$PROD/secrets"
  local f
  for f in compose.yaml instance.env runout.env archive_fingerprint.sql run-backup.sh secrets/db_password; do
    [ -f "$PROD/$f" ] || fail "missing $PROD/$f (§2)"
  done
  if [ -z "$(state_get started_C7)" ]; then
    [ -f "$PROD/secrets/spotify.env.pending" ] || fail "missing secrets/spotify.env.pending (§2.3)"
    [ ! -e "$PROD/spotify.env" ] || fail "$PROD/spotify.env exists before C7: Voyager could poll Spotify. Move it back to secrets/spotify.env.pending."
    grep -Eq '^(SPOTIFY|LISTENBRAINZ|NAVIDROME)_INGESTION_ENABLED=true|^LASTFM_HISTORY_STORAGE_ENABLED=true' "$PROD/runout.env" &&
      fail "runout.env turns an ingestion switch on before its step"
  fi
  grep -qx "RUNOUT_TAG=$SHA" "$PROD/instance.env" || fail "instance.env's RUNOUT_TAG is not $SHA"
  docker image inspect "runout:$SHA" > /dev/null 2>&1 || fail "image runout:$SHA is missing (§2.2)"
  [ "$(git -C "$PROD/src" rev-parse HEAD)" = "$SHA" ] || fail "$PROD/src is not at $SHA"
  rc config --quiet || fail "compose configuration invalid"
  id agent 2> /dev/null | grep -qw docker && fail "the agent user is in the docker group (§8)"
  pass "C0 local preconditions (files, modes, image $SHA, compose, no Spotify credentials yet)"
}

railway_preflight() {
  local deployed
  deployed=$(railway ssh --service runout -- printenv RAILWAY_GIT_COMMIT_SHA 2> /dev/null | tr -d '\r' | tail -n 1)
  [ "$deployed" = "$SHA" ] || fail "Railway runs ${deployed:-unknown}, not $SHA: the rollback tool must be deployed there too"
  railway ssh --service runout -- bin/rails -T archive 2> /dev/null | grep -q "archive:merge_since" || fail "Railway's app has no archive:merge_since"
  pass "C0 Railway runs $SHA, with the rollback tool"
}

# Every active Spotify source on Railway, counted (all users).
railway_sources() { railway_runner 'puts ListeningSource.spotify.where(state: "connected", paused_at: nil).count'; }

# --- freeze: C0, C1 ---

cmd_freeze() {
  preflight
  railway_preflight
  [ "$(state_get staging_result)" = "PASS" ] || [ "$(sed -n 's/^result=//p' "$STAGING/state" 2> /dev/null)" = "PASS" ] ||
    fail "staging (§3) has not passed: run staging.sh first"
  [ "$(sed -n 's/^result=//p' "$MIGRATION/rehearsal.result" 2> /dev/null)" = "PASS" ] || fail "the rehearsal (§4) has not passed: run rehearsal.sh first"
  pass "C0 staging and rehearsal passed"
  if done_step C1; then log "C1 already done at $(state_get done_C1)"; return; fi

  local name value active
  for name in "${SWITCHES[@]}"; do
    value=$(railway_var runout "$name")
    state_set "railway_$name" "${value:-false}"
  done
  value=$(railway_var runout RUNOUT_PASSKEYS_ENABLED)
  state_set railway_RUNOUT_PASSKEYS_ENABLED "${value:-false}" # read at P, never changed on Railway
  active=$(railway_sources)
  [[ "$active" =~ ^[0-9]+$ ]] || fail "could not count Railway's Spotify sources"
  state_set railway_active_spotify_sources "$active"
  log "Railway now: $(grep '^railway_' "$STATE" | tr '\n' ' ')"

  state_set started_C1 "$(now_utc)"
  railway variable set --service runout SPOTIFY_INGESTION_ENABLED=false LISTENBRAINZ_INGESTION_ENABLED=false METADATA_ENRICHMENT_ENABLED=false
  wait_for 900 20 "Railway's redeploy with the switches off" \
    sh -c '[ "$(railway ssh --service runout -- printenv SPOTIFY_INGESTION_ENABLED 2> /dev/null | tr -d "\r" | tail -n 1)" = false ]' ||
    fail "C1 Railway's new deployment did not come up with SPOTIFY_INGESTION_ENABLED=false within 15 minutes"
  local deployed_at last before after
  deployed_at=$(now_utc)
  before=$(railway_runner 'puts ListeningPoll.maximum(:started_at)&.utc&.iso8601(6).to_s')
  log "C1 quiet check: 10 minutes with no poll from any account"
  sleep 600
  after=$(railway_runner 'puts ListeningPoll.maximum(:started_at)&.utc&.iso8601(6).to_s')
  last=$(railway_runner "puts ListeningPoll.where(\"started_at > ?\", Time.iso8601(\"$deployed_at\")).count")
  [ "$before" = "$after" ] && [ "$last" = "0" ] || fail "C1 Railway still polls (newest poll $before then $after, $last since the redeploy)"
  state_set frozen_at "$(now_utc)"
  mark_done C1
  pass "C1 Railway frozen: no poll for 10 minutes, every account (newest poll $after)"
  cat << EOF

Railway is frozen. Don't use its web UI from now on (a write there would not be in the dump; C5 would catch it
and stop). Tell the other account holders the service is in maintenance until the cutover ends.

Next, C2 and C3 on your own machine (the backup private key stays there):
  deploy/voyager/fetch-backup.sh final --after $(state_get frozen_at) --voyager boss@<voyager>.<tailnet>.ts.net
It waits for the next backup branch (start the backup service's cron run from Railway's dashboard, or wait for
10:00 UTC), decrypts it, checks its hash and copies it here. Then, on Voyager:
  $0 finish
EOF
}

# --- finish: C3 to C9, then P ---

c3() {
  done_step C3 && return
  local dump=$MIGRATION/final.dump manifest=$MIGRATION/final.manifest expected stamp frozen
  [ -f "$dump" ] && [ -f "$manifest" ] || fail "C3 $dump or $manifest missing: run fetch-backup.sh final on your machine"
  expected=$(sed -n 's/^dump_sha256=//p' "$manifest")
  [ "$(sha256sum "$dump" | cut -d' ' -f1)" = "$expected" ] || fail "C3 the dump's SHA-256 doesn't match the manifest"
  stamp=$(sed -n 's/^created_at=//p' "$manifest")
  frozen=$(state_get frozen_at | tr -d ':-')
  [[ "$stamp" > "${frozen%Z}" ]] || fail "C3 the backup ($stamp) was made before the freeze ($frozen): take a newer one"
  mark_done C3
  pass "C3 final dump present, SHA-256 matches, made after the freeze ($stamp)"
}

c4() {
  done_step C4 && return
  rc up -d db
  wait_for 120 5 "the database" sh -c "docker compose -f $PROD/compose.yaml --env-file $PROD/instance.env exec -T db pg_isready -U runout -d runout > /dev/null" ||
    fail "C4 the database did not become ready"
  local tables
  tables=$(rc exec -T db psql -U runout -d runout -X -A -t -c "select count(*) from pg_tables where schemaname = 'public'")
  [ "$tables" = "0" ] || fail "C4 production's database already has $tables tables but this attempt hasn't restored it (an earlier attempt's copy?). Nothing was removed. If no attempt ever reached C7, it is a disposable copy: $0 reset-db"
  state_set started_C4 "$(now_utc)"
  rc exec -T db pg_restore -U runout -d runout --no-owner --no-privileges --exit-on-error < "$MIGRATION/final.dump" > /dev/null 2>&1 ||
    fail "C4 pg_restore failed. The database is partly restored: inspect it, then ask before removing anything"
  mark_done C4
  pass "C4 restored into production's database"
}

c5() {
  done_step C5 && return
  local rows manifest_rows
  railway ssh --service Postgres -- sh -c 'psql -X -A -t -q -d runout' < "$PROD/archive_fingerprint.sql" > "$MIGRATION/railway.fp" 2> /dev/null ||
    fail "C5 could not read Railway's fingerprint"
  rc exec -T db psql -U runout -d runout -X -A -t -q < "$PROD/archive_fingerprint.sql" > "$MIGRATION/voyager.fp" ||
    fail "C5 could not read Voyager's fingerprint"
  [ -s "$MIGRATION/railway.fp" ] || fail "C5 Railway's fingerprint is empty"
  if ! diff -q "$MIGRATION/railway.fp" "$MIGRATION/voyager.fp" > /dev/null; then
    diff "$MIGRATION/railway.fp" "$MIGRATION/voyager.fp" | sed 's/^/    /' | head -n 40
    fail "C5 the fingerprints differ (lines above: counts, times and hashes only)"
  fi
  rows=$(awk -F'|' '/^rows /{s+=$2} END{print s}' "$MIGRATION/voyager.fp")
  manifest_rows=$(sed -n 's/^rows=//p' "$MIGRATION/final.manifest")
  [ "$rows" = "$manifest_rows" ] || fail "C5 $rows rows restored, the manifest says $manifest_rows"
  rc exec -T db pg_amcheck -U runout -d runout --heapallindexed > /dev/null 2>&1 || fail "C5 pg_amcheck found a problem"
  mark_done C5
  pass "C5 Railway and Voyager identical, every table and every user ($(grep -c '^users|' "$MIGRATION/voyager.fp") users, $rows rows), amcheck clean"
}

c6() {
  done_step C6 && return
  rc up -d app
  wait_for 300 10 "the app" curl -fsS -o /dev/null http://127.0.0.1:3000/up || fail "C6 the app did not answer /up within 5 minutes"
  rc exec -T app bin/rails db:migrate:status 2> /dev/null | grep -Eq '^\s+down' && fail "C6 a migration is still down"
  rc exec -T app bin/rails deploy:verify_credentials > "$MIGRATION/credentials.json" 2>&1 || fail "C6 some credentials do not decrypt (see $MIGRATION/credentials.json: counts only)"
  local polls
  polls=$(voyager_runner "puts ListeningPoll.where(\"started_at > ?\", Time.iso8601(\"$(state_get frozen_at)\")).count")
  [ "$polls" = "0" ] || fail "C6 Voyager polled before C7"
  mark_done C6
  pass "C6 app up, migrations applied, credentials decrypt, no poll"
}

c7() {
  done_step C7 && return
  [ "$(railway_var runout SPOTIFY_INGESTION_ENABLED)" = "false" ] || fail "C7 Railway's SPOTIFY_INGESTION_ENABLED is not false"
  [ "$(railway ssh --service runout -- printenv SPOTIFY_INGESTION_ENABLED 2> /dev/null | tr -d '\r' | tail -n 1)" = "false" ] ||
    fail "C7 Railway's running container still has Spotify on"
  local started active
  active=$(voyager_runner 'puts ListeningSource.spotify.where(state: "connected", paused_at: nil).count')
  [ "$active" = "$(state_get railway_active_spotify_sources)" ] || fail "C7 Voyager has $active active Spotify sources, Railway had $(state_get railway_active_spotify_sources)"

  started=$(now_utc)
  state_set started_C7 "$started"
  [ -f "$PROD/spotify.env" ] || mv "$PROD/secrets/spotify.env.pending" "$PROD/spotify.env"
  rc up -d app
  log "C7 waiting for an ok poll from each of the $active active Spotify sources (up to 15 minutes)"
  local check="s = ListeningSource.spotify.where(state: \"connected\", paused_at: nil); t = Time.iso8601(\"$started\"); ok = s.count { |x| x.polls.where(\"started_at > ?\", t).order(:started_at).last&.outcome == \"ok\" }; puts \"#{ok}/#{s.count}\""
  wait_for 900 30 "an ok poll per source" sh -c "out=\$(docker compose -f $PROD/compose.yaml --env-file $PROD/instance.env exec -T app bin/rails runner '$check' 2> /dev/null | tail -n 1); echo \"    \$out\"; case \"\$out\" in */*) [ \"\${out%/*}\" = \"\${out#*/}\" ] ;; *) false ;; esac" ||
    fail "C7 not every active Spotify source had an ok poll within 15 minutes"
  local gaps dup_obs dup_plays
  gaps=$(voyager_runner "puts ListeningGap.where(\"detected_at > ?\", Time.iso8601(\"$started\")).group(:listening_source_id).count.to_json")
  [ "$gaps" = "{}" ] || fail "C7 new gaps by source: $gaps (more than 50 plays on that account since C1; recorded, not invented)"
  dup_obs=$(rc exec -T db psql -U runout -d runout -X -A -t -c "select count(*) from (select listening_source_id, source_event_id from listening_observations group by 1,2 having count(*)>1) x")
  dup_plays=$(rc exec -T db psql -U runout -d runout -X -A -t -c "select count(*) from (select user_id, played_at, seq from scrobbles group by 1,2,3 having count(*)>1) x")
  [ "$dup_obs" = "0" ] && [ "$dup_plays" = "0" ] || fail "C7 duplicates: $dup_obs observations, $dup_plays plays"
  mark_done C7
  pass "C7 Spotify polls on Voyager: every active source ok, no new gap, no duplicate"
}

c8() {
  done_step C8 && return
  if [ -z "$NAVIDROME_USER" ]; then
    log "C8 skipped: NAVIDROME_USER is empty in cutover.conf"
    return
  fi
  grep -q '^NAVIDROME_INGESTION_ENABLED=true' "$PROD/runout.env" ||
    sed -i 's/^NAVIDROME_INGESTION_ENABLED=false/NAVIDROME_INGESTION_ENABLED=true/' "$PROD/runout.env"
  rc up -d app
  wait_for 300 10 "the app" curl -fsS -o /dev/null http://127.0.0.1:3000/up || fail "C8 the app did not come back"
  if [ ! -s "$PROD/secrets/navidrome_token" ]; then
    rc exec -T app bin/rails "navidrome:token[$NAVIDROME_USER]" NAME=Voyager 2> /dev/null | tail -n 1 > "$PROD/secrets/navidrome_token"
    chmod 600 "$PROD/secrets/navidrome_token"
  fi
  [ "$(rc exec -T app bin/rails runner 'puts !!Navidrome::Token.source_for($stdin.read.strip)' < "$PROD/secrets/navidrome_token" 2> /dev/null | tail -n 1)" = "true" ] ||
    fail "C8 the stored Navidrome token is not valid"
  rcs down > /dev/null 2>&1 || true
  mark_done C8
  pass "C8 Navidrome ingestion on; token in secrets/navidrome_token (not shown); staging stopped"
  cat << EOF
  Now, in Navidrome: set ND_LISTENBRAINZ_BASEURL: "http://runout:3000/api/listenbrainz/1/" in its compose file and run
  docker compose up -d there; then in its UI, Personal, ListenBrainz, paste the token: cat $PROD/secrets/navidrome_token
  Buffered plays arrive within 4 minutes: docker compose ... exec app bin/rails "navidrome:status[$NAVIDROME_USER]".
EOF
}

c9() {
  done_step C9 && return
  [ -f "$PROD/backup.env" ] && [ -f "$PROD/secrets/backup.crt" ] && [ -f "$PROD/secrets/backup_deploy_key" ] || setup_backup
  local out
  out=$("$PROD/run-backup.sh" 2>&1 | tail -n 3) || { echo "$out" | sed 's/^/    /'; fail "C9 the first Voyager backup failed"; }
  echo "$out" | sed 's/^/    /'
  echo "$out" | grep -q "backup: OK" || fail "C9 the backup did not report OK"
  sudo cp "$PROD/src/deploy/voyager/runout-backup.service" "$PROD/src/deploy/voyager/runout-backup.timer" /etc/systemd/system/
  sudo systemctl daemon-reload && sudo systemctl enable --now runout-backup.timer > /dev/null
  systemctl is-enabled runout-backup.timer > /dev/null || fail "C9 the backup timer is not enabled"
  mark_done C9
  pass "C9 first Voyager backup pushed and restore-checked; daily timer enabled"
  log "Then pause Railway's backup cron in its dashboard (D4), once you've seen the branch arrive."
}

setup_backup() {
  [ -s "$PROD/secrets/backup_db_password" ] || openssl rand -hex 24 | tr -d '\n' > "$PROD/secrets/backup_db_password"
  if [ "$(rc exec -T db psql -U runout -d runout -X -A -t -c "select count(*) from pg_roles where rolname = 'runout_backup'")" = "0" ]; then
    rc exec -T db psql -U runout -d runout -X -q -v ON_ERROR_STOP=1 -v pw="$(cat "$PROD/secrets/backup_db_password")" > /dev/null << 'SQL'
CREATE ROLE runout_backup LOGIN PASSWORD :'pw' IN ROLE pg_read_all_data;
SQL
  fi
  railway variables --service backup --json | python3 -c '
import json, sys
v = json.load(sys.stdin)
open(sys.argv[1] + "/secrets/backup.crt", "w").write(v["BACKUP_PUBLIC_CERT"].strip() + "\n")
open(sys.argv[1] + "/secrets/backup_deploy_key", "w").write(v["BACKUP_DEPLOY_KEY"].strip() + "\n")
print("BACKUP_REPO=" + v["BACKUP_REPO"])
if v.get("BACKUP_CHECK_SQL"): print("BACKUP_CHECK_SQL=" + v["BACKUP_CHECK_SQL"])
' "$PROD" > "$PROD/backup.env"
  echo "BACKUP_DATABASE_URL=postgres://runout_backup:$(cat "$PROD/secrets/backup_db_password")@db:5432/runout" >> "$PROD/backup.env"
  chmod 600 "$PROD/backup.env" "$PROD"/secrets/*
}

# --- P: the public domain (§2.5), the owner's approval within Gate A ---

cmd_public() {
  done_step C7 || fail "P comes after C7"
  done_step P && { log "P already done at $(state_get done_P)"; return; }
  [ -f "$PROD/public-tunnel.yml" ] && [ -f "$PROD/cloudflared.yml" ] && [ -f "$PROD/secrets/cloudflared.json" ] ||
    fail "P needs public-tunnel.yml, cloudflared.yml and secrets/cloudflared.json in $PROD (§2.5)"
  rc config --quiet || fail "P compose configuration invalid"
  # The domain becomes canonical; the tailnet address stays as the owner's private second origin.
  # Passkeys (bound to the domain) come back as Railway had them; the Spotify callback is the domain's.
  local private
  private=$(sed -n 's/^APP_ORIGIN=//p' "$PROD/runout.env")
  if [ "$private" != "https://$PUBLIC_HOST" ]; then
    state_set private_origin "$private"
    sed -i -e "s|^APP_ORIGIN=.*|APP_ORIGIN=https://$PUBLIC_HOST|" -e '/^APP_ORIGINS=/d' "$PROD/runout.env"
    echo "APP_ORIGINS=$private" >> "$PROD/runout.env"
    sed -i "s|^RUNOUT_PASSKEYS_ENABLED=.*|RUNOUT_PASSKEYS_ENABLED=$(state_get railway_RUNOUT_PASSKEYS_ENABLED)|" "$PROD/runout.env"
    sed -i "s|^SPOTIFY_REDIRECT_URI=.*|SPOTIFY_REDIRECT_URI=https://$PUBLIC_HOST/api/auth/spotify/callback|" "$PROD/spotify.env"
  fi
  rc up -d app tunnel
  wait_for 300 10 "the app" curl -fsS -o /dev/null http://127.0.0.1:3000/up || fail "P the app did not come back"
  state_set started_P "$(now_utc)"
  cat << EOF
  Tunnel up. Now switch the DNS record (§2.5): in Cloudflare, runout.idlewinny.com → the tunnel (proxied).
  Waiting until https://$PUBLIC_HOST is served by Voyager (up to 30 minutes)...
EOF
  wait_for 1800 30 "the domain to reach Voyager" sh -c "curl -sS -o /dev/null -D - https://$PUBLIC_HOST/up | grep -qi '^cf-ray:'" ||
    fail "P $PUBLIC_HOST is not served through the tunnel after 30 minutes"
  [ "$(curl -s -o /dev/null -w '%{http_code}' "https://$PUBLIC_HOST/up")" = "200" ] || fail "P /up does not answer 200 publicly"
  [ "$(curl -s -o /dev/null -w '%{http_code}' "https://$PUBLIC_HOST/api/listenbrainz/1/validate-token")" = "404" ] ||
    fail "P the ListenBrainz API is reachable publicly"
  [ "$(curl -s -o /dev/null -w '%{http_code}' -H "Host: other.invalid" "https://$PUBLIC_HOST/")" != "200" ] || fail "P another hostname is served"
  # Railway after the dump: anything written there since C5 is listed (counts only), never lost silently.
  railway ssh --service Postgres -- sh -c 'psql -X -A -t -q -d runout' < "$PROD/archive_fingerprint.sql" > "$MIGRATION/railway-after.fp" 2> /dev/null || true
  if [ -s "$MIGRATION/railway-after.fp" ] && ! diff -q "$MIGRATION/railway.fp" "$MIGRATION/railway-after.fp" > /dev/null; then
    log "NOTE: Railway changed after the dump (counts and hashes below). Those rows are on Railway only:"
    diff "$MIGRATION/railway.fp" "$MIGRATION/railway-after.fp" | sed 's/^/    /' | head -n 20
  fi
  mark_done P
  pass "P $PUBLIC_HOST served by Voyager through the tunnel; ListenBrainz API not public; other hosts refused"
}

cmd_finish() {
  done_step C1 || fail "run '$0 freeze' first"
  preflight
  c3
  c4
  c5
  c6
  c7
  c8
  c9
  [ "$PUBLIC" = "1" ] && cmd_public
  log "Cutover complete. Observation (C10) starts now; Railway stays frozen as the fallback."
  log "Before anything is merged to main from now on, disconnect Railway's auto-deploy (§10, Gate C step 1)."
}

# Empties Voyager's production database before a new attempt. Only while Voyager has never polled: the
# database then holds nothing but a copy of a Railway dump. Asks first.
cmd_reset_db() {
  trap - EXIT
  if grep -qs '^started_C7=' "$STATE" "$STATE".aborted-*; then
    echo "Refused: an attempt reached C7, so this database may hold events recorded on Voyager." >&2
    exit 1
  fi
  [ -z "$(state_get started_C1)" ] || { echo "Refused: a cutover attempt is in progress ($STATE)." >&2; exit 1; }
  echo "This stops Voyager's production containers and deletes $PROD/postgres (a copy of Railway's dump; Voyager never polled)."
  read -r -p "Type 'delete the copy' to go on: " answer
  [ "$answer" = "delete the copy" ] || { echo "Nothing changed."; exit 1; }
  rc down
  sudo rm -rf "$PROD/postgres"
  echo "Done. Start again with: $0 freeze"
}

cmd_status() {
  trap - EXIT
  [ -f "$STATE" ] && cat "$STATE" || echo "No cutover state yet."
}

case "${1:-}" in
  freeze) cmd_freeze ;;
  finish) cmd_finish ;;
  public) cmd_public ;;
  status) cmd_status ;;
  reset-db) cmd_reset_db ;;
  *) trap - EXIT; echo "usage: $0 freeze|finish|public|status|reset-db" >&2; exit 2 ;;
esac
