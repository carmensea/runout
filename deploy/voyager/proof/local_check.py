#!/usr/bin/env python3
"""Validate local targeting inputs without printing their contents."""
import json
import os
import re
import stat
import sys


def path(root, candidate):
    if (not os.path.isabs(root) or os.path.realpath(root) != root
            or os.path.realpath(candidate) != candidate
            or os.path.commonpath((root, candidate)) != root):
        raise ValueError("noncanonical or out-of-root path")

    anchor = root
    while not os.path.exists(anchor):
        anchor = os.path.dirname(anchor)
    device = os.stat(anchor).st_dev
    current = candidate
    while current != anchor:
        try:
            info = os.lstat(current)
        except FileNotFoundError:
            pass
        else:
            if info.st_dev != device or stat.S_ISLNK(info.st_mode):
                raise ValueError("different filesystem or symbolic link")
            if not (stat.S_ISDIR(info.st_mode) or (stat.S_ISREG(info.st_mode) and info.st_nlink == 1)):
                raise ValueError("unexpected file type")
        current = os.path.dirname(current)
    with open("/proc/self/mountinfo", encoding="utf-8") as mounts:
        for line in mounts:
            mount = re.sub(r"\\([0-7]{3})", lambda m: chr(int(m[1], 8)), line.split()[4])
            if mount != "/srv/services" and (mount == root or mount.startswith(root + "/")
                    or (mount.startswith("/srv/services/") and root.startswith(mount + "/"))) and (
                mount == candidate or mount.startswith(candidate + "/") or candidate.startswith(mount + "/")
            ):
                raise ValueError("unexpected nested mount")


def proof_keys(filename):
    info = os.lstat(filename)
    if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or stat.S_IMODE(info.st_mode) != 0o600:
        raise ValueError("unsafe keys file")
    keys = {
        "SECRET_KEY_BASE": 128,
        "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY": 64,
        "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY": 64,
        "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT": 64,
    }
    with open(filename, encoding="utf-8") as source:
        for line in source.read().splitlines():
            key, sep, value = line.partition("=")
            if not sep or key not in keys or not re.fullmatch(r"[0-9a-f]{%d}" % keys.pop(key), value):
                raise ValueError("invalid proof key")
    if keys:
        raise ValueError("missing proof keys")


def clean_slate(root, staging):
    path(root, root)
    path(staging, staging)
    if os.path.lexists(staging) or (os.path.exists(root) and set(os.listdir(root)) - {"prove.lock"}):
        raise ValueError("pre-existing proof or staging files")


def railway(directory, expected, environment):
    path(directory, directory)
    config = os.path.expanduser("~/.railway/config.json")
    try:
        with open(config, encoding="utf-8") as source:
            projects = json.load(source).get("projects", {})
    except FileNotFoundError:
        projects = {}
    matched = None
    for key, link in projects.items():
        key = os.path.realpath(key)
        if os.path.commonpath((key, directory)) == key:
            if not expected or link["project"] != expected or (environment and link.get("environment") != environment):
                raise ValueError("unexpected Railway ancestor link")
            if key == directory:
                matched = link
    if expected and not matched:
        raise ValueError("missing direct Railway link")
    if matched:
        print(matched.get("environment") or "")


def disposable_env(directory, origin, navidrome, *switches):
    env = {}
    with open(directory + "/runout.env", encoding="utf-8") as source:
        lines = source.read().splitlines()
    for line in lines:
        key, sep, value = line.partition("=")
        if not sep or key in env:
            raise ValueError("invalid environment entry")
        env[key] = value
    with open(directory + "/secrets/db_password", encoding="utf-8") as source:
        password = source.read()
    if not re.fullmatch(r"[a-f0-9]{64}", password):
        raise ValueError("invalid generated password")
    expected = dict.fromkeys(switches, "false")
    expected.update(
        DATABASE_URL=f"postgres://runout:{password}@db:5432/runout",
        QUEUE_DATABASE_URL=f"postgres://runout:{password}@db:5432/runout_queue",
        APP_ORIGIN=origin,
        NAVIDROME_INGESTION_ENABLED=env.get("NAVIDROME_INGESTION_ENABLED") if navidrome == "either" else navidrome,
    )
    if expected["NAVIDROME_INGESTION_ENABLED"] not in {"true", "false"}:
        raise ValueError("invalid Navidrome switch")
    if origin == "https://runout-proof.invalid":
        expected["RUNOUT_PROOF"] = "1"
    keys = ("SECRET_KEY_BASE", "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY",
            "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY", "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT")
    if origin == "https://runout-offline.invalid":
        # The offline file may have the reviewed four keys after the egress test.
        present = [key for key in keys if key in env]
        if present and tuple(present) != keys:
            raise ValueError("incomplete offline key set")
        for key in present:
            if not env.pop(key):
                raise ValueError("empty offline key")
        keys = ()
    for key in keys:
        if not re.fullmatch(r"[a-f0-9]{128}" if key == "SECRET_KEY_BASE" else r"[a-f0-9]{64}", env.pop(key, "")):
            raise ValueError("invalid generated key")
    if env != expected:
        raise ValueError("unexpected disposable environment")


def compose_file(filename):
    import yaml

    def check(node):
        if isinstance(node, dict):
            if {"include", "extends"} & node.keys():
                raise ValueError("external Compose files are unsupported")
            for value in node.values():
                check(value)
        elif isinstance(node, list):
            for value in node:
                check(value)

    with open(filename, encoding="utf-8") as source:
        check(yaml.safe_load(source))


if __name__ == "__main__":
    try:
        mode, *args = sys.argv[1:]
        {"path": path, "railway": railway, "env": disposable_env, "compose": compose_file, "keys": proof_keys, "clean-slate": clean_slate}[mode](*args)
    except (OSError, KeyError, ValueError, TypeError, AttributeError, RecursionError):
        sys.exit("REFUSED: local " + mode + " validation failed")
