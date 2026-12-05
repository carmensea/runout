#!/usr/bin/env python3
"""Live smoke tests against staging's loopback port (docs/voyager-migration.md §4b), synthetic accounts only.

Run by prove.sh as boss on Voyager. Reads the accounts smoke_seed.rb created (a 0600 file) and prints
PASS/FAIL lines without any name, marker, token or id. Exit 0 only if every check passes.

  smoke.py isolation <seed.json> [port]       every check below
  smoke.py send <seed.json> <user> <label> [timeout]   one synthetic scrobble; prints the HTTP code, or "no-answer"
  smoke.py total <seed.json> <user>            the user's play count (/api/plays?period=all)
"""
import hashlib
import http.client
import json
import os
import sys
import time

PORT = int(os.environ.get("SMOKE_PORT", "3001"))
BROWSER_HOST = "runout-staging.invalid"
ORIGIN = "https://" + BROWSER_HOST
INTERNAL_HOST = "runout-staging:3000"
COOKIE = "__Host-runout_session"
LB = "/api/listenbrainz/1"

FAILED = []


def check(ok, what):
    print(("PASS  " if ok else "FAIL  ") + what)
    if not ok:
        FAILED.append(what)
    return ok


def request(method, path, host=BROWSER_HOST, headers=None, body=None, timeout=20):
    """(status, body text); status 0 when nothing answered (timeout or refused)."""
    h = {"Host": host}
    h.update(headers or {})
    data = None
    if body is not None:
        data = body if isinstance(body, (bytes, str)) else json.dumps(body)
        h.setdefault("Content-Type", "application/json")
    try:
        conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=timeout)
        conn.request(method, path, body=data, headers=h)
        r = conn.getresponse()
        return r.status, r.read().decode("utf-8", "replace")
    except (OSError, http.client.HTTPException):
        return 0, ""


def as_user(u, same_origin=True):
    h = {"Cookie": f"{COOKIE}={u['session']}"}
    if same_origin:
        h.update({"Origin": ORIGIN, "X-Requested-With": "XMLHttpRequest"})
    return h


def get_json(u, path):
    status, text = request("GET", path, headers=as_user(u, same_origin=False))
    try:
        return status, json.loads(text) if text else None
    except ValueError:
        return status, None


def listen(track, artist, at):
    return {"listen_type": "single", "payload": [{"listened_at": at, "track_metadata": {
        "artist_name": artist, "track_name": track, "release_name": artist + " LP",
        "additional_info": {"submission_client": "Runout proof", "submission_client_version": "1", "duration_ms": 200000}}}]}


def submit(u, body, timeout=20, token=None):
    h = {"Authorization": "Token " + (token or u["nav_token"]), "Content-Type": "application/json"}
    return request("POST", LB + "/submit-listens", host=INTERNAL_HOST, headers=h, body=body, timeout=timeout)[0]


def total(u):
    status, j = get_json(u, "/api/plays?period=all")
    return j.get("total") if status == 200 and isinstance(j, dict) else None


def wait_total(u, want, limit=180):
    deadline = time.time() + limit
    while time.time() < deadline:
        if total(u) == want:
            return True
        time.sleep(5)
    return False


def track_key(u, query):
    status, j = get_json(u, "/api/search?q=" + query)
    tracks = (j or {}).get("tracks") or []
    return tracks[0]["id"] if status == 200 and tracks else None


