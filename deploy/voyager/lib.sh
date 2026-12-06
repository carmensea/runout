#!/bin/bash
# Shared by the Voyager migration scripts (docs/voyager-migration.md §9). Sourced, never run. Run by
# boss on Voyager. Nothing here prints a secret: values from Railway go straight into 0600 files, and
# only names, counts, times and hashes are shown.
#
# Target profile (docs/voyager-migration.md §4b). Production uses pins in cutover.conf. With RUNOUT_TARGET=<file> (boss, 0600) they act on the disposable environment the
# file describes and nothing else: the one Railway project prove.sh created and recorded (its ID and its
# runout-proof-* name), and paths under PROOF_ROOT only. Every Railway call runs inside the profile's own
# link directory, after `railway status --json` there names exactly that project, with the environment
# and service always explicit and the project too where the CLI accepts it. Every compose action first
# checks the effective configuration (project name, mounts under the root, networks, loopback-only port).
# shellcheck disable=SC2034  # variables used by the sourcing scripts

set -euo pipefail
umask 077

# --- production defaults ---
TARGET_MODE=production
PROD=/srv/services/runout
STAGING=/srv/services/runout-staging
REHEARSAL=/srv/services/runout-rehearsal
SRC=""
STATE_FILE=""
MIGRATION=""
REHEARSAL_RESULT=""
APP_PORT=3000
TS_SERVE_PORT=443
QUIET_SECONDS=600
STOP_CHECK_SECONDS=360
REPO_URL=https://github.com/carmensea/runout.git
RAILWAY_PROJECT_ID=""
RAILWAY_ENVIRONMENT=""
RAILWAY_APP_SERVICE=runout
RAILWAY_DB_SERVICE=Postgres
RAILWAY_BACKUP_SERVICE=backup
RAILWAY_LINK_DIR=""
RAILWAY_DATABASE=runout
RAILWAY_PROJECT_NAME=""
PROOF_ROOT=""
EXPECT_COMPOSE_PROJECT=runout
PROFILE_PUBLIC_HOST=unset

LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
local_path() { python3 "$LIB_DIR/proof/local_check.py" path "$@"; }

RUNOUT_TARGET=${RUNOUT_TARGET:-}
if [ -n "$RUNOUT_TARGET" ]; then
  local_path /srv/services/runout-proof "$RUNOUT_TARGET" && [ -f "$RUNOUT_TARGET" ] || { echo "REFUSED: target profile $RUNOUT_TARGET not found" >&2; exit 2; }
  [ "$(stat -c '%U %a' "$RUNOUT_TARGET")" = "$(id -un) 600" ] || { echo "REFUSED: $RUNOUT_TARGET must be $(id -un)'s, mode 600" >&2; exit 2; }
  # shellcheck source=/dev/null
  . "$RUNOUT_TARGET"
  [ "$TARGET_MODE" = proof ] || { echo "REFUSED: a target profile must set TARGET_MODE=proof (production needs no profile)" >&2; exit 2; }
fi
SRC=${SRC:-$PROD/src}
STATE_FILE=${STATE_FILE:-$PROD/cutover.state}
MIGRATION=${MIGRATION:-$PROD/migration}
REHEARSAL_RESULT=${REHEARSAL_RESULT:-$MIGRATION/rehearsal.result}

proof_mode() { [ "$TARGET_MODE" = proof ]; }

instance_paths() {
  local root=$1 d
  local_path "$root" "$root" || return
  shift
  for d in "$@"; do local_path "$root" "$d" || return; done
}
# The proof lock serializes the parent and its staging/cutover subprocesses.
proof_path_entry() {
  local path=$1 root=$PROOF_PATH_ROOT identity
  if [[ "$path" == "$STAGING" || "$path" == "$STAGING/"* ]]; then root=$STAGING; fi
  local_path "$root" "$path" && identity=$(stat -c '%d %i' -- "$path") || return 1
  printf '%s %s %s\n' "$PROOF_GENERATION" "$identity" "$path"
}

proof_path_record() {
  local entry
  local_path "$PROOF_PATH_ROOT" "$PROOF_PATH_ROOT/paths.journal" &&
    entry=$(proof_path_entry "$1") &&
    printf '%s\n' "$entry" >> "$PROOF_PATH_ROOT/paths.journal"
}

proof_path_owned() {
  local entry
  local_path "$PROOF_PATH_ROOT" "$PROOF_PATH_ROOT/paths.journal" &&
    entry=$(proof_path_entry "$1") &&
    [ "$(proof_path_journaled "$1")" = "$entry" ]
}

proof_path_journaled() {
  local_path "$PROOF_PATH_ROOT" "$PROOF_PATH_ROOT/paths.journal" &&
    awk -v generation="$PROOF_GENERATION" -v path="$1" '
      $1 == generation && $4 == path { entry = $0 }
      END { if (entry == "") exit 1; print entry }
    ' "$PROOF_PATH_ROOT/paths.journal"
}

