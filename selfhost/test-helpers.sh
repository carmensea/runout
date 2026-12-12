#!/bin/sh
set -eu
umask 077

selfhost=$(CDPATH= cd -P "$(dirname "$0")" && pwd -P)
test_shell=${INSTALL_TEST_SHELL:-sh}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/runout-helpers.XXXXXXXX")
trap 'rm -rf "$scratch"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    cat "$scratch/output" "$DOCKER_LOG" >&2
    exit 1
}

mkdir "$scratch/bin"
ln -s "$(command -v "$test_shell")" "$scratch/bin/sh"
export PATH="$scratch/bin:$PATH"
export DOCKER_LOG="$scratch/docker.log" CURL_LOG="$scratch/curl.log"
export SOURCE_ARCHIVE="$scratch/source.tar.gz"
unset RUNOUT_PORT RUNOUT_IMAGE RUNOUT_PROJECT COMPOSE_PROJECT_NAME RUNOUT_ASSUME_TTY
cat > "$scratch/bin/docker" <<'DOCKER'
#!/bin/sh
set -eu
case "$*" in
    'compose version --short') printf '%s\n' 2.40.0; exit ;;
    'compose up --help') printf '%s\n' --wait-timeout; exit ;;
    info) exit ;;
esac
case "$1" in
    image)
        printf '%s\n' "$*" >> "$DOCKER_LOG"
        [ "$*" = 'image inspect --format {{.Id}} -- registry.invalid/runout@sha256:abc' ] || exit 89
        printf '%s\n' "${DIGEST_ID:-sha256:abc}"
        exit ;;
    inspect|tag)
        printf '%s\n' "$*" >> "$DOCKER_LOG"
        case "$*" in
            'inspect --format {{.Image}} app-id') printf '%s\n' sha256:abc ;;
            'inspect --format {{.State.Health.Status}} app-id') printf '%s\n' "${APP_HEALTH:-healthy}" ;;
            'tag -- sha256:abc runout-fixture-app:previous'|'tag -- runout-fixture-app:previous '*) ;;
            *) exit 90 ;;
        esac
        exit
        ;;
esac
[ "$#" -ge 7 ] && [ "$1" = compose ] && [ "$2" = -f ] &&
    [ "$3" = "$RUNOUT_INSTALL_DIR/source/selfhost/compose.yaml" ] && [ -f "$3" ] &&
    [ "$4" = --env-file ] && [ "$5" = "$RUNOUT_INSTALL_DIR/.env.settings" ] &&
    [ "$6" = --env-file ] && [ "$7" = "$RUNOUT_INSTALL_DIR/.env.secrets" ] &&
    [ -f "$7" ] && [ "$(pwd -P)" = "$RUNOUT_INSTALL_DIR" ] || exit 91
[ -z "${RUNOUT_IMAGE+x}${RUNOUT_PORT+x}${RUNOUT_PROJECT+x}${COMPOSE_PROJECT_NAME+x}" ] || exit 92
settings=$5
shift 7
printf '%s\n' "$*" >> "$DOCKER_LOG"
case "$*" in
    'config --environment')
        sed -n '/^RUNOUT_PORT=/p; /^RUNOUT_IMAGE=/p; /^RUNOUT_PROJECT=/p' "$settings"
        printf '%s\n' 'SECRET_KEY_BASE=fixture-private-key'
        ;;
    'port app 3000')
        [ "${PORT_STATUS:-0}" -eq 0 ] || exit 1
        printf '%s\n' '127.0.0.1:4242'
        ;;
    ps) printf '%s\n' 'NAME  SERVICE  STATUS' ;;
    'ps --status running --quiet app')
        if [ "${APP_RUNNING:-yes}" = yes ]; then printf '%s\n' app-id; fi
        ;;
    'ps --status running --quiet db')
        if [ "${DB_RUNNING:-yes}" = yes ]; then printf '%s\n' db-id; fi
        ;;
    'exec -T db pg_dump -U runout -Fc runout')
        if [ "${DUMP_STATUS:-0}" != 0 ]; then
            printf '%s\n' fixture-private-key >&2
            exit 1
        fi
        printf '%s\n' 'fixture database dump'
        ;;
    'exec -T db pg_restore --list')
        [ "$(cat)" = 'fixture database dump' ] || exit 93
        case "${VERIFY_STATUS:-valid}" in
            valid) printf '%s\n' 'fixture dump contents' ;;
            empty) ;;
            failure) printf '%s\n' fixture-private-key >&2; exit 1 ;;
        esac
        ;;
    'exec -T db pg_restore -U runout -d runout --no-owner')
        [ "$(cat)" = 'fixture database dump' ] || exit 94
        ;;
    'exec -T db psql -U runout -d postgres -c '*|'stop app'|down|'pull db') ;;
    'build app') [ "$(cat source/revision)" = updated ] ;;
    'pull app')
        sed -n 's/^RUNOUT_IMAGE=/pull reference: /p' "$settings" >> "$DOCKER_LOG"
        ;;
    'up -d --no-build --pull never --wait --wait-timeout 240') exit "${UP_STATUS:-0}" ;;
    'logs --tail 4 app with space')
        [ "$#" -eq 4 ] && [ "$4" = 'app with space' ] || exit 95
        ;;
    *) exit 96 ;;
