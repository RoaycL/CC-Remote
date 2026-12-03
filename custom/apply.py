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
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import tomllib
import zlib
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
        pattern = re.compile("|".join(
            r"\r?\n".join(map(re.escape, form.split("\n"))) for form in forms
        ))
        matches = [match.replace("\r\n", "\n") for match in pattern.findall(source)]
        if len(matches) != count or (old != new and len(set(matches)) != 1):
            raise PatchError(f"{path}: {anchor}: expected {count} upstream or patched "
                             f"occurrences, found {len(matches)} (mixed states are invalid)")
        patched = matches[0] == new
        if not patched and "\n" in new:
            line_ending = re.compile(r"\r?\n")

            def replace(match):
                endings = line_ending.findall(match[0])
                nearby = line_ending.search(source, match.end()) or line_ending.search(source)
                fallback = endings[-1] if endings else nearby[0] if nearby else "\n"
                existing = iter(endings)
                return re.sub("\n", lambda _: next(existing, fallback), new)

            source = pattern.sub(replace, source)
        elif not patched:
            source = pattern.sub(lambda _: new, source)
        self.outputs[path] = source.encode("utf-8")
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
        if not patched and digest(line.encode("utf-8")) != upstream_hash:
            raise PatchError(f"{path}: {name}: upstream declaration changed")
        self.outputs[path] = (
            source[:match.start("line")] + template.replace("@VALUE@", json.dumps(value))
            + source[match.end("line"):]
        ).encode("utf-8")
        self.matched(path, name, "applied" if patched else "upstream")

    def asset(self, path, data, upstream_hash=None):
        original = self.read(path, optional=upstream_hash is None)
        anchor_bytes = original
        if path.endswith(".svg"):
            data = data.decode("utf-8").replace("\r\n", "\n").encode("utf-8")
            if original is not None:
                anchor_bytes = original.decode("utf-8").replace("\r\n", "\n").encode("utf-8")
                newline = re.search(rb"\r?\n", original)
                if newline and newline[0] == b"\r\n":
                    data = data.replace(b"\n", b"\r\n")
        if original != data and original is not None and digest(anchor_bytes) != upstream_hash:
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
    temporary = tempfile.NamedTemporaryFile(dir=path.parent, delete=False)
    temporary_path = Path(temporary.name)
    try:
        with temporary:
            temporary.write(data)
        temporary_path.chmod(mode)
        temporary_path.replace(path)
    finally:
        temporary_path.unlink(missing_ok=True)


