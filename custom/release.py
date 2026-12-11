#!/usr/bin/env python3
"""Stage the version, notes and verified assets for the CC Remote workflow."""

import argparse
from datetime import datetime, timezone
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tomllib


VERSION = re.compile(r"(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:\+([1-9][0-9]*))?")
TAG = re.compile(r"v([0-9]+\.[0-9]+\.[0-9]+)-b([0-9]+)")
REPOSITORY = "RoaycL/CC-Remote"
BRAND_PATH = Path(__file__).resolve().parent / "brand.toml"


def artifact_name():
    brand = tomllib.loads(BRAND_PATH.read_text(encoding="utf-8"))
    return brand.get("artifact_name") or brand["app_name"]


ARTIFACT_NAME = artifact_name()
ASSETS = {
    "windows-x64": f"{ARTIFACT_NAME}-{{stem}}-x86_64-windows.msi",
    "macos-arm64": f"{ARTIFACT_NAME}-{{stem}}-aarch64.dmg",
    "linux-x64": f"{ARTIFACT_NAME}-{{stem}}-x86_64-linux.deb",
}
SETUP_ASSET = f"{ARTIFACT_NAME}-{{stem}}-x86_64-windows-setup.exe"


def version_key(version):
    match = VERSION.fullmatch(version)
    if not match:
        raise ValueError(f"Unexpected version: {version}")
    parts = tuple(int(part or 0) for part in match.groups())
    if parts[0] > 255 or parts[1] > 255 or parts[2] > 65535 or parts[3] > 2147483647:
        raise ValueError(f"Version is outside installer limits: {version}")
    return parts


def release_tag(version):
    if not version_key(version)[3]:
        raise ValueError(f"Expected a CI build number in {version}")
    return f"v{version.replace('+', '-b')}"


def tagged_version(tag):
    match = TAG.fullmatch(tag)
    # Older releases still participate in version ordering and changelog ranges.
    version = f"{match[1]}+{match[2]}" if match else tag.removeprefix("v")
    try:
        version_key(version)
    except ValueError:
        return None
    return version


def build_version(*, preview=False, preview_build=None):
    if preview_build is not None and not preview:
        raise ValueError("An explicit preview build requires --preview")
    base = tomllib.loads(Path("Cargo.toml").read_text(encoding="utf-8"))["package"]["version"]
    ref = os.environ.get("GITHUB_REF", "")
    if ref.startswith("refs/tags/"):
        if preview:
            raise ValueError("Dispatch Windows previews from a branch")
        tag = ref.removeprefix("refs/tags/")
        match = TAG.fullmatch(tag)
        if not match or match[1] != base:
            raise ValueError(f"{tag} must match v{base}-b<build>")
        version = f"{base}+{match[2]}"
    elif preview_build is not None:
        version = f"{base}+{preview_build}"
    elif preview:
        tag = subprocess.check_output([
            "gh", "api", "repos/{owner}/{repo}/releases/latest", "--jq", ".tag_name",
        ], encoding="utf-8").strip()
        version = tagged_version(tag)
        if version is None:
            raise ValueError(f"Unexpected latest release tag: {tag}")
    else:
        version = f'{base}+{os.environ["GITHUB_RUN_NUMBER"]}'
    release_tag(version)
    return version


def changelog_notes(version, previous_tag):
    changelog = Path("CHANGELOG.md").read_text(encoding="utf-8")
    for candidate in (version, version.split("+")[0]):
        heading = rf"^## (?:\[v?{re.escape(candidate)}\]|v?{re.escape(candidate)})(?:[ \t].*)?$"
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


HISTORY_LIMIT = 50


