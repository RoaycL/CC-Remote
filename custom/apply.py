#!/usr/bin/env python3
"""Apply the MyDesk build-time overlay to the checkout containing this script."""

import argparse
import difflib
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import re
import stat
import struct
import subprocess
import sys
import tempfile
import tomllib
from urllib.parse import urlsplit


ROOT = Path(__file__).resolve().parent.parent
CONFIG = "libs/hbb_common/src/config.rs"
MACOS = "flutter/macos"
PROJECT = f"{MACOS}/Runner.xcodeproj"
PUBLIC_ORG = "com.carriez"
PUBLIC_ID = "com.carriez.rustdesk"
UPSTREAM_API_FALLBACK = "9adcded699f6cd776a3618325c48fcacb2152219301b4cb0965bd202817334b9"


class PatchError(Exception):
    pass


class Overlay:
    def __init__(self, check):
        self.check = check
        self.originals = {}
        self.outputs = {}

    def read(self, path, *, optional=False):
        if path not in self.originals:
            try:
                content = (ROOT / path).read_bytes()
            except FileNotFoundError:
                if not optional:
                    raise PatchError(f"{path}: target file is missing") from None
                content = None
            self.originals[path] = content
        return self.outputs.get(path, self.originals[path])

    def matched(self, path, anchor, state):
        if self.check:
            print(f"{path}: {anchor} [{state}]")

    def literal(self, path, anchor, old, new, count=1):
        source = self.read(path).decode("utf-8")
        # Match the longer form first when one form contains the other.
        forms = sorted({old, new}, key=len, reverse=True)
        pattern = re.compile("|".join(map(re.escape, forms)))
        matches = pattern.findall(source)
        if len(matches) != count or (old != new and len(set(matches)) != 1):
            raise PatchError(f"{path}: {anchor}: expected {count} upstream or patched "
                             f"occurrences, found {len(matches)} (mixed states are invalid)")
        patched = matches[0] == new
        self.outputs[path] = (source if patched else pattern.sub(lambda _: new, source)).encode()
        self.matched(path, anchor, "applied" if patched else "upstream")

    def server_line(self, path, name, pattern, upstream_hash, template, value):
        source = self.read(path).decode("utf-8")
        matches = list(re.finditer(pattern, source, re.MULTILINE))
        if len(matches) != 1:
            raise PatchError(f"{path}: {name}: expected one declaration, found {len(matches)}")
        match = matches[0]
        line = match["line"]
        template += f" // MYDESK_{name}"
        managed = re.escape(template).replace("@VALUE@", r'"[^"\n]*"')
        patched = re.fullmatch(managed, line) is not None
        if not patched and digest(line.encode()) != upstream_hash:
            raise PatchError(f"{path}: {name}: upstream declaration changed")
        self.outputs[path] = (
            source[:match.start("line")] + template.replace("@VALUE@", json.dumps(value))
            + source[match.end("line"):]
        ).encode()
        self.matched(path, name, "applied" if patched else "upstream")

    def asset(self, path, data, upstream_hash=None):
        original = self.read(path, optional=upstream_hash is None)
        if original != data and original is not None and digest(original) != upstream_hash:
            raise PatchError(f"{path}: asset anchor: expected upstream bytes or the generated asset")
        self.outputs[path] = data
        state = "applied" if original == data else "absent" if original is None else "upstream"
        self.matched(path, "asset", state)

    def finish(self, dry_run):
        changed = 0
        for path, output in self.outputs.items():
            original = self.originals[path]
            if output == original:
                continue
            changed += 1
            if dry_run:
                preview(path, original, output)
            elif not self.check:
                write_file(ROOT / path, output)
                print(f"Patched {path}")
        action = "would change" if self.check or dry_run else "changed"
        print(f"{changed} file(s) {action}.")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def write_file(path, data):
    mode = stat.S_IMODE(path.stat().st_mode) if path.exists() else 0o644
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temporary:
        temporary_path = Path(temporary.name)
        try:
            temporary.write(data)
            temporary.close()
            temporary_path.chmod(mode)
            temporary_path.replace(path)
        finally:
            temporary_path.unlink(missing_ok=True)


