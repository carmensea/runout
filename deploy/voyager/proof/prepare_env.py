#!/usr/bin/env python3
"""Secret and configuration files for prepare.sh (docs/voyager-migration.md §2.3). Never prints a value.

  prepare_env.py runout-env <dest> <db_password file> <origin>   < Railway variables JSON
  prepare_env.py spotify-env <dest> <origin>                     < Railway variables JSON
  prepare_env.py password <dest>
  prepare_env.py check-runout-env <path> <db_password file> <origin>
  prepare_env.py check-spotify-env <path> <origin>
  prepare_env.py check-password <path>
  prepare_env.py switches                                        < Railway variables JSON
  prepare_env.py conf <dest> KEY=VALUE...

Secret files are published once: written to a fresh private file in the same directory, then linked into
place, which fails if the destination exists (a rerun never replaces, a symlink is never followed). Values
must be plain tokens (letters, digits and _ + / = . : @ , -), so Compose's dotenv parsing can't change them.
Errors name variables, never values.
"""
import json
import os
import re
import secrets
import sys
import tempfile

SAFE = re.compile(r"^[A-Za-z0-9_+/=.:@,-]+$")
KEYS = ["SECRET_KEY_BASE", "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY", "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY",
        "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT"]
LASTFM = ["LASTFM_API_KEY", "LASTFM_SHARED_SECRET", "LASTFM_ALLOWED_USERNAME"]
SWITCHES = ["SPOTIFY_INGESTION_ENABLED", "LISTENBRAINZ_INGESTION_ENABLED", "NAVIDROME_INGESTION_ENABLED",
            "LASTFM_HISTORY_STORAGE_ENABLED", "METADATA_ENRICHMENT_ENABLED", "RUNOUT_PASSKEYS_ENABLED",
            "CATALOGUE_DECISIONS_ENABLED"]
SPOTIFY = ["SPOTIFY_CLIENT_ID", "SPOTIFY_CLIENT_SECRET"]
CONF_VALUE = re.compile(r"^[A-Za-z0-9_+/=.:@, -]*$")


class Refused(Exception):
    pass


def safe(name, value):
    if not isinstance(value, str) or not SAFE.match(value):
        raise Refused(f"{name} is missing or holds characters outside the allowed set")
    return value


def plain_dir(path):
    parent = os.path.dirname(os.path.abspath(path))
    if os.path.islink(parent) or os.path.realpath(parent) != parent or not os.path.isdir(parent):
        raise Refused(f"{parent} is not a plain directory")
    return parent


def publish(dest, text, replace=False):
    """Writes text to dest, mode 0600. Without replace, an existing dest is an error and is left alone."""
    parent = plain_dir(dest)
    fd, tmp = tempfile.mkstemp(prefix="." + os.path.basename(dest) + ".", dir=parent)
    try:
        with os.fdopen(fd, "w") as f:
            f.write(text)
            f.flush()
            os.fsync(f.fileno())
        os.chmod(tmp, 0o600)
        if replace:
            if os.path.islink(dest):
                raise Refused(f"{dest} is a link")
            os.replace(tmp, dest)
            tmp = None
        else:
            try:
                os.link(tmp, dest)
            except FileExistsError:
                raise Refused(f"{dest} exists already: kept as it is")
    finally:
        if tmp is not None:
            os.unlink(tmp)


def read_env(path):
    if os.path.islink(path) or not os.path.isfile(path):
        raise Refused(f"{path} is missing or not a regular file")
    if os.stat(path).st_mode & 0o077:
        raise Refused(f"{path} is readable by others")
    env, seen = {}, set()
    with open(path) as f:
        for n, line in enumerate(f, 1):
            line = line.rstrip("\n")
            if not line or line.startswith("#"):
                continue
            name, sep, value = line.partition("=")
            if not sep or not re.match(r"^[A-Z][A-Z0-9_]*$", name):
                raise Refused(f"{path} line {n} is not NAME=value")
            if name in seen:
                raise Refused(f"{path} sets {name} twice")
            seen.add(name)
            env[name] = safe(name, value)
    return env


def runout_env(dest, pw_file, origin, variables):
    password = check_password(pw_file)
    safe("APP_ORIGIN", origin)
    lines = [f"{k}={safe(k, variables.get(k))}" for k in KEYS + LASTFM]
    lines += [f"DATABASE_URL=postgres://runout:{password}@db:5432/runout",
              f"QUEUE_DATABASE_URL=postgres://runout:{password}@db:5432/runout_queue",
              f"APP_ORIGIN={origin}"]
    lines += [f"{k}=false" for k in SWITCHES]
    publish(dest, "\n".join(lines) + "\n")
    check_runout_env(dest, pw_file, origin)