proof_dir() {
  local dir=$1
  if [ -e "$dir" ] || [ -L "$dir" ]; then
    [ -d "$dir" ] && proof_path_owned "$dir"
  else
    local root=$PROOF_PATH_ROOT
    if [[ "$dir" == "$STAGING" || "$dir" == "$STAGING/"* ]]; then root=$STAGING; fi
    local_path "$root" "$dir" && mkdir -m 700 -- "$dir" && proof_path_record "$dir"
  fi
}

# A database directory the postgres container's user can enter. lib.sh's umask makes new directories 0700,
# which postgres (uid 999) can't traverse; the cluster directory it creates inside stays 0700 and its own.
pg_dir() { proof_dir "$1" && chmod 755 -- "$1"; }

proof_first_run() {
  local root=$1 staging=$2 project current
  python3 "$LIB_DIR/proof/local_check.py" clean-slate "$root" "$staging" || return 1
  for project in runout-staging runout-proof runout-proof-offline; do
    current=$(proof_inventory "$project") && [ -z "$current" ] || return 1
  done
}

proof_keys_create() (
  set -o noclobber
  umask 077
  local key value
  for key in SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT; do
    if [ "$key" = SECRET_KEY_BASE ]; then value=$(openssl rand -hex 64) || exit 1
    else value=$(openssl rand -hex 32) || exit 1; fi
    printf '%s=%s\n' "$key" "$value" || exit 1
  done > "$1"
)

published_by() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] &&
    local_docker port "$1" 3000/tcp | grep -Fxq "127.0.0.1:$2"
}

disposable_checkout() {
  local root=$1 src=$2
  local_path "$root" "$src/.git" || return 1
  [ -d "$src/.git" ] &&
    [ "$(git -C "$src" rev-parse --absolute-git-dir)" = "$src/.git" ] &&
    [ "$(git -C "$src" rev-parse --show-toplevel)" = "$src" ]
}

disposable_env() {
  local dir=$1 kind=$2 nav=false
  local switches=(SPOTIFY_INGESTION_ENABLED)
  case "$kind" in
    staging) nav=true ;;
    proof|offline)
      switches+=(LISTENBRAINZ_INGESTION_ENABLED LASTFM_HISTORY_STORAGE_ENABLED LASTFM_SYNC_ENABLED
        LASTFM_SYNC_AUTOMATIC METADATA_ENRICHMENT_ENABLED LASTFM_LOVED_IMPORT_ENABLED CATALOGUE_DECISIONS_ENABLED RUNOUT_PASSKEYS_ENABLED)
      # Phase e deliberately enables inbound Navidrome before it submits the test events.
      if [ "$kind" = proof ] && [ -f "$dir/.proof-navidrome" ]; then nav=either; fi
      ;;
  esac
  python3 "$LIB_DIR/proof/local_check.py" env "$dir" "https://runout-$kind.invalid" "$nav" "${switches[@]}"
}

# A proof profile that could reach production is refused before anything runs.
if proof_mode; then
  refuse() { echo "REFUSED (proof profile $RUNOUT_TARGET): $*" >&2; exit 2; }
  for v in RAILWAY_PROJECT_ID RAILWAY_PROJECT_NAME RAILWAY_ENVIRONMENT RAILWAY_LINK_DIR PROOF_ROOT; do
    [ -n "${!v}" ] || refuse "$v is empty"
  done
  [[ "$RAILWAY_PROJECT_NAME" =~ ^runout-proof-[0-9a-z-]+$ ]] || refuse "the Railway project's name is not runout-proof-*"
  [[ "$PROOF_ROOT" =~ ^/srv/services/runout-proof(/|$) ]] || refuse "PROOF_ROOT must be /srv/services/runout-proof or under it"
  # Every path the scripts write to resolves under the disposable root; staging is never production's.
  instance_paths /srv/services/runout-proof "$PROOF_ROOT" || refuse "invalid proof root"
  instance_paths "$PROOF_ROOT" "$PROD" "$SRC" "$STATE_FILE" "$STATE_FILE.lock" "$MIGRATION" \
    "$REHEARSAL_RESULT" "$RAILWAY_LINK_DIR" "$REHEARSAL" "$PROD/instance.env" "$PROD/runout.env" \
    "$PROD/.proof-navidrome" || refuse "invalid proof path"
  [ "$STAGING" = /srv/services/runout-staging ] && local_path "$STAGING" "$STAGING" || refuse "invalid staging root"
  [ "$PROFILE_PUBLIC_HOST" = "" ] || refuse "PROFILE_PUBLIC_HOST must be empty: proof mode has no public hostname"
  [ "$APP_PORT" != 3000 ] || refuse "APP_PORT 3000 is production's"
  [ "$EXPECT_COMPOSE_PROJECT" != runout ] || refuse "the compose project 'runout' is production's"
  if [ -f "$PROD/instance.env" ]; then
    grep -qx "RUNOUT_PROJECT=$EXPECT_COMPOSE_PROJECT" "$PROD/instance.env" || refuse "$PROD/instance.env is not compose project $EXPECT_COMPOSE_PROJECT"
    grep -qx "RUNOUT_PORT=$APP_PORT" "$PROD/instance.env" || refuse "$PROD/instance.env does not publish port $APP_PORT"
  fi
  unset v d
