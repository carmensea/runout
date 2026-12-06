"""Local proof safety fixtures. No Docker, Railway or DNS calls."""
import io
import os
from pathlib import Path
import subprocess
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

import local_check


LIB = Path(__file__).resolve().parents[1] / "lib.sh"


class LocalChecks(unittest.TestCase):
    def test_cutover_backup_does_not_inherit_the_terminal(self):
        backup = (LIB.parent / "run-backup.sh").read_text()
        cutover = (LIB.parent / "cutover.sh").read_text()
        self.assertIn("exec timeout --signal=TERM 1800 docker compose", backup)
        self.assertIn("run --rm --no-deps -T backup < /dev/null", backup)
        self.assertIn('"$PROD/run-backup.sh" < /dev/null', cutover)

    def test_mount_at_root_ancestor_or_below_root(self):
        root = "/srv/services/proof-fixture/nested"
        for mount in (root, "/srv/services/proof-fixture", root + "/child"):
            with (
                self.subTest(mount=mount),
                patch("local_check.os.path.exists", return_value=True),
                patch("local_check.os.stat", return_value=SimpleNamespace(st_dev=1)),
                patch("local_check.open", return_value=io.StringIO(f"42 1 0:1 / {mount} rw - tmpfs tmpfs rw\n")),
            ):
                with self.assertRaisesRegex(ValueError, "mount"):
                    local_check.path(root, root)

    def test_clean_slate_refuses_existing_files_or_staging(self):
        with tempfile.TemporaryDirectory() as directory:
            proof = Path(directory) / "proof"
            staging = Path(directory) / "staging"
            local_check.clean_slate(str(proof), str(staging))
            proof.mkdir()
            (proof / "prove.lock").touch()
            local_check.clean_slate(str(proof), str(staging))
            (proof / ".stale").touch()
            with self.assertRaises(ValueError):
                local_check.clean_slate(str(proof), str(staging))
            (proof / ".stale").unlink()
            staging.mkdir()
            with self.assertRaises(ValueError):
                local_check.clean_slate(str(proof), str(staging))

    def test_first_run_refuses_labeled_resources(self):
        with tempfile.TemporaryDirectory() as directory:
            subprocess.run(
                ["bash", "-c", '''
                    source "$1"
                    proof_inventory() {
                      if [ "$1" = runout-proof-offline ]; then echo "network fixture"; fi
                    }
                    if proof_first_run "$2/proof" "$2/staging"; then exit 1; fi
                    proof_inventory() { return 0; }
                    proof_first_run "$2/proof" "$2/staging"
                ''', "fixture", str(LIB), directory],
                check=True,
            )

    def test_keys_creation_is_exclusive_and_schema_checked(self):
        with tempfile.TemporaryDirectory() as directory:
            keys = Path(directory) / "keys.env"
            subprocess.run(
                ["bash", "-c", '''
                    source "$1"
                    proof_keys_create "$2"
                    cp "$2" "$2.original"
                    if proof_keys_create "$2" 2>/dev/null; then exit 1; fi
                    cmp "$2" "$2.original"
                ''', "fixture", str(LIB), str(keys)],
                check=True,
            )
            local_check.proof_keys(keys)
            os.chmod(keys, 0o644)
            with self.assertRaises(ValueError):
                local_check.proof_keys(keys)
            os.chmod(keys, 0o600)
            keys.write_text(keys.read_text() + "EXTRA=value\n")
            with self.assertRaises(ValueError):
                local_check.proof_keys(keys)

    def test_journal_refuses_replaced_directory(self):
        with tempfile.TemporaryDirectory() as directory:
            subprocess.run(
                ["bash", "-c", '''
                    source "$1"
                    PROOF_PATH_ROOT="$2"
                    PROOF_GENERATION=fixture
                    proof_dir "$2/owned"
                    proof_path_owned "$2/owned"
                    mv "$2/owned" "$2/original"
                    mkdir "$2/owned"
                    if proof_dir "$2/owned"; then exit 1; fi
                    mv "$2/owned" "$2/replacement"
                    mv "$2/original" "$2/owned"
                    PROOF_GENERATION=another
                    if proof_path_owned "$2/owned"; then exit 1; fi
                ''', "fixture", str(LIB), directory],
                check=True,
            )


if __name__ == "__main__":
    unittest.main()
