#!/bin/bash
# Gate A preparation on Voyager (docs/voyager-migration.md §2.1 to §2.4 and §2.6), in one resumable run by boss.
# Railway is only read: no variable, deployment, service or SSH-key changes. Builds production's folders,
# the release images, its configuration and secrets (copied from Railway straight into 0600 files, never
# shown; proof/prepare_env.py), starts only its empty database, and maps Tailscale Serve's 443 to the app
# (which isn't started).
#
#   prepare.sh <full release SHA>
#
# It asks once for the production Railway project's name (it lists your projects' names, nothing else).
# Re-running skips what is in place, checks it, and never replaces a secret file. Prints names, counts and
# switch values only.
set +x
set -euo pipefail
[ -z "${RUNOUT_TARGET:-}" ] || { echo "$(basename "$0") takes no target profile: unset RUNOUT_TARGET" >&2; exit 2; }
[ "$(id -un)" != agent ] || { echo "prepare.sh is run by boss, not by the development agent" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"
ENVTOOL=$HERE/proof/prepare_env.py

SHA=${1:?usage: prepare.sh <full release SHA>}
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "give the full 40-character SHA" >&2; exit 2; }
SRC=$PROD/src
LINK=$PROD/railway-link
CONF=$PROD/cutover.conf
KEY=$HOME/.ssh/id_ed25519
RAILWAY_CNAME_EXPECTED=h7iz1z3j.up.railway.app
instance_paths /srv/services "$PROD" || exit 2
instance_paths "$PROD" "$SRC" "$LINK" "$CONF" "$PROD"/{instance.env,runout.env,spotify.env,compose.yaml,archive_fingerprint.sql,run-backup.sh,postgres,secrets,migration} \
  "$PROD/secrets"/{db_password,spotify.env.pending} "$PROD/migration/inventory.txt" || exit 2

on_exit() {
  local status=$?
  trap - EXIT
  print_summary
  if [ "$status" -ne 0 ]; then
    echo "STOPPED: ${STOP_REASON:-a command failed (exit $status)}. Fix it and run again: what is in place is kept."
  fi
  exit "$status"
}
trap on_exit EXIT
require docker git railway python3 tailscale dig ssh-keygen flock
sudo -v || fail "sudo is needed once, for Tailscale Serve"

# --- §2.2 folders, network, release, images ---
(umask 077 && mkdir -p "$PROD/secrets" "$PROD/migration" "$LINK")
check_private "$PROD"
check_private "$PROD/secrets"
# The migration scripts' own lock: no cutover or rollback can run while this replaces shared files.
STATE=$STATE_FILE
instance_paths "$PROD" "$STATE" "$STATE.lock" || exit 2
lock_state
# Once cutover has started, the pins belong to it: preparation is over.
! grep -qs '^done_' "$STATE" || fail "cutover has started ($STATE has done steps): prepare.sh no longer runs"
if ! local_docker network inspect runout-net > /dev/null 2>&1; then
  local_docker network create --internal runout-net > /dev/null || fail "could not create runout-net"
fi
[ "$(local_docker network inspect --format '{{.Internal}}' runout-net)" = true ] || fail "runout-net exists but is not internal"
pass "folders (boss-only) and the internal network runout-net"

[ -d "$SRC/.git" ] || git clone -q "$REPO_URL" "$SRC" || fail "git clone failed"
git -C "$SRC" fetch -q origin && git -C "$SRC" checkout -q --detach "$SHA" || fail "could not check out $SHA"
[ "$(git -C "$SRC" rev-parse HEAD)" = "$SHA" ] && [ -z "$(git -C "$SRC" status --porcelain)" ] ||
  fail "$SRC is not a clean checkout of $SHA"
if ! local_docker image inspect "runout:$SHA" > /dev/null 2>&1; then
  git -c tar.umask=0022 -C "$SRC" archive "$SHA" | local_docker build -q -t "runout:$SHA" - > /dev/null || fail "could not build runout:$SHA"
