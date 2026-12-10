"""Stage and verify the unpackaged runner's WinUI resource index."""

from hashlib import file_digest
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
import xml.etree.ElementTree as ET
from zipfile import ZipFile


PROJECT_DIR = Path(__file__).resolve().parent
RUNTIME_DLLS = (
    "Microsoft.UI.Xaml.dll",
    "Microsoft.UI.Xaml.Controls.dll",
    "Microsoft.UI.Windowing.Core.dll",
    "Microsoft.WindowsAppRuntime.dll",
    "MRM.dll",
)


def framework_package(sdk: Path, platform: str) -> Path:
    matches = []
    for package in sdk.rglob("*.msix"):
        with ZipFile(package) as archive:
            files = {name.lower(): name for name in archive.namelist()}
            if "microsoft.ui.xaml.dll" not in files:
                continue
            with archive.open(files["appxmanifest.xml"]) as manifest:
                identity = ET.parse(manifest).getroot().find("{*}Identity")
            if identity is not None and identity.get("ProcessorArchitecture") == platform.lower():
                matches.append(package)
    if len(matches) != 1:
        raise ValueError(f"Expected one Windows App SDK framework MSIX for {platform} in {sdk}, found {matches}")
    return matches[0]


def stage_resources(sdk: Path, output: Path, platform: str) -> Path:
    package = framework_package(sdk, platform)
    with ZipFile(package) as archive:
        files = {entry.filename.lower(): entry for entry in archive.infolist()
                 if not entry.is_dir()}
        pri = files.get("resources.pri")
        if not pri or not pri.file_size:
            raise ValueError(f"{package.name} has no nonempty resources.pri")
        # Unqualified ms-appx URIs use the runner's default resources.pri.
        # Keep the SDK index and its file-backed assets at their original paths.
        for name, entry in files.items():
            if name.endswith((".pri", ".xbf")) or name.startswith("microsoft.ui.xaml/"):
                archive.extract(entry, output)
    return package


def package_directory(name: str) -> Path:
    package = ET.parse(PROJECT_DIR / "packages.config").find(f"package[@id='{name}']")
    if package is None:
        raise ValueError(f"{name} is missing from packages.config")
    return PROJECT_DIR / "packages" / f"{name}.{package.attrib['version']}"


def dump_pri(makepri: Path, pri: Path, xml: Path) -> ET.Element:
    subprocess.run([makepri, "dump", "/if", pri, "/of", xml, "/dt", "detailed"],
                   check=True)
    return ET.parse(xml).getroot()


def primary_map(dump: ET.Element) -> ET.Element:
    for resource_map in dump.findall("{*}ResourceMap"):
        if resource_map.get("primary", "").lower() in ("true", "1"):
            return resource_map
    raise ValueError("No primary resource map in the MakePri dump")


def verify_framework_file(archive: ZipFile, entry: str, staged: Path) -> None:
    with archive.open(entry) as source, staged.open("rb") as copy:
        if file_digest(source, "sha256").digest() != file_digest(copy, "sha256").digest():
            raise ValueError(f"{staged} differs from {archive.filename}/{entry}")


def verify_pri(makepri: Path, output: Path, archive: ZipFile, xml: Path) -> None:
    files = {name.lower(): name for name in archive.namelist()}
    pri = output / "resources.pri"
    verify_framework_file(archive, files["resources.pri"], pri)
    resource_map = primary_map(dump_pri(makepri, pri, xml))
    name = resource_map.attrib["name"]
    theme_uri = f"ms-resource://{name}/Files/Microsoft.UI.Xaml/Themes/themeresources".lower()
    theme_uris = {f"{theme_uri}.xaml", f"{theme_uri}.xbf"}
    has_theme = False
    xbf_paths = set()
    for resource in resource_map.iterfind(".//{*}NamedResource"):
        is_theme = resource.attrib["uri"].lower() in theme_uris
        for candidate in resource.iterfind("{*}Candidate"):
            kind = candidate.get("type", "").lower()
            if kind == "path":
                value = candidate.findtext("{*}Value", "")
                if value.lower().endswith(".xbf"):
                    xbf_paths.add(value.replace("\\", "/"))
                    has_theme |= is_theme
            elif is_theme and kind in ("embedded", "embeddeddata"):
                has_theme = True
    if not has_theme:
        raise ValueError(f"No WinUI themeresources XBF in primary resource map {name}")
    for path in sorted(xbf_paths):
        file = output / path
        if not file.is_file() or not file.stat().st_size:
            raise ValueError(f"Missing or empty framework XBF: {path}")
        entry = files.get(path.lower())
        if entry is None:
            raise ValueError(f"{path} is missing from {archive.filename}")
        verify_framework_file(archive, entry, file)
    print(f"Verified SDK resources.pri ({name}): WinUI themeresources and "
          f"{len(xbf_paths)} loose framework XBF files")


def main(mode: str, dll: str, platform: str) -> None:
    sdk = package_directory("Microsoft.WindowsAppSDK")
    tools = package_directory("Microsoft.Windows.SDK.BuildTools")
    makepri_paths = [file for file in tools.rglob("makepri.exe") if file.parent.name == "x64"]
    if len(makepri_paths) != 1:
        raise ValueError(f"Expected one x64 MakePri.exe in {tools}, found {makepri_paths}")
    makepri = makepri_paths[0]
    output = Path(dll).resolve().parent
    package = (stage_resources(sdk, output, platform) if mode == "build"
               else framework_package(sdk, platform))
    with TemporaryDirectory(prefix="md-winui-pri-") as temporary, ZipFile(package) as archive:
        files = {name.lower(): name for name in archive.namelist()}
        for name in RUNTIME_DLLS:
            verify_framework_file(archive, files[name.lower()], output / name)
        verify_pri(makepri, output, archive, Path(temporary) / "staged.xml")
        print(f"Verified runtime DLLs from {sdk.name}/{package.name}")


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[1] not in ("build", "verify"):
        raise SystemExit("Usage: stage_resources.py <build|verify> <md_winui.dll> <platform>")
    main(*sys.argv[1:])
