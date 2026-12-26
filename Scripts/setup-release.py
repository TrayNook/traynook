#!/usr/bin/env python3
"""Prepare TrayNook's signing identities locally. No network access or GitHub login required."""

import argparse
import base64
import filecmp
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile


ROOT = Path(__file__).resolve().parents[1]
KEYS = Path.home() / "Library/Application Support/TrayNook Release"
SPARKLE = ROOT / ".build/artifacts/sparkle/Sparkle/bin/generate_keys"
ACCOUNT = "io.github.mahenzon.TrayNook"
PUBLIC_KEY = ROOT / "Support/SparklePublicKey.txt"
TAG_KEY = "traynook-tag"
UPDATE_KEY = "ed25519-private-key"


def require(condition, message):
    if not condition:
        raise ValueError(message)


def check_private(path, directory=False):
    info = path.lstat()
    correct_type = stat.S_ISDIR if directory else stat.S_ISREG
    require(correct_type(info.st_mode) and info.st_uid == os.getuid() and not info.st_mode & 0o077,
            f"Expected an owner-only {'directory' if directory else 'file'} at {path}.")


def ssh_identity(name, title, create):
    private = KEYS / name
    public = private.with_suffix(".pub")
    if create and not os.path.lexists(private) and not os.path.lexists(public):
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-C", title, "-f", private], check=True)
    check_private(private)
    derived = subprocess.check_output(["ssh-keygen", "-y", "-P", "", "-f", private], text=True).split()[:2]
    require(not public.is_symlink() and public.read_text().split()[:2] == derived and derived[0] == "ssh-ed25519",
            f"Invalid or mismatched SSH public key for {name}.")


def local_setup(create):
    if create:
        KEYS.mkdir(mode=0o700, parents=True, exist_ok=True)
    check_private(KEYS, directory=True)
    require(SPARKLE.is_file(), "Resolve the pinned Sparkle package with Scripts/test.sh first.")
    ssh_identity(TAG_KEY, "TrayNook release signing", create)
    backup = KEYS / UPDATE_KEY
    generate = [SPARKLE, "--account", ACCOUNT]
    # Never generate a replacement for the signing identity pinned in the app.
    # A maintainer setting up a new Mac restores the original key first.
    public = subprocess.check_output([*generate, "-p"], text=True).strip()
    require(len(base64.b64decode(public, validate=True)) == 32, "Invalid Sparkle public key.")
    require(PUBLIC_KEY.read_text().strip() == public,
            "The local Sparkle key does not match the project. Restore the original key before releasing.")
    with tempfile.TemporaryDirectory(dir=KEYS) as tmp:
        exported = Path(tmp) / "export"
        subprocess.run([*generate, "-x", exported], check=True, stdout=subprocess.DEVNULL)
        exported.chmod(0o600)
        if create and not os.path.lexists(backup):
            os.link(exported, backup)
        check_private(backup)
        require(filecmp.cmp(exported, backup, shallow=False), "Sparkle backup differs from the Keychain. No keys replaced.")
    print("Verified local SSH signing key, pinned Sparkle public key and Keychain backup.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--local", action="store_true", help="Create missing local release keys and verify them")
    mode.add_argument("--check-local", action="store_true", help="Verify existing keys without creating any")
    args = parser.parse_args()
    os.umask(0o077)
    local_setup(args.local)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Release setup failed: {error}")