fi

# Clear daemon overrides and pin every command to the verified default socket.
local_docker() {
  local context endpoint
  context=$(env -i PATH="$PATH" HOME="$HOME" docker context show) || return 96
  endpoint=$(env -i PATH="$PATH" HOME="$HOME" docker context inspect default --format '{{.Endpoints.docker.Host}}') || return 96
  if [ "$context" != default ] || [ "$endpoint" != unix:///var/run/docker.sock ]; then
    echo "REFUSED: Docker must use the default local socket" >&2
    return 96
  fi
  env -i PATH="$PATH" HOME="$HOME" COMPOSE_DISABLE_ENV_FILE=1 docker --host unix:///var/run/docker.sock "$@"
}
compose() { local_docker compose "$@"; }
# Checks the effective configuration before acting on it (proof/compose_check.py), every time:
# compose_checked <project> <root> <port or ""> <offline 0|1> <-f/--env-file arguments...> -- <action...>
compose_checked() {
  local project=$1 root=$2 port=$3 offline=$4 files=() problems extra=() path config_file=0
  shift 4
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do files+=("$1"); shift; done
  shift
  [ -n "$port" ] && extra+=(--port "$port")
  if [[ "$project" == runout-staging || "$project" == runout-rehearsal ]]; then
    [ "$(local_docker network inspect --format '{{.Internal}}' runout-net)" = true ] || return 96
  fi
  if [ "$project" = runout-proof ]; then extra+=(--networks db,egress); fi
  [ "$offline" = 1 ] && extra+=(--offline)
  local_path "$root" "$root" || return 96
  for path in "${files[@]}"; do
    case "$path" in
      -f) config_file=1; continue ;;
      --env-file) continue ;;
    esac
    local_path "$root" "$path" || return 96
    if [ "$config_file" = 1 ]; then
      python3 "$LIB_DIR/proof/local_check.py" compose "$path" || return 96
      config_file=0
    fi
  done
  if ! problems=$(compose "${files[@]}" config --no-env-resolution --format json 2> /dev/null |
    python3 "$LIB_DIR/proof/compose_check.py" --project "$project" --root "$root" "${extra[@]}"); then
    echo "REFUSED: the compose configuration is not the expected disposable one: ${problems:-unreadable}" >&2
    return 96
  fi
  if [ -n "${PROOF_GENERATION:-}" ] && [[ "$project" == runout-proof* || "$project" == runout-staging ]]; then
    proof_compose "$project" "$root" "${#files[@]}" "${files[@]}" "$@"
  else
    compose "${files[@]}" "$@"
  fi
}

# Inventory entries are type and immutable ID (the volume name is Docker's volume ID).
proof_inventory() {
  local label="label=com.docker.compose.project=$1" entries
  entries=$(local_docker ps -aq --no-trunc --filter "$label") || return 1
  if [ -n "$entries" ]; then sed 's/^/container /' <<< "$entries"; fi
  entries=$(local_docker volume ls -q --filter "$label") || return 1
  if [ -n "$entries" ]; then sed 's/^/volume /' <<< "$entries"; fi
  entries=$(local_docker network ls -q --no-trunc --filter "$label") || return 1
  if [ -n "$entries" ]; then sed 's/^/network /' <<< "$entries"; fi
  return 0
}

proof_owned_inventory() {
  local project=$1 record=$2 current entry
  local_path "$(dirname "$record")" "$record" || return 1
  current=$(proof_inventory "$project") || return 1
  while IFS= read -r entry; do
    [ -z "$entry" ] || grep -Fxq "$PROOF_GENERATION $entry" "$record" || return 1
  done <<< "$current"
  printf '%s\n' "$current"
}

proof_compose() {
  local project=$1 root=$2 n=$3 files=() status=0 current entry
  shift 3
  files=("${@:1:n}")
  shift "$n"
  proof_path_owned "$root" || return 96
  local record=$root/.docker-resources
  proof_owned_inventory "$project" "$record" > /dev/null ||
    { echo "REFUSED: unrecorded Docker resources or inventory failure for $project" >&2; return 96; }
  compose "${files[@]}" "$@" || status=$?
  case "$1" in
    up|run)
      current=$(proof_inventory "$project") || return 96
      touch "$record" || return 96
      while IFS= read -r entry; do
        [ -n "$entry" ] || continue
        grep -Fxq "$PROOF_GENERATION $entry" "$record" ||
          printf '%s %s\n' "$PROOF_GENERATION" "$entry" >> "$record" || return 96
      done <<< "$current"
      ;;
  esac
  return "$status"
}