def preview(path, original, output):
    if path.endswith((".png", ".icns", ".ico")):
        print(f"Binary files {'/dev/null' if original is None else f'a/{path}'} and b/{path} differ")
        return

    before = (original or b"").decode("utf-8").replace("\r\n", "\n").splitlines(keepends=True)
    after = output.decode("utf-8").replace("\r\n", "\n").splitlines(keepends=True)
    if path in (CONFIG, "src/common.rs"):
        for anchor, predicate in (
            ("RS_PUB_KEY", lambda line: line.startswith("pub const RS_PUB_KEY:")),
            ("RENDEZVOUS_SERVERS", lambda line: line.startswith("pub const RENDEZVOUS_SERVERS:")),
            ("RELAY_SERVER", lambda line: line.startswith("    pub static ref DEFAULT_SETTINGS:")),
            ("API_SERVER", lambda line: line.endswith(" // MYDESK_API_SERVER\n")
             or digest(line.rstrip("\n").encode("utf-8")) == UPSTREAM_API_FALLBACK),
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
    with path.open(encoding="utf-8", newline="") as file:
        brand = tomllib.loads(file.read())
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
    if brand["app_name"].lower() == "rustdesk":
        raise PatchError(f"{path}: app_name must differ from the upstream brand")
    display_name = brand.setdefault("display_name", brand["app_name"])
    if not isinstance(display_name, str) or not re.fullmatch(
        r"[^\W_][\w .()'-]*", display_name
    ):
        raise PatchError(f"{path}: invalid display_name")
    defaults = {
        "windows_company": brand["app_name"],
        "linux_app_id": f'{brand["org"]}.{brand["app_name"].lower()}'.replace("-", "_"),
    }
    for key, pattern in (
        ("windows_company", r"[A-Za-z0-9][A-Za-z0-9 .,'()-]*"),
        ("linux_app_id", r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+"),
    ):
        value = brand.setdefault(key, defaults[key])
        if not isinstance(value, str) or not re.fullmatch(pattern, value):
            raise PatchError(f"{path}: invalid {key} (expected {pattern})")
    if len(brand["linux_app_id"] + ".ipc") > 255:
        raise PatchError(f"{path}: linux_app_id is too long for the D-Bus endpoint")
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
    company = brand["windows_company"].rstrip(".")
    overlay.literal(
        settings, "PRODUCT_COPYRIGHT",
        "PRODUCT_COPYRIGHT = Copyright © 2026 Purslane Tech Pte. Ltd. All rights reserved.",
        f"PRODUCT_COPYRIGHT = Copyright © 2026 {company}. All rights reserved.",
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
    bundle_name = "\t<key>CFBundleName</key>\n\t<string>$(PRODUCT_NAME)</string>"
    display = brand["display_name"]
    overlay.literal(info, "bundle display names", bundle_name,
                    f"\t<key>CFBundleDisplayName</key>\n\t<string>{display}</string>\n"
                    f"\t<key>CFBundleName</key>\n\t<string>{display}</string>")
    overlay.literal(info, "CFBundleURLName", f"<string>{PUBLIC_ID}</string>", f"<string>{bundle}</string>")
    overlay.literal(info, "CFBundleURLSchemes", "<string>rustdesk</string>", f"<string>{name.lower()}</string>")
    menu = f"{MACOS}/Runner/Base.lproj/MainMenu.xib"
    module = name.replace("-", "_")
    overlay.literal(menu, "customModule", 'customModule="RustDesk"', f'customModule="{module}"', 2)
    for title, count in (("", 3), ("About ", 1), ("Hide ", 1), ("Quit ", 1)):
        overlay.literal(menu, f"{title}APP_NAME title", f'title="{title}APP_NAME"',
                        f'title="{title}{display}"', count)
    for path, count in (("build.py", 13), ("res/osx-dist.sh", 4)):
        overlay.literal(path, "macOS app paths and packaging references", "RustDesk.app", f"{name}.app", count)
    overlay.literal("build.py", "Flutter DMG volume name", "RustDesk Installer", f"{name} Installer")
    overlay.literal("build.py", "cargo-bundle DMG staging name", "RustDesk %s.dmg", f"{name} %s.dmg", 2)
    overlay.literal("res/osx-dist.sh", "DMG filename",
                    "rustdesk-$VERSION.dmg", f"{name.lower()}-$VERSION.dmg", 4)
    overlay.literal("res/osx-dist.sh", "notarization comment",
                    "# notarize the rustdesk-", f"# notarize the {name.lower()}-")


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

    overlay.literal("src/platform/macos/update_temp.rs", "user update temp directory prefixes",
                    ".rustdeskupdate-", f".{scheme}update-", 3)
    overlay.literal("src/platform/macos/verified_dmg.rs", "DMG mount directory template",
                    "/tmp/.rustdeskmount-XXXXXX", f"/tmp/.{scheme}mount-XXXXXX")
    overlay.literal(path, "embedded privileged update staging directory",
                    "/tmp/.rustdeskupdate-verified.XXXXXX", f"/tmp/.{scheme}update-verified.XXXXXX")
    root_prefix = ".rustdeskupdate-root-"
    branded_root_prefix = f".{scheme}update-root-"
    updater = "src/updater.rs"
    overlay.literal(path, "root update temp directory template",
                    f"/tmp/{root_prefix}XXXXXX", f"/tmp/{branded_root_prefix}XXXXXX")
    overlay.literal(updater, "stale root update directory prefix", root_prefix, branded_root_prefix)
    for target in (path, updater):
        overlay.literal(target, "root update failure marker",
                        "/var/root/.rustdeskupdate_failed", f"/var/root/.{scheme}update_failed")
    overlay.literal(updater, "macOS update lock",
                    "/var/run/rustdesk-update.lock", f"/var/run/{scheme}-update.lock")
    overlay.literal(updater, "download directory template and cleanup prefix",
                    ".rustdeskdownload-", f".{scheme}download-", 2)
    overlay.literal(path, "root update script basename", "rustdesk_update.sh", f"{scheme}_update.sh")
    overlay.literal(path, "root update log basename", "rustdesk_root_update.log",
                    f"{scheme}_root_update.log", 25)
    overlay.literal("src/whiteboard/macos.rs", "whiteboard window title",
                    '.with_title("RustDesk whiteboard")', f'.with_title("{name} whiteboard")')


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


def patch_servers(overlay, brand):
    mydesk_ui = brand.get("ui", "mydesk") == "mydesk"
    values = {}
    for option, validate in (
        ("RENDEZVOUS_SERVER", valid_server),
        ("RELAY_SERVER", valid_server),
        ("API_SERVER", valid_http_url),
        ("RS_PUB_KEY", lambda value: bool(re.fullmatch(r"[A-Za-z0-9+/=_-]+", value))),
    ):
        variable = f"MYDESK_{option}"
        # Unset GitHub Actions variables expand to "", so treat empty as unset.
        value = os.environ.get(variable) or None
        if mydesk_ui and option == "RELAY_SERVER":
            # The relay is user-set and synced per account, never built in.
            continue
        if value is None:
            if overlay.check:
                print(f"{variable}: skipped (unset)")
            continue
        if not validate(value):
            raise PatchError(f"{variable}: invalid value")
        values[option] = value

    if ("RENDEZVOUS_SERVER" in values) != ("RS_PUB_KEY" in values):
        # A built-in ID server without its key would accept an impostor server.
        raise PatchError("MYDESK_RENDEZVOUS_SERVER and MYDESK_RS_PUB_KEY must be set together")

    if "RENDEZVOUS_SERVER" in values:
        overlay.server_line(
            CONFIG, "RENDEZVOUS_SERVER", r'^(?P<line>pub const RENDEZVOUS_SERVERS:[^\r\n]*)\r?$',
            "c36cc63cfa9008a80e05621836d7cc7a4d9f174b5ee95642f9b0d36dcc42932a",
            "pub const RENDEZVOUS_SERVERS: &[&str] = &[@VALUE@];",
            normalized_server(values["RENDEZVOUS_SERVER"], 21116),
        )
    if "RS_PUB_KEY" in values:
        overlay.server_line(
            CONFIG, "RS_PUB_KEY", r'^(?P<line>pub const RS_PUB_KEY:[^\r\n]*)\r?$',
            "ec31933deda0957a591988fdc929ec2e8d356d2193b8439393cf2945207605a7",
            "pub const RS_PUB_KEY: &str = @VALUE@;",
            values["RS_PUB_KEY"],
        )
    if "RELAY_SERVER" in values:
        overlay.server_line(
            CONFIG, "RELAY_SERVER", r'^(?P<line>    pub static ref DEFAULT_SETTINGS:[^\r\n]*)\r?$',
            "c208d4ea133693aa093ad72de95209ae75fee5b27216e9bd006afa8cd13e08af",
            "    pub static ref DEFAULT_SETTINGS: RwLock<HashMap<String, String>> = "
            "RwLock::new(HashMap::from([(keys::OPTION_RELAY_SERVER.to_owned(), @VALUE@.to_owned())]));",
            normalized_server(values["RELAY_SERVER"], 21117),
        )
    if "API_SERVER" in values:
        overlay.server_line(
            "src/common.rs", "API_SERVER",
            r'^fn get_api_server_\(api: String, custom: String\) -> String \{\r?\n'
            r'(?:(?!\}).*\n)*?(?P<line>    "[^"\r\n]*"\.to_owned\(\)[^\r\n]*)\r?\n\}',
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
    if sys.platform == "darwin":
        missing = [tool for tool in ("sips", "iconutil") if not shutil.which(tool)]
        if missing:
            raise PatchError(f"{MACOS}/Runner/AppIcon.icns: missing macOS tools: {', '.join(missing)}")
        overlay.asset(f"{MACOS}/Runner/AppIcon.icns", build_icns(base / "icon-1024.png"),
                      "41800c48c9c4274477df43caff519219fc156414af7f13790ac347dfdf2a790f")
    else:
        print(f"{MACOS}/Runner/AppIcon.icns: skipped (macOS only)")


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
            capture_output=True,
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


def resize_brand_pngs(sizes):
    png = ROOT / "custom/icons/icon-1024.png"
    if sys.platform != "darwin":
        return resize_png_portably(png, sizes)
    with tempfile.TemporaryDirectory(prefix="mydesk-png-") as temporary:
        images = {}
        for size in sizes:
            pixels = str(size)
            output = Path(temporary) / f"{pixels}.png"
            try:
                subprocess.run(
                    ["sips", "-z", pixels, pixels, str(png), "--out", str(output)],
                    check=True, stdout=subprocess.DEVNULL,
                )
            except (OSError, subprocess.CalledProcessError) as error:
                raise PatchError(f"custom/icons/icon-1024.png: sips failed ({error})") from None
            images[size] = output.read_bytes()
        return images


def resize_png_portably(path, sizes):
    try:
        rows = read_png_rows(path.read_bytes())
    except (ValueError, zlib.error) as error:
        raise PatchError(f"{path}: {error}") from None
    return {size: downsample_png(rows, size) for size in sizes}


def read_png_rows(data):
    signature = b"\x89PNG\r\n\x1a\n"
    if len(data) < 33 or data[:16] != signature + b"\x00\x00\x00\rIHDR":
        raise ValueError("invalid PNG header")
    width, height, depth, color, compression, filtering, interlace = struct.unpack(
        ">IIBBBBB", data[16:29]
    )
    if (
        (width, height, depth, compression, filtering, interlace) != (1024, 1024, 8, 0, 0, 0)
        or color not in (2, 6)
    ):
        raise ValueError("expected a non-interlaced 1024×1024 8-bit RGB or RGBA PNG")
    channels = 4 if color == 6 else 3
    compressed = bytearray()
    offset = 33
    while offset + 12 <= len(data):
        length, kind = struct.unpack_from(">I4s", data, offset)
        start = offset + 8
        offset = start + length + 4
        if offset > len(data):
            raise ValueError("truncated PNG chunk")
        if kind == b"IDAT":
            compressed.extend(data[start:start + length])
        if kind == b"IEND":
            break
    else:
        raise ValueError("missing PNG end chunk")

    stride = width * channels
    pixels = zlib.decompress(compressed)
    if len(pixels) != height * (stride + 1):
        raise ValueError("invalid PNG image data length")
    rows = []
    above = bytearray(stride)
    for start in range(0, len(pixels), stride + 1):
        filtering = pixels[start]
        row = bytearray(pixels[start + 1:start + 1 + stride])
        if filtering > 4:
            raise ValueError("invalid PNG row filter")
        if filtering:
            for i, value in enumerate(row):
                left = row[i - channels] if i >= channels else 0
                up = above[i]
                if filtering == 1:
                    predictor = left
                elif filtering == 2:
                    predictor = up
                elif filtering == 3:
                    predictor = (left + up) // 2
                else:
                    upper_left = above[i - channels] if i >= channels else 0
                    predictor = paeth(left, up, upper_left)
                row[i] = (value + predictor) & 255
        rows.append(row)
        above = row
    if channels == 3:
        for i, row in enumerate(rows):
            rgba = bytearray(b"\xff" * (width * 4))
            for channel in range(3):
                rgba[channel::4] = row[channel::3]
            rows[i] = rgba
    return rows


def paeth(left, up, upper_left):
    estimate = left + up - upper_left
    dl, du, dul = abs(estimate - left), abs(estimate - up), abs(estimate - upper_left)
    if dl <= du and dl <= dul:
        return left
    return up if du <= dul else upper_left


def downsample_png(rows, size):
    def chunk(kind, payload):
        checksum = zlib.crc32(kind + payload)
        return struct.pack(">I", len(payload)) + kind + payload + struct.pack(">I", checksum)

    edges = [i * len(rows) // size for i in range(size + 1)]
    spans = list(zip(edges, edges[1:]))
    pixels = bytearray()
    for top, bottom in spans:
        pixels.append(0)  # PNG filter type None.
        for left, right in spans:
            # Weight color by alpha to avoid dark fringes at transparent edges.
            red = green = blue = alpha = 0
            for row in rows[top:bottom]:
                for i in range(left * 4, right * 4, 4):
                    opacity = row[i + 3]
                    red += row[i] * opacity
                    green += row[i + 1] * opacity
                    blue += row[i + 2] * opacity
                    alpha += opacity
            area = (bottom - top) * (right - left)
            pixels.extend((
                red // alpha if alpha else 0, green // alpha if alpha else 0,
                blue // alpha if alpha else 0, (alpha + area // 2) // area,
            ))
    header = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header)
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


def build_ico(images):
    offset = 6 + 16 * len(images)
    directory = [struct.pack("<HHH", 0, 1, len(images))]
    for size, data in images.items():
        directory.append(struct.pack(
            "<BBBBHHII", size % 256, size % 256, 0, 0, 1, 32, len(data), offset,
        ))
        offset += len(data)
    return b"".join(directory + list(images.values()))


def patch_windows(overlay, brand):
    name = brand["app_name"]
    slug = name.lower()
    company = brand["windows_company"]
    display = brand["display_name"]
    wide_display = "".join(c if c.isascii() else f"\\U{ord(c):08X}" for c in display)
    runner = "flutter/windows/runner"
    cmake = "flutter/windows/CMakeLists.txt"
    overlay.literal(cmake, "project name", "project(rustdesk LANGUAGES CXX)",
                    f"project({name} LANGUAGES CXX)")
    overlay.literal(cmake, "BINARY_NAME", 'set(BINARY_NAME "rustdesk")',
                    f'set(BINARY_NAME "{name}")')

    resources = f"{runner}/Runner.rc"
    for key, old, new in (
        ("CompanyName", "Purslane Tech Pte. Ltd.", company),
        ("FileDescription", "RustDesk Remote Desktop", f"{name} Remote Desktop"),
        ("InternalName", "rustdesk", slug),
        ("OriginalFilename", "rustdesk.exe", f"{name}.exe"),
        ("ProductName", "RustDesk", name),
        ("LegalCopyright", "Copyright © 2026 Purslane Tech Pte. Ltd. All rights reserved.",
         f"Copyright © 2026 {company.rstrip('.')}. All rights reserved."),
    ):
        overlay.literal(resources, key, f'VALUE "{key}", "{old}"', f'VALUE "{key}", "{new}"')
    overlay.literal(f"{runner}/main.cpp", "main window title and instance lookup",
                    '  std::wstring app_name = L"RustDesk";\n'
                    '  FUNC_RUSTDESK_GET_APP_NAME get_rustdesk_app_name = (FUNC_RUSTDESK_GET_APP_NAME)GetProcAddress(hInstance, "get_rustdesk_app_name");\n'
                    '  if (get_rustdesk_app_name) {\n'
                    '    wchar_t app_name_buffer[512] = {0};\n'
                    '    if (get_rustdesk_app_name(app_name_buffer, 512) == 0) {\n'
                    '      app_name = std::wstring(app_name_buffer);\n'
                    '    }\n'
                    '  }',
                    f'  const std::wstring app_name = L"{wide_display}";')
    common = "flutter/lib/common.dart"
    dart_display = display.replace("'", "\\'")
    overlay.literal("flutter/lib/mydesk/brand.dart", "Dart display name",
                    "const kMdDisplayName = 'CC远程';", f"const kMdDisplayName = '{dart_display}';")
    overlay.literal(common, "display name import", "import '../consts.dart';",
                    "import '../consts.dart';\nimport 'mydesk/brand.dart';")
    overlay.literal(common, "Windows Flutter window title", "  final name = bind.mainGetAppNameSync();\n  switch (overrideType ?? kWindowType) {",
                    "  final name = isWindows ? kMdDisplayName : bind.mainGetAppNameSync();\n"
                    "  switch (overrideType ?? kWindowType) {")
    overlay.literal("src/core_main.rs", "Windows URI dispatch window title",
                    "&crate::get_app_name(),\n            (WM_USER + 2)",
                    f'{json.dumps(display, ensure_ascii=False)},\n            (WM_USER + 2)')
    for path in (f"{runner}/win32_window.cpp", "src/platform/windows.rs"):
        overlay.literal(path, "Flutter window class", '"FLUTTER_RUNNER_WIN32_WINDOW"',
                        f'"{name.upper().replace("-", "_")}_FLUTTER_RUNNER_WIN32_WINDOW"')

    windows = "src/platform/windows.rs"
    overlay.literal(
        windows, "stock Inno Setup registry fallback",
        'const IS1: &str = "{54E86BC2-6C85-41F3-A9EB-1A94AC9B1F93}_is1";\n\nfn get_subkey(',
        "fn get_subkey(",
    )
    overlay.literal(
        windows, "branded install registry lookup",
        """    let subkey = get_subkey(IS1, false);
    if !get_reg_of(&subkey, "InstallLocation").is_empty() {
        return subkey;
    }
    let subkey = get_subkey(IS1, true);
    if !get_reg_of(&subkey, "InstallLocation").is_empty() {
        return subkey;
    }
    let subkey = get_subkey(&app_name, true);
    if !get_reg_of(&subkey, "InstallLocation").is_empty() {
        return subkey;
    }
    return get_subkey(&app_name, false);
}""",
        """    let subkey = get_subkey(&app_name, true);
    if !get_reg_of(&subkey, "InstallLocation").is_empty() {
        return subkey;
    }
    return get_subkey(&app_name, false);
}""",
    )
    overlay.literal(
        windows, "Sciter pre-login helper paths",
        '.join("rustdesk-sciter");\n    let dst = dir.join("rustdesk.exe");',
        f'.join("{slug}-sciter");\n    let dst = dir.join("{name}.exe");',
    )

    images = resize_brand_pngs((16, 24, 32, 48, 64, 128, 256))
    icon = build_ico(images)
    overlay.asset(f"{runner}/resources/app_icon.ico", icon,
                  "4df7655c74f6027bed31b266d69e6dbcf12f075ff0b0a316a2a5fe6f05c53edc")
    overlay.asset("res/icon.ico", icon,
                  "202b8adaaad92b15bb43f587b11ed131a805dbc27ddabab38f836ecb71e5b267")
    overlay.asset("res/tray-icon.ico", build_ico({size: images[size] for size in (16, 24, 32, 48)}),
                  "47c04c61824bfeb5916945d74232af798151994251bb4ec58caa4c4897cffe47")

    overlay.literal(
        "src/platform/windows/msi_registry.rs", "match the branded MSI by its install location",
        "        Ok(display_name) => Ok(display_name.eq_ignore_ascii_case(app_name)),",
        f"        Ok(display_name) if app_name == {json.dumps(name)} && display_name == "
        f"{json.dumps(display, ensure_ascii=False)} => {{\n"
        "            let (_, installed, _, _) = super::get_install_info();\n"
        '            Ok(entry.get_value::<String, _>("InstallLocation").is_ok_and(|location| {\n'
        "                location.trim_end_matches('\\\\').eq_ignore_ascii_case(&installed)\n"
        "            }))\n        }\n"
        "        Ok(display_name) => Ok(display_name.eq_ignore_ascii_case(app_name)),",
    )
    package = "res/msi/Package/Package.wxs"
    overlay.literal(package, "MSI display name", '<Package Name="$(var.Product)"',
                    f'<Package Name="{display}"')
    components = "res/msi/Package/Components/RustDesk.wxs"
    for key in ("InstallPrinter", "UninstallPrinter"):
        prefix = f'Property="{key}" Value="'
        overlay.literal(components, f"{key} technical name",
                        prefix + "[ProductName]", prefix + "$(var.Product)")
    overlay.literal("res/msi/Package/Components/Folders.wxs", "Start menu folder display name",
                    '<Directory Id="App.StartMenu" Name="$(var.Product)" />',
                    f'<Directory Id="App.StartMenu" Name="{display}" />')
    language = "res/msi/Package/Language/Package.en-us.wxl"
    overlay.literal(language, "MSI Unicode database codepage",
                    'Culture="en-us" Codepage="1252"', 'Culture="en-us" Codepage="65001"')
    # The summary stream carries the package title (the Chinese display name) and
    # must use an ANSI code page (WiX rejects 65001); 936 (GBK) covers it.
    overlay.literal(language, "MSI summary codepage for the Chinese title",
                    '<String Id="SummaryCodepage" Value="1252" />',
                    '<String Id="SummaryCodepage" Value="936" />')
    for key, old, new in (
        ("SC_Client", "RustDesk", display),
        ("SC_Uninstall", "Uninstall RustDesk", f"Uninstall {display}"),
        ("SC_Client_Tray", "RustDesk Tray", f"{name} Tray"),
    ):
        overlay.literal(language, key, f'<String Id="{key}" Value="{old}" />',
                        f'<String Id="{key}" Value="{new}" />')
    msi = "res/msi/preprocess.py"
    overlay.literal(msi, "default product and UpgradeCode input",
                    '--app-name", type=str, default="RustDesk"',
                    f'--app-name", type=str, default="{name}"')
    overlay.literal(
        msi, "product-specific UUIDv5 UpgradeCode",
        'upgrade_code = uuid.uuid5(uuid.NAMESPACE_OID, app_name + ".exe")',
        'upgrade_code = uuid.uuid5(uuid.NAMESPACE_URL, f"urn:mydesk:msi:{args.app_name.lower()}")',
    )
    overlay.literal(msi, "default manufacturer",
                    'default="Purslane Tech Pte. Ltd.",\n        help="The app manufacturer.",',
                    f'default="{company}",\n        help="The app manufacturer.",')
    overlay.literal(msi, "default MSI staging directory", 'default="../../rustdesk",',
                    f'default="../../{slug}",')
    for label, prop, suffix in (
        ("contact", "ARPCONTACT", ""), ("help", "ARPHELPLINK", "/issues/"),
        ("readme", "ARPREADME", ""),
    ):
        prefix = f'        "msi": "{prop}",\n        "v": '
        overlay.literal(msi, f"Add/Remove Programs {label} URL",
                        f'{prefix}"https://github.com/rustdesk/rustdesk{suffix}",',
                        f'{prefix}"{brand["docs_url"]}",')

    for key, old, new in (
        ("ProductName", "RustDesk", name),
        ("OriginalFilename", "rustdesk.exe", f"{slug}_portable.exe"),
        ("FileDescription", "RustDesk Remote Desktop", f"{name} Remote Desktop"),
        ("LegalCopyright", "Copyright © 2026 Purslane Tech Pte. Ltd. All rights reserved.",
         f"Copyright © 2026 {company.rstrip('.')}. All rights reserved."),
    ):
        overlay.literal("libs/portable/Cargo.toml", f"portable {key}",
                        f'{key} = "{old}"', f'{key} = "{new}"')
    for anchor, old, new, count in (
        ("Flutter portable input", "/{flutter_build_dir_2}/rustdesk.exe",
         f"/{{flutter_build_dir_2}}/{name}.exe", 1),
        ("portable intermediate executable", "/rustdesk_portable.exe", f"/{slug}_portable.exe", 5),
        ("portable distribution executable", "/rustdesk-{version}-install.exe",
         f"/{slug}-{{version}}-install.exe", 2),
        ("legacy executable rename and staging", "target/release/RustDesk.exe",
         f"target/release/{name}.exe", 2),
        ("legacy signing input", r"target\\release\\rustdesk.exe",
         rf"target\\release\\{name}.exe", 1),
        ("legacy portable packing",
         "/{res_dir}/rustdesk-{version}-win7-install.exe')\n"
         "        system2(f'mv ../../{res_dir}/rustdesk-{version}-win7-install.exe ../..')",
         f"/{{res_dir}}/{name}.exe')\n"
         "        os.chdir('../..')\n"
         "        os.replace('./target/release/rustdesk-portable-packer.exe',\n"
         f"                   f'./{slug}-{{version}}-win7-install.exe')", 1),
    ):
        overlay.literal("build.py", anchor, old, new, count)


def patch_linux(overlay, brand):
    name, app_id, docs = (brand[key] for key in ("app_name", "linux_app_id", "docs_url"))
    slug = name.lower()
    cmake = "flutter/linux/CMakeLists.txt"
    overlay.literal(cmake, "BINARY_NAME", 'set(BINARY_NAME "rustdesk")',
                    f'set(BINARY_NAME "{slug}")')
    overlay.literal(cmake, "APPLICATION_ID", 'set(APPLICATION_ID "com.carriez.flutter_hbb")',
                    f'set(APPLICATION_ID "{app_id}")')
    for anchor, old, new in (
        ("icon theme lookup", 'load_icon(theme, "rustdesk",', f'load_icon(theme, "{slug}",'),
        ("header bar title", 'set_title(header_bar, "rustdesk");', f'set_title(header_bar, "{name}");'),
        ("window title", 'set_title(window, "rustdesk");', f'set_title(window, "{name}");'),
    ):
        overlay.literal("flutter/linux/my_application.cc", anchor, old, new)

    for path, launches in (("res/rustdesk.desktop", 2), ("res/rustdesk-link.desktop", 1)):
        for key, old, new, count in (
            ("Name", "RustDesk", brand["display_name"], 1),
            ("Exec", "rustdesk %u", f"{slug} %u", launches),
            ("Icon", "rustdesk", slug, 1),
            ("StartupWMClass", "rustdesk", slug, 1),
        ):
            # The leading newline distinguishes Exec from TryExec.
            overlay.literal(path, key, f"\n{key}={old}\n", f"\n{key}={new}\n", count)
    link = "res/rustdesk-link.desktop"
    overlay.literal(link, "scheme handler", "MimeType=x-scheme-handler/rustdesk;",
                    f"MimeType=x-scheme-handler/{slug};")
    overlay.literal(link, "TryExec", "TryExec=rustdesk\n", f"TryExec={slug}\n")

    service = "res/rustdesk.service"
    for anchor, old, new, count in (
        ("unit description", "Description=RustDesk", f"Description={name}", 1),
        ("service executable", "/usr/bin/rustdesk --service", f"/usr/bin/{slug} --service", 1),
        ("service stop process patterns", 'pkill -f "rustdesk --', f'pkill -f "{slug} --', 3),
        ("PID file", "/run/rustdesk.pid", f"/run/{slug}.pid", 1),
    ):
        overlay.literal(service, anchor, old, new, count)

    # GApplication and the Rust URL handler use separate names on the same session bus.
    dbus = "src/server/dbus.rs"
    overlay.literal(dbus, "D-Bus destination, interface, and CLI example",
                    "org.rustdesk.rustdesk", f"{app_id}.ipc", 3)
    overlay.literal(dbus, "D-Bus error label", '"RustDesk DBus Error: {}"',
                    f'"{name} DBus Error: {{}}"')
    overlay.literal("src/ui.rs", "Sciter shared library paths",
                    '/share/rustdesk/libsciter-gtk.so"',
                    f'/share/{slug}/libsciter-gtk.so"', 2)
    overlay.literal("libs/scrap/src/common/drmtap_dl.rs", "private DRM library directory",
                    "/usr/lib/rustdesk/", f"/usr/lib/{slug}/", 1)
    overlay.literal("libs/scrap/src/common/drmtap_dl.rs", "private DRM library directory comment",
                    "privately under /usr/lib/rustdesk and", f"privately under /usr/lib/{slug} and")

    icon_dir = ROOT / "custom/icons"
    overlay.asset("res/scalable.svg", (icon_dir / "icon.svg").read_bytes(),
                  "fd74e32e142f06cc3ac42ba8dba65b6c3a6c11ea690f70bcc80dd0e84838103a")
    # The original PNGs are also used by cargo-bundle on macOS.
    overlay.asset("res/linux-icon.png", resize_brand_pngs((256,))[256])
    patch_linux_packages(overlay, name, slug, docs)
    patch_linux_build(overlay, name, slug, docs)


def patch_linux_packages(overlay, name, slug, docs):
    rpm = ("res/rpm.spec", "res/rpm-suse.spec")
    flutter_rpm = ("res/rpm-flutter.spec", "res/rpm-flutter-suse.spec")
    arch_install = "res/pacman_install"
    # Keep res/ source basenames and private staging inputs while branding installed files.
    substitutions = (
        ('/usr/share/rustdesk', '/usr/share/@slug@'),
        ('/usr/lib/rustdesk', '/usr/lib/@slug@'),
        ('/usr/local/rustdesk', '/usr/local/@slug@'),
        ('/usr/share/@slug@/rustdesk ', '/usr/share/@slug@/@slug@ '),
        ('/usr/bin/rustdesk', '/usr/bin/@slug@'),
        ('usr/bin/rustdesk &&', 'usr/bin/@slug@ &&'),
        ('/root/.config/rustdesk', '/root/.config/@slug@'),
        ('/system/rustdesk.service', '/system/@slug@.service'),
        ('/user/rustdesk.service', '/user/@slug@.service'),
        ('/apps/rustdesk.', '/apps/@slug@.'),
        ('/applications/rustdesk', '/applications/@slug@'),
        ('/files/rustdesk.desktop /usr/share/applications/', '/files/rustdesk.desktop /usr/share/applications/@slug@.desktop'),
        ('/files/rustdesk-link.desktop /usr/share/applications/', '/files/rustdesk-link.desktop /usr/share/applications/@slug@-link.desktop'),
        ('enable rustdesk', 'enable @slug@'),
        ('disable rustdesk', 'disable @slug@'),
        ('start rustdesk', 'start @slug@'),
        ('stop rustdesk', 'stop @slug@'),
        ('service rustdesk stop', 'service @slug@ stop'),
        ("'rustdesk +--server'", "'@slug@ +--server'"),
        ('# Failed to reload rustdesk.service: Unit rustdesk.service', '# Failed to reload @slug@.service: Unit @slug@.service'),
        ('pkill -f "rustdesk --"', 'pkill -f "@slug@ --"'),
        ('Name:       rustdesk', 'Name:       @slug@'),
        ('pkgname=rustdesk', 'pkgname=@slug@'),
        ('URL:        https://rustdesk.com', 'URL:        @docs@'),
        ('Vendor:     rustdesk <info@rustdesk.com>', 'Vendor:     @name@'),
        ('/res/128x128@2x.png', '/res/linux-icon.png'),
    )
    for paths, count, lines in (
        (("res/DEBIAN/preinst",), 1, (
            '\t\t\tservice rustdesk stop || true',
        )),
        (("res/DEBIAN/postinst",), 1, (
            '\tln -f -s /usr/share/rustdesk/rustdesk /usr/bin/rustdesk',
            '\t\tif [ -e /etc/systemd/system/rustdesk.service ]; then',
            '\t\t\trm -f /etc/systemd/system/rustdesk.service /usr/lib/systemd/system/rustdesk.service /usr/lib/systemd/user/rustdesk.service >/dev/null  2>&1',
            '\t\tcp /usr/share/rustdesk/files/systemd/rustdesk.service /usr/lib/systemd/system/rustdesk.service',
            '\t\t# Failed to reload rustdesk.service: Unit rustdesk.service is not loaded properly: Exec format error.',
            '\t\t# /usr/lib/systemd/system/rustdesk.service:10: Executable path is not absolute: pkill -f "rustdesk --"',
            '\t\t\tsed -i "s|pkill|/usr/bin/pkill|g" /usr/lib/systemd/system/rustdesk.service',
            '\t\tsystemctl enable rustdesk',
            '\t\tsystemctl start rustdesk',
        )),
        (("res/DEBIAN/prerm",), 1, (
            '\t\trm -f /usr/bin/rustdesk',
            '\t\t\tsystemctl stop rustdesk || true',
            '\t\t\tsystemctl disable rustdesk || true',
            '\t\t\trm /etc/systemd/system/rustdesk.service /usr/lib/systemd/system/rustdesk.service || true',
            "\t\t\tserverUser=$(ps -ef | grep -E 'rustdesk +--server' | grep -v 'sudo ' | awk '{print $1}' | head -1)",
            '\t\t\t\tsystemctl --machine=${serverUser}@.host --user stop rustdesk >/dev/null 2>&1 || true',
            '\t\t\trm /usr/lib/systemd/user/rustdesk.service >/dev/null 2>&1 || true',
        )),
        (("res/DEBIAN/postrm",), 1, (
            '\t\trm -rf /root/.config/rustdesk || true',
        )),
        (("res/PKGBUILD",), 1, (
            'pkgname=rustdesk',
            '\t  mkdir -p "${pkgdir}/usr/share/rustdesk" && cp -r ${HBB}/flutter/build/linux/x64/release/bundle/* -t "${pkgdir}/usr/share/rustdesk"',
            '\t    install -Dm 755 "$so" -t "${pkgdir}/usr/lib/rustdesk"',
            '\t    ln -s "$(basename "$so")" "${pkgdir}/usr/lib/rustdesk/libdrmtap.so.0"',
            '  pushd ${pkgdir} && ln -s /usr/share/rustdesk/rustdesk usr/bin/rustdesk && popd',
            '  install -Dm 644 $HBB/res/rustdesk.service -t "${pkgdir}/usr/share/rustdesk/files"',
            '  install -Dm 644 $HBB/res/rustdesk.desktop -t "${pkgdir}/usr/share/rustdesk/files"',
            '  install -Dm 644 $HBB/res/rustdesk-link.desktop -t "${pkgdir}/usr/share/rustdesk/files"',
            '  install -Dm 644 $HBB/res/128x128@2x.png "${pkgdir}/usr/share/icons/hicolor/256x256/apps/rustdesk.png"',
            '  install -Dm 644 $HBB/res/scalable.svg "${pkgdir}/usr/share/icons/hicolor/scalable/apps/rustdesk.svg"',
        )),
        ((arch_install,), 2, (
            '\tcp /usr/share/rustdesk/files/rustdesk.service /etc/systemd/system/rustdesk.service',
            '\tcp /usr/share/rustdesk/files/rustdesk.desktop /usr/share/applications/',
            '\tcp /usr/share/rustdesk/files/rustdesk-link.desktop /usr/share/applications/',
            '\tsystemctl enable rustdesk',
            '\tsystemctl start rustdesk',
        )),
        ((arch_install,), 1, (
            '    systemctl stop rustdesk || true',
        )),
        (rpm + flutter_rpm, 2, (
            '    systemctl stop rustdesk || true',
        )),
        ((arch_install,), 1, (
            '\tsystemctl stop rustdesk || true',
            '\tsystemctl disable rustdesk || true',
            '\trm /etc/systemd/system/rustdesk.service || true',
            '\trm /usr/share/applications/rustdesk.desktop || true',
            '\trm /usr/share/applications/rustdesk-link.desktop || true',
        )),
        (rpm + flutter_rpm, 1, (
            'Name:       rustdesk',
            '/usr/share/rustdesk/files/rustdesk.service',
            '/usr/share/icons/hicolor/256x256/apps/rustdesk.png',
            '/usr/share/icons/hicolor/scalable/apps/rustdesk.svg',
            '/usr/share/rustdesk/files/rustdesk.desktop',
            '/usr/share/rustdesk/files/rustdesk-link.desktop',
            'cp /usr/share/rustdesk/files/rustdesk.service /etc/systemd/system/rustdesk.service',
            'cp /usr/share/rustdesk/files/rustdesk.desktop /usr/share/applications/',
            'cp /usr/share/rustdesk/files/rustdesk-link.desktop /usr/share/applications/',
            'systemctl enable rustdesk',
            'systemctl start rustdesk',
            '    systemctl disable rustdesk || true',
            '    rm /etc/systemd/system/rustdesk.service || true',
            '    rm /usr/share/applications/rustdesk.desktop || true',
            '    rm /usr/share/applications/rustdesk-link.desktop || true',
        )),
        (("res/rpm.spec", "res/rpm-flutter.spec", "res/rpm-flutter-suse.spec"), 1, (
            'URL:        https://rustdesk.com',
            'Vendor:     rustdesk <info@rustdesk.com>',
        )),
        (rpm, 1, (
            'mkdir -p %{buildroot}/usr/share/rustdesk/',
            'mkdir -p %{buildroot}/usr/share/rustdesk/files/',
            'install -m 755 $HBB/target/release/rustdesk %{buildroot}/usr/bin/rustdesk',
            'install $HBB/libsciter-gtk.so %{buildroot}/usr/share/rustdesk/libsciter-gtk.so',
            'install $HBB/res/rustdesk.service %{buildroot}/usr/share/rustdesk/files/',
            'install $HBB/res/128x128@2x.png %{buildroot}/usr/share/icons/hicolor/256x256/apps/rustdesk.png',
            'install $HBB/res/scalable.svg %{buildroot}/usr/share/icons/hicolor/scalable/apps/rustdesk.svg',
            'install $HBB/res/rustdesk.desktop %{buildroot}/usr/share/rustdesk/files/',
            'install $HBB/res/rustdesk-link.desktop %{buildroot}/usr/share/rustdesk/files/',
            '/usr/bin/rustdesk',
            '/usr/share/rustdesk/libsciter-gtk.so',
        )),
        (("res/rpm.spec",), 1, (
            '/usr/share/rustdesk/files/__pycache__/*',
        )),
        (flutter_rpm, 1, (
            '%global __requires_exclude_from ^/usr/lib/rustdesk/.*$',
            '%global __provides_exclude_from ^/usr/lib/rustdesk/.*$',
            'mkdir -p "%{buildroot}/usr/share/rustdesk" && cp -r ${HBB}/flutter/build/linux/x64/release/bundle/* -t "%{buildroot}/usr/share/rustdesk"',
            'install -Dm 644 $HBB/res/rustdesk.service -t "%{buildroot}/usr/share/rustdesk/files"',
            'install -Dm 644 $HBB/res/rustdesk.desktop -t "%{buildroot}/usr/share/rustdesk/files"',
            'install -Dm 644 $HBB/res/rustdesk-link.desktop -t "%{buildroot}/usr/share/rustdesk/files"',
            'install -Dm 644 $HBB/res/128x128@2x.png "%{buildroot}/usr/share/icons/hicolor/256x256/apps/rustdesk.png"',
            'install -Dm 644 $HBB/res/scalable.svg "%{buildroot}/usr/share/icons/hicolor/scalable/apps/rustdesk.svg"',
            'mkdir -p "%{buildroot}/usr/lib/rustdesk"',
            'if [ -n "$so" ]; then install -Dm 755 "$so" -t "%{buildroot}/usr/lib/rustdesk"; ln -s "$(basename "$so")" "%{buildroot}/usr/lib/rustdesk/libdrmtap.so.0"; fi',
            '/usr/share/rustdesk/*',
            '/usr/lib/rustdesk',
            'ln -sf /usr/share/rustdesk/rustdesk /usr/bin/rustdesk',
            '    rm /usr/bin/rustdesk || true',
            '    rmdir /usr/share/rustdesk || true',
        )),
        (flutter_rpm, 2, (
            '    rmdir /usr/lib/rustdesk || true',
            '    rmdir /usr/local/rustdesk || true',
        )),
    ):
        for old in lines:
            new = old
            for upstream, branded in substitutions:
                new = new.replace(upstream, branded)
            new = new.replace("@name@", name).replace("@slug@", slug).replace("@docs@", docs.replace("%", "%%"))
            for path in paths:
                prefix = "" if old.startswith(("pkgname=", "Name:")) else "\n"
                overlay.literal(path, old.strip(), prefix + old + "\n",
                                prefix + new + "\n", count)


def patch_linux_build(overlay, name, slug, docs):
    path = "build.py"
    # The bundle executable, packaging paths, and in-binary DRM probe must agree.
    for anchor, old, new, count in (
        ("deb package name", '"""Package: rustdesk\n', f'"""Package: {slug}\n', 1),
        ("deb maintainer", "Maintainer: rustdesk <info@rustdesk.com>\n", f"Maintainer: {name}\n", 1),
        ("deb homepage", "Homepage: https://rustdesk.com\n", f'Homepage: {docs.replace("%", "%%")}\n', 1),
        ("deb upstream package conflict",
         "Conflicts: rustdesk-unattended-wayland\nReplaces: rustdesk-unattended-wayland\nDescription:",
         "Description:", 1),
        ("private DRM library staging and probe", "/usr/lib/rustdesk", f"/usr/lib/{slug}", 6),
        ("deb payload directory", "tmpdeb/usr/share/rustdesk", f"tmpdeb/usr/share/{slug}", 24),
        ("deb bundle executable probes", f"glob.glob('tmpdeb/usr/share/{slug}/rustdesk'",
         f"glob.glob('tmpdeb/usr/share/{slug}/{slug}'", 2),
        ("deb Sciter executable destination", f"mv tmpdeb/usr/bin/rustdesk tmpdeb/usr/share/{slug}/'",
         f"mv tmpdeb/usr/bin/rustdesk tmpdeb/usr/share/{slug}/{slug}'", 1),
        ("deb remove stale staged launcher", "rm tmpdeb/usr/bin/rustdesk || true",
         f"rm tmpdeb/usr/bin/{slug} || true", 2),
        ("deb desktop launcher", "/applications/rustdesk.desktop')",
         f"/applications/{slug}.desktop')", 3),
        ("deb URL launcher", "/applications/rustdesk-link.desktop')",
         f"/applications/{slug}-link.desktop')", 3),
        ("deb PNG icon path", "/apps/rustdesk.png')", f"/apps/{slug}.png')", 3),
        ("deb SVG icon path", "/apps/rustdesk.svg')", f"/apps/{slug}.svg')", 3),
        ("deb PNG source", "res/128x128@2x.png tmpdeb/", "res/linux-icon.png tmpdeb/", 3),
        ("deb intermediate name for Flutter and repack", "tmpdeb rustdesk.deb;",
         f"tmpdeb {slug}.deb;", 3),
        ("deb output filename", "rustdesk-%s.deb", f"{slug}-%s.deb", 3),
        ("deb packaged file rename source", "os.rename('rustdesk.deb',", f"os.rename('{slug}.deb',", 3),
        ("legacy deb cargo-bundle handoff", "mv target/release/bundle/deb/rustdesk*.deb ./rustdesk.deb')\n"
         "                system2('dpkg-deb -R rustdesk.deb tmpdeb')",
         f"mv target/release/bundle/deb/rustdesk*.deb ./{slug}.deb')\n"
         f"                system2('dpkg-deb -R {slug}.deb tmpdeb')\n"
         '                system2("rm -f tmpdeb/usr/share/applications/rustdesk.desktop '
         'tmpdeb/usr/share/icons/hicolor/*/apps/rustdesk.png tmpdeb/DEBIAN/md5sums")', 1),
        ("legacy deb maintainer scripts", "cp -a DEBIAN/* tmpdeb/DEBIAN/",
         "cp -a res/DEBIAN/* tmpdeb/DEBIAN/", 1),
        ("Arch artifact filename", "mv rustdesk-%s-0-x86_64.pkg.tar.zst rustdesk-%s-manjaro-arch.pkg.tar.zst",
         f"mv {slug}-%s-0-x86_64.pkg.tar.zst {slug}-%s-manjaro-arch.pkg.tar.zst", 1),
        ("RPM artifact names", "rustdesk-%s-0.x86_64.rpm ./rustdesk-%s-",
         f"{slug}-%s-0.x86_64.rpm ./{slug}-%s-", 2),
    ):
        overlay.literal(path, anchor, old, new, count)


def patch_android(overlay, brand):
    """Reserved for Android package, resources, and intent filters."""


def patch_ios(overlay, brand):
    """Reserved for iOS bundle, resources, and signing."""


HOME_PAGE = "flutter/lib/desktop/pages/desktop_home_page.dart"
TAB_BAR = "flutter/lib/desktop/widgets/tabbar_widget.dart"


def patch_server_settings_ui(overlay):
    main = "flutter/lib/main.dart"
    imp = "import 'models/platform_model.dart';\n"
    overlay.literal(
        main, "MyDesk startup server settings import", imp,
        imp + "import 'package:flutter_hbb/mydesk/server_config.dart'; // MYDESK_UI\n",
    )
    startup = "  runApp(App());\n\n  bool? alwaysOnTop;"
    overlay.literal(
        main, "MyDesk startup server settings sync", startup,
        "  runApp(App());\n"
        "  if (!bind.isIncomingOnly()) MdServerSettings.instance.start(); // MYDESK_UI\n"
        "\n  bool? alwaysOnTop;",
    )
    user = "flutter/lib/models/user_model.dart"
    imp = "import '../utils/http_service.dart' as http;\n"
    overlay.literal(
        user, "MyDesk account server settings import", imp,
        imp + "import '../mydesk/server_config.dart'; // MYDESK_UI\n",
    )
    models = "  static Future<void> updateOtherModels() async {\n"
    overlay.literal(
        user, "MyDesk account settings after login", models,
        models + "    MdServerSettings.instance.accountChanged(); // MYDESK_UI\n",
    )
    reset = "    userName.value = '';\n    displayName.value = '';\n    avatar.value = '';\n"
    overlay.literal(
        user, "MyDesk account settings after logout", reset,
        reset + "    MdServerSettings.instance.accountChanged(); // MYDESK_UI\n",
    )

    infer_api = """    let s0 = get_custom_rendezvous_server(custom);
    if !s0.is_empty() {
        let s = crate::increase_port(&s0, -2);
        if s == s0 {
            let s = if hbb_common::is_ipv6_str(&s) && !s.starts_with('[') {
                format!("[{s}]")
            } else {
                s
            };
            return format!("http://{}:{}", s, config::RENDEZVOUS_PORT - 2);
        } else {
            return format!("http://{}", s);
        }
    }
"""
    overlay.literal(
        "src/common.rs", "MyDesk account endpoint independent of ID server",
        infer_api, "    let _ = custom; // MYDESK_UI\n",
    )

    single = """        if rendezvous_server.is_empty() {
            rendezvous_server = PROD_RENDEZVOUS_SERVER.read().unwrap().clone();
        }
"""
    multiple = """        let s = PROD_RENDEZVOUS_SERVER.read().unwrap().clone();
        if !s.is_empty() {
            return vec![s];
        }
"""
    desktop = '        #[cfg(not(any(target_os = "android", target_os = "ios")))]\n'
    # Without built-in servers, never fall back to RustDesk's public servers unless
    # the user opts in. With built-in servers (MYDESK_RENDEZVOUS_SERVER) they are
    # the default and only an explicit "N" turns them off.
    if os.environ.get("MYDESK_RENDEZVOUS_SERVER"):
        allowed = 'Self::get_option("mydesk-use-public-server") == "N"'
    else:
        allowed = 'Self::get_option("mydesk-use-public-server") != "Y"'
    overlay.literal(
        CONFIG, "MyDesk opt-in for default rendezvous address", single,
        single + desktop
        + f"        if rendezvous_server.is_empty() && {allowed} {{ // MYDESK_UI\n"
        + "            return String::new();\n"
        + "        }\n",
    )
    overlay.literal(
        CONFIG, "MyDesk opt-in for default rendezvous list", multiple,
        multiple + desktop
        + f"        if {allowed} {{ // MYDESK_UI\n"
        + "            return Vec::new();\n"
        + "        }\n",
    )
    nat = "    let server1 = Config::get_rendezvous_server();\n"
    overlay.literal(
        "src/common.rs", "MyDesk NAT test without rendezvous",
        nat, nat + "    if server1.is_empty() { // MYDESK_UI\n"
        + "        return Ok(true);\n"
        + "    }\n",
    )
    overlay.literal(
        "src/common.rs", "MyDesk HTTP fallback without rendezvous",
        "    check_port(Config::get_rendezvous_server(), RENDEZVOUS_PORT)\n",
        "    let server = Config::get_rendezvous_server(); // MYDESK_UI\n"
        "    if server.is_empty() {\n"
        "        return server;\n"
        "    }\n"
        "    check_port(server, RENDEZVOUS_PORT)\n",
    )
    ipc = "src/ipc.rs"
    restart = "            RendezvousMediator::restart();\n        }\n        if self.audio_input"
    overlay.literal(
        ipc, "MyDesk NAT test on first server configuration", restart,
        "            RendezvousMediator::restart();\n"
        "            if self.rendezvous_servers.is_empty() && !Config::get_rendezvous_servers().is_empty() { // MYDESK_UI\n"
        "                crate::test_nat_type();\n"
        "            }\n"
        "        }\n        if self.audio_input",
    )
    overlay.literal(
        ipc, "MyDesk empty rendezvous IPC response",
        "let b: Vec<String> = urls.map(|x| x.to_owned()).collect();",
        "let b: Vec<String> = urls.filter(|x| !x.is_empty()).map(|x| x.to_owned()).collect(); // MYDESK_UI",
    )
    overlay.literal(
        ipc, "MyDesk empty rendezvous list IPC response",
        "return v.split(',').map(|x| x.to_owned()).collect();",
        "return v.split(',').filter(|x| !x.is_empty()).map(|x| x.to_owned()).collect(); // MYDESK_UI",
    )
    client = "        // Same relay gate as the v6 socket below:"
    overlay.literal(
        "src/client.rs", "MyDesk outgoing ID connection requires rendezvous",
        client,
        "        if rendezvous_server.is_empty() { // MYDESK_UI\n"
        '            bail!("ID server is not configured");\n'
        "        }\n\n" + client,
    )
    change_id = "    let mut futs = Vec::new();\n    let err: Arc<Mutex<&str>> = Default::default();"
    overlay.literal(
        "src/ui_interface.rs", "MyDesk ID change requires rendezvous", change_id,
        "    if rendezvous_servers.is_empty() { // MYDESK_UI\n"
        "        return UNKNOWN_ERROR;\n"
        "    }\n\n" + change_id,
    )


def patch_ui(overlay, brand):
    """Apply MyDesk home, incoming-session and remote-window UI hooks.

    Upstream DesktopHomePage keeps its lifecycle (permission checks, service
    start, deep links); only its build() output is replaced. Incoming-only
    custom clients keep the upstream layout.
    """
    if brand.get("ui", "mydesk") != "mydesk":
        print("ui: upstream layout (brand.toml ui != \"mydesk\")")
        return
    patch_server_settings_ui(overlay)
    imp = "import 'package:flutter_hbb/desktop/pages/connection_page.dart';\n"
    overlay.literal(
        HOME_PAGE, "MyDesk UI import", imp,
        imp + "import 'package:flutter_hbb/mydesk/home.dart'; // MYDESK_UI\n"
        "import 'package:flutter_hbb/mydesk/widgets/relay_guide.dart'; // MYDESK_UI\n",
    )
    handler = "      if (call.method == kWindowMainWindowOnTop) {\n"
    overlay.literal(
        HOME_PAGE, "MyDesk window calls from session windows", handler,
        "      if (mdHandleMainWindowCall(call.method)) return null; // MYDESK_UI\n" + handler,
    )
    login = "flutter/lib/common/widgets/login.dart"
    overlay.literal(
        login, "MyDesk OIDC button style",
        '''    final buttonLabel = translate("Continue with {${branding.label}}");
    return Row(children: [''',
        '''    final buttonLabel = translate("Continue with {${branding.label}}");
    final mdStyle = MdOidcStyle.maybeOf(context); // MYDESK_UI
    if (mdStyle != null) {
      return Obx(() => mdStyle.buildButton(
          buttonLabel,
          _IconOP(op: branding.iconKey, icon: icon, margin: EdgeInsets.zero),
          curOP.value == 'rustdesk' || !canStartAuth() ? null : onTap));
    }
    return Row(children: [''',
    )
    imp = "import 'package:flutter_hbb/models/user_model.dart';\n"
    overlay.literal(
        login, "MyDesk login dialog import", imp,
        imp + "import 'package:flutter_hbb/mydesk/widgets/login_dialog.dart'; // MYDESK_UI\n",
    )
    anchor = (
        "    final title = Row(\n"
        "      mainAxisAlignment: MainAxisAlignment.spaceBetween,\n"
    )
    overlay.literal(
        login, "MyDesk login dialog presentation", anchor,
        """    if (isDesktop && desktopType == DesktopType.main && !bind.isIncomingOnly()) { // MYDESK_UI
      return MdLoginDialog(
        username: username,
        password: password,
        userFocusNode: userFocusNode,
        usernameMsg: usernameMsg,
        passwordMsg: passwordMsg,
        isInProgress: isInProgress,
        curOP: curOP,
        showUserPass: !hideAccountPasswordLogin,
        onLogin: onLogin,
        onClose: onDialogCancel,
        loginOptions: loginOptions,
        optionsError: loginOptionsError,
        optionsInProgress: loginOptionsInProgress,
        onRetryOptions: fetchLoginOptions,
        buildOidc: (e) => WidgetOP(
          config: ConfigOP(op: e['name'], icon: e['icon']),
          curOP: curOP,
          startAuth: oidcAuth.start,
          cancelAuth: oidcAuth.cancelCurrent,
          canStartAuth: oidcAuth.canStart,
          cbLogin: (Map<String, dynamic> authBody) async {
            LoginResponse? resp;
            try {
              resp = gFFI.userModel.getLoginResponseFromAuthBody(authBody);
            } catch (e) {
              debugPrint('Failed to parse oidc login body: "$authBody"');
            }
            close(true);
            if (resp != null) {
              handleLoginResponse(resp, false, null);
            }
          },
        ),
      );
    }
"""
        + anchor,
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
    peer_option = (
        "pub fn set_peer_option(id: String, name: String, value: String) {\n"
        "    let mut c = PeerConfig::load(&id);\n"
    )
    overlay.literal(
        "src/ui_interface.rs", "MyDesk UI peer view-only option", peer_option,
        peer_option
        + '    if name == "view_only" { // MYDESK_UI\n'
        + '        c.view_only.v = value == "Y";\n'
        + "    }\n",
    )
    imp = "import 'package:flutter_hbb/desktop/pages/desktop_tab_page.dart';\n"
    overlay.literal(
        "flutter/lib/main.dart", "MyDesk UI window sizing import", imp,
        imp + "import 'package:flutter_hbb/mydesk/home.dart' show ensureMyDeskMinSize; // MYDESK_UI\n",
    )
    restore = "    await restoreWindowPosition(WindowType.Main);\n"
    overlay.literal(
        "flutter/lib/main.dart", "MyDesk UI main window minimum after restore", restore,
        restore
        + "    if (!bind.isIncomingOnly()) { // MYDESK_UI\n"
        + "      await ensureMyDeskMinSize();\n"
        + "    }\n",
    )

    desktop = ('#[cfg(all(feature = "flutter", '
               'any(target_os = "linux", target_os = "macos", target_os = "windows")))]')
    anchor = "    VideoConnCount(Option<usize>),\n"
    overlay.literal(
        "src/ipc.rs", "MyDesk incoming IPC messages", anchor,
        anchor
        + f"    {desktop} // MYDESK_UI\n"
        + "    MyDeskIncomingRequest(Option<(String, Option<i32>)>),\n"
        + f"    {desktop}\n"
        + "    MyDeskIncomingSessions(crate::server::mydesk_incoming::Snapshot),\n"
        + f"    {desktop}\n"
        + "    #[serde(skip)]\n"
        + "    MyDeskCloseIncoming,\n",
    )
    anchor = "                                    handle(data, &mut stream).await;\n"
    context = "                                        continue;\n                                    }\n"
    overlay.literal(
        "src/ipc.rs", "MyDesk incoming main IPC dispatch", context + anchor,
        context
        + f"                                    {desktop} // MYDESK_UI\n"
        + "                                    if let Data::MyDeskIncomingRequest(target) = &data {\n"
        + "                                        if postfix.is_empty() {\n"
        + "                                            if let Some((instance, id)) = target {\n"
        + "                                                crate::server::mydesk_incoming::disconnect(instance, *id);\n"
        + "                                            } else {\n"
        + "                                                let snapshot = crate::server::mydesk_incoming::snapshot();\n"
        + "                                                if let Err(err) = stream.send(&Data::MyDeskIncomingSessions(snapshot)).await {\n"
        + '                                                    log::trace!("Could not send MyDesk incoming sessions: {err}");\n'
        + "                                                }\n"
        + "                                            }\n"
        + "                                        }\n"
        + "                                        continue;\n"
        + "                                    }\n"
        + anchor,
    )
    anchor = "mod raii {\n"
    overlay.literal(
        "src/server/connection.rs", "MyDesk incoming authorized sessions", anchor,
        desktop + """ // MYDESK_UI
pub mod mydesk_incoming {
    use super::{AuthConnType, AuthedConn, Data, AUTHED_CONNS};
    use serde_derive::{Deserialize, Serialize};
    use std::sync::OnceLock;

    #[derive(Clone, Debug, Serialize, Deserialize)]
    pub struct Session {
        id: i32,
        peer_id: String,
        name: String,
        connection_type: String,
    }

    #[derive(Clone, Debug, Serialize, Deserialize)]
    pub struct Snapshot {
        instance: String,
        sessions: Vec<Session>,
    }

    fn instance() -> &'static str {
        static INSTANCE: OnceLock<String> = OnceLock::new();
        INSTANCE.get_or_init(|| uuid::Uuid::new_v4().to_string())
    }

    pub fn snapshot() -> Snapshot {
        let sessions = AUTHED_CONNS
            .lock()
            .unwrap()
            .iter()
            .filter(|conn| conn.conn_type == AuthConnType::Remote)
            .map(|conn| Session {
                id: conn.conn_id,
                peer_id: conn.session_key.peer_id.clone(),
                name: conn.session_key.name.clone(),
                connection_type: conn.conn_type.as_str().to_owned(),
            })
            .collect();
        Snapshot {
            instance: instance().to_owned(),
            sessions,
        }
    }

    pub fn disconnect(expected_instance: &str, id: Option<i32>) {
        // The numeric connection ID can be reused after a server restart.
        if expected_instance != instance() {
            return;
        }
        disconnect_remote(&AUTHED_CONNS.lock().unwrap(), id);
    }

    fn disconnect_remote(conns: &[AuthedConn], id: Option<i32>) {
        for conn in conns.iter().filter(|conn| {
            conn.conn_type == AuthConnType::Remote && id.map_or(true, |id| conn.conn_id == id)
        }) {
            if let Err(err) = conn.sender.send(Data::MyDeskCloseIncoming) {
                hbb_common::log::trace!("Incoming session {} already closed: {err}", conn.conn_id);
            }
        }
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        #[test]
        fn disconnect_targets_only_the_requested_remote_sessions() {
            use super::super::SessionKey;
            use hbb_common::tokio::sync::mpsc;

            let make_conn = |conn_id, conn_type| {
                let (sender, receiver) = mpsc::unbounded_channel();
                let conn = AuthedConn {
                    conn_id,
                    conn_type,
                    session_key: SessionKey {
                        peer_id: String::new(),
                        name: String::new(),
                        session_id: 0,
                    },
                    sender,
                    printer: false,
                };
                (conn, receiver)
            };
            let (first, mut first_rx) = make_conn(1, AuthConnType::Remote);
            let (second, mut second_rx) = make_conn(2, AuthConnType::Remote);
            let (file, mut file_rx) = make_conn(3, AuthConnType::FileTransfer);
            let conns = [first, second, file];

            disconnect_remote(&conns, Some(2));
            assert!(matches!(second_rx.try_recv(), Ok(Data::MyDeskCloseIncoming)));
            assert!(first_rx.try_recv().is_err());
            disconnect_remote(&conns, None);
            assert!(matches!(first_rx.try_recv(), Ok(Data::MyDeskCloseIncoming)));
            assert!(matches!(second_rx.try_recv(), Ok(Data::MyDeskCloseIncoming)));
            assert!(file_rx.try_recv().is_err());
        }
    }
}

""" + anchor,
    )
    anchor = "                Some(data) = rx_from_authed.recv() => {\n                    match data {\n"
    overlay.literal(
        "src/server/connection.rs", "MyDesk incoming manual close", anchor,
        anchor
        + f"                        {desktop} // MYDESK_UI\n"
        + """                        ipc::Data::MyDeskCloseIncoming => {
                            conn.chat_unanswered = false;
                            conn.file_transferred = false;
                            conn.send_close_reason_no_retry("").await;
                            conn.on_close("connection manager", true).await;
                            break;
                        }
""",
    )
    status_file = "src/ui_interface.rs"
    anchor = "    pub video_conn_count: usize,\n"
    overlay.literal(
        status_file, "MyDesk incoming UI status field", anchor,
        anchor
        + f"    {desktop} // MYDESK_UI\n"
        + '    #[serde(skip_serializing_if = "Option::is_none")]\n'
        + "    pub mydesk_incoming: Option<crate::server::mydesk_incoming::Snapshot>,\n",
    )
    for indent, label in ((8, "initial"), (12, "offline"), (36, "online")):
        pad = " " * indent
        anchor = pad + ("video_conn_count: 0,\n" if indent == 8 else "video_conn_count,\n")
        if indent == 12:
            anchor = '            id: id.clone(),\n            #[cfg(feature = "flutter")]\n' + anchor
        value = "mydesk_incoming.clone()" if indent == 36 else "None"
        if indent == 36:
            anchor = " " * 36 + 'id: id.clone(),\n' + " " * 36 + '#[cfg(feature = "flutter")]\n' + anchor
        overlay.literal(
            status_file, f"MyDesk incoming {label} UI status", anchor,
            anchor + f"{pad}{desktop} // MYDESK_UI\n{pad}mydesk_incoming: {value},\n",
        )
    anchor = "        *UI_STATUS.lock().unwrap() = UiStatus {\n            status_num: -1,\n"
    overlay.literal(
        status_file, "MyDesk incoming reset offline video count", anchor,
        f"        {desktop} // MYDESK_UI\n"
        + "        {\n            video_conn_count = 0;\n        }\n"
        + anchor,
    )
    anchor = '        if let Ok(mut c) = ipc::connect(1000, "").await {\n'
    overlay.literal(
        status_file, "MyDesk incoming per-IPC snapshot", anchor,
        anchor + f"            {desktop} // MYDESK_UI\n            let mut mydesk_incoming = None;\n",
    )
    anchor = "                            Ok(Some(ipc::Data::VideoConnCount(Some(n)))) => {\n                                video_conn_count = n;\n                            }\n"
    overlay.literal(
        status_file, "MyDesk incoming snapshot response", anchor,
        anchor
        + f"                            {desktop} // MYDESK_UI\n"
        + """                            Ok(Some(ipc::Data::MyDeskIncomingSessions(snapshot))) => {
                                mydesk_incoming = Some(snapshot);
                                UI_STATUS.lock().unwrap().mydesk_incoming = mydesk_incoming.clone();
                            }
""",
    )
    anchor = "                        c.send(&ipc::Data::VideoConnCount(None)).await.ok();\n"
    overlay.literal(
        status_file, "MyDesk incoming snapshot request", anchor,
        anchor
        + f"                        {desktop} // MYDESK_UI\n"
        + """                        if !is_cm {
                            if let Err(err) = c.send(&ipc::Data::MyDeskIncomingRequest(None)).await {
                                log::trace!("Could not request MyDesk incoming sessions: {err}");
                            }
                        }
""",
    )
    anchor = "pub fn main_set_common(_key: String, _value: String) {\n"
    overlay.literal(
        "src/flutter_ffi.rs", "MyDesk incoming disconnect bridge dispatch", anchor,
        anchor
        + f"    {desktop} // MYDESK_UI\n"
        + """    if _key == "mydesk-disconnect-incoming" {
        match serde_json::from_str::<(String, Option<i32>)>(&_value) {
            Ok(target) => {
                let sender = ui_interface::SENDER.lock().unwrap();
                if let Err(err) = sender.send(crate::ipc::Data::MyDeskIncomingRequest(Some(target))) {
                    log::trace!("Could not queue MyDesk incoming disconnect: {err}");
                }
            }
            Err(err) => log::trace!("Invalid MyDesk incoming disconnect target: {err}"),
        }
        return;
    }
""",
    )

    remote_tab = "flutter/lib/desktop/pages/remote_tab_page.dart"
    remote_page = "flutter/lib/desktop/pages/remote_page.dart"
    anchor = "import 'package:flutter_hbb/models/input_model.dart';\n"
    overlay.literal(
        remote_tab, "MyDesk UI session chrome imports", anchor,
        anchor
        + "import 'package:flutter_hbb/mydesk/remote/exit_confirm_dialog.dart'; // MYDESK_UI\n"
        + "import 'package:flutter_hbb/mydesk/remote/session_state.dart';\n"
        + "import 'package:flutter_hbb/mydesk/remote/session_title_bar.dart';\n",
    )
    overlay.literal(
        remote_tab, "MyDesk UI per-session toolbar visibility",
        "          toolbarState: ToolbarState(),",
        "          toolbarState: MyDeskSessionState(), // MYDESK_UI",
        count=2,
    )
    anchor = "        onWindowCloseButton: handleWindowCloseButton,\n"
    overlay.literal(
        remote_tab, "MyDesk UI session title bar", anchor,
        anchor
        + "        barColor: myDeskSessionBarColor, // MYDESK_UI\n"
        + "        barContentBuilder: (peerTabs) => MyDeskSessionTitleBar(\n"
        + "          controller: tabController, peerTabs: peerTabs,\n"
        + "        ),\n",
    )
    overlay.literal(
        remote_tab, "MyDesk UI session control center",
        "            const AddButton(),",
        "            MyDeskSessionControls(controller: tabController), // MYDESK_UI",
    )
    overlay.literal(
        remote_tab, "MyDesk UI fullscreen control center",
        "        pageViewBuilder: (pageView) => pageView,",
        "        pageViewBuilder: (pageView) => Stack( // MYDESK_UI\n"
        + "          fit: StackFit.expand,\n"
        + "          children: [\n"
        + "            pageView,\n"
        + "            Positioned(\n"
        + "              top: 8, right: 12,\n"
        + "              child: MyDeskSessionControls(\n"
        + "                controller: tabController, floating: true,\n"
        + "              ),\n"
        + "            ),\n"
        + "          ],\n"
        + "        ),",
    )
    for peer in ("peerId!", "id", "key"):
        anchor = (
            "          if (await desktopTryShowTabAuditDialogCloseCancelled(\n"
            f"            id: {peer},\n"
            "            tabController: tabController,\n"
            "          )) {"
        )
        overlay.literal(
            remote_tab, f"MyDesk UI confirm session close ({peer})", anchor,
            ("          cancelFunc();\n" if peer == "key" else "")
            + "          if (!await canCloseMyDeskSession( // MYDESK_UI\n"
            + f"              context, tabController, {peer})) {{",
        )
    overlay.literal(
        remote_tab, "MyDesk UI dismiss context menu once",
        "          tabController.closeBy(key);\n          cancelFunc();",
        "          tabController.closeBy(key); // MYDESK_UI",
    )
    anchor = (
        "      if (await desktopTryShowTabAuditDialogCloseCancelled(\n"
        "        id: tabController.state.value.tabs[0].key,\n"
        "        tabController: tabController,\n"
        "      )) {"
    )
    overlay.literal(
        remote_tab, "MyDesk UI confirm single-session window close", anchor,
        "      final tab = tabController.state.value.tabs.single; // MYDESK_UI\n"
        + "      if (!await canCloseMyDeskSession(context, tabController, tab.key) ||\n"
        + "          tabController.length != 1 ||\n"
        + "          !identical(tabController.state.value.tabs.single, tab)) {",
    )

    anchor = "  final Color? selectedBorderColor;\n\n  final DesktopTabController controller;"
    overlay.literal(
        TAB_BAR, "MyDesk UI tab bar slots", anchor,
        "  final Color? selectedBorderColor;\n"
        + "  final Color? barColor; // MYDESK_UI\n"
        + "  final Widget Function(Widget peerTabs)? barContentBuilder;\n\n"
        + "  final DesktopTabController controller;",
    )
    constructor_end = "  }) : super(key: key);\n\n  static RxString tablabelGetter("
    overlay.literal(
        TAB_BAR, "MyDesk UI tab bar slot parameters",
        "    this.selectedBorderColor,\n" + constructor_end,
        "    this.selectedBorderColor,\n"
        + "    this.barColor, // MYDESK_UI\n"
        + "    this.barContentBuilder,\n"
        + constructor_end,
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI title bar color",
        "                  child: _buildBar(),",
        "                  child: widget.barColor == null // MYDESK_UI\n"
        + "                      ? _buildBar()\n"
        + "                      : Theme(\n"
        + "                          data: MyTheme.lightTheme,\n"
        + "                          child: Material(\n"
        + "                            color: widget.barColor, child: _buildBar(),\n"
        + "                          ),\n"
        + "                        ),",
    )
    anchor = "                onTap: !isIncomingHomePage && showMaximize\n"
    overlay.literal(
        TAB_BAR, "MyDesk UI drag hit testing", anchor,
        "                behavior: widget.barContentBuilder == null // MYDESK_UI\n"
        + "                    ? null : HitTestBehavior.opaque,\n"
        + anchor,
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI session app icon",
        "                      offstage: kUseCompatibleUiMode || isMacOS,",
        "                      offstage: kUseCompatibleUiMode || isMacOS ||\n"
        + "                          widget.barContentBuilder != null, // MYDESK_UI",
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI insert session bar content",
        "                        child: Listener(\n"
        + "                            // handle mouse wheel",
        "                        child: Builder(builder: (_) { // MYDESK_UI\n"
        + "                          final peerTabs = Listener(\n"
        + "                            // handle mouse wheel",
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI end session bar content",
        "                              selectedBorderColor: selectedBorderColor,\n"
        + "                            ))),",
        "                              selectedBorderColor: selectedBorderColor,\n"
        + "                            ));\n"
        + "                          return widget.barContentBuilder?.call(peerTabs) ?? peerTabs; // MYDESK_UI\n"
        + "                        })),",
    )

    anchor = "import 'package:flutter_hbb/models/state_model.dart';\n"
    overlay.literal(
        remote_page, "MyDesk UI session state import", anchor,
        anchor + "import 'package:flutter_hbb/mydesk/remote/session_state.dart'; // MYDESK_UI\n",
    )
    anchor = "        registerToolbarShortcuts(context, widget.id, _ffi);\n"
    overlay.literal(
        remote_page, "MyDesk UI first-image session state", anchor,
        anchor
        + "        if (widget.toolbarState case MyDeskSessionState session) { // MYDESK_UI\n"
        + "          session.onFirstImage(_ffi, widget.tabController);\n"
        + "        }\n",
    )


def patch_updater(overlay):
    desktop = 'any(target_os = "windows", target_os = "macos", target_os = "linux")'
    updater = "src/updater.rs"
    overlay.literal(updater, "CC Remote release updater", "mod download;",
                    f'mod download;\n#[cfg({desktop})]\npub(crate) mod cc {{\n'
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/updater.rs"));\n}')
    overlay.literal("src/updater/download.rs", "verify cached CC installer",
                    "fn verify_file_sha256(path: &Path, expected_sha256: &str) -> ResultType<()> {",
                    "pub(super) fn verify_file_sha256(path: &Path, expected_sha256: &str) -> ResultType<()> {")
    overlay.literal("src/common.rs", "CC Remote release check",
                    "    let (request, url) =\n        hbb_common::version_check_request(",
                    f"    #[cfg({desktop})]\n"
                    "    if crate::updater::cc::enabled() {\n"
                    "        return tokio::task::spawn_blocking(crate::updater::cc::refresh_legacy_check).await?;\n"
                    "    }\n"
                    "    let (request, url) =\n        hbb_common::version_check_request(")
    for name in ("start_auto_update", "start_auto_update_macos"):
        head = f"pub fn {name}() {{"
        overlay.literal(updater, f"disable unattended {name}",
                        head, f"{head}\n    #[cfg({desktop})]\n"
                        "    if crate::updater::cc::enabled() {\n        return;\n    }")
    main = "flutter/lib/main.dart"
    overlay.literal(main, "desktop updater model import", "import 'consts.dart';\n",
                    "import 'consts.dart';\nimport 'mydesk/updater/update_model.dart';\n")
    overlay.literal(main, "start desktop update checks",
                    "void runMainApp(bool startService) async {\n"
                    "  // register uni links\n  await initEnv(kAppTypeMain);\n  checkUpdate();",
                    "void runMainApp(bool startService) async {\n"
                    "  // register uni links\n  await initEnv(kAppTypeMain);\n"
                    "  MdUpdateModel.instance.startAutoCheck();")
    ffi = "src/flutter_ffi.rs"
    overlay.literal(ffi, "comparable release version", "pub fn main_get_version() -> String {",
                    f"pub fn main_get_version() -> String {{\n    #[cfg({desktop})]\n"
                    "    if crate::updater::cc::enabled() {\n"
                    "        return crate::updater::cc::current_version().to_owned();\n    }")
    overlay.literal(ffi, "CC Remote update commands", "pub fn main_get_common(key: String) -> String {",
                    f"pub fn main_get_common(key: String) -> String {{\n    #[cfg({desktop})]\n"
                    '    if let Some(command) = key.strip_prefix("cc-update:") {\n'
                    "        return crate::updater::cc::command(command);\n    }")
    overlay.literal("src/ipc.rs", "update session status",
                    '                if name == "id" {\n                    value = Some(Config::get_id());',
                    f'                if cfg!({desktop}) && name == "cc-update-idle" {{\n'
                    '                    #[cfg(' + desktop + ')]\n'
                    "                    { value = Some(crate::updater::has_no_active_conns().to_string()); }\n"
                    f"                    #[cfg(not({desktop}))]\n"
                    "                    { value = None; }\n"
                    '                } else if name == "id" {\n                    value = Some(Config::get_id());')
    overlay.literal("build.rs", "recompile when CI version changes", "    hbb_common::gen_version();",
                    '    println!("cargo:rerun-if-env-changed=CC_REMOTE_VERSION");\n    hbb_common::gen_version();')
    overlay.literal("build.py", "Debian build version",
                    "    version = get_version()\n    features =",
                    '    version = get_version()\n'
                    '    if sys.platform.startswith("linux") and linux_packaging_branch() == "deb":\n'
                    '        version = os.environ.get("CC_REMOTE_VERSION", version)\n    features =')

    macos = "src/platform/macos.rs"
    overlay.literal(macos, "explicit macOS release update", "fn update_from_verified_dmg(",
                    "fn cc_update_signer_check(cc_confirmed: Option<bool>) -> &'static str {\n"
                    "    if cc_confirmed.is_some() {\n"
                    '        include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/verify-macos-update-signer.sh"))\n'
                    '    } else {\n        ""\n    }\n}\n\n'
                    "pub(crate) fn install_cc_update(\n"
                    "    path: &str, sha256: &str, size: u64, confirmed: bool,\n"
                    ") -> ResultType<()> {\n"
                    "    let verified = copy_and_verify_dmg_file(path, sha256, Some(size))?;\n"
                    "    update_me_from_source_with_policy(verified_dmg_update_source(&verified)?, Some(confirmed))?;\n"
                    "    drop(verified);\n"
                    "    crate::updater::cc::cleanup_installed_download(Path::new(path));\n"
                    "    extern \"C\" { fn QuitCcUpdateGuiOnMainThread(); }\n"
                    "    unsafe { QuitCcUpdateGuiOnMainThread() };\n"
                    "    Ok(())\n}\n\nfn update_from_verified_dmg(")
    overlay.literal("src/platform/macos.mm", "terminate CC update GUI on AppKit thread",
                    'extern "C" bool MacCheckAdminAuthorization() {',
                    'extern "C" void QuitCcUpdateGuiOnMainThread() {\n'
                    '    dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });\n'
                    '}\n\nextern "C" bool MacCheckAdminAuthorization() {')
    overlay.literal(macos, "macOS release update policy",
                    "fn update_me_from_source(update_source: UpdateSource) -> ResultType<()> {",
                    "fn update_me_from_source(update_source: UpdateSource) -> ResultType<()> {\n"
                    "    update_me_from_source_with_policy(update_source, None)\n}\n\n"
                    "fn update_me_from_source_with_policy(\n"
                    "    update_source: UpdateSource, cc_confirmed: Option<bool>,\n"
                    ") -> ResultType<()> {")
    overlay.literal(macos, "reload installed launchd service after CC Remote upgrade",
                    "    if is_installed_daemon && !is_service_stopped {",
                    "    if is_installed_daemon && (cc_confirmed.is_some() || !is_service_stopped) {")
    overlay.literal(macos, "late session guard for launchd upgrade",
                    "fn update_daemon_agent(agent_plist_file: String, update_source: UpdateSource) -> ResultType<()> {",
                    "fn update_daemon_agent(\n"
                    "    agent_plist_file: String, update_source: UpdateSource, cc_confirmed: Option<bool>,\n"
                    ") -> ResultType<()> {")
    overlay.literal(macos, "pass late session guard to launchd upgrade",
                    "update_daemon_agent(agent_plist_file, update_source)?;",
                    "update_daemon_agent(agent_plist_file, update_source, cc_confirmed)?;")
    cc_update_mode = 'match cc_confirmed { Some(false) => "1", Some(true) => "0", None => "legacy" }'
    overlay.literal(macos, "launchd updater arguments",
                    "            .arg(expected_sha256);\n        match cmd.output()",
                    '            .arg(expected_sha256)\n'
                    f'            .arg({cc_update_mode})\n'
                    '            .arg(cc_update_signer_check(cc_confirmed));\n        match cmd.output()')
    overlay.literal(macos, "standalone updater arguments",
                    "            .arg(expected_bundle_id)\n            .output();",
                    '            .arg(expected_bundle_id)\n'
                    f'            .arg({cc_update_mode})\n'
                    '            .arg(cc_update_signer_check(cc_confirmed))\n'
                    '            .arg(if cc_confirmed.is_some() {\n'
                    '                std::env::current_exe()?\n'
                    '            } else {\n'
                    '                PathBuf::new()\n'
                    '            })\n'
                    '            .output();')
    for path, end, next_step, check, user in (
        ("src/platform/privileges_scripts/update.scpt",
         "source_path, expected_sha256}",
         ' & "transaction_started=1;" & unload_agent',
         'quoted form of service_executable', 'quoted form of user'),
        (macos, "expected_sha256, expected_bundle_id}",
         ' & kill_others & copy_files',
         'quoted form of (app_bundle & "/Contents/MacOS/service")', 'user_name_q'),
    ):
        running_app_arg = ", running_executable" if path == macos else ""
        running_app = ' & " " & quoted form of running_executable' if path == macos else ""
        overlay.literal(path, "session and signer check arguments", end,
                        end[:-1] + f", require_idle, signer_check{running_app_arg}" + "}")
        overlay.literal(path, "verify signer of root-owned bundle",
                        " & prepare_verified & validate_verified_app & ",
                        " & prepare_verified & validate_verified_app & check_signer & ")
        overlay.literal(path, "session check immediately before swap",
                        next_step, " & check_idle & check_gui_users" + next_step)
        old = "set sh to \"set -e; transaction_started=0;"
        prefix = (" " * 2 if path.endswith("scpt") else "\t    ")
        overlay.literal(path, "privileged session check",
                        prefix + old,
                        prefix + 'set check_idle to ""\n' + prefix
                        + f'if require_idle is "1" then set check_idle to {check} & " --cc-update-idle;"\n'
                        + prefix + 'set check_gui_users to ""\n' + prefix
                        + f'if require_idle is not "legacy" then set check_gui_users to {check} '
                        + f'& " --cc-update-single-user $(/usr/bin/id -u " & {user} & ");"\n'
                        + prefix + 'set check_signer to ""\n'
                        + prefix + 'if signer_check is not "" then set check_signer to "/bin/sh -ec " & '
                        'quoted form of signer_check & " update-signer " & quoted form of app_bundle & '
                        r'" \"$verified_app\" \"$verified_dir\""'
                        + running_app + ' & ";"\n'
                        + prefix + old)
    launchd_script = "src/platform/privileges_scripts/update.scpt"
    wait_for_bootout = (
        r'wait_for_bootout() { for _ in $(/usr/bin/seq 1 30); do loaded=0; '
        r'for job in \"$@\"; do if launchctl print \"$job\" >/dev/null 2>&1; '
        r'then loaded=1; break; fi; done; if [ \"$loaded\" -eq 0 ]; then return 0; fi; '
        r'sleep 1; done; echo \"Timed out waiting for launchd bootout: $*\" >&2; return 1; };'
    )
    overlay.literal(launchd_script, "wait for launchd bootout before rollback restore",
                    '  set rollback_update to "status=$?;',
                    '  set wait_for_bootout to "' + wait_for_bootout + '"\n'
                    '  set rollback_update to "status=$?;')
    overlay.literal(launchd_script, "poll launchd jobs before bootstrap",
                    '& unload_agent & unload_service & rollback_bundle & rollback_plists & restore_service & restore_agent &',
                    '& agent_label_cmd & unload_agent & unload_service & rollback_bundle & rollback_plists & '
                    'wait_for_bootout & "if wait_for_bootout " & daemon_target_q & "; then " & '
                    'restore_service & "else rollback_status=1; fi; '
                    r'if wait_for_bootout \"gui/$uid/$agent_label\" \"user/$uid/$agent_label\" \"system/$agent_label\"; then " & '
                    'restore_agent & "else rollback_status=1; fi;" &')
    overlay.literal("res/update/test_macos_update_scripts.py", "launchd script fixture arguments",
                    '["osascript", "-e", script, "test", "0", "", ""],',
                    '["osascript", "-e", script, "test", "0", "", "", "legacy", ""],')
    overlay.literal(macos, "session status for privileged Mac installer",
                    "pub fn quit_gui() {",
                    "pub fn cc_update_idle() -> bool {\n    crate::updater::has_no_active_conns_ipc()\n}\n\n"
                    "pub fn cc_update_single_user(uid: u32) -> bool {\n"
                    "    let uids = get_logged_in_uids();\n"
                    "    if uids.as_slice() != [uid] {\n"
                    '        eprintln!("CC update requires a single logged-in GUI user");\n'
                    "        return false;\n    }\n"
                    "    true\n}\n\n"
                    "pub fn quit_gui() {")
    overlay.literal("src/service.rs", "macOS late session check",
                    "    if args.len() > 1 && args[1] == \"--write-plists\" {",
                    '    if args.get(1).map(String::as_str) == Some("--cc-update-idle") {\n'
                    '        std::process::exit(if librustdesk::platform::cc_update_idle() { 0 } else { 1 });\n'
                    '    }\n'
                    '    if args.get(1).map(String::as_str) == Some("--cc-update-single-user") {\n'
                    '        let allowed = args.get(2).and_then(|uid| uid.parse().ok())\n'
                    '            .is_some_and(librustdesk::platform::cc_update_single_user);\n'
                    '        std::process::exit(if allowed { 0 } else { 1 });\n'
                    '    }\n    if args.len() > 1 && args[1] == "--write-plists" {')

    windows = "src/platform/windows.rs"
    overlay.literal(windows, "verified CC Remote MSI handoff", "pub fn update_me_msi(",
                    "pub(crate) fn install_cc_update(msi: &str, sha256: &str, confirmed: bool) -> ResultType<()> {\n"
                    "    verified_update::cc::install(msi, sha256, confirmed)\n}\n\npub fn update_me_msi(")
    verified = "src/platform/windows/verified_update.rs"
    overlay.literal(verified, "same-user MSI relaunch", "mod file;",
                    'mod file;\npub(super) mod cc {\n'
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/windows_update.rs"));\n}')
    overlay.literal(verified, "MSI update service property",
                    "fn verified_msi_install_commands(msi: &Path, quiet: bool) -> ResultType<String> {",
                    "fn verified_msi_install_commands(msi: &Path, quiet: bool, service_args: &str) -> ResultType<String> {")
    overlay.literal(verified, "MSI update argument forwarding",
                    "{quiet_args}{printer_args} REBOOT=", "{quiet_args}{printer_args}{service_args} REBOOT=")
    overlay.literal(verified, "existing MSI update arguments",
                    "verified_msi_install_commands(update.path(), quiet)?",
                    'verified_msi_install_commands(update.path(), quiet, "")?')
    overlay.literal("src/core_main.rs", "Windows late session check",
                    '        if args[0] == "--version" {',
                    '        #[cfg(windows)]\n'
                    '        if args[0] == "--cc-update-idle" {\n'
                    '            std::process::exit(i32::from(crate::updater::cc::has_active_sessions()));\n'
                    '        }\n'
                    '        if args[0] == "--version" {')
    components = "res/msi/Package/Components/RustDesk.wxs"
    overlay.literal(components, "preserve previously installed service on quiet upgrade",
                    '\t\t<Property Id="TerminateProcesses" Value="AppTest.exe" />',
                    '\t\t<Property Id="CC_KEEP_SERVICE" Secure="yes" />\n'
                    '\t\t<Property Id="TerminateProcesses" Value="AppTest.exe" />')
    for action in ("CreateStartService", "CreateStartService.SetParam"):
        head = (f'<Custom Action="{action}" Before="'
                + ("InstallFinalize" if action == "CreateStartService" else "CreateStartService")
                + '" Condition="(NOT (Installed AND REMOVE AND NOT UPGRADINGPRODUCTCODE)) AND ')
        condition = '(NOT STOP_SERVICE=&quot;&apos;Y&apos;&quot;)'
        overlay.literal(components, f"{action} uses legacy path outside CC upgrade",
                        head + condition, head + "CC_KEEP_SERVICE &lt;&gt; 1 AND " + condition)
    overlay.literal(components, "checked service transaction properties",
                    '\t\t<CustomAction Id="TryStopDeleteService.SetParam"',
                    '\t\t<CustomAction Id="CcStartService.SetParam" Property="CcStartService" '
                    'Value="+$(var.Product);&quot;[INSTALLFOLDER_INNER]$(var.Product).exe&quot; --service" />\n'
                    '\t\t<CustomAction Id="CcStopServiceOnRollback.SetParam" '
                    'Property="CcStopServiceOnRollback" Value="-$(var.Product);" />\n'
                    '\t\t<CustomAction Id="TryStopDeleteService.SetParam"')
    overlay.literal(components, "check the updater service before MSI commits",
                    '\t\t\t<Custom Action="CustomActionHello" Before="InstallFinalize" />',
                    '\t\t\t<Custom Action="CcStartService" Before="InstallFinalize" Condition="CC_KEEP_SERVICE = 1" />\n'
                    '\t\t\t<Custom Action="CcStartService.SetParam" Before="CcStartService" Condition="CC_KEEP_SERVICE = 1" />\n'
                    '\t\t\t<Custom Action="CcStopServiceOnRollback" Before="CcStartService.SetParam" Condition="CC_KEEP_SERVICE = 1" />\n'
                    '\t\t\t<Custom Action="CcStopServiceOnRollback.SetParam" Before="CcStopServiceOnRollback" Condition="CC_KEEP_SERVICE = 1" />\n'
                    '\n\t\t\t<Custom Action="CustomActionHello" Before="InstallFinalize" />')
    overlay.literal("res/msi/Package/Fragments/CustomActions.wxs", "checked MSI service actions",
                    '\t\t<CustomAction Id="CreateStartService" DllEntry=',
                    '\t\t<CustomAction Id="CcStartService" DllEntry="CreateStartService" '
                    'Impersonate="no" Execute="deferred" Return="check" BinaryRef="Custom_Actions_Dll"/>\n'
                    '\t\t<CustomAction Id="CcStopServiceOnRollback" DllEntry="CreateStartService" '
                    'Impersonate="no" Execute="rollback" Return="ignore" BinaryRef="Custom_Actions_Dll"/>\n'
                    '\t\t<CustomAction Id="CreateStartService" DllEntry=')
    actions = "res/msi/CustomActions/CustomActions.cpp"
    overlay.literal(actions, "synchronous MSI updater service action",
                    "UINT __stdcall CreateStartService(__in MSIHANDLE hInstall)",
                    """static bool ChangeCcUpdateService(LPCWSTR name, LPCWSTR binary, LPCWSTR display, bool start)
{
    for (int attempt = 0; attempt < 30; ++attempt) {
        SERVICE_STATUS_PROCESS status = {};
        if (!QueryServiceStatusExW(name, &status)) {
            if (!start) {
                return true;
            }
            MyCreateServiceW(name, display, binary);
            MyStartServiceW(name);
        } else if (start) {
            if (status.dwCurrentState == SERVICE_RUNNING) {
                return true;
            }
            if (status.dwCurrentState == SERVICE_STOPPED) {
                MyStartServiceW(name);
            }
        } else if (status.dwCurrentState == SERVICE_STOPPED) {
            return true;
        } else if (status.dwCurrentState != SERVICE_STOP_PENDING) {
            MyStopServiceW(name);
        }
        Sleep(1000);
    }
    WcaLog(LOGMSG_STANDARD, "Timed out waiting for CC update service: %ls", name);
    return false;
}

UINT __stdcall CreateStartService(__in MSIHANDLE hInstall)""")
    overlay.literal(actions, "route checked MSI update and rollback service actions",
                    "    if (MyCreateServiceW(svcName, szSvcDisplayName, svcBinary)) {",
                    """    if (svcName[0] == L'+' || svcName[0] == L'-') {
        bool start = svcName[0] == L'+';
        hr = StringCchPrintfW(szSvcDisplayName, cchSvcDisplayName, L"%ls Service", svcName + 1);
        ExitOnFailure(hr, "Failed to compose CC service display name");
        hr = ChangeCcUpdateService(svcName + 1, svcBinary, szSvcDisplayName, start) ? S_OK : E_FAIL;
        goto LExit;
    }
    if (MyCreateServiceW(svcName, szSvcDisplayName, svcBinary)) {""")


def patch_wake(overlay):
    desktop = 'any(target_os = "windows", target_os = "macos", target_os = "linux")'
    overlay.literal(
        "src/lib.rs", "desktop wake module", "mod ui_cm_interface;",
        f'#[cfg({desktop})]\nmod md_wake {{\n'
        '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/wake.rs"));\n}\n\n'
        'mod ui_cm_interface;',
    )
    overlay.literal(
        "src/server.rs", "start wake host in the background server",
        '        allow_err!(crate::trusted_devices::initialize());\n        #[cfg(target_os = "windows")]',
        f'        #[cfg({desktop})]\n        crate::md_wake::start_background();\n'
        '        allow_err!(crate::trusted_devices::initialize());\n        #[cfg(target_os = "windows")]',
    )
    overlay.literal(
        "src/core_main.rs", "dispatch the Windows user wake worker",
        '    hbb_common::init_log(false, &log_name);',
        '    hbb_common::init_log(false, &log_name);\n'
        '    #[cfg(windows)]\n    if crate::md_wake::dispatch_worker(&args) {\n        return None;\n    }',
    )
    overlay.literal(
        "Cargo.toml", "Windows wake user process and job APIs",
        '    "ioapiset",\n    "winspool",',
        '    "ioapiset",\n    "jobapi2",\n    "netioapi",\n    "processthreadsapi",\n    "userenv",\n'
        '    "wtsapi32",\n    "winsock2",\n    "winspool",',
    )
    overlay.literal(
        "flutter/pubspec.yaml", "wake account fingerprint dependency",
        "  http: ^1.1.0", "  http: ^1.1.0\n  crypto: ^3.0.3",
    )
    overlay.literal(
        "flutter/pubspec.lock", "wake account fingerprint lockfile",
        '  crypto:\n    dependency: transitive',
        '  crypto:\n    dependency: "direct main"',
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "wake account lifecycle import",
        "import '../common.dart';",
        "import '../common.dart';\nimport '../mydesk/wake/wake_model.dart';",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "bind a refreshed wake login",
        "      _parseAndUpdateUser(user);",
        "      if (token == bind.mainGetLocalOption(key: 'access_token')) {\n"
        "        await MdWakeAgent.instance.rememberAccount(url, token, user.name);\n"
        "      }\n"
        "      _parseAndUpdateUser(user);",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "bind a new wake login",
        "    return getLoginResponseFromAuthBody(body);",
        "    return getLoginResponseFromAuthBody(body, wakeApi: url);",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "accept the wake login API origin",
        "  LoginResponse getLoginResponseFromAuthBody(Map<String, dynamic> body) {",
        "  LoginResponse getLoginResponseFromAuthBody(Map<String, dynamic> body, {String? wakeApi}) {",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "bind the account to the login token",
        "      _parseAndUpdateUser(loginResponse.user!);",
        "      _parseAndUpdateUser(loginResponse.user!);\n"
        "      unawaited(MdWakeAgent.instance.rememberLogin(\n"
        "          wakeApi, loginResponse.access_token!, loginResponse.user!.name));",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "undeclare the wake agent before logout",
        '''    try {
      final url = apiServer ?? await bind.mainGetApiServer();''',
        '''    try {
      await MdWakeAgent.instance.beforeLogout();
      final url = apiServer ?? await bind.mainGetApiServer();''',
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "resume wake lifecycle after logout",
        '''      await reset(resetOther: true);
      gFFI.dialogManager.dismissByTag(tag);''',
        '''      try {
        await reset(resetOther: true);
      } finally {
        MdWakeAgent.instance.afterLogout();
        gFFI.dialogManager.dismissByTag(tag);
      }''',
    )
    anchor = '    if key == "is-printer-installed" {'
    overlay.literal(
        "src/flutter_ffi.rs", "desktop wake ownership, interface and discovery bridge", anchor,
        f"    #[cfg({desktop})]\n"
        '    match key.as_str() {\n'
        '        "md-wake:background" => return crate::md_wake::background_status(),\n'
        '        "md-wake:acquire" => return crate::md_wake::acquire_foreground().to_string(),\n'
        '        "md-wake:release" => {\n'
        '            crate::md_wake::release_foreground();\n'
        '            return String::new();\n'
        '        }\n'
        '        "md-wake:interfaces" => return crate::md_wake::interfaces(),\n'
        '        _ => {}\n'
        '    }\n'
        f"    #[cfg({desktop})]\n"
        '    if let Some(id) = key.strip_prefix("md-wake:has-mac:") {\n'
        '        return crate::md_wake::has_lan_mac(id).to_string();\n    }\n'
        f"    #[cfg({desktop})]\n"
        '    if let Some(id) = key.strip_prefix("md-wake:local:") {\n'
        '        return crate::md_wake::send_local(id);\n    }\n'
        f"    #[cfg({desktop})]\n"
        '    if let Some(payload) = key.strip_prefix("md-wake:send:") {\n'
        '        return crate::md_wake::send_agent_round(payload);\n    }\n'
        '    #[cfg(target_os = "macos")]\n'
        '    if let Some(enabled) = key.strip_prefix("md-wake:activity:") {\n'
        '        crate::md_wake::foreground_activity(enabled == "true");\n'
        '        return String::new();\n    }\n'
        '    if key == "is-printer-installed" {',
    )
    overlay.literal(
        "flutter/lib/web/bridge.dart", "unsupported web wake bridge",
        '  Future<String> mainGetCommon({required String key, dynamic hint}) {\n'
        '    throw UnimplementedError("mainGetCommon");',
        '  Future<String> mainGetCommon({required String key, dynamic hint}) {\n'
        "    if (key == 'md-wake:interfaces') return Future.value('[]');\n"
        "    if (key == 'md-wake:acquire') return Future.value('false');\n"
        "    if (key == 'md-wake:release' || key == 'md-wake:background') return Future.value('');\n"
        "    if (key.startsWith('md-wake:has-mac:')) return Future.value('false');\n"
        "    if (key.startsWith('md-wake:send:') || key.startsWith('md-wake:local:')) {\n"
        "      return Future.value('udp_send_failed');\n    }\n"
        "    if (key.startsWith('md-wake:activity:')) return Future.value('');\n"
        '    throw UnimplementedError("mainGetCommon");',
    )
    overlay.literal(
        "flutter/lib/main.dart", "desktop wake model import", "import 'mobile/widgets/deploy_dialog.dart';",
        "import 'mobile/widgets/deploy_dialog.dart';\nimport 'mydesk/wake/wake_model.dart';",
    )
    overlay.literal(
        "flutter/lib/main.dart", "start desktop wake agent and network reporting",
        "  await bind.mainCheckConnectStatus();",
        "  await bind.mainCheckConnectStatus();\n  MdWakeAgent.instance.start();",
    )
    overlay.literal(
        f"{MACOS}/Runner/Info.plist", "wake agent local network purpose",
        "\t<key>NSPrincipalClass</key>",
        "\t<key>NSLocalNetworkUsageDescription</key>\n"
        "\t<string>用于在局域网内唤醒你的其他设备</string>\n\t<key>NSPrincipalClass</key>",
    )


def main():
    if sys.platform == "win32":
        sys.stdout.reconfigure(encoding="utf-8")
        sys.stderr.reconfigure(encoding="utf-8")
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
        patch_servers(overlay, brand)
        patch_icons(overlay)
        patch_ui(overlay, brand)
        patch_windows(overlay, brand)
        patch_linux(overlay, brand)
        patch_updater(overlay)
        patch_wake(overlay)
        overlay.finish(args.dry_run)
    except (PatchError, OSError, UnicodeError, tomllib.TOMLDecodeError) as error:
        print(f"apply.py: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
