import os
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
            patch.object(release.subprocess, "check_output", return_value="v1.5.5-b117\n") as github,
        ):
            self.assertEqual(release.build_version(preview=True), "1.5.5+117")
        github.assert_called_once_with(
            ["gh", "api", "repos/{owner}/{repo}/releases/latest", "--jq", ".tag_name"],
            encoding="utf-8",
        )


if __name__ == "__main__":
    unittest.main()
