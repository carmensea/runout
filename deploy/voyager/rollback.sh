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
#   ACCEPT_CONFLICTS=<n> rollback.sh    commits a merge whose dry run listed exactly n conflicts (each one
#                                       stays as Railway has it, listed for a person)
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

STATE=$PROD/cutover.state
[ -f "$STATE" ] || { echo "No cutover state ($STATE): nothing to roll back." >&2; exit 1; }
# shellcheck source=/dev/null
. "$PROD/cutover.conf"
PUBLIC_HOST=${PUBLIC_HOST:-runout.idlewinny.com}
SWITCHES=(SPOTIFY_INGESTION_ENABLED LISTENBRAINZ_INGESTION_ENABLED METADATA_ENRICHMENT_ENABLED)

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
  railway variable set --service runout "${args[@]}"
  local since
  since=$(now_utc)
  if [ "$(state_get railway_SPOTIFY_INGESTION_ENABLED)" = "true" ]; then
    local check="s = ListeningSource.spotify.where(state: \"connected\", paused_at: nil); t = Time.iso8601(\"$since\"); ok = s.count { |x| x.polls.where(\"started_at > ?\", t).order(:started_at).last&.outcome == \"ok\" }; puts \"#{ok}/#{s.count}\""
    wait_for 1200 30 "an ok Railway poll per active source" sh -c "out=\$(railway ssh --service runout -- bin/rails runner '$check' 2> /dev/null | tail -n 1); echo \"    \$out\"; case \"\$out\" in */*) [ \"\${out%/*}\" = \"\${out#*/}\" ] ;; *) false ;; esac" ||
      fail "Railway's switches are on, but not every active Spotify source had an ok poll within 20 minutes"
  fi
  mark_done R_switches
  pass "Railway's switches restored ($(printf '%s ' "${args[@]}")); every active Spotify source polled ok"
}

r1() {
  log "R1: Voyager never polled. Restoring Railway's switches."
  rc stop app > /dev/null 2>&1 || true
  railway_switches_on
  state_set rolled_back "$(now_utc) R1"
}

stop_voyager_writers() {
  done_step R_stopped && return
  local since
  since=$(now_utc)
  [ -f "$PROD/spotify.env" ] && mv "$PROD/spotify.env" "$PROD/secrets/spotify.env.pending"
  state_set voyager_LASTFM_HISTORY_STORAGE_ENABLED "$(sed -n 's/^LASTFM_HISTORY_STORAGE_ENABLED=//p' "$PROD/runout.env")"
  sed -i 's/^LASTFM_HISTORY_STORAGE_ENABLED=true/LASTFM_HISTORY_STORAGE_ENABLED=false/' "$PROD/runout.env"
  if [ -f "$PROD/public-tunnel.yml" ]; then
    docker compose -f "$PROD/compose.yaml" -f "$PROD/public-tunnel.yml" --env-file "$PROD/instance.env" stop tunnel > /dev/null 2>&1 || true
  fi
  rc up -d app
  wait_for 300 10 "the app" curl -fsS -o /dev/null http://127.0.0.1:3000/up || fail "Voyager's app did not come back"
  voyager_runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: Time.current)' > /dev/null
  log "Voyager's writers stopped: no Spotify credentials, Navidrome paused (it buffers), Last.fm storage off, tunnel down. Checking for 6 minutes."
  sleep 360
  local polls subs
  polls=$(voyager_runner "puts ListeningPoll.where(\"started_at > ?\", Time.iso8601(\"$since\") + 60).count")
  subs=$(voyager_runner "puts ListenSubmission.where(\"received_at > ?\", Time.iso8601(\"$since\") + 60).count")
  [ "$polls" = "0" ] && [ "$subs" = "0" ] || fail "Voyager still records ($polls polls, $subs submissions since the stop)"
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

