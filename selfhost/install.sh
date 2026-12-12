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
    docker info >/dev/null 2>&1 ||
        fail 'Start Docker and check that your user can run docker info, then retry.'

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
    if [ ! -d "$source" ]; then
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
                cp -p selfhost/compose.yaml selfhost/configure.sh selfhost/install.sh \
                    selfhost/runout-helper.sh "$lock/source/selfhost"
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
        mv "$lock/source" "$source"
    fi

    RUNOUT_PORT="$requested_port" sh "$source/selfhost/configure.sh" "$install_dir" ||
        fail 'Could not configure Runout. Check the settings files, openssl and directory permissions, then retry.'

    wrapper="$install_dir/runout"
    write_wrapper() {
        printf '%s\n' '#!/bin/sh'
        if [ "$1" = v2 ]; then
            printf '%s\n' '# runout-wrapper v2'
        fi
        cat <<'WRAPPER'
set -eu
RUNOUT_INSTALL_DIR=$(CDPATH= cd -P "$(dirname "$0")" && pwd -P)
export RUNOUT_INSTALL_DIR
WRAPPER
        if [ "$1" = v2 ]; then
            cat <<'WRAPPER'
case "${1:-}" in
    upgrade|rollback|backup|status|uninstall)
        exec sh "$RUNOUT_INSTALL_DIR/source/selfhost/runout-helper.sh" "$@"
        ;;
esac
WRAPPER
        fi
        cat <<'WRAPPER'
# Use the project, port and image saved for this installation.
unset COMPOSE_PROJECT_NAME RUNOUT_PROJECT RUNOUT_PORT RUNOUT_IMAGE
cd "$RUNOUT_INSTALL_DIR"
exec docker compose -f "$RUNOUT_INSTALL_DIR/source/selfhost/compose.yaml" \
    --env-file "$RUNOUT_INSTALL_DIR/.env.settings" --env-file "$RUNOUT_INSTALL_DIR/.env.secrets" "$@"
WRAPPER
    }

    write_wrapper v1 > "$lock/runout-v1"
    write_wrapper v2 > "$lock/runout"
    replace_wrapper=false
    if [ ! -e "$wrapper" ] && [ ! -L "$wrapper" ]; then
        replace_wrapper=true
    elif [ ! -L "$wrapper" ] && [ -f "$wrapper" ]; then
        if cmp -s "$lock/runout-v1" "$wrapper"; then
            replace_wrapper=true
        elif ! cmp -s "$lock/runout" "$wrapper"; then
            printf '%s\n' 'To get the new wrapper, move your edited runout wrapper aside and rerun the installer.'
        fi
    fi
    if [ "$replace_wrapper" = true ] && [ ! -f "$source/selfhost/runout-helper.sh" ]; then
        if [ -n "$checkout" ]; then
            cp -p "$checkout/selfhost/runout-helper.sh" "$lock/runout-helper.sh"
        else
            # Older installs already have source. Retrieve only the helper from the selected ref.
            mkdir -p "$lock/helper"
            if [ ! -f "$lock/source.tar.gz" ]; then
                curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
                    --output "$lock/source.tar.gz" "https://codeload.github.com/carmensea/runout/tar.gz/$ref" ||
                    fail 'Could not download the Runout helper. Check the ref and your connection, then retry.'
            fi
            tar -xzf "$lock/source.tar.gz" --strip-components 1 -C "$lock/helper" ||
                fail 'Could not unpack the Runout helper.'
            [ -f "$lock/helper/selfhost/runout-helper.sh" ] ||
                fail 'Choose a source ref that includes selfhost/runout-helper.sh.'
            mv "$lock/helper/selfhost/runout-helper.sh" "$lock/runout-helper.sh"
        fi
        mv "$lock/runout-helper.sh" "$source/selfhost/runout-helper.sh"
    fi
    if [ "$replace_wrapper" = true ]; then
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
    if [ -f "$install_dir/.images-prepared" ]; then
        printf '%s\n' 'This install keeps its existing images. Use runout upgrade to update them.'
    fi
    if [ "$start" = false ]; then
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

    if [ ! -f "$install_dir/.images-prepared" ]; then
        app_container=$("$wrapper" ps --all --quiet app) || fail 'Could not check for an existing Runout container.'
        if [ -z "$app_container" ]; then
            if [ -n "$image" ]; then
                "$wrapper" pull app || fail 'Could not pull the Runout image. Check RUNOUT_IMAGE and retry.'
            else
                "$wrapper" build app || fail 'Could not build the Runout image. Check the build output and retry.'
            fi
            "$wrapper" pull db || fail 'Could not pull the database image. Check Docker registry access and retry.'
        else
            printf '%s\n' 'This install keeps its existing images. Use runout upgrade to update them.'
        fi
        : > "$install_dir/.images-prepared"
    fi

    if ! "$wrapper" up -d --no-build --pull never --no-recreate --wait --wait-timeout 240; then
        printf 'Check the service status and logs with "%s" ps and "%s" logs. Then retry the install.\n' \
            "$wrapper" "$wrapper" >&2
        exit 1
    fi
    endpoint=$("$wrapper" port app 3000) || fail 'Could not read the published Runout port. Check the service status.'
    [ "$endpoint" = "127.0.0.1:$port" ] ||
        fail "Runout currently publishes $endpoint. Apply your saved port change with \"$wrapper\" up -d --no-build --pull never --wait."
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