def check_runout_env(path, pw_file, origin):
    env = read_env(path)
    password = check_password(pw_file)
    missing = [k for k in KEYS + LASTFM + ["DATABASE_URL", "QUEUE_DATABASE_URL", "APP_ORIGIN"] if not env.get(k)]
    if missing:
        raise Refused(f"{path} lacks " + ", ".join(missing))
    if len({env[k] for k in KEYS}) != len(KEYS):
        raise Refused(f"{path}: the secret key base and the three encryption values must differ")
    expected = {"DATABASE_URL": f"postgres://runout:{password}@db:5432/runout",
                "QUEUE_DATABASE_URL": f"postgres://runout:{password}@db:5432/runout_queue", "APP_ORIGIN": origin}
    wrong = [k for k, v in expected.items() if env.get(k) != v]
    if wrong:
        raise Refused(f"{path} does not point at this instance (local database, saved password, Tailscale origin): " + ", ".join(wrong))
    on = [k for k in SWITCHES if env.get(k) != "false"]
    if on:
        raise Refused(f"{path} must set these to false: " + ", ".join(on))
    creds = [k for k in env if k.startswith("SPOTIFY_") and k != "SPOTIFY_INGESTION_ENABLED"]
    if creds:
        raise Refused(f"{path} must hold no Spotify credentials (they wait for C7): " + ", ".join(creds))


def spotify_env(dest, origin, variables):
    safe("SPOTIFY_REDIRECT_URI", origin + "/api/auth/spotify/callback")
    lines = [f"{k}={safe(k, variables.get(k))}" for k in SPOTIFY]
    lines += [f"SPOTIFY_REDIRECT_URI={origin}/api/auth/spotify/callback", "SPOTIFY_INGESTION_ENABLED=true"]
    publish(dest, "\n".join(lines) + "\n")
    check_spotify_env(dest, origin)


def check_spotify_env(path, origin):
    env = read_env(path)
    missing = [k for k in SPOTIFY if not env.get(k)]
    if missing:
        raise Refused(f"{path} lacks " + ", ".join(missing))
    if env.get("SPOTIFY_REDIRECT_URI") != origin + "/api/auth/spotify/callback":
        raise Refused(f"{path}: SPOTIFY_REDIRECT_URI is not this host's callback")
    if env.get("SPOTIFY_INGESTION_ENABLED") != "true":
        raise Refused(f"{path}: SPOTIFY_INGESTION_ENABLED must be true (C7 switches Voyager's polling on with it)")
    extra = sorted(set(env) - set(SPOTIFY) - {"SPOTIFY_REDIRECT_URI", "SPOTIFY_INGESTION_ENABLED"})
    if extra:
        raise Refused(f"{path} holds other names: " + ", ".join(extra))


def password(dest):
    publish(dest, secrets.token_hex(32))
    check_password(dest)


def check_password(path):
    if os.path.islink(path) or not os.path.isfile(path) or os.stat(path).st_mode & 0o077:
        raise Refused(f"{path} is missing, a link, or readable by others")
    with open(path) as f:
        value = f.read()
    if not re.match(r"^[0-9a-f]{64}$", value):
        raise Refused(f"{path} is not a 64-character hex password (an interrupted write?)")
    return value


def switches(variables):
    out = []
    for k in SWITCHES:
        v = variables.get(k)
        out.append(f"{k}={v if v in ('true', 'false') else ('unset' if v is None else 'set')}")
    print(" ".join(out))


def conf(dest, pairs):
    lines = []
    for pair in pairs:
        name, sep, value = pair.partition("=")
        if not sep or not re.match(r"^[A-Z][A-Z0-9_]*$", name) or not CONF_VALUE.match(value):
            raise Refused(f"cutover.conf: {name or pair!r} is not a plain NAME=value")
        lines.append(f"{name}='{value}'")
    publish(dest, "\n".join(lines) + "\n", replace=True)


def variables_from_stdin():
    try:
        v = json.load(sys.stdin)
    except ValueError:
        raise Refused("Railway's variables are not JSON")
    if not isinstance(v, dict):
        raise Refused("Railway's variables are not an object")
    return v


def main(argv):
    cmd, args = argv[1], argv[2:]
    if cmd == "runout-env":
        runout_env(args[0], args[1], args[2], variables_from_stdin())
    elif cmd == "spotify-env":
        spotify_env(args[0], args[1], variables_from_stdin())
    elif cmd == "password":
        password(args[0])
    elif cmd == "check-runout-env":
        check_runout_env(args[0], args[1], args[2])
    elif cmd == "check-spotify-env":
        check_spotify_env(args[0], args[1])
    elif cmd == "check-password":
        check_password(args[0])
    elif cmd == "switches":
        switches(variables_from_stdin())
    elif cmd == "conf":
        conf(args[0], args[1:])
    else:
        raise Refused(f"unknown command {cmd}")


if __name__ == "__main__":
    try:
        main(sys.argv)
    except (Refused, IndexError) as e:
        print(f"REFUSED: {e}", file=sys.stderr)
        sys.exit(1)
