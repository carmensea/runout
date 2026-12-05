#!/bin/bash
# The proof run (docs/voyager-migration.md §4b): exercises the migration and rollback scripts for real against
# disposable environments, and checks staging, recovery, exposure and the owner's real backup, before the
# production cutover. Run by boss on Voyager, from a clone of the branch under test (the SHA it proves is that
# clone's HEAD):
#
#   prove.sh init         create the journaled workspace before copying a backup
#   prove.sh [--saas]     every phase, resumable (passed phases are skipped); asks for sudo once at the start,
#                         and once before the teardown
#   prove.sh teardown     the teardown alone (asks first)
#   prove.sh report       writes the report again from the recorded results
#
# Phases:
#   a  staging (synthetic) and live smoke tests with two fresh synthetic accounts
#   b  recovery on staging: crashes, a stopped database, a frozen app, a restart
#   c  exposure audit (read-only)
#   r  the owner's real backup, OFFLINE: restored into a disposable Voyager instance whose only network is
#      internal (egress proven blocked before anything boots with it), checked against its manifest, every
#      credential decrypting with production's keys
#   d  migration rehearsal on SYNTHETIC data: a new disposable Railway project with its own fresh keys and a
#      synthetic archive, then cutover.sh a0, freeze, a final dump over railway ssh, finish, into a disposable
#      Voyager instance
#   e  rollback rehearsal: synthetic post-freeze events, rollback.sh into the disposable project, run twice
#   f  teardown (asks first); g a report in /tmp/runout-proof/ built from fixed messages and numbers only
#
# What it never does: read anything from production's Railway project; put real data or production's keys on
# Railway; change DNS; touch /srv/services/runout (except READING the four keys from §2.3's runout.env for
# phase r, by name, never shown); switch traffic; call Spotify, Last.fm or ListenBrainz; give any disposable
# environment a provider credential or switch.
#
# For phase r, run prove.sh init before copying the owner's latest backup from the owner's own machine:
#   deploy/voyager/fetch-backup.sh proof --repo … --key … --voyager boss@<voyager>
# Optional environment: PROOF_KEYS_FILE (default /srv/services/runout/runout.env, §2.3), RAILWAY_WORKSPACE (for
# `railway init`), PROVE_DEFER_R=1 (run every phase but r, recorded as deferred: the proof stays INCOMPLETE, exit 4,
# until a later run without it, after fetch-backup.sh proof), KEEP_STAGING=1 (teardown leaves staging running for Navidrome), SAAS_HOST, SAAS_TARGET,
# SAAS_FALLBACK (saas-check.sh resolve, once the custom hostname is Active and a tunnel answers),
# CLOUDFLARED_IMAGE (offline ingress tests; default cloudflare/cloudflared:latest).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -z "${RUNOUT_TARGET:-}" ] || { echo "prove.sh writes its own profile: unset RUNOUT_TARGET" >&2; exit 2; }
[ "$(id -un)" != agent ] || { echo "prove.sh is run by boss, not by the development agent" >&2; exit 2; }
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"
set +e
umask 077
SAAS_MODE=0
if [ "${1:-}" = --saas ]; then SAAS_MODE=1; shift; fi
unset PROVE_SAAS
case "${1:-}" in ""|init|report|teardown) [ "$#" -le 1 ] || exit 2 ;; *) exit 2 ;; esac
saas_host=${SAAS_HOST:-} saas_target=${SAAS_TARGET:-} saas_fallback=${SAAS_FALLBACK:-}
unset SAAS_HOST SAAS_TARGET SAAS_FALLBACK
export -n saas_host saas_target saas_fallback

PROOF=/srv/services/runout-proof
PV=$PROOF/voyager
OFF=$PROOF/offline
STATE=$PROOF/prove.state
RESULTS=$PROOF/results.tsv
PMIG=$PROOF/migration
TARGET=$PMIG/target.conf
KEYS_ENV=$PROOF/keys.env
PORT_PROOF=3003
REPORT_DIR=/tmp/runout-proof
KEYS_FILE=${PROOF_KEYS_FILE:-/srv/services/runout/runout.env}
CLOUDFLARED_IMAGE=${CLOUDFLARED_IMAGE:-cloudflare/cloudflared:latest}
SMOKE_SEED=$STAGING/secrets/proof-smoke.json
KEYS=(SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT)
# Every provider switch, off in every proof environment (config/application.rb), and every provider credential,
# never set in one.
SWITCHES_OFF=(SPOTIFY_INGESTION_ENABLED LISTENBRAINZ_INGESTION_ENABLED NAVIDROME_INGESTION_ENABLED LASTFM_HISTORY_STORAGE_ENABLED
  LASTFM_SYNC_ENABLED LASTFM_SYNC_AUTOMATIC METADATA_ENRICHMENT_ENABLED LASTFM_LOVED_IMPORT_ENABLED CATALOGUE_DECISIONS_ENABLED
  RUNOUT_PASSKEYS_ENABLED)

