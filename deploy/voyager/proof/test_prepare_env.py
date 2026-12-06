import io
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
TOOL = os.path.join(HERE, "prepare_env.py")

VARS = {
    "SECRET_KEY_BASE": "a" * 64, "ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY": "b" * 32,
    "ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY": "c" * 32, "ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT": "d" * 32,
    "LASTFM_API_KEY": "e" * 32, "LASTFM_SHARED_SECRET": "f" * 32, "LASTFM_ALLOWED_USERNAME": "someone",
    "SPOTIFY_CLIENT_ID": "1" * 32, "SPOTIFY_CLIENT_SECRET": "2" * 32, "SPOTIFY_INGESTION_ENABLED": "true",
    "RUNOUT_PASSKEYS_ENABLED": "sekrit-looking",
}
ORIGIN = "https://voyager.example.ts.net"


def run(*args, stdin=None):
    return subprocess.run([sys.executable, TOOL, *args], input=stdin, capture_output=True, text=True)


class PrepareEnvTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = os.path.realpath(self.tmp.name)
        self.pw = os.path.join(self.dir, "db_password")

    def tearDown(self):
        self.tmp.cleanup()

    def path(self, name):
        return os.path.join(self.dir, name)

    def test_password_once_then_kept(self):
        self.assertEqual(run("password", self.pw).returncode, 0)
        first = open(self.pw).read()
        self.assertRegex(first, r"^[0-9a-f]{64}$")
        self.assertEqual(stat.S_IMODE(os.stat(self.pw).st_mode), 0o600)
        again = run("password", self.pw)
        self.assertNotEqual(again.returncode, 0)
        self.assertEqual(open(self.pw).read(), first)

    def test_partial_password_refused(self):
        with open(self.pw, "w") as f:
            f.write("abc")
        os.chmod(self.pw, 0o600)
        self.assertNotEqual(run("check-password", self.pw).returncode, 0)

    def test_runout_env_all_off_no_secret_printed(self):
        run("password", self.pw)
        dest = self.path("runout.env")
        r = run("runout-env", dest, self.pw, ORIGIN, stdin=json.dumps(VARS))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout + r.stderr, "")
        text = open(dest).read()
        self.assertIn("SPOTIFY_INGESTION_ENABLED=false", text)
        self.assertIn("RUNOUT_PASSKEYS_ENABLED=false", text)
        self.assertNotIn("SPOTIFY_CLIENT", text)
        self.assertEqual(stat.S_IMODE(os.stat(dest).st_mode), 0o600)
        self.assertEqual(run("check-runout-env", dest, self.pw, ORIGIN).returncode, 0)

    def test_runout_env_never_replaced(self):
        run("password", self.pw)
        dest = self.path("runout.env")
        run("runout-env", dest, self.pw, ORIGIN, stdin=json.dumps(VARS))
        before = open(dest).read()
        other = dict(VARS, SECRET_KEY_BASE="z" * 64)
        self.assertNotEqual(run("runout-env", dest, self.pw, ORIGIN, stdin=json.dumps(other)).returncode, 0)
        self.assertEqual(open(dest).read(), before)

    def test_symlink_destination_not_followed(self):
        run("password", self.pw)
        target = self.path("elsewhere")
        open(target, "w").close()
        dest = self.path("runout.env")
        os.symlink(target, dest)
        self.assertNotEqual(run("runout-env", dest, self.pw, ORIGIN, stdin=json.dumps(VARS)).returncode, 0)
        self.assertEqual(open(target).read(), "")

    def test_unsafe_value_refused_without_echo(self):
        run("password", self.pw)
        bad = dict(VARS, LASTFM_SHARED_SECRET="abc$def#x")
        r = run("runout-env", self.path("runout.env"), self.pw, ORIGIN, stdin=json.dumps(bad))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("LASTFM_SHARED_SECRET", r.stderr)
        self.assertNotIn("abc$def", r.stderr)
        self.assertFalse(os.path.exists(self.path("runout.env")))

    def test_missing_key_named(self):
        run("password", self.pw)
        r = run("runout-env", self.path("runout.env"), self.pw, ORIGIN, stdin=json.dumps({"SECRET_KEY_BASE": "a"}))
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY", r.stderr)

    def test_check_rejects_switch_on_and_spotify_creds(self):
        run("password", self.pw)
        dest = self.path("runout.env")
        run("runout-env", dest, self.pw, ORIGIN, stdin=json.dumps(VARS))
        text = open(dest).read()
        for bad in [text.replace("NAVIDROME_INGESTION_ENABLED=false", "NAVIDROME_INGESTION_ENABLED=true"),
                    text + "SPOTIFY_CLIENT_SECRET=x\n"]:
            with open(dest, "w") as f:
                f.write(bad)
            self.assertNotEqual(run("check-runout-env", dest, self.pw, ORIGIN).returncode, 0)

    def test_check_rejects_shared_keys_and_open_mode(self):
        run("password", self.pw)
        dest = self.path("runout.env")
        same = dict(VARS, ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY="c" * 32)
        self.assertNotEqual(run("runout-env", dest, self.pw, ORIGIN, stdin=json.dumps(same)).returncode, 0)
        os.remove(dest) if os.path.exists(dest) else None
        run("runout-env", dest, self.pw, ORIGIN, stdin=json.dumps(VARS))
        os.chmod(dest, 0o644)
        self.assertNotEqual(run("check-runout-env", dest, self.pw, ORIGIN).returncode, 0)

    def test_spotify_env(self):
        dest = self.path("spotify.env.pending")
        r = run("spotify-env", dest, ORIGIN, stdin=json.dumps(VARS))
        self.assertEqual(r.returncode, 0, r.stderr)
        text = open(dest).read()
        self.assertIn("SPOTIFY_INGESTION_ENABLED=true", text)
        self.assertIn(f"SPOTIFY_REDIRECT_URI={ORIGIN}/api/auth/spotify/callback", text)
        self.assertNotEqual(run("spotify-env", dest, ORIGIN, stdin=json.dumps(VARS)).returncode, 0)

    def test_check_rejects_wrong_database_or_origin(self):
        run("password", self.pw)
        dest = self.path("runout.env")
        run("runout-env", dest, self.pw, ORIGIN, stdin=json.dumps(VARS))
        self.assertNotEqual(run("check-runout-env", dest, self.pw, "https://other.example.ts.net").returncode, 0)
        text = open(dest).read()
        with open(dest, "w") as f:
            f.write(text.replace("@db:5432/runout\n", "@elsewhere:5432/runout\n"))
        self.assertNotEqual(run("check-runout-env", dest, self.pw, ORIGIN).returncode, 0)

    def test_spotify_check_requires_on_and_callback(self):
        dest = self.path("spotify.env.pending")
        run("spotify-env", dest, ORIGIN, stdin=json.dumps(VARS))
        self.assertEqual(run("check-spotify-env", dest, ORIGIN).returncode, 0)
        self.assertNotEqual(run("check-spotify-env", dest, "https://other.example.ts.net").returncode, 0)
        text = open(dest).read()
        with open(dest, "w") as f:
            f.write(text.replace("SPOTIFY_INGESTION_ENABLED=true", "SPOTIFY_INGESTION_ENABLED=false"))
        self.assertNotEqual(run("check-spotify-env", dest, ORIGIN).returncode, 0)

    def test_switches_print_booleans_only(self):
        r = run("switches", stdin=json.dumps(VARS))
        self.assertIn("SPOTIFY_INGESTION_ENABLED=true", r.stdout)
        self.assertIn("RUNOUT_PASSKEYS_ENABLED=set", r.stdout)
        self.assertIn("NAVIDROME_INGESTION_ENABLED=unset", r.stdout)
        self.assertNotIn("sekrit", r.stdout)

    def test_conf_shell_safe_and_replaceable(self):
        dest = self.path("cutover.conf")
        self.assertEqual(run("conf", dest, "RAILWAY_PROJECT_NAME=my runout", "PUBLIC=1").returncode, 0)
        self.assertEqual(run("conf", dest, "RAILWAY_PROJECT_NAME=my runout", "PUBLIC=0").returncode, 0)
        out = subprocess.run(["bash", "-c", f'. "{dest}" && printf "%s|%s" "$RAILWAY_PROJECT_NAME" "$PUBLIC"'],
                             capture_output=True, text=True)
        self.assertEqual(out.stdout, "my runout|0")
        self.assertNotEqual(run("conf", dest, "X=a'b").returncode, 0)
        self.assertNotEqual(run("conf", dest, "X=$(id)").returncode, 0)


if __name__ == "__main__":
    unittest.main()
