#!/bin/sh
set -eu
umask 077

selfhost=$(CDPATH= cd -P "$(dirname "$0")" && pwd -P)
install=
port=
while [ "$#" -gt 0 ]; do
    case "$1" in
        --dir)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' '--dir needs a value.' >&2; exit 2; }
            install=$2
            shift 2
            ;;
        --port)
            [ "$#" -ge 2 ] && [ -n "$2" ] || { printf '%s\n' '--port needs a value.' >&2; exit 2; }
            port=$2
            shift 2
            ;;
        *) printf 'Usage: %s [--dir DIRECTORY] [--port PORT]\n' "$0" >&2; exit 2 ;;
    esac
done

scratch=
if [ -z "$install" ]; then
    scratch=$(mktemp -d "${TMPDIR:-/tmp}/runout-image.XXXXXXXX")
    install="$scratch/install"
fi
if [ -e "$install" ] || [ -L "$install" ]; then
    printf 'Refusing to use existing install directory: %s\n' "$install" >&2
    exit 1
fi
if [ -z "$port" ]; then
    port=$(ruby -rsocket -e 'socket = TCPServer.new("127.0.0.1", 0); print socket.addr[1]; socket.close')
fi

image=
cleanup() {
    if [ -x "$install/runout" ]; then
        "$install/runout" down --volumes --remove-orphans >/dev/null 2>&1 || true
    fi
    if [ -z "$image" ] && [ -f "$install/.env.settings" ]; then
        cleanup_project=$(sed -n 's/^RUNOUT_PROJECT=//p' "$install/.env.settings")
        if [ -n "$cleanup_project" ]; then
            image="${cleanup_project}-app:local"
        fi
    fi
    if [ -n "$image" ]; then
        docker image rm "$image" >/dev/null 2>&1 || true
    fi
    rm -rf "$install"
    if [ -n "$scratch" ]; then
        rmdir "$scratch" 2>/dev/null || true
    fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

sh "$selfhost/install.sh" --dir "$install" --port "$port"
project=$(sed -n 's/^RUNOUT_PROJECT=//p' "$install/.env.settings")
[ -n "$project" ] || { printf '%s\n' 'The install did not save a project name.' >&2; exit 1; }
image="${project}-app:local"

curl --fail --silent --show-error --noproxy '*' "http://127.0.0.1:$port/up" >/dev/null
curl --fail --silent --show-error --noproxy '*' "http://127.0.0.1:$port/" >/dev/null
"$install/runout" exec -T app sh -c '
    test "$(id -un)" = rails &&
    test -r /rails/config/application.rb &&
    test -r /rails/public && test -x /rails/public &&
    test -r /rails/frontend/index.html &&
    ! ( : > /rails/.runout-write-test ) 2>/dev/null &&
    test -w /rails/tmp && test -w /rails/log && test -w /rails/storage
'
[ -n "$(find "$install/.env.settings" -type f -perm 0600)" ] || { printf '%s\n' '.env.settings mode is not 0600.' >&2; exit 1; }
[ -n "$(find "$install/.env.secrets" -type f -perm 0600)" ] || { printf '%s\n' '.env.secrets mode is not 0600.' >&2; exit 1; }

printf '%s\n' 'self-host image checks passed'