# Before any write: the disposable root is a real directory of boss's, mode 0700 (created so if absent).
# Everything prove.sh and the profile name resolves under it (lib.sh checks the profile's paths).
migration_paths=()
if [ "${1:-}" != teardown ]; then migration_paths=("$PMIG"/* "$PMIG"/.[!.]*); fi
instance_paths "$PROOF" "$STATE" "$RESULTS" "$KEYS_ENV" "$PV/.docker-resources" "$OFF/.docker-resources" "$PROOF"/* "$PROOF"/.[!.]* "$PV"/* "$PV"/.[!.]* "$PV/secrets"/* \
  "${migration_paths[@]}" "$OFF"/* "$OFF/secrets"/* "$PROOF/audit"/* "$PROOF/audit/secrets"/* \
  "$PMIG" "$PMIG/rehearsal.result" "$PROOF/prove.lock" "$PROOF/teardown.pending" \
  "$PV/.proof-navidrome" "$TARGET.tmp" "$PROOF/project.journal.tmp" || exit 2
instance_paths "$STAGING" "$STAGING/secrets" "$SMOKE_SEED" "$SMOKE_SEED.tmp" || exit 2
if [ ! -e "$PROOF" ] && [ ! -L "$PROOF" ]; then mkdir -m 700 "$PROOF" || { echo "REFUSED: could not create $PROOF" >&2; exit 2; }; fi
[ -d "$PROOF" ] && [ ! -L "$PROOF" ] && [ "$(stat -c '%U %a' "$PROOF")" = "$(id -un) 700" ] ||
  { echo "REFUSED: $PROOF must be a directory (not a link) of $(id -un)'s with mode 700" >&2; exit 2; }

# One proof run at a time: the lock is the first write.
exec 8>> "$PROOF/prove.lock"
flock -n 8 || { echo "Another prove.sh holds $PROOF/prove.lock." >&2; exit 1; }
RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
GENERATION=$(state_get generation)
new_generation=0
if [ -z "$GENERATION" ]; then
  proof_first_run "$PROOF" "$STAGING" ||
    { echo "REFUSED: first run requires empty proof and staging targets and no project resources." >&2; exit 2; }
  suffix=$(openssl rand -hex 16) && GENERATION=$RUN_STAMP-$suffix && state_set generation "$GENERATION" || exit 1
  new_generation=1
fi
[[ "$GENERATION" =~ ^[0-9]{8}T[0-9]{6}Z-[0-9a-f]{32}$ ]] || exit 1
export PROOF_GENERATION=$GENERATION PROOF_PATH_ROOT=$PROOF
if [ "$new_generation" = 1 ]; then proof_path_record "$PROOF" || exit 2; fi
proof_path_owned "$PROOF" && proof_dir "$PMIG" || exit 2
LOG=$PROOF/prove-$RUN_STAMP.log
local_path "$PROOF" "$LOG" || exit 2
exec > >(tee -a "$LOG") 2>&1
OVERALL=0

# --- results: fixed messages, typed fields. The report is built from these alone, never from log lines. ---
declare -A MSG=(
  [a_staging]="staging.sh at the release, S6 by one synthetic scrobble"
  [a_seed]="two fresh synthetic accounts (tokens in a 0600 file, not shown)"
  [a_smoke]="live smoke tests: 401s, per-account isolation on every user-scoped route, cross-user 404s, CSRF, tokens, host authorization, passkey switch, exactly-once ingest"
  [b_crash_app]="app process killed: restarted by its policy, /up answers (values: restart count before, after)"
  [b_crash_db]="database process killed: restarted by its policy, the app reconnects (values: restart count before, after)"
  [b_paused]="scrobble to a paused source: 503, the retry ingested once"
  [b_dbdown]="scrobble with the database stopped: 503, the retry ingested once"
  [b_frozen]="scrobble to a frozen app: no answer, the retry ingested once, a further resend not doubled"
  [b_restart]="compose restart: app up, Solid Queue heartbeating, navidrome_sweep ran"
  [b_policies]="every started service has a restart policy"
  [b_docker_boot]="docker is enabled at boot"
  [c_sockets]="sockets on all interfaces: only SSH, Samba and Tailscale (value: unexpected sockets)"
  [c_router]="router port forwarding: can't be checked from the host; check it by hand"
  [c_docker_ports]="Docker publishes ports on 127.0.0.1 only"
  [c_compose_prod]="production's compose file (repository copy) publishes on 127.0.0.1 only"
  [c_compose_staging]="staging's compose configuration is as expected (project, mounts, networks, loopback port)"
  [c_firewall]="firewall state readable (ufw, nftables)"
  [c_funnel]="Tailscale Funnel is off"
  [c_ingress]="cloudflared ingress (offline, example config): the app only; the ListenBrainz API and other hostnames 404"
  [c_saas]="SaaS route checks (saas-check.sh resolve)"
  [r_dump]="the owner's backup present under the disposable root, SHA-256 equal to its manifest (value: bytes)"
  [r_compose]="offline instance: every network internal, nothing published, mounts under its root"
  [r_egress]="offline instance: TCP to 1.1.1.1:443 and to api.spotify.com:443 both fail from the app's network"
  [r_restore]="pg_restore exited 0; tables and rows equal the manifest's (values: tables, rows)"
  [r_config]="offline app: every provider switch off, no provider credential (read inside the container, booleans only)"
  [r_app]="offline app up on the restored archive, every migration up"
  [r_credentials]="every stored credential decrypts with production's keys (values: identities stored, decrypted; sources stored, decrypted)"
  [r_sources]="active Spotify sources counted per anonymous account (values: accounts with one, sources)"
  [r_amcheck]="pg_amcheck clean on the restore"
  [d_project]="a new disposable Railway project, created in an empty directory, its ID recorded from railway init"
  [d_cli_args]="railway ssh arguments (value: 1 argument vector, 2 joined into a shell line, 0 unknown)"
  [d_cli_exit]="railway ssh exit status propagated (value: the exit status of false)"
  [d_cli_stdin]="railway ssh stdin byte-exact (value: bytes)"
  [d_cli_stdout]="railway ssh stdout byte-exact (value: bytes)"
  [d_pg]="the proof project's PostgreSQL major version is 18 or newer (value: major)"
  [d_variables]="proof variables: fresh keys read back equal, every provider switch false, no provider credential, no domain"
  [d_deploy]="the proof project runs the release (railway up from a clean checkout)"
  [d_config]="proof app on Railway: every provider switch off, no provider credential (booleans only)"
  [d_seed]="synthetic archive seeded on Railway (values: accounts, plays)"
  [d_instance]="disposable Voyager instance configured: the proof keys, every switch off, no provider credential"
  [d_instance_config]="disposable Voyager app: every provider switch off, no provider credential (before boot, booleans only)"
  [d_a0]="cutover.sh a0 (proof)"
  [d_freeze]="cutover.sh freeze: database identities checked and Railway writers fenced"
  [d_final_dump]="final dump over railway ssh stdout, SHA-256 equal on both sides (value: bytes)"
  [d_finish]="cutover.sh finish (proof): C3 to C7, C5 fingerprints identical"
  [d_skip_c7]="real Spotify polling at C7: never in proof mode"
  [d_skip_c8]="Navidrome's production switch at C8: production only"
  [d_skip_c9]="C9 backups: they push to the real backups repository"
  [d_skip_p]="step P and DNS: no public hostname in proof mode"
  [d_skip_a0]="A0's backup branch and auto-deploy confirmation: the proof project has neither"
  [e_events]="post-freeze events on the proof instance for two accounts (Navidrome API, Spotify-style, Last.fm-style, a decision, a removal)"
  [e_rollback]="rollback.sh (proof): stop, export, dry run and merge through maintenance, verify, pinned redeploy"
  [e_compare]="every post-freeze event carried to the proof project, per anonymous account, no duplicate"
  [e_second_run]="a second rollback.sh and archive verification change nothing"
  [e_mark]="a harmless variable set and read back; Spotify stays false"
  [f_declined]="teardown declined: resources left (see the console)"
  [f_project]="the disposable Railway project deleted (its recorded ID, name re-confirmed)"
  [f_instances]="the disposable Voyager instances and their databases removed"
  [f_files]="dumps, exports, fingerprints, keys and token files removed"
  [f_staging]="staging stopped or kept healthy and paused as requested"
  [phase_a]="phase a: staging and live smoke tests"
  [phase_b]="phase b: recovery on staging"
  [phase_c]="phase c: exposure audit"
  [phase_r]="phase r: the real backup, offline"
  [r_deferred]="phase r deferred (PROVE_DEFER_R=1): no backup copied yet. The proof is INCOMPLETE until phase r passes"
  [phase_d]="phase d: migration rehearsal (synthetic data)"
  [phase_e]="phase e: rollback rehearsal"
  [phase_f]="phase f: teardown"
)
record() {
  local id=$1 status=$2 nums=() n
  shift 2
  [ -n "${MSG[$id]+x}" ] || { log "INTERNAL unknown check id"; return 0; }
  for n in "$@"; do [[ "$n" =~ ^[0-9]{1,15}$ ]] && nums+=("$n") || nums+=("?"); done
  printf '%s\t%s\t%s\t%s\n' "$GENERATION" "$id" "$status" "$(IFS=,; echo "${nums[*]}")" >> "$RESULTS"
}
# ok <id> [numbers]; bad <id> <console detail> [numbers] (no exit); no <id> <console detail> [numbers] (exits the phase)
ok() { record "$1" PASS "${@:2}"; log "PASS  $1: ${MSG[$1]}${2:+ (${*:2})}"; }
bad() { record "$1" FAIL "${@:3}"; log "FAIL  $1: ${MSG[$1]}: $2"; }
no() { bad "$@"; exit 1; }
skipped() { record "$1" SKIP; log "SKIPPED  $1: ${MSG[$1]}"; }
logged() { while IFS= read -r line; do log "  $line"; done; }

checkout_is() {
  [ "$(git -C "$HERE" rev-parse HEAD 2> /dev/null)" = "$1" ] && [ -z "$(git -C "$HERE" status --porcelain --untracked-files=no 2> /dev/null)" ]
}
SHA=$(state_get sha)
if [ -z "$SHA" ]; then
  SHA=$(git -C "$HERE" rev-parse HEAD 2> /dev/null)
  [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { log "FAIL  can't read the SHA of $HERE"; exit 1; }
  checkout_is "$SHA" || { log "FAIL  $HERE has local changes: prove.sh proves a pushed commit"; exit 1; }
  : > "$RESULTS"
  state_set sha "$SHA"
fi
# A resumed run proves the same commit it started with, or nothing.
checkout_is "$SHA" || { log "FAIL  $HERE is not a clean checkout of the recorded release $SHA: check it out again, or tear down and start over"; exit 1; }
log "Proving $SHA (log: $LOG)"

# --- instances ---
staging_runner() { rcs exec -T app bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }
staging_up() { [ "$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' -m 10 -H 'Host: runout-staging:3000' http://127.0.0.1:3001/up)" = 200 ]; }
# Runs a command with the proof profile loaded (lib.sh's rw/rc then act on the disposable environment only).
in_proof() (
  expected_sha=$SHA
  export RUNOUT_TARGET=$TARGET
  . "$HERE/lib.sh"
  [ "$SHA" = "$expected_sha" ] || return 1
  set +e
  "$@"
)
# The offline instance: its configuration checked (internal networks only, nothing published) before every action.
pc() { proof_path_owned "$OFF/secrets" && proof_path_owned "$OFF/postgres" && compose_checked runout-proof-offline "$OFF" "" 1 -f "$OFF/compose.yaml" -- "$@"; }

# Effective switches and credentials, as booleans, from `bin/rails proof:effective_config`'s last line: every
# switch off (except those named), no credential present.
all_off() {
  python3 -c '
import json, sys
c = json.loads(sys.stdin.read().strip().splitlines()[-1])
allowed = set(sys.argv[1:])
on = [k for k, v in c["switches"].items() if v and k not in allowed]
present = [k for k, v in c["credentials_present"].items() if v]
for k in on: print("switch on: " + k)
for k in present: print("credential present: " + k)
sys.exit(1 if on or present else 0)' "$@"
}

# --- phase bookkeeping ---
phase_passed() { [ "$(state_get "phase_$1")" = "PASS $SHA $GENERATION" ]; }
phase() {
  local id=$1 started status remaining
  shift
  # A complete record binds a pass to this release and proof run.
  if phase_passed "$id" && { [ "$id" != c ] || [ "$(state_get saas_mode)" = "$SAAS_MODE" ]; }; then log "PHASE $id already PASS for this release; skipped"; return 0; fi
  # A retried phase reports its new observations only.
  remaining=$(mktemp "$PROOF/results.XXXXXXXX") || exit 1
  awk -F'\t' -v phase="$id" '$2 != "phase_" phase && index($2, phase "_") != 1' "$RESULTS" > "$remaining" &&
    mv -T "$remaining" "$RESULTS" || exit 1
  log "PHASE $id: ${MSG[phase_$id]}"
  started=$(date +%s)
  ( "$@" )
  status=$?
  if [ "$status" = 0 ]; then
    state_set "phase_$id" "PASS $SHA $GENERATION" || exit 1; record "phase_$id" PASS $(( $(date +%s) - started ))
  else
    state_set "phase_$id" FAIL; record "phase_$id" FAIL $(( $(date +%s) - started )); OVERALL=1
  fi
  log "PHASE $id $( [ "$status" = 0 ] && echo PASS || echo FAIL ) ($(( $(date +%s) - started )) s)"
  return "$status"
}

# ============ a. staging and live smoke tests ============
phase_a() {
  proof_dir "$STAGING" || no a_staging "staging root is not owned by this generation"
  env -u RUNOUT_TARGET STAGING_SYNTHETIC=1 "$HERE/staging.sh" "$SHA" 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no a_staging "staging.sh did not pass"
  state_set staging_started 1 || no a_staging "could not record staging setup"
  ok a_staging
  # Fresh accounts give the smoke assertions an empty starting point.
  rcs exec -T app bin/rails runner - < "$HERE/proof/smoke_seed.rb" 2> /dev/null | tail -n 1 > "$SMOKE_SEED.tmp"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert len(d["users"]) == 2' "$SMOKE_SEED.tmp" 2> /dev/null ||
    { rm -f "$SMOKE_SEED.tmp"; no a_seed "the synthetic accounts could not be created"; }
  chmod 600 "$SMOKE_SEED.tmp" && mv "$SMOKE_SEED.tmp" "$SMOKE_SEED" || no a_seed "could not store the seed file"
  proof_path_record "$SMOKE_SEED" || no a_seed "could not journal the seed file"
  ok a_seed
  staging_smoke isolation "$SMOKE_SEED" 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no a_smoke "a smoke test failed (lines above)"
  ok a_smoke
}

# ============ b. recovery on staging ============
container() { rcs ps -q --no-trunc "$1" 2> /dev/null | head -n 1; }
restarts() { local_docker inspect -f '{{.RestartCount}}' "$1" 2> /dev/null; }
running() { [ "$(local_docker inspect -f '{{.State.Running}}' "$1" 2> /dev/null)" = true ]; }
restarted() { running "$1" && [ "$(restarts "$1")" -gt "$2" ]; }
db_answers() { [[ "$(staging_runner 'puts User.count')" =~ ^[0-9]+$ ]]; }
staging_smoke() {
  local action=$1 cid
  shift
  cid=$(container app) && staging_container_owned "$cid" && published_by "$cid" 3001 || return 1
  SMOKE_PORT=3001 python3 "$HERE/proof/smoke.py" "$action" "$@"
}
plays_of() { staging_smoke total "$SMOKE_SEED" "$1"; }
send_as() { SMOKE_EPOCH="${4:-}" staging_smoke send "$SMOKE_SEED" "$1" "$2" "${3:-20}"; }
staging_container_owned() {
  [[ "$1" =~ ^[0-9a-f]{64}$ ]] &&
    grep -Fxq "$GENERATION container $1" "$STAGING/.docker-resources"
}
plays_are() { [ "$(plays_of "$1")" = "$2" ]; }
queue_resumed() {
  [ "$(staging_runner "puts [SolidQueue::Job.where(class_name: 'NavidromeSweepJob').where('created_at > ?', Time.iso8601('$1')).exists?, SolidQueue::Process.where('last_heartbeat_at > ?', 2.minutes.ago).exists?].all?")" = true ]
}

# A crash of a service's main process, which the restart policy must undo (RestartCount up, running again).
crash() {
  local id=$1 svc=$2 cid pid from details
  cid=$(container "$svc")
  staging_container_owned "$cid" || no "$id" "container was not recorded by this generation"
  from=$(restarts "$cid")
  [[ "$from" =~ ^[0-9]+$ ]] || no "$id" "can't read the restart count"
  details=$(local_docker inspect -f '{{.Id}} {{index .Config.Labels "com.docker.compose.project"}} {{index .Config.Labels "com.docker.compose.service"}} {{.State.Pid}}' "$cid")
  pid=${details##* }
  [[ "$pid" =~ ^[1-9][0-9]*$ && "$details" = "$cid runout-staging $svc $pid" ]] ||
    no "$id" "container identity could not be verified"
  sudo -n sh -c 'grep -Fq -- "$1" "/proc/$2/cgroup" && kill -KILL "$2"' sh "$cid" "$pid" ||
    no "$id" "staging container PID could not be verified and signalled"
  wait_for 120 5 "the restart" restarted "$cid" "$from" || no "$id" "staging container did not restart"
  CRASH_FROM=$from CRASH_TO=$(restarts "$cid")
}

recover_staging() {
  local paused service cid
  proof_path_owned "$STAGING" && local_path "$STAGING" "$STAGING/state" &&
    [ "$(sed -n 's/^s6=//p' "$STAGING/state")" != navidrome ] || return 1
  for service in app db; do
    cid=$(rcs ps -a -q --no-trunc "$service") && staging_container_owned "$cid" || return 1
  done
  paused=$(rcs ps --status paused --services) || return 1
  if grep -qx app <<< "$paused"; then rcs unpause app || return 1; fi
  rcs start db >/dev/null || return 1
  [ -n "$(container app)" ] || rcs start app >/dev/null || return 1
  wait_for 300 10 "staging's /up" staging_up
}

phase_b() {
  recover_staging || no b_crash_app "could not recover staging"
  [ -s "$SMOKE_SEED" ] || no b_paused "needs phase a's synthetic accounts"
  local cid n before label t marker missing
  marker=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["users"][0]["marker"])' "$SMOKE_SEED")

  crash b_crash_app app
  wait_for 300 10 "staging's /up" staging_up || no b_crash_app "the app did not answer /up after its restart"
  ok b_crash_app "$CRASH_FROM" "$CRASH_TO"

  crash b_crash_db db
  wait_for 300 10 "the app to reach the database" db_answers || no b_crash_db "the app did not reach the database again"
  staging_up || no b_crash_db "/up after the database's restart"
  ok b_crash_db "$CRASH_FROM" "$CRASH_TO"

  # Counts are deltas from now: earlier attempts can't make them pass.
  before=$(plays_of 0)
  [[ "$before" =~ ^[0-9]+$ ]] || no b_paused "can't count the account's plays"
  [ "$(staging_runner "ListeningSource.find_by!(provider: 'navidrome', user: User.find_by!(display_name: '$marker')).update!(paused_at: Time.current); puts :ok")" = ok ] ||
    no b_paused "could not pause the source"
  label=paused-$RUN_STAMP
  [ "$(send_as 0 "$label")" = 503 ] || no b_paused "a scrobble to a paused source should answer 503 (retry later)"
  [ "$(staging_runner "ListeningSource.find_by!(provider: 'navidrome', user: User.find_by!(display_name: '$marker')).update!(paused_at: nil); puts :ok")" = ok ] ||
    no b_paused "could not resume the source"
  [ "$(send_as 0 "$label")" = 200 ] || no b_paused "the retried scrobble was not accepted"
  wait_for 180 10 "the retried scrobble" plays_are 0 $((before + 1)) || no b_paused "the retried scrobble was not ingested once"
  ok b_paused

  before=$(plays_of 0)
  [[ "$before" =~ ^[0-9]+$ ]] || no b_dbdown "can't count the account's plays"
  label=dbdown-$RUN_STAMP
  rcs stop db > /dev/null 2>&1 || no b_dbdown "could not stop the database"
  n=$(send_as 0 "$label" 30)
  rcs start db > /dev/null 2>&1 || no b_dbdown "could not start the database again"
  [ "$n" = 503 ] || no b_dbdown "with the database down a scrobble answered '$n', not 503 (Navidrome would drop it)"
  wait_for 300 10 "the app to reach the database" db_answers || no b_dbdown "the app did not reach the database again"
  [ "$(send_as 0 "$label")" = 200 ] || no b_dbdown "the retry was not accepted"
  wait_for 180 10 "the retried scrobble" plays_are 0 $((before + 1)) || no b_dbdown "the retry was not ingested once"
  ok b_dbdown

  before=$(plays_of 0)
  [[ "$before" =~ ^[0-9]+$ ]] || no b_frozen "can't count the account's plays"
  label=frozen-$RUN_STAMP
  local epoch submissions
  epoch=$(date +%s) || no b_frozen "could not fix the scrobble timestamp"
  submissions="ListenSubmission.where(user: User.find_by!(display_name: '$marker')).where('body LIKE ?', '% Recovery $label%')"
  cid=$(container app)
  rcs pause app > /dev/null || no b_frozen "could not pause the app"
  n=$(send_as 0 "$label" 5 "$epoch")
  rcs unpause app > /dev/null || no b_frozen "could not unpause the app"
  [ "$n" = no-answer ] || no b_frozen "a paused app answered '$n'"
  [ "$(send_as 0 "$label" 20 "$epoch")" = 200 ] || no b_frozen "the retry after unpausing was not accepted"
  wait_for 180 10 "the retried scrobble" plays_are 0 $((before + 1)) || no b_frozen "the retry was not ingested"
  n=$(staging_runner "puts $submissions.count")
  [[ "$n" =~ ^[0-9]+$ ]] || no b_frozen "could not count the stored submissions"
  [ "$(send_as 0 "$label" 20 "$epoch")" = 200 ] || no b_frozen "the final resend was not accepted"
  resend_processed() {
    [ "$(staging_runner "scope = $submissions; puts(scope.count > $n && scope.where.not(state: 'processed').none?)")" = true ]
  }
  wait_for 180 10 "the final resend to be processed" resend_processed || no b_frozen "the final resend was not processed"
  plays_are 0 $((before + 1)) || no b_frozen "a resend after recovery made a second play"
  ok b_frozen

  t=$(now_utc)
  rcs restart > /dev/null 2>&1 || no b_restart "compose restart failed"
  wait_for 300 10 "staging's /up" staging_up || no b_restart "/up after restarting the project"
  wait_for 420 30 "Solid Queue and navidrome_sweep" queue_resumed "$t" || no b_restart "navidrome_sweep did not run within 7 minutes of the restart"
  ok b_restart

  missing=$(rcs config --format json 2> /dev/null | python3 -c '
import json, sys
services = json.load(sys.stdin)["services"]
bad = []
for name, svc in services.items():
    policy = str(svc.get("restart", ""))
    if policy not in ("always", "unless-stopped") and not policy.startswith("on-failure"):
        bad.append(name)
print(" ".join(bad))') || no b_policies "can't read staging's compose configuration"
  [ -z "$missing" ] || no b_policies "services without a restart policy: $missing"
  ok b_policies
  [ "$(systemctl is-enabled docker 2> /dev/null)" = enabled ] || no b_docker_boot "systemctl is-enabled docker"
  ok b_docker_boot
  # Back to staging.sh's end state: Navidrome sources paused, so a pointed Navidrome buffers.
  [[ "$(staging_runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: Time.current)')" =~ ^[0-9]+$ ]] ||
    no b_policies "could not pause staging's Navidrome sources again"
}

# ============ c. exposure audit (read-only) ============
phase_c() {
  local failed=0 out port proc known netid addr procs scope iface unexpected=0
  # Listening sockets on every interface. A failed query is a FAIL, never "nothing found".
  if out=$(sudo -n ss -H -tulpn 2> /dev/null) && [ -n "$out" ]; then
    while read -r netid addr procs; do
      case "$addr" in
        0.0.0.0:* | \*:* | "[::]:"*) scope="all interfaces" ;;
        0.0.0.0%* | "[::]%"* | \*%*) iface=${addr#*%}; scope="interface ${iface%:*} only" ;;
        *) continue ;;
      esac
      port=${addr##*:}
      proc=$(grep -o '(("[^"]*"' <<< "$procs" | head -n 1 | tr -d '("')
      known=""
      case "$port" in
        22) known="SSH" ;;
        139 | 445) known="Samba" ;;
        137 | 138) known="Samba name service" ;;
        41641) [ "$netid" = udp ] && known="Tailscale (WireGuard)" ;;
      esac
      [ -z "$known" ] && [ "$proc" = tailscaled ] && known="Tailscale (WireGuard)"
      [ -z "$known" ] && [ "$scope" != "all interfaces" ] && known="one interface only"
      log "  socket on $scope: $netid port $port ${proc:+($proc) }${known:-UNEXPECTED}"
      [ -n "$known" ] || unexpected=$((unexpected + 1))
    done < <(awk '{print $1, $5, $7}' <<< "$out")
    if [ "$unexpected" = 0 ]; then ok c_sockets 0; else bad c_sockets "unexpected sockets (listed above)" "$unexpected"; failed=1; fi
  else
    bad c_sockets "ss could not list the sockets (sudo -n ss -tulpn)"; failed=1
  fi
  skipped c_router

  local exposed
  if exposed=$(local_docker ps --no-trunc --format '{{.Names}}\t{{.Ports}}' | python3 -c '
import sys
for line in sys.stdin:
    name, ports = line.rstrip("\n").split("\t", 1)
    for binding in ports.split(", "):
        host, arrow, _ = binding.partition("->")
        if arrow and host.rsplit(":", 1)[0] not in ("127.0.0.1", "[::1]", "::1"):
            print(name, host)
'); then
    if [ -z "$exposed" ]; then ok c_docker_ports; else bad c_docker_ports "published beyond loopback: $exposed"; failed=1; fi
  else
    bad c_docker_ports "docker port inventory failed"; failed=1
  fi

  # Production's compose file as reviewed in the repository, with a throwaway instance directory: nothing
  # of production's instance is read.
  local audit=$PROOF/audit problems
  proof_dir "$audit" && proof_dir "$audit/secrets" && touch "$audit/runout.env" "$audit/secrets/db_password" ||
    no c_compose_prod "could not prepare the disposable audit directory"
  printf '%s\n' RUNOUT_PROJECT=runout "RUNOUT_DIR=$audit" RUNOUT_TAG=audit RUNOUT_PORT=3000 RUNOUT_ALIAS=runout > "$audit/instance.env"
  if problems=$(compose -f "$HERE/compose.yaml" --env-file "$audit/instance.env" config --no-env-resolution --format json 2> /dev/null | python3 "$HERE/proof/compose_check.py" --audit); then
    ok c_compose_prod
  else
    bad c_compose_prod "${problems:-the configuration could not be read}"; failed=1
  fi
  if rcs config --quiet > /dev/null; then ok c_compose_staging; else bad c_compose_staging "refused or unreadable (lines above)"; failed=1; fi

  local fw=0
  if command -v ufw > /dev/null; then
    if out=$(sudo -n ufw status 2> /dev/null); then log "  ufw: $(head -n 1 <<< "$out")"; else fw=1; fi
  fi
  if out=$(sudo -n nft list tables 2> /dev/null); then log "  nftables: $(grep -c . <<< "$out") tables"; else fw=1; fi
  if [ "$fw" = 0 ]; then ok c_firewall; else bad c_firewall "ufw status or nft list tables failed"; failed=1; fi

  if ! command -v tailscale > /dev/null; then
    bad c_funnel "tailscale is not installed: Funnel's state can't be read"; failed=1
  elif out=$(tailscale funnel status 2>&1); then
    if grep -qi 'funnel on' <<< "$out"; then bad c_funnel "Tailscale Funnel is on"; failed=1; else ok c_funnel; fi
  else
    bad c_funnel "tailscale funnel status failed"; failed=1
  fi

  # The tunnel's ingress rules, offline (no credentials, no network).
  local probe rule ifail=0
  ingress() { local_docker run --rm --network none -v "$HERE/cloudflared.example.yml:/etc/cloudflared/config.yml:ro" "$CLOUDFLARED_IMAGE" tunnel --config /etc/cloudflared/config.yml ingress rule "$1" 2>&1; }
  if local_docker image inspect "$CLOUDFLARED_IMAGE" > /dev/null 2>&1 || local_docker pull -q "$CLOUDFLARED_IMAGE" > /dev/null 2>&1; then
    for probe in "${LB_PROBES[@]}"; do
      ingress "https://runout.idlewinny.com${probe#* }" | grep -q "http_status:404" || { log "  the ingress would forward ${probe#* }"; ifail=1; }
    done
    for rule in "https://other.invalid/" "https://origin.second.invalid/up"; do
      ingress "$rule" | grep -q "http_status:404" || { log "  the ingress would forward another hostname"; ifail=1; }
    done
    ingress "https://runout.idlewinny.com/overview" | grep -q "runout-public:3000" || { log "  the ingress would not forward the app"; ifail=1; }
    if [ "$ifail" = 0 ]; then ok c_ingress; else bad c_ingress "rules above"; failed=1; fi
  else
    bad c_ingress "the cloudflared image $CLOUDFLARED_IMAGE is unavailable"; failed=1
  fi

  if [ "$SAAS_MODE" = 1 ] && [ -n "$saas_host" ] && [ -n "$saas_target" ] && [ -n "$saas_fallback" ]; then
    "$HERE/saas-check.sh" resolve "$saas_host" "$saas_target" "$saas_fallback" 2>&1 | logged
    if [ "${PIPESTATUS[0]}" = 0 ]; then ok c_saas; else bad c_saas "lines above"; failed=1; fi
  else
    skipped c_saas
  fi
  return "$failed"
}

# ============ r. the owner's real backup, offline ============
# The two images phase r uses, present before it starts and pinned by ID: phase r never pulls or builds.
pin_images() {
  local id
  # Phase a builds the image; a later run for phase r can also build it from this clean checkout.
  local_docker image inspect "runout:$SHA" > /dev/null 2>&1 || local_docker build -q -t "runout:$SHA" "$(git -C "$HERE" rev-parse --show-toplevel)" > /dev/null ||
    { log "FAIL  images: runout:$SHA is missing and could not be built"; return 1; }
  local_docker image inspect postgres:18 > /dev/null 2>&1 || local_docker pull -q postgres:18 > /dev/null || { log "FAIL  images: could not pull postgres:18"; return 1; }
  id=$(local_docker image inspect -f '{{.Id}}' "runout:$SHA") && [[ "$id" =~ ^sha256:[0-9a-f]{64}$ ]] && state_set img_app "$id" || return 1
  id=$(local_docker image inspect -f '{{.Id}}' postgres:18) && [[ "$id" =~ ^sha256:[0-9a-f]{64}$ ]] && state_set img_db "$id" || return 1
}

offline_compose() {
  cat > "$OFF/compose.yaml" << EOF
# prove.sh's offline instance (docs/voyager-migration.md §4b): the owner's real backup, with no route out.
# Images pinned by ID, never pulled; one internal network; nothing published.
name: runout-proof-offline
services:
  db:
    image: $(state_get img_db)
    pull_policy: never
    restart: "no"
    environment:
      POSTGRES_USER: runout
      POSTGRES_DB: runout
      POSTGRES_PASSWORD_FILE: /run/secrets/db_password
    secrets: [ db_password ]
    volumes:
      - $OFF/postgres:/var/lib/postgresql
    networks: [ offline ]
    shm_size: 256mb
    healthcheck:
      test: [ "CMD", "pg_isready", "-U", "runout", "-d", "runout" ]
      interval: 5s
      retries: 30
  app:
    image: $(state_get img_app)
    pull_policy: never
    restart: "no"
    env_file: [ $OFF/runout.env ]
    depends_on:
      db:
        condition: service_healthy
    networks: [ offline ]
secrets:
  db_password:
    file: $OFF/secrets/db_password
networks:
  offline:
    internal: true
EOF
}

# Every route out must fail from the app's own container: a raw IPv4 address and an arbitrary public host
# (no DNS needed), IPv6, Spotify's API by name and its DNS lookup alone, the Docker host's default bridge,
# and this network's own gateway on the host (GW). A refused connection means the host answered: reachable.
EGRESS_PROBE='require "socket"
def tcp(host, port = 443)
  Socket.tcp(host, port, connect_timeout: 5).close
  "reachable"
rescue Errno::ECONNREFUSED, Errno::ECONNRESET
  "reachable"
rescue StandardError
  "blocked"
end
def dns(name)
  Addrinfo.getaddrinfo(name, 443, nil, :STREAM)
  "reachable"
rescue StandardError
  "blocked"
end
def host(ip) = (ip.to_s.empty? ? "blocked" : (%w[22 80 443].map { tcp(ip, _1.to_i) }.include?("reachable") ? "reachable" : "blocked"))
r = { "ipv4" => tcp("1.1.1.1"), "public" => tcp("9.9.9.9"), "ipv6" => tcp("2606:4700:4700::1111"), "dns" => dns("api.spotify.com"),
      "spotify" => tcp("api.spotify.com"), "docker0" => host("172.17.0.1"), "gateway" => host(ENV["GW"]) }
puts r.map { |k, v| "#{k}=#{v}" }.join(" ")'
EGRESS_EXPECTED="ipv4=blocked public=blocked ipv6=blocked dns=blocked spotify=blocked docker0=blocked gateway=blocked"

offline_runner() { pc exec -T app bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }
offline_up() { pc exec -T app ruby -rnet/http -e 'exit Net::HTTP.get_response(URI("http://127.0.0.1:3000/up")).is_a?(Net::HTTPSuccess)' > /dev/null 2>&1; }
offline_db_ready() { pc exec -T db pg_isready -U runout -d runout > /dev/null 2>&1; }
offline_psql() { pc exec -T db psql -v ON_ERROR_STOP=1 -U runout -d runout -X -A -t -q "$@"; }
offline_gateway() { local_docker network inspect runout-proof-offline_offline -f '{{range .IPAM.Config}}{{.Gateway}}{{end}}' 2> /dev/null; }
# Remove the four keys even if the Docker cleanup fails.
offline_cleanup() {
  local status=$? k
  proof_path_owned "$OFF" && local_path "$OFF" "$OFF/runout.env" || exit 1
  for k in "${KEYS[@]}"; do sed -i "/^$k=/d" "$OFF/runout.env" || status=1; done
  proof_remove_resources runout-proof-offline "$OFF" || status=1
  [ "$status" = 0 ] || log "FAIL  r: offline phase or cleanup failed"
  exit "$status"
}

# Production's four keys: a regular file of boss's, mode 0600, each key exactly once with a value.
check_keys_file() {
  local k
  [ -f "$KEYS_FILE" ] && [ ! -L "$KEYS_FILE" ] && [ "$(stat -c '%U %a' "$KEYS_FILE")" = "$(id -un) 600" ] ||
    no r_config "$KEYS_FILE must be a regular file (not a link), $(id -un)'s, mode 600 (§2.3)"
  for k in "${KEYS[@]}"; do
    [ "$(grep -c "^$k=" "$KEYS_FILE")" = 1 ] && grep -q "^$k=." "$KEYS_FILE" || no r_config "$KEYS_FILE must hold $k exactly once, with a value"
  done
}

phase_r() {
  local dump=$PMIG/proof.dump manifest=$PMIG/proof.manifest v tables rows pw out gw
  # The input comes only from under the disposable root (fetch-backup.sh proof writes it there).
  for f in "$dump" "$manifest"; do
    [ -f "$f" ] || no r_dump "$f missing: run fetch-backup.sh proof on your machine first (§4b)"
    case "$(realpath "$f")" in "$PROOF"/*) ;; *) no r_dump "$f resolves outside $PROOF" ;; esac
  done
  [ "$(sha256sum "$dump" | cut -d' ' -f1)" = "$(sed -n 's/^dump_sha256=//p' "$manifest")" ] || no r_dump "the dump's SHA-256 doesn't match its manifest"
  ok r_dump "$(stat -c %s "$dump")"
  [ -n "$(state_get img_app)" ] && [ -n "$(state_get img_db)" ] || no r_compose "the images were not pinned before phase r"
  check_keys_file

  instance_paths "$PROOF" "$OFF" "$OFF"/{secrets,postgres,compose.yaml,runout.env} "$OFF/secrets/db_password" ||
    no r_compose "unsafe offline paths"
  proof_dir "$OFF" && proof_dir "$OFF/secrets" && proof_dir "$OFF/postgres" || no r_compose "could not prepare owned offline directories"
  if [ -e "$OFF/runout.env" ]; then disposable_env "$OFF" offline || no r_config "unsafe existing offline environment"; fi
  [ -s "$OFF/secrets/db_password" ] || openssl rand -hex 32 | tr -d '\n' > "$OFF/secrets/db_password"
  pw=$(cat "$OFF/secrets/db_password")
  # Without keys until egress is proven blocked.
  { printf '%s\n' "DATABASE_URL=postgres://runout:$pw@db:5432/runout" "QUEUE_DATABASE_URL=postgres://runout:$pw@db:5432/runout_queue" \
      APP_ORIGIN=https://runout-offline.invalid
    for v in "${SWITCHES_OFF[@]}"; do echo "$v=false"; done; } > "$OFF/runout.env"
  unset pw
  chmod 600 "$OFF/runout.env" "$OFF/secrets/db_password"
  offline_compose
  trap offline_cleanup EXIT
  pc config --quiet || no r_compose "the offline configuration was refused (line above)"
  ok r_compose

  pc up -d db > /dev/null 2>&1 || no r_egress "the offline database did not start"
  wait_for 120 5 "the offline database" offline_db_ready || no r_egress "the offline database did not become ready"
  gw=$(offline_gateway)
  out=$(pc run --rm --no-deps -T -e "GW=$gw" --entrypoint ruby app -e "$EGRESS_PROBE" 2> /dev/null | tail -n 1)
  [ "$out" = "$EGRESS_EXPECTED" ] || no r_egress "egress is not blocked (${out:-no answer}): stopped before the keys are written or anything boots with real data"
  ok r_egress

  # Production's four keys, by name only, into the instance's 0600 env file; never shown, removed on exit.
  grep -E "^($(IFS='|'; echo "${KEYS[*]}"))=." "$KEYS_FILE" >> "$OFF/runout.env" || no r_config "could not copy the keys"

  if [ -z "$(state_get r_restored)" ]; then
    [ "$(offline_psql -c "select count(*) from pg_tables where schemaname = 'public'" 2> /dev/null)" = 0 ] ||
      no r_restore "the offline database isn't empty and isn't recorded as restored: tear down and run again"
    pc exec -T db pg_restore -U runout -d runout --no-owner --no-privileges --exit-on-error < "$dump" > /dev/null 2>&1
    v=$?
    [ "$v" = 0 ] || no r_restore "pg_restore exited $v"
  fi
  offline_psql < "$HERE/archive_fingerprint.sql" > "$PMIG/offline.fp" 2> /dev/null || no r_restore "the fingerprint failed"
  tables=$(grep -c '^rows ' "$PMIG/offline.fp")
  rows=$(awk -F'|' '/^rows /{s+=$2} END{print s+0}' "$PMIG/offline.fp")
  [ "$tables" = "$(sed -n 's/^tables=//p' "$manifest")" ] && [ "$rows" = "$(sed -n 's/^rows=//p' "$manifest")" ] ||
    no r_restore "restored $tables tables and $rows rows; the manifest says otherwise" "$tables" "$rows"
  state_set r_restored "$(now_utc)"
  ok r_restore "$tables" "$rows"
  pc exec -T db pg_amcheck -U runout -d runout --heapallindexed > /dev/null 2>&1 || no r_amcheck "pg_amcheck found a problem"
  ok r_amcheck

  out=$(pc run --rm --no-deps -T app bin/rails proof:effective_config 2> /dev/null)
  all_off <<< "$out" | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no r_config "a switch or a credential is set (lines above)"
  ok r_config

  pc up -d app > /dev/null 2>&1 || no r_app "the offline app did not start"
  wait_for 300 10 "the offline app" offline_up || no r_app "the offline app did not answer /up"
  migrations_all_up pc exec -T app bin/rails db:migrate:status || no r_app "a migration is down, or the status is unreadable"
  [ "$(offline_psql -c "select count(*) from pg_database where datname = 'runout_queue'" 2> /dev/null)" = 1 ] || no r_app "the queue database runout_queue doesn't exist"
  # The running app's own container, once more.
  out=$(pc exec -T -e "GW=$gw" app ruby -e "$EGRESS_PROBE" 2> /dev/null | tail -n 1)
  [ "$out" = "$EGRESS_EXPECTED" ] || no r_egress "egress from the running app is not blocked (${out:-no answer})"
  ok r_app

  out=$(pc exec -T app bin/rails deploy:verify_credentials 2> /dev/null)
  v=$?
  [ "$v" = 0 ] || no r_credentials "deploy:verify_credentials exited $v: not every credential decrypts with production's keys"
  v=$(python3 -c '
import json, sys
c = json.loads([l for l in sys.argv[1].splitlines() if l.startswith("{")][-1])
i, s = c["identities"], c["listening_sources"]
print(i["stored"], i["decrypted"], s["stored"], s["decrypted"], i["failed"] + s["failed"])' "$out" 2> /dev/null)
  read -r -a v <<< "$v"
  [ "${#v[@]}" = 5 ] && [ "${v[4]}" = 0 ] && [ "${v[0]}" = "${v[1]}" ] && [ "${v[2]}" = "${v[3]}" ] ||
    no r_credentials "not every credential decrypts with production's keys" "${v[@]:0:4}"
  ok r_credentials "${v[@]:0:4}"

  out=$(offline_runner 'n = ListeningSource.spotify.where(state: "connected", paused_at: nil).group(:user_id).count; puts [n.size, n.values.sum].join(" ")')
  [[ "$out" =~ ^[0-9]+\ [0-9]+$ ]] || no r_sources "could not count active Spotify sources per account"
  # shellcheck disable=SC2086  # two numbers
  ok r_sources $out

  printf '%s\n' result=PASS "proof run: the owner's backup restored offline and checked" > "$PMIG/rehearsal.result"
}

# ============ d. migration rehearsal on synthetic data ============
write_target() {
  (umask 077 && cat > "$TARGET.tmp" << EOF
# prove.sh's proof profile (lib.sh). Disposable only: the recorded Railway project and paths under PROOF_ROOT.
TARGET_MODE=proof
PROOF_ROOT=$PROOF
PROD=$PV
SRC=$PROOF/src
STATE_FILE=$PMIG/cutover.state
MIGRATION=$PMIG
REHEARSAL_RESULT=$PMIG/rehearsal.result
REHEARSAL=$PROOF/rehearsal-unused
STAGING=$STAGING
APP_PORT=$PORT_PROOF
TS_SERVE_PORT=8445
EXPECT_COMPOSE_PROJECT=runout-proof
PROFILE_PUBLIC_HOST=
QUIET_SECONDS=150
STOP_CHECK_SECONDS=150
SHA=$SHA
RAILWAY_PROJECT_ID=$RAILWAY_PROJECT_ID
RAILWAY_PROJECT_NAME=$RAILWAY_PROJECT_NAME
RAILWAY_ENVIRONMENT=$RAILWAY_ENVIRONMENT
RAILWAY_APP_SERVICE=$RAILWAY_APP_SERVICE
RAILWAY_DB_SERVICE=$RAILWAY_DB_SERVICE
RAILWAY_BACKUP_SERVICE=none
RAILWAY_WORKER_SERVICE=
RAILWAY_MERGE_SERVICE=${RAILWAY_MERGE_SERVICE:-}
RAILWAY_LINK_DIR=$RAILWAY_LINK_DIR
RAILWAY_DATABASE=runout
RAILWAY_DB_SYSTEM_ID=${RAILWAY_DB_SYSTEM_ID:-}
VOYAGER_DB_SYSTEM_ID=${VOYAGER_DB_SYSTEM_ID:-}
NAVIDROME_USER=
PUBLIC=0
PUBLIC_HOST=
SAAS_TARGET=
SAAS_FALLBACK=
RAILWAY_CNAME_TARGET=
EOF
  ) && chmod 600 "$TARGET.tmp" && mv -T "$TARGET.tmp" "$TARGET"
}

initialize_target() {
  [ ! -e "$TARGET" ] || return 0
  local RAILWAY_PROJECT_ID=$id RAILWAY_PROJECT_NAME=$name RAILWAY_ENVIRONMENT=$environment RAILWAY_LINK_DIR=$link
  write_target
}

proof_project_matches() {
  [ "$RAILWAY_PROJECT_ID" = "$id" ] && [ "$RAILWAY_PROJECT_NAME" = "$name" ] &&
    [ "$RAILWAY_ENVIRONMENT" = "$environment" ] && [ "$RAILWAY_LINK_DIR" = "$link" ]
}

# A new project, created in a new empty directory that no Railway link covers, its ID taken from init's
# own output. Every later Railway call checks that directory still names exactly this ID and name.
# The journal is the source of truth for both resume and deletion.
project_record() {
  local extra
  proof_path_owned "$PROOF/project.journal" || return 1
  read -r journal_status name id environment link extra < "$PROOF/project.journal" || return 1
  [[ "$name" =~ ^runout-proof-[0-9]+$ && -z "$extra" ]] || return 1
  if [ "$journal_status" = creating ]; then
    log "Check the Railway dashboard for $name before resolving project.journal."
    return 1
  fi
  [ "$journal_status" = created ] && uuid "$id" && uuid "$environment" &&
    [[ "$link" == "$PROOF"/railway-* ]] && proof_path_owned "$link"
}

phase_d_project() {
  local journal_status name id environment link out
  if [ ! -f "$PROOF/project.journal" ]; then
    [ -z "$(state_get railway_link_dir)" ] || no d_project "link directory already journaled; finish teardown first"
    [ -z "$(state_get proof_project)" ] || no d_project "legacy project record: reconcile it in the Railway dashboard first"
    name=runout-proof-$(date -u +%Y%m%d%H%M%S)
    link=$(mktemp -d "$PROOF/railway-XXXXXX") || no d_project "could not create a directory"
    proof_path_record "$link" && state_set railway_link_dir "$link" || no d_project "could not journal link directory"
    railway_local_link "$link" "" "" || no d_project "a Railway link already covers the new directory"
    printf 'creating %s\n' "$name" > "$PROOF/project.journal.tmp" &&
      mv -T "$PROOF/project.journal.tmp" "$PROOF/project.journal" &&
      proof_path_record "$PROOF/project.journal" || no d_project "could not journal project creation"
    out=$(cd "$link" && railway_clean init --name "$name" ${RAILWAY_WORKSPACE:+--workspace "$RAILWAY_WORKSPACE"} --json) ||
      no d_project "railway init failed: check the dashboard for $name"
    id=$(json_project_id <<< "$out")
    uuid "$id" || no d_project "no project ID in railway init output: check the dashboard for $name"
    environment=$(railway_local_link "$link" "$id" "") && uuid "$environment" ||
      no d_project "could not verify the new link: check the dashboard for $name"
    out=$(cd "$link" && railway_clean status --project "$id" --environment "$environment" --json) ||
      no d_project "could not verify the new project: check the dashboard for $name"
    [ "$(json_project_id <<< "$out")" = "$id" ] && [ "$(json_project_name <<< "$out")" = "$name" ] ||
      no d_project "the link did not name the new project: check the dashboard for $name"
    printf 'created %s %s %s %s\n' "$name" "$id" "$environment" "$link" > "$PROOF/project.journal.tmp" &&
      mv -T "$PROOF/project.journal.tmp" "$PROOF/project.journal" &&
      proof_path_record "$PROOF/project.journal" || no d_project "could not finish the project journal"
  fi
  project_record || no d_project "project journal needs reconciliation"
  initialize_target && in_proof proof_project_matches || no d_project "could not write the proof profile"
  ok d_project
}

# Steps on Railway, run with the profile loaded.
proof_railway_setup() {
  local v out major remote local_sha probe=$PMIG/stdin-probe.bin probe_failed=0
  local field service svc_id status journal_status name id environment link
  project_record && proof_project_matches || no d_pg "proof target does not match the project journal"
  for field in RAILWAY_DB_SERVICE RAILWAY_APP_SERVICE RAILWAY_MERGE_SERVICE; do
    case "$field" in
      RAILWAY_DB_SERVICE) service=Postgres ;;
      RAILWAY_APP_SERVICE) service=runout ;;
      RAILWAY_MERGE_SERVICE) service=runout-merge ;;
    esac
    status=$(railway_status) || no d_pg "could not inventory Railway services"
    svc_id=$(railway_service_id "${!field:-$service}" <<< "$status") || no d_pg "could not identify $service"
    if [ -z "$svc_id" ] && ! uuid "${!field:-}"; then
      if [ "$field" = RAILWAY_DB_SERVICE ]; then
        railway_linked add --database postgres 2>&1 | logged
      else
        railway_linked add --service "$service" 2>&1 | logged
      fi
      status=$(railway_status) || no d_pg "could not verify Railway service creation"
      svc_id=$(railway_service_id "$service" <<< "$status")
    fi
    uuid "$svc_id" || no d_pg "pinned $service service was not found"
    printf -v "$field" '%s' "$svc_id"
  done
  write_target || no d_pg "could not record Railway service pins"
  pg_ready() { rw_ssh "$RAILWAY_DB_SERVICE" pg_isready -q > /dev/null 2>&1; }
  wait_for 900 20 "the proof project's Postgres" pg_ready || no d_pg "Postgres did not answer within 15 minutes (railway ssh)"

  out=$(rw_ssh "$RAILWAY_DB_SERVICE" echo 'x  y' 2> /dev/null | tr -d '\r' | tail -n 1)
  case "$out" in "x  y") ok d_cli_args 1 ;; "x y") ok d_cli_args 2 ;; *) bad d_cli_args "unexpected output" 0; probe_failed=1 ;; esac
  rw_ssh "$RAILWAY_DB_SERVICE" false > /dev/null 2>&1; v=$?
  rw_ssh "$RAILWAY_DB_SERVICE" true > /dev/null 2>&1
  if [ $? = 0 ] && [ "$v" != 0 ]; then ok d_cli_exit "$v"; else bad d_cli_exit "not propagated" "$v"; probe_failed=1; fi
  [ -s "$probe" ] || openssl rand -out "$probe" $((4 * 1024 * 1024)) || no d_cli_stdin "could not write a probe file"
  local_sha=$(sha256sum < "$probe" | cut -d' ' -f1)
  remote=$(rw_ssh "$RAILWAY_DB_SERVICE" sha256sum < "$probe" 2> /dev/null | tr -d '\r' | tail -n 1 | cut -d' ' -f1)
  [ "$remote" = "$local_sha" ] || no d_cli_stdin "the far side's SHA-256 differs"
  ok d_cli_stdin "$(stat -c %s "$probe")"
  remote=$(rw_ssh "$RAILWAY_DB_SERVICE" sha256sum /bin/ls 2> /dev/null | tr -d '\r' | tail -n 1 | cut -d' ' -f1)
  rw_ssh "$RAILWAY_DB_SERVICE" cat /bin/ls > "$PMIG/stdout-probe.bin" 2> /dev/null
  [ -n "$remote" ] && [ "$(sha256sum < "$PMIG/stdout-probe.bin" | cut -d' ' -f1)" = "$remote" ] || no d_cli_stdout "a binary file's SHA-256 differs"
  ok d_cli_stdout "$(stat -c %s "$PMIG/stdout-probe.bin")"

  major=$(rw_ssh "$RAILWAY_DB_SERVICE" postgres --version 2> /dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n 1 | cut -d. -f1)
  [ "${major:-0}" -ge 18 ] || no d_pg "PostgreSQL ${major:-unknown}: set the Postgres service's image to PostgreSQL 18 in the dashboard and run prove.sh again" "${major:-0}"
  ok d_pg "$major"
  local db count
  for db in "$RAILWAY_DATABASE" runout_queue; do
    count=$(printf "select count(*) from pg_database where datname = '%s';\n" "$db" |
      rw_ssh "$RAILWAY_DB_SERVICE" psql -v ON_ERROR_STOP=1 -X -A -t -d postgres | tr -d '\r' | tail -n 1) ||
      no d_pg "could not inspect proof databases"
    case "$count" in
      0) printf 'create database %s;\n' "$db" |
        rw_ssh "$RAILWAY_DB_SERVICE" psql -X -q -v ON_ERROR_STOP=1 -d postgres > /dev/null 2>&1 ||
        no d_pg "could not create a proof database" ;;
      1) ;;
      *) no d_pg "could not verify proof database inventory" ;;
    esac
  done
  # A CLI probe that failed fails the phase (after the others ran, so the report shows each).
  [ "$probe_failed" = 0 ] || exit 1
}

# Fresh keys for the proof (never production's), set from a 0600 file through --stdin, read back unseen.
validate_proof_keys() {
  local digest
  proof_path_owned "$KEYS_ENV" && python3 "$HERE/proof/local_check.py" keys "$KEYS_ENV" &&
    digest=$(sha256sum < "$KEYS_ENV" | cut -d' ' -f1) && [ "$digest" = "$(state_get keys_digest)" ]
}

proof_railway_variables() {
  local k v
  if [ ! -e "$KEYS_ENV" ] && [ ! -L "$KEYS_ENV" ]; then
    local digest
    proof_keys_create "$KEYS_ENV" && proof_path_record "$KEYS_ENV" &&
      digest=$(sha256sum < "$KEYS_ENV" | cut -d' ' -f1) && state_set keys_digest "$digest" ||
      no d_variables "could not create and journal the proof keys"
  fi
  validate_proof_keys || no d_variables "proof keys lack valid generation ownership, mode or schema"
  local service offs=()
  for v in "${SWITCHES_OFF[@]}"; do offs+=("$v=false"); done
  for service in "$RAILWAY_APP_SERVICE" "$RAILWAY_MERGE_SERVICE"; do
    for k in "${KEYS[@]}"; do
      printf '%s' "$(sed -n "s/^$k=//p" "$KEYS_ENV")" | rw_set "$service" "$k" --stdin --skip-deploys > /dev/null 2>&1 ||
        no d_variables "railway variable set --stdin $k failed"
    done
    # Reference variables stay literal: Railway resolves ${{…}} itself.
    # shellcheck disable=SC2016
    rw_set "$service" --skip-deploys \
      'DATABASE_URL=postgresql://${{Postgres.PGUSER}}:${{Postgres.PGPASSWORD}}@${{Postgres.RAILWAY_PRIVATE_DOMAIN}}:5432/runout' \
      'QUEUE_DATABASE_URL=postgresql://${{Postgres.PGUSER}}:${{Postgres.PGPASSWORD}}@${{Postgres.RAILWAY_PRIVATE_DOMAIN}}:5432/runout_queue' \
      APP_ORIGIN=https://runout-proof.invalid RUNOUT_PROOF=1 "${offs[@]}" > /dev/null 2>&1 || no d_variables "railway variable set failed"
    python3 -c '
import json, sys
keys = dict(line.rstrip("\n").split("=", 1) for line in open(sys.argv[1]) if "=" in line)
q = json.load(open(sys.argv[2]))
switches = sys.argv[3:]
problems = []
problems += ["key " + k + " differs" for k in keys if q.get(k) != keys[k]]
problems += ["switch " + s + " is not false" for s in switches if q.get(s) != "false"]
banned = ("SPOTIFY_CLIENT", "LASTFM_API", "LASTFM_SHARED", "LASTFM_ALLOWED", "LASTFM_SYNC_ALLOWED", "MUSICBRAINZ", "LISTENBRAINZ_TOKEN")
problems += ["credential set: " + k for k in q if k.startswith(banned)]
for p in problems: print(p)
sys.exit(1 if problems else 0)' "$KEYS_ENV" <(rw_vars_json "$service") "${SWITCHES_OFF[@]}" 2>&1 | logged
    [ "${PIPESTATUS[0]}" = 0 ] || no d_variables "the proof project's variables are not as required (lines above): refusing to continue"
  done
  rw_set "$RAILWAY_MERGE_SERVICE" --skip-deploys RAILWAY_DOCKERFILE_PATH=Dockerfile.proof-merge > /dev/null ||
    no d_variables "could not select the maintenance Dockerfile"
  ok d_variables
}

proof_deploy() {
  local v service status payload=$PROOF/upload
  proof_dir "$SRC" || no d_deploy "unsafe proof checkout directory"
  local_path "$PROOF" "$SRC/.git" || no d_deploy "unsafe proof checkout path"
  [ -d "$SRC/.git" ] || git clone -q "$REPO_URL" "$SRC" || no d_deploy "git clone failed"
  disposable_checkout "$PROOF" "$SRC" || no d_deploy "unsafe proof checkout"
  status=$(git -C "$SRC" status --porcelain --ignored) && [ -z "$status" ] ||
    no d_deploy "proof checkout has modified, untracked or ignored files"
  git -C "$SRC" fetch -q origin && git -C "$SRC" checkout -q --detach "$SHA" || no d_deploy "could not check out the release"
  status=$(git -C "$SRC" status --porcelain --ignored) &&
    [ -z "$status" ] && [ "$(git -C "$SRC" rev-parse HEAD)" = "$SHA" ] ||
    no d_deploy "proof checkout is not clean at the release"
  remove_proof_path "$payload" && proof_dir "$payload" ||
    no d_deploy "could not create a fresh upload directory"
  git -C "$SRC" archive "$SHA" | tar -xf - -C "$payload" ||
    no d_deploy "could not extract the reviewed release"
  local_path "$payload" "$payload/server/REVISION" &&
    printf '%s\n' "$SHA" > "$payload/server/REVISION" || no d_deploy "could not write the proof revision"
  local dockerfile=$payload/Dockerfile.proof-merge
  local_path "$payload" "$dockerfile" &&
    { cat "$payload/Dockerfile" && printf '\nCMD ["sleep", "infinity"]\n'; } > "$dockerfile" ||
    no d_deploy "could not prepare the maintenance image"
  for service in "$RAILWAY_APP_SERVICE" "$RAILWAY_MERGE_SERVICE"; do
    deployed() { [ "$(railway_release_revision "$service")" = "$SHA" ]; }
    if ! deployed; then
      rw up "$payload" --path-as-root --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --service "$service" --ci 2>&1 | tail -n 5 | logged
      v=${PIPESTATUS[0]}
      [ "$v" = 0 ] || no d_deploy "railway up exited $v"
    fi
    wait_for 900 20 "the proof deploy" deployed || no d_deploy "the proof service does not run the release within 15 minutes"
  done
  [ "$(rw_ssh "$RAILWAY_MERGE_SERVICE" cat /proc/1/comm | tr -d '\r' | tail -n 1)" = sleep ] ||
    no d_deploy "the maintenance service must run sleep as PID 1"
  remove_proof_path "$payload" || no d_deploy "could not remove the upload directory"
  ok d_deploy
}

proof_railway_seed() {
  local out svc
  for svc in "$RAILWAY_APP_SERVICE" "$RAILWAY_MERGE_SERVICE"; do
    out=$(rw_ssh "$svc" bin/rails proof:effective_config 2> /dev/null | tr -d '\r') ||
      no d_config "could not read a proof service's effective config"
    all_off <<< "$out" | logged
    [ "${PIPESTATUS[0]}" = 0 ] || no d_config "a switch or a credential is set (lines above)"
  done
  ok d_config
  if [ -z "$(state_get done_railway_seed)" ]; then
    out=$(rw_ssh "$RAILWAY_APP_SERVICE" bin/rails proof:seed_dataset USERS=3 2> /dev/null | tr -d '\r' | grep '^{' | tail -n 1)
    [ -n "$out" ] || no d_seed "proof:seed_dataset printed no result"
    state_set done_railway_seed "$(now_utc)"
  fi
  out=$(railway_runner 'puts [User.count, Scrobble.count].join(" ")')
  [[ "$out" =~ ^3\ [1-9][0-9]*$ ]] || no d_seed "the proof project doesn't hold the synthetic archive"
  ok d_seed ${out}
}

proof_voyager_instance() {
  local pw v out
  instance_paths "$PROOF" "$PV" "$PV"/{compose.yaml,archive_fingerprint.sql,run-backup.sh,instance.env,runout.env,spotify.env,secrets} \
    "$PV/secrets/db_password" "$KEYS_ENV" || no d_instance "unsafe instance path"
  proof_dir "$PV" && proof_dir "$PV/secrets" && proof_dir "$PV/postgres" && proof_path_owned "$SRC" && validate_proof_keys || no d_instance "unsafe instance paths or proof keys"
  if [ -e "$PV/runout.env" ]; then disposable_env "$PV" proof || no d_instance "unsafe existing environment"; fi
  instance_paths "$PROOF" "$SRC/deploy/voyager"/{compose.yaml,archive_fingerprint.sql,run-backup.sh} ||
    no d_instance "unsafe release files"
  cp "$SRC/deploy/voyager/compose.yaml" "$SRC/deploy/voyager/archive_fingerprint.sql" "$SRC/deploy/voyager/run-backup.sh" "$PV/" || no d_instance "could not copy the release's files"
  python3 - "$PV/compose.yaml" <<'PYCOMPOSE' || no d_instance "could not isolate the proof network"
import sys
import yaml
path = sys.argv[1]
with open(path) as source:
    config = yaml.safe_load(source)
del config["services"]["app"]["networks"]["runout-net"]
del config["networks"]["runout-net"]
with open(path, "w") as destination:
    yaml.safe_dump(config, destination)
PYCOMPOSE
  printf '%s\n' RUNOUT_PROJECT=runout-proof "RUNOUT_DIR=$PV" "RUNOUT_TAG=$SHA" "RUNOUT_PORT=$PORT_PROOF" RUNOUT_ALIAS=runout-proof > "$PV/instance.env"
  [ -s "$PV/secrets/db_password" ] || openssl rand -hex 32 | tr -d '\n' > "$PV/secrets/db_password"
  if [ ! -s "$PV/runout.env" ]; then
    pw=$(cat "$PV/secrets/db_password")
    { cat "$KEYS_ENV"
      printf '%s\n' "DATABASE_URL=postgres://runout:$pw@db:5432/runout" "QUEUE_DATABASE_URL=postgres://runout:$pw@db:5432/runout_queue" \
        APP_ORIGIN=https://runout-proof.invalid RUNOUT_PROOF=1
      for v in "${SWITCHES_OFF[@]}"; do echo "$v=false"; done; } > "$PV/runout.env"
    unset pw
  fi
  chmod 600 "$PV/runout.env" "$PV/instance.env" "$PV/secrets/db_password"
  [ ! -e "$PV/backup.env" ] && [ ! -L "$PV/backup.env" ] || no d_instance "unexpected backup environment"
  [ ! -e "$PV/spotify.env" ] || no d_instance "$PV/spotify.env must never exist"
  local_docker image inspect "runout:$SHA" > /dev/null 2>&1 || local_docker build -q -t "runout:$SHA" "$SRC" > /dev/null || no d_instance "could not build the image"
  rc config --quiet || no d_instance "the proof instance's configuration was refused (line above)"
  ok d_instance
  out=$(rc run --rm --no-deps -T app bin/rails proof:effective_config 2> /dev/null)
  all_off <<< "$out" | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no d_instance_config "a switch or a credential is set (lines above)"
  ok d_instance_config
}

proof_pin_databases() {
  local railway_id voyager_id
  rc up -d db || no d_instance "could not start the proof database"
  wait_for 120 5 "the proof database" db_ready || no d_instance "the proof database did not become ready"
  railway_id=$(printf '%s\n' 'select system_identifier::text from pg_control_system()' | railway_psql | tr -d '\r') ||
    no d_instance "could not identify the Railway cluster"
  voyager_id=$(db_value 'select system_identifier::text from pg_control_system()') ||
    no d_instance "could not identify the Voyager cluster"
  [ "${RAILWAY_DB_SYSTEM_ID:-$railway_id}" = "$railway_id" ] &&
    [ "${VOYAGER_DB_SYSTEM_ID:-$voyager_id}" = "$voyager_id" ] ||
    no d_instance "a previously pinned proof database has changed"
  RAILWAY_DB_SYSTEM_ID=$railway_id VOYAGER_DB_SYSTEM_ID=$voyager_id
  production_target
  write_target || no d_instance "could not record proof database identities"
}

# The final dump over railway ssh stdout, checked by its SHA-256 on both sides.
proof_final_dump() {
  local remote bytes frozen
  (STATE=$STATE_FILE; railway_fence_intact && railway_db_identity && voyager_db_identity) ||
    no d_final_dump "the writer fence or a database identity no longer matches"
  [ -n "$(state_get done_final_dump)" ] && return 0
  frozen=$(sed -n 's/^frozen_at=//p' "$STATE_FILE")
  [[ "$frozen" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$ ]] || no d_final_dump "invalid freeze time"
  if [[ "$(now_utc)" = "$frozen" ]]; then sleep 1; fi
  remote=$(printf '%s\n' 'set -e' 'f=/tmp/runout-proof-final.dump' "pg_dump -Fc --no-owner --no-privileges -d $RAILWAY_DATABASE -f \"\$f\"" 'sha256sum "$f"' |
    rw_ssh "$RAILWAY_DB_SERVICE" sh -s 2> /dev/null | tr -d '\r' | tail -n 1 | cut -d' ' -f1)
  [[ "$remote" =~ ^[0-9a-f]{64}$ ]] || no d_final_dump "pg_dump on the proof project failed"
  rw_ssh "$RAILWAY_DB_SERVICE" cat /tmp/runout-proof-final.dump > "$PMIG/final.dump" 2> /dev/null
  [ "$(sha256sum "$PMIG/final.dump" | cut -d' ' -f1)" = "$remote" ] || no d_final_dump "the dump received differs from the one written (SHA-256)"
  rw_ssh "$RAILWAY_DB_SERVICE" rm -f /tmp/runout-proof-final.dump > /dev/null 2>&1
  railway_psql < "$PV/archive_fingerprint.sql" > "$PMIG/final-source.fp" 2> /dev/null || no d_final_dump "could not read the frozen proof project's fingerprint"
  printf '%s\n' "created_at=$(date -u +%Y%m%dT%H%M%SZ)" "dump_sha256=$remote" \
    "rows=$(awk -F'|' '/^rows /{s+=$2} END{print s+0}' "$PMIG/final-source.fp")" > "$PMIG/final.manifest"
  (STATE=$STATE_FILE; railway_fence_intact) || no d_final_dump "the writer fence changed during the dump"
  state_set done_final_dump "$(now_utc)"
  bytes=$(stat -c %s "$PMIG/final.dump")
  ok d_final_dump "$bytes"
}

phase_d() {
  # Phase r passed, or was deferred: then a proof-only marker, which only cutover.sh in proof mode accepts.
  if ! phase_passed r; then
    [ "$(state_get r_deferred)" = 1 ] || no d_project "needs phase r (the real backup, offline), or PROVE_DEFER_R=1"
    printf '%s\n' result=PROOF_DEFERRED "proof run: phase r deferred; not a rehearsal" > "$PMIG/rehearsal.result" || no d_project "could not record deferred rehearsal"
  fi
  [ -f "$PMIG/rehearsal.result" ] || no d_project "no rehearsal result"
  phase_d_project
  # Once fencing starts, resume the cutover without uploading or changing the writer service.
  if ! grep -qs '^railway_fence_started=' "$PMIG/cutover.state"; then
    in_proof proof_railway_setup || exit 1
    in_proof proof_railway_variables || exit 1
    in_proof proof_deploy || exit 1
    in_proof proof_railway_seed || exit 1
    in_proof proof_voyager_instance || exit 1
    in_proof proof_pin_databases || exit 1
  fi
  proof_path_owned "$PV" && proof_path_owned "$SRC" && validate_proof_keys ||
    no d_a0 "proof instance, checkout or keys are not owned"
  RUNOUT_TARGET=$TARGET "$HERE/cutover.sh" a0 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no d_a0 "lines above"
  ok d_a0
  skipped d_skip_a0
  RUNOUT_TARGET=$TARGET "$HERE/cutover.sh" freeze 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no d_freeze "lines above"
  ok d_freeze
  in_proof proof_final_dump || exit 1
  RUNOUT_TARGET=$TARGET "$HERE/cutover.sh" finish 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no d_finish "lines above"
  [ "$(in_proof db_value "select count(*) from pg_database where datname = 'runout_queue'" 2> /dev/null)" = 1 ] || no d_finish "the proof instance's queue database runout_queue doesn't exist"
  ok d_finish
  skipped d_skip_c7; skipped d_skip_c8; skipped d_skip_c9; skipped d_skip_p
}

# ============ e. rollback rehearsal ============
proof_counts_railway() { rw_ssh "$RAILWAY_APP_SERVICE" bin/rails proof:counts "SINCE=$1" 2> /dev/null | tr -d '\r' | grep '^{' | tail -n 1; }
compare_counts() {
  python3 -c '
import json, sys
a, b = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
keys = ["plays_since", "plays_since_by_user", "removed_since_by_user", "observations_since_by_user", "decisions_since", "submissions_since"]
diff = [k for k in keys if a.get(k) != b.get(k)]
dups = [b.get("duplicate_observations"), b.get("duplicate_plays")]
print(("differs: " + ",".join(diff)) if diff else "equal", "duplicates", dups)
sys.exit(1 if diff or dups != [0, 0] else 0)' "$1" "$2"
}

proof_rollback() {
  local frozen uids i uid hdr code n since out track exists cid
  frozen=$(sed -n 's/^frozen_at=//p' "$STATE_FILE")
  [ -n "$frozen" ] || no e_events "no freeze recorded"
  if [ -z "$(state_get done_events)" ]; then
    # Navidrome on, on the proof instance only (an inbound API; it calls nothing); tokens for two accounts.
    touch "$PV/.proof-navidrome" &&
      sed -i 's/^NAVIDROME_INGESTION_ENABLED=false/NAVIDROME_INGESTION_ENABLED=true/' "$PV/runout.env" ||
      no e_events "could not enable proof Navidrome"
    rc up -d app > /dev/null 2>&1 || no e_events "the proof app did not restart"
    wait_for 300 10 "the proof app" app_up || no e_events "the proof app did not come back with Navidrome on"
    out=$(rc exec -T app bin/rails proof:effective_config 2> /dev/null)
    all_off navidrome_ingestion_enabled <<< "$out" | logged
    [ "${PIPESTATUS[0]}" = 0 ] || no e_events "a switch other than Navidrome's, or a credential, is set"
    read -r -a uids <<< "$(voyager_runner 'puts User.order(:created_at, :id).limit(2).pluck(:id).join(" ")')"
    [ "${#uids[@]}" = 2 ] || no e_events "the restored archive has fewer than two accounts"
    since=$(state_get events_epoch)
    if [ -z "$since" ]; then
      since=$(date +%s) && state_set events_epoch "$since" || no e_events "could not record the events epoch"
    fi
    [[ "$since" =~ ^[0-9]+$ ]] || no e_events "invalid events epoch"
    for i in 0 1; do
      uid=${uids[$i]}
      rc exec -T app bin/rails "navidrome:token[$uid]" NAME=Proof 2> /dev/null | tail -n 1 > "$PV/secrets/nav_token_$i"
      hdr=$PV/secrets/nav_header_$i
      printf 'Authorization: Token %s\n' "$(cat "$PV/secrets/nav_token_$i")" > "$hdr"
      for n in 1 2; do
        track="Proof Navidrome $GENERATION $i $n"
        exists=$(voyager_runner "puts ListenSubmission.where(user_id: '$uid').where('body LIKE ?', '%$track%').exists?") ||
          no e_events "could not check for a recorded event"
        if [ "$exists" = true ]; then continue; fi
        [ "$exists" = false ] || no e_events "could not check for a recorded event"
        cid=$(rc ps -q --no-trunc app) &&
          grep -Fxq "$GENERATION container $cid" "$PV/.docker-resources" &&
          published_by "$cid" "$APP_PORT" || no e_events "proof loopback publication was not verified"
        code=$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' -H 'Host: runout-proof:3000' -H "@$hdr" -H 'Content-Type: application/json' \
          --data "{\"listen_type\":\"single\",\"payload\":[{\"listened_at\":$(( since - 600 * n - 60 * i )),\"track_metadata\":{\"artist_name\":\"Proof Artist\",\"track_name\":\"$track\",\"release_name\":\"Proof LP\",\"additional_info\":{\"submission_client\":\"Runout proof\",\"duration_ms\":200000}}}]}" \
          "http://127.0.0.1:$APP_PORT/api/listenbrainz/1/submit-listens")
        [ "$code" = 200 ] || no e_events "a synthetic Navidrome scrobble answered $code"
      done
      rm -f "$hdr"
    done
    processed() { [ "$(voyager_runner "puts ListenSubmission.where(state: 'processed').where('body LIKE ?', '%Proof Navidrome $GENERATION %').count")" = 4 ]; }
    wait_for 300 10 "the four synthetic scrobbles" processed || no e_events "the synthetic scrobbles were not processed"
    rc exec -T app bin/rails proof:synthetic_events "SINCE=$frozen" "EVENTS_EPOCH=$since" USERS=2 2> /dev/null | tail -n 1 | logged
    [ "${PIPESTATUS[0]}" = 0 ] || no e_events "proof:synthetic_events failed"
    state_set done_events "$(now_utc)"
  fi
  ok e_events
  rollback_runner proof:counts "SINCE=$frozen" 2> /dev/null | grep '^{' | tail -n 1 > "$PMIG/voyager.counts"
  [ -s "$PMIG/voyager.counts" ] || no e_compare "could not count the proof instance's events"

  "$HERE/rollback.sh" 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no e_rollback "lines above"
  ok e_rollback
  proof_counts_railway "$frozen" > "$PMIG/railway.counts"
  compare_counts "$PMIG/voyager.counts" "$PMIG/railway.counts" | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no e_compare "what the proof project holds since the freeze differs from the instance's, or has duplicates"
  ok e_compare

  "$HERE/rollback.sh" 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || no e_second_run "rollback.sh's second run failed"
  local file envs
  file=$(sed -n 's/^rollback_file=//p' "$STATE_FILE")
  envs=$(python3 -c 'import json,sys; h=json.loads(open(sys.argv[1]).readline()); n={"lastfm":"LASTFM_HISTORY_STORAGE_ENABLED"}; print(" ".join(n.get(p, p.upper()+"_INGESTION_ENABLED")+"=true" for p in h["providers"]))' "$file") ||
    no e_second_run "can't read the export's header"
  # shellcheck disable=SC2086  # NAME=true words
  out=$(rw_ssh "$RAILWAY_MERGE_SERVICE" env $envs CONFIRM_DATABASE="$RAILWAY_DATABASE" CONFIRM_DATABASE_SYSTEM_ID="$RAILWAY_DB_SYSTEM_ID" bin/rails archive:verify_since FILE=- < "$file" 2>&1 | tr -d '\r')
  grep -qx "VERIFIED" <<< "$out" || no e_second_run "the repeated verification failed"
  proof_counts_railway "$frozen" > "$PMIG/railway-again.counts"
  cmp -s "$PMIG/railway.counts" "$PMIG/railway-again.counts" || no e_second_run "the second run changed the proof project"
  ok e_second_run

  local mark=proof-$RUN_STAMP
  rw_set "$RAILWAY_APP_SERVICE" "RUNOUT_PROOF_MARK=$mark" --skip-deploys > /dev/null 2>&1 || no e_mark "railway variable set failed"
  [ "$(railway_var "$RAILWAY_APP_SERVICE" RUNOUT_PROOF_MARK)" = "$mark" ] || no e_mark "the variable doesn't read back"
  [ "$(railway_var "$RAILWAY_APP_SERVICE" SPOTIFY_INGESTION_ENABLED)" = false ] || no e_mark "the proof project's Spotify switch isn't false"
  ok e_mark
}

phase_e() {
  phase_passed d || no e_events "needs phase d"
  in_proof proof_rollback || exit 1
}

# ============ f. teardown ============
resources_left() {
  [ -f "$PROOF/project.journal" ] && echo "  Railway project recorded in $PROOF/project.journal"
  [ -d "$PV" ] && echo "  the proof instance $PV (compose project runout-proof)"
  [ -d "$OFF" ] && echo "  the offline instance $OFF with the REAL restored archive (compose project runout-proof-offline)"
  compgen -G "$PMIG/*" > /dev/null && echo "  files in $PMIG (including any owner-supplied backup files)"
  [ -f "$KEYS_ENV" ] && echo "  the proof keys $KEYS_ENV"
  [ -f "$SMOKE_SEED" ] && echo "  the smoke accounts' tokens $SMOKE_SEED"
  [ "${KEEP_STAGING:-0}" = 1 ] || { [ -n "$(rcs ps -q 2> /dev/null)" ] && echo "  staging (running)"; }
}

proof_delete_project() {
  local journal_status name id environment link
  if [ ! -f "$PROOF/project.journal" ]; then
    [ -z "$(state_get proof_project)" ]
    return
  fi
  project_record && initialize_target || { bad f_project "project journal needs reconciliation"; return 1; }
  delete_proof_project() {
    local status
    proof_project_matches || return 1
    if [ "$(state_get railway_delete_pending)" = "$id" ]; then
      status=$(railway_linked status --project "$id" --json 2>&1) && return 1
      status=${status#Error: }
      status=${status%.}
      [[ "$status" == "Project $id not found" || "$status" == "Project with ID $id not found" ]]
      return
    fi
    state_set railway_delete_pending "$id" && railway_status > /dev/null &&
      railway_linked delete --project "$id" --yes
  }
  if in_proof delete_proof_project 2>&1 | logged && [ "${PIPESTATUS[0]}" = 0 ]; then
    remove_proof_path "$PROOF/project.journal" && state_set railway_delete_pending "" || return 1
    ok f_project
  else
    bad f_project "delete $name ($id) in the Railway dashboard, then run prove.sh teardown again"
    return 1
  fi
}

removed() { local p; for p in "$@"; do [ ! -e "$p" ] && [ ! -L "$p" ] || return 1; done; }

# Older runs journaled the containing directories but not every generated file.
generated_proof_entry() {
  local path=$1 kind=$2 relative pg
  case "$path" in
    "$PMIG"/*)
      relative=${path#"$PMIG/"}
      [ "$kind" = f ] || return 1
      case "$relative" in
        target.conf|target.conf.tmp|rehearsal.result|offline.fp|stdin-probe.bin|stdout-probe.bin|final.dump|final-source.fp|final.manifest|\
        cutover.state|cutover.state.lock|railway.fp|voyager.fp|credentials.json|railway-after.fp|voyager.counts|railway.counts|railway-again.counts) return 0 ;;
      esac
      [[ "$relative" =~ ^(rollback-[[:alnum:]]{8}\.ndjson|cutover\.state\.(aborted-|rolled-back-)[0-9]{8}T[0-9]{6}Z|cutover\.state\.tmp\.[[:alnum:]]{8})$ ]]
      ;;
    "$PV"/postgres/*|"$OFF"/postgres/*)
      pg=${path#*/postgres/}
      case "$kind:$pg" in
        d:18|d:18/docker) return 0 ;;
        *:18/docker/*) pg=${pg#18/docker/} ;;
        *) return 1 ;;
      esac
      case "$kind:$pg" in
        d:base|d:global|d:pg_*)
          [[ "$pg" =~ ^(base|global|pg_(commit_ts|dynshmem|logical(/(mappings|snapshots))?|multixact(/(members|offsets))?|notify|replslot|serial|snapshots|stat|stat_tmp|subtrans|tblspc|twophase|wal(/(archive_status|summaries))?|xact))$ ]] && return 0 ;;
        f:PG_VERSION|f:postgresql.conf|f:postgresql.auto.conf|f:pg_hba.conf|f:pg_ident.conf|f:postmaster.opts|f:postmaster.pid|\
        f:global/pg_control|f:global/pg_filenode.map|f:global/pg_internal.init|f:pg_logical/replorigin_checkpoint|f:pg_stat/pgstat.stat) return 0 ;;
      esac
      [[ "$kind:$pg" =~ ^(d:base/[0-9]+|f:base/[0-9]+/(PG_VERSION|pg_filenode\.map|pg_internal\.init)|f:(base/[0-9]+|global)/[0-9]+(_(fsm|vm|init))?(\.[0-9]+)?|f:pg_(xact|subtrans|multixact/(members|offsets))/[0-9A-F]{4,8}|f:pg_wal/([0-9A-F]{24}(\.partial)?|archive_status/[0-9A-F]{24}\.(ready|done)|summaries/[0-9A-F]{40}\.summary))$ ]]
      ;;
    "$PV"/*)
      relative=${path#"$PV/"}
      [[ "$kind" = f && "$relative" =~ ^(compose\.yaml|archive_fingerprint\.sql|run-backup\.sh|instance\.env|runout\.env|\.docker-resources|\.proof-navidrome|\.runout-restored(\.tmp)?|secrets/(db_password|nav_(token|header)_[01]))$ ]]
      ;;
    "$OFF"/*|"$PROOF"/audit/*)
      relative=${path#"$tree/"}
      [[ "$kind" = f && "$relative" =~ ^(compose\.yaml|runout\.env|instance\.env|\.docker-resources|secrets/db_password)$ ]]
      ;;
    "$PROOF"/src/.git|"$PROOF"/src/.git/*)
      relative=${path#"$PROOF/src/"}
      case "$kind:$relative" in
        d:.git) return 0 ;;
        d:.git/*)
          [[ "$relative" =~ ^\.git/(branches|hooks|info|objects(/(info|pack|[0-9a-f]{2}))?|refs(/(heads|remotes(/origin)?|tags))?|logs(/refs(/(heads|remotes(/origin)?))?)?)$ ]] ;;
        f:.git/*)
          [[ "$relative" =~ ^\.git/(HEAD|ORIG_HEAD|FETCH_HEAD|config|description|index|packed-refs|info/exclude|logs/HEAD|hooks/(applypatch-msg|commit-msg|fsmonitor-watchman|post-update|pre-applypatch|pre-commit|pre-merge-commit|pre-push|pre-rebase|pre-receive|prepare-commit-msg|push-to-checkout|sendemail-validate|update)\.sample|objects/([0-9a-f]{2}/[0-9a-f]{38}|pack/pack-[0-9a-f]{40}\.(pack|idx|rev)))$ ||
            "$relative" == .git/refs/remotes/origin/HEAD || "$relative" == .git/logs/refs/remotes/origin/HEAD ||
            ( -n "$default_branch" && ( "$relative" == ".git/refs/heads/$default_branch" ||
              "$relative" == ".git/refs/remotes/origin/$default_branch" || "$relative" == ".git/logs/refs/heads/$default_branch" ||
              "$relative" == ".git/logs/refs/remotes/origin/$default_branch" ) ) ]] ;;
        *) return 1 ;;
      esac
      ;;
    "$PROOF"/upload/server/REVISION|"$PROOF"/upload/Dockerfile.proof-merge) [ "$kind" = f ] ;;
    "$PROOF"/src/*|"$PROOF"/upload/*) [ "${release_entries[${path#"$tree/"}]:-}" = "$kind" ] ;;
    *) return 1 ;;
  esac
}

remove_proof_path() {
  local tree=$1 entry path kind parent deferred default_branch= failed=0
  local -a command=() inventory=() files=() dirs=()
  local -A release_entries=() keep_dirs=() journaled=()
  removed "$tree" && return 0
  proof_path_owned "$tree" || return 1
  if [ "${2:-}" = privileged ]; then command=(sudo -n); fi
  if [ ! -d "$tree" ]; then
    "${command[@]}" rm -f -- "$tree" && removed "$tree"
    return
  fi
  if [[ "$tree" == "$PROOF/src" || "$tree" == "$PROOF/upload" ]]; then
    mapfile -d '' -t inventory < <(git -C "$HERE" ls-tree --full-tree -rtz "$SHA" && printf '\0')
    [ "${#inventory[@]}" -gt 0 ] && [ -z "${inventory[-1]}" ] || return 1
    unset 'inventory[-1]'
    for entry in "${inventory[@]}"; do
      case "$entry" in
        '040000 '*) release_entries["${entry#*$'\t'}"]=d ;;
        '100644 '*|'100755 '*) release_entries["${entry#*$'\t'}"]=f ;;
        '120000 '*) release_entries["${entry#*$'\t'}"]=l ;;
      esac
    done
  fi
  if [ "$tree" = "$PROOF/src" ] && [ -d "$tree/.git" ] && [ ! -L "$tree/.git" ]; then
    default_branch=$(git -C "$tree" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null) || default_branch=
    default_branch=${default_branch#refs/remotes/origin/}
  fi
  local journal_generation device inode
  while read -r journal_generation device inode path; do
    if [[ "$journal_generation" == "$GENERATION" && "$path" == "$tree/"* ]]; then journaled["$path"]=1; fi
  done < "$PROOF/paths.journal"
  mapfile -d '' -t inventory < <("${command[@]}" find "$tree" -xdev -depth -printf '%y %p\0' && printf '\0')
  [ "${#inventory[@]}" -gt 0 ] && [ -z "${inventory[-1]}" ] || return 1
  unset 'inventory[-1]'
  deferred=$(state_get r_deferred)
  for entry in "${inventory[@]}"; do
    kind=${entry%% *} path=${entry#* }
    if [[ "$path" == "$tree" || -n "${journaled[$path]:-}" ]]; then
      proof_path_owned "$path" || return 1
    elif ! generated_proof_entry "$path" "$kind"; then
      log "Keeping entry in $tree: ${path#"$tree/"}"
      parent=${path%/*}
      while [[ "$parent" == "$tree" || "$parent" == "$tree/"* ]]; do
        keep_dirs["$parent"]=1
        parent=${parent%/*}
      done
      if [[ "$tree" != "$PMIG" || "$deferred" != 1 ||
        ( "$path" != "$PMIG/proof.dump" && "$path" != "$PMIG/proof.manifest" ) || "$kind" != f ]]; then
        failed=1
      fi
      continue
    fi
    if [ "$kind" = d ]; then
      [ -n "${keep_dirs[$path]:-}" ] || dirs+=("$path")
    else
      files+=("$path")
    fi
  done
  [[ "$failed" = 0 || "$tree" == "$PMIG" ]] || return 1
  if [ "${#files[@]}" -gt 0 ]; then
    printf '%s\0' "${files[@]}" | xargs -0 "${command[@]}" rm -f -- || return 1
  fi
  if [ "${#dirs[@]}" -gt 0 ]; then
    printf '%s\0' "${dirs[@]}" | xargs -0 "${command[@]}" rmdir -- || return 1
  fi
  [ "$failed" = 0 ]
}

remove_proof_instance() {
  local project=$1 path=$2 inventory
  if removed "$path"; then
    inventory=$(proof_inventory "$project") && [ -z "$inventory" ]
    return
  fi
  proof_path_owned "$path" && proof_remove_resources "$project" "$path" &&
    remove_proof_path "$path" privileged
}

teardown() {
  local answer okall=0 f
  echo
  echo "Teardown deletes:"
  resources_left
  read -r -p "Type 'tear down' to go on (anything else keeps everything): " answer
  if [ "$answer" != "tear down" ]; then
    skipped f_declined
    echo "Resources left:"; resources_left
    return 3
  fi
  # Invalidate before any resource can disappear, including on an interrupted teardown.
  local preserve_rehearsal=""
  phase_passed r && preserve_rehearsal=1
  if [ ! -e "$PROOF/teardown.pending" ]; then
    (set -o noclobber; : > "$PROOF/teardown.pending") &&
      proof_path_record "$PROOF/teardown.pending" || return 1
  fi
  proof_path_owned "$PROOF/teardown.pending" || return 1
  for f in phase_d phase_e r_restored done_railway_seed done_final_dump done_events events_epoch; do
    state_set "$f" "" || return 1
  done
  proof_delete_project || okall=1
  if remove_proof_instance runout-proof "$PV" &&
    { [ "$(state_get r_deferred)" = 1 ] && ! proof_path_journaled "$OFF" > /dev/null ||
      remove_proof_instance runout-proof-offline "$OFF"; }; then
    ok f_instances
  else
    bad f_instances "Docker inventory, resource ownership or directory cleanup failed"
    okall=1
  fi
  if [ "$okall" = 0 ]; then
    if remove_proof_path "$PMIG" && remove_proof_path "$KEYS_ENV" &&
      remove_proof_path "$PROOF/src" && remove_proof_path "$PROOF/upload" && remove_proof_path "$PROOF/audit" &&
      { removed "$SMOKE_SEED" || { proof_path_owned "$STAGING/secrets" &&
        remove_proof_path "$SMOKE_SEED"; }; }; then
      state_set phase_a "" && state_set phase_b "" || okall=1
      proof_dir "$PMIG" || okall=1
      if [ -n "$preserve_rehearsal" ]; then
        printf '%s\n' result=PASS "proof run: offline completion recorded" > "$PMIG/rehearsal.result" || okall=1
      fi
      [ "$okall" = 1 ] || ok f_files
    else
      bad f_files "some files remain"; okall=1
    fi
  fi
  if [ ! -f "$PROOF/project.journal" ] && [ -z "$(state_get proof_project)" ]; then
    local link
    link=$(state_get railway_link_dir)
    if [ -n "$link" ]; then
      [[ "$link" == "$PROOF"/railway-* && "$link" != "$PROOF"/railway-*/* ]] &&
        remove_proof_path "$link" && state_set railway_link_dir "" || okall=1
    fi
  fi
  if [ "${KEEP_STAGING:-0}" = 1 ]; then
    if recover_staging &&
      [[ "$(staging_runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: Time.current)')" =~ ^[0-9]+$ ]] &&
      staging_up; then ok f_staging; else bad f_staging "could not recover healthy staging"; okall=1; fi
  elif [ -f "$STAGING/compose.yaml" ]; then
    if recover_staging && rcs stop > /dev/null 2>&1; then ok f_staging; else bad f_staging "could not stop staging"; okall=1; fi
  fi
  if [ "$okall" = 0 ]; then remove_proof_path "$PROOF/teardown.pending" || okall=1; fi
  if [ "$okall" = 0 ]; then record phase_f PASS; state_set phase_f PASS; else record phase_f FAIL; state_set phase_f FAIL; echo "Resources left:"; resources_left; fi
  return "$okall"
}