def changelog_history(version):
    """Notes of the CHANGELOG builds before version, newest first: an
    updater several builds behind shows every version it skips."""
    changelog = Path("CHANGELOG.md").read_text(encoding="utf-8")
    sections = re.split(r"^## ", changelog, flags=re.MULTILINE)[1:]
    history = {}
    for section in sections:
        heading, _, body = section.partition("\n")
        candidate = heading.strip().strip("[]").removeprefix("v")
        try:
            key = version_key(candidate)
        except ValueError:
            continue
        if key[3] and key < version_key(version) and body.strip():
            history.setdefault(key, {"version": candidate, "notes": body.strip()})
    return [history[key] for key in sorted(history, reverse=True)[:HISTORY_LIMIT]]


def unpublished_notes(version, previous_tag):
    """The release page also lists the CHANGELOG builds between the previous
    published release and this one (builds whose CI never published), so a
    reader going from release to release sees every change. latest.json keeps
    only this build's notes: the updater shows its own history."""
    previous = tagged_version(previous_tag) if previous_tag else None
    if not previous:
        return ""
    low, high = version_key(previous), version_key(version)
    parts = [
        f"### {entry['version']}（未单独发布）\n\n{entry['notes']}"
        for entry in changelog_history(version)
        if low < version_key(entry["version"]) < high
    ]
    return "\n\n".join(parts)


def stage_assets(version, artifacts, output, notes):
    stem = version.replace("+", "-")
    assets = {}
    output.mkdir(exist_ok=True)
    for platform, pattern in (*ASSETS.items(), (None, SETUP_ASSET)):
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
        checksum = f"{sha256}  {filename}\n"
        if platform is None and source.with_name(f"{filename}.sha256").read_text(
            encoding="utf-8"
        ) != checksum:
            raise ValueError(f"CI checksum mismatch for {filename}")
        shutil.copyfile(source, output / filename)
        (output / f"{filename}.sha256").write_text(
            checksum, encoding="utf-8"
        )
        if platform is None:
            continue
        assets[platform] = {
            "url": f"https://github.com/{REPOSITORY}/releases/download/{release_tag(version)}/{filename}",
            "sha256": sha256,
            "size": size,
        }

    published_at = datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
    manifest = {
        "version": version, "notes": notes, "history": changelog_history(version),
        "published_at": published_at, "assets": assets,
    }
    data = (json.dumps(manifest, ensure_ascii=False, indent=2) + "\n").encode("utf-8")
    if len(data) > 1024**2:
        raise ValueError("Release manifest exceeds the updater's 1 MiB limit")
    (output / "latest.json").write_bytes(data)


def publish(artifacts, output):
    if os.environ["GITHUB_REPOSITORY"].casefold() != REPOSITORY.casefold():
        raise ValueError(f"Only {REPOSITORY} can publish this update channel")
    version = build_version()
    tag = release_tag(version)
    releases = json.loads(subprocess.check_output([
        "gh", "release", "list", "--exclude-pre-releases", "--limit", "100",
        "--json", "tagName,isDraft,isLatest",
    ], text=True))
    latest = next((release["tagName"] for release in releases if release["isLatest"]), None)
    latest_version = tagged_version(latest) if latest else None
    make_latest = latest_version is None or version_key(version) >= version_key(latest_version)
    earlier = [
        (version_key(candidate), entry["tagName"])
        for entry in releases if not entry["isDraft"]
        if (candidate := tagged_version(entry["tagName"])) and version_key(candidate) < version_key(version)
    ]
    previous = max(earlier)[1] if earlier else None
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
    skipped = unpublished_notes(version, previous)
    page = f"{notes}\n\n{skipped}" if skipped else notes
    notes_file.write_text(page + "\n", encoding="utf-8")
    names = [
        pattern.format(stem=version.replace("+", "-")) + suffix
        for pattern in (*ASSETS.values(), SETUP_ASSET) for suffix in ("", ".sha256")
    ]
    lookup = subprocess.run(
        ["gh", "release", "view", tag, "--json", "isDraft"], capture_output=True, text=True,
    )
    if lookup.returncode != 0:
        subprocess.run([
            "gh", "release", "create", tag, "--target", sha, "--draft", "--title", tag,
            "--notes-file", str(notes_file),
        ], check=True)
    elif not json.loads(lookup.stdout)["isDraft"]:
        # Clobber deletes existing assets before uploading replacements.
        subprocess.run(["gh", "release", "edit", tag, "--draft=true"], check=True)
    subprocess.run([
        "gh", "release", "upload", tag, "--clobber", *(str(output / name) for name in names),
    ], check=True)
    subprocess.run([
        "gh", "release", "upload", tag, "--clobber", str(output / "latest.json"),
    ], check=True)
    uploaded = json.loads(subprocess.check_output([
        "gh", "release", "view", tag, "--json", "assets",
    ], text=True))["assets"]
    sizes = {asset["name"]: asset["size"] for asset in uploaded if asset["state"] == "uploaded"}
    for name in [*names, "latest.json"]:
        if sizes.get(name) != (output / name).stat().st_size:
            raise ValueError(f"Release asset missing or incomplete: {name}")
    subprocess.run([
        "gh", "release", "edit", tag, "--draft=false",
        f"--latest={str(make_latest).lower()}", "--target", sha,
        "--title", tag, "--notes-file", str(notes_file),
    ], check=True)


