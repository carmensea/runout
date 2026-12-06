#!/bin/bash
# Gate A preparation on Voyager (docs/voyager-migration.md §2.1 to §2.4 and §2.6), in one resumable run by boss.
# Railway is only read: no variable, deployment or service changes. Builds production's folders, the
# release images, its configuration and secrets (copied from Railway straight into 0600 files, never shown),
# starts only its empty database, and maps Tailscale Serve's 443 to the app (which isn't started).
#
#   prepare.sh <full release SHA>
#
# It asks once for the production Railway project's name (it lists your projects' names, nothing else).
# Re-running skips what is in place and never overwrites a secret file. Ends with a summary of names,
# counts and switches only.
set -euo pipefail
[ -z "${RUNOUT_TARGET:-}" ] || { echo "$(basename "$0") takes no target profile: unset RUNOUT_TARGET" >&2; exit 2; }
[ "$(id -un)" != agent ] || { echo "prepare.sh is run by boss, not by the development agent" >&2; exit 2; }
HERE=$(cd "$(dirname "$0")" && pwd)
# shellcheck source=deploy/voyager/lib.sh
. "$HERE/lib.sh"

SHA=${1:?usage: prepare.sh <full release SHA>}
[[ "$SHA" =~ ^[0-9a-f]{40}$ ]] || { echo "give the full 40-character SHA" >&2; exit 2; }
SRC=$PROD/src
LINK=$PROD/railway-link
CONF=$PROD/cutover.conf
instance_paths /srv/services "$PROD" || exit 2
instance_paths "$PROD" "$SRC" "$LINK" "$CONF" "$PROD"/{instance.env,runout.env,compose.yaml,archive_fingerprint.sql,run-backup.sh,postgres,secrets,migration} \
  "$PROD/secrets"/{db_password,spotify.env.pending} "$PROD/migration/inventory.txt" || exit 2

trap 'print_summary; [ "${STOP_REASON:-}" = "" ] || echo "STOPPED: $STOP_REASON. Fix it and run again: what is in place is kept."' EXIT
require docker git railway python3 openssl tailscale curl sha256sum
sudo -v || fail "sudo is needed once, for Tailscale Serve"

# --- §2.2 folders, network, release, images ---
(umask 077 && mkdir -p "$PROD/secrets" "$PROD/migration" "$LINK")
check_private "$PROD"
check_private "$PROD/secrets"
if ! local_docker network inspect runout-net > /dev/null 2>&1; then
  local_docker network create --internal runout-net > /dev/null || fail "could not create runout-net"
fi
[ "$(local_docker network inspect --format '{{.Internal}}' runout-net)" = true ] || fail "runout-net exists but is not internal"
pass "folders (boss-only) and the internal network runout-net"

[ -d "$SRC/.git" ] || git clone -q "$REPO_URL" "$SRC" || fail "git clone failed"
git -C "$SRC" fetch -q origin && git -C "$SRC" checkout -q --detach "$SHA" || fail "could not check out $SHA"
[ "$(git -C "$SRC" rev-parse HEAD)" = "$SHA" ] && [ -z "$(git -C "$SRC" status --porcelain)" ] ||
  fail "$SRC is not a clean checkout of $SHA"
local_docker image inspect "runout:$SHA" > /dev/null 2>&1 ||
  git -c tar.umask=0022 -C "$SRC" archive "$SHA" | local_docker build -q -t "runout:$SHA" - > /dev/null || fail "could not build runout:$SHA"
local_docker image inspect "runout-backup:$SHA" > /dev/null 2>&1 ||
  git -c tar.umask=0022 -C "$SRC" archive "$SHA:deploy/backup" | local_docker build -q -t "runout-backup:$SHA" - > /dev/null ||
  fail "could not build runout-backup:$SHA"
local_docker pull -q postgres:18 > /dev/null || fail "could not pull postgres:18"
install -m 600 "$SRC/deploy/voyager/compose.yaml" "$SRC/deploy/voyager/archive_fingerprint.sql" "$PROD/"
install -m 700 "$SRC/deploy/voyager/run-backup.sh" "$PROD/"
pass "release $SHA checked out in $SRC; images runout and runout-backup built; postgres:18 pulled; compose files copied"