def preview(path, original, output):
    if path.endswith((".png", ".icns")):
        print(f"Binary files {'/dev/null' if original is None else f'a/{path}'} and b/{path} differ")
        return

    before = (original or b"").decode().splitlines(keepends=True)
    after = output.decode().splitlines(keepends=True)
    if path in (CONFIG, "src/common.rs"):
        for anchor, predicate in (
            ("RS_PUB_KEY", lambda line: line.startswith("pub const RS_PUB_KEY:")),
            ("RENDEZVOUS_SERVERS", lambda line: line.startswith("pub const RENDEZVOUS_SERVERS:")),
            ("RELAY_SERVER", lambda line: line.startswith("    pub static ref DEFAULT_SETTINGS:")),
            ("API_SERVER", lambda line: line.endswith(" // MYDESK_API_SERVER\n")
             or digest(line.rstrip("\n").encode()) == UPSTREAM_API_FALLBACK),
        ):
            redact_diff(before, after, anchor, predicate)
    for line in difflib.unified_diff(
        before, after, fromfile=f"a/{path}", tofile=f"b/{path}"
    ):
        sys.stdout.write(line if line.endswith("\n") else f"{line}\n\\ No newline at end of file\n")


def redact_diff(before, after, anchor, predicate):
    old = [line for line in before if predicate(line)]
    new = [line for line in after if predicate(line)]
    if old or new:
        for lines, state in ((before, "before"), (after, "after")):
            for index, line in enumerate(lines):
                if predicate(line):
                    label = "redacted" if old == new else f"redacted {state}"
                    lines[index] = f"{anchor}: <{label}>\n"


def valid_http_url(value, *, https_only=False):
    if not value.isascii() or re.search(r'[\s\x00-\x1f\x7f"\\]', value):
        return False
    try:
        parsed = urlsplit(value)
        return (
            parsed.scheme in (("https",) if https_only else ("http", "https"))
            and bool(parsed.hostname)
            and parsed.username is None
            and parsed.password is None
            and (parsed.port is None or 1 <= parsed.port <= 65535)
        )
    except ValueError:
        return False


def load_brand(path):
    with path.open("rb") as file:
        brand = tomllib.load(file)
    rules = {
        "app_name": r"[A-Z][A-Za-z0-9-]*",
        "org": r"[a-z0-9-]+(?:\.[a-z0-9-]+)+",
        "bundle_id_macos": r"[a-z0-9-]+(?:\.[a-z0-9-]+)+",
    }
    for key, pattern in rules.items():
        if not isinstance(brand.get(key), str) or not re.fullmatch(pattern, brand[key]):
            raise PatchError(f"{path}: invalid {key} (expected {pattern})")
    if not isinstance(brand.get("docs_url"), str) or not valid_http_url(
        brand["docs_url"], https_only=True
    ):
        raise PatchError(f"{path}: docs_url must be an HTTPS URL")
    return brand


def patch_shared(overlay, brand):
    name, org, docs = (brand[key] for key in ("app_name", "org", "docs_url"))
    for symbol, old, new in (("APP_NAME", "RustDesk", name), ("ORG", PUBLIC_ORG, org)):
        prefix = f"    pub static ref {symbol}: RwLock<String> = RwLock::new("
        overlay.literal(
            CONFIG, symbol, f'{prefix}"{old}".to_owned());',
            f'{prefix}{json.dumps(new)}.to_owned());',
        )
    for symbol, location in (
        ("LINK_DOCS_HOME", ""),
        ("LINK_DOCS_X11_REQUIRED", "manual/linux/#x11-required"),
    ):
        prefix = f"pub const {symbol}: &str = "
        overlay.literal(
            CONFIG, symbol, f'{prefix}"https://rustdesk.com/docs/en/{location}";',
            f"{prefix}{json.dumps(docs)};",
        )


