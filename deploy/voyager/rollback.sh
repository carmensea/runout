#!/bin/bash
# Returns production to Railway (docs/voyager-migration.md §7). Run by boss on Voyager, with the Railway
# CLI logged in. Part of Gate A's approval. One invocation; resumable (steps recorded in cutover.state).
#
# R1, before C7 (Voyager never polled): Railway's switches go back to what they were; nothing to carry.
# R2, after C7: Voyager's writers stop first (Spotify, Navidrome, Last.fm sync, the public tunnel), then
#   every user's listening events recorded on Voyager since the freeze are exported (archive:export_since),
#   merged into Railway's database after a dry run (archive:merge_since: no duplicates, original times,
#   sources, reports and name variants; one transaction that commits only if verified), checked again
#   (archive:verify_since), and only then Railway's switches go back on. If the domain moved (step P),
#   the owner switches the DNS record back and the script waits until Railway answers on it.
#
# Stops at the first failed check, saying where it stands. Voyager's database is never changed or
# deleted: it stays the record to retry from.
#
# Once started, cutover.sh's forward commands refuse (until `cutover.sh archive-state` after it finishes).
# One migration script at a time (a lock on the state file).
#
# RUNOUT_TARGET=<profile> rehearses it against a disposable Railway project and Voyager instance (lib.sh,
# docs/voyager-migration.md §4b); the DNS step is then SKIPPED.
#
#   ACCEPT_CONFLICTS=<digest> rollback.sh   commits a merge whose dry run listed exactly the conflicts
#       with that digest (each stays as Railway has it, listed for a person). Any other difference,
#       count or fingerprint failure still stops it.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

STATE=$STATE_FILE
[ -f "$STATE" ] || { echo "No cutover state ($STATE): nothing to roll back." >&2; exit 1; }
# shellcheck source=/dev/null
. "$PROD/cutover.conf"
if proof_mode; then PUBLIC_HOST=""; else PUBLIC_HOST=${PUBLIC_HOST:-runout.idlewinny.com}; fi
RAILWAY_CNAME_TARGET=${RAILWAY_CNAME_TARGET:-}
APP=$RAILWAY_APP_SERVICE
SWITCHES=(SPOTIFY_INGESTION_ENABLED LISTENBRAINZ_INGESTION_ENABLED METADATA_ENRICHMENT_ENABLED)
ACCEPT_CONFLICTS=${ACCEPT_CONFLICTS:-}
[ -z "$ACCEPT_CONFLICTS" ] || [[ "$ACCEPT_CONFLICTS" =~ ^[0-9a-f]{16}$ ]] || { echo "ACCEPT_CONFLICTS must be the 16-hex digest a dry run printed." >&2; exit 2; }
lock_state

on_exit() {
  local status=$?
  trap - EXIT
  print_summary
  if [ "$status" -ne 0 ]; then
    echo
    echo "STOPPED: ${STOP_REASON:-a command failed (exit $status)}"
    echo "Voyager's database is unchanged. Railway's switches are $( [ -n "$(state_get done_R_switches)" ] && echo "back on" || echo "still off")."
    echo "Fix the cause and run $0 again: done steps are skipped."
  fi
  exit "$status"
}
trap on_exit EXIT

