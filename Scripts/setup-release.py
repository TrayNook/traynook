#!/usr/bin/env python3
"""Prepare TrayNook's signing identities locally. Only --github contacts GitHub."""

import argparse
import base64
import filecmp
import json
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
REPO = "TrayNook/traynook"
TAP = "TrayNook/homebrew-tap"
TAG_KEY = "traynook-tag"
TAP_KEY = "homebrew-tap"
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
    return " ".join(derived)


def local_setup(create):
    if create:
        KEYS.mkdir(mode=0o700, parents=True, exist_ok=True)
    check_private(KEYS, directory=True)
    require(SPARKLE.is_file(), "Resolve the pinned Sparkle package with Scripts/test.sh first.")
    tag = ssh_identity(TAG_KEY, "TrayNook release signing", create)
    tap = ssh_identity(TAP_KEY, "TrayNook Homebrew tap", create)
    require(tag != tap, "Use different SSH keys for tag signing and tap access.")

    backup = KEYS / UPDATE_KEY
    generate = [SPARKLE, "--account", ACCOUNT]
    if create and not os.path.lexists(backup):
        # Sparkle reuses an existing account. Never create a new identity over a backup.
        subprocess.run(generate, check=True, stdout=subprocess.DEVNULL)
    public = subprocess.check_output([*generate, "-p"], text=True).strip()
    require(len(base64.b64decode(public, validate=True)) == 32, "Invalid Sparkle public key.")
    with tempfile.TemporaryDirectory(dir=KEYS) as tmp:
        exported = Path(tmp) / "export"
        subprocess.run([*generate, "-x", exported], check=True, stdout=subprocess.DEVNULL)
        exported.chmod(0o600)
        if create and not os.path.lexists(backup):
            os.link(exported, backup)
        check_private(backup)
        require(filecmp.cmp(exported, backup, shallow=False), "Sparkle backup differs from the Keychain. No keys replaced.")
    # Give the maintainer a separate, plainly labelled value for GitHub's variable field.
    public_file = KEYS / "ed25519-public-key.txt"
    if create and not os.path.lexists(public_file):
        with public_file.open("x") as output:
            output.write(public)
    if os.path.lexists(public_file):
        require(not public_file.is_symlink() and public_file.read_text().strip() == public,
                "Sparkle public key file differs from the Keychain.")
    print("Verified separate tag and tap SSH keys and the Sparkle Keychain backup.")
    return tag, tap, public


def api(path, method="GET", body=None):
    command = ["gh", "api", path, "--method", method]
    if body is not None:
        command.extend(["--input", "-"])
    result = subprocess.check_output(command, input=json.dumps(body) if body is not None else None, text=True)
    return json.loads(result) if result else None


def items(path, field=None):
    raw = subprocess.check_output(["gh", "api", "--paginate", "--slurp", path + "?per_page=100"], text=True)
    return [entry for page in json.loads(raw) for entry in (page[field] if field else page)]


def set_secret(environment, name, filename):
    # gh encrypts stdin for the target environment. Never pass private data in argv.
    with (KEYS / filename).open("rb") as secret:
        subprocess.run(["gh", "secret", "set", name, "--repo", REPO, "--env", environment],
                       stdin=secret, check=True)


def ensure_environment(name, existing, reviewer):
    path = f"repos/{REPO}/environments/{name}"
    reviewed = name in ("release", "release-publish")
    if name not in existing:
        settings = {"deployment_branch_policy": {"protected_branches": False, "custom_branch_policies": True}}
        if reviewed:
            settings["reviewers"] = [{"type": "User", "id": reviewer}]
        api(path, "PUT", settings)
    current = api(path)
    require((current.get("deployment_branch_policy") or {}).get("custom_branch_policies"),
            f"Review the existing branch restrictions on {name}.")
    if reviewed:
        require(any(rule["type"] == "required_reviewers" and rule.get("reviewers")
                    for rule in current["protection_rules"]), f"Set a required reviewer on {name}.")
    expected = {("branch", "master")}
    if name != "release-publish":
        expected.add(("tag", "v*"))
    policies = path + "/deployment-branch-policies"
    actual = {(rule["type"], rule["name"]) for rule in items(policies, "branch_policies")}
    require(actual <= expected, f"Unexpected deployment refs on {name}. Review them before adding secrets.")
    for kind, pattern in sorted(expected - actual):
        api(policies, "POST", {"type": kind, "name": pattern})


