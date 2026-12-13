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
unset RUNOUT_ASSUME_TTY RUNOUT_DOCKER_ANSWER_FILE RUNOUT_DOCKER_WAIT
cat > "$scratch/bin/uname" <<'UNAME'
#!/bin/sh
[ "$*" = -s ] || exit 1
printf '%s\n' "${TEST_OS:-Linux}"
UNAME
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
    info)
        if [ -n "${BOOTSTRAP_LOG:-}" ]; then
            printf '%s\n' 'docker info' >> "$BOOTSTRAP_LOG"
            if [ "${DAEMON_AFTER_OPEN:-0}" = 1 ] && grep -Fqx 'open -a Docker' "$BOOTSTRAP_LOG"; then exit 0; fi
        fi
        exit "${DAEMON_STATUS:-0}"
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
    'up -d --no-build --pull never --no-recreate --wait --wait-timeout 240') exit "${UP_STATUS:-0}" ;;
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
case "$*" in
    *' https://get.docker.com')
        case "$*" in
            "--disable --fail --silent --show-error --location --proto =https --proto-redir =https --output $RUNOUT_BOOTSTRAP_DIR/.install-lock/install-docker.sh https://get.docker.com") ;;
            *) exit 96 ;;
        esac
        printf '%s\n' 'https://get.docker.com' >> "$CURL_LOG"
        cat > "${11}" <<'DOCKER_INSTALLER'
set -eu
printf '%s\n' 'ran Docker installer' >> "$BOOTSTRAP_LOG"
cp "$DOCKER_FIXTURE" "$BOOTSTRAP_BIN/docker"
DOCKER_INSTALLER
        exit
        ;;
esac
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
chmod 700 "$scratch/bin/uname" "$scratch/bin/docker" "$scratch/bin/curl"

# Exercise the checkout path without copying unrelated workspace files.
checkout="$scratch/checkout"
mkdir -p "$checkout/selfhost" "$checkout/src" "$checkout/public" "$checkout/server/app" \
    "$checkout/server/bin" "$checkout/server/config" "$checkout/server/db" "$checkout/server/lib" "$checkout/server/public"
cp "$selfhost/install.sh" "$selfhost/configure.sh" "$selfhost/compose.yaml" \
    "$selfhost/runout-helper.sh" "$selfhost/install.ps1" "$selfhost/runout-helper.ps1" "$checkout/selfhost"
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
grep -qx 'RUNOUT_PORT=4123' "$install/.env.settings" || fail 'port was not saved'
cp "$install/.env.settings" "$scratch/settings"
cp "$install/.env.secrets" "$scratch/secrets"
mv "$checkout" "$scratch/old-checkout"
installer="$install/source/selfhost/install.sh"
cmp -s "$scratch/old-checkout/src/fixture" "$install/source/src/fixture" || fail 'source was not copied'
cmp -s "$selfhost/runout-helper.ps1" "$install/source/selfhost/runout-helper.ps1" || fail 'Windows helper was not copied'

PROBE_STATUS=28 expect_failure 'Port 4123 is in use or unavailable' --dir "$install"
expect_no_start
BUILD_STATUS=1 expect_failure 'Could not build the Runout image' --dir "$install"
expect_docker 'build app'
[ ! -e "$install/.images-prepared" ] || fail 'failed build recorded success'
UP_STATUS=1 expect_failure 'Check the service status and logs' --dir "$install"
expect_docker 'build app'
expect_docker 'pull db'
if grep -q '^exec ' "$DOCKER_LOG"; then fail 'setup link attempted before health'; fi