esac
DOCKER
cat > "$scratch/bin/curl" <<'CURL'
#!/bin/sh
set -eu
[ "$1" = --disable ] || exit 97
while [ "$#" -gt 0 ]; do
    case "$1" in
        --output) destination=$2; shift ;;
        https://codeload.github.com/carmensea/runout/tar.gz/*)
            printf '%s\n' "$1" >> "$CURL_LOG"
            cp "$SOURCE_ARCHIVE" "$destination"
            exit ;;
    esac
    shift
done
exit 98
CURL
cat > "$scratch/bin/date" <<'DATE'
#!/bin/sh
set -eu
[ "$*" = '-u +%Y%m%dT%H%M%SZ' ] || exit 99
printf '%s\n' "${FIXED_TIME:-20261212T000000Z}"
DATE
chmod 700 "$scratch/bin/docker" "$scratch/bin/curl" "$scratch/bin/date"

mkdir -p "$scratch/archive/selfhost"
touch "$scratch/archive/Dockerfile"
cp "$selfhost/configure.sh" "$selfhost/compose.yaml" "$selfhost/runout-helper.sh" "$scratch/archive/selfhost/"
printf '%s\n' original > "$scratch/archive/revision"
tar -czf "$SOURCE_ARCHIVE" -C "$scratch" archive
cp "$selfhost/install.sh" "$scratch/install.sh"

cat > "$scratch/v1" <<'V1'
#!/bin/sh
set -eu
RUNOUT_INSTALL_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd -P)
export RUNOUT_INSTALL_DIR
# Use the project, port and image saved for this installation.
unset COMPOSE_PROJECT_NAME RUNOUT_PROJECT RUNOUT_PORT RUNOUT_IMAGE
cd "$RUNOUT_INSTALL_DIR"
exec docker compose -f "$RUNOUT_INSTALL_DIR/source/selfhost/compose.yaml" \
    --env-file "$RUNOUT_INSTALL_DIR/.env.settings" --env-file "$RUNOUT_INSTALL_DIR/.env.secrets" "$@"
V1
chmod 700 "$scratch/v1"

reset_logs() {
    : > "$DOCKER_LOG"
    : > "$CURL_LOG"
}

install_runout() {
    reset_logs
    "$test_shell" "$scratch/install.sh" --dir "$install" --no-start > "$scratch/output" 2>&1 ||
        fail 'could not install test fixture'
}

seed_settings() {
    printf 'RUNOUT_PROJECT=runout-fixture\nRUNOUT_PORT=4123\nRUNOUT_IMAGE=%s\n# keep this edit\n' "$1" > "$install/.env.settings"
    printf '%s\n' 'SECRET_KEY_BASE=fixture-private-key' > "$install/.env.secrets"
}

run() {
    reset_logs
    result=0
    (cd "$scratch" && "$test_shell" "$install/runout" "$@") > "$scratch/output" 2>&1 || result=$?
    if grep -Fq 'fixture-private-key' "$scratch/output"; then fail 'printed a secret'; fi
    return "$result"
}

require_output() {
    grep -Fq -- "$1" "$scratch/output" || fail "missing output: $1"
}

require_log() {
    grep -Fqx -- "$1" "$DOCKER_LOG" || fail "missing Docker command: $1"
}

reject_log() {
    if grep -Eq -- "$1" "$DOCKER_LOG"; then fail "unexpected Docker command matching $1"; fi
}

expect_failure() {
    message=$1
    shift
    if run "$@"; then fail "unexpected success: $*"; fi
    [ "$result" -eq 1 ] || fail "expected exit 1: $*"
    require_output "$message"
}

require_order() (
    after=0
    for command in "$@"; do
        after=$(awk -v command="$command" -v after="$after" 'NR > after && $0 == command { print NR; exit }' "$DOCKER_LOG")
        [ -n "$after" ] || fail "missing or out-of-order Docker command: $command"
    done
)

