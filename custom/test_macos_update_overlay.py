import plistlib
import re
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import apply


@unittest.skipUnless(sys.platform == "darwin", "requires macOS AppleScript and codesign")
class MacosUpdateOverlayTests(unittest.TestCase):
    def test_privileged_update_argument_contract(self):
        overlay = apply.Overlay(check=False)
        apply.patch_updater(overlay)
        rust = overlay.read("src/platform/macos.rs").decode()
        launchd = overlay.read("src/platform/privileges_scripts/update.scpt").decode()
        standalone = rust.split('const PRIVILEGED_UPDATE_BODY: &str = r#"', 1)[1].split('"#;', 1)[0]
        mode = 'match cc_confirmed { Some(false) => "1", Some(true) => "0", None => "legacy" }'
        signer = "cc_update_signer_check(cc_confirmed)"
        executable = 'if cc_confirmed.is_some() { std::env::current_exe()? } else { PathBuf::new() }'
        cases = (
            (
                "launchd", launchd, "update_script_body",
                ["&get_active_username()", "&current_pid", "update_source_path", "expected_sha256",
                 mode, signer],
                "user, cur_pid, source_path, expected_sha256, require_idle, signer_check",
                ["contract-user", "12345", "/tmp/update.dmg", "a" * 64],
                [], "launchctl bootout",
            ),
            (
                "standalone", standalone, "PRIVILEGED_UPDATE_BODY",
                ["app_name.to_string()", "std::process::id().to_string()", "update_source_path",
                 "get_active_username()", 'if is_installed_daemon { "0" } else { "1" }',
                 "expected_sha256", "expected_bundle_id", mode, signer, executable],
                "app_name, cur_pid, source_path, user_name, restore_owner, expected_sha256, "
                "expected_bundle_id, require_idle, signer_check, running_executable",
                ["MyDesk", "12345", "/tmp/update.dmg", "contract-user", "1", "a" * 64,
                 "com.mydesk.contract-test"],
                ["/tmp/running MyDesk"], "pids=$(pgrep",
            ),
        )
        with tempfile.TemporaryDirectory() as directory:
            for name, script, body, arguments, parameters, values, fallback, mutation in cases:
                with self.subTest(path=name):
                    caller = rust.split(f'.arg("-e")\n            .arg({body})', 1)[1]
                    caller = caller.split(";" if name == "launchd" else ".output()", 1)[0]
                    actual = re.findall(r"\.arg\((.*?)\)(?=\s*(?:\.arg\(|$))", caller, re.S)
                    self.assertEqual([" ".join(arg.split()) for arg in actual], arguments)
                    handler = re.search(r"on run \{([^}]+)\}", script)[1]
                    self.assertEqual(handler, parameters)
                    self.assertEqual(len(handler.split(", ")), len(arguments))

                    source = Path(directory) / f"{name}.applescript"
                    source.write_text(script, encoding="utf-8")
                    subprocess.run(
                        ["osacompile", "-o", str(source.with_suffix(".scpt")), str(source)],
                        check=True, capture_output=True, text=True, timeout=15,
                    )
                    # Read the generated shell command without entering the privileged installer.
                    inspect = re.sub(r"(?m)^\s*do shell script sh with prompt .*", "return sh", script)
                    for policy in ("1", "0", "legacy"):
                        with self.subTest(policy=policy):
                            signer_script = "" if policy == "legacy" else "exit 42"
                            shell = subprocess.check_output(
                                ["osascript", "-e", inspect, *values, policy, signer_script,
                                 *([""] if fallback and policy == "legacy" else fallback)],
                                text=True, timeout=15,
                            )
                            installed_service = re.escape("/Contents/MacOS/service'")
                            idle = rf";'[^']+{installed_service} --cc-update-idle;"
                            single_user = (rf";'[^']+{installed_service} "
                                           r"--cc-update-single-user \$\(/usr/bin/id -u 'contract-user'\);")
                            if policy == "legacy":
                                self.assertNotIn("update-signer", shell)
                                self.assertNotIn("--cc-update-single-user", shell)
                            else:
                                signer_command = ";/bin/sh -ec 'exit 42' update-signer"
                                if fallback:
                                    self.assertIn('"$verified_dir" \'/tmp/running MyDesk\';', shell)
                                gui_check = re.search(single_user, shell)
                                self.assertIsNotNone(gui_check)
                                self.assertLess(shell.index(signer_command), gui_check.start())
                                self.assertLess(gui_check.start(), shell.rindex(mutation))
                            if policy == "1":
                                idle_check = re.search(idle, shell)
                                self.assertIsNotNone(idle_check)
                                self.assertLess(idle_check.start(), gui_check.start())
                            else:
                                self.assertNotIn("--cc-update-idle", shell)

    def test_ad_hoc_update_rejects_tampered_bundle(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            installed = root / "Installed.app"
            candidate = root / "Candidate.app"
            executable = installed / "Contents/MacOS/test"
            executable.parent.mkdir(parents=True)
            shutil.copy("/usr/bin/true", executable)
            info = plistlib.dumps({
                "CFBundleIdentifier": "com.mydesk.update-test",
                "CFBundleExecutable": "test",
                "CFBundlePackageType": "APPL",
            })
            (installed / "Contents/Info.plist").write_bytes(info)
            subprocess.run(["codesign", "--force", "--sign", "-", str(installed)],
                           check=True, capture_output=True, timeout=10)
            shutil.copytree(installed, candidate)
            command = [
                "/bin/sh", str(apply.ROOT / "custom/verify-macos-update-signer.sh"),
                str(installed), str(candidate), directory,
            ]
            subprocess.run(command, check=True, capture_output=True, timeout=10)
            (candidate / "Contents/Info.plist").write_bytes(info + b"\n")
            result = subprocess.run(command, capture_output=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)


if __name__ == "__main__":
    unittest.main()
