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
if ! proof_mode; then
  local_path "$PROD" "$PROD/cutover.conf" || exit 2
  # shellcheck source=/dev/null
  . "$PROD/cutover.conf"
  PUBLIC_HOST=${PUBLIC_HOST:-runout.idlewinny.com}
fi
RAILWAY_CNAME_TARGET=${RAILWAY_CNAME_TARGET:-}
production_target
APP=$RAILWAY_APP_SERVICE
MERGE_APP=$RAILWAY_MERGE_SERVICE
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
    echo "Check the recorded merge and writer fence before restarting either application."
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
  local deploy_args=()
  if [ -n "$(state_get railway_fence_started)" ]; then
    deploy_args+=(--skip-deploys)
    if [ -z "$(state_get rollback_release_ready)" ]; then
      if done_step C1; then
        railway_fence_intact || fail "Railway writer fence changed before release"
      else
        railway_writers_fenced || fail "Railway writers are not fenced before release"
      fi
    fi
  fi
  railway_db_identity || fail "Railway database identity was lost before release"
  rw_set "$APP" "${deploy_args[@]}" "${args[@]}" > /dev/null || fail "railway variable set failed"
  for name in "${SWITCHES[@]}"; do
    value=$(state_get "railway_$name")
    [ -z "$value" ] || [ "$(railway_var "$APP" "$name")" = "$value" ] || fail "Railway's $name doesn't read back as $value"
  done
  if [ "${#deploy_args[@]}" -gt 0 ]; then
    [ -n "$(state_get rollback_release_ready)" ] || state_set rollback_release_ready "$(now_utc)"
    local svc
    for svc in "$APP" ${RAILWAY_WORKER_SERVICE:+"$RAILWAY_WORKER_SERVICE"}; do
      # A resumed release may already have queued or started this deployment; an unreadable state is retried,
      # never taken for either.
      local state="" try
      for try in 1 2 3 4 5 6; do
        state=$(railway_service_state "$svc") && break
        state=""; sleep 10
      done
      case "$state" in
        fenced) railway_upload_release "$svc" || fail "Railway release upload failed for $svc" ;;
        deployed) ;;
        *) fail "could not read Railway's deployments for $svc" ;;
      esac
      wait_for 900 20 "the reviewed Railway service $svc" railway_release_running "$svc" ||
        fail "Railway service $svc did not return with the reviewed revision and recorded switches"
    done
  fi
  local since
  since=$(now_utc)
  if [ "$(state_get railway_SPOTIFY_INGESTION_ENABLED)" = "true" ]; then
    wait_for 1200 30 "an ok Railway poll per active source" railway_all_polled_ok "$since" ||
      fail "Railway's switches are on, but not every active Spotify source had an ok poll within 20 minutes"
  fi
  mark_done R_switches
  pass "Railway's switches restored and read back ($(printf '%s ' "${args[@]}")); every active Spotify source polled ok"
}

# The fence removed every deployment, and A0 disconnected the repository, so there is nothing to redeploy and no
# source to deploy from (`railway redeploy`: "No deployment found for service"). The reviewed commit is uploaded
# instead, from Voyager's checkout, with its REVISION, exactly as the proof deploys it (prove.sh proof_deploy).
railway_upload_release() {
  local svc=$1 payload v
  [ "$(git -C "$SRC" rev-parse --verify -q "$SHA^{commit}")" = "$SHA" ] || { echo "the reviewed commit is not in $SRC" >&2; return 1; }
  payload=$(mktemp -d) || return 1
  if git -c tar.umask=0022 -C "$SRC" archive "$SHA" | (umask 022 && tar -xf - -C "$payload") &&
    (umask 022 && printf '%s\n' "$SHA" > "$payload/server/REVISION"); then
    rw up "$payload" --path-as-root --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --service "$svc" --ci 2>&1 | tail -n 5
    v=${PIPESTATUS[0]}
  else
    v=1
  fi
  rm -rf -- "$payload"
  return "$v"
}

railway_release_running() {
  local svc=$1 name value
  [ "$(railway_release_revision "$svc")" = "$SHA" ] || return 1
  if [ "$svc" = "$APP" ]; then
    railway_app_healthy || return 1
    for name in "${SWITCHES[@]}"; do
      value=$(state_get "railway_$name")
      [ -z "$value" ] || [ "$(railway_printenv "$name")" = "$value" ] || return 1
    done
  fi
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
  stop_voyager || fail "could not confirm Voyager's app and worker are stopped"
  if [ -n "$(state_get started_C4)" ]; then
    local recorded
    recorded=$(voyager_recorded_since "$(state_get frozen_at)") || fail "can't read Voyager's database to confirm it recorded nothing"
    [ "$recorded" = "0" ] || fail "Voyager recorded $recorded polls or submissions without reaching C7: carry them first (§7)"
  fi
  if [ -n "$(state_get railway_fence_started)" ] &&
    [ -z "$(state_get rollback_release_ready)" ] && ! done_step C1; then
    railway_db_identity && railway_fence || fail "could not finish fencing Railway after an interrupted freeze"
  fi
  railway_switches_on
}

