#!/usr/bin/env python3
"""Exercise setup with temporary identities and an in-memory GitHub API."""

import base64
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
        paths = patch.multiple(setup, KEYS=self.keys, SPARKLE=self.sparkle)
        paths.start()
        self.addCleanup(paths.stop)

    def test_setup_preserves_all_keys(self):
        with self.assertRaises(FileNotFoundError):
            setup.local_setup(False)
        initial = setup.local_setup(True)
        self.assertNotEqual(initial[0], initial[1])
        self.assertEqual((self.keys / "ed25519-public-key.txt").read_text(), initial[2])
        files = {path: path.read_bytes() for path in self.keys.iterdir()}
        self.assertEqual(setup.local_setup(True), initial)
        self.assertEqual(setup.local_setup(False), initial)
        self.assertEqual(files, {path: path.read_bytes() for path in self.keys.iterdir()})
        (self.keys / "ed25519-public-key.txt").write_text("different")
        with self.assertRaisesRegex(ValueError, "public key file differs"):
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

    def test_private_secret_only_on_stdin(self):
        setup.local_setup(True)
        with patch.object(setup.subprocess, "run") as run:
            run.side_effect = lambda command, stdin, check: self.assertEqual(stdin.read(), b"fixture")
            setup.set_secret("release", "TRAYNOOK_UPDATE_PRIVATE_KEY", setup.UPDATE_KEY)
            self.assertEqual(run.call_args.args[0], ["gh", "secret", "set", "TRAYNOOK_UPDATE_PRIVATE_KEY",
                                                    "--repo", setup.REPO, "--env", "release"])


class GitHubSetup(unittest.TestCase):
    def setUp(self):
        self.env = "repos/TrayNook/traynook/environments"
        self.tap = "repos/TrayNook/homebrew-tap/keys"
        self.settings = {}
        self.lists = {"user/emails": [{"email": "test@example.org", "verified": True}]}
        self.writes = []
        self.workflow = b"secrets.HOMEBREW_TAP_DEPLOY_KEY"

    def api(self, path, method="GET", body=None):
        if method != "GET":
            self.writes.append((method, path))
            if method == "PUT":
                rules = []
                if "reviewers" in body:
                    rules.append({"type": "required_reviewers", "reviewers": body["reviewers"]})
                self.settings[path] = {**body, "protection_rules": rules}
                self.lists.setdefault(self.env, []).append({"name": path.split("/")[-1]})
            else:
                self.assertEqual(method, "POST")
                self.lists.setdefault(path, []).append(body)
            return body
        if path == "user":
            return {"id": 42}
        if path in ("repos/TrayNook/traynook", "repos/TrayNook/homebrew-tap"):
            return {"full_name": path[6:], "private": False, "default_branch": "master", "permissions": {"admin": True}}
        if path.endswith("/contents/.github/workflows/homebrew-tap.yaml?ref=master"):
            return {"content": base64.b64encode(self.workflow)}
        return self.settings[path]

    def secret(self, env, name, filename):
        self.writes.append((name, filename))
        self.lists.setdefault(f"{self.env}/{env}/secrets", []).append({"name": name})

    def configure(self):
        with patch.multiple(setup, api=self.api, items=lambda path, field=None: self.lists.get(path, []),
                            set_secret=self.secret), patch.object(setup.subprocess, "run") as run, \
                patch.object(setup.subprocess, "check_output", return_value="test@example.org"):
            setup.github_setup("ssh-ed25519 tag", "ssh-ed25519 tap", "public")
            run.assert_called_once_with([setup.ROOT / "Scripts/check-release-setup.sh"], check=True)

    def test_first_run_and_replay(self):
        self.configure()
        self.assertEqual(len(self.settings), 4)
        for env in ("release-tag", "release", "release-publish", "homebrew"):
            path = f"{self.env}/{env}"
            refs = [(r["type"], r["name"]) for r in self.lists[path + "/deployment-branch-policies"]]
            self.assertEqual(refs, [("branch", "master")] + ([] if env == "release-publish" else [("tag", "v*")]))
            if env in ("release", "release-publish"):
                self.assertEqual(self.settings[path]["reviewers"], [{"type": "User", "id": 42}])
        self.assertFalse(self.lists[self.tap][0]["read_only"])
        self.assertEqual(self.lists[self.tap][0]["key"], "ssh-ed25519 tap")
        self.assertIn(("HOMEBREW_TAP_DEPLOY_KEY", setup.TAP_KEY), self.writes)
        self.assertIn(("TRAYNOOK_TAG_SIGNING_KEY", setup.TAG_KEY), self.writes)
        self.assertIn(("TRAYNOOK_UPDATE_PRIVATE_KEY", setup.UPDATE_KEY), self.writes)
        self.writes.clear()
        self.configure()
        self.assertEqual(self.writes, [])

    def test_preserve_existing_token(self):
        self.lists[self.env + "/homebrew/secrets"] = [{"name": "HOMEBREW_TAP_TOKEN"}]
        self.configure()
        self.assertNotIn(self.tap, self.lists)
        self.assertNotIn(("HOMEBREW_TAP_DEPLOY_KEY", setup.TAP_KEY), self.writes)

    def test_refuse_untrusted_or_changed_configuration(self):
        self.configure()
        self.writes.clear()
        self.lists[self.env + "/release/variables"][0]["value"] = "different"
        with self.assertRaisesRegex(ValueError, "Refusing to replace"):
            self.configure()
        self.lists[self.env + "/homebrew/deployment-branch-policies"].append({"type": "branch", "name": "*"})
        with self.assertRaisesRegex(ValueError, "Unexpected deployment refs"):
            self.configure()
        self.settings[self.env + "/release"]["protection_rules"] = []
        with self.assertRaisesRegex(ValueError, "reviewer"):
            self.configure()
        self.assertEqual(self.writes, [])

    def test_fail_before_writes_if_master_or_email_is_not_ready(self):
        self.lists["user/emails"][0]["verified"] = False
        with self.assertRaisesRegex(ValueError, "verified"):
            self.configure()
        self.workflow = b"old"
        with self.assertRaisesRegex(ValueError, "Merge"):
            self.configure()
        self.assertEqual(self.writes, [])


if __name__ == "__main__":
    os.umask(0o077)
    unittest.main()