run --dir "$install" || fail 'health failure could not be retried'
expect_docker 'up -d --no-build --pull never --no-recreate --wait --wait-timeout 240'
expect_docker 'exec -T app bin/rails selfhost:setup_link'
grep -qx 'Runout is available at http://localhost:4123' "$scratch/output" || fail 'missing address'
grep -q 'join#setup=' "$scratch/output" || fail 'missing setup link'
if grep -Eq '^(build|pull) ' "$DOCKER_LOG"; then fail 'retry fetched images'; fi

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
expect_failure 'Choose a port from 1 to 65535' --dir "$downloaded" --port 99999999999
COMPOSE_VERSION=1.29.2 expect_failure 'Install or enable the Docker Compose plugin' --dir "$downloaded"
COMPOSE_HELP=old DAEMON_STATUS=1 expect_failure 'supports up --wait-timeout' --dir "$downloaded"
DAEMON_STATUS=1 expect_failure 'Start Docker' --dir "$downloaded"
[ ! -e "$downloaded" ] || fail 'preflight modified the install directory'

DOWNLOAD_STATUS=22 expect_failure 'Could not download the Runout source' --dir "$downloaded" --ref release/test
[ ! -e "$downloaded/source" ] || fail 'failed download published source'
RUNOUT_IMAGE=example/runout:test PULL_STATUS=1 \
    expect_failure 'Could not pull the Runout image' --dir "$downloaded" --ref release/test --port 4124
grep -Fqx 'https://codeload.github.com/carmensea/runout/tar.gz/release/test' "$CURL_LOG" ||
    fail 'standalone download used the wrong ref'
expect_docker 'pull app'
grep -qx 'RUNOUT_IMAGE=example/runout:test' "$downloaded/.env.settings" || fail 'image was not saved'
run --dir "$downloaded" --ref other || fail 'standalone retry'
expect_docker 'pull app'
[ "$(cat "$CURL_LOG")" = 'http://127.0.0.1:4124/' ] || fail 'retry fetched a new source or probed the wrong port'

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

# Exercise Docker setup with an isolated PATH so absent commands stay absent.
(
    export BOOTSTRAP_BIN="$scratch/bootstrap-bin" BOOTSTRAP_LOG="$scratch/bootstrap.log"
    export DOCKER_FIXTURE="$scratch/bin/docker" RUNOUT_BOOTSTRAP_DIR="$scratch/docker bootstrap"
    export RUNOUT_DOCKER_WAIT=0
    mkdir "$BOOTSTRAP_BIN"
    test_shell=$(command -v "$test_shell")
    for command in cat chmod cmp cp curl dirname grep gzip ln mkdir mktemp mv openssl rm rmdir sed sh tar uname; do
        ln -s "$(command -v "$command")" "$BOOTSTRAP_BIN/$command"
    done

    cat > "$BOOTSTRAP_BIN/id" <<'ID'
#!/bin/sh
[ "$*" = -u ] || exit 1
printf '%s\n' "${TEST_UID:-1000}"
ID
    cat > "$BOOTSTRAP_BIN/sudo" <<'SUDO'
#!/bin/sh
printf 'sudo %s\n' "$*" >> "$BOOTSTRAP_LOG"
case "$*" in
    "sh $RUNOUT_BOOTSTRAP_DIR/.install-lock/install-docker.sh") exec "$@" ;;
    'usermod -aG docker listener') exit 0 ;;
    'systemctl enable --now docker') exit "${SYSTEMCTL_STATUS:-0}" ;;
    *) exit 1 ;;
esac
SUDO
    cat > "$BOOTSTRAP_BIN/systemctl" <<'SYSTEMCTL'
#!/bin/sh
printf 'systemctl %s\n' "$*" >> "$BOOTSTRAP_LOG"
exit 1
SYSTEMCTL
    cat > "$BOOTSTRAP_BIN/brew" <<'BREW'
#!/bin/sh
printf 'brew %s\n' "$*" >> "$BOOTSTRAP_LOG"
[ "$*" = 'install --cask docker' ]
BREW
    cat > "$BOOTSTRAP_BIN/open" <<'OPEN'