stop_voyager_writers() {
  stop_voyager || fail "could not confirm Voyager's app and worker are stopped"
  db_ready || fail "Voyager's database must stay up"
  mark_done R_stopped
  pass "Voyager's app and worker are stopped"
}

export_events() {
  local since file
  voyager_writers_fenced || fail "Voyager writer fence was lost"
  if ! proof_mode; then
    voyager_app_database_identity || fail "rollback Rails primary or queue target does not match the pinned Voyager database"
  fi
  done_step R_export && return
  since=$(state_get started_C1)
  [ -n "$since" ] || fail "no freeze time in $STATE"
  file=$(mktemp "$MIGRATION/rollback-XXXXXXXX.ndjson") || fail "could not allocate an export file"
  (set -o noclobber; rollback_runner archive:export_since SINCE="$since" FILE=- EXPECT_SOURCE_ID="$VOYAGER_DB_SYSTEM_ID" >| "$file" 2> "$file.log") ||
    { sed 's/^/    /' "$file.log"; fail "the export failed"; }
  sed 's/^/    /' "$file.log"
  python3 -c 'import json,sys; l=open(sys.argv[1]).read().splitlines(); h=json.loads(l[0]); e=json.loads(l[-1]); assert h["type"]=="header" and e["type"]=="end" and h["database_identity"] == sys.argv[2]' "$file" "$VOYAGER_DB_SYSTEM_ID" ||
    fail "the export file is malformed"
  state_set rollback_file "$file"
  state_set rollback_sha "$(sha256sum < "$file" | cut -d ' ' -f1)"
  state_set rollback_source "runout/$VOYAGER_DB_SYSTEM_ID"
  state_set rollback_destination "$(rollback_destination)"
  mark_done R_export
  pass "exported every user's events since $since to $file"
}

rollback_destination() {
  printf '%s/%s/%s/%s/%s/%s\n' "$RAILWAY_PROJECT_ID" "$RAILWAY_ENVIRONMENT" "$MERGE_APP" \
    "$RAILWAY_DATABASE" "$RAILWAY_DB_SYSTEM_ID" "$(state_get rollback_started)"
}

verify_rollback_export() {
  [[ "$file" == "$MIGRATION"/rollback-*.ndjson ]] && local_path "$MIGRATION" "$file" &&
    [ -f "$file" ] && [ "$(sha256sum < "$file" | cut -d ' ' -f1)" = "$(state_get rollback_sha)" ] &&
    [ "$(state_get rollback_source)" = "runout/$VOYAGER_DB_SYSTEM_ID" ] &&
    [ "$(rollback_destination)" = "$(state_get rollback_destination)" ] ||
    fail "rollback export path, checksum, source or destination does not match this attempt"
}

# Compare a fresh read-only export on resume. Only the export time may differ.
export_fingerprint() {
  python3 -c '
import json, sys
header = json.loads(sys.stdin.readline())
header.pop("exported_at")
print(json.dumps(header, sort_keys=True))
for line in sys.stdin:
    row = json.loads(line)
    if row["type"] == "end":
        row.pop("sha256")  # The file checksum also covers exported_at.
    print(json.dumps(row, sort_keys=True))
' | LC_ALL=C sort | sha256sum | cut -d ' ' -f1
}

check_export_current() {
  local current saved
  current=$(rollback_runner archive:export_since "SINCE=$(state_get started_C1)" FILE=- EXPECT_SOURCE_ID="$VOYAGER_DB_SYSTEM_ID" 2> /dev/null | export_fingerprint) ||
    fail "could not revalidate the fenced Voyager export"
  saved=$(export_fingerprint < "$file") || fail "could not read the recorded export"
  [ "$current" = "$saved" ] || fail "Voyager changed after the export; reconcile this attempt before merging"
}

check_merge_fences() {
  voyager_writers_fenced || fail "Voyager writer fence was lost"
  railway_fence_intact && railway_db_identity && voyager_archive_identity ||
    fail "rollback requires matching databases and a verified Railway writer fence"
  [ "$(rw_ssh "$MERGE_APP" cat /proc/1/comm | tr -d '\r' | tail -n 1)" = sleep ] &&
    [ "$(rw_ssh "$MERGE_APP" cat /rails/REVISION | tr -d '\r' | tail -n 1)" = "$SHA" ] ||
    fail "maintenance service must run the reviewed release with sleep as PID 1"
}