proof_remove_resources() {
  local project=$1 root=$2 entries kind id label template remaining
  entries=$(proof_owned_inventory "$project" "$root/.docker-resources") || return 1
  while read -r kind id; do
    case "$kind" in
      '') continue ;;
      container) template='{{index .Config.Labels "com.docker.compose.project"}}' ;;
      volume|network) template='{{index .Labels "com.docker.compose.project"}}' ;;
      *) return 1 ;;
    esac
    label=$(local_docker "$kind" inspect --format "$template" "$id") || return 1
    [ "$label" = "$project" ] || return 1
    if [ "$kind" = container ]; then
      local_docker container rm -f "$id" > /dev/null || return 1
    else
      local_docker "$kind" rm "$id" > /dev/null || return 1
    fi
  done <<< "$entries"
  remaining=$(proof_inventory "$project") && [ -z "$remaining" ]
}

# The instance these scripts act on (production, or the profile's disposable one), with the public
# tunnel's override once it has been put in place (§2.5); `up` still starts the tunnel only when named.
rc() {
  local files=(-f "$PROD/compose.yaml")
  [ -f "$PROD/public-tunnel.yml" ] && files+=(-f "$PROD/public-tunnel.yml")
  if proof_mode; then
    proof_path_owned "$PROD" && proof_path_owned "$PROD/secrets" && proof_path_owned "$PROD/postgres" || return 96
    instance_paths "$PROD" "$PROD/secrets/db_password" "$PROD/.proof-navidrome" || return 96
    disposable_env "$PROD" proof || return 96
    [ ! -e "$PROD/spotify.env" ] && [ ! -L "$PROD/spotify.env" ] &&
      [ ! -e "$PROD/backup.env" ] && [ ! -L "$PROD/backup.env" ] || return 96
    compose_checked "$EXPECT_COMPOSE_PROJECT" "$PROD" "$APP_PORT" 0 "${files[@]}" --env-file "$PROD/instance.env" -- "$@"
  else
    compose_checked runout "$PROD" 3000 0 "${files[@]}" --env-file "$PROD/instance.env" -- "$@"
  fi
}
# Staging always uses the disposable preflight.
rcs() {
  if [ -n "${PROOF_GENERATION:-}" ]; then
    proof_path_owned "$STAGING" && proof_path_owned "$STAGING/secrets" &&
      proof_path_owned "$STAGING/postgres" || return 96
  fi
  instance_paths "$STAGING" "$STAGING/runout.env" "$STAGING/secrets/db_password" || return 96
  [ ! -e "$STAGING/backup.env" ] && [ ! -L "$STAGING/backup.env" ] || return 96
  disposable_env "$STAGING" staging || return 96
  [ ! -e "$STAGING/spotify.env" ] && [ ! -L "$STAGING/spotify.env" ] || return 96
  compose_checked runout-staging "$STAGING" 3001 0 -f "$STAGING/compose.yaml" --env-file "$STAGING/instance.env" -- "$@"
}
rcr() {
  compose_checked runout-rehearsal "$REHEARSAL" 3002 0 -f "$REHEARSAL/compose.yaml" --env-file "$REHEARSAL/instance.env" -- "$@"
}

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log()  { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
pass() { log "PASS  $*"; SUMMARY+=("PASS  $*"); }
# A step that can't be truly exercised here: never a silent pass.
skip() { log "SKIPPED  $*"; SUMMARY+=("SKIPPED  $*"); }
SUMMARY=()

# A failed check. The script's own ERR/EXIT handling decides what happens next.
fail() {
  log "FAIL  $*"
  SUMMARY+=("FAIL  $*")
  STOP_REASON="$*"
  exit 1
}
STOP_REASON=""

print_summary() {
  local line
  echo
  echo "---- summary ----"
  for line in "${SUMMARY[@]}"; do echo "$line"; done
}

# State: KEY=VALUE lines, boss-only. Values are times, SHAs, booleans and counts, never secrets.
state_get() { [ -f "$STATE" ] && sed -n "s/^$1=//p" "$STATE" | tail -n 1 || true; }
state_set() {
  local tmp
  tmp=$(mktemp "$STATE.tmp.XXXXXXXX") || return 1
  if (
    if [ -f "$STATE" ]; then awk -F= -v key="$1" '$1 != key' "$STATE" || exit 1; fi
    printf '%s=%s\n' "$1" "$2"
  ) > "$tmp" && mv -T -- "$tmp" "$STATE"; then
    return 0
  fi
  rm -f -- "$tmp"
  return 1
}
done_step() { [ "$(state_get "done_$1")" != "" ]; }
mark_done() { state_set "done_$1" "$(now_utc)"; }

require() {
  local tool
  for tool in "$@"; do command -v "$tool" > /dev/null || fail "missing tool: $tool"; done
}

# Waits until a command succeeds: wait_for <seconds> <interval> <description> <command...>
wait_for() {
  local limit=$1 interval=$2 what=$3 waited=0
  shift 3
  until "$@"; do
    [ "$waited" -ge "$limit" ] && return 1
    sleep "$interval"
    waited=$((waited + interval))
    log "  waiting for $what (${waited}s)"
  done
}

# --- Railway ---
#
railway_clean() { env -i PATH="$PATH" HOME="$HOME" SSH_AUTH_SOCK="${SSH_AUTH_SOCK:-}" RAILWAY_NO_AUTO_UPDATE=1 railway "$@"; }
railway_local_link() {
  python3 "$LIB_DIR/proof/local_check.py" railway "$@"
}
uuid() { [[ "$1" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; }

# The project ID in `railway status --json` output (the raw project payload; its top-level "id", or a
# nested "project"."id"). Empty if it can't be read: callers treat that as a refusal.
json_project_field() {
  python3 -c '
import json, sys
try:
    v = json.load(sys.stdin)
except Exception:
    sys.exit(0)
if isinstance(v, dict):
    p = v.get("project") if isinstance(v.get("project"), dict) else v
    print(p.get(sys.argv[1]) or "")' "$1" 2> /dev/null || true
}
json_project_id() { json_project_field id; }
json_project_name() { json_project_field name; }

# Verify the on-disk link before authentication, then inspect the pinned environment.
railway_status() {
  if proof_mode; then proof_path_owned "$RAILWAY_LINK_DIR" || return 97; fi
  uuid "$RAILWAY_PROJECT_ID" && uuid "$RAILWAY_ENVIRONMENT" && [ -n "$RAILWAY_PROJECT_NAME" ] || return 97
  railway_local_link "$RAILWAY_LINK_DIR" "$RAILWAY_PROJECT_ID" "$RAILWAY_ENVIRONMENT" > /dev/null || return 97
  local status
  status=$(cd "$RAILWAY_LINK_DIR" && railway_clean status --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --json) || return 97
  [ "$(json_project_id <<< "$status")" = "$RAILWAY_PROJECT_ID" ] &&
    [ "$(json_project_name <<< "$status")" = "$RAILWAY_PROJECT_NAME" ] || return 97
  python3 -c '
import json, sys
p = json.load(sys.stdin)
envs = p.get("project", p)["environments"]["edges"]
if [e["node"]["id"] for e in envs] != [sys.argv[1]]:
    sys.exit("REFUSED: Railway status does not identify the pinned environment")
' "$RAILWAY_ENVIRONMENT" <<< "$status" || return 97
  printf '%s\n' "$status"
}

railway_service_id() {
  python3 -c '
import json, sys
p = json.load(sys.stdin)
p = p.get("project", p)
nodes = [e["node"] for e in p["services"]["edges"]]
instances = {e["node"]["serviceId"] for e in p["environments"]["edges"][0]["node"]["serviceInstances"]["edges"]}
matches = [n["id"] for n in nodes if n["id"] in instances and (n["id"] == sys.argv[1] or n["name"] == sys.argv[1])]
if len(matches) > 1:
    sys.exit("REFUSED: ambiguous Railway service")
if matches:
    print(matches[0])
' "$1"
}

railway_linked() {
  if proof_mode; then proof_path_owned "$RAILWAY_LINK_DIR" || return 97; fi
  railway_local_link "$RAILWAY_LINK_DIR" "$RAILWAY_PROJECT_ID" "$RAILWAY_ENVIRONMENT" > /dev/null || return 97
  (cd "$RAILWAY_LINK_DIR" && railway_clean "$@")
}

railway_required_services() {
  printf '%s\n' "$RAILWAY_APP_SERVICE" "$RAILWAY_DB_SERVICE" "${RAILWAY_MERGE_SERVICE:-}"
  if [ "$RAILWAY_BACKUP_SERVICE" != none ] || ! proof_mode; then printf '%s\n' "$RAILWAY_BACKUP_SERVICE"; fi
  if [ -n "${RAILWAY_WORKER_SERVICE:-}" ]; then printf '%s\n' "$RAILWAY_WORKER_SERVICE"; fi
}

rw() {
  local status id
  status=$(railway_status) || return 97
  while IFS= read -r id; do
    uuid "$id" && [ "$(railway_service_id "$id" <<< "$status")" = "$id" ] || return 97
  done < <(railway_required_services)
  railway_linked "$@"
}
rw_ssh() {
  local svc
  svc=$(railway_status | railway_service_id "$1") && uuid "$svc" || return 97
  shift
  rw ssh --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --service "$svc" -- "$@"
}
rw_set() {
  local svc
  svc=$(railway_status | railway_service_id "$1") && uuid "$svc" || return 97
  shift
  rw variable set --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --service "$svc" "$@"
}
rw_vars_json() {
  local svc
  svc=$(railway_status | railway_service_id "$1") && uuid "$svc" || return 97
  rw variable list --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --service "$svc" --json
}

# Railway, read through the CLI. Values of switches only (booleans), never secrets.
railway_var() {
  rw_vars_json "$1" | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1]) or "")' "$2"
}
# Every argument given to `railway ssh` is a single word without quotes or spaces, and anything longer
# (Ruby, SQL, a dump, an export) travels on standard input. That holds whether the CLI hands the remote
# side an argument vector or a command line for a shell; prove.sh records which it does (§4b).
#
# One line of output from a Rails runner on Railway's app, the last non-empty one. The code goes on stdin.
railway_runner() { printf '%s\n' "$1" | rw_ssh "$RAILWAY_APP_SERVICE" bin/rails runner - 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }
# A value of the running container's environment.
railway_printenv() { rw_ssh "$RAILWAY_APP_SERVICE" printenv "$1" 2> /dev/null | tr -d '\r' | tail -n 1; }
# psql on Railway's database, reading SQL on stdin.
# Connects as the service's own PGUSER/PGPASSWORD (Railway's Postgres sets them in its environment).
railway_psql() { rw_ssh "$RAILWAY_DB_SERVICE" psql -X -A -t -q -v ON_ERROR_STOP=1 -d "$RAILWAY_DATABASE"; }

