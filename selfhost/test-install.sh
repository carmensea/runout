#!/bin/sh
set -eu
umask 077

selfhost=$(CDPATH= cd -P "$(dirname "$0")" && pwd -P)
test_shell=${INSTALL_TEST_SHELL:-sh}
scratch=$(mktemp -d "${TMPDIR:-/tmp}/runout-install.XXXXXXXX")
trap 'rm -rf "$scratch"' 0
trap 'exit 1' HUP INT TERM

fail() {
    printf 'FAIL: %s\n' "$*" >&2
    cat "$scratch/output" >&2
    exit 1
}

mkdir "$scratch/bin"
ln -s "$(command -v "$test_shell")" "$scratch/bin/sh"
ln -s "$(command -v "${INSTALL_TEST_TAR:-tar}")" "$scratch/bin/tar"
export PATH="$scratch/bin:$PATH"
export DOCKER_LOG="$scratch/docker.log" CURL_LOG="$scratch/curl.log" PREFLIGHT_LOG="$scratch/preflight.log"
export SOURCE_ARCHIVE="$scratch/source.tar.gz"
unset RUNOUT_PORT RUNOUT_IMAGE RUNOUT_PROJECT COMPOSE_PROJECT_NAME
cat > "$scratch/bin/docker" <<'DOCKER'
#!/bin/sh
set -eu
case "$*" in
    'compose version --short')
        printf '%s\n' version >> "$PREFLIGHT_LOG"
        printf '%s\n' "${COMPOSE_VERSION:-2.40.0}"
        exit
        ;;
    'compose up --help') printf '%s\n' "${COMPOSE_HELP:---wait-timeout}"; exit ;;
    'compose config --help') printf '%s\n' "${COMPOSE_CONFIG_HELP:---environment}"; exit ;;
    info) exit "${DAEMON_STATUS:-0}" ;;
    version*) printf '%s|%s|%s\n' "${ENGINE_VERSION:-28.3.3}" "${ENGINE_OS:-linux}" "${ENGINE_PLATFORM:-Docker Engine}"; exit ;;
    inspect*'.State.Status'*)
        [ "${APP_INSPECT_STATUS:-0}" = 0 ] || exit "$APP_INSPECT_STATUS"
        [ -n "${APP_STATUS:-}" ] || exit 1
        printf '%s\n' "$APP_STATUS"
        exit
        ;;
    inspect*'.State.Health'*)
        [ "${APP_INSPECT_STATUS:-0}" = 0 ] || exit "$APP_INSPECT_STATUS"
        printf '%s\n' "${APP_HEALTH:-}"
        exit
        ;;
esac
[ "$#" -ge 7 ] && [ "$1" = compose ] && [ "$2" = -f ] &&
    [ "$3" = "$RUNOUT_INSTALL_DIR/source/selfhost/compose.yaml" ] && [ -f "$3" ] &&
    [ "$4" = --env-file ] && [ "$5" = "$RUNOUT_INSTALL_DIR/.env.settings" ] &&
    [ "$6" = --env-file ] && [ "$7" = "$RUNOUT_INSTALL_DIR/.env.secrets" ] &&
    [ -f "$7" ] && [ "$(pwd -P)" = "$RUNOUT_INSTALL_DIR" ] || exit 90
