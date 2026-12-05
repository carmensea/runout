#!/bin/bash
# The proof run (docs/voyager-migration.md §4b): exercises the migration and rollback scripts for real against
# disposable environments, and checks staging, recovery and exposure, before the production cutover. Run by boss
# on Voyager, from a clone of the branch under test (the SHA it proves is that clone's HEAD):
#
#   prove.sh              every phase, resumable (done phases are skipped); asks twice: once to confirm which
#                         Railway project is production (read only, never changed), once before the teardown
#   prove.sh teardown     the teardown alone (asks first)
#   prove.sh report       writes the report again from the logs
#
# Phases: a staging and live smoke tests (synthetic accounts); b recovery on staging; c exposure audit
# (read-only); d migration rehearsal: a disposable Railway project restored from the owner's latest backup,
# then cutover.sh a0, freeze, a final dump over railway ssh, finish, into a disposable Voyager instance; e
# rollback rehearsal: synthetic post-freeze events, rollback.sh into the disposable project, checked, run
# twice; f teardown; g a sanitised report in /tmp/runout-proof/ (counts and outcomes only).
#
# What it never does: change DNS; touch production's Railway project except to READ its variables (its
# encryption keys and SECRET_KEY_BASE, piped straight into the disposable project and the proof instance's 0600
# file, never shown); touch /srv/services/runout; switch traffic; call Spotify, Last.fm or ListenBrainz; give the
# disposable environments any Spotify or Last.fm credentials. Production's project ID is written into the
# profile as forbidden, and every script refuses it (lib.sh).
#
# Needs: the owner's latest backup decrypted onto Voyager first, on the owner's own machine:
#   deploy/voyager/fetch-backup.sh proof --repo … --key … --voyager boss@<voyager>
# (or an existing /srv/services/runout/migration/rehearsal.dump with its manifest, which prove.sh copies).
# Optional environment: PROD_RAILWAY_DIR (a directory linked to production; default: where prove.sh is run),
# RAILWAY_WORKSPACE (for `railway init`), KEEP_STAGING=1 (teardown leaves staging running for Navidrome),
# SAAS_HOST, SAAS_TARGET, SAAS_FALLBACK (run saas-check.sh resolve once the custom hostname is Active and a
# tunnel answers), CLOUDFLARED_IMAGE (for the offline ingress tests; default cloudflare/cloudflared:latest).
set -uo pipefail
INVOKED_IN=$(pwd)
HERE=$(cd "$(dirname "$0")" && pwd)
[ -z "${RUNOUT_TARGET:-}" ] || { echo "prove.sh writes its own profile: unset RUNOUT_TARGET" >&2; exit 2; }
[ "$(id -un)" != agent ] || { echo "prove.sh is run by boss, not by the development agent" >&2; exit 2; }
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"
set +e

PROOF=/srv/services/runout-proof
PV=$PROOF/voyager
LINK=$PROOF/railway
TARGET=$PROOF/target.conf
STATE=$PROOF/prove.state
PMIG=$PROOF/migration
PORT_PROOF=3003
REPORT_DIR=/tmp/runout-proof
CLOUDFLARED_IMAGE=${CLOUDFLARED_IMAGE:-cloudflare/cloudflared:latest}
PROD_RAILWAY_DIR=${PROD_RAILWAY_DIR:-$INVOKED_IN}
SMOKE_SEED=$STAGING/secrets/proof-smoke.json

mkdir -p "$PROOF" "$PMIG" "$LINK" && chmod 700 "$PROOF" "$PMIG" "$LINK"
RUN_STAMP=$(date -u +%Y%m%dT%H%M%SZ)
LOG=$PROOF/prove-$RUN_STAMP.log
exec > >(tee -a "$LOG") 2>&1

# Lines the report keeps are timestamped PASS/FAIL/SKIPPED/FINDING/CLI lines; sub-script and tool output
# is piped through `logged` so its PASS/FAIL lines carry a timestamp too.
logged() { while IFS= read -r line; do log "$line"; done; }
finding() { log "FINDING  $*"; }
cli() { log "CLI  $*"; }