# Production's (or the profile instance's) Rails runner on Voyager, last line only.
voyager_runner() { rc exec -T app bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }
app_up() { curl -q --noproxy '*' -fsS -o /dev/null "http://127.0.0.1:$APP_PORT/up"; }
db_ready() { rc exec -T db pg_isready -U runout -d runout > /dev/null 2>&1; }

# Voyager's app container: prints running, stopped, or unknown when Compose can't be asked. Callers
# treat unknown as a stop: never as stopped.
app_state() {
  local out
  if ! out=$(rc ps --status running --services 2> /dev/null); then echo unknown; return 0; fi
  if grep -qx app <<< "$out"; then echo running; else echo stopped; fi
}

# One migration script at a time: an exclusive lock beside the state file, held until the script ends.
lock_state() {
  exec 9>> "$STATE.lock"
  flock -n 9 || { echo "Another migration script holds $STATE.lock; wait for it to finish." >&2; exit 1; }
}

# A query on the instance's database, one value; non-zero exit if it can't be read.
db_value() { rc exec -T db psql -U runout -d runout -X -A -t -v ON_ERROR_STOP=1 -c "$1"; }

# Spotify polls and Navidrome submissions Voyager recorded since a time; empty if the database can't
# be read (then nobody may assume Voyager recorded nothing).
voyager_recorded_since() {
  local polls subs
  polls=$(db_value "select count(*) from listening_polls where started_at > '$1'") || return 1
  subs=$(db_value "select count(*) from listen_submissions where received_at > '$1'") || return 1
  echo $((polls + subs))
}