def patch_macos_build(overlay, brand):
    name, bundle = (brand[key] for key in ("app_name", "bundle_id_macos"))
    overlay.literal(
        "Cargo.toml", "[package.metadata.bundle] name and identifier",
        f'[package.metadata.bundle]\nname = "RustDesk"\nidentifier = "{PUBLIC_ID}"\n',
        f'[package.metadata.bundle]\nname = "{name}"\nidentifier = "{bundle}"\n',
    )
    settings = f"{MACOS}/Runner/Configs/AppInfo.xcconfig"
    overlay.literal(settings, "PRODUCT_NAME", "\nPRODUCT_NAME = RustDesk\n", f"\nPRODUCT_NAME = {name}\n")
    overlay.literal(
        settings, "PRODUCT_BUNDLE_IDENTIFIER", "\nPRODUCT_BUNDLE_IDENTIFIER = com.carriez.flutterHbb\n",
        f"\nPRODUCT_BUNDLE_IDENTIFIER = {bundle}\n",
    )
    project = f"{PROJECT}/project.pbxproj"
    overlay.literal(
        project, "PRODUCT_BUNDLE_IDENTIFIER overrides",
        f"PRODUCT_BUNDLE_IDENTIFIER = {PUBLIC_ID};", f"PRODUCT_BUNDLE_IDENTIFIER = {bundle};", 3,
    )
    overlay.literal(project, "product reference", "RustDesk.app", f"{name}.app", 4)
    overlay.literal(
        f"{PROJECT}/xcshareddata/xcschemes/Runner.xcscheme", "BuildableName",
        'BuildableName = "RustDesk.app"', f'BuildableName = "{name}.app"', 4,
    )
    info = f"{MACOS}/Runner/Info.plist"
    overlay.literal(info, "CFBundleURLName", f"<string>{PUBLIC_ID}</string>", f"<string>{bundle}</string>")
    overlay.literal(info, "CFBundleURLSchemes", "<string>rustdesk</string>", f"<string>{name.lower()}</string>")
    menu = f"{MACOS}/Runner/Base.lproj/MainMenu.xib"
    module = name.replace("-", "_")
    overlay.literal(menu, "customModule", 'customModule="RustDesk"', f'customModule="{module}"', 2)
    for title, count in (("", 3), ("About ", 1), ("Hide ", 1), ("Quit ", 1)):
        overlay.literal(menu, f"{title}APP_NAME title", f'title="{title}APP_NAME"',
                        f'title="{title}{name}"', count)
    for path, count in (("build.py", 13), ("res/osx-dist.sh", 4)):
        overlay.literal(path, "macOS app paths and packaging references", "RustDesk.app", f"{name}.app", count)
    overlay.literal("build.py", "Flutter DMG volume name", "RustDesk Installer", f"{name} Installer")
    overlay.literal("build.py", "cargo-bundle DMG staging name", "RustDesk %s.dmg", f"{name} %s.dmg", 2)


