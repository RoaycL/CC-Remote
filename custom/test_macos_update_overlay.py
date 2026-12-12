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
    def test_relaunch_after_gui_exit(self):
        source = Path(__file__).with_name("macos_silent_update.rs").read_text()
        script = source.split('const OPEN_AFTER_EXIT: &str = r#"', 1)[1].split('"#;', 1)[0]
        # Isolate LaunchServices, launchd and process listing from this Mac.
        script = script.replace("/usr/bin/open ", "mock_open ").replace(
            "/bin/launchctl ", "mock_launchctl ").replace("/bin/ps ", "mock_ps ")
        script = script.replace("/usr/bin/logger ", "echo ")
        script = """
sleep() { :; }
mock_launchctl() { echo 'state = running'; }
mock_ps() {
    echo "$exe --server"
    echo "$exe --cm"
    if [ "$opened" = yes ]; then echo "$exe "; fi
}
mock_open() {
    echo "open $*"
    if [ "$retry" != yes ] || [ "$1" = -n ]; then opened=yes; fi
}
""" + script
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp, "fake gui")
            exe.touch()
            old = f"{exe.stat().st_dev}:{exe.stat().st_ino}"
            for state, stamp, signal, expected in [
                ("", old, "", []),
                ("", "0:0", "cancel\n", []),
                ("opened=yes", "0:0", "", []),
                ("", "0:0", "", ["open app"]),
                ("retry=yes", "0:0", "", ["open app", "open -n app"]),
            ]:
                result = subprocess.run(
                    ["/bin/bash", "-c", state + "\n" + script, "test", "app",
                     str(exe), stamp, "99999999", "job"],
                    input=signal, capture_output=True, text=True, timeout=4, check=True)
                self.assertEqual(result.stdout.splitlines(), expected)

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
                ' & "transaction_started=1;" & unload_agent',
            ),
            (
                "standalone", standalone, "PRIVILEGED_UPDATE_BODY",
                ["app_name.to_string()", "std::process::id().to_string()", "update_source_path",
                 "get_active_username()", 'if is_installed_daemon { "0" } else { "1" }',
                 "expected_sha256", "expected_bundle_id", mode, signer, executable],
                "app_name, cur_pid, source_path, user_name, restore_owner, expected_sha256, "
                "expected_bundle_id, require_idle, signer_check, running_executable",
                " & kill_others & copy_files",
            ),
        )
        with tempfile.TemporaryDirectory() as directory:
            for name, script, body, arguments, parameters, mutation in cases:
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
                    self.assertRegex(script, r'if require_idle is "1".*--cc-update-idle;')
                    self.assertRegex(
                        script, r'if require_idle is not "legacy".*--cc-update-single-user',
                    )
                    self.assertRegex(script, r'if signer_check is not "".*update-signer')
                    transaction = re.search(r"(?m)^\s*set sh to .*", script)[0]
                    self.assertLess(transaction.index(" & check_signer"), transaction.index(" & check_idle"))
                    self.assertLess(transaction.index(" & check_idle & check_gui_users"), transaction.index(mutation))
                    if name == "standalone":
                        self.assertRegex(script, r"update-signer.*quoted form of running_executable")

    def test_silent_install_uses_protected_ipc_and_keeps_elevated_fallbacks(self):
        overlay = apply.Overlay(check=False)
        brand = apply.load_brand(apply.ROOT / "custom/brand.toml")
        apply.patch_macos_services(overlay, brand)
        apply.patch_macos_service_recovery(overlay)
        apply.patch_updater(overlay)
        apply.patch_macos_silent_update(overlay, brand)

        ipc = overlay.read("src/ipc.rs").decode()
        protected = ipc.split("if postfix == crate::POSTFIX_SERVICE {", 1)[1]
        self.assertIn("stream.peer_uid()", ipc.split("if config::is_service_ipc_postfix", 1)[0])
        self.assertIn("if macos_update_only {\n                                            break;", protected)
        self.assertLess(protected.index("::silent_update::handle"), protected.index("verify_sync_client"))
        self.assertEqual(ipc.count("::silent_update::handle"), 1)
        self.assertIn(
            "dispatch_cc_update_worker(&args);",
            overlay.read("src/service.rs").decode(),
        )

        macos = overlay.read("src/platform/macos.rs").decode()
        installers = (
            ("pub fn update_me()", "try_app", "update_me_from_app_dir(app_dir)"),
            ("pub(crate) fn install_cc_update(", "try_dmg",
             "update_me_from_source_with_policy(source, Some(confirmed))"),
        )
        for entry, silent, fallback in installers:
            with self.subTest(entry=entry):
                body = macos.split(entry, 1)[1].split("\n}", 1)[0]
                self.assertLess(body.index(f"silent_update::{silent}("), body.index(fallback))
        gui = macos.split("pub(crate) fn install_cc_update(", 1)[1].split("\n}", 1)[0]
        self.assertLess(gui.index("silent_update::arm_gui_update()"), gui.index("silent_update::try_dmg("))
        self.assertEqual(gui.count("silent_update::finish_gui_update(relaunch)"), 1)
        self.assertNotIn("open_updated_app(", gui)
        fallback = macos.split("fn update_me_from_source_with_policy(", 1)[1].split("\n}", 1)[0]
        self.assertIn("if cc_confirmed.is_none() && crate::common::is_server_running()", fallback)
        self.assertLess(fallback.index("if cc_confirmed.is_some() {\n        return Ok(());"),
                        fallback.index('match Command::new("open")'))
        model = overlay.read("flutter/lib/mydesk/updater/update_model.dart").decode()
        self.assertIn("_silentInstall = result['silent'] == true;", model)
        installer = overlay.read("src/platform/privileges_scripts/install.scpt").decode()
        self.assertIn('set sh1 to protect_app & "echo ', installer)
        with tempfile.TemporaryDirectory() as directory:
            source = Path(directory) / "install.applescript"
            source.write_text(installer, encoding="utf-8")
            subprocess.run(
                ["osacompile", "-o", str(source.with_suffix(".scpt")), str(source)],
                check=True, capture_output=True, text=True, timeout=15,
            )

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