def github_setup(tag, tap, public):
    os.environ["GH_HOST"] = "github.com"
    user = api("user")
    for project in (REPO, TAP):
        repo = api("repos/" + project)
        require(repo["full_name"] == project and not repo["private"] and repo["default_branch"] == "master"
                and repo["permissions"]["admin"], f"Expected administrator access to public {project} on master.")
    workflow = api(f"repos/{REPO}/contents/.github/workflows/homebrew-tap.yaml?ref=master")
    require(b"secrets.HOMEBREW_TAP_DEPLOY_KEY" in base64.b64decode(workflow["content"]),
            "Merge the Homebrew deploy-key workflow into master before configuring GitHub.")
    email = subprocess.check_output(["git", "config", "user.email"], cwd=ROOT, text=True).strip()
    require(any(entry["email"] == email and entry["verified"] for entry in items("user/emails")),
            "The local Git email must be verified on the signed-in GitHub account.")

    env_root = f"repos/{REPO}/environments"
    existing = {entry["name"] for entry in items(env_root, "environments")}
    for env in ("release-tag", "release", "release-publish", "homebrew"):
        ensure_environment(env, existing, user["id"])

    credentials = {"release-tag": ("TRAYNOOK_TAG_SIGNING_KEY", TAG_KEY),
                   "release": ("TRAYNOOK_UPDATE_PRIVATE_KEY", UPDATE_KEY),
                   "homebrew": ("HOMEBREW_TAP_DEPLOY_KEY", TAP_KEY)}
    secrets = {env: {s["name"] for s in items(f"{env_root}/{env}/secrets", "secrets")} for env in credentials}
    variables = {v["name"]: v["value"] for v in items(f"repos/{REPO}/actions/variables", "variables")}
    missing = []
    for env, name, value in (("release-tag", "TRAYNOOK_TAG_EMAIL", email),
                             ("release", "TRAYNOOK_UPDATE_PUBLIC_KEY", public)):
        path = f"{env_root}/{env}/variables"
        current = {v["name"]: v["value"] for v in items(path, "variables")}
        found = current.get(name, variables.get(name))
        if found is None:
            require(credentials[env][0] not in secrets[env], f"Confirm the existing {env} secret before setting {name}.")
            missing.append((path, {"name": name, "value": value}))
        else:
            require(found == value, f"Refusing to replace {name}. Review the existing identity.")

    signing_keys = items("user/ssh_signing_keys")
    if not any(tag.split()[1] in key["key"].split()[:2] for key in signing_keys):
        require("TRAYNOOK_TAG_SIGNING_KEY" not in secrets["release-tag"], "Review the existing tag signing key.")
        api("user/ssh_signing_keys", "POST", {"title": "TrayNook release signing", "key": tag})

    if "HOMEBREW_TAP_TOKEN" in secrets["homebrew"] and "HOMEBREW_TAP_DEPLOY_KEY" not in secrets["homebrew"]:
        del credentials["homebrew"]
    else:
        path = f"repos/{TAP}/keys"
        key = next((k for k in items(path) if k["key"].split()[:2] == tap.split()), None)
        if key is None:
            require("HOMEBREW_TAP_DEPLOY_KEY" not in secrets["homebrew"], "Review the existing tap deploy key.")
            key = api(path, "POST", {"title": "TrayNook Homebrew releases", "key": tap, "read_only": False})
        require(not key["read_only"] and key.get("enabled", True), "The tap deploy key needs write access.")

    for path, body in missing:
        api(path, "POST", body)
    for env, (name, filename) in credentials.items():
        if name not in secrets[env]:
            set_secret(env, name, filename)
    subprocess.run([ROOT / "Scripts/check-release-setup.sh"], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--local", action="store_true", help="Create missing local release keys and verify them")
    mode.add_argument("--check-local", action="store_true", help="Verify existing keys without creating any")
    mode.add_argument("--github", action="store_true", help="Register keys and provision the four GitHub environments")
    args = parser.parse_args()
    os.umask(0o077)
    identities = local_setup(args.local)
    if args.github:
        github_setup(*identities)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit(f"Release setup failed: {error}")
