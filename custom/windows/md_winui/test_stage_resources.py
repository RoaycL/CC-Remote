from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
import xml.etree.ElementTree as ET
from zipfile import ZipFile

from stage_resources import verify_pri


class WinUIResourceTests(unittest.TestCase):
    def test_root_pri_must_contain_shell_xaml_and_the_winui_theme(self):
        theme_path = "Microsoft.UI.Xaml/Themes/themeresources.xbf"
        framework = ET.fromstring(f"""
            <PriInfo><ResourceMap name="WinUI" primary="true">
                <NamedResource uri="ms-resource://WinUI/Files/Microsoft.UI.Xaml/Themes/themeresources.xaml">
                    <Candidate type="Path"><Value>{theme_path}</Value></Candidate>
                </NamedResource>
            </ResourceMap></PriInfo>
        """)
        merged = ET.fromstring(ET.tostring(framework))
        markup = {"Sidebar": "<Grid/>"}
        sidebar = ET.SubElement(merged.find("ResourceMap"), "NamedResource",
                               uri="ms-resource://WinUI/md_winui/Sidebar")
        candidate = ET.SubElement(sidebar, "Candidate", type="String")
        ET.SubElement(candidate, "Value").text = markup["Sidebar"]

        with TemporaryDirectory() as directory:
            output = Path(directory)
            theme = output / theme_path
            theme.parent.mkdir(parents=True)
            theme.write_bytes(b"XBF")
            package = output / "framework.msix"
            with ZipFile(package, "w") as archive:
                archive.writestr(theme_path, b"XBF")
            with ZipFile(package) as archive:
                with self.assertRaisesRegex(ValueError, "shell XAML.*Sidebar"):
                    verify_pri(framework, framework, markup, output, archive)
                verify_pri(framework, merged, markup, output, archive)
                theme.write_bytes(b"OLD")
                with self.assertRaisesRegex(ValueError, r"themeresources\.xbf differs"):
                    verify_pri(framework, merged, markup, output, archive)
                theme.unlink()
                with self.assertRaisesRegex(ValueError, "Missing or empty framework XBF"):
                    verify_pri(framework, merged, markup, output, archive)