settings=$5
shift 7
printf '%s\n' "$*" >> "$DOCKER_LOG"
case "$*" in
    'config --environment')
        [ -z "${RUNOUT_IMAGE+x}${RUNOUT_PORT+x}${RUNOUT_PROJECT+x}${COMPOSE_PROJECT_NAME+x}" ] || exit 91
        sed -n '/^RUNOUT_PORT=/p; /^RUNOUT_IMAGE=/p' "$settings"
        ;;
    'port app 3000')
        port=${BOUND_PORT:-}
        if [ -z "$port" ] && grep -q '^up ' "$DOCKER_LOG"; then
            port=${STARTED_PORT:-$(sed -n 's/^RUNOUT_PORT=//p' "$settings")}
        fi
        [ -n "$port" ] || exit 1
        printf '127.0.0.1:%s\n' "$port"
        ;;
    'ps --all --quiet app')
        if [ -n "${APP_CONTAINER:-}" ]; then printf '%s\n' "$APP_CONTAINER"; fi
        ;;
    'build app') exit "${BUILD_STATUS:-0}" ;;
    'pull app') exit "${PULL_STATUS:-0}" ;;
    'pull db') exit "${DB_PULL_STATUS:-0}" ;;
    'up -d --no-build --pull never --no-recreate --wait --wait-timeout 240'|\
    'up -d --no-build --pull never --force-recreate --wait --wait-timeout 240') exit "${UP_STATUS:-0}" ;;
    'exec -T app bin/rails selfhost:setup_link')
        if IFS= read -r line; then exit 92; fi
        case "${SETUP_RESULT:-link}" in
            link) printf '%s\n' 'http://localhost/join#setup=fixture' ;;
            existing) printf '%s\n' 'selfhost: an account already exists.' >&2; exit 1 ;;
            error) printf '%s\n' 'setup fixture error' >&2; exit 1 ;;
        esac
        ;;
    ps) ;;
    *) exit 93 ;;
esac
DOCKER
cat > "$scratch/bin/curl" <<'CURL'
#!/bin/sh
set -eu
[ "$1" = --disable ] || exit 94
while [ "$#" -gt 0 ]; do
    case "$1" in
        --output) destination=$2; shift ;;
        https://codeload.github.com/carmensea/runout/tar.gz/*)
            printf '%s\n' "$1" >> "$CURL_LOG"
            [ "${DOWNLOAD_STATUS:-0}" = 0 ] || exit "$DOWNLOAD_STATUS"
            cp "$SOURCE_ARCHIVE" "$destination"
            exit
            ;;
        http://127.0.0.1:*/)
            printf '%s\n' "$1" >> "$CURL_LOG"
            exit "${PROBE_STATUS:-7}"
            ;;
    esac
    shift
done
exit 95
CURL
chmod 700 "$scratch/bin/docker" "$scratch/bin/curl"

# Exercise the checkout path without copying unrelated workspace files.
checkout="$scratch/checkout"
mkdir -p "$checkout/selfhost" "$checkout/src" "$checkout/public" "$checkout/server/app" \
    "$checkout/server/bin" "$checkout/server/config" "$checkout/server/db" "$checkout/server/lib" "$checkout/server/public"
cp "$selfhost/install.sh" "$selfhost/configure.sh" "$selfhost/compose.yaml" "$checkout/selfhost"
for file in .dockerignore Dockerfile package.json package-lock.json tsconfig.json tsconfig.app.json \
    tsconfig.node.json vite.config.ts index.html server/.ruby-version server/Gemfile server/Gemfile.lock \
    server/Rakefile server/config.ru; do
    touch "$checkout/$file"
done
printf 'source fixture\n' > "$checkout/src/fixture"
tar -czf "$SOURCE_ARCHIVE" -C "$scratch" checkout
installer="$checkout/selfhost/install.sh"

run() {
    : > "$DOCKER_LOG"
    : > "$CURL_LOG"
    "$test_shell" "$installer" "$@" > "$scratch/output" 2>&1
}

expect_failure() {
    expected_message=$1
    shift
    if run "$@"; then fail "installer unexpectedly succeeded"; fi
    grep -Fq -- "$expected_message" "$scratch/output" || fail "missing error: $expected_message"
}

expect_docker() {
    grep -Fqx -- "$1" "$DOCKER_LOG" || fail "missing Docker command: $1"
}

expect_no_start() {
    if grep -Eq '^(build|pull|up|exec) ' "$DOCKER_LOG"; then
        fail 'installer reached image preparation or startup'
    fi
}

install="$scratch/with spaces"
run --dir "$install" --port 4123 --no-start || fail 'checkout preparation'
expect_no_start
[ ! -s "$CURL_LOG" ] || fail 'checkout preparation used curl'
[ -n "$(find "$install" -maxdepth 0 -type d -perm 0700)" ] || fail 'install directory mode'
for file in .env.settings .env.secrets; do
    [ -n "$(find "$install/$file" -type f -perm 0600)" ] || fail "$file mode"