# ============ g. report ============
report() {
  local file tmp me pipe
  me=$(id -un)
  if [ -e "$REPORT_DIR" ] || [ -L "$REPORT_DIR" ]; then
    [ ! -L "$REPORT_DIR" ] && [ -d "$REPORT_DIR" ] && [ "$(stat -c '%U %a' "$REPORT_DIR")" = "$me 755" ] ||
      { log "FAIL  $REPORT_DIR exists but isn't a directory of $me's with mode 755 (or is a link): no report written"; return 1; }
  else
    (umask 022 && mkdir "$REPORT_DIR") || { log "FAIL  could not create $REPORT_DIR"; return 1; }
  fi
  file=$REPORT_DIR/report-$RUN_STAMP.txt
  tmp=$(umask 022 && mktemp "$REPORT_DIR/.report-XXXXXX") || { log "FAIL  could not create a file in $REPORT_DIR"; return 1; }
  local version
  version=$(railway_clean --version 2> /dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)
  # The release reported is the one recorded, and the checkout still is it.
  [ "$(state_get sha)" = "$SHA" ] && checkout_is "$SHA" || { rm -f "$tmp"; log "FAIL  the checkout is no longer the recorded release: no report written"; return 1; }
  {
    echo "Runout proof run (docs/voyager-migration.md §4b)"
    echo "Release: $SHA"
    echo "Railway CLI: ${version:-unknown}"
    echo "Written: $(now_utc)"
    echo "Overall outcome: $(if [ -e "$PROOF/teardown.pending" ]; then echo "FAIL (teardown pending)"
      else state_get overall | sed '/^$/d' | grep -E '^(PASS|FAIL|INCOMPLETE)$' || echo INCOMPLETE; fi)"
    if ! phase_passed r && [ "$(state_get r_deferred)" = 1 ]; then
      echo "Status: INCOMPLETE: phase r (the owner's real backup, offline) is deferred; the proof is not complete until it passes"
    fi
    echo
    echo "Each line: check, result, fixed description, values (numbers only). The latest result of each check."
    echo
    # Only ids from the fixed table, statuses from a fixed set and numbers reach the report.
    awk -F'\t' -v generation="$GENERATION" '$1 == generation { last[$2] = $3 "\t" $4; if (!($2 in seen)) { seen[$2] = 1; order[++n] = $2 } } END { for (i = 1; i <= n; i++) print order[i] "\t" last[order[i]] }' "$RESULTS" 2> /dev/null |
      while IFS=$'\t' read -r id status nums; do
        [ -n "${MSG[$id]+x}" ] || continue
        if [ -e "$PROOF/teardown.pending" ]; then
          case "$id" in a_*|b_*|d_*|e_*|r_*|phase_[abder]) continue ;; esac
        fi
        case "$status" in PASS | FAIL | SKIP) ;; *) continue ;; esac
        [[ "$nums" =~ ^[0-9?,]*$ ]] || nums=""
        printf '%-18s %-5s %s%s\n' "$id" "$status" "${MSG[$id]}" "${nums:+ [$nums]}"
      done
    pipe=("${PIPESTATUS[@]}")
    [ "${pipe[0]}" = 0 ] && [ "${pipe[1]}" = 0 ]
  } > "$tmp"
  local rendered=$?
  [ "$rendered" = 0 ] && [ -s "$tmp" ] || { rm -f "$tmp"; log "FAIL  the report could not be rendered: no report written"; return 1; }
  chmod 644 "$tmp" && mv -f "$tmp" "$file" || { rm -f "$tmp"; log "FAIL  could not write $file"; return 1; }
  log "Report: $file"
}