# Migration status read and parsed: fails if it can't be read, or if any migration is down.
# migrations_all_up <command...>
migrations_all_up() {
  local out
  out=$("$@" 2> /dev/null) || return 1
  grep -Eq '^\s+up\s' <<< "$out" || return 1
  ! grep -Eq '^\s+down\s' <<< "$out"
}

# Prints the differing lines of two fingerprints (counts, times, hashes), never failing the script.
show_diff() { diff "$1" "$2" | sed 's/^/    /' | head -n "${3:-40}" || true; }

# Checks a directory is boss's own and closed to others.
check_private() {
  local dir=$1 mode owner
  mode=$(stat -c %a "$dir") owner=$(stat -c %U "$dir")
  [ "$owner" = "$(id -un)" ] || fail "$dir is owned by $owner, not $(id -un)"
  [ "$mode" = "700" ] || fail "$dir has mode $mode, not 700"
}

# Every ListenBrainz path prefix, spelled as clients and Rails might (Rails squeezes repeated slashes).
LB_PROBES=(
  "GET /api/listenbrainz" "GET /api/listenbrainz/" "GET /api/listenbrainz/1" "GET /api/listenbrainz/1/validate-token"
  "POST /api/listenbrainz/1/submit-listens" "GET /api/listenbrainz/1/submit-listens" "POST //api//listenbrainz/1/submit-listens"
  "POST /api/listenbrainz/1/submit-listens/" "GET /api/listenbrainz/1/user/x/listens"
)