done
grep -qx 'RUNOUT_PORT=4123' "$install/.env.settings" || fail 'port was not saved'
cp "$install/.env.settings" "$scratch/settings"
cp "$install/.env.secrets" "$scratch/secrets"
mv "$checkout" "$scratch/old-checkout"
installer="$install/source/selfhost/install.sh"
cmp -s "$scratch/old-checkout/src/fixture" "$install/source/src/fixture" || fail 'source was not copied'
printf 'prepared source edit\n' > "$install/source/src/fixture"

PROBE_STATUS=28 expect_failure 'Port 4123 is in use or unavailable' --dir "$install"
expect_no_start
grep -qx 'prepared source edit' "$install/source/src/fixture" || fail '--no-start source was refreshed before starting'
BUILD_STATUS=1 expect_failure 'Could not build the Runout image' --dir "$install"
expect_docker 'build app'
grep -qx 'prepared source edit' "$install/source/src/fixture" || fail '--no-start source edit was not used for the first build'
[ ! -e "$install/.images-prepared" ] || fail 'failed build recorded success'
UP_STATUS=1 expect_failure 'Check the service status and logs' --dir "$install"
expect_docker 'build app'
expect_docker 'pull db'
if grep -q '^exec ' "$DOCKER_LOG"; then fail 'setup link attempted before health'; fi

run --dir "$install" || fail 'health failure could not be retried'
expect_docker 'up -d --no-build --pull never --force-recreate --wait --wait-timeout 240'
expect_docker 'exec -T app bin/rails selfhost:setup_link'
grep -qx 'Runout is available at http://localhost:4123' "$scratch/output" || fail 'missing address'
grep -q 'join#setup=' "$scratch/output" || fail 'missing setup link'
expect_docker 'build app'

# A healthy marker always preserves the install, regardless of the container state.
APP_CONTAINER=app APP_STATUS=running APP_HEALTH=unhealthy run --dir "$install" || fail 'healthy marker was not honored'
if grep -Eq '^(build|pull) ' "$DOCKER_LOG"; then fail 'healthy marker fetched images'; fi
expect_docker 'up -d --no-build --pull never --no-recreate --wait --wait-timeout 240'

# Current-installer installs have prepared images but no healthy marker. Preserve stopped,
# removed, healthy and unreadable containers; recover only restarting or running-unhealthy ones.
for scenario in stopped removed healthy unreadable; do
    legacy="$scratch/legacy-$scenario"
    cp -R "$install" "$legacy"
    rm "$legacy/.install-healthy"
    case "$scenario" in
        stopped) APP_CONTAINER=app APP_STATUS=exited APP_HEALTH=unhealthy run --dir "$legacy" ;;
        removed) APP_CONTAINER= run --dir "$legacy" ;;
        healthy) APP_CONTAINER=app APP_STATUS=running APP_HEALTH=healthy run --dir "$legacy" ;;
        unreadable) APP_CONTAINER=app APP_INSPECT_STATUS=1 run --dir "$legacy" ;;
    esac || fail "$scenario current-installer install was not preserved"
    if grep -Eq '^(build|pull) ' "$DOCKER_LOG"; then fail "$scenario current-installer install fetched images"; fi
    expect_docker 'up -d --no-build --pull never --no-recreate --wait --wait-timeout 240'
done

for scenario in restarting unhealthy; do
    legacy_failed="$scratch/legacy-$scenario"
    cp -R "$install" "$legacy_failed"
    rm "$legacy_failed/.install-healthy"
    cp "$legacy_failed/.env.settings" "$scratch/legacy-settings"
    cp "$legacy_failed/.env.secrets" "$scratch/legacy-secrets"
    case "$scenario" in
        restarting) APP_CONTAINER=app APP_STATUS=restarting APP_HEALTH=starting run --dir "$legacy_failed" ;;
        unhealthy) APP_CONTAINER=app APP_STATUS=running APP_HEALTH=unhealthy run --dir "$legacy_failed" ;;
    esac || fail "$scenario current-installer install did not recover"
    expect_docker 'build app'
    expect_docker 'up -d --no-build --pull never --force-recreate --wait --wait-timeout 240'
    cmp -s "$scratch/legacy-settings" "$legacy_failed/.env.settings" || fail 'recovery changed settings'
    cmp -s "$scratch/legacy-secrets" "$legacy_failed/.env.secrets" || fail 'recovery changed secrets'
done