railway_switches_on() {
  done_step R_switches && return
  local args=() name value
  for name in "${SWITCHES[@]}"; do
    value=$(state_get "railway_$name")
    [ -n "$value" ] && args+=("$name=$value")
  done
  [ ${#args[@]} -gt 0 ] || fail "no recorded Railway switches in $STATE"
  rw_set "$APP" "${args[@]}" > /dev/null || fail "railway variable set failed"
  for name in "${SWITCHES[@]}"; do
    value=$(state_get "railway_$name")
    [ -z "$value" ] || [ "$(railway_var "$APP" "$name")" = "$value" ] || fail "Railway's $name doesn't read back as $value"
  done
  local since
  since=$(now_utc)
  if [ "$(state_get railway_SPOTIFY_INGESTION_ENABLED)" = "true" ]; then
    wait_for 1200 30 "an ok Railway poll per active source" railway_all_polled_ok "$since" ||
      fail "Railway's switches are on, but not every active Spotify source had an ok poll within 20 minutes"
  fi
  mark_done R_switches
  pass "Railway's switches restored and read back ($(printf '%s ' "${args[@]}")); every active Spotify source polled ok"
}

# Railway's active Spotify sources all polled ok since a time ("ok/total" logged).
railway_all_polled_ok() {
  local out
  out=$(railway_runner "s = ListeningSource.spotify.where(state: \"connected\", paused_at: nil); t = Time.iso8601(\"$1\"); ok = s.count { |x| x.polls.where(\"started_at > ?\", t).order(:started_at).last&.outcome == \"ok\" }; puts \"#{ok}/#{s.count}\"")
  log "    $out"
  case "$out" in */*) [ "${out%/*}" = "${out#*/}" ] ;; *) false ;; esac
}

r1() {
  log "R1: Voyager never polled. Stopping its app, then restoring Railway's switches."
  if [ -f "$PROD/spotify.env" ]; then mv "$PROD/spotify.env" "$PROD/secrets/spotify.env.pending" || fail "could not move spotify.env back"; fi
  case "$(app_state)" in
    stopped) ;;
    running) rc stop app > /dev/null 2>&1 || fail "could not stop Voyager's app" ;;
    *) fail "can't ask Compose whether Voyager's app runs; check it by hand (docker compose ps) and run again" ;;
  esac
  [ "$(app_state)" = "stopped" ] || fail "Voyager's app is not confirmed stopped"
  if [ -n "$(state_get started_C4)" ]; then
    local recorded
    recorded=$(voyager_recorded_since "$(state_get frozen_at)") || fail "can't read Voyager's database to confirm it recorded nothing"
    [ "$recorded" = "0" ] || fail "Voyager recorded $recorded polls or submissions without reaching C7: carry them first (§7)"
  fi
  railway_switches_on
}

stop_voyager_writers() {
  done_step R_stopped && return
  local since
  since=$(now_utc)
  if [ -f "$PROD/spotify.env" ]; then mv "$PROD/spotify.env" "$PROD/secrets/spotify.env.pending" || fail "could not move spotify.env back"; fi
  state_set voyager_LASTFM_HISTORY_STORAGE_ENABLED "$(sed -n 's/^LASTFM_HISTORY_STORAGE_ENABLED=//p' "$PROD/runout.env")"
  sed -i 's/^LASTFM_HISTORY_STORAGE_ENABLED=true/LASTFM_HISTORY_STORAGE_ENABLED=false/' "$PROD/runout.env"
  if [ -f "$PROD/public-tunnel.yml" ]; then
    docker compose -f "$PROD/compose.yaml" -f "$PROD/public-tunnel.yml" --env-file "$PROD/instance.env" stop tunnel > /dev/null 2>&1 || fail "could not stop the public tunnel"
  fi
  rc up -d app || fail "could not restart Voyager's app without its writers"
  wait_for 300 10 "the app" app_up || fail "Voyager's app did not come back"
  [[ "$(voyager_runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: Time.current)')" =~ ^[0-9]+$ ]] ||
    fail "could not pause Navidrome's source"
  log "Voyager's writers stopped: no Spotify credentials, Navidrome paused (it buffers), Last.fm storage off, tunnel down. Checking for $((STOP_CHECK_SECONDS / 60)) minutes."
  sleep "$STOP_CHECK_SECONDS"
  local recorded
  recorded=$(voyager_recorded_since "$(date -u -d "$since + 60 seconds" +%Y-%m-%dT%H:%M:%SZ)") || fail "can't read Voyager's database"
  [ "$recorded" = "0" ] || fail "Voyager still records ($recorded polls or submissions since the stop)"
  mark_done R_stopped
  pass "Voyager records nothing new"
}

