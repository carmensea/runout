#!/bin/bash
# Upgrade private Voyager production to a reviewed commit of main (docs/voyager-migration.md §6).
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
unset RUNOUT_TARGET
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

CHECK=0
SKIP_BACKUP=0
STEP=U1
while [ "$#" -gt 1 ]; do
  case "$1" in
    --check) CHECK=1 ;;
    --skip-backup) SKIP_BACKUP=1 ;;
    *) fail "U1 usage: upgrade.sh [--check | --skip-backup] <full SHA>" ;;
  esac
  shift
done
[ "$#" -eq 1 ] && [ "$((CHECK + SKIP_BACKUP))" -le 1 ] ||
  fail "U1 usage: upgrade.sh [--check | --skip-backup] <full SHA>"
SHA=${1,,}
INSTANCE=$PROD/instance.env
TMP=
PREVIOUS=
SWITCHED=0

production_compose() {
  compose_checked runout "$PROD" "$APP_PORT" 0 -f "$PROD/compose.yaml" --env-file "$INSTANCE" -- "$@"
}

start_app() { production_compose up -d --no-deps app < /dev/null > /dev/null 2>&1; }

wait_for_app() (
  export -f app_up
  export APP_PORT
  timeout 120 bash -c 'until app_up; do sleep 2; done' < /dev/null 2> /dev/null
)

app_image_is() {
  [ "$(local_docker container inspect --format '{{.Config.Image}}' runout-app-1 2> /dev/null)" = "runout:$1" ]
}

restore_instance() {
  TMP=$(mktemp "$INSTANCE.tmp.XXXXXXXX") &&
    cp -pT -- "$PREVIOUS" "$TMP" &&
    mv -T -- "$TMP" "$INSTANCE" &&
    TMP=
}

on_exit() {
  local status=$?
  trap - EXIT
  if [ -n "$TMP" ]; then rm -f -- "$TMP" || true; fi
  if [ "$status" -ne 0 ]; then
    if [ -z "$STOP_REASON" ]; then log "FAIL  $STEP interrupted or command failed (exit $status)"; fi
    if [ "$SWITCHED" -eq 1 ]; then
      log "To switch the app back as boss (review migration compatibility first, see §7):"
      printf 'cp -pT -- %q %q && env -i PATH="$PATH" HOME="$HOME" COMPOSE_DISABLE_ENV_FILE=1 docker --host unix:///var/run/docker.sock compose -f %q --env-file %q up -d --no-deps app < /dev/null\n' \
        "$PREVIOUS" "$INSTANCE" "$PROD/compose.yaml" "$INSTANCE"
    fi
  fi
  print_summary
  exit "$status"
}
trap on_exit EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[ "$(id -u)" -ne 0 ] && [ "$(id -un)" = boss ] || fail "U1 run as boss"
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || fail "U1 give the full 40-character SHA"
require git docker curl flock timeout
[ -f "$INSTANCE" ] && [ ! -L "$INSTANCE" ] && [ -r "$INSTANCE" ] || fail "U1 cannot read instance.env"
# Lock the instance directory so concurrent upgrades cannot race the tag switch.
exec {lock_fd}< "$PROD"
flock -n "$lock_fd" || fail "U1 another upgrade is running"
CURRENT=$(sed -n 's/^RUNOUT_TAG=//p' "$INSTANCE" 2> /dev/null) || fail "U1 cannot read RUNOUT_TAG"
[[ "$CURRENT" =~ ^[0-9a-f]{40}$ ]] || fail "U1 instance.env must have exactly one full SHA as RUNOUT_TAG"

if [ "$CHECK" -eq 1 ]; then
  log "U1 using cached origin/main for preflight"
else
  git -C "$SRC" fetch -q origin < /dev/null 2> /dev/null || fail "U1 could not fetch origin"
fi
[ "$(git -C "$SRC" cat-file -t "$SHA" 2> /dev/null)" = commit ] &&
  git -C "$SRC" merge-base --is-ancestor "$SHA" refs/remotes/origin/main 2> /dev/null ||
  fail "U1 target is not a commit on origin/main"
git -C "$SRC" merge-base --is-ancestor "$CURRENT" "$SHA" 2> /dev/null ||
  fail "U1 target is not a descendant of RUNOUT_TAG; see docs/voyager-migration.md §7 for rollback"
app_up 2> /dev/null || fail "U1 the current app did not answer /up"
app_image_is "$CURRENT" || fail "U1 the current app image does not match RUNOUT_TAG"

log "U1 $CURRENT → $SHA"
git -C "$SRC" log --oneline "$CURRENT..$SHA" || fail "U1 could not list commits"
ADDED=$(git -C "$SRC" diff --no-renames --name-only --diff-filter=A "$CURRENT" "$SHA" -- server/db/migrate server/db/queue_migrate) ||
  fail "U1 could not list added migrations"
MIGRATION_CHANGES=$(git -C "$SRC" diff --name-only "$CURRENT" "$SHA" -- server/db/migrate server/db/queue_migrate) ||
  fail "U1 could not check migration changes"
