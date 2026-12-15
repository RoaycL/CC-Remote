#!/usr/bin/env python3
"""Stage the version, notes and verified assets for the CC Remote workflow."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess
import tomllib


VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:\+([1-9][0-9]*))?")
REPOSITORY = "RoaycL/CC-Remote"
ASSETS = {
    "windows-x64": "MyDesk-{stem}-x86_64-windows.msi",
    "macos-arm64": "MyDesk-{stem}-aarch64.dmg",
    "linux-x64": "MyDesk-{stem}-x86_64-linux.deb",
}


def version_key(version):
    match = VERSION.fullmatch(version)
    if not match:
        raise ValueError(f"Unexpected version: {version}")
    parts = tuple(int(part or 0) for part in match.groups())
    if parts[0] > 255 or parts[1] > 255 or parts[2] > 65535 or parts[3] > 2147483647:
        raise ValueError(f"Version is outside installer limits: {version}")
    return parts


def build_version():
    base = tomllib.loads(Path("Cargo.toml").read_text(encoding="utf-8"))["package"]["version"]
    version = f'{base}+{os.environ["GITHUB_RUN_NUMBER"]}'
    version_key(version)
    return version


def changelog_notes(version, previous_tag):
    changelog = Path("CHANGELOG.md").read_text(encoding="utf-8")
    heading = rf"^## (?:\[v?{re.escape(version)}\]|v?{re.escape(version)})(?:[ \t].*)?$"
    match = re.search(heading, changelog, re.MULTILINE)
    if match:
        body = re.split(r"^## ", changelog[match.end():], maxsplit=1, flags=re.MULTILINE)[0]
        if body.strip():
            return body.strip()
    revision = f"refs/tags/{previous_tag}..HEAD" if previous_tag else "HEAD"
    subjects = subprocess.check_output(
        ["git", "log", "--format=%s", revision, "--"], text=True
    ).splitlines()
    return "\n".join(f"- {subject}" for subject in subjects)


def stage_assets(version, artifacts, output, notes):
    stem = version.replace("+", "-")
    assets = {}
    output.mkdir()
    for platform, pattern in ASSETS.items():
        filename = pattern.format(stem=stem)
        matches = list(artifacts.glob(f"*/{filename}"))
        if len(matches) != 1:
            raise ValueError(f"Expected one CI artifact named {filename}")
        source = matches[0]
        size = source.stat().st_size
        if not 0 < size <= 1024**3:
            raise ValueError(f"Invalid installer size for {filename}: {size}")
        with source.open("rb") as artifact:
            sha256 = hashlib.file_digest(artifact, "sha256").hexdigest()
        source.replace(output / filename)
        (output / f"{filename}.sha256").write_text(
            f"{sha256}  {filename}\n", encoding="utf-8"
        )
        assets[platform] = {
            "url": f"https://github.com/{REPOSITORY}/releases/download/v{version}/{filename}",
            "sha256": sha256,
            "size": size,
        }

    published_at = datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    manifest = {"version": version, "notes": notes, "published_at": published_at, "assets": assets}
    data = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    if len(data) > 1024**2:
        raise ValueError("Release manifest exceeds the updater's 1 MiB limit")
    (output / "latest.json").write_bytes(data)


def publish(artifacts, output):
    if os.environ["GITHUB_REPOSITORY"].casefold() != REPOSITORY.casefold():
        raise ValueError(f"Only {REPOSITORY} can publish this update channel")
    version = build_version()
    tag = f"v{version}"
    releases = json.loads(subprocess.check_output([
        "gh", "release", "list", "--limit", "100", "--json", "tagName,isDraft,isLatest",
    ], text=True))
    previous = next((release["tagName"] for release in releases if release["isLatest"]), None)
    existing = next((release for release in releases if release["tagName"] == tag), None)
    if existing and not existing["isDraft"]:
        print(f"{tag} is already published")
        return
    latest_flag = "--latest=true"
    if previous and VERSION.fullmatch(previous.removeprefix("v")):
        if version_key(version) <= version_key(previous.removeprefix("v")):
            latest_flag = "--latest=false"
            earlier_tags = (
                entry["tagName"] for entry in releases if not entry["isDraft"]
                and VERSION.fullmatch(entry["tagName"].removeprefix("v"))
                and version_key(entry["tagName"].removeprefix("v")) < version_key(version)
            )
            previous = max(earlier_tags, key=lambda tag: version_key(tag.removeprefix("v")), default=None)
    sha = subprocess.check_output(["git", "rev-parse", "HEAD"], text=True).strip()
    tagged = subprocess.run(
        ["git", "rev-parse", "--verify", "--quiet", f"refs/tags/{tag}^{{commit}}"],
        capture_output=True, text=True,
    )
    if tagged.returncode == 0 and tagged.stdout.strip() != sha:
        raise ValueError(f"{tag} already points to another commit")

    notes = changelog_notes(version, previous)
    stage_assets(version, artifacts, output, notes)
    notes_file = output.parent / "notes.md"
    notes_file.write_text(notes + "\n", encoding="utf-8")
    files = sorted(str(path) for path in output.iterdir())
    if existing:
        subprocess.run(["gh", "release", "upload", tag, "--clobber", *files], check=True)
        subprocess.run([
            "gh", "release", "edit", tag, "--draft=false", latest_flag, "--target", sha,
            "--notes-file", str(notes_file),
        ], check=True)
    else:
        subprocess.run([
            "gh", "release", "create", tag, "--target", sha, latest_flag, "--title", tag,
            "--notes-file", str(notes_file), *files,
        ], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="command", required=True)
    subcommands.add_parser("version")
    release = subcommands.add_parser("publish")
    release.add_argument("artifacts", type=Path)
    release.add_argument("output", type=Path)
    args = parser.parse_args()
    if args.command == "version":
        print(f"CC_REMOTE_VERSION={build_version()}")
    else:
        publish(args.artifacts, args.output)


if __name__ == "__main__":
    main()