railway_merge_env() {
  python3 -c '
import json, sys
names = {"lastfm": "LASTFM_HISTORY_STORAGE_ENABLED"}
header = json.loads(open(sys.argv[1]).readline())
providers = set(header["providers"])
if not providers <= {"spotify", "lastfm", "listenbrainz", "navidrome"}:
    sys.exit("unsupported export provider")
print(" ".join(names.get(p, p.upper() + "_INGESTION_ENABLED") + "=true" for p in sorted(providers)))' "$1"
}

# Runs an archive task on Railway with the file on stdin. Output (counts, times, hashes) in $out.
railway_archive() {
  local file=$1 envs
  shift
  verify_rollback_export
  check_merge_fences
  envs=$(railway_merge_env "$file") || fail "could not read the export providers"
  # shellcheck disable=SC2086  # envs is a list of NAME=true words
  out=$(rw_ssh "$MERGE_APP" env $envs CONFIRM_DATABASE_SYSTEM_ID="$RAILWAY_DB_SYSTEM_ID" ${ACCEPT_CONFLICTS:+ACCEPT_CONFLICTS=$ACCEPT_CONFLICTS} CONFIRM_DATABASE="$RAILWAY_DATABASE" bin/rails "$@" FILE=- < "$file" 2>&1 | tr -d '\r') || true
  grep -E '^(Tally|Not carried|Conflicts|  conflict|Expected|Found|  problem|RESULT|VERIFIED|NOT VERIFIED|REFUSED)' <<< "$out" | sed 's/^/    /' || true
}

rollback_verified() {
  grep -qx "VERIFIED" <<< "$out" ||
    { [ -n "$ACCEPT_CONFLICTS" ] && grep -qx "VERIFIED WITH ACCEPTED CONFLICTS $ACCEPT_CONFLICTS" <<< "$out"; }
}

merge_into_railway() {
  local file digest
  file=$(state_get rollback_file)
  verify_rollback_export
  check_merge_fences
  check_export_current
  rw_ssh "$MERGE_APP" bin/rails -T archive 2> /dev/null | grep -q "archive:merge_since" || fail "Railway's app has no archive:merge_since"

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
    if [ -n "$(state_get R_merge_pending)" ]; then
      railway_archive "$file" archive:verify_since
      if rollback_verified; then
        mark_done R_merge
      elif ! grep -qx "NOT VERIFIED" <<< "$out"; then
        fail "the previous merge outcome remains unknown; retry verification before merging"
      fi
    fi
    if ! done_step R_merge; then
      state_set R_merge_pending "$(now_utc)"
      railway_archive "$file" archive:merge_since
      # Verify even when SSH loses the result after commit.
      railway_archive "$file" archive:verify_since
      rollback_verified || fail "Railway merge outcome is unverified; the next run will verify before retrying"
      mark_done R_merge
    fi
  fi

  railway_archive "$file" archive:verify_since
  rollback_verified || fail "Railway does not verify against the export"
  mark_done R_verify
  pass "Railway verified independently: every carried event here and equal, counts and fingerprint"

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

if [ -n "$(state_get rolled_back)" ]; then
  stop_voyager_writers
  exit 0
fi

if [ -z "$(state_get started_C1)" ]; then
  # Only A0 (or nothing) happened: Railway's switches were never changed, Voyager never started.
  log "Nothing to roll back: no freeze was started, so Railway's switches were never changed. State left as it is."
  exit 0
fi
[ -n "$(state_get rollback_started)" ] || state_set rollback_started "$(now_utc)"

if [ -z "$(state_get started_C7)" ]; then
  r1
  dns_back
  state_set rolled_back "$(now_utc) R1"
else
  log "R2: Voyager has recorded events since $(state_get started_C7). Carrying them to Railway first."
  stop_voyager_writers
  if [ -z "$(state_get rollback_release_ready)" ]; then
    check_merge_fences
    export_events
    merge_into_railway
  else
    done_step R_verify || fail "release requires a verified merge"
    file=$(state_get rollback_file)
    verify_rollback_export
    check_export_current
  fi
  railway_switches_on
  dns_back
  state_set rolled_back "$(now_utc) R2"
  log "Rolled back. Navidrome keeps buffering (Railway isn't on its network); its plays wait in Navidrome or in Voyager's database."
fi