def patch_macos_services(overlay, brand):
    name, org, bundle = (brand[key] for key in ("app_name", "org", "bundle_id_macos"))
    scheme = name.lower()
    overlay.literal(
        CONFIG, "macOS ProjectDirs application component",
        '            if let Some(project) =\n'
        '                directories_next::ProjectDirs::from("", &org, &APP_NAME.read().unwrap())',
        '            #[cfg(target_os = "macos")]\n'
        '            let project = directories_next::ProjectDirs::from(\n'
        '                "",\n'
        '                &org,\n'
        '                &APP_NAME.read().unwrap().to_lowercase(),\n'
        '            );\n'
        '            #[cfg(not(target_os = "macos"))]\n'
        '            let project = directories_next::ProjectDirs::from("", &org, &APP_NAME.read().unwrap());\n'
        '            if let Some(project) = project',
    )
    path = "src/platform/macos.rs"
    overlay.literal(
        path, "correct_app_name template substitutions",
        '''fn correct_app_name(s: &str) -> String {
    let mut s = s.to_owned();
    if let Some(bundleid) = get_bundle_id() {
        s = s.replace("com.carriez.rustdesk", &bundleid);
    }
    s = s.replace("rustdesk", &crate::get_app_name().to_lowercase());
    s = s.replace("RustDesk", &crate::get_app_name());
    s
}''',
        f'''fn correct_app_name(s: &str) -> String {{
    let app_name = crate::get_app_name();
    let scheme = app_name.to_lowercase();
    let org = hbb_common::config::ORG.read().unwrap();
    let mut s = s.replace("{name}", &app_name);
    s = s.replace("/Library/Preferences/{org}.{scheme}/", &format!("/Library/Preferences/{{org}}.{{scheme}}/"));
    s = s.replace("/var/log/{scheme}_service.", &format!("/var/log/{{scheme}}_service."));
    s = s.replace("/tmp/.{scheme}update-", &format!("/tmp/.{{scheme}}update-"));
    if let Some(bundle_id) = get_bundle_id() {{
        s = s.replace("<string>{bundle}</string>", &format!("<string>{{bundle_id}}</string>"));
    }}
    s
}}''',
    )
    for role, folder, job in (
        ("service", "LaunchDaemons", "daemon"), ("server", "LaunchAgents", "agent"),
    ):
        old = f'"/Library/{folder}/{PUBLIC_ORG}.{{}}_{role}.plist"'
        new = f'"/Library/{folder}/{{}}_{role}.plist"'
        overlay.literal(
            path, f"write_plists {role} filename", f"{old},\n        crate::get_app_name()",
            f"{new},\n        crate::get_full_name()",
        )
        overlay.literal(
            path, f"root update {role} filename", f"format!({old}, app_name)",
            f"format!({new}, crate::get_full_name())",
        )
        overlay.literal(
            path, f"root update {role} launchd label",
            f'let {job}_label = format!("{PUBLIC_ORG}.{{}}_{role}", app_name);',
            f'let {job}_label = format!("{{}}_{role}", crate::get_full_name());',
        )

    scripts = "src/platform/privileges_scripts"
    for file, daemon_count, agent_count in (
        ("agent.plist", 0, 1), ("daemon.plist", 1, 0),
        ("install.scpt", 6, 2), ("uninstall.scpt", 2, 1), ("update.scpt", 2, 1),
    ):
        target = f"{scripts}/{file}"
        for role, count in (("service", daemon_count), ("server", agent_count)):
            if count:
                overlay.literal(target, f"{role} label and plist basename",
                                f"{PUBLIC_ORG}.RustDesk_{role}", f"{org}.{name}_{role}", count)
        if file.endswith(".plist"):
            overlay.literal(target, "AssociatedBundleIdentifiers",
                            f"<string>{PUBLIC_ID}</string>", f"<string>{bundle}</string>")
            overlay.literal(target, "application bundle and working directory",
                            "/Applications/RustDesk.app", f"/Applications/{name}.app", 2)
        else:
            overlay.literal(target, "administrator prompt", "RustDesk wants", f"{name} wants")

    overlay.literal(f"{scripts}/agent.plist", "GUI executable",
                    "Contents/MacOS/RustDesk", f"Contents/MacOS/{name}")
    overlay.literal(f"{scripts}/daemon.plist", "service log basenames",
                    "/var/log/rustdesk_service", f"/var/log/{scheme}_service", 2)
    install = f"{scripts}/install.scpt"
    overlay.literal(install, "user and root Preferences directories",
                    f"Library/Preferences/{PUBLIC_ORG}.RustDesk/",
                    f"Library/Preferences/{org}.{scheme}/", 3)
    for suffix in (".toml", "2.toml"):
        overlay.literal(install, f"preferences filename {suffix}", f'"RustDesk{suffix}"', f'"{name}{suffix}"')
    update = f"{scripts}/update.scpt"
    for anchor, old, new, count in (
        ("bundle paths", "RustDesk.app", f"{name}.app", 3),
        ("IPC paths", "/tmp/RustDesk-", f"/tmp/{name}-", 3),
        ("update staging directory", "/tmp/.rustdeskupdate-", f"/tmp/.{scheme}update-", 1),
        ("GUI process", "pgrep -x 'RustDesk'", f"pgrep -x '{name}'", 1),
        ("template comment", "-- RustDesk identifiers", f"-- {name} identifiers", 1),
    ):
        overlay.literal(update, anchor, old, new, count)
    update_test = "res/update/test_macos_update_scripts.py"
    for socket in ("service/ipc_service", "$uid/ipc"):
        overlay.literal(update_test, f"IPC readiness test socket {socket}",
                        f'"/tmp/RustDesk-{socket}"', f'"/tmp/{name}-{socket}"')


def valid_server(value):
    if not re.fullmatch(r"(?:\[[0-9a-fA-F:.]+\]|[A-Za-z0-9][A-Za-z0-9.-]*)(?::[0-9]+)?", value):
        return False
    try:
        # urlsplit validates a bracketed IPv6 address and parses the optional port.
        parsed = urlsplit(f"//{value}")
        return parsed.port is None or 1 <= parsed.port <= 65535
    except ValueError:
        return False


def normalized_server(value, default_port):
    if value.startswith("[") and value.endswith("]"):
        # The Rust rendezvous getter treats a colon as an existing port.
        return f"[{ipaddress.IPv6Address(value[1:-1])}]:{default_port}"
    return value


