#!/usr/bin/env python3
"""Publish a Windows preview with any available macOS and Linux installers."""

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


def publish(artifacts, windows_stem):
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

    # Upload all assets before publishing so this also works with immutable releases.
    subprocess.run([
        "gh", "release", "create", tag, "--draft", "--prerelease", "--latest=false",
        "--target", sha, "--title", f"预览版 {branch} #{run_number}",
        *windows_assets(artifacts, windows_stem),
    ], check=True)

    missing = []
    for platform, directory, extension, stem_env in (
        ("macOS ARM64", "macos", "dmg", "MACOS_STEM"),
        ("Linux x64", "linux", "deb", "LINUX_STEM"),
    ):
        stem = os.environ[stem_env]
        if stem:
            path = artifacts / directory / f"{stem}.{extension}"
            try:
                if not path.is_file() or path.stat().st_size == 0:
                    raise ValueError(f"Missing or empty installer: {path}")
                subprocess.run(["gh", "release", "upload", tag, str(path)], check=True)
                continue
            except (OSError, ValueError, subprocess.CalledProcessError) as error:
                print(f"::warning::Could not attach the {platform} installer: {error}", flush=True)
        missing.append(platform)

    notes = preview_notes(branch, sha)
    if missing:
        notes += f"\n\n缺少平台安装包（Missing installers）：{'、'.join(missing)}。"
    subprocess.run([
        "gh", "release", "edit", tag, "--draft=false", "--prerelease", "--latest=false",
        "--notes", notes,
    ], check=True)


if __name__ == "__main__":
    publish(Path(sys.argv[1]), sys.argv[2])