# The worker pin is optional when it runs inside app.
production_target() {
  local id ids=()
  mapfile -t ids < <(railway_required_services)
  for id in "$RAILWAY_PROJECT_ID" "$RAILWAY_ENVIRONMENT" "${ids[@]}"; do
    uuid "$id" || fail "fill in Railway UUIDs in the target configuration"
  done
  [ "$(printf '%s\n' "${ids[@]}" | sort -u | wc -l)" = "${#ids[@]}" ] ||
    fail "Railway service IDs must be distinct"
  [[ "${RAILWAY_DB_SYSTEM_ID:-}" =~ ^[0-9]+$ && "${VOYAGER_DB_SYSTEM_ID:-}" =~ ^[0-9]+$ &&
    "$RAILWAY_DB_SYSTEM_ID" != "$VOYAGER_DB_SYSTEM_ID" && "$RAILWAY_DATABASE" =~ ^[a-z_][a-z0-9_]*$ ]] ||
    fail "fill in distinct PostgreSQL system identifiers and the database name in the target configuration"
}

railway_release_revision() {
  if proof_mode; then
    # Uploads have no RAILWAY_GIT_COMMIT_SHA.
    rw_ssh "$1" cat /rails/REVISION 2> /dev/null | tr -d '\r' | tail -n 1
  else
    # A GitHub build carries RAILWAY_GIT_COMMIT_SHA, which wins; only an upload (rollback.sh), confirmed to have
    # none, is identified by its /rails/REVISION. One call reads the SHA and PATH (always set, so the probe proves
    # the call worked): two lines, the SHA set; one line holding a path, unset; anything else, unknown (prints
    # nothing). No shell quoting, which railway ssh may join into a shell line.
    local out lines
    out=$(rw_ssh "$1" printenv RAILWAY_GIT_COMMIT_SHA PATH 2> /dev/null | tr -d '\r' | sed '/^Using SSH key/d')
    lines=$(printf '%s' "$out" | grep -c '')
    if [ "$lines" = 2 ] && [ "$(sed -n 2p <<< "$out")" != "" ] && [[ "$(sed -n 1p <<< "$out")" =~ ^[0-9a-f]{40}$ ]]; then
      sed -n 1p <<< "$out"
    elif [ "$lines" = 1 ] && [[ "$out" == /* ]]; then
      rw_ssh "$1" cat /rails/REVISION 2> /dev/null | tr -d '\r' | tail -n 1
    fi
  fi
}

railway_app_healthy() {
  [ "$(railway_runner 'require "net/http"; puts Net::HTTP.get_response(URI("http://127.0.0.1:#{ENV.fetch("PORT", "3000")}/up")).code')" = 200 ]
}

railway_db_identity() {
  local identity
  identity=$(printf '%s\n' "select current_database() || '|' || system_identifier::text || '|' ||
    (select value from ar_internal_metadata where key = 'environment') from pg_control_system()" |
    railway_psql | tr -d '\r') || return 1
  [ "$identity" = "$RAILWAY_DATABASE|$RAILWAY_DB_SYSTEM_ID|production" ]
}

db_container_mount() {
  local cid=$1 project=$2 root=$3 actual
  [[ "$cid" =~ ^[0-9a-f]{64}$ ]] && local_path "$root" "$root/postgres" || return 1
  actual=$(local_docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}|{{index .Config.Labels "com.docker.compose.service"}}{{range .Mounts}}{{if eq .Destination "/var/lib/postgresql"}}|{{.Type}}:{{.Source}}{{end}}{{end}}' "$cid") || return 1
  [ "$actual" = "$project|db|bind:$root/postgres" ]
}

voyager_app_database_identity() {
  local cid identity
  cid=$(rc ps -q --no-trunc db) && db_container_mount "$cid" runout "$PROD" || return 1
  identity=$(rollback_runner runner '
    abort if ENV["PGHOSTADDR"].to_s != "" || ENV["PGSERVICE"].to_s != ""
    configs = ActiveRecord::Base.configurations.configs_for(env_name: Rails.env, include_hidden: true)
    %w[primary queue].zip(%w[runout runout_queue]).each do |name, database|
      c = configs.find { |config| config.name == name }&.configuration_hash || abort
      abort unless c[:host] == "db" && c[:database] == database && c.fetch(:port, 5432).to_s == "5432"
      abort if c[:hostaddr] || c[:service]
    end
    c = ApplicationRecord.connection
    puts [c.current_database, c.select_value("select system_identifier::text from pg_control_system()")].join("|")
  ' 2>/dev/null | tail -n 1) || return 1
  [ "$identity" = "runout|$VOYAGER_DB_SYSTEM_ID" ]
}

voyager_db_identity() {
  [ "$(db_value "select current_database() || '|' || system_identifier::text from pg_control_system()")" = "runout|$VOYAGER_DB_SYSTEM_ID" ]
}

voyager_archive_identity() {
  voyager_db_identity &&
    [ "$(db_value "select value from ar_internal_metadata where key = 'environment'")" = production ]
}

railway_deployments() {
  rw deployment list --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --service "$1" --limit 1000 --json
}

# Prints fenced (no active deployment, every deployment terminal) or deployed (an active or non-terminal one);
# fails when Railway's state can't be read, so callers never mistake an unknown state for either.
railway_service_state() {
  local status deployments
  status=$(railway_status) && deployments=$(railway_deployments "$1") || return 1
  # Streamed (not passed as arguments: a long deployment history exceeds the per-argument limit). Only a fully
  # well-formed answer is classified; anything else is unknown.
  python3 -c '
import json, sys
try:
    p = json.load(open(sys.argv[1])); deployments = json.load(open(sys.argv[2]))
    env = p.get("project", p)["environments"]["edges"][0]["node"]
    services = [e["node"] for e in env["serviceInstances"]["edges"] if e["node"]["serviceId"] == sys.argv[3]]
    if len(services) != 1 or not isinstance(deployments, list) or len(deployments) >= 1000: sys.exit(1)
    active = services[0]["activeDeployments"]
    if not isinstance(active, list): sys.exit(1)
    if not all(isinstance(d, dict) and isinstance(d.get("status"), str) and d["status"] for d in deployments): sys.exit(1)
    terminal = {"REMOVED", "FAILED", "CRASHED", "SKIPPED"}
    fenced = active == [] and all(d["status"] in terminal for d in deployments)
except (ValueError, KeyError, IndexError, TypeError, AttributeError, OSError):
    sys.exit(1)
print("fenced" if fenced else "deployed")' <(printf '%s' "$status") <(printf '%s' "$deployments") "$1"
}
railway_service_fenced() {
  railway_status | python3 -c '
import json, sys
p = json.load(sys.stdin)
env = p.get("project", p)["environments"]["edges"][0]["node"]
services = [e["node"] for e in env["serviceInstances"]["edges"] if e["node"]["serviceId"] == sys.argv[1]]
sys.exit(0 if len(services) == 1 and services[0]["activeDeployments"] == [] else 1)
' "$1" || return 1
  railway_deployments "$1" | python3 -c '
import json, sys
deployments = json.load(sys.stdin)
terminal = {"REMOVED", "FAILED", "CRASHED", "SKIPPED"}
sys.exit(0 if isinstance(deployments, list) and len(deployments) < 1000 and
         all(d["status"] in terminal for d in deployments) else 1)'
}

railway_writers_fenced() {
  railway_service_fenced "$RAILWAY_APP_SERVICE" || return 1
  [ -z "${RAILWAY_WORKER_SERVICE:-}" ] || railway_service_fenced "$RAILWAY_WORKER_SERVICE"
}

railway_fence_digest() {
  local svc
  {
    for svc in "$RAILWAY_APP_SERVICE" ${RAILWAY_WORKER_SERVICE:+"$RAILWAY_WORKER_SERVICE"}; do
      railway_deployments "$svc" | python3 -c '
import json, sys
rows = json.load(sys.stdin)
terminal = {"REMOVED", "FAILED", "CRASHED", "SKIPPED"}
if not isinstance(rows, list) or len(rows) >= 1000 or any(row["status"] not in terminal for row in rows):
    sys.exit(1)
print(sys.argv[1], sorted((row["id"], row["status"]) for row in rows))
' "$svc" || return 1
    done
  } | sha256sum | cut -d ' ' -f1
}

railway_fence_intact() {
  local digest
  railway_writers_fenced && digest=$(railway_fence_digest) && [ "$digest" = "$(state_get railway_fence_digest)" ]
}

railway_fence() {
  local svc
  for svc in "$RAILWAY_APP_SERVICE" ${RAILWAY_WORKER_SERVICE:+"$RAILWAY_WORKER_SERVICE"}; do
    railway_service_fenced "$svc" && continue
    rw down --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --service "$svc" --yes || return 1
  done
  wait_for 300 10 "Railway writer deployments to stop" railway_writers_fenced
}

voyager_writers_fenced() {
  local running
  running=$(rc ps --all --format json) || return 1
  python3 -c '
import json, sys
text = sys.stdin.read().strip()
rows = json.loads(text) if text.startswith("[") else [json.loads(line) for line in text.splitlines()]
sys.exit(0 if isinstance(rows, list) and all(
    row["Service"] not in {"app", "worker"} or row["State"] in {"exited", "dead", "created"} for row in rows
) else 1)
' <<< "$running"
}

stop_voyager() {
  local services writers=()
  services=$(rc config --services) || return 1
  if grep -qx worker <<< "$services"; then writers+=(worker); fi
  if grep -qx app <<< "$services"; then writers+=(app); else return 1; fi
  if [ -f "$PROD/public-tunnel.yml" ]; then writers+=(tunnel); fi
  rc stop "${writers[@]}" > /dev/null && voyager_writers_fenced
}

rollback_runner() {
  # Bypass the image's db:prepare entrypoint and do not start Puma or its queue.
  rc run --rm --no-deps -T --entrypoint bin/rails app "$@"
}
