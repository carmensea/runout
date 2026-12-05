#!/bin/bash
# Shared by the Voyager migration scripts (docs/voyager-migration.md §9). Sourced, never run. Run by
# boss on Voyager. Nothing here prints a secret: values from Railway go straight into 0600 files, and
# only names, counts, times and hashes are shown.
# shellcheck disable=SC2034  # variables used by the sourcing scripts

set -euo pipefail
umask 077

PROD=/srv/services/runout
STAGING=/srv/services/runout-staging
REHEARSAL=/srv/services/runout-rehearsal
MIGRATION=$PROD/migration
REPO_URL=https://github.com/carmensea/runout.git

# Production, with the public tunnel's override once it has been put in place (§2.5); `up` still starts
# the tunnel only when it is named (step P).
rc() {
  local files=(-f "$PROD/compose.yaml")
  [ -f "$PROD/public-tunnel.yml" ] && files+=(-f "$PROD/public-tunnel.yml")
  docker compose "${files[@]}" --env-file "$PROD/instance.env" "$@"
}
rcs() { docker compose -f "$STAGING/compose.yaml" --env-file "$STAGING/instance.env" "$@"; }
rcr() { docker compose -f "$PROD/compose.yaml" --env-file "$REHEARSAL/instance.env" "$@"; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log()  { printf '%s  %s\n' "$(date -u +%H:%M:%S)" "$*"; }
pass() { log "PASS  $*"; SUMMARY+=("PASS  $*"); }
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

# Railway, read through the CLI. Values of switches only (booleans), never secrets.
railway_var() {
  railway variables --service "$1" --json | python3 -c 'import json,sys; print(json.load(sys.stdin).get(sys.argv[1]) or "")' "$2"
}
# One line of output from a Rails runner on Railway's app, the last non-empty one.
railway_runner() { railway ssh --service runout -- bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }

# Production's Rails runner on Voyager, last line only.
voyager_runner() { rc exec -T app bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }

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

# A query on production's database, one value; non-zero exit if it can't be read.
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
