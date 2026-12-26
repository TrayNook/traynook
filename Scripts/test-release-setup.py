#!/usr/bin/env python3
"""Exercise setup with temporary local signing identities."""

import importlib.util
import os
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("setup_release", Path(__file__).with_name("setup-release.py"))
setup = importlib.util.module_from_spec(spec)
spec.loader.exec_module(setup)


class LocalSetup(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        self.sparkle = root / "generate_keys"
        self.sparkle.write_text("""#!/bin/bash
set -eu
[[ "$1" == --account && "$2" == io.github.mahenzon.TrayNook ]]
case "${3:-}" in
    -p) echo 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=' ;;
    -x) printf fixture > "$4" ;;
    '') ;;
    *) exit 1 ;;
esac
""")
        self.sparkle.chmod(0o700)
        self.keys = root / "Release keys"
        self.public = root / "SparklePublicKey.txt"
        self.public.write_text("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n")
        paths = patch.multiple(setup, KEYS=self.keys, SPARKLE=self.sparkle, PUBLIC_KEY=self.public)
        paths.start()
        self.addCleanup(paths.stop)

    def test_setup_preserves_all_keys(self):
        with self.assertRaises(FileNotFoundError):
            setup.local_setup(False)
        setup.local_setup(True)
        self.assertEqual({path.name for path in self.keys.iterdir()},
                         {"traynook-tag", "traynook-tag.pub", "ed25519-private-key"})
        files = {path: path.read_bytes() for path in self.keys.iterdir()}
        setup.local_setup(True)
        setup.local_setup(False)
        self.assertEqual(files, {path: path.read_bytes() for path in self.keys.iterdir()})

    def test_refuse_unrelated_signing_identity(self):
        setup.local_setup(True)
        self.public.write_text("different")
        with self.assertRaisesRegex(ValueError, "does not match"):
            setup.local_setup(False)
        (self.keys / "traynook-tag.pub").write_text("different")
        with self.assertRaisesRegex(ValueError, "mismatched SSH"):
            setup.local_setup(True)

    def test_refuse_changed_backup_and_unsafe_key_permissions(self):
        setup.local_setup(True)
        backup = self.keys / setup.UPDATE_KEY
        backup.write_text("different")
        with self.assertRaisesRegex(ValueError, "differs"):
            setup.local_setup(True)
        self.assertEqual(backup.read_text(), "different")
        (self.keys / setup.TAG_KEY).chmod(0o644)
        with self.assertRaisesRegex(ValueError, "owner-only"):
            setup.local_setup(True)

    def test_workflows_only_request_expected_release_credentials(self):
        workflows = setup.ROOT / ".github/workflows"
        release = (workflows / "release.yaml").read_text()
        tap = (workflows / "homebrew-tap.yaml").read_text()
        for workflow in (release, tap):
            self.assertNotIn("environment:", workflow)
            self.assertNotIn("TRAYNOOK_TAG_SIGNING_KEY", workflow)
            self.assertNotIn("HOMEBREW_TAP_DEPLOY_KEY", workflow)
            self.assertNotIn("--draft=false", workflow)
        self.assertIn("secrets.HOMEBREW_TAP_TOKEN", tap)
        self.assertIn("types: [published]", tap)
        self.assertIn("secrets.TRAYNOOK_UPDATE_PRIVATE_KEY", release)
        self.assertIn("Support/SparklePublicKey.txt", release)
        self.assertIn("--draft --verify-tag", release)
        self.assertNotIn("secrets.HOMEBREW_TAP_TOKEN", release)
        self.assertNotIn("TRAYNOOK_UPDATE_PRIVATE_KEY", tap)


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main()