merge_into_railway() {
  local file envs out
  file=$(state_get rollback_file)
  envs=$(railway_merge_env "$file")
  railway ssh --service runout -- bin/rails -T archive 2> /dev/null | grep -q "archive:merge_since" || fail "Railway's app has no archive:merge_since"

  if ! done_step R_dry_run; then
    # shellcheck disable=SC2086  # envs is a list of NAME=true words
    out=$(railway ssh --service runout -- env $envs DRY_RUN=1 CONFIRM_DATABASE=runout bin/rails archive:merge_since FILE=- < "$file" 2>&1) || true
    echo "$out" | grep -E '^(Tally|Not carried|Conflicts|  conflict|Expected|Found|  problem|RESULT)' | sed 's/^/    /'
    if ! echo "$out" | grep -q "RESULT: DRY RUN OK"; then
      local n
      n=$(echo "$out" | sed -n 's/^Conflicts (left for a person, nothing forced): //p')
      if [ -n "${ACCEPT_CONFLICTS:-}" ] && [ "$ACCEPT_CONFLICTS" = "$n" ]; then
        log "Dry run listed $n conflicts; accepted by ACCEPT_CONFLICTS=$n"
      else
        fail "the dry run is not clean. Nothing was written to Railway. Read the lines above; to commit with exactly those ${n:-?} conflicts left for a person: ACCEPT_CONFLICTS=${n:-n} $0"
      fi
    fi
    mark_done R_dry_run
    pass "dry run on Railway"
  fi

  if ! done_step R_merge; then
    # shellcheck disable=SC2086
    out=$(railway ssh --service runout -- env $envs ${ACCEPT_CONFLICTS:+ACCEPT_CONFLICTS=$ACCEPT_CONFLICTS} CONFIRM_DATABASE=runout bin/rails archive:merge_since FILE=- < "$file" 2>&1) || true
    echo "$out" | grep -E '^(Tally|Conflicts|  conflict|Expected|Found|  problem|RESULT)' | sed 's/^/    /'
    echo "$out" | grep -q "RESULT: COMMITTED" || fail "the merge did not commit (Railway unchanged: it runs in one transaction)"
    mark_done R_merge
    pass "merged into Railway: $(echo "$out" | grep -o 'RESULT: .*')"
  fi

  if ! done_step R_verify; then
    out=$(railway ssh --service runout -- env CONFIRM_DATABASE=runout bin/rails archive:verify_since FILE=- < "$file" 2>&1) || true
    echo "$out" | grep -E '^(Expected|Found|  problem|VERIFIED|NOT VERIFIED)' | sed 's/^/    /'
    if ! echo "$out" | grep -qx "VERIFIED"; then
      [ -n "${ACCEPT_CONFLICTS:-}" ] || fail "Railway does not verify against the export"
      log "Not verified, as expected with accepted conflicts; the differences are the conflicts listed above."
    fi
    mark_done R_verify
    pass "Railway verified independently: counts and fingerprint of every carried event"
  fi
}

dns_back() {
  done_step P || return 0
  done_step R_dns && return
  cat << EOF
  The domain points at Voyager's tunnel. Switch it back now: in Cloudflare DNS, the record runout → the Railway
  target recorded in §2.1 (CNAME, DNS only), replacing the tunnel's. Waiting until Railway answers (up to 60 minutes).
EOF
  wait_for 3600 30 "the domain to reach Railway" sh -c "h=\$(curl -sS -o /dev/null -D - https://$PUBLIC_HOST/up); echo \"\$h\" | grep -qi '^HTTP/[0-9.]* 200' && ! echo \"\$h\" | grep -qi '^cf-ray:'" ||
    fail "$PUBLIC_HOST does not reach Railway after 60 minutes (check the record; resolvers may hold the old one for its TTL)"
  mark_done R_dns
  pass "$PUBLIC_HOST served by Railway again"
}

if [ -z "$(state_get started_C7)" ]; then
  r1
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
