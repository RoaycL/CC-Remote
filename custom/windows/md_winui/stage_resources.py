"""Stage the self-contained Windows App SDK's PRI and WinUI assets."""

from pathlib import Path
import sys
import xml.etree.ElementTree as ET
from zipfile import ZipFile


def stage_resources(sdk: Path, output: Path, platform: str) -> None:
    for package in sdk.rglob("*.msix"):
        with ZipFile(package) as archive:
            files = {entry.filename.lower(): entry for entry in archive.infolist()
                     if not entry.is_dir()}
            if "microsoft.ui.xaml.dll" not in files:
                continue
            with archive.open(files["appxmanifest.xml"]) as manifest:
                identity = ET.parse(manifest).getroot().find("{*}Identity")
            if identity is None or identity.get("ProcessorArchitecture") != platform.lower():
                continue

            pri = files.get("resources.pri")
            if not pri or not pri.file_size:
                raise ValueError(f"{package.name} has no nonempty resources.pri")

            # Unqualified ms-appx URIs use the executable's resource index.
            # The Flutter runner has no PRI of its own, so keep the SDK's
            # index and its file-backed resources at their original paths.
            for name, entry in files.items():
                if name.endswith(".pri") or name.startswith("microsoft.ui.xaml/"):
                    archive.extract(entry, output)
            print(f"WinUI PRI: {package.name} -> {output / pri.filename}")
            return
    raise ValueError(f"No Windows App SDK framework MSIX for {platform} in {sdk}")


if __name__ == "__main__":
    sdk, dll, platform = sys.argv[1:]
    stage_resources(Path(sdk), Path(dll).parent, platform)