log "U1 added migrations:"
printf '%s\n' "${ADDED:-    none}"
pass "U1 preflight"
if [ "$CHECK" -eq 1 ]; then exit 0; fi
if [ "$SHA" = "$CURRENT" ]; then
  log "Already running $SHA"
  exit 0
fi

STEP=U2
if [ "$SKIP_BACKUP" -eq 1 ]; then
  skip "U2 BACKUP explicitly skipped (--skip-backup)"
else
  # Show only the backup job's own summary lines. Tool diagnostics may include connection details.
  BACKUP_STATUS=0
  BACKUP_OUTPUT=$(env -i PATH="$PATH" HOME="$HOME" "$PROD/run-backup.sh" < /dev/null 2>&1 |
    sed -n '/^backup: \(pg_amcheck clean$\|uploaded and confirmed backup\/\|OK \|FAILED at step: \)/p' | tail -n 3) ||
    BACKUP_STATUS=$?
  if [ -n "$BACKUP_OUTPUT" ]; then printf '%s\n' "$BACKUP_OUTPUT"; fi
  [ "$BACKUP_STATUS" -eq 0 ] && [[ "$BACKUP_OUTPUT" == *"backup: OK "* ]] ||
    fail "U2 backup did not complete successfully"
  pass "U2 backup completed and restore-checked"
fi

STEP=U3
git -C "$SRC" checkout -q --detach "$SHA" 2> /dev/null &&
  [ "$(git -C "$SRC" rev-parse HEAD)" = "$SHA" ] || fail "U3 could not check out $SHA"
if ! local_docker image inspect "runout:$SHA" > /dev/null 2>&1; then
  git -c tar.umask=0022 -C "$SRC" archive "$SHA" | local_docker build -q -t "runout:$SHA" - > /dev/null ||
    fail "U3 could not build the app image"
fi
if ! local_docker image inspect "runout-backup:$SHA" > /dev/null 2>&1; then
  git -c tar.umask=0022 -C "$SRC" archive "$SHA:deploy/backup" | local_docker build -q -t "runout-backup:$SHA" - > /dev/null ||
    fail "U3 could not build the backup image"
fi
local_docker image inspect "runout:$SHA" "runout-backup:$SHA" > /dev/null 2>&1 ||
  fail "U3 could not verify both images"
pass "U3 both images are available"

STEP=U4
PREVIOUS=$INSTANCE.prev-${CURRENT:0:12}
TMP=$(mktemp "$INSTANCE.tmp.XXXXXXXX") &&
  cp -pT -- "$INSTANCE" "$TMP" &&
  mv -T -- "$TMP" "$PREVIOUS" ||
  fail "U4 could not save the previous instance.env"
TMP=$(mktemp "$INSTANCE.tmp.XXXXXXXX") &&
  sed "s/^RUNOUT_TAG=.*/RUNOUT_TAG=$SHA/" "$PREVIOUS" > "$TMP" &&
  chown --reference="$PREVIOUS" "$TMP" &&
  chmod --reference="$PREVIOUS" "$TMP" ||
  fail "U4 could not prepare the new instance.env"
SWITCHED=1
mv -T -- "$TMP" "$INSTANCE" || fail "U4 could not replace instance.env"
TMP=
# bin/docker-entrypoint runs deploy:release (including db:prepare) before Puma.
start_app || fail "U4 could not start the new app"
pass "U4 switched RUNOUT_TAG and started the app"

STEP=U5
HEALTH_STATUS=0
wait_for_app || HEALTH_STATUS=$?
if [ "$HEALTH_STATUS" -ne 0 ]; then
  [ "$HEALTH_STATUS" -eq 124 ] || fail "U5 /up check failed to run"
  if [ -z "$MIGRATION_CHANGES" ] && app_image_is "$SHA"; then
    log "U5 /up timed out with no migration changes. Switching back to $CURRENT."
    if restore_instance && start_app && wait_for_app && app_image_is "$CURRENT"; then
      SWITCHED=0
      fail "U5 new app failed /up; automatically restored $CURRENT and verified /up"
    fi
    fail "U5 new app failed /up and automatic recovery did not verify"
  fi
  fail "U5 the new app did not answer /up within 120 seconds"
fi
app_image_is "$SHA" || fail "U5 the running app container does not use the new image tag"
STATS=$(production_compose exec -T app bin/rails runner '
  ActiveRecord::Base.logger = nil
  ActiveRecord::Base.transaction do
    ActiveRecord::Base.connection.execute("SET TRANSACTION READ ONLY")
    puts "Users: #{User.count}"
    puts "Latest play: #{Scrobble.maximum(:played_at)&.utc&.iso8601 || "none"}"
  end
' < /dev/null 2> /dev/null) || fail "U5 could not read user count and latest play time"
STATS_PATTERN='^Users: [0-9]+'$'\n''Latest play: (none|[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z)$'
[[ "$STATS" =~ $STATS_PATTERN ]] || fail "U5 unexpected Rails runner output"
printf '%s\n' "$STATS"
pass "U5 $SHA answers /up and the database checks passed"