SHA=$(state_get sha)
if [ -z "$SHA" ]; then
  SHA=$(git -C "$HERE" rev-parse HEAD 2> /dev/null)
  [ -z "$(git -C "$HERE" status --porcelain 2> /dev/null)" ] || { log "FAIL  $HERE has local changes: prove.sh proves a pushed commit"; exit 1; }
  [[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { log "FAIL  can't read the SHA of $HERE"; exit 1; }
  state_set sha "$SHA"
fi
log "Proving $SHA (log: $LOG)"

# --- the disposable Voyager instance and Railway project ---
pv() { docker compose -f "$PV/compose.yaml" --env-file "$PV/instance.env" "$@"; }
pv_runner() { pv exec -T app bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }
staging_runner() { rcs exec -T app bin/rails runner "$1" 2> /dev/null | sed '/^\s*$/d' | tail -n 1; }
staging_up() { [ "$(curl -s -o /dev/null -w '%{http_code}' -m 10 -H 'Host: runout-staging:3000' http://127.0.0.1:3001/up)" = 200 ]; }
# Runs a command with the proof profile loaded (lib.sh's rw/rc then act on the disposable environment only).
in_proof() { ( export RUNOUT_TARGET=$TARGET; . "$HERE/lib.sh"; set +e; "$@" ); }

# Production's Railway project, read only: the one command allowed is `variables --json` for its app service,
# and only after `railway status` there still names the project the owner confirmed.
prod_vars_json() {
  local id
  id=$(cd "$PROD_RAILWAY_DIR" && railway status --json 2> /dev/null | json_project_id)
  [ -n "$id" ] && [ "$id" = "$(state_get forbidden_project)" ] || { echo "REFUSED: $PROD_RAILWAY_DIR no longer links production" >&2; return 1; }
  (cd "$PROD_RAILWAY_DIR" && railway variables --service runout --json)
}
KEYS=(SECRET_KEY_BASE ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT)

identify_production() {
  [ -n "$(state_get forbidden_project)" ] && return 0
  local json id name answer
  json=$(cd "$PROD_RAILWAY_DIR" && railway status --json 2> /dev/null)
  id=$(json_project_id <<< "$json")
  name=$(python3 -c 'import json,sys; v=json.load(sys.stdin); p=v.get("project") if isinstance(v.get("project"), dict) else v; print(p.get("name") or "")' <<< "$json" 2> /dev/null)
  [ -n "$id" ] || { log "FAIL  $PROD_RAILWAY_DIR is not linked to a Railway project: run prove.sh from the directory linked to production, or set PROD_RAILWAY_DIR"; exit 1; }
  echo
  echo "Railway production, as linked in $PROD_RAILWAY_DIR: project '$name'."
  echo "prove.sh only READS its app service's variables (four keys, never shown) and refuses to change it in any way."
  read -r -p "Type the production project's name to confirm: " answer
  [ "$answer" = "$name" ] || { log "FAIL  production not confirmed; nothing was done"; exit 1; }
  state_set forbidden_project "$id"
}

# --- phase bookkeeping ---
phase() {
  local id=$1 title=$2 started status
  shift 2
  if [ "$(state_get "phase_$id")" = PASS ]; then log "PHASE $id ($title) already PASS; skipped"; return 0; fi
  log "PHASE $id: $title"
  started=$(date +%s)
  ( "$@" )
  status=$?
  if [ "$status" = 0 ]; then state_set "phase_$id" PASS; else state_set "phase_$id" FAIL; fi
  state_set "phase_${id}_seconds" $(( $(date +%s) - started ))
  log "PHASE $id $( [ "$status" = 0 ] && echo PASS || echo FAIL ) ($(( $(date +%s) - started )) s)"
  return "$status"
}

# ============ a. staging and live smoke tests ============
phase_a() {
  env -u RUNOUT_TARGET STAGING_SYNTHETIC=1 "$HERE/staging.sh" "$SHA" 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "a staging.sh did not pass"
  pass "a staging.sh at $SHA (S6 with a synthetic scrobble)"
  if [ ! -s "$SMOKE_SEED" ]; then
    rcs exec -T app bin/rails runner - < "$HERE/proof/smoke_seed.rb" 2> /dev/null | tail -n 1 > "$SMOKE_SEED.tmp"
    python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert len(d["users"]) == 2' "$SMOKE_SEED.tmp" 2> /dev/null || { rm -f "$SMOKE_SEED.tmp"; fail "a the synthetic accounts could not be created"; }
    chmod 600 "$SMOKE_SEED.tmp" && mv "$SMOKE_SEED.tmp" "$SMOKE_SEED"
  fi
  pass "a two synthetic accounts with plays to come, review items and Navidrome tokens (tokens in a 0600 file, not shown)"
  python3 "$HERE/proof/smoke.py" isolation "$SMOKE_SEED" 3001 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "a live smoke tests"
  pass "a live smoke tests on staging: 401s, isolation on every user-scoped route, cross-user 404s, CSRF, tokens, host authorization, passkey switch, exactly-once ingest"
}

# ============ b. recovery on staging ============
container() { rcs ps -q "$1" 2> /dev/null | head -n 1; }
restarts() { docker inspect -f '{{.RestartCount}}' "$1" 2> /dev/null; }
running() { [ "$(docker inspect -f '{{.State.Running}}' "$1" 2> /dev/null)" = true ]; }
restarted() { running "$1" && [ "$(restarts "$1")" -gt "$2" ]; }
db_answers() { [[ "$(staging_runner 'puts User.count')" =~ ^[0-9]+$ ]]; }
plays_of() { python3 "$HERE/proof/smoke.py" total "$SMOKE_SEED" "$1"; }
send_as() { python3 "$HERE/proof/smoke.py" send "$SMOKE_SEED" "$1" "$2" "${3:-20}"; }
plays_are() { [ "$(plays_of "$1")" = "$2" ]; }
queue_resumed() {
  [ "$(staging_runner "puts [SolidQueue::Job.where(class_name: 'NavidromeSweepJob').where('created_at > ?', Time.iso8601('$1')).exists?, SolidQueue::Process.where('last_heartbeat_at > ?', 2.minutes.ago).exists?].all?")" = true ]
}

# Simulates a crash of a service's main process and requires the restart policy to bring the container back
# (RestartCount up, running again). First SIGKILL to the main process from the host (sudo -n); then, if that
# isn't possible or didn't restart it, `kill -9 1` inside the container. Neither restarting it is a FAIL.
# Sets CRASH_HOW, CRASH_FROM, CRASH_TO.
crash() {
  local svc=$1 label=$2 cid pid
  cid=$(container "$svc")
  [ -n "$cid" ] || fail "b $label: no running container"
  CRASH_FROM=$(restarts "$cid"); CRASH_HOW=""; CRASH_TO=$CRASH_FROM
  pid=$(docker inspect -f '{{.State.Pid}}' "$cid" 2> /dev/null)
  if [[ "$pid" =~ ^[1-9][0-9]*$ ]] && sudo -n kill -9 "$pid" 2> /dev/null; then
    if wait_for 120 5 "$label's restart" restarted "$cid" "$CRASH_FROM"; then
      CRASH_HOW="host SIGKILL of its main process"
    else
      finding "$label: SIGKILL of its main process from the host did not restart the container"
    fi
  else
    finding "$label: can't SIGKILL its main process from the host (sudo -n unavailable or no PID); trying inside the container"
  fi
  if [ -z "$CRASH_HOW" ]; then
    CRASH_FROM=$(restarts "$cid")
    docker exec "$cid" kill -9 1 > /dev/null 2>&1
    if wait_for 120 5 "$label's restart" restarted "$cid" "$CRASH_FROM"; then
      CRASH_HOW="kill -9 1 inside the container"
    else
      fail "b $label: neither a host SIGKILL of its main process nor 'kill -9 1' inside the container restarted it (restart count still $(restarts "$cid"), running: $(docker inspect -f '{{.State.Running}}' "$cid" 2> /dev/null)); the restart policy is unproven"
    fi
  fi
  CRASH_TO=$(restarts "$cid")
}

phase_b() {
  [ -s "$SMOKE_SEED" ] || fail "b needs phase a's synthetic accounts"
  local cid count n before label t
  local marker
  marker=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["users"][0]["marker"])' "$SMOKE_SEED")

  # The app crashed: the restart policy brings it back. Simulated by killing the container's main process
  # (docker kill would count as a manual stop, which the restart policy may not undo).
  crash app "the app"
  wait_for 300 10 "staging's /up" staging_up || fail "b the app did not answer /up after its restart"
  pass "b app crashed ($CRASH_HOW): restarted by its policy (restart count $CRASH_FROM → $CRASH_TO) and answers /up"

  # The database crashed: both recover.
  crash db "the database"
  wait_for 300 10 "the app to reach the database" db_answers || fail "b the app did not reach the database again"
  staging_up || fail "b /up after the database's restart"
  pass "b database crashed ($CRASH_HOW): restarted by its policy (restart count $CRASH_FROM → $CRASH_TO); the app reconnects"

  # A scrobble while the source is paused: 503 (retry later), then accepted once on resume.
  before=$(plays_of 0)
  staging_runner "ListeningSource.find_by!(provider: 'navidrome', user: User.find_by!(display_name: '$marker')).update!(paused_at: Time.current); puts :ok" > /dev/null
  label=paused-$RUN_STAMP
  [ "$(send_as 0 "$label")" = 503 ] || fail "b a scrobble to a paused source should answer 503 (retry later)"
  staging_runner "ListeningSource.find_by!(provider: 'navidrome', user: User.find_by!(display_name: '$marker')).update!(paused_at: nil); puts :ok" > /dev/null
  [ "$(send_as 0 "$label")" = 200 ] || fail "b the retried scrobble was not accepted"
  wait_for 180 10 "the retried scrobble" plays_are 0 $((before + 1)) || fail "b the retried scrobble was not ingested"
  pass "b paused source: the client is told 503 (retry), the retry is ingested once"

  # A scrobble while the database is down: 503, then accepted once it is back.
  before=$(plays_of 0)
  label=dbdown-$RUN_STAMP
  rcs stop db > /dev/null 2>&1
  n=$(send_as 0 "$label" 30)
  rcs start db > /dev/null 2>&1
  [ "$n" = 503 ] || fail "b with the database down a scrobble answered '$n', not 503 (Navidrome would drop it)"
  wait_for 300 10 "the app to reach the database" db_answers || fail "b the app did not reach the database again"
  [ "$(send_as 0 "$label")" = 200 ] || fail "b the retry after the database came back was not accepted"
  wait_for 180 10 "the retried scrobble" plays_are 0 $((before + 1)) || fail "b the retried scrobble was not ingested"
  pass "b database down: 503 (retry), then the retry is ingested once"

  # The app paused (frozen process): no answer, which Navidrome retries; then ingested once.
  before=$(plays_of 0)
  label=frozen-$RUN_STAMP
  cid=$(container app)
  docker pause "$cid" > /dev/null
  n=$(send_as 0 "$label" 5)
  docker unpause "$cid" > /dev/null
  [ "$n" = no-answer ] || fail "b a paused app answered '$n'"
  [ "$(send_as 0 "$label")" = 200 ] || fail "b the retry after unpausing was not accepted"
  wait_for 180 10 "the retried scrobble" plays_are 0 $((before + 1)) || fail "b the retried scrobble was not ingested"
  [ "$(send_as 0 "$label")" = 200 ] && sleep 20
  plays_are 0 $((before + 1)) || fail "b a resend after recovery made a second play"
  pass "b paused app: no answer (client retries), then ingested exactly once, a further resend included"

  # The whole project restarted: the app, Solid Queue and the recurring navidrome_sweep come back.
  t=$(now_utc)
  rcs restart > /dev/null 2>&1
  wait_for 300 10 "staging's /up" staging_up || fail "b /up after restarting the project"
  wait_for 420 30 "Solid Queue and navidrome_sweep" queue_resumed "$t" || fail "b Solid Queue's recurring navidrome_sweep did not run within 7 minutes of the restart"
  pass "b compose restart: app up, Solid Queue heartbeating, recurring navidrome_sweep ran after the restart"

  # Restart policies and Docker at boot.
  local missing
  missing=$(rcs config --format json | python3 -c 'import json,sys; s=json.load(sys.stdin)["services"]; print(" ".join(k for k,v in s.items() if v.get("restart") not in ("always","unless-stopped") and not str(v.get("restart","")).startswith("on-failure")))')
  [ -z "$missing" ] || fail "b services without a restart policy: $missing"
  pass "b every started service has a restart policy (the backup job is a one-shot run, by design)"
  [ "$(systemctl is-enabled docker 2> /dev/null)" = enabled ] || fail "b docker is not enabled at boot (systemctl is-enabled docker)"
  pass "b docker starts at boot (systemctl is-enabled docker)"
  # Back to staging.sh's end state: Navidrome sources paused, so a pointed Navidrome buffers.
  staging_runner 'puts ListeningSource.where(provider: "navidrome").update_all(paused_at: Time.current)' > /dev/null
}

# ============ c. exposure audit (read-only) ============
phase_c() {
  local failed=0 out line port proc known
  # Listening sockets on every interface.
  out=$(sudo -n ss -H -tulpn 2> /dev/null || ss -H -tuln)
  local netid addr procs scope iface
  # Columns: Netid State Recv-Q Send-Q Local-Address:Port Peer-Address:Port [Process]
  while read -r netid addr procs; do
    case "$addr" in
      0.0.0.0:* | \*:* | "[::]:"*) scope="all interfaces" ;;
      0.0.0.0%* | "[::]%"* | \*%*) iface=${addr#*%}; scope="interface ${iface%:*} only" ;;
      *) continue ;;
    esac
    port=${addr##*:}
    proc=$(grep -o '(("[^"]*"' <<< "$procs" | head -n 1 | tr -d '("')
    known=""
    case "$port" in 22) known="SSH (known)" ;; 139 | 445) known="Samba (known)" ;; 137 | 138) known="Samba name service" ;; 41641) [ "$netid" = udp ] && known="Tailscale (WireGuard, default port)" ;; esac
    [ -z "$known" ] && [ "$proc" = tailscaled ] && known="Tailscale (WireGuard)"
    [ -z "$known" ] && [ "$scope" != "all interfaces" ] && known="one interface only"
    finding "socket on $scope: $netid port $port ${proc:+($proc) }${known:-UNEXPECTED}"
    [ -n "$known" ] || failed=1
  done < <(awk '{print $1, $5, $7}' <<< "$out")
  [ "$failed" = 0 ] && pass "c listening sockets: only SSH, Samba and Tailscale on all interfaces" ||
    log "FAIL  c sockets on all interfaces beyond the known ones (FINDING lines above)"
  log "SKIPPED  c reachability from the internet also depends on the router's port forwarding, which can't be checked from the host: check it once by hand"

  # Docker published ports.
  out=$(docker ps --format '{{.Names}}|{{.Ports}}')
  local exposed
  exposed=$(grep -E '(0\.0\.0\.0|\[::\]|:::)[0-9]*:?[0-9]+->' <<< "$out" | cut -d'|' -f1 | sort -u | tr '\n' ' ')
  if [ -n "$exposed" ]; then
    finding "containers publishing on all interfaces: $exposed"
    log "FAIL  c Docker publishes ports beyond 127.0.0.1 ($exposed)"; failed=1
  else
    pass "c Docker: every published port is bound to 127.0.0.1"
  fi

  # Runout's compose files publish nothing beyond loopback.
  local dir bad
  for dir in /srv/services/runout /srv/services/runout-staging "$PV"; do
    [ -f "$dir/instance.env" ] && [ -f "$dir/compose.yaml" ] || continue
    bad=$(docker compose -f "$dir/compose.yaml" --env-file "$dir/instance.env" config --format json 2> /dev/null | python3 -c '
import json, sys
s = json.load(sys.stdin)["services"]
print(" ".join(f"{k}:{p.get(\"published\")}" for k, v in s.items() for p in v.get("ports", []) if p.get("host_ip") != "127.0.0.1"))' 2> /dev/null) ||
      { log "FAIL  c can't read $(basename "$dir")'s compose configuration"; failed=1; continue; }
    [ -z "$bad" ] && pass "c $(basename "$dir") compose: published only on 127.0.0.1" || { log "FAIL  c $(basename "$dir") publishes $bad beyond loopback"; failed=1; }
  done

  # Firewall state, read only.
  if out=$(sudo -n ufw status 2> /dev/null); then log "INFO  c ufw: $(head -n 1 <<< "$out")"; else log "SKIPPED  c ufw status needs sudo (or ufw isn't installed)"; fi
  if out=$(sudo -n nft list tables 2> /dev/null); then log "INFO  c nftables: $(grep -c . <<< "$out") tables"; else log "SKIPPED  c nft list tables needs sudo"; fi

  # Tailscale: Serve only (tailnet), never Funnel.
  if command -v tailscale > /dev/null; then
    out=$(tailscale funnel status 2>&1)
    if grep -qi 'funnel on' <<< "$out"; then log "FAIL  c Tailscale Funnel is on"; failed=1; else pass "c Tailscale Funnel is off"; fi
    out=$(tailscale serve status 2>&1)
    log "INFO  c tailscale serve: $(grep -cE '^(https?|tcp)://' <<< "$out") handler(s), tailnet only"
  else
    log "SKIPPED  c tailscale is not installed here"
  fi

  # The tunnel's ingress rules, offline (no credentials, no network).
  local probe rule
  ingress() { docker run --rm --network none -v "$HERE/cloudflared.example.yml:/etc/cloudflared/config.yml:ro" "$CLOUDFLARED_IMAGE" tunnel --config /etc/cloudflared/config.yml ingress rule "$1" 2>&1; }
  if docker image inspect "$CLOUDFLARED_IMAGE" > /dev/null 2>&1 || docker pull -q "$CLOUDFLARED_IMAGE" > /dev/null 2>&1; then
    local ifail=0
    for probe in "${LB_PROBES[@]}"; do
      ingress "https://runout.idlewinny.com${probe#* }" | grep -q "http_status:404" || { log "FAIL  c the ingress would forward ${probe#* }"; ifail=1; }
    done
    for rule in "https://other.invalid/" "https://origin.second.invalid/up"; do
      ingress "$rule" | grep -q "http_status:404" || { log "FAIL  c the ingress would forward another hostname"; ifail=1; }
    done
    ingress "https://runout.idlewinny.com/overview" | grep -q "runout-public:3000" || { log "FAIL  c the ingress would not forward the app"; ifail=1; }
    [ "$ifail" = 0 ] && pass "c cloudflared ingress (offline, example config): app only; ListenBrainz API and other hostnames 404" || failed=1
  else
    log "SKIPPED  c cloudflared image $CLOUDFLARED_IMAGE unavailable for the offline ingress tests"
  fi

  # The SaaS route, once the custom hostname is Active and a tunnel answers (otherwise step P checks it).
  if [ -n "${SAAS_HOST:-}" ] && [ -n "${SAAS_TARGET:-}" ] && [ -n "${SAAS_FALLBACK:-}" ]; then
    "$HERE/saas-check.sh" resolve "$SAAS_HOST" "$SAAS_TARGET" "$SAAS_FALLBACK" 2>&1 | logged
    [ "${PIPESTATUS[0]}" = 0 ] || failed=1
  else
    log "SKIPPED  c SaaS route checks (saas-check.sh resolve): set SAAS_HOST, SAAS_TARGET and SAAS_FALLBACK once the custom hostname is Active and the tunnel runs; step P runs them anyway"
  fi
  return "$failed"
}

