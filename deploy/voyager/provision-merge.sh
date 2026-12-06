#!/bin/bash
# The private Railway maintenance service rollback.sh merges through (docs/voyager-migration.md §7 R2), in
# production's Railway project: approved with Gate A2. Run once by boss on Voyager, after prepare.sh, before
# `cutover.sh a0`. Resumable.
#
#   provision-merge.sh
#
# Creates the service `runout-merge` (never adopts one it didn't create: a service made elsewhere could carry a
# pre-deploy or start command) and pins it in cutover.conf only once every check below has passed; gives it the app's
# database URLs and its four keys (copied over stdin, never shown) with every switch false; uploads the release
# in cutover.conf with `sleep` as PID 1 (no web, no jobs, no migrations, no domain); checks it. Changes nothing
# else on Railway: not the app, not Postgres, not the backup service, not a domain.
set +x
set -euo pipefail
[ -z "${RUNOUT_TARGET:-}" ] || { echo "$(basename "$0") takes no target profile: unset RUNOUT_TARGET" >&2; exit 2; }
[ "$(id -un)" != agent ] || { echo "provision-merge.sh is run by boss, not by the development agent" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

CONF=$PROD/cutover.conf
STATE=$STATE_FILE
SRC=$PROD/src
NAME=runout-merge
KEYS=(SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT)
COPIED=(DATABASE_URL "${KEYS[@]}")
OPTIONAL=(QUEUE_DATABASE_URL) # copied when the app has it (otherwise Rails derives runout_queue from DATABASE_URL)
SWITCHES_OFF=(SPOTIFY_INGESTION_ENABLED LISTENBRAINZ_INGESTION_ENABLED NAVIDROME_INGESTION_ENABLED LASTFM_HISTORY_STORAGE_ENABLED
  LASTFM_SYNC_ENABLED LASTFM_SYNC_AUTOMATIC METADATA_ENRICHMENT_ENABLED LASTFM_LOVED_IMPORT_ENABLED CATALOGUE_DECISIONS_ENABLED
  RUNOUT_PASSKEYS_ENABLED)
JOURNAL=$PROD/migration/merge-service.created
instance_paths "$PROD" "$CONF" "$STATE" "$STATE.lock" "$SRC" "$JOURNAL" || exit 2
local_path "$PROD" "$CONF" && [ -f "$CONF" ] || { echo "Missing $CONF: run prepare.sh first." >&2; exit 1; }
# shellcheck source=/dev/null
. "$CONF"
trap 'print_summary; [ -z "${STOP_REASON:-}" ] || echo "STOPPED: $STOP_REASON. Fix it and run again."' EXIT
require railway python3 git sha256sum
lock_state
! grep -qs '^done_' "$STATE" || fail "cutover has started ($STATE has done steps): provision before A0"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || fail "cutover.conf has no release SHA"
if [ -n "${RAILWAY_MERGE_SERVICE:-}" ]; then trap - EXIT; echo "cutover.conf already pins RAILWAY_MERGE_SERVICE: done before, nothing to do"; exit 0; fi
for v in RAILWAY_PROJECT_ID RAILWAY_ENVIRONMENT RAILWAY_APP_SERVICE RAILWAY_DB_SERVICE RAILWAY_BACKUP_SERVICE; do
  uuid "${!v:-}" || fail "cutover.conf has no $v"
done
[[ "$RAILWAY_PROJECT_NAME" != runout-proof-* ]] || fail "cutover.conf names a proof project"
railway_local_link "$RAILWAY_LINK_DIR" "$RAILWAY_PROJECT_ID" "$RAILWAY_ENVIRONMENT" > /dev/null ||
  fail "$RAILWAY_LINK_DIR is not linked to the pinned project and environment"

# --- the service: found by name, or created; then pinned ---
status_json() { (cd "$RAILWAY_LINK_DIR" && railway_clean status --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --json); }
status=$(status_json) || fail "railway status failed"
[ "$(json_project_name <<< "$status")" = "$RAILWAY_PROJECT_NAME" ] || fail "the linked project is not $RAILWAY_PROJECT_NAME"
id=$(railway_service_id "$NAME" <<< "$status") || id=""
created=$(cat "$JOURNAL" 2> /dev/null || true)
if [ -n "$created" ]; then
  [ "$id" = "$created" ] || fail "this script created $NAME as $created, but Railway's $NAME is '${id:-missing}'"
elif [ -n "$id" ]; then
  fail "a service named $NAME exists that this script didn't create: delete it in Railway's dashboard, then run again"
else
  (cd "$RAILWAY_LINK_DIR" && railway_clean add --service "$NAME" > /dev/null 2>&1) || fail "railway add --service $NAME failed"
  status=$(status_json) || fail "railway status failed"
  id=$(railway_service_id "$NAME" <<< "$status") || id=""
  uuid "$id" || fail "no single Railway service named $NAME after creating it"
  (umask 077 && printf '%s\n' "$id" > "$JOURNAL")
fi
uuid "$id" || fail "no single Railway service named $NAME"
for v in RAILWAY_APP_SERVICE RAILWAY_DB_SERVICE RAILWAY_BACKUP_SERVICE RAILWAY_WORKER_SERVICE; do
  [ "$id" != "${!v:-}" ] || fail "$NAME has the same ID as $v"
done
# Pinned in memory for lib.sh's checked wrappers; written to cutover.conf only at the end.
RAILWAY_MERGE_SERVICE=$id
railway_status > /dev/null || fail "Railway status does not match the pinned project, environment and services"
pass "service $NAME (${id:0:8}…), created by this script"

# --- variables: the app's database URLs and keys through stdin, every switch false, the maintenance Dockerfile ---
merge_vars_ok() {
  python3 -c '
import json, sys
app, merge = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
copied, switches, optional = sys.argv[3].split(), sys.argv[4].split(), sys.argv[5].split()
bad = [k for k in copied if not app.get(k) or merge.get(k) != app[k]]
bad += [k for k in optional if merge.get(k) != app.get(k)]
bad += [k for k in switches if merge.get(k) != "false"]
bad += [k for k in merge if k.startswith(("SPOTIFY_CLIENT", "LASTFM_API", "LASTFM_SHARED", "LISTENBRAINZ_TOKEN", "MUSICBRAINZ"))]
bad += [] if merge.get("RAILWAY_DOCKERFILE_PATH") == "Dockerfile.merge" else ["RAILWAY_DOCKERFILE_PATH"]
if bad: print("not as required: " + ", ".join(bad), file=sys.stderr); sys.exit(1)' \
    <(rw_vars_json "$RAILWAY_APP_SERVICE") <(rw_vars_json "$RAILWAY_MERGE_SERVICE") "${COPIED[*]}" "${SWITCHES_OFF[*]}" "${OPTIONAL[*]}"
}
if ! merge_vars_ok 2> /dev/null; then
  app_has() { rw_vars_json "$RAILWAY_APP_SERVICE" | python3 -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get(sys.argv[1]) else 1)' "$1"; }
  copy=("${COPIED[@]}")
  for k in "${OPTIONAL[@]}"; do if app_has "$k"; then copy+=("$k"); fi; done
  for k in "${copy[@]}"; do
    rw_vars_json "$RAILWAY_APP_SERVICE" | python3 -c 'import json,sys; v=json.load(sys.stdin).get(sys.argv[1]); sys.exit(1) if not v else sys.stdout.write(v)' "$k" |
      rw_set "$RAILWAY_MERGE_SERVICE" "$k" --stdin --skip-deploys > /dev/null 2>&1 || fail "could not copy $k to $NAME"
  done
  offs=()
  for v in "${SWITCHES_OFF[@]}"; do offs+=("$v=false"); done
  rw_set "$RAILWAY_MERGE_SERVICE" --skip-deploys RAILWAY_DOCKERFILE_PATH=Dockerfile.merge "${offs[@]}" > /dev/null 2>&1 ||
    fail "could not set $NAME's switches"
fi
merge_vars_ok || fail "$NAME's variables are not as required (names above)"
pass "variables: the app's database URLs and four keys (unseen), every switch false, no provider credential"

# --- the release with sleep as PID 1 ---
deployed() { [ "$(railway_release_revision "$RAILWAY_MERGE_SERVICE")" = "$SHA" ]; }
# Variables reach a container only on deploy, and an earlier attempt may have changed them before stopping:
# every run that gets here (none is pinned yet) uploads afresh, whatever runs now.
{
  [ "$(git -C "$SRC" rev-parse --verify -q "$SHA^{commit}")" = "$SHA" ] || fail "$SRC lacks $SHA"
  payload=$(mktemp -d)
  trap 'rm -rf "$payload"; print_summary; [ -z "${STOP_REASON:-}" ] || echo "STOPPED: $STOP_REASON. Fix it and run again."' EXIT
  git -c tar.umask=0022 -C "$SRC" archive "$SHA" | (umask 022 && tar -xf - -C "$payload") || fail "could not extract $SHA"
  (umask 022 && printf '%s\n' "$SHA" > "$payload/server/REVISION" &&
    { cat "$payload/Dockerfile" && printf '\nCMD ["sleep", "infinity"]\n'; } > "$payload/Dockerfile.merge") ||
    fail "could not prepare the maintenance image"
  rw up "$payload" --path-as-root --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" \
    --service "$RAILWAY_MERGE_SERVICE" --ci 2>&1 | tail -n 5 || fail "railway up failed"
  wait_for 900 20 "$NAME to run $SHA" deployed || fail "$NAME does not run $SHA within 15 minutes"
}
[ "$(rw_ssh "$RAILWAY_MERGE_SERVICE" cat /proc/1/comm | tr -d '\r' | tail -n 1)" = sleep ] || fail "$NAME's PID 1 is not sleep"
[ "$(rw_ssh "$RAILWAY_MERGE_SERVICE" cat /rails/REVISION | tr -d '\r' | tail -n 1)" = "$SHA" ] || fail "$NAME's /rails/REVISION is not $SHA"
rw_ssh "$RAILWAY_MERGE_SERVICE" bin/rails -T archive 2> /dev/null | grep -q "archive:merge_since" || fail "$NAME has no archive:merge_since"
# The running container reaches exactly the pinned database (rollback.sh checks the same before a merge).
# Retried: until the new deployment replaces the old container, an earlier one may still answer.
ident=""
merge_db_ok() {
  ident=$(printf '%s\n' 'c = ActiveRecord::Base.connection; puts [c.select_value("select current_database()"), c.select_value("select system_identifier::text from pg_control_system()")].join(" ")' |
    rw_ssh "$RAILWAY_MERGE_SERVICE" bin/rails runner - 2> /dev/null | tr -d '\r' | tail -n 1) || ident=""
  [ "$ident" = "$RAILWAY_DATABASE $RAILWAY_DB_SYSTEM_ID" ]
}
wait_for 600 20 "$NAME to reach the pinned database" merge_db_ok ||
  fail "$NAME's database is '${ident:-unreadable}', not $RAILWAY_DATABASE on cluster $RAILWAY_DB_SYSTEM_ID"
# Railway injects RAILWAY_PUBLIC_DOMAIN only into a service that has a public domain.
rw_vars_json "$RAILWAY_MERGE_SERVICE" | python3 -c 'import json,sys; sys.exit(1 if json.load(sys.stdin).get("RAILWAY_PUBLIC_DOMAIN") else 0)' ||
  fail "$NAME has a public domain: remove it in the dashboard (Settings, Networking)"
pass "$NAME runs ${SHA:0:12} with sleep as PID 1, reaches the pinned database, has archive:merge_since and no domain"

grep -qx "RAILWAY_MERGE_SERVICE=''" "$CONF" || fail "cutover.conf's RAILWAY_MERGE_SERVICE line is not the empty one prepare.sh wrote"
sed -i "s/^RAILWAY_MERGE_SERVICE=''\$/RAILWAY_MERGE_SERVICE='$id'/" "$CONF"
grep -qx "RAILWAY_MERGE_SERVICE='$id'" "$CONF" || fail "could not pin $NAME in cutover.conf"
pass "pinned in cutover.conf"
STOP_REASON=""
