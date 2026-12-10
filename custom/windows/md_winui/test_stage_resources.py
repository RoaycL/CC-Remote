from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
import xml.etree.ElementTree as ET

from stage_resources import verify_pri


class WinUIResourceTests(unittest.TestCase):
    def test_root_pri_must_contain_shell_xaml_and_the_winui_theme(self):
        framework = ET.fromstring("""
            <PriInfo><ResourceMap name="WinUI" primary="true">
                <NamedResource uri="ms-resource://WinUI/Files/Themes/Generic.xaml">
                    <Candidate type="Path"><Value>Themes\\Generic.xbf</Value></Candidate>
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
            theme = output / "Themes" / "Generic.xbf"
            theme.parent.mkdir()
            theme.write_bytes(b"XBF")
            with self.assertRaisesRegex(ValueError, "shell XAML.*Sidebar"):
                verify_pri(framework, framework, markup, output)
            verify_pri(framework, merged, markup, output)
            theme.unlink()
            with self.assertRaisesRegex(ValueError, "Missing or empty framework XBF"):
                verify_pri(framework, merged, markup, output)
