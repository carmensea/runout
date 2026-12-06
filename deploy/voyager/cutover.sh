#!/bin/bash
# Gate A, the cutover (docs/voyager-migration.md §5 and §9). Run by boss on Voyager, where the Railway CLI
# is logged in and linked to the Runout project.
#
#   cutover.sh a0       A0: check Railway after it was updated to the reviewed commit (§5, A0)
#   cutover.sh freeze   C0 checks, C1 freeze Railway's writers and confirm, then hand over for C2
#   fetch-backup.sh final ...   on the owner's own machine (C2 wait for the backup, C3 decrypt, copy)
#   cutover.sh finish   C3 check, C4 restore, C5 compare, C6 start, C7 Spotify, C8 Navidrome, C9 backups,
#                       and P (the public domain) if PUBLIC=1 in cutover.conf
#   cutover.sh public   step P alone, after finish
#   cutover.sh status   read-only
#   cutover.sh reset-db       empties Voyager's copy before a new attempt (never once an attempt recorded events)
#   cutover.sh archive-state  sets a finished rollback's state aside, so a new cutover can start
#
# Stops at the first failed check, with the reason. Before C7 is complete, a stop returns to the
# pre-cutover state, but only if Voyager has recorded nothing since the freeze: Spotify credentials
# removed, Voyager's app stopped (both checked), then Railway's switches set back and read back. If
# Voyager did record something, or any restore step fails, nothing more is changed and the script says
# so and prints the rollback command (rollback.sh, R2). From C7 on, a stop changes nothing and prints
# it. Every step is recorded in /srv/services/runout/cutover.state (one script at a time: a lock), and
# running a command again skips what is done. Once a rollback has started, the forward commands refuse.
#
# Configuration, /srv/services/runout/cutover.conf (boss, 0600, no secrets):
#   SHA=<full SHA of the reviewed commit on main, also deployed on Railway at A0>
#   NAVIDROME_USER=<UUID of the Runout account Navidrome scrobbles to, or empty to skip C8>
#   PUBLIC=0|1            step P: serve the public domain from Voyager through the tunnel (§2.5)
#   PUBLIC_HOST=runout.idlewinny.com
#   SAAS_TARGET=customers.<second domain>   the CNAME target the owner sets at Namecheap at step P
#   SAAS_FALLBACK=origin.<second domain>    the SaaS fallback origin (must answer 404 itself)
#   RAILWAY_CNAME_TARGET=<Railway's CNAME target, recorded in §2.1>   for the rollback
#
# RUNOUT_TARGET=<profile> runs every command against a disposable environment instead (lib.sh,
# docs/voyager-migration.md §4b): the profile's Railway project and Voyager instance, never production's.
# Steps that can't be truly exercised there (real Spotify polling, Navidrome's production switch,
# Voyager's backups to the real repository, the public step and DNS) print SKIPPED with the reason.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

STATE=$STATE_FILE
CONF=$PROD/cutover.conf
if ! proof_mode; then
  local_path "$PROD" "$CONF" && [ -f "$CONF" ] || { echo "Missing $CONF (see the header of this script)." >&2; exit 1; }
  # shellcheck source=/dev/null
  . "$CONF"
fi
: "${SHA:?set SHA in cutover.conf}"
NAVIDROME_USER=${NAVIDROME_USER:-}
PUBLIC=${PUBLIC:-0}
SAAS_TARGET=${SAAS_TARGET:-}
SAAS_FALLBACK=${SAAS_FALLBACK:-}
RAILWAY_CNAME_TARGET=${RAILWAY_CNAME_TARGET:-}
if proof_mode; then
  PUBLIC_HOST=""
  [ "$PUBLIC" = 0 ] || { echo "REFUSED: PUBLIC must be 0 in proof mode" >&2; exit 2; }
else
  PUBLIC_HOST=${PUBLIC_HOST:-runout.idlewinny.com}
fi
SWITCHES=(SPOTIFY_INGESTION_ENABLED LISTENBRAINZ_INGESTION_ENABLED METADATA_ENRICHMENT_ENABLED)
APP=$RAILWAY_APP_SERVICE

# --- stopping and restoring (before C7 only) ---