source_install="$scratch/source install"
install=$source_install
install_runout
seed_settings ''
[ "$(sed -n '2p' "$install/runout")" = '# runout-wrapper v2' ] || fail 'missing v2 marker'
cp "$scratch/v1" "$install/runout"
rm "$install/source/selfhost/runout-helper.sh"
install_runout
[ "$(sed -n '2p' "$install/runout")" = '# runout-wrapper v2' ] || fail 'v1 was not replaced'
[ -f "$install/source/selfhost/runout-helper.sh" ] || fail 'v1 source did not receive the helper'
cp "$scratch/v1" "$install/runout"
printf '%s\n' '# Owner edit' >> "$install/runout"
cp "$install/runout" "$scratch/edited"
install_runout
require_output 'move your edited runout wrapper aside'
cmp -s "$install/runout" "$scratch/edited" || fail 'an edited wrapper was overwritten'
cp "$scratch/v1" "$install/runout"
install_runout

RUNOUT_IMAGE=ignored RUNOUT_PORT=ignored RUNOUT_PROJECT=ignored COMPOSE_PROJECT_NAME=ignored \
    run logs --tail 4 'app with space' || fail 'Compose pass-through changed the arguments'
require_log 'logs --tail 4 app with space'
expect_failure 'There is no upgrade to roll back.' rollback </dev/null
expect_failure 'Upgrade needs a terminal or --yes.' upgrade </dev/null
[ ! -s "$DOCKER_LOG" ] || fail 'non-interactive upgrade reached Docker'
expect_failure 'Uninstall needs a terminal or --yes.' uninstall </dev/null
DB_RUNNING=no expect_failure 'Start Runout first: ./runout up -d' backup
reject_log 'pg_dump'
expect_failure 'Choose a non-negative integer' backup --keep -1

mkdir -p "$install/backups/20261201T000000Z" "$install/backups/20261202T000000Z"
touch "$install/backups/20261201T000000Z/PINNED"
printf '%s\n' old-ref '20261201T120000Z' > "$install/.runout-version"
FIXED_TIME=20261210T000000Z run backup --keep 01 || fail 'backup failed'
backup="$install/backups/20261210T000000Z"
[ "$(cat "$backup/runout.dump")" = 'fixture database dump' ] || fail 'dump was not saved'
grep -Fxq 'Timestamp: 20261210T000000Z' "$backup/MANIFEST" || fail 'missing manifest timestamp'
grep -Fxq old-ref "$backup/MANIFEST" || fail 'missing manifest version'
grep -Fxq 'App image ID: sha256:abc' "$backup/MANIFEST" || fail 'missing manifest image'
grep -Fxq 'Dump size (bytes): 22' "$backup/MANIFEST" || fail 'missing manifest dump size'
[ -n "$(find "$backup" -type d -perm 0700)" ] || fail 'backup directory permissions'
for file in settings secrets; do
    cmp -s "$backup/env.$file" "$install/.env.$file" || fail "backup lost env.$file"
    [ -n "$(find "$backup/env.$file" -type f -perm 0600)" ] || fail "env.$file permissions"
done
[ -d "$install/backups/20261201T000000Z" ] && [ ! -e "$install/backups/20261202T000000Z" ] ||
    fail 'backup retention did not preserve only the newest backup and pinned backup'
require_output "$backup"
require_output 'This folder contains your keys. Keep it private; it is useless without them and sensitive with them.'
for verify_status in failure empty; do
    FIXED_TIME=20261211T000000Z VERIFY_STATUS=$verify_status expect_failure 'Could not verify' backup
    [ ! -e "$install/backups/20261211T000000Z" ] || fail 'failed verification left a partial backup'
done

mkdir "$install/.helper-lock"
run status || fail 'healthy status failed while lock held'
require_output 'Runout version: old-ref'
require_output 'NAME  SERVICE  STATUS'
require_output 'http://localhost:4242'
require_output '20261210T000000Z (2 days old)'
require_output 'Rollback available: no'
expect_failure 'Another Runout command' backup
rmdir "$install/.helper-lock"
APP_HEALTH=unhealthy expect_failure 'NAME  SERVICE  STATUS' status
APP_RUNNING=no PORT_STATUS=1 expect_failure 'http://localhost:4123' status

image_install="$scratch/image install"
install=$image_install
install_runout
seed_settings 'registry.invalid/runout:old'