# ============ d. migration rehearsal ============
write_target() {
  local id=$1
  (umask 077 && cat > "$TARGET" << EOF
# prove.sh's proof profile (lib.sh). Disposable only; production's project is forbidden.
TARGET_MODE=proof
PROD=$PV
SRC=$PROOF/src
STATE_FILE=$PROOF/cutover.state
MIGRATION=$PMIG
REHEARSAL_RESULT=$PMIG/rehearsal.result
STAGING=/srv/services/runout-staging
APP_PORT=$PORT_PROOF
TS_SERVE_PORT=8445
EXPECT_COMPOSE_PROJECT=runout-proof
PROFILE_PUBLIC_HOST=
QUIET_SECONDS=150
STOP_CHECK_SECONDS=150
RAILWAY_PROJECT_ID=$id
RAILWAY_ENVIRONMENT=production
RAILWAY_APP_SERVICE=runout
RAILWAY_DB_SERVICE=Postgres
RAILWAY_BACKUP_SERVICE=none
RAILWAY_LINK_DIR=$LINK
RAILWAY_DATABASE=runout
FORBIDDEN_RAILWAY_PROJECT_ID=$(state_get forbidden_project)
EOF
  )
  chmod 600 "$TARGET"
}

# The real-data dump: from fetch-backup.sh proof, or a copy of the rehearsal's.
find_dump() {
  if [ ! -f "$PMIG/proof.dump" ] && [ -f /srv/services/runout/migration/rehearsal.dump ]; then
    cp /srv/services/runout/migration/rehearsal.dump "$PMIG/proof.dump" && cp /srv/services/runout/migration/rehearsal.manifest "$PMIG/proof.manifest"
  fi
  [ -f "$PMIG/proof.dump" ] && [ -f "$PMIG/proof.manifest" ] || fail "d no dump: run fetch-backup.sh proof on your machine first (§4b)"
  [ "$(sha256sum "$PMIG/proof.dump" | cut -d' ' -f1)" = "$(sed -n 's/^dump_sha256=//p' "$PMIG/proof.manifest")" ] || fail "d the dump doesn't match its manifest"
}

