"""Build and verify the unpackaged runner's WinUI resource index."""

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


def primary_map(dump: ET.Element) -> str:
    for resource_map in dump.findall("{*}ResourceMap"):
        if resource_map.get("primary", "").lower() in ("true", "1"):
            return resource_map.attrib["name"]
    raise ValueError("No primary resource map in the MakePri dump")


def named_resources(dump: ET.Element) -> dict[str, ET.Element]:
    return {resource.attrib["uri"].lower(): resource
            for resource in dump.iterfind(".//{*}NamedResource")}


def shell_markup() -> dict[str, str]:
    return {file.stem: file.read_text(encoding="utf-8-sig")
            for file in sorted(PROJECT_DIR.glob("*.xaml"))}


def build_pri(makepri: Path, framework_index: Path, name: str,
              markup: dict[str, str], work: Path) -> Path:
    inputs = work / "inputs"
    inputs.mkdir()
    (inputs / "framework.pri").write_bytes(framework_index.read_bytes())
    config = work / "priconfig.xml"
    subprocess.run([makepri, "createconfig", "/cf", config, "/dq", "en-US"], check=True)
    config_xml = ET.parse(config)
    packaging = config_xml.find("packaging")
    if packaging is not None:
        config_xml.getroot().remove(packaging)
    index = config_xml.find("index")
    if index is None:
        raise ValueError("No index in the MakePri configuration")
    if not any(item.get("type", "").lower() == "pri"
               for item in index.findall("indexer-config")):
        ET.SubElement(index, "indexer-config", {"type": "PRI"})
    config_xml.write(config, encoding="utf-8", xml_declaration=True)
    resources = ET.Element("root")
    for key, value in markup.items():
        entry = ET.SubElement(resources, "data", {"name": key, "xml:space": "preserve"})
        ET.SubElement(entry, "value").text = value
    ET.ElementTree(resources).write(inputs / "md_winui.resw", encoding="utf-8",
                                    xml_declaration=True)
    # Keep the framework's map name for its existing ms-resource URIs.
    merged = work / "resources.pri"
    subprocess.run([makepri, "new", "/pr", inputs, "/cf", config, "/in", name,
                    "/of", merged], check=True)
    return merged


def candidates(entry: ET.Element) -> set:
    return {
        (candidate.get("type", "").lower(), candidate.findtext("{*}Value", ""),
         tuple(sorted((item.attrib["name"].lower(), item.attrib["value"].lower())
                      for item in candidate.iterfind("./{*}QualifierSet/{*}Qualifier"))))
        for candidate in entry.findall("{*}Candidate")
    }


def verify_framework_file(archive: ZipFile, entry: str, staged: Path) -> None:
    with archive.open(entry) as source, staged.open("rb") as copy:
        if file_digest(source, "sha256").digest() != file_digest(copy, "sha256").digest():
            raise ValueError(f"{staged} differs from {archive.filename}/{entry}")


def verify_pri(framework: ET.Element, merged: ET.Element,
               markup: dict[str, str], output: Path, archive: ZipFile) -> None:
    name = primary_map(framework)
    if primary_map(merged) != name:
        raise ValueError(f"Merged PRI changed the WinUI resource map {name}")
    original = named_resources(framework)
    staged = named_resources(merged)
    if not original:
        raise ValueError("No framework resources in the Windows App SDK PRI")
    xbf_paths = set()
    for uri, entry in original.items():
        original_candidates = candidates(entry)
        if uri not in staged or not original_candidates.issubset(candidates(staged[uri])):
            raise ValueError(f"Merged PRI lost framework resources for {uri}")
        for kind, value, _ in original_candidates:
            if kind == "path" and value.lower().endswith(".xbf"):
                xbf_paths.add(value.replace("\\", "/"))
    if not xbf_paths:
        raise ValueError("No framework XBF paths in the Windows App SDK PRI")
    files = {name.lower(): name for name in archive.namelist()}
    for path in sorted(xbf_paths):
        file = output / path
        if not file.is_file() or not file.stat().st_size:
            raise ValueError(f"Missing or empty framework XBF: {path}")
        entry = files.get(path.lower())
        if entry is None:
            raise ValueError(f"{path} is missing from {archive.filename}")
        verify_framework_file(archive, entry, file)
    for key, value in markup.items():
        uri = f"ms-resource://{name}/md_winui/{key}".lower()
        if uri not in staged or not any(
            kind == "string" and candidate_value == value
            for kind, candidate_value, _ in candidates(staged[uri])
        ):
            raise ValueError(f"Missing or incorrect shell XAML in the merged PRI: {key}.xaml")
    print(f"Verified {name}: {len(original)} framework resources, "
          f"{len(xbf_paths)} framework XBF paths and {len(markup)} md_winui XAML resources")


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
    markup = shell_markup()
    with TemporaryDirectory(prefix="md-winui-pri-") as temporary, ZipFile(package) as archive:
        work = Path(temporary)
        files = {name.lower(): name for name in archive.namelist()}
        for name in RUNTIME_DLLS:
            verify_framework_file(archive, files[name.lower()], output / name)
        framework_index = work / "framework.pri"
        framework_index.write_bytes(archive.read(files["resources.pri"]))
        framework = dump_pri(makepri, framework_index, work / "framework.xml")
        staged = output / "resources.pri"
        if mode == "build":
            staged = build_pri(makepri, framework_index, primary_map(framework), markup, work)
        verify_pri(framework, dump_pri(makepri, staged, work / "staged.xml"), markup, output, archive)
        if mode == "build":
            (output / "resources.pri").write_bytes(staged.read_bytes())
        print(f"Verified runtime DLLs from {sdk.name}/{package.name}")


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[1] not in ("build", "verify"):
        raise SystemExit("Usage: stage_resources.py <build|verify> <md_winui.dll> <platform>")
    main(*sys.argv[1:])