# A source upgrade to an older release carries forward the installed helper.
rm "$scratch/archive/selfhost/runout-helper.sh"
printf '%s\n' updated > "$scratch/archive/revision"
tar -czf "$SOURCE_ARCHIVE" -C "$scratch" archive

install=$source_install
expect_failure 'Choose a GitHub branch' upgrade --ref ../bad --yes
expect_failure 'Choose a GitHub branch' upgrade --ref 'bad?ref' --yes
expect_failure 'Set --image' upgrade --image 'bad image' --yes
expect_failure 'Use --ref for a source install' upgrade --image registry.invalid/runout:new --yes
DUMP_STATUS=1 expect_failure 'Could not back up' upgrade --yes
reject_log '^(tag|build|pull|up) '
[ ! -s "$CURL_LOG" ] && [ ! -e "$install/previous" ] && [ ! -e "$install/source.previous" ] ||
    fail 'a failed backup changed the installation'
VERIFY_STATUS=empty expect_failure 'Could not verify' upgrade --yes
reject_log '^(tag|build|pull|up) '
[ "$(cat "$install/source/revision")" = original ] || fail 'a failed backup changed source'
RUNOUT_ASSUME_TTY=1 run upgrade <<EOF_ANSWER || fail 'default upgrade answer failed'

EOF_ANSWER
reject_log 'pg_dump'

FIXED_TIME=20261212T000001Z UP_STATUS=1 expect_failure 'Migrations may have run' upgrade --ref release/test --yes
require_output './runout rollback'
require_output './runout logs app'
grep -Fxq 'https://codeload.github.com/carmensea/runout/tar.gz/release/test' "$CURL_LOG" || fail 'wrong source ref'
start='up -d --no-build --pull never --wait --wait-timeout 240'
require_order 'exec -T db pg_dump -U runout -Fc runout' 'exec -T db pg_restore --list' \
    'tag -- sha256:abc runout-fixture-app:previous' 'build app' 'pull db' "$start"
reject_log '^(stop|.*psql) '
pinned="$install/backups/20261212T000001Z"
[ -f "$pinned/PINNED" ] && [ "$(cat "$install/previous/backup")" = 20261212T000001Z ] &&
    [ "$(cat "$install/previous/image")" = sha256:abc ] || fail 'missing rollback point'
cmp -s "$install/previous/version" "$install/.runout-version" || fail 'recorded wrong old version'
[ "$(cat "$install/source/revision")" = updated ] &&
    [ "$(cat "$install/source.previous/revision")" = original ] &&
    [ -f "$install/source/selfhost/runout-helper.sh" ] || fail 'source swap failed'
FIXED_TIME=20261212T000002Z run status || fail 'status after failed upgrade'
require_output 'Rollback available: yes'
expect_failure 'Rollback needs a terminal' rollback </dev/null
RUNOUT_ASSUME_TTY=1 run rollback <<EOF_ANSWER || fail 'default rollback answer failed'

EOF_ANSWER
require_output 'Restore backup 20261212T000001Z and version old-ref'
require_output 'Database changes made since that backup will be lost.'
[ ! -s "$DOCKER_LOG" ] || fail 'rollback reached Docker without consent'

printf '%s\n' 'SECRET_KEY_BASE=fixture-replacement-key' > "$install/.env.secrets"
drop_runout='exec -T db psql -U runout -d postgres -c DROP DATABASE IF EXISTS runout WITH (FORCE)'
drop_queue='exec -T db psql -U runout -d postgres -c DROP DATABASE IF EXISTS runout_queue WITH (FORCE)'
RUNOUT_ASSUME_TTY=1 FIXED_TIME=20261212T000003Z UP_STATUS=1 \
    expect_failure 'did not become healthy after rollback' rollback <<EOF_ANSWER
y
EOF_ANSWER
require_output 'Restoring the backup keys'
require_order 'exec -T db pg_dump -U runout -Fc runout' 'exec -T db pg_restore --list' 'stop app' \
    'tag -- runout-fixture-app:previous runout-fixture-app:local' "$drop_runout" \
    'exec -T db psql -U runout -d postgres -c CREATE DATABASE runout' "$drop_queue" \
    'exec -T db psql -U runout -d postgres -c CREATE DATABASE runout_queue' \
    'exec -T db pg_restore -U runout -d runout --no-owner' "$start"