#!/bin/sh
printf 'open %s\n' "$*" >> "$BOOTSTRAP_LOG"
[ "$*" = '-a Docker' ] || exit 1
exit "${OPEN_STATUS:-0}"
OPEN
    chmod 700 "$BOOTSTRAP_BIN/id" "$BOOTSTRAP_BIN/sudo" \
        "$BOOTSTRAP_BIN/systemctl" "$BOOTSTRAP_BIN/brew" "$BOOTSTRAP_BIN/open"
    export PATH="$BOOTSTRAP_BIN" USER=listener

    bootstrap_run() {
        wanted_status=$1
        wanted_message=$2
        shift 2
        : > "$BOOTSTRAP_LOG"
        actual_status=0
        run --dir "$RUNOUT_BOOTSTRAP_DIR" --no-start "$@" || actual_status=$?
        [ "$actual_status" -eq "$wanted_status" ] || fail "expected status $wanted_status, got $actual_status"
        grep -Fq -- "$wanted_message" "$scratch/output" || fail "missing message: $wanted_message"
        [ ! -e "$RUNOUT_BOOTSTRAP_DIR/.install-lock" ] || fail 'Docker setup left the install locked'
    }

    expect_no_bootstrap() {
        [ ! -s "$CURL_LOG" ] && [ ! -s "$BOOTSTRAP_LOG" ] || fail 'unexpected Docker setup commands'
    }

    # Use the real terminal check whenever the test process has no controlling terminal.
    if ( : </dev/tty ) 2>/dev/null; then export RUNOUT_ASSUME_TTY=0; fi
    bootstrap_run 1 'Install Docker Desktop on macOS or Docker Engine'
    expect_no_bootstrap
    if grep -Fq 'Install it now?' "$scratch/output"; then fail 'prompted without a terminal'; fi
    unset RUNOUT_ASSUME_TTY

    printf '%s\n' n > "$scratch/answer"
    RUNOUT_ASSUME_TTY=1 RUNOUT_DOCKER_ANSWER_FILE="$scratch/answer" \
        bootstrap_run 1 'Install Docker Desktop on macOS or Docker Engine'
    grep -Fxq "Docker isn't installed. Install it now? [y/N]" "$scratch/output" || fail 'missing Docker prompt'
    expect_no_bootstrap

    TEST_OS=MINGW64_NT bootstrap_run 1 'This shell installer supports Linux and macOS. On Windows, use selfhost/install.ps1.' --install-docker
    expect_no_bootstrap
    [ ! -e "$RUNOUT_BOOTSTRAP_DIR" ] || fail 'declined or unsupported setup created an install directory'
    run --help || fail 'installer help'
    grep -Fq -- '--install-docker' "$scratch/output" || fail 'help omits --install-docker'

    DAEMON_STATUS=1 SYSTEMCTL_STATUS=1 bootstrap_run 3 \
        'Docker is installed. Log out and back in (or run: newgrp docker), then run the installer again.' --install-docker
    grep -Fxq 'https://get.docker.com' "$CURL_LOG" || fail 'did not download the Docker installer'
    grep -Fxq "Running Docker's official installer (get.docker.com). It will ask for your password." "$scratch/output" ||
        fail 'missing Docker installer notice'
    grep -Fxq 'Adding listener to the docker group.' "$scratch/output" || fail 'missing docker group notice'
    grep -Fq 'Could not enable and start Docker with systemctl.' "$scratch/output" || fail 'missing systemctl hint'
    grep -Fq 'Exit status 3 is expected' "$scratch/output" || fail 'missing exit status explanation'
    cat > "$scratch/expected-bootstrap" <<EOF
