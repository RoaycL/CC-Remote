from contextlib import chdir
import hashlib
import json
import os
from pathlib import Path
from subprocess import CompletedProcess
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch

import release


class PreviewReleaseTests(unittest.TestCase):
    def test_preview_tag_sanitizes_branch(self):
        self.assertEqual(
            release.preview_tag("feature/windows.修复", "120"),
            "preview-feature-windows-120",
        )

    def test_preview_version_uses_latest_published_release(self):
        with (
            patch.dict(os.environ, {"GITHUB_REF": "refs/heads/native-core", "GITHUB_RUN_NUMBER": "120"}),
            patch.object(release.subprocess, "check_output", return_value="v1.5.4-b117\n") as github,
        ):
            self.assertEqual(release.build_version(preview=True), "1.5.4+117")
        github.assert_called_once_with(
            ["gh", "api", "repos/{owner}/{repo}/releases/latest", "--jq", ".tag_name"],
            encoding="utf-8",
        )

    def test_preview_publishes_only_windows_assets_with_chinese_notes(self):
        sha = "a" * 40
        env = {"GITHUB_REF_NAME": "native-core", "GITHUB_RUN_NUMBER": "120", "GITHUB_SHA": sha}
        stem = "CC-Remote-1.5.5-117-x86_64-windows"
        with TemporaryDirectory() as tmp, chdir(tmp), patch.dict(os.environ, env):
            Path("CHANGELOG.md").write_text(
                "## 1.5.5+118\n\n- 修复窗口显示。\n- UU 内部备注。\n", encoding="utf-8",
            )
            artifacts = Path("artifacts")
            artifacts.mkdir()
            (artifacts / "latest.json").write_text("{}", encoding="utf-8")
            msi = artifacts / f"{stem}.msi"
            setup = artifacts / f"{stem}-setup.exe"
            msi.write_bytes(b"MSI")
            setup.write_bytes(b"setup")
            setup_checksum = setup.with_suffix(".exe.sha256")
            setup_checksum.write_text(
                f"{hashlib.sha256(b'setup').hexdigest()}  {setup.name}\n", encoding="utf-8",
            )
            with patch.object(release.subprocess, "run", return_value=CompletedProcess([], 1)) as run:
                release.publish_preview(artifacts, stem)

            command = next(
                call.args[0] for call in run.call_args_list if call.args[0][:3] == ["gh", "release", "create"]
            )
            self.assertEqual(command[3], "preview-native-core-120")
            self.assertIn("--prerelease", command)
            self.assertIn("--latest=false", command)
            self.assertEqual(command[command.index("--target") + 1], sha)
            msi_checksum = msi.with_suffix(".msi.sha256")
            self.assertCountEqual(
                (arg for arg in command if Path(arg).parent == artifacts),
                map(str, (msi, msi_checksum, setup, setup_checksum)),
            )
            self.assertEqual(
                msi_checksum.read_text(encoding="utf-8"), f"{hashlib.sha256(b'MSI').hexdigest()}  {msi.name}\n",
            )
            notes = command[command.index("--notes") + 1]
            self.assertIn("修复窗口显示。", notes)
            self.assertNotIn("uu", notes.casefold())
            self.assertNotIn("1.5.5+118", notes)


class StableReleaseTests(unittest.TestCase):
    def test_stable_notes_use_the_previous_stable_release(self):
        env = {"GITHUB_REPOSITORY": release.REPOSITORY, "GITHUB_REF": "refs/tags/v1.5.5-b120"}
        output = Path("release-assets")
        stable = {"tagName": "v1.5.5-b117", "isDraft": False, "isLatest": True}
        previews = [
            {"tagName": tag, "isDraft": False, "isLatest": False}
            for tag in ("v1.5.5-b119", "preview-native-core-118")
        ]

        def check_output(command, **kwargs):
            if command[:3] == ["gh", "release", "list"]:
                return json.dumps([stable] if "--exclude-pre-releases" in command else [*previews, stable])
            if command == ["git", "rev-parse", "HEAD"]:
                return "a" * 40
            if command == ["gh", "release", "view", "v1.5.5-b120", "--json", "assets"]:
                return json.dumps({"assets": [
                    {"name": path.name, "size": path.stat().st_size, "state": "uploaded"} for path in output.iterdir()
                ]})
            self.fail(f"Unexpected command: {command}")

        with TemporaryDirectory() as tmp, chdir(tmp), patch.dict(os.environ, env):
            Path("Cargo.toml").write_text('[package]\nversion = "1.5.5"\n', encoding="utf-8")
            Path("CHANGELOG.md").write_text(
                "## 1.5.5+120\n正式版更新\n## 1.5.5+119\n预览版更新\n## 1.5.5+117\n上次正式版更新\n", encoding="utf-8",
            )
            artifacts = Path("artifacts")
            download = artifacts / "ci"
            download.mkdir(parents=True)
            for pattern in release.ASSETS.values():
                (download / pattern.format(stem="1.5.5-120")).write_bytes(b"installer")
            setup = download / release.SETUP_ASSET.format(stem="1.5.5-120")
            setup.write_bytes(b"setup")
            setup.with_suffix(".exe.sha256").write_text(
                f"{hashlib.sha256(b'setup').hexdigest()}  {setup.name}\n", encoding="utf-8",
            )
            with (
                patch.object(release.subprocess, "check_output", side_effect=check_output),
                patch.object(release.subprocess, "run", return_value=CompletedProcess([], 1)),
            ):
                release.publish(artifacts, output)

            notes = Path("notes.md").read_text(encoding="utf-8")
            self.assertIn("1.5.5+119（未单独发布）\n\n预览版更新", notes)
            self.assertNotIn("上次正式版更新", notes)


if __name__ == "__main__":
    unittest.main()