def preview_tag(branch, run_number):
    sanitized = re.sub(r"[^A-Za-z0-9_-]+", "-", branch).strip("-") or "branch"
    return f"preview-{sanitized}-{run_number}"


def preview_notes(branch, sha):
    branch = re.sub("uu", "…", branch, flags=re.IGNORECASE)
    notes = (
        "此预览版仅供手动下载和测试。应用内更新仅推送正式版。\n\n"
        f"分支 `{branch}`，提交 `{sha[:7]}`。"
    )
    try:
        changelog = Path("CHANGELOG.md").read_text(encoding="utf-8")
    except FileNotFoundError:
        return notes
    sections = re.split(r"(?m)(?=^## )", changelog, maxsplit=2)
    if len(sections) > 1:
        _, _, body = sections[1].partition("\n")
        changes = "\n".join(line for line in body.splitlines() if "uu" not in line.casefold()).strip()
        if changes:
            notes += f"\n\n## 更新内容\n\n{changes}"
    return notes


def publish_preview(artifacts, stem):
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

    paths = []
    for name in (f"{stem}.msi", f"{stem}-setup.exe"):
        source = artifacts / name
        size = source.stat().st_size
        if not 0 < size <= 1024**3:
            raise ValueError(f"Invalid installer size for {name}: {size}")
        with source.open("rb") as artifact:
            sha256 = hashlib.file_digest(artifact, "sha256").hexdigest()
        checksum = f"{sha256}  {name}\n"
        checksum_path = source.with_name(f"{name}.sha256")
        if name.endswith(".exe") and checksum_path.read_text(encoding="utf-8") != checksum:
            raise ValueError(f"CI checksum mismatch for {name}")
        checksum_path.write_text(checksum, encoding="utf-8")
        paths.extend((str(source), str(checksum_path)))

    subprocess.run([
        "gh", "release", "create", tag, "--prerelease", "--latest=false", "--target", sha,
        "--title", f"预览版 {branch} #{run_number}", "--notes", preview_notes(branch, sha), *paths,
    ], check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    subcommands = parser.add_subparsers(dest="command", required=True)
    version = subcommands.add_parser("version")
    version.add_argument("--preview", action="store_true")
    version.add_argument("--preview-build", type=int)
    release = subcommands.add_parser("publish")
    release.add_argument("artifacts", type=Path)
    release.add_argument("output", type=Path)
    preview = subcommands.add_parser("preview")
    preview.add_argument("artifacts", type=Path)
    preview.add_argument("stem")
    args = parser.parse_args()
    if args.command == "version":
        resolved = build_version(preview=args.preview, preview_build=args.preview_build)
        print(f"CC_REMOTE_VERSION={resolved}")
    elif args.command == "preview":
        publish_preview(args.artifacts, args.stem)
    else:
        publish(args.artifacts, args.output)


if __name__ == "__main__":
    main()
