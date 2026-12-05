#!/bin/bash
# Shared by the Voyager migration scripts (docs/voyager-migration.md §9). Sourced, never run. Run by
# boss on Voyager. Nothing here prints a secret: values from Railway go straight into 0600 files, and
# only names, counts, times and hashes are shown.
#
# Target profile (docs/voyager-migration.md §4b). Without RUNOUT_TARGET the scripts act on production,
# exactly as before. With RUNOUT_TARGET=<file> (boss, 0600) they act on the disposable environment the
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

RUNOUT_TARGET=${RUNOUT_TARGET:-}
if [ -n "$RUNOUT_TARGET" ]; then
  [ -f "$RUNOUT_TARGET" ] || { echo "REFUSED: target profile $RUNOUT_TARGET not found" >&2; exit 2; }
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

# A proof profile that could reach production is refused before anything runs.
if proof_mode; then
  refuse() { echo "REFUSED (proof profile $RUNOUT_TARGET): $*" >&2; exit 2; }
  for v in RAILWAY_PROJECT_ID RAILWAY_PROJECT_NAME RAILWAY_ENVIRONMENT RAILWAY_LINK_DIR PROOF_ROOT; do
    [ -n "${!v}" ] || refuse "$v is empty"
  done
  [[ "$RAILWAY_PROJECT_NAME" =~ ^runout-proof-[0-9a-z-]+$ ]] || refuse "the Railway project's name is not runout-proof-*"
  PROOF_ROOT=$(realpath -m "$PROOF_ROOT")
  [[ "$PROOF_ROOT" =~ ^/srv/services/runout-proof(/|$) ]] || refuse "PROOF_ROOT must be /srv/services/runout-proof or under it"
  # Every path the scripts write to resolves under the disposable root; staging is never production's.
  for d in "$PROD" "$SRC" "$STATE_FILE" "$MIGRATION" "$REHEARSAL_RESULT" "$RAILWAY_LINK_DIR" "$REHEARSAL"; do
    case "$(realpath -m "$d")/" in "$PROOF_ROOT"/*) ;; *) refuse "$d is not under $PROOF_ROOT" ;; esac
  done
  case "$(realpath -m "$STAGING")/" in /srv/services/runout/*) refuse "STAGING $STAGING is production's" ;; esac
  [ "$PROFILE_PUBLIC_HOST" = "" ] || refuse "PROFILE_PUBLIC_HOST must be empty: proof mode has no public hostname"
  [ "$APP_PORT" != 3000 ] || refuse "APP_PORT 3000 is production's"
  [ "$EXPECT_COMPOSE_PROJECT" != runout ] || refuse "the compose project 'runout' is production's"
  if [ -f "$PROD/instance.env" ]; then
    grep -qx "RUNOUT_PROJECT=$EXPECT_COMPOSE_PROJECT" "$PROD/instance.env" || refuse "$PROD/instance.env is not compose project $EXPECT_COMPOSE_PROJECT"
    grep -qx "RUNOUT_PORT=$APP_PORT" "$PROD/instance.env" || refuse "$PROD/instance.env does not publish port $APP_PORT"
  fi
  unset v d
fi

LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# Compose with a clean environment: only instance.env decides the interpolated values, never a variable
# exported in the caller's shell, and always the local Docker daemon (no DOCKER_HOST or DOCKER_CONFIG).
compose() { env -i PATH="$PATH" HOME="$HOME" docker compose "$@"; }
# Checks the effective configuration before acting on it (proof/compose_check.py), every time:
# compose_checked <project> <root> <port or ""> <offline 0|1> <-f/--env-file arguments...> -- <action...>
compose_checked() {
  local project=$1 root=$2 port=$3 offline=$4 files=() problems extra=()
  shift 4
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do files+=("$1"); shift; done
  shift
  [ -n "$port" ] && extra+=(--port "$port")
  [ "$offline" = 1 ] && extra+=(--offline)
  if ! problems=$(compose "${files[@]}" config --format json 2> /dev/null |
    python3 "$LIB_DIR/proof/compose_check.py" --project "$project" --root "$root" "${extra[@]}"); then
    echo "REFUSED: the compose configuration is not the expected disposable one: ${problems:-unreadable}" >&2
    return 96
  fi
  compose "${files[@]}" "$@"
}

# The instance these scripts act on (production, or the profile's disposable one), with the public
# tunnel's override once it has been put in place (§2.5); `up` still starts the tunnel only when named.
rc() {
  local files=(-f "$PROD/compose.yaml")
  [ -f "$PROD/public-tunnel.yml" ] && files+=(-f "$PROD/public-tunnel.yml")
  if proof_mode; then
    compose_checked "$EXPECT_COMPOSE_PROJECT" "$PROOF_ROOT" "$APP_PORT" 0 "${files[@]}" --env-file "$PROD/instance.env" -- "$@"
  else
    compose "${files[@]}" --env-file "$PROD/instance.env" "$@"
  fi
}
# Staging; its configuration is checked too when prove.sh drives it (PROVE_RUN=1).
rcs() {
  if [ "${PROVE_RUN:-0}" = 1 ]; then
    compose_checked runout-staging "$STAGING" 3001 0 -f "$STAGING/compose.yaml" --env-file "$STAGING/instance.env" -- "$@"
  else
    compose -f "$STAGING/compose.yaml" --env-file "$STAGING/instance.env" "$@"
  fi
}
rcr() { compose -f "$PROD/compose.yaml" --env-file "$REHEARSAL/instance.env" "$@"; }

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
  touch "$STATE" && chmod 600 "$STATE"
  if grep -q "^$1=" "$STATE"; then sed -i "s|^$1=.*|$1=$2|" "$STATE"; else echo "$1=$2" >> "$STATE"; fi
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
# Production: `railway` as before, in the directory it is run from (linked to the Runout project).
# Proof: inside RAILWAY_LINK_DIR only, after `railway status --json` there names RAILWAY_PROJECT_ID and
# RAILWAY_PROJECT_NAME, with --environment always and --project where the CLI takes it (ssh, up).
RW_ENV_ARGS=()
RW_PROJECT_ARGS=()
if proof_mode; then
  RW_ENV_ARGS=(--environment "$RAILWAY_ENVIRONMENT")
  RW_PROJECT_ARGS=(--project "$RAILWAY_PROJECT_ID")
fi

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

# Checked before every link-scoped command, never cached; `railway status` itself must succeed.
railway_link_ok() {
  local json linked name
  [ -d "$RAILWAY_LINK_DIR" ] || { echo "REFUSED: $RAILWAY_LINK_DIR does not exist" >&2; return 1; }
  json=$(cd "$RAILWAY_LINK_DIR" && railway status --json 2> /dev/null) ||
    { echo "REFUSED: railway status failed in $RAILWAY_LINK_DIR" >&2; return 1; }
  linked=$(json_project_id <<< "$json")
  name=$(json_project_name <<< "$json")
  if [ -z "$linked" ] || [ "$linked" != "$RAILWAY_PROJECT_ID" ] || [ "$name" != "$RAILWAY_PROJECT_NAME" ]; then
    echo "REFUSED: $RAILWAY_LINK_DIR is not linked to the recorded proof project" >&2
    return 1
  fi
}

rw() {
  if proof_mode; then
    railway_link_ok || return 97
    (cd "$RAILWAY_LINK_DIR" && railway "$@")
  else
    railway "$@"
  fi
}
rw_ssh() { local svc=$1; shift; rw ssh "${RW_PROJECT_ARGS[@]}" "${RW_ENV_ARGS[@]}" --service "$svc" -- "$@"; }
rw_set() { local svc=$1; shift; rw variable set "${RW_ENV_ARGS[@]}" --service "$svc" "$@"; }
rw_vars_json() { rw variables "${RW_ENV_ARGS[@]}" --service "$1" --json; }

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
app_up() { curl -fsS -o /dev/null "http://127.0.0.1:$APP_PORT/up"; }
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
