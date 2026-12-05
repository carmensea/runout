#!/bin/bash
# Staging, S1 to S6 (docs/voyager-migration.md §3): a fresh, empty instance that tests Navidrome end to end.
# Run by boss on Voyager. One invocation, resumable; ends with a pass/fail summary and writes
# result=PASS|FAIL to /srv/services/runout-staging/state.
#
#   staging.sh <full SHA of the reviewed commit>
#
# It can't become a Spotify poller: no archive, no Spotify credentials, the switch off (checked). It
# never prints a secret: the Navidrome token goes to secrets/navidrome_token, for you to paste.
# S5 is yours: point Navidrome at staging (printed below); the script then waits for your test play.
set -euo pipefail
[ -z "${RUNOUT_TARGET:-}" ] || { echo "$(basename "$0") takes no target profile: unset RUNOUT_TARGET" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

SHA=${1:?usage: staging.sh <full SHA>}
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "give the full 40-character SHA" >&2; exit 2; }
STATE=$STAGING/state

instance_paths "$STAGING" "$STATE" "$STAGING"/{compose.yaml,instance.env,runout.env,spotify.env,src,postgres,secrets} \
  "$STAGING/secrets"/{db_password,navidrome_token,navidrome_auth_header} || exit 2
if [ -n "${PROOF_GENERATION:-}" ]; then
  proof_path_owned "$STAGING" || exit 2
  if [ -e "$STAGING/runout.env" ]; then proof_path_owned "$STAGING/secrets" || exit 2; fi
  [ "$(state_get s6)" != navidrome ] || fail "proof staging already has a real Navidrome result"
fi
if [ -e "$STAGING/runout.env" ]; then disposable_env "$STAGING" staging || exit 2; fi

on_exit() {
  local status=$?
  trap - EXIT
  [ "$status" -eq 0 ] && state_set result PASS || { [ -d "$STAGING" ] && state_set result FAIL; }
  print_summary
  [ "$status" -eq 0 ] || echo "STOPPED: ${STOP_REASON:-a command failed (exit $status)}. Fix it and run again: done steps are skipped."
  exit "$status"
}
trap on_exit EXIT

require docker git curl openssl
[ ! -e "$STAGING/spotify.env" ] || fail "$STAGING/spotify.env must never exist"

# S1. Code and image, from GitHub at the reviewed SHA (never from /srv/apps).
if [ -n "${PROOF_GENERATION:-}" ]; then
  proof_dir "$STAGING/secrets" && proof_dir "$STAGING/src" && pg_dir "$STAGING/postgres" ||
    fail "S1 could not prepare owned staging directories"
else
  # The rehearsal journals staging's directory when it creates it (before any container exists).
  ! grep -qs " $STAGING\$" /srv/services/runout-proof/paths.journal && [ ! -e "$STAGING/.docker-resources" ] ||
    fail "S1 $STAGING belongs to the proof rehearsal: run deploy/voyager/proof-reset.sh first"
  mkdir -p "$STAGING/secrets"
  # postgres (uid 999) must be able to enter its bind-mount directory; Docker creates a missing one as root 0755.
  if [ ! -e "$STAGING/postgres" ]; then mkdir -m 755 "$STAGING/postgres"
  elif [ -O "$STAGING/postgres" ] && [ ! -L "$STAGING/postgres" ]; then chmod 755 "$STAGING/postgres"
  elif [ "$(stat -c %a "$STAGING/postgres")" != 755 ]; then fail "S1 $STAGING/postgres must be mode 755"; fi
fi
chmod 700 "$STAGING" "$STAGING/secrets"
[ -d "$STAGING/src/.git" ] || git clone -q "$REPO_URL" "$STAGING/src"
disposable_checkout "$STAGING" "$STAGING/src" || fail "S1 unsafe staging checkout"
git -C "$STAGING/src" fetch -q origin
git -C "$STAGING/src" checkout -q --detach "$SHA"
[ "$(git -C "$STAGING/src" rev-parse HEAD)" = "$SHA" ] || fail "S1 checkout is not $SHA"
# Built from the commit's archive: file modes are git's (0644/0755), whatever the checkout's umask was.
local_docker image inspect "runout:$SHA" > /dev/null 2>&1 || git -c tar.umask=0022 -C "$STAGING/src" archive "$SHA" | local_docker build -q -t "runout:$SHA" - > /dev/null
local_path "$STAGING" "$STAGING/src/deploy/voyager/compose.yaml" || fail "S1 unsafe compose source"
cp "$STAGING/src/deploy/voyager/compose.yaml" "$STAGING/"
pass "S1 image runout:$SHA from GitHub"

