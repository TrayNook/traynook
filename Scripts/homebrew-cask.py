#!/usr/bin/env python3
"""Generate TrayNook's latest or versioned Homebrew cask from verified release assets."""

import argparse
import hashlib
from pathlib import Path
import re
import tempfile


STABLE_VERSION = r"(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)\.(?:0|[1-9][0-9]*)"
RELEASE_VERSION = STABLE_VERSION + r"(?:-(?:alpha|beta|rc)\.[1-9][0-9]*)?"


def render_cask(version: str, checksum: str, *, versioned: bool = False) -> str:
    token = f"traynook@{version}" if versioned else "traynook"
    conflict = "traynook" if versioned else f"traynook@{version}"
    pinned_caveat = "\n    To keep this release, turn off automatic installation and update checks in TrayNook settings." if versioned else ""
    return f'''cask "{token}" do
  version "{version}"
  sha256 "{checksum}"

  url "https://github.com/TrayNook/traynook/releases/download/v#{{version}}/TrayNook-#{{version}}.zip"
  name "TrayNook"
  desc "Menu bar organizer"
  homepage "https://github.com/TrayNook/traynook"

  auto_updates true
  conflicts_with cask: "{conflict}"
  depends_on macos: :ventura

  app "TrayNook.app"

  uninstall quit: "io.github.mahenzon.TrayNook"

  zap trash: [
    "~/Library/Application Support/io.github.mahenzon.TrayNook",
    "~/Library/Preferences/io.github.mahenzon.TrayNook.plist",
  ]

  caveats <<~EOS
    macOS may require approval in Privacy & Security before the first launch.
    Turn off Launch at Login in TrayNook settings before uninstalling.
    To switch releases, uninstall the installed TrayNook cask first.{pinned_caveat}
  EOS
end
'''


def verified_checksum(args: argparse.Namespace) -> str:
    if not re.fullmatch(RELEASE_VERSION, args.version):
        raise ValueError("Invalid release version.")
    archive_name = f"TrayNook-{args.version}.zip"
    if args.archive.name != archive_name:
        raise ValueError(f"Archive must be named {archive_name}.")
    sidecar = args.checksum.read_bytes().decode("ascii")
    match = re.fullmatch(r"([0-9a-f]{64})  " + re.escape(archive_name) + r"\n?", sidecar)
    if match is None:
        raise ValueError(f"Checksum must contain one SHA-256 digest and the filename {archive_name}.")
    checksum = match.group(1)
    digest = hashlib.sha256()
    with args.archive.open("rb") as archive:
        for chunk in iter(lambda: archive.read(1024 * 1024), b""):
            digest.update(chunk)
    if digest.hexdigest() != checksum:
        raise ValueError("Archive SHA-256 does not match the checksum file.")

    return checksum


def check_latest(path: Path, version: str, checksum: str) -> bool:
    if not path.exists():
        return True
    current = path.read_text(encoding="utf-8")
    previous = re.search(r'^  version "(' + STABLE_VERSION + r')"$', current, re.MULTILINE)
    digest = re.search(r'^  sha256 "([0-9a-f]{64})"$', current, re.MULTILINE)
    if not current.startswith('cask "traynook" do\n') or not previous or not digest:
        raise ValueError("Expected a stable traynook cask with an exact SHA-256.")
    if version == previous[1] and checksum != digest[1]:
        raise ValueError("Refusing to change the archive checksum for an existing version.")
    return tuple(map(int, version.split("."))) >= tuple(map(int, previous[1].split(".")))


def write_cask(output: Path, rendered: str) -> None:
    if output.exists() and output.read_bytes() == rendered.encode():
        return
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(mode="w", encoding="utf-8", dir=output.parent, delete=False) as temporary:
        temporary_path = Path(temporary.name)
        try:
            temporary.write(rendered)
            temporary.close()
            temporary_path.replace(output)
        finally:
            temporary_path.unlink(missing_ok=True)


def generate(args: argparse.Namespace) -> None:
    checksum = verified_checksum(args)
    version = args.version
    # Validate both destinations before writing either one. Replaying a missed
    # release can add its historical cask without moving the stable channel.
    outputs = {}
    if args.casks or args.versioned:
        pinned = args.casks / f"traynook@{version}.rb" if args.casks else args.output
        rendered = render_cask(version, checksum, versioned=True)
        for path in (pinned, args.current_cask):
            if path and path.exists() and path.read_bytes() != rendered.encode():
                raise ValueError("Refusing to change an existing versioned cask.")
        outputs[pinned] = rendered
    if not args.versioned:
        latest = args.casks / "traynook.rb" if args.casks else args.output
        if "-" in version:
            if not args.casks:
                raise ValueError("Prereleases require a versioned cask.")
        elif check_latest(args.current_cask or latest, version, checksum):
            outputs[latest] = render_cask(version, checksum)
        elif not args.casks:
            raise ValueError("Refusing to downgrade the Homebrew cask.")
    for path, content in outputs.items():
        write_cask(path, content)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--version", required=True)
    parser.add_argument("--archive", required=True, type=Path)
    parser.add_argument("--checksum", required=True, type=Path)
    destination = parser.add_mutually_exclusive_group(required=True)
    destination.add_argument("--output", type=Path)
    destination.add_argument("--casks", type=Path, help="Update a tap's Casks directory, preserving older versions.")
    parser.add_argument("--current-cask", type=Path)
    parser.add_argument("--versioned", action="store_true", help="Generate the immutable traynook@VERSION cask.")
    args = parser.parse_args()
    if args.casks and (args.current_cask or args.versioned):
        parser.error("--current-cask and --versioned apply only to --output.")
    try:
        generate(args)
    except (OSError, UnicodeError, ValueError) as error:
        parser.error(str(error))


if __name__ == "__main__":
    main()
