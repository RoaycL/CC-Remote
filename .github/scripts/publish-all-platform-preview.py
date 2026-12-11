#!/usr/bin/env python3
"""Stage Windows and macOS preview installers for acceptance before publishing."""

import hashlib
import os
from pathlib import Path
import subprocess
import sys

from release import preview_notes, preview_tag


def windows_assets(artifacts, stem):
    paths = []
    for name in (f"{stem}.msi", f"{stem}-setup.exe"):
        source = artifacts / name
        size = source.stat().st_size
        if not 0 < size <= 1024**3:
            raise ValueError(f"Invalid installer size for {name}: {size}")
        with source.open("rb") as artifact:
            digest = hashlib.file_digest(artifact, "sha256").hexdigest()
        checksum = f"{digest}  {name}\n"
        checksum_path = source.with_name(f"{name}.sha256")
        if name.endswith(".exe") and checksum_path.read_text(encoding="utf-8") != checksum:
            raise ValueError(f"CI checksum mismatch for {name}")
        checksum_path.write_text(checksum, encoding="utf-8")
        paths.extend((str(source), str(checksum_path)))
    return paths


def stage(artifacts, windows_stem):
    branch = os.environ["GITHUB_REF_NAME"]
    run_number = os.environ["GITHUB_RUN_NUMBER"]
    sha = os.environ["GITHUB_SHA"]
    tag = preview_tag(branch, run_number)
    tagged = subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", f"refs/tags/{tag}^{{commit}}"],
        capture_output=True, text=True,
    )
    if tagged.returncode == 0 and tagged.stdout.strip() != sha:
        raise ValueError(f"{tag} already points to another commit")

    macos_stem = os.environ["MACOS_STEM"]
    macos = artifacts / "macos" / f"{macos_stem}.dmg"
    if not macos_stem or not macos.is_file() or not 0 < macos.stat().st_size <= 1024**3:
        raise ValueError("An all-platform preview requires the macOS disk image")
    paths = [*windows_assets(artifacts, windows_stem), str(macos)]

    notes = preview_notes(branch, sha)
    linux_stem = os.environ["LINUX_STEM"]
    linux = artifacts / "linux" / f"{linux_stem}.deb"
    if linux_stem and linux.is_file() and 0 < linux.stat().st_size <= 1024**3:
        paths.append(str(linux))
    else:
        notes += "\n\n缺少平台安装包（Missing installers）：Linux x64。"

    subprocess.run([
        "gh", "release", "create", tag, "--draft", "--prerelease", "--latest=false",
        "--target", sha, "--title", f"预览版 {branch} #{run_number}",
        "--notes", notes, *paths,
    ], check=True)


if __name__ == "__main__":
    stage(Path(sys.argv[1]), sys.argv[2])
