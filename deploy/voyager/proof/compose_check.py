#!/usr/bin/env python3
"""Checks an effective Compose configuration (docs/voyager-migration.md §4b) before a proof script acts on it.

Reads `docker compose ... config --format json` on stdin. Prints nothing on success; prints one line per problem
and exits 1 otherwise. Never prints environment values.

  compose_check.py --project NAME --root DIR [--port N] [--offline]
  compose_check.py --audit       (any instance, production's included: only that nothing publishes beyond 127.0.0.1)

--project  the compose project name it must have
--root     every bind mount and secret file must resolve (realpath) under this directory
--port     the one host port it may publish, on 127.0.0.1 only (never 3000)
--offline  no published port at all, and every network internal (no egress)
Without --offline, the networks allowed are db (internal), runout-net (external) and egress.
"""
import argparse
import json
import os
import sys

PRODUCTION_PORT = "3000"
ALLOWED_NETWORKS = {"db", "runout-net", "egress"}


def under(path, root):
    real = os.path.realpath(path)
    return real == root or real.startswith(root + os.sep)


def audit(config):
    problems = []
    for name, service in (config.get("services") or {}).items():
        for published in service.get("ports") or []:
            if published.get("host_ip") != "127.0.0.1":
                problems.append("service " + name + " publishes port " + str(published.get("published", "")) + " beyond 127.0.0.1")
    return problems


def check(config, project, root, port, offline):
    problems = []
    if config.get("name") != project:
        problems.append("project name is " + repr(config.get("name")) + ", expected " + repr(project))

    networks = config.get("networks") or {}
    for key, net in networks.items():
        net = net or {}
        if offline:
            if not net.get("internal"):
                problems.append("network " + key + " is not internal (offline instances have no egress)")
        else:
            if key not in ALLOWED_NETWORKS:
                problems.append("unexpected network " + key)
            if key == "db" and not net.get("internal"):
                problems.append("network db is not internal")

    for name, secret in (config.get("secrets") or {}).items():
        source = (secret or {}).get("file")
        if source and not under(source, root):
            problems.append("secret " + name + " is outside " + root)

    for name, service in (config.get("services") or {}).items():
        for volume in service.get("volumes") or []:
            if volume.get("type") == "bind" and not under(volume.get("source", ""), root):
                problems.append("service " + name + " mounts something outside " + root)
        for published in service.get("ports") or []:
            host_ip = published.get("host_ip")
            host_port = str(published.get("published", ""))
            if offline:
                problems.append("service " + name + " publishes a port (offline instances publish none)")
            elif host_ip != "127.0.0.1":
                problems.append("service " + name + " publishes beyond 127.0.0.1")
            elif host_port == PRODUCTION_PORT:
                problems.append("service " + name + " publishes production's port 3000")
            elif port is not None and host_port != str(port):
                problems.append("service " + name + " publishes port " + host_port + ", expected " + str(port))
        service_networks = service.get("networks") or {}
        for key in service_networks:
            if key not in networks:
                problems.append("service " + name + " joins an undeclared network " + key)
    return problems


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--audit", action="store_true")
    parser.add_argument("--project")
    parser.add_argument("--root")
    parser.add_argument("--port")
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
        problems = check(config, args.project, os.path.realpath(args.root), args.port, args.offline)
    for problem in problems:
        print(problem)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