# Each step checked on its own; returns 1 at the first that fails, saying which. Never says "restored"
# unless Railway's variables were read back with the recorded values.
restore_pre_c7() {
  local frozen recorded args=() name value
  frozen=$(state_get frozen_at)
  frozen=${frozen:-$(state_get started_C1)}

  if [ -f "$PROD/spotify.env" ]; then
    mv "$PROD/spotify.env" "$PROD/secrets/spotify.env.pending" || { echo "RESTORE STOPPED: could not move spotify.env back"; return 1; }
  fi
  stop_voyager || { echo "RESTORE STOPPED: Voyager's writers could not be fenced"; return 1; }

  if [ -n "$(state_get started_C4)" ]; then
    recorded=$(voyager_recorded_since "$frozen") || { echo "RESTORE STOPPED: can't read Voyager's database to confirm it recorded nothing"; return 1; }
    if [ "$recorded" != "0" ]; then
      echo "RESTORE STOPPED: Voyager recorded $recorded polls or submissions since the freeze. Use $HERE/rollback.sh (R2), which carries them."
      return 1
    fi
  fi

  for name in "${SWITCHES[@]}"; do
    value=$(state_get "railway_$name")
    [ -n "$value" ] && args+=("$name=$value")
  done
  if [ ${#args[@]} -eq 0 ]; then echo "Nothing to restore: Railway's switches were never changed."; return 0; fi
  rw_set "$APP" "${args[@]}" > /dev/null || { echo "RESTORE STOPPED: railway variable set failed"; return 1; }
  for name in "${SWITCHES[@]}"; do
    value=$(state_get "railway_$name")
    [ "$(railway_var "$APP" "$name")" = "$value" ] || { echo "RESTORE STOPPED: Railway's $name doesn't read back as $value"; return 1; }
  done
  state_set restored_railway "$(now_utc)" || return 1
  echo "Restored: Railway's switches read back as $(printf '%s ' "${args[@]}"); Voyager's app stopped, no Spotify credentials."
  echo "Railway redeploys in about 2 minutes and resumes polling from each account's last 50 Spotify plays."
  mv "$STATE" "$STATE.aborted-$(date -u +%Y%m%dT%H%M%SZ)" || echo "Note: could not set $STATE aside; do it by hand before a new attempt."
}

on_exit() {
  local status=$?
  trap - EXIT
  print_summary
  [ "$status" -eq 0 ] && return
  echo
  echo "STOPPED: ${STOP_REASON:-a command failed (exit $status)}"
  if done_step C7; then
    echo "After C7: nothing was rolled back automatically. Voyager keeps running."
    echo "To return production to Railway, carrying everything Voyager recorded: $HERE/rollback.sh"
    echo "To resume after fixing the cause: $0 finish"
  elif [ -n "$(state_get railway_fence_started)" ]; then
    echo "Railway fencing was started. Resume the failing step or use $HERE/rollback.sh to restore service."
  elif [ -n "$(state_get started_C1)" ] && [ -z "$(state_get rollback_started)" ]; then
    echo "Before C7: returning to the pre-cutover state, if Voyager has recorded nothing."
    if restore_pre_c7; then
      echo "Fix the cause, then start again with: $0 freeze"
    else
      echo "NOT RESTORED. Railway's recorded switches: $(grep '^railway_' "$STATE" | tr '\n' ' ')"
      echo "Nothing further was changed. Use $HERE/rollback.sh, or set them back by hand once Voyager is confirmed stopped."
    fi
  fi
  exit "$status"
}

forward_only() {
  [ -z "$(state_get rollback_started)" ] ||
    fail "a rollback started at $(state_get rollback_started). The forward commands refuse until '$0 archive-state' sets that attempt aside."
}

# --- checks shared by the commands ---

preflight() {
  require docker railway python3 curl sha256sum awk flock
  check_private "$PROD"
  check_private "$PROD/secrets"
  local f
  for f in compose.yaml instance.env runout.env archive_fingerprint.sql run-backup.sh secrets/db_password; do
    [ -f "$PROD/$f" ] || fail "missing $PROD/$f (§2)"
  done
  if proof_mode; then
    # A proof instance never gets Spotify credentials, at any step.
    [ ! -e "$PROD/spotify.env" ] || fail "$PROD/spotify.env exists: a proof instance never holds Spotify credentials"
    if grep -Eqs '^SPOTIFY_CLIENT_(ID|SECRET)=.' "$PROD/runout.env" "$PROD/secrets/spotify.env.pending"; then
      fail "Spotify client credentials are configured for the proof instance"
    fi
    grep -qx 'RUNOUT_PROOF=1' "$PROD/runout.env" || fail "the proof instance's runout.env lacks RUNOUT_PROOF=1"
  elif [ -z "$(state_get started_C7)" ]; then
    [ -f "$PROD/secrets/spotify.env.pending" ] || fail "missing secrets/spotify.env.pending (§2.3)"
    [ ! -e "$PROD/spotify.env" ] || fail "$PROD/spotify.env exists before C7: Voyager could poll Spotify. Move it back to secrets/spotify.env.pending."
  fi
  if [ -z "$(state_get started_C7)" ] && grep -Eq '^(SPOTIFY|LISTENBRAINZ|NAVIDROME)_INGESTION_ENABLED=true|^LASTFM_HISTORY_STORAGE_ENABLED=true' "$PROD/runout.env"; then
    fail "runout.env turns an ingestion switch on before its step"
  fi
  grep -qx "RUNOUT_TAG=$SHA" "$PROD/instance.env" || fail "instance.env's RUNOUT_TAG is not $SHA"
  local_docker image inspect "runout:$SHA" > /dev/null 2>&1 || fail "image runout:$SHA is missing (§2.2)"
  [ "$(git -C "$SRC" rev-parse HEAD)" = "$SHA" ] || fail "$SRC is not at $SHA"
  rc config --quiet || fail "compose configuration invalid"
  if id agent 2> /dev/null | grep -qw docker; then fail "the agent user is in the docker group (§8)"; fi
  pass "C0 local preconditions (files, modes, image $SHA, compose, no Spotify credentials yet)"
}

railway_on_sha() {
  local deployed
  deployed=$(railway_release_revision "$APP")
  [ "$deployed" = "$SHA" ] || fail "Railway runs ${deployed:-unknown}, not $SHA (A0)"
  rw_ssh "$APP" bin/rails -T archive 2> /dev/null | grep -q "archive:merge_since" || fail "Railway's app has no archive:merge_since"
}

# Railway's app answers /up: on the public domain, or (proof, no domain) inside its own container.
railway_up_ok() {
  if proof_mode; then
    railway_app_healthy
  else
    [ "$(curl -s -o /dev/null -w '%{http_code}' "https://$PUBLIC_HOST/up")" = "200" ]
  fi
}
railway_spotify_off() { [ "$(railway_printenv SPOTIFY_INGESTION_ENABLED)" = false ]; }

# "ok/total" for Railway's active Spotify sources polled ok since a time.
spotify_ok_check() {
  echo "s = ListeningSource.spotify.where(state: \"connected\", paused_at: nil); t = Time.iso8601(\"$1\"); ok = s.count { |x| x.polls.where(\"started_at > ?\", t).order(:started_at).last&.outcome == \"ok\" }; puts \"#{ok}/#{s.count}\""
}
all_ok() { case "$1" in */*) [ "${1%/*}" = "${1#*/}" ] ;; *) false ;; esac; }
railway_all_polled_ok() { local out; out=$(railway_runner "$(spotify_ok_check "$1")"); log "    $out"; all_ok "$out"; }
voyager_all_polled_ok() { local out; out=$(voyager_runner "$(spotify_ok_check "$1")"); log "    $out"; all_ok "$out"; }

# --- A0: Railway on the reviewed commit ---

# The rehearsal (§4) passed. A proof run alone may also go on with prove.sh's marker for a deferred phase r
# (PROVE_DEFER_R=1, §4b); production accepts only a real PASS.
rehearsal_passed() {
  local content result
  content=$(cat "$REHEARSAL_RESULT" 2> /dev/null) || return 1   # one read: result and sha from the same file
  result=$(sed -n 's/^result=//p' <<< "$content")
  if proof_mode; then
    [ "$result" = PASS ] || [ "$result" = PROOF_DEFERRED ]
  else
    # rehearsal.sh records the release it ran at: a rehearsal of another commit proves nothing about this one.
    [ "$result" = PASS ] && [ "$(sed -n 's/^sha=//p' <<< "$content")" = "$SHA" ]
  fi
}

cmd_a0() {
  forward_only
  done_step A0 && { log "A0 already done at $(state_get done_A0)"; return; }
  rehearsal_passed ||
    fail "A0 comes after the rehearsal (§4) has proven the migrations on a restored real copy"
  local branch since answer
  local stamp age
  if proof_mode; then
    branch=proof
    skip "A0 pre-update backup branch: the disposable project has no backup service and holds synthetic data only"
  else
    read -r -p "The backup branch taken just before Railway was updated, checked with fetch-backup.sh check: " branch
    [[ "$branch" =~ ^backup/([0-9]{4})([0-9]{2})([0-9]{2})T([0-9]{2})([0-9]{2})([0-9]{2})Z$ ]] || fail "A0 needs the pre-update backup's branch name"
    stamp="${BASH_REMATCH[1]}-${BASH_REMATCH[2]}-${BASH_REMATCH[3]}T${BASH_REMATCH[4]}:${BASH_REMATCH[5]}:${BASH_REMATCH[6]}Z"
    age=$(( $(date -u +%s) - $(date -u -d "$stamp" +%s) )) || fail "A0 can't read the branch's time"
    { [ "$age" -ge 0 ] && [ "$age" -le $((6 * 3600)) ]; } ||
      fail "A0 the backup $branch is not from the last 6 hours: take one immediately before updating Railway"
  fi
  state_set a0_backup "$branch"
  railway_on_sha
  migrations_all_up rw_ssh "$APP" bin/rails db:migrate:status || fail "A0 Railway's migration status is unreadable or a migration is down"
  railway_up_ok || fail "A0 Railway's /up is not 200${PUBLIC_HOST:+ on https://$PUBLIC_HOST}"
  since=$(state_get a0_started)
  [ -n "$since" ] || { since=$(now_utc); state_set a0_started "$since"; }
  local spotify polling
  spotify=$(railway_var "$APP" SPOTIFY_INGESTION_ENABLED)
  if proof_mode && [ "$spotify" != "false" ]; then
    fail "A0 the proof project's SPOTIFY_INGESTION_ENABLED is '${spotify:-unset}', not false"
  elif [ "$spotify" = "true" ]; then
    wait_for 900 30 "an ok Railway poll per active Spotify source" railway_all_polled_ok "$since" ||
      fail "A0 not every active Spotify source on Railway polled ok within 15 minutes of the update"
    polling="every active Spotify source polled ok"
  else
    polling="Railway's SPOTIFY_INGESTION_ENABLED is '${spotify:-unset}': no poll checked"
  fi
  if proof_mode; then
    skip "A0 auto-deploy disconnection: the proof service was deployed with railway up and has no repository connected"
    mark_done A0
    pass "A0 Railway (proof project) runs $SHA, migrations up, /up 200 in its container; $polling"
    return
  fi
  # The Railway CLI has no reviewed way to read a service's source connection, so this is the owner's
  # confirmation; freeze then checks Railway still runs exactly $SHA.
  echo "  Disconnect the auto-deploy now: Railway dashboard, service runout, Settings, Source: disconnect the"
  echo "  GitHub repository (the section then offers to connect one). Pushes to main then deploy nothing."
  read -r -p "  Type 'disconnected' once done: " answer
  [ "$answer" = "disconnected" ] || fail "A0 waits for the auto-deploy to be disconnected, so nothing else reaches the fallback"
  mark_done A0
  pass "A0 Railway runs $SHA, migrations up; $polling; backup $branch; auto-deploy disconnected (your confirmation)"
}

# --- freeze: C0, C1 ---

cmd_freeze() {
  forward_only
  preflight
  done_step A0 || fail "run '$0 a0' first (Railway on the reviewed commit)"
  railway_db_identity && voyager_db_identity || fail "C0 database identity does not match the target configuration"
  if [ -z "$(state_get railway_fence_started)" ]; then
    railway_on_sha
    local identity
    identity=$(railway_runner 'c = ApplicationRecord.connection; puts [c.current_database, c.select_value("select system_identifier::text from pg_control_system()"), ApplicationRecord.connection_pool.internal_metadata[:environment]].join("|")') ||
      fail "C0 could not read the Railway app database identity"
    [ "$identity" = "$RAILWAY_DATABASE|$RAILWAY_DB_SYSTEM_ID|production" ] ||
      fail "C0 Railway app uses a different database"
    pass "C0 Railway still runs $SHA, with the rollback tool"
  fi
  local_path "$STAGING" "$STAGING/state" || fail "C0 unsafe staging state"
  [ "$(sed -n 's/^result=//p' "$STAGING/state" 2> /dev/null)" = "PASS" ] || fail "staging (§3) has not passed: run staging.sh first"
  # Production needs staging's S6 proven with a real Navidrome play; a proof run accepts prove.sh's synthetic one.
  if ! proof_mode; then
    local s6_id s6_db s6_cid
    [ "$(sed -n 's/^s6=//p' "$STAGING/state")" = navidrome ] &&
      [ "$(sed -n 's/^s6_sha=//p' "$STAGING/state")" = "$SHA" ] ||
      fail "C0 staging needs a real Navidrome play at this release (§3 S5)"
    s6_id=$(sed -n 's/^s6_submission=//p' "$STAGING/state")
    s6_db=$(sed -n 's/^s6_db=//p' "$STAGING/state")
    [[ "$s6_id" =~ ^[1-9][0-9]*$ && "$s6_db" =~ ^[0-9]+$ ]] &&
      s6_cid=$(rcs ps -q --no-trunc db) && db_container_mount "$s6_cid" runout-staging "$STAGING" &&
      [ "$(rcs exec -T db psql -U runout -d runout -X -A -t -v ON_ERROR_STOP=1 -c "select system_identifier::text from pg_control_system() where exists (select 1 from listen_submissions where id = $s6_id and state = 'processed')")" = "$s6_db" ] ||
      fail "C0 staging's recorded submission was not found in the recorded database"
  fi
  rehearsal_passed || fail "the rehearsal (§4) has not passed"
  pass "C0 staging and rehearsal passed"
  if done_step C1; then
    railway_fence_intact || fail "C1 Railway writer fence was lost: reconcile and take a new final dump"
    log "C1 already done at $(state_get done_C1)"
    return
  fi

  local name value active
  if [ -z "$(state_get started_C1)" ]; then
    for name in "${SWITCHES[@]}" RUNOUT_PASSKEYS_ENABLED; do
      value=$(railway_var "$APP" "$name")
      state_set "railway_$name" "${value:-false}"
    done
    active=$(railway_runner 'puts ListeningSource.spotify.where(state: "connected", paused_at: nil).count')
    [[ "$active" =~ ^[0-9]+$ ]] || fail "could not count Railway's Spotify sources"
    state_set railway_active_spotify_sources "$active"
    log "Railway now: $(grep '^railway_' "$STATE" | tr '\n' ' ')"
    state_set started_C1 "$(now_utc)"
  fi
  if [ -z "$(state_get railway_fence_started)" ]; then
    rw_set "$APP" SPOTIFY_INGESTION_ENABLED=false LISTENBRAINZ_INGESTION_ENABLED=false METADATA_ENRICHMENT_ENABLED=false > /dev/null ||
      fail "C1 railway variable set failed"
    wait_for 900 20 "Railway's redeploy with the switches off" railway_spotify_off ||
      fail "C1 Railway's new deployment did not come up with SPOTIFY_INGESTION_ENABLED=false within 15 minutes"
    local deployed_at last before after
    deployed_at=$(now_utc)
    before=$(railway_runner 'puts ListeningPoll.maximum(:started_at)&.utc&.iso8601(6).to_s')
    log "C1 quiet check: $((QUIET_SECONDS / 60)) minutes with no poll from any account"
    sleep "$QUIET_SECONDS"
    after=$(railway_runner 'puts ListeningPoll.maximum(:started_at)&.utc&.iso8601(6).to_s')
    last=$(railway_runner "puts ListeningPoll.where(\"started_at > ?\", Time.iso8601(\"$deployed_at\")).count")
    { [ "$before" = "$after" ] && [ "$last" = "0" ]; } || fail "C1 Railway still polls (newest poll $before then $after, $last since the redeploy)"
  fi
  state_set railway_fence_started "$(now_utc)"
  local fence
  railway_fence && railway_db_identity && fence=$(railway_fence_digest) ||
    fail "C1 Railway writers are not confirmed stopped or Postgres is unavailable"
  state_set railway_fence_digest "$fence"
  state_set frozen_at "$(now_utc)"
  mark_done C1
  pass "C1 Railway frozen: no poll for $((QUIET_SECONDS / 60)) minutes, every account (newest poll ${after:-none})"
  if proof_mode; then
    log "Proof: prove.sh takes the final dump straight from the proof project's database over railway ssh, then runs '$0 finish'."
    return
  fi
  cat << EOF

Railway app and worker are stopped. Keep them stopped while the final backup runs and Voyager takes over.

Next, C2 and C3 on your own machine (the backup private key stays there):
  deploy/voyager/fetch-backup.sh final --after $(state_get frozen_at) --voyager boss@<voyager>.<tailnet>.ts.net
It waits for the next backup branch (start the backup service's cron run from Railway's dashboard, or wait for
10:00 UTC), decrypts it, checks its hash and copies it here. Then, on Voyager:
  $0 finish
EOF
}

# --- finish: C3 to C9, then P ---

c3() {
  local dump=$1 manifest=$MIGRATION/final.manifest stamp frozen
  { [ -f "$dump" ] && [ -f "$manifest" ]; } || fail "C3 $dump or $manifest missing: run fetch-backup.sh final on your machine"
  C3_SHA=$(sed -n 's/^dump_sha256=//p' "$manifest")
  [[ "$C3_SHA" =~ ^[0-9a-f]{64}$ ]] && [ "$(sha256sum "$dump" | cut -d' ' -f1)" = "$C3_SHA" ] || fail "C3 the dump's SHA-256 doesn't match the manifest"
  stamp=$(sed -n 's/^created_at=//p' "$manifest")
  frozen=$(state_get frozen_at | tr -d ':-')
  [[ "$stamp" =~ ^[0-9]{8}T[0-9]{6}Z$ && "$frozen" =~ ^[0-9]{8}T[0-9]{6}Z$ && "$stamp" > "$frozen" ]] || fail "C3 the backup ($stamp) was made before the freeze ($frozen): take a newer one"
  mark_done C3
  pass "C3 final dump present, SHA-256 matches, made after the freeze ($stamp)"
}

c4() {
  done_step C4 && return
  rc up -d db
  wait_for 120 5 "the database" db_ready ||
    fail "C4 the database did not become ready"
  local tables pending dump_fd C3_SHA
  voyager_db_identity && stop_voyager || fail "C4 requires the pinned cluster with no app or worker"
  tables=$(db_value "select count(*) from pg_tables where schemaname = 'public'") || fail "C4 can't read the database"
  exec {dump_fd}< "$MIGRATION/final.dump" || fail "C4 could not open final.dump"
  c3 "/proc/$$/fd/$dump_fd"
  pending="$VOYAGER_DB_SYSTEM_ID $C3_SHA $(state_get frozen_at)"
  if [ "$tables" = 0 ]; then
    restore_cluster_empty || fail "C4 requires an empty restore cluster"
    state_set started_C4 "$(now_utc)" && state_set restore_pending "$pending" || fail "C4 could not record the pending restore"
    rc exec -T db pg_restore --single-transaction -U runout -d runout --no-owner --no-privileges --exit-on-error <&"$dump_fd" > /dev/null 2>&1 ||
      fail "C4 pg_restore failed"
  else
    [ "$(state_get restore_pending)" = "$pending" ] || fail "C4 nonempty database has no matching pending restore"
    restore_provenance "$C3_SHA" || { restore_cluster_layout && c4_resume_fingerprint; } ||
      fail "C4 pending restore differs from the recorded restore and frozen source"
  fi
  exec {dump_fd}<&-
  voyager_archive_identity || fail "C4 restored database identity or Rails environment does not match"
  local logical system
  logical=$(restore_fingerprint) || fail "C4 could not fingerprint the restored database"
  system=$(db_value "select system_identifier::text from pg_control_system()") || fail "C4 could not identify the restored cluster"
  printf '%s\n' "$system $C3_SHA $logical" > "$PROD/.runout-restored.tmp" &&
    mv -T "$PROD/.runout-restored.tmp" "$PROD/.runout-restored" || fail "C4 could not record restore provenance"
  mark_done C4 && state_set restore_pending "" || fail "C4 could not finish recording the restore"
  pass "C4 restored into production's database"
}

c4_resume_fingerprint() {
  local source restored
  railway_fence_intact || return 1
  source=$(railway_psql < "$PROD/archive_fingerprint.sql") && [ -n "$source" ] || return 1
  restored=$(rc exec -T db psql -v ON_ERROR_STOP=1 -U runout -d runout -X -A -t -q < "$PROD/archive_fingerprint.sql") &&
    [ "$restored" = "$source" ]
}

c5() {
  done_step C5 && return
  local rows manifest_rows
  railway_psql < "$PROD/archive_fingerprint.sql" > "$MIGRATION/railway.fp" 2> /dev/null ||
    fail "C5 could not read Railway's fingerprint"
  rc exec -T db psql -v ON_ERROR_STOP=1 -U runout -d runout -X -A -t -q < "$PROD/archive_fingerprint.sql" > "$MIGRATION/voyager.fp" ||
    fail "C5 could not read Voyager's fingerprint"
  [ -s "$MIGRATION/railway.fp" ] || fail "C5 Railway's fingerprint is empty"
  if ! cmp -s "$MIGRATION/railway.fp" "$MIGRATION/voyager.fp"; then
    show_diff "$MIGRATION/railway.fp" "$MIGRATION/voyager.fp"
    fail "C5 the fingerprints differ (lines above: counts, times and hashes only)"
  fi
  rows=$(awk -F'|' '/^rows /{s+=$2} END{print s}' "$MIGRATION/voyager.fp")
  manifest_rows=$(sed -n 's/^rows=//p' "$MIGRATION/final.manifest")
  [ "$rows" = "$manifest_rows" ] || fail "C5 $rows rows restored, the manifest says $manifest_rows"
  # pg_amcheck needs the amcheck extension, which a restored archive doesn't have (it skips the database and exits 1
  # otherwise): installed for the check, then removed unless Railway's database has it too, so the restored schema
  # matches Railway's (decided by Railway, so a retry after an interrupted check removes it as well).
  local had_amcheck problems
  had_amcheck=$(printf '%s\n' "select count(*) from pg_extension where extname = 'amcheck'" | railway_psql | tr -d '\r') &&
    [[ "$had_amcheck" =~ ^[01]$ ]] || fail "C5 could not read Railway's extensions"
  problems=$(rc exec -T db pg_amcheck -U runout -d runout --install-missing --heapallindexed 2>&1) ||
    { printf '%s\n' "$problems" | tail -n 5; fail "C5 pg_amcheck found a problem (lines above)"; }
  if [ "$had_amcheck" = 0 ]; then
    rc exec -T db psql -U runout -d runout -X -q -v ON_ERROR_STOP=1 -c 'drop extension if exists amcheck' > /dev/null ||
      fail "C5 could not remove the amcheck extension it installed"
  fi
  mark_done C5
  pass "C5 Railway and Voyager identical, every table and every user ($(grep -c '^users|' "$MIGRATION/voyager.fp") users, $rows rows), amcheck clean"
}

c6() {
  done_step C6 && return
  if ! proof_mode; then
    voyager_app_database_identity || fail "C6 Rails primary or queue target does not match the pinned Voyager database"
  fi
  rc up -d app
  wait_for 300 10 "the app" app_up || fail "C6 the app did not answer /up within 5 minutes"
  migrations_all_up rc exec -T app bin/rails db:migrate:status || fail "C6 migration status unreadable, or a migration is down"
  rc exec -T app bin/rails deploy:verify_credentials > "$MIGRATION/credentials.json" 2>&1 || fail "C6 some credentials do not decrypt (see $MIGRATION/credentials.json: counts only)"
  local recorded
  recorded=$(voyager_recorded_since "$(state_get frozen_at)") || fail "C6 can't read Voyager's database"
  [ "$recorded" = "0" ] || fail "C6 Voyager recorded $recorded polls or submissions before C7"
  mark_done C6
  pass "C6 app up, migrations applied, credentials decrypt, nothing recorded"
}

c7() {
  done_step C7 && return
  [ "$(railway_var "$APP" SPOTIFY_INGESTION_ENABLED)" = "false" ] || fail "C7 Railway's SPOTIFY_INGESTION_ENABLED is not false"
  railway_fence_intact || fail "C7 Railway writers are not fenced"
  local started active
  active=$(voyager_runner 'puts ListeningSource.spotify.where(state: "connected", paused_at: nil).count')
  [ "$active" = "$(state_get railway_active_spotify_sources)" ] || fail "C7 Voyager has $active active Spotify sources, Railway had $(state_get railway_active_spotify_sources)"

  # The first start is kept: a retry measures polls and gaps from it, not from the retry.
  started=$(state_get started_C7)
  [ -n "$started" ] || { started=$(now_utc); state_set started_C7 "$started"; }
  if proof_mode; then
    # No Spotify call ever happens in proof mode: a token refresh could rotate a refresh token production
    # still uses. What can be proven without one: every stored token decrypts (C6), and each account's
    # active sources are all here, counted per anonymous user index.
    local per_user
    per_user=$(voyager_runner 'ids = User.order(:created_at, :id).pluck(:id).each_with_index.to_h; puts ListeningSource.spotify.where(state: "connected", paused_at: nil).group(:user_id).count.to_h { |u, n| [ ids[u], n ] }.sort.to_h.to_json')
    [[ "$per_user" =~ ^\{ ]] || fail "C7 could not count active Spotify sources per user"
    python3 -c 'import json,sys; s=json.load(open(sys.argv[1])); assert s["listening_sources"]["failed"] == 0 and s["listening_sources"]["stored"] == s["listening_sources"]["decrypted"]' \
      <(tail -n 1 "$MIGRATION/credentials.json") 2> /dev/null || fail "C7 C6's credential check doesn't show every Spotify token decrypting"
    state_set c7_mode proof
    mark_done C7
    skip "C7 real Spotify polling: never in proof mode (a refresh could rotate tokens production uses); it runs for real only at the cutover, with its automatic stop"
    pass "C7 proof checks: Railway's switch off and writers fenced; $active active Spotify sources on both sides; every stored token decrypts; active sources per user index $per_user"
    return
  fi
  # Rechecked here, not only at C6: a resumed cutover must not hand Spotify's credentials to an app pointed
  # anywhere but the pinned database.
  voyager_app_database_identity || fail "C7 Rails primary or queue target does not match the pinned Voyager database"
  [ -f "$PROD/spotify.env" ] || mv "$PROD/secrets/spotify.env.pending" "$PROD/spotify.env"
  rc up -d app || fail "C7 Voyager's app did not restart with Spotify's credentials"
  wait_for 300 10 "the app" app_up || fail "C7 the app did not answer /up"
  log "C7 waiting for an ok poll from each of the $active active Spotify sources (up to 15 minutes)"
  wait_for 900 30 "an ok poll per source" voyager_all_polled_ok "$started" || fail "C7 not every active Spotify source had an ok poll within 15 minutes"
  local gaps dup_obs dup_plays
  gaps=$(voyager_runner "puts ListeningGap.where(\"detected_at > ?\", Time.iso8601(\"$started\")).group(:listening_source_id).count.to_json")
  [ "$gaps" = "{}" ] || fail "C7 new gaps by source: $gaps (more than 50 plays on that account since C1; recorded, not invented)"
  dup_obs=$(db_value "select count(*) from (select listening_source_id, source_event_id from listening_observations group by 1,2 having count(*)>1) x") || fail "C7 can't read the database"
  dup_plays=$(db_value "select count(*) from (select user_id, played_at, seq from scrobbles group by 1,2,3 having count(*)>1) x") || fail "C7 can't read the database"
  { [ "$dup_obs" = "0" ] && [ "$dup_plays" = "0" ]; } || fail "C7 duplicates: $dup_obs observations, $dup_plays plays"
  mark_done C7
  pass "C7 Spotify polls on Voyager: every active source ok, no new gap, no duplicate"
}

c8() {
  done_step C8 && return
  if proof_mode; then
    skip "C8 Navidrome's production switch: Navidrome's own configuration and production's token are production-only (prove.sh exercises the API on the proof instance with its own tokens)"
    return
  fi
  if [ -z "$NAVIDROME_USER" ]; then
    log "C8 skipped: NAVIDROME_USER is empty in cutover.conf"
    return
  fi
  voyager_app_database_identity || fail "C8 Rails primary or queue target does not match the pinned Voyager database"
  grep -q '^NAVIDROME_INGESTION_ENABLED=true' "$PROD/runout.env" ||
    sed -i 's/^NAVIDROME_INGESTION_ENABLED=false/NAVIDROME_INGESTION_ENABLED=true/' "$PROD/runout.env"
  rc up -d app
  wait_for 300 10 "the app" app_up || fail "C8 the app did not come back"
  if [ ! -s "$PROD/secrets/navidrome_token" ]; then
    rc exec -T app bin/rails "navidrome:token[$NAVIDROME_USER]" NAME=Voyager 2> /dev/null | tail -n 1 > "$PROD/secrets/navidrome_token"
    chmod 600 "$PROD/secrets/navidrome_token"
  fi
  [ "$(rc exec -T app bin/rails runner 'puts !!Navidrome::Token.source_for($stdin.read.strip)' < "$PROD/secrets/navidrome_token" 2> /dev/null | tail -n 1)" = "true" ] ||
    fail "C8 the stored Navidrome token is not valid"
  rcs stop > /dev/null 2>&1 || fail "C8 could not stop staging"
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
  if proof_mode; then
    skip "C9 Voyager's backups: they push to the real backups repository and install a system timer"
    return
  fi
  { [ -f "$PROD/backup.env" ] && [ -f "$PROD/secrets/backup.crt" ] && [ -f "$PROD/secrets/backup_deploy_key" ]; } || setup_backup
  local out branch
  out=$(env -i PATH="$PATH" HOME="$HOME" "$PROD/run-backup.sh" < /dev/null 2>&1 | tail -n 3) || { echo "$out" | sed 's/^/    /'; fail "C9 the first Voyager backup failed"; }
  echo "$out" | sed 's/^/    /'
  grep -q "backup: OK" <<< "$out" || fail "C9 the backup did not report OK"
  branch=$(grep -oE 'backup/[0-9]{8}T[0-9]{6}Z' <<< "$out" | head -n 1 || true)
  [ -n "$branch" ] || fail "C9 the backup's branch can't be read from its output, so step P couldn't check it was verified"
  state_set c9_branch "$branch"
  sudo cp "$SRC/deploy/voyager/runout-backup.service" "$SRC/deploy/voyager/runout-backup.timer" /etc/systemd/system/ || fail "C9 could not install the timer"
  { sudo systemctl daemon-reload && sudo systemctl enable --now runout-backup.timer > /dev/null; } || fail "C9 could not enable the timer"
  systemctl is-enabled runout-backup.timer > /dev/null || fail "C9 the backup timer is not enabled"
  mark_done C9
  pass "C9 first Voyager backup $branch pushed and restore-checked; daily timer enabled"
  log "Check it on your machine now: fetch-backup.sh check (step P asks for its result). Then pause Railway's backup cron (D4)."
}

setup_backup() {
  [ -s "$PROD/secrets/backup_db_password" ] || openssl rand -hex 24 | tr -d '\n' > "$PROD/secrets/backup_db_password"
  local roles
  roles=$(db_value "select count(*) from pg_roles where rolname = 'runout_backup'") || fail "C9 can't read the database"
  if [ "$roles" = "0" ]; then
    # The password reaches psql on stdin (\set), never on a command line that `ps` would show.
    { printf '\\set pw %s\n' "$(cat "$PROD/secrets/backup_db_password")"
      echo "CREATE ROLE runout_backup LOGIN PASSWORD :'pw' IN ROLE pg_read_all_data;"
    } | rc exec -T db psql -v ON_ERROR_STOP=1 -U runout -d runout -X -q -v ON_ERROR_STOP=1 > /dev/null || fail "C9 could not create the backup role"
  fi
  rw_vars_json "$RAILWAY_BACKUP_SERVICE" | python3 -c '
import json, sys
v = json.load(sys.stdin)
open(sys.argv[1] + "/secrets/backup.crt", "w").write(v["BACKUP_PUBLIC_CERT"].strip() + "\n")
open(sys.argv[1] + "/secrets/backup_deploy_key", "w").write(v["BACKUP_DEPLOY_KEY"].strip() + "\n")
print("BACKUP_REPO=" + v["BACKUP_REPO"])
if v.get("BACKUP_CHECK_SQL"): print("BACKUP_CHECK_SQL=" + v["BACKUP_CHECK_SQL"])
' "$PROD" > "$PROD/backup.env" || fail "C9 could not copy the backup settings from Railway"
  echo "BACKUP_DATABASE_URL=postgres://runout_backup:$(cat "$PROD/secrets/backup_db_password")@db:5432/runout" >> "$PROD/backup.env"
  chmod 600 "$PROD/backup.env" "$PROD"/secrets/*
}

# --- P: the public domain (§2.5), the owner's approval within Gate A ---

public_tag_is() { curl -sS -o /dev/null -D - "https://$PUBLIC_HOST/up" | grep -qi "^x-runout-instance: $1"; }

# Which ingress rule cloudflared applies to a URL, from the reviewed config (no network needed).
ingress_rule() { rc run --rm --no-deps tunnel tunnel --config /etc/cloudflared/config.yml ingress rule "$1" 2>&1; }

cmd_public() {
  forward_only
  if proof_mode; then
    skip "P the public step and its DNS change: proof mode has no public hostname (the SaaS route is checked by saas-check.sh, §4b)"
    return
  fi
  done_step C9 || fail "P comes after C9 (Voyager's backups)"
  done_step P && { log "P already done at $(state_get done_P)"; return; }
  { [ -n "$SAAS_TARGET" ] && [ -n "$SAAS_FALLBACK" ] && [ -n "$RAILWAY_CNAME_TARGET" ]; } ||
    fail "P needs SAAS_TARGET, SAAS_FALLBACK and RAILWAY_CNAME_TARGET in cutover.conf (docs/idlewinny-dns.md)"
  local branch answer private tag f probe
  [ -n "$(state_get c9_branch)" ] || fail "P C9 recorded no backup branch"
  read -r -p "The Voyager backup branch fetch-backup.sh check reported as PASS (C9 pushed $(state_get c9_branch)): " branch
  [ "$branch" = "$(state_get c9_branch)" ] || fail "P needs C9's backup ($(state_get c9_branch)) verified on your machine first"
  { [ -f "$PROD/public-tunnel.yml" ] && [ -f "$PROD/cloudflared.yml" ] && [ -f "$PROD/secrets/cloudflared.json" ]; } ||
    fail "P needs public-tunnel.yml, cloudflared.yml and secrets/cloudflared.json in $PROD (§2.5)"
  for f in public-tunnel.yml cloudflared.yml secrets/cloudflared.json; do
    [ "$(stat -c '%U %a' "$PROD/$f")" = "$(id -un) 600" ] || fail "P $PROD/$f must be $(id -un)'s, mode 600"
  done
  rc config --quiet || fail "P compose configuration invalid"
  rc run --rm --no-deps tunnel tunnel --config /etc/cloudflared/config.yml ingress validate > /dev/null 2>&1 || fail "P cloudflared rejects the ingress rules"
  for probe in "${LB_PROBES[@]}"; do
    ingress_rule "https://$PUBLIC_HOST${probe#* }" | grep -q "http_status:404" || fail "P the tunnel would forward ${probe#* }"
  done
  ingress_rule "https://other.invalid/" | grep -q "http_status:404" || fail "P the tunnel would forward another hostname"
  ingress_rule "https://$PUBLIC_HOST/overview" | grep -q "runout-public:3000" || fail "P the tunnel would not forward the app"
  pass "P ingress: the app only, ListenBrainz API and other hostnames 404"

  # The domain becomes canonical; the tailnet address stays as the owner's private second origin.
  # Passkeys (bound to the domain) come back as Railway had them; the Spotify callback is the domain's.
  private=$(sed -n 's/^APP_ORIGIN=//p' "$PROD/runout.env")
  if [ "$private" != "https://$PUBLIC_HOST" ]; then
    state_set private_origin "$private"
    sed -i -e "s|^APP_ORIGIN=.*|APP_ORIGIN=https://$PUBLIC_HOST|" -e '/^APP_ORIGINS=/d' "$PROD/runout.env"
    echo "APP_ORIGINS=$private" >> "$PROD/runout.env"
    sed -i "s|^RUNOUT_PASSKEYS_ENABLED=.*|RUNOUT_PASSKEYS_ENABLED=$(state_get railway_RUNOUT_PASSKEYS_ENABLED)|" "$PROD/runout.env"
    sed -i "s|^SPOTIFY_REDIRECT_URI=.*|SPOTIFY_REDIRECT_URI=https://$PUBLIC_HOST/api/auth/spotify/callback|" "$PROD/spotify.env"
  fi
  # A fresh tag per run that only Voyager's app sends back (X-Runout-Instance): proof an answer came from
  # Voyager, not Railway. Not a secret.
  tag=$(openssl rand -hex 16)
  sed -i '/^RUNOUT_INSTANCE_TAG=/d' "$PROD/runout.env"
  echo "RUNOUT_INSTANCE_TAG=$tag" >> "$PROD/runout.env"
  rc up -d --force-recreate app || fail "P could not restart the app"
  rc up -d tunnel || fail "P could not start the tunnel"
  wait_for 300 10 "the app" app_up || fail "P the app did not come back"
  curl -q --noproxy '*' -sS -o /dev/null -D - "http://127.0.0.1:$APP_PORT/up" | grep -qi "^x-runout-instance: $tag" || fail "P the app doesn't send this run's tag"
  state_set started_P "$(now_utc)"
  # Recorded before asking: from here a rollback always checks the domain is back on Railway.
  state_set dns_switch_pending "$(now_utc)"
  # Before anyone changes DNS: the whole route, forced to Cloudflare's edge with --resolve (users still reach Railway).
  "$HERE/saas-check.sh" resolve "$PUBLIC_HOST" "$SAAS_TARGET" "$SAAS_FALLBACK" "$tag" | sed 's/^/    /'
  [ "${PIPESTATUS[0]}" = 0 ] || fail "P the SaaS route doesn't pass its checks before the switch (tunnel, custom hostname, certificate, HTTPS, TLS)"
  pass "P SaaS route checked through Cloudflare's edge before the switch"
  echo "  Tunnel up and checked. Now, at Namecheap (Advanced DNS): change the CNAME 'runout' from $RAILWAY_CNAME_TARGET to $SAAS_TARGET."
  echo "  Nothing else changes there (docs/idlewinny-dns.md). A rollback sets it back to $RAILWAY_CNAME_TARGET."
  read -r -p "  Type 'switched' once you have saved the record: " answer
  [ "$answer" = "switched" ] || fail "P the DNS record was not switched; the tunnel runs but nothing points at it ($0 public to continue)"
  state_set dns_switched "$(now_utc)"
  wait_for 1800 30 "the domain to reach Voyager" public_tag_is "$tag" ||
    fail "P $PUBLIC_HOST is not answered by Voyager's app (this run's tag) after 30 minutes"
  # The same checks through public DNS: /up 200 with the tag, ListenBrainz 404, the fallback name 404,
  # plain HTTP redirected, certificate and TLS minimum.
  "$HERE/saas-check.sh" live "$PUBLIC_HOST" "$SAAS_TARGET" "$SAAS_FALLBACK" "$tag" | sed 's/^/    /'
  [ "${PIPESTATUS[0]}" = 0 ] || fail "P the public route fails a check after the switch"
  # Another hostname never reaches Voyager's app through Cloudflare (no tag, not 200), and the app refuses it.
  local headers
  headers=$(curl -s -o /dev/null -D - -H "Host: other.invalid" "https://$PUBLIC_HOST/" || true)
  if grep -qi "^x-runout-instance:" <<< "$headers" || grep -q '^HTTP/[0-9.]* 200' <<< "$headers"; then fail "P another hostname reaches Voyager"; fi
  [ "$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' -H "Host: other.invalid" "http://127.0.0.1:$APP_PORT/")" = "403" ] || fail "P the app doesn't refuse another hostname"
  # Railway after the dump: anything written there since C5 is listed (counts only), never lost silently.
  if railway_psql < "$PROD/archive_fingerprint.sql" > "$MIGRATION/railway-after.fp" 2> /dev/null &&
     [ -s "$MIGRATION/railway-after.fp" ] && ! cmp -s "$MIGRATION/railway.fp" "$MIGRATION/railway-after.fp"; then
    log "NOTE: Railway changed after the dump (counts and hashes below). Those rows are on Railway only:"
    show_diff "$MIGRATION/railway.fp" "$MIGRATION/railway-after.fp" 20
  fi
  mark_done P
  pass "P $PUBLIC_HOST served by Voyager through the tunnel; ListenBrainz API not public; other hosts refused"
}

cmd_finish() {
  forward_only
  done_step C1 || fail "run '$0 freeze' first"
  preflight
  railway_fence_intact && railway_db_identity && voyager_db_identity ||
    fail "finish requires a verified Railway fence and matching database identities"
  c4
  c5
  c6
  c7
  c8
  c9
  if [ "$PUBLIC" = "1" ]; then cmd_public; fi
  log "Cutover complete. Observation (C10) starts now; Railway stays frozen as the fallback."
}

restore_cluster_layout() {
  [ "$(db_value "select string_agg(datname, ',' order by datname) from pg_database where not datistemplate")" = postgres,runout ] &&
    [ "$(db_value "select count(*) from pg_roles where left(rolname, 3) <> 'pg_' and rolname not in ('runout', 'postgres')")" = 0 ] &&
    [ "$(db_value "select count(*) from pg_tablespace where spcname not in ('pg_default', 'pg_global')")" = 0 ]
}

restore_cluster_empty() {
  restore_cluster_layout || return 1
  local db entries
  for db in postgres runout; do
    entries=$(rc exec -T db pg_dump -U runout -d "$db" --schema-only --no-privileges |
      awk '/^-- Name: / && $0 !~ /^-- Name: public; Type: SCHEMA;/{print}') || return 1
    [ -z "$entries" ] || return 1
  done
}

restore_fingerprint() {
  # Fixed restrict key makes pg_dump's text output comparable on PostgreSQL 18.
  local db
  {
    for db in postgres runout; do
      rc exec -T db pg_dump -U runout -d "$db" --restrict-key=RunoutRestoreFingerprint || return 1
    done
  } | sha256sum | cut -d' ' -f1
}

restore_provenance() {
  local marker=$PROD/.runout-restored system dump logical extra
  instance_paths "$PROD" "$marker" || return 1
  read -r system dump logical extra < "$marker" || return 1
  [[ "$system" =~ ^[0-9]+$ && "$dump" =~ ^[0-9a-f]{64}$ && "$logical" =~ ^[0-9a-f]{64}$ && -z "$extra" ]] || return 1
  [ "$dump" = "${1:-$dump}" ] || return 1
  [ "$(db_value "select system_identifier::text from pg_control_system()")" = "$system" ] &&
    restore_cluster_layout && [ "$(restore_fingerprint)" = "$logical" ]
}

# Empties Voyager's production database before a new attempt. Only while no attempt has recorded events
# there: the database then holds nothing but a copy of a Railway dump. Asks first.
cmd_reset_db() {
  if grep -qs '^started_C7=' "$STATE" "$STATE".aborted-* "$STATE".rolled-back-*; then
    echo "Refused: an attempt reached C7, so this database may hold events recorded on Voyager." >&2
    exit 1
  fi
  [ -z "$(state_get started_C1)" ] || { echo "Refused: a cutover attempt is in progress ($STATE)." >&2; exit 1; }
  echo "This stops Voyager's writers and removes the recorded restore at $PROD/postgres if its contents match the restore fingerprint."
  read -r -p "Type 'delete the copy' to go on: " answer
  [ "$answer" = "delete the copy" ] || { echo "Nothing changed."; exit 1; }
  voyager_db_identity && stop_voyager && restore_provenance || fail "reset requires an unchanged, locally recorded restore and a stopped app and worker"
  rc down
  local_path "$PROD" "$PROD/postgres" || fail "unsafe postgres path"
  sudo rm -rf "$PROD/postgres"
  echo "Initialize the empty cluster and update its system identifier in the target configuration before the next freeze."
  echo "Done. Start again with: $0 freeze"
}

# After a finished rollback: the attempt's state is set aside so a new cutover can start (§7).
cmd_archive_state() {
  [ -f "$STATE" ] || { echo "No state to set aside." >&2; exit 1; }
  [ -n "$(state_get rolled_back)" ] || { echo "Refused: no finished rollback is recorded in $STATE." >&2; exit 1; }
  read -r -p "Type 'set aside' to keep this attempt's state as history and allow a new cutover: " answer
  [ "$answer" = "set aside" ] || { echo "Nothing changed."; exit 1; }
  mv "$STATE" "$STATE.rolled-back-$(date -u +%Y%m%dT%H%M%SZ)"
  echo "Done. Voyager's database still holds the earlier attempt's events; a new cutover needs a decision on it first (§7)."
}

instance_paths "$PROD" "$CONF" "$PROD/postgres" "$PROD/.runout-restored" "$PROD/.runout-restored.tmp" || exit 2
instance_paths "$MIGRATION" "$MIGRATION"/* "$MIGRATION"/.[!.]* || exit 2
instance_paths "$STAGING" "$STAGING/state" || exit 2
local_path "$(dirname "$STATE")" "$STATE" && local_path "$(dirname "$STATE")" "$STATE.lock" || exit 2
production_target
lock_state
case "${1:-}" in
  a0) trap on_exit EXIT; cmd_a0 ;;
  freeze) trap on_exit EXIT; cmd_freeze ;;
  finish) trap on_exit EXIT; cmd_finish ;;
  public) trap on_exit EXIT; cmd_public ;;
  status) [ -f "$STATE" ] && cat "$STATE" || echo "No cutover state yet." ;;
  reset-db) cmd_reset_db ;;
  archive-state) cmd_archive_state ;;
  *) echo "usage: $0 a0|freeze|finish|public|status|reset-db|archive-state" >&2; exit 2 ;;
esac