# S2. Configuration: every key new, staging's alone.
if [ ! -f "$STAGING/runout.env" ]; then
  openssl rand -hex 32 | tr -d '\n' > "$STAGING/secrets/db_password"
  PW=$(cat "$STAGING/secrets/db_password")
  printf '%s\n' "SECRET_KEY_BASE=$(openssl rand -hex 64)" \
    "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY=$(openssl rand -hex 32)" \
    "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY=$(openssl rand -hex 32)" \
    "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT=$(openssl rand -hex 32)" \
    "DATABASE_URL=postgres://runout:$PW@db:5432/runout" "QUEUE_DATABASE_URL=postgres://runout:$PW@db:5432/runout_queue" \
    APP_ORIGIN=https://runout-staging.invalid NAVIDROME_INGESTION_ENABLED=true SPOTIFY_INGESTION_ENABLED=false > "$STAGING/runout.env"
  unset PW
  chmod 600 "$STAGING/runout.env" "$STAGING/secrets/db_password"
fi
printf '%s\n' RUNOUT_PROJECT=runout-staging "RUNOUT_DIR=$STAGING" "RUNOUT_TAG=$SHA" RUNOUT_PORT=3001 RUNOUT_ALIAS=runout-staging > "$STAGING/instance.env"
grep -q '^SPOTIFY_INGESTION_ENABLED=false' "$STAGING/runout.env" || fail "S2 staging's Spotify switch must be false"
local_docker network inspect runout-net > /dev/null 2>&1 || local_docker network create --internal runout-net > /dev/null
rcs config --quiet || fail "S2 compose configuration invalid"
pass "S2 configuration (new keys, Spotify off, no Spotify credentials)"

# S3. Start it.
# In proof mode rcs journals the full app and db IDs in .docker-resources after up.
rcs up -d
APP_CID=$(rcs ps -q --no-trunc app)
up() { [ "$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' -H 'Host: runout-staging:3000' http://127.0.0.1:3001/up)" = "200" ]; }
wait_for 300 10 "staging's app" up || fail "S3 /up did not answer 200 within 5 minutes"
[ "$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' -H 'Host: runout-staging:3000' http://127.0.0.1:3001/)" = "403" ] || fail "S3 / should answer 403 under an internal name"
pass "S3 staging up: /up 200, the web UI refused under an internal name"

runner() { rcs exec -T app bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }

# S4. An account and a token.
# The staging account by name: prove.sh adds synthetic accounts of its own beside it.
USER_ID=$(runner 'puts (User.find_by(display_name: "Staging") || User.create!(display_name: "Staging", reporting_timezone: "UTC")).id')
[[ "$USER_ID" =~ ^[0-9a-f-]{36}$ ]] || fail "S4 could not find or create the staging account"
[ "$(runner 'puts ListeningSource.where(provider: "spotify").count')" = "0" ] || fail "S4 staging has a Spotify source"
if [ ! -s "$STAGING/secrets/navidrome_token" ]; then
  rcs exec -T app bin/rails "navidrome:token[$USER_ID]" NAME=Voyager-staging 2> /dev/null | tail -n 1 > "$STAGING/secrets/navidrome_token"
  chmod 600 "$STAGING/secrets/navidrome_token"
fi
[ "$(rcs exec -T app bin/rails runner 'puts !!Navidrome::Token.source_for($stdin.read.strip)' < "$STAGING/secrets/navidrome_token" 2> /dev/null | tail -n 1)" = "true" ] ||
  fail "S4 the stored token is not valid"
runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: nil)' > /dev/null
pass "S4 account and Navidrome token (in $STAGING/secrets/navidrome_token, not shown)"

# S5 (yours) and S6, the test. STAGING_SYNTHETIC=1 (prove.sh, §4b) sends one synthetic scrobble with the
# staging token instead of waiting for Navidrome; cutover.sh freeze accepts only a real Navidrome play.
processed_since() { runner "puts ListenSubmission.where(user_id: \"$USER_ID\", state: \"processed\").where(\"received_at > ?\", Time.iso8601(\"$1\")).count"; }
# A count read back, as a positive number; an empty or failed query is never "some".
positive() { [[ "$1" =~ ^[1-9][0-9]*$ ]]; }
arrived_since() { positive "$(processed_since "$1")"; }
# The newest processed submission since a time: this run's (its id is kept in the state for a resumed run).
latest_processed_since() { runner "puts ListenSubmission.where(user_id: \"$USER_ID\", state: \"processed\").where(\"received_at > ?\", Time.iso8601(\"$1\")).order(:received_at, :id).last&.id"; }
S6_SINCE=$(now_utc)
S6_DB=$(runner 'puts ApplicationRecord.connection.select_value("select system_identifier::text from pg_control_system()")')
[[ "$S6_DB" =~ ^[0-9]+$ ]] || fail "S6 could not identify staging's database"
if [ "$(state_get s6_sha)" != "$SHA" ] || [ "$(state_get s6_db)" != "$S6_DB" ]; then
  state_set s6 ""
  state_set s6_submission ""