preserved_failure="$scratch/legacy-preserved-failure"
cp -R "$install" "$preserved_failure"
rm "$preserved_failure/.install-healthy"
APP_CONTAINER=app APP_STATUS=exited APP_HEALTH=unhealthy UP_STATUS=1 \
    expect_failure 'Rebuild and recreate only the app from the installed source with:' --dir "$preserved_failure"
grep -Fq 'build app' "$scratch/output" || fail 'preserved failure omitted the app build command'
grep -Fq 'up -d --no-deps --no-build --pull never --force-recreate --wait --wait-timeout 240 app' "$scratch/output" ||
    fail 'preserved failure omitted the app recreate command'

# Without either marker, only a running healthy app is preserved. A starting app is refreshed.
for scenario in healthy starting; do
    unmarked="$scratch/unmarked-$scenario"
    cp -R "$install" "$unmarked"
    rm "$unmarked/.install-healthy" "$unmarked/.images-prepared"
    case "$scenario" in
        healthy) APP_CONTAINER=app APP_STATUS=running APP_HEALTH=healthy run --dir "$unmarked" ;;
        starting) APP_CONTAINER=app APP_STATUS=running APP_HEALTH=starting run --dir "$unmarked" ;;
    esac || fail "$scenario unmarked install failed"
    if [ "$scenario" = healthy ]; then
        if grep -Eq '^(build|pull) ' "$DOCKER_LOG"; then fail 'running healthy unmarked install fetched images'; fi
        expect_docker 'up -d --no-build --pull never --no-recreate --wait --wait-timeout 240'
    else
        expect_docker 'build app'
        expect_docker 'up -d --no-build --pull never --force-recreate --wait --wait-timeout 240'
    fi
done

COMPOSE_VERSION=v5.6.0 BOUND_PORT=4123 PROBE_STATUS=28 SETUP_RESULT=existing \
    RUNOUT_PORT=4000 RUNOUT_IMAGE=ignored RUNOUT_PROJECT=ignored COMPOSE_PROJECT_NAME=ignored \
    run --dir "$install" || fail 'retry with an existing account and bound port'
[ ! -s "$CURL_LOG" ] || fail 'probed the installed app as a port conflict'
grep -q 'runout upgrade' "$scratch/output" || fail 'missing upgrade guidance'
if grep -q 'join#setup=' "$scratch/output"; then fail 'printed a link for an existing account'; fi
expect_failure 'This install uses port 4123' --dir "$install" --port 4200
cmp -s "$scratch/settings" "$install/.env.settings" || fail 'retry changed settings'
cmp -s "$scratch/secrets" "$install/.env.secrets" || fail 'retry changed secrets'
SETUP_RESULT=error expect_failure 'Could not create the first-account setup link' --dir "$install"
STARTED_PORT=4050 expect_failure 'Runout currently publishes 127.0.0.1:4050' --dir "$install"
if grep -q 'Runout is available' "$scratch/output"; then fail 'printed an address on the wrong port'; fi

(cd "$scratch" && "$install/runout" ps) || fail 'wrapper requires the checkout or install as cwd'
expect_docker ps

standalone="$scratch/standalone.sh"
cp "$selfhost/install.sh" "$standalone"
installer=$standalone
downloaded="$scratch/downloaded"

prepared_ref="$scratch/prepared-ref"
run --dir "$prepared_ref" --ref release/original --port 4126 --no-start || fail 'standalone preparation'
grep -Fqx 'https://codeload.github.com/carmensea/runout/tar.gz/release/original' "$CURL_LOG" ||
    fail '--no-start did not use the requested ref'
printf 'prepared standalone edit\n' > "$prepared_ref/source/src/fixture"
run --dir "$prepared_ref" --ref release/different || fail 'standalone prepared start'
if grep -q '^https://codeload.github.com/' "$CURL_LOG"; then fail 'starting a prepared install downloaded source again'; fi
grep -qx 'prepared standalone edit' "$prepared_ref/source/src/fixture" || fail 'starting lost the prepared source'
expect_docker 'build app'
expect_docker 'up -d --no-build --pull never --no-recreate --wait --wait-timeout 240'