export_events() {
  done_step R_export && return
  local since file
  since=$(state_get started_C1)
  [ -n "$since" ] || fail "no freeze time in $STATE"
  file=$MIGRATION/rollback-$(date -u +%Y%m%dT%H%M%SZ).ndjson
  (set -o noclobber; rc exec -T app bin/rails archive:export_since SINCE="$since" FILE=- > "$file" 2> "$file.log") ||
    { sed 's/^/    /' "$file.log"; fail "the export failed"; }
  sed 's/^/    /' "$file.log"
  python3 -c 'import json,sys; l=open(sys.argv[1]).read().splitlines(); h=json.loads(l[0]); e=json.loads(l[-1]); assert h["type"]=="header" and e["type"]=="end"' "$file" ||
    fail "the export file is malformed"
  state_set rollback_file "$file"
  mark_done R_export
  pass "exported every user's events since $since to $file"
}

railway_merge_env() {
  python3 -c '
import json, sys
names = {"lastfm": "LASTFM_HISTORY_STORAGE_ENABLED"}
header = json.loads(open(sys.argv[1]).readline())
print(" ".join(names.get(p, p.upper() + "_INGESTION_ENABLED") + "=true" for p in header["providers"]))' "$1"
}

# Runs an archive task on Railway with the file on stdin. Output (counts, times, hashes) in $out.
railway_archive() {
  local file=$1 envs
  shift
  envs=$(railway_merge_env "$file")
  # shellcheck disable=SC2086  # envs is a list of NAME=true words
  out=$(rw_ssh "$APP" env $envs ${ACCEPT_CONFLICTS:+ACCEPT_CONFLICTS=$ACCEPT_CONFLICTS} CONFIRM_DATABASE="$RAILWAY_DATABASE" bin/rails "$@" FILE=- < "$file" 2>&1 | tr -d '\r') || true
  grep -E '^(Tally|Not carried|Conflicts|  conflict|Expected|Found|  problem|RESULT|VERIFIED|NOT VERIFIED|REFUSED)' <<< "$out" | sed 's/^/    /' || true
}

merge_into_railway() {
  local file digest
  file=$(state_get rollback_file)
  rw_ssh "$APP" bin/rails -T archive 2> /dev/null | grep -q "archive:merge_since" || fail "Railway's app has no archive:merge_since"

  if ! done_step R_dry_run; then
    railway_archive "$file" archive:merge_since DRY_RUN=1
    if ! grep -qx "RESULT: DRY RUN OK (rolled back)" <<< "$out"; then
      digest=$(sed -n 's/^Conflicts.* digest \([0-9a-f]\{16\}\)$/\1/p' <<< "$out")
      if [ -n "$ACCEPT_CONFLICTS" ] && grep -qx "RESULT: DRY RUN NOT CLEAN (rolled back) ACCEPTABLE AS $ACCEPT_CONFLICTS" <<< "$out"; then
        log "Dry run: exactly the conflicts with digest $ACCEPT_CONFLICTS, and no other difference; accepted"
      elif [ -n "$digest" ]; then
        fail "the dry run is not clean. Nothing was written to Railway. If the only differences are the conflicts listed above, leave exactly those as Railway has them with: ACCEPT_CONFLICTS=$digest $0 (other differences still stop it)"
      else
        fail "the dry run is not clean (differences that no conflict explains, or a refusal). Nothing was written to Railway."
      fi
    fi
    mark_done R_dry_run
    pass "dry run on Railway"
  fi

  if ! done_step R_merge; then
    railway_archive "$file" archive:merge_since
    grep -qx "RESULT: COMMITTED AND VERIFIED" <<< "$out" ||
      { [ -n "$ACCEPT_CONFLICTS" ] && grep -qx "RESULT: COMMITTED WITH ACCEPTED CONFLICTS $ACCEPT_CONFLICTS" <<< "$out"; } ||
      fail "the merge did not commit (Railway unchanged: it runs in one transaction)"
    mark_done R_merge
    pass "merged into Railway: $(grep -o 'RESULT: .*' <<< "$out")"
  fi

  if ! done_step R_verify; then
    railway_archive "$file" archive:verify_since
    grep -qx "VERIFIED" <<< "$out" ||
      { [ -n "$ACCEPT_CONFLICTS" ] && grep -qx "VERIFIED WITH ACCEPTED CONFLICTS $ACCEPT_CONFLICTS" <<< "$out"; } ||
      fail "Railway does not verify against the export"
    mark_done R_verify
    pass "Railway verified independently: every carried event here and equal, counts and fingerprint"
  fi
}