# --- Railway: link this folder to production (read-only from here on) ---
pick_project() {
  local list
  list=$(railway_clean list --json) || fail "railway list failed (logged in as boss?)"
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
keep() { [ -f "$CONF" ] && sed -n "s/^$1=//p" "$CONF" | tail -n 1 || true; }
pid=$(keep RAILWAY_PROJECT_ID) env_id=""
if uuid "$pid"; then env_id=$(railway_local_link "$LINK" "$pid" "" 2> /dev/null) || env_id=""; fi
if ! uuid "$env_id"; then
  mapfile -t projects < <(pick_project)
  [ "${#projects[@]}" -gt 0 ] || fail "no Railway projects listed"
  echo "Your Railway projects:"; printf '  %s\n' "${projects[@]#* }"
  read -r -p "Type the name of Runout's production project exactly: " name
  pid=$(printf '%s\n' "${projects[@]}" | awk -v n="$name" '{ id=$1; $1=""; sub(/^ /, ""); if ($0 == n) print id }')
  [ "$(grep -c . <<< "$pid")" = 1 ] && uuid "$pid" || fail "no single project is named '$name'"
  (cd "$LINK" && railway_clean link --project "$pid" --environment production > /dev/null) || fail "railway link failed"
  env_id=$(railway_local_link "$LINK" "$pid" "") && uuid "$env_id" || fail "the link was not recorded"
fi
RAILWAY_LINK_DIR=$LINK RAILWAY_PROJECT_ID=$pid RAILWAY_ENVIRONMENT=$env_id
RAILWAY_PROJECT_NAME=$(cd "$LINK" && railway_clean status --project "$pid" --environment "$env_id" --json | json_project_name)
[ -n "$RAILWAY_PROJECT_NAME" ] || fail "could not read the linked project's name"
[[ "$RAILWAY_PROJECT_NAME" != runout-proof-* ]] || fail "that is a throwaway proof project, not production"
# lib.sh's own check: the direct link, the project's ID and name, and exactly the pinned environment.
status=$(railway_status) || fail "Railway status does not match the linked project and environment"
svc() { railway_service_id "$1" <<< "$status"; }
RAILWAY_APP_SERVICE=$(svc runout) RAILWAY_DB_SERVICE=$(svc Postgres) RAILWAY_BACKUP_SERVICE=$(svc backup)
for v in RAILWAY_APP_SERVICE RAILWAY_DB_SERVICE RAILWAY_BACKUP_SERVICE; do uuid "${!v}" || fail "no single Railway service for $v"; done
on() { railway_clean "$1" --project "$RAILWAY_PROJECT_ID" --environment "$RAILWAY_ENVIRONMENT" "${@:2}"; }
ssh_on() { local s=$1; shift; (cd "$LINK" && on ssh --service "$s" -- "$@") 2> /dev/null | tr -d '\r'; }
pass "Railway project '$RAILWAY_PROJECT_NAME' linked in $LINK (environment production); services runout, Postgres, backup found"

# --- §2.1 read-only inventory (counts, switches and names only) ---
vars=$( (cd "$LINK" && on variable list --service "$RAILWAY_APP_SERVICE" --json) ) || fail "could not read Railway's variables"
switches=$(python3 -c 'import json,sys; v=json.loads(sys.stdin.read()); print(" ".join(f"{k}={v.get(k, \"unset\")}" for k in ["SPOTIFY_INGESTION_ENABLED","LISTENBRAINZ_INGESTION_ENABLED","METADATA_ENRICHMENT_ENABLED","RUNOUT_PASSKEYS_ENABLED","LASTFM_HISTORY_STORAGE_ENABLED","NAVIDROME_INGESTION_ENABLED","CATALOGUE_DECISIONS_ENABLED"]))' <<< "$vars")
RAILWAY_DB_SYSTEM_ID=$(printf '%s\n' 'select system_identifier::text from pg_control_system()' | ssh_on "$RAILWAY_DB_SERVICE" psql -X -A -t -q -d "$RAILWAY_DATABASE" | tail -n 1)
[[ "$RAILWAY_DB_SYSTEM_ID" =~ ^[0-9]+$ ]] || fail "could not read Railway's PostgreSQL system identifier"
pgversion=$(printf '%s\n' 'show server_version' | ssh_on "$RAILWAY_DB_SERVICE" psql -X -A -t -q -d "$RAILWAY_DATABASE" | tail -n 1)
counts=$(printf '%s\n' 'puts({ users: User.count, with_lastfm: Identity.where(provider: "lastfm").distinct.count(:user_id), sources: ListeningSource.group(:provider, :state).count.transform_keys { _1.join("/") }, plays: Scrobble.group(:source).count }.to_json)' |
  ssh_on "$RAILWAY_APP_SERVICE" bin/rails runner - | grep '^{' | tail -n 1) || counts="(counts unavailable)"
owner=$(printf '%s\n' 'puts Identity.where(provider: "lastfm").where("lower(uid) = ?", ENV.fetch("LASTFM_ALLOWED_USERNAME").downcase).pick(:user_id)' |
  ssh_on "$RAILWAY_APP_SERVICE" bin/rails runner - | tail -n 1)
uuid "$owner" || [[ "$owner" =~ ^[0-9]+$ ]] || fail "could not find your Runout account (the allowed Last.fm username's)"
deployed=$(ssh_on "$RAILWAY_APP_SERVICE" printenv RAILWAY_GIT_COMMIT_SHA | tail -n 1) || deployed=unknown
cname=$(python3 -c 'import socket; print(socket.gethostbyname_ex("runout.idlewinny.com")[0])' 2> /dev/null || true)
[ "$cname" != runout.idlewinny.com ] || cname=""
(umask 077 && printf '%s\n' "railway_project=$RAILWAY_PROJECT_NAME" "postgres=$pgversion" "switches: $switches" \
  "counts: $counts" "deployed=$deployed" "runout_cname=$cname" > "$PROD/migration/inventory.txt")
pass "inventory: Railway PostgreSQL $pgversion; $counts; switches $switches; Railway runs ${deployed:0:7}"

# --- §2.3 configuration and secrets (never shown; existing files kept) ---
if [ ! -f "$PROD/instance.env" ]; then
  (umask 077 && printf '%s\n' RUNOUT_PROJECT=runout "RUNOUT_DIR=$PROD" "RUNOUT_TAG=$SHA" RUNOUT_PORT=3000 RUNOUT_ALIAS=runout \
    "TUNNEL_UID=$(id -u)" "TUNNEL_GID=$(id -g)" > "$PROD/instance.env")
fi
grep -qx "RUNOUT_TAG=$SHA" "$PROD/instance.env" || fail "$PROD/instance.env names another release: edit RUNOUT_TAG by hand"
[ -s "$PROD/secrets/db_password" ] || (umask 077 && openssl rand -hex 32 | tr -d '\n' > "$PROD/secrets/db_password")
origin=https://$(tailscale status --self --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')
[[ "$origin" =~ ^https://[a-z0-9.-]+\.ts\.net$ ]] || fail "could not read Voyager's Tailscale name"
if [ ! -f "$PROD/runout.env" ]; then
  (umask 077 && PW_FILE=$PROD/secrets/db_password ORIGIN=$origin python3 -c '
import json, os, sys
v = json.loads(sys.stdin.read())
need = ["SECRET_KEY_BASE", "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY", "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY",
        "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT", "LASTFM_API_KEY", "LASTFM_SHARED_SECRET", "LASTFM_ALLOWED_USERNAME"]
missing = [k for k in need if not v.get(k)]
if missing: sys.exit("Railway lacks " + ", ".join(missing))
pw = open(os.environ["PW_FILE"]).read().strip()
lines = [f"{k}={v[k]}" for k in need] + [
    f"DATABASE_URL=postgres://runout:{pw}@db:5432/runout", f"QUEUE_DATABASE_URL=postgres://runout:{pw}@db:5432/runout_queue",
    "APP_ORIGIN=" + os.environ["ORIGIN"]] + [f"{k}=false" for k in [
    "SPOTIFY_INGESTION_ENABLED", "LISTENBRAINZ_INGESTION_ENABLED", "NAVIDROME_INGESTION_ENABLED", "LASTFM_HISTORY_STORAGE_ENABLED",
    "METADATA_ENRICHMENT_ENABLED", "RUNOUT_PASSKEYS_ENABLED", "CATALOGUE_DECISIONS_ENABLED"]]
sys.stdout.write("\n".join(lines) + "\n")' <<< "$vars" > "$PROD/runout.env.tmp") && mv "$PROD/runout.env.tmp" "$PROD/runout.env" ||
    { rm -f "$PROD/runout.env.tmp"; fail "could not write runout.env"; }
fi
if [ ! -f "$PROD/secrets/spotify.env.pending" ] && [ ! -f "$PROD/spotify.env" ]; then
  (umask 077 && ORIGIN=$origin python3 -c '
import json, os, sys
v = json.loads(sys.stdin.read())
if not (v.get("SPOTIFY_CLIENT_ID") and v.get("SPOTIFY_CLIENT_SECRET")): sys.exit("Railway lacks the Spotify client credentials")
sys.stdout.write(f"SPOTIFY_CLIENT_ID={v[\"SPOTIFY_CLIENT_ID\"]}\nSPOTIFY_CLIENT_SECRET={v[\"SPOTIFY_CLIENT_SECRET\"]}\n"
                 f"SPOTIFY_REDIRECT_URI={os.environ[\"ORIGIN\"]}/api/auth/spotify/callback\nSPOTIFY_INGESTION_ENABLED=true\n")' <<< "$vars" \
    > "$PROD/secrets/spotify.env.pending.tmp") && mv "$PROD/secrets/spotify.env.pending.tmp" "$PROD/secrets/spotify.env.pending" ||
    { rm -f "$PROD/secrets/spotify.env.pending.tmp"; fail "could not write the pending Spotify credentials"; }
fi
unset vars
chmod 600 "$PROD/instance.env" "$PROD/runout.env" "$PROD/secrets"/*
grep -qx 'SPOTIFY_INGESTION_ENABLED=false' "$PROD/runout.env" && ! grep -q '^SPOTIFY_CLIENT' "$PROD/runout.env" ||
  fail "runout.env must have Spotify off and no Spotify credentials"
pass "configuration: instance.env, runout.env ($(cut -d= -f1 "$PROD/runout.env" | grep -c .) names, every switch off), Spotify credentials set aside until C7"

# --- §2.6 the empty database ---
rc up -d db > /dev/null 2>&1 || fail "could not start production's database"
wait_for 120 5 "production's database" db_ready || fail "production's database did not become ready"
VOYAGER_DB_SYSTEM_ID=$(db_value 'select system_identifier::text from pg_control_system()' | tr -d '\r')
[[ "$VOYAGER_DB_SYSTEM_ID" =~ ^[0-9]+$ ]] || fail "could not read Voyager's PostgreSQL system identifier"
[ "$(db_value 'select count(*) from pg_tables where schemaname = '"'"'public'"'"'')" = 0 ] ||
  log "  note: production's database already has tables (a previous run); nothing was changed in it"
pass "production's database up and empty (app not started)"

# --- cutover.conf: the pins (values the owner fills in later are kept) ---
merge=$(keep RAILWAY_MERGE_SERVICE) saas=$(keep SAAS_TARGET) fallback=$(keep SAAS_FALLBACK)
(umask 077 && printf '%s\n' "SHA=$SHA" "RAILWAY_PROJECT_ID=$RAILWAY_PROJECT_ID" "RAILWAY_PROJECT_NAME=$RAILWAY_PROJECT_NAME" \
  "RAILWAY_ENVIRONMENT=$RAILWAY_ENVIRONMENT" "RAILWAY_LINK_DIR=$LINK" "RAILWAY_APP_SERVICE=$RAILWAY_APP_SERVICE" \
  "RAILWAY_DB_SERVICE=$RAILWAY_DB_SERVICE" "RAILWAY_BACKUP_SERVICE=$RAILWAY_BACKUP_SERVICE" "RAILWAY_WORKER_SERVICE=" \
  "RAILWAY_MERGE_SERVICE=$merge" "RAILWAY_DATABASE=$RAILWAY_DATABASE" "RAILWAY_DB_SYSTEM_ID=$RAILWAY_DB_SYSTEM_ID" \
  "VOYAGER_DB_SYSTEM_ID=$VOYAGER_DB_SYSTEM_ID" "NAVIDROME_USER=$owner" PUBLIC=1 "PUBLIC_HOST=runout.idlewinny.com" \
  "SAAS_TARGET=$saas" "SAAS_FALLBACK=$fallback" "RAILWAY_CNAME_TARGET=$cname" > "$CONF.tmp") && mv "$CONF.tmp" "$CONF"
pass "cutover.conf pinned (Railway project, environment and services, both database identities, your account for Navidrome); still open: RAILWAY_MERGE_SERVICE (A2), SAAS_TARGET and SAAS_FALLBACK (Cloudflare)"

# --- §2.4 the owner's private HTTPS path ---
serve=$(sudo tailscale serve status --json) || fail "could not read Tailscale Serve"
current=$(python3 -c 'import json,sys; c=json.load(sys.stdin) or {}; h=[w.get("Handlers",{}).get("/",{}).get("Proxy","") for k,w in (c.get("Web") or {}).items() if k.endswith(":443")]; print(h[0] if h else "")' <<< "$serve")
case "$current" in
  "") sudo tailscale serve --bg --https=443 http://127.0.0.1:3000 > /dev/null || fail "could not map Tailscale Serve 443" ;;
  http://127.0.0.1:3000) ;;
  *) fail "Tailscale Serve's 443 already serves $current: free it or tell Claude" ;;
esac
pass "Tailscale Serve: $origin → 127.0.0.1:3000 (tailnet only; answers once the app starts at C6)"
STOP_REASON=""