fi
if [ "${STAGING_SYNTHETIC:-0}" = 1 ]; then
  if [ -z "$(state_get s6)" ] || [ -z "$(state_get s6_submission)" ]; then
    HDR=$STAGING/secrets/navidrome_auth_header
    (umask 077 && printf 'Authorization: Token %s\n' "$(cat "$STAGING/secrets/navidrome_token")" > "$HDR")
    BODY=$(printf '{"listen_type":"single","payload":[{"listened_at":%s,"track_metadata":{"artist_name":"Staging Proof","track_name":"Synthetic %s","release_name":"Proof","additional_info":{"submission_client":"Runout proof","duration_ms":200000}}}]}' "$(date +%s)" "$(openssl rand -hex 4)")
    published_by "$APP_CID" 3001 || fail "S6 staging loopback publication was not verified"
    CODE=$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' -H 'Host: runout-staging:3000' -H "@$HDR" -H 'Content-Type: application/json' --data "$BODY" http://127.0.0.1:3001/api/listenbrainz/1/submit-listens)
    rm -f "$HDR"
    [ "$CODE" = 200 ] || fail "S6 the synthetic scrobble answered $CODE, not 200"
    wait_for 300 10 "the synthetic submission to be processed" arrived_since "$S6_SINCE" || fail "S6 the synthetic scrobble was not processed within 5 minutes"
    state_set s6_submission "$(latest_processed_since "$S6_SINCE")"
    state_set s6 synthetic
  fi
elif [ "$(state_get s6)" != navidrome ] || [ -z "$(state_get s6_submission)" ]; then
  cat << EOF

S5, in Navidrome (§3 S5): ND_LISTENBRAINZ_ENABLED: "true", ND_LISTENBRAINZ_BASEURL: "http://runout-staging:3000/api/listenbrainz/1/",
the network runout-net added; docker compose up -d there. In its UI, Personal, ListenBrainz on, paste: cat $STAGING/secrets/navidrome_token
S6: play a track past half its length (or 4 minutes), then stop. Waiting up to 30 minutes for it...
EOF
  wait_for 1800 30 "a processed Navidrome submission" arrived_since "$S6_SINCE" ||
    fail "S6 no Navidrome play arrived within 30 minutes (check Navidrome's log for 'Scrobbled')"
  state_set s6_submission "$(latest_processed_since "$S6_SINCE")"
  state_set s6 navidrome
fi
STATUS=$(runner "puts({ submissions: ListenSubmission.where(user_id: \"$USER_ID\").group(:state).count, plays: Scrobble.where(user_id: \"$USER_ID\", source: \"navidrome\").count, failed: ListenSubmission.where(state: %w[failed rejected]).count, polls: ListeningPoll.count }.to_json)")
log "  $STATUS"
# This run's submission, and a play for each listen in it: its observation (keyed by the listen's second,
# as Navidrome::Mapping keys it) linked to a play.
SUB_ID=$(state_get s6_submission)
[[ "$SUB_ID" =~ ^[1-9][0-9]*$ ]] || fail "S6 this run's submission wasn't recorded"
positive "$(runner "s = ListenSubmission.find($SUB_ID); ats = Array(JSON.parse(s.body)[\"payload\"]).map { _1[\"listened_at\"] }; obs = ListeningObservation.where(user_id: s.user_id, provider: \"navidrome\").where.not(scrobble_id: nil); puts(ats.any? && ats.all? { |at| obs.where(\"source_event_id LIKE ?\", \"#{at.to_i}:%\").exists? } ? ats.size : 0)")" ||
  fail "S6 this run's submission produced no play"
[ "$(runner 'puts ListenSubmission.where(state: %w[failed rejected]).count')" = "0" ] || fail "S6 a submission failed or was rejected"
[ "$(runner 'puts ListeningPoll.count')" = "0" ] || fail "S6 staging polled Spotify"
state_set s6_sha "$SHA"
state_set s6_db "$S6_DB"
pass "S6 a $(state_get s6) Navidrome scrobble became one play; no failure; Spotify untouched"

# Until the cutover: Navidrome keeps what it can't deliver and retries, so plays from now until C8 arrive in production.
runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: Time.current)' > /dev/null
pass "staging paused: Navidrome buffers new plays until C8"