sudo sh $RUNOUT_BOOTSTRAP_DIR/.install-lock/install-docker.sh
ran Docker installer
sudo usermod -aG docker listener
sudo systemctl enable --now docker
docker info
EOF
    cmp -s "$scratch/expected-bootstrap" "$BOOTSTRAP_LOG" || fail 'unexpected Linux Docker installation commands'
    [ ! -e "$RUNOUT_BOOTSTRAP_DIR/source" ] || fail 'prepared Runout before Docker was ready'
    rm "$BOOTSTRAP_BIN/docker"

    mv "$BOOTSTRAP_BIN/sudo" "$scratch/sudo"
    bootstrap_run 1 'Installing Docker Engine requires root or sudo.' --install-docker
    expect_no_bootstrap
    mv "$scratch/sudo" "$BOOTSTRAP_BIN/sudo"

    TEST_OS=Darwin OPEN_STATUS=1 bootstrap_run 3 \
        'Open Docker from Applications, accept its terms, wait until it says it is running, then run the installer again.' --install-docker
    printf '%s\n' 'brew install --cask docker' 'open -a Docker' > "$scratch/expected-bootstrap"
    cmp -s "$scratch/expected-bootstrap" "$BOOTSTRAP_LOG" || fail 'unexpected Docker Desktop installation commands'
    [ ! -s "$CURL_LOG" ] || fail 'Homebrew setup unexpectedly used curl'

    mv "$BOOTSTRAP_BIN/brew" "$scratch/brew"
    TEST_OS=Darwin bootstrap_run 3 'https://www.docker.com/products/docker-desktop/' --install-docker
    expect_no_bootstrap

    TEST_UID=0 bootstrap_run 0 'Runout files are in' --install-docker
    grep -Fxq 'https://get.docker.com' "$CURL_LOG" || fail 'root did not download the Docker installer'
    printf '%s\n' 'ran Docker installer' 'docker info' > "$scratch/expected-bootstrap"
    cmp -s "$scratch/expected-bootstrap" "$BOOTSTRAP_LOG" || fail 'unexpected Docker install commands as root'
    [ -x "$RUNOUT_BOOTSTRAP_DIR/runout" ] || fail 'Docker setup did not resume Runout installation'

    rm "$BOOTSTRAP_BIN/docker" "$BOOTSTRAP_BIN/systemctl"
    printf '%s\n' y > "$scratch/answer"
    RUNOUT_ASSUME_TTY=1 RUNOUT_DOCKER_ANSWER_FILE="$scratch/answer" bootstrap_run 0 'Runout files are in'
    cat > "$scratch/expected-bootstrap" <<EOF
sudo sh $RUNOUT_BOOTSTRAP_DIR/.install-lock/install-docker.sh
ran Docker installer
sudo usermod -aG docker listener
docker info
EOF
    cmp -s "$scratch/expected-bootstrap" "$BOOTSTRAP_LOG" || fail 'unexpected Docker install commands without systemctl'

    DAEMON_STATUS=1 bootstrap_run 1 '(on Linux: sudo systemctl start docker)' --install-docker
    [ "$(cat "$BOOTSTRAP_LOG")" = 'docker info' ] || fail 'Linux tried to start an existing Docker installation'
    [ ! -s "$CURL_LOG" ] || fail 'existing Docker was downloaded again'

    COMPOSE_VERSION=1.29.2 bootstrap_run 1 'docker-compose-plugin package' --install-docker
    expect_no_bootstrap
    COMPOSE_HELP=old bootstrap_run 1 'docker-compose-plugin package'
    expect_no_bootstrap

    TEST_OS=Darwin DAEMON_STATUS=1 DAEMON_AFTER_OPEN=1 bootstrap_run 0 'Runout files are in'
    printf '%s\n' 'docker info' 'open -a Docker' 'docker info' > "$scratch/expected-bootstrap"
    cmp -s "$scratch/expected-bootstrap" "$BOOTSTRAP_LOG" || fail 'did not retry Docker after opening it'

    TEST_OS=Darwin DAEMON_STATUS=1 bootstrap_run 1 'Start Docker and check that your user can run docker info, then retry.'
    [ "$(grep -Fxc 'open -a Docker' "$BOOTSTRAP_LOG")" = 1 ] || fail 'did not open Docker exactly once'
    [ "$(grep -Fxc 'docker info' "$BOOTSTRAP_LOG")" = 31 ] || fail 'incorrect number of Docker probes'
)

printf '%s\n' 'installer checks passed'