safety="$install/backups/20261212T000003Z-before-rollback"
[ -s "$safety/runout.dump" ] || fail 'missing safety backup'
[ -f "$pinned/PINNED" ] && [ -d "$install/previous" ] || fail 'failed rollback lost its recovery point'
cmp -s "$safety/env.secrets" "$install/env.secrets.rolled-back" || fail 'current keys were not saved'
cmp -s "$pinned/env.secrets" "$install/.env.secrets" || fail 'backup keys were not restored'
[ -n "$(find "$install/env.secrets.rolled-back" -type f -perm 0600)" ] || fail 'saved key permissions'
RUNOUT_ASSUME_TTY=1 FIXED_TIME=20261212T000004Z run rollback <<EOF_ANSWER || fail 'rollback could not be retried'
yes
EOF_ANSWER
reject_log 'pg_dump'
[ ! -e "$install/previous" ] && [ ! -e "$pinned/PINNED" ] || fail 'successful rollback left a pending record'
[ ! -e "$safety/PINNED" ] || fail 'successful rollback left the safety backup pinned'
[ "$(cat "$install/source/revision")" = original ] || fail 'rollback lost the old source'
grep -Fxq old-ref "$install/.runout-version" || fail 'rollback did not restore the version'

install=$image_install
expect_failure 'Use --image for an image install' upgrade --ref main --yes
FIXED_TIME=20261212T000005Z run upgrade --yes || fail 'could not re-pull saved image'
require_log 'pull reference: registry.invalid/runout:old'
first_image_backup="$install/backups/20261212T000005Z"
[ -f "$first_image_backup/PINNED" ] || fail 'first image backup not pinned'
FIXED_TIME=20261212T000006Z run upgrade --image registry.invalid/runout:new --yes || fail 'image override failed'
require_order 'exec -T db pg_dump -U runout -Fc runout' 'pull app' 'pull reference: registry.invalid/runout:new' "$start"
reject_log '^(build|pull db)'
[ ! -s "$CURL_LOG" ] && [ ! -e "$install/source.previous" ] || fail 'image upgrade replaced source'
[ ! -e "$first_image_backup/PINNED" ] || fail 'superseded backup stayed pinned'
grep -Fxq 'RUNOUT_IMAGE=registry.invalid/runout:new' "$install/.env.settings" || fail 'image was not saved'
grep -Fxq '# keep this edit' "$install/.env.settings" || fail 'image update lost other settings'
grep -Fxq 'registry.invalid/runout:new' "$install/.runout-version" || fail 'new image version was not recorded'
grep -Fxq '20261212T000006Z' "$install/.runout-version" || fail 'upgrade time was not recorded'
RUNOUT_ASSUME_TTY=1 FIXED_TIME=20261212T000007Z run rollback <<EOF_ANSWER || fail 'image rollback failed'
y
EOF_ANSWER
require_log 'tag -- runout-fixture-app:previous registry.invalid/runout:old'
grep -Fxq 'RUNOUT_IMAGE=registry.invalid/runout:old' "$install/.env.settings" || fail 'image rollback lost settings'
grep -Fxq '20261212T000005Z' "$install/.runout-version" || fail 'image rollback lost old version'

seed_settings 'registry.invalid/runout@sha256:abc'
FIXED_TIME=20261212T000008Z run upgrade --image registry.invalid/runout:new --yes || fail 'digest upgrade failed'
RUNOUT_ASSUME_TTY=1 FIXED_TIME=20261212T000009Z DIGEST_ID=sha256:def \
    expect_failure 'digest does not resolve' rollback <<EOF_ANSWER
y
EOF_ANSWER
reject_log 'psql'
RUNOUT_ASSUME_TTY=1 FIXED_TIME=20261212T000009Z run rollback <<EOF_ANSWER || fail 'digest rollback failed'
y
EOF_ANSWER
require_order 'image inspect --format {{.Id}} -- registry.invalid/runout@sha256:abc' "$drop_runout"
reject_log '^tag .*registry.invalid/runout@'

RUNOUT_ASSUME_TTY=1 run uninstall <<EOF_ANSWER || fail 'default uninstall answer failed'

EOF_ANSWER
require_output 'Stop Runout and remove its containers? Your data stays. [y/N]'
[ ! -s "$DOCKER_LOG" ] || fail 'uninstall reached Docker without consent'
run uninstall --yes || fail 'uninstall with --yes failed'
require_log down
reject_log '^down .|^volume rm'
require_output 'docker volume rm runout-fixture_postgres runout-fixture_imports'
[ -f "$install/.env.settings" ] && [ -f "$install/.env.secrets" ] && [ -d "$install/backups" ] ||
    fail 'uninstall removed install files'
printf '%s\n' 'helper checks passed'
