from pathlib import Path
from tempfile import TemporaryDirectory
import unittest
from unittest.mock import patch
from zipfile import ZipFile

from stage_resources import verify_pri


THEME_PATH = "Microsoft.UI.Xaml/Themes/themeresources.xbf"
THEME_DUMP = """<?xml version="1.0" encoding="UTF-16" standalone="yes"?>
<PriInfo>
    <ResourceMap name="Microsoft.WindowsAppRuntime.1.6" version="1.0" primary="true">
        <ResourceMapSubtree name="Files">
            <ResourceMapSubtree name="Microsoft.UI.Xaml">
                <ResourceMapSubtree name="Themes">
                    <NamedResource name="themeresources.{extension}"
                        uri="ms-resource://Microsoft.WindowsAppRuntime.1.6/Files/Microsoft.UI.Xaml/Themes/themeresources.{extension}">
                        <Candidate qualifiers="Contrast-standard" type="{kind}">
                            <QualifierSet>
                                <Qualifier name="Contrast" value="standard" priority="700" scoreAsDefault="1.000" />
                            </QualifierSet>
                            <Value>{value}</Value>
                        </Candidate>
                    </NamedResource>
                </ResourceMapSubtree>
            </ResourceMapSubtree>
        </ResourceMapSubtree>
    </ResourceMap>
</PriInfo>
"""


class WinUIResourceTests(unittest.TestCase):
    def setUp(self):
        self.output = Path(self.enterContext(TemporaryDirectory()))
        self.package = self.output / "framework.msix"
        self.pri = self.output / "resources.pri"
        self.pri.write_bytes(b"SDK PRI")
        self.xml = self.output / "dump.xml"
        self.makepri = Path("makepri.exe")
        self.enterContext(patch("stage_resources.subprocess.run"))

    def test_utf16_dump_with_embedded_theme_requires_the_original_sdk_pri(self):
        dump = THEME_DUMP.format(extension="xbf", kind="Embedded", value="WEJGAA==")
        self.xml.write_bytes(dump.encode("utf-16"))
        with ZipFile(self.package, "w") as archive:
            archive.writestr("resources.pri", b"SDK PRI")
        with ZipFile(self.package) as archive:
            verify_pri(self.makepri, self.output, archive, self.xml)

            wrong_subtree = dump.replace('name="Files"', 'name="Strings"').replace("/Files/", "/Strings/")
            self.xml.write_bytes(wrong_subtree.encode("utf-16"))
            with self.assertRaisesRegex(ValueError, "No WinUI themeresources XBF"):
                verify_pri(self.makepri, self.output, archive, self.xml)

            self.xml.write_bytes(dump.encode("utf-16"))
            self.pri.write_bytes(b"OLD PRI")
            with self.assertRaisesRegex(ValueError, r"resources\.pri differs"):
                verify_pri(self.makepri, self.output, archive, self.xml)

    def test_path_backed_theme_requires_the_original_xbf_file(self):
        dump = THEME_DUMP.format(extension="xaml", kind="Path", value=THEME_PATH.replace("/", "\\"))
        self.xml.write_bytes(dump.encode("utf-16"))
        theme = self.output / THEME_PATH
        theme.parent.mkdir(parents=True)
        theme.write_bytes(b"XBF")
        with ZipFile(self.package, "w") as archive:
            archive.writestr("resources.pri", b"SDK PRI")
            archive.writestr(THEME_PATH, b"XBF")
        with ZipFile(self.package) as archive:
            verify_pri(self.makepri, self.output, archive, self.xml)
            theme.write_bytes(b"OLD")
            with self.assertRaisesRegex(ValueError, r"themeresources\.xbf differs"):
                verify_pri(self.makepri, self.output, archive, self.xml)
            theme.unlink()
            with self.assertRaisesRegex(ValueError, "Missing or empty framework XBF"):
                verify_pri(self.makepri, self.output, archive, self.xml)