phase_d_project() {
  local id name
  id=$(state_get proof_project)
  if [ -z "$id" ]; then
    name=runout-proof-$(date -u +%Y%m%d%H%M)
    (cd "$LINK" && railway init --name "$name" ${RAILWAY_WORKSPACE:+--workspace "$RAILWAY_WORKSPACE"}) 2>&1 | logged
    id=$(cd "$LINK" && railway status --json 2> /dev/null | json_project_id)
    [ -n "$id" ] || fail "d railway init: no project ID readable from railway status --json"
    [ "$id" != "$(state_get forbidden_project)" ] || fail "d the new link points at production; stopping before anything else"
    state_set proof_project "$id"
    cli "railway init --name: created a project; railway status --json gives its ID: OK"
  fi
  write_target "$id"
  pass "d disposable Railway project, its profile written (production's ID forbidden)"
}

# Steps on Railway, run with the profile loaded.
proof_railway_setup() {
  local v out major remote local_sha
  if [ -z "$(state_get done_pg_added)" ]; then
    rw add --database postgres 2>&1 | logged
    rw add --service "$RAILWAY_APP_SERVICE" 2>&1 | logged
    state_set done_pg_added 1
  fi
  pg_ready() { rw_ssh "$RAILWAY_DB_SERVICE" pg_isready -q > /dev/null 2>&1; }
  wait_for 900 20 "the proof project's Postgres" pg_ready || fail "d the proof project's Postgres did not answer within 15 minutes (railway ssh)"
  cli "railway ssh -p/-e/-s -- <command>: runs a one-off command: OK"

  # What the CLI does with arguments, exit codes and binary streams.
  out=$(rw_ssh "$RAILWAY_DB_SERVICE" echo 'x  y' 2> /dev/null | tr -d '\r' | tail -n 1)
  case "$out" in "x  y") cli "railway ssh arguments: passed as an argument vector" ;; "x y") cli "railway ssh arguments: joined into a remote shell command line (scripts pass single words only)" ;; *) cli "railway ssh arguments: unexpected output" ;; esac
  rw_ssh "$RAILWAY_DB_SERVICE" false > /dev/null 2>&1; v=$?
  rw_ssh "$RAILWAY_DB_SERVICE" true > /dev/null 2>&1
  [ $? = 0 ] && [ "$v" != 0 ] && cli "railway ssh exit status: propagated (true 0, false $v)" || cli "railway ssh exit status: NOT propagated (false gave $v); scripts check outputs, not only exit codes"
  local_sha=$(sha256sum < "$PMIG/proof.dump" | cut -d' ' -f1)
  remote=$(rw_ssh "$RAILWAY_DB_SERVICE" sha256sum < "$PMIG/proof.dump" 2> /dev/null | tr -d '\r' | tail -n 1 | cut -d' ' -f1)
  [ "$remote" = "$local_sha" ] || fail "d railway ssh stdin is not byte-exact (the dump's hash differs on the far side)"
  cli "railway ssh stdin: $(stat -c %s "$PMIG/proof.dump") bytes passed byte-exact (SHA-256 equal)"
  remote=$(rw_ssh "$RAILWAY_DB_SERVICE" sha256sum /bin/ls 2> /dev/null | tr -d '\r' | tail -n 1 | cut -d' ' -f1)
  [ -n "$remote" ] && [ "$(rw_ssh "$RAILWAY_DB_SERVICE" cat /bin/ls 2> /dev/null | sha256sum | cut -d' ' -f1)" = "$remote" ] ||
    fail "d railway ssh stdout is not byte-exact (a binary file's hash differs)"
  cli "railway ssh stdout: a binary file arrived byte-exact (SHA-256 equal)"

  major=$(rw_ssh "$RAILWAY_DB_SERVICE" postgres --version 2> /dev/null | grep -oE '[0-9]+\.[0-9]+' | head -n 1 | cut -d. -f1)
  [ "${major:-0}" -ge 18 ] || fail "d the proof project's Postgres is ${major:-unknown}, the dump is from 18: set the Postgres service's image to PostgreSQL 18 in the dashboard and run prove.sh again"
  pass "d proof Postgres $major"

  # Databases, then the restore straight through railway ssh's stdin.
  if [ "$(echo "select count(*) from pg_database where datname = '$RAILWAY_DATABASE'" | rw_ssh "$RAILWAY_DB_SERVICE" psql -X -A -t -d postgres 2> /dev/null | tr -d '\r' | tail -n 1)" = 0 ]; then
    printf 'create database %s;\ncreate database runout_queue;\n' "$RAILWAY_DATABASE" | rw_ssh "$RAILWAY_DB_SERVICE" psql -X -q -v ON_ERROR_STOP=1 -d postgres > /dev/null 2>&1 ||
      fail "d could not create the proof databases"
  fi
  if [ -z "$(state_get done_railway_restore)" ]; then
    [ "$(echo "select count(*) from pg_tables where schemaname = 'public'" | railway_psql 2> /dev/null | tr -d '\r' | tail -n 1)" = 0 ] ||
      fail "d the proof database isn't empty and prove.sh didn't restore it: tear down and start again"
    rw_ssh "$RAILWAY_DB_SERVICE" pg_restore -d "$RAILWAY_DATABASE" --no-owner --no-privileges --exit-on-error < "$PMIG/proof.dump" > /dev/null 2>&1
    v=$?
    state_set done_railway_restore "$(now_utc)"
    cli "railway ssh stdin: pg_restore of the dump, exit $v"
  fi
  railway_psql < "$PV/archive_fingerprint.sql" > "$PMIG/railway-restored.fp" 2> /dev/null || fail "d could not read the restored fingerprint"
  v=$(awk -F'|' '/^rows /{s+=$2} END{print s}' "$PMIG/railway-restored.fp")
  [ "$v" = "$(sed -n 's/^rows=//p' "$PMIG/proof.manifest")" ] || fail "d $v rows in the proof project, the manifest says otherwise"
  pass "d the owner's backup restored into the proof project through railway ssh stdin ($v rows, as the manifest)"
  printf '%s\n' "result=PASS" "proof restore of the latest backup into the disposable Railway project" > "$REHEARSAL_RESULT"
}