never_healthy="$scratch/never-healthy"
APP_CONTAINER= UP_STATUS=1 expect_failure 'Check the service status and logs' --dir "$never_healthy" --port 4125
printf 'refreshed source fixture\n' > "$scratch/old-checkout/src/fixture"
tar -czf "$SOURCE_ARCHIVE" -C "$scratch" old-checkout
APP_CONTAINER= run --dir "$never_healthy" || fail 'never-healthy install did not recover'
grep -qx 'refreshed source fixture' "$never_healthy/source/src/fixture" || fail 'retry did not refresh source'
expect_docker 'build app'
expect_docker 'up -d --no-build --pull never --force-recreate --wait --wait-timeout 240'

expect_failure 'Choose a port from 1 to 65535' --dir "$downloaded" --port 99999999999
COMPOSE_VERSION=1.29.2 expect_failure 'Install or enable the Docker Compose plugin' --dir "$downloaded"
COMPOSE_HELP=old DAEMON_STATUS=1 expect_failure 'supports up --wait-timeout' --dir "$downloaded"
COMPOSE_CONFIG_HELP=old expect_failure 'supports config --environment' --dir "$downloaded"
DAEMON_STATUS=1 expect_failure 'Start Docker' --dir "$downloaded"
ENGINE_VERSION=27.5.1 expect_failure 'Docker Engine server version 27.5.1 was found; version 28 or later is required' --dir "$downloaded"
ENGINE_VERSION=unusual expect_failure "Could not read Docker Engine server version 'unusual'; version 28 or later is required" --dir "$downloaded"
ENGINE_VERSION=27.5.1 ENGINE_PLATFORM='Docker Desktop' run --dir "$scratch/desktop" --no-start || fail 'Docker Desktop was blocked'
[ ! -e "$downloaded" ] || fail 'preflight modified the install directory'

ENGINE_VERSION=28.3.3 ENGINE_PLATFORM='Docker Engine' DOWNLOAD_STATUS=22 \
    expect_failure 'Could not download the Runout source' --dir "$downloaded" --ref release/test
[ ! -e "$downloaded/source" ] || fail 'failed download published source'
RUNOUT_IMAGE=example/runout:test PULL_STATUS=1 \
    expect_failure 'Could not pull the Runout image' --dir "$downloaded" --ref release/test --port 4124
grep -Fqx 'https://codeload.github.com/carmensea/runout/tar.gz/release/test' "$CURL_LOG" ||
    fail 'standalone download used the wrong ref'
expect_docker 'pull app'
grep -qx 'RUNOUT_IMAGE=example/runout:test' "$downloaded/.env.settings" || fail 'image was not saved'
run --dir "$downloaded" --ref other || fail 'standalone retry'
expect_docker 'pull app'
grep -Fqx 'https://codeload.github.com/carmensea/runout/tar.gz/other' "$CURL_LOG" || fail 'retry did not refresh source'
grep -Fqx 'http://127.0.0.1:4124/' "$CURL_LOG" || fail 'retry probed the wrong port'

# A streamed script works without a checkout path, even with no tty.
: > "$CURL_LOG"
(cd "$scratch" && HOME="$scratch/home" "$test_shell" -s -- --no-start < "$standalone") > "$scratch/output" 2>&1 ||
    fail 'streamed installer could not prepare files'
[ -x "$scratch/home/runout/runout" ] || fail 'default install directory'
grep -Fqx 'https://codeload.github.com/carmensea/runout/tar.gz/main' "$CURL_LOG" || fail 'default ref'
sed '$d' "$standalone" > "$scratch/incomplete-call.sh"
sed '/    source=/,$d' "$standalone" > "$scratch/truncated.sh"
for partial in "$scratch/incomplete-call.sh" "$scratch/truncated.sh"; do
    : > "$DOCKER_LOG"
    : > "$CURL_LOG"
    : > "$PREFLIGHT_LOG"
    "$test_shell" "$partial" --dir "$scratch/partial" > "$scratch/output" 2>&1 || :
    [ ! -e "$scratch/partial" ] && [ ! -s "$DOCKER_LOG" ] && [ ! -s "$CURL_LOG" ] && [ ! -s "$PREFLIGHT_LOG" ] ||
        fail 'a partial download executed installer commands'
done

printf '%s\n' 'installer checks passed'
