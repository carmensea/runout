#!/bin/sh

# A partial download must finish parsing this function before it can do any work.
install_runout() {
    set +x
    set -eu
    umask 077

    fail() {
        printf '%s\n' "$*" >&2
        exit 1
    }

    usage() {
        printf '%s\n' 'Usage: sh install.sh [--dir DIRECTORY] [--port PORT] [--ref REF] [--no-start]' \
            '  --dir DIRECTORY  Install directory (default: $HOME/runout)' \
            '  --port PORT      Set the port when creating settings (default: 3000)' \
            '  --ref REF        GitHub source ref for a standalone install (default: main)' \
            '  --no-start       Prepare the files and settings for a later start'
    }

    valid_port() {
        case "$1" in
            ''|0*|*[!0123456789]*|??????*) return 1 ;;
        esac
        [ "$1" -le 65535 ]
    }

    install_dir=
    requested_port=
    ref=main
    start=true
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --dir|--install-dir|--port|--ref)
                [ "$#" -ge 2 ] && [ -n "$2" ] || fail "$1 needs a value."
                case "$1" in
                    --dir|--install-dir) install_dir=$2 ;;
                    --port) requested_port=$2 ;;
                    --ref) ref=$2 ;;
                esac
                shift 2
                ;;
            --no-start) start=false; shift ;;
            --help|-h) usage; exit 0 ;;
            *) usage >&2; fail "Unknown option: $1" ;;
        esac
    done
    if [ -n "$requested_port" ]; then
        valid_port "$requested_port" || fail 'Choose a port from 1 to 65535.'
    fi
    case "$ref" in
        -*|/*|*/|*..*|*[!abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._/-]*)
            fail 'Choose a GitHub branch, tag, or commit SHA for --ref.'
            ;;
    esac

    command -v openssl >/dev/null 2>&1 || fail 'Install openssl and make it available on PATH.'
    command -v curl >/dev/null 2>&1 || fail 'Install curl and make it available on PATH.'
    command -v docker >/dev/null 2>&1 ||
        fail 'Install Docker Desktop on macOS or Docker Engine with the Compose v2 plugin on Linux.'
    compose_version=$(docker compose version --short 2>/dev/null) || compose_version=
    case "$compose_version" in
        2.*|v2.*|5.*|v5.*) ;;
        *) fail 'Install or enable the Docker Compose plugin (v2 or v5), then retry.' ;;
    esac
    compose_help=$(docker compose up --help 2>/dev/null) || compose_help=
    case "$compose_help" in
        *--wait-timeout*) ;;
        *) fail 'Update Docker Compose to a version that supports up --wait-timeout.' ;;
    esac
    compose_config_help=$(docker compose config --help 2>/dev/null) || compose_config_help=
    case "$compose_config_help" in
        *--environment*) ;;
        *) fail 'Update Docker Compose to a version that supports config --environment.' ;;
    esac
    docker info >/dev/null 2>&1 ||
        fail 'Start Docker and check that your user can run docker info, then retry.'
    docker_server=$(docker version --format '{{.Server.Version}}|{{.Server.Os}}|{{.Server.Platform.Name}}' 2>/dev/null) || docker_server=
    server_version=${docker_server%%|*}
    server_details=${docker_server#*|}
    server_os=${server_details%%|*}
    server_platform=${server_details#*|}
    if [ "$server_os" = linux ]; then
        case "$server_platform" in
            *'Docker Desktop'*) ;;
            *)
                server_major=${server_version%%.*}
                case "$server_version:$server_major" in
                    *'|'*|:*|*:*[!0123456789]*)
                        fail "Could not read Docker Engine server version '$server_version'; version 28 or later is required."
                        ;;
                esac
                [ "$server_major" -ge 28 ] ||
                    fail "Docker Engine server version $server_version was found; version 28 or later is required."
                ;;
        esac
    fi

    checkout=
    case "$0" in
        /*) script=$0 ;;
        *) script=./$0 ;;
    esac
    if [ -f "$script" ]; then
        script_dir=$(CDPATH= cd -P "$(dirname "$script")" && pwd -P)
        if [ -f "$script_dir/configure.sh" ] && [ -f "$script_dir/compose.yaml" ] &&
            [ -f "$script_dir/../Dockerfile" ]; then
            checkout=$(CDPATH= cd -P "$script_dir/.." && pwd -P)
        fi
    fi

    install_dir=${install_dir:-"$HOME/runout"}
    case "$install_dir" in
        /*) ;;
        *) install_dir=./$install_dir ;;
    esac
    mkdir -p "$install_dir"
    install_dir=$(CDPATH= cd -P "$install_dir" && pwd -P)
    if [ -n "$checkout" ]; then
        case "$install_dir/" in
            "$checkout/"*) fail 'Choose an install directory outside the checkout.' ;;
        esac
    fi

    lock="$install_dir/.install-lock"
    mkdir "$lock" ||
        fail "Another install may be running. If it has stopped, remove $lock and retry."
    trap 'rm -rf "$lock"' 0
    trap 'exit 1' HUP INT TERM

    source="$install_dir/source"
    if [ -L "$source" ] || { [ -e "$source" ] && [ ! -d "$source" ]; }; then
        fail "Expected a source directory at $source."
    fi
    wrapper="$install_dir/runout"
    refresh_source=false
    preserved_prepared_install=false
    observed_healthy=false
    if [ -d "$source" ] && [ ! -f "$install_dir/.install-healthy" ]; then
        app_status=
        app_health=
        if [ ! -L "$wrapper" ] && [ -f "$wrapper" ] && [ -x "$wrapper" ]; then
            app_container=$("$wrapper" ps --all --quiet app 2>/dev/null) || app_container=
            if [ -n "$app_container" ]; then
                app_status=$(docker inspect --format '{{.State.Status}}' "$app_container" 2>/dev/null) || app_status=
                app_health=$(docker inspect --format '{{if .State.Health}}{{.State.Health.Status}}{{end}}' \
                    "$app_container" 2>/dev/null) || app_health=
            fi
        fi
        if [ -f "$install_dir/.images-prepared" ]; then
            case "$app_status:$app_health" in
                restarting:*|running:unhealthy) refresh_source=true ;;
                *) preserved_prepared_install=true ;;
            esac
        elif [ -f "$install_dir/.source-prepared" ]; then
            : # --no-start prepared this source for the first start.
        else
            refresh_source=true
            if [ "$app_status:$app_health" = running:healthy ]; then
                refresh_source=false
                observed_healthy=true
            fi
        fi
    fi
    if [ "$observed_healthy" = true ]; then
        : > "$install_dir/.images-prepared"
        : > "$install_dir/.install-healthy"
    fi
    if [ ! -d "$source" ] || [ "$refresh_source" = true ]; then
        mkdir "$lock/source"
        if [ -n "$checkout" ]; then
            (
                cd "$checkout" &&
                cp -RP .dockerignore Dockerfile package.json package-lock.json tsconfig*.json \
                    vite.config.ts index.html public src "$lock/source" &&
                mkdir "$lock/source/server" "$lock/source/selfhost" &&
                cp -RP server/.ruby-version server/Gemfile server/Gemfile.lock server/Rakefile \
                    server/config.ru server/app server/bin server/config server/db server/lib \
                    server/public "$lock/source/server" &&
                cp -p selfhost/compose.yaml selfhost/configure.sh selfhost/install.sh "$lock/source/selfhost"
            ) || fail 'Could not copy the checkout. Check the install directory and retry.'
        else
            curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
                --output "$lock/source.tar.gz" "https://codeload.github.com/carmensea/runout/tar.gz/$ref" ||
                fail 'Could not download the Runout source. Check the ref and your connection, then retry.'
            tar -xzf "$lock/source.tar.gz" --strip-components 1 -C "$lock/source" ||
                fail 'Could not unpack the Runout source archive. Retry the install.'
        fi
        [ -f "$lock/source/Dockerfile" ] && [ -f "$lock/source/selfhost/compose.yaml" ] &&
            [ -f "$lock/source/selfhost/configure.sh" ] ||
            fail 'This source ref needs a Dockerfile and the self-host Compose and configuration files.'
        if [ "$refresh_source" = true ]; then
            mv "$source" "$lock/previous-source"
        fi
        mv "$lock/source" "$source"
    fi

    RUNOUT_PORT="$requested_port" sh "$source/selfhost/configure.sh" "$install_dir" ||
        fail 'Could not configure Runout. Check the settings files, openssl and directory permissions, then retry.'

    if [ ! -e "$wrapper" ] && [ ! -L "$wrapper" ]; then
        cat > "$lock/runout" <<'WRAPPER'
#!/bin/sh
set -eu
RUNOUT_INSTALL_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd -P)
export RUNOUT_INSTALL_DIR
# Use the project, port and image saved for this installation.
unset COMPOSE_PROJECT_NAME RUNOUT_PROJECT RUNOUT_PORT RUNOUT_IMAGE
cd "$RUNOUT_INSTALL_DIR"
exec docker compose -f "$RUNOUT_INSTALL_DIR/source/selfhost/compose.yaml" \
    --env-file "$RUNOUT_INSTALL_DIR/.env.settings" --env-file "$RUNOUT_INSTALL_DIR/.env.secrets" "$@"
WRAPPER
        chmod 700 "$lock/runout"
        mv "$lock/runout" "$wrapper"
    fi
    [ ! -L "$wrapper" ] && [ -f "$wrapper" ] && [ -x "$wrapper" ] ||
        fail "Expected an executable wrapper at $wrapper."

    compose_env=$("$wrapper" config --environment) ||
        fail 'Check .env.settings and .env.secrets, and update Docker Compose if config --environment is unavailable.'
    port=$(printf '%s\n' "$compose_env" | sed -n 's/^RUNOUT_PORT=//p')
    port=${port:-3000}
    image=$(printf '%s\n' "$compose_env" | sed -n 's/^RUNOUT_IMAGE=//p')
    unset compose_env
    valid_port "$port" || fail 'Set RUNOUT_PORT in .env.settings to a port from 1 to 65535.'
    if [ -n "$requested_port" ] && [ "$requested_port" != "$port" ]; then
        fail "This install uses port $port. Edit RUNOUT_PORT in .env.settings to change the saved setting."
    fi

    printf 'Runout files are in %s\n' "$install_dir"
    if [ -f "$install_dir/.images-prepared" ] && [ "$refresh_source" = false ]; then
        printf '%s\n' 'This install keeps its existing images. The upcoming runout upgrade command will handle upgrades.'
    fi
    if [ "$start" = false ]; then
        if [ ! -f "$install_dir/.images-prepared" ] && [ ! -f "$install_dir/.install-healthy" ]; then
            : > "$install_dir/.source-prepared"
        fi
        printf '%s\n' 'Run the installer again without --no-start to start Runout.'
        exit 0
    fi

    endpoint=$("$wrapper" port app 3000 2>/dev/null) || endpoint=
    if [ -z "$endpoint" ]; then
        probe_status=0
        curl --disable --silent --output /dev/null --noproxy '*' --connect-timeout 2 \
            --max-time 2 "http://127.0.0.1:$port/" || probe_status=$?
        # A refused connection is the expected result on an unused loopback port.
        [ "$probe_status" -eq 7 ] ||
            fail "Port $port is in use or unavailable. Free it or choose another RUNOUT_PORT in .env.settings."
    elif [ "$endpoint" != "127.0.0.1:$port" ]; then
        fail "Runout currently publishes $endpoint. Apply your saved port change with \"$wrapper\" up -d --no-build --pull never --wait."
    fi

    if [ ! -f "$install_dir/.images-prepared" ] || [ "$refresh_source" = true ]; then
        rm -f "$install_dir/.source-prepared"
        if [ -n "$image" ]; then
            "$wrapper" pull app || fail 'Could not pull the Runout image. Check RUNOUT_IMAGE and retry.'
        else
            "$wrapper" build app || fail 'Could not build the Runout image. Check the build output and retry.'
        fi
        if [ ! -f "$install_dir/.images-prepared" ]; then
            "$wrapper" pull db || fail 'Could not pull the database image. Check Docker registry access and retry.'
        fi
    fi

    if [ "$refresh_source" = true ]; then
        up_options='--force-recreate'
    else
        up_options='--no-recreate'
    fi
    if ! "$wrapper" up -d --no-build --pull never "$up_options" --wait --wait-timeout 240; then
        if [ "$preserved_prepared_install" = true ]; then
            printf 'Rebuild and recreate only the app from the installed source with:\n  "%s" build app\n  "%s" up -d --no-deps --no-build --pull never --force-recreate --wait --wait-timeout 240 app\n' \
                "$wrapper" "$wrapper" >&2
        else
            printf 'Check the service status and logs with "%s" ps and "%s" logs. Then retry the install.\n' \
                "$wrapper" "$wrapper" >&2
        fi
        exit 1
    fi
    endpoint=$("$wrapper" port app 3000) || fail 'Could not read the published Runout port. Check the service status.'
    [ "$endpoint" = "127.0.0.1:$port" ] ||
        fail "Runout currently publishes $endpoint. Apply your saved port change with \"$wrapper\" up -d --no-build --pull never --wait."
    : > "$install_dir/.images-prepared"
    : > "$install_dir/.install-healthy"
    printf 'Runout is available at http://localhost:%s\n' "$port"

    if setup_output=$("$wrapper" exec -T app bin/rails selfhost:setup_link 2>&1); then
        printf '%s\n' "$setup_output"
    else
        case "$setup_output" in
            *'selfhost: an account already exists.'*) ;;
            *)
                printf '%s\n' "$setup_output" >&2
                fail 'Could not create the first-account setup link. Check the output above and retry.'
                ;;
        esac
    fi
}

{
    install_runout "$@" </dev/null
}
