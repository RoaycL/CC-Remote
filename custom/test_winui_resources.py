from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from zipfile import ZipFile

from windows.md_winui.stage_resources import stage_resources


class WinUIResourceTests(unittest.TestCase):
    def test_stages_x64_framework_index_at_exe_root_and_keeps_asset_paths(self):
        with TemporaryDirectory() as directory:
            root = Path(directory)
            sdk = root / "sdk"
            sdk.mkdir()
            output = root / "Release"
            output.mkdir()
            (output / "md_winui.pri").write_bytes(b"DLL index")
            theme = "Microsoft.UI.Xaml/Themes/themeresources.xbf"
            control = "Themes/Generic.xbf"
            for platform in ("x86", "x64"):
                with ZipFile(sdk / f"framework-{platform}.msix", "w") as archive:
                    archive.writestr("AppxManifest.xml",
                                     '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/windows10">'
                                     f'<Identity ProcessorArchitecture="{platform}"/></Package>')
                    archive.writestr("Microsoft.UI.Xaml.dll", b"WinUI runtime")
                    archive.writestr("resources.pri", f"{platform} index")
                    archive.writestr("en-US/resources.pri", f"{platform} language index")
                    archive.writestr(theme, b"Theme resources")
                    archive.writestr(control, b"Control resources")

            stage_resources(sdk, output, "x64")

            self.assertEqual((output / "resources.pri").read_bytes(), b"x64 index")
            self.assertEqual((output / "en-US/resources.pri").read_bytes(), b"x64 language index")
            self.assertEqual((output / theme).read_bytes(), b"Theme resources")
            self.assertEqual((output / control).read_bytes(), b"Control resources")


if __name__ == "__main__":
    unittest.main()