def patch_servers(overlay):
    values = {}
    for option, validate in (
        ("RENDEZVOUS_SERVER", valid_server),
        ("RELAY_SERVER", valid_server),
        ("API_SERVER", valid_http_url),
        ("RS_PUB_KEY", lambda value: bool(re.fullmatch(r"[A-Za-z0-9+/=_-]+", value))),
    ):
        variable = f"MYDESK_{option}"
        value = os.environ.get(variable)
        if value is None:
            if overlay.check:
                print(f"{variable}: skipped (unset)")
            continue
        if not validate(value):
            raise PatchError(f"{variable}: invalid value")
        values[option] = value

    if "RENDEZVOUS_SERVER" in values:
        overlay.server_line(
            CONFIG, "RENDEZVOUS_SERVER", r'^(?P<line>pub const RENDEZVOUS_SERVERS:[^\n]*)$',
            "c36cc63cfa9008a80e05621836d7cc7a4d9f174b5ee95642f9b0d36dcc42932a",
            "pub const RENDEZVOUS_SERVERS: &[&str] = &[@VALUE@];",
            normalized_server(values["RENDEZVOUS_SERVER"], 21116),
        )
    if "RS_PUB_KEY" in values:
        overlay.server_line(
            CONFIG, "RS_PUB_KEY", r'^(?P<line>pub const RS_PUB_KEY:[^\n]*)$',
            "ec31933deda0957a591988fdc929ec2e8d356d2193b8439393cf2945207605a7",
            "pub const RS_PUB_KEY: &str = @VALUE@;",
            values["RS_PUB_KEY"],
        )
    if "RELAY_SERVER" in values:
        overlay.server_line(
            CONFIG, "RELAY_SERVER", r'^(?P<line>    pub static ref DEFAULT_SETTINGS:[^\n]*)$',
            "c208d4ea133693aa093ad72de95209ae75fee5b27216e9bd006afa8cd13e08af",
            "    pub static ref DEFAULT_SETTINGS: RwLock<HashMap<String, String>> = "
            "RwLock::new(HashMap::from([(keys::OPTION_RELAY_SERVER.to_owned(), @VALUE@.to_owned())]));",
            normalized_server(values["RELAY_SERVER"], 21117),
        )
    if "API_SERVER" in values:
        overlay.server_line(
            "src/common.rs", "API_SERVER",
            r'^fn get_api_server_\(api: String, custom: String\) -> String \{\n'
            r'(?:(?!\}).*\n)*?(?P<line>    "[^"\n]*"\.to_owned\(\)[^\n]*)\n\}',
            UPSTREAM_API_FALLBACK, "    @VALUE@.to_owned()", values["API_SERVER"],
        )


def patch_icons(overlay):
    base = ROOT / "custom/icons"
    sources = {}
    for filename, size in (
        ("icon-1024.png", 1024), ("mac-tray-dark-x2.png", 60), ("mac-tray-light-x2.png", 48),
    ):
        data = (base / filename).read_bytes()
        if data[:16] != b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR" or len(data) < 24 or (
            struct.unpack(">II", data[16:24]) != (size, size)
        ):
            raise PatchError(f"custom/icons/{filename}: expected a {size}×{size} PNG")
        sources[filename] = data
    overlay.asset("flutter/assets/icon.png", sources["icon-1024.png"])
    overlay.asset("flutter/assets/icon.svg", (base / "icon.svg").read_bytes(),
                  "4d6ecc2b45571382576049095435f41576c02e895b8766ef3f300623c35b3488")
    overlay.asset("res/mac-tray-dark-x2.png", sources["mac-tray-dark-x2.png"],
                  "9cdb04fa68095414b536eb819314a1e018050a7f5ebd9e03771951946c525652")
    overlay.asset("res/mac-tray-light-x2.png", sources["mac-tray-light-x2.png"],
                  "19538515700f63b5a5d5c75d7c1f0dc25253cea37f71f8671be80d25f0839f76")
    overlay.asset(f"{MACOS}/Runner/AppIcon.icns", build_icns(base / "icon-1024.png"),
                  "41800c48c9c4274477df43caff519219fc156414af7f13790ac347dfdf2a790f")