def isolation(seed):
    a, b = seed["users"]
    shared = seed["shared"]
    base = int(time.time()) - 86400 * 2

    # 1. Unauthenticated calls.
    for path in ["/api/overview", "/api/plays?period=all", "/api/search?q=x", "/api/calendar", "/api/memories",
                 "/api/listening-sources", "/api/reviews", "/api/import", "/api/sync", "/api/tracks/t1"]:
        status, _ = request("GET", path)
        check(status == 401, f"unauthenticated GET {path} is 401 (got {status})")

    # 2. Plays through each account's own token: two of its own and the shared song; a resend is the same play.
    for u, offset in ((a, 0), (b, 600)):
        bodies = [listen(u["marker"] + " Song", u["marker"] + " Band", base + offset),
                  listen(u["marker"] + " Other", u["marker"] + " Band", base + offset + 300),
                  listen("Shared Song", shared + " Band", base + offset + 900)]
        codes = [submit(u, body) for body in bodies]
        check(codes == [200, 200, 200], f"user {u['index']}: three synthetic scrobbles accepted with its own token")
        check(wait_total(u, 3), f"user {u['index']}: three plays processed")
        check(submit(u, bodies[0]) == 200, f"user {u['index']}: the resend accepted")
        time.sleep(20)
        check(total(u) == 3, f"user {u['index']}: the resend is ingested once (still three plays)")
    check(total(a) == 3 and total(b) == 3, "each account's token wrote only into its own account")
    check(submit(a, listen("x", "y", base), token="rnt_not_a_token") == 401, "an unknown Navidrome token is 401")

    # 3. Memories through the web API, one on the account's own song and one on the shared song.
    keys = {}
    for u in (a, b):
        own, sh = track_key(u, u["marker"]), track_key(u, "Shared")
        keys[u["index"]] = (own, sh)
        ids = []
        for key in (own, sh):
            status, text = request("POST", "/api/memories", headers=as_user(u),
                                   body={"song": key, "body": u["marker"] + " memory text"})
            ids.append(json.loads(text)["id"] if status == 201 else None)
        u["memories"] = ids
        check(own and sh and None not in ids, f"user {u['index']}: two memories written")
    check(keys[0][1] == keys[1][1], "the shared song is one catalogue song for both accounts")

    # 4. CSRF and origin checks on a write.
    status, _ = request("POST", "/api/memories", headers=as_user(a, same_origin=False), body={"song": keys[0][0], "body": "x"})
    check(status == 403, f"a write without Origin is 403 (got {status})")
    h = as_user(a)
    h["Origin"] = "https://evil.invalid"
    status, _ = request("POST", "/api/memories", headers=h, body={"song": keys[0][0], "body": "x"})
    check(status == 403, f"a write from another origin is 403 (got {status})")
    h = as_user(a)
    del h["X-Requested-With"]
    status, _ = request("POST", "/api/memories", headers=h, body={"song": keys[0][0], "body": "x"})
    check(status == 403, f"a write without X-Requested-With is 403 (got {status})")
    status, j = get_json(a, "/api/memories")
    check(status == 200 and json.dumps(j).count(" memory text") == 2, "refused writes stored nothing")

    # 5. Every user-scoped route, as each account: only its own data.
    for me, other in ((a, b), (b, a)):
        own, sh = keys[me["index"]]
        other_own = keys[other["index"]][0]
        paths = ["/api/connection", "/api/session", "/api/overview", "/api/search?q=Song", "/api/search?q=" + other["marker"],
                 "/api/calendar", "/api/plays?period=all", "/api/on-this-day?date=" + time.strftime("%Y-%m-%d", time.gmtime(base)), "/api/loved-tracks", "/api/import", "/api/sync",
                 "/api/reviews", "/api/listening-sources", "/api/listening-sources/reviews", "/api/memories", "/api/memories?q=memory",
                 f"/api/tracks/{own}", f"/api/tracks/{sh}", f"/api/tracks/{other_own}", "/api/catalogue/reviews"]
        leaks = []
        for path in paths:
            status, text = request("GET", path, headers=as_user(me, same_origin=False))
            if status not in (200, 404):
                leaks.append(f"{path} status {status}")
            if other["marker"] in text and other["marker"] not in path and path != f"/api/tracks/{other_own}":
                leaks.append(path)
            if other["marker"] + " memory" in text:
                leaks.append(path + " (memory)")
        check(not leaks, f"user {me['index']}: {len(paths)} user-scoped routes show only its own data" + (f" ({len(leaks)} problems)" if leaks else ""))
        status, j = get_json(me, "/api/search?q=" + other["marker"])
        found = [t for t in (j or {}).get("tracks") or [] if other["marker"] in json.dumps(t)]
        check(status == 200 and not found, f"user {me['index']}: searching for the other's songs finds none of them")
        status, j = get_json(me, f"/api/tracks/{sh}")
        check(status == 200 and [m["id"] for m in j.get("memories", [])] == [me["memories"][1]], f"user {me['index']}: the shared song shows only its own memory")
        status, j = get_json(me, f"/api/tracks/{other_own}")
        check(status == 200 and j.get("memories") == [] and (j.get("plays") or {}).get("total") == 0,
              f"user {me['index']}: the other's song shows no plays and no memories")
        status, j = get_json(me, "/api/listening-sources/reviews")
        check(status == 200 and [i["id"] for i in j.get("items", [])] == [me["review_id"]], f"user {me['index']}: its review queue holds only its own item")

    # 6. The other account's rows, by id, are 404 on every write.
    for me, other in ((a, b), (b, a)):
        results = [
            request("PATCH", f"/api/memories/{other['memories'][0]}", headers=as_user(me), body={"body": "changed"})[0],
            request("DELETE", f"/api/memories/{other['memories'][0]}", headers=as_user(me))[0],
            request("POST", f"/api/listening-sources/reviews/{other['review_id']}/separate", headers=as_user(me), body={})[0],
            request("DELETE", f"/api/sessions/{other['session_id']}", headers=as_user(me))[0],
        ]
        # /api/sessions is a passkey-era route: 404 while the switch is off, 404 for another's session when on.
        check(results == [404, 404, 404, 404], f"user {me['index']}: the other's memory, review item and session are 404 on every write ({results})")
    for u in (a, b):
        status, j = get_json(u, "/api/memories")
        check(status == 200 and json.dumps(j).count(" memory text") == 2, f"user {u['index']}: memories unchanged after the other's attempts")

    # 7. Host authorization.
    status, _ = request("GET", "/", host="evil.invalid")
    check(status == 403, f"an unknown Host is refused (/: {status})")
    status, _ = request("GET", "/api/overview", host="evil.invalid", headers=as_user(a, same_origin=False))
    check(status == 403, f"an unknown Host is refused (/api/overview: {status})")
    for path, want in (("/up", 200), ("/", 403), ("/api/overview", 403), ("/api/connection", 403)):
        status, _ = request("GET", path, host=INTERNAL_HOST)
        check(status == want, f"internal hostname: GET {path} is {want} (got {status})")
    status, text = request("GET", LB + "/validate-token", host=INTERNAL_HOST, headers={"Authorization": "Token " + a["nav_token"]})
    check(status == 200 and '"valid":true' in text.replace(" ", ""), f"internal hostname: validate-token answers (got {status})")
    status, _ = request("GET", LB + "/validate-token", headers={"Authorization": "Token " + a["nav_token"]})
    check(status == 404, f"the ListenBrainz API under the browser hostname is 404 (got {status})")

    # 8. Passkeys and recovery follow RUNOUT_PASSKEYS_ENABLED (off on staging: 404).
    for method, path in (("POST", "/api/auth/passkey/options"), ("POST", "/api/auth/passkey"), ("POST", "/api/auth/recovery"),
                         ("GET", "/api/auth/link/x"), ("GET", "/api/passkeys"), ("POST", "/api/recovery-codes"), ("GET", "/api/sessions"),
                         ("GET", "/api/session")):
        status, _ = request(method, path, headers=as_user(a), body={} if method == "POST" else None)
        check(status == 404, f"passkeys off: {method} {path} is 404 (got {status})")


def send(seed, idx, label, timeout):
    u = seed["users"][int(idx)]
    at = int(os.environ.get("SMOKE_EPOCH") or time.time()) - 3600 - int(hashlib.sha256(label.encode()).hexdigest()[:4], 16)
    code = submit(u, listen(u["marker"] + " Recovery " + label, u["marker"] + " Band", at), timeout=float(timeout))
    print(code if code else "no-answer")


def main():
    global PORT
    if len(sys.argv) < 3:
        print(__doc__, file=sys.stderr)
        sys.exit(2)
    seed = json.load(open(sys.argv[2]))
    cmd = sys.argv[1]
    if cmd == "isolation":
        if len(sys.argv) > 3:
            PORT = int(sys.argv[3])
        isolation(seed)
        print(f"RESULT: {'PASS' if not FAILED else 'FAIL'} ({len(FAILED)} failed)")
        sys.exit(1 if FAILED else 0)
    elif cmd == "send":
        send(seed, sys.argv[3], sys.argv[4], sys.argv[5] if len(sys.argv) > 5 else "20")
    elif cmd == "total":
        print(total(seed["users"][int(sys.argv[3])]))
    else:
        print(__doc__, file=sys.stderr)
        sys.exit(2)


if __name__ == "__main__":
    main()