# Whenever the owner confirmed switching DNS to the tunnel (step P), even if a later P check failed.
# Railway answers on the domain: 200, not through Cloudflare (no cf-ray) and not from Voyager (no tag).
railway_on_domain() {
  local h
  h=$(curl -sS -m 20 -o /dev/null -D - "https://$PUBLIC_HOST/up" 2> /dev/null) || return 1
  grep -qi '^HTTP/[0-9.]* 200' <<< "$h" && ! grep -qiE '^(cf-ray|x-runout-instance):' <<< "$h"
}

dns_back() {
  if proof_mode; then
    skip "DNS back to Railway: proof mode has no public hostname and changes no DNS"
    return 0
  fi
  { [ -n "$(state_get dns_switch_pending)" ] || [ -n "$(state_get dns_switched)" ] || done_step P; } || return 0
  done_step R_dns && return
  cat << EOF
  Step P asked you to point the domain at Voyager. If you did, switch it back now: at Namecheap (Advanced DNS), the
  CNAME 'runout' back to ${RAILWAY_CNAME_TARGET:-Railway's target recorded in §2.1}, replacing the SaaS target. Nothing
  else changes there. Resolvers follow within the record's TTL (about 5 minutes at 300 s, up to 30 at 1800 s); if
  Railway's certificate lapsed meanwhile, it may show certificate errors for up to an hour while Railway renews it.
  Waiting until Railway answers (up to 60 minutes).
EOF
  wait_for 3600 30 "the domain to reach Railway" railway_on_domain ||
    fail "$PUBLIC_HOST does not reach Railway after 60 minutes (check the record; resolvers may hold the old one for its TTL)"
  mark_done R_dns
  pass "$PUBLIC_HOST served by Railway again"
}

if [ -z "$(state_get started_C1)" ]; then
  # Only A0 (or nothing) happened: Railway's switches were never changed, Voyager never started.
  log "Nothing to roll back: no freeze was started, so Railway's switches were never changed. State left as it is."
  exit 0
fi
[ -n "$(state_get rollback_started)" ] || state_set rollback_started "$(now_utc)"

# R1 also after C7 began, if Voyager's app isn't running and its database shows nothing recorded since
# the freeze (a C7 that failed before any poll): nothing to carry, and no need to restart a failed app.
r1_applies() {
  [ -z "$(state_get started_C7)" ] && return 0
  local app recorded
  app=$(app_state)
  [ "$app" != "unknown" ] || fail "can't ask Compose whether Voyager's app runs; check it by hand (docker compose ps) and run again"
  [ "$app" = "stopped" ] || return 1
  recorded=$(voyager_recorded_since "$(state_get frozen_at)") || fail "can't read Voyager's database to decide between R1 and R2"
  [ "$recorded" = "0" ]
}

if r1_applies; then
  r1
  dns_back
  state_set rolled_back "$(now_utc) R1"
else
  log "R2: Voyager has recorded events since $(state_get started_C7). Carrying them to Railway first."
  stop_voyager_writers
  export_events
  merge_into_railway
  railway_switches_on
  dns_back
  state_set rolled_back "$(now_utc) R2"
  log "Rolled back. Navidrome keeps buffering (Railway isn't on its network); its plays wait in Navidrome or in Voyager's database."
fi
