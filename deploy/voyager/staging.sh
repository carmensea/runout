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
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

SHA=${1:?usage: staging.sh <full SHA>}
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "give the full 40-character SHA" >&2; exit 2; }
STATE=$STAGING/state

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
mkdir -p "$STAGING/secrets"
chmod 700 "$STAGING" "$STAGING/secrets"
[ -d "$STAGING/src" ] || git clone -q "$REPO_URL" "$STAGING/src"
git -C "$STAGING/src" fetch -q origin
git -C "$STAGING/src" checkout -q --detach "$SHA"
[ "$(git -C "$STAGING/src" rev-parse HEAD)" = "$SHA" ] || fail "S1 checkout is not $SHA"
docker image inspect "runout:$SHA" > /dev/null 2>&1 || docker build -q -t "runout:$SHA" "$STAGING/src" > /dev/null
cp "$STAGING/src/deploy/voyager/compose.yaml" "$STAGING/"
pass "S1 image runout:$SHA from GitHub"

# S2. Configuration: every key new, staging's alone.
if [ ! -f "$STAGING/runout.env" ]; then
  printf '%s\n' RUNOUT_PROJECT=runout-staging "RUNOUT_DIR=$STAGING" "RUNOUT_TAG=$SHA" RUNOUT_PORT=3001 RUNOUT_ALIAS=runout-staging > "$STAGING/instance.env"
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
sed -i "s/^RUNOUT_TAG=.*/RUNOUT_TAG=$SHA/" "$STAGING/instance.env"
grep -q '^SPOTIFY_INGESTION_ENABLED=false' "$STAGING/runout.env" || fail "S2 staging's Spotify switch must be false"
docker network inspect runout-net > /dev/null 2>&1 || docker network create --internal runout-net > /dev/null
rcs config --quiet || fail "S2 compose configuration invalid"
pass "S2 configuration (new keys, Spotify off, no Spotify credentials)"

# S3. Start it.
rcs up -d
up() { [ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: runout-staging:3000' http://127.0.0.1:3001/up)" = "200" ]; }
wait_for 300 10 "staging's app" up || fail "S3 /up did not answer 200 within 5 minutes"
[ "$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: runout-staging:3000' http://127.0.0.1:3001/)" = "403" ] || fail "S3 / should answer 403 under an internal name"
pass "S3 staging up: /up 200, the web UI refused under an internal name"

runner() { rcs exec -T app bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }

# S4. An account and a token.
USER_ID=$(runner 'puts (User.first || User.create!(display_name: "Staging", reporting_timezone: "UTC")).id')
[ "$(runner 'puts ListeningSource.where(provider: "spotify").count')" = "0" ] || fail "S4 staging has a Spotify source"
if [ ! -s "$STAGING/secrets/navidrome_token" ]; then
  rcs exec -T app bin/rails "navidrome:token[$USER_ID]" NAME=Voyager-staging 2> /dev/null | tail -n 1 > "$STAGING/secrets/navidrome_token"
  chmod 600 "$STAGING/secrets/navidrome_token"
fi
[ "$(rcs exec -T app bin/rails runner 'puts !!Navidrome::Token.source_for($stdin.read.strip)' < "$STAGING/secrets/navidrome_token" 2> /dev/null | tail -n 1)" = "true" ] ||
  fail "S4 the stored token is not valid"
runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: nil)' > /dev/null
pass "S4 account and Navidrome token (in $STAGING/secrets/navidrome_token, not shown)"

# S5 (yours) and S6, the test.
if [ "$(runner 'puts ListenSubmission.where(state: "processed").count')" = "0" ]; then
  cat << EOF

S5, in Navidrome (§3 S5): ND_LISTENBRAINZ_ENABLED: "true", ND_LISTENBRAINZ_BASEURL: "http://runout-staging:3000/api/listenbrainz/1/",
the network runout-net added; docker compose up -d there. In its UI, Personal, ListenBrainz on, paste: cat $STAGING/secrets/navidrome_token
S6: play a track past half its length (or 4 minutes), then stop. Waiting up to 30 minutes for it...
EOF
  wait_for 1800 30 "a processed Navidrome submission" sh -c "[ \"\$(docker compose -f $STAGING/compose.yaml --env-file $STAGING/instance.env exec -T app bin/rails runner 'puts ListenSubmission.where(state: \"processed\").count' 2> /dev/null | tail -n 1)\" != 0 ]" ||
    fail "S6 no Navidrome play arrived within 30 minutes (check Navidrome's log for 'Scrobbled')"
fi
STATUS=$(runner 'puts({ submissions: ListenSubmission.group(:state).count, plays: Scrobble.where(source: "navidrome").count, failed: ListenSubmission.where(state: %w[failed rejected]).count, polls: ListeningPoll.count }.to_json)')
log "  $STATUS"
[ "$(runner 'puts Scrobble.where(source: "navidrome").count')" != "0" ] || fail "S6 the submission produced no play"
[ "$(runner 'puts ListenSubmission.where(state: %w[failed rejected]).count')" = "0" ] || fail "S6 a submission failed or was rejected"
[ "$(runner 'puts ListeningPoll.count')" = "0" ] || fail "S6 staging polled Spotify"
pass "S6 a real Navidrome scrobble became one play; no failure; Spotify untouched"

# Until the cutover: Navidrome keeps what it can't deliver and retries, so plays from now until C8 arrive in production.
runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: Time.current)' > /dev/null
pass "staging paused: Navidrome buffers new plays until C8"