# ============ main ============
case "${1:-}" in
  init) log "Proof workspace initialized at $PMIG"; exit 0 ;;
  teardown) sudo -v || exit 1; teardown; v=$?; [ "$v" = 0 ] || state_set overall FAIL; report || v=1; exit "$v" ;;
  report) report; exit $? ;;
  "") ;;
  *) sed -n '2,10p' "$0" >&2; exit 2 ;;
esac

require docker git curl python3 openssl railway sha256sum flock realpath
# Root for the crash simulation and the read-only audit: asked once here, kept alive for the run.
sudo -v || { echo "prove.sh needs sudo (crash simulation, socket audit, teardown of the database files)" >&2; exit 1; }
( while kill -0 $$ 2> /dev/null; do sudo -n -v 2> /dev/null; sleep 60; done ) &
KEEPALIVE=$!
trap 'kill "$KEEPALIVE" 2> /dev/null' EXIT

[ ! -e "$PROOF/teardown.pending" ] || { log "Finish teardown before resuming the proof."; exit 1; }
if [ -n "$(state_get staging_started)" ]; then recover_staging || { log "FAIL  staging recovery"; exit 1; }; fi
state_set overall INCOMPLETE || exit 1
phase a phase_a
phase b phase_b
phase c phase_c && state_set saas_mode "$SAAS_MODE"
pin_images || OVERALL=1
if [ "${PROVE_DEFER_R:-0}" = 1 ]; then
  if ! phase_passed r; then
    state_set r_deferred 1
    record phase_r SKIP
    skipped r_deferred
  fi
else
  state_set r_deferred ""
  phase r phase_r
fi
phase d phase_d
phase e phase_e
teardown || OVERALL=1
if [ "$OVERALL" != 0 ]; then state_set overall FAIL
elif phase_passed r; then state_set overall PASS
else state_set overall INCOMPLETE; fi || OVERALL=1
report || OVERALL=1
if [ "$OVERALL" != 0 ]; then
  log "RESULT: FAIL (see the report and the FAIL lines above)"
elif ! phase_passed r; then
  log "RESULT: INCOMPLETE: every other phase passed, phase r (the real backup, offline) is deferred. Copy the backup"
  log "  (fetch-backup.sh proof) and run prove.sh again without PROVE_DEFER_R."
  OVERALL=4
else
  log "RESULT: PASS"
fi
exit "$OVERALL"
