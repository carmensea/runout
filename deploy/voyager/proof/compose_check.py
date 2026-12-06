#!/usr/bin/env python3
"""Checks an effective Compose configuration (docs/voyager-migration.md §4b) before a proof script acts on it.

Reads `docker compose ... config --format json` on stdin. Prints nothing on success; prints one line per problem
and exits 1 otherwise. Never prints environment values.

  compose_check.py --project NAME --root DIR [--port N] [--networks a,b,c] [--offline]
  compose_check.py --audit       (any instance, production's included: only that nothing publishes beyond 127.0.0.1)

--project   the compose project name it must have
--root      every bind mount, secret, config and env_file must resolve (realpath) under this directory
--port      the one host port it may publish, on 127.0.0.1 only (never 3000)
--networks  the networks it may declare (default db,runout-net,egress); db must be internal
--offline   exactly one network, internal; nothing published; every image used as present (pull_policy never,
            no build)
Always refused: network_mode, host pid/ipc, privileged, named volumes with a non-default driver or driver
options, and external volumes.
"""
import argparse
import json
import os
import sys

from local_check import path as check_path

PRODUCTION_PORT = "3000"
DEFAULT_NETWORKS = "db,runout-net,egress"


def under(path, root):
    try:
        check_path(root, path)
    except (OSError, ValueError):
        return False
    return True


def audit(config):
    problems = []
    for name, service in (config.get("services") or {}).items():
        for published in service.get("ports") or []:
            if published.get("host_ip") not in ("127.0.0.1", "::1"):
                problems.append("service " + name + " publishes port " + str(published.get("published", "")) + " beyond loopback")
    return problems


def env_files(service):
    value = service.get("env_file")
    if value is None:
        return []
    if isinstance(value, (str, dict)):
        value = [value]
    paths = []
    for entry in value:
        paths.append(entry.get("path", "") if isinstance(entry, dict) else entry)
    return paths


def check(config, project, root, port, allowed_networks, offline):
    problems = []
    if config.get("name") != project:
        problems.append("project name is " + repr(config.get("name")) + ", expected " + repr(project))

    networks = config.get("networks") or {}
    if offline:
        if len(networks) != 1:
            problems.append("an offline instance has exactly one network, found " + str(len(networks)))
        for key, net in networks.items():
            if not (net or {}).get("internal"):
                problems.append("network " + key + " is not internal (offline instances have no egress)")
    else:
        for key, net in networks.items():
            if key not in allowed_networks:
                problems.append("unexpected network " + key)
            if (net or {}).get("external") and key != "runout-net":
                problems.append("unexpected external network " + key)
            if key == "db" and not (net or {}).get("internal"):
                problems.append("network " + key + " is not internal")

    for key, volume in (config.get("volumes") or {}).items():
        volume = volume or {}
        if volume.get("external"):
            problems.append("volume " + key + " is external")
        if volume.get("driver") not in (None, "local") or volume.get("driver_opts"):
            problems.append("volume " + key + " has a driver or driver options")

    for kind in ("secrets", "configs"):
        for name, item in (config.get(kind) or {}).items():
            item = item or {}
            if item.get("external"):
                problems.append(kind[:-1] + " " + name + " is external")
            source = item.get("file")
            if source and not under(source, root):
                problems.append(kind[:-1] + " " + name + " is outside " + root)

    services = config.get("services") or {}
    if project != "runout":
        allowed_services = {"app", "db"} if offline else {"app", "db", "backup"}
        if not {"app", "db"} <= services.keys() or services.keys() - allowed_services:
            problems.append("unexpected disposable services")
    for name, service in services.items():
        if project != "runout" and name == "app":
            # Only the job-runner mode (compose.yaml): nothing that could switch a provider on or add a credential.
            if (service.get("environment") or {}) not in ({}, {"SOLID_QUEUE_IN_PUMA": "fork"}):
                problems.append("app environment overrides the disposable env file")
            if root + "/runout.env" not in env_files(service):
                problems.append("app must read the disposable runout.env")
        if "network_mode" in service:
            problems.append("service " + name + " sets network_mode")
        for key in ("pid", "ipc"):
            if service.get(key) == "host":
                problems.append("service " + name + " shares the host's " + key)
        if service.get("privileged"):
            problems.append("service " + name + " is privileged")
        if offline:
            if service.get("pull_policy") != "never":
                problems.append("service " + name + " may pull its image (pull_policy must be never)")
            if service.get("build"):
                problems.append("service " + name + " builds an image")
        for path in env_files(service):
            if project != "runout" and path not in {os.path.join(root, file) for file in ("runout.env", "spotify.env", "backup.env")}:
                problems.append("unexpected disposable env_file")
            if not under(path, root):
                problems.append("service " + name + " reads an env_file outside " + root)
        volumes = service.get("volumes") or []
        if name == "db":
            db_binds = [v for v in volumes if v.get("target") == "/var/lib/postgresql"]
            if len(db_binds) != 1 or db_binds[0].get("type") != "bind" or db_binds[0].get("source") != root + "/postgres":
                problems.append("db does not bind the instance postgres directory")
        for volume in volumes:
            if volume.get("type") == "bind" and not under(volume.get("source", ""), root):
                problems.append("service " + name + " mounts something outside " + root)
        for published in service.get("ports") or []:
            host_ip = published.get("host_ip")
            host_port = str(published.get("published", ""))
            if offline:
                problems.append("service " + name + " publishes a port (offline instances publish none)")
            elif host_ip != "127.0.0.1":
                problems.append("service " + name + " publishes beyond 127.0.0.1")
            elif host_port == PRODUCTION_PORT and project != "runout":
                problems.append("service " + name + " publishes production's port 3000")
            elif port is not None and host_port != str(port):
                problems.append("service " + name + " publishes port " + host_port + ", expected " + str(port))
        for key in service.get("networks") or {}:
            if key not in networks:
                problems.append("service " + name + " joins an undeclared network " + key)
    return problems


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--audit", action="store_true")
    parser.add_argument("--project")
    parser.add_argument("--root")
    parser.add_argument("--port")
    parser.add_argument("--networks", default=DEFAULT_NETWORKS)
    parser.add_argument("--offline", action="store_true")
    args = parser.parse_args()
    try:
        config = json.load(sys.stdin)
    except ValueError:
        print("the compose configuration could not be read")
        return 1
    if args.audit:
        problems = audit(config)
    elif not args.project or not args.root:
        print("--project and --root are required")
        return 2
    else:
        allowed = set(n for n in args.networks.split(",") if n)
        if args.project == "runout":
            allowed.add("public")
        problems = check(config, args.project, args.root, args.port, allowed, args.offline)
    for problem in problems:
        print(problem)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