def build_icns(png):
    types = {
        16: (b"icp4", b"ic11"), 32: (b"icp5", b"ic12"), 128: (b"ic07", b"ic13"),
        256: (b"ic08", b"ic14"), 512: (b"ic09", b"ic10"),
    }
    with tempfile.TemporaryDirectory(prefix="mydesk-icon-") as temporary:
        iconset = Path(temporary) / "AppIcon.iconset"
        iconset.mkdir()
        images = []
        for size, variants in types.items():
            for scale, kind in enumerate(variants, start=1):
                pixels = str(size * scale)
                suffix = "@2x" if scale == 2 else ""
                output = iconset / f"icon_{size}x{size}{suffix}.png"
                if pixels == "1024":
                    output.write_bytes(png.read_bytes())
                else:
                    run_icon_tool("sips", "-z", pixels, pixels, str(png), "--out", str(output))
                images.append((kind, output))
        icns = iconset.with_suffix(".icns")
        conversion = subprocess.run(
            ["iconutil", "-c", "icns", str(iconset), "-o", str(icns)],
            capture_output=True, text=True,
        )
        if conversion.returncode:
            # Restricted macOS sessions can fail to compile even a valid iconset.
            # Package the same PNG representations and ask iconutil to decode them.
            chunks = []
            for kind, image in images:
                data = image.read_bytes()
                chunks.append(struct.pack(">4sI", kind, len(data) + 8) + data)
            payload = b"".join(chunks)
            icns.write_bytes(struct.pack(">4sI", b"icns", len(payload) + 8) + payload)
            decoded = Path(temporary) / "Decoded.iconset"
            run_icon_tool("iconutil", "-c", "iconset", str(icns), "-o", str(decoded))
            for _, image in images:
                if not (decoded / image.name).is_file():
                    raise PatchError(f"{MACOS}/Runner/AppIcon.icns: missing {image.name} after conversion")
            print("iconutil could not encode the iconset. Used PNG representations verified by iconutil.",
                  file=sys.stderr)
        data = icns.read_bytes()
        if data[:4] != b"icns":
            raise PatchError(f"{MACOS}/Runner/AppIcon.icns: iconutil did not produce an ICNS")
        return data


def run_icon_tool(tool, *args):
    try:
        subprocess.run([tool, *args], check=True, stdout=subprocess.DEVNULL)
    except (OSError, subprocess.CalledProcessError) as error:
        raise PatchError(f"{MACOS}/Runner/AppIcon.icns: {tool} failed ({error})") from None


def patch_windows(overlay, brand):
    """Reserved for Windows packaging and resources."""


def patch_linux(overlay, brand):
    """Reserved for Linux packaging and desktop integration."""


def patch_android(overlay, brand):
    """Reserved for Android package, resources, and intent filters."""


def patch_ios(overlay, brand):
    """Reserved for iOS bundle, resources, and signing."""


HOME_PAGE = "flutter/lib/desktop/pages/desktop_home_page.dart"
TAB_BAR = "flutter/lib/desktop/widgets/tabbar_widget.dart"


def patch_ui(overlay, brand):
    """Route the desktop home page to the MyDesk UI (flutter/lib/mydesk/).

    Upstream DesktopHomePage keeps its lifecycle (permission checks, service
    start, deep links); only its build() output is replaced. Incoming-only
    custom clients keep the upstream layout.
    """
    if brand.get("ui", "mydesk") != "mydesk":
        print("ui: upstream layout (brand.toml ui != \"mydesk\")")
        return
    imp = "import 'package:flutter_hbb/desktop/pages/connection_page.dart';\n"
    overlay.literal(
        HOME_PAGE, "MyDesk UI import", imp,
        imp + "import 'package:flutter_hbb/mydesk/home.dart'; // MYDESK_UI\n",
    )
    head = "    final isIncomingOnly = bind.isIncomingOnly();\n"
    tail = "    return _buildBlock(\n        child: Row(\n"
    overlay.literal(
        HOME_PAGE, "MyDesk UI build hook", head + tail,
        head
        + "    if (!isIncomingOnly) {\n"
        + "      return _buildBlock(child: const MyDeskHome()); // MYDESK_UI\n"
        + "    }\n"
        + tail,
    )
    # Hide the main window's tab strip while only the home tab is open
    # (upstream already does this in compatible-UI mode); it reappears when
    # e.g. the settings tab is opened.
    overlay.literal(
        TAB_BAR, "MyDesk UI single-tab bar",
        "!(kUseCompatibleUiMode && isHideSingleItem())",
        "!isHideSingleItem() /* MYDESK_UI */",
    )


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--brand", type=Path, default=ROOT / "custom/brand.toml")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--check", action="store_true", help="report matched anchors without editing the checkout")
    modes.add_argument("--dry-run", action="store_true", help="show unified diffs without editing the checkout")
    args = parser.parse_args()

    try:
        brand = load_brand(args.brand)
        overlay = Overlay(args.check)
        patch_shared(overlay, brand)
        patch_macos_build(overlay, brand)
        patch_macos_services(overlay, brand)
        patch_servers(overlay)
        patch_icons(overlay)
        patch_ui(overlay, brand)
        overlay.finish(args.dry_run)
    except (PatchError, OSError, UnicodeError, tomllib.TOMLDecodeError) as error:
        print(f"apply.py: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