fi
if ! local_docker image inspect "runout-backup:$SHA" > /dev/null 2>&1; then
  git -c tar.umask=0022 -C "$SRC" archive "$SHA:deploy/backup" | local_docker build -q -t "runout-backup:$SHA" - > /dev/null ||
    fail "could not build runout-backup:$SHA"
fi
local_docker pull -q postgres:18 > /dev/null || fail "could not pull postgres:18"
install -m 600 "$SRC/deploy/voyager/compose.yaml" "$SRC/deploy/voyager/archive_fingerprint.sql" "$PROD/"
install -m 700 "$SRC/deploy/voyager/run-backup.sh" "$PROD/"
pass "release ${SHA:0:12} checked out in $SRC; images runout and runout-backup built; postgres:18 pulled; compose files copied"

# --- Railway: production linked in its own folder; everything after this only reads ---
saved() { [ -f "$CONF" ] && sed -n "s/^$1='\{0,1\}\([^']*\)'\{0,1\}$/\1/p" "$CONF" | tail -n 1 || true; }
pick_project() {
  local list
  list=$(railway_clean list --json) || return 1
  python3 -c '
import json, re, sys
uuid = re.compile(r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")
found = {}
def walk(v):
    if isinstance(v, dict):
        if isinstance(v.get("id"), str) and uuid.match(v["id"]) and isinstance(v.get("name"), str) and ("environments" in v or "services" in v):
            found[v["id"]] = v["name"]
        for x in v.values(): walk(x)
    elif isinstance(v, list):
        for x in v: walk(x)
walk(json.loads(sys.stdin.read()))
for i, n in sorted(found.items(), key=lambda kv: kv[1]): print(i, n)' <<< "$list"
}
pid=$(saved RAILWAY_PROJECT_ID) env_id=$(saved RAILWAY_ENVIRONMENT)
if uuid "$pid" && uuid "$env_id"; then
  # A rerun: the folder's link must still be exactly the saved project and environment.
  railway_local_link "$LINK" "$pid" "$env_id" > /dev/null || fail "$LINK is no longer linked to the saved project and environment"
else
  mapfile -t projects < <(pick_project) || fail "railway list failed (is boss logged in?)"
  [ "${#projects[@]}" -gt 0 ] || fail "no Railway projects listed"
  echo "Your Railway projects:"; printf '  %s\n' "${projects[@]#* }"
  read -r -p "Type the name of Runout's production project exactly: " name
  [[ "$name" != runout-proof-* ]] || fail "that is a throwaway proof project, not production"
  pid=$(printf '%s\n' "${projects[@]}" | awk -v n="$name" '{ id=$1; $1=""; sub(/^ /, ""); if ($0 == n) print id }')
  [ "$(grep -c . <<< "$pid")" = 1 ] && uuid "$pid" || fail "no single project is named '$name'"
  (cd "$LINK" && railway_clean link --project "$pid" --environment production > /dev/null) || fail "railway link failed"
  env_id=$(railway_local_link "$LINK" "$pid" "") && uuid "$env_id" || fail "the link was not recorded"
fi
RAILWAY_LINK_DIR=$LINK RAILWAY_PROJECT_ID=$pid RAILWAY_ENVIRONMENT=$env_id
raw=$(cd "$LINK" && railway_clean status --project "$pid" --environment "$env_id" --json) || fail "railway status failed"
RAILWAY_PROJECT_NAME=$(json_project_name <<< "$raw")
[ -n "$RAILWAY_PROJECT_NAME" ] && [[ "$RAILWAY_PROJECT_NAME" != runout-proof-* ]] || fail "the linked project is not production"
# lib.sh's check: the direct link, the project's ID and name, and exactly the pinned environment; then its name.
status=$(railway_status) || fail "Railway status does not match the linked project and environment"
python3 -c 'import json,sys; p=json.load(sys.stdin); e=p.get("project",p)["environments"]["edges"]; sys.exit(0 if [x["node"]["name"] for x in e]==["production"] else 1)' <<< "$status" ||
  fail "the linked environment is not named production"
svc() { railway_service_id "$1" <<< "$status"; }
RAILWAY_APP_SERVICE=$(svc runout) RAILWAY_DB_SERVICE=$(svc Postgres) RAILWAY_BACKUP_SERVICE=$(svc backup)
for v in RAILWAY_APP_SERVICE RAILWAY_DB_SERVICE RAILWAY_BACKUP_SERVICE; do uuid "${!v}" || fail "no single Railway service for $v"; done

# railway ssh may offer to register a key: it must already be registered, and is named explicitly.
[ -f "$KEY" ] && [ -f "$KEY.pub" ] || fail "no SSH key at $KEY"
fingerprint=$(ssh-keygen -lf "$KEY.pub" | awk '{print $2}')
(cd "$LINK" && railway_clean ssh keys list 2> /dev/null) | grep -qF "$fingerprint" ||
  fail "$KEY.pub is not registered with Railway: register it yourself (railway ssh keys add), then run again"
ssh_on() {
  local s=$1; shift
  (cd "$LINK" && railway_clean ssh --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" --service "$s" -i "$KEY" -- "$@") 2> /dev/null | tr -d '\r'
}
pass "Railway project '$RAILWAY_PROJECT_NAME' linked in $LINK (environment production); services runout, Postgres, backup; SSH key registered"

# --- §2.1 read-only inventory (counts and switch values only) ---
vars=$(cd "$LINK" && railway_clean variable list --service "$RAILWAY_APP_SERVICE" --project "$RAILWAY_PROJECT_ID" \
  --environment "$RAILWAY_ENVIRONMENT" --json) || fail "could not read Railway's variables"
switches=$(python3 "$ENVTOOL" switches <<< "$vars") || fail "could not read Railway's switches"
RAILWAY_DB_SYSTEM_ID=$(printf '%s\n' 'select system_identifier::text from pg_control_system()' |
  ssh_on "$RAILWAY_DB_SERVICE" psql -X -A -t -q -d "$RAILWAY_DATABASE" | tail -n 1) || true
[[ "$RAILWAY_DB_SYSTEM_ID" =~ ^[0-9]+$ ]] || fail "could not read Railway's PostgreSQL system identifier"
pgversion=$(printf '%s\n' 'show server_version' | ssh_on "$RAILWAY_DB_SERVICE" psql -X -A -t -q -d "$RAILWAY_DATABASE" | tail -n 1) || pgversion=unknown
counts=$(printf '%s\n' 'puts({ users: User.count, with_lastfm: Identity.where(provider: "lastfm").distinct.count(:user_id), sources: ListeningSource.group(:provider, :state).count.transform_keys { _1.join("/") }, plays: Scrobble.group(:source).count }.to_json)' |
  ssh_on "$RAILWAY_APP_SERVICE" bin/rails runner - | grep '^{' | tail -n 1) || counts="(counts unavailable)"
owner=$(printf '%s\n' 'puts Identity.where(provider: "lastfm").where("lower(uid) = ?", ENV.fetch("LASTFM_ALLOWED_USERNAME").downcase).pick(:user_id)' |
  ssh_on "$RAILWAY_APP_SERVICE" bin/rails runner - | tail -n 1) || owner=""
uuid "$owner" || [[ "$owner" =~ ^[0-9]+$ ]] || fail "could not find your Runout account (the allowed Last.fm username's)"
deployed=$(ssh_on "$RAILWAY_APP_SERVICE" printenv RAILWAY_GIT_COMMIT_SHA | tail -n 1) || deployed=unknown
cname=$(dig +short CNAME runout.idlewinny.com | tail -n 1) || cname=""
cname=${cname%.}
# The rollback pin is the record as it is today, while Railway serves the domain: pinned once, never replaced.
pinned=$(saved RAILWAY_CNAME_TARGET)
if [ -n "$pinned" ]; then
  [ -z "$cname" ] || [ "$cname" = "$pinned" ] ||
    fail "runout.idlewinny.com's CNAME is now $cname, not the pinned $pinned: tell Claude before going on"
  cname=$pinned
else
  # The owner-confirmed target (docs/idlewinny-dns.md); the live record must agree before it is pinned.
  [ "$cname" = "$RAILWAY_CNAME_EXPECTED" ] ||
    fail "runout.idlewinny.com's CNAME is '${cname:-none}', not the documented $RAILWAY_CNAME_EXPECTED: tell Claude"
fi
(umask 077 && printf '%s\n' "railway_project=$RAILWAY_PROJECT_NAME" "postgres=$pgversion" "switches: $switches" \
  "counts: $counts" "deployed=$deployed" "runout_cname=$cname" > "$PROD/migration/inventory.txt")
pass "inventory: Railway PostgreSQL $pgversion; $counts; switches $switches; Railway runs ${deployed:0:7}"

# --- §2.3 configuration and secrets (prepare_env.py: never shown, never replaced, checked on every run) ---
if [ ! -f "$PROD/instance.env" ]; then
  (umask 077 && printf '%s\n' RUNOUT_PROJECT=runout "RUNOUT_DIR=$PROD" "RUNOUT_TAG=$SHA" RUNOUT_PORT=3000 RUNOUT_ALIAS=runout \
    "TUNNEL_UID=$(id -u)" "TUNNEL_GID=$(id -g)" > "$PROD/instance.env")
fi
grep -qx "RUNOUT_TAG=$SHA" "$PROD/instance.env" && grep -qx RUNOUT_PROJECT=runout "$PROD/instance.env" ||
  fail "$PROD/instance.env names another release or project: check it by hand"
[ -e "$PROD/secrets/db_password" ] || python3 "$ENVTOOL" password "$PROD/secrets/db_password" || fail "could not create the database password"
python3 "$ENVTOOL" check-password "$PROD/secrets/db_password" || fail "the database password file is not usable"
origin=https://$(tailscale status --self --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
[[ "$origin" =~ ^https://[a-z0-9.-]+\.ts\.net$ ]] || fail "could not read Voyager's Tailscale name"
[ -e "$PROD/runout.env" ] || python3 "$ENVTOOL" runout-env "$PROD/runout.env" "$PROD/secrets/db_password" "$origin" <<< "$vars" ||
  fail "could not write runout.env (names above)"
python3 "$ENVTOOL" check-runout-env "$PROD/runout.env" "$PROD/secrets/db_password" "$origin" || fail "runout.env is not what the cutover expects (names above)"
[ ! -e "$PROD/spotify.env" ] && [ ! -L "$PROD/spotify.env" ] || fail "$PROD/spotify.env exists: Spotify's credentials must wait for C7"
[ -e "$PROD/secrets/spotify.env.pending" ] || python3 "$ENVTOOL" spotify-env "$PROD/secrets/spotify.env.pending" "$origin" <<< "$vars" ||
  fail "could not write the pending Spotify credentials (names above)"
python3 "$ENVTOOL" check-spotify-env "$PROD/secrets/spotify.env.pending" "$origin" || fail "the pending Spotify credentials are incomplete"
unset vars
pass "configuration: instance.env, runout.env (every switch off, no Spotify credentials), the pending Spotify credentials for C7"

# --- §2.6 the empty database ---
rc up -d db > /dev/null 2>&1 || fail "could not start production's database"
wait_for 120 5 "production's database" db_ready || fail "production's database did not become ready"
VOYAGER_DB_SYSTEM_ID=$(db_value 'select system_identifier::text from pg_control_system()' | tr -d '\r') || true
[[ "$VOYAGER_DB_SYSTEM_ID" =~ ^[0-9]+$ ]] || fail "could not read Voyager's PostgreSQL system identifier"
tables=$(db_value "select count(*) from pg_tables where schemaname = 'public'" | tr -d '\r') || tables=unknown
pass "production's database up ($tables tables; the app is not started)"

# --- cutover.conf: the pins; values set later by hand or by A2 are kept ---
python3 "$ENVTOOL" conf "$CONF" "SHA=$SHA" "RAILWAY_PROJECT_ID=$RAILWAY_PROJECT_ID" "RAILWAY_PROJECT_NAME=$RAILWAY_PROJECT_NAME" \
  "RAILWAY_ENVIRONMENT=$RAILWAY_ENVIRONMENT" "RAILWAY_LINK_DIR=$LINK" "RAILWAY_APP_SERVICE=$RAILWAY_APP_SERVICE" \
  "RAILWAY_DB_SERVICE=$RAILWAY_DB_SERVICE" "RAILWAY_BACKUP_SERVICE=$RAILWAY_BACKUP_SERVICE" \
  "RAILWAY_WORKER_SERVICE=$(saved RAILWAY_WORKER_SERVICE)" "RAILWAY_MERGE_SERVICE=$(saved RAILWAY_MERGE_SERVICE)" \
  "RAILWAY_DATABASE=$RAILWAY_DATABASE" "RAILWAY_DB_SYSTEM_ID=$RAILWAY_DB_SYSTEM_ID" "VOYAGER_DB_SYSTEM_ID=$VOYAGER_DB_SYSTEM_ID" \
  "NAVIDROME_USER=$owner" "PUBLIC=$(saved PUBLIC | grep -x '[01]' || echo 1)" "PUBLIC_HOST=runout.idlewinny.com" \
  "SAAS_TARGET=$(saved SAAS_TARGET)" "SAAS_FALLBACK=$(saved SAAS_FALLBACK)" "RAILWAY_CNAME_TARGET=$cname" ||
  fail "could not write cutover.conf"
pass "cutover.conf pinned (project, environment, services, both database identities, your account for Navidrome); open: RAILWAY_MERGE_SERVICE (A2), SAAS_TARGET and SAAS_FALLBACK (Cloudflare)"

# --- §2.4 the owner's private HTTPS path: 443 exactly this proxy, and Funnel off ---
serve_state() {
  sudo tailscale serve status --json | HOSTPORT="${origin#https://}:443" python3 -c '
import json, os, sys
c = json.load(sys.stdin) or {}
configs = [c] + list((c.get("Foreground") or {}).values())
if any(any((x.get("AllowFunnel") or {}).values()) for x in configs): print("funnel"); sys.exit()
if c.get("Foreground"): print("other"); sys.exit()
tcp = (c.get("TCP") or {}).get("443")
web = {k: w for k, w in (c.get("Web") or {}).items() if k.endswith(":443")}
if not tcp and not web: print("free"); sys.exit()
ok = tcp == {"HTTPS": True} and web == {os.environ["HOSTPORT"]: {"Handlers": {"/": {"Proxy": "http://127.0.0.1:3000"}}}}
print("ours" if ok else "other")'
}
case "$(serve_state)" in
  free) sudo tailscale serve --bg --https=443 http://127.0.0.1:3000 > /dev/null || fail "could not map Tailscale Serve 443" ;;
  ours) ;;
  funnel) fail "Tailscale Funnel is on: turn it off (tailscale funnel reset), then run again" ;;
  *) fail "Tailscale Serve's 443 already serves something else: free it or tell Claude" ;;
esac
[ "$(serve_state)" = ours ] || fail "Tailscale Serve's 443 is not exactly the app's proxy after setting it"
pass "Tailscale Serve: $origin → 127.0.0.1:3000 (tailnet only, Funnel off; answers once the app starts at C6)"