proof_railway_variables() {
  local k json
  for k in "${KEYS[@]}"; do
    prod_vars_json | python3 -c 'import json,sys; sys.stdout.write(json.load(sys.stdin)[sys.argv[1]])' "$k" |
      rw_set "$RAILWAY_APP_SERVICE" "$k" --stdin --skip-deploys > /dev/null 2>&1 || fail "d railway variable set --stdin $k failed"
  done
  # Reference variables stay literal: Railway resolves ${{…}} itself.
  # shellcheck disable=SC2016
  rw_set "$RAILWAY_APP_SERVICE" --skip-deploys \
    'DATABASE_URL=postgresql://${{Postgres.PGUSER}}:${{Postgres.PGPASSWORD}}@${{Postgres.RAILWAY_PRIVATE_DOMAIN}}:5432/runout' \
    'QUEUE_DATABASE_URL=postgresql://${{Postgres.PGUSER}}:${{Postgres.PGPASSWORD}}@${{Postgres.RAILWAY_PRIVATE_DOMAIN}}:5432/runout_queue' \
    APP_ORIGIN=https://runout-proof.invalid RUNOUT_PROOF=1 SPOTIFY_INGESTION_ENABLED=false LISTENBRAINZ_INGESTION_ENABLED=false \
    NAVIDROME_INGESTION_ENABLED=false LASTFM_HISTORY_STORAGE_ENABLED=false METADATA_ENRICHMENT_ENABLED=false RUNOUT_PASSKEYS_ENABLED=false \
    CATALOGUE_DECISIONS_ENABLED=false LASTFM_SYNC_ENABLED=false > /dev/null 2>&1 || fail "d railway variable set failed"
  cli "railway variable set -e/-s KEY=VALUE … --skip-deploys, and KEY --stdin: OK"
  # Read back without showing: the four keys equal production's, and no app credential of any service is set.
  python3 -c '
import json, sys
p, q = json.load(open(sys.argv[1])), json.load(open(sys.argv[2]))
keys = sys.argv[3:]
assert all(q.get(k) == p.get(k) and q.get(k) for k in keys), "keys differ"
banned = [k for k in q if k.startswith(("SPOTIFY_CLIENT", "LASTFM_API", "LASTFM_SHARED", "LISTENBRAINZ_TOKEN"))]
assert not banned, "credentials set: " + ",".join(banned)
assert q.get("SPOTIFY_INGESTION_ENABLED") == "false"' <(prod_vars_json) <(rw_vars_json "$RAILWAY_APP_SERVICE") "${KEYS[@]}" 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "d the proof project's variables are not as required (keys equal to production's; no Spotify, Last.fm or other app credentials): refusing to continue"
  cli "railway variables --json (production, read only; and the proof project): parsed; the four keys read back equal"
  pass "d proof variables: production's keys (not shown), every switch off, no Spotify/Last.fm credentials, no custom domain"
}

proof_deploy() {
  if [ ! -d "$PROOF/src/.git" ]; then git clone -q "$REPO_URL" "$PROOF/src"; fi
  git -C "$PROOF/src" fetch -q origin && git -C "$PROOF/src" checkout -q --detach "$SHA"
  [ "$(git -C "$PROOF/src" rev-parse HEAD)" = "$SHA" ] || fail "d $PROOF/src is not at $SHA"
  echo "$SHA" > "$PROOF/src/server/REVISION"
  if [ "$(rw_ssh "$RAILWAY_APP_SERVICE" cat /rails/REVISION 2> /dev/null | tr -d '\r' | tail -n 1)" != "$SHA" ]; then
    rw up "$PROOF/src" --path-as-root "${RW_PROJECT_ARGS[@]}" "${RW_ENV_ARGS[@]}" --service "$RAILWAY_APP_SERVICE" --ci 2>&1 | tail -n 5 | logged
    cli "railway up <clean checkout> --path-as-root -p/-e/-s --ci: exit ${PIPESTATUS[0]}"
  fi
  deployed() { [ "$(rw_ssh "$RAILWAY_APP_SERVICE" cat /rails/REVISION 2> /dev/null | tr -d '\r' | tail -n 1)" = "$SHA" ]; }
  wait_for 900 20 "the proof deploy" deployed || fail "d the proof project does not run $SHA within 15 minutes"
  pass "d the proof project runs $SHA (railway up from a clean checkout)"
}

proof_voyager_instance() {
  mkdir -p "$PV/secrets" && chmod 700 "$PV" "$PV/secrets"
  cp "$PROOF/src/deploy/voyager/compose.yaml" "$PROOF/src/deploy/voyager/archive_fingerprint.sql" "$PROOF/src/deploy/voyager/run-backup.sh" "$PV/"
  printf '%s\n' RUNOUT_PROJECT=runout-proof "RUNOUT_DIR=$PV" "RUNOUT_TAG=$SHA" "RUNOUT_PORT=$PORT_PROOF" RUNOUT_ALIAS=runout-proof > "$PV/instance.env"
  [ -s "$PV/secrets/db_password" ] || openssl rand -hex 32 | tr -d '\n' > "$PV/secrets/db_password"
  if [ ! -s "$PV/runout.env" ]; then
    prod_vars_json | python3 -c '
import json, sys
v = json.load(sys.stdin)
with open(sys.argv[1], "w") as f:
    for k in sys.argv[2:]:
        f.write(f"{k}={v[k]}\n")' "$PV/runout.env" "${KEYS[@]}" || fail "d could not copy the keys for the proof instance"
    local pw
    pw=$(cat "$PV/secrets/db_password")
    printf '%s\n' "DATABASE_URL=postgres://runout:$pw@db:5432/runout" "QUEUE_DATABASE_URL=postgres://runout:$pw@db:5432/runout_queue" \
      APP_ORIGIN=https://runout-proof.invalid RUNOUT_PROOF=1 SPOTIFY_INGESTION_ENABLED=false LISTENBRAINZ_INGESTION_ENABLED=false \
      NAVIDROME_INGESTION_ENABLED=false LASTFM_HISTORY_STORAGE_ENABLED=false METADATA_ENRICHMENT_ENABLED=false RUNOUT_PASSKEYS_ENABLED=false \
      CATALOGUE_DECISIONS_ENABLED=false >> "$PV/runout.env"
  fi
  printf '%s\n' "SHA=$SHA" NAVIDROME_USER= PUBLIC=0 > "$PV/cutover.conf"
  chmod 600 "$PV/runout.env" "$PV/cutover.conf" "$PV/instance.env" "$PV/secrets/db_password"
  docker image inspect "runout:$SHA" > /dev/null 2>&1 || docker build -q -t "runout:$SHA" "$PROOF/src" > /dev/null
  pass "d disposable Voyager instance (compose project runout-proof, 127.0.0.1:$PORT_PROOF): production's keys, every switch off, no Spotify credentials"
}

proof_final_dump() {
  [ -n "$(state_get done_final_dump)" ] && return 0
  rw_ssh "$RAILWAY_DB_SERVICE" pg_dump -Fc --no-owner --no-privileges -d "$RAILWAY_DATABASE" > "$PMIG/final.dump" 2> /dev/null || cli "railway ssh stdout: pg_dump exit non-zero"
  docker run --rm -i postgres:18 pg_restore -l < "$PMIG/final.dump" > /dev/null 2>&1 || fail "d the final dump from railway ssh stdout isn't a readable archive"
  railway_psql < "$PV/archive_fingerprint.sql" > "$PMIG/final-source.fp" 2> /dev/null || fail "d could not read the frozen proof project's fingerprint"
  printf '%s\n' "created_at=$(date -u +%Y%m%dT%H%M%SZ)" "dump_sha256=$(sha256sum "$PMIG/final.dump" | cut -d' ' -f1)" \
    "rows=$(awk -F'|' '/^rows /{s+=$2} END{print s}' "$PMIG/final-source.fp")" > "$PMIG/final.manifest"
  state_set done_final_dump "$(now_utc)"
  cli "railway ssh stdout: pg_dump of the frozen proof database, $(stat -c %s "$PMIG/final.dump") bytes, a valid archive"
  pass "d proof-mode final dump straight from the frozen proof project (railway ssh stdout), with its manifest"
}

phase_d() {
  find_dump
  phase_d_project
  mkdir -p "$PV" && chmod 700 "$PV"
  [ -d "$PROOF/src/.git" ] || git clone -q "$REPO_URL" "$PROOF/src"
  git -C "$PROOF/src" fetch -q origin && git -C "$PROOF/src" checkout -q --detach "$SHA"
  cp "$PROOF/src/deploy/voyager/archive_fingerprint.sql" "$PV/"
  in_proof proof_railway_setup || fail "d Railway setup"
  in_proof proof_railway_variables || fail "d Railway variables"
  in_proof proof_deploy || fail "d Railway deploy"
  in_proof proof_voyager_instance || fail "d proof instance"
  RUNOUT_TARGET=$TARGET "$HERE/cutover.sh" a0 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "d cutover.sh a0 (proof)"
  RUNOUT_TARGET=$TARGET "$HERE/cutover.sh" freeze 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "d cutover.sh freeze (proof)"
  in_proof proof_final_dump || fail "d final dump"
  RUNOUT_TARGET=$TARGET "$HERE/cutover.sh" finish 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "d cutover.sh finish (proof)"
  pass "d migration rehearsal: a0, freeze, final dump, finish (C3 to C7 for real, C5 fingerprints identical; C7 polling, C8, C9 and P SKIPPED)"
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
print("differs: " + ",".join(diff) if diff else "equal", "duplicates", dups)
sys.exit(1 if diff or dups != [0, 0] else 0)' "$1" "$2"
}

proof_rollback() {
  local frozen uids i uid hdr code n since
  frozen=$(sed -n 's/^frozen_at=//p' "$STATE_FILE")
  [ -n "$frozen" ] || fail "e no freeze recorded"
  if [ -z "$(state_get done_events)" ]; then
    # Navidrome on, on the proof instance only; tokens for the first two accounts.
    sed -i 's/^NAVIDROME_INGESTION_ENABLED=false/NAVIDROME_INGESTION_ENABLED=true/' "$PV/runout.env"
    rc up -d app > /dev/null 2>&1
    wait_for 300 10 "the proof app" app_up || fail "e the proof app did not come back with Navidrome on"
    uids=$(voyager_runner 'puts User.order(:created_at, :id).limit(2).pluck(:id).join(" ")')
    read -r -a uids <<< "$uids"
    [ "${#uids[@]}" = 2 ] || fail "e the restored archive has fewer than two accounts"
    since=$(now_utc)
    for i in 0 1; do
      uid=${uids[$i]}
      rc exec -T app bin/rails "navidrome:token[$uid]" NAME=Proof 2> /dev/null | tail -n 1 > "$PV/secrets/nav_token_$i"
      hdr=$PV/secrets/nav_header_$i
      printf 'Authorization: Token %s\n' "$(cat "$PV/secrets/nav_token_$i")" > "$hdr"
      for n in 1 2; do
        code=$(curl -s -o /dev/null -w '%{http_code}' -H 'Host: runout-proof:3000' -H "@$hdr" -H 'Content-Type: application/json' \
          --data "{\"listen_type\":\"single\",\"payload\":[{\"listened_at\":$(( $(date +%s) - 600 * n - 60 * i )),\"track_metadata\":{\"artist_name\":\"Proof Artist\",\"track_name\":\"Proof Navidrome $i $n\",\"release_name\":\"Proof LP\",\"additional_info\":{\"submission_client\":\"Runout proof\",\"duration_ms\":200000}}}]}" \
          "http://127.0.0.1:$APP_PORT/api/listenbrainz/1/submit-listens")
        [ "$code" = 200 ] || fail "e a synthetic Navidrome scrobble answered $code"
      done
    done
    processed() { [ "$(voyager_runner "puts ListenSubmission.where(state: 'processed').where('received_at > ?', Time.iso8601('$since')).count")" = 4 ]; }
    wait_for 300 10 "the four synthetic scrobbles" processed || fail "e the synthetic scrobbles were not processed"
    rc exec -T app bin/rails proof:synthetic_events "SINCE=$frozen" USERS=2 2> /dev/null | tail -n 1 | logged
    [ "${PIPESTATUS[0]}" = 0 ] || fail "e proof:synthetic_events failed"
    state_set done_events "$(now_utc)"
    pass "e post-freeze events on the proof instance for two accounts: Navidrome scrobbles through the API, a Spotify-style play, a Last.fm-style report, a review decision, a removed pre-freeze play"
  fi
  rc exec -T app bin/rails proof:counts "SINCE=$frozen" 2> /dev/null | grep '^{' | tail -n 1 > "$PMIG/voyager.counts"
  [ -s "$PMIG/voyager.counts" ] || fail "e could not count the proof instance's events"

  "$HERE/rollback.sh" 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "e rollback.sh (proof)"
  proof_counts_railway "$frozen" > "$PMIG/railway.counts"
  compare_counts "$PMIG/voyager.counts" "$PMIG/railway.counts" | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "e what Railway holds since the freeze differs from Voyager's, or has duplicates"
  pass "e every post-freeze event carried to the proof project, per user index, with no duplicate"

  # A second run changes nothing: rollback.sh again, then the merge itself committed again.
  "$HERE/rollback.sh" 2>&1 | logged
  [ "${PIPESTATUS[0]}" = 0 ] || fail "e rollback.sh's second run"
  local file envs out
  file=$(sed -n 's/^rollback_file=//p' "$STATE_FILE")
  envs=$(python3 -c 'import json,sys; h=json.loads(open(sys.argv[1]).readline()); n={"lastfm":"LASTFM_HISTORY_STORAGE_ENABLED"}; print(" ".join(n.get(p, p.upper()+"_INGESTION_ENABLED")+"=true" for p in h["providers"]))' "$file")
  # shellcheck disable=SC2086  # NAME=true words
  out=$(rw_ssh "$RAILWAY_APP_SERVICE" env $envs CONFIRM_DATABASE="$RAILWAY_DATABASE" bin/rails archive:merge_since FILE=- < "$file" 2>&1)
  grep -qx "RESULT: COMMITTED AND VERIFIED" <<< "$(tr -d '\r' <<< "$out")" || fail "e the repeated merge did not verify"
  cli "railway ssh -- env NAME=true … (switches for one command only), file on stdin: the repeated merge ran"
  proof_counts_railway "$frozen" > "$PMIG/railway-again.counts"
  cmp -s "$PMIG/railway.counts" "$PMIG/railway-again.counts" || fail "e the second run changed the proof project"
  pass "e a second rollback.sh and a repeated merge are no-ops (counts identical, verified)"

  # The switches back and a harmless proof variable, read back. Spotify stays false.
  local mark
  mark=proof-$RUN_STAMP
  rw_set "$RAILWAY_APP_SERVICE" "RUNOUT_PROOF_MARK=$mark" --skip-deploys > /dev/null 2>&1 || fail "e railway variable set RUNOUT_PROOF_MARK"
  [ "$(railway_var "$RAILWAY_APP_SERVICE" RUNOUT_PROOF_MARK)" = "$mark" ] || fail "e RUNOUT_PROOF_MARK doesn't read back"
  [ "$(railway_var "$RAILWAY_APP_SERVICE" SPOTIFY_INGESTION_ENABLED)" = false ] || fail "e the proof project's Spotify switch isn't false"
  cli "railway variable set + railway variables --json read-back of a harmless variable: OK"
  pass "e the proof project's switches restored as recorded (Spotify false) and a harmless variable set and read back"
}

phase_e() {
  [ "$(state_get phase_d)" = PASS ] || fail "e needs phase d"
  in_proof proof_rollback || fail "e rollback rehearsal"
}

# ============ f. teardown ============
proof_delete_project() {
  local id linked
  id=$(state_get proof_project)
  [ -n "$id" ] || return 0
  [ "$id" != "$(state_get forbidden_project)" ] || { log "FAIL  f refusing to delete: the recorded proof project is production's"; return 1; }
  linked=$(cd "$LINK" && railway status --json 2> /dev/null | json_project_id)
  [ "$linked" = "$id" ] || { log "FAIL  f $LINK is not linked to the proof project; delete it from the dashboard"; return 1; }
  if (cd "$LINK" && railway delete --project "$id" --yes) 2>&1 | logged; then
    cli "railway delete --project <id> --yes: OK"
    state_set proof_project ""
  else
    cli "railway delete: failed (2FA or confirmation?); delete the project runout-proof-* in the dashboard"
    return 1
  fi
}

teardown() {
  local answer
  echo
  echo "Teardown: deletes the disposable Railway project (runout-proof-*), the proof instance in $PV, and the"
  echo "real-data dumps, exports and fingerprints in $PMIG. Staging $( [ "${KEEP_STAGING:-0}" = 1 ] && echo "stays running (KEEP_STAGING=1)" || echo "is stopped (KEEP_STAGING=1 keeps it)")."
  read -r -p "Type 'tear down' to go on (anything else keeps everything for a look): " answer
  [ "$answer" = "tear down" ] || { log "SKIPPED  f teardown declined: run '$0 teardown' later"; return 0; }
  local t0 ok=0
  t0=$(date +%s)
  proof_delete_project || ok=1
  if [ -f "$PV/compose.yaml" ]; then pv down -v > /dev/null 2>&1 || true; fi
  [ -d "$PV/postgres" ] && { sudo rm -rf "$PV/postgres" || ok=1; }
  rm -f "$PMIG"/*.dump "$PMIG"/*.manifest "$PMIG"/*.ndjson "$PMIG"/*.ndjson.log "$PMIG"/*.fp "$PMIG"/*.counts "$PMIG"/credentials.json "$PV/runout.env" "$PV"/secrets/* "$SMOKE_SEED"
  if [ "${KEEP_STAGING:-0}" != 1 ]; then rcs stop > /dev/null 2>&1 || true; fi
  [ "$ok" = 0 ] && pass "f teardown: proof project deleted, proof instance and real-data files removed ($(( $(date +%s) - t0 )) s)" || log "FAIL  f teardown incomplete (see above)"
  state_set phase_f "$( [ "$ok" = 0 ] && echo PASS || echo FAIL)"
}

# ============ g. report ============
report() {
  local file
  (umask 022 && mkdir -p "$REPORT_DIR") && chmod 755 "$REPORT_DIR"
  file=$REPORT_DIR/report-$RUN_STAMP.txt
  {
    echo "Runout proof run (docs/voyager-migration.md §4b)"
    echo "Release: $SHA"
    echo "Railway CLI: $(railway --version 2> /dev/null | head -n 1)"
    echo "Written: $(now_utc)"
    echo
    echo "== Phases =="
    for p in a b c d e f; do echo "$p: $(state_get "phase_$p") $(state_get "phase_${p}_seconds") s"; done
    echo
    echo "== Checks (all runs, oldest first) =="
    cat "$PROOF"/prove-*.log 2> /dev/null | grep -E '^[0-9]{2}:[0-9]{2}:[0-9]{2}  (PASS|FAIL|SKIPPED|FINDING|CLI|INFO|PHASE)' | cut -c11-
  } | sed -E -e 's/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/<uuid>/g' \
              -e "s/$SHA/<release>/g" -e 's/\b[0-9a-f]{24,}\b/<hex>/g' -e 's/rnt_[A-Za-z0-9_-]+/<token>/g' \
              -e 's/Proof[0-9a-f]{6}[AB]/<synthetic>/g' -e 's/[A-Za-z0-9-]+\.[A-Za-z0-9-]+\.ts\.net/<tailnet>/g' \
              -e 's/runout-proof-[0-9]{12}/runout-proof-<stamp>/g' > "$file.tmp"
  sed -i "2s/.*/Release: $SHA/" "$file.tmp"
  mv "$file.tmp" "$file" && chmod 644 "$file"
  log "Report: $file"
}

# ============ main ============
case "${1:-}" in
  teardown) teardown; report; exit 0 ;;
  report) report; exit 0 ;;
  "") ;;
  *) sed -n '2,12p' "$0" >&2; exit 2 ;;
esac

require docker git curl python3 openssl railway sha256sum flock
identify_production
phase a "staging and live smoke tests" phase_a
phase b "recovery on staging" phase_b
phase c "exposure audit" phase_c
phase d "migration rehearsal" phase_d
phase e "rollback rehearsal" phase_e
teardown
report
