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

    def literal(self, path, anchor, old, new, count=1, *, previous=None):
        source = self.read(path).decode("utf-8")
        # Match the longer form first when one form contains the other.
        prior = (previous,) if isinstance(previous, str) else previous or ()
        forms = sorted({old, new, *prior}, key=len, reverse=True)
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

    def block(self, path, anchor, before, content, begin, end):
        """Insert content (from begin through end) before `before`, or refresh
        the previously inserted copy so edits to the source file carry over."""
        source = self.read(path).decode("utf-8")
        pattern = re.compile(re.escape(begin) + r".*?" + re.escape(end) + r"\r?\n", re.S)
        found = pattern.findall(source)
        # Windows checkouts may use CRLF (.gitattributes text=auto).
        insertion = re.compile(r"\r?\n".join(map(re.escape, before.split("\n"))))
        if len(found) > 1 or (not found and len(insertion.findall(source)) != 1):
            raise PatchError(f"{path}: {anchor}: expected one insertion point")
        if found:
            patched = found[0].replace("\r\n", "\n") == content
            source = pattern.sub(lambda _: content, source)
        else:
            patched = False
            source = insertion.sub(lambda m: content + m.group(0), source, count=1)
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
        "artifact_name": brand["app_name"],
        "msi_upgrade_code_seed": brand["app_name"].lower(),
    }
    for key, pattern in (
        ("windows_company", r"[A-Za-z0-9][A-Za-z0-9 .,'()-]*"),
        ("linux_app_id", r"[A-Za-z_][A-Za-z0-9_]*(?:\.[A-Za-z_][A-Za-z0-9_]*)+"),
        ("artifact_name", r"[A-Z][A-Za-z0-9-]*"),
        ("msi_upgrade_code_seed", r"[a-z0-9-]+"),
    ):
        value = brand.setdefault(key, defaults[key])
        if not isinstance(value, str) or not re.fullmatch(pattern, value):
            raise PatchError(f"{path}: invalid {key} (expected {pattern})")
    if len(brand["linux_app_id"] + ".ipc") > 255:
        raise PatchError(f"{path}: linux_app_id is too long for the D-Bus endpoint")
    if "legacy_app_name" in brand:
        legacy = brand["legacy_app_name"]
        if (not isinstance(legacy, str) or not re.fullmatch(rules["app_name"], legacy)
                or legacy.lower() in ("rustdesk", brand["app_name"].lower())):
            raise PatchError(f"{path}: invalid legacy_app_name")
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
    weak_frameworks = "-weak_framework SwiftUI -weak_framework Combine"
    anchor = f"MACOSX_DEPLOYMENT_TARGET = 10.14;\n\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = {bundle};"
    overlay.literal(project, "weak-link native UI frameworks in Debug and Profile", anchor,
                    f'MACOSX_DEPLOYMENT_TARGET = 10.14;\n\t\t\t\tOTHER_LDFLAGS = "$(inherited) {weak_frameworks}";\n'
                    f"\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = {bundle};", 2)
    anchor = f"\t\t\t\t\t/dev/null,\n\t\t\t\t);\n\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = {bundle};"
    overlay.literal(project, "weak-link native UI frameworks in Release", anchor,
                    '\t\t\t\t\t/dev/null,\n\t\t\t\t\t"-weak_framework",\n\t\t\t\t\tSwiftUI,\n'
                    '\t\t\t\t\t"-weak_framework",\n\t\t\t\t\tCombine,\n'
                    f"\t\t\t\t);\n\t\t\t\tPRODUCT_BUNDLE_IDENTIFIER = {bundle};")
    overlay.literal(project, "product reference", "RustDesk.app", f"{name}.app", 4)
    overlay.literal(
        f"{PROJECT}/xcshareddata/xcschemes/Runner.xcscheme", "BuildableName",
        'BuildableName = "RustDesk.app"', f'BuildableName = "{name}.app"', 4,
    )
    info = f"{MACOS}/Runner/Info.plist"
    bundle_name = "\t<key>CFBundleName</key>\n\t<string>$(PRODUCT_NAME)</string>"
    display = brand["display_name"]
    # The bundle keeps its technical name (/Applications/{name}.app is used at runtime), so
    # Info.plist must match the file name; Finder, Dock and System Settings then show the
    # localized name from InfoPlist.strings, which build.py writes after the Flutter build.
    overlay.literal(info, "bundle display names", bundle_name,
                    f"\t<key>CFBundleDisplayName</key>\n\t<string>{name}</string>\n"
                    f"\t<key>CFBundleName</key>\n\t<string>{name}</string>\n"
                    "\t<key>LSHasLocalizedDisplayName</key>\n\t<true/>")
    overlay.literal(info, "CFBundleURLName", f"<string>{PUBLIC_ID}</string>", f"<string>{bundle}</string>")
    schemes = f"<string>{name.lower()}</string>"
    if legacy := brand.get("legacy_app_name"):
        schemes += f"\n\t\t\t\t<string>{legacy.lower()}</string>"
    overlay.literal(info, "CFBundleURLSchemes", "<string>rustdesk</string>", schemes)
    menu = f"{MACOS}/Runner/Base.lproj/MainMenu.xib"
    module = name.replace("-", "_")
    overlay.literal(menu, "customModule", 'customModule="RustDesk"', f'customModule="{module}"', 2)
    for title, count in (("", 3), ("About ", 1), ("Hide ", 1), ("Quit ", 1)):
        overlay.literal(menu, f"{title}APP_NAME title", f'title="{title}APP_NAME"',
                        f'title="{title}{display}"', count)
    for path, count in (("build.py", 13), ("res/osx-dist.sh", 4)):
        overlay.literal(path, "macOS app paths and packaging references", "RustDesk.app", f"{name}.app", count)
    service_copy = ("    system2('cp -rf ../target/release/service "
                    f"./build/macos/Build/Products/Release/{name}.app/Contents/MacOS/')")
    strings = f'"CFBundleDisplayName" = "{display}";\n"CFBundleName" = "{display}";\n'
    overlay.literal("build.py", "localized macOS display name", service_copy, service_copy + (
        "\n    for lproj in ('en', 'zh-Hans', 'zh-Hant'):"
        # Joined so the bundle path does not count as another "<name>.app" reference above.
        f"\n        lproj_dir = os.path.join('./build/macos/Build/Products/Release', '{name}' + '.app',"
        "\n                                 'Contents', 'Resources', lproj + '.lproj')"
        "\n        os.makedirs(lproj_dir, exist_ok=True)"
        "\n        with open(os.path.join(lproj_dir, 'InfoPlist.strings'), 'w', encoding='utf-8') as f:"
        f"\n            f.write({json.dumps(strings, ensure_ascii=False)})"))
    artifact = brand["artifact_name"]
    overlay.literal("build.py", "Flutter DMG volume name", "RustDesk Installer", f"{artifact} Installer")
    overlay.literal("build.py", "local Flutter DMG staging name", "rustdesk.dmg", f"{name.lower()}.dmg", 2)
    overlay.literal("build.py", "local Flutter DMG filename",
                    'f"../rustdesk-{version}.dmg"', f'f"../{name.lower()}-{{version}}.dmg"')
    overlay.literal("build.py", "cargo-bundle DMG staging name", "RustDesk %s.dmg", f"{name} %s.dmg", 2)
    overlay.literal("build.py", "cargo-bundle DMG filename", "rustdesk-%s.dmg", f"{name.lower()}-%s.dmg")
    overlay.literal("build.py", "cargo-bundle DMG signing path", "rustdesk-{1}.dmg", f"{name.lower()}-{{1}}.dmg", 3)
    overlay.literal("res/osx-dist.sh", "DMG filename",
                    "rustdesk-$VERSION.dmg", f"{name.lower()}-$VERSION.dmg", 4)
    overlay.literal("res/osx-dist.sh", "notarization comment",
                    "# notarize the rustdesk-", f"# notarize the {name.lower()}-")


def patch_macos_sysinfo(overlay):
    anchor = '''        format!("{}, {}GHz, ", cpu_name, cpu_freq)
    } else {
        "".to_owned() // android'''
    overlay.literal(
        "src/common.rs", "Keep the macOS CPU model when frequency is unavailable", anchor,
        '''        format!("{}, {}GHz, ", cpu_name, cpu_freq)
    } else if cfg!(target_os = "macos") && !cpu_name.is_empty() {
        format!("{cpu_name}, ")
    } else {
        "".to_owned() // android''',
    )


def patch_macos_quartz_capturer(overlay):
    overlay.literal(
        "libs/scrap/src/quartz/mod.rs",
        "Include pure Quartz capturer helper",
        '''mod capturer;
mod config;
mod display;
pub mod ffi;
mod frame;''',
        '''mod capturer;
mod config;
mod display;
pub mod ffi;
mod frame;
pub(crate) mod helper {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../custom/quartz_capturer.rs"
    ));
}''',
    )
    overlay.literal(
        "libs/scrap/src/quartz/capturer.rs",
        "Guard NULL display stream, release on start error, bound Drop wait, and expose stopped state",
        '''use std::ptr;

use block::{Block, ConcreteBlock};
use hbb_common::libc::c_void;
use std::sync::{Arc, Mutex};

use super::config::Config;
use super::display::Display;
use super::ffi::*;
use super::frame::Frame;

pub struct Capturer {
    stream: CGDisplayStreamRef,
    queue: DispatchQueue,

    width: usize,
    height: usize,
    format: PixelFormat,
    display: Display,
    stopped: Arc<Mutex<bool>>,
}

impl Capturer {
    pub fn new<F: Fn(Frame) + 'static>(
        display: Display,
        width: usize,
        height: usize,
        format: PixelFormat,
        config: Config,
        handler: F,
    ) -> Result<Capturer, CGError> {
        let stopped = Arc::new(Mutex::new(false));
        let cloned_stopped = stopped.clone();
        let handler: FrameAvailableHandler = ConcreteBlock::new(move |status, _, surface, _| {
            use self::CGDisplayStreamFrameStatus::*;
            if status == Stopped {
                let mut lock = cloned_stopped.lock().unwrap();
                *lock = true;
                return;
            }
            if status == FrameComplete {
                handler(unsafe { Frame::new(surface) });
            }
        })
        .copy();

        let queue = unsafe {
            dispatch_queue_create(
                b"quadrupleslap.scrap\\0".as_ptr() as *const i8,
                ptr::null_mut(),
            )
        };

        let stream = unsafe {
            let config = config.build();
            let stream = CGDisplayStreamCreateWithDispatchQueue(
                display.id(),
                width,
                height,
                format,
                config,
                queue,
                &*handler as *const Block<_, _> as *const c_void,
            );
            CFRelease(config);
            stream
        };

        match unsafe { CGDisplayStreamStart(stream) } {
            CGError::Success => Ok(Capturer {
                stream,
                queue,
                width,
                height,
                format,
                display,
                stopped,
            }),
            x => Err(x),
        }
    }

    pub fn width(&self) -> usize {
        self.width
    }
    pub fn height(&self) -> usize {
        self.height
    }
    pub fn format(&self) -> PixelFormat {
        self.format
    }
    pub fn display(&self) -> Display {
        self.display
    }
}

impl Drop for Capturer {
    fn drop(&mut self) {
        unsafe {
            let _ = CGDisplayStreamStop(self.stream);
            loop {
                if *self.stopped.lock().unwrap() {
                    break;
                }
                std::thread::sleep(std::time::Duration::from_millis(30));
            }
            CFRelease(self.stream);
            dispatch_release(self.queue);
        }
    }
}''',
        '''use block::{Block, ConcreteBlock};
use hbb_common::{libc::c_void, log};
use std::{
    ptr,
    sync::{
        atomic::{AtomicBool, Ordering},
        Arc,
    },
};

use super::config::Config;
use super::display::Display;
use super::ffi::*;
use super::frame::Frame;

pub struct Capturer {
    stream: CGDisplayStreamRef,
    queue: DispatchQueue,

    width: usize,
    height: usize,
    format: PixelFormat,
    display: Display,
    stopped: Arc<AtomicBool>,
}

impl Capturer {
    pub fn new<F: Fn(Frame) + 'static>(
        display: Display,
        width: usize,
        height: usize,
        format: PixelFormat,
        config: Config,
        handler: F,
    ) -> Result<Capturer, CGError> {
        let stopped = Arc::new(AtomicBool::new(false));
        let cloned_stopped = stopped.clone();
        let handler: FrameAvailableHandler =
            ConcreteBlock::new(move |status, _, surface: IOSurfaceRef, _| {
            use self::CGDisplayStreamFrameStatus::*;
            if status == Stopped {
                cloned_stopped.store(true, Ordering::Release);
                return;
            }
            if status == FrameComplete && !surface.is_null() {
                handler(unsafe { Frame::new(surface) });
            }
        })
        .copy();

        let queue = unsafe {
            dispatch_queue_create(
                b"quadrupleslap.scrap\\0".as_ptr() as *const i8,
                ptr::null_mut(),
            )
        };
        if queue.is_null() {
            return Err(CGError::Failure);
        }

        let stream = unsafe {
            let config = config.build();
            let stream = CGDisplayStreamCreateWithDispatchQueue(
                display.id(),
                width,
                height,
                format,
                config,
                queue,
                &*handler as *const Block<_, _> as *const c_void,
            );
            CFRelease(config);
            stream
        };
        if stream.is_null() {
            unsafe {
                dispatch_release(queue);
            }
            return Err(CGError::Failure);
        }

        match unsafe { CGDisplayStreamStart(stream) } {
            CGError::Success => Ok(Capturer {
                stream,
                queue,
                width,
                height,
                format,
                display,
                stopped,
            }),
            x => {
                unsafe {
                    CFRelease(stream);
                    dispatch_release(queue);
                }
                Err(x)
            }
        }
    }

    pub fn width(&self) -> usize {
        self.width
    }
    pub fn height(&self) -> usize {
        self.height
    }
    pub fn format(&self) -> PixelFormat {
        self.format
    }
    pub fn display(&self) -> Display {
        self.display
    }
    pub fn is_stopped(&self) -> bool {
        self.stopped.load(Ordering::Acquire)
    }
}

impl Drop for Capturer {
    fn drop(&mut self) {
        unsafe {
            let stop_err = CGDisplayStreamStop(self.stream);
            if !super::helper::wait_until_stopped(
                super::helper::DROP_STOP_TIMEOUT,
                super::helper::DROP_STOP_POLL_INTERVAL,
                || self.is_stopped(),
            ) {
                log::warn!(
                    "Timed out waiting for CGDisplayStream Stopped callback on display {} (CGDisplayStreamStop: {:?}, CGError {}); releasing anyway",
                    self.display.id(),
                    stop_err,
                    stop_err as i32
                );
            }
            CFRelease(self.stream);
            dispatch_release(self.queue);
        }
    }
}''',
    )
    common_quartz = "libs/scrap/src/common/quartz.rs"
    overlay.literal(
        common_quartz,
        "Preserve CGError code when creating Quartz capturer",
        '''        .map_err(|_| io::Error::from(io::ErrorKind::Other))?;''',
        '''        .map_err(|err| {
            quartz::helper::cg_error_to_io_error("CGDisplayStream", &format!("{:?}", err), err as i32)
        })?;''',
    )
    overlay.literal(
        common_quartz,
        "Fail frame() when the Quartz stream has stopped",
        '''    fn frame<'a>(&'a mut self, _timeout_ms: std::time::Duration) -> io::Result<Frame<'a>> {
        match self.frame.try_lock() {''',
        '''    fn frame<'a>(&'a mut self, _timeout_ms: std::time::Duration) -> io::Result<Frame<'a>> {
        if let Some(err) =
            quartz::helper::stopped_stream_error(self.inner.is_stopped(), self.inner.display().id())
        {
            return Err(err);
        }

        match self.frame.try_lock() {''',
    )
    overlay.literal(
        common_quartz,
        "Preserve CGError code when listing online Quartz displays",
        '''    pub fn all() -> io::Result<Vec<Display>> {
        Ok(quartz::Display::online()
            .map_err(|_| io::Error::from(io::ErrorKind::Other))?
            .into_iter()
            .map(Display)
            .collect())
    }''',
        '''    pub fn all() -> io::Result<Vec<Display>> {
        Ok(quartz::Display::online()
            .map_err(|err| {
                quartz::helper::cg_error_to_io_error(
                    "CGGetOnlineDisplayList",
                    &format!("{:?}", err),
                    err as i32,
                )
            })?
            .into_iter()
            .map(Display)
            .collect())
    }''',
    )
    overlay.literal(
        "src/lib.rs",
        "Expose Quartz capturer helper unit tests to root lib test suite",
        "mod kcp_stream;",
        '''mod kcp_stream;

#[cfg(test)]
mod md_quartz_capturer {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/quartz_capturer.rs"));
}''',
    )


def patch_macos_services(overlay, brand):
    name, org, bundle = (brand[key] for key in ("app_name", "org", "bundle_id_macos"))
    scheme = name.lower()
    overlay.literal(
        CONFIG, "resolve current and legacy profiles through ProjectDirs",
        '''            #[cfg(not(target_os = "macos"))]
            let org = "".to_owned();
            #[cfg(target_os = "macos")]
            let org = ORG.read().unwrap().clone();
            // /var/root for root
            if let Some(project) =
                directories_next::ProjectDirs::from("", &org, &APP_NAME.read().unwrap())
            {
                let mut path = patch(project.config_dir().to_path_buf());
                path.push(p);
                return path;
            }
            "".into()
        }
    }''',
        '''            Self::desktop_config_dir(&APP_NAME.read().unwrap())
                .map(|dir| dir.join(p))
                .unwrap_or_default()
        }
    }

    #[cfg(not(any(target_os = "android", target_os = "ios")))]
    pub fn desktop_config_dir(app_name: &str) -> Option<PathBuf> {
        #[cfg(not(target_os = "macos"))]
        let org = "";
        #[cfg(target_os = "macos")]
        let org = &*ORG.read().unwrap();
        #[cfg(target_os = "macos")]
        let app_name = &app_name.to_lowercase();
        directories_next::ProjectDirs::from("", org, app_name)
            .map(|project| patch(project.config_dir().to_path_buf()))
    }''',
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
    prefs = '  set prefs_dir to "/Users/" & user & "/Library/Preferences/'
    overlay.literal(install, "user Preferences directory",
                    f'{prefs}{PUBLIC_ORG}.RustDesk/"', f'{prefs}{org}.{scheme}/"')
    for suffix in (".toml", "2.toml"):
        overlay.literal(install, f"preferences filename {suffix}", f'"RustDesk{suffix}"', f'"{name}{suffix}"')
    if legacy := brand.get("legacy_app_name"):
        patch_macos_legacy_install(overlay, install, brand, legacy)
    else:
        overlay.literal(install, "root Preferences directory",
                        f"/var/root/Library/Preferences/{PUBLIC_ORG}.RustDesk/",
                        f"/var/root/Library/Preferences/{org}.{scheme}/", 2)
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
    display = brand["display_name"]
    overlay.literal("src/whiteboard/macos.rs", "whiteboard window title",
                    '.with_title("RustDesk whiteboard")',
                    f'.with_title({json.dumps(f"{display} whiteboard", ensure_ascii=False)})')


def patch_macos_legacy_install(overlay, install, brand, legacy):
    name, org, bundle = (brand[key] for key in ("app_name", "org", "bundle_id_macos"))
    new_root = f"/var/root/Library/Preferences/{org}.{name.lower()}"
    old_root = f"/var/root/Library/Preferences/{org}.{legacy.lower()}"
    daemon = f"{org}.{legacy}_service"
    agent = f"{org}.{legacy}_server"
    daemon_plist = f"/Library/LaunchDaemons/{daemon}.plist"
    agent_plist = f"/Library/LaunchAgents/{agent}.plist"
    old_app = f"/Applications/{legacy}.app"
    cleanup = [
        f"test -x /Applications/{name}.app/Contents/MacOS/service || exit 1",
        f"/bin/launchctl bootout system/{daemon} 2>/dev/null || true",
        f'[ -n "$uid" ] && {{ /bin/launchctl bootout "gui/$uid" {agent_plist} 2>/dev/null || '
        f'/bin/launchctl bootout "user/$uid" {agent_plist} 2>/dev/null; }} || '
        f"/bin/launchctl unload -w {agent_plist} 2>/dev/null || true",
        f"/bin/rm -f {daemon_plist} {agent_plist} || exit 1",
        f"if [ -d {old_app} ] && [ ! -L {old_app} ] && "
        f'[ "$(/usr/libexec/PlistBuddy -c \'Print :CFBundleIdentifier\' '
        f'{old_app}/Contents/Info.plist 2>/dev/null)" = "{bundle}" ]; then '
        f"/bin/rm -rf {old_app} || exit 1; fi",
    ]
    upstream_root = f"/var/root/Library/Preferences/{PUBLIC_ORG}.RustDesk"
    sh3 = f'  set sh3 to "cp -rf " & prefs_toml & " {upstream_root}/;"'
    sh4 = f'  set sh4 to "cp -rf " & prefs2_toml & " {upstream_root}/;"'
    # The launchd service migrates an existing root profile itself. Seed a fresh root
    # profile from the GUI only when neither installation has a root identity.
    seed = (f'  set sh3 to "if [ ! -e {new_root}/{name}.toml ] && '
            f'[ ! -e {old_root}/{legacy}.toml ] && [ -f " & prefs_toml & " ]; then '
            f'umask 077; /bin/mkdir -p {new_root} || exit 1; '
            f'if [ -f " & prefs2_toml & " ]; then /bin/cp " & prefs2_toml & " '
            f'{new_root}/ || exit 1; fi; '
            f'/bin/cp " & prefs_toml & " {new_root}/ || exit 1; fi;"')
    overlay.literal(install, "keep the root service identity", sh3 + "\n\n" + sh4, seed)
    old = "  set sh to sh1 & sh2 & sh3 & sh4 & sh5"
    overlay.literal(install, "retire the matching legacy launchd installation", old,
                    '  set cleanup to "uid=$(/usr/bin/id -u " & quoted form of user & '
                    '" 2>/dev/null) || uid=; " & '
                    + json.dumps("; ".join(cleanup) + ";") + "\n"
                    + "  set sh to cleanup & sh1 & sh2 & sh3 & sh5")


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
    # The Windows title bar shows UU's Windows-style logo (no rounded body).
    overlay.asset("flutter/assets/icon-windows.png",
                  (base / "png/win-icon-256.png").read_bytes())
    overlay.asset("flutter/assets/icon.svg", (base / "icon.svg").read_bytes(),
                  "4d6ecc2b45571382576049095435f41576c02e895b8766ef3f300623c35b3488")
    overlay.asset("res/mac-tray-dark-x2.png", sources["mac-tray-dark-x2.png"],
                  "9cdb04fa68095414b536eb819314a1e018050a7f5ebd9e03771951946c525652")
    overlay.asset("res/mac-tray-light-x2.png", sources["mac-tray-light-x2.png"],
                  "19538515700f63b5a5d5c75d7c1f0dc25253cea37f71f8671be80d25f0839f76")
    icns = (base / "AppIcon.icns").read_bytes()
    if icns[:4] != b"icns":
        raise PatchError("custom/icons/AppIcon.icns: not an ICNS file")
    overlay.asset(f"{MACOS}/Runner/AppIcon.icns", icns,
                  "41800c48c9c4274477df43caff519219fc156414af7f13790ac347dfdf2a790f")


def resize_brand_pngs(sizes):
    # Hand-exported sizes from the brand package win over resampling.
    exported = {size: ROOT / f"custom/icons/png/icon-{size}.png" for size in sizes}
    if all(path.is_file() for path in exported.values()):
        return {size: path.read_bytes() for size, path in exported.items()}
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


def patch_legacy_config(overlay, brand, legacy):
    name = brand["app_name"]
    desktop = 'any(target_os = "windows", target_os = "macos", target_os = "linux")'
    module = f'''#[cfg({desktop})]
pub mod config_migration {{
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/config_migration.rs"));

    pub fn migrate_current_profile() -> io::Result<()> {{
        use hbb_common::config::Config;

        let (Some(old), Some(new)) = (
            Config::desktop_config_dir("{legacy}"),
            Config::desktop_config_dir("{name}"),
        ) else {{
            return Ok(());
        }};
        // The process logger is initialized once with the process's own name later on, so
        // migration notes go to a file beside the profile instead of claiming the logger.
        let note = |line: String| {{
            use std::io::Write;
            eprintln!("{{line}}");
            let _ = std::fs::create_dir_all(&new);
            if let Ok(mut file) = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(new.join("config-migration.log"))
            {{
                let _ = writeln!(file, "{{line}}");
            }}
        }};
        let result = migrate(&old, &new, "{legacy}", "{name}", |warning| note(warning));
        if let Err(err) = &result {{
            note(format!(
                "Could not migrate the {legacy} identity from {{}} to {{}}: {{err}}",
                old.display(),
                new.display()
            ));
        }}
        result
    }}

    pub(crate) fn migrate_for_startup() -> io::Result<()> {{
        let mut args = std::env::args_os().skip(1);
        match args.next() {{
            Some(command) if args.len() == 0
                && (command == "--version" || command == "--build-date") => return Ok(()),
            Some(command) if command == "--remove" && args.len() == 1 => {{
                if args.next().is_some_and(|path| !path.as_encoded_bytes().starts_with(b"-")) {{
                    return Ok(());
                }}
            }}
            _ => (),
        }}
        migrate_current_profile()
    }}
}}
'''
    overlay.literal("src/lib.rs", "legacy profile migration module",
                    "mod custom_server;", module + "\nmod custom_server;")
    main = "    if !crate::common::global_init() {"
    overlay.literal("src/core_main.rs", "migrate before desktop startup", main, f'''    #[cfg({desktop})]
    if let Err(err) = crate::config_migration::migrate_for_startup() {{
        return Some(CoreMainAction::ExitFailure(
            hbb_common::anyhow::anyhow!("Could not migrate the {legacy} identity: {{err}}"),
        ));
    }}
''' + main)
    service = '    hbb_common::init_log(false, "service");'
    overlay.literal("src/service.rs", "migrate the launchd service profile", service, '''    if librustdesk::config_migration::migrate_current_profile().is_err() {
        std::process::exit(1);
    }
''' + service)


def patch_legacy_uris(overlay, brand, legacy):
    slug = brand["app_name"].lower()
    old_prefix = legacy.lower() + "://"
    overlay.literal("src/common.rs", "recognize both desktop URI schemes",
                    '''#[inline]
pub fn is_empty_uni_link(arg: &str) -> bool {
    let prefix = crate::get_uri_prefix();
    if !arg.starts_with(&prefix) {
        return false;
    }
    arg[prefix.len()..].chars().all(|c| c == '/')
}''', f'''pub(crate) fn strip_app_uri_prefix(arg: &str) -> Option<&str> {{
    let prefix = crate::get_uri_prefix();
    arg.strip_prefix(prefix.as_str()).or_else(|| {{
        if prefix == "{slug}://" {{
            arg.strip_prefix("{old_prefix}")
        }} else {{
            None
        }}
    }})
}}

#[inline]
pub fn is_empty_uni_link(arg: &str) -> bool {{
    strip_app_uri_prefix(arg).is_some_and(|rest| rest.chars().all(|c| c == '/'))
}}''')
    overlay.literal("src/core_main.rs", "forward either URI scheme over D-Bus",
                    "args[0].starts_with(&crate::get_uri_prefix())",
                    "crate::common::strip_app_uri_prefix(&args[0]).is_some()")
    dart = "bool handleUriLink("
    overlay.literal("flutter/lib/common.dart", "recognize both desktop URI schemes",
                    "// uri link handler\n" + dart, f'''bool isAppUriLink(String url) {{
  final prefix = bind.mainUriPrefixSync();
  return url.startsWith(prefix) ||
      (isDesktop && prefix == '{slug}://' && url.startsWith('{old_prefix}'));
}}

// uri link handler
''' + dart)
    overlay.literal("flutter/lib/common.dart", "parse legacy URI command-line arguments",
                    "args[0].startsWith(bind.mainUriPrefixSync())", "isAppUriLink(args[0])")
    overlay.literal("flutter/lib/models/model.dart", "parse legacy URIs from running-instance IPC",
                    "if (url.startsWith(bind.mainUriPrefixSync()) &&\n        handleUriLink(uriString: url))",
                    "if (isAppUriLink(url) && handleUriLink(uriString: url))")


def patch_windows(overlay, brand):
    name = brand["app_name"]
    slug = name.lower()
    company = brand["windows_company"]
    artifact = brand["artifact_name"]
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
        ("FileDescription", "RustDesk Remote Desktop", f"{artifact} Remote Desktop"),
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
    branded_import = "import '../consts.dart';\nimport 'mydesk/brand.dart';"
    overlay.literal(common, "display name import", "import '../consts.dart';",
                    branded_import + "\nimport 'mydesk/i18n/i18n.dart';",
                    previous=branded_import)
    overlay.literal(common, "Windows Flutter window title", "  final name = bind.mainGetAppNameSync();\n  switch (overrideType ?? kWindowType) {",
                    "  final name = isWindows ? kMdDisplayName : bind.mainGetAppNameSync();\n"
                    "  switch (overrideType ?? kWindowType) {")
    for old, source in (
        ("File Transfer", "文件传输"),
        ("View Camera", "查看摄像头"),
        ("Port Forward", "端口转发"),
        ("Remote Desktop", "远程桌面"),
    ):
        overlay.literal(common, f"localize {old} window title",
                        f'      return "{old} - $name";',
                        f"""      return "${{tr('{source}')}} - "\n"""
                        '          "${MdI18n.current == MdLang.zhCN ? name : mdAppName}";')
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

    # UU Remote's Windows icons: the logo alone on transparency (make_icons.sh).
    images = {size: (ROOT / f"custom/icons/png/win-icon-{size}.png").read_bytes()
              for size in (16, 24, 32, 48)}
    icon = (ROOT / "custom/icons/app_icon.ico").read_bytes()
    if icon[:4] != b"\x00\x00\x01\x00":
        raise PatchError("custom/icons/app_icon.ico: not an ICO file")
    overlay.asset(f"{runner}/resources/app_icon.ico", icon,
                  "5a803ca35bd0ac91235706a34c9b27aef6a8d6abd00d351ad51da104a021db5e")
    overlay.asset("res/icon.ico", icon,
                  "b8df0a6083a43f5602f7bfca1119fdc39ec5a83c3e89198831fe3416d678eb5b")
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
                    f'<Package Name="{display}" Codepage="65001"')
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
    # The extension strings file has no code page of its own; give it the same one so
    # the culture's localizations agree and the database is built as UTF-8.
    overlay.literal("res/msi/Package/Language/WixExt_en-us.wxl", "MSI extension strings codepage",
                    '<WixLocalization Culture="en-us"\n',
                    '<WixLocalization Culture="en-us" Codepage="65001"\n')
    # The summary stream carries the package title (the Chinese display name) and
    # must use an ANSI code page (WiX rejects 65001); 936 (GBK) covers it.
    overlay.literal(language, "MSI summary codepage for the Chinese title",
                    '<String Id="SummaryCodepage" Value="1252" />',
                    '<String Id="SummaryCodepage" Value="936" />')
    if legacy := brand.get("legacy_app_name"):
        patch_windows_legacy_install(overlay, slug, legacy)
    # Keep SC_Client_Tray matching `{app_name} Tray` so windows.rs and RustDesk.wxs
    # TryDeleteStartupShortcut remove the startup shortcut cleanly without leftovers.
    for key, old, new in (
        ("SC_Client", "RustDesk", display),
        ("SC_Uninstall", "Uninstall RustDesk", f"Uninstall {display}"),
        ("SC_Client_Tray", "RustDesk Tray", f"{name} Tray"),
    ):
        overlay.literal(language, key, f'<String Id="{key}" Value="{old}" />',
                        f'<String Id="{key}" Value="{new}" />')
    msi = "res/msi/preprocess.py"
    seed = brand["msi_upgrade_code_seed"]
    overlay.literal(msi, "default product name",
                    '--app-name", type=str, default="RustDesk"',
                    f'--app-name", type=str, default="{name}"')
    overlay.literal(
        msi, "product-specific UUIDv5 UpgradeCode",
        'upgrade_code = uuid.uuid5(uuid.NAMESPACE_OID, app_name + ".exe")',
        f'upgrade_code = uuid.uuid5(uuid.NAMESPACE_URL, "urn:mydesk:msi:{seed}")',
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
        ("FileDescription", "RustDesk Remote Desktop", f"{artifact} Remote Desktop"),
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


def patch_windows_legacy_install(overlay, slug, legacy):
    legacy_slug = legacy.lower()
    package = "res/msi/Package/Package.wxs"
    regs = "res/msi/Package/Components/Regs.wxs"
    existing = '\t\t\t<Component Id="Product.Registry.InstallState"'
    overlay.literal(regs, "register the legacy URI protocol", existing, f'''\t\t\t<Component Id="Product.Registry.LegacyURLProtocol" Guid="*">
\t\t\t\t<RegistryKey Root="HKCR" Key="{legacy_slug}">
\t\t\t\t\t<RegistryValue Type="string" Name="URL Protocol" Value="" KeyPath="yes" />
\t\t\t\t</RegistryKey>
\t\t\t\t<RegistryKey Root="HKCR" Key="{legacy_slug}\\shell\\open\\command">
\t\t\t\t\t<RegistryValue Type="string" Value='"[INSTALLFOLDER_INNER]$(var.Product).exe" "%1"' />
\t\t\t\t</RegistryKey>
\t\t\t</Component>

''' + existing)
    existing = '\t\t\t<ComponentRef Id="Product.Registry.Command" />'
    overlay.literal(package, "install the legacy URI protocol", existing,
                    existing + '\n\t\t\t<ComponentRef Id="Product.Registry.LegacyURLProtocol" />')

    actions = "res/msi/Package/Fragments/CustomActions.wxs"
    components = "res/msi/Package/Components/RustDesk.wxs"
    startup = '\t\t<StandardDirectory Id="StartupFolder">'
    overlay.literal(components, "remove the legacy shortcut during MSI file removal", startup,
                    startup + f'''
			<Component Id="App.StartupFolder.LegacyCleanup" Guid="*">
				<RemoveFile Id="RemoveLegacyStartupShortcut" Name="{legacy} Tray.lnk" On="install" />
				<RegistryValue Root="HKCU" Key="Software\\$(var.Product)" Name="App.StartupFolder.LegacyCleanup" Type="integer" Value="1" KeyPath="yes" />
			</Component>''')
    startup_ref = '\t\t\t<ComponentRef Id="App.StartupFolder.ShortcutTray" />'
    overlay.literal(components, "include legacy startup cleanup in the main feature", startup_ref,
                    startup_ref + '\n\t\t\t<ComponentRef Id="App.StartupFolder.LegacyCleanup" />')

    declarations, params, sequence = [], [], []
    for action, entry, value, before in (
        ("StopDeleteLegacyService", "TryStopDeleteService", legacy, "RemoveLegacyFirewallRules.SetParam"),
        ("RemoveLegacyFirewallRules", "AddFirewallRules", f"0{legacy}.exe", "InstallFiles"),
    ):
        declarations.append(f'\t\t<CustomAction Id="{action}" DllEntry="{entry}" Impersonate="no" '
                            'Execute="deferred" Return="ignore" BinaryRef="Custom_Actions_Dll"/>')
        params.append(f'\t\t<CustomAction Id="{action}.SetParam" Property="{action}" Value="{value}" />')
        sequence.extend((
            f'\t\t\t<Custom Action="{action}.SetParam" Before="{action}" Condition="NOT Installed" />',
            f'\t\t\t<Custom Action="{action}" Before="{before}" Condition="NOT Installed" />',
        ))
    for path, anchor, prefix, lines in (
        (actions, "legacy cleanup action definitions", '\t\t<CustomAction Id="AddRegSoftwareSASGeneration"', declarations),
        (components, "legacy cleanup action arguments", '\t\t<CustomAction Id="SetPropertyIsServiceRunning.SetParam.AppName"', params),
        (components, "retire the legacy service and firewall rules", '\t\t\t<!-- Do not call CreateStartService if is uninstalling. -->', sequence),
    ):
        overlay.literal(path, anchor, prefix, "\n".join(lines) + "\n" + prefix)

    setting = '\t\t<CustomAction Id="SetPropertyServiceStop.SetParam.ConfigFile"'
    overlay.literal(components, "locate the legacy service preference", setting,
                    f'\t\t<CustomAction Id="SetLegacyServiceConfig" Property="LegacyConfigFile" '
                    f'Value="[AppDataFolder]{legacy}\\config\\{legacy}2.toml" />\n' + setting)
    setting = '\t\t\t<Custom Action="SetPropertyServiceStop.SetParam.ConfigFile"'
    overlay.literal(components, "set the legacy service preference path before reading", setting,
                    '\t\t\t<Custom Action="SetLegacyServiceConfig" '
                    'Before="SetPropertyServiceStop" Condition="NOT Installed" />\n' + setting)
    read = "    configValue = ReadConfig(szConfigFile, szConfigKey);"
    overlay.literal("res/msi/CustomActions/CustomActions.cpp",
                    "read the legacy service preference before the first app launch", read, read + '''
    if (configValue.empty() && GetFileAttributesW(szConfigFile) == INVALID_FILE_ATTRIBUTES) {
        const DWORD error = GetLastError();
        if (error == ERROR_FILE_NOT_FOUND || error == ERROR_PATH_NOT_FOUND) {
            const auto has_identity = [](const wchar_t* options_file) {
                std::wstring identity(options_file);
                const auto suffix = identity.rfind(L"2.toml");
                if (suffix == std::wstring::npos || suffix + 6 != identity.size()) {
                    return false;
                }
                identity.erase(suffix, 1);
                return GetFileAttributesW(identity.c_str()) != INVALID_FILE_ATTRIBUTES;
            };
            DWORD length = _countof(szConfigFile);
            if (!has_identity(szConfigFile)
                    && MsiGetPropertyW(hInstall, L"LegacyConfigFile", szConfigFile, &length) == ERROR_SUCCESS
                    && has_identity(szConfigFile)) {
                configValue = ReadConfig(szConfigFile, szConfigKey);
            }
        }
    }''')

    windows = "src/platform/windows.rs"
    register = r'    reg add HKEY_CLASSES_ROOT\\{ext}\\shell\\open\\command /f /ve /t REG_SZ /d \"\\\"{nested_exe}\\\" \\\"%%1\\\"\"'
    protocol = r'    reg add HKEY_CLASSES_ROOT\\{ext} /f /v \"URL Protocol\" /t REG_SZ /d \"\"'
    legacy_condition = f'\n    if \\"{{ext}}\\"==\\"{slug}\\" '
    overlay.literal(windows, "register the legacy URI protocol for EXE installs", register,
                    register + legacy_condition + protocol.strip().replace("{ext}", legacy_slug)
                    + legacy_condition + register.strip().replace("{ext}", legacy_slug))
    unregister = r"    reg delete HKEY_CLASSES_ROOT\\{ext} /f"
    overlay.literal(windows, "unregister the EXE install's legacy URI protocol", unregister,
                    unregister + legacy_condition + rf"reg delete HKEY_CLASSES_ROOT\\{legacy_slug} /f")


def patch_windows_recovery(overlay):
    overlay.literal(
        "src/server/display_service.rs",
        "Use live headless recovery only in the subscribed display poll",
        '''    check_update_displays(&try_get_displays().ok()?);
    get_displays_msg()
}''',
        '''    #[cfg(target_os = "macos")]
    check_update_displays(&crate::platform::macos::virtual_display::displays_on_poll().ok().flatten()?);
    #[cfg(not(any(windows, target_os = "macos")))]
    check_update_displays(&try_get_displays().ok()?);
    #[cfg(windows)]
    {
        let displays = try_get_displays_on_poll().ok().flatten()?;
        check_update_displays(&displays);
    }
    get_displays_msg()
}''',
        previous='''    #[cfg(target_os = "macos")]
    check_update_displays(&crate::platform::macos::virtual_display::displays_on_poll().ok()?);
    #[cfg(not(any(windows, target_os = "macos")))]
    check_update_displays(&try_get_displays().ok()?);
    #[cfg(windows)]
    {
        let displays = try_get_displays_on_poll().ok().flatten()?;
        check_update_displays(&displays);
    }
    get_displays_msg()
}''',
    )
    previous_headless_poll = '''#[cfg(windows)]
fn try_get_displays_on_poll() -> ResultType<Option<Vec<Display>>> {
    let displays = try_get_displays()?;
    if !virtual_display_manager::is_amyuni_idd()
        || !no_displays(&displays)
        || !crate::platform::is_installed()
        || !virtual_display_manager::is_virtual_display_supported()
    {
        return Ok(Some(displays));
    }
    if TEMP_IGNORE_DISPLAYS_CHANGED.load(Ordering::Relaxed)
        || crate::privacy_mode::is_in_privacy_mode()
    {
        return Ok(None);
    }

    let displays = try_get_displays_add_amyuni_headless()?;
    // An empty snapshot would replace the controller's layout while the driver is coming up.
    Ok((!no_displays(&displays)).then_some(displays))
}

// We can't get full control of the virtual display if we use amyuni idd.'''

    overlay.literal(
        "src/server/display_service.rs",
        "Retry the Amyuni headless fallback on the display worker",
        '''// We can't get full control of the virtual display if we use amyuni idd.''',
        '''#[cfg(any(windows, test))]
mod headless_backoff {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/custom/headless_backoff.rs"
    ));
}

#[cfg(windows)]
fn try_get_displays_on_poll() -> ResultType<Option<Vec<Display>>> {
    use std::time::Instant;

    static BACKOFF: Mutex<headless_backoff::HeadlessBackoff> =
        Mutex::new(headless_backoff::HeadlessBackoff::new());

    let displays = try_get_displays()?;
    if !virtual_display_manager::is_amyuni_idd() {
        return Ok(Some(displays));
    }
    let mut backoff = BACKOFF.lock().unwrap();
    if !no_displays(&displays) {
        backoff.reset();
        return Ok(Some(displays));
    }
    if !crate::platform::is_installed() || !virtual_display_manager::is_virtual_display_supported()
    {
        return Ok(Some(displays));
    }
    if TEMP_IGNORE_DISPLAYS_CHANGED.load(Ordering::Relaxed)
        || crate::privacy_mode::is_in_privacy_mode()
        || !backoff.is_ready(Instant::now())
    {
        return Ok(None);
    }

    let displays = Display::all()?;
    if !no_displays(&displays) {
        backoff.reset();
        return Ok(Some(displays));
    }
    log::trace!("no displays, create virtual display");
    if let Err(e) = virtual_display_manager::plug_in_headless() {
        backoff.failed(Instant::now());
        hbb_common::throttled_log!(
            Duration::from_secs(60),
            error,
            "plug in headless failed {}",
            e
        );
        return Ok(None);
    }

    backoff.reset();
    let displays = Display::all()?;
    // An empty snapshot would replace the controller's layout while the driver is coming up.
    Ok((!no_displays(&displays)).then_some(displays))
}

// We can't get full control of the virtual display if we use amyuni idd.''',
        previous=previous_headless_poll,
    )
    overlay.literal(
        "src/server/display_service.rs",
        "Throttle the headless driver's repeated diagnostics",
        '''        log::debug!("no displays, create virtual display");
        if let Err(e) = virtual_display_manager::plug_in_headless() {
            log::error!("plug in headless failed {}", e);
        } else {''',
        '''        log::trace!("no displays, create virtual display");
        if let Err(e) = virtual_display_manager::plug_in_headless() {
            hbb_common::throttled_log!(
                Duration::from_secs(60),
                error,
                "plug in headless failed {}",
                e
            );
        } else {''',
    )
    overlay.literal(
        "src/virtual_display_manager.rs",
        "Report repeated headless install failures through the caller's throttle",
        '''        if let Err(e) = check_install_driver(&mut is_async) {
            log::error!("Failed to install driver: {}", e);
            bail!("Failed to install driver.");
        }

        plug_in_monitor_(true, is_async, Some(Duration::from_millis(3_000)))''',
        '''        if let Err(e) = check_install_driver(&mut is_async) {
            bail!("Failed to install driver: {e}");
        }

        plug_in_monitor_(true, is_async, Some(Duration::from_millis(3_000)))''',
    )
    overlay.literal(
        "src/privacy_mode/win_topmost_window.rs",
        "Restore the local screen even if removing the input hook fails",
        '''        self.check_off_conn_id(conn_id)?;
        super::win_input::unhook()?;
        let hwnds = find_privacy_hwnds()?;''',
        '''        self.check_off_conn_id(conn_id)?;
        allow_err!(super::win_input::unhook());
        let hwnds = find_privacy_hwnds()?;''',
    )
    overlay.literal(
        "src/privacy_mode/win_topmost_window.rs",
        "Reset the overlay broker if its windows disappeared before cleanup",
        '''        let hide_result = set_privacy_windows_visible(&hwnds, false);
        if hide_result.is_err() {''',
        '''        let hide_result = set_privacy_windows_visible(&hwnds, false);
        let missing_windows = self.conn_id != INVALID_PRIVACY_MODE_CONN_ID && hwnds.is_empty();
        if hide_result.is_err() || missing_windows {''',
    )
    overlay.literal(
        "src/privacy_mode/win_virtual_display.rs",
        "Restore the local screen even if removing the input hook fails",
        '''        self.check_off_conn_id(conn_id)?;
        super::win_input::unhook()?;
        let _tmp_ignore_changed_holder = crate::display_service::temp_ignore_displays_changed();''',
        '''        self.check_off_conn_id(conn_id)?;
        allow_err!(super::win_input::unhook());
        let _tmp_ignore_changed_holder = crate::display_service::temp_ignore_displays_changed();''',
    )
    overlay.literal(
        "src/privacy_mode/win_input.rs",
        "Create the hook thread message queue before publishing its ID",
        '''        unsafe {
            match do_hook(tx.clone()) {''',
        '''        unsafe {
            // PostThreadMessage requires a queue, which must exist before do_hook signals.
            PeekMessageA(
                std::mem::MaybeUninit::<MSG>::uninit().as_mut_ptr(),
                NULL as _,
                WM_USER,
                WM_USER,
                PM_NOREMOVE,
            );
            match do_hook(tx.clone()) {''',
    )
    overlay.literal(
        "src/privacy_mode/win_input.rs",
        "Keep an exiting hook thread from clearing its replacement",
        '''            *CUR_HOOK_THREAD_ID.lock().unwrap() = 0;
        }
    });''',
        '''            let mut cur_hook_thread_id = CUR_HOOK_THREAD_ID.lock().unwrap();
            if *cur_hook_thread_id == GetCurrentThreadId() {
                *cur_hook_thread_id = 0;
            }
        }
    });''',
    )
    overlay.literal(
        "src/privacy_mode/win_input.rs",
        "Release the hook registration once its exit is queued",
        '''        let cur_hook_thread_id = CUR_HOOK_THREAD_ID.lock().unwrap();
        if *cur_hook_thread_id != 0 {
            if FALSE == PostThreadMessageA(*cur_hook_thread_id, WM_USER_EXIT_HOOK, 0, 0) {
                bail!(
                    "Failed to post message to exit hook, error {}",
                    Error::last_os_error()
                );
            }
        }''',
        '''        let mut cur_hook_thread_id = CUR_HOOK_THREAD_ID.lock().unwrap();
        if *cur_hook_thread_id != 0 {
            if FALSE == PostThreadMessageA(*cur_hook_thread_id, WM_USER_EXIT_HOOK, 0, 0) {
                bail!(
                    "Failed to post message to exit hook, error {}",
                    Error::last_os_error()
                );
            }
            *cur_hook_thread_id = 0;
        }''',
    )
    overlay.literal(
        "src/platform/mod.rs",
        "Include the session handoff decision and its platform-independent tests",
        '''#[cfg(windows)]
pub mod windows;''',
        '''#[cfg(windows)]
pub mod windows;

#[cfg(any(windows, test))]
mod windows_session_recovery {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/custom/windows_session_recovery.rs"
    ));
}''',
    )
    port_forward_query = "async { ipc::get_port_forward_session_count(1000).await.unwrap_or(0) },"
    cached_port_forward_query = "port_forward_probe.has_active(session_id),"
    overlay.literal(
        "src/platform/windows.rs",
        "Share a port forward probe across both automatic handoff checks",
        '''    let mut stored_usid = None;
    loop {''',
        '''    let mut stored_usid = None;
    let mut port_forward_probe = super::windows_session_recovery::PortForwardProbe::default();
    loop {''',
    )
    previous_automatic_handoff = '''            // https://github.com/rustdesk/rustdesk/discussions/10039
            if let Some(next) = super::windows_session_recovery::automatic_server_target(
                session_id,
                current_active_session,
                false,
                async { ipc::get_port_forward_session_count(1000).await.unwrap_or(0) },
            )
            .await
            {
                let new_process = launch_server(next, true).await.unwrap_or(NULL);
                if !h_process.is_null() && unsafe { CloseHandle(h_process) } == FALSE {
                    log::warn!(
                        "Failed to close previous server handle: {}",
                        io::Error::last_os_error()
                    );
                }
                h_process = new_process;
                session_id = next;
            }'''
    overlay.literal(
        "src/platform/windows.rs",
        "Defer the automatic session assignment until port forwards release it",
        '''            if session_id != current_active_session {
                session_id = current_active_session;
                // https://github.com/rustdesk/rustdesk/discussions/10039
                let count = ipc::get_port_forward_session_count(1000).await.unwrap_or(0);
                if count == 0 {
                    h_process = launch_server(session_id, true).await.unwrap_or(NULL);
                }
            }''',
        previous_automatic_handoff.replace(port_forward_query, cached_port_forward_query),
        previous=previous_automatic_handoff,
    )
    previous_idle_handoff = '''                    if tmp == u32::MAX {
                        continue;
                    }
                    let next = super::windows_session_recovery::automatic_server_target(
                        session_id,
                        tmp,
                        stored_usid == Some(session_id),
                        async { ipc::get_port_forward_session_count(1000).await.unwrap_or(0) },
                    )
                    .await;
                    let mut close_sent = false;
                    if let Some(next) = next {
                        log::info!("session changed from {} to {}", session_id, next);
                        session_id = next;
                        send_close_async("").await.ok();
                        close_sent = true;
                    }'''
    overlay.literal(
        "src/platform/windows.rs",
        "Keep the previous session while a tunnel defers the idle handoff",
        '''                    if tmp == 0xFFFFFFFF {
                        continue;
                    }
                    let mut close_sent = false;
                    if tmp != session_id && stored_usid != Some(session_id) {
                        log::info!("session changed from {} to {}", session_id, tmp);
                        session_id = tmp;
                        let count = ipc::get_port_forward_session_count(1000).await.unwrap_or(0);
                        if count == 0 {
                            send_close_async("").await.ok();
                            close_sent = true;
                        }
                    }''',
        previous_idle_handoff.replace(port_forward_query, cached_port_forward_query),
        previous=previous_idle_handoff,
    )
    overlay.literal(
        "src/platform/windows.rs",
        "Retry a replacement worker if its first launch fails",
        '''                        match launch_server(session_id, !close_sent).await {''',
        '''                        h_process = NULL;
                        match launch_server(session_id, !close_sent).await {''',
    )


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
    legacy = brand.get("legacy_app_name")
    schemes = f"x-scheme-handler/{slug};"
    if legacy:
        schemes += f"x-scheme-handler/{legacy.lower()};"
    overlay.literal(link, "scheme handler", "MimeType=x-scheme-handler/rustdesk;", f"MimeType={schemes}")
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
    patch_linux_build(overlay, name, slug, docs, legacy)
    if legacy:
        for script, line in (
            ("preinst", f"\t\t\tservice {slug} stop || true"),
            ("postinst", f"\t\tsystemctl enable {slug}"),
        ):
            indent = line[:len(line) - len(line.lstrip())]
            overlay.literal(f"res/DEBIAN/{script}", "retire the legacy systemd unit", line,
                            f"{indent}systemctl stop {legacy.lower()}.service 2>/dev/null || true\n"
                            f"{indent}systemctl disable {legacy.lower()}.service 2>/dev/null || true\n" + line)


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


def patch_linux_build(overlay, name, slug, docs, legacy):
    path = "build.py"
    legacy_package = ""
    if legacy:
        legacy = legacy.lower()
        legacy_package = f"Conflicts: {legacy}\nReplaces: {legacy}\nProvides: {legacy}\n"
    overlay.literal(path, "deb control file can target the cargo-bundle staging directory",
                    'def generate_control_file(version):\n    control_file_path = "../res/DEBIAN/control"',
                    'def generate_control_file(version, control_file_path="../res/DEBIAN/control"):')
    # The bundle executable, packaging paths, and in-binary DRM probe must agree.
    for anchor, old, new, count in (
        ("deb package name", '"""Package: rustdesk\n', f'"""Package: {slug}\n', 1),
        ("deb maintainer", "Maintainer: rustdesk <info@rustdesk.com>\n", f"Maintainer: {name}\n", 1),
        ("deb homepage", "Homepage: https://rustdesk.com\n", f'Homepage: {docs.replace("%", "%%")}\n', 1),
        ("deb upstream package conflict",
         "Conflicts: rustdesk-unattended-wayland\nReplaces: rustdesk-unattended-wayland\nDescription:",
         legacy_package + "Description:", 1),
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
         f"mv target/release/bundle/deb/*.deb ./{slug}.deb')\n"
         f"                system2('dpkg-deb -R {slug}.deb tmpdeb')\n"
         '                system2("rm -f tmpdeb/usr/share/applications/rustdesk.desktop '
         'tmpdeb/usr/share/icons/hicolor/*/apps/rustdesk.png tmpdeb/DEBIAN/md5sums")', 1),
        ("legacy deb maintainer scripts", "cp -a DEBIAN/* tmpdeb/DEBIAN/",
         "cp -a res/DEBIAN/* tmpdeb/DEBIAN/", 1),
        ("legacy deb package metadata",
         "                os.system('cp -a res/DEBIAN/* tmpdeb/DEBIAN/')\n"
         "                system2('strip tmpdeb/usr/bin/rustdesk')",
         "                os.system('cp -a res/DEBIAN/* tmpdeb/DEBIAN/')\n"
         "                generate_control_file(version, 'tmpdeb/DEBIAN/control')\n"
         "                system2('strip tmpdeb/usr/bin/rustdesk')", 1),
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


def patch_audit_success(overlay):
    """Our API server (rustdesk-api) answers an accepted audit record with
    {"code":0,"message":"success",...}; upstream only treats an empty body as
    stored, so every record was retried and then logged as dropped."""
    anchor = """                            if text.trim().is_empty() {
                                return Ok(text);
                            }
"""
    overlay.literal(
        "src/server/connection.rs", "MyDesk accept the API server's audit success body", anchor,
        """                            if text.trim().is_empty()
                                || serde_json::from_str::<Value>(&text).ok().is_some_and(|v| {
                                    v.get("code").and_then(|c| c.as_i64()) == Some(0)
                                        && v.get("error").is_none()
                                })
                            {
                                return Ok(text);
                            }
""",
    )


def patch_incoming_sessions(overlay):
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
        + "    MyDeskAccountSessionsRequest(String, [u8; 32]),\n"
        + f"    {desktop}\n"
        + "    MyDeskAccountSessionsDisconnect(String, String, Vec<i32>),\n"
        + f"    {desktop}\n"
        + "    #[serde(skip)]\n"
        + "    MyDeskCloseIncoming,\n"
    )
    ipc_by_account = (f"    {desktop}\n"
                      "    #[serde(skip)]\n"
                      "    MyDeskCloseIncomingByAccount,\n")
    overlay.literal("src/ipc.rs", "MyDesk close requested by another account device",
                    "    MyDeskCloseIncoming,\n", "    MyDeskCloseIncoming,\n" + ipc_by_account)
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
        + f"                                    {desktop}\n"
        + """                                    match &data {
                                        Data::MyDeskAccountSessionsRequest(device, token) => {
                                            if postfix.is_empty() && *device == Config::get_id() {
                                                let snapshot = crate::server::mydesk_incoming::account_snapshot(*token);
                                                if let Err(err) = stream.send(&Data::MyDeskIncomingSessions(snapshot)).await {
                                                    log::trace!("Could not send MyDesk account sessions: {err}");
                                                }
                                            }
                                            continue;
                                        }
                                        Data::MyDeskAccountSessionsDisconnect(device, instance, ids) => {
                                            if postfix.is_empty() && *device == Config::get_id() {
                                                crate::server::mydesk_incoming::disconnect_sessions(instance, ids);
                                            }
                                            continue;
                                        }
                                        _ => {}
                                    }
"""
        + anchor,
    )
    anchor = "mod raii {\n"
    overlay.literal(
        "src/server/connection.rs", "MyDesk incoming authorized sessions", anchor,
        desktop + ' // MYDESK_UI\npub mod mydesk_incoming {\n'
        '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/incoming_sessions.rs"));\n'
        '}\n\n' + anchor,
    )
    anchor = "                Some(data) = rx_from_authed.recv() => {\n                    match data {\n"
    old_arm = """                        ipc::Data::MyDeskCloseIncoming => {
                            conn.chat_unanswered = false;
                            conn.file_transferred = false;
                            conn.send_close_reason_no_retry("").await;
                            conn.on_close("connection manager", true).await;
                            break;
                        }
"""
    # Ended from another device of the account: its own reason, so the
    # controller can tell it from the controlled side's 断开连接 (must keep
    # "manually" for check_if_retry in older controllers).
    new_arm = """                        ipc::Data::MyDeskCloseIncoming | ipc::Data::MyDeskCloseIncomingByAccount => {
                            conn.chat_unanswered = false;
                            conn.file_transferred = false;
                            let reason = if matches!(data, ipc::Data::MyDeskCloseIncomingByAccount) {
                                "Disconnected manually from another device of the account"
                            } else {
                                ""
                            };
                            conn.send_close_reason_no_retry(reason).await;
                            conn.on_close("connection manager", true).await;
                            break;
                        }
"""
    head = anchor + f"                        {desktop} // MYDESK_UI\n"
    overlay.literal(
        "src/server/connection.rs", "MyDesk incoming manual close", anchor,
        head + new_arm, previous=head + old_arm,
    )
    connection = "src/server/connection.rs"
    hooks = (
        ("per-connection account proof", "    conn_audit_primary_auth: ConnAuditPrimaryAuth,",
         f"    {desktop}\n    mydesk_same_account_token: Option<[u8; 32]>,"),
        ("initialize the account proof", "            conn_audit_primary_auth: ConnAuditPrimaryAuth::None,",
         f"            {desktop}\n            mydesk_same_account_token: None,"),
        ("authorized session metadata", "    pub printer: bool,",
         f"    {desktop}\n    incoming: mydesk_incoming::Metadata,"),
        ("register session metadata", "            self.lr.clone(),\n        ));",
         f"            {desktop}\n"
         "            mydesk_incoming::Metadata::new(&self.lr.my_platform, &self.lr.my_id, self.mydesk_same_account_token),"),
        ("accept session metadata", "            lr: LoginRequest,\n        ) -> Self {",
         f"            {desktop}\n            incoming: mydesk_incoming::Metadata,"),
        ("store session metadata", "                printer,\n            });",
         f"                {desktop}\n                incoming,"),
        ("initialize test connection metadata", "            printer: false,\n        };",
         f"            {desktop}\n            incoming: mydesk_incoming::Metadata::default(),"),
    )
    for label, anchor, addition in hooks:
        first, _, rest = anchor.partition("\n")
        replacement = first + "\n" + addition
        if rest:
            replacement += "\n" + rest
        overlay.literal(connection, "MyDesk " + label, anchor, replacement)

    anchor = "conn.try_port_forward_loop(&mut rx_from_cm).await"
    overlay.literal(connection, "MyDesk pass disconnect channel to the raw tunnel", anchor,
                    "conn.try_port_forward_loop(&mut rx_from_cm, &mut rx_from_authed).await")
    anchor = "        rx_from_cm: &mut mpsc::UnboundedReceiver<Data>,\n    ) -> ResultType<()> {\n        let mut last_recv_time"
    overlay.literal(connection, "MyDesk raw tunnel disconnect receiver", anchor,
                    anchor.replace("    ) ->", "        _rx_from_authed: &mut mpsc::UnboundedReceiver<Data>,\n    ) ->"))
    anchor = "                    res = forward.next() => {"
    tunnel_close = ("                    Some(_data) = _rx_from_authed.recv(), if cfg!(all(feature = \"flutter\", "
                    "any(target_os = \"linux\", target_os = \"macos\", target_os = \"windows\"))) => {\n"
                    f"                        {desktop}\n"
                    "                        if matches!(_data, Data::MyDeskCloseIncoming) {\n"
                    '                            bail!("Closed manually by the peer");\n'
                    "                        }\n"
                    "                    }\n")
    overlay.literal(connection, "MyDesk close a raw tunnel using the incoming disconnect signal", anchor,
                    tunnel_close.replace("Data::MyDeskCloseIncoming)",
                                         "Data::MyDeskCloseIncoming | Data::MyDeskCloseIncomingByAccount)") + anchor,
                    previous=tunnel_close + anchor)



def patch_login_controller(overlay, login):
    def replace_span(label, start, end, upstream_digest, new):
        # Pin the entire upstream span without copying the removed Dart code here.
        text = overlay.read(login).decode("utf-8").replace("\r\n", "\n")
        _, first, rest = text.partition(start)
        if not first:
            overlay.literal(login, label, new, new)
            return
        body, last, _ = rest.partition(end)
        old = first + body
        if not last or digest(old.encode("utf-8")) != upstream_digest:
            raise PatchError(f"{login}: {label}: upstream code changed")
        overlay.literal(login, label, old, new)

    overlay.literal(
        login, "remove unused login JSON import",
        r'''import 'dart:async';
import 'dart:convert';
''',
        "import 'dart:async';\n",
    )
    overlay.literal(
        login, "move the browser-launch import with the OIDC flow",
        r'''import 'package:url_launcher/url_launcher.dart';

import '../../common.dart';
''',
        r'''
import '../../common.dart';
''',
    )
    overlay.literal(
        login, "move OIDC status strings into the login controller",
        r'''const _requestingAccountAuth = 'Requesting account auth';
const _waitingAccountAuth = 'Waiting account auth';

class _OidcProviderBranding''',
        r'''
class _OidcProviderBranding''',
    )
    replace_span(
        "delegate OIDC operations to the login controller",
        "class _OidcAuthController {",
        "  Future<void> _copyAuthUrl(",
        "ebf96b571e971d45a3054d04619536521427ec6f22cf757c9bd62414b7c2b2f0",
        r'''class WidgetOP extends StatelessWidget {
  final ConfigOP config;
  final RxString curOP;
  final MdLoginController controller;
  final VoidCallback onAuthResponse;

  const WidgetOP({
    super.key,
    required this.config,
    required this.curOP,
    required this.controller,
    required this.onAuthResponse,
  });

''',
    )
    replace_span(
        "bind the existing provider status and actions to controller state",
        "  void _runCurrentAuthUrlAction(",
        "            child: Column(\n              crossAxisAlignment: CrossAxisAlignment.center,",
        "64557c82b056d4bd8efd82accd6e94a6e02baf8ccfb3ecf0aec9e964f2ce83fc",
        r'''  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        ButtonOP(
          op: config.op,
          curOP: curOP,
          icon: config.icon,
          primaryColor: str2color(config.op, 0x7f),
          height: 36,
          canStartAuth: controller.canStartOidc,
          onTap: () async {
            await controller.loginWithOidc(config.op);
            if (context.mounted &&
                controller.oidcResponseProvider == config.op) {
              onAuthResponse();
            }
          },
        ),
        ListenableBuilder(listenable: controller, builder: (context, child) {
          final active = controller.oidcProvider == config.op;
          final stateMsg = active ? controller.oidcStatus : null;
          final failedMsg = controller.oidcErrorProvider == config.op
              ? controller.oidcError
              : null;
          final authUrl = active ? controller.oidcUrl : null;
          return Offstage(
            offstage: !active && failedMsg == null,
''',
    )
    overlay.literal(
        login, "bind the existing OIDC status and copy action",
        r'''                if (_stateMsg.isNotEmpty && _failedMsg.isEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8.0),
                    child: OidcAuthStatus(
                      message: translate(_stateMsg),
                      browserFallbackPrompt: translate(
                        "Browser didn't open? Use the url below to sign in.",
                      ),
                      authUrl: authUrl,
                      copyLabel: translate('Copy to clipboard'),
                      onCopy: authUrl.isEmpty
                          ? null
                          : () => _runCurrentAuthUrlAction(
                                authAttempt,
                                authUrl,
                                _copyAuthUrl,
                              ),
                    ),
                  ),
                if (_failedMsg.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8.0),
''',
        r'''                if (stateMsg != null && stateMsg.isNotEmpty && failedMsg == null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8.0),
                    child: OidcAuthStatus(
                      message: stateMsg,
                      browserFallbackPrompt: translate(
                        "Browser didn't open? Use the url below to sign in.",
                      ),
                      authUrl: authUrl ?? '',
                      copyLabel: translate('Copy to clipboard'),
                      onCopy: authUrl == null
                          ? null
                          : () {
                              if (controller.oidcProvider == config.op &&
                                  controller.oidcUrl == authUrl) {
                                unawaited(_copyAuthUrl(authUrl));
                              }
                            },
                    ),
                  ),
                if (failedMsg != null)
                  Padding(
                    padding: const EdgeInsets.only(top: 8.0),
''',
    )
    overlay.literal(
        login, "display the controller's translated OIDC failure",
        "                                translate(_failedMsg),\n",
        "                                failedMsg,\n",
    )
    overlay.literal(
        login, "share provider callbacks in the upstream presentation",
        r'''class LoginWidgetOP extends StatelessWidget {
  final List<ConfigOP> ops;
  final RxString curOP;
  final Function(Map<String, dynamic>) cbLogin;
  final Future<bool> Function(String) startAuth;
  final Future<bool> Function(String) cancelAuth;
  final bool Function() canStartAuth;

  LoginWidgetOP({
    Key? key,
    required this.ops,
    required this.curOP,
    required this.cbLogin,
    required this.startAuth,
    required this.cancelAuth,
    required this.canStartAuth,
  }) : super(key: key);

''',
        r'''class LoginWidgetOP extends StatelessWidget {
  final List<ConfigOP> ops;
  final RxString curOP;
  final MdLoginController controller;
  final VoidCallback onAuthResponse;

  const LoginWidgetOP({
    super.key,
    required this.ops,
    required this.curOP,
    required this.controller,
    required this.onAuthResponse,
  });

''',
    )
    overlay.literal(
        login, "connect each upstream provider button to the controller",
        r'''                cbLogin: cbLogin,
                startAuth: startAuth,
                cancelAuth: cancelAuth,
                canStartAuth: canStartAuth,
''',
        r'''                controller: controller,
                onAuthResponse: onAuthResponse,
''',
    )
    replace_span(
        "bind the existing login dialog to controller state",
        "  var username =\n      TextEditingController(",
        "    thirdAuthWidget() => Obx(() {",
        "b884cd4092669ed2514455af41d997b572999633f4ce1147c63b00f5957071a7",
        r'''  final controller = MdLoginController(
    passwordLoginEnabled: !hideAccountPasswordLogin,
    refreshAfterLogin: false,
  );
  final username = TextEditingController(text: controller.username);
  final password = TextEditingController();
  username.addListener(() => controller.setField('username', username.text));
  password.addListener(() => controller.setField('password', password.text));

  final userFocusNode = FocusNode();
  Timer? focusTimer;
  if (!hideAccountPasswordLogin) {
    userFocusNode.requestFocus();
    focusTimer = Timer(const Duration(milliseconds: 100),
        () => userFocusNode.requestFocus());
  }

  final curOP = ''.obs;
  final loginOptions = [].obs;
  final loginOptionsError = Rxn<Object>();
  final loginOptionsInProgress = hideAccountPasswordLogin.obs;
  final optionsTimer = Timer(Duration.zero, controller.loadOidcProviders);
  bool isCloseHovered = false;
  bool dialogClosed = false;
  bool verifying = false;
  StateSetter? rebuild;

  void sync() {
    if (dialogClosed) return;
    curOP.value = controller.submitting || verifying
        ? 'rustdesk'
        : controller.oidcProvider ?? '';
    loginOptions.value = controller.oidcProviders;
    loginOptionsError.value = controller.optionsError;
    loginOptionsInProgress.value = controller.loadingOptions;
    rebuild?.call(() {});
  }

  Future<void> verify(void Function([dynamic]) close, {bool oidc = false}) async {
    verifying = true;
    // The web and mobile dialogs must release focus before opening the code field.
    final detach = oidc || isWeb || isMobile;
    if (detach) {
      close(oidc ? true : null);
    } else {
      sync();
    }
    try {
      final verified = await verificationCodeDialog(controller);
      if (verified == true && !detach && !dialogClosed) close(false);
    } finally {
      verifying = false;
      if (dialogClosed) {
        controller.dispose();
      } else {
        unawaited(controller.cancel());
      }
    }
  }

  controller.addListener(sync);
  final res = await gFFI.dialogManager.show<bool>((setState, close, context) {
    rebuild = setState;
    final usernameMsg = controller.errorFor('username');
    final passwordMsg = controller.errorFor('password');
    final isInProgress = controller.submitting && !verifying;

    void onDialogCancel() => close(false);

    Future<void> onLogin() async {
      if (dialogClosed || verifying) return;
      final loggedIn = await controller.submit();
      if (dialogClosed || verifying) return;
      if (loggedIn) {
        close(true);
      } else if (controller.pendingStep != null) {
        await verify(close);
      }
    }

    void onAuthResponse() {
      if (dialogClosed || verifying) return;
      if (controller.pendingStep != null) {
        unawaited(verify(close, oidc: true));
      } else {
        close(true);
      }
    }

    final fetchLoginOptions = controller.loadOidcProviders;

''',
    )
    overlay.literal(
        login, "remove OIDC completion logic from the upstream layout",
        r'''                  startAuth: oidcAuth.start,
                  cancelAuth: oidcAuth.cancelCurrent,
                  canStartAuth: oidcAuth.canStart,
                  cbLogin: (Map<String, dynamic> authBody) async {
                    LoginResponse? resp;
                    try {
                      // access_token is already stored in the rust side.
                      resp =
                          gFFI.userModel.getLoginResponseFromAuthBody(authBody);
                    } catch (e) {
                      debugPrint(
                          'Failed to parse oidc login body: "$authBody"');
                    }
                    close(true);

                    if (resp != null) {
                      handleLoginResponse(resp, false, null);
                    }
                  },
''',
        r'''                  controller: controller,
                  onAuthResponse: onAuthResponse,
''',
    )
    overlay.literal(
        login, "finish login dialog cleanup and retain refresh timing",
        r'''  }).whenComplete(oidcAuth.close);

  if (res != null) {''',
        r'''  }).whenComplete(() async {
    dialogClosed = true;
    optionsTimer.cancel();
    focusTimer?.cancel();
    controller.removeListener(sync);
    if (!verifying) {
      final canceled = controller.cancel();
      controller.dispose();
      await canceled;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      username.dispose();
      password.dispose();
      userFocusNode.dispose();
    });
  });

  if (res != null) {''',
    )
    replace_span(
        "delegate the verification dialog request to the existing login controller",
        "Future<bool?> verificationCodeDialog(\n",
        "    final codeField = isEmailVerification",
        "df6d9623e57747731518b7ba21dea9af7558d0169e628b957ea818248eed6094",
        r'''Future<bool?> verificationCodeDialog(MdLoginController controller) async {
  final user = controller.verificationUser;
  final isEmailVerification = controller.pendingStep == MdLoginStep.emailCode;
  final code = TextEditingController();
  final email = TextEditingController(text: user?.email);
  code.addListener(() => controller.setField('verificationCode', code.text));
  StateSetter? rebuild;
  var closed = false;
  void sync() {
    if (!closed) rebuild?.call(() {});
  }

  controller.addListener(sync);
  final res = await gFFI.dialogManager.show<bool>((setState, close, context) {
    rebuild = setState;
    final errorText = controller.errorFor('verificationCode');
    final isInProgress = controller.submitting;

    Future<void> onVerify() async {
      if (closed) return;
      if (await controller.submit() && !closed) close(true);
    }

''',
    )
    overlay.literal(
        login, "bind the verification form fields and buttons",
        r'''    final codeField = isEmailVerification
        ? DialogEmailCodeField(
            controller: code,
            errorText: errorText,
            readyCallback: onVerify,
            onChanged: () => errorText = null,
          )
        : Dialog2FaField(
            controller: code,
            errorText: errorText,
            readyCallback: onVerify,
            onChanged: () => errorText = null,
          );

    getOnSubmit() => codeField.isReady ? onVerify : null;

''',
        r'''    final codeField = isEmailVerification
        ? DialogEmailCodeField(
            controller: code,
            errorText: errorText,
            readyCallback: onVerify,
          )
        : Dialog2FaField(
            controller: code,
            errorText: errorText,
            readyCallback: onVerify,
          );

    getOnSubmit() => controller.codeReady && !isInProgress ? onVerify : null;

''',
    )
    overlay.literal(
        login, "reuse the verification dialog's read-only email input",
        "                  controller: TextEditingController(text: user?.email),\n",
        "                  controller: email,\n",
    )
    overlay.literal(
        login, "remove verification listeners when the code dialog closes",
        r'''          dialogButton("Verify", onPressed: getOnSubmit()),
        ]);
  });
''',
        r'''          dialogButton("Verify", onPressed: getOnSubmit()),
        ]);
  }).whenComplete(() {
    closed = true;
    controller.removeListener(sync);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      code.dispose();
      email.dispose();
    });
  });
''',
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
    previous_import = imp + "import 'package:flutter_hbb/mydesk/widgets/login_dialog.dart'; // MYDESK_UI\n"
    controller_import = (
        previous_import
        + "import 'package:flutter_hbb/mydesk/account/md_login_controller.dart'; // MYDESK_UI\n"
    )
    overlay.literal(
        login, "MyDesk login dialog import", imp,
        controller_import
        + "import 'package:flutter_hbb/mydesk/account/md_login_sheet.dart' show mdPresentLogin; // MYDESK_UI\n",
        previous=(previous_import, controller_import),
    )
    anchor = (
        "    final title = Row(\n"
        "      mainAxisAlignment: MainAxisAlignment.spaceBetween,\n"
    )
    previous_presentation = """    if (isDesktop && desktopType == DesktopType.main && !bind.isIncomingOnly()) { // MYDESK_UI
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
          controller: controller,
          onAuthResponse: onAuthResponse,
        ),
      );
    }
"""
        + anchor,
        previous=previous_presentation + anchor,
    )
    patch_login_controller(overlay, login)
    head = "    final isIncomingOnly = bind.isIncomingOnly();\n"
    tail = "    return _buildBlock(\n        child: Row(\n"
    overlay.literal(
        HOME_PAGE, "MyDesk UI build hook", head + tail,
        head
        + "    if (!isIncomingOnly) {\n"
        # MyDesk guards only the configuration surfaces (mdRemoteConfigGuard),
        # so a controller can use the rest of the window, like UU.
        + "      return const MyDeskHome(); // MYDESK_UI\n"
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
    sizing_import = "import 'package:flutter_hbb/mydesk/home.dart' show ensureMyDeskMinSize; // MYDESK_UI\n"
    overlay.literal(
        "flutter/lib/main.dart", "MyDesk UI window sizing import", imp,
        imp + sizing_import.replace("ensureMyDeskMinSize", "ensureMyDeskMinSize, restoreMyDeskMainWindow"),
        previous=imp + sizing_import,
    )
    restore = "    await restoreWindowPosition(WindowType.Main);\n"
    sizing = (
        "    if (!bind.isIncomingOnly()) { // MYDESK_UI\n"
        "      await ensureMyDeskMinSize();\n"
        "    }\n"
    )
    windows_restore = (
        "    if (isWindows && !bind.isIncomingOnly()) { // MYDESK_UI\n"
        "      await restoreMyDeskMainWindow();\n"
        "    } else {\n"
        "      await restoreWindowPosition(WindowType.Main);\n"
        "      if (!bind.isIncomingOnly()) {\n"
        "        await ensureMyDeskMinSize();\n"
        "      }\n"
        "    }\n"
    )
    overlay.literal(
        "flutter/lib/main.dart", "MyDesk UI main window minimum after restore", restore,
        windows_restore.replace("isWindows", "(isWindows || isMacOS)", 1),
        previous=(restore + sizing, windows_restore),
    )

    desktop = ('#[cfg(all(feature = "flutter", '
               'any(target_os = "linux", target_os = "macos", target_os = "windows")))]')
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
    incoming_disconnect = (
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
"""
    )
    overlay.literal(
        "src/flutter_ffi.rs", "MyDesk incoming disconnect bridge dispatch", anchor,
        incoming_disconnect
        .replace("if let Err(err) = sender.send(crate::ipc::Data::MyDeskIncomingRequest(Some(target)))",
                 "if sender.send(crate::ipc::Data::MyDeskIncomingRequest(Some(target))).is_err()")
        .replace("Err(err) => log::trace!(\"Invalid MyDesk incoming disconnect target: {err}\")",
                 "Err(_) => log::trace!(\"Invalid MyDesk incoming disconnect target\")")
        .replace("Could not queue MyDesk incoming disconnect: {err}",
                 "Could not queue MyDesk incoming disconnect"),
        previous=incoming_disconnect,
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
        + "        barColor: myDeskSessionBarColor(context), // MYDESK_UI\n"
        + "        barContentBuilder: (peerTabs) => MyDeskSessionTitleBar(\n"
        + "          controller: tabController, peerTabs: peerTabs,\n"
        + "        ),\n",
        previous=anchor
        + "        barColor: myDeskSessionBarColor, // MYDESK_UI\n"
        + "        barContentBuilder: (peerTabs) => MyDeskSessionTitleBar(\n"
        + "          controller: tabController, peerTabs: peerTabs,\n"
        + "        ),\n",
    )
    overlay.literal(
        remote_tab, "MyDesk remote tabs show device names only",
        "        labelGetter: DesktopTab.tablabelGetter,\n",
        """        labelGetter: (id) {
          final tab = tabController.state.value.tabs.firstWhereOrNull(
            (tab) => tab.key == id,
          );
          final page = tab?.page as RemotePage?;
          final session = page?.toolbarState as MyDeskSessionState?;
          return myDeskDeviceName(id, session?.connected.value, showId: false).obs;
        },
        maxLabelWidth: 128,
""",
    )
    overlay.literal(
        remote_tab, "MyDesk UI session control center",
        "            const AddButton(),",
        "            MyDeskSessionControls(controller: tabController), // MYDESK_UI",
    )
    overlay.literal(
        remote_tab, "MyDesk UI fullscreen control center",
        "        pageViewBuilder: (pageView) => pageView,",
        "        pageViewBuilder: (pageView) => stateGlobal.nativeRemoteChrome\n"
        "            ? MdRemoteChromeHost(\n"
        "                controller: tabController, windowId: windowId(), child: pageView)\n"
        "            : Stack( // MYDESK_UI\n"
        + "          fit: StackFit.expand,\n"
        + "          children: [\n"
        + "            pageView,\n"
        + "            Positioned.fill(\n"
        + "              child: MyDeskSessionControls(\n"
        + "                controller: tabController, floating: true,\n"
        + "              ),\n"
        + "            ),\n"
        + "          ],\n"
        + "        ),",
        previous="        pageViewBuilder: (pageView) => Stack( // MYDESK_UI\n"
        "          fit: StackFit.expand,\n"
        "          children: [\n"
        "            pageView,\n"
        "            Positioned.fill(\n"
        "              child: MyDeskSessionControls(\n"
        "                controller: tabController, floating: true,\n"
        "              ),\n"
        "            ),\n"
        "          ],\n"
        "        ),",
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
    light_title_bar = (
        "                  child: widget.barColor == null // MYDESK_UI\n"
        "                      ? _buildBar()\n"
        "                      : Theme(\n"
        "                          data: MyTheme.lightTheme,\n"
        "                          child: Material(\n"
        "                            color: widget.barColor, child: _buildBar(),\n"
        "                          ),\n"
        "                        ),"
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI title bar color",
        "                  child: _buildBar(),",
        light_title_bar.replace(
            "data: MyTheme.lightTheme,",
            "data: isMacOS ? Theme.of(context) : MyTheme.lightTheme,",
        ),
        previous=light_title_bar,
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
    # Windows: native-looking caption buttons (Segoe Fluent glyphs, 46 px wide,
    # system hover colours) instead of RustDesk's drawn min/max/close icons.
    imp = "import '../../utils/multi_window_manager.dart';\n"
    overlay.literal(
        TAB_BAR, "MyDesk UI caption buttons import", imp,
        imp + "import '../../mydesk/widgets/caption_button.dart'; // MYDESK_UI\n",
    )
    anchor = (
        "class _ActionIconState extends State<ActionIcon> {\n"
        "  final hover = false.obs;\n\n"
        "  @override\n"
        "  Widget build(BuildContext context) {\n"
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI native caption buttons", anchor,
        anchor
        + "    final caption = !isWindows ? null // MYDESK_UI\n"
        + "        : widget.icon == IconFont.min ? MdCaption.minimize\n"
        + "        : widget.icon == IconFont.max ? MdCaption.maximize\n"
        + "        : widget.icon == IconFont.restore ? MdCaption.restore\n"
        + "        : widget.icon == IconFont.close ? MdCaption.close\n"
        + "        : null;\n"
        + "    if (caption != null) {\n"
        + "      return MdCaptionButton(\n"
        + "        kind: caption,\n"
        + "        onTap: widget.onTap,\n"
        + "        height: widget.box,\n"
        + "        tooltip: widget.message == null ? null : translate(widget.message!),\n"
        + "      );\n"
        + "    }\n",
    )
    # The caption buttons sit flush with the window edge, like native ones.
    overlay.literal(
        TAB_BAR, "MyDesk UI flush caption buttons",
        "          labelGetter: labelGetter,\n        ).paddingOnly(left: 10)",
        "          labelGetter: labelGetter,\n        ).paddingOnly(left: isWindows ? 4 : 10) /* MYDESK_UI */",
    )
    # A taller session bar, like UU 4.50's (40 on Windows and macOS, measured).
    # The height stays one shared value so the remote canvas/cursor maths agree with it.
    overlay.literal(
        "flutter/lib/consts.dart", "MyDesk UI tab bar height",
        "const double kDesktopRemoteTabBarHeight = 28.0;",
        "final double kDesktopRemoteTabBarHeight = // MYDESK_UI\n"
        "    isLinux ? 28.0 : 40.0;",
    )
    # macOS: centre the traffic lights in our taller title bars, like UU 4.50
    # (measured: main window 52 pt with buttons from x 18 every 23 pt; session
    # windows 40 pt, every 20 pt). Same container trick as Tauri's
    # traffic-light positioning; reapplied whenever AppKit lays the bar out.
    MAIN_WINDOW_SWIFT = "flutter/macos/Runner/MainFlutterWindow.swift"
    macos_26_guard = "        if #available(macOS 26, *) { return }\n"
    traffic_lights = (
        "// MYDESK_UI: traffic lights centred in the custom title bars.\n"
        "enum MdTrafficLights {\n"
        "    static let observers: [NSObjectProtocol] = [\n"
        "        NSWindow.didBecomeKeyNotification,\n"
        "        NSWindow.didBecomeMainNotification,\n"
        "        NSWindow.didResizeNotification,\n"
        "        NSWindow.didExitFullScreenNotification,\n"
        "    ].map { name in\n"
        "        NotificationCenter.default.addObserver(\n"
        "            forName: name, object: nil, queue: .main\n"
        "        ) { notification in\n"
        "            if let window = notification.object as? NSWindow {\n"
        "                MdTrafficLights.layout(window)\n"
        "            }\n"
        "        }\n"
        "    }\n"
        "\n"
        "    static func layout(_ window: NSWindow) {\n"
        f"{macos_26_guard}"
        "        guard window.styleMask.contains(.fullSizeContentView),\n"
        "              !window.styleMask.contains(.fullScreen),\n"
        "              let close = window.standardWindowButton(.closeButton),\n"
        "              let mini = window.standardWindowButton(.miniaturizeButton),\n"
        "              let zoom = window.standardWindowButton(.zoomButton),\n"
        "              let container = close.superview?.superview else {\n"
        "            return\n"
        "        }\n"
        "        let main = window is MainFlutterWindow\n"
        "        let bar: CGFloat = main ? 52 : 40\n"
        "        let spacing: CGFloat = main ? 23 : 20\n"
        "        let top = ((bar - close.frame.height) / 2).rounded()\n"
        "        var frame = container.frame\n"
        "        frame.size.height = close.frame.height + top\n"
        "        frame.origin.y = window.frame.height - frame.size.height\n"
        "        container.frame = frame\n"
        "        for (i, button) in [close, mini, zoom].enumerated() {\n"
        "            button.setFrameOrigin(NSPoint(x: 18 + CGFloat(i) * spacing, y: 0))\n"
        "        }\n"
        "    }\n"
        "}\n"
        "\n"
        "class MainFlutterWindow: NSWindow {\n"
    )
    # A window with a toolbar (the main window's empty unified toolbar,
    # custom/macos/md_shell.swift) has AppKit place the buttons itself.
    traffic_lights_with_toolbar = traffic_lights.replace(
        "        guard window.styleMask.contains(.fullSizeContentView),\n",
        "        guard window.toolbar == nil, // MYDESK_UI\n"
        "              window.styleMask.contains(.fullSizeContentView),\n",
    )
    overlay.literal(MAIN_WINDOW_SWIFT, "MyDesk UI traffic lights",
                    "class MainFlutterWindow: NSWindow {\n",
                    traffic_lights_with_toolbar,
                    previous=(traffic_lights, traffic_lights.replace(macos_26_guard, ""),
                              traffic_lights_with_toolbar.replace(macos_26_guard, "")))
    overlay.literal(
        MAIN_WINDOW_SWIFT, "MyDesk UI traffic lights observer",
        "        _ = MainFlutterWindow.fullscreenObserver\n",
        "        _ = MainFlutterWindow.fullscreenObserver\n"
        "        _ = MdTrafficLights.observers // MYDESK_UI\n",
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI tab bar height not const",
        "const double _kTabBarHeight = kDesktopRemoteTabBarHeight;",
        "final double _kTabBarHeight = kDesktopRemoteTabBarHeight; // MYDESK_UI",
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI action icon default box",
        "      this.boxSize = _kTabBarHeight - 1})",
        "      this.boxSize = -1}) // MYDESK_UI: <0 = tab bar height - 1",
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI action icon box getter",
        "  final double boxSize;\n\n  const ActionIcon(",
        "  final double boxSize;\n"
        "  double get box => boxSize < 0 ? _kTabBarHeight - 1 : boxSize; // MYDESK_UI\n\n"
        "  const ActionIcon(",
    )
    overlay.literal(
        TAB_BAR, "MyDesk UI action icon box size",
        "          height: widget.boxSize,\n          width: widget.boxSize,",
        "          height: widget.box,\n          width: widget.box,",
    )

    anchor = "import 'package:flutter_hbb/models/state_model.dart';\n"
    overlay.literal(
        remote_page, "MyDesk UI session state import", anchor,
        anchor + "import 'package:flutter_hbb/mydesk/remote/session_state.dart'; // MYDESK_UI\n",
    )
    # UU offers 144 fps; older peers ignore a value above their own cap.
    overlay.literal("src/server/video_qos.rs", "MyDesk 144 fps cap",
                    "pub const MAX_FPS: u32 = 120;", "pub const MAX_FPS: u32 = 144;")
    overlay.literal("flutter/lib/consts.dart", "MyDesk UI 144 fps cap",
                    "const double kMaxFps = 120;", "const double kMaxFps = 144; // MYDESK_UI")
    file_manager = "flutter/lib/desktop/pages/file_manager_page.dart"
    overlay.literal(
        file_manager, "MyDesk UI file transfer layout",
        '          body: Row(\n            children: [\n              if (!isWeb)\n                Flexible(\n                    flex: 3,\n                    child: dropArea(FileManagerView(\n                        model.localController, _ffi, _mouseFocusScope))),\n              Flexible(\n                  flex: 3,\n                  child: dropArea(FileManagerView(\n                      model.remoteController, _ffi, _mouseFocusScope))),\n              Flexible(flex: 2, child: statusList())\n            ],\n          ),',
        '          body: !isWeb // MYDESK_UI: UU layout (header, two panes, 传输列表)\n              ? ColoredBox(\n                  color: mdTransferPageBg,\n                  child: Padding(\n                    padding: mdTransferPagePadding,\n                    child: Column(\n                      crossAxisAlignment: CrossAxisAlignment.stretch,\n                      children: [\n                        MdTransferHeader(ffi: _ffi, id: widget.id),\n                        const SizedBox(height: 10),\n                        Expanded(\n                          flex: 3,\n                          child: Row(\n                            crossAxisAlignment: CrossAxisAlignment.stretch,\n                            children: [\n                              Expanded(\n                                  child: MdFilePane(\n                                      child: dropArea(FileManagerView(\n                                          model.localController,\n                                          _ffi,\n                                          _mouseFocusScope)))),\n                              SizedBox(width: mdTransferPaneGap),\n                              Expanded(\n                                  child: MdFilePane(\n                                      child: dropArea(FileManagerView(\n                                          model.remoteController,\n                                          _ffi,\n                                          _mouseFocusScope)))),\n                            ],\n                          ),\n                        ),\n                        SizedBox(height: mdTransferPaneGap),\n                        Expanded(\n                            flex: 2,\n                            child: MdTransferList(jobs: jobController)),\n                      ],\n                    ),\n                  ),\n                )\n              : Row(\n            children: [\n              if (!isWeb)\n                Flexible(\n                    flex: 3,\n                    child: dropArea(FileManagerView(\n                        model.localController, _ffi, _mouseFocusScope))),\n              Flexible(\n                  flex: 3,\n                  child: dropArea(FileManagerView(\n                      model.remoteController, _ffi, _mouseFocusScope))),\n              Flexible(flex: 2, child: statusList())\n            ],\n          ),',
    )
    anchor = "import 'package:flutter_hbb/models/file_model.dart';\n"
    overlay.literal(
        file_manager, "MyDesk UI file transfer import", anchor,
        anchor + "import 'package:flutter_hbb/mydesk/tools/file_transfer_chrome.dart'; // MYDESK_UI\n",
    )
    terminal_tab = "flutter/lib/desktop/pages/terminal_tab_page.dart"
    overlay.literal(
        terminal_tab, "MyDesk UI terminal tab label",
        "    final tabLabel =\n        alias.isNotEmpty ? '$alias #$terminalId' : '$peerId #$terminalId';",
        "    // MYDESK_UI: the device name, numbered only from the second shell.\n"
        + "    final name = alias.isNotEmpty ? alias : myDeskDeviceName(peerId, null);\n"
        + "    final tabLabel = terminalId > 1 ? '$name #$terminalId' : name;",
    )
    overlay.literal(
        terminal_tab, "MyDesk UI terminal tab label getter",
        "          labelGetter: DesktopTab.tablabelGetter,",
        "          labelGetter: (k) => RxString(tabController.state.value.tabs // MYDESK_UI\n"
        + "                  .firstWhereOrNull((t) => t.key == k)\n"
        + "                  ?.label ??\n"
        + "              k),",
    )
    anchor2 = "import 'package:flutter_hbb/models/terminal_model.dart';\n"
    overlay.literal(
        terminal_tab, "MyDesk UI terminal imports", anchor2,
        anchor2 + "import 'package:flutter_hbb/mydesk/remote/session_state.dart' show myDeskDeviceName; // MYDESK_UI\n",
    )
    port_forward = "flutter/lib/desktop/pages/port_forward_page.dart"
    anchor = "    super.build(context);\n    return Scaffold(\n      backgroundColor: Theme.of(context).scaffoldBackgroundColor,\n      body: FutureBuilder(future: () async {\n        if (!widget.isRDP) {"
    overlay.literal(
        port_forward, "MyDesk UI port forward page", anchor,
        "    super.build(context);\n"
        + "    if (!widget.isRDP) { // MYDESK_UI\n"
        + "      return Material(child: MdPortForwardView(ffi: _ffi, id: widget.id));\n"
        + "    }\n"
        + anchor.split("\n", 1)[1],
    )
    anchor = "import 'package:flutter_hbb/models/platform_model.dart';\n"
    overlay.literal(
        port_forward, "MyDesk UI port forward import", anchor,
        anchor + "import 'package:flutter_hbb/mydesk/tools/port_forward_view.dart'; // MYDESK_UI\n",
    )
    overlay.literal(
        remote_page, "MyDesk UI network status overlay",
        "            QualityMonitor(_ffi.qualityMonitorModel), null, null),",
        "            MdNetworkStatus(ffi: _ffi), null, null), // MYDESK_UI",
    )
    # UU shows it in the bottom-right corner of the remote screen.
    overlay.literal(
        remote_page, "MyDesk UI network status in the bottom-right corner",
        "      Positioned(\n        top: 10,\n        right: 10,\n        child: _buildRawTouchAndPointerRegion(\n",
        "      Positioned(\n        bottom: 40, // MYDESK_UI: UU position\n        right: 4,\n"
        "        child: _buildRawTouchAndPointerRegion(\n",
        previous="      Positioned(\n        bottom: 40, // MYDESK_UI: UU position\n        right: 0,\n"
                 "        child: _buildRawTouchAndPointerRegion(\n",
    )
    anchor = "import 'package:flutter_hbb/mydesk/remote/session_state.dart'; // MYDESK_UI\n"
    overlay.literal(
        remote_page, "MyDesk UI network status import", anchor,
        anchor + "import 'package:flutter_hbb/mydesk/remote/network_status.dart';\n",
    )
    # UU: drop files from this computer onto the remote screen to send them.
    overlay.literal(
        remote_page, "MyDesk drop files onto the remote screen",
        "    return Stack(\n      children: paints,\n    );\n",
        "    return MdRemoteDrop( // MYDESK_UI\n"
        "      isSelected: () => _isSelectedTab,\n"
        "      ffi: _ffi,\n"
        "      id: widget.id,\n"
        "      child: Stack(\n        children: paints,\n      ),\n"
        "    );\n",
    )
    # Upstream's ISO / Not ISO prompt in the MyDesk dialog style, with 确定.
    kb = "flutter/lib/desktop/widgets/kb_layout_type_chooser.dart"
    overlay.literal(
        kb, "MyDesk keyboard layout dialog",
        "  dialogManager.show((setState, close, context) {\n"
        "    return CustomAlertDialog(\n"
        "      title:\n"
        "          Text('${translate('Select local keyboard type')} ($localPlatform)'),\n"
        "      content: KBLayoutTypeChooser(\n"
        "          chosenType: KBLayoutType,\n"
        "          width: 360,\n"
        "          height: 200,\n"
        "          dividerWidth: 4.0,\n"
        "          cb: (String v) async {\n"
        "            await bind.setLocalKbLayoutType(kbLayoutType: v);\n"
        "            KBLayoutType.value = bind.getLocalKbLayoutType();\n"
        "            return v == KBLayoutType.value;\n"
        "          }),\n"
        "      actions: [dialogButton('Close', onPressed: close)],\n"
        "      onCancel: close,\n"
        "    );\n"
        "  });\n",
        "  mdShowKbLayoutChooser(dialogManager, // MYDESK_UI\n"
        "      onSaved: (value) => KBLayoutType.value = value);\n",
    )
    overlay.literal(
        kb, "MyDesk keyboard layout dialog import", "import '../../common.dart';\n",
        "import '../../common.dart';\n"
        "import 'package:flutter_hbb/mydesk/remote/kb_layout_dialog.dart'; // MYDESK_UI\n",
    )
    anchor = "import '../widgets/kb_layout_type_chooser.dart';\n"
    overlay.literal(
        remote_page, "MyDesk drop files import", anchor,
        anchor + "import 'package:flutter_hbb/mydesk/remote/remote_drop.dart'; // MYDESK_UI\n",
    )
    # UU 鼠标模式 wording for relative ("game") mouse mode.
    rel_mouse = "flutter/lib/models/relative_mouse_model.dart"
    overlay.literal(
        rel_mouse, "MyDesk game mouse on toast",
        "          translate('rel-mouse-exit-{${isMacOS ? \"Cmd+G\" : \"Ctrl+Alt\"}}-tip'),\n"
        "          alignment: Alignment.center);",
        "          mdGameMouseOnTip(), // MYDESK_UI\n"
        "          alignment: Alignment.center);",
    )
    overlay.literal(
        rel_mouse, "MyDesk game mouse off toast",
        "      enabled.value = false;\n      _resetState();\n      onDisabled?.call();\n    }\n\n    return true;",
        "      if (isDesktop && enabled.value) showToast(mdGameMouseOffTip()); // MYDESK_UI\n"
        "      enabled.value = false;\n      _resetState();\n      onDisabled?.call();\n    }\n\n    return true;",
    )
    anchor = "import 'package:flutter_hbb/utils/relative_mouse_accumulator.dart';\n"
    overlay.literal(
        rel_mouse, "MyDesk game mouse import", anchor,
        anchor + "import 'package:flutter_hbb/mydesk/remote/game_mouse.dart'; // MYDESK_UI\n",
    )
    anchor = "        registerToolbarShortcuts(context, widget.id, _ffi);\n"
    overlay.literal(
        remote_page, "MyDesk UI first-image session state", anchor,
        anchor
        + "        if (widget.toolbarState case MyDeskSessionState session) { // MYDESK_UI\n"
        + "          session.onFirstImage(_ffi, widget.tabController);\n"
        + "        }\n",
    )



def patch_microphone(overlay):
    """UU 麦克风: stream this computer's microphone to the remote side.

    One way and without the voice-call prompt: the remote keeps sending its
    own sound, and plays ours whether or not we muted it.
    """
    anchor = "    NewVoiceCall,\n    CloseVoiceCall,"
    overlay.literal("src/client.rs", "MyDesk microphone queue item", anchor,
                    anchor + "\n    MdMic(bool),")
    anchor = ("pub fn session_set_common(session_id: SessionID, key: String, value: String) {\n"
              "    if let Some(s) = sessions::get_session_by_session_id(&session_id) {\n")
    overlay.literal("src/flutter_ffi.rs", "MyDesk microphone switch", anchor,
                    anchor + """        if key == "md-mic" {
            s.md_set_mic(value == "Y");
            return;
        }
        if key == "md-video-pause" {
            // MyDesk 空闲时暂停远控画面: nothing to capture stops the video.
            if value == "Y" {
                s.capture_displays(vec![], vec![], vec![]);
            } else {
                crate::ui_session_interface::md_note_input(s.lc.read().unwrap().session_id);
                sessions::md_resume_video(&session_id);
            }
            return;
        }
""", previous=anchor + """        if key == "md-mic" {
            s.md_set_mic(value == "Y");
            return;
        }
""")
    anchor = "    pub fn close_voice_call(&self) {\n        self.send(Data::CloseVoiceCall);\n    }\n"
    overlay.literal("src/ui_session_interface.rs", "MyDesk microphone session method", anchor,
                    anchor + """
    pub fn md_set_mic(&self, on: bool) {
        #[cfg(target_os = "linux")]
        if on {
            std::thread::spawn(crate::ipc::start_pa);
        }
        self.send(Data::MdMic(on));
    }
""")
    anchor = "            Data::CloseVoiceCall => {"
    overlay.literal("src/client/io_loop.rs", "MyDesk microphone capture", anchor,
                    """            Data::MdMic(on) => {
                if on {
                    if self.stop_voice_call_sender.is_none() {
                        self.stop_voice_call_sender = self.start_voice_call();
                    }
                } else {
                    self.stop_voice_call();
                }
            }
""" + anchor)
    connection = "src/server/connection.rs"
    overlay.literal(connection, "MyDesk microphone format plays even when muted",
                    "                    Some(misc::Union::AudioFormat(format)) => {\n"
                    "                        if !self.disable_audio {\n",
                    "                    Some(misc::Union::AudioFormat(format)) => {\n"
                    "                        { // MYDESK: the controller's microphone\n")
    overlay.literal(connection, "MyDesk microphone frames play even when muted",
                    "                Some(message::Union::AudioFrame(frame)) => {\n"
                    "                    if !self.disable_audio {\n",
                    "                Some(message::Union::AudioFrame(frame)) => {\n"
                    "                    { // MYDESK: the controller's microphone\n")


def patch_rendezvous_tcp_fallback(overlay):
    """Keep the host reachable when UDP to the ID server gets no answer at
    all (a proxy such as Surge's enhanced mode that only forwards TCP):
    register over TCP; when TCP to port 21116 gets nowhere either, go through
    the built-in server's WebSocket gateway on HTTPS (wss://<api>/ws/id).
    UDP is tried again after a while."""
    med = "src/rendezvous_mediator.rs"
    overlay.literal(med, "Report registration rejection code",
                    'log::error!("unknown RegisterPkResponse");',
                    'log::error!("RegisterPkResponse rejected: result={}", rpr.result.value());')
    anchor = "async fn udp_nat_listen("
    overlay.literal(med, "MyDesk TCP fallback state", anchor,
                    """/// MyDesk: how registration reaches the ID server when UDP got no reply.
#[derive(Clone, Copy, PartialEq, Debug)]
enum MdTransport {
    Tcp,
    WebSocket,
}
static MD_FALLBACK: std::sync::Mutex<Option<(MdTransport, Instant)>> = std::sync::Mutex::new(None);
/// Measure silence since the last acknowledged registration, including after sleep.
const MD_UDP_SILENT_FOR: std::time::Duration = std::time::Duration::from_secs(30);
const MD_FALLBACK_FOR: std::time::Duration = std::time::Duration::from_secs(30 * 60);

fn md_fallback() -> Option<MdTransport> {
    MD_FALLBACK
        .lock()
        .ok()
        .and_then(|state| *state)
        .filter(|(_, until)| *until > Instant::now())
        .map(|(transport, _)| transport)
}

fn md_tcp_fallback() -> bool {
    md_fallback().is_some()
}

fn md_set_fallback(host: &str, transport: MdTransport) {
    log::warn!(
        "Registration with {host} gets no reply; using {transport:?} for the next {} minutes",
        MD_FALLBACK_FOR.as_secs() / 60
    );
    if let Ok(mut state) = MD_FALLBACK.lock() {
        *state = Some((transport, Instant::now() + MD_FALLBACK_FOR));
    }
}

/// The built-in server's WebSocket gateway (HTTPS, port 443).
fn md_ws_gateway(host: &str) -> Option<String> {
    if !crate::md_account_gate::configured(host) {
        return None;
    }
    option_env!("MYDESK_API_SERVER")
        .and_then(|api| api.strip_prefix("https://"))
        .map(|api| format!("wss://{}/ws/id", api.trim_end_matches('/')))
}

/// Where the TCP path connects: the WebSocket gateway once plain TCP also failed.
fn md_stream_endpoint(host: &str) -> String {
    if md_fallback() == Some(MdTransport::WebSocket) {
        if let Some(gateway) = md_ws_gateway(host) {
            return gateway;
        }
    }
    host.to_owned()
}

/// Do not strand a device in a failed fallback for the full lease.
fn md_stream_failed(host: &str) {
    match md_fallback() {
        Some(MdTransport::Tcp) if md_ws_gateway(host).is_some() => {
            md_set_fallback(host, MdTransport::WebSocket);
        }
        Some(_) => {
            if let Ok(mut state) = MD_FALLBACK.lock() {
                *state = None;
            }
        }
        None => {}
    }
}

""" + anchor)
    anchor = "            || crate::is_udp_disabled()\n"
    overlay.literal(med, "MyDesk TCP fallback picks TCP", anchor,
                    anchor + "            || md_tcp_fallback()\n")
    anchor = "            Self::start_tcp(server, host).await\n"
    overlay.literal(med, "MyDesk TCP fallback escalates to WebSocket", anchor,
                    """            {
                let md_host = check_port(&host, RENDEZVOUS_PORT);
                let res = Self::start_tcp(server, host).await;
                if res.is_err() {
                    md_stream_failed(&md_host);
                }
                res
            }
""")
    anchor = "        let mut ema_latency = 0;\n"
    overlay.literal(med, "Track the start of UDP registration", anchor,
                    anchor + "        let md_udp_started = Instant::now();\n")
    anchor = "if fails >= MAX_FAILS2 {"
    overlay.literal(med, "Retry registration after loss of heartbeats, even after earlier success", anchor,
                    """if let Some(rank) = hbb_common::md_egress::registration_retry(fails).filter(|_| check_source) {
                                if let Some((fresh, endpoint)) = hbb_common::md_egress::retry_registration(
                                    &host, &addr, rank,
                                ).await? {
                                    socket = fresh;
                                    rz.addr = endpoint.clone();
                                    addr = endpoint;
                                    last_dns_check = Instant::now();
                                }
                            }
                            if fails >= MAX_FAILS2
                                && last_register_resp.unwrap_or(md_udp_started).elapsed() >= MD_UDP_SILENT_FOR
                            {
                                Config::update_latency(&host, -1);
                                md_set_fallback(&host, MdTransport::Tcp);
                                bail!("UDP registration timed out");
                            }
                            """ + anchor)
    anchor = ('        log::info!("start tcp: {}", hbb_common::websocket::check_ws(&host));\n'
              '        let mut conn = connect_tcp(host.clone(), CONNECT_TIMEOUT).await?;\n')
    overlay.literal(med, "MyDesk TCP fallback connects to its endpoint", anchor,
                    """        let md_endpoint = md_stream_endpoint(&host);
        log::info!("start tcp: {}", hbb_common::websocket::check_ws(&md_endpoint));
        let mut conn = connect_tcp(md_endpoint, CONNECT_TIMEOUT).await?;
""")
    anchor = "        Config::set_host_key_confirmed(&rz.host_prefix, false);\n"
    overlay.literal(med, "MyDesk TCP fallback remembers its mode", anchor,
                    anchor + "        let md_fallback = md_tcp_fallback();\n")
    anchor = "            Some(rendezvous_message::Union::RegisterPkResponse(rpr)) => {\n"
    overlay.literal(med, "Unsupported registration is not a successful heartbeat", anchor,
                    anchor + """                if rpr.result.enum_value() == Ok(register_pk_response::Result::NOT_SUPPORT) {
                    Config::update_latency(&self.host, -1);
                    bail!("RegisterPkResponse NOT_SUPPORT ({}): ID server rejected this transport", rpr.result.value());
                }
""")
    anchor = "                    // https://www.emqx.com/en/blog/mqtt-keep-alive\n"
    overlay.literal(med, "MyDesk TCP fallback tries UDP again", anchor,
                    """                    if md_fallback && !md_tcp_fallback() {
                        log::info!("Trying UDP registration with {host} again");
                        break;
                    }
""" + anchor)


def patch_rendezvous_boot_retry(overlay):
    """Right after boot the network is often not up when the service starts
    the host: the first registration attempt fails with whatever error the
    stack gives (network unreachable, DNS not ready, ...) and upstream then
    waits CONNECT_TIMEOUT (18 s) before trying again unless the error is
    10054/11001. Until this process has been online once, retry every 3 s,
    so the device shows up online seconds after the network does."""
    med = "src/rendezvous_mediator.rs"
    anchor = "const FAST_RETRY_TIMEOUT: u64 = 3_000;\n"
    overlay.literal(med, "MyDesk boot retry state", anchor,
                    anchor + "/// MyDesk: whether this process has registered with an ID server once.\n"
                    "static MD_EVER_ONLINE: AtomicBool = AtomicBool::new(false);\n")
    anchor = ("            Config::reset_online();\n"
              "            let timeout = *timeout.read().unwrap();\n")
    overlay.literal(med, "MyDesk boot retry: fast until first online", anchor,
                    """            if config::get_online_state() > 0 {
                MD_EVER_ONLINE.store(true, Ordering::SeqCst);
            }
            Config::reset_online();
            let timeout = *timeout.read().unwrap();
            let timeout = if MD_EVER_ONLINE.load(Ordering::SeqCst) {
                timeout
            } else {
                timeout.min(FAST_RETRY_TIMEOUT)
            };
""")


def patch_windows_tray_preload(overlay):
    """UU Remote runs its tray inside the main program, which starts hidden at
    logon (Run key `GameViewer.exe --auto-run`). Here the main window process
    hosts the tray as well (custom/windows_tray.rs); `--tray` only makes sure
    a main window runs, starting it hidden (`<scheme>md-tray/background`,
    flutter/lib/mydesk/tray_link.dart)."""
    tray = "src/tray.rs"
    anchor = "            let handler = std::thread::spawn(move || crate::start_server(true, false));\n"
    overlay.literal("src/core_main.rs", "macOS: the login's --server starts the main app hidden",
                    anchor,
                    "            // MyDesk: UU's login start (custom/macos_service_recovery.rs).\n"
                    "            if !crate::platform::macos::service_recovery::login_start() {\n"
                    "                return None;\n"
                    "            }\n"
                    + anchor,
                    previous="            // MyDesk: UU's `UURemote -startup` (custom/macos_service_recovery.rs).\n"
                    "            crate::platform::macos::service_recovery::preload_main_app();\n"
                    + anchor)
    runner = "flutter/windows/runner/main.cpp"
    old = "        ::ShowWindow(hwnd, SW_NORMAL);\n        ::SetForegroundWindow(hwnd);\n"
    overlay.literal(runner, "Show the hidden main window in its last state", old,
                    "        // MYDESK: the main window stays resident hidden; show it as it\n"
                    "        // was (maximized stays maximized), restore it if minimized.\n"
                    "        ::ShowWindow(hwnd, ::IsIconic(hwnd) ? SW_RESTORE : SW_SHOW);\n"
                    "        ::SetForegroundWindow(hwnd);\n")
    anchor = "    let mut event_loop = EventLoopBuilder::new().build();\n"
    overlay.literal(tray, "Tray event loop off the main thread (main window process)", anchor,
                    "    // MyDesk: on Windows the tray runs on a thread of the main window process.\n"
                    "    #[cfg(windows)]\n"
                    "    #[allow(unused_mut)]\n"
                    "    let mut event_loop = {\n"
                    "        use tao::platform::windows::EventLoopBuilderExtWindows;\n"
                    "        EventLoopBuilder::new().with_any_thread(true).build()\n"
                    "    };\n"
                    "    #[cfg(not(windows))]\n" + anchor)
    anchor = ("            // `allow_multiple_instances` in `flutter/windows/runner/main.cpp` allows only one instance without args.\n"
              "            crate::run_me::<&str>(vec![]).ok();\n")
    overlay.literal(tray, "Tray shows the resident main window directly", anchor,
                    "            // `allow_multiple_instances` in `flutter/windows/runner/main.cpp` allows only one instance without args.\n"
                    "            if !crate::platform::windows::md_tray::show_main_window() {\n"
                    "                crate::run_me::<&str>(vec![]).ok();\n"
                    "            }\n")
    ffi = "src/flutter_ffi.rs"
    anchor = "    start_option_status_sync(); // avoid multi calls\n"
    overlay.literal(ffi, "Main window process hosts the tray", anchor,
                    anchor + "    #[cfg(windows)]\n"
                    "    crate::platform::windows::md_tray::host_tray_in_main();\n")
    core = "src/core_main.rs"
    anchor = '        } else if args[0] == "--tray" {\n'
    tray_delegate = ("            #[cfg(windows)]\n"
                     "            if crate::platform::windows::md_tray::delegate_tray_to_main() {\n"
                     "                return None;\n"
                     "            }\n")
    tray_gate = ("            #[cfg(windows)]\n"
                 "            if crate::platform::windows::md_tray::auto_run_disabled(&args) {\n"
                 "                return None;\n"
                 "            }\n")
    overlay.literal(core, "--tray starts the hidden main window that hosts the tray", anchor,
                    anchor + tray_gate + tray_delegate,
                    previous=anchor + tray_delegate)
    anchor = ("            && crate::platform::is_cur_exe_the_installed();\n"
              "        if should_check_start_tray && !crate::check_process(\"--tray\", true) {\n")
    overlay.literal(core, "Opening the app spawns no tray process on Windows", anchor,
                    "            && crate::platform::is_cur_exe_the_installed()\n"
                    "            && !crate::platform::windows::md_tray::MAIN_HOSTS_TRAY;\n"
                    "        if should_check_start_tray && !crate::check_process(\"--tray\", true) {\n")


def patch_windows_autostart(overlay):
    """UU Remote's start-up (its 4.50 NSIS script): the service has failure
    actions and the RpcSs/Tcpip/NDIS/AFD dependencies, and the program starts
    at logon from HKLM\...\Run instead of a Startup-folder shortcut
    (custom/windows_autostart.rs)."""
    windows = "src/platform/windows.rs"
    anchor = "fn service_main(arguments: Vec<OsString>) {\n"
    overlay.literal(windows, "MyDesk autostart module", anchor,
                    'mod md_autostart {\n'
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/windows_autostart.rs"));\n'
                    '}\n\n' + anchor)
    anchor = ("    // Tell the system that the service is running now\n"
              "    status_handle.set_service_status(next_status)?;\n")
    overlay.literal(windows, "Service sets its recovery and tray autostart", anchor,
                    anchor + "    md_autostart::on_service_start();\n")
    run = '\\"HKLM\\\\SOFTWARE\\\\Microsoft\\\\Windows\\\\CurrentVersion\\\\Run\\"'
    startup = '\\"%PROGRAMDATA%\\\\Microsoft\\\\Windows\\\\Start Menu\\\\Programs\\\\Startup\\\\'
    for name, old in (
        ("install", 'copy /Y \\"{tmp_path}\\\\{app_name} Tray.lnk\\" ' + startup + '\\"\n'),
        ("start service", 'copy /Y \\"%RUSTDESK_OUTPUT_DIR%\\\\{app_name} Tray.lnk\\" ' + startup + '\\"\n'),
    ):
        def add_text(args):
            return (f'rem MyDesk: tray autostart from the Run key ({name})\n'
                    f'del /f /q {startup}{{app_name}} Tray.lnk\\" 2>nul\n'
                    f'reg add {run} /f /v \\"{{app_name}}\\" /t REG_SZ /d \\"\\\\\\"{{md_run_exe}}\\\\\\" {args}\\"\n')
        # `--auto-run` (UU's flag): only this start honours 开机自动启动.
        overlay.literal(windows, f"Tray autostart from the Run key ({name})", old,
                        add_text("--tray --auto-run"), previous=add_text("--tray"))
    anchor = "    let tray_shortcuts = if config::is_outgoing_only() {\n"
    overlay.literal(windows, "Run key value for install", anchor,
                    "    let md_run_exe = escape_nested_cmd_ampersands(&exe);\n" + anchor)
    anchor = ('    let filter = format!(" /FI \\"PID ne {}\\"", get_current_pid());\n'
              '    let script = format!(\n')
    overlay.literal(windows, "Run key value for start service", anchor,
                    "    let md_run_exe = escape_nested_cmd_ampersands(exe);\n" + anchor)
    old = (f'if exist {startup}{{app_name}} Tray.lnk\\" del /f /q {startup}{{app_name}} Tray.lnk\\"\n')
    overlay.literal(windows, "Remove the Run key with the tray shortcut", old,
                    old + f'reg delete {run} /f /v \\"{{app_name}}\\"\n', count=3)

    components = "res/msi/Package/Components/RustDesk.wxs"
    old = ('\t\t\t\t<Shortcut Id="App.StartupFolder.ShortcutTray" Name="!(loc.SC_Client_Tray)" '
           'Description="!(loc.SC_Client_Tray_Desc)" Target="[!App.exe]" Arguments="--tray" '
           'Icon="AppIcon" WorkingDirectory="INSTALLFOLDER_INNER" />\n'
           '\t\t\t\t<RegistryValue Root="HKCU" Key="Software\\$(var.Product)" '
           'Name="App.StartupFolder.ShortcutTray" Type="string" Value="1" KeyPath="yes" />\n')
    def msi_run(args):
        return ('\t\t\t\t<RegistryValue Root="HKLM" Key="Software\\Microsoft\\Windows\\CurrentVersion\\Run" '
                f'Name="$(var.Product)" Type="string" Value="&quot;[!App.exe]&quot; {args}" />\n'
                '\t\t\t\t<RemoveFile Id="App.StartupFolder.RemoveTrayShortcut" Name="!(loc.SC_Client_Tray).lnk" On="install" />\n'
                '\t\t\t\t<RegistryValue Root="HKCU" Key="Software\\$(var.Product)" '
                'Name="App.StartupFolder.RunTray" Type="string" Value="1" KeyPath="yes" />\n')
    overlay.literal(components, "MSI tray autostart from the Run key", old,
                    msi_run("--tray --auto-run"), previous=msi_run("--tray"))
    old = '\t\t\t<Component Id="App.StartupFolder.ShortcutTray" Guid="B1D1E2BB-E53E-E159-DB7C-744D5C726A8C" '
    overlay.literal(components, "MSI Run key component has its own GUID", old,
                    '\t\t\t<Component Id="App.StartupFolder.ShortcutTray" Guid="6F1C9A52-3D7E-4B8A-9E21-C4A7D0B5E913" ')


def patch_idle_pause(overlay):
    """空闲时暂停远控画面: each session remembers when this machine last sent
    input; flutter/lib/mydesk/remote/idle_pause.dart polls it and pauses the
    video (CaptureDisplays with nothing to capture: the peer unsubscribes
    every video service) until the user resumes."""
    iface = "src/ui_session_interface.rs"
    anchor = "#[derive(Clone, Default)]\npub struct Session<T: InvokeUiSession> {"
    overlay.literal(iface, "MyDesk idle pause input clock", anchor,
                    """/// MyDesk 空闲时暂停远控画面: when this machine last sent input, per session.
static MD_LAST_INPUT: std::sync::OnceLock<
    std::sync::Mutex<std::collections::HashMap<u64, std::time::Instant>>,
> = std::sync::OnceLock::new();

pub fn md_note_input(session: u64) {
    if let Ok(mut map) = MD_LAST_INPUT.get_or_init(Default::default).lock() {
        map.insert(session, std::time::Instant::now());
    }
}

/// Seconds since the last input; the clock starts at the first question.
pub fn md_idle_seconds(session: u64) -> u64 {
    MD_LAST_INPUT
        .get_or_init(Default::default)
        .lock()
        .map(|mut map| map.entry(session).or_insert_with(std::time::Instant::now).elapsed().as_secs())
        .unwrap_or(0)
}

""" + anchor)
    anchor = "    fn send(&self, data: Data) {\n"
    overlay.literal(iface, "MyDesk idle pause notes input", anchor,
                    anchor + """        if let Data::Message(msg) = &data {
            if matches!(
                msg.union,
                Some(
                    message::Union::KeyEvent(_)
                        | message::Union::MouseEvent(_)
                        | message::Union::PointerDeviceEvent(_)
                )
            ) {
                md_note_input(self.lc.read().unwrap().session_id);
            }
        }
""")
    ffi = "src/flutter_ffi.rs"
    anchor = '        let v = if key == "is_screenshot_supported" {'
    overlay.literal(ffi, "MyDesk idle seconds", anchor,
                    """        if key == "md-idle-seconds" {
            return Some(
                crate::ui_session_interface::md_idle_seconds(s.lc.read().unwrap().session_id)
                    .to_string(),
            );
        }
""" + anchor)
    flutter = "src/flutter.rs"
    anchor = "    pub fn session_switch_display(is_desktop: bool, session_id: SessionID, value: Vec<i32>) {"
    overlay.literal(flutter, "MyDesk resume paused video", anchor,
                    """    /// MyDesk 空闲时暂停远控画面: capture the session's displays again.
    pub fn md_resume_video(session_id: &SessionID) {
        for s in SESSIONS.read().unwrap().values() {
            let displays = s
                .ui_handler
                .session_handlers
                .read()
                .unwrap()
                .get(session_id)
                .map(|h| h.displays.iter().map(|d| *d as i32).collect::<Vec<i32>>());
            if let Some(displays) = displays {
                s.capture_displays(vec![], vec![], displays.clone());
                for display in displays {
                    s.refresh_video(display as _);
                }
                return;
            }
        }
    }

""" + anchor)
    # Remote screenshots go straight to the desktop (remote/screenshot.dart).
    model = "flutter/lib/models/model.dart"
    anchor = "        _handleScreenshot(evt, sessionId, peerId);\n"
    overlay.literal(model, "MyDesk screenshot to the desktop", anchor,
                    "        if (mdHandleScreenshot(evt, sessionId)) { // MYDESK_UI\n"
                    "          timerScreenshot?.cancel();\n"
                    "          timerScreenshot = null;\n"
                    "        } else {\n"
                    "  " + anchor +
                    "        }\n")
    anchor = "import 'package:uuid/uuid.dart';\n"
    overlay.literal(model, "MyDesk screenshot import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/remote/screenshot.dart'; // MYDESK_UI\n")


def patch_local_shortcuts(overlay):
    """UU 仅控制端响应的快捷键 (macOS controllers): see custom/local_shortcuts.rs."""
    keyboard = "src/keyboard.rs"
    anchor = "static KEYBOARD_HOOKED: AtomicBool = AtomicBool::new(false);"
    overlay.literal(keyboard, "MyDesk local-only shortcut module", anchor,
                    anchor + """
#[cfg(all(feature = "flutter", target_os = "macos"))]
mod md_local_shortcuts {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/local_shortcuts.rs"));
}""")
    anchor = ("            let res = if KEYBOARD_HOOKED.load(Ordering::SeqCst) {\n"
              "                client::process_event(&get_keyboard_mode(), &event, None);")
    overlay.literal(keyboard, "MyDesk local-only shortcuts go back to macOS", anchor,
                    """            // MYDESK: UU 仅控制端响应的快捷键.
            #[cfg(all(feature = "flutter", target_os = "macos"))]
            if KEYBOARD_HOOKED.load(Ordering::SeqCst) && md_local_shortcuts::passes(&event) {
                return Some(event);
            }

""" + anchor)


def patch_file_offer(overlay):
    """UU 把文件拖到这儿，即可发送给主控端: the controlled side drops files on
    its connection window; the controller pulls them over a file transfer
    connection (flutter/lib/mydesk/remote/remote_drop.dart)."""
    anchor = "    ChatMessage {\n        text: String,\n    },\n"
    overlay.literal("src/ipc.rs", "MyDesk file offer IPC", anchor,
                    anchor + "    MdFileOffer(String),\n")
    anchor = "// server mode send chat to peer\n"
    overlay.literal("src/ui_cm_interface.rs", "MyDesk file offer from the CM", anchor,
                    """/// MyDesk: offer files on this computer to the controller of `id`.
#[cfg(not(any(target_os = "ios")))]
pub fn md_file_offer(id: i32, offer: String) {
    let clients = CLIENTS.read().unwrap();
    if let Some(client) = clients.get(&id) {
        allow_err!(client.tx.send(Data::MdFileOffer(offer)));
    }
}

""" + anchor)
    anchor = ('    #[cfg(target_os = "windows")]\n'
              '    if _key == "install-printer" && crate::platform::is_win_10_or_greater() {\n')
    overlay.literal("src/flutter_ffi.rs", "MyDesk file offer bridge", anchor,
                    """    #[cfg(all(feature = "flutter", not(any(target_os = "android", target_os = "ios"))))]
    if _key == "md-file-offer" {
        #[derive(serde::Deserialize)]
        struct Offer {
            conn: i32,
            files: serde_json::Value,
        }
        match serde_json::from_str::<Offer>(&_value) {
            Ok(o) => crate::ui_cm_interface::md_file_offer(
                o.conn,
                serde_json::json!({ "files": o.files }).to_string(),
            ),
            Err(err) => log::warn!("Invalid file offer: {err}"),
        }
        return;
    }
""" + anchor)
    anchor = "                        ipc::Data::ChatMessage{text} => {\n"
    overlay.literal("src/server/connection.rs", "MyDesk file offer to the controller", anchor,
                    """                        ipc::Data::MdFileOffer(offer) => {
                            // Only to a controller allowed to transfer files.
                            if conn.file && offer.len() <= 256 * 1024 {
                                let mut misc = Misc::new();
                                misc.set_md_file_offer(offer);
                                let mut msg_out = Message::new();
                                msg_out.set_misc(misc);
                                conn.send(msg_out).await;
                            }
                        }
""" + anchor)
    anchor = "                    Some(misc::Union::ChatMessage(c)) => {\n"
    overlay.literal("src/client/io_loop.rs", "MyDesk file offer from the controlled side", anchor,
                    """                    Some(misc::Union::MdFileOffer(offer)) => {
                        if self.handler.is_default() {
                            self.handler.md_file_offer(&offer);
                        }
                    }
""" + anchor)
    anchor = "    fn on_voice_call_started(&self);\n"
    overlay.literal("src/ui_session_interface.rs", "MyDesk file offer UI hook", anchor,
                    "    fn md_file_offer(&self, _offer: &str) {}\n" + anchor)
    anchor = "    fn on_voice_call_started(&self) {\n"
    overlay.literal("src/flutter.rs", "MyDesk file offer event", anchor,
                    """    fn md_file_offer(&self, offer: &str) {
        self.push_event("md_file_offer", &[("offer", offer)], &[]);
    }

""" + anchor)
    model = "flutter/lib/models/model.dart"
    anchor = "      } else if (name == 'sync_peer_info') {"
    overlay.literal(model, "MyDesk file offer to the session", anchor,
                    """      } else if (name == 'md_file_offer') {
        mdFileOffers.add((parent.target, evt['offer'] as String? ?? ''));
""" + anchor)
    anchor = "import 'package:flutter/scheduler.dart';\n"
    overlay.literal(model, "MyDesk file offer import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/remote/file_offer.dart'; // MYDESK_UI\n")
    # 被控时拖拽文件显示发送浮窗: the connection manager drives the native
    # drag-to-send panel (custom/macos/MdDragOverlay.swift,
    # custom/windows/md_drag_overlay.cpp).
    main = "flutter/lib/main.dart"
    anchor = "  gFFI.serverModel.hideCm = hide;\n"
    overlay.literal(main, "MyDesk drag-to-send panel", anchor,
                    anchor + "  MdDragOverlay.start(gFFI.serverModel); // MYDESK_UI\n")
    anchor = "import 'package:flutter_hbb/desktop/pages/server_page.dart';\n"
    overlay.literal(main, "MyDesk drag-to-send panel import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/remote/drag_overlay.dart'; // MYDESK_UI\n")
    ipc = "src/ipc.rs"
    anchor = ('                    value = crate::audio_service::get_voice_call_input_device();\n'
              '                } else if name == "unlock-pin" {')
    overlay.literal(ipc, "MyDesk drag-to-send panel option", anchor,
                    '                    value = crate::audio_service::get_voice_call_input_device();\n'
                    '                } else if name == "md-drag-overlay" {\n'
                    '                    value = Some(Config::get_option(&name));\n'
                    '                } else if name == "unlock-pin" {')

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
    cc_update = ("fn cc_update_signer_check(cc_confirmed: Option<bool>) -> &'static str {\n"
                    "    if cc_confirmed.is_some() {\n"
                    '        include_str!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/verify-macos-update-signer.sh"))\n'
                    '    } else {\n        ""\n    }\n}\n\n'
                    "pub(crate) fn install_cc_update(\n"
                    "    path: &str, sha256: &str, size: u64, confirmed: bool,\n"
                    ") -> ResultType<()> {\n"
                    "    let verified = copy_and_verify_dmg_file(path, sha256, Some(size))?;\n"
                    "    let source = verified_dmg_update_source(&verified)?;\n"
                    "    if silent_update::try_dmg(verified_dmg_path(&verified)?, confirmed)? {\n"
                    "        silent_update::open_updated_app();\n"
                    "    } else {\n"
                    "        update_me_from_source_with_policy(source, Some(confirmed))?;\n"
                    "    }\n"
                    "    drop(verified);\n"
                    "    crate::updater::cc::cleanup_installed_download(Path::new(path));\n"
                    "    extern \"C\" { fn QuitCcUpdateGuiOnMainThread(); }\n"
                    "    unsafe { QuitCcUpdateGuiOnMainThread() };\n"
                    "    Ok(())\n}\n\nfn update_from_verified_dmg(")
    # The update's own quit never asks to pause the service (MdQuit).
    quit_update = "    extern \"C\" { fn QuitCcUpdateGuiOnMainThread(); }\n"
    cc_update_with_fallback = cc_update.replace(
        quit_update, "    service_recovery::mark_programmatic_quit(); // MYDESK\n" + quit_update)
    silent_only = cc_update_with_fallback.replace(
        '    let source = verified_dmg_update_source(&verified)?;\n'
        '    if silent_update::try_dmg(verified_dmg_path(&verified)?, confirmed)? {\n'
        '        silent_update::open_updated_app();\n'
        '    } else {\n'
        '        update_me_from_source_with_policy(source, Some(confirmed))?;\n'
        '    }\n',
        '    if !silent_update::try_dmg(verified_dmg_path(&verified)?, confirmed)? {\n'
        '        bail!("Silent macOS update is unavailable");\n'
        '    }\n'
        '    silent_update::open_updated_app();\n')
    handed_off = silent_only.replace('    silent_update::open_updated_app();\n', '').replace(
        "    service_recovery::mark_programmatic_quit(); // MYDESK\n"
        + quit_update + "    unsafe { QuitCcUpdateGuiOnMainThread() };\n    Ok(())",
        "    silent_update::finish_gui_update()",
    )
    # Silent first; the administrator prompt only when the service cannot take it.
    prompt_fallback = handed_off.replace(
        '    if !silent_update::try_dmg(verified_dmg_path(&verified)?, confirmed)? {\n'
        '        bail!("Silent macOS update is unavailable");\n'
        '    }\n',
        '    let source = verified_dmg_update_source(&verified)?;\n'
        '    if !silent_update::try_dmg(verified_dmg_path(&verified)?, confirmed)? {\n'
        '        update_me_from_source_with_policy(source, Some(confirmed))?;\n'
        '    }\n')
    assert prompt_fallback != handed_off
    guarded = prompt_fallback.replace(
        "    let source = verified_dmg_update_source(&verified)?;",
        "    let relaunch = silent_update::arm_gui_update()?;\n"
        "    let source = verified_dmg_update_source(&verified)?;",
    ).replace("silent_update::finish_gui_update()", "silent_update::finish_gui_update(relaunch)")
    overlay.literal(macos, "explicit macOS release update", "fn update_from_verified_dmg(",
                    guarded, previous=(prompt_fallback, handed_off, silent_only, cc_update_with_fallback, cc_update))
    authorization = 'extern "C" bool MacCheckAdminAuthorization() {'
    overlay.literal("src/platform/macos.mm", "remove the superseded AppKit update exit", authorization,
                    authorization, previous=(
                        'extern "C" void QuitCcUpdateGuiOnMainThread() {\n'
                        '    dispatch_async(dispatch_get_main_queue(), ^{ [NSApp terminate:nil]; });\n'
                        '}\n\n' + authorization
                    ))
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
    # install_cc_update owns the GUI restart after cleanup on both install paths.
    overlay.literal(macos, "defer standalone relaunch to the CC update caller",
                    "        if crate::common::is_server_running() {",
                    "        if cc_confirmed.is_none() && crate::common::is_server_running() {")
    open_updated = '    match Command::new("open")\n        .arg("-n")'
    overlay.literal(macos, "skip legacy relaunch for CC in-app updates", open_updated,
                    "    if cc_confirmed.is_some() {\n"
                    "        return Ok(());\n"
                    "    }\n" + open_updated)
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
    # v1 polled once a second; the update path waits on stop and start, so
    # poll every 100 ms (same 30 s budget) to relaunch the new build sooner.
    service_wait_v1 = """static bool ChangeCcUpdateService(LPCWSTR name, LPCWSTR binary, LPCWSTR display, bool start)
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

UINT __stdcall CreateStartService(__in MSIHANDLE hInstall)"""
    service_wait = service_wait_v1.replace(
        "    for (int attempt = 0; attempt < 30; ++attempt) {",
        "    for (int attempt = 0; attempt < 300; ++attempt) {").replace(
        "        Sleep(1000);\n    }\n    WcaLog(LOGMSG_STANDARD, \"Timed out waiting for CC update service",
        "        Sleep(100);\n    }\n    WcaLog(LOGMSG_STANDARD, \"Timed out waiting for CC update service")
    assert service_wait != service_wait_v1
    overlay.literal(actions, "synchronous MSI updater service action",
                    "UINT __stdcall CreateStartService(__in MSIHANDLE hInstall)",
                    service_wait, previous=service_wait_v1)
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


HELP_URL = "https://github.com/RoaycL/CC-Remote/blob/mydesk/custom/HELP.md"
ISSUES_URL = "https://github.com/RoaycL/CC-Remote/issues"


def patch_windows_tray(overlay, brand):
    """UU Remote's tray on Windows: 显示主界面 / 安全锁定 / 检查更新 / 退出.
    退出 stops the service for this run instead of removing it
    (custom/windows_tray.rs). macOS uses the service's status item. On both
    platforms, lock and updates use the main window's md-tray links."""
    windows = "src/platform/windows.rs"
    anchor = "#[inline]\npub fn is_self_service_running() -> bool {\n"
    overlay.literal(windows, "MyDesk tray actions module", anchor,
                    'pub(crate) mod md_tray {\n'
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/windows_tray.rs"));\n'
                    '}\n\n' + anchor)
    tray = "src/tray.rs"
    old_menu = (
        '    let quit_i = if !hide_stop_service {\n'
        '        Some(MenuItem::new(translate("Stop service".to_owned()), true, None))\n'
        '    } else {\n'
        '        None\n'
        '    };\n'
        '    let open_i = MenuItem::new(translate("Open".to_owned()), true, None);\n'
        '    if let Some(quit_i) = &quit_i {\n'
        '        tray_menu.append_items(&[&open_i, quit_i]).ok();\n'
        '    } else {\n'
        '        tray_menu.append_items(&[&open_i]).ok();\n'
        '    }\n')
    uu_menu = (
        '    // MYDESK_UI: UU Remote\'s tray on Windows; 退出 ends this run only.\n'
        '    #[cfg(windows)]\n'
        '    let quit_i = if !hide_stop_service {\n'
        '        Some(MenuItem::new(translate("Quit".to_owned()), true, None))\n'
        '    } else {\n'
        '        None\n'
        '    };\n'
        '    #[cfg(not(windows))]\n'
        '    let quit_i = if !hide_stop_service {\n'
        '        Some(MenuItem::new(translate("Stop service".to_owned()), true, None))\n'
        '    } else {\n'
        '        None\n'
        '    };\n'
        '    #[cfg(windows)]\n'
        '    let open_i = MenuItem::new(translate("Show main window".to_owned()), true, None);\n'
        '    #[cfg(not(windows))]\n'
        '    let open_i = MenuItem::new(translate("Open".to_owned()), true, None);\n'
        '    #[cfg(windows)]\n'
        '    let lock_i = MenuItem::new(translate("Lock now".to_owned()), true, None);\n'
        '    #[cfg(windows)]\n'
        '    let update_i = MenuItem::new(translate("Check for updates".to_owned()), true, None);\n'
        '    #[cfg(windows)]\n'
        '    {\n'
        '        tray_menu.append_items(&[&open_i, &lock_i, &update_i]).ok();\n'
        '        if let Some(quit_i) = &quit_i {\n'
        '            let separator = tray_icon::menu::PredefinedMenuItem::separator();\n'
        '            tray_menu.append_items(&[&separator, quit_i]).ok();\n'
        '        }\n'
        '    }\n'
        '    #[cfg(not(windows))]\n'
        '    if let Some(quit_i) = &quit_i {\n'
        '        tray_menu.append_items(&[&open_i, quit_i]).ok();\n'
        '    } else {\n'
        '        tray_menu.append_items(&[&open_i]).ok();\n'
        '    }\n')
    # macOS: 退出 too (the tray is the --server agent; see tray_quit).
    mac_menu = uu_menu.replace(
        '    #[cfg(windows)]\n    let quit_i', '    #[cfg(any(windows, target_os = "macos"))]\n    let quit_i', 1
    ).replace(
        '    #[cfg(not(windows))]\n    let quit_i', '    #[cfg(not(any(windows, target_os = "macos")))]\n    let quit_i', 1)
    assert mac_menu.count('target_os = "macos"') == 2
    mac_help_items = (
        '    #[cfg(target_os = "macos")]\n'
        '    let guide_i = MenuItem::new(translate("User guide".to_owned()), true, None);\n'
        '    #[cfg(target_os = "macos")]\n'
        '    let feedback_i = MenuItem::new(translate("Report a problem".to_owned()), true, None);\n'
    )
    mac_help_menu = (
        '        #[cfg(target_os = "macos")]\n'
        '        {\n'
        '            tray_menu.append_items(&[&open_i, &lock_i]).ok();\n'
        '            if let Ok(help) = tray_icon::menu::Submenu::with_items(\n'
        '                translate("Help and feedback".to_owned()),\n'
        '                true,\n'
        '                &[&guide_i, &feedback_i],\n'
        '            ) {\n'
        '                tray_menu.append(&help).ok();\n'
        '            }\n'
        '        }\n'
    )
    uu_mac_menu = (
        '    // MYDESK_UI: UU Remote\'s tray on Windows and macOS; 退出 ends this run only.\n'
        '    #[cfg(any(windows, target_os = "macos"))]\n'
        '    let quit_i = if !hide_stop_service {\n'
        '        #[cfg(target_os = "macos")]\n'
        '        let accelerator = Some(tray_icon::menu::accelerator::Accelerator::new(\n'
        '            Some(tray_icon::menu::accelerator::Modifiers::SUPER),\n'
        '            tray_icon::menu::accelerator::Code::KeyQ,\n'
        '        ));\n'
        '        #[cfg(windows)]\n'
        '        let accelerator = None;\n'
        '        Some(MenuItem::new(translate("Quit".to_owned()), true, accelerator))\n'
        '    } else {\n'
        '        None\n'
        '    };\n'
        '    #[cfg(not(any(windows, target_os = "macos")))]\n'
        '    let quit_i = if !hide_stop_service {\n'
        '        Some(MenuItem::new(translate("Stop service".to_owned()), true, None))\n'
        '    } else {\n'
        '        None\n'
        '    };\n'
        '    #[cfg(any(windows, target_os = "macos"))]\n'
        '    let open_i = MenuItem::new(translate("Show main window".to_owned()), true, None);\n'
        '    #[cfg(not(any(windows, target_os = "macos")))]\n'
        '    let open_i = MenuItem::new(translate("Open".to_owned()), true, None);\n'
        '    #[cfg(any(windows, target_os = "macos"))]\n'
        '    let lock_i = MenuItem::new(translate("Lock now".to_owned()), true, None);\n'
        '    #[cfg(windows)]\n'
        '    let update_i = MenuItem::new(translate("Check for updates".to_owned()), true, None);\n'
        + mac_help_items +
        '    #[cfg(any(windows, target_os = "macos"))]\n'
        '    {\n'
        '        #[cfg(windows)]\n'
        '        tray_menu.append_items(&[&open_i, &lock_i, &update_i]).ok();\n'
        + mac_help_menu +
        '        if let Some(quit_i) = &quit_i {\n'
        '            let separator = tray_icon::menu::PredefinedMenuItem::separator();\n'
        '            tray_menu.append_items(&[&separator, quit_i]).ok();\n'
        '        }\n'
        '    }\n'
        '    #[cfg(not(any(windows, target_os = "macos")))]\n'
        '    if let Some(quit_i) = &quit_i {\n'
        '        tray_menu.append_items(&[&open_i, quit_i]).ok();\n'
        '    } else {\n'
        '        tray_menu.append_items(&[&open_i]).ok();\n'
        '    }\n')
    mac_status_items = '''    #[cfg(target_os = "macos")]
    let status_i = tray_icon::menu::IconMenuItem::new("", false, None, None);
    #[cfg(target_os = "macos")]
    let sessions_i = MenuItem::new("", false, None);
    #[cfg(target_os = "macos")]
    let status_dot = md_mac_tray_status_dot()?;
    #[cfg(target_os = "macos")]
    let mut last_status = None;
    #[cfg(target_os = "macos")]
    let update_i = MenuItem::new(
        format!("{}…", translate("Check for updates".to_owned())),
        cfg!(feature = "flutter"),
        None,
    );
'''
    mac_status_menu = '''        #[cfg(target_os = "macos")]
        {
            use tray_icon::menu::{
                accelerator::{Accelerator, Code, Modifiers},
                PredefinedMenuItem,
            };

            md_mac_tray_size(&tray_menu);
            if crate::is_server() {
                tray_menu.append_items(&[&status_i, &sessions_i, &PredefinedMenuItem::separator()])?;
            }
            open_i.set_text(format!("{} {MD_MAC_TRAY_NAME}", translate("Open".to_owned())));
            lock_i.set_accelerator(Some(Accelerator::new(
                Some(Modifiers::CONTROL | Modifiers::ALT),
                Code::KeyL,
            )))?;
            tray_menu.append_items(&[&open_i, &lock_i, &update_i])?;
            if let Some(quit_i) = &quit_i {
                quit_i.set_text(format!("{} {MD_MAC_TRAY_NAME}", translate("Quit".to_owned())));
            }
        }
'''
    frame_menu = uu_mac_menu.replace(mac_help_items, mac_status_items, 1).replace(
        mac_help_menu, mac_status_menu, 1)
    overlay.literal(tray, "UU tray menu on Windows and macOS", old_menu, frame_menu,
                    previous=(uu_menu, mac_menu, uu_mac_menu))
    begin, end = "// MYDESK_MAC_TRAY_MENU_BEGIN", "// MYDESK_MAC_TRAY_MENU_END"
    display_name = json.dumps(brand["display_name"], ensure_ascii=False)
    overlay.block(
        tray, "macOS service status menu helpers",
        "fn make_tray() -> hbb_common::ResultType<()> {\n",
        begin + '\n#[cfg(target_os = "macos")]\n'
        f"const MD_MAC_TRAY_NAME: &str = {display_name};\n\n"
        + '''#[cfg(target_os = "macos")]
fn md_mac_tray_size(menu: &tray_icon::menu::Menu) {
    use objc::{msg_send, sel, sel_impl};
    use tray_icon::menu::ContextMenu;

    // The menu owns this NSMenu, and the tray is initialized on the main thread.
    let ns_menu = menu.ns_menu().cast::<objc::runtime::Object>();
    unsafe {
        let () = msg_send![ns_menu, setMinimumWidth: 260.0_f64];
    }
}

#[cfg(target_os = "macos")]
fn md_mac_tray_status_dot() -> hbb_common::ResultType<tray_icon::menu::Icon> {
    use hbb_common::anyhow::Context;

    // Muda scales menu icons to 18 points. The inset leaves an 8-point dot.
    const SIZE: u32 = 36;
    let image = image::RgbaImage::from_fn(SIZE, SIZE, |x, y| {
        let x = x as f32 - 17.5;
        let y = y as f32 - 17.5;
        let edge = (8.5 - x.hypot(y)).clamp(0.0, 1.0);
        image::Rgba([22, 130, 93, (edge * 255.0) as u8])
    });
    tray_icon::menu::Icon::from_rgba(image.into_raw(), SIZE, SIZE)
        .context("Failed to create the macOS tray status dot")
}

#[cfg(target_os = "macos")]
fn md_mac_tray_status() -> (bool, usize) {
    use crate::server::{AuthConnType, AUTHED_CONNS};
    use hbb_common::config::Config;

    let running = crate::common::is_server_running() && !Config::get_bool_option("stop-service");
    let sessions = AUTHED_CONNS
        .lock()
        .unwrap()
        .iter()
        .filter(|conn| conn.conn_type == AuthConnType::Remote)
        .count();
    (running, sessions)
}

''' + end + "\n",
        begin, end,
    )
    # WinUI rewrites the menu-event dispatch after this point.
    anchor = "                CFRunLoopWakeUp(rl);\n            }\n        }\n\n"
    overlay.literal(tray, "macOS tray status from the server agent", anchor,
                    anchor + '''        #[cfg(target_os = "macos")]
        if crate::is_server() && _tray_icon.lock().unwrap().is_some() {
            let (running, sessions) = md_mac_tray_status();
            if last_status != Some((running, sessions)) {
                let status = if running {
                    "Service is running"
                } else {
                    "Service is not running"
                };
                status_i.set_text(translate(status.to_owned()));
                status_i.set_icon(running.then(|| status_dot.clone()));
                sessions_i.set_text(translate(format!("{{{sessions}}} sessions")));
                last_status = Some((running, sessions));
            }
        }
''')
    old_quit = (
        '                    if !crate::platform::uninstall_service(false, false) {\n'
        '                        *control_flow = ControlFlow::Exit;\n'
        '                    }\n')
    win_quit = (
        '                    #[cfg(windows)]\n'
        '                    if crate::platform::windows::md_tray::quit_for_now() {\n'
        '                        *control_flow = ControlFlow::Exit;\n'
        '                        return;\n'
        '                    }\n')
    mac_quit_v1 = (
        '                    #[cfg(target_os = "macos")]\n'
        '                    crate::platform::macos::service_recovery::tray_quit();\n')
    # UU Remote asks first: 退出后将无法远控此设备，是否继续退出？
    mac_quit = (
        '                    #[cfg(target_os = "macos")]\n'
        '                    if crate::platform::macos::service_recovery::md_confirm_quit() {\n'
        '                        crate::platform::macos::service_recovery::tray_quit();\n'
        '                    }\n')
    other_quit = '                    #[cfg(not(any(windows, target_os = "macos")))]\n' + old_quit
    overlay.literal(tray, "tray quit ends this run on Windows and macOS", old_quit,
                    win_quit + mac_quit + other_quit,
                    previous=(win_quit + mac_quit_v1 + other_quit,
                              win_quit + '                    #[cfg(not(windows))]\n' + old_quit))
    old_open = (
        '                } else if event.id == open_i.id() {\n'
        '                    open_func();\n'
        '                }\n'
        '            } else if event.id == open_i.id() {\n'
        '                open_func();\n'
        '            }\n')
    windows_actions = (
        '            #[cfg(windows)]\n'
        '            if event.id == lock_i.id() {\n'
        '                crate::platform::windows::md_tray::send_action("lock");\n'
        '            } else if event.id == update_i.id() {\n'
        '                crate::platform::windows::md_tray::send_action("update");\n'
        '            }\n'
    )
    mac_help_actions = (
        '            // MyDesk: 安全锁定 goes to the main window like on Windows\n'
        '            // (tray_link.dart); 帮助与反馈 opens the pages in the browser.\n'
        '            #[cfg(target_os = "macos")]\n'
        '            if event.id == lock_i.id() {\n'
        '                let url = format!("{}md-tray/lock", crate::get_uri_prefix());\n'
        '                std::thread::spawn(move || crate::handle_url_scheme(url));\n'
        '            } else if event.id == guide_i.id() || event.id == feedback_i.id() {\n'
        '                let url = if event.id == guide_i.id() {\n'
        f'                    "{HELP_URL}"\n'
        '                } else {\n'
        f'                    "{ISSUES_URL}"\n'
        '                };\n'
        '                let _ = std::process::Command::new("open").arg(url).spawn();\n'
        '            }\n'
    )
    mac_actions = '''            #[cfg(target_os = "macos")]
            {
                let action = if event.id == lock_i.id() {
                    Some("lock")
                } else if event.id == update_i.id() {
                    Some("update")
                } else {
                    None
                };
                if let Some(action) = action {
                    let url = format!("{}md-tray/{action}", crate::get_uri_prefix());
                    std::thread::spawn(move || crate::handle_url_scheme(url));
                }
            }
'''
    overlay.literal(tray, "tray lock and update actions on Windows and macOS",
                    old_open, old_open + windows_actions + mac_actions,
                    previous=(old_open + windows_actions,
                              old_open + windows_actions + mac_help_actions))
    core = "src/core_main.rs"
    anchor = ("        #[cfg(target_os = \"windows\")]\n"
              "        let should_check_start_tray = crate::platform::is_self_service_running()\n")
    resume = ("        // MYDESK: opening the app again undoes the tray's 退出.\n"
              "        #[cfg(target_os = \"windows\")]\n")
    overlay.literal(core, "Resume remote control on Windows launch", anchor,
        resume + "        crate::platform::windows::md_tray::resume_hosting();\n" + anchor,
        previous=resume + "        crate::platform::windows::md_tray::start_stopped_service();\n" + anchor)
    ipc = "src/ipc.rs"
    anchor = "    OnlineStatus(Option<(i64, bool)>),"
    # Run after the macOS recovery patch, whose first line is the same anchor.
    overlay.literal(ipc, "Windows service hosting control", anchor,
                    '    #[cfg(windows)]\n    MyDeskHostPause(bool),\n'
                    '    #[cfg(windows)]\n    MyDeskHostPauseReply(bool),\n' + anchor)
    anchor = '    let mut stored_usid = None;'
    overlay.literal(windows, "Track tray pause in the Windows service", anchor,
                    '    let mut host_paused = false;\n' + anchor)
    anchor = '        if !sids.contains(&session_id) || !is_share_rdp() {'
    overlay.literal(windows, "Skip session migration while hosting is paused", anchor,
                    '        if !host_paused && (!sids.contains(&session_id) || !is_share_rdp()) {')
    anchor = '                            ipc::Data::SAS => {'
    overlay.literal(windows, "Pause and resume the authorized Windows worker", anchor,
                    '''                            ipc::Data::MyDeskHostPause(pause) => {
                                let ok = if pause == host_paused {
                                    true
                                } else if pause {
                                    if md_tray::stop_host(h_process).await {
                                        if !h_process.is_null() {
                                            unsafe { CloseHandle(h_process) };
                                            h_process = NULL;
                                        }
                                        host_paused = true;
                                        true
                                    } else {
                                        false
                                    }
                                } else if let Some(target) = expected_active_session_id {
                                    match launch_server(target, false).await {
                                        Ok(process) if !process.is_null() => {
                                            h_process = process;
                                            session_id = target;
                                            stored_usid = None;
                                            host_paused = false;
                                            true
                                        }
                                        Ok(_) => false,
                                        Err(err) => {
                                            log::warn!("Could not resume remote control: {err:#}");
                                            false
                                        }
                                    }
                                } else {
                                    false
                                };
                                if let Err(err) = stream.send(&ipc::Data::MyDeskHostPauseReply(ok)).await {
                                    log::trace!("Could not acknowledge tray hosting change: {err}");
                                }
                            }
''' + anchor)
    anchor = '                            ipc::Data::UserSid(usid) => {'
    overlay.literal(windows, "Skip explicit session migration while hosting is paused",
                    anchor, '                            ipc::Data::UserSid(usid) if !host_paused => {')
    anchor = '            Err(_) => {\n                // timeout\n                unsafe {'
    overlay.literal(windows, "Skip worker restart while hosting is paused", anchor,
                    '            Err(_) if host_paused => {}\n' + anchor)
    anchor = "            hbb_common::config::PeerConfig::preload_peers();"
    overlay.literal(core, "Let the installed Windows service own hosting during reopen",
                    anchor, anchor + '\n            no_server |= crate::platform::is_self_service_running()'
                    '\n                && crate::platform::is_cur_exe_the_installed();')
    for path, rows in (
        ("src/lang/cn.rs", ('("Show main window", "显示主界面"),', '("Lock now", "安全锁定"),',
                            '("Check for updates", "检查更新"),',
                            '("Help and feedback", "帮助与反馈"),', '("User guide", "使用帮助"),',
                            '("Report a problem", "问题反馈"),')),
        ("src/lang/tw.rs", ('("Show main window", "顯示主介面"),', '("Lock now", "安全鎖定"),',
                            '("Check for updates", "檢查更新"),',
                            '("Help and feedback", "說明與回饋"),', '("User guide", "使用說明"),',
                            '("Report a problem", "問題回饋"),')),
    ):
        stop = '("Stop service", "停止服务"),' if path.endswith("cn.rs") else '("Stop service", "停止服務"),'
        overlay.literal(path, "UU tray menu strings", "        " + stop + "\n",
                        "        " + stop + "\n" + "".join("        " + r + "\n" for r in rows))
    common = "flutter/lib/common.dart"
    anchor = ("  List<String>? args;\n"
              "  if (cmdArgs != null && cmdArgs.isNotEmpty) {\n"
              "    args = cmdArgs;\n")
    overlay.literal(common, "tray action links", anchor,
        "  if (mdHandleTrayLink(uri?.toString() ?? uriString ?? // MYDESK_UI\n"
        "      ((cmdArgs?.isNotEmpty ?? false) ? cmdArgs!.first : null))) {\n"
        "    return true;\n"
        "  }\n" + anchor)
    anchor = "import 'package:uni_links/uni_links.dart';\n"
    overlay.literal(common, "tray action links import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/tray_link.dart' show mdHandleTrayLink; // MYDESK_UI\n")
    # A fresh main window started by a tray action shows itself (upstream
    # hides it after a handled link).
    main = "flutter/lib/main.dart"
    anchor = "import 'package:flutter_hbb/utils/multi_window_manager.dart';\n"
    overlay.literal(main, "tray link startup import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/tray_link.dart' show mdHandleTrayLink; // MYDESK_UI\n")
    anchor = ("    final handledByUniLinks = await initUniLinks();\n"
              '    debugPrint("handled by uni links: $handledByUniLinks");\n'
              "    if (handledByUniLinks || handleUriLink(cmdArgs: kBootArgs)) {\n")
    previous = (
        "    final handledTrayLink = kBootArgs.isNotEmpty && // MYDESK_UI\n"
        "        mdHandleTrayLink(kBootArgs.first, showWindow: false);\n"
        "    final handledByUniLinks = !handledTrayLink && await initUniLinks();\n"
        '    debugPrint("handled by uni links: $handledByUniLinks");\n'
        "    if (!handledTrayLink &&\n"
        "        (handledByUniLinks || handleUriLink(cmdArgs: kBootArgs))) {\n")
    overlay.literal(main, "show the main window on a cold tray link", anchor,
        """    final launchArgs = kBootArgs;
    kBootArgs = [];
    final handledTrayLink = launchArgs.isNotEmpty && // MYDESK_UI
        mdHandleTrayLink(launchArgs.first, showWindow: false);
    final onLaunchError = _MdSessionBootstrap.legacyLaunchFailure;
    final handledByUniLinks = !handledTrayLink &&
        await initUniLinks(onDesktopLaunchError: onLaunchError);
    debugPrint("handled by uni links: $handledByUniLinks");
    if (!handledTrayLink &&
        (handledByUniLinks || handleUriLink(
          cmdArgs: launchArgs, onDesktopLaunchError: onLaunchError,
        ))) {
""", previous=previous)

    patch_windows_figma_tray(overlay)


def patch_windows_figma_tray(overlay):
    tray = "src/tray.rs"
    winui = '#[cfg(all(windows, feature = "flutter"))]'
    win32 = '#[cfg(all(windows, not(feature = "flutter")))]'
    legacy = '#[cfg(not(all(windows, feature = "flutter")))]'
    for item in ("use crate::ipc::Data;", "use std::time::Duration;"):
        overlay.literal(tray, "Win32 tray poller " + item, "#[cfg(windows)]\n" + item,
                        win32 + "\n" + item)
    anchor = "    let tooltip = |count: usize| {\n"
    overlay.literal(tray, "tray status label ownership", anchor,
                    f"""    {winui}
    let mut windows_menu = crate::platform::windows::md_tray::winui_menu::TrayMenu::new(
        &tray_menu, &open_i, &lock_i, &update_i, quit_i.as_ref(),
    );
    {legacy}
""" + anchor)
    anchor = "    let (ipc_sender, ipc_receiver) = std::sync::mpsc::channel::<Data>();"
    overlay.literal(tray, "tray poll channel", anchor,
                    "    let (ipc_sender, ipc_receiver) = std::sync::mpsc::channel();")
    anchor = """                .with_menu(Box::new(tray_menu.clone()))
                .with_tooltip(tooltip(0))
                .with_icon(icon.clone());"""
    overlay.literal(tray, "use the WinUI tray menu when available", anchor,
                    f"""                .with_icon(icon.clone());
            {legacy}
            {{
                builder = builder.with_menu(Box::new(tray_menu.clone())).with_tooltip(tooltip(0));
            }}
            {winui}
            {{
                builder = builder.with_tooltip(windows_menu.tooltip());
            }}""")
    anchor = "        if let Ok(event) = menu_channel.try_recv() {\n"
    overlay.literal(tray, "route both tray menus through the existing commands", anchor,
                    f"""        let event = menu_channel.try_recv().ok();
        {winui}
        let event = event.or_else(|| {{
            let tray = _tray_icon.lock().unwrap().clone();
            windows_menu.take_action(tray.as_ref())
        }});
        if let Some(event) = event {{
""")
    anchor = """                    button_state,
                    ..
                } => {
                    if button == tray_icon::MouseButton::Left"""
    overlay.literal(tray, "show the tray menu at the notification area", anchor,
                    f"""                    button_state,
                    position: _position,
                    ..
                }} => {{
                    {winui}
                    if button == tray_icon::MouseButton::Right
                        && button_state == tray_icon::MouseButtonState::Down
                    {{
                        let tray = _tray_icon.lock().unwrap().clone();
                        if let Some(tray) = tray {{
                            windows_menu.show(&tray, _position.x as i32, _position.y as i32);
                        }}
                    }}
                    if button == tray_icon::MouseButton::Left""")
    anchor = "        #[cfg(windows)]\n        if let Ok(data) = ipc_receiver.try_recv() {\n"
    overlay.literal(tray, "tray display uses the authorized count", anchor,
                    f"""        {winui}
        if let Ok(mut count) = ipc_receiver.try_recv() {{
            while let Ok(latest) = ipc_receiver.try_recv() {{
                count = latest;
            }}
            windows_menu.set_count(count);
            if let Some(tray) = _tray_icon.lock().unwrap().as_ref() {{
                if let Err(err) = tray.set_tooltip(Some(windows_menu.tooltip())) {{
                    log::trace!("Could not update the tray tooltip: {{err}}");
                }}
            }}
        }}
        {win32}
        if let Ok(data) = ipc_receiver.try_recv() {{
""")
    anchor = '#[cfg(windows)]\n#[tokio::main(flavor = "current_thread")]\nasync fn start_query_session_count'
    overlay.literal(tray, "use the authorized snapshot on Windows Flutter builds", anchor,
                    f"""{winui}
#[tokio::main(flavor = "current_thread")]
async fn start_query_session_count(sender: std::sync::mpsc::Sender<Option<usize>>) {{
    crate::platform::windows::md_tray::winui_menu::watch_authorized_sessions(sender).await;
}}

{win32}
#[tokio::main(flavor = "current_thread")]
async fn start_query_session_count""")

def patch_macos_appearance(overlay):
    common = "flutter/lib/common.dart"
    anchor = ("  static ThemeMode getThemeModePreference() {\n"
              "    return themeModeFromString(bind.mainGetLocalOption(key: kCommConfKeyTheme));\n")
    overlay.literal(common, "macOS appearance preference", anchor,
                    "  static bool _macDarkSupported = true;\n"
                    "\n"
                    "  static ThemeMode getThemeModePreference() {\n"
                    "    if (isMacOS && !_macDarkSupported) return ThemeMode.light;\n"
                    "    return themeModeFromString(bind.mainGetLocalOption(key: kCommConfKeyTheme));\n",
                    previous=(
                        "  static ThemeMode getThemeModePreference() {\n"
                        "    if (isMacOS) return ThemeMode.light; // MYDESK_UI: light only for now\n"
                        "    return themeModeFromString(bind.mainGetLocalOption(key: kCommConfKeyTheme));\n",
                        "  static bool _macDarkSupported = true;\n"
                        "  static bool get _macForceLight => isMacOS &&\n"
                        "      (!_macDarkSupported || bind.mainGetLocalOption(key: 'md-dark-mode') != 'Y');\n\n"
                        "  static ThemeMode getThemeModePreference() {\n"
                        "    if (_macForceLight) return ThemeMode.light;\n"
                        "    return themeModeFromString(bind.mainGetLocalOption(key: kCommConfKeyTheme));\n",
                    ))
    anchor = ("  static Future<void> changeDarkMode(ThemeMode mode) async {\n"
              "    Get.changeThemeMode(mode);\n")
    overlay.literal(common, "apply the stored macOS appearance in each Flutter engine", anchor,
                    """  static Future<void> changeDarkMode(ThemeMode mode) async {
    if (isMacOS) {
      final main = desktopType == DesktopType.main;
      if (main) {
        await bind.mainSetLocalOption(key: kCommConfKeyTheme, value: mode.name);
        mode = themeModeFromString(bind.mainGetLocalOption(key: kCommConfKeyTheme));
      }
      await updateSystemWindowTheme(mode);
      final effective = _macDarkSupported ? mode : ThemeMode.light;
      Get.changeThemeMode(effective);
      if (main) await bind.mainChangeTheme(dark: effective.name);
      return;
    }
    Get.changeThemeMode(mode);
""", previous="  static Future<void> changeDarkMode(ThemeMode mode) async {\n"
                    "    final effective = _macForceLight ? ThemeMode.light : mode;\n"
                    "    Get.changeThemeMode(effective);\n"
                    "    if (isMacOS) await updateSystemWindowTheme(effective);\n")
    anchor = "      // Synchronize the window theme of the system.\n      updateSystemWindowTheme();\n"
    overlay.literal(common, "retain the legacy window theme path", "      if (!isMacOS) updateSystemWindowTheme();\n",
                    anchor)
    anchor = ("  static ThemeMode currentThemeMode() {\n"
              "    final preference = getThemeModePreference();\n")
    overlay.literal(common, "leave system appearance live on macOS", anchor,
                    anchor + "    if (isMacOS) return preference;\n")
    overlay.literal(common, "send light, dark or system to AppKit",
                    '''Future<void> updateSystemWindowTheme() async {
  // Set system window theme for macOS.
  final userPreference = MyTheme.getThemeModePreference();
  if (userPreference != ThemeMode.system) {
    if (isMacOS) {
      await RdPlatformChannel.instance.changeSystemWindowTheme(
          userPreference == ThemeMode.light
              ? SystemWindowTheme.light
              : SystemWindowTheme.dark);
    }
  }
}''',
                    '''Future<void> updateSystemWindowTheme([ThemeMode? mode]) async {
  if (!isMacOS) return;
  final preference = mode ?? MyTheme.getThemeModePreference();
  try {
    MyTheme._macDarkSupported = await RdPlatformChannel.instance
            .changeSystemWindowTheme(SystemWindowTheme.values.byName(preference.name)) ??
        false;
  } on MissingPluginException {
    MyTheme._macDarkSupported = false;
  } on PlatformException {
    MyTheme._macDarkSupported = false;
  }
}''', previous='''Future<void> updateSystemWindowTheme([ThemeMode? mode]) async {
  if (!isMacOS) return;
  final preference = mode ?? MyTheme.getThemeModePreference();
  MyTheme._macDarkSupported = await RdPlatformChannel.instance
          .changeSystemWindowTheme(SystemWindowTheme.values.byName(preference.name)) ??
      true;
}''')
    channel = "flutter/lib/utils/platform_channel.dart"
    overlay.literal(channel, "window follows system appearance",
                    "enum SystemWindowTheme { light, dark }",
                    "enum SystemWindowTheme { light, dark, system }")
    overlay.literal(channel, "report dynamic color support",
                    "  Future<void> changeSystemWindowTheme(SystemWindowTheme theme) {",
                    "  Future<bool?> changeSystemWindowTheme(SystemWindowTheme theme) {")
    overlay.literal(channel, "decode macOS appearance support",
                    '        .invokeMethod("setWindowTheme", {"themeName": theme.name});',
                    '        .invokeMethod<bool>("setWindowTheme", {"themeName": theme.name});')
    overlay.literal("flutter/lib/main.dart", "read appearance support before first frame",
                    "  // Update the system theme.\n  updateSystemWindowTheme();",
                    "  // Update the system theme.\n  await updateSystemWindowTheme();")
    anchor = ("      WidgetsBinding.instance.handlePlatformBrightnessChanged();\n"
              "      final systemIsDark =\n")
    overlay.literal("flutter/lib/main.dart", "let MaterialApp follow macOS brightness",
                    anchor, "      WidgetsBinding.instance.handlePlatformBrightnessChanged();\n"
                    "      if (isMacOS) return;\n      final systemIsDark =\n")
    overlay.literal("flutter/macos/Runner/MainFlutterWindow.swift", "AppKit appearance for native windows",
                    '        window.appearance = NSAppearance(named: themeName == "light" ? .aqua : .darkAqua)',
                    '        MdAppearance.apply(themeName)\n        window.appearance = nil')
    anchor = ('                    let themeName = arg["themeName"] as? String\n'
              '                    guard let window = registrar.view?.window else {\n'
              '                        result(nil)\n'
              '                        return\n'
              '                    }\n'
              '                    self.setWindowInterfaceMode(window: window,themeName: themeName ?? "light")\n'
              '                    result(nil)\n')
    overlay.literal("flutter/macos/Runner/MainFlutterWindow.swift", "share AppKit color availability",
                    anchor, '                    let themeName = arg["themeName"] as? String ?? "system"\n'
                    '                    if let window = registrar.view?.window {\n'
                    '                        self.setWindowInterfaceMode(window: window, themeName: themeName)\n'
                    '                    } else {\n'
                    '                        MdAppearance.apply(themeName)\n'
                    '                    }\n'
                    '                    result(MdAppearance.supportsDark)\n')


def patch_native_display_defaults(overlay):
    fps = "            keys::OPTION_CUSTOM_FPS => self.get_num_string(key, 30.0, 5.0, 120.0),"
    fps_default = '            keys::OPTION_CUSTOM_FPS => self.get_num_string(key, 60.0, 5.0, 144.0),\n'
    overlay.literal(CONFIG, "desktop default and range for the existing custom-fps option", fps,
                    '            #[cfg(any(target_os = "macos", windows))]\n'
                    + fps_default + '            #[cfg(not(any(target_os = "macos", windows)))]\n' + fps,
                    previous='            #[cfg(target_os = "macos")]\n'
                    + fps_default + '            #[cfg(not(target_os = "macos"))]\n' + fps)
    anchor = '        let view_only = self.get_toggle_option("view-only");\n'
    desktop_fps = '''        #[cfg(all(feature = "flutter", any(target_os = "macos", windows)))]
        if q != "custom" && self.conn_type == ConnType::DEFAULT_CONN {
            if let Some(fps) = self.options.get(keys::OPTION_CUSTOM_FPS)
                .and_then(|value| value.parse::<i32>().ok())
                .filter(|fps| (5..=144).contains(fps))
            {
                let fps = if crate::using_public_server() && self.direct != Some(true) {
                    fps.min(30)
                } else {
                    fps
                };
                msg.custom_fps = fps;
                *self.custom_fps.lock().unwrap() = Some(fps as _);
            }
        }
''' + anchor
    overlay.literal("src/client.rs", "apply desktop default FPS to preset-quality remote sessions", anchor,
                    desktop_fps,
                    previous=desktop_fps.replace('any(target_os = "macos", windows)', 'target_os = "macos"'))
    fps_limit = '        if custom_fps < 5 || custom_fps > max_fps {'
    overlay.literal("src/client/io_loop.rs", "keep 144 fps valid in the desktop decoder limit",
                    "        if custom_fps < 5 || custom_fps > 120 {",
                    '        let max_fps = if cfg!(any(target_os = "macos", windows)) { 144 } else { 120 };\n'
                    + fps_limit,
                    previous='        let max_fps = if cfg!(target_os = "macos") { 144 } else { 120 };\n'
                    + fps_limit)


def patch_macos_quit_for_run(overlay):
    """Stop the macOS remote-control worker on a user-initiated quit."""
    mac = "src/platform/macos.rs"
    anchor = ("    unsafe {\n        let () = msg_send!(NSApp(), terminate: nil);\n    };\n}\n\n"
              "pub fn update_me() -> ResultType<()> {\n")
    overlay.literal(mac, "mark quits the app makes itself", anchor,
                    "    service_recovery::mark_programmatic_quit(); // MYDESK\n" + anchor)
    delegate = "flutter/macos/Runner/AppDelegate.swift"
    anchor = "    override func applicationDidFinishLaunching(_ aNotification: Notification) {\n"
    overlay.literal(delegate, "quit ends this run only", anchor,
                    "    // MYDESK: ⌘Q / Dock quit pauses the background service for this run.\n"
                    "    override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {\n"
                    "        return MdQuit.shouldTerminate(sender)\n"
                    "    }\n\n" + anchor)
    overlay.literal("flutter/macos/Runner/MainFlutterWindow.swift",
                    "Flutter's terminate is a quit the app makes itself",
                    "                    NSApplication.shared.terminate(self)\n",
                    "                    MdQuit.terminateProgrammatically(NSApplication.shared) // MYDESK\n")
    for path, text, confirm in (
            ("src/lang/cn.rs", "暂停后台服务，下次开机或再次打开时自动恢复",
             "退出后将无法远控此设备，是否继续退出？"),
            ("src/lang/tw.rs", "暫停背景服務，下次開機或再次開啟時自動恢復",
             "退出後將無法遠控此裝置，是否繼續退出？")):
        anchor = '        ("Change ID", '
        prompt = f'        ("Pause the background service until the next restart or launch", "{text}"),\n'
        overlay.literal(path, "quit prompt string", anchor,
                        prompt + "        (\"You won't be able to control this device remotely after "
                        f"quitting. Quit anyway?\", \"{confirm}\"),\n" + anchor,
                        previous=prompt + anchor)


def patch_macos_cm_click_through(overlay):
    """macOS: the controlled side's connection window takes the first click."""
    anchor = "    override func awakeFromNib() {\n"
    overlay.literal(
        "flutter/macos/Runner/MainFlutterWindow.swift", "MyDesk connection window first click", anchor,
        "    override func sendEvent(_ event: NSEvent) { // MYDESK\n"
        "        MdClickThrough.prepare(self, for: event)\n"
        "        super.sendEvent(event)\n"
        "    }\n\n" + anchor,
    )


_keep_running_tail = ("      try {\n"
                      "        await rustDeskWinManager.closeAllSubWindows();\n"
                      "      } catch (err) {\n"
                      "        debugPrintStack(label: \"$err\");\n"
                      "      }\n"
                      "      return;\n"
                      "    }\n"
                      "    // close all sub windows\n")


def patch_macos_window_close(overlay):
    """macOS: closing the last window hides it (no Dock icon) instead of
    closing it and quitting; the app keeps running until an explicit quit."""
    common = "flutter/lib/common.dart"
    anchor = ("  if (rustDeskWinManager.getActiveWindows().isEmpty) {\n"
              "    // close all sub windows\n")
    overlay.literal(common, "keep the macOS app running with every window hidden", anchor,
                    "  if (rustDeskWinManager.getActiveWindows().isEmpty) {\n"
                    "    // MYDESK: the main window was only hidden (custom/macos MdDockIcon\n"
                    "    // drops the Dock icon); closing it for real left a window whose\n"
                    "    // native channels were released, and quitting is ⌘Q / the menu.\n"
                    "    // Windows too (UU Remote): the hidden window keeps the device list,\n"
                    "    // online states and names, so 显示主界面 shows them at once; the\n"
                    "    // tray's 退出 ends the process (custom/windows_tray.rs).\n"
                    "    // 设置 › 关闭窗口时: 退出主程序 quits instead (UU Remote).\n"
                    "    if ((isMacOS || isWindows) &&\n"
                    "        bind.mainGetLocalOption(key: 'mydesk-close-window') != 'quit') {\n"
                    + _keep_running_tail,
                    previous=("  if (rustDeskWinManager.getActiveWindows().isEmpty) {\n"
                    "    // MYDESK: the main window was only hidden (custom/macos MdDockIcon\n"
                    "    // drops the Dock icon); closing it for real left a window whose\n"
                    "    // native channels were released, and quitting is ⌘Q / the menu.\n"
                    "    if (isMacOS) {\n"
                    + _keep_running_tail,
                    "  if (rustDeskWinManager.getActiveWindows().isEmpty) {\n"
                    "    // MYDESK: the main window was only hidden (custom/macos MdDockIcon\n"
                    "    // drops the Dock icon); closing it for real left a window whose\n"
                    "    // native channels were released, and quitting is ⌘Q / the menu.\n"
                    "    // Windows too (UU Remote): the hidden window keeps the device list,\n"
                    "    // online states and names, so 显示主界面 shows them at once; the\n"
                    "    // tray's 退出 ends the process (custom/windows_tray.rs).\n"
                    "    if (isMacOS || isWindows) {\n"
                    + _keep_running_tail))
    delegate = "flutter/macos/Runner/AppDelegate.swift"
    anchor = "    override func applicationShouldOpenUntitledFile(_ sender: NSApplication) -> Bool {\n"
    reopen_head = ("    // MYDESK: launching the running app again (Finder, Launchpad, Dock)\n"
                   "    // brings back the hidden main window.\n"
                   "    override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {\n")
    reopen_tail = "        return true\n    }\n\n" + anchor
    # Not gated on hasVisibleWindows: helper/toast windows count as visible.
    overlay.literal(delegate, "reopen shows the hidden main window", anchor,
                    reopen_head + "        MdDockIcon.reopen()\n" + reopen_tail,
                    previous=(reopen_head + "        if !flag { MdDockIcon.reopen() }\n" + reopen_tail,))


def patch_windows_silent_update(overlay):
    windows = "src/platform/windows.rs"
    overlay.literal(windows, "SYSTEM MSI update module", "mod verified_update;",
                    'mod verified_update;\npub(crate) mod silent_update {\n'
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/windows_silent_update.rs"));\n}')
    overlay.literal(windows, "dispatch MSI requests on the authorized service pipe",
                    "                    if let Ok(Some(data)) = stream.next_timeout(1000).await {\n",
                    "                    if let Ok(Some(data)) = stream.next_timeout(1000).await {\n"
                    "                        if let ipc::Data::CcWindowsUpdateRequest(request) = data {\n"
                    "                            tokio::spawn(silent_update::handle(stream, request));\n"
                    "                            continue;\n"
                    "                        }\n")
    overlay.literal(windows, "bound Windows service IPC frames",
                    "                    let mut stream = ipc::Connection::new(stream);\n"
                    "                    // Keep IPC authorization",
                    "                    let mut stream = ipc::Connection::new(stream);\n"
                    "                    stream.limit_service_frame();\n"
                    "                    // Keep IPC authorization")
    overlay.literal("src/ipc.rs", "Windows service update IPC messages",
                    "    PortForwardSessionCount(Option<usize>),",
                    "    PortForwardSessionCount(Option<usize>),\n"
                    '    #[cfg(target_os = "windows")]\n'
                    "    CcWindowsUpdateRequest(crate::updater::cc::windows_validation::Request),\n"
                    '    #[cfg(target_os = "windows")]\n'
                    "    CcWindowsUpdateReply(crate::updater::cc::windows_validation::Reply),")
    overlay.literal("src/ipc.rs", "cap the Windows service control protocol",
                    "    pub async fn send(&mut self, data: &Data) -> ResultType<()> {",
                    "    #[cfg(windows)]\n"
                    "    pub(crate) fn limit_service_frame(&mut self) {\n"
                    "        self.inner.codec_mut().set_max_packet_length(4096);\n"
                    "    }\n\n"
                    "    pub async fn send(&mut self, data: &Data) -> ResultType<()> {")
    overlay.literal("Cargo.toml", "Windows Installer and console-token APIs",
                    '    "Win32_System_Com",',
                    '    "Win32_System_ApplicationInstallationAndServicing",\n'
                    '    "Win32_System_Com",\n'
                    '    "Win32_System_RemoteDesktop",')
    overlay.literal("Cargo.toml", "Windows embedded certificate detection",
                    '    "Win32_System_Diagnostics_ToolHelp",',
                    '    "Win32_System_Diagnostics_Debug",\n'
                    '    "Win32_System_Diagnostics_ToolHelp",')


def patch_wake(overlay, brand):
    anchor = 'pub const OPTION_THEME: &str = "theme";'
    opt_in = '\npub const OPTION_MD_NATIVE_CORE: &str = "md-native-core";'
    overlay.literal(
        "libs/base/src/config/keys.rs", "Define native device service option keys", anchor,
        anchor + '\npub const OPTION_MD_SYNCED_DEVICE_NAMES: &str = "mydesk-synced-device-names";'
        '\npub const OPTION_MD_SHARE_WALLPAPER: &str = "mydesk-share-wallpaper";'
        '\npub const OPTION_MD_WAKE_ACCOUNT: &str = "mydesk-wake-account";' + opt_in,
        previous=anchor + opt_in,
    )
    desktop = 'any(target_os = "windows", target_os = "macos", target_os = "linux")'
    wake_module = (
        f'#[cfg({desktop})]\nmod md_wake {{\n'
        '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/wake.rs"));\n'
    )
    anchor = "mod ui_cm_interface;"
    existing = wake_module + "}\n\n" + anchor
    source = overlay.read("src/lib.rs").decode("utf-8").replace("\r\n", "\n")
    relay_sync = (
        '        include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/relay_sync.rs"));\n'
        if brand.get("ui", "mydesk") == "mydesk"
        else "        pub(super) fn start() {}\n"
    )
    overlay.literal(
        "src/lib.rs", "desktop wake module", existing if existing in source else anchor,
        wake_module + '    #[cfg(any(feature = "flutter", test))]\n'
        '    #[cfg_attr(not(feature = "flutter"), allow(dead_code))]\n'
        '    pub(crate) mod relay_sync {\n'
        + relay_sync + "    }\n}\n\n" + anchor,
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
        "flutter/lib/models/user_model.dart", "MyDesk account lifecycle imports",
        "import '../common.dart';",
        "import '../common.dart';\nimport '../mydesk/wake/wake_model.dart';\n"
        "import '../mydesk/remote_sessions/remote_sessions.dart';\n"
        "import '../mydesk/wallpaper/wallpaper_service.dart';",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "bind a refreshed MyDesk login",
        "      _parseAndUpdateUser(user);",
        "      if (token == bind.mainGetLocalOption(key: 'access_token')) {\n"
        "        await MdWakeAgent.instance.rememberAccount(url, token, user.name);\n"
        "        unawaited(MdWallpapers.instance.start(token, user.name, apiServer: url));\n"
        "      }\n"
        "      _parseAndUpdateUser(user);",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "bind the MyDesk account after password or code login is stored",
        "    return getLoginResponseFromAuthBody(body);",
        "    final login = getLoginResponseFromAuthBody(body, bindWake: false);\n"
        "    final token = login.access_token;\n"
        "    final user = login.user;\n"
        "    if (isDesktop && !isWeb && !isTest &&\n"
        "        login.type == HttpType.kAuthResTypeToken && token != null && user != null) {\n"
        "      await bind.mainSetLocalOption(key: 'access_token', value: token);\n"
        "      await MdWakeAgent.instance.rememberAccount(url, token, user.name);\n"
        "      unawaited(MdWallpapers.instance.start(token, user.name, apiServer: url));\n"
        "    }\n"
        "    return login;",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "allow the OIDC wake binding after native token storage",
        "  LoginResponse getLoginResponseFromAuthBody(Map<String, dynamic> body) {",
        "  LoginResponse getLoginResponseFromAuthBody(Map<String, dynamic> body, {bool bindWake = true}) {",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "bind the account to the login token",
        "      _parseAndUpdateUser(loginResponse.user!);",
        "      _parseAndUpdateUser(loginResponse.user!);\n"
        "      if (bindWake) {\n"
        "        unawaited(MdWakeAgent.instance.rememberLogin(\n"
        "            loginResponse.access_token!, loginResponse.user!.name));\n"
        "        unawaited(MdWallpapers.instance.start(\n"
        "            loginResponse.access_token!, loginResponse.user!.name));\n"
        "      }",
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "undeclare the wake agent before logout",
        '''    try {
      final url = apiServer ?? await bind.mainGetApiServer();''',
        '''    try {
      await MdWakeAgent.instance.beforeLogout(apiServer: apiServer);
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
        if (tag != null) gFFI.dialogManager.dismissByTag(tag);
      }''',
        previous='''      try {
        await reset(resetOther: true);
      } finally {
        MdWakeAgent.instance.afterLogout();
        gFFI.dialogManager.dismissByTag(tag);
      }''',
    )
    logout = '  Future<void> logOut({String? apiServer, bool showWaiting = true}) async {\n'
    waiting = '''    // MyDesk: macOS shows its own native progress sheet instead.
    final tag = showWaiting
        ? gFFI.dialogManager.showLoading(translate('Waiting'))
        : null;'''
    native_logout = '''    if (MdNativeAuth.enabled) {
      await _nativeLogOut(apiServer, showWaiting);
      return;
    }
''' if brand.get("ui", "mydesk") == "mydesk" else ""
    overlay.literal(
        "flutter/lib/models/user_model.dart", "logout without the Flutter Waiting dialog",
        '''  Future<void> logOut({String? apiServer}) async {
    final tag = gFFI.dialogManager.showLoading(translate('Waiting'));''',
        logout + native_logout + waiting,
        previous=logout + waiting,
    )
    overlay.literal(
        "flutter/lib/models/user_model.dart", "invalidate incoming-session reads on account reset",
        "    await bind.mainSetLocalOption(key: 'access_token', value: '');",
        "    await bind.mainSetLocalOption(key: 'access_token', value: '');\n"
        "    MdRemoteSessions.instance.resetAccount();",
    )
    anchor = '    if key == "is-printer-installed" {'
    overlay.literal(
        "src/flutter_ffi.rs", "desktop wake ownership, interface and discovery bridge", anchor,
        f"    #[cfg({desktop})]\n"
        '    match key.as_str() {\n'
        '        "md-wake:background" => return crate::md_wake::background_status(),\n'
        '        "md-wake:foreground-allowed" => return crate::md_wake::foreground_allowed().to_string(),\n'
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
        '        crate::md_wake::set_activity(enabled == "true");\n'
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
        "    if (key == 'md-wake:foreground-allowed') return Future.value('false');\n"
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


def macos_native_alerts(source):
    hooks = (
        ('    private var restartPanel: NSWindow?\n',
         '    private var restartPanel: NSWindow?\n    private var identityPanel: NSWindow?\n'),
        ('        sheet.configure(args)\n',
         '''        sheet.configure(args)
        if #available(macOS 11, *), MdShellController.swiftUIPages,
           args["style"] as? String == "lan-unverified" {
            sheet.identityPanel = MdSwiftIdentitySheet.make(args, over: window)
        }
'''),
        ('            sheet.restartPanel = nil\n',
         '            sheet.restartPanel = nil\n            sheet.identityPanel = nil\n'),
        ('        sheet.alert.beginSheetModal(for: target) { response in\n',
         '''        if #available(macOS 11, *), let panel = sheet.identityPanel as? MdSwiftIdentitySheet {
            panel.present(on: target, over: root) { response in
                complete(response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue)
            }
            return
        }
        sheet.alert.beginSheetModal(for: target) { response in
'''),
        ('        guard let parent = alert.window.sheetParent else { return false }\n',
         '''        if let panel = identityPanel, let parent = panel.sheetParent {
            parent.endSheet(panel, returnCode: .abort)
            return true
        }
        guard let parent = alert.window.sheetParent else { return false }
'''),
        ('        case "warning", "device-restart": alert.alertStyle = .warning',
         '        case "warning", "device-restart", "lan-unverified": alert.alertStyle = .warning'),
    )
    for anchor, replacement in hooks:
        if source.count(anchor) != 1:
            raise PatchError(f"custom/macos/md_native.swift: LAN verification alert anchor missing or ambiguous: {anchor.strip()}")
        source = source.replace(anchor, replacement, 1)
    return source


def patch_macos_identity_fonts(overlay):
    project = f"{PROJECT}/project.pbxproj"
    folder_id = "4D443331464F4E5453524301"
    resource_id = "4D443331464F4E5453524302"
    folder = f"{folder_id} /* IdentityFonts */"
    resource = f"{resource_id} /* IdentityFonts in Resources */"
    entries = (
        ('/* Begin PBXBuildFile section */\n',
         f'\t\t{resource} = {{isa = PBXBuildFile; fileRef = {folder}; }};\n'),
        ('/* Begin PBXFileReference section */\n',
         f'\t\t{folder} = {{isa = PBXFileReference; lastKnownFileType = folder; name = IdentityFonts; '
         'path = "../../custom/macos/IdentityFonts"; sourceTree = SOURCE_ROOT; };\n'),
        ('\t\t\t\t7ED2B35E2BB007420099885C /* AppIcon.icns */,\n', f'\t\t\t\t{folder},\n'),
        ('\t\t\t\t7ED2B35F2BB007420099885C /* AppIcon.icns in Resources */,\n', f'\t\t\t\t{resource},\n'),
    )
    for anchor, addition in entries:
        overlay.literal(project, "identity dialog fonts", anchor, anchor + addition)


def patch_macos_native(overlay):
    """Native AppKit pieces (menus, later sheets/windows) behind the
    "mydesk/native" channel, registered for every Flutter engine."""
    patch_macos_identity_fonts(overlay)
    swift = "flutter/macos/Runner/MainFlutterWindow.swift"
    overlay.literal(f"{MACOS}/Runner/Base.lproj/MainMenu.xib", "anchor the About panel to the main window",
                    'selector="orderFrontStandardAboutPanel:" target="-1"',
                    'selector="mdShowAbout:" target="QvC-M9-y7g"')
    native = macos_native_alerts((ROOT / "custom/macos/md_native.swift").read_text())
    content = (native.rstrip("\n")
               .removesuffix("// MYDESK_NATIVE_END") +
               (ROOT / "custom/macos/MdAboutPanel.swift").read_text() +
               (ROOT / "custom/macos/MdPalette.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftAuthSheet.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftRemoteSetup.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftIncoming.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftRestart.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftSettings.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftDialogs.swift").read_text() +
               (ROOT / "custom/macos/md_shell.swift").read_text() +
               (ROOT / "custom/macos/MdUpdateSheet.swift").read_text() +
               (ROOT / "custom/macos/MdBridge.swift").read_text() +
               (ROOT / "custom/macos/MdNativeCore.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftDevices.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftPortForward.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftPages.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftShell.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftFileTransfer.swift").read_text() +
               (ROOT / "custom/macos/MdFileTransferWindowController.swift").read_text() +
               (ROOT / "custom/macos/MdSwiftTerminal.swift").read_text() +
               (ROOT / "custom/macos/MdTerminalWindowController.swift").read_text() +
               (ROOT / "custom/macos/MdRemoteChrome.swift").read_text() +
               (ROOT / "custom/macos/MdRemoteConnecting.swift").read_text() +
               (ROOT / "custom/macos/MdRemotePanel.swift").read_text() +
               (ROOT / "custom/macos/MdRemotePasswordPrompt.swift").read_text() +
               (ROOT / "custom/macos/MdRemoteAutoUnlockPrompt.swift").read_text() +
               (ROOT / "custom/macos/MdDragOverlay.swift").read_text() +
               "// MYDESK_NATIVE_END\n")
    overlay.literal(
        swift, "session windows get their own file-drop target",
        '            DesktopDropPlugin.register(with: controller.registrar(forPlugin: "DesktopDropPlugin"))\n',
        '            MdSessionDropTarget.register(controller) // MyDesk: desktop_drop attaches to the main window only\n',
    )
    overlay.literal(swift, "MyDesk Touch ID framework", "import AVFoundation\n",
                    "import AVFoundation\nimport LocalAuthentication // MyDesk: 触控 ID\n")
    overlay.block(swift, "MyDesk native bridge",
                  "// MYDESK_UI: traffic lights centred in the custom title bars.\n",
                  content, "// MYDESK_NATIVE:", "// MYDESK_NATIVE_END")
    vault = "flutter/lib/mydesk/security/vault.dart"
    anchor = "        'vaultUnlock': true,\n"
    overlay.literal(vault, "label the SwiftUI vault passphrase visibility control", anchor,
                    anchor + """        if (Platform.isMacOS) ...{
          'showSecret': tr('显示密码'),
          'hideSecret': tr('隐藏密码'),
        },
""")
    # The main window's content: native sidebar + top bar beside Flutter.
    overlay.literal(swift, "MyDesk native main-window shell",
                    "        self.contentViewController = flutterViewController\n",
                    "        MdAppearance.apply()\n"
                    "        self.contentViewController = MdShellController.wrap(flutterViewController) // MYDESK_UI\n",
                    previous="        self.contentViewController = MdShellController.wrap(flutterViewController) // MYDESK_UI\n")
    patch_native_core_shell(overlay)
    patch_macos_native_devices(overlay)
    patch_macos_native_all_devices(overlay)
    patch_macos_native_favorites(overlay)
    patch_native_core_account(overlay)
    patch_native_core_assist_page(overlay)
    patch_native_core_presentations(overlay)
    patch_native_core_top_bar(overlay)
    main = "flutter/lib/main.dart"
    # The main window's app (class App), not _runApp's sub-window apps.
    overlay.literal(main, "MyDesk native shell route observer",
                    "          navigatorObservers: [\n"
                    "            // FirebaseAnalyticsObserver(analytics: analytics),\n"
                    "            BotToastNavigatorObserver(),\n",
                    "          navigatorObservers: [\n"
                    "            // FirebaseAnalyticsObserver(analytics: analytics),\n"
                    "            BotToastNavigatorObserver(),\n"
                    "            MdShellRouteObserver.instance, // MYDESK_UI\n")
    anchor = "import 'package:flutter_hbb/mydesk/server_config.dart'; // MYDESK_UI\n"
    overlay.literal(main, "MyDesk native shell import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/native/md_shell.dart' show MdShellRouteObserver; // MYDESK_UI\n")
    # A native page shows through the main window's Flutter view.
    tab = "flutter/lib/desktop/pages/desktop_tab_page.dart"
    overlay.literal(tab, "MyDesk native shell transparent home",
                    "    final tabWidget = Container(\n"
                    "        child: Scaffold(\n"
                    "            backgroundColor: Theme.of(context).colorScheme.background,\n",
                    "    final tabWidget = Container(\n"
                    "        child: Obx(() => Scaffold( // MYDESK_UI\n"
                    "            backgroundColor: MdShell.active.value\n"
                    "                ? Colors.transparent\n"
                    "                : Theme.of(context).colorScheme.background,\n")
    overlay.literal(tab, "MyDesk native shell transparent home end",
                    "              ),\n"
                    "            )));\n"
                    "    return isMacOS || kUseCompatibleUiMode",
                    "              ),\n"
                    "            ))));\n"
                    "    return isMacOS || kUseCompatibleUiMode")
    anchor_import = "import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';\n"
    overlay.literal(tab, "MyDesk native shell import", anchor_import,
                    anchor_import + "import 'package:flutter_hbb/mydesk/native/md_shell.dart' show MdShell; // MYDESK_UI\n")
    anchor = "    public func setMethodHandler(registrar: FlutterPluginRegistrar) {\n"
    host_channel = ('        let channel = FlutterMethodChannel(name: '
                    '"org.rustdesk.rustdesk/host", binaryMessenger: registrar.messenger)\n')
    previous_registration = anchor + host_channel + """        MdNative.register(registrar) { [weak self] in // MYDESK_UI
            if RelativeMouseState.shared.deltaChannel === channel {
                self?.disableNativeRelativeMouseMode()
            }
        }
"""
    overlay.literal(swift, "MyDesk native bridge registration", anchor + host_channel,
                    anchor + host_channel + """        MdNative.register(registrar, hostChannel: channel) { [weak self, weak channel] in // MYDESK_UI
            if let channel = channel, RelativeMouseState.shared.deltaChannel === channel {
                self?.disableNativeRelativeMouseMode()
            }
        }
""", previous=(anchor + "        MdNative.register(registrar) // MYDESK_UI\n" + host_channel,
               previous_registration))
    overlay.literal(swift, "avoid retaining windows in host handlers",
                    """        channel.setMethodCallHandler({
            (call, result) -> Void in
                switch call.method {
""", """        channel.setMethodCallHandler({ [weak self, weak registrar, weak channel] call, result in
                guard let self = self, let registrar = registrar, let channel = channel else {
                    result(FlutterMethodNotImplemented)
                    return
                }
                switch call.method {
""")
    anchor = "                    let arg = call.arguments as! [String: Any]\n"
    overlay.literal(swift, "decode appearance arguments safely", anchor,
                    '                    let arg = call.arguments as? [String: Any] ?? [:]\n')
    overlay.literal(swift, "avoid retaining the main window in the multi-window callback",
                    "        FlutterMultiWindowPlugin.setOnWindowCreatedCallback { controller in\n",
                    "        FlutterMultiWindowPlugin.setOnWindowCreatedCallback { [weak self] controller in\n")
    overlay.literal(swift, "register host for each session engine",
                    '            self.setMethodHandler(registrar: controller.registrar(forPlugin: "RustDeskPlugin"))\n',
                    '            self?.setMethodHandler(registrar: controller.registrar(forPlugin: "RustDeskPlugin"))\n')
    patch_macos_main_window_restore(overlay)
    common = "flutter/lib/common.dart"
    anchor = "import 'package:flutter_hbb/mydesk/widgets/md_legacy_dialog.dart'; // MYDESK_UI\n"
    overlay.literal(common, "MyDesk native dialogs import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/native/md_native.dart'; // MYDESK_UI\n"
                    "import 'package:flutter_hbb/mydesk/remote/native_msgbox.dart'; // MYDESK_UI\n"
                    "import 'package:flutter_hbb/mydesk/remote/connecting_card.dart'; // MYDESK_UI\n",
                    previous=anchor + "import 'package:flutter_hbb/mydesk/native/md_native.dart'; // MYDESK_UI\n"
                    "import 'package:flutter_hbb/mydesk/remote/native_msgbox.dart'; // MYDESK_UI\n")
    # macOS: connection errors and notices as native alert sheets.
    anchor = "    int? submitTimeout}) {\n  dialogManager.dismissAll();\n"
    overlay.literal(common, "MyDesk native msgbox", anchor,
                    anchor + "  if (mdNativeMsgBox(sessionId, type, title, text, link, dialogManager, // MYDESK_UI\n"
                    "      hasCancel: hasCancel, reconnect: reconnect, reconnectTimeout: reconnectTimeout,\n"
                    "      onSubmit: onSubmit, submitTimeout: submitTimeout)) {\n"
                    "    return;\n"
                    "  }\n")
    # macOS main window with the native shell: toasts as a native HUD.
    anchor = ("void showToast(String text,\n"
              "    {Duration timeout = const Duration(seconds: 3),\n"
              "    Alignment alignment = const Alignment(0.0, 0.8)}) {\n")
    overlay.literal(common, "MyDesk native toast", anchor,
                    anchor + "  if (mdNativeToast(text, timeout)) return; // MYDESK_UI\n")
    anchor = "  void dismissAll() {\n    _dialogs.forEach((key, value) {"
    overlay.literal(common, "MyDesk native sheets follow dismissAll", anchor,
                    "  void dismissAll() {\n    mdNativeDismissFor(this); // MYDESK_UI\n    _dialogs.forEach((key, value) {")
    tabbar = "flutter/lib/desktop/widgets/tabbar_widget.dart"
    anchor = "import '../../mydesk/widgets/caption_button.dart'; // MYDESK_UI\n"
    overlay.literal(tabbar, "MyDesk native title bar import", anchor,
                    anchor + "import '../../mydesk/native/md_native.dart'; // MYDESK_UI\n")
    # macOS: a title-bar double click follows the system setting.
    overlay.literal(tabbar, "MyDesk native title bar double click",
                    "                          toggleMaximize(isMainWindow)\n"
                    "                              .then((value) => stateGlobal.setMaximized(value));",
                    "                          mdTitleBarDoubleClick() // MYDESK_UI\n"
                    "                              .then((zoomed) async => zoomed ?? await toggleMaximize(isMainWindow))\n"
                    "                              .then((value) => stateGlobal.setMaximized(value));")


def patch_macos_main_window_restore(overlay):
    common = "flutter/lib/common.dart"
    anchor = """Future<Offset?> _adjustRestoreMainWindowOffset(
  double? left,
  double? top,
  double? width,
  double? height,
) async {
"""
    overlay.literal(common, "accept primary-screen coordinates for SwiftUI window restore",
                    anchor, anchor.replace("double? height,\n)", """double? height, {
  bool macPrimaryScreenOrigin = false,
})"""))
    anchor = "      final windowRect = Rect.fromLTWH(left, top, width, height);\n"
    overlay.literal(common, "match restored SwiftUI windows to the screen-list origin", anchor,
                    "      final screenTop = top +\n"
                    "          (macPrimaryScreenOrigin ? screens.first.frame.top : 0.0);\n"
                    "      final windowRect = Rect.fromLTWH(left, screenTop, width, height);\n")
    anchor = "    VoidCallback? onMainWindowMaximize}) async {\n"
    overlay.literal(common, "opt in to the SwiftUI main-window coordinate check", anchor,
                    "    VoidCallback? onMainWindowMaximize,\n"
                    "    bool macPrimaryScreenOrigin = false}) async {\n")
    anchor = """  final offsetLeftTop = await _adjustRestoreMainWindowOffset(
    lpos.offsetWidth,
    lpos.offsetHeight,
    size.width,
    size.height,
  );
"""
    overlay.literal(common, "use primary-screen coordinates for the SwiftUI main window",
                    anchor, anchor.replace("    size.height,\n", """    size.height,
    macPrimaryScreenOrigin:
        macPrimaryScreenOrigin && isMacOS && type == WindowType.Main,
"""))


def patch_native_core_shell(overlay):
    home = "flutter/lib/mydesk/home_shell.dart"
    overlay.literal(home, "native core opt-in on Windows",
                    "      if (isMacOS && _nativeCoreOptIn == null) {\n",
                    "      if ((isMacOS || isWindows) && _nativeCoreOptIn == null) {\n")
    shell = "flutter/lib/mydesk/native/md_shell.dart"
    anchor = "    if (call.method != 'shellEvent') return null;\n"
    overlay.literal(shell, "Windows native core renderer fallback", anchor,
                    anchor + "    if (isWindows && args['type'] == 'nativeCoreShellFailed') {\n"
                    "      off();\n"
                    "      _fallBack();\n"
                    "      return null;\n"
                    "    }\n")


def patch_native_core_general(overlay):
    native = "flutter/lib/mydesk/settings/settings_native.dart"
    anchor = "import 'dart:convert' show jsonEncode;"
    overlay.literal(native, "decode the Rust General settings form", anchor,
                    "import 'dart:convert' show jsonDecode, jsonEncode;")
    anchor = "      case MdSettingsTab.general:\n        _general(form);\n"
    overlay.literal(native, "use Rust General state when available", anchor,
                    anchor + "        _applyNativeGeneral(form);\n")
    anchor = "  static void _general(_Form f) {"
    begin, end = "  // MYDESK_NATIVE_GENERAL_BEGIN", "  // MYDESK_NATIVE_GENERAL_END"
    helpers = (ROOT / "custom/native_core/settings_native_general.dart").read_text()
    overlay.block(native, "native General settings adapter", anchor,
                  f"{begin}\n{helpers}{end}\n", begin, end)
    anchor = "  static Future<bool?> _send(String method) async {"
    overlay.literal(native, "allow a forced General settings readback", anchor,
                    "  static Future<bool?> _send(String method, {bool generalReadback = false, "
                    "bool nativeReadback = false}) async {",
                    previous=("  static Future<bool?> _send(String method, {bool generalReadback = false}) async {",
                              "  static Future<bool?> _send(String method, {bool generalReadback = false, "
                              "bool keyboardReadback = false}) async {"))
    anchor = ("    if (method == 'settingsUpdate' && encoded == _sent) return null;\n"
              "    _sent = encoded;\n"
              "    return mdNativeCall<bool>(method, state);")
    overlay.literal(native, "deliver the General readback to the native control", anchor,
                    "    if (!generalReadback && !nativeReadback && method == 'settingsUpdate' && encoded == _sent) return null;\n"
                    "    _sent = encoded;\n"
                    "    return mdNativeCall<bool>(method, {\n"
                    "      ...state,\n"
                    "      if (generalReadback) 'nativeCoreGeneralReadback': true,\n"
                    "      if (nativeReadback) 'nativeCoreSettingsReadback': true,\n"
                    "    });",
                    previous="    if (!generalReadback && method == 'settingsUpdate' && encoded == _sent) return null;\n"
                             "    _sent = encoded;\n"
                             "    return mdNativeCall<bool>(method,\n"
                             "        generalReadback ? {...state, 'nativeCoreGeneralReadback': true} : state);")
    anchor = "    if (await mdRemoteBlocked()) return;"
    overlay.literal(native, "dispatch native General actions in arrival order", anchor,
                    "    if (_isNativeGeneralAction(id) || _isNativeKeyboardAction(id) || "
                    "_isNativeSecurityAction(id) || _isNativeNetworkAction(id)) {\n"
                    "      await run(value);\n"
                    "      return;\n"
                    "    }\n" + anchor,
                    previous=tuple(f"    if ({condition}) {{\n"
                                   "      await run(value);\n"
                                   "      return;\n"
                                   "    }\n" + anchor for condition in (
                                       "_isNativeGeneralAction(id)",
                                       "_isNativeGeneralAction(id) || _isNativeKeyboardAction(id)",
                                       "_isNativeGeneralAction(id) || _isNativeKeyboardAction(id) || _isNativeSecurityAction(id)",
                                   )))

    model = "flutter/lib/mydesk/settings/settings_model.dart"
    anchor = "import '../native/md_shell.dart' show MdShellRouteObserver;"
    overlay.literal(model, "use the existing remote guard for native General writes", anchor,
                    "import '../native/md_shell.dart' show MdShellRouteObserver, mdRemoteBlocked;")
    anchor = "  Future<void> setIdlePause(int minutes) async {"
    overlay.literal(model, "serialize General writes with the existing settings guards",
                    anchor, """  Future<void> writeNativeGeneralOption(
      String id, Object? value, bool Function() active) =>
      _serialize(() async {
        if (!active() || await mdRemoteBlocked() || !active()) return;
        final key = switch (id) {
          'dragOverlay' => mdDragOverlayKey,
          'wallpaper' => kOptionAllowRemoveWallpaper,
          'idlePause' => null,
          _ => throw ArgumentError('Unknown General setting'),
        };
        if (key != null) _requireUnlocked(key);
        try {
          final input = jsonEncode({'id': id, 'value': value});
          final reply = await bind.mainGetCommon(key: 'md-native-general-write:$input');
          if (reply != 'ok') throw StateError('General setting was not confirmed');
        } finally {
          if (key == null) {
            notifyListeners();
          } else {
            await _reload();
          }
        }
      });

""" + anchor)

    ffi = "src/flutter_ffi.rs"
    desktop = 'any(target_os = "macos", target_os = "windows")'
    anchor = '    } else if key == "transfer-job-id" {'
    overlay.literal(ffi, "apply a Rust General settings action on the async bridge", anchor,
                    f"""    }} else if let Some(_input) = key.strip_prefix("md-native-general-write:") {{
        #[cfg({desktop})]
        return crate::native_core::general::write(_input).to_owned();
        #[cfg(not({desktop}))]
        return String::new();
""" + anchor)

    desktop_flutter = f'all(feature = "flutter", {desktop})'
    ipc = "src/ipc.rs"
    anchor = "        Data::Config((name, value)) => match value {\n"
    settings_prefix = "md-native-settings-option:"
    previous_general_service = f"""            #[cfg({desktop_flutter})]
            value if crate::native_core::general::is_server_option(&name) => {{
                let reply = tokio::task::spawn_blocking(move || {{
                    crate::native_core::general::server_option(name, value)
                }})
                .await;
                match reply {{
                    Ok(reply) => allow_err!(stream.send(&reply).await),
                    Err(_) => log::trace!("Native General service operation failed"),
                }}
            }}
"""
    general_service = previous_general_service.replace(
        "general::is_server_option(&name)", "general::server_option_key(&name).is_some()")
    settings_service = f"""            #[cfg({desktop_flutter})]
            value if name.strip_prefix("{settings_prefix}")
                .is_some_and(crate::native_core::is_settings_option) => {{
                let reply = tokio::task::spawn_blocking(move || {{
                    let key = name.trim_start_matches("{settings_prefix}");
                    crate::native_core::change_settings_option(key, value)
                }}).await;
                match reply {{
                    Ok(reply) => allow_err!(stream.send(&reply).await),
                    Err(_) => log::trace!("Native Settings service operation failed"),
                }}
            }}
"""
    previous_settings_service = settings_service.replace(
        "                    crate::native_core::change_settings_option(key, value)\n",
        "                    let _restart = value.as_ref().map(|_| CheckIfRestart::new());\n"
        "                    let _nat = value.as_ref().map(|_| CheckTestNatType::new());\n"
        "                    crate::native_core::change_settings_option(key, value)\n")
    overlay.literal(ipc, "read and write native Settings service options", anchor,
                    anchor + settings_service + general_service,
                    previous=(anchor + previous_general_service,
                              anchor + previous_settings_service + previous_general_service,
                              anchor + settings_service + previous_general_service))
    anchor = ('    #[cfg(target_os = "macos")]\n'
              '    if unsafe { hbb_common::libc::geteuid() } != 0 && crate::platform::is_installed() {\n'
              '        return c.send_after_main_listener_ready(data, TIMEOUT_MS).await;\n'
              '    }')
    previous_general_confirm = f"""    #[cfg({desktop_flutter})]
    if let Data::Config((key, Some(value))) = data {{
        if crate::native_core::general::is_server_option(key) {{
            c.send(data).await?;
            return match c.next_timeout(TIMEOUT_MS).await? {{
                Some(Data::Config((name, Some(saved)))) if &name == key && &saved == value => Ok(()),
                _ => bail!("The host did not confirm the General setting"),
            }};
        }}
    }}
"""
    general_confirm = previous_general_confirm.replace(
        "general::is_server_option(key)", "general::server_option_key(key).is_some()")
    settings_confirm = f"""    #[cfg({desktop_flutter})]
    if let Data::Config((key, Some(_))) = data {{
        if key.strip_prefix("{settings_prefix}").is_some_and(crate::native_core::is_settings_option) {{
            c.send(data).await?;
            return match c.next_timeout(TIMEOUT_MS).await? {{
                Some(Data::Config((name, Some(_)))) if &name == key => Ok(()),
                _ => bail!("The host did not confirm the Settings operation"),
            }};
        }}
    }}
"""
    confirmed_with_readiness = settings_confirm.replace("            c.send(data).await?;", """            #[cfg(target_os = "macos")]
            if unsafe { hbb_common::libc::geteuid() } != 0 && crate::platform::is_installed() {
                c.send_after_main_listener_ready(data, TIMEOUT_MS).await?;
            } else {
                c.send(data).await?;
            }
            #[cfg(not(target_os = "macos"))]
            c.send(data).await?;""")
    overlay.literal(ipc, "require host confirmation of native Settings writes", anchor,
                    confirmed_with_readiness + general_confirm + anchor,
                    previous=(previous_general_confirm + anchor,
                              settings_confirm + previous_general_confirm + anchor,
                              confirmed_with_readiness + previous_general_confirm + anchor))

    anchor = "#[inline]\npub fn install_path() -> String {"
    previous_general_readback = f"""#[cfg({desktop_flutter})]
pub(crate) fn set_native_general_option(key: &str, value: String) -> hbb_common::ResultType<()> {{
    let result = ipc::set_config(key, value.clone());
    let actual = if result.is_ok() {{
        Some(value)
    }} else {{
        ipc::get_config(key).ok().flatten()
    }};
    if let Some(actual) = actual {{
        OPTIONS.lock().unwrap().insert(key.to_owned(), actual);
    }}
    result
}}

"""
    general_readback = previous_general_readback.replace(
        '    let result = ipc::set_config(key, value.clone());',
        '    let service_key = format!("{}{key}", crate::native_core::general::SERVER_OPTION_PREFIX);\n'
        '    let result = ipc::set_config(&service_key, value.clone());').replace(
        'ipc::get_config(key).ok().flatten()', 'ipc::get_config(&service_key).ok().flatten()')
    settings_readback = f"""#[cfg({desktop_flutter})]
pub(crate) fn set_native_settings_option(key: &str, value: String) -> hbb_common::ResultType<()> {{
    let service_key = format!("{settings_prefix}{{key}}");
    let mut options = OPTIONS.lock().unwrap();
    let written = ipc::set_config(&service_key, value);
    let actual = ipc::get_config(&service_key)?.ok_or_else(|| hbb_common::anyhow::anyhow!("Missing Settings readback"))?;
    Config::set_option(key.to_owned(), actual.clone());
    options.insert(key.to_owned(), actual);
    written
}}

"""
    previous_settings_readback = settings_readback.replace(
        '    let mut options = OPTIONS.lock().unwrap();\n', '').replace(
        '    Config::set_option(key.to_owned(), actual.clone());\n'
        '    options.insert(key.to_owned(), actual);',
        '    OPTIONS.lock().unwrap().insert(key.to_owned(), actual);')
    overlay.literal("src/ui_interface.rs", "publish native Settings readback to the UI cache",
                    anchor, general_readback + settings_readback + anchor,
                    previous=(previous_general_readback + anchor,
                              previous_general_readback + previous_settings_readback + anchor,
                              previous_general_readback + settings_readback + anchor))

    anchor = 'pub const OPTION_MD_NATIVE_CORE: &str = "md-native-core";'
    overlay.literal("libs/base/src/config/keys.rs", "name the existing General option keys",
                    anchor, anchor + """
pub const OPTION_MD_AUTO_LAUNCH: &str = "mydesk-auto-launch";
pub const OPTION_MD_CLOSE_WINDOW: &str = "mydesk-close-window";
pub const OPTION_MD_DRAG_OVERLAY: &str = "md-drag-overlay";
pub const OPTION_MD_IDLE_PAUSE: &str = "md-idle-pause";""")


def patch_native_core_keyboard(overlay):
    native = "flutter/lib/mydesk/settings/settings_native.dart"
    model = "flutter/lib/mydesk/settings/settings_model.dart"
    anchor = "      case MdSettingsTab.keyboard:\n        _keyboard(form);\n"
    overlay.literal(native, "use Rust Keyboard settings when available", anchor,
                    anchor + "        _applyNativeKeyboard(form);\n")
    anchor = "    _open = false;\n    for (final source in _sources)"
    overlay.literal(native, "retire the Keyboard revision on close", anchor,
                    "    _open = false;\n    _nativeKeyboardSnapshot = null;\n"
                    "    for (final source in _sources)")
    anchor = "        _send('settingsUpdate');\n        return;\n    }\n    final run = _handlers[id];"
    overlay.literal(native, "retire the Keyboard revision when leaving its tab", anchor,
                    "        if (_tab != MdSettingsTab.keyboard) _nativeKeyboardSnapshot = null;\n" + anchor)

    sources = ROOT / "custom/native_core"
    for path, target, name in (
        (native, "  static void _keyboard(_Form f) {", "settings_native_keyboard"),
        (model, "  List<MdKeyboardMode> _availableKeyboardModes() {", "settings_model_keyboard"),
    ):
        begin = f"  // MYDESK_{name.upper()}_BEGIN"
        end = f"  // MYDESK_{name.upper()}_END"
        helpers = (sources / f"{name}.dart").read_text()
        overlay.block(path, name, target, f"{begin}\n{helpers}{end}\n", begin, end)
    anchor = "  Future<void> editShortcut(BuildContext context, String id) async {"
    overlay.literal(model, "allow the native recorder to commit a function shortcut", anchor,
                    "  Future<void> editShortcut(BuildContext context, String id,\n"
                    "      {Future<void> Function(RecordingResult)? nativeSave}) async {")
    anchor = "  Future<void> editLocalShortcut(BuildContext context, [int? index]) async {"
    overlay.literal(model, "allow the native recorder to commit a local shortcut", anchor,
                    "  Future<void> editLocalShortcut(BuildContext context, [int? index,\n"
                    "      Future<void> Function(RecordingResult)? nativeSave]) async {")
    anchor = "    if (recorded == null || !context.mounted) return;\n"
    overlay.literal(model, "commit Keyboard recordings through the selected producer", anchor,
                    anchor + "    if (nativeSave != null) return nativeSave(recorded);\n", 2)

    desktop = 'any(target_os = "macos", target_os = "windows")'
    anchor = '    } else if let Some(_input) = key.strip_prefix("md-native-general-write:") {'
    overlay.literal("src/flutter_ffi.rs", "write native Keyboard settings using the async bridge", anchor,
                    f"""    }} else if let Some(_input) = key.strip_prefix("md-native-keyboard-write:") {{
        #[cfg({desktop})]
        return crate::native_core::keyboard::write(_input).to_owned();
        #[cfg(not({desktop}))]
        return String::new();
""" + anchor)
    anchor = 'pub const OPTION_MD_IDLE_PAUSE: &str = "md-idle-pause";'
    overlay.literal("libs/base/src/config/keys.rs", "name the existing Keyboard option keys",
                    anchor, anchor + """
pub const OPTION_KEYBOARD_SHORTCUTS: &str = "keyboard-shortcuts";
pub const OPTION_MD_LOCAL_SHORTCUTS: &str = "md-local-shortcuts";""")


def patch_native_core_security(overlay):
    native = "flutter/lib/mydesk/settings/settings_native.dart"
    model = "flutter/lib/mydesk/settings/settings_model.dart"
    dialogs = "flutter/lib/common/widgets/dialog.dart"
    sheets = "flutter/lib/mydesk/security/md_password_sheets.dart"
    custom_code = "flutter/lib/mydesk/security/md_custom_code.dart"
    anchor = "import '../security/vault.dart';\n"
    overlay.literal(native, "keep the existing Touch ID presentation", anchor,
                    "import '../security/touch_id.dart' show mdTouchIdVerify;\n" + anchor)
    anchor = "    MdShell.onSettingsEvent = _onEvent;\n    if (!_open) {\n      _open = true;\n"
    overlay.literal(native, "start one Rust authorization grant per native Settings window", anchor,
                    anchor + """      try {
        if (bind.mainGetLocalOption(key: 'md-native-core') == 'Y') {
          MdSettings.instance.beginNativeSettings();
        }
      } catch (_) {
        debugPrint('Native Settings authorization unavailable');
      }
""")
    anchor = "    if (!_open) return;\n    _open = false;"
    overlay.literal(native, "end the grant when native Settings closes", anchor,
                    "    if (!_open) return;\n"
                    "    _nativeSecuritySnapshot = null;\n"
                    "    _nativeNetworkSnapshot = null;\n"
                    "    MdSettings.instance.endNativeSettings();\n"
                    "    _open = false;")
    anchor = "      case MdSettingsTab.security:\n        _security(form);"
    overlay.literal(native, "fall back to the Dart Security producer when needed", anchor,
                    "      case MdSettingsTab.security:\n"
                    "        if (!_applyNativeSecurity(form)) _security(form);")
    anchor = "    final form = _Form();\n    form.handlers['_unlock']"
    overlay.literal(native, "retire Settings rows when their tab is replaced", anchor,
                    "    if (_tab != MdSettingsTab.keyboard) _nativeKeyboardSnapshot = null;\n"
                    "    if (_tab != MdSettingsTab.security) _nativeSecuritySnapshot = null;\n"
                    "    if (_tab != MdSettingsTab.network) _nativeNetworkSnapshot = null;\n" + anchor)
    anchor = "    return form;\n  }\n"
    overlay.literal(native, "dispatch the unlock from the rendered tab and window", anchor,
                    """    if (MdSettings.instance.nativeSettingsWindow case final int window) {
      form.handlers.remove('_unlock');
      if (_tab == MdSettingsTab.security || _tab == MdSettingsTab.network) {
        final tab = _tab;
        form.handlers[_nativeUnlockId(window)] =
            (_) => _unlockNativeSettings(window, tab);
      }
    }
""" + anchor)
    anchor = "    _handlers = form.handlers;\n    final state = {"
    overlay.literal(native, "render the unlock banner from the same Settings snapshot", anchor,
                    "    _handlers = form.handlers;\n"
                    "    final lock = _lockText(form);\n"
                    "    final state = {")
    overlay.literal(native, "send the lock that matches the projected controls",
                    "      if (_lockText() != null) 'lock': _lockText(),",
                    "      if (lock != null) 'lock': lock,")
    anchor = """  static Map<String, Object?>? _lockText() {
    final s = MdSettings.instance;
    final locked = switch (_tab) {"""
    overlay.literal(native, "use one authorization decision for the native form", anchor,
                    """  static Map<String, Object?>? _lockText(_Form form) {
    final s = MdSettings.instance;
    final locked = s.nativeSettingsWindow != null
        ? form.groups.any((group) => group['locked'] == true)
        : switch (_tab) {""")
    anchor = "      'button': tr('解锁'),\n"
    overlay.literal(native, "associate the shared unlock with the visible native tab", anchor,
                    anchor + "      if (s.nativeSettingsWindow case final int window)\n"
                    "        'id': _nativeUnlockId(window),\n")
    anchor = "      'groups': form.groups,\n"
    overlay.literal(native, "record native Settings ownership for window teardown", anchor,
                    anchor + "      if (MdSettings.instance.nativeSettingsWindow != null)\n"
                    "        'nativeCoreSettingsGrant': true,\n")
    anchor = "  static void _changed() => _send('settingsUpdate');"
    overlay.literal(native, "revoke native Settings authorization on shell fallback", anchor,
                    """  static void nativeSettingsFallback() {
    if (MdSettings.instance.nativeSettingsWindow == null) return;
    _close();
    unawaited(mdNativeCall('settingsClose'));
  }

""" + anchor)
    shell = "flutter/lib/mydesk/native/md_shell.dart"
    anchor = "    available = false;"
    overlay.literal(shell, "relock native Settings when the shell declines", anchor,
                    anchor + "\n    MdNativeSettings.nativeSettingsFallback();")
    anchor = "import 'md_native.dart';"
    overlay.literal(shell, "reach native Settings during fallback", anchor,
                    "import '../settings/settings_native.dart' show MdNativeSettings;\n" + anchor)

    sources = ROOT / "custom/native_core"
    for path, target, name in (
        (native, "  static void _security(_Form f) {", "settings_native_security"),
        (model, "  Future<void> unlockSecurity(BuildContext context) =>", "settings_model_security"),
    ):
        begin = f"  // MYDESK_{name.upper()}_BEGIN"
        end = f"  // MYDESK_{name.upper()}_END"
        helpers = (sources / f"{name}.dart").read_text()
        overlay.block(path, name, target, f"{begin}\n{helpers}{end}\n", begin, end)
    old = """  bool get _pinLocked =>
      !_unlocked &&
      isDesktop &&
      bind.mainIsInstalled() &&
      _settingsUnlockPin.isNotEmpty;"""
    overlay.literal(model, "use the shared Rust grant while native Settings owns it", old,
                    """  bool get _pinLocked {
    if (nativeSettingsWindow case final int window) {
      return !const ['none', 'unlocked'].contains(_nativePinStatus(window));
    }
    return !_unlocked &&
        isDesktop &&
        bind.mainIsInstalled() &&
        _settingsUnlockPin.isNotEmpty;
  }""")
    anchor = "    _hasUnlockPin = canUseUnlockPin && bind.mainGetUnlockPin().isNotEmpty;"
    overlay.literal(model, "use PIN presence from the active Settings grant", anchor,
                    """    final window = nativeSettingsWindow;
    _hasUnlockPin = canUseUnlockPin && (window == null
        ? bind.mainGetUnlockPin().isNotEmpty
        : const ['locked', 'unlocked'].contains(_nativePinStatus(window)));""")
    anchor = "  Future<void> editWhitelist(BuildContext context) async {"
    overlay.literal(model, "commit the existing whitelist editor through Rust when opted in", anchor,
                    "  Future<void> editWhitelist(BuildContext context,\n"
                    "      {Future<void> Function(List<String>)? nativeSave}) async {")
    anchor = "      await _write(\n          kOptionWhitelist,"
    overlay.literal(model, "pass the validated whitelist to the selected producer", anchor,
                    "      if (nativeSave != null) return nativeSave(ips);\n" + anchor)
    anchor = "Future<bool?> mdNativeUnlockPin() async {"
    overlay.literal(sheets, "retain the native PIN editor with a Rust commit", anchor,
                    "Future<bool?> mdNativeUnlockPin({Future<String> Function(String)? savePin, bool? hasPin}) async {",
                    previous="Future<bool?> mdNativeUnlockPin({Future<String> Function(String)? savePin}) async {")
    anchor = "  final form = MdUnlockPinForm();"
    overlay.literal(sheets, "select the PIN commit for this form", anchor,
                    "  final form = hasPin == null ? MdUnlockPinForm() : MdUnlockPinForm(\n"
                    "      initialPin: '', savePin: savePin, getMaxLength: () => bind.mainMaxEncryptLen());",
                    previous="  final form = MdUnlockPinForm(\n"
                             "      savePin: savePin, getMaxLength: () => bind.mainMaxEncryptLen());")
    anchor = "'title': form.hasExistingPin ? tr('修改 PIN') : tr('设置 PIN'),"
    overlay.literal(sheets, "display PIN presence without pre-filling the native PIN editor", anchor,
                    "'title': (hasPin ?? form.hasExistingPin) ? tr('修改 PIN') : tr('设置 PIN'),")
    anchor = "import 'package:flutter_hbb/common.dart' show translate;\n"
    overlay.literal(sheets, "keep the existing native PIN length limit", anchor,
                    anchor + "import 'package:flutter_hbb/models/platform_model.dart' show bind;\n")
    anchor = """    {bool parentSettings = true}) async {
  if (!MdSheet.available || pin.isEmpty) return null;
  final form = MdCheckPinForm(expectedPin: pin);"""
    overlay.literal(sheets, "verify entered PINs in the owning producer", anchor,
                    """    {bool parentSettings = true, Future<bool> Function(String)? verifyPin}) async {
  if (!MdSheet.available || (pin.isEmpty && verifyPin == null)) return null;
  final form = MdCheckPinForm(expectedPin: pin, verifyPin: verifyPin);""")
    anchor = "void changeUnlockPinDialog(String oldPin, Function() callback) {"
    overlay.literal(dialogs, "select the PIN commit for the Flutter fallback form", anchor,
                    "void changeUnlockPinDialog(String oldPin, Function() callback,\n"
                    "    {Future<String> Function(String)? savePin}) {")
    anchor = "      final errorMsg = bind.mainSetUnlockPin(pin: pin);"
    overlay.literal(dialogs, "preserve PIN fallback validation and optional Rust write", anchor,
                    "      final errorMsg = savePin == null\n"
                    "          ? bind.mainSetUnlockPin(pin: pin)\n"
                    "          : await savePin(pin);")
    anchor = "void checkUnlockPinDialog(String correctPin, Function() passCallback) {"
    overlay.literal(dialogs, "allow the Flutter fallback dialog to use Rust PIN verification", anchor,
                    "void checkUnlockPinDialog(String correctPin, Function() passCallback,\n"
                    "    {Future<bool> Function(String)? verifyPin}) {")
    anchor = "      if (correctPin != pin) {"
    overlay.literal(dialogs, "retain the same wrong PIN feedback", anchor,
                    "      if (verifyPin == null ? correctPin != pin : !await verifyPin(pin)) {")

    for old, new in (
        ("Future<bool> mdEditCustomCode(BuildContext context) async {",
         "Future<bool> mdEditCustomCode(BuildContext context,\n"
         "    {Future<bool> Function(String)? save}) async {"),
        ("    final native = await _native(title);", "    final native = await _native(title, save ?? _save);"),
        ("builder: (_) => _CustomCodeDialog(title: title))", "builder: (_) => _CustomCodeDialog(title: title, save: save ?? _save))"),
        ("Future<bool?> _native(String title) async {",
         "Future<bool?> _native(String title, Future<bool> Function(String) save) async {"),
        ("final ok = await _save(code);", "final ok = await save(code);"),
        ("  const _CustomCodeDialog({required this.title});",
         "  final Future<bool> Function(String) save;\n"
         "  const _CustomCodeDialog({required this.title, required this.save});"),
        ("final ok = await _save(_code);", "final ok = await widget.save(_code);"),
    ):
        overlay.literal(custom_code, "keep the custom code presentation and route the selected writer", old, new)

    patch_native_core_vault_guards(overlay)

    desktop = 'any(target_os = "macos", target_os = "windows")'
    ffi = "src/flutter_ffi.rs"
    anchor = '    } else if let Some(_input) = key.strip_prefix("md-native-keyboard-write:") {'
    security_write = f"""    }} else if let Some(_input) = key.strip_prefix("md-native-security-write:") {{
        #[cfg({desktop})]
        return crate::native_core::security::write(_input).to_owned();
        #[cfg(not({desktop}))]
        return String::new();
    }} else if let Some(_input) = key.strip_prefix("md-native-settings-grant:") {{
        #[cfg({desktop})]
        return crate::native_core::settings_grant::command(_input, false);
        #[cfg(not({desktop}))]
        return String::new();
"""
    overlay.literal(ffi, "write native Security settings and verify PIN through the async bridge", anchor,
                    security_write + anchor,
                    previous=security_write.replace("command(_input, false)", "command(_input)") + anchor)
    anchor = 'pub const OPTION_MD_LOCAL_SHORTCUTS: &str = "md-local-shortcuts";'
    overlay.literal("libs/base/src/config/keys.rs", "name the existing Security option keys", anchor,
                    anchor + """
pub const OPTION_MD_AUTO_UNLOCK: &str = "mydesk-auto-unlock";
pub const OPTION_MD_REMOTE_POWER: &str = "mydesk-allow-remote-power";
pub const OPTION_MD_SAME_ACCOUNT: &str = "mydesk-allow-same-account";
pub const OPTION_MD_TOUCH_ID: &str = "md-touchid-protect";
pub const OPTION_MD_VIRTUAL_DISPLAY: &str = "md-virtual-display";""")


def patch_native_core_vault_guards(overlay):
    vault = "flutter/lib/mydesk/security/vault.dart"
    for method in ("create", "changePassphrase", "reset", "join", "review"):
        params = "BuildContext context" + (", MdVaultRequest request" if method == "review" else "")
        anchor = f"  Future<void> {method}({params}) async {{"
        active = ", bool Function()? active" if method == "join" else ""
        overlay.literal(vault, "recheck the native Settings grant before Vault mutations", anchor,
                        f"  Future<void> {method}({params}, {{Future<bool> Function()? mayCommit{active}}}) async {{")
    anchor = "      {Future<void> Function(String)? onAlternative}) async {"
    overlay.literal(vault, "recheck the Settings grant after the Vault unlock sheet", anchor,
                    "      {Future<void> Function(String)? onAlternative, Future<bool> Function()? mayCommit}) async {")
    for command in ("create", "unlock", "reset", "join_start"):
        anchor = (f"    await _busy(context, () => _call('{command}'" if command != "join_start"
                  else "    final started = await _busy(context, () => _call('join_start'")
        overlay.literal(vault, "leave the Vault action pending until its grant is checked", anchor,
                        "    if (mayCommit != null && !await mayCommit()) return;\n" + anchor)
    for command in ("change_passphrase", "approve"):
        anchor = ("    final ok = await _busy(\n        context, () => _call('change_passphrase'" if command == "change_passphrase"
                  else "    await _busy(\n        context, () => _call(ok ? 'approve'")
        overlay.literal(vault, "verify authorization after the Vault prompt", anchor,
                        "    if (mayCommit != null && !await mayCommit()) return;\n" + anchor)
    anchor = "    if (started is! Map || !context.mounted) return;"
    overlay.literal(vault, "cancel an enrollment if Settings closes while it starts", anchor,
                    """    if (started is Map && mayCommit != null && !await mayCommit()) {
      await _busy(context, () => _call('join_cancel'));
      await refresh();
      return;
    }
""" + anchor)
    overlay.literal(vault, "cancel a pending Vault join when Settings is retired",
                    """    await _showJoin(context);
  }

  Future<void> _showJoin(BuildContext context) async {
    final done = Completer<bool>();""",
                    """    await _showJoin(context, active: active);
  }

  Future<void> _showJoin(BuildContext context, {bool Function()? active}) async {
    final done = Completer<bool?>();""")
    anchor = "    _poll = Timer.periodic(const Duration(seconds: 3), (_) async {\n"
    overlay.literal(vault, "end the existing Vault poll with a cancellation on close", anchor,
                    anchor + """      if (active?.call() == false) {
        _poll?.cancel();
        if (!done.isCompleted) done.complete(null);
        return;
      }
""")
    anchor = "_joinFlutter(BuildContext context, Completer<bool> done)"
    overlay.literal(vault, "allow the Flutter Vault presentation to return cancellation", anchor,
                    anchor.replace("Completer<bool>", "Completer<bool?>"))
    anchor = "    final native = await _joinNative(done);"
    overlay.literal(vault, "present the Vault code on both opted-in Settings hosts", anchor,
                    "    final native = await _joinNative(done, nativeSettings: active != null);")
    anchor = """  Future<({bool? ok})?> _joinNative(Completer<bool> done) async {
    if (!Platform.isMacOS || !MdSheet.available) return null;"""
    overlay.literal(vault, "allow the native Vault sheet on WinUI", anchor,
                    """  Future<({bool? ok})?> _joinNative(Completer<bool?> done,
      {bool nativeSettings = false}) async {
    if ((!Platform.isMacOS && !nativeSettings) || !MdSheet.available) return null;""")


def patch_native_core_network(overlay):
    native = "flutter/lib/mydesk/settings/settings_native.dart"
    model = "flutter/lib/mydesk/settings/settings_model.dart"
    server = "flutter/lib/mydesk/server_config.dart"
    tailnet = "flutter/lib/mydesk/lan/tailnet.dart"
    socks = "flutter/lib/desktop/pages/desktop_setting_page.dart"
    anchor = "      case MdSettingsTab.network:\n        _network(form);"
    overlay.literal(native, "select the Rust Network form or use the existing producer", anchor,
                    "      case MdSettingsTab.network:\n"
                    "        if (!_applyNativeNetwork(form)) _network(form);")
    overlay.literal(model, "refresh the proxy summary without loading credentials",
                    "final (rawLanguages, socks, passwordSet) = await (\n"
                    "      bind.mainGetLangs(),\n"
                    "      _canReadProxy ? bind.mainGetSocks() : Future.value(const <String>[]),",
                    "final (rawLanguages, proxySummary, passwordSet) = await (\n"
                    "      bind.mainGetLangs(),\n"
                    "      _readProxySummary(),")
    overlay.literal(model, "use the proxy summary returned by the selected producer",
                    "_proxySummary = _formatProxy(socks);", "_proxySummary = proxySummary;")
    sources = ROOT / "custom/native_core"
    for path, target, name in (
        (native, "  static void _network(_Form f) {", "settings_native_network"),
        (model, "  Future<void> editProxy(BuildContext context) async {", "settings_model_network"),
    ):
        begin = f"  // MYDESK_{name.upper()}_BEGIN"
        end = f"  // MYDESK_{name.upper()}_END"
        helpers = (sources / f"{name}.dart").read_text()
        overlay.block(path, name, target, f"{begin}\n{helpers}{end}\n", begin, end)
    anchor = "void changeSocks5Proxy() async {"
    overlay.literal(socks, "keep the Flutter SOCKS editor available with the active writer", anchor,
                    "void changeSocks5Proxy({Future<String> Function(String, String, String)? saveProxy,\n"
                    "    List<String>? initialSocks}) async {",
                    previous="void changeSocks5Proxy({Future<String> Function(String, String, String)? saveProxy}) async {")
    anchor = "void changeSocks5Proxy({Future<String> Function(String, String, String)? saveProxy,\n"
    anchor += "    List<String>? initialSocks}) async {\n  var socks = "
    overlay.literal(socks, "use the authorized proxy read for the Flutter fallback", anchor + "await bind.mainGetSocks();",
                    anchor + "initialSocks ?? await bind.mainGetSocks();")
    anchor = "      if (proxy.isNotEmpty) {\n        String domainPort = proxy;"
    overlay.literal(socks, "validate and save SOCKS through the selected producer", anchor,
                    """      if (saveProxy != null) {
        proxyMsg = await saveProxy(proxy, username, password);
        if (proxyMsg.isNotEmpty) {
          cancel();
        } else {
          close();
        }
        return;
      }

""" + anchor)

    for anchor, replacement in (
        ("  Future<void> sync({bool quiet = false}) {",
         "  Future<void> sync({bool quiet = false, Future<bool> Function()? mayCommit}) {"),
        ("  Future<void> test(MdServerConfig config) => _run(() async {",
         "  Future<void> test(MdServerConfig config, {Future<bool> Function()? mayCommit}) => _run(() async {\n"
         "        if (mayCommit != null && !await mayCommit()) return;"),
        ("  Future<void> save(MdServerConfig config) => _run(() async {",
         "  Future<void> save(MdServerConfig config, {Future<bool> Function()? mayCommit}) => _run(() async {"),
        ("  Future<void> setRelay({String? address, String? key}) =>",
         "  Future<void> setRelay({String? address, String? key, Future<bool> Function()? mayCommit}) =>"),
        ("        await _applyRelay(fields);\n        await _storePending(scope, _pending(scope)..addAll(fields.keys));",
         "        if (mayCommit != null && !await mayCommit()) return;\n"
         "        await _applyRelay(fields);\n        await _storePending(scope, _pending(scope)..addAll(fields.keys));"),
        ("      await _pollRelay();\n      final snapshot = await api.fetch",
         "      if (mayCommit != null && !await mayCommit()) return;\n"
         "      await _pollRelay();\n      final snapshot = await api.fetch"),
        ("            await _offerUpload(api)) {",
         "            await _offerUpload(api) &&\n"
         "            (mayCommit == null || await mayCommit())) {"),
        ("      if (!await api.isActive()) return;\n      await config.apply(current, changeApi: changeApi);",
         "      if (!await api.isActive() || (mayCommit != null && !await mayCommit())) return;\n"
         "      await config.apply(current, changeApi: changeApi);"),
        ("        if ((apiChanged && !changeApi) || !await api.isActive()) return;",
         "        if ((apiChanged && !changeApi) || (mayCommit != null && !await mayCommit()) ||\n"
         "            !await api.isActive()) {\n"
         "          return;\n"
         "        }"),
        ("        await setRelay(address: config.relayServer, key: config.relayKey);\n"
         "        if (!await api.isActive()) return;",
         "        await setRelay(address: config.relayServer, key: config.relayKey, mayCommit: mayCommit);\n"
         "        if (!await api.isActive() || (mayCommit != null && !await mayCommit())) return;"),
        ("        await config.apply(current, changeApi: changeApi);\n        await _readLocal();",
         "        if (mayCommit != null && !await mayCommit()) return;\n"
         "        await config.apply(current, changeApi: changeApi);\n        await _readLocal();"),
    ):
        overlay.literal(server, "recheck native Network authorization around existing server actions", anchor, replacement)

    anchor = "\n      final changeApi = await _approveApiChange(config, current);"
    overlay.literal(server, "check fixed server preferences before offering to change accounts",
                    anchor,
                    "\n      if (mayCommit != null) _checkWritableServers(config, current);" + anchor)
    anchor = "        final apiChanged = config.apiServer.isNotEmpty &&"
    overlay.literal(server, "check fixed server and relay preferences before saving", anchor,
                    "        if (mayCommit != null) _checkWritableServers(config, current, relay: true);\n" + anchor)
    anchor = "  Future<bool> _approveApiChange("
    overlay.literal(server, "validate native server settings against the current policy", anchor,
                    """  void _checkWritableServers(MdServerConfig config, MdServerConfig current,
      {bool relay = false}) {
    final changes = {
      'custom-rendezvous-server': config.idServer != current.idServer,
      'key': config.key != current.key,
      'api-server': config.apiServer.isNotEmpty && config.apiServer != current.apiServer,
      if (relay) 'relay-server': config.relayServer != current.relayServer,
      if (relay) 'md-relay-key': config.relayKey != null && config.relayKey != current.relayKey,
    };
    if (changes.entries.any((e) => e.value && bind.mainIsOptionFixed(key: e.key))) {
      throw MdServerConfigError(tr('本机服务器设置保存失败，请重试。'));
    }
  }

""" + anchor)

    for method in ("loginWeb", "loginKey", "loginVault", "logout"):
        anchor = f"  Future<void> {method}(BuildContext context) async {{"
        overlay.literal(tailnet, "gate configured Tailscale actions through native Settings", anchor,
                        f"  Future<void> {method}(BuildContext context, {{Future<bool> Function()? mayCommit}}) async {{"
                        + ("\n    if (mayCommit != null && !await mayCommit()) return;"
                           if method == "loginVault" else ""))
    for anchor in (
        "        _apply(await _call('login', {'key': ''}));",
        "      await launchUrl(uri, mode: LaunchMode.externalApplication);",
        "    final status =\n        await _busy(context, () => _call('login', ",
        "    final status = await _busy(context, () => _call('logout'));",
    ):
        indent = " " * (len(anchor) - len(anchor.lstrip()))
        overlay.literal(tailnet, "recheck authorization after the Tailscale prompt", anchor,
                        indent + "if (mayCommit != null && !await mayCommit()) return;\n" + anchor)
    anchor = """  Future<void> setEnabled(bool on) async {
    await bind.mainSetOption(key: optionEnabled, value: on ? 'Y' : 'N');"""
    overlay.literal(tailnet, "preserve Tailscale readback and polling with the selected writer", anchor,
                    """  Future<void> setEnabled(bool on, {Future<bool> Function()? nativeWrite}) async {
    if (nativeWrite == null) {
      await bind.mainSetOption(key: optionEnabled, value: on ? 'Y' : 'N');
    } else if (!await nativeWrite()) {
      await refresh();
      return;
    }""")

    desktop = 'any(target_os = "macos", target_os = "windows")'
    anchor = '    } else if let Some(_input) = key.strip_prefix("md-native-security-write:") {'
    network_command = f"""    }} else if let Some(_input) = key.strip_prefix("md-native-network-command:") {{
        #[cfg({desktop})]
        return crate::native_core::network::command(_input);
        #[cfg(not({desktop}))]
        return String::new();
"""
    overlay.literal("src/flutter_ffi.rs", "run native Network commands on the async bridge", anchor,
                    f"""    }} else if key == "md-native-proxy-summary" {{
        #[cfg({desktop})]
        return crate::native_core::network::proxy_summary();
        #[cfg(not({desktop}))]
        return String::new();
""" + network_command + anchor, previous=network_command + anchor)
    anchor = 'pub const OPTION_MD_VIRTUAL_DISPLAY: &str = "md-virtual-display";'
    overlay.literal("libs/base/src/config/keys.rs", "name the existing Tailscale option key", anchor,
                    anchor + '\npub const OPTION_MD_TAILNET_ENABLED: &str = "md-tailnet-embedded";')


def patch_macos_native_devices(overlay):
    home = "flutter/lib/mydesk/home_shell.dart"
    anchor = "  bool isFavorite(String id) =>\n"
    overlay.literal("flutter/lib/mydesk/devices.dart", "resolve aliases for native recent devices",
                    anchor, "  Iterable<Peer> get recent =>\n"
                    "      gFFI.recentPeersModel.peers.map(_withAlias);\n\n" + anchor)
    anchor = "    final s = shellNav;\n    final sessions = MdRemoteSessions.instance;\n"
    overlay.literal(home, "exclude the local device from the native Devices sidebar", anchor,
                    anchor + "    final sidebar = MdDevices.instance.sidebar;\n"
                    "    final peers = _nativePeerPresence\n"
                    "        ? sidebar.where((p) => !isThisDevice(p))\n"
                    "        : sidebar;\n")
    anchor = "          for (final p in MdDevices.instance.sidebar.take(_maxSidebarDevices))\n"
    overlay.literal(home, "use eligible native Devices sidebar peers", anchor,
                    "          for (final p in peers.take(_maxSidebarDevices))\n")
    begin, end = "// MYDESK_NATIVE_DEVICES_BEGIN", "// MYDESK_NATIVE_DEVICES_END"
    helpers = (ROOT / "custom/native_core/home_shell_native_devices.dart").read_text()
    overlay.block(home, "native Devices context helpers",
                  "mixin MdHomeShell<T extends StatefulWidget> on State<T> {",
                  f"{begin}\n{helpers}{end}\n", begin, end)
    anchor = "import 'package:flutter/material.dart';\n"
    overlay.literal(home, "native Devices context equality", anchor,
                    "import 'package:flutter/foundation.dart' show listEquals, mapEquals;\n" + anchor,
                    previous="import 'package:flutter/foundation.dart' show listEquals;\n" + anchor)
    anchor = "  _MdNativeCoreContext? _nativeCoreContext;\n"
    overlay.literal(home, "native Devices context tracker", anchor,
                    anchor + "  late final _nativeCoreDevices = _MdNativeCoreDevices();\n")
    anchor = "  void _trackNativeCoreContext(_MdNativeCoreContext? context) {\n"
    overlay.literal(home, "track signed-out Devices inputs", anchor,
                    anchor + "    _nativeCoreDevices.track(_liveNativeDevices(context));\n")
    assist = ("        'nativeCore': {\n"
              "          'revision': _nativeCoreRevision,\n"
              "          'locale': nativeCore.locale.name,\n"
              "          'selected': nativeCore.selected,\n"
              "          'open': nativeCore.open,\n"
              "        },\n")
    anchor = "      if (nativeCore != null)\n" + assist
    overlay.literal(home, "report signed-out Devices inputs", anchor,
                    "      if (nativeCore != null) ...{\n" + assist +
                    "        ..._nativeCoreDevices.report(),\n"
                    "      },\n",
                    previous=anchor + "      if (nativeCore != null) ..._nativeCoreDevices.report(),\n")
    anchor = "      case 'nav':\n"
    devices_nav = ("      case 'nativeCoreDevicesNavigate'\n"
                   "          when (id == 'all' || id?.startsWith('device:') == true) &&\n"
                   "              _acceptNativeCoreDevicesEvent(value, requiresOpen: true):\n")
    overlay.literal(home, "dispatch validated Devices navigation", anchor,
                    anchor + devices_nav, previous=devices_nav + anchor)
    anchor = "      case 'toggle':\n"
    devices_toggle = ("      case 'nativeCoreDevicesToggle'\n"
                      "          when id == 'devices' &&\n"
                      "              _acceptNativeCoreDevicesEvent(value, requiresOpen: false):\n")
    overlay.literal(home, "dispatch validated Devices toggle", anchor,
                    anchor + devices_toggle, previous=devices_toggle + anchor)


def patch_macos_native_all_devices(overlay):
    home = "flutter/lib/mydesk/home_shell.dart"
    page = "flutter/lib/mydesk/pages/all_devices_page.dart"
    anchor = "import '../devices/device_actions.dart' show MdTool;\n"
    overlay.literal(page, "use effective device presence in the All Devices fallback", anchor,
                    "import '../devices/device_actions.dart' show MdTool, mdPeerOnline;\n")
    anchor = "    show MdDeviceKind, MdDevicePrefs, mdKindOf;\n"
    overlay.literal(page, "use the same local device check as effective presence", anchor,
                    "    show MdDeviceKind, MdDevicePrefs, isThisDevice, mdKindOf;\n")
    anchor = "List<Peer> mdPeersWithSelf(List<Peer> peers) {\n"
    overlay.literal(page, "match formatted local IDs in opted-in All Devices", anchor,
                    "List<Peer> mdPeersWithSelf(List<Peer> peers, {bool matchFormattedId = false}) {\n")
    anchor = "  final existingIdx = peers.indexWhere((p) => p.id == selfId);\n"
    overlay.literal(page, "find the local All Devices row", anchor,
                    "  final existingIdx = peers.indexWhere((p) =>\n"
                    "      matchFormattedId ? isThisDevice(p, selfId: selfId) : p.id == selfId);\n")
    anchor = "    final self = list.removeAt(existingIdx);\n"
    overlay.literal(page, "keep one local All Devices row", anchor,
                    anchor + "    if (matchFormattedId) {\n"
                    "      list.removeWhere((p) => isThisDevice(p, selfId: selfId));\n"
                    "    }\n")
    anchor = ("Map<String, Object> mdAllDevicesNative(List<Peer> all) {\n"
              "  final prefs = MdDevicePrefs.instance;\n"
              "  final peers = mdPeersWithSelf(all);\n"
              "  final selfId = MdDevices.instance.selfId;\n")
    overlay.literal(page, "order opted-in All Devices by effective presence", anchor,
                    "Map<String, Object> mdAllDevicesNative(List<Peer> all,\n"
                    "    {bool showPresence = false}) {\n"
                    "  final prefs = MdDevicePrefs.instance;\n"
                    "  final withSelf = mdPeersWithSelf(all, matchFormattedId: showPresence);\n"
                    "  final peers = showPresence\n"
                    "      ? [\n"
                    "          ...withSelf.where(mdPeerOnline),\n"
                    "          ...withSelf.where((p) => !mdPeerOnline(p)),\n"
                    "        ]\n"
                    "      : withSelf;\n"
                    "  final selfId = MdDevices.instance.selfId;\n"
                    "  bool isSelf(Peer p) =>\n"
                    "      showPresence ? isThisDevice(p, selfId: selfId) : p.id == selfId;\n")
    anchor = "    'kind': 'allDevices',\n"
    overlay.literal(page, "mark the effective presence supplied to SwiftUI", anchor,
                    anchor + "    if (swiftUI && showPresence) 'useReportedPresence': true,\n")
    anchor = ("                  'self': p.id == selfId,\n"
              "                  'online': true, // UU 全部设备 shows no online state\n"
              "                  if (p.id == selfId) 'tag': tr('本机'),\n"
              "                  'canConnect': p.id != selfId && p.online,\n"
              "                  if (swiftUI) ...{\n"
              "                    'useLocalName': useLocalNames && p.id != selfId,\n"
              "                    'menu': {\n"
              "                      if (p.id != selfId && mdToolVisible(p, MdTool.fileTransfer))\n"
              "                        'fileTransfer': mdToolLabel(MdTool.fileTransfer),\n"
              "                      for (final item in mdPeerMenuItems(p))\n"
              "                        if (item.value != null &&\n"
              "                            (p.id != selfId || item.value != 'delete'))\n")
    overlay.literal(page, "match Dart and Rust All Devices card state", anchor,
                    "                  'self': isSelf(p),\n"
                    "                  'online': showPresence ? mdPeerOnline(p) : true,\n"
                    "                  if (isSelf(p)) 'tag': tr('本机'),\n"
                    "                  'canConnect': !isSelf(p) &&\n"
                    "                      (showPresence ? mdPeerOnline(p) : p.online),\n"
                    "                  if (swiftUI) ...{\n"
                    "                    if (!showPresence)\n"
                    "                      'useLocalName': useLocalNames && !isSelf(p),\n"
                    "                    'menu': {\n"
                    "                      if (!isSelf(p) && mdToolVisible(p, MdTool.fileTransfer))\n"
                    "                        'fileTransfer': mdToolLabel(MdTool.fileTransfer),\n"
                    "                      for (final item in mdPeerMenuItems(p))\n"
                    "                        if (item.value != null &&\n"
                    "                            (!isSelf(p) || item.value != 'delete'))\n")
    anchor = "        return mdAllDevicesNative(MdDevices.instance.all);\n"
    overlay.literal(home, "report effective presence in opted-in All Devices", anchor,
                    "        return mdAllDevicesNative(MdDevices.instance.all,\n"
                    "            showPresence: _nativePeerPresence);\n")
    begin, end = "// MYDESK_NATIVE_ALL_DEVICES_BEGIN", "// MYDESK_NATIVE_ALL_DEVICES_END"
    helpers = (ROOT / "custom/native_core/home_shell_native_all_devices.dart").read_text()
    overlay.block(home, "native All Devices context helpers",
                  "mixin MdHomeShell<T extends StatefulWidget> on State<T> {",
                  f"{begin}\n{helpers}{end}\n", begin, end)
    keys = "libs/base/src/config/keys.rs"
    anchor = 'pub const OPTION_FLUTTER_PEER_SORTING: &str = "peer-sorting";'
    overlay.literal(keys, "native All Devices preference keys", anchor,
                    'pub const OPTION_MD_ADD_DEVICE_BANNER_DISMISSED: &str = "mydesk-add-device-banner-dismissed";\n'
                    'pub const OPTION_MD_COMPUTER_GROUP_COLLAPSED: &str = "mydesk-device-group-collapsed-computer";\n'
                    'pub const OPTION_MD_MOBILE_GROUP_COLLAPSED: &str = "mydesk-device-group-collapsed-mobile";\n'
                    + anchor)
    prefs = "flutter/lib/mydesk/devices/device_groups.dart"
    anchor = "  bool _loaded = false;\n"
    overlay.literal(prefs, "enable readback when the native All Devices context is sent", anchor,
                    anchor +
                    "  bool _nativePreferences = false;\n\n"
                    "  void enableNativeReadback() => _nativePreferences = true;\n")
    anchor = "  bool get addDeviceBannerDismissed {\n"
    overlay.literal(prefs, "read native All Devices preferences from their local store", anchor,
                    anchor +
                    "    if (_nativePreferences) {\n"
                    "      return bind.mainGetLocalOption(key: addDeviceBannerDismissedKey) == 'Y';\n"
                    "    }\n")
    anchor = "  bool isGroupCollapsed(MdDeviceKind kind) {\n"
    overlay.literal(prefs, "read native device group preferences from their local store", anchor,
                    anchor +
                    "    if (_nativePreferences) {\n"
                    "      return bind.mainGetLocalOption(key: groupCollapsedKey(kind)) == 'Y';\n"
                    "    }\n")
    for check in ("_addDeviceBannerDismissed != dismissed", "_collapsed[kind] != collapsed"):
        anchor = f"    if ({check}) {{\n"
        overlay.literal(prefs, "refresh native preferences after a Dart fallback write", anchor,
                        "    if (_nativePreferences) {\n"
                        "      reload();\n"
                        "      return;\n"
                        "    }\n" + anchor)
    anchor = "import 'devices/device_groups.dart' show MdDevicePrefs;\n"
    overlay.literal(home, "native All Devices group preferences", anchor,
                    "import 'devices/device_groups.dart' show MdDevicePrefs, isThisDevice;\n")
    anchor = "import 'devices/device_actions.dart' show MdDeviceActions, mdPeerOnline;\n"
    overlay.literal(home, "native All Devices menu capabilities", anchor,
                    "import 'devices/device_actions.dart' show MdDeviceActions, MdTool, mdPeerOnline;\n"
                    "import 'remote/auto_unlock.dart' show mdHasSavedOsPassword;\n"
                    "import 'remote/auto_unlock_ui.dart' show mdOsPasswordSupported;\n"
                    "import 'widgets/device_sheets.dart' show mdToolVisible;\n")
    anchor = "  late final _nativeCoreDevices = _MdNativeCoreDevices();\n"
    overlay.literal(home, "native All Devices context tracker", anchor,
                    anchor + "  _MdNativeCoreAllDevices? _nativeCoreAllDevices;\n",
                    previous=anchor + "  late final _nativeCoreAllDevices = _MdNativeCoreAllDevices();\n")
    anchor = "    _nativeCoreDevices.track(_liveNativeDevices(context));\n"
    overlay.literal(home, "track All Devices eligibility", anchor,
                    anchor + "    _nativeCoreAllDevices?.trackRoute(\n"
                    "        context == null || gFFI.userModel.isLogin ? null : shellNav);\n",
                    previous=anchor + "    _nativeCoreAllDevices.trackRoute(\n"
                    "        context == null || gFFI.userModel.isLogin ? null : shellNav.nav);\n")
    anchor = "      if (native) 'page': _page(current.page, peer),\n"
    overlay.literal(home, "report signed-out All Devices inputs", anchor,
                    anchor + "      if (nativeCore != null && native)\n"
                    "        ..._nativeAllDevicesReport(current.page),\n")
    anchor = "      case 'page' when id == 'reloadLocal' && MdShell.swiftUIPages:\n"
    overlay.literal(home, "dispatch validated All Devices actions", anchor,
                    "      case 'nativeCoreAllDevicesAction':\n"
                    "        _onNativeAllDevicesAction(id, value);\n" + anchor)
    anchor = "      case 'page':\n        mdAllDevicesNativeEvent(\n"
    overlay.literal(home, "keep Dart All Devices actions on their originating page", anchor,
                    "      case 'nativeCoreAllDevicesFallback'\n"
                    "          when isWindows && _nativeCoreOptIn == true &&\n"
                    "              _liveNativeCoreContext() != null &&\n"
                    "              shellNav.nav == MdNav.allDevices:\n" + anchor)


def patch_macos_native_favorites(overlay):
    home = "flutter/lib/mydesk/home_shell.dart"
    page = "flutter/lib/mydesk/pages/favorites_page.dart"
    anchor = "Map<String, Object?> mdFavoritesNative() {\n"
    overlay.literal(page, "opt in to Favorites presence", anchor,
                    "Map<String, Object?> mdFavoritesNative({bool showPresence = false}) {\n")
    anchor = "        {'id': p.id, 'name': mdDisplayName(p), 'symbol': mdPlatformSymbol(p)},\n"
    overlay.literal(page, "match Dart and Rust Favorites row presence", anchor,
                    "        {\n"
                    "          'id': p.id,\n"
                    "          'name': mdDisplayName(p),\n"
                    "          'symbol': mdPlatformSymbol(p),\n"
                    "          if (showPresence) 'online': mdPeerOnline(p),\n"
                    "        },\n")
    anchor = "          ...mdFavoritesNative(),\n"
    overlay.literal(home, "report effective presence in opted-in Favorites", anchor,
                    "          ...mdFavoritesNative(showPresence: _nativePeerPresence),\n")
    begin, end = "// MYDESK_NATIVE_FAVORITES_BEGIN", "// MYDESK_NATIVE_FAVORITES_END"
    helpers = (ROOT / "custom/native_core/home_shell_native_favorites.dart").read_text()
    overlay.block(home, "native Favorites context helpers",
                  "mixin MdHomeShell<T extends StatefulWidget> on State<T> {",
                  f"{begin}\n{helpers}{end}\n", begin, end)
    anchor = "  _MdNativeCoreAllDevices? _nativeCoreAllDevices;\n"
    overlay.literal(home, "native Favorites context tracker", anchor,
                    anchor + "  _MdNativeCoreFavorites? _nativeCoreFavorites;\n")
    anchor = "    if (context == _nativeCoreContext) return;\n"
    overlay.literal(home, "track Favorites eligibility", anchor,
                    "    _nativeCoreFavorites?.trackRoute(\n"
                    "        context == null || gFFI.userModel.isLogin ? null : shellNav);\n" + anchor)
    anchor = "      if (native) 'page': _page(current.page, peer),\n"
    overlay.literal(home, "report signed-out Favorites inputs", anchor,
                    "      if (nativeCore != null && native)\n"
                    "        ..._nativeFavoritesReport(current.page),\n" + anchor)
    anchor = "      case 'nativeCoreAllDevicesAction':\n"
    overlay.literal(home, "dispatch validated Favorites actions", anchor,
                    "      case 'nativeCoreFavoritesAction':\n"
                    "        await _onNativeFavoritesAction(id, value);\n" + anchor)
    anchor = "      case 'page' when mdHomePage(shellNav).page == MdNav.favorites:\n"
    overlay.literal(home, "keep Dart Favorites actions on their originating page", anchor,
                    "      case 'nativeCoreFavoritesFallback'\n"
                    "          when _nativeCoreOptIn == true &&\n"
                    "              _liveNativeCoreContext() != null &&\n"
                    "              shellNav.nav == MdNav.favorites:\n" + anchor)


def patch_native_core_assist_page(overlay):
    page = "flutter/lib/mydesk/pages/assist_page.dart"
    overlay.literal(page, "share the Assist setup sample with the Dart fallback",
                    "Map<String, Object?> mdAssistNative() {\n",
                    "Map<String, Object?> mdAssistNative({List<MdSetupItem>? setupItems, bool? service}) {\n",
                    previous="Map<String, Object?> mdAssistNative({List<MdSetupItem>? setupItems}) {\n")
    anchor = "          _MdAssistService.want ?? !mainGetBoolOptionSync(kOptionStopService),\n"
    overlay.literal(page, "share the Assist service sample with the Dart fallback", anchor,
                    "          service ?? _MdAssistService.want ?? !mainGetBoolOptionSync(kOptionStopService),\n")
    overlay.literal(page, "use the same setup rows for the Assist fallback",
                    "  final setup = MdSetupState.instance.items();\n",
                    "  final setup = setupItems ?? MdSetupState.instance.items();\n")
    overlay.literal(page, "pass the rechecked Assist setup sample to the Dart handler",
                    "    VoidCallback changed) async {\n",
                    "    VoidCallback changed, {List<MdSetupItem>? setupItems,\n"
                    "    Future<bool> Function()? canApplyService}) async {\n",
                    previous="    VoidCallback changed, {List<MdSetupItem>? setupItems}) async {\n")
    overlay.literal(page, "dispatch the exact setup row checked for the Assist action",
                    "      final items = MdSetupState.instance.items();\n",
                    "      final items = setupItems ?? MdSetupState.instance.items();\n")
    sources = ROOT / "custom/native_core"
    begin, end = "// MYDESK_NATIVE_ASSIST_INPUTS_BEGIN", "// MYDESK_NATIVE_ASSIST_INPUTS_END"
    overlay.block(page, "native Assist inputs", "class _MdAssistService {",
                  f"{begin}\n{(sources / 'assist_page_inputs.dart').read_text()}{end}\n",
                  begin, end)

    home = "flutter/lib/mydesk/home_shell.dart"
    anchor = "import 'pages/assist_page.dart' show mdAssistNative, mdAssistNativeEvent;\n"
    overlay.literal(home, "native Assist input producer", anchor,
                    "import 'pages/assist_page.dart'\n"
                    "    show mdAssistNative, mdAssistNativeEvent, mdAssistNativeInputs;\n")
    begin, end = "// MYDESK_NATIVE_ASSIST_PAGE_BEGIN", "// MYDESK_NATIVE_ASSIST_PAGE_END"
    overlay.block(home, "native Assist page context helpers",
                  "mixin MdHomeShell<T extends StatefulWidget> on State<T> {",
                  f"{begin}\n{(sources / 'home_shell_native_assist.dart').read_text()}{end}\n",
                  begin, end)
    anchor = "  _MdNativeCoreContext? _nativeCoreContext;\n"
    overlay.literal(home, "native Assist page context tracker", anchor,
                    "  _MdNativeCoreAssistPage? _nativeCoreAssistPage;\n" + anchor)
    anchor = "    _nativeCoreFavorites?.trackRoute(\n"
    overlay.literal(home, "track Assist page eligibility", anchor,
                    "    if (context == null || !_showsNativeAssistPage) {\n"
                    "      _nativeCoreAssistPage?.clear();\n"
                    "    }\n" + anchor)
    anchor = "        ..._nativeAllDevicesReport(current.page),\n"
    hide_flutter = "      'hideFlutter': _hideFlutter(routes, native: native),\n"
    assist_entry = ("      if (nativeCore != null && native && current.page == MdNav.assist)\n"
                    "        'nativeCoreAssistPage': _nativeCoreAssistPage?.report,\n")
    overlay.literal(home, "report the opted-in Assist page context", anchor + hide_flutter,
                    anchor + assist_entry + hide_flutter)
    anchor = "      case MdNav.assist:\n        return mdAssistNative();\n"
    overlay.literal(home, "sample Assist inputs and fallback together", anchor,
                    "      case MdNav.assist:\n"
                    "        if (_nativeCoreOptIn == true && _liveNativeCoreContext() != null) {\n"
                    "          return _nativeAssistPage();\n"
                    "        }\n"
                    "        return mdAssistNative();\n")
    anchor = "      case 'page' when mdHomePage(shellNav).page == MdNav.assist:\n"
    overlay.literal(home, "dispatch Assist actions to the existing Dart handlers", anchor,
                    "      case 'nativeCoreAssistPageAction':\n"
                    "      case 'nativeCoreAssistPageFallback':\n"
                    "        await _onNativeAssistPageAction(id, value);\n"
                    + anchor,
                    previous=("      case 'nativeCoreAssistPageAction':\n"
                              "        await _onNativeAssistPageAction(id, value);\n"
                              "      case 'nativeCoreAssistPageFallback' when _acceptsNativeAssistEvent:\n"
                              + anchor))


def patch_native_core_presentations(overlay):
    sources = ROOT / "custom/native_core"
    service = "flutter/lib/mydesk/widgets/service_reload_notice.dart"
    begin, end = "// MYDESK_NATIVE_NOTICE_INPUTS_BEGIN", "// MYDESK_NATIVE_NOTICE_INPUTS_END"
    overlay.block(service, "native service reload inputs", "class MdServiceReloadNotice extends StatefulWidget {",
                  f"{begin}\n{(sources / 'service_notice_inputs.dart').read_text()}{end}\n", begin, end)
    lock = "flutter/lib/mydesk/security/lock_native.dart"
    begin, end = "// MYDESK_NATIVE_LOCK_INPUTS_BEGIN", "// MYDESK_NATIVE_LOCK_INPUTS_END"
    overlay.block(lock, "native lock inputs", "class MdLockNative extends ChangeNotifier {",
                  f"{begin}\n{(sources / 'lock_cover_inputs.dart').read_text()}{end}\n", begin, end)
    incoming = "flutter/lib/mydesk/widgets/incoming_banner.dart"
    begin, end = "// MYDESK_NATIVE_INCOMING_INPUTS_BEGIN", "// MYDESK_NATIVE_INCOMING_INPUTS_END"
    overlay.block(incoming, "native incoming inputs", "extension MdIncomingNative on MdIncomingState {",
                  f"{begin}\n{(sources / 'incoming_inputs.dart').read_text()}{end}\n", begin, end)
    anchor = ("  Map<String, Object?> nativeTimers() {\n"
              "    final sessions = _sessions;\n"
              "    final now = DateTime.now();")
    overlay.literal(incoming, "share the same clock sample with Dart fallback timers", anchor,
                    "  Map<String, Object?> nativeTimers({DateTime? sampledAt}) {\n"
                    "    final sessions = _sessions;\n"
                    "    final now = sampledAt ?? DateTime.now();")
    for message in ("Could not read incoming session status", "Could not send incoming disconnect request"):
        overlay.literal(incoming, "redact incoming session errors",
                        "    } catch (error) {\n" + f"      debugPrint('{message}: $error');",
                        "    } catch (_) {\n" + f"      debugPrint('{message}');")
    home = "flutter/lib/mydesk/home_shell.dart"
    anchor = "import 'widgets/service_reload_notice.dart' show MdServiceReload;\n"
    overlay.literal(home, "native service reload input producer", anchor,
                    "import 'widgets/service_reload_notice.dart' show MdServiceReload, MdServiceReloadNative;\n")
    anchor = "import 'widgets/incoming_banner.dart' show MdIncomingNative, MdIncomingState;\n"
    overlay.literal(home, "native incoming input producer", anchor,
                    "import 'widgets/incoming_banner.dart' show MdIncomingCoreInputs, MdIncomingNative, MdIncomingState;\n")
    begin, end = "// MYDESK_NATIVE_PRESENTATIONS_BEGIN", "// MYDESK_NATIVE_PRESENTATIONS_END"
    dart = "".join((sources / name).read_text() for name in
                   ("home_shell_native_notice.dart", "home_shell_native_incoming.dart",
                    "home_shell_native_lock.dart"))
    overlay.block(home, "native presentation contexts", "mixin MdHomeShell<T extends StatefulWidget> on State<T> {",
                  f"{begin}\n{dart}{end}\n", begin, end)
    anchor = "  final _subs = <StreamSubscription<dynamic>>[];\n"
    overlay.literal(home, "native presentation revisions", anchor,
                    "  _MdNativePresentation? _nativeCoreNotice;\n"
                    "  _MdNativePresentation? _nativeCoreIncoming;\n"
                    "  _MdNativePresentation? _nativeCoreLock;\n" + anchor)
    anchor = "  void shellChanged() {\n"
    overlay.literal(home, "clear native presentation contexts on loss of eligibility", anchor,
                    anchor + "    if (_nativeCoreOptIn == true && !_nativePresentationEligible) {\n"
                    "      _nativeCoreNotice?.clear();\n"
                    "      _nativeCoreIncoming?.clear();\n"
                    "      _nativeCoreLock?.clear();\n"
                    "    }\n")
    anchor = "      MdShell.incomingTimers(MdIncomingState.instance.nativeTimers());\n"
    overlay.literal(home, "include a revisioned clock sample for the native incoming view", anchor,
                    "      _sendNativeIncomingTimers();\n")
    anchor = "    if (!mounted) return;\n    if (MdLockNative.showing) {\n"
    overlay.literal(home, "dispatch native cover actions before the legacy cover cases", anchor,
                    "    if (!mounted) return;\n"
                    "    if (type == 'nativeCoreLockAction') {\n"
                    "      await _onNativeLockAction(id, value);\n"
                    "      return;\n"
                    "    }\n"
                    "    if (type == 'nativeCoreIncomingAction') {\n"
                    "      await _onNativeIncomingAction(id, value);\n"
                    "      return;\n"
                    "    }\n"
                    "    if (MdLockNative.showing) {\n")
    anchor = """      // Native lock cover over the whole window (no sidebar or top bar).
      MdShell.update({
        'on': true,
        'blocked': routes.blocked,
        'dim': routes.dim,
        'full': MdLockNative.instance.state(inlinePin: MdShell.swiftUIPages),
        'hideFlutter': _hideFlutter(routes),
      });
"""
    lock_report = ("      _nativeCoreNotice?.clear();\n"
                   "      _nativeCoreIncoming?.clear();\n"
                   + anchor.replace("MdShell.update({", "final report = <String, Object?>{")
                   .replace("      });", "      };\n"
                            "      _reportNativeLock(report);\n"
                            "      MdShell.update(report);"))
    overlay.literal(home, "report the opt-in macOS lock cover context", anchor, lock_report,
                    previous=lock_report.replace("state(inlinePin: MdShell.swiftUIPages)", "state()"))
    anchor = "      case 'notice':\n"
    overlay.literal(home, "dispatch validated notice actions", anchor,
                    "      case 'nativeCoreNoticeAction':\n"
                    "        _onNativeNoticeAction(id, value);\n" + anchor)


def patch_native_core_top_bar(overlay):
    home = "flutter/lib/mydesk/home_shell.dart"
    sources = ROOT / "custom/native_core"
    anchor = "import 'package:flutter/material.dart';\n"
    overlay.literal(home, "Share the Dart peer ID formatting rule", anchor, anchor +
                    "import 'package:flutter_hbb/common/formatter/id_formatter.dart' show formatID;\n")
    begin = "// MYDESK_NATIVE_TOP_BAR_BEGIN"
    end = "// MYDESK_NATIVE_TOP_BAR_END"
    overlay.block(home, "native top bar producer", "mixin MdHomeShell<T extends StatefulWidget> on State<T> {",
                  f"{begin}\n{(sources / 'home_shell_native_top_bar.dart').read_text()}{end}\n",
                  begin, end)
    anchor = "  _MdNativePresentation? _nativeCoreNotice;\n"
    overlay.literal(home, "track the native top bar revision", anchor,
                    "  _MdNativePresentation? _nativeCoreTopBar;\n"
                    "  String? _nativeTopBarAvatar;\n" + anchor)
    anchor = "      _trackNativeCoreContext(_liveNativeCoreContext());\n"
    overlay.literal(home, "invalidate a covered top bar", anchor,
                    anchor + "      if (!_nativePresentationEligible || shellFullWindow) {\n"
                    "        _nativeCoreTopBar?.clear();\n"
                    "      }\n")
    anchor = "      case 'peerMenu':\n"
    overlay.literal(home, "dispatch native top bar actions", anchor,
                    "      case 'nativeCoreTopBarAction':\n"
                    "        await _onNativeTopBarAction(id, value);\n" + anchor)
    anchor = "  Future<void> _onTool(String? id, int? value) async {\n"
    overlay.literal(home, "pass a live revision check to top bar effects", anchor,
                    "  Future<void> _onTool(String? id, int? value, {bool Function()? stillCurrent}) async {\n")
    anchor = "    if (await mdRemoteBlocked() || !mounted) return;\n    switch (id) {\n"
    overlay.literal(home, "recheck native top bar after the remote guard", anchor,
                    "    if (await mdRemoteBlocked() || !mounted || stillCurrent?.call() == false) return;\n"
                    "    switch (id) {\n")


def patch_native_core_main_effects(overlay):
    directory = "flutter/lib/mydesk/i18n"
    catalog = "// Generated from the MyDesk Dart dictionaries by custom/apply.py.\n"
    literal = (r"'(?:[^'\\$\x00-\x1f]|\\['\"\\nrt$])*'"
               r'|"(?:[^"\\$\x00-\x1f]|\\[\'"\\nrt$])*"')
    entry = re.compile(rf"\s*({literal})\s*:\s*({literal})\s*,")
    escapes = {"n": "\n", "r": "\r", "t": "\t"}

    def decode(value):
        return re.sub(r"\\(.)", lambda match: escapes.get(match[1], match[1]), value[1:-1])

    for file, dart, rust in (("en", "mdEn", "EN"), ("zh_tw", "mdZhTW", "ZH_TW")):
        path = f"{directory}/{file}.dart"
        source = overlay.read(path).decode("utf-8")
        table = re.fullmatch(
            rf"(?:[ \t]*//[^\r\n]*\r?\n)*\s*const Map<String, String> {dart} = \{{(.*)\}};\s*",
            source, re.S)
        if table is None:
            raise PatchError(f"{path}: expected a literal MyDesk translation map")
        body = table[1]
        entries = {}
        pos = 0
        while body[pos:].strip():
            comment = re.match(r"\s*//[^\r\n]*", body[pos:])
            if comment:
                pos += comment.end()
                continue
            pair = entry.match(body, pos)
            if not pair:
                line = source.count("\n", 0, table.start(1) + pos) + 1
                raise PatchError(f"{path}:{line}: unsupported Dart translation entry")
            key, value = map(decode, pair.groups())
            if key in entries:
                raise PatchError(f"{path}: duplicate MyDesk translation key {key!r}")
            entries[key] = value
            pos = pair.end()

        catalog += f"\nconst {rust}: &[(&str, &str)] = &[\n"
        for key, value in sorted(entries.items()):
            k, v = (json.dumps(s, ensure_ascii=False) for s in (key, value))
            catalog += f"    ({k}, {v}),\n"
        catalog += "];\n"
    path = "custom/native_core/locale_catalog.rs"
    output = catalog.encode("utf-8")
    current = overlay.read(path, optional=True)
    overlay.outputs[path] = output
    overlay.matched(path, "generate Rust locale catalog", "applied" if current == output else "upstream")

    anchor = "        rustdesk_core_main();\n"
    overlay.literal("flutter/macos/Runner/MainFlutterWindow.swift",
                    "Start main UI status before the AppKit host attaches",
                    anchor, anchor + "        MdNativeCore.prepareMain()\n")
    runner = "flutter/windows/runner/main.cpp"
    trim = ("  // Remove possible trailing whitespace from command line arguments\n"
            "  for (auto& argument : command_line_arguments) {\n"
            '    argument.erase(argument.find_last_not_of(" \\n\\r\\t"));\n'
            "  }\n")
    overlay.literal(runner, "defer argument handling until the Rust option is available",
                    trim + "\n  int args_len = 0;\n", "  int args_len = 0;\n")
    anchor = "  free_c_args(c_args, args_len);\n"
    overlay.literal(runner, "preserve opted-in session arguments before instance routing",
                    anchor, anchor + '''  using CoreOption = int (*)();
  const auto native_core_enabled = reinterpret_cast<CoreOption>(
      GetProcAddress(hInstance, "md_native_core_option_enabled"));
  const bool native_core = native_core_enabled && native_core_enabled() == 0;
  if (!native_core) {
''' + re.sub(r"^", "  ", trim.rstrip("\n"), flags=re.M) + "\n  }\n")
    anchor = "  command_line_arguments.insert(command_line_arguments.end(), rust_args.begin(), rust_args.end());\n"
    overlay.literal(runner, "Start main UI status after Windows instance routing",
                    anchor, '''  if (native_core) {
    is_install_page =
        std::find(rust_args.begin(), rust_args.end(), installParam) != rust_args.end() ||
        std::find(command_line_arguments.begin(), command_line_arguments.end(),
                  installParam) != command_line_arguments.end();
  }
  if (native_core && !is_cm_page && !is_install_page) {
    using PrepareMain = int (*)();
    if (auto prepare = reinterpret_cast<PrepareMain>(
            GetProcAddress(hInstance, "md_native_core_prepare_main"))) {
      prepare();
    }
  }

''' + anchor)
    core_main = "src/core_main.rs"
    anchor = "    let mut param_array = vec![];\n"
    overlay.literal(core_main, "escape credentials for opted-in warm desktop launches", anchor,
                    anchor + '''    let native_launch = cfg!(any(target_os = "macos", target_os = "windows"))
        && config::LocalConfig::get_option(keys::OPTION_MD_NATIVE_CORE) == "Y";
    let launch_value = |value: String| {
        #[cfg(any(target_os = "macos", target_os = "windows"))]
        if native_launch {
            return crate::native_core::bootstrap::encode_launch_query(&value);
        }
        value
    };
''')
    for key in ("password", "switch_uuid"):
        anchor = f'                    param_array.push(format!("{key}={{{key}}}"));'
        overlay.literal(core_main, f"keep the forwarded {key} opaque", anchor,
                        f'                    param_array.push(format!("{key}={{}}", launch_value({key})));')
    anchor = ("                authority = Some((&arg.to_string()[2..]).to_owned());\n"
              "                id = args.next();\n")
    overlay.literal(core_main, "prevent CLI credentials crossing launch targets", anchor,
                    '''                if native_launch && authority.is_some() {
                    return Some(Vec::new());
                }
''' + anchor + '''                if native_launch && id.as_deref().map_or(true, |id| {
                    id.trim().is_empty() || id.starts_with("--")
                }) {
                    return Some(Vec::new());
                }
''')


def patch_native_core_bootstrap(overlay):
    main = "flutter/lib/main.dart"
    sources = ROOT / "custom/native_core"
    desktop = 'all(any(target_os = "macos", windows), feature = "flutter")'
    for signature in ("remove_port_forward(&self, port: i32)",
                      "add_port_forward(&self, port: i32, remote_host: String, remote_port: i32)"):
        anchor = f"    pub fn {signature} {{\n"
        overlay.literal("src/ui_session_interface.rs", "Serialize TCP rule edits from both windows",
                        anchor, anchor + f"        #[cfg({desktop})]\n"
                        "        let _edit = crate::native_core::port_forward::lock_session_edits();\n")
    anchor = "        let pf = (port, remote_host, remote_port);\n"
    overlay.literal("src/ui_session_interface.rs", "Check legacy TCP rule ports globally",
                    anchor, f'''        #[cfg({desktop})]
        if crate::native_core::port_forward::check_local_port(&config, port).is_err() {{
            return;
        }}
''' + anchor)
    ffi = "src/flutter_ffi.rs"
    prefix = '"md-native-port-forward-session:"'
    anchor = '        if key.starts_with("download-data-") {\n'
    overlay.literal(ffi, "Edit a port-forward rule from its active session", anchor,
                    f'''        #[cfg({desktop})]
        if let Some(command) = key.strip_prefix({prefix}) {{
            return crate::native_core::port_forward::session_command(command);
        }}
''' + anchor)
    anchor = '    if key.starts_with("verified-download-url-") {\n'
    overlay.literal(ffi, "Keep port-forward writes on the asynchronous bridge", anchor,
                    f'''    #[cfg({desktop})]
    if key.starts_with({prefix}) {{
        return SyncReturn(String::new());
    }}
''' + anchor)
    anchor = "            for d in pfs {\n                sender.send(Data::AddPortForward(d)).ok();\n            }\n"
    overlay.literal("src/ui_session_interface.rs", "Restore saved main-window TCP rules",
                    anchor, """            #[cfg(all(any(target_os = "macos", windows), feature = "flutter"))]
            let native_saved_rules = crate::native_core::port_forward::restore(&handler, &sender);
            #[cfg(not(all(any(target_os = "macos", windows), feature = "flutter")))]
            let native_saved_rules = false;
            if !native_saved_rules {
                for d in pfs {
                    sender.send(Data::AddPortForward(d)).ok();
                }
            }
""")
    anchor = "                        if port <= 0 || remote_port <= 0 {\n"
    overlay.literal("src/ui_session_interface.rs", "Keep one listener per saved TCP rule", anchor,
                    "                        if port <= 0 || remote_port <= 0 ||\n"
                    "                            (native_saved_rules && queues.contains_key(&port)) {\n")
    overlay.asset("flutter/lib/session_bootstrap.dart", (sources / "session_bootstrap.dart").read_bytes())
    overlay.asset("flutter/test/native_core_bootstrap_parity_test.dart",
                  (sources / "bootstrap_parity_test.dart").read_bytes())
    home_shell = "flutter/lib/mydesk/home_shell.dart"
    anchor = "import 'account.dart';\n"
    overlay.literal(home_shell, "read the standalone device account scope", anchor,
                    anchor + "import 'account/native_account_data.dart' show MdNativeAccountData;\n")
    begin, end = "// MYDESK_NATIVE_BOOTSTRAP_DEVICES_BEGIN", "// MYDESK_NATIVE_BOOTSTRAP_DEVICES_END"
    overlay.block(home_shell, "standalone Devices routes",
                  "mixin MdHomeShell<T extends StatefulWidget> on State<T> {",
                  f"{begin}\n{(sources / 'home_shell_native_bootstrap.dart').read_text()}{end}\n",
                  begin, end)
    anchor = "/// Basic window and launch properties.\n"
    bootstrap_imports = """import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:uni_links/uni_links.dart' show getInitialLink, linkStream;

import 'desktop/pages/desktop_home_page.dart' show mdDispatchDesktopWindowCall;
import 'mydesk/account.dart' show mdConfirmLogOut;
import 'mydesk/account/md_login_sheet.dart' show mdLogin;
import 'mydesk/devices.dart' show MdDevices;
import 'mydesk/i18n/i18n.dart' show MdI18n, tr;
import 'mydesk/native/md_native.dart' show mdNativeCall;
import 'mydesk/native/md_sheet.dart' show MdSheet;
import 'mydesk/native/md_shell.dart' show MdShell, mdRemoteBlocked;
import 'mydesk/pages/account_page.dart' show MdAccountNative, mdAccountNative, mdAccountNativeEvent;
import 'mydesk/pages/assist_page.dart' show mdAssistNativeEvent, mdAssistNativeInputs;
import 'mydesk/pages/server_settings_page.dart' show showMdAbout;
import 'mydesk/security/app_lock.dart' show MdAppLock;
import 'mydesk/security/lock_native.dart' show MdLockNative;
import 'mydesk/settings/settings_model.dart' show MdSettings;
import 'mydesk/settings/settings_native.dart' show MdNativeSettings;
import 'mydesk/settings/settings_page.dart' show showMdSettings;
import 'mydesk/update.dart' show mdUpdatePending, showMdCheckUpdate, showMdUpdateDialog;
import 'mydesk/widgets/incoming_banner.dart' show MdIncomingCoreInputs, MdIncomingNative, MdIncomingState;
import 'mydesk/widgets/lock_view.dart' show MdLockView;
import 'mydesk/widgets/relay_guide.dart' show kMdOpenLogin, kMdOpenRelaySettings, openMdRelaySettings;
import 'mydesk/widgets/service_reload_notice.dart' show MdServiceReload, MdServiceReloadNative;
import 'mydesk/widgets/setup_cards.dart' show MdSetupState;

part 'session_bootstrap.dart';

"""
    devices_import = "import 'mydesk/devices.dart' show MdDevices;\n"
    standalone_imports = """import 'mydesk/devices/device_actions.dart' show MdDeviceActions;
import 'mydesk/devices/device_groups.dart' show MdDevicePrefs;
import 'mydesk/home.dart' show MdNav, MdNavState;
import 'mydesk/home_shell.dart' show MdBootstrapDevices;
import 'mydesk/pages/device_page_native.dart' show MdDeviceNative;
import 'mydesk/remote_sessions/remote_sessions.dart' show MdRemoteSessions;
import 'mydesk/wallpaper/wallpaper_service.dart' show MdWallpapers;
"""
    previous_bootstrap_imports = bootstrap_imports.replace(devices_import, devices_import + standalone_imports)
    overlay.literal(main, "session bootstrap imports", anchor,
                    previous_bootstrap_imports.replace("show MdNav, MdNavState;", "show MdNav, MdNavState, MyDeskHome;") + anchor,
                    previous=(previous_bootstrap_imports + anchor, bootstrap_imports + anchor, """import 'package:uni_links/uni_links.dart' show getInitialLink, linkStream;

import 'desktop/pages/desktop_home_page.dart' show mdDispatchDesktopWindowCall;
import 'mydesk/connect.dart' show mdConnect;
import 'mydesk/i18n/i18n.dart' show MdI18n, tr;
import 'mydesk/native/md_native.dart' show mdNativeCall;
import 'mydesk/native/md_shell.dart' show MdShell;
import 'mydesk/security/app_lock.dart' show MdAppLock;
import 'mydesk/widgets/incoming_banner.dart' show MdIncomingState;
import 'mydesk/widgets/relay_guide.dart' show kMdOpenLogin, kMdOpenRelaySettings;

part 'session_bootstrap.dart';

""" + anchor))
    overlay.literal(main, "omit launch credentials from logs and session globals",
                    '  debugPrint("launch args: $args");\n  kBootArgs = List.from(args);\n',
                    "  kBootArgs = args.isNotEmpty && args.first == 'multi_window'\n"
                    "      ? []\n"
                    "      : List.from(args);\n")
    caches = ("  await Future.wait([gFFI.abModel.loadCache(), gFFI.groupModel.loadCache()]);\n"
              "  gFFI.userModel.refreshCurrentUser();\n")
    mount = ("  runApp(App());\n"
             "  if (!bind.isIncomingOnly()) MdServerSettings.instance.start(); // MYDESK_UI\n")
    overlay.literal(main, "native main can start independently of Flutter home",
                    caches + mount,
                    "  if (await _MdSessionBootstrap.start()) return;\n"
                    "  await _loadMainCaches();\n" + mount)
    anchor = "void runMobileApp() async {\n"
    overlay.literal(main, "reuse legacy main cache initialization during recovery", anchor,
                    "Future<void> _loadMainCaches() async {\n" + caches + "}\n\n" + anchor)
    anchor = "class App extends StatefulWidget {\n"
    overlay.literal(main, "keep the main navigator through recovery", anchor,
                    anchor + "  App({this.bootstrapRecovery});\n\n"
                    "  final ValueListenable<bool>? bootstrapRecovery;\n\n")
    overlay.literal(main, "keep Flutter home unmounted during native startup",
                    "          home: isDesktop\n              ? const DesktopTabPage()\n",
                    "          home: isDesktop\n"
                    "              ? _MdSessionBootstrap.desktopHome(widget.bootstrapRecovery)\n")

    shell = "flutter/lib/mydesk/native/md_shell.dart"
    anchor = "  static MdShellEvent? _onEvent;\n"
    old_release = anchor + """  static VoidCallback? onBootstrapFailure;

  static bool acceptBootstrap() {
    if (available != true) return false;
    flutterHidden.value = true;
    active.value = true;
    return true;
  }

  static Future<void> releaseBootstrap(Duration timeout) async {
    flutterHidden.value = false;
    active.value = false;
    try {
      final off = await mdNativeCall<bool>('shellUpdate', const {'on': false})
          .timeout(timeout);
      if (off == true) return;
    } catch (_) {}
    _fallBack();
  }
"""
    overlay.literal(shell, "manage the session-only shell lifecycle", anchor, anchor + """  static VoidCallback? onBootstrapFailure;

  static Future<void> releaseBootstrap(Duration timeout) async {
    _fallBack(notifyHost: false);
    available ??= false;
    try {
      await mdNativeCall<bool>('shellUpdate', const {
        'on': false, 'bootstrapRelease': true,
      })
          .timeout(timeout);
    } catch (_) {
      debugPrint('Native shell did not acknowledge recovery');
    }
  }
""", previous=(old_release, anchor + "  static VoidCallback? onBootstrapFailure;\n"))
    anchor = "        available = ok;\n"
    overlay.literal(shell, "keep a timed-out probe from reclaiming the main window", anchor,
                    "        if (available == false) return false;\n" + anchor)
    overlay.literal(shell, "disable native presentation before releasing the host",
                    "  static void _fallBack() {\n",
                    "  static void _fallBack({bool notifyHost = true}) {\n")
    anchor = "    if (isMacOS) mdNativeCall<bool>('shellUpdate', const {'on': false});\n"
    overlay.literal(shell, "avoid sending the macOS release twice", anchor,
                    "    if (isMacOS && notifyHost) {\n"
                    "      mdNativeCall<bool>('shellUpdate', const {'on': false});\n"
                    "    }\n")
    anchor = "    mdNativeResetCapabilities();\n"
    overlay.literal(shell, "recover the legacy main when the host fails", anchor,
                    anchor + "    onBootstrapFailure?.call();\n")

    assist = "flutter/lib/mydesk/pages/assist_page.dart"
    anchor = "        if (ok) await (on ? model.startService() : model.stopService());\n"
    overlay.literal(assist, "keep a stale standalone service action from applying", anchor,
                    "        if (ok && (canApplyService == null || await canApplyService())) {\n"
                    "          await (on ? model.startService() : model.stopService());\n"
                    "        }\n")
    incoming = "flutter/lib/mydesk/widgets/incoming_banner.dart"
    overlay.literal(incoming, "omit incoming-session data from parse failures",
                    "    } catch (error) {\n      debugPrint('Could not read incoming session status: $error');\n",
                    "    } catch (_) {\n      debugPrint('Could not read incoming session status');\n")

    home = HOME_PAGE
    anchor = "class DesktopHomePage extends StatefulWidget {\n"
    import_main = "import 'package:flutter_hbb/main.dart' show mdSessionBootstrapOwnsDispatcher;\n"
    overlay.literal(home, "share dispatcher ownership with the legacy home", anchor, import_main + "\n" + anchor)
    # Lift the existing desktop method handler so the session-only bootstrap
    # and the legacy widget share the same window commands.
    start = "    screenToMap(window_size.Screen screen) => {"
    listener = "    _uniLinksSubscription = listenUniLinks();\n"
    replacement = ("    if (!mdSessionBootstrapOwnsDispatcher) {\n"
                   "      rustDeskWinManager.setMethodHandler((call, _) => mdDispatchDesktopWindowCall(call));\n"
                   + "  " + listener + "    }\n")
    code = overlay.read(home).decode("utf-8").replace("\r\n", "\n")
    if start in code:
        service = code[code.index(start):code.index(listener) + len(listener)]
        outer = service.split("    bool isChattyMethod", 1)[0]
        handler_start = "      if (call.method == kWindowMainWindowOnTop) {"
        handler = service[service.index(handler_start):service.rindex("    });\n")]
        original = service
        outer = "\n".join(line[4:] if line else "" for line in outer.split("\n"))
        handler = "\n".join(line[4:] if line else "" for line in handler.split("\n"))
        handler = handler.replace("catch (e)", "catch (_)").replace(
            " '${call.arguments}'", "").replace(": $e\"", "\"")
        shared = ("\nMap<String, dynamic> " + outer
                  + "Future<dynamic> mdDispatchDesktopWindowCall(MethodCall call) async {\n"
                  + "  if (mdHandleMainWindowCall(call.method)) return null;\n"
                  + handler + "}\n")
        tail = "Future<void> setPasswordDialog({VoidCallback? notEmptyCallback}) async {\n"
        overlay.literal(home, "expose the shared desktop method handler", tail, shared + "\n" + tail)
    else:
        original = replacement
    overlay.literal(home, "only the active bootstrap installs desktop dispatch", original, replacement)
    anchor = "      password: call.arguments['password'],\n"
    overlay.literal(home, "keep the session launch password kind",
                    anchor,
                    anchor + "      isSharedPassword: mdSessionBootstrapOwnsDispatcher\n"
                    "          ? call.arguments['isSharedPassword'] as bool? : null,\n")
    anchor = "    rustDeskWinManager.registerActiveWindowListener(onActiveWindowChanged);\n"
    overlay.literal(home, "keep a single application close handler through recovery", anchor,
                    "    if (!mdSessionBootstrapOwnsDispatcher) {\n  " + anchor + "    }\n")
    model = "flutter/lib/models/model.dart"
    anchor = "  onUrlSchemeReceived(Map<String, dynamic> evt) {\n    final url = evt['url'].toString().trim();\n"
    overlay.literal(model, "deliver Rust URL events through the session bootstrap", anchor,
                    anchor + "    if (mdSessionBootstrapHandleUrl(url)) return;\n")
    anchor = "import 'dart:convert';\n"
    overlay.literal(model, "import the main URL dispatcher", anchor,
                    anchor + "import 'package:flutter_hbb/main.dart' show mdSessionBootstrapHandleUrl;\n")
    windows = "flutter/lib/utils/multi_window_manager.dart"
    anchor = "  final Set<int> _inactiveWindows = {};\n"
    overlay.literal(windows, "serialize launches after native bootstrap", anchor,
                    """  Future<void> _nativeLaunchTail = Future.value();

  Future<MultiWindowCallResult> _orderLaunch(
      Future<MultiWindowCallResult> Function() launch) {
    if (!mdSessionBootstrapOwnsDispatcher) return launch();
    final result = _nativeLaunchTail.then((_) => launch());
    _nativeLaunchTail = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

""" + anchor)
    for function, following in (("newSession", "newRemoteDesktop"), ("newTerminal", "call")):
        source = overlay.read(windows).decode("utf-8").replace("\r\n", "\n")
        start = f"  Future<MultiWindowCallResult> {function}("
        end = f"  Future<MultiWindowCallResult> {following}("
        original = source[source.index(start):source.index(end)]
        if "=> _orderLaunch" in original:
            overlay.matched(windows, f"order {function} through the native dispatcher", "applied")
            continue
        head, body = original.split("}) async {\n", 1)
        body, tail = body.rsplit("  }\n", 1)
        replacement = head + "}) => _orderLaunch(() async {\n" + body + "  });\n" + tail
        overlay.literal(windows, f"order {function} through the native dispatcher", original, replacement)
    common = "flutter/lib/common.dart"
    overlay.literal(common, "observe cold launch results during native-mode recovery",
                    "Future<bool> initUniLinks() async {\n",
                    "Future<bool> initUniLinks({VoidCallback? onDesktopLaunchError}) async {\n")
    overlay.literal(common, "report failed cold link delivery to the main window",
                    "      return handleUriLink(uriString: initialLink);\n",
                    "      return handleUriLink(uriString: initialLink,\n"
                    "          onDesktopLaunchError: onDesktopLaunchError);\n")
    anchor = "    final initialLink = await getInitialLink();\n"
    overlay.literal(common, "omit credentials from initial URI logging",
                    anchor + '    print("initialLink: $initialLink");\n', anchor)
    anchor = "    if (uri != null) {\n      if (handleByFlutter) {\n"
    overlay.literal(common, "omit credentials from live URI logging",
                    '    debugPrint("A uri was received: $uri. handleByFlutter $handleByFlutter");\n'
                    + anchor, anchor)
    anchor = '  } catch (err) {\n    debugPrintStack(label: "$err");\n    return false;\n  }\n}\n\n/// Listen for uni links.'
    overlay.literal(common, "omit cold link contents from errors", anchor,
                    anchor.replace('catch (err)', 'catch (_)')
                    .replace('debugPrintStack(label: "$err");', "debugPrint('Initial link unavailable');"))
    anchor = "  }, onError: (err) {\n    print(\"uni links error: $err\");\n"
    overlay.literal(common, "omit live link contents from errors", anchor,
                    "  }, onError: (Object _) {\n    debugPrint('Desktop link delivery failed');\n")
    anchor = "bool handleUriLink({List<String>? cmdArgs, Uri? uri, String? uriString}) {\n"
    overlay.literal(common, "recover a native main whose session could not open", anchor, """bool handleUriLink({
  List<String>? cmdArgs,
  Uri? uri,
  String? uriString,
  VoidCallback? onDesktopLaunchError,
}) {
""")
    anchor = "  if (type != null && id != null) {\n"
    overlay.literal(common, "reject empty targets for native-mode session launches", anchor,
                    "  if (onDesktopLaunchError != null && (id?.trim().isEmpty ?? false)) return false;\n"
                    + anchor)
    anchor = """  var loginMethod = '';
  for (int i = 0; i < args.length; i++) {
"""
    overlay.literal(common, "reject ambiguous native-mode launch targets", anchor,
                    anchor + """    if (onDesktopLaunchError != null) {
      final option = args[i];
      final target = const {
        '--connect', '--play', '--file-transfer', '--view-camera', '--port-forward',
        '--rdp', '--terminal', '--terminal-admin',
      }.contains(option);
      if ((target && type != null) ||
          ((target || option == '--password' || option == '--switch_uuid') &&
              i + 1 == args.length) ||
          (target && args[i + 1].startsWith('--'))) return false;
    }
""")
    start = "  if (type != null && id != null) {\n"
    end = "List<String>? urlLinkToCmdArgs(Uri uri) {\n"
    source = overlay.read(common).decode("utf-8").replace("\r\n", "\n")
    launch = source[source.index(start):source.index(end)]
    helper = """    void launch(Future<MultiWindowCallResult> Function() open) {
      if (onDesktopLaunchError == null) {
        Future.delayed(Duration.zero, () { open(); });
        return;
      }
      void failed() {
        debugPrint('Desktop session launch failed');
        onDesktopLaunchError();
      }
      unawaited(Future<MultiWindowCallResult>.delayed(Duration.zero, open)
          .then<void>((result) {
        if (result.windowId == kInvalidWindowId) failed();
      }, onError: (Object _) => failed()));
    }

"""
    if helper in launch:
        overlay.matched(common, "observe failed native session launches", "applied")
    elif "void launch(" in launch:
        previous = launch[:launch.index("    switch (type) {")]
        overlay.literal(common, "observe failed native session launches", previous, start + helper)
    else:
        launch_with_recovery = launch.replace(start, start + helper, 1).replace(
            "        Future.delayed(Duration.zero, () {\n          rustDeskWinManager.",
            "        launch(() => rustDeskWinManager.",
        ).replace(");\n        });\n        break;", "));\n        break;")
        overlay.literal(common, "observe failed native session launches", launch, launch_with_recovery)


def patch_native_core_account(overlay):
    home = "flutter/lib/mydesk/home_shell.dart"
    begin, end = "// MYDESK_NATIVE_ACCOUNT_BEGIN", "// MYDESK_NATIVE_ACCOUNT_END"
    helpers = (ROOT / "custom/native_core/home_shell_native_account.dart").read_text()
    overlay.block(home, "native account context helper",
                  "mixin MdHomeShell<T extends StatefulWidget> on State<T> {",
                  f"{begin}\n{helpers}{end}\n", begin, end)
    anchor = "import 'dart:async';\n"
    overlay.literal(home, "native Assist revisions and account avatar fingerprint", anchor,
                    anchor + "import 'dart:convert' show jsonEncode, utf8;\n",
                    previous=(anchor + "import 'dart:convert' show utf8;\n",
                              anchor + "import 'dart:convert' show jsonEncode;\n"))
    anchor = "import 'package:flutter/foundation.dart' show listEquals, mapEquals;\n"
    overlay.literal(home, "native account SHA-256", anchor,
                    "import 'package:crypto/crypto.dart' show sha256;\n" + anchor)
    anchor = "  _MdNativeCoreFavorites? _nativeCoreFavorites;\n"
    overlay.literal(home, "native account context tracker", anchor,
                    anchor + "  _MdNativeCoreAccount? _nativeCoreAccount;\n")
    anchor = "      MdShell.onEvent = _onEvent;\n"
    overlay.literal(home, "listen for completed native account cache writes", anchor,
                    "      if (_nativeCoreOptIn == true) {\n"
                    "        platformFFI.registerEventHandler(_MdNativeCoreAccount.changeEvent,\n"
                    "            _MdNativeCoreAccount.listener, (_) async {\n"
                    "          _nativeCoreAccount?.clear();\n"
                    "          shellChanged();\n"
                    "        });\n"
                    "      }\n" + anchor)
    anchor = "    if (_subs.isEmpty) return;\n"
    overlay.literal(home, "remove the native account cache listener", anchor,
                    anchor + "    if (_nativeCoreOptIn == true) {\n"
                    "      platformFFI.unregisterEventHandler(\n"
                    "          _MdNativeCoreAccount.changeEvent, _MdNativeCoreAccount.listener);\n"
                    "    }\n")
    anchor = "    if (_nativeCoreOptIn == true) _trackNativeCoreContext(nativeCore);\n"
    overlay.literal(home, "clear native account context when ineligible", anchor,
                    anchor + "    if (nativeCore == null) _nativeCoreAccount?.clear();\n")
    anchor = ("    final native = shellNativePage(shellNav) && !shellFullWindow;\n"
              "    if (shellOn) _showNative(native ? mdHomePage(shellNav).page : null);\n")
    overlay.literal(home, "leave the native account page as soon as the token clears", anchor,
                    "    final hasAccountToken = _nativeCoreOptIn != true || _MdNativeCoreAccount.hasToken;\n"
                    "    final nav = _nativeShellNav(hasAccountToken: hasAccountToken);\n"
                    "    final native = shellNativePage(nav) && !shellFullWindow;\n"
                    "    if (shellOn) _showNative(native ? mdHomePage(nav).page : null);\n",
                    previous=("    final hasAccountToken = _nativeCoreOptIn != true || _MdNativeCoreAccount.hasToken;\n"
                              "    final nav = !hasAccountToken && shellNav.nav == MdNav.account\n"
                              "        ? const MdNavState(MdNav.assist)\n"
                              "        : shellNav;\n"
                              "    final native = shellNativePage(nav) && !shellFullWindow;\n"
                              "    if (shellOn) _showNative(native ? mdHomePage(nav).page : null);\n"))
    anchor = """    if (shellIncomingNative) {
      MdShell.update({
        'on': true,
        'blocked': routes.blocked,
        'dim': routes.dim,
        'full': MdIncomingState.instance.nativePage(),
        'hideFlutter': _hideFlutter(routes),
      });
      return;
    }
"""
    tools = ("        if (isWindows && !hasAccountToken)\n"
             "          'tools': _tools(hasAccountToken: false),\n")
    before_tools = "        'hideFlutter': _hideFlutter(routes),\n"
    previous_incoming = anchor.replace(before_tools, tools + before_tools)
    overlay.literal(home, "report the incoming cover context and the visible Windows toolbar",
                    anchor, previous_incoming
                    .replace("    if (shellIncomingNative) {", "    _nativeCoreLock?.clear();\n"
                             "    if (shellIncomingNative) {\n"
                             "      _nativeCoreNotice?.clear();")
                    .replace("MdShell.update({", "final report = <String, Object?>{")
                    .replace("      });", "      };\n"
                             "      _reportNativeIncoming(report, expanded: true);\n"
                             "      MdShell.update(report);"),
                    previous=previous_incoming)
    anchor = "    if (shellFullWindow) {\n      MdShell.off();\n"
    overlay.literal(home, "clear overlay contexts when Flutter draws the cover", anchor,
                    "    if (shellFullWindow) {\n"
                    "      _nativeCoreNotice?.clear();\n"
                    "      _nativeCoreIncoming?.clear();\n"
                    "      MdShell.off();\n")
    anchor = "    final current = mdHomePage(shellNav);\n    final peer = current.peer;\n"
    overlay.literal(home, "report the signed-out page and title", anchor,
                    "    final current = mdHomePage(nav);\n    final peer = current.peer;\n")
    anchor = "    if (isWindows) {\n      final user = gFFI.userModel;\n"
    overlay.literal(home, "use unkeyed avatar images only for the legacy toolbar", anchor,
                    "    if (isWindows && _nativeCoreOptIn != true) {\n"
                    "      final user = gFFI.userModel;\n")
    anchor = "    final reload = MdServiceReload.instance;\n"
    overlay.literal(home, "reuse the Dart page for account lookup state",
                    anchor + "    MdShell.update({\n",
                    anchor + "    final user = gFFI.userModel;\n"
                    "    final toolAvatar = _nativeCoreOptIn == true && hasAccountToken &&\n"
                    "            user.userName.value.trim().isNotEmpty && !bind.isDisableAccount()\n"
                    "        ? _MdNativeCoreAccount.avatarKey(user.avatar.value)\n"
                    "        : null;\n"
                    "    final report = <String, Object?>{\n",
                    previous=anchor + "    final report = <String, Object?>{\n")
    anchor = "      'tools': _tools(),\n"
    overlay.literal(home, "use the current account tool and avatar in the fallback", anchor,
                    "      'tools': _tools(hasAccountToken: hasAccountToken, avatar: toolAvatar),\n")
    anchor = "      'hideFlutter': _hideFlutter(routes, native: native),\n"
    account_report = (
                    anchor + "    };\n"
                    "    if (nativeCore != null) {\n"
                    "      report.addAll((_nativeCoreAccount ??= _MdNativeCoreAccount())\n"
                    "          .report(report['page'] as Map<String, Object?>?,\n"
                    "              hasToken: hasAccountToken, toolAvatar: toolAvatar));\n"
                    "    }\n")
    presentations = ("    _reportNativeNotice(report);\n"
                     "    _reportNativeIncoming(report);\n"
                     "    MdShell.update(report);\n")
    overlay.literal(home, "report native account and presentation contexts", anchor + "    });\n",
                    account_report
                    + "    _reportNativeTopBar(report, (report['bar'] as Map)['title'] as String,\n"
                    "        barPeer, hasAccountToken, toolAvatar);\n" + presentations,
                    previous=(account_report + presentations,
                    account_report + "    MdShell.update(report);\n",
                    anchor + "    };\n"
                    "    if (nativeCore != null) {\n"
                    "      report.addAll((_nativeCoreAccount ??= _MdNativeCoreAccount())\n"
                    "          .report(report['page'] as Map<String, Object?>?));\n"
                    "    }\n"
                    "    MdShell.update(report);\n"))
    anchor = ("  List<Map<String, Object>> _tools() {\n"
              "    final user = gFFI.userModel;\n"
              "    final username = user.userName.value.trim();\n")
    overlay.literal(home, "project the opt-in account tool against the token state", anchor,
                    "  List<Map<String, Object>> _tools({bool hasAccountToken = true, String? avatar}) {\n"
                    "    final user = gFFI.userModel;\n"
                    "    final username = hasAccountToken ? user.userName.value.trim() : '';\n")
    anchor = "                'tooltip': user.accountLabelWithHandle,\n"
    overlay.literal(home, "require an exact image key for the opt-in account tool", anchor,
                    anchor + "                if (_nativeCoreOptIn == true) 'avatar': avatar ?? '',\n")
    anchor = "              gFFI.userModel.userName.value, MdDevices.instance.accountPeers),\n"
    overlay.literal(home, "require an exact image key for the opt-in account page", anchor,
                    anchor + "          if (_nativeCoreOptIn == true) 'nativeCoreAccount': true,\n")
    anchor = 'pub const OPTION_THEME: &str = "theme";'
    overlay.literal("libs/base/src/config/keys.rs", "Account cache option keys", anchor,
                    'pub const OPTION_ACCESS_TOKEN: &str = "access_token";\n'
                    'pub const OPTION_USER_INFO: &str = "user_info";\n' + anchor)
    anchor = "    pub fn get_flutter_option(k: &str) -> String {\n"
    overlay.literal(CONFIG, "Read a local option only while its prerequisite is set", anchor,
                    "    pub fn get_option_if_set(k: &str, required: &str) -> Option<String> {\n"
                    "        let config = LOCAL_CONFIG.read().unwrap();\n"
                    "        let overwrite = OVERWRITE_LOCAL_SETTINGS.read().unwrap();\n"
                    "        let defaults = DEFAULT_LOCAL_SETTINGS.read().unwrap();\n"
                    "        let get = |key| {\n"
                    "            overwrite\n"
                    "                .get(key)\n"
                    "                .or_else(|| config.options.get(key))\n"
                    "                .or_else(|| defaults.get(key))\n"
                    "        };\n"
                    "        if get(required).is_some_and(|value| !value.is_empty()) {\n"
                    "            get(k).cloned()\n"
                    "        } else {\n"
                    "            None\n"
                    "        }\n"
                    "    }\n\n" + anchor)
    desktop = 'any(target_os = "macos", target_os = "windows")'
    path = "src/flutter_ffi.rs"
    anchor = "    set_local_option(key, value.clone());\n    let is_render_target ="
    overlay.literal(path, "notify the shell after Dart account cache writes", anchor,
                    f"    #[cfg({desktop})]\n"
                    "    let account_cache_key =\n"
                    "        key == keys::OPTION_ACCESS_TOKEN || key == keys::OPTION_USER_INFO;\n"
                    "    set_local_option(key, value.clone());\n"
                    f"    #[cfg({desktop})]\n"
                    "    if account_cache_key {\n"
                    "        notify_native_core_account_changed();\n"
                    "    }\n"
                    "    let is_render_target =")
    anchor = "pub fn main_set_local_option(key: String, value: String) {\n"
    overlay.literal(path, "notify the opted-in Dart shell without cache contents", anchor,
                    f"#[cfg({desktop})]\n"
                    "pub(crate) fn notify_native_core_account_changed() {\n"
                    '    if LocalConfig::get_option(keys::OPTION_MD_NATIVE_CORE) == "Y" {\n'
                    "        let _ = flutter::push_global_event(\n"
                    "            flutter::APP_TYPE_MAIN,\n"
                    '            r#"{"name":"md_native_core_account_changed"}"#.to_owned(),\n'
                    "        );\n"
                    "    }\n"
                    "}\n\n" + anchor)
    anchor = '    if let Some(args) = key.strip_prefix("resolve-api-server:") {\n'
    overlay.literal(path, "expose account token presence to the opted-in Dart shell", anchor,
                    f"    #[cfg({desktop})]\n"
                    '    if key == "md-native-core:has-account-token" {\n'
                    "        return SyncReturn(\n"
                    "            (!LocalConfig::get_option(keys::OPTION_ACCESS_TOKEN).is_empty()).to_string(),\n"
                    "        );\n"
                    "    }\n" + anchor)
    anchor = "                    session.auth_body = Some(auth_body);\n                    return;\n"
    overlay.literal("src/hbbs_http/account.rs", "notify the shell after OIDC account cache writes", anchor,
                    f'                    #[cfg(all(feature = "flutter", {desktop}))]\n'
                    '                    let cached_account = remember_me && auth_body.r#type == "access_token";\n'
                    "                    session.auth_body = Some(auth_body);\n"
                    f'                    #[cfg(all(feature = "flutter", {desktop}))]\n'
                    "                    if cached_account {\n"
                    "                        drop(session);\n"
                    "                        crate::flutter_ffi::notify_native_core_account_changed();\n"
                    "                    }\n"
                    "                    return;\n")


def patch_native_core_update(overlay):
    core = ROOT / "custom/native_core"
    base = "flutter/lib/mydesk/"
    model = base + "updater/update_model.dart"
    overlay.asset(base + "updater/update_model_native.dart",
                  (core / "update_model_native.dart").read_bytes())
    anchor = "import '../i18n/i18n.dart';\n"
    overlay.literal(model, "Include the Rust updater adapter", anchor,
                    anchor + "\npart 'update_model_native.dart';\n")
    anchor = "  MdUpdatePhase _phase = MdUpdatePhase.idle;"
    overlay.literal(model, "Select one update lifecycle", anchor,
                    """  _MdNativeUpdate? _native;
  bool get nativeUpdateEnabled => _native != null;
  String? get nativeAboutVersion => _native?.aboutVersion;
  bool claimNativeUpdatePrompt() => _native?.claimPrompt() ?? false;
  int? get nativeWarningRevision =>
      _hasActiveSessions ? _native?.readyRevision : null;
  String get sheetInstallAction {
    final revision = nativeWarningRevision;
    if (revision != null) return 'installWarned:$revision';
    return _hasActiveSessions ? 'installWarned' : 'install';
  }

  void _nativeChanged() => notifyListeners();

""" + anchor)
    anchor = "  String? get error => _error;"
    overlay.literal(model, "Translate update outcomes from Rust", anchor,
                    "  String? get error =>\n"
                    "      _native != null && _error != null ? tr(_error!) : _error;")
    anchor = "  Future<void> check({bool silent = false}) => _joinCheck(silent);"
    overlay.literal(model, "Check through the selected updater", anchor,
                    "  Future<void> check({bool silent = false}) =>\n"
                    "      _native?.check(silent) ?? _joinCheck(silent);")
    for name, request in (("retry", "native.request('retry')"),
                          ("download", "native.request(\n"
                           "          _phase == MdUpdatePhase.failed ? 'retry' : 'download')")):
        anchor = f"  Future<void> {name}() {{\n"
        overlay.literal(model, f"Route {name} to Rust when enabled", anchor,
                        anchor + "    final native = _native;\n"
                        f"    if (native != null) return {request};\n")
    anchor = "  void cancelDownload() {\n"
    overlay.literal(model, "Cancel the native download without waiting on verification", anchor,
                    anchor + "    final native = _native;\n"
                    "    if (native != null) return native.cancel();\n")
    anchor = "  Future<void> installAndRestart({bool confirmActiveSessions = false}) async {\n"
    overlay.literal(model, "Require the displayed warning revision for native install", anchor,
                    """  Future<void> installAndRestart({
    bool confirmActiveSessions = false,
    int? warnedRevision,
  }) async {
    final native = _native;
    if (native != null) {
      return native.request(warnedRevision == null
          ? 'install'
          : 'installWarned:$warnedRevision');
    }
""")
    anchor = ("  void startAutoCheck() {\n"
              "    if (!_supported || _autoCheck != null) return;\n")
    overlay.literal(model, "Observe the opted-in Rust updater", anchor,
                    """  Future<void> nativeDownloadAndInstall() =>
      _native?.request('downloadAndInstall') ?? Future.value();

""" + anchor + """    if (identical(this, instance) &&
        (_native ??= _MdNativeUpdate.start(this)) != null) {
      return;
    }
""")
    anchor = "    _autoCheck?.cancel();\n"
    overlay.literal(model, "Dispose the native updater observer", anchor,
                    "    _native?.dispose();\n" + anchor)

    home = base + "home.dart"
    anchor = "    upd.startAutoCheck();\n"
    overlay.literal(home, "Show a prefetched native update after mounting", anchor,
                    anchor + """    if (upd.nativeUpdateEnabled) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _onUpdateState());
    }
""")
    anchor = "    if (upd.latestVersion == _promptedVersion) return;\n"
    overlay.literal(home, "Claim the native ready prompt once per version", anchor,
                    """    if (upd.nativeUpdateEnabled) {
      if (upd.claimNativeUpdatePrompt()) unawaited(showMdUpdateDialog(context));
      return;
    }
""" + anchor)

    update = base + "update.dart"
    anchor = "m.hasActiveSessions ? 'installWarned' : 'install'"
    overlay.literal(update, "Bind the native install buttons to a ready revision", anchor,
                    "m.sheetInstallAction", count=2)
    anchor = "                  ? button('download', tr('立即更新'), primary: true)"
    overlay.literal(update, "Keep Windows download and restart as one action", anchor,
                    """                  ? m.nativeUpdateEnabled
                      ? button('downloadAndInstall', tr('下载并重启更新'), primary: true)
                      : button('download', tr('立即更新'), primary: true)""")
    anchor = "        'maxHeight': 260,\n"
    overlay.literal(update, "Send numeric progress to WinUI", anchor,
                    anchor + """        if (m.nativeUpdateEnabled && m.phase == MdUpdatePhase.downloading)
          'downloadProgress': pct,
""")
    anchor = "      switch (id) {\n"
    overlay.literal(update, "Validate the native sheet's warned action", anchor,
                    """      if (m.nativeUpdateEnabled && id.startsWith('installWarned:')) {
        final revision = int.tryParse(id.substring('installWarned:'.length));
        if (revision != null) {
          unawaited(m.installAndRestart(warnedRevision: revision));
        }
        return;
      }
""" + anchor)
    anchor = "    listen: [m],\n"
    overlay.literal(update, "Keep the Flutter update fallback reachable", anchor,
                    anchor + "    replaceExisting: !m.nativeUpdateEnabled,\n"
                    "    fallbackOnShellFailure: m.nativeUpdateEnabled,\n")
    anchor = "    build: () => _nativeState(m),\n"
    overlay.literal(update, "Center every WinUI update state on the main window", anchor,
                    """    build: () => {
      ..._nativeState(m),
      if (Platform.isWindows) 'parent': 'mainWindow',
    },
""")
    anchor = "        case 'download':\n          unawaited(m.download());\n"
    overlay.literal(update, "Run the WinUI download and restart action", anchor,
                    anchor + """        case 'downloadAndInstall':
          unawaited(m.nativeDownloadAndInstall());
""")
    anchor = "Future<void> _downloadAndInstall(MdUpdateModel m) async {\n"
    overlay.literal(update, "Share the native one-step progress with Flutter fallback",
                    anchor, anchor + "  if (m.nativeUpdateEnabled) return m.nativeDownloadAndInstall();\n")
    anchor = "  List<Widget> _actions() {\n    switch (m.phase) {"
    overlay.literal(update, "Capture the rendered Flutter warning revision", anchor,
                    "  List<Widget> _actions() {\n"
                    "    final warnedRevision = m.nativeWarningRevision;\n"
                    "    switch (m.phase) {", count=2)
    anchor = "                  confirmActiveSessions: m.hasActiveSessions"
    overlay.literal(update, "Keep Flutter's warned native install safe", anchor,
                    "                  warnedRevision: warnedRevision,\n"
                    "                  confirmActiveSessions: m.hasActiveSessions", count=2)
    anchor = "              if (_win) ...[\n"
    overlay.literal(update, "Keep cancellation reachable in the Flutter updater",
                    anchor, """              if (m.nativeUpdateEnabled && !installing)
                _Btn(label: tr('取消下载'), onTap: m.cancelDownload),
""" + anchor)

    about = base + "pages/server_settings_page.dart"
    anchor = "import '../native/md_native.dart' show mdNativeCall;\n"
    overlay.literal(about, "Use the native About presentation on WinUI", anchor,
                    anchor + "import '../native/md_sheet.dart';\n"
                    "import '../updater/update_model.dart';\n")
    anchor = "  final version = await bind.mainGetVersion();\n"
    overlay.literal(about, "Supply About version from the native updater", anchor,
                    """  final update = MdUpdateModel.instance;
  final version = update.nativeAboutVersion ?? await bind.mainGetVersion();
  if (Platform.isWindows && update.nativeUpdateEnabled && MdSheet.available) {
    if (!context.mounted || MdSheet.busy) return;
    if (await MdSheet.show(
      replaceExisting: false,
      fallbackOnShellFailure: true,
      build: () => {
        'parent': 'mainWindow',
        'title': tr('关于'),
        'message': '$mdAppName\\n${tr('版本 {0}', [version])}\\n'
            '${tr('基于 RustDesk 开源项目（AGPL-3.0）')}',
        'width': 360,
        'buttons': [
          {'id': 'close', 'label': tr('好的'), 'primary': true, 'cancel': true},
        ],
      },
      onEvent: (sheet, id, _) async {
        if (id == 'close') await sheet.close();
      },
    )) return;
  }
""")

    ffi = "src/flutter_ffi.rs"
    anchor = ('    #[cfg(any(target_os = "macos", target_os = "windows"))]\n'
              '    if key == "md-native-core:has-account-token" {\n')
    overlay.literal(ffi, "Read native update state without blocking Flutter", anchor,
                    """    #[cfg(any(target_os = "macos", target_os = "windows"))]
    if let Some(input) = key.strip_prefix("md-native-update:") {
        return SyncReturn(crate::native_core::update::read(input));
    }
    if key.starts_with("md-native-update-command:") {
        return SyncReturn(String::new());
    }
""" + anchor)
    anchor = "        return crate::updater::cc::command(command);\n    }\n"
    overlay.literal(ffi, "Keep blocking updater operations on the existing FFI workers",
                    anchor, anchor + """    #[cfg(any(target_os = "macos", target_os = "windows"))]
    if let Some(action) = key.strip_prefix("md-native-update-command:") {
        crate::native_core::update::request(action);
        return String::new();
    }
""")


def patch_live_native_profile(overlay):
    core = ROOT / "custom/native_core"
    overlay.asset("flutter/lib/mydesk/account/native_profile.dart",
                  (core / "native_profile.dart").read_bytes())
    user = "flutter/lib/models/user_model.dart"
    profile = "flutter/lib/mydesk/account/profile.dart"
    account = "flutter/lib/mydesk/account.dart"
    anchor = "import '../mydesk/server_config.dart'; // MYDESK_UI\n"
    overlay.literal(user, "Import the opt-in native profile bridge", anchor,
                    anchor + "import '../mydesk/account/native_profile.dart';\n")
    anchor = "import 'package:image/image.dart' as im;\n"
    overlay.literal(profile, "Import the native MyDesk profile service", anchor,
                    anchor + "\nimport 'native_profile.dart';\n")
    for file in (account, "flutter/lib/mydesk/home.dart", "flutter/lib/mydesk/home_shell.dart",
                 "flutter/lib/mydesk/account/profile_ui.dart"):
        anchor = "import 'profile.dart';\n" if file.endswith("profile_ui.dart") else "import 'i18n/i18n.dart';\n"
        imp = "native_profile.dart" if file.endswith("profile_ui.dart") else "account/native_profile.dart"
        overlay.literal(file, "Import native profile scope", anchor, anchor + f"import '{imp}';\n")

    anchor = "    if (bind.isDisableAccount()) return;\n    networkError.value = '';"
    overlay.literal(user, "Select the native current-user refresh", anchor,
                    "    if (bind.isDisableAccount()) return;\n"
                    "    if (MdNativeProfile.enabled) {\n"
                    "      await _refreshNativeCurrentUser();\n"
                    "      return;\n"
                    "    }\n"
                    "    networkError.value = '';")
    anchor = '''      debugPrint('Failed to get local user info "$userInfo": $e');'''
    overlay.literal(user, "Keep opted-in profile cache contents out of logs", anchor,
                    "      if (!MdNativeProfile.enabled) {\n  " + anchor + "\n      }")
    begin, end = "  // MYDESK_NATIVE_PROFILE_BEGIN", "  // MYDESK_NATIVE_PROFILE_END"
    overlay.block(user, "Publish native profile cache to the user model",
                  "  static Map<String, dynamic>? getLocalUserInfo() {",
                  f"{begin}\n{(core / 'user_model_native_profile.dart').read_text()}{end}\n",
                  begin, end)

    anchor = "Future<String> fetchMdAccountEmail(String username) async {\n"
    overlay.literal(account, "Read email through the native profile service", anchor,
                    anchor + '''  if (MdNativeProfile.enabled) {
    final reply = await MdNativeProfile.request('email',
        scope: MdNativeProfile.scope, value: username);
    final email = reply['email'];
    if (email is String) return email;
    throw StateError('Account email unavailable');
  }
''')
    anchor = "  static Future<void> sync({bool force = false}) async {\n"
    overlay.literal(profile, "Use one native current-user request path", anchor,
                    anchor + '''    if (MdNativeProfile.enabled) {
      await MdNativeProfile.request('sync', scope: MdNativeProfile.scope, value: force);
      return;
    }
''')
    anchor = '''  static Future<void> setNickname(String nickname) =>
      _save('profile', () async => {'nickname': nickname});

  static Future<void> setAvatar(Uint8List imageBytes) =>
      _save('avatar', () async => {'avatar': await _avatarDataUrl(imageBytes)});

  static Future<void> removeAvatar() =>
      _save('avatar', () async => {'avatar': ''});'''
    overlay.literal(profile, "Carry the edit's original account scope", anchor,
                    '''  static Future<void> setNickname(String nickname, {String? scope}) =>
      _save('profile', () async => {'nickname': nickname}, scope: scope);

  static Future<void> setAvatar(Uint8List imageBytes, {String? scope}) =>
      _save('avatar', () async => {'avatar': await _avatarDataUrl(imageBytes)}, scope: scope);

  static Future<void> removeAvatar({String? scope}) =>
      _save('avatar', () async => {'avatar': ''}, scope: scope);''')
    anchor = "    Future<Map<String, String>> Function() body,\n  ) async {\n"
    overlay.literal(profile, "Route profile writes to Rust on macOS and Windows", anchor,
                    '''    Future<Map<String, String>> Function() body, {
    String? scope,
  }) async {
    if (MdNativeProfile.enabled) {
      final origin = scope ?? MdNativeProfile.scope;
      if (origin.isEmpty || origin != MdNativeProfile.scope) {
        throw const MdProfileError(MdProfileErrorKind.unauthorized);
      }
      final entry = (await body()).entries.single;
      final reply = await MdNativeProfile.request(entry.key, scope: origin, value: entry.value);
      if (reply['result'] == 'ok') return;
      throw MdProfileError(switch (reply['result']) {
        'invalid' => MdProfileErrorKind.invalid,
        'tooLarge' => MdProfileErrorKind.tooLarge,
        'unauthorized' || 'stale' || 'reset' => MdProfileErrorKind.unauthorized,
        _ => MdProfileErrorKind.network,
      });
    }
''')

    ui = "flutter/lib/mydesk/account/profile_ui.dart"
    anchor = "  final username = user.userName.value;\n  final current = user.displayName.value.trim();\n"
    scope = "  final scope = MdNativeProfile.enabled ? MdNativeProfile.scope : null;\n"
    overlay.literal(ui, "Bind the nickname dialog to its opening account", anchor, scope + anchor)
    anchor = "        await MdProfile.setNickname(text);"
    overlay.literal(ui, "Validate the native nickname dialog's account", anchor,
                    "        await MdProfile.setNickname(text, scope: scope);")
    anchor = "    builder: (_) => const _NicknameDialog(),"
    overlay.literal(ui, "Bind the fallback nickname dialog to the same account", anchor,
                    "    builder: (_) => _NicknameDialog(scope: scope),")
    anchor = "  const _NicknameDialog();"
    overlay.literal(ui, "Remember the fallback nickname edit scope", anchor,
                    "  const _NicknameDialog({this.scope});\n\n  final String? scope;")
    anchor = "      await MdProfile.setNickname(_ctrl.text.trim());"
    overlay.literal(ui, "Validate the fallback nickname dialog's account", anchor,
                    "      await MdProfile.setNickname(_ctrl.text.trim(), scope: widget.scope);")
    anchor = "  final remove = action == 'remove';\n"
    overlay.literal(ui, "Bind the avatar action before the picker opens", anchor, scope + anchor)
    for old, new in (("MdProfile.removeAvatar()", "MdProfile.removeAvatar(scope: scope)"),
                     ("MdProfile.setAvatar(bytes)", "MdProfile.setAvatar(bytes, scope: scope)")):
        overlay.literal(ui, "Validate the avatar action's account", old, new)

    anchor = "            ? '${page.name}:$username'\n"
    overlay.literal("flutter/lib/mydesk/home_shell.dart", "Reload native email on account scope changes",
                    anchor, "            ? MdNativeProfile.enabled\n"
                    "                ? '${page.name}:$username:${MdNativeProfile.scope}'\n"
                    "                : '${page.name}:$username'\n")
    anchor = "          key: ValueKey(username),\n"
    overlay.literal("flutter/lib/mydesk/home.dart", "Reload fallback email on account scope changes",
                    anchor, "          key: ValueKey(MdNativeProfile.enabled\n"
                    "              ? '$username:${MdNativeProfile.scope}' : username),\n")

    desktop = 'any(target_os = "macos", target_os = "windows")'
    native = f'all(feature = "flutter", {desktop})'
    ffi = "src/flutter_ffi.rs"
    anchor = ('    #[cfg(any(target_os = "windows", target_os = "macos"))]\n'
              '    {\n        use crate::updater::get_update_download_file_from_url;')
    overlay.literal(ffi, "Submit native profile requests through the existing bridge", anchor,
                    f'''    #[cfg({desktop})]
    if let Some(id) = _key.strip_prefix("md-native-profile:").and_then(|id| id.parse().ok()) {{
        crate::native_core::profile::submit(id, &_value);
        return;
    }}
''' + anchor)

    ui_rust = "src/ui_interface.rs"
    anchor = "async fn check_connect_status_(reconnect: bool, rx: mpsc::UnboundedReceiver<ipc::Data>) {\n"
    profile_start = (anchor + f"    #[cfg({native})]\n"
                     "    if reconnect && !crate::common::is_cm() {\n"
                     "        crate::native_core::profile::start();\n")
    account_start = "        crate::native_core::account_data::start();\n"
    device_start = "        crate::native_core::device_http::start();\n"
    update_start = "        crate::native_core::update::start();\n"
    end = "    }\n"
    overlay.literal(ui_rust, "Start native account, device and update work on the existing UI runtime",
                    anchor, profile_start + account_start + device_start + update_start + end,
                    previous=(profile_start + end, profile_start + account_start + end,
                              profile_start + device_start + end,
                              profile_start + account_start + device_start + end))
    anchor = "pub enum DeployResult {"
    overlay.literal(ui_rust, "Guard profile commits against effective API changes", anchor,
                    f'''#[cfg({native})]
pub(crate) fn with_profile_api<T>(f: impl FnOnce(String) -> T) -> T {{
    let options = OPTIONS.lock().unwrap();
    let api = crate::get_api_server(
        options.get(keys::OPTION_API_SERVER).cloned().unwrap_or_default(),
        options.get(keys::OPTION_CUSTOM_RENDEZVOUS_SERVER).cloned().unwrap_or_default(),
    );
    f(api)
}}

''' + anchor)
    anchor = "/// Check if we should use raw TCP proxy for API calls."
    overlay.literal("src/common.rs", "Use the existing HTTP and rendezvous proxy configuration", anchor,
                    f'#[cfg({native})]\n'
                    '#[path = "../custom/native_core/profile_http.rs"]\n'
                    'pub(crate) mod md_profile_http;\n\n' + anchor)
    anchor = 'async fn get_config_async(name: &str, ms_timeout: u64) -> ResultType<Option<String>> {'
    overlay.literal("src/ipc.rs", "Read the current ID without creating an IPC runtime", anchor,
                    "pub(crate) " + anchor)
    anchor = "    pub fn get_option_if_set(k: &str, required: &str) -> Option<String> {"
    overlay.literal(CONFIG, "Conditionally persist the current profile cache and token together", anchor,
                    '''    pub fn option_values<const N: usize>(keys: [&str; N]) -> [String; N] {
        let config = LOCAL_CONFIG.read().unwrap();
        keys.map(|key| get_or(&OVERWRITE_LOCAL_SETTINGS, &config.options, &DEFAULT_LOCAL_SETTINGS, key)
            .unwrap_or_default())
    }

    pub fn update_options_if<const N: usize>(
        keys: [&str; N],
        expected: &[String; N],
        updates: &[(&str, String)],
    ) -> crate::ResultType<bool> {
        let mut config = LOCAL_CONFIG.write().unwrap();
        let read = |config: &Self, key| {
            get_or(&OVERWRITE_LOCAL_SETTINGS, &config.options, &DEFAULT_LOCAL_SETTINGS, key)
                .unwrap_or_default()
        };
        if keys.iter().zip(expected).any(|(key, value)| read(&config, key) != *value) {
            return Ok(false);
        }
        let mut next = config.clone();
        for (key, value) in updates {
            if value.is_empty() || !is_option_can_save(&OVERWRITE_LOCAL_SETTINGS, key, &DEFAULT_LOCAL_SETTINGS, value) {
                next.options.remove(*key);
            } else {
                next.options.insert((*key).to_owned(), value.clone());
            }
            if read(&next, key) != *value {
                return Ok(false);
            }
        }
        if next.options != config.options {
            store_path(Config::file_("_local"), &next)?;
            *config = next;
        }
        Ok(true)
    }

''' + anchor)
    anchor = 'url = { version = "2.3", features = ["serde"] }\n'
    overlay.literal("Cargo.toml", "Use the workspace's Unicode grapheme validator for nicknames", anchor,
                    anchor + 'unicode-segmentation = "=1.11.0"\n')
    anchor = ' "ttf-parser",\n "url",\n "uuid",\n "virtual_display",'
    overlay.literal("Cargo.lock", "Record the existing Unicode dependency for the app", anchor,
                    anchor.replace(' "url",', ' "unicode-segmentation",\n "url",'))


def patch_native_core_auth(overlay):
    core = ROOT / "custom/native_core"
    for asset in ("native_auth.dart", "login_backend_native.dart"):
        overlay.asset(f"flutter/lib/mydesk/account/{asset}", (core / asset).read_bytes())
    overlay.asset("flutter/test/native_core_auth_parity_test.dart",
                  (core / "auth_parity_test.dart").read_bytes())
    login = "flutter/lib/mydesk/account/md_login_controller.dart"
    anchor = "import 'package:flutter_hbb/common.dart' show gFFI, isWeb, translate;"
    overlay.literal(login, "use the existing HTTP status toast for native login", anchor,
                    anchor.replace("isWeb, translate", "isWeb, showToast, translate"))
    anchor = "import 'register_model.dart';\n"
    overlay.literal(login, "select the native auth backend for either desktop presenter", anchor,
                    """import '../wake/wake_model.dart';
import '../wallpaper/wallpaper_service.dart';
import 'native_auth.dart';
""" + anchor + "\npart 'login_backend_native.dart';\n")
    # The native backend has already committed the token when it returns a success.
    anchor = "  Future<List<dynamic>> loginOptions() => UserModel.queryOidcLoginOptions();"
    overlay.literal(login, "interpret a login result without copying the native token", anchor,
                    "  bool hasToken(LoginResponse response) => response.access_token != null;\n\n" + anchor)
    anchor = "    MdLoginBackend backend = const MdLoginBackend(),"
    overlay.literal(login, "keep explicit backend injection for tests", anchor,
                    "    MdLoginBackend? backend,")
    anchor = """  })  : passwordLoginEnabled = passwordLoginEnabled ??
            (mode == MdLoginMode.login && backend.passwordLoginEnabled),
        _initialUsername = initialUsername ??
            (mode == MdLoginMode.login ? backend.initialUsername : ''),
        _backend = backend,
"""
    overlay.literal(login, "choose one login backend per presentation", anchor,
                    """  })  : _backend = backend ??
            (mode == MdLoginMode.login
                ? _NativeLoginBackend.create()
                : const MdLoginBackend()),
""")
    anchor = """    _fields['username'] = _initialUsername;
    _registration?.addListener(_changed);"""
    overlay.literal(login, "read the initial fields from the chosen backend", anchor,
                    """    this.passwordLoginEnabled = passwordLoginEnabled ??
        (mode == MdLoginMode.login && _backend.passwordLoginEnabled);
    _initialUsername =
        initialUsername ?? (mode == MdLoginMode.login ? _backend.initialUsername : '');
""" + anchor)
    for field in ("bool passwordLoginEnabled", "String _initialUsername"):
        anchor = f"  final {field};"
        overlay.literal(login, "initialize the selected backend's fields", anchor,
                        f"  late final {field};")
    anchor = "        if (response.access_token == null) return false;"
    overlay.literal(login, "accept the committed native password response", anchor,
                    "        if (!_backend.hasToken(response)) return false;")
    anchor = "          response.access_token != null;"
    overlay.literal(login, "accept the committed native OIDC response", anchor,
                    "          _backend.hasToken(response);")
    anchor = "    if (_challenge != null) _submitting = false;"
    overlay.literal(login, "retire canceled native authentication requests", anchor,
                    anchor + """
    final backend = _backend;
    if (backend is _NativeLoginBackend) backend.reset();""")
    anchor = "    _disposed = true;\n    unawaited(cancel());"
    overlay.literal(login, "invalidate the native authentication form on close", anchor,
                    """    _disposed = true;
    retireNativeForm();
    unawaited(cancel());""")
    anchor = "  bool _isCurrent(int attempt) => !_disposed && attempt == _attempt;"
    retire_login = """  void retireNativeForm() {
    final backend = _backend;
    if (backend is _NativeLoginBackend) backend.dispose();
"""
    overlay.literal(login, "retire native requests before their presenter closes",
                    anchor, retire_login + "    _registration?.retireNativeForm();\n  }\n\n" + anchor,
                    previous=retire_login + "  }\n\n" + anchor)
    anchor = "        await _backend.storeLogin(response, withUser: challenge == null);"
    overlay.literal(login, "drop obsolete native login completions before host effects",
                    anchor, """        if (_backend is _NativeLoginBackend && !_isCurrent(attempt)) return false;
""" + anchor)
    for anchor in (
        "      debugPrint('queryOidcLoginOptions failed: $error');",
        "    debugPrint('Failed to $operation account authentication $error');",
        "      debugPrint('Failed to refresh account models: $error');\n"
        "      debugPrintStack(stackTrace: stackTrace);",
        "      debugPrint('Failed to cancel account authentication $error');\n"
        "      debugPrintStack(stackTrace: stackTrace);",
    ):
        indent = " " * (len(anchor) - len(anchor.lstrip()))
        overlay.literal(login, "keep native authentication failures out of debug logs", anchor,
                        indent + "if (_backend is! _NativeLoginBackend) {\n"
                        + "\n".join("  " + line for line in anchor.splitlines())
                        + "\n" + indent + "}")

    sheet = "flutter/lib/mydesk/account/md_login_sheet.dart"
    anchor = "          result = false;\n          return sheet.close();\n        case 'back':"
    overlay.literal(sheet, "retire the native form before closing the login sheet", anchor,
                    "          c.retireNativeForm();\n" + anchor)
    anchor = "  try {\n    await pendingSubmit;"
    overlay.literal(sheet, "retire the native form if its presenter went away", anchor,
                    "  try {\n    if (result != true) c.retireNativeForm();\n    await pendingSubmit;")

    user = "flutter/lib/models/user_model.dart"
    anchor = "import '../mydesk/account/native_profile.dart';"
    overlay.literal(user, "import the native sign-out service", anchor,
                    anchor + "\nimport '../mydesk/account/native_auth.dart';")
    begin = "  // MYDESK_NATIVE_LOGOUT_BEGIN"
    end = "  // MYDESK_NATIVE_LOGOUT_END"
    overlay.block(user, "keep the existing wake and waiting lifecycle around native sign-out",
                  "  /// throw [RequestException]",
                  f"""{begin}
  Future<void> _nativeLogOut(String? server, bool showWaiting) async {{
    final scope = MdNativeAuth.scope;
    final tag = showWaiting
        ? gFFI.dialogManager.showLoading(translate('Waiting'))
        : null;
    try {{
      await MdWakeAgent.instance.beforeLogout(apiServer: server);
      final reply = await MdNativeAuth.request(scope, {{
        'op': 'logout',
        if (server != null) 'server': server,
      }});
      if (reply['result'] != 'ok') {{
        if (bind.mainGetLocalOption(key: 'access_token').isEmpty) {{
          await publishNativeProfile(const {{'result': 'reset', 'resetOther': true}});
        }} else {{
          if (server != null) throw StateError(translate('Failed'));
          showToast(translate('Failed'));
        }}
      }}
    }} finally {{
      MdWakeAgent.instance.afterLogout();
      if (tag != null) gFFI.dialogManager.dismissByTag(tag);
    }}
  }}

{end}
""", begin, end)

    common = "flutter/lib/common.dart"
    server_config = "flutter/lib/mydesk/server_config.dart"
    for path, model in ((common, "models/platform_model.dart"),
                        (server_config, "package:flutter_hbb/models/platform_model.dart")):
        anchor = f"import '{model}';\n"
        overlay.literal(path, "import the scoped native sign-out service", anchor,
                        "import 'package:flutter_hbb/mydesk/account/native_auth.dart';\n" + anchor)
    anchor = "Future<bool> setServerConfig(\n"
    overlay.literal(common, "resolve the destination before committing server options", anchor,
                    """String mdResolveNativeApiServer(String api, String idServer) {
  final response = jsonDecode(bind.mainGetCommonSync(
      key: 'resolve-api-server:${jsonEncode([api, idServer])}'));
  return response['url'] as String;
}

""" + anchor)
    anchor = "  final oldApiServer = await bind.mainGetApiServer();\n\n  // should set one by one"
    overlay.literal(common, "sign out before exposing a new API to native account workers", anchor,
                    """  final oldApiServer = await bind.mainGetApiServer();
  final nativeAuth = MdNativeAuth.enabled;
  if (nativeAuth && bind.mainGetLocalOption(key: 'access_token').isNotEmpty &&
      oldApiServer != mdResolveNativeApiServer(config.apiServer, config.idServer)) {
    await gFFI.userModel.logOut(apiServer: oldApiServer);
  }

  // should set one by one""")
    anchor = "  if (oldApiServer.isNotEmpty &&\n      oldApiServer != newApiServer &&"
    overlay.literal(common, "preserve the legacy post-change sign-out path", anchor,
                    "  if (!nativeAuth && oldApiServer.isNotEmpty &&\n"
                    "      oldApiServer != newApiServer &&")
    anchor = "  Future<void> apply(MdServerConfig local, {required bool changeApi}) async {\n"
    overlay.literal(server_config, "sign out before changing the API or its rendezvous fallback",
                    anchor, anchor + """    final nativeAuth = MdNativeAuth.enabled;
    if (nativeAuth && _accessToken().isNotEmpty) {
      final api = changeApi && apiServer.isNotEmpty && apiServer != local.apiServer
          ? apiServer
          : bind.mainGetOptionSync(key: 'api-server');
      if (local.apiServer != mdResolveNativeApiServer(api, idServer)) {
        await gFFI.userModel.logOut(apiServer: local.apiServer);
      }
    }
""")
    anchor = "      if (_accessToken().isNotEmpty) {\n        await gFFI.userModel.logOut(apiServer: local.apiServer);"
    overlay.literal(server_config, "keep the legacy explicit API change sign-out", anchor,
                    anchor.replace("if (_accessToken()", "if (!nativeAuth && _accessToken()"))

    desktop = 'any(target_os = "macos", target_os = "windows")'
    oidc = "src/hbbs_http/account.rs"
    anchor = 'const QUERY_INTERVAL_SECS: f32 = 1.0;'
    overlay.literal(oidc, "add the scoped adapter to the existing Rust OIDC worker", anchor,
                    f'''#[cfg({desktop})]
#[path = "../../custom/native_core/auth_oidc.rs"]
mod native_oidc;
#[cfg({desktop})]
pub(crate) use native_oidc::NativeOidc;

''' + anchor)
    anchor = '''        Self::ensure_client(api_server);
        let body = serde_json::json!({
            "op": op,
            "id": id,
            "uuid": uuid,
            "deviceInfo": crate::ui_interface::get_login_device_info(),
            "apiDomain": api_server,
        })
        .to_string();
'''
    overlay.literal(oidc, "share the OIDC request payload", anchor,
                    '''        Self::ensure_client(api_server);
        let body = Self::auth_payload(api_server, op, id, uuid);
''')
    anchor = '''    fn query(
        api_server: &str,
        code: &str,
        id: &str,
        uuid: &str,
    ) -> ResultType<HbbHttpResponse<AuthBody>> {
        let url = Url::parse_with_params(
            &format!("{}/api/oidc/auth-query", api_server),
            &[("code", code), ("id", id), ("uuid", uuid)],
        )?;
'''
    overlay.literal(oidc, "share OIDC URI encoding and device fields", anchor,
                    '''    fn auth_payload(api_server: &str, op: &str, id: &str, uuid: &str) -> String {
        serde_json::json!({
            "op": op,
            "id": id,
            "uuid": uuid,
            "deviceInfo": crate::ui_interface::get_login_device_info(),
            "apiDomain": api_server,
        })
        .to_string()
    }

    fn query_url(api_server: &str, code: &str, id: &str, uuid: &str) -> Result<Url, url::ParseError> {
        Url::parse_with_params(
            &format!("{}/api/oidc/auth-query", api_server),
            &[("code", code), ("id", id), ("uuid", uuid)],
        )
    }

    fn query(
        api_server: &str,
        code: &str,
        id: &str,
        uuid: &str,
    ) -> ResultType<HbbHttpResponse<AuthBody>> {
        let url = Self::query_url(api_server, code, id, uuid)?;
''')
    anchor = '''        auth_attempt: u64,
    ) {
        let auth_request_res = Self::auth(&api_server, &op, &id, &uuid);
        log::info!("Request oidc auth result: {:?}", &auth_request_res);
        if !Self::auth_attempt_is_current(auth_attempt) {
'''
    scoped_oidc = f'''        auth_attempt: u64,
        #[cfg({desktop})] native: Option<NativeOidc>,
    ) {{
        let lock: &RwLock<Self> = &OIDC_SESSION;
        #[cfg({desktop})]
        let lock = if native.is_some() {{ &*native_oidc::SESSION }} else {{ lock }};
        let current = || Self::auth_attempt_is_current(lock, auth_attempt);
        #[cfg({desktop})]
        let current = || current() && native.as_ref().map_or(true, |native| native.is_current(auth_attempt));
        let request_auth = || {{
            let result = Self::auth(&api_server, &op, &id, &uuid);
            log::info!("Request oidc auth result: {{:?}}", &result);
            result
        }};
        #[cfg({desktop})]
        let request_auth = || native.as_ref().map_or_else(
            request_auth, |native| native.auth(&api_server, &op, &id, &uuid, auth_attempt)
        );
        let auth_request_res = request_auth();
        if !current() {{
'''
    overlay.literal(oidc, "scope OIDC startup without logging authorization data", anchor,
                    scoped_oidc.replace(
                        '            let result = Self::auth(&api_server, &op, &id, &uuid);\n'
                        '            log::info!("Request oidc auth result: {:?}", &result);\n'
                        '            result\n',
                        '            Self::auth(&api_server, &op, &id, &uuid)\n'),
                    previous=scoped_oidc)
    anchor = '''        while Self::auth_attempt_is_current(auth_attempt) && begin.elapsed() < query_timeout {
            let query_result = Self::query(&api_server, &code_url.code, &id, &uuid);
            if !Self::auth_attempt_is_current(auth_attempt) {
'''
    overlay.literal(oidc, "reuse Rust OIDC polling for the scoped attempt", anchor,
                    f'''        while current() && begin.elapsed() < query_timeout {{
            let query = || Self::query(&api_server, &code_url.code, &id, &uuid);
            #[cfg({desktop})]
            let query = || native.as_ref().map_or_else(
                query, |native| native.query(&api_server, &code_url.code, &id, &uuid, auth_attempt)
            );
            let query_result = query();
            if !current() {{
''')
    arm = '                Err(err) => {\n'
    anchor = arm + '                    log::trace!("Failed query oidc {}", err);'
    previous_trace = arm + f'''                    #[cfg({desktop})]
                    if native.is_some() {{
                        Self::sleep(QUERY_INTERVAL_SECS);
                        continue;
                    }}
''' + '                    log::trace!("Failed query oidc {}", err);'
    overlay.literal(oidc, "keep OIDC query data out of logs", anchor,
                    arm.replace("Err(err)", "Err(_)") + '                    log::trace!("OIDC query failed");',
                    previous=previous_trace)
    anchor = '        if begin.elapsed() >= query_timeout && Self::auth_attempt_is_current(auth_attempt) {'
    overlay.literal(oidc, "discard an obsolete OIDC timeout", anchor,
                    "        if begin.elapsed() >= query_timeout && current() {")
    for anchor in (
        "    fn auth_attempt_is_current(auth_attempt: u64) -> bool {\n        OIDC_SESSION",
        "    fn set_state_if_current(auth_attempt: u64, state_msg: &'static str, failed_msg: String) {\n"
        "        let mut session = OIDC_SESSION",
    ):
        overlay.literal(oidc, "publish OIDC results to the selected session", anchor,
                        anchor.replace("(auth_attempt:", "(lock: &RwLock<Self>, auth_attempt:")
                        .replace("OIDC_SESSION", "lock"))
    for anchor in (
        "            let mut session = OIDC_SESSION.write().unwrap();\n"
        "            if !session.is_current_auth_attempt(auth_attempt) {\n"
        "                return;\n            }\n            session.set_state(WAITING_ACCOUNT_AUTH",
        "Ok(HbbHttpResponse::<_>::Data(auth_body)) => {\n"
        "                    let mut session = OIDC_SESSION.write().unwrap();",
        "let query_timeout = OIDC_SESSION.read().unwrap().query_timeout;",
    ):
        overlay.literal(oidc, "keep OIDC payloads in the selected session", anchor,
                        anchor.replace("OIDC_SESSION", "lock"))
    for state in ("REQUESTING_ACCOUNT_AUTH", "WAITING_ACCOUNT_AUTH"):
        anchor = f"Self::set_state_if_current(auth_attempt, {state},"
        overlay.literal(oidc, "send OIDC errors to the selected session", anchor,
                        anchor.replace("(auth_attempt", "(lock, auth_attempt"), count=2)
    anchor = "Self::set_state_if_current(\n                    auth_attempt,"
    overlay.literal(oidc, "send malformed OIDC replies to the selected session", anchor,
                    "Self::set_state_if_current(\n                    lock,\n                    auth_attempt,")
    anchor = "            Self::auth_task(api_server, op, id, uuid, remember_me, auth_attempt);"
    overlay.literal(oidc, "retain the legacy OIDC entry point", anchor,
                    f'''            Self::auth_task(
                api_server, op, id, uuid, remember_me, auth_attempt,
                #[cfg({desktop})]
                None,
            );''')


def patch_native_core_registration(overlay):
    core = ROOT / "custom/native_core"
    account = "flutter/lib/mydesk/account"
    model = f"{account}/register_model.dart"
    overlay.asset(f"{account}/register_backend_native.dart",
                  (core / "register_backend_native.dart").read_bytes())
    anchor = "import 'package:flutter_hbb/utils/http_service.dart' as http;\n"
    overlay.literal(model, "share the native registration transport across desktop sheets",
                    anchor, anchor + "\nimport 'native_auth.dart';\n\npart 'register_backend_native.dart';\n")
    anchor = "        _http = http.HttpService(),"
    overlay.literal(model, "select the registration transport before loading the challenge",
                    anchor, "        _http = MdNativeAuth.enabled ? _NativeRegisterHttp() : http.HttpService(),")
    anchor = "  @override\n  void dispose() {\n    _disposed = true;\n    _clearCaptcha();"
    overlay.literal(model, "retire the native CAPTCHA and registration requests on close",
                    anchor, """  void retireNativeForm() {
    final transport = _http;
    if (transport is! _NativeRegisterHttp) return;
    _disposed = true;
    transport.close();
  }

  @override
  void dispose() {
    _disposed = true;
    retireNativeForm();
    _clearCaptcha();""", previous="""  @override
  void dispose() {
    _disposed = true;
    final transport = _http;
    if (transport is _NativeRegisterHttp) transport.close();
    _clearCaptcha();""")
    sheet = f"{account}/md_register_sheet.dart"
    anchor = "        case 'cancel':\n          return sheet.close();"
    overlay.literal(sheet, "retire native registration before closing the sheet", anchor,
                    "        case 'cancel':\n          c.retireNativeForm();\n          return sheet.close();")
    anchor = "  await pendingSubmit;\n  c.removeListener(syncCaptcha);"
    overlay.literal(sheet, "retire native registration if its presenter went away", anchor,
                    "  if (!registered) c.retireNativeForm();\n" + anchor)


def patch_native_core_sync_commands(overlay):
    desktop = 'any(target_os = "macos", target_os = "windows")'
    anchor = "    // Metadata verification performs blocking network requests."
    general = f"""    #[cfg({desktop})]
    if let Some(input) = key.strip_prefix("md-native-general:") {{
        return SyncReturn(crate::native_core::general::snapshot(input));
    }}
    if key.starts_with("md-native-general-write:") {{
        return SyncReturn(String::new());
    }}
"""
    keyboard = f"""    #[cfg({desktop})]
    if let Some(input) = key.strip_prefix("md-native-keyboard:") {{
        return SyncReturn(crate::native_core::keyboard::snapshot(input));
    }}
"""
    security = f"""    #[cfg({desktop})]
    if let Some(input) = key.strip_prefix("md-native-security:") {{
        return SyncReturn(crate::native_core::security::snapshot(input));
    }}
    #[cfg({desktop})]
    if let Some(input) = key.strip_prefix("md-native-settings-grant:") {{
        return SyncReturn(crate::native_core::settings_grant::command(input, true));
    }}
"""
    network = f"""    #[cfg({desktop})]
    if let Some(input) = key.strip_prefix("md-native-network:") {{
        return SyncReturn(crate::native_core::network::snapshot(input));
    }}
"""
    previous_async_only = """    if key.starts_with("md-native-keyboard-write:")
        || key.starts_with("md-native-security-write:")
        || key.starts_with("md-native-network-command:")
    {
        return SyncReturn(String::new());
    }
"""
    async_only = previous_async_only.replace(
        '    if key.starts_with("md-native-keyboard-write:")',
        '    if key == "md-native-proxy-summary"\n'
        '        || key.starts_with("md-native-keyboard-write:")')
    profile = f"""    #[cfg({desktop})]
    if key == "md-native-profile-available" {{
        return SyncReturn("Y".to_owned());
    }}
    #[cfg({desktop})]
    if key == "md-native-profile-scope" {{
        return SyncReturn(crate::native_core::profile::current_scope());
    }}
"""
    styles = f"""    #[cfg({desktop})]
    if key == "md-native-ui-styles" {{
        return SyncReturn(crate::native_core::desktop_styles());
    }}
"""
    overlay.literal("src/flutter_ffi.rs", "read native Settings and profile scope",
                    anchor, styles + general + keyboard + security + network + async_only + profile + anchor,
                    previous=(general + keyboard + security + network + async_only + profile + anchor,
                              general + anchor, profile + anchor, general + profile + anchor,
                              general + keyboard + profile + anchor,
                              general + keyboard + security + profile + anchor,
                              general + keyboard + security + network + previous_async_only + profile + anchor,
                              general + keyboard + security.replace("command(input, true)", "command(input)")
                              + network + profile + anchor))


def patch_native_account_data(overlay):
    core = ROOT / "custom/native_core"
    for dest in ("mydesk/account/native_account_data.dart", "models/ab_model_native.dart"):
        overlay.asset(f"flutter/lib/{dest}", (core / Path(dest).name).read_bytes())

    ab = "flutter/lib/models/ab_model.dart"
    anchor = "import '../common.dart';\n"
    overlay.literal(ab, "Load the native address book producer", anchor,
                    anchor + "import '../mydesk/account/native_account_data.dart';\n\n"
                    "part 'ab_model_native.dart';\n")
    anchor = "  var _cacheLoadOnceFlag = false;\n"
    overlay.literal(ab, "Bind address books to the active API and account", anchor,
                    anchor + "  String _nativeAbScope = '';\n")
    anchor = '''    print("reset ab model");
'''
    overlay.literal(ab, "Invalidate native address book work on reset", anchor,
                    anchor + '''    if (MdNativeAccountData.enabled) {
      _nativeAbScope = '';
      _pulling = false;
      _personalAbGuid = null;
      _maxPeerOneAb = 0;
    }
''')
    anchor = "    if (gFFI.userModel.networkError.isNotEmpty) return;\n"
    overlay.literal(ab, "Pull the address book catalog and selected book through Rust", anchor,
                    anchor + '''    if (MdNativeAccountData.enabled) {
      await _pullNativeAb(force: force, quiet: quiet);
      return;
    }
''')
    anchor = "      _cacheLoadOnceFlag = true;\n"
    overlay.literal(ab, "Load the token-matched address book cache through Rust", anchor,
                    anchor + '''      if (MdNativeAccountData.enabled) {
        await _loadNativeAbCache();
        return;
      }
''')
    anchor = "  _deserializeCache(dynamic data) {\n    if (data == null) return;\n    reset();"
    overlay.literal(ab, "Keep the native cache intact when hydrating the model", anchor,
                    "  _deserializeCache(dynamic data, {bool resetModel = true}) {\n"
                    "    if (data == null) return;\n    if (resetModel) reset();")
    anchor = "  _saveCache() {\n    try {\n"
    overlay.literal(ab, "Save the existing address book cache format through Rust", anchor,
                    anchor + '''      if (MdNativeAccountData.enabled) {
        final scope = _nativeAbScope;
        if (MdNativeAccountData.isCurrent(scope)) {
          unawaited(MdNativeAccountData.request('saveAbCache', scope, _serializeCache()));
        }
        return;
      }
''')
    for line in ('debugPrint("load ab cache: $e");', "debugPrint('ab save:$e');",
                 'debugPrint("pull ab \\"${name()}\\"");',
                 'debugPrint("Error occurred while pulling address book: $e");',
                 "debugPrint('getRecentPeers: $e');", "debugPrint('_syncFromRecentWithoutLock: $e');",
                 'debugPrint("getdefaultSharedPassword: $e");', 'print("removeNonExistentTags: $e");'):
        overlay.literal(ab, "Keep account data out of native address book logs", line,
                        "if (!MdNativeAccountData.enabled) " + line)
    anchor = "  Future<bool> pullAbImpl({quiet = false});"
    overlay.literal(ab, "Bind each native book to its originating scope", anchor,
                    "  String _nativeScope = '';\n  Future<void>? _nativeWork;\n\n" + anchor,
                    previous="  String _nativeScope = '';\n\n" + anchor)
    for tail, handler in (("    bool ret = false;", "_pullNativeLegacyAb"),
                          ("    bool ret = true;", "_pullNativeBook")):
        anchor = "  Future<bool> pullAbImpl({quiet = false}) async {\n" + tail
        overlay.literal(ab, "Read book peers and tags through Rust", anchor,
                        anchor.replace(tail,
                                       f"    if (MdNativeAccountData.enabled) return {handler}(quiet);\n"
                                       + tail))

    desktop = 'any(target_os = "macos", target_os = "windows")'
    native = f'all(feature = "flutter", {desktop})'
    anchor = (f'#[cfg({native})]\n'
              '#[path = "../custom/native_core/profile_http.rs"]\n'
              'pub(crate) mod md_profile_http;')
    overlay.literal("src/common.rs", "Use the scoped account data transport", anchor,
                    f'#[cfg({native})]\n'
                    '#[path = "../custom/native_core/account_data_http.rs"]\n'
                    'pub(crate) mod md_account_data_http;\n\n' + anchor)
    ffi = "src/flutter_ffi.rs"
    anchor = f'    #[cfg({desktop})]\n    if let Some(id) = _key.strip_prefix("md-native-profile:")'
    auth_submit = f'''    #[cfg({desktop})]
    if let Some(id) = _key.strip_prefix("md-native-auth:").and_then(|id| id.parse().ok()) {{
        crate::native_core::auth::submit(id, &_value);
        return;
    }}
'''
    account_submit = f'''    #[cfg({desktop})]
    if let Some(id) = _key.strip_prefix("md-native-account-data:").and_then(|id| id.parse().ok()) {{
        crate::native_core::account_data::submit(id, &_value);
        return;
    }}
'''
    overlay.literal(ffi, "Submit native auth and account data work on macOS and Windows", anchor,
                    auth_submit + account_submit + anchor,
                    previous=(auth_submit + anchor, account_submit + anchor))
    anchor = '    SyncReturn(main_get_common(key))\n'
    auth_control = f'''    #[cfg({desktop})]
    if let Some(command) = key.strip_prefix("md-native-auth-") {{
        return SyncReturn(crate::native_core::auth::command(command));
    }}
'''
    account_control = f'''    #[cfg({desktop})]
    if key == "md-native-account-data-available" {{
        return SyncReturn("Y".to_owned());
    }}
'''
    overlay.literal(ffi, "Expose the native auth and account data controls", anchor,
                    auth_control + account_control + anchor,
                    previous=(auth_control + anchor, account_control + anchor))
    anchor = '\n[target.\'cfg(not(target_os = "linux"))\'.dependencies]\n'
    overlay.literal("Cargo.toml", "Decode gzip from the rendezvous proxy", anchor,
                    'flate2 = "1"\n' + anchor)
    anchor = ' "flutter_rust_bridge",\n "fon",\n'
    overlay.literal("Cargo.lock", "Record the existing gzip dependency for RustDesk", anchor,
                    ' "flate2",\n' + anchor)
    anchor = "impl LocalConfig {\n"
    overlay.literal(CONFIG, "Hold the local account scope while committing its cache", anchor,
                    anchor + '''    pub fn with_option_values<const N: usize, T>(
        keys: [&str; N],
        f: impl FnOnce([String; N]) -> T,
    ) -> T {
        let config = LOCAL_CONFIG.read().unwrap();
        f(keys.map(|key| get_or(&OVERWRITE_LOCAL_SETTINGS, &config.options, &DEFAULT_LOCAL_SETTINGS, key)
            .unwrap_or_default()))
    }

''')
    for record, field in (("Ab", "ab_entries"), ("Group", "users")):
        anchor = f"pub struct {record} {{\n"
        overlay.literal(CONFIG, f"Read the optional API scope on native {field} caches", anchor,
                        anchor + '    #[serde(default, skip_serializing)]\n'
                        '    pub md_native_scope: String,\n')
        anchor = f"impl {record} {{\n    fn path() -> PathBuf {{\n"
        overlay.literal(CONFIG, f"Save the native {field} cache atomically", anchor,
                        f'''impl {record} {{
    #[cfg({desktop})]
    pub fn store_native(json: String) -> crate::ResultType<()> {{
        store_native_account_cache(Self::path(), json)
    }}

    fn path() -> PathBuf {{
''')
        anchor = f"pub fn main_clear_{record.lower()}() {{\n"
        overlay.literal(ffi, f"Keep a native {field} reset scoped to sign-out", anchor,
                        anchor + f'''    #[cfg({desktop})]
    if crate::native_core::account_data::clear_cache_on_sign_out(config::{record}::remove) {{
        return;
    }}
''')
    anchor = '#[derive(Debug, Default, Serialize, Deserialize, Clone)]\npub struct Ab {'
    overlay.literal(CONFIG, "Preserve the previous encrypted cache if a native save fails",
                    anchor, f'''#[cfg({desktop})]
fn store_native_account_cache(path: PathBuf, json: String) -> crate::ResultType<()> {{
    let data = compress(json.as_bytes());
    if data.len() > 64 * 1024 * 1024 {{
        return Err(anyhow!("Account cache is too large"));
    }}
    let data = symmetric_crypt(&data, true)
        .map_err(|_| anyhow!("Failed to encrypt account cache"))?;
    let temp = path.with_extension(format!("{{}}.tmp", uuid::Uuid::new_v4()));
    let mut options = fs::OpenOptions::new();
    options.write(true).create_new(true);
    #[cfg(unix)]
    {{
        use std::os::unix::fs::OpenOptionsExt;
        options.mode(0o600);
    }}
    let mut file = options.open(&temp)?;
    let written = file.write_all(&data).and_then(|_| file.sync_all());
    drop(file);
    let saved = written.and_then(|_| fs::rename(&temp, path));
    if saved.is_err() {{
        let _ = fs::remove_file(&temp);
    }}
    Ok(saved?)
}}

''' + anchor)
    anchor = "    if !access_token.is_empty() && access_token == ab.access_token {\n"
    overlay.literal("src/client.rs", "Check the native cache scope before using a saved hash",
                    anchor, anchor + f'''        #[cfg({native})]
        if !crate::native_core::account_data::cache_matches_scope(&ab.md_native_scope) {{
            return;
        }}
''')


def patch_native_ab_writes(overlay):
    ab = "flutter/lib/models/ab_model.dart"
    overlay.asset("flutter/lib/models/ab_model_native_writes.dart",
                  (ROOT / "custom/native_core/ab_model_native_writes.dart").read_bytes())
    anchor = "part 'ab_model_native.dart';\n"
    overlay.literal(ab, "Include native address book edits", anchor,
                    anchor + "part 'ab_model_native_writes.dart';\n")
    anchor = "  LegacyAb();\n"
    overlay.literal(ab, "Keep a legacy edit's draft private until readback", anchor,
                    anchor + "  LegacyAb? _nativeDraftOf;\n")

    def before(anchor, addition):
        overlay.literal(ab, "Submit address book edits through Rust", anchor, addition + anchor)

    anchor = '    debugPrint("pushAb: toastIfFail:$toastIfFail, toastIfSucc:$toastIfSucc");'
    before(anchor, '''    if (MdNativeAccountData.enabled) {
      return _pushNativeLegacy(toastIfFail, toastIfSucc);
    }
''')
    legacy_edits = [
        ("bool full = false;", "draft.addPeers(ps)", "_nativeAbWriteFailed"),
        ("peers.map((e) {\n      if (ids.contains(e.id)) {",
         "draft.changeTagForPeers(ids, tags)", "false"),
        ("final it = peers.where((element) => element.id == id);\n    if (it.isEmpty) {",
         "draft.changeAlias(id: id, alias: alias)", "false"),
        ("bool peerSyncEqual(Peer a, Peer b) {", "draft.syncFromRecent(recents)", "null"),
        ("bool changed = false;\n    final it = peers.where((element) => element.id == id);",
         "draft.changePersonalHashPassword(id, hash)", "false"),
        ("peers.removeWhere((e) => ids.contains(e.id));", "draft.deletePeers(ids)", "false"),
        ("for (var e in tagList) {\n      if (!tagContainBy(e)) {",
         "draft.addTags(tagList, tagColorMap)", "false"),
        ("tags.value = tags.map((e) {",
         "draft.renameTag(oldTag, newTag)", "false"),
        ("if (tags.contains(tag)) {\n      tagColors[tag] = color.value;",
         "draft.setTagColor(tag, color)", "false"),
    ]
    for body, edit, stale in legacy_edits:
        if stale == "null":
            branch = f"      await _editNativeLegacy<void>((draft) => {edit}, null);\n      return;\n"
        else:
            branch = f"      return _editNativeLegacy((draft) => {edit}, {stale});\n"
        before("    " + body,
               "    if (MdNativeAccountData.enabled && _nativeDraftOf == null) {\n"
               + branch + "    }\n")
    anchor = "    gFFI.abModel.selectedTags.remove(tag);"
    overlay.literal(ab, "Keep a draft tag deletion out of the live selection", anchor,
                    '''    if (MdNativeAccountData.enabled && _nativeDraftOf == null) {
      return _deleteNativeLegacyTag(tag);
    }
    if (_nativeDraftOf == null) gFFI.abModel.selectedTags.remove(tag);''',
                    previous='''    if (MdNativeAccountData.enabled && _nativeDraftOf == null) {
      return _editNativeLegacy((draft) => draft.deleteTag(tag), false);
    }
''' + anchor)

    shared_edits = [
        ("Future<String?> addPeers(List<Map<String, dynamic>> ps) async {",
         "      return _addNativeSharedPeers(ps);", "peer/add"),
        ("Future<bool> changeTagForPeers(List<String> ids, List<dynamic> tags) async {",
         """      return _nativeSharedResult('updatePeer',
          () => [for (final id in ids) {'id': id, 'tags': tags}]);""", "peer/update"),
        ("Future<bool> changeAlias({required String id, required String alias}) async {",
         "      return _nativeSharedResult('updatePeer', () => [{'id': id, 'alias': alias}]);",
         "peer/update"),
        ("Future<bool> changeNote({required String id, required String note}) async {",
         "      return _nativeSharedResult('updatePeer', () => [{'id': id, 'note': note}]);",
         "peer/update"),
        ("Future<bool> _setPassword(Object bodyContent) async {",
         "      return _nativeSharedResult('updatePeer', () => [bodyContent], bump: false);", "peer/update"),
        ("Future<bool> deletePeers(List<String> ids) async {",
         "      return _nativeSharedResult('deletePeers', () => [ids]);", "peer"),
        ("Future<bool> addTags(\n      List<String> tagList, Map<String, int> tagColorMap) async {",
         """      return _nativeSharedResult('addTag', () => [
        for (final tag in tagList) {
          'name': tag,
          'color': tagColorMap[tag] ??
              str2color2(tag, existing: tagColors.values.toList()).value,
        },
      ]);""", "tag/add"),
        ("Future<bool> setTagColor(String tag, Color color) async {",
         "      return _nativeSharedResult('updateTag', () => [{'name': tag, 'color': color.value}]);",
         "tag/update"),
        ("Future<bool> deleteTag(String tag) async {",
         "      return _nativeSharedResult('deleteTags', () => [[tag]]);", "tag"),
    ]
    for declaration, branch, route in shared_edits:
        api = f'"${{await bind.mainGetApiServer()}}/api/ab/{route}/${{profile.guid}}";'
        tail = ("    try {\n      final api = " + api if route == "tag"
                else "    try {\n      final api =\n          " + api)
        anchor = f"  {declaration}\n{tail}"
        overlay.literal(ab, "Submit shared or personal book edits through Rust", anchor,
                        f"  {declaration}\n    if (MdNativeAccountData.enabled) {{\n"
                        f"{branch}\n    }}\n{tail}")
    anchor = ('    try {\n      final api =\n'
              '          "${await bind.mainGetApiServer()}/api/ab/tag/rename/${profile.guid}";')
    before(anchor, """    if (MdNativeAccountData.enabled) {
      return _nativeSharedResult('renameTag', () => [{'old': oldTag, 'new': newTag}]);
    }
""")
    anchor = "    bool uiUpdate = false;\n    bool saveCache = false;"
    before(anchor, """    if (MdNativeAccountData.enabled) {
      await _syncNativeShared(recents);
      return;
    }
""")
    for call in ("await personalAb.pullAb(quiet: true);", "await ab.pullAb(quiet: true);"):
        # The awaited command result already contains readback on the native path.
        anchor = ("      ret = await personalAb.changePersonalHashPassword(id, hash);\n      "
                  if call.startswith("await personalAb") else
                  "    final ret = await ab.changeSharedPassword(id, password);\n    ")
        overlay.literal(ab, "Keep one readback after password edits", anchor + call,
                        anchor + "if (!MdNativeAccountData.enabled) " + call)

    anchor = "      final recents = await getRecentPeers();\n"
    overlay.literal(ab, "Bind recent-session sync to the book active before loading peers", anchor,
                    "      final nativeBook = MdNativeAccountData.enabled ? current : null;\n"
                    + anchor + "      if (nativeBook != null &&\n"
                    "          (!identical(nativeBook, current) || !nativeBook._nativeBookCurrent)) return;\n")
    for declaration, operation, stale in (
        ("Future<bool> renameTag(String oldTag, String newTag) async {",
         "final ret = await current.renameTag(oldTag, newTag);", "false"),
        ("Future<bool> deletePeers(List<String> ids) async {",
         "final ret = await current.deletePeers(ids);", "false"),
    ):
        anchor = f"  {declaration}\n    {operation}"
        overlay.literal(ab, "Recheck the selected book before applying selection changes", anchor,
                        f"  {declaration}\n"
                        "    final nativeBook = MdNativeAccountData.enabled ? current : null;\n"
                        f"    {operation}\n    if (nativeBook != null &&\n"
                        "        (!identical(nativeBook, current) || !nativeBook._nativeBookCurrent))"
                        f" return {stale};")
    anchor = "    selectedTags.value = selectedTags.map((e) {\n"
    overlay.literal(ab, "Update the selection after the native tag rename is read back", anchor,
                    """    if (nativeBook != null &&
        (!nativeBook.tags.contains(newTag) || nativeBook.tags.contains(oldTag))) return ret;
""" + anchor)


def patch_native_directory(overlay):
    core = ROOT / "custom/native_core"
    for dest in ("models/group_model_native.dart", "mydesk/account_devices_native.dart"):
        overlay.asset(f"flutter/lib/{dest}", (core / Path(dest).name).read_bytes())
    group = "flutter/lib/models/group_model.dart"
    anchor = "import 'package:flutter/widgets.dart';\n"
    overlay.literal(group, "Support queued group cache writes", anchor,
                    "import 'dart:async';\n" + anchor)
    anchor = "import '../utils/http_service.dart' as http;\n"
    overlay.literal(group, "Load the native directory producer", anchor,
                    "import '../mydesk/account/native_account_data.dart';\n"
                    + anchor + "\npart 'group_model_native.dart';\n")
    anchor = "  var _statusCode = 200;\n"
    overlay.literal(group, "Scope native group pulls", anchor,
                    anchor + "  String _nativeGroupScope = '';\n"
                    "  bool _nativeGroupPulling = false;\n")
    anchor = "    if (gFFI.userModel.networkError.isNotEmpty) return;\n"
    overlay.literal(group, "Read device groups, users and peers through Rust", anchor,
                    anchor + '''    if (MdNativeAccountData.enabled) {
      await _pullNativeGroup(force, quiet);
      return;
    }
''')
    anchor = "      _cacheLoadOnceFlag = true;\n"
    overlay.literal(group, "Load the token-matched group cache through Rust", anchor,
                    anchor + '''      if (MdNativeAccountData.enabled) {
        await _loadNativeGroupCache();
        return;
      }
''')
    anchor = '      final map = (<String, dynamic>{\n'
    overlay.literal(group, "Save the same group cache fields through Rust", anchor,
                    '''      if (MdNativeAccountData.enabled) {
        final scope = _nativeGroupScope;
        if (MdNativeAccountData.isCurrent(scope)) {
          unawaited(MdNativeAccountData.request('saveGroupCache', scope, {
            "device_groups": deviceGroups.map((e) => e.toGroupCacheJson()).toList(),
            "users": users.map((e) => e.toGroupCacheJson()).toList(),
            "peers": peers.map((e) => e.toGroupCacheJson()).toList(),
          }));
        }
        return;
      }
''' + anchor)
    anchor = "  reset() async {\n"
    overlay.literal(group, "Invalidate native group work on reset", anchor,
                    anchor + '''    if (MdNativeAccountData.enabled) {
      _nativeGroupScope = '';
      _nativeGroupPulling = false;
      groupLoading.value = false;
      _statusCode = 200;
    }
''')
    for line in ("debugPrint('group save:$e');", 'debugPrint("load group cache: $e");'):
        overlay.literal(group, "Keep group cache data out of logs", line,
                        "if (!MdNativeAccountData.enabled) " + line)

    ab = "flutter/lib/models/ab_model.dart"
    anchor = "  BaseAb get current => addressbooks[_currentName.value] ?? _dummyAb;\n"
    overlay.literal(ab, "Hide books from an obsolete account or API", anchor,
                    "  BaseAb get current => MdNativeAccountData.enabled &&\n"
                    "      !MdNativeAccountData.isCurrent(_nativeAbScope)\n"
                    "      ? _dummyAb\n"
                    "      : addressbooks[_currentName.value] ?? _dummyAb;\n")

    devices = "flutter/lib/mydesk/devices.dart"
    anchor = "import 'account_devices.dart';\n"
    overlay.literal(devices, "Use the scoped owned-device reader", anchor,
                    anchor + "import 'account/native_account_data.dart';\n")
    anchor = "  Map<String, Peer> _accountPeers = {};\n"
    overlay.literal(devices, "Scope the live owned-device list", anchor,
                    anchor + "  String _nativeAccountScope = '';\n")
    anchor = "      if (bind.mainGetLocalOption(key: 'access_token').isEmpty) {\n"
    overlay.literal(devices, "Wait for the native profile cache to finish the sign-in", anchor,
                    """      if (bind.mainGetLocalOption(key: 'access_token').isEmpty ||
          (MdNativeAccountData.enabled && !MdNativeAccountData.hasAccount(username))) {
""")
    anchor = "    final headers = getHttpHeaders();\n"
    overlay.literal(devices, "Bind the device request before resolving its API", anchor,
                    '''    final nativeScope = MdNativeAccountData.enabled
        ? MdNativeAccountData.scope : null;
''' + anchor)
    anchor = "        username == gFFI.userModel.userName.value &&\n"
    overlay.literal(devices, "Discard owned-device results from an obsolete API or account", anchor,
                    anchor + "        (nativeScope == null || MdNativeAccountData.isCurrent(nativeScope)) &&\n")
    call = ("          apiServer: server,\n"
            "          username: username,\n"
            "          headers: headers,\n")
    publication_guard = "          isCurrent: scope == null ? null : isCurrentSession);\n"
    anchor = "          apiServer: server, username: username, headers: headers"
    overlay.literal(devices, "Scope owned-device reads and hardware specs publication", anchor + ");\n",
                    call + "          nativeScope: nativeScope,\n" + publication_guard,
                    previous=(anchor + ",\n          nativeScope: nativeScope);\n",
                              call + publication_guard))
    anchor = "      if (!isCurrentSession()) return;\n"
    overlay.literal(devices, "Keep presence scoped to the account that supplied it", anchor,
                    anchor + '''      final scopeChanged = nativeScope != null && nativeScope != _nativeAccountScope;
      if (scopeChanged) {
        _nativeAccountScope = nativeScope;
        _accountPeers = {};
      }
''')
    anchor = "      if (peers.length == _accountPeers.length &&\n"
    overlay.literal(devices, "Publish readiness for an empty signed-in directory", anchor,
                    "      if (!scopeChanged && peers.length == _accountPeers.length &&\n")
    anchor = "      unawaited(_adoptLocalNames(peers));"
    overlay.literal(devices, "Keep name adoption on the device request's account", anchor,
                    "      unawaited(_adoptLocalNames(peers, nativeScope: nativeScope));")
    anchor = "  Future<void> _adoptLocalNames(Map<String, Peer> peers) async {\n"
    overlay.literal(devices, "Recheck the account during asynchronous name adoption", anchor,
                    """  Future<void> _adoptLocalNames(Map<String, Peer> peers, {String? nativeScope}) async {
    bool active() => nativeScope == null || MdNativeAccountData.isCurrent(nativeScope);
""")
    anchor = "    if (!await MdDeviceNames.instance.pull()) return;"
    overlay.literal(devices, "Stop adopting names after the device account changes", anchor,
                    "    if (!await MdDeviceNames.instance.pull() || !active()) return;")
    anchor = "      alias = alias.trim();"
    overlay.literal(devices, "Recheck the account after looking up a local alias", anchor,
                    "      if (!active()) return;\n" + anchor)
    anchor = "    if (changed) {\n"
    overlay.literal(devices, "Persist alias adoption only on the original scope", anchor,
                    "    if (changed && active()) {\n")
    anchor = "  Peer? accountPeer(String id) => _accountPeers[id];\n"
    overlay.literal(devices, "Hide owned peers outside their API and account", anchor,
                    '''  Peer? accountPeer(String id) => _liveAccountPeers[id];

  Map<String, Peer> get _liveAccountPeers =>
      !MdNativeAccountData.enabled || MdNativeAccountData.isCurrent(_nativeAccountScope)
          ? _accountPeers : const {};

  String? get nativeSignedInScope => gFFI.userModel.isLogin &&
      MdNativeAccountData.enabled && MdNativeAccountData.isCurrent(_nativeAccountScope)
      ? _nativeAccountScope : null;

  Iterable<Peer> get nativeAddressBook =>
      gFFI.abModel.currentAbPeers.map(_withAlias);

  Iterable<Peer> get nativeOwnedDevices => _liveAccountPeers.values.map(_withAlias);
''')
    for reader in ("_accountPeers.values.where((peer)", "addAll(_accountPeers.values);"):
        overlay.literal(devices, "Feed only current owned peers to the Dart fallback", reader,
                        reader.replace("_accountPeers", "_liveAccountPeers"))

    account = "flutter/lib/mydesk/account_devices.dart"
    anchor = "import 'package:flutter_hbb/utils/http_service.dart' as http;\n"
    overlay.literal(account, "Load the native owned-device producer", anchor,
                    anchor + "import 'account/native_account_data.dart';\n\n"
                    "part 'account_devices_native.dart';\n")
    anchor = "Map<String, MdDeviceSpecs> mdAccountDeviceSpecs = const {};\n"
    overlay.literal(account, "Only expose hardware specs from the active account scope", anchor,
                    """Map<String, MdDeviceSpecs> _accountDeviceSpecs = const {};

Map<String, MdDeviceSpecs> get mdAccountDeviceSpecs =>
    !MdNativeAccountData.enabled || MdNativeAccountData.isCurrent(_nativeSpecsScope)
        ? _accountDeviceSpecs : const {};
""")
    anchor = "      mdAccountDeviceSpecs = Map.unmodifiable(specs);"
    overlay.literal(account, "Keep the Dart device specs on their existing storage path", anchor,
                    "      _accountDeviceSpecs = Map.unmodifiable(specs);")
    anchor = "  required Map<String, String> headers,\n"
    native_scope = "  String? nativeScope,\n"
    publication_guard = "  bool Function()? isCurrent,\n"
    body = "}) async {\n"
    native_read = "  if (nativeScope != null) return _fetchNativeAccountDevices(nativeScope, username);\n"
    overlay.literal(account, "Scope native owned-device reads and fallback HTTP results",
                    anchor + body, anchor + native_scope + publication_guard + body + native_read,
                    previous=(anchor + native_scope + body + native_read,
                              anchor + publication_guard + body))


def patch_native_device_services(overlay):
    source = ROOT / "custom/native_core/native_device_services.dart"
    directory = "flutter/lib/mydesk"
    overlay.asset(f"{directory}/sync/native_device_services.dart", source.read_bytes())
    events = f"{directory}/sync/account_events.dart"
    anchor = "import '../wallpaper/wallpaper_service.dart' show MdWallpapers;\n"
    overlay.literal(events, "Import the native account feed", anchor,
                    anchor + "import 'native_device_services.dart';\n")
    anchor = "    _started = true;\n"
    overlay.literal(events, "Use one account feed for the main engine", anchor,
                    anchor + """    if (MdNativeDeviceServices.enabled) {
      MdNativeDeviceServices.listenToEvents((event) {
        _scope = event['scope'] as String;
        _healthy = event['healthy'] == true;
        for (final topic in (event['topics'] as List).whereType<String>()) {
          _handle(topic);
        }
      });
      gFFI.userModel.userName.listen((_) => MdNativeDeviceServices.wakeEvents());
      return;
    }
""")
    anchor = "  bool get healthy => _healthy;"
    overlay.literal(events, "Ignore health from an obsolete account feed", anchor,
                    """  bool get healthy =>
      _healthy && (!MdNativeDeviceServices.enabled ||
          _scope == MdNativeDeviceServices.scope);""")
    anchor = "      debugPrint('account event $topic: $error');"
    overlay.literal(events, "Keep native feed handler errors private", anchor,
                    """      if (MdNativeDeviceServices.enabled) {
        debugPrint('Unable to refresh after a MyDesk account event');
      } else {
  """ + anchor + """
      }""")
    anchor = "  Future<void> _bump(String topic) async {\n"
    overlay.literal(events, "Send opted-in topic bumps from Rust", anchor,
                    anchor + """    if (MdNativeDeviceServices.enabled) {
      await MdNativeDeviceServices.bumpEvent(topic);
      return;
    }
""")


def patch_native_device_metadata(overlay):
    directory = "flutter/lib/mydesk"
    sources = ROOT / "custom/native_core"
    names = f"{directory}/devices/device_names.dart"
    info = f"{directory}/devices/device_info_sync.dart"
    for file in (names, info):
        anchor = "import '../wake/wake_model.dart' show mdWakeApiAllowed;\n"
        overlay.literal(file, "Import native device metadata service", anchor,
                        anchor + "import '../sync/native_device_services.dart';\n")

    anchor = "    final scope = _scopeOf(username);\n"
    overlay.literal(names, "Scope durable synced names to the effective API", anchor,
                    anchor + """    final api = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.apiScope
        : null;
    if (api == '') return const {};
    final cacheScope = api == null ? scope : '$scope:$api';
""")
    for anchor in ("raw != _syncedRaw || scope != _syncedScope", "_syncedScope = scope;"):
        overlay.literal(names, "Key name memoization by API and account", anchor,
                        anchor.replace("scope", "cacheScope"))
    anchor = "        if (data['scope'] == scope) {"
    overlay.literal(names, "Check the synced name cache's API", anchor,
                    "        if (data['scope'] == scope && (api == null || data['apiScope'] == api)) {")
    anchor = "    if (_loaded && _cacheSession == session) return _names[id];"
    overlay.literal(names, "Use only the current live synced names", anchor,
                    """    if (_loaded && _cacheSession == session &&
        (!MdNativeDeviceServices.enabled ||
            _nativeScope == MdNativeDeviceServices.scope)) {
      return _names[id];
    }""")
    anchor = "  Future<bool> _request({String? id, String? name}) {\n"
    begin, end = "  // MYDESK_NATIVE_NAMES_BEGIN", "  // MYDESK_NATIVE_NAMES_END"
    overlay.block(names, "Receive names published by Rust", anchor,
                  f"{begin}\n{(sources / 'device_names_native.dart').read_text()}{end}\n", begin, end)
    overlay.literal(names, "Use Rust for opted-in name pulls and writes", anchor,
                    anchor + """    if (MdNativeDeviceServices.enabled) {
      return _requestNative(id: id, name: name);
    }
""")

    anchor = "  Map<String, String> of(String id) => _devices[id] ?? const {};"
    overlay.literal(info, "Hide hardware details from an obsolete account", anchor,
                    """  Map<String, String> of(String id) =>
      MdNativeDeviceServices.enabled && _scope != MdNativeDeviceServices.scope
          ? const {}
          : _devices[id] ?? const {};""")
    anchor = "  Future<void> sync(String selfId, {bool force = false}) async {\n"
    overlay.literal(info, "Use Rust for opted-in hardware publication and refresh", anchor,
                    anchor + """    if (MdNativeDeviceServices.enabled) {
      await _syncNative(selfId, force);
      return;
    }
""")
    anchor = "  void _reset(String scope) {"
    begin, end = "  // MYDESK_NATIVE_INFO_BEGIN", "  // MYDESK_NATIVE_INFO_END"
    overlay.block(info, "Receive hardware details published by Rust", anchor,
                  f"{begin}\n{(sources / 'device_info_native.dart').read_text()}{end}\n", begin, end)

    devices = f"{directory}/devices.dart"
    actions = f"{directory}/devices/device_actions.dart"
    for file, anchor, imp in (
        (devices, "import 'sync/account_events.dart';\n", "sync/native_device_services.dart"),
        (actions, "import '../account_devices.dart' show mdAccountDeviceSpecs;\n",
         "../sync/native_device_services.dart"),
    ):
        overlay.literal(file, "Import scope for synced alias publication", anchor,
                        anchor + f"import '{imp}';\n")
    anchor = "    final adopted =\n"
    overlay.literal(devices, "Bind legacy alias adoption to the original account", anchor,
                    """    final scope = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.scope
        : null;
    bool scopeCurrent() => scope == null ||
        (scope.isNotEmpty && scope == MdNativeDeviceServices.scope);
""" + anchor)
    for anchor in ("    var changed = false;\n    for (final peer in peers.values) {",
                   "      await MdDeviceNames.instance.push(peer.id, alias);",
                   "      adopted.remove('');"):
        indent = anchor[:len(anchor) - len(anchor.lstrip())]
        overlay.literal(devices, "Check scope before adopting names", anchor,
                        indent + "if (!scopeCurrent()) return;\n" + anchor)
    anchor = "    bool isCurrentSession() =>\n        _started &&\n"
    overlay.literal(devices, "Bind account peer publication to the original API", anchor,
                    """    final scope = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.scope
        : null;
    bool isCurrentSession() =>
        _started &&
        (scope == null || scope == MdNativeDeviceServices.scope) &&
""")
    account_devices = f"{directory}/account_devices.dart"
    anchor = "    final response = await http.get("
    overlay.literal(account_devices, "Skip obsolete account device requests", anchor,
                    "    if (isCurrent?.call() == false) return const {};\n" + anchor)
    anchor = "    if (rows.isEmpty || seen >= (body['total'] as int) || page >= 100) {\n"
    overlay.literal(account_devices, "Discard obsolete account device specs", anchor,
                    anchor + "      if (isCurrent?.call() == false) return const {};\n")
    anchor = "  Future<void> _applyRename(String id, String newName) async {\n    if (id.isEmpty) return;\n"
    overlay.literal(actions, "Capture API scope before the asynchronous alias write", anchor,
                    anchor + """    final scope = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.scope
        : null;
""")
    anchor = "            token == bind.mainGetLocalOption(key: 'access_token')\n        ? MdDeviceNames.instance.push"
    overlay.literal(actions, "Avoid migrating an in-flight rename to a new API", anchor,
                    "            token == bind.mainGetLocalOption(key: 'access_token') &&\n"
                    "            (scope == null || scope == MdNativeDeviceServices.scope)\n"
                    "        ? MdDeviceNames.instance.push")


def patch_native_device_wallpaper(overlay):
    file = "flutter/lib/mydesk/wallpaper/wallpaper_service.dart"
    anchor = "import 'package:flutter_hbb/common.dart' show isDesktop, isTest, isWeb;"
    overlay.literal(file, "Identify the main and session wallpaper consumers", anchor,
                    "import 'package:flutter_hbb/common.dart'\n"
                    "    show DesktopType, desktopType, isDesktop, isTest, isWeb;")
    anchor = "import '../sync/account_events.dart';\n"
    overlay.literal(file, "Import the native wallpaper service", anchor,
                    anchor + "import '../sync/native_device_services.dart';\n")
    anchor = "  _WallpaperSession(this.server, this.token, this.username, this.deviceId);"
    overlay.literal(file, "Bind wallpaper work to the account that started it", anchor,
                    """  _WallpaperSession(this.server, this.token, this.username, this.deviceId,
      {this.nativeApiScope});

  final String? nativeApiScope;""")
    anchor = "  Future<http.Response> request("
    begin, end = "  // MYDESK_NATIVE_WALLPAPER_BEGIN", "  // MYDESK_NATIVE_WALLPAPER_END"
    source = (ROOT / "custom/native_core/wallpaper_native.dart").read_text()
    overlay.block(file, "Add scoped Rust wallpaper loads and removal", anchor,
                  f"{begin}\n{source}{end}\n", begin, end)
    anchor = "  }) async {\n    final uri = server!;"
    overlay.literal(file, "Use Rust for opted-in wallpaper GET and DELETE", anchor,
                    """  }) async {
    if (nativeApiScope != null) return _requestNative(method, id, etag);
    final uri = server!;""")
    anchor = "    final write = _preferenceWrite.then((_) async {\n"
    overlay.literal(file, "Capture the account before queuing share removal", anchor,
                    """    final origin = _session;
""" + anchor)
    anchor = "          session.server != null &&\n          _isCurrent(session)) {"
    overlay.literal(file, "Discard removal for an obsolete wallpaper session", anchor,
                    "          session.server != null &&\n"
                    "          (session.nativeApiScope == null || identical(session, origin)) &&\n"
                    "          _isCurrent(session)) {")
    anchor = "    if (!_desktop || peerId.isEmpty) return null;\n"
    overlay.literal(file, "Capture scope before reading session wallpaper cache keys",
                    anchor, anchor + """    final scope = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.scope
        : null;
    final apiScope = scope == null ? null : MdNativeDeviceServices.apiScope;
""")
    anchor = "    final server = _wallpaperServer(await bind.mainGetApiServer());\n    final session = _WallpaperSession(server, token, username, '');"
    overlay.literal(file, "Scope session-window cache and cold reads", anchor,
                    """    final server = _wallpaperServer(await bind.mainGetApiServer());
    final session = _WallpaperSession(server, token, username, '', nativeApiScope: apiScope);
    bool current() => scope == null ||
        (scope.isNotEmpty && scope == MdNativeDeviceServices.scope && session.scopeCurrent);
    if (!current()) return null;""")
    anchor = "          if (bytes.length <= _maxBytes && _isJpeg(bytes)) return bytes;"
    overlay.literal(file, "Discard disk wallpaper from an obsolete scope", anchor,
                    "          if (!current()) return null;\n" + anchor)
    anchor = "      final response = await session.request('GET', peerId);\n"
    overlay.literal(file, "Discard a session wallpaper result after switching accounts",
                    anchor, anchor + "      if (!current()) return null;\n")
    anchor = "    final generation = ++_generation;\n    try {"
    overlay.literal(file, "Capture scope before looking up the wallpaper server", anchor,
                    """    final apiScope = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.apiScope
        : null;
""" + anchor)
    anchor = "        apiServer ?? await bind.mainGetApiServer(),"
    overlay.literal(file, "Use the effective API on the native path", anchor,
                    "        (apiScope == null ? apiServer : null) ?? await bind.mainGetApiServer(),")
    anchor = "      if (generation != _generation || token != _token() || id.isEmpty) return;"
    overlay.literal(file, "Check wallpaper scope before opening caches", anchor,
                    anchor + "\n      if (apiScope != null && apiScope != MdNativeDeviceServices.apiScope) {\n"
                    "        return;\n      }")
    anchor = "          old.username == username &&\n"
    overlay.literal(file, "Include API scope in wallpaper session equality", anchor,
                    anchor + "          old.nativeApiScope == apiScope &&\n")
    anchor = "      final session = _WallpaperSession(server, token, username, id);"
    overlay.literal(file, "Capture wallpaper session scope", anchor,
                    "      final session = _WallpaperSession(server, token, username, id, nativeApiScope: apiScope);")
    anchor = "      identical(_session, session) && _token() == session.token;"
    overlay.literal(file, "Guard wallpaper render and disk writes against scope changes", anchor,
                    "      identical(_session, session) && _token() == session.token && session.scopeCurrent;")

    card = "flutter/lib/mydesk/remote/connecting_card.dart"
    anchor = "import '../i18n/i18n.dart';\n"
    overlay.literal(card, "Import the session wallpaper scope", anchor,
                    anchor + "import '../sync/native_device_services.dart';\n")
    anchor = """    if (_shared.containsKey(id)) {
      final bytes = _shared[id];"""
    overlay.literal(card, "Scope the connecting card's wallpaper cache", anchor,
                    """    final origin = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.scope
        : null;
    if (origin == '') return;
    final cacheKey = origin == null ? id : '$origin:$id';
    if (_shared.containsKey(cacheKey)) {
      final bytes = _shared[cacheKey];""")
    anchor = "      _shared[id] = bytes;"
    overlay.literal(card, "Recheck wallpaper scope before showing the image", anchor,
                    """      if (origin != null && origin != MdNativeDeviceServices.scope) return;
      _shared[cacheKey] = bytes;""")


def patch_native_remote_sessions(overlay):
    file = "flutter/lib/mydesk/remote_sessions/remote_sessions.dart"
    anchor = "import 'package:flutter_hbb/models/platform_model.dart' show bind;"
    overlay.literal(file, "Listen for the Rust remote-session index", anchor,
                    "import 'package:flutter_hbb/models/platform_model.dart' show bind, platformFFI;")
    anchor = "import '../wake/wake_model.dart' show mdWakeApiAllowed;\n"
    overlay.literal(file, "Import the native remote sessions service", anchor,
                    anchor + "import '../sync/native_device_services.dart';\n")
    anchor = "  if (!rs._available || peerId.isEmpty) return;\n"
    overlay.literal(file, "Report outgoing session close from Rust", anchor,
                    anchor + """  if (MdNativeDeviceServices.enabled) {
    MdNativeDeviceServices.reportSessionEnded(peerId, type);
    return;
  }
""")
    anchor = "  Future<_Account?> _account() async {"
    begin, end = "  // MYDESK_NATIVE_SESSIONS_BEGIN", "  // MYDESK_NATIVE_SESSIONS_END"
    source = (ROOT / "custom/native_core/remote_sessions_native.dart").read_text()
    overlay.block(file, "Receive scoped watched sessions", anchor,
                  f"{begin}\n{source}{end}\n", begin, end)
    anchor = "    if (token == null || token != _token) return const [];"
    overlay.literal(file, "Read only the current native session index", anchor,
                    """    if (MdNativeDeviceServices.enabled) {
      if (_nativeScope.isEmpty || _nativeScope != MdNativeDeviceServices.scope) {
        return const [];
      }
    } else {
  """ + anchor + """
    }""")
    anchor = "    if (!_available || ++_watchers != 1) return;\n"
    overlay.literal(file, "Subscribe to the Rust watch while the page needs sessions", anchor,
                    anchor + """    if (MdNativeDeviceServices.enabled) {
      _watchNative();
      return;
    }
""")
    anchor = "  void resetAccount() {\n    _generation++;\n"
    overlay.literal(file, "Invalidate a Rust session watch on account reset or unwatch", anchor,
                    anchor + """    if (_listening) {
      _nativeScope = '';
      _watchNative();
    }
""")
    anchor = "      _markSelfDisconnect(deviceId);\n    }\n    try {\n"
    overlay.literal(file, "Send the confirmed session disconnect from Rust", anchor,
                    anchor + """      if (MdNativeDeviceServices.enabled) {
        return await MdNativeDeviceServices.request(
          _native,
          MdNativeDeviceServices.scope,
          {'id': deviceId, 'sessionId': sessionId},
          timeout: const Duration(seconds: 18),
        ) == true;
      }
""")


def patch_native_power_wake(overlay):
    directory = "flutter/lib/mydesk"
    sources = ROOT / "custom/native_core"
    power = f"{directory}/power/power_model.dart"
    wake = f"{directory}/wake/wake_model.dart"
    for file, anchor in (
        (power, "import '../wake/wake_model.dart' show mdWakeApiAllowed;\n"),
        (wake, "import '../devices.dart';\n"),
    ):
        overlay.literal(file, "Import native power and wake services", anchor,
                        anchor + "import '../sync/native_device_services.dart';\n")

    anchor = "Future<MdPowerResult> mdRequestPower(\n"
    begin, end = "// MYDESK_NATIVE_POWER_BEGIN", "// MYDESK_NATIVE_POWER_END"
    overlay.block(power, "Read back confirmed power outcomes from Rust", anchor,
                  f"{begin}\n{(sources / 'power_native.dart').read_text()}{end}\n", begin, end)
    anchor = "Future<MdPowerResult> mdRequestPower(\n  String deviceId,\n  MdPowerAction action,\n) async {\n"
    overlay.literal(power, "Route opted-in power requests to Rust", anchor,
                    anchor + """  if (MdNativeDeviceServices.enabled) {
    return _requestNativePower(deviceId, action);
  }
""")
    sheets = f"{directory}/widgets/device_sheets.dart"
    anchor = "import '../devices/device_info_sync.dart';\n"
    overlay.literal(sheets, "Import the scope for power confirmation", anchor,
                    anchor + "import '../sync/native_device_services.dart';\n")
    anchor = "  final restart = action == MdPowerAction.restart;\n"
    overlay.literal(sheets, "Capture the account before power confirmation", anchor,
                    """  final origin = MdNativeDeviceServices.enabled
      ? MdNativeDeviceServices.scope
      : null;
""" + anchor)
    anchor = "  if (!ok) return;\n  _powerPending.add(p.id);"
    overlay.literal(sheets, "Discard a power confirmation for an obsolete account", anchor,
                    """  if (!ok || (origin != null && origin != MdNativeDeviceServices.scope)) {
    return;
  }
  _powerPending.add(p.id);""")
    anchor = "  _WakeSession(this.user, this.token, this.server, this.deviceId);"
    overlay.literal(wake, "Record the API and account for native wake work", anchor,
                    """  _WakeSession(this.user, this.token, this.server, this.deviceId,
      {this.nativeScope});

  final String? nativeScope;""")
    anchor = "      user == gFFI.userModel.userName.value && token == _token();"
    overlay.literal(wake, "Recheck the effective API while processing wake requests", anchor,
                    """      user == gFFI.userModel.userName.value && token == _token() &&
      (nativeScope == null || nativeScope == MdNativeDeviceServices.scope);""")
    anchor = "    final server = _server(apiServer ?? await bind.mainGetApiServer());\n"
    overlay.literal(wake, "Check the native wake scope before resolving the API", anchor,
                    """    final scope = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.scope
        : null;
    final server = _server(apiServer ?? await bind.mainGetApiServer());
    if (scope != null && apiServer != null &&
        server != _server(await bind.mainGetApiServer())) {
      return null;
    }
""")
    anchor = "    final session = _WakeSession(user, token, server, deviceId);"
    overlay.literal(wake, "Pin the wake session to its original account", anchor,
                    "    final session = _WakeSession(user, token, server, deviceId, nativeScope: scope);")
    anchor = "    final cleanup = _WakeSession(old.user, old.token, old.server, old.deviceId)"
    overlay.literal(wake, "Use the existing account for wake logout cleanup", anchor,
                    "    final cleanup = _WakeSession(old.user, old.token, old.server, old.deviceId,\n"
                    "        nativeScope: old.nativeScope)")
    anchor = "  void close() {\n    _client?.close(force: true);\n"
    overlay.literal(wake, "Cancel native wake requests when the existing session closes", anchor,
                    "  void close() {\n    MdNativeDeviceServices.cancelWake(_nativeRequests);\n"
                    "    _client?.close(force: true);\n")
    anchor = "  Future<Map<String, dynamic>> request(\n"
    begin, end = "  // MYDESK_NATIVE_WAKE_BEGIN", "  // MYDESK_NATIVE_WAKE_END"
    overlay.block(wake, "Preserve wake scheduling and limit handling while Rust owns HTTP", anchor,
                  f"{begin}\n{(sources / 'wake_native.dart').read_text()}{end}\n", begin, end)
    anchor = "    final uri = Uri.parse('$server$path').replace(queryParameters: query);\n"
    overlay.literal(wake, "Select Rust for all MyDesk wake endpoints", anchor,
                    """    final scope = nativeScope;
    if (scope != null) return _requestNative(scope, path, query, body, unregister, timeout);
""" + anchor)
    anchor = "    final attempt = _WakeAttempt();\n"
    overlay.literal(wake, "Capture the account before trying local wake", anchor,
                    """    final origin = MdNativeDeviceServices.enabled
        ? MdNativeDeviceServices.scope
        : null;
    bool scopeCurrent() => origin == null || origin == MdNativeDeviceServices.scope;
""" + anchor)
    anchor = "        session = await _WakeSession.load();\n        if (session?.authenticated != true) session = null;"
    overlay.literal(wake, "Keep local wake from submitting a job to a different account", anchor,
                    """        if (scopeCurrent()) {
          session = await _WakeSession.load();
          if (session?.authenticated != true) session = null;
        }
        if (!scopeCurrent()) {
          if (!local) {
            publish(MdWakeState.failed, MdWakeFailure.notLoggedIn);
            return;
          }
          session = null;
        }""")


def patch_native_device_commands(overlay):
    ffi = "src/flutter_ffi.rs"
    desktop = 'any(target_os = "macos", target_os = "windows")'
    anchor = (f'    #[cfg({desktop})]\n'
              '    if let Some(id) = _key.strip_prefix("md-native-auth:")')
    begin, end = "    // MYDESK_DEVICE_SUBMIT_BEGIN", "    // MYDESK_DEVICE_SUBMIT_END"
    overlay.block(ffi, "Route native device service commands on the existing bridge",
                  anchor, f"""{begin}
    #[cfg({desktop})]
    if crate::native_core::device_commands::submit(&_key, &_value) {{
        return;
    }}
{end}
""", begin, end)
    anchor = f'    #[cfg({desktop})]\n    if let Some(command) = key.strip_prefix("md-native-auth-")'
    begin, end = "    // MYDESK_DEVICE_CONTROL_BEGIN", "    // MYDESK_DEVICE_CONTROL_END"
    overlay.block(ffi, "Route native device scope, watch and cancellation controls",
                  anchor, f"""{begin}
    #[cfg({desktop})]
    if let Some(value) = crate::native_core::device_commands::control(&key) {{
        return SyncReturn(value);
    }}
{end}
""", begin, end)
    anchor = ('    #[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]\n'
              '    match key.as_str() {\n        "md-wake:background"')
    begin, end = "    // MYDESK_DEVICE_SESSION_IMAGE_BEGIN", "    // MYDESK_DEVICE_SESSION_IMAGE_END"
    overlay.block(ffi, "Read uncached wallpaper on the existing session bridge",
                  anchor, f"""{begin}
    #[cfg({desktop})]
    if let Some(input) = key.strip_prefix("md-native-wallpaper:") {{
        return crate::native_core::wallpaper::session_image(input);
    }}
{end}
""", begin, end)


def patch_wallpaper(overlay):
    desktop_flutter = ('all(feature = "flutter", '
                       'any(target_os = "windows", target_os = "macos", target_os = "linux"))')
    wallpaper_module_v1 = (
        'pub mod flutter_ffi;\n\n'
        f'#[cfg({desktop_flutter})]\nmod md_wallpaper {{\n'
        '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/wallpaper.rs"));\n}'
    )
    overlay.literal(
        "src/lib.rs", "desktop wallpaper module", "pub mod flutter_ffi;",
        wallpaper_module_v1 + '\n\n'
        f'#[cfg({desktop_flutter})]\nmod md_device_specs {{\n'
        '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/device_specs.rs"));\n}',
        previous=wallpaper_module_v1,
    )
    ffi_wallpaper_v1 = (
        '    } else if key == "md-wallpaper:local" {\n'
        '        #[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]\n'
        '        return crate::md_wallpaper::local_thumbnail();\n'
        '        #[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]\n'
        '        return String::new();\n'
        '    } else if key == "is-support-printer-driver" {'
    )
    ffi_wallpaper_v2 = (
        ffi_wallpaper_v1[:-len('    } else if key == "is-support-printer-driver" {')]
        + '    } else if key == "md-device-specs" {\n'
        '        #[cfg(any(target_os = "windows", target_os = "macos", target_os = "linux"))]\n'
        '        return crate::md_device_specs::json();\n'
        '        #[cfg(not(any(target_os = "windows", target_os = "macos", target_os = "linux")))]\n'
        '        return String::new();\n'
        '    } else if key == "is-support-printer-driver" {'
    )
    revision = ffi_wallpaper_v1.split('    } else if key == "is-support-printer-driver"')[0].replace(
        'md-wallpaper:local', 'md-wallpaper:revision'
    ).replace('::local_thumbnail()', '::revision()')
    specs = '    } else if key == "md-device-specs" {'
    overlay.literal(
        "src/flutter_ffi.rs", "desktop wallpaper thumbnail bridge",
        '    } else if key == "is-support-printer-driver" {',
        ffi_wallpaper_v2.replace(specs, revision + specs),
        previous=(ffi_wallpaper_v1, ffi_wallpaper_v2),
    )
    model = "flutter/lib/models/user_model.dart"
    overlay.literal(
        model, "restore a signed-in wallpaper session at startup",
        "    _updateLocalUserInfo();\n    final url = await bind.mainGetApiServer();",
        "    _updateLocalUserInfo();\n    final url = await bind.mainGetApiServer();\n"
        "    unawaited(MdWallpapers.instance.start(token, userName.value, apiServer: url));",
    )
    overlay.literal(
        model, "clear the wallpaper session on account reset",
        "  Future<void> reset({bool resetOther = false}) async {",
        "  Future<void> reset({bool resetOther = false}) async {\n"
        "    MdWallpapers.instance.stop();",
    )


def patch_verification_method(overlay):
    desktop = 'any(target_os = "macos", target_os = "windows")'
    server = "flutter/lib/models/server_model.dart"
    overlay.literal(
        server, "read the verification method after the asynchronous password inputs",
        """    final verificationMethod =
        await bind.mainGetOption(key: kOptionVerificationMethod);
    final temporaryPasswordLength =""",
        """    final temporaryPasswordLength =""",
    )
    overlay.literal(
        server, "publish the current verification method with the password display",
        """    var stopped = await mainGetBoolOption(kOptionStopService);
    final oldPwdText = _serverPasswd.text;""",
        """    var stopped = await mainGetBoolOption(kOptionStopService);
    final verificationMethod =
        bind.mainGetOptionSync(key: kOptionVerificationMethod);
    if (_verificationMethod != verificationMethod) {
      _verificationMethod = verificationMethod;
      update = true;
    }
    final oldPwdText = _serverPasswd.text;""",
    )
    overlay.literal(
        server, "remove the later verification method assignment",
        """    if (_verificationMethod != verificationMethod) {
      _verificationMethod = verificationMethod;
      update = true;
    }
    if (_temporaryPasswordLength != temporaryPasswordLength) {""",
        """    if (_temporaryPasswordLength != temporaryPasswordLength) {""",
    )
    anchor = "    if key == \"2fa\"\n"
    overlay.literal(
        "src/flutter_ffi.rs", "write the verification method through the host",
        "pub fn main_set_option(key: String, value: String) -> hbb_common::anyhow::Result<()> {\n" + anchor,
        "pub fn main_set_option(key: String, value: String) -> hbb_common::anyhow::Result<()> {\n"
        f"    #[cfg({desktop})]\n"
        "    if key == keys::OPTION_VERIFICATION_METHOD {\n"
        "        return crate::ui_interface::set_verification_method(value);\n"
        "    }\n" + anchor,
    )
    anchor = "#[inline]\npub fn set_option(key: String, value: String) {"
    overlay.literal(
        "src/ui_interface.rs", "update the GUI cache only after host confirmation", anchor,
        f'#[cfg(all(feature = "flutter", {desktop}))]\n'
        """pub fn set_verification_method(value: String) -> hbb_common::ResultType<()> {
    let key = keys::OPTION_VERIFICATION_METHOD;
    ipc::set_data(&ipc::Data::Config((key.to_owned(), Some(value.clone()))))?;
    OPTIONS
        .lock()
        .unwrap()
        .insert(key.to_owned(), value);
    Ok(())
}

""" + anchor,
    )
    anchor = """            Some(value) => {
                let mut updated = true;
                if name == "id" {"""
    overlay.literal(
        "src/ipc.rs", "acknowledge the single verification option in the host configuration", anchor,
        """            Some(value) => {
"""
        f"                #[cfg({desktop})]\n"
        """                if name == keys::OPTION_VERIFICATION_METHOD {
                    let reply = if !matches!(
                        value.as_str(),
                        "use-temporary-password" | "use-permanent-password" | "use-both-passwords"
                    ) {
                        Data::SecurityConfigError("Invalid verification method".into())
                    } else if value == "use-permanent-password" && !Config::has_permanent_password() {
                        Data::SecurityConfigError("Set a permanent password first".into())
                    } else {
                        Config::set_option(name.clone(), value.clone());
                        if Config::get_option(&name) == value {
                            Data::Config((name, Some(value)))
                        } else {
                            Data::SecurityConfigError("The verification method is fixed".into())
                        }
                    };
                    allow_err!(stream.send(&reply).await);
                    return;
                }
                let mut updated = true;
                if name == "id" {""",
    )
    anchor = """async fn set_data_async(data: &Data) -> ResultType<()> {
    const TIMEOUT_MS: u64 = 1_000;
    let mut c = connect(TIMEOUT_MS, "").await?;
"""
    overlay.literal(
        "src/ipc.rs", "wait for host confirmation of the verification method", anchor,
        anchor + f"    #[cfg({desktop})]\n"
        """    if let Data::Config((key, Some(value))) = data {
        if key == keys::OPTION_VERIFICATION_METHOD {
            c.send(data).await?;
            return match c.next_timeout(TIMEOUT_MS).await? {
                Some(Data::Config((name, Some(saved)))) if &name == key && &saved == value => Ok(()),
                Some(Data::SecurityConfigError(error)) => bail!(error),
                _ => bail!("The host did not confirm the verification method"),
            };
        }
    }
""",
    )
    overlay.literal(
        "src/server/connection.rs", "honor permanent-only mode for temporary-password reconnects",
        "                    || !tfa && self.validate_password_plain(&session.random_password))",
        """                    || !tfa
                        && password::temporary_enabled()
                        && self.validate_password_plain(&session.random_password))""",
    )


def patch_relay_sync(overlay):
    overlay.literal(
        "src/core_main.rs", "lock relay settings before native GUI config sync",
        "    if args.is_empty() || crate::common::is_empty_uni_link(&args[0]) {",
        '''    if args.is_empty() || crate::common::is_empty_uni_link(&args[0]) {
        #[cfg(all(
            feature = "flutter",
            any(target_os = "windows", target_os = "macos", target_os = "linux")
        ))]
        if !config::is_incoming_only() {
            // Never blocks or fails startup; see relay_sync::hold_ui_lock.
            crate::md_wake::relay_sync::hold_ui_lock();
        }''',
    )
    overlay.literal(
        CONFIG, "refresh the local settings cache and persist the relay owner",
        "    // Usually get_option should be used.\n    pub fn get_option_from_file(k: &str) -> String {",
        '''    /// Refresh the process cache and optionally update one option from the on-disk snapshot.
    pub fn refresh_from_file(option: Option<(&str, &str)>) -> crate::ResultType<()> {
        let mut cached = LOCAL_CONFIG.write().unwrap();
        let path = Config::file_("_local");
        let mut fresh: Self = try_load_path(path.clone())?;
        if let Some((key, value)) = option {
            let changed = if value.is_empty()
                || !is_option_can_save(&OVERWRITE_LOCAL_SETTINGS, key, &DEFAULT_LOCAL_SETTINGS, value)
            {
                fresh.options.remove(key).is_some()
            } else if fresh.options.get(key).map(String::as_str) != Some(value) {
                fresh.options.insert(key.to_owned(), value.to_owned());
                true
            } else {
                false
            };
            if changed {
                store_path(path, &fresh)?;
            }
        }
        *cached = fresh;
        Ok(())
    }

    // Usually get_option should be used.
    pub fn get_option_from_file(k: &str) -> String {''',
    )


def patch_relay(overlay):
    overlay.literal(
        "src/lib.rs", "MyDesk relay module", "mod rendezvous_mediator;",
        'mod md_relay {\n'
        '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/relay.rs"));\n'
        '}\n\nmod rendezvous_mediator;',
    )
    keys = "libs/base/src/config/keys.rs"
    setting = 'pub const OPTION_KEY: &str = "key";'
    overlay.literal(
        keys, "MyDesk relay key option", setting,
        setting + '\npub const OPTION_MD_RELAY_KEY: &str = "md-relay-key";',
    )
    settings = '    OPTION_RELAY_SERVER,\n    OPTION_ICE_SERVERS,'
    overlay.literal(
        keys, "MyDesk build relay key setting", settings,
        settings.replace("    OPTION_ICE_SERVERS,", "    OPTION_MD_RELAY_KEY,\n    OPTION_ICE_SERVERS,"),
    )

    mediator = "src/rendezvous_mediator.rs"
    overlay.literal(
        mediator, "Public ID server has no implicit relay",
        '        if relay_server.is_empty() {\n            relay_server = crate::increase_port(&self.host, 1);',
        '        if relay_server.is_empty() && !crate::md_relay::public_id_server(&self.host) {\n'
        '            relay_server = crate::increase_port(&self.host, 1);',
    )
    offer = "        remember_reported_relay(&relay_server, Instant::now());"
    overlay.literal(
        mediator, "Only remember real relay offers", offer,
        "        if !relay_server.is_empty() {\n    " + offer + "\n        }", count=2,
    )
    dial = "        socket.send(&msg_out).await?;\n        crate::create_relay_connection("
    overlay.literal(
        mediator, "Send the early response for direct alternatives without dialing an empty relay",
        dial,
        "        socket.send(&msg_out).await?;\n"
        "        if defer_handoff || relay_server.is_empty() {\n            return Ok(());\n        }\n"
        "        crate::create_relay_connection(",
    )
    validation = "        crate::common::check_relay_uuid(&rr.uuid)?;\n"
    overlay.literal(
        mediator, "Reject an empty incoming relay destination", validation,
        validation + '        if rr.relay_server.trim().is_empty() {\n'
        '            bail!("missing relay server");\n        }\n',
    )

    overlay.literal(
        "src/server.rs", "Use the separate key for incoming sessions on the configured relay",
        "    let licence_key = crate::get_key(true).await;\n    msg_out.set_request_relay(RequestRelay {",
        "    let licence_key = match relay_key {\n"
        "        Some(key) => key,\n        None => crate::get_key(true).await,\n    };\n"
        "    msg_out.set_request_relay(RequestRelay {",
    )
    # Match the key before moving the normalized address into the connector.
    overlay.literal(
        "src/server.rs", "Look up the relay key by its normalized address",
        "    let use_ws_proxy = Config::is_proxy() && is_ws_endpoint(&check_ws(&relay_server));",
        "    let relay_key = crate::md_relay::relay_key(&relay_server);\n"
        "    let use_ws_proxy = Config::is_proxy() && is_ws_endpoint(&check_ws(&relay_server));",
    )
    client = "src/client.rs"
    overlay.literal(
        client, "Classify an omitted relay after direct attempts fail",
        '            } else {\n                bail!("Failed to make direct connection to remote desktop");',
        '            } else {\n                return Err(crate::md_relay::missing_relay());',
    )
    overlay.literal(
        client, "Keep relay failure codes through the punch fallback",
        '                    bail!("Failed to connect via relay server: {}", e);',
        '                    if e.is::<crate::md_relay::RelayFailure>() {\n'
        '                        return Err(e);\n                    }\n'
        '                    bail!("Failed to connect via relay server: {}", e);',
    )
    overlay.literal(
        client, "Keep relay failure codes through WebRTC fallback",
        '                                .map_err(|relay_e| {\n                                    anyhow!(',
        '                                .map_err(|relay_e| {\n'
        '                                    if relay_e.is::<crate::md_relay::RelayFailure>() {\n'
        '                                        return relay_e;\n                                    }\n'
        '                                    anyhow!(',
    )
    overlay.literal(
        client, "Keep a WebRTC handshake error when the peer offered no relay",
        '                            Err(e) if typ == "WebRTC" => {',
        '                            Err(e) if typ == "WebRTC" && (!relay_server_rr.is_empty() || deferred) => {',
    )
    marker = '                        interface.update_direct(Some(direct));\n                        bail!(\n'
    overlay.literal(
        client, "Keep relay failure codes through WebRTC reconnect",
        marker,
        '                        interface.update_direct(Some(direct));\n'
        '                        if relay_e.is::<crate::md_relay::RelayFailure>() {\n'
        '                            return Err(relay_e);\n                        }\n'
        '                        bail!(\n',
    )

    start = '        crate::common::check_relay_uuid(&uuid)?;\n'
    overlay.literal(
        client, "Classify an empty early relay response", start,
        '        if relay_server.trim().is_empty() {\n'
        '            return Err(crate::md_relay::missing_relay());\n        }\n' + start,
    )
    overlay.literal(
        client, "Report rejected relay responses before attempting transport",
        '                    Some(rendezvous_message::Union::RelayResponse(rr)) => {\n                        log::info!(',
        '                    Some(rendezvous_message::Union::RelayResponse(rr)) => {\n'
        '                        if !rr.refuse_reason.is_empty() {\n'
        '                            bail!(rr.refuse_reason);\n                        }\n'
        '                        log::info!(',
    )
    overlay.literal(
        client, "Use separate key and classify relay endpoint dial errors",
        '''        let relay_server = check_port(relay_server, RELAY_PORT);
        let use_ws_proxy = Config::is_proxy() && is_ws_endpoint(&check_ws(&relay_server));
        let mut conn = connect_tcp(
            ipv4_to_ipv6(relay_server, ipv4 || use_ws_proxy),
            CONNECT_TIMEOUT,
        )
        .await
        .with_context(|| "Failed to connect to relay server")?;
        let mut msg_out = RendezvousMessage::new();
        msg_out.set_request_relay(RequestRelay {
            licence_key: key.to_owned(),''',
        '''        let relay_server = check_port(relay_server, RELAY_PORT);
        let licence_key = crate::md_relay::relay_key(&relay_server).unwrap_or_else(|| key.to_owned());
        let use_ws_proxy = Config::is_proxy() && is_ws_endpoint(&check_ws(&relay_server));
        let mut conn = connect_tcp(
            ipv4_to_ipv6(relay_server.clone(), ipv4 || use_ws_proxy),
            CONNECT_TIMEOUT,
        )
        .await
        .map_err(|err| crate::md_relay::relay_dial_failed(&relay_server, err))?;
        let mut msg_out = RendezvousMessage::new();
        msg_out.set_request_relay(RequestRelay {
            licence_key,''',
    )
    race = "                        let mut connect_futures = Vec::new();\n                        if let Some(s) = ipv6.0 {"
    overlay.literal(
        client, "Keep the relay error until all early connection attempts complete",
        race,
        "                        let relay_failure = Mutex::new(None);\n" + race,
    )
    overlay.literal(
        client, "Keep the relay attempt separate from direct transports",
        '''                        connect_futures.push(
                            async move {
                                let conn = fut.await?;
                                Ok((
                                    conn,
                                    None,
                                    if use_ws() { "WebSocket" } else { "Relay" },
                                    false,
                                ))
                            }
                            .boxed(),
                        );''',
        '''                        let failure_slot = &relay_failure;
                        let relay_fut = async move {
                            let conn = fut.await.map_err(|err| {
                                if let Some(failure) = err.downcast_ref::<crate::md_relay::RelayFailure>() {
                                    *failure_slot.lock().unwrap() = Some(*failure);
                                }
                                err
                            })?;
                            Ok((
                                conn,
                                None,
                                if use_ws() { "WebSocket" } else { "Relay" },
                                false,
                            ))
                        }
                        .boxed();''',
        previous='''                        let failure_slot = &relay_failure;
                        connect_futures.push(
                            async move {
                                let conn = fut.await.map_err(|err| {
                                    if let Some(failure) = err.downcast_ref::<crate::md_relay::RelayFailure>() {
                                        *failure_slot.lock().unwrap() = Some(*failure);
                                    }
                                    err
                                })?;
                                Ok((
                                    conn,
                                    None,
                                    if use_ws() { "WebSocket" } else { "Relay" },
                                    false,
                                ))
                            }
                            .boxed(),
                        );''',
    )
    overlay.literal(
        client, "Return early relay classification after the full race fails",
        '                        let (mut conn, kcp, mut typ, mut direct) = race_result?;',
        '''                        let race_result = race_result.map_err(|err| {
                            match *relay_failure.lock().unwrap() {
                                Some(failure) if !err.is::<crate::md_relay::RelayFailure>() => failure.into(),
                                _ => err,
                            }
                        });
                        let (mut conn, kcp, mut typ, mut direct) = match (race_result, deferred_handoff) {
                            (Err(_), Some(uuid)) => {
                                let offer = crate::md_relay_handoff::offer()
                                    .context(crate::md_relay::RelayFailure::Unreachable)?;
                                let conn = match crate::md_relay_handoff::request(
                                    &rendezvous_server, &peer, uuid, relay_server_rr.clone(), offer, conn_type,
                                    relay_attempt, &mut same_account_grant,
                                ).await {
                                    Ok(conn) => conn,
                                    Err(err) if crate::md_relay_handoff::can_fallback(&err, &relay_server_rr) => {
                                        Self::request_relay(
                                            &peer,
                                            relay_server_rr.clone(),
                                            &rendezvous_server,
                                            !signed_id_pk.is_empty()
                                                || crate::md_lan::RendezvousIdentity::https_key(identity).await.is_some(),
                                            &key,
                                            &token,
                                            conn_type,
                                            None,
                                            relay_attempt,
                                            &mut same_account_grant,
                                            &interface.get_switch_code(),
                                        )
                                        .await?
                                    }
                                    Err(err) => return Err(err),
                                };
                                (conn, None, "Relay", false)
                            }
                            (result, _) => result?,
                        };''',
    )
    overlay.literal(
        client, "Keep relay codes at the end of the WebRTC transport race",
        '                                return Err(e);\n                            }\n                            None if others_fut',
        '                                return Err(crate::md_relay::prefer_failure(oe, e));\n'
        '                            }\n                            None if others_fut',
    )
    overlay.literal(
        client, "Keep relay codes at the end of the fallback transport race",
        '                                return Err(e);\n                            }\n                        },\n'
        '                        None if webrtc_fut',
        '                                return Err(crate::md_relay::prefer_failure(we, e));\n'
        '                            }\n                        },\n                        None if webrtc_fut',
    )
    event = '        // relay-hint\n        if cfg!(feature = "flutter") && relay_hint {'
    overlay.literal(
        client, "Send stable relay failure types on the Flutter session stream",
        event,
        '        if let Some(failure) = crate::md_relay::RelayFailure::from_code(&text) {\n'
        '            let msgtype = if cfg!(feature = "flutter") { failure.code() } else { "error" };\n'
        '            self.msgbox(msgtype, title, failure.text(), "");\n'
        '            return;\n'
        '        }\n\n' + event,
    )

    model = "flutter/lib/models/model.dart"
    peer_import = "import 'package:flutter_hbb/models/peer_model.dart';\n"
    overlay.literal(
        model, "Import the MyDesk session-ended report",
        peer_import, peer_import + "import 'package:flutter_hbb/mydesk/remote_sessions/remote_sessions.dart' show mdReportSessionEnded; // MYDESK_UI\n",
    )
    overlay.literal(
        model, "Report a closed controller session so 被控中 clears at once",
        "    chatModel.close();\n    // Close all terminal models\n",
        "    mdReportSessionEnded(id, switch (connType) { // MYDESK_UI\n"
        "      ConnType.defaultConn => 'remote',\n"
        "      ConnType.fileTransfer => 'file',\n"
        "      ConnType.viewCamera => 'view',\n"
        "      ConnType.terminal => 'terminal',\n"
        "      ConnType.portForward || ConnType.rdp => 'port-forward',\n"
        "    });\n"
        "    chatModel.close();\n    // Close all terminal models\n",
    )
    import_line = "import 'package:flutter_hbb/consts.dart';\n"
    overlay.literal(
        model, "Recognize MyDesk relay events in the session handler",
        import_line, import_line + "import 'package:flutter_hbb/mydesk/relay/relay_model.dart';\n"
        "import 'package:flutter_hbb/mydesk/widgets/relay_guide.dart';\n",
    )
    call = '      showMsgBox(sessionId, type, title, text, link, hasRetry, dialogManager);\n    }\n  }\n\n  void resetRestart'
    overlay.literal(
        model, "Keep normal error dialog behavior for an unhandled MyDesk relay event",
        call,
        '      if (isDesktop && isRelayFailure(type, text)) { // MYDESK_UI\n'
        '        showMdSessionRelayFailure(dialogManager,\n'
        '            unreachable: type == relayUnreachable || text == relayUnreachable);\n'
        '        return;\n'
        '      }\n'
        '      if (isDesktop && isAccountGateFailure(type, text)) { // MYDESK_UI\n'
        '        showMdSessionAccountGate(sessionId, dialogManager,\n'
        '            unavailable: type == accountServiceUnavailable ||\n'
        '                text == accountServiceUnavailable);\n'
        '        return;\n'
        '      }\n'
        '      final dialogType = isRelayFailure(type, text) || isAccountGateFailure(type, text) ? "error" : type;\n'
        '      showMsgBox(sessionId, dialogType, title, text, link, hasRetry, dialogManager);\n'
        '    }\n  }\n\n  void resetRestart',
    )


def patch_account_gate(overlay):
    windows = "src/platform/windows.rs"
    anchor = "pub fn get_current_process_session_id() -> Option<u32> {"
    overlay.literal(
        windows, "Read the account in the interactive Windows server session", anchor,
        'include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/windows_account_gate.rs"));\n\n' + anchor,
    )
    proto = "libs/hbb_common/protos/rendezvous.proto"
    for message in ("RegisterPeer", "RegisterPk", "PunchHoleRequest", "RequestRelay"):
        anchor = f"message {message} {{" + (" " if message == "PunchHoleRequest" else "") + "\n"
        fields = "  bytes account_proof = 100;\n"
        if message in ("RegisterPeer", "RegisterPk"):
            fields += ("  bytes same_account_registration = 103;\n"
                       "  bool same_account_https_supported = 104;\n")
        if message == "PunchHoleRequest":
            fields += "  bool relay_handoff = 101;\n  string relay_handoff_uuid = 102;\n"
        if message == "RequestRelay":
            fields += ("  RelayOffer relay_offer = 101;\n  bytes relay_grant = 102;\n"
                       "  bytes same_account_attestation = 103;\n")
        overlay.literal(proto, f"{message} account proof", anchor, anchor + fields)
    anchor = "message RendezvousMessage {"
    overlay.literal(
        proto, "MyDesk account gate reply", anchor,
        "message AccountGateResponse {\n"
        "  bytes challenge = 1;\n"
        "  string error = 2;\n"
        "  bool register_pk = 3;\n"
        "  bytes relay_handoff_challenge = 4;\n"
        "}\n\n" + anchor,
    )
    anchor = "    RegisterPeer register_peer = 6;"
    overlay.literal(proto, "MyDesk account gate reply union", anchor,
                    "    AccountGateResponse account_gate_response = 100;\n" + anchor)
    anchor = 'mod md_relay {'
    overlay.literal(
        "src/lib.rs", "MyDesk account gate module", anchor,
        'mod md_account_gate {\n'
        '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/account_gate.rs"));\n'
        '}\n\n' + anchor,
    )
    client = "src/client.rs"
    anchor = '        let switch_code = interface.get_switch_code();\n        let legacy_secure'
    overlay.literal(
        client, "Do not use the legacy clear-text token field at the account-gated hbbs",
        anchor,
        '        let key = crate::md_account_gate::rendezvous_key(&rendezvous_server, key);\n'
        '        let token = if crate::md_account_gate::configured(&rendezvous_server) {\n'
        '            String::new()\n'
        '        } else {\n'
        '            token\n'
        '        };\n' + anchor,
    )
    anchor = '        let webrtc_session_key = webrtc_offerer\n'
    overlay.literal(
        client, "Indicate account proof support on punch requests", anchor,
        '        crate::md_account_gate::prepare(&mut msg_out, &rendezvous_server, &[])?;\n'
        '        let mut account_challenge = None;\n'
        + anchor,
    )
    anchor = '            socket.send(&msg_out).await?;\n            // below timeout'
    overlay.literal(
        client, "Retry a punch with the server challenge for this socket", anchor,
        '            if let Some(challenge) = account_challenge.as_deref() {\n'
        '                let mut request = msg_out.clone();\n'
        '                crate::md_account_gate::prepare(&mut request, &rendezvous_server, challenge)?;\n'
        '                socket.send(&request).await?;\n'
        '            } else {\n'
        '                socket.send(&msg_out).await?;\n'
        '            }\n'
        '            // below timeout',
    )
    anchor = '                    Some(rendezvous_message::Union::PunchHoleResponse(ph)) => {'
    overlay.literal(
        client, "Complete account authentication on the existing punch socket", anchor,
        '                    Some(rendezvous_message::Union::AccountGateResponse(reply)) => {\n'
        '                        if crate::md_account_gate::respond(\n'
        '                            &mut socket, &msg_out, &reply, &rendezvous_server,\n'
        '                        ).await? {\n'
        '                            account_challenge = Some(reply.challenge);\n'
        '                        }\n'
        '                    }\n' + anchor,
    )
    anchor = '        let mut succeed = false;\n        let mut uuid = "".to_owned();'
    overlay.literal(
        client, "Keep the relay account token out of the legacy field", anchor,
        '        let token = if crate::md_account_gate::configured(rendezvous_server) {\n'
        '            ""\n'
        '        } else {\n'
        '            token\n'
        '        };\n'
        '        same_account_grant.clear();\n' + anchor,
    )
    anchor = '''            socket.send(&msg_out).await?;

            if let Some(msg_in) =
                crate::get_next_nonkeyexchange_msg(&mut socket, Some(CONNECT_TIMEOUT)).await
            {
                if let Some(rendezvous_message::Union::RelayResponse(rs)) = msg_in.union {'''
    overlay.literal(
        client, "Complete account authentication on the hbbs relay request only", anchor,
        '''            crate::md_account_gate::prepare(&mut msg_out, rendezvous_server, &[])?;
            socket.send(&msg_out).await?;

            let mut reply =
                crate::get_next_nonkeyexchange_msg(&mut socket, Some(CONNECT_TIMEOUT)).await;
            if let Some(gate) = reply.as_ref().filter(|msg| msg.has_account_gate_response()) {
                if crate::md_account_gate::respond(
                    &mut socket, &msg_out, gate.account_gate_response(), rendezvous_server,
                ).await? {
                    reply = crate::get_next_nonkeyexchange_msg(&mut socket, Some(CONNECT_TIMEOUT)).await;
                }
            }
            if let Some(msg_in) = reply {
                if msg_in.has_account_gate_response() {
                    crate::md_account_gate::check_response(
                        msg_in.account_gate_response(), rendezvous_server,
                    )?;
                }
                if let Some(rendezvous_message::Union::RelayResponse(rs)) = msg_in.union {''',
    )
    mediator = "src/rendezvous_mediator.rs"
    anchor = "        let (mut socket, mut addr) = new_udp_for(&host, CONNECT_TIMEOUT).await?;"
    overlay.literal(mediator, "Scope UDP source validation to the built-in hbbs",
                    anchor, anchor + "\n        let check_source = crate::md_account_gate::configured(&host);")
    anchor = "                        Some(Ok((bytes, _))) => {\n"
    overlay.literal(mediator, "Filter built-in hbbs UDP replies by the current resolved endpoint",
                    anchor, """                        Some(Ok((bytes, source))) => {
                            if check_source && !crate::md_account_gate::is_udp_server_reply(&addr, &source) {
                                continue;
                            }
""")
    anchor = '        let key = crate::get_key(true).await;\n        crate::secure_tcp(&mut conn, &key).await?;'
    overlay.literal(mediator, "Use the built-in ID key for registration to the built-in hbbs", anchor,
                    '        let key = crate::md_account_gate::rendezvous_key(&host, crate::get_key(true).await);\n'
                    '        crate::secure_tcp(&mut conn, &key).await?;')
    anchor = '    keep_alive: i32,\n}'
    overlay.literal(mediator, "Track whether hbbs has denied the current registration",
                    anchor, '    account_gate_error: String,\n' + anchor)
    anchor = '            keep_alive: crate::DEFAULT_KEEP_ALIVE,'
    overlay.literal(mediator, "Initialize account gate registration state",
                    anchor, '            account_gate_error: String::new(),\n' + anchor, count=2)
    anchor = '            keep_alive: 0,\n'
    overlay.literal(mediator, "Initialize account gate registration state in existing tests",
                    anchor, '            account_gate_error: String::new(),\n' + anchor, count=2)
    anchor = '            Some(rendezvous_message::Union::RegisterPeerResponse(rpr)) => {'
    overlay.literal(
        mediator, "Handle hbbs account challenges and registration failures", anchor,
        '''            Some(rendezvous_message::Union::AccountGateResponse(reply))
                if crate::md_account_gate::configured(&self.host) =>
            {
                if let Err(err) = crate::md_account_gate::check_response(&reply, &self.host) {
                    update_latency();
                    Config::update_latency(&self.host, -1);
                    let code = err.to_string();
                    if self.account_gate_error != code
                        && crate::md_account_gate::notify_registration_rejected(&self.host, &code)
                    {
                        self.account_gate_error = code;
                    }
                } else if !reply.challenge.is_empty() {
                    let result = if reply.register_pk {
                        self.register_pk_with_challenge(sink, &reply.challenge).await
                    } else {
                        self.register_peer_with_challenge(sink, &reply.challenge).await
                    };
                    if let Err(err) = result {
                        log::trace!("Account registration challenge failed: {err}");
                    }
                }
            }
''' + anchor + '\n                self.account_gate_error.clear();\n'
        '                if crate::md_account_gate::configured(&self.host) { crate::md_account_gate::publish_state(&self.host, ""); }',
    )
    anchor = '                    Ok(register_pk_response::Result::OK) => {'
    overlay.literal(mediator, "Clear the account registration failure once registered",
                    anchor, anchor + '\n                        self.account_gate_error.clear();\n'
                    '                        if crate::md_account_gate::configured(&self.host) { crate::md_account_gate::publish_state(&self.host, ""); }')
    for method in ("register_pk", "register_peer"):
        anchor = f"    async fn {method}(&mut self, socket: Sink<'_>) -> ResultType<()> {{"
        overlay.literal(
            mediator, f"Send {method} with an optional encrypted account proof", anchor,
            anchor + f"\n        self.{method}_with_challenge(socket, &[]).await\n"
            "    }\n\n"
            f"    async fn {method}_with_challenge(\n"
            "        &mut self, socket: Sink<'_>, challenge: &[u8],\n"
            "    ) -> ResultType<()> {",
        )
    anchor = '        socket.send(&msg_out).await?;\n        SENT_REGISTER_PK.store'
    overlay.literal(
        mediator, "Attach the account proof to public-key registration", anchor,
        '        crate::md_account_gate::prepare(&mut msg_out, &self.host, challenge)?;\n' + anchor,
    )
    anchor = '        });\n        socket.send(&msg_out).await?;\n        Ok(())\n    }\n\n    fn get_relay_server'
    overlay.literal(
        mediator, "Attach the account proof to UDP registration", anchor,
        '        });\n'
        '        crate::md_account_gate::prepare(&mut msg_out, &self.host, challenge)?;\n'
        + anchor.split('\n', 1)[1],
    )
    anchor = '            return self.register_pk(socket).await;'
    overlay.literal(mediator, "Keep the hbbs challenge when public-key registration is needed",
                    anchor, '            return self.register_pk_with_challenge(socket, challenge).await;')
    for variant, binding in (("PunchHole", "ph"), ("RequestRelay", "rr"), ("FetchLocalAddr", "fla")):
        anchor = f"            Some(rendezvous_message::Union::{variant}({binding})) => {{\n"
        overlay.literal(
            mediator, f"Ignore {variant} from gated hbbs after logout", anchor,
            anchor + "                if crate::md_account_gate::configured(&self.host)\n"
            "                    && !crate::md_account_gate::logged_in()\n"
            "                {\n"
            "                    return Ok(());\n"
            "                }\n",
        )
    anchor = "pub fn main_get_common_sync(key: String) -> SyncReturn<String> {"
    overlay.literal("src/flutter_ffi.rs", "Expose MyDesk account gate state", anchor, anchor + """
    if key == "md-account-gate" {
        return SyncReturn(crate::md_account_gate::state());
    }
    if key == "md-public-server-default" {
        let enabled = !crate::md_account_gate::built_in_server().is_empty();
        return SyncReturn(if enabled { "Y" } else { "" }.to_owned());
    }""")
    anchor = "  String mainGetCommonSync({required String key, dynamic hint}) {"
    overlay.literal("flutter/lib/web/bridge.dart", "Web has no native MyDesk account gate", anchor, anchor + """
    if (key == 'md-account-gate') return '{"required":false,"logged_in":false}';
    if (key == 'md-public-server-default') return '';""")
    anchor = '                } else if name == "rendezvous_server" {'
    overlay.literal(
        "src/ipc.rs", "Read account gate state from the background service", anchor,
        '                } else if cfg!(feature = "flutter") && name == "md-account-gate" {\n'
        '                    #[cfg(feature = "flutter")]\n'
        '                    { value = Some(crate::md_account_gate::local_state()); }\n'
        '                    #[cfg(not(feature = "flutter"))]\n'
        '                    { value = None; }\n' + anchor,
    )
    ui = "src/ui_interface.rs"
    anchor = '                                } else if name == "temporary-password" {'
    overlay.literal(
        ui, "Receive account gate state on the existing IPC connection", anchor,
        '                                } else if cfg!(feature = "flutter") && name == "md-account-gate" {\n'
        '                                    #[cfg(feature = "flutter")]\n'
        '                                    crate::md_account_gate::service_state(value);\n' + anchor,
    )
    anchor = '                        c.send(&ipc::Data::OnlineStatus(None)).await.ok();'
    overlay.literal(ui, "Poll account gate state with online status", anchor, anchor + """
                        #[cfg(feature = "flutter")]
                        allow_err!(c.send(&ipc::Data::Config(("md-account-gate".into(), None))).await);
""".rstrip())
    anchor = '''    if let Ok(mut socket) = hbb_common::socket_client::connect_tcp(
        crate::check_port(rendezvous_server, RENDEZVOUS_PORT),'''
    overlay.literal(
        ui, "Scope ID change authentication to the selected hbbs", anchor,
        '''    let rendezvous_server = crate::check_port(rendezvous_server, RENDEZVOUS_PORT);
    if let Ok(mut socket) = hbb_common::socket_client::connect_tcp(
        rendezvous_server.as_str(),''',
    )
    anchor = '''        let mut ok = false;
        if socket.send(&msg_out).await.is_ok() {
            if let Some(msg_in) =
                crate::common::get_next_nonkeyexchange_msg(&mut socket, None).await
            {
                match msg_in.union {'''
    overlay.literal(
        ui, "Complete the optional account challenge when changing an ID", anchor,
        '''        if crate::md_account_gate::prepare(&mut msg_out, &rendezvous_server, &[]).is_err() {
            return UNKNOWN_ERROR;
        }
        let mut ok = false;
        if socket.send(&msg_out).await.is_ok() {
            let mut reply = crate::common::get_next_nonkeyexchange_msg(&mut socket, None).await;
            if let Some(gate) = reply.as_ref().filter(|msg| msg.has_account_gate_response()) {
                match crate::md_account_gate::respond(
                    &mut socket, &msg_out, gate.account_gate_response(), &rendezvous_server,
                ).await {
                    Ok(true) => {
                        reply = crate::common::get_next_nonkeyexchange_msg(&mut socket, None).await;
                    }
                    Ok(false) => (),
                    Err(err) if err.to_string() == crate::md_account_gate::LOGIN_REQUIRED => {
                        return crate::md_account_gate::LOGIN_REQUIRED;
                    }
                    Err(_) => return UNKNOWN_ERROR,
                }
            }
            if let Some(msg_in) = reply {
                if crate::md_account_gate::check_response(
                    msg_in.account_gate_response(), &rendezvous_server,
                ).is_err_and(|err| err.to_string() == crate::md_account_gate::LOGIN_REQUIRED) {
                    return crate::md_account_gate::LOGIN_REQUIRED;
                }
                match msg_in.union {''',
    )


def patch_relay_handoff(overlay):
    proto = "libs/hbb_common/protos/rendezvous.proto"
    for name in ("PunchHole", "FetchLocalAddr", "LocalAddr", "PunchHoleSent",
                 "PunchHoleResponse", "RelayResponse"):
        anchor = f"message {name} {{"
        fields = "\n  bool relay_handoff = 101;"
        if name in ("PunchHole", "FetchLocalAddr"):
            fields += "\n  string relay_handoff_uuid = 102;"
            fields += "\n  bytes same_account_attestation = 103;"
        elif name in ("PunchHoleResponse", "RelayResponse"):
            fields += "\n  bytes same_account_grant = 103;"
        overlay.literal(proto, f"{name} relay hand-off negotiation", anchor,
                        anchor + fields)
    anchor = "message RequestRelay {"
    overlay.literal(proto, "Encrypted relay hand-off offer and grant", anchor, '''message RelayOffer {
  string address = 1;
  string key = 2;
}

message RelayGrant {
  RequestRelay request = 1;
  uint64 expires_at = 2;
}

''' + anchor)
    anchor = "mod md_account_gate {"
    overlay.literal("src/lib.rs", "MyDesk relay hand-off module", anchor,
                    '''mod md_relay_handoff {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/relay_handoff.rs"));
}

''' + anchor)

    mediator = "src/rendezvous_mediator.rs"
    for method, binding, message in (
        ("handle_punch_hole", "ph", "PunchHole"),
        ("handle_intranet", "fla", "FetchLocalAddr"),
    ):
        anchor = f"    async fn {method}(&self, {binding}: {message}, server: ServerPtr) -> ResultType<()> {{"
        overlay.literal(
            mediator, f"Remember the hand-off session before replying to {message}", anchor,
            anchor.replace(f"&self, {binding}:", f"&self, mut {binding}:") + f"""
        {binding}.relay_handoff = {binding}.relay_handoff
            && crate::md_relay_handoff::remember_pending(&self.host, &{binding}.relay_handoff_uuid);""",
        )
    anchor = "    async fn handle_request_relay(&self, rr: RequestRelay, server: ServerPtr) -> ResultType<()> {"
    overlay.literal(mediator, "Accept peer relay credentials only in an authenticated grant", anchor, anchor + """
        if !rr.relay_grant.is_empty() {
            if let Err(err) = crate::md_relay_handoff::accept(&self.host, rr, server).await {
                hbb_common::throttled_log!(PUNCH_LOG_INTERVAL, warn, "Relay hand-off failed: {}", err);
            }
            return Ok(());
        }
        if rr.relay_offer.is_some() {
            return Ok(());
        }""")
    anchor = "        socket_addr_v6: bytes::Bytes,\n        webrtc_sdp_answer: String,\n        meta: ConnectionMeta,\n    ) -> ResultType<()> {"
    overlay.literal(mediator, "Defer early relay pairing to the requester", anchor,
                    "        defer_handoff: bool,\n" + anchor)
    anchor = "            false,\n            Default::default(),\n            String::new(),\n            meta,"
    overlay.literal(mediator, "Keep regular relay pairing unchanged", anchor,
                    "            false,\n" + anchor)
    anchor = "            socket_addr_v6,\n            webrtc_sdp_answer,\n            ..Default::default()\n        };\n        if initiate {"
    overlay.literal(mediator, "Advertise deferred pairing in the early relay response", anchor,
                    "            relay_handoff: defer_handoff,\n" + anchor)
    for binding, anchor in (
        ("fla", "            socket_addr_v6,\n            String::new(),\n            meta,"),
        ("ph", "                    socket_addr_v6.clone(),\n                    webrtc_sdp_answer.clone(),\n                    meta,"),
    ):
        pad = " " * (len(anchor) - len(anchor.lstrip()))
        overlay.literal(mediator, f"Defer the early {binding} relay only on gated hbbs", anchor,
                        pad + f"{binding}.relay_handoff && crate::md_account_gate::configured(&self.host),\n" + anchor)
    for binding, anchor in (
        ("fla", "        msg_out.set_local_addr(LocalAddr {\n"),
        ("ph", "        let msg_punch = PunchHoleSent {\n            socket_addr: ph.socket_addr,\n"),
    ):
        overlay.literal(mediator, f"Echo hand-off capability in the {binding} punch reply", anchor,
                        anchor.splitlines(keepends=True)[0] + f"            relay_handoff: {binding}.relay_handoff && crate::md_account_gate::configured(&self.host),\n" + "".join(anchor.splitlines(keepends=True)[1:]))

    server = "src/server.rs"
    anchor = "    let mut stream = stream;\n    // The address the connection layer keys on, whitelist and admission alike."
    overlay.literal(server, "Require a keyed connection for hand-off sessions", anchor, """    create_tcp_connection_inner(server, stream, addr, secure, meta, ConnectionHandshake::Upstream).await
}

pub(crate) async fn create_tcp_connection_for_handoff(
    server: ServerPtr,
    stream: Stream,
    addr: SocketAddr,
    meta: ConnectionMeta,
) -> ResultType<()> {
    create_tcp_connection_inner(server, stream, addr, true, meta, ConnectionHandshake::RelayHandoff).await
}

pub(crate) async fn create_mydesk_lan_connection(
    server: ServerPtr,
    stream: Stream,
    addr: SocketAddr,
) -> ResultType<()> {
    create_tcp_connection_inner(
        server, stream, addr, true, ConnectionMeta::default(), ConnectionHandshake::Lan,
    ).await
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum ConnectionHandshake {
    Upstream,
    RelayHandoff,
    Lan,
}

async fn create_tcp_connection_inner(
    server: ServerPtr,
    stream: Stream,
    addr: SocketAddr,
    secure: bool,
    meta: ConnectionMeta,
    handshake: ConnectionHandshake,
) -> ResultType<()> {
""" + anchor)
    anchor = '    #[cfg(target_os = "macos")]\n    {\n        use std::process::Command;'
    overlay.literal(server, "Do not run a hand-off session over an unkeyed stream", anchor,
                    '    if handshake == ConnectionHandshake::RelayHandoff && !stream.is_secured() {\n'
                    '        bail!("Relay hand-off did not establish end-to-end encryption");\n'
                    '    }\n\n' + anchor)

    client = "src/client.rs"
    anchor = "        mpsc::{self, RecvTimeoutError},"
    overlay.literal(client, "Use an atomic hand-off slot across concurrent punch attempts", anchor,
                    "        atomic::AtomicBool,\n" + anchor)
    anchor = "        let has_webrtc_offerer = webrtc_offerer.is_some();"
    overlay.literal(client, "Allow one negotiated hand-off for the connection attempt", anchor,
                    anchor + "\n        let relay_attempt = AtomicBool::new(false);")
    anchor = "            contained,\n        )"
    # Both parallel punch attempts are polled by this function.
    for name, tail in (("preferred", ";"), ("fallback", "\n        .boxed();")):
        overlay.literal(client, f"Share the relay slot with the {name} punch attempt", anchor + tail,
                        anchor.replace("        )", "            &relay_attempt,\n        )") + tail)
    anchor = "        contained: bool,\n    ) -> ResultType<("
    overlay.literal(client, "Keep hand-off slot scoped to the connection", anchor,
                    anchor.replace("    )", "        relay_attempt: &AtomicBool,\n    )"))
    anchor = "        let mut relay_server = \"\".to_owned();"
    overlay.literal(client, "Track the hand-off session accepted by the peer", anchor,
                    anchor + "\n        let mut relay_handoff = None;")
    anchor = "        msg_out.set_punch_hole_request(PunchHoleRequest {\n"
    overlay.literal(client, "Negotiate hand-off only for a gated requester with a relay", anchor,
                    """        let handoff_uuid = (switch_code.is_empty()
            && crate::md_account_gate::configured(&rendezvous_server)
            && crate::md_relay_handoff::offer().is_some())
            .then(Uuid::new_v4);
""" + anchor + "            relay_handoff: handoff_uuid.is_some(),\n"
                    "            relay_handoff_uuid: handoff_uuid.map(|uuid| uuid.to_string()).unwrap_or_default(),\n")
    anchor = "                            relay_server = ph.relay_server;"
    overlay.literal(client, "Use hand-off only with a participating peer", anchor,
                    anchor + "\n                            relay_handoff = handoff_uuid.filter(|_| ph.relay_handoff);")
    anchor = """                        let fut = Self::create_relay(
                            &peer,
                            rr.uuid,
                            rr.relay_server,
                            &key,
                            conn_type,
                            my_addr.is_ipv4(),
                        );"""
    overlay.literal(client, "Use authenticated relay negotiation for deferred responses", anchor, """                        let deferred_handoff = handoff_uuid.filter(|_| rr.relay_handoff);
                        let deferred = deferred_handoff.is_some();
                        let peer_id = &peer;
                        let relay_key = &key;
                        let fut = async move {
                            if deferred {
                                bail!("Deferred relay pairing");
                            }
                            Self::create_relay(
                                peer_id, rr.uuid, rr.relay_server, relay_key, conn_type,
                                my_addr.is_ipv4(),
                            ).await
                        };""")
    anchor = """                            Ok(pk) => pk,
                            Err(e) if typ == "WebRTC" && (!relay_server_rr.is_empty() || deferred) => {"""
    overlay.literal(client, "Require encryption after a deferred relay handshake", anchor, """                            Ok(pk) => {
                                crate::md_relay_handoff::require_encryption(
                                    &conn, deferred && !direct && typ != "WebRTC",
                                )?;
                                pk
                            }
                            Err(e) if typ == "WebRTC" && (!relay_server_rr.is_empty() || deferred) => {""")
    anchor = """                                    &interface.get_switch_code(),
                                )
                                .await
                                .map_err(|relay_e| {"""
    overlay.literal(client, "Retry a WebRTC failure through the advertised hand-off path",
                    anchor, "                                    deferred_handoff,\n"
                    "                                    relay_attempt,\n"
                    "                                    &mut same_account_grant,\n" + anchor)
    anchor = "                                conn = relay_conn;\n                                typ = if use_ws()"
    overlay.literal(client, "Require encryption on WebRTC-to-handoff fallback", anchor,
                    "                                crate::md_relay_handoff::require_encryption(&relay_conn, deferred)?;\n" + anchor)
    anchor = "                &relay_server,\n                &rendezvous_server,\n                time_used,"
    overlay.literal(client, "Carry hand-off capability through the regular punch fallback",
                    anchor, anchor.replace("                time_used,", "                relay_handoff,\n"
                                           "                relay_attempt,\n"
                                           "                same_account_grant,\n                time_used,"))
    anchor = "        rendezvous_server: &str,\n        punch_time_used: u64,"
    overlay.literal(client, "Scope hand-off support to the current punch result",
                    anchor, anchor.replace("        punch_time_used", "        relay_handoff: Option<Uuid>,\n"
                                           "        relay_attempt: &AtomicBool,\n"
                                           "        mut same_account_grant: bytes::Bytes,\n        punch_time_used"))
    anchor = "            if !relay_server.is_empty() {\n                let switch_code = interface.get_switch_code();"
    overlay.literal(client, "A requester offer can supply an otherwise missing relay",
                    anchor, anchor.replace("!relay_server.is_empty()", "!relay_server.is_empty() || relay_handoff.is_some()"))
    anchor = "                    &switch_code,\n                )\n                .await;"
    overlay.literal(client, "Allow hand-off after ordinary direct connection failures", anchor,
                    "                    relay_handoff,\n                    relay_attempt,\n"
                    "                    &mut same_account_grant,\n" + anchor)
    anchor = '''            Ok(pk) => pk,
            Err(e) if typ == "WebRTC" && !relay_server.is_empty() => {'''
    overlay.literal(client, "Require encryption when the regular fallback used hand-off", anchor, '''            Ok(pk) => {
                crate::md_relay_handoff::require_encryption(&conn, relay_handoff.is_some() && typ == "Relay")?;
                pk
            }
            Err(e) if typ == "WebRTC" && (!relay_server.is_empty() || relay_handoff.is_some()) => {''')
    anchor = "                    &interface.get_switch_code(),\n                )\n                .await\n                {"
    overlay.literal(client, "Allow hand-off when ordinary WebRTC security fails", anchor,
                    "                    relay_handoff,\n                    relay_attempt,\n"
                    "                    &mut same_account_grant,\n" + anchor)
    anchor = '                                conn = relay_conn;\n                                typ = "Relay";'
    overlay.literal(client, "Require encryption on hand-off after ordinary WebRTC", anchor,
                    "                                crate::md_relay_handoff::require_encryption(&relay_conn, relay_handoff.is_some())?;\n" + anchor)
    anchor = """        conn_type: ConnType,
        switch_code: &str,
    ) -> ResultType<Stream> {"""
    overlay.literal(client, "Dispatch compatible gated requests to the credential hand-off", anchor, """        conn_type: ConnType,
        relay_handoff: Option<Uuid>,
        relay_attempt: &AtomicBool,
        same_account_grant: &mut bytes::Bytes,
        switch_code: &str,
    ) -> ResultType<Stream> {
        if let Some(uuid) = relay_handoff.filter(|_| switch_code.is_empty()) {
            if let Some(offer) = crate::md_relay_handoff::offer() {
                match crate::md_relay_handoff::request(
                    rendezvous_server, peer, uuid, relay_server.clone(), offer, conn_type, relay_attempt,
                    same_account_grant,
                ).await {
                    Ok(stream) => return Ok(stream),
                    Err(err) if crate::md_relay_handoff::can_fallback(&err, &relay_server) => {}
                    Err(err) => return Err(err),
                }
            } else if relay_server.is_empty() {
                return Err(crate::md_relay::missing_relay());
            }
        }""")


def patch_lan(overlay):
    anchor = "pub use libc;"
    overlay.literal("libs/hbb_common/src/lib.rs", "Reuse the existing socket dependency for LAN hosting",
                    anchor, anchor + "\npub use socket2;")

    proto = "libs/hbb_common/protos/rendezvous.proto"
    anchor = "message PeerDiscovery {"
    overlay.literal(proto, "Optional LAN-by-ID data in the discovery protocol", anchor, """message MydeskLanProbe {
  bytes nonce = 1;
  uint32 port = 2;
  bytes public_key = 3;
}

message PeerDiscovery {
  MydeskLanProbe mydesk_lan = 100;""")
    anchor = "mod lan;"
    overlay.literal("src/lib.rs", "MyDesk LAN-by-ID module", anchor,
                    anchor + '\nmod md_lan {\n'
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/lan.rs"));\n}')

    discovery = "src/lan.rs"
    anchor = "pub(super) fn start_listening() -> ResultType<()> {"
    overlay.literal(discovery, "Share the discovery socket with the ID probe", anchor,
                    "pub(super) fn start_listening(legacy_discovery: bool) -> ResultType<()> {\n"
                    "    let mut id_replies = crate::md_lan::Replies::default();")
    anchor = '                        if p.cmd == "ping"'
    overlay.literal(discovery, "Dispatch targeted probes before stock peer-list discovery", anchor,
                    """                        if p.cmd == crate::md_lan::PROBE {
                            if let Err(err) = id_replies.respond(&socket, addr, &p, len) {
                                log::trace!("LAN ID discovery reply: {err}");
                            }
                            continue;
                        }
                        if legacy_discovery && p.cmd == "ping"
""".rstrip())

    mediator = "src/rendezvous_mediator.rs"
    anchor = """        if start_lan_listening {
            std::thread::spawn(move || {
                allow_err!(super::lan::start_listening());
            });
        }"""
    overlay.literal(mediator, "Run LAN-by-ID discovery in portable and installed hosts", anchor,
                    """        std::thread::spawn(move || {
            loop {
                if let Err(err) = super::lan::start_listening(start_lan_listening) {
                    hbb_common::throttled_log!(
                        std::time::Duration::from_secs(60), warn, "LAN discovery listener: {err}"
                    );
                }
                std::thread::sleep(std::time::Duration::from_secs(1));
            }
        });""")
    anchor = "async fn direct_server(server: ServerPtr) {"
    overlay.literal(mediator, "Track the separate LAN listener beside direct-IP hosting", anchor,
                    anchor + "\n    let mut lan = crate::md_lan::Listener::default();")
    anchor = "        if !disabled && listener.is_none() {\n            port = get_direct_port();"
    overlay.literal(mediator, "Release the LAN default port before enabling unrestricted direct IP",
                    anchor, """        lan.update(
            &server,
            (!disabled).then(|| get_direct_port() as u16),
            listener.as_ref().map(|_| port as u16),
        )
        .await;
""" + anchor)
    anchor = """                        if port != get_direct_port() {
                            break;
                        }
                        sleep(1.).await;"""
    overlay.literal(mediator, "Keep LAN hosting responsive while direct-IP bind is blocked", anchor,
                    """                        if port != get_direct_port()
                            || !option2bool(OPTION_DIRECT_SERVER, &Config::get_option(OPTION_DIRECT_SERVER))
                            || option2bool("stop-service", &Config::get_option("stop-service"))
                        {
                            break;
                        }
                        lan.update(&server, Some(port as u16), None).await;
                        sleep(1.).await;""")

    server = "src/server.rs"
    anchor = "        handshake = identity_handshake(&mut stream, secure) => handshake?,"
    overlay.literal(server, "Keep the LAN key exchange inside the unauthenticated admission limit",
                    anchor, """        handshake = async {
            if handshake == ConnectionHandshake::Lan {
                tokio::time::timeout(crate::md_lan::HANDSHAKE_TIME, async {
                    identity_handshake(&mut stream, true, true).await?;
                    if !stream.is_secured() || !crate::md_lan::hosting() {
                        bail!("LAN handshake could not be completed");
                    }
                    stream.send_raw(crate::md_lan::READY.to_vec()).await
                }).await?
            } else {
                identity_handshake(&mut stream, secure, false).await
            }
        } => handshake?,""")
    anchor = "async fn identity_handshake(stream: &mut Stream, secure: bool) -> ResultType<()> {"
    overlay.literal(server, "Require a strict key exchange for LAN-by-ID", anchor,
                    anchor.replace("secure: bool", "secure: bool, lan: bool"))
    anchor = "                    if let Some(message::Union::PublicKey(pk)) = msg_in.union {"
    overlay.literal(server, "LAN exchanges require key material and separate direction keys", anchor,
                    anchor + """
                        if lan && (pk.kx_version == 0 || pk.asymmetric_value.len() != box_::PUBLICKEYBYTES) {
                            bail!("Invalid LAN key exchange");
                        }""")
    anchor = """                    } else {
                        log::error!("Handshake failed: invalid message type");
                    }"""
    overlay.literal(server, "Reject invalid LAN handshakes without triggering legacy fallback", anchor,
                    """                    } else if lan {
                        bail!("Expected LAN key exchange");
""" + anchor)

    client = "src/client.rs"
    anchor = "        let (rendezvous_server, servers, contained) = if other_server.is_empty() {"
    overlay.literal(client, "Start LAN probing independently of rendezvous lookup", anchor,
                    """        let (identity, _) = tokio::sync::watch::channel(crate::md_lan::RendezvousIdentity::default());
        let normal = Self::start_id(peer, other_server, key, token, conn_type, interface, &identity);
        crate::md_same_account::https::dial(
            peer, other_server, &identity,
            crate::md_lan::race(peer, other_server, key, &identity, normal),
        ).await
    }

    async fn start_id(
        peer: &str,
        other_server: &str,
        key: &str,
        token: &str,
        conn_type: ConnType,
        interface: impl Interface,
        identity: &tokio::sync::watch::Sender<crate::md_lan::RendezvousIdentity>,
    ) -> crate::md_lan::StartResult {
""" + anchor)
    for name, webrtc in (("preferred", "webrtc_offerer"), ("fallback", "None")):
        tail = "rendezvous_server.clone()," if name == "preferred" else "rendezvous_server,"
        anchor = f"            {webrtc},\n            {tail}"
        overlay.literal(client, f"Share the signed hbbs identity with the {name} attempt", anchor,
                        f"            identity,\n" + anchor)
    anchor = "        webrtc_offerer: Option<WebRTCStream>,\n        mut rendezvous_server: String,"
    overlay.literal(client, "Receive identity updates from the existing punch attempts", anchor,
                    "        identity: &tokio::sync::watch::Sender<crate::md_lan::RendezvousIdentity>,\n"
                    + anchor)
    anchor = "                    Some(rendezvous_message::Union::PunchHoleResponse(ph)) => {"
    overlay.literal(client, "Publish the signed identity from a punch response", anchor,
                    anchor + "\n                        crate::md_lan::RendezvousIdentity::record("
                    "identity, &peer, &key, &ph.pk, ph.is_local());")
    anchor = "                        signed_id_pk = rr.pk().into();"
    overlay.literal(client, "Publish the signed identity from a relay response", anchor,
                    anchor + "\n                        crate::md_lan::RendezvousIdentity::record("
                    "identity, &peer, &key, &signed_id_pk, false);")

    anchor = "    fn get_lch(&self) -> Arc<RwLock<LoginConfigHandler>>;"
    previous = ("""    fn mydesk_lan_unverified(&self, _request: Uuid) -> bool {
        false
    }

    fn mydesk_lan_connection_ready(&self, _stream_type: &str) {}

""" + anchor)
    overlay.literal(client, "Optional LAN session events", anchor,
                    previous.replace('fn mydesk_lan_unverified(&self, _request: Uuid) -> bool',
                                     'fn mydesk_lan_unverified(&self, _request: Uuid, _fingerprint: &str, _encrypted: bool) -> bool'), previous=previous)
    anchor = "    ContinueInsecureConnection,"
    overlay.literal(client, "Bind the UI consent to the current LAN attempt", anchor,
                    anchor + "\n    MydeskLanDecision(Uuid, bool),")

    session = "src/ui_session_interface.rs"
    anchor = "    pub fn continue_insecure_connection(&self, continue_insecure: bool) {"
    overlay.literal(session, "Forward an attempt-specific LAN decision to the session", anchor,
                    """    #[cfg(any(target_os = "android", target_os = "ios", feature = "flutter"))]
    pub(crate) fn mydesk_lan_decision(&self, decision: &str) {
        let Some((request, action)) = decision.split_once(':') else { return };
        let Ok(request) = uuid::Uuid::parse_str(request) else { return };
        let allow = match action {
            "continue" => true,
            "cancel" => false,
            _ => return,
        };
        self.send(Data::MydeskLanDecision(request, allow));
    }

""" + anchor)
    anchor = "    fn msgbox(&self, msgtype: &str, title: &str, text: &str, link: &str, retry: bool);"
    previous = ("    fn mydesk_lan_unverified(&self, _request: uuid::Uuid) -> bool {\n"
                    "        false\n"
                    "    }\n" + anchor)
    overlay.literal(session, "Default unverified LAN handling for non-Flutter clients", anchor,
                    previous.replace('fn mydesk_lan_unverified(&self, _request: uuid::Uuid) -> bool',
                                     'fn mydesk_lan_unverified(&self, _request: uuid::Uuid, _fingerprint: &str, _encrypted: bool) -> bool'), previous=previous)
    anchor = "    fn msgbox(&self, msgtype: &str, title: &str, text: &str, link: &str) {"
    previous = ("""    fn mydesk_lan_unverified(&self, request: uuid::Uuid) -> bool {
        self.ui_handler.mydesk_lan_unverified(request)
    }

    fn mydesk_lan_connection_ready(&self, stream_type: &str) {
        self.ui_handler.set_connection_type(stream_type == crate::md_lan::VERIFIED, true, stream_type);
    }

""" + anchor)
    overlay.literal(session, "Send LAN connection metadata to the session UI handler", anchor,
                    previous.replace('    fn mydesk_lan_unverified(&self, request: uuid::Uuid) -> bool {\n        self.ui_handler.mydesk_lan_unverified(request)\n    }',
                                     '    fn mydesk_lan_unverified(&self, request: uuid::Uuid, fingerprint: &str, encrypted: bool) -> bool {\n        self.ui_handler.mydesk_lan_unverified(request, fingerprint, encrypted)\n    }'), previous=previous)

    io_loop = "src/client/io_loop.rs"
    anchor = """                if !is_secured
                    && !crate::common::is_direct_ip_access(&self.handler.get_id())
                    && !client::confirm_insecure_connection(&self.handler, &mut self.receiver).await
                {"""
    previous = ("""                let rejected = if stream_type == crate::md_lan::UNVERIFIED {
                    !crate::md_lan::confirm_unverified(&self.handler, &mut self.receiver).await
                } else {
                    !is_secured
                        && !crate::common::is_direct_ip_access(&self.handler.get_id())
                        && !client::confirm_insecure_connection(&self.handler, &mut self.receiver).await
                };
                if rejected {""")
    overlay.literal(io_loop, "Block session login until the user accepts an unverified LAN peer", anchor,
                    previous.replace('                    !crate::md_lan::confirm_unverified(&self.handler, &mut self.receiver).await',
                                     '                    !crate::md_lan::confirm_unverified(\n                        &self.handler, &mut self.receiver, unverified_key, is_secured,\n                    ).await'), previous=previous)

    forward = "src/port_forward.rs"
    anchor = "kcp, _stream_type), (feedback, rendezvous_server))"
    overlay.literal(forward, "Read the transport of both forwarding login paths", anchor,
                    "kcp, stream_type, same_account_grant), (feedback, rendezvous_server))", count=2)
    anchor = "    if !stream.is_secured() && !crate::common::is_direct_ip_access(id) {"
    previous = ("""    if matches!(stream_type, crate::md_lan::VERIFIED | crate::md_lan::UNVERIFIED) {
        interface.mydesk_lan_connection_ready(stream_type);
        if stream_type == crate::md_lan::UNVERIFIED
            && !crate::md_lan::confirm_unverified(&interface, ui_receiver).await
        {
            *close_port_forward = true;
            return Ok(None);
        }
    }
""" + anchor)
    overlay.literal(forward, "Gate both forwarding login paths before any peer messages are processed",
                    anchor, previous.replace('            && !crate::md_lan::confirm_unverified(&interface, ui_receiver).await',
                                     '            && !crate::md_lan::confirm_unverified(\n                &interface, ui_receiver, unverified_key, stream.is_secured(),\n            ).await'), count=2, previous=previous)

    flutter = "src/flutter.rs"
    anchor = '    fn set_connection_type(&self, is_secured: bool, direct: bool, stream_type: &str) {'
    previous = ("""    fn mydesk_lan_unverified(&self, request: uuid::Uuid) -> bool {
        self.push_event(crate::md_lan::UNVERIFIED_EVENT, &[("request_id", &request.to_string())], &[]);
        true
    }

""" + anchor)
    overlay.literal(flutter, "Emit an attempt-specific Flutter LAN verification event", anchor,
                    previous.replace('    fn mydesk_lan_unverified(&self, request: uuid::Uuid) -> bool {\n        self.push_event(crate::md_lan::UNVERIFIED_EVENT, &[("request_id", &request.to_string())], &[]);\n        true\n    }',
                                     '    fn mydesk_lan_unverified(&self, request: uuid::Uuid, fingerprint: &str, encrypted: bool) -> bool {\n        self.push_event(crate::md_lan::UNVERIFIED_EVENT, &[\n            ("request_id", request.to_string().as_str()),\n            ("fingerprint", fingerprint),\n            ("encrypted", if encrypted { "true" } else { "false" }),\n        ], &[]);\n        true\n    }'), previous=previous)
    anchor = '                ("secure", &is_secured.to_string()),\n                ("direct", &direct.to_string()),'
    overlay.literal(flutter, "Add LAN and verification flags to connection_ready", anchor,
                    """                ("secure", &(is_secured && stream_type != crate::md_lan::UNVERIFIED).to_string()),
                ("direct", &direct.to_string()),
                ("lan", &matches!(stream_type, crate::md_lan::VERIFIED | crate::md_lan::UNVERIFIED).to_string()),
                ("lan_unverified", &(stream_type == crate::md_lan::UNVERIFIED).to_string()),""")
    anchor = '        if key == "continue-insecure-connection"'
    overlay.literal("src/flutter_ffi.rs", "Expose the LAN decision through the existing session bridge",
                    anchor, """        if key == crate::md_lan::UNVERIFIED_EVENT {
            s.mydesk_lan_decision(&value);
            return;
        }
""" + anchor)

    model = "flutter/lib/models/model.dart"
    anchor = "class FfiModel with ChangeNotifier {"
    overlay.literal(model, "Expose LAN transport and consent state on the session model", anchor,
                    anchor + "\n  final mydeskLan = MyDeskLanSession();")
    anchor = "import '../common.dart';"
    overlay.literal(model, "Import the MyDesk LAN session state", anchor,
                    anchor + "\nimport '../mydesk/lan/session.dart';"
                    "\nimport '../mydesk/widgets/lan_dialog.dart';")
    anchor = "  clear() {\n    _pi = PeerInfo();"
    overlay.literal(model, "Clear LAN state with the existing session state", anchor,
                    "  clear() {\n    mydeskLan.reset();\n    _pi = PeerInfo();")
    anchor = "    setConnectionType(peerId, data.secure, data.direct, data.streamType);"
    overlay.literal(model, "Restore the LAN transport after moving a session between windows", anchor,
                    "    mydeskLan.connectionReady(data.streamType);\n" + anchor)
    anchor = """      } else if (name == 'connection_ready') {
        setConnectionType(peerId, evt['secure'] == 'true',"""
    previous = """      } else if (name == MyDeskLanSession.unverifiedEvent) {
        mydeskLan.requireConfirmation(evt['request_id'] ?? '', (value) =>
            bind.sessionSetCommon(sessionId: sessionId,
                key: MyDeskLanSession.unverifiedEvent, value: value));
        if (isDesktop) { // MYDESK_UI
          showMdLanUnverified(
              parent.target!.dialogManager, mydeskLan, evt['request_id'] ?? '', peerId);
        }
      } else if (name == 'connection_ready') {
        mydeskLan.connectionReady(evt['stream_type'] ?? '');
        setConnectionType(peerId, evt['secure'] == 'true',"""
    metadata = previous.replace(
                        """        if (isDesktop) { // MYDESK_UI
          showMdLanUnverified(
              parent.target!.dialogManager, mydeskLan, evt['request_id'] ?? '', peerId);
        }""",
                        """        showMdLanUnverified(
            parent.target!.dialogManager, mydeskLan, evt['request_id'] ?? '', peerId,
            encrypted: evt['encrypted'] != 'false', fingerprint: evt['fingerprint'] ?? '');""")
    overlay.literal(model, "Bind LAN consent to its live session and request", anchor,
                    """      } else if (name == MyDeskLanSession.unverifiedEvent) {
        final session = parent.target;
        final requestId = evt['request_id'] ?? '';
        final added = mydeskLan.requireConfirmation(requestId, (value) =>
            bind.sessionSetCommon(sessionId: sessionId,
                key: MyDeskLanSession.unverifiedEvent, value: value));
        if (added) {
          if (session == null || session.closed || session.sessionId != sessionId) {
            unawaited(mydeskLan.decide(requestId, allow: false));
          } else {
            showMdLanUnverified(session.dialogManager, mydeskLan, requestId, peerId,
                encrypted: evt['encrypted'] != 'false',
                fingerprint: evt['fingerprint'] ?? '',
                stillCurrent: () => !session.closed && session.sessionId == sessionId);
          }
        }
      } else if (name == 'connection_ready') {
        mydeskLan.connectionReady(evt['stream_type'] ?? '');
        setConnectionType(peerId, evt['secure'] == 'true',""", previous=(previous, metadata))

    web = "flutter/lib/web/bridge.dart"
    anchor = """  Future<void> sessionSetCommon(
      {required UuidValue sessionId, required String key, required String value, dynamic hint}) {
      js.context.callMethod('setByName', ["""
    overlay.literal(web, "Keep native LAN consent out of the web transport", anchor,
                    anchor.replace("      js.context", "      if (key == 'mydesk-lan-unverified') return Future.value();\n      js.context"))


def patch_rendezvous_lan(overlay):
    anchor = ('mod md_lan {\n'
              '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/lan.rs"));\n'
              '}')
    overlay.literal("src/lib.rs", "MyDesk rendezvous LAN addresses", anchor,
                    anchor + '\n#[cfg(not(target_os = "ios"))]\n'
                    'mod md_rendezvous_lan {\n'
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/rendezvous_lan.rs"));\n'
                    '}')

    mediator = "src/rendezvous_mediator.rs"
    anchor = '''        let local_addr = socket.local_addr();
        // we saw invalid local_addr while using proxy, local_addr.ip() == "::1"
        let local_addr: SocketAddr =
            format!("{}:{}", local_addr.ip(), local_addr.port()).parse()?;'''
    overlay.literal(mediator, "Bind a fresh LAN listener before advertising a replacement address", anchor, '''        let local_addr = socket.local_addr();
        let listener = crate::md_rendezvous_lan::replacement_listener(local_addr).await?;
        let local_addr: SocketAddr = if let Some(listener) = &listener {
            listener.local_addr()?
        } else {
            format!("{}:{}", local_addr.ip(), local_addr.port()).parse()?
        };''')
    anchor = "        crate::accept_connection(server.clone(), socket, peer_addr, true, meta, slot).await;"
    overlay.literal(mediator, "Accept the LAN peer on the advertised socket", anchor, '''        if let Some(listener) = listener {
            drop(socket);
            match hbb_common::timeout(CONNECT_TIMEOUT, listener.accept()).await {
                Ok(Ok((stream, addr))) => {
                    drop(listener);
                    drop(slot);
                    accept_punched_connection(server, stream, addr, meta).await;
                }
                Ok(Err(err)) => log::trace!("Failed to accept intranet connection from {peer_addr}: {err}"),
                Err(err) => log::trace!("Timed out accepting intranet connection from {peer_addr}: {err}"),
            }
            return Ok(());
        }
''' + anchor)

    anchor = '''            let fut = connect_tcp_local(peer, Some(local_addr), connect_timeout);
            direct_futures.push(
                async move {
                    let conn = fut.await?;'''
    overlay.literal("src/client.rs", "Use the physical source address for an intranet dial", anchor, '''            direct_futures.push(
                async move {
                    #[cfg(not(target_os = "ios"))]
                    let local_addr = if is_local {
                        crate::md_rendezvous_lan::bind_addr(local_addr).await?
                    } else {
                        local_addr
                    };
                    let conn = connect_tcp_local(peer, Some(local_addr), connect_timeout).await?;''')
    anchor = "            if let Ok(local_addr_v6) = socket.local_addr() {"
    overlay.literal("src/common.rs", "Omit tunnel IPv6 addresses from punch advertisements", anchor,
                    anchor + '''
                #[cfg(not(target_os = "ios"))]
                if !crate::md_rendezvous_lan::usable_ipv6_candidate(local_addr_v6.ip()).await {
                    return None;
                }''')


def patch_md_setup_page(overlay):
    """`--install` (CC-Remote-<ver>-setup.exe) opens the MyDesk setup window."""
    main = "flutter/lib/main.dart"
    imp = "import 'package:flutter_hbb/desktop/pages/install_page.dart';\n"
    overlay.literal(main, "MyDesk setup page import", imp,
                    imp + "import 'package:flutter_hbb/mydesk/setup/setup_page.dart'; // MYDESK_UI\n")
    old = ("  _runApp('', const InstallPage(), MyTheme.currentThemeMode());\n"
           "  WindowOptions windowOptions =\n"
           "      getHiddenTitleBarWindowOptions(size: Size(800, 600), center: true);")
    overlay.literal(main, "MyDesk setup window", old,
                    "  _runApp('', const MdSetupPage(), ThemeMode.light); // MYDESK_UI\n"
                    "  WindowOptions windowOptions =\n"
                    "      getHiddenTitleBarWindowOptions(size: kMdSetupWindowSize, center: true);")
    old = "    windowManager.setAlignment(Alignment.center); // ensure\n"
    overlay.literal(main, "MyDesk setup window is fixed-size", old,
                    old + "    windowManager.setResizable(false); // MYDESK_UI\n")


def patch_egress(overlay):
    """UDP past a proxy's TUN (custom/egress.rs): with the default route on a
    tunnel, the NAT test and the punch go out the physical card, and a fake
    address from the proxy's resolver is resolved again through that card."""
    cargo = "libs/hbb_common/Cargo.toml"
    anchor = 'default_net = { git = "https://github.com/rustdesk-org/default_net" }\n'
    overlay.literal(cargo, "Run ICE route tests in an isolated process", "[dev-dependencies]\n",
                    '[[test]]\nname = "cc_ice_routes"\npath = "../../custom/ice_routes_test.rs"\n\n[dev-dependencies]\n')
    overlay.literal(cargo, "netdev for picking the physical card", anchor,
                    anchor + 'md_netdev = { package = "default-net", git = "https://github.com/rustdesk-org/netdev", branch = "rustdesk-0.22" }\n')
    anchor = ' "confy",\n "default_net",\n "directories-next",\n'
    overlay.literal("Cargo.lock", "hbb_common depends on netdev", anchor,
                    anchor.replace(' "default_net",', ' "default-net",\n "default_net",'))
    lib = "libs/hbb_common/src/lib.rs"
    anchor = "pub mod socket_client;\n"
    overlay.literal(lib, "MyDesk egress module", anchor,
                    anchor + "pub mod md_egress {\n"
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/../../custom/egress.rs"));\n'
                    "}\n")
    overlay.literal("src/rendezvous_mediator.rs", "Keep measured UDP mappings under symmetric TCP NAT",
        """        let relay_v4 = ph.nat_type.enum_value() == Ok(NatType::SYMMETRIC)
            || Config::get_nat_type() == NatType::SYMMETRIC as i32
            || relay
            || (config::is_disable_tcp_listen() && ph.udp_port <= 0);""",
        """        let relay_v4 = hbb_common::md_egress::relay_v4(
            relay,
            ph.nat_type.enum_value() == Ok(NatType::SYMMETRIC)
                || Config::get_nat_type() == NatType::SYMMETRIC as i32,
            config::is_disable_tcp_listen(),
            ph.udp_port,
        );""")
    sc = "libs/hbb_common/src/socket_client.rs"
    hook = ("    // MyDesk: past a proxy's TUN (custom/egress.rs).\n"
            "    if let Some((socket, real)) = crate::md_egress::punch_socket(target, peer_addr).await {\n"
            "        return Ok((Arc::new(UdpSocket::from_std(socket)?), real));\n"
            "    }\n")
    tail = ("    let local_addr = Config::get_any_listen_addr(peer_addr.is_ipv4());\n"
            "    let socket = UdpSocket::bind(local_addr).await?;\n")
    for name, first in (
        ("NAT test socket past a proxy's TUN",
         "    let peer_addr = super::timeout(1000, resolve_target(target)).await??;\n"),
        ("Punch socket past a proxy's TUN", "    let peer_addr = test_target(target).await?;\n"),
    ):
        overlay.literal(sc, name, first + tail, first + hook + tail)


def patch_webrtc_srflx_hook(overlay):
    """WebRTC's server-reflexive sockets past a proxy's TUN: webrtc-ice is
    patched to a vendored copy (custom/vendor/webrtc-ice, rustdesk-org's rev
    plus a socket hook), which hbb_common points at custom/egress.rs."""
    rev = 'rev = "49c89bd8d30e6e62e4c1a96cee38fdc11f79ef63"'
    patch = ('\n# MyDesk: webrtc-ice with a hook for its server-reflexive socket (custom/egress.rs).\n'
             '[patch."https://github.com/rustdesk-org/webrtc"]\n'
             'webrtc-ice = { path = "@PATH@" }\n')
    for cargo, path in (("Cargo.toml", "custom/vendor/webrtc-ice"),
                        ("libs/hbb_common/Cargo.toml", "../../custom/vendor/webrtc-ice")):
        anchor = f'webrtc-sctp = {{ git = "https://github.com/rustdesk-org/webrtc", {rev} }}\n'
        overlay.literal(cargo, "vendored webrtc-ice", anchor, anchor + patch.replace("@PATH@", path))
    anchor = ('name = "webrtc-ice"\nversion = "0.13.0"\n'
              'source = "git+https://github.com/rustdesk-org/webrtc?rev=49c89bd8d30e6e62e4c1a96cee38fdc11f79ef63'
              '#49c89bd8d30e6e62e4c1a96cee38fdc11f79ef63"\n')
    overlay.literal("Cargo.lock", "webrtc-ice from the vendored path", anchor,
                    'name = "webrtc-ice"\nversion = "0.13.0"\n')
    webrtc = "libs/hbb_common/src/webrtc.rs"
    anchor = "        // Create a SettingEngine and enable Detach\n        let mut s = SettingEngine::default();\n"
    overlay.literal(webrtc, "Do not signal proxy addresses as ICE hosts",
                    "            IpAddr::V4(_) => true,",
                    "            IpAddr::V4(_) => !crate::md_egress::is_fake_ip(ip),")
    overlay.literal(webrtc, "server-reflexive sockets from custom/egress.rs", anchor,
                    "        // MyDesk: Gather STUN on physical interfaces alongside the default route.\n"
                    "        webrtc::ice::agent::agent_gather::set_srflx_routes(crate::md_egress::srflx_routes);\n"
                    + anchor)


def patch_vault(overlay):
    """End-to-end encrypted vault (custom/vault.rs): ML-KEM for the hybrid
    device-approval exchange; 0.2.x keeps to Rust 1.74 (Windows builds pin 1.75)."""
    anchor = 'serde_json = "1.0"\n'
    overlay.literal("Cargo.toml", "ML-KEM for the vault's device approval", anchor,
                    anchor + 'ml-kem = "=0.2.3"\n'
                    "# ml-kem accepts it; 0.2.0-rc.10 and later need Rust 1.81.\n"
                    'hybrid-array = "=0.2.0-rc.9"\n', count=1,
                    previous=anchor + 'ml-kem = "=0.2.3"\n')
    lock = "Cargo.lock"
    packages = {
        '[[package]]\nname = "hyper"\n': (
            '[[package]]\nname = "hybrid-array"\nversion = "0.2.0-rc.9"\n'
            'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
            'checksum = "4d306b679262030ad8813a82d4915fc04efff97776e4db7f8eb5137039d56400"\n'
            'dependencies = [\n "typenum",\n]\n\n'),
        '[[package]]\nname = "keepawake"\n': (
            '[[package]]\nname = "keccak"\nversion = "0.1.6"\n'
            'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
            'checksum = "cb26cec98cce3a3d96cbb7bced3c4b16e3d13f27ec56dbd62cbc8f39cfb9d653"\n'
            'dependencies = [\n "cpufeatures",\n]\n\n'),
        '[[package]]\nname = "kernel32-sys"\n': (
            '[[package]]\nname = "kem"\nversion = "0.3.0-pre.0"\n'
            'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
            'checksum = "2b8645470337db67b01a7f966decf7d0bafedbae74147d33e641c67a91df239f"\n'
            'dependencies = [\n "rand_core 0.6.4",\n "zeroize",\n]\n\n'),
        '[[package]]\nname = "mozjpeg"\n': (
            '[[package]]\nname = "ml-kem"\nversion = "0.2.3"\n'
            'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
            'checksum = "8de49b3df74c35498c0232031bb7e85f9389f913e2796169c8ab47a53993a18f"\n'
            'dependencies = [\n "hybrid-array",\n "kem",\n "rand_core 0.6.4",\n "sha3",\n]\n\n'),
        '[[package]]\nname = "shadow-rs"\n': (
            '[[package]]\nname = "sha3"\nversion = "0.10.9"\n'
            'source = "registry+https://github.com/rust-lang/crates.io-index"\n'
            'checksum = "77fd7028345d415a4034cf8777cd4f8ab1851274233b45f84e3d955502d93874"\n'
            'dependencies = [\n "digest",\n "keccak",\n]\n\n'),
    }
    for anchor, entry in packages.items():
        name = entry.split('"')[1]
        overlay.literal(lock, f"vault lock entry {name}", anchor, entry + anchor)
    for anchor, dep in ((' "hound",\n "image 0.24.9",\n', ' "hybrid-array",\n'),
                        (' "magnum-opus",\n "nix 0.29.0",\n', ' "ml-kem",\n'),
                        (' "scrap",\n "serde 1.0.228",\n', ' "security-framework 2.10.0",\n')):
        first, rest = anchor.split("\n", 1)
        overlay.literal(lock, f"rustdesk depends on{dep.strip()[:-1]}", anchor, first + "\n" + dep + rest)
    anchor = "pub fn main_get_license() -> String {"
    overlay.literal("src/flutter_ffi.rs", "MyDesk vault bridge", anchor, """\
/// MyDesk: the end-to-end encrypted vault (custom/vault_client.rs). Blocking:
/// network and Argon2id. JSON in and out.
pub fn main_md_vault(method: String, args: String) -> String {
    crate::md_vault::client::call_json(&method, &args)
}

""" + anchor)
    anchor = "[target.'cfg(target_os = \"macos\")'.dependencies]\nobjc = \"0.2\"\n"
    overlay.literal("Cargo.toml", "Keychain for the vault key", anchor,
                    anchor + 'security-framework = "2.10"\n')
    anchor = "pub mod common;\n"
    overlay.literal("src/lib.rs", "MyDesk vault module", anchor,
                    anchor + "mod md_vault {\n"
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/vault.rs"));\n}\n')


def patch_tailnet_embedded(overlay):
    """Built-in Tailscale (custom/tailnet_embedded.rs, mounted in custom/lan.rs):
    the server process runs the node; the UI reaches it over IPC."""
    platforms = 'any(target_os = "macos", target_os = "windows", target_os = "linux")'
    # An upstream line no other overlay uses: overlays run in order.
    anchor = '                } else if name == "hide_cm" {'
    overlay.literal("src/ipc.rs", "Built-in Tailscale commands from the UI", anchor, f"""\
                }} else if name.starts_with("md-tailnet:") {{
                    #[cfg({platforms})]
                    {{
                        let command = name["md-tailnet:".len()..].to_owned();
                        value = hbb_common::tokio::task::spawn_blocking(move || {{
                            crate::md_lan::embedded::ipc(&command)
                        }})
                        .await
                        .ok();
                    }}
                    #[cfg(not({platforms}))]
                    {{ value = None; }}
""" + anchor)
    anchor = "/// MyDesk: the end-to-end encrypted vault (custom/vault_client.rs). Blocking:"
    overlay.literal("src/flutter_ffi.rs", "Built-in Tailscale bridge", anchor, f"""\
/// MyDesk: built-in Tailscale (custom/tailnet_embedded.rs). Blocking: IPC to
/// the server process, and the vault for a saved auth key. JSON in and out.
pub fn main_md_tailnet(method: String, args: String) -> String {{
    #[cfg({platforms})]
    return crate::md_lan::embedded::ui_call(&method, &args);
    #[cfg(not({platforms}))]
    return r#"{{"ok":{{"state":"unavailable"}}}}"#.to_owned();
}}

""" + anchor)


def patch_fallback_settings(overlay):
    page = "flutter/lib/mydesk/settings/settings_page.dart"
    anchor = "import 'dart:io' show Platform;\n"
    overlay.literal(page, "async settings refresh", anchor,
                    "import 'dart:async' show unawaited;\n" + anchor)
    anchor = "import '../brand.dart';\n"
    overlay.literal(page, "vault and Tailscale settings imports", anchor,
                    anchor + "import '../lan/tailnet.dart';\n"
                    "import '../security/vault.dart';\n")
    anchor = "  MdServerSettings.instance.reload();\n"
    overlay.literal(page, "load vault in the fallback settings sheet", anchor + "  await showGeneralDialog(",
                    anchor + "  unawaited(MdVault.instance.refresh());\n  await showGeneralDialog(")
    anchor = "    MdServerSettings.instance.reload();\n"
    overlay.literal(page, "load vault in the fallback settings page", anchor,
                    anchor + "    unawaited(MdVault.instance.refresh());\n")
    anchor = "      animation: Listenable.merge(\n          [s, MdServerSettings.instance, MdWakeAgent.instance]),"
    overlay.literal(page, "refresh vault settings rows on status changes", anchor, """\
      animation: Listenable.merge([
        s,
        MdServerSettings.instance,
        MdWakeAgent.instance,
        if (tab == MdSettingsTab.security) MdVault.instance,
      ]),""")
    anchor = "    Widget lockedGroup(List<Widget> rows) => guarded(_Group(children: rows));\n"
    overlay.literal(page, "fallback vault state", anchor,
                    anchor + "    final vault = MdVault.instance;\n")
    anchor = "      guarded(_Group(header: tr('被远程协助时允许对方'), children: ["
    overlay.literal(page, "fallback security vault group", anchor, """\
      if (vault.state != MdVaultState.unknown &&
          vault.state != MdVaultState.signedOut)
        guarded(_vaultSettings(context, vault)),
""" + anchor)
    anchor = "    super.initState();\n    _fill();\n"
    overlay.literal(page, "load Tailscale in the fallback network tab", anchor,
                    anchor + "    unawaited(MdTailnet.instance.refresh());\n")
    anchor = "      animation: Listenable.merge([MdSettings.instance, _srv]),"
    overlay.literal(page, "refresh Tailscale settings rows on status changes", anchor,
                    "      animation: Listenable.merge(\n"
                    "          [MdSettings.instance, _srv, MdTailnet.instance, MdVault.instance]),")
    anchor = "    final builtIn = _srv.usePublicServer;\n"
    overlay.literal(page, "fallback Tailscale state", anchor,
                    anchor + "    final tailnet = MdTailnet.instance;\n")
    blocks = "// --------------------------------------------------------------- building blocks"
    anchor = "      ),\n    ]);\n  }\n}\n\n" + blocks
    overlay.literal(page, "fallback network Tailscale group", anchor, """\
      ),
      if (tailnet.state != 'unknown' && tailnet.state != 'unavailable')
        _tailnetSettings(context, tailnet, locked: s.networkLocked),
    ]);
  }
}

Widget _vaultSettings(BuildContext context, MdVault vault) {
  VoidCallback? run(Future<void> Function(BuildContext) action) =>
      vault.busy ? null : () => action(context);
  return _Group(
    header: tr('端对端加密保险箱'),
    footer: tr('保存在这里的内容先在本机加密再同步，服务器和其他人都无法读取。新设备需要输入保险箱口令，或由已解锁的设备核对校验码后允许。'),
    children: switch (vault.state) {
      MdVaultState.none => [
          _Row(
            icon: Icons.lock_outline_rounded,
            title: tr('保险箱'),
            desc: tr('这个账号还没有保险箱。'),
            trailing: _Button(
                label: tr('创建'), onTap: run(vault.create), primary: true),
          ),
        ],
      MdVaultState.locked || MdVaultState.joining => [
          _Row(
            icon: Icons.lock_outline_rounded,
            title: tr('保险箱'),
            desc: tr('本机尚未解锁。'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              _Button(label: tr('从其他设备取得'), onTap: run(vault.join)),
              const SizedBox(width: 8),
              _Button(
                  label: tr('输入口令解锁'),
                  onTap: run(vault.unlock),
                  primary: true),
            ]),
          ),
          _Row(
            icon: Icons.key_off_rounded,
            title: tr('忘记口令'),
            desc: tr('清空后保险箱里的内容无法恢复。'),
            muted: true,
            trailing: _Button(label: tr('清空保险箱'), onTap: run(vault.reset)),
          ),
        ],
      MdVaultState.unlocked => [
          _Row(
            icon: Icons.lock_open_rounded,
            title: tr('保险箱'),
            desc: tr('本机已解锁。'),
            trailing: Row(mainAxisSize: MainAxisSize.min, children: [
              _Button(label: tr('修改口令'), onTap: run(vault.changePassphrase)),
              const SizedBox(width: 8),
              _Button(
                  label: tr('在本机锁定'), onTap: vault.busy ? null : vault.lock),
            ]),
          ),
          for (final request in vault.requests)
            _Row(
              icon: Icons.devices_outlined,
              title: tr('「{0}」请求使用保险箱', [request.deviceName]),
              desc: tr('核对对方屏幕上的校验码后再允许。'),
              trailing: _Button(
                  label: tr('核对并处理'),
                  onTap: run((context) => vault.review(context, request)),
                  primary: true),
            ),
        ],
      MdVaultState.unknown || MdVaultState.signedOut => const [],
    },
  );
}

Widget _tailnetSettings(BuildContext context, MdTailnet tailnet,
    {required bool locked}) {
  VoidCallback? run(Future<void> Function(BuildContext) action) =>
      locked || tailnet.busy ? null : () => action(context);
  return _Group(
    header: tr('内置 Tailscale'),
    footer: tr('没有安装 Tailscale 应用的设备可以用它加入你的 tailnet。两台设备都在同一个 tailnet 时，按 ID 连接会自动经 tailnet 直连，不需要中继。无需管理员权限，不会添加虚拟网卡。'),
    children: [
      _Row(
        icon: Icons.lan_outlined,
        title: tr('使用内置 Tailscale'),
        trailing: _Toggle(
            value: tailnet.enabled,
            onChanged: locked ? null : tailnet.setEnabled),
      ),
      if (tailnet.enabled)
        switch (tailnet.state) {
          'running' => _Row(
              title: tr('已连接'),
              desc: [
                if (tailnet.tailnet.isNotEmpty) tailnet.tailnet,
                if (tailnet.ips.isNotEmpty) tr('本机 {0}', [tailnet.ips.first]),
                tr('{0} 台设备在线', [tailnet.peersOnline]),
              ].join(' · '),
              trailing: _Button(label: tr('退出登录'), onTap: run(tailnet.logout)),
            ),
          'needs_login' => _Row(
              title: tr('尚未登录'),
              desc: tr('登录你的 Tailscale 账号，把本机加入 tailnet。'),
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                if (tailnet.canUseVaultKey) ...[
                  _Button(
                      label: tr('使用保险箱里的密钥'), onTap: run(tailnet.loginVault)),
                  const SizedBox(width: 8),
                ],
                _Button(label: tr('使用授权密钥'), onTap: run(tailnet.loginKey)),
                const SizedBox(width: 8),
                _Button(
                    label: tr('网页登录'),
                    onTap: run(tailnet.loginWeb),
                    primary: true),
              ]),
            ),
          'error' => _Row(
              title: tr('启动失败'),
              desc: tailnet.error,
              trailing: _Button(label: tr('重试'), onTap: run(tailnet.loginWeb)),
            ),
          _ => _Row(title: tr('正在启动…'), muted: true),
        },
    ],
  );
}

""" + blocks)

    test = "flutter/test/mydesk_settings_model_test.dart"
    anchor = "import 'package:flutter_hbb/common.dart' show gFFI, initGlobalFFI, isTest;\n"
    imports = """\
import 'package:flutter/material.dart' show MaterialApp, Scaffold;
""" + anchor + """\
import 'package:flutter_hbb/mydesk/lan/tailnet.dart';
import 'package:flutter_hbb/mydesk/security/vault.dart';
import 'package:flutter_hbb/mydesk/settings/settings_page.dart';
"""
    overlay.literal(test, "fallback settings test imports", anchor, imports,
                    previous=imports.replace('MaterialApp, Scaffold;', 'MaterialApp;'))
    anchor = "  bool installed = false;\n"
    overlay.literal(test, "fallback settings test responses", anchor, anchor + """\
  String vaultStatus = '{"error":"signed_out"}';
  String tailnetStatus = '{"ok":{"state":"unavailable"}}';

  @override
  Future<String> mainMdVault(
          {required String method, required String args, dynamic hint}) async =>
      vaultStatus;

  @override
  Future<String> mainMdTailnet(
          {required String method, required String args, dynamic hint}) async =>
      tailnetStatus;

  @override
  Future<bool> mainSupportRemoveWallpaper({dynamic hint}) async => false;

  @override
  String mainSupportedPrivacyModeImpls({dynamic hint}) => '[]';

""")
    anchor = "  test('enum choices read and write the upstream option values', () async {"
    visibility = """\
  testWidgets('fallback settings show available vault and Tailscale groups',
      (tester) async {
    binding.vaultStatus = '{"ok":{"state":"none"}}';
    binding.tailnetStatus = '{"ok":{"state":"off"}}';
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(body: MdSettingsPage(initial: MdSettingsTab.security))));
    await tester.pumpAndSettle();
    expect(find.text('端对端加密保险箱'), findsOneWidget);
    expect(find.text('创建'), findsOneWidget);

    await tester.tap(find.text('网络'));
    await tester.pumpAndSettle();
    expect(find.text('内置 Tailscale'), findsOneWidget);
    expect(find.text('使用内置 Tailscale'), findsOneWidget);

    binding.tailnetStatus = '{"ok":{"state":"unavailable"}}';
    await MdTailnet.instance.refresh();
    await tester.pump();
    expect(find.text('内置 Tailscale'), findsNothing);

    binding.vaultStatus = '{"error":"signed_out"}';
    await MdVault.instance.refresh();
    await tester.tap(find.text('安全'));
    await tester.pumpAndSettle();
    expect(find.text('端对端加密保险箱'), findsNothing);
  });

""" + anchor
    overlay.literal(test, "fallback settings visibility regression", anchor, visibility,
                    previous=visibility.replace(
                        'Scaffold(body: MdSettingsPage(initial: MdSettingsTab.security))',
                        'MdSettingsPage(initial: MdSettingsTab.security)'))


def patch_webrtc_close_drain(overlay):
    """The host ends a session with a CloseReason (「断开所有远控」: 已在同账号的其他
    设备上断开, no retry) and then closes. Over WebRTC the close could beat the
    data channel: the controller saw only 「Reset by the peer」, which retries,
    so its window reconnected instead of closing (log 2026-12-09). Before the
    host waits for the peer to close, everything written must be acknowledged."""
    webrtc = "libs/hbb_common/src/webrtc.rs"
    anchor = "    pub async fn close(&self) {\n        self.pc.close().await.ok();\n    }\n"
    overlay.literal(webrtc, "WebRTC stream can wait for its writes to be acknowledged", anchor,
                    "    /// MyDesk: wait (at most `limit`) until the peer has acknowledged\n"
                    "    /// everything written, so a final message survives the close after it.\n"
                    "    pub async fn drain(&self, limit: Duration) {\n"
                    "        let _ = timeout(limit, async {\n"
                    "            let Ok(dc) = self.detached_dc().await else {\n"
                    "                return;\n"
                    "            };\n"
                    "            while dc.buffered_amount() > 0 {\n"
                    "                tokio::time::sleep(Duration::from_millis(20)).await;\n"
                    "            }\n"
                    "        })\n"
                    "        .await;\n"
                    "    }\n\n" + anchor,
                    previous="    /// MyDesk: wait (at most `limit`) until the peer has acknowledged\n"
                    "    /// everything written, so a final message survives the close after it.\n"
                    "    pub async fn drain(&self, limit: Duration) {\n"
                    "        let Ok(dc) = self.detached_dc().await else {\n"
                    "            return;\n"
                    "        };\n"
                    "        let _ = timeout(limit, async {\n"
                    "            while dc.buffered_amount() > 0 {\n"
                    "                tokio::time::sleep(Duration::from_millis(20)).await;\n"
                    "            }\n"
                    "        })\n"
                    "        .await;\n"
                    "    }\n\n" + anchor)
    conn = "src/server/connection.rs"
    anchor = ("async fn wait_for_peer_close(stream: &mut Stream, timeout: Duration) {\n"
              "    let _ = time::timeout(timeout, async {\n")
    overlay.literal(conn, "Deliver the CloseReason before closing a WebRTC session", anchor,
                    "async fn wait_for_peer_close(stream: &mut Stream, timeout: Duration) {\n"
                    "    // MyDesk: the CloseReason first (custom/apply.py patch_webrtc_close_drain).\n"
                    "    if let Stream::WebRTC(webrtc) = &*stream {\n"
                    "        webrtc.drain(timeout).await;\n"
                    "    }\n"
                    "    let _ = time::timeout(timeout, async {\n")


def patch_resume_service_on_launch(overlay):
    """UU Remote: opening the main program is enough to be controllable
    (mdResumeServiceOnLaunch in flutter/lib/mydesk/settings/settings_model.dart)."""
    main = "flutter/lib/main.dart"
    imp = "import 'models/platform_model.dart';\n"
    overlay.literal(main, "Resume the service on launch import", imp,
                    "import 'package:flutter_hbb/mydesk/settings/settings_model.dart'"
                    " show mdResumeServiceOnLaunch; // MYDESK_UI\n" + imp)
    # Where the launch shows its window: not the hidden start at login
    # (md-tray/background, uni links), where an administrator prompt nobody
    # asked for would pop up.
    anchor = "  if (startService) {\n    gFFI.serverModel.startService();\n  }\n"
    overlay.literal(main, "Opening the app restarts a stopped service (old place)",
                    anchor, anchor, previous=anchor + "  mdResumeServiceOnLaunch(); // MYDESK_UI\n")
    anchor = ("      windowManager.show();\n      windowManager.focus();\n"
              "      // Move registration of active main window here to prevent from async visible check.\n")
    overlay.literal(main, "Opening the app restarts a stopped service", anchor,
                    anchor + "      mdResumeServiceOnLaunch(); // MYDESK_UI\n")


def patch_md_legacy_dialogs(overlay):
    """Upstream popups (password, 2FA, errors, confirms) use the MyDesk dialog chrome."""
    common = "flutter/lib/common.dart"
    imp = "import 'models/platform_model.dart';\n"
    overlay.literal(common, "MyDesk legacy dialog import", imp,
                    imp + "import 'package:flutter_hbb/mydesk/widgets/md_legacy_dialog.dart'; // MYDESK_UI\n")
    anchor = "      child: AlertDialog(\n          scrollable: true,"
    overlay.literal(common, "CustomAlertDialog uses the MyDesk dialog frame", anchor,
                    "      child: isDesktop\n"
                    "          ? MdLegacyDialog(\n"
                    "              title: title,\n"
                    "              content: content,\n"
                    "              actions: actions,\n"
                    "              contentBoxConstraints: contentBoxConstraints)\n"
                    "          : AlertDialog(\n          scrollable: true,")
    anchor = "  if (isDesktop || isWebDesktop) {\n    if (isOutline) {"
    overlay.literal(common, "dialogButton uses the MyDesk buttons", anchor,
                    "  if (isDesktop) {\n"
                    "    return mdLegacyButton(translate(text), onPressed, isOutline, buttonStyle);\n"
                    "  }\n" + anchor)
    # Upstream asks for 'No Displays', but the translation key is 'No displays'.
    overlay.literal("flutter/lib/models/model.dart", "No displays prompt uses the translated key",
                    "'Prompt', 'No Displays', ''", "'Prompt', 'No displays', ''")
    # The peer has no screen (headless Mac mini, lid closed, monitor off):
    # say what to do instead of a bare "no displays".
    overlay.literal("src/lang/cn.rs", "No displays explains the fix",
                    '("No displays", "没有显示器。")',
                    '("No displays", "对方电脑当前没有可用的显示器，无法显示画面。请接上显示器或 HDMI 显示器模拟器（欺骗器）后重新连接。")')
    overlay.literal("src/lang/tw.rs", "No displays explains the fix",
                    '("No displays", "沒有已連結的螢幕")',
                    '("No displays", "對方電腦目前沒有可用的顯示器，無法顯示畫面。請接上顯示器或 HDMI 顯示器模擬器（欺騙器）後重新連線。")')


def patch_display_names(overlay):
    """UU display tabs name the monitor model: 「显示屏 1 (VX2757-2K-PRO)」."""
    overlay.literal("libs/base/protos/message.proto", "DisplayInfo carries the monitor model",
                    "  Resolution original_resolution = 8;\n  double scale = 9;\n}",
                    "  Resolution original_resolution = 8;\n  double scale = 9;\n"
                    "  string md_friendly_name = 100;\n}")
    overlay.literal("src/lib.rs", "MyDesk display names module", "mod client;\n",
                    'mod client;\n#[path = "../custom/display_names.rs"]\nmod md_display_names;\n')
    overlay.literal("src/server/display_service.rs", "host reports each monitor's model",
                    "                name: display_name,\n                online: d.is_online(),",
                    "                md_friendly_name: crate::md_display_names::friendly_name(&display_name),\n"
                    "                name: display_name,\n                online: d.is_online(),")
    overlay.literal("src/flutter.rs", "displays JSON carries the monitor model",
                    "    fn make_displays_msg(displays: &Vec<DisplayInfo>) -> String {\n",
                    "    fn make_displays_msg(displays: &Vec<DisplayInfo>) -> String {\n"
                    "        let msg = Self::make_displays_msg_upstream(displays);\n"
                    "        crate::md_display_names::with_names(&msg, displays)\n"
                    "    }\n\n"
                    "    fn make_displays_msg_upstream(displays: &Vec<DisplayInfo>) -> String {\n")
    model = "flutter/lib/models/model.dart"
    overlay.literal(model, "Display keeps the monitor model",
                    "  bool cursorEmbedded = false;\n  int originalWidth",
                    "  bool cursorEmbedded = false;\n"
                    "  String friendlyName = ''; // MYDESK_UI: monitor model, '' on old hosts\n"
                    "  int originalWidth")
    overlay.literal(model, "parse the monitor model",
                    "    d.cursorEmbedded = evt['cursor_embedded'] == 1;\n",
                    "    d.cursorEmbedded = evt['cursor_embedded'] == 1;\n"
                    "    d.friendlyName = '${evt['friendly_name'] ?? ''}';\n")
    overlay.literal(model, "switching displays keeps the monitor model",
                    "    newDisplay._scale = _pi.scaleOfDisplay(display);\n",
                    "    newDisplay._scale = _pi.scaleOfDisplay(display);\n"
                    "    if (display >= 0 && display < _pi.displays.length) {\n"
                    "      newDisplay.friendlyName = _pi.displays[display].friendlyName;\n"
                    "    }\n")
    overlay.literal(model, "a renamed monitor counts as a display change",
                    "      other.cursorEmbedded == cursorEmbedded;\n",
                    "      other.cursorEmbedded == cursorEmbedded &&\n"
                    "      other.friendlyName == friendlyName;\n")


def patch_same_account(overlay):
    peer_proto = "libs/base/protos/message.proto"
    for name, legacy, https in (
        ("LoginRequest", "bytes same_account_grant", "bytes same_account_https_grant"),
        ("Hash", "bool same_account_supported", "bool same_account_https_supported"),
    ):
        anchor = f"message {name} {{"
        overlay.literal(peer_proto, f"{name} same-account negotiation", anchor,
                        f"{anchor}\n  {legacy} = 103;\n  {https} = 104;")

    anchor = "mod lan;"
    overlay.literal("src/lib.rs", "MyDesk same-account module", anchor,
                    'mod md_same_account {\n'
                    '    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/same_account.rs"));\n'
                    '}\n' + anchor)
    anchor = "async fn key_exchange(conn: &mut Stream, key: &str, log_on_success: bool)"
    overlay.literal("src/common.rs", "Reuse pinned hbbs key exchange for grants", anchor,
                    "pub(crate) " + anchor)

    mediator = "src/rendezvous_mediator.rs"
    for name, var, content in (
        ("PunchHole", "ph", "handle_punch_hole(ph, server)"),
        ("FetchLocalAddr", "fla", "handle_intranet(fla, server)"),
        ("RequestRelay", "rr", "handle_request_relay(rr, server)"),
    ):
        anchor = f"                    allow_err!(rz.{content}.await);"
        if name == "RequestRelay":
            hook = """                    if rr.relay_grant.is_empty() {
                        crate::md_same_account::remember(&rz.host, &rr.same_account_attestation);
                    }
"""
        else:
            hook = f"                    crate::md_same_account::remember(&rz.host, &{var}.same_account_attestation);\n"
        overlay.literal(mediator, f"Remember the target attestation from {name}", anchor, hook + anchor)

    client = "src/client.rs"
    grant_type = "crate::md_same_account::https::Grants"
    anchor = "            &'static str,\n        ),"
    overlay.literal(client, "Carry grants with the selected transport", anchor,
                    f"            &'static str,\n            {grant_type},\n        ),", count=3)
    anchor = "        let mut exchanged = false;\n        if carries_offer {"
    overlay.literal(client, "Use a pinned encrypted hbbs channel for same-account grants", anchor,
                    """        let mut exchanged = false;
        if crate::md_account_gate::configured(&rendezvous_server) {
            exchanged = crate::md_same_account::secure_hbbs(&mut socket, &key).await;
            if !exchanged {
                socket = connect_tcp(&*rendezvous_server, CONNECT_TIMEOUT).await?;
                my_addr = socket.local_addr();
            }
        }
        if carries_offer && !exchanged {""")
    anchor = "        let mut signed_id_pk = Vec::new();"
    overlay.literal(client, "Track the grant for this rendezvous attempt", anchor,
                    anchor + "\n        let mut same_account_grant = bytes::Bytes::new();")
    anchor = "                            peer_nat_type = ph.nat_type();"
    overlay.literal(client, "Read the grant from a successful punch response", anchor,
                    """                            same_account_grant = crate::md_same_account::received_grant(
                                &rendezvous_server, &socket, ph.same_account_grant.clone(),
                            );
""" + anchor)
    anchor = "                        crate::md_lan::RendezvousIdentity::record(identity, &peer, &key, &signed_id_pk, false);"
    overlay.literal(client, "Read the grant from a relay or WebRTC response", anchor,
                    anchor + """
                        same_account_grant = crate::md_same_account::received_grant(
                            &rendezvous_server, &socket, rr.same_account_grant.clone(),
                        );""")
    anchor = "                            (conn, direct, pk, kcp, typ),"
    overlay.literal(client, "Return the grant with the selected relay or WebRTC connection", anchor,
                    f"                            (conn, direct, pk, kcp, typ, {grant_type}::legacy(same_account_grant)),")
    anchor = "        Option<KcpStream>,\n        &'static str,\n    )> {"
    overlay.literal(client, "Return the grant through direct and fallback connection setup", anchor,
                    f"        Option<KcpStream>,\n        &'static str,\n        {grant_type},\n    )> {{")
    anchor = "        Ok((conn, direct, pk, kcp, typ))"
    overlay.literal(client, "Carry the active punch or relay grant", anchor,
                    f"        Ok((conn, direct, pk, kcp, typ, {grant_type}::legacy(same_account_grant)))")

    anchor = "                allow_tcp_punch,\n                &punch_type,"
    overlay.literal(client, "Share the HTTPS identity with punch and fallback handshakes", anchor,
                    "                identity,\n" + anchor)
    anchor = "        allow_tcp_punch: bool,\n        punch_type: &str,"
    overlay.literal(client, "Receive the HTTPS identity with the transport attempt", anchor,
                    "        identity: &tokio::sync::watch::Sender<crate::md_lan::RendezvousIdentity>,\n"
                    + anchor)
    for indent in (36, 20):
        pad = " " * indent
        anchor = f"\n{pad}!signed_id_pk.is_empty(),"
        overlay.literal(client, "Request a secure relay when HTTPS supplied the identity", anchor,
                        f"\n{pad}!signed_id_pk.is_empty()\n"
                        f"{pad}    || crate::md_lan::RendezvousIdentity::https_key(identity).await.is_some(),",
                        count=2 if indent == 20 else 1)
    for indent, key_and_stream in (
        (28, "&key,\n                            &mut conn,"),
        (36, "&key,\n                                    &mut relay_conn,"),
    ):
        pad = " " * indent
        anchor = pad + key_and_stream
        overlay.literal(client, "Use the HTTPS identity for a relay or WebRTC handshake", anchor,
                        anchor + f"\n{pad}Some(identity),")
    for args in ("peer_id, signed_id_pk.clone(), key, &mut conn",
                 "peer_id, signed_id_pk, key, &mut relay_conn",
                 'PEER_ID, signed_id_pk, &crate::encode64(rs_pk.0), &mut conn'):
        anchor = f"secure_connection({args})"
        identity = "None" if args.startswith("PEER_ID") else "Some(identity)"
        overlay.literal(client, "Supply the HTTPS identity lookup to the peer handshake", anchor,
                        f"secure_connection({args}, {identity})")
    anchor = "        conn: &mut Stream,\n    ) -> ResultType<Option<Vec<u8>>> {"
    overlay.literal(client, "Receive the HTTPS identity in the peer handshake", anchor,
                    "        conn: &mut Stream,\n"
                    "        identity: Option<&tokio::sync::watch::Sender<crate::md_lan::RendezvousIdentity>>,\n"
                    "    ) -> ResultType<Option<Vec<u8>>> {")
    anchor = "        let sign_pk = match sign_pk {"
    overlay.literal(client, "Use the HTTPS key when rendezvous has no signed identity", anchor,
                    """        if let (None, Some(identity)) = (sign_pk.as_ref(), identity) {
            if let Some(pk) = crate::md_lan::RendezvousIdentity::https_key(identity).await {
                sign_pk = Some(sign::PublicKey(pk));
                option_pk = Some(pk.to_vec());
            }
        }
""" + anchor)
    anchor = "            if !key.is_empty() && (!token.is_empty() || !switch_code.is_empty()) {\n                secure_tcp(&mut socket, key).await?;\n            }"
    overlay.literal(client, "Use a pinned encrypted hbbs channel on relay retries", anchor,
                    """            let mut exchanged = false;
            if crate::md_account_gate::configured(rendezvous_server) {
                exchanged = crate::md_same_account::secure_hbbs(&mut socket, key).await;
                if !exchanged {
                    socket = connect_tcp(rendezvous_server, CONNECT_TIMEOUT).await?;
                }
            }
            if !exchanged && !key.is_empty() && (!token.is_empty() || !switch_code.is_empty()) {
                secure_tcp(&mut socket, key).await?;
            }""")
    anchor = "                    succeed = true;"
    overlay.literal(client, "Replace the punch grant with the fresh relay grant", anchor,
                    """                    *same_account_grant = crate::md_same_account::received_grant(
                        rendezvous_server, &socket, rs.same_account_grant,
                    );
""" + anchor)
    anchor = "    let is_terminal_admin = lc.read().unwrap().is_terminal_admin;"
    overlay.literal(client, "Defer the password prompt while trying a same-account grant", anchor,
                    "    let trying_same_account = trust.same_account_grant.prepare(peer, &hash);\n" + anchor)
    anchor = '        if request_approval {\n            interface.msgbox("terminal-admin-login-request-approval", "", "", "");'
    overlay.literal(client, "Keep OS credential entry for same-account admin terminal sessions", anchor,
                    '''        if trying_same_account {
            interface.msgbox("terminal-admin-login", "", "", "");
        } else if request_approval {
            interface.msgbox("terminal-admin-login-request-approval", "", "", "");''')
    anchor = '''        if !request_approval {
            interface.msgbox("input-password", "Password Required", "", "");'''
    overlay.literal(client, "Skip the password dialog while an attestation is being tried", anchor,
                    anchor.replace("!request_approval", "!request_approval && !trying_same_account"))
    anchor = '''    if request_approval {
        interface.msgbox(
            "wait-remote-accept-nook",'''
    overlay.literal(client, "Skip the manual-approval dialog while an attestation is being tried", anchor,
                    anchor.replace("if request_approval", "if request_approval && !trying_same_account"))
    anchor = '''    let msg_out = trust.login(msg_out).await?;
    peer.send(&msg_out).await'''
    overlay.literal(client, "Present each grant once on its encrypted peer connection", anchor,
                    '''    let mut msg_out = trust.login(msg_out).await?;
    trust.same_account_grant.present(peer, &lc.read().unwrap().hash, msg_out.mut_login_request());
    peer.send(&msg_out).await''')
    anchor = "    if err == LOGIN_MSG_PASSWORD_EMPTY {"
    overlay.literal(client, "Resume the usual prompt if same-account authentication fails", anchor,
                    '''    if err == crate::md_same_account::FALLBACK {
        let (request_approval, terminal_admin) = {
            let login = lc.read().unwrap();
            (login.skips_saved_password(), login.is_terminal_admin && login.conn_type == ConnType::TERMINAL)
        };
        if terminal_admin {
            let prompt = if request_approval {
                "terminal-admin-login-request-approval"
            } else {
                "terminal-admin-login-password"
            };
            interface.msgbox(prompt, "", "", "");
        } else if request_approval {
            interface.msgbox(
                "wait-remote-accept-nook", "Prompt",
                "Please wait for the remote side to accept your session request...", "",
            );
        } else {
            interface.msgbox("input-password", "Password Required", "", "");
        }
        true
    } else if err == LOGIN_MSG_PASSWORD_EMPTY {''')

    anchor = "pub struct Session {\n    credentials: Option<Credentials>,"
    overlay.literal("src/trusted_devices/client.rs", "Keep the grant with the peer authentication state",
                    anchor, anchor + f"\n    pub(crate) same_account_grant: {grant_type},\n"
                    "    unsecured_address: bool,",
                    previous=anchor + f"\n    pub(crate) same_account_grant: {grant_type},")
    io_loop = "src/client/io_loop.rs"
    anchor = "Ok(((mut peer, direct, pk, kcp, stream_type), (feedback, rendezvous_server)))"
    overlay.literal(io_loop, "Read the grant attached to the selected peer connection",
                    anchor, anchor.replace("stream_type)", "stream_type, same_account_grant)"))
    anchor = "                        self.trusted_device = trust;"
    overlay.literal(io_loop, "Keep the grant in the current authentication round", anchor,
                    anchor + "\n                        self.trusted_device.same_account_grant = same_account_grant;")
    anchor = "        &interface.get_lch().read().unwrap(), stream.is_secured(), pk.as_deref())?;"
    overlay.literal("src/port_forward.rs", "Keep separate grants for forwarding connections", anchor,
                    anchor + "\n    trust.same_account_grant = same_account_grant;", count=2)

    controlled = "src/server/connection.rs"
    anchor = "    SwitchSides = 4,"
    overlay.literal(controlled, "Record same-account as a distinct audit authentication method", anchor,
                    anchor + "\n    SameAccount = 5,")
    anchor = "        msg_out.set_hash(self.hash.clone());"
    overlay.literal(controlled, "Advertise grant support on secured sessions when enabled", anchor,
                    "        self.hash.same_account_supported = crate::md_same_account::supported(&self.stream);\n"
                    "        self.hash.same_account_https_supported = self.hash.same_account_supported;\n"
                    + anchor)
    anchor = "        if let Some(message::Union::LoginRequest(lr)) = msg.union {"
    overlay.literal(controlled, "Keep grants out of retained login metadata", anchor,
                    """        if let Some(message::Union::LoginRequest(mut lr)) = msg.union {
            let grant = std::mem::take(&mut lr.same_account_grant);
            let https_grant = std::mem::take(&mut lr.same_account_https_grant);""")
    anchor = "            if (password::approve_mode() == ApproveMode::Click && !allow_logon_screen_password)"
    overlay.literal(controlled, "Accept a verified grant before password and manual approval", anchor,
                    """            if let Some(_same_account_token) = crate::md_same_account::https::consume(&self.stream, &https_grant, &lr.my_id)
                .or_else(|| crate::md_same_account::consume(&self.stream, &grant))
            {
                let (failure, allowed) = self.check_failure(0).await;
                if !allowed {
                    return true;
                }
                self.update_failure_with_scope(failure, true, 0, FailureScope::Default);
                self.set_conn_audit_primary_auth(ConnAuditPrimaryAuth::SameAccount);
                #[cfg(all(feature = "flutter", any(target_os = "linux", target_os = "macos", target_os = "windows")))]
                {
                    self.mydesk_same_account_token = Some(_same_account_token);
                }
                if !self.send_logon_response_and_keep_alive().await {
                    return false;
                }
                if self.authorized {
                    self.try_start_cm(lr.my_id, lr.my_name, true);
                }
            } else if (password::approve_mode() == ApproveMode::Click && !allow_logon_screen_password)""")
    anchor = "            } else if lr.password.is_empty() {"
    overlay.literal(controlled, "Restore the controller prompt when an attempted grant fails", anchor,
                    anchor + """
                if (self.hash.same_account_supported && crate::md_same_account::valid_nonce(&grant))
                    || (self.hash.same_account_https_supported && !https_grant.is_empty())
                {
                    self.send_login_error(crate::md_same_account::FALLBACK).await;
                }""")
    anchor = "        self.authorized = true;"
    overlay.literal(controlled, "Log same-account admission after all checks succeed", anchor,
                    anchor + """
        log::info!(
            "#{} Session admitted (same-account: {})",
            self.inner.id(),
            self.conn_audit_primary_auth == ConnAuditPrimaryAuth::SameAccount,
        );""")


def patch_same_account_cm(overlay):
    desktop = '#[cfg(all(feature = "flutter", any(target_os = "macos", target_os = "windows")))]'
    ipc = "src/ipc.rs"
    anchor = "        from_switch: bool,\n    },\n    ChatMessage {"
    overlay.literal(ipc, "Carry CM window policy over local IPC", anchor,
                    f"        {desktop}\n"
                    "        #[serde(default)]\n"
                    "        suppress_cm_window: bool,\n" + anchor)

    host = "src/server/connection.rs"
    anchor = "            from_switch: self.from_switch,\n        });"
    overlay.literal(host, "Suppress CM for admitted same-account remote control", anchor,
                    f"            {desktop}\n"
                    "            suppress_cm_window: authorized,\n"
                    + anchor,
                    previous=f"            {desktop}\n"
                    "            suppress_cm_window: authorized\n"
                    "                && self.is_authed_remote_conn()\n"
                    "                && self.conn_audit_primary_auth == ConnAuditPrimaryAuth::SameAccount,\n"
                    + anchor)

    cm = "src/ui_cm_interface.rs"
    for anchor, field in (
        ("    pub from_switch: bool,", "pub suppress_cm_window: bool,"),
        ("        from_switch: bool,", "suppress_cm_window: bool,"),
        ("            from_switch,", "suppress_cm_window,"),
    ):
        # Include the following line to distinguish the desktop constructor
        # from the Android destructuring and call.
        if field == "suppress_cm_window,":
            anchor += '\n            #[cfg(not(any(target_os = "ios")))]'
        indent = " " * (len(anchor) - len(anchor.lstrip()))
        overlay.literal(cm, "Keep CM window policy with the IPC client", anchor,
                        f"{indent}{desktop}\n{indent}{field}\n" + anchor)
    anchor = "privacy_mode, from_switch} => {"
    overlay.literal(cm, "Read CM window policy on desktop", anchor,
                    f"privacy_mode, from_switch,\n                                    {desktop}\n"
                    "                                    suppress_cm_window} => {")
    anchor = "privacy_mode, from_switch, self.tx.clone());"
    overlay.literal(cm, "Store CM window policy on desktop", anchor,
                    f"privacy_mode, from_switch,\n                                        {desktop}\n"
                    "                                        suppress_cm_window, self.tx.clone());")

    main = "flutter/lib/main.dart"
    anchor = """  if (hide) {
    await hideCmWindow(isStartup: true);"""
    overlay.literal(main, "Keep CM hidden until a presentable client is known", anchor,
                    """  if (hide ||
      ((isMacOS || isWindows) && !gFFI.serverModel.hasCmWindowClients)) {
    await hideCmWindow(isStartup: true);""")
    anchor = """        size: kConnectionManagerWindowSizeClosedChat);
    windowManager.setOpacity(0);"""
    overlay.literal(main, "Keep the usual stacking policy when CM starts hidden", anchor,
                    """        size: kConnectionManagerWindowSizeClosedChat,
        alwaysOnTop: (isMacOS || isWindows) && !gFFI.serverModel.hideCm);
    await windowManager.setOpacity(0);""")

    model = "flutter/lib/models/server_model.dart"
    anchor = "  List<Client> get clients => _clients;"
    overlay.literal(model, "Track which CM clients can show the window", anchor,
                    anchor + "\n\n  bool get hasCmWindowClients =>\n"
                    "      _clients.any((client) => !client.suppressCmWindow);")
    anchor = """          if (_clients.isEmpty) {
            hideCmWindow();"""
    overlay.literal(model, "Retire CM after its last hidden client disconnects", anchor,
                    """          if (_clients.isEmpty ||
              _clients.every((c) => c.suppressCmWindow && c.disconnected)) {
            hideCmWindow();""")
    anchor = "            if (!hideCm) showCmWindow();"
    overlay.literal(model, "Keep CM hidden while only suppressed clients are present", anchor,
                    """            if (!hasCmWindowClients) {
              hideCmWindow();
            } else if (!hideCm) {
              showCmWindow();
            }""")
    anchor = """      if (_clients.isEmpty) {
        hideCmWindow();"""
    overlay.literal(model, "Apply CM window policy when reloading clients", anchor,
                    """      if (!hasCmWindowClients) {
        hideCmWindow();""")
    anchor = "          _clients[index].authorized = true;"
    overlay.literal(model, "Use the admitted client's CM window policy", anchor,
                    anchor + "\n          _clients[index].suppressCmWindow = client.suppressCmWindow;")
    anchor = """      if (desktopType == DesktopType.cm && !hideCm) {
        showCmWindow();
      }"""
    overlay.literal(model, "Only present CM for eligible arrivals", anchor,
                    """      if (desktopType == DesktopType.cm) {
        if (!hasCmWindowClients) {
          hideCmWindow();
        } else if (!hideCm && !client.suppressCmWindow) {
          showCmWindow();
        }
      }""")
    anchor = """    Future.delayed(Duration.zero, () async {
      if (!hideCm) windowOnTop(null);
    });
    // Only do the hidden task when on Desktop.
    if (client.authorized && isDesktop) {"""
    overlay.literal(model, "Skip foreground and minimize tasks for suppressed CM clients", anchor,
                    """    if (!client.suppressCmWindow) {
      Future.delayed(Duration.zero, () async {
        if (!hideCm &&
            (desktopType != DesktopType.cm || hasCmWindowClients)) {
          windowOnTop(null);
        }
      });
    }
    // Only do the hidden task when on Desktop.
    if (client.authorized && isDesktop && !client.suppressCmWindow) {""")
    anchor = "        if (!hideCm) windowManager.minimize();"
    overlay.literal(model, "Leave a hidden-only CM alone when the minimize timer fires", anchor,
                    "        if (!hideCm && (desktopType != DesktopType.cm || hasCmWindowClients)) {\n"
                    "          windowManager.minimize();\n"
                    "        }")
    anchor = "      if (desktopType == DesktopType.cm && _clients.isEmpty) {"
    overlay.literal(model, "Hide CM when its last visible client is removed", anchor,
                    "      if (desktopType == DesktopType.cm && !hasCmWindowClients) {")
    anchor = """            // Has incoming phone call, let's set the window on top.
            Future.delayed"""
    overlay.literal(model, "Keep hidden CM clients from raising voice-call UI",
                    "          } else {\n" + anchor,
                    "          } else if (!client.suppressCmWindow) {\n" + anchor)
    for anchor, addition in (
        ("  bool fromSwitch = false;", "  bool suppressCmWindow = false;"),
        ("    fromSwitch = json['from_switch'];",
         "    suppressCmWindow = json['suppress_cm_window'] == true;"),
    ):
        overlay.literal(model, "Read CM window policy from client snapshots", anchor,
                        anchor + "\n" + addition)

    chat = "flutter/lib/models/chat_model.dart"
    anchor = """    if (text.isEmpty) return;
    if (desktopType == DesktopType.cm) {"""
    overlay.literal(chat, "Receive chat without raising a hidden CM client", anchor,
                    """    if (text.isEmpty) return;
    final suppressCmWindow = desktopType == DesktopType.cm &&
        session.serverModel.clients.any((c) => c.id == id && c.suppressCmWindow);
    if (desktopType == DesktopType.cm && !suppressCmWindow) {""")
    anchor = """      if (isDesktop) {
        windowOnTop(null);
        // disable auto jumpTo"""
    overlay.literal(chat, "Keep CM chat from taking focus for suppressed clients", anchor,
                    """      if (isDesktop) {
        if (!suppressCmWindow) windowOnTop(null);
        // disable auto jumpTo""")


def patch_ip_direct(overlay):
    previous = """        // to-do: remember the port for each peer, so that we can retry easier
        if hbb_common::is_ip_str(peer) {
            return Ok((
                (
                    connect_tcp_local(check_port(peer, RELAY_PORT + 1), None, CONNECT_TIMEOUT)
                        .await?,
                    true,
                    None,
                    None,
                    "TCP",
                    Default::default(),
                ),
                (0, "".to_owned()),
                false,
            ));
        }
        // Allow connect to {domain}:{port}
        if hbb_common::is_domain_port_str(peer) {
            return Ok((
                (
                    connect_tcp_local(peer, None, CONNECT_TIMEOUT).await?,
                    true,
                    None,
                    None,
                    "TCP",
                    Default::default(),
                ),
                (0, "".to_owned()),
                false,
            ));
        }

"""
    draft = """        if let Some(target) = crate::md_lan::typed_target(peer) {
            return crate::md_lan::dial_address(&target, key).await;
        }

"""
    overlay.literal('src/client.rs', 'Prefer the signed LAN handshake for typed addresses',
                    previous.replace('                    Default::default(),\n', ''),
                    """        if let Some(result) = crate::md_lan::dial_address(peer, key).await {
            return result;
        }

""", previous=(
                        previous if previous in overlay.read('src/client.rs').decode().replace('\r\n', '\n')
                        else draft
                    ))
    anchor = """                    send_switch_login_request(lc.clone(), peer, uuid).await;"""
    overlay.literal('src/client.rs', 'Keep direct-address HWID out of switch-back login', anchor,
                    """                    send_switch_login_request(lc.clone(), trust, peer, uuid).await;""")
    overlay.literal('src/client.rs', 'Sanitize the switch-back login request',
                    """async fn send_switch_login_request(
    lc: Arc<RwLock<LoginConfigHandler>>,
    peer: &mut Stream,
    uuid: Uuid,
) {
    let mut msg_out = Message::new();
    msg_out.set_switch_sides_response(SwitchSidesResponse {
        uuid: Bytes::from(uuid.as_bytes().to_vec()),
        lr: hbb_common::protobuf::MessageField::some(
            lc.read()
                .unwrap()
                .create_login_msg("".to_owned(), "".to_owned(), vec![])
                .login_request()
                .to_owned(),
        ),
        ..Default::default()
    });""",
                    """async fn send_switch_login_request(
    lc: Arc<RwLock<LoginConfigHandler>>,
    trust: &crate::trusted_devices::client::Session,
    peer: &mut Stream,
    uuid: Uuid,
) {
    let mut login = lc
        .read()
        .unwrap()
        .create_login_msg(String::new(), String::new(), Vec::new());
    trust.clear_direct_hwid(login.mut_login_request());
    let mut msg_out = Message::new();
    msg_out.set_switch_sides_response(SwitchSidesResponse {
        uuid: Bytes::from(uuid.as_bytes().to_vec()),
        lr: hbb_common::protobuf::MessageField::some(login.take_login_request()),
        ..Default::default()
    });""")
    overlay.literal('libs/base/protos/message.proto', 'Advertise the LAN signing key alongside the existing signature',
                    'message SignedId { bytes id = 1; }',
                    'message SignedId { bytes id = 1; bytes lan_public_key = 100; }')
    overlay.literal('src/server.rs', 'Advertise the host key only in the LAN greeting',
                    """        msg_out.set_signed_id(SignedId {
            id: sign::sign(""",
                    """        msg_out.set_signed_id(SignedId {
            lan_public_key: if lan { pk.into() } else { Default::default() },
            id: sign::sign(""")
    overlay.literal('libs/base/src/config/keys.rs', 'Define the off-link access option',
                    'pub const OPTION_DIRECT_ACCESS_PORT: &str = "direct-access-port";',
                    """pub const OPTION_DIRECT_ACCESS_PORT: &str = "direct-access-port";
pub const OPTION_MD_IP_DIRECT: &str = "md-ip-direct";""")
    overlay.literal('src/ipc.rs', 'Expose the active LAN listener address information',
                    '                } else if name == "fingerprint" {',
                    """                } else if name == crate::md_lan::IP_DIRECT_INFO {
                    value = Some(crate::md_lan::ip_direct_info());
                } else if name == "fingerprint" {""")
    overlay.literal('src/flutter_ffi.rs', 'Read the in-process Android LAN listener information',
                    'pub fn cm_get_config(name: String) -> String {',
                    """pub fn cm_get_config(name: String) -> String {
    #[cfg(target_os = "android")]
    if name == crate::md_lan::IP_DIRECT_INFO {
        return crate::md_lan::ip_direct_info();
    }""")
    overlay.literal('src/client/io_loop.rs', 'Keep an unverified address key out of trusted-device login',
                    """                self.handler
                    .connection_round_state
                    .lock()""",
                    """                let (pk, unverified_key) = crate::md_lan::split_peer_key(stream_type, pk);
                self.handler
                    .connection_round_state
                    .lock()""")
    overlay.literal('src/port_forward.rs', 'Keep an unverified address key out of forwarding authentication',
                    '    let mut trust = crate::trusted_devices::client::Session::new(',
                    """    let (pk, unverified_key) = crate::md_lan::split_peer_key(stream_type, pk);
    let mut trust = crate::trusted_devices::client::Session::new(""", count=2)
    overlay.literal('src/server/connection.rs', 'Accept scoped IPv6 and DNS addresses for encrypted login',
                    """            if !crate::common::is_direct_ip_access(&lr.username) && lr.username != Config::get_id()
            {""",
                    """            if !crate::common::is_direct_ip_access(&lr.username)
                && lr.username != Config::get_id()
                && !(self.stream.is_secured() && crate::md_lan::typed_target(&lr.username).is_some())
            {""")
    trusted = 'src/trusted_devices/client.rs'
    draft = """        if !secured && crate::common::is_direct_ip_access(login.get_id()) {
            return Ok(Self {
                credentials: Some(Credentials::direct_ip(login.get_id())),
                ..Default::default()
            });
        }"""
    overlay.literal(trusted, 'Require a verified secure address for trusted-device credentials',
                    draft.replace('!secured && ', ''),
                    draft.replace('credentials: Some(Credentials::direct_ip(login.get_id())),',
                                  'unsecured_address: true,'), previous=draft)
    anchor = """    fn direct_ip(peer_id: &str) -> Self {
        Self {
            peer_id: peer_id.to_owned(),
            issuer: Issuer {
                namespace: format!("direct-ip:{peer_id}"),
                public_key: None,
            },
        }
    }

    pub fn new(peer_id: String, namespace: String, public_key: &[u8]) -> ResultType<Self> {"""
    overlay.literal(trusted, 'Remove the unsecured direct-address credential issuer',
                    anchor, anchor[anchor.index('    pub fn new('):])
    anchor = "use base::message_proto::{login_response, message, LoginResponse, Message};"
    overlay.literal(trusted, 'Import the direct-address login request type', anchor,
                    anchor.replace('LoginResponse', 'LoginRequest, LoginResponse'))
    anchor = """    pub async fn login(&mut self, mut message: Message) -> ResultType<Message> {"""
    overlay.literal(trusted, 'Strip the saved HWID from unsecured direct-address login', anchor,
                    """    pub(crate) fn clear_direct_hwid(&self, request: &mut LoginRequest) {
        if self.unsecured_address {
            request.hwid.clear();
        }
    }

    pub async fn login(&mut self, mut message: Message) -> ResultType<Message> {
        if let Some(message::Union::LoginRequest(request)) = message.union.as_mut() {
            self.clear_direct_hwid(request);
        }""")


def patch_auto_unlock(overlay):
    proto = "libs/base/protos/message.proto"
    anchor = "message Misc {"
    overlay.literal(proto, "Define the controlled desktop lock states", anchor, """enum ScreenLockState {
  Unknown = 0;
  Unlocked = 1;
  Locked = 2;
}

""" + anchor)
    anchor = "    uint64 request_cursor_data = 39;"
    lock_state = anchor + """
    // Reporting this state advertises locally guarded OsLogin on the peer stream.
    ScreenLockState screen_lock_state = 40;"""
    overlay.literal(proto, "Report desktop lock state on the peer stream", anchor,
                    lock_state + """
    // MyDesk: files the controlled side offers to the controller (JSON).
    string md_file_offer = 41;""", previous=lock_state)

    anchor = "mod trusted_devices;"
    overlay.literal("src/lib.rs", "Include the MyDesk auto-unlock state machine", anchor,
                    anchor + """
mod md_auto_unlock {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/auto_unlock.rs"));
}""")
    anchor = "    RejectInsecureConnection,"
    overlay.literal("src/client.rs", "Queue a guarded manual unlock", anchor,
                    anchor + "\n    MdAutoUnlock(Option<String>),")

    session = "src/ui_session_interface.rs"
    anchor = "    pub audit_guid: Arc<Mutex<String>>,"
    overlay.literal(session, "Keep unlock state with the shared session", anchor,
                    anchor + "\n    pub(crate) md_auto_unlock: Arc<Mutex<crate::md_auto_unlock::Session>>,")
    anchor = "pub trait InvokeUiSession: Send + Sync + Clone + 'static + Sized + Default {"
    overlay.literal(session, "Expose credential-free unlock state to the UI", anchor,
                    anchor + "\n    fn md_auto_unlock_changed(&self, _state: &str) {}")
    overlay.literal(session, "Replace unconditional legacy auto-login with lock-state negotiation",
                    """                self.try_change_init_resolution(pi.current_display);
                let p = self.lc.read().unwrap().should_auto_login();
                if !p.is_empty() {
                    crate::client::auto_login(p, &pi, self.clone());
                }""", "                self.try_change_init_resolution(pi.current_display);")
    overlay.literal(session, "Keep the existing OS-password action on the guarded path",
                    """    pub fn input_os_password(&self, pass: String, activate: bool) {
        input_os_password(pass, activate, self.clone());
    }""", """    pub fn input_os_password(&self, pass: String, _activate: bool) {
        self.send(Data::MdAutoUnlock((!pass.is_empty()).then_some(pass)));
    }""")
    overlay.literal(session, "Drop the raw-key password import",
                    "    input_os_password, send_mouse,", "    send_mouse,")

    client = "src/client/io_loop.rs"
    anchor = "    peer_info: ParsedPeerInfo,"
    overlay.literal(client, "Track verified peer identity on the current connection round", anchor,
                    anchor + "\n    md_unlock_verified_peer: bool,")
    anchor = "            peer_info: Default::default(),"
    overlay.literal(client, "Start each round without a verified peer identity", anchor,
                    anchor + "\n            md_unlock_verified_peer: false,")
    anchor = "                let is_secured = peer.is_secured();"
    overlay.literal(client, "Require peer identity and encryption before sending a password", anchor,
                    anchor + "\n                self.md_unlock_verified_peer = is_secured && pk.is_some();")
    anchor = "impl<T: InvokeUiSession> Remote<T> {"
    overlay.literal(client, "Include the controller-side lock report handler", anchor,
                    '''mod md_auto_unlock_client {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/auto_unlock_client.rs"));
}

''' + anchor)
    anchor = "                        _ = status_timer.tick() => {"
    overlay.literal(client, "Expire unlock attempts from the session timer", anchor,
                    anchor + """
                            self.handler.md_auto_unlock.lock().unwrap().expire(Instant::now());
                            self.md_publish_unlock_state(self.md_can_unlock(&peer));""")
    anchor = "            .set_disconnected(round);"
    overlay.literal(client, "Reset peer lock state when the current connection ends", anchor,
                    anchor + """

        if _set_disconnected_ok {
            self.handler.md_auto_unlock.lock().unwrap().disconnect();
            self.md_publish_unlock_state(false);
        }""")
    anchor = "            Data::Login((os_username, os_password, password, remember)) => {"
    overlay.literal(client, "Dispatch a manual unlock on the live session stream", anchor,
                    """            Data::MdAutoUnlock(password) => self.md_attempt_unlock(peer, password).await,
""" + anchor)
    anchor = "                    Some(misc::Union::AudioFormat(f)) => {"
    overlay.literal(client, "Handle lock-state notifications after peer authentication", anchor,
                    """                    Some(misc::Union::ScreenLockState(screen)) => {
                        self.md_handle_screen_lock(peer, screen.enum_value_or_default()).await;
                    }
""" + anchor)

    connection = "src/server/connection.rs"
    anchor = "    disable_keyboard: bool,"
    overlay.literal(connection, "Remember the last lock report per connection", anchor,
                    anchor + """
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    md_last_lock_report: Option<ScreenLockState>,""")
    anchor = "            disable_keyboard: false,"
    overlay.literal(connection, "Send the first lock report even if the state is unknown", anchor,
                    anchor + """
            #[cfg(any(target_os = "windows", target_os = "macos"))]
            md_last_lock_report: None,""")
    anchor = "                _ = second_timer.tick() => {"
    overlay.literal(connection, "Report lock changes from the existing second timer", anchor,
                    anchor + """
                    #[cfg(any(target_os = "windows", target_os = "macos"))]
                    conn.md_report_screen_lock().await;""")
    anchor = "        true\n    }\n\n    fn try_sub_camera_displays(&mut self) {"
    overlay.literal(connection, "Report the initial lock state after sending peer info and permissions", anchor,
                    '''        #[cfg(any(target_os = "windows", target_os = "macos"))]
        self.md_report_screen_lock().await;
''' + anchor)
    anchor = "    async fn send_login_error<T: std::string::ToString>"
    overlay.literal(connection, "Report lock status only to authorized encrypted desktop sessions", anchor,
                    """    #[cfg(any(target_os = "windows", target_os = "macos"))]
    async fn md_report_screen_lock(&mut self) {
        if !self.stream.is_secured() || !self.is_authed_remote_conn() {
            return;
        }
        let screen = match tokio::task::spawn_blocking(crate::platform::screen_lock_status).await {
            Ok(Some(true)) => ScreenLockState::Locked,
            Ok(Some(false)) => ScreenLockState::Unlocked,
            _ => ScreenLockState::Unknown,
        };
        if self.md_last_lock_report != Some(screen) {
            let mut misc = Misc::new();
            misc.set_screen_lock_state(screen);
            let mut msg = Message::new();
            msg.set_misc(misc);
            if self.stream.send(&msg).await.is_ok() {
                self.md_last_lock_report = Some(screen);
            }
        }
    }

""" + anchor)
    overlay.literal(connection, "Submit OsLogin inside the native lock UI without forwarding keys",
                    """    // Auto Login: the password and Return the client would otherwise type itself, typed only if a
    // check right before finds the logon or lock screen.
    #[cfg(any(target_os = "windows", target_os = "macos"))]
    async fn type_auto_login_password(&self, password: String) {
        // A peer can send this at any rate, hence the throttled logs.
        let at_logon_screen = tokio::task::spawn_blocking(crate::platform::is_logon_screen)
            .await
            .unwrap_or_else(|e| {
                hbb_common::throttled_log!(
                    Duration::from_secs(60),
                    error,
                    "Failed to check the logon screen: {}",
                    e
                );
                false
            });
        if !at_logon_screen {
            hbb_common::throttled_log!(
                Duration::from_secs(60),
                info,
                "Auto login dropped, not at the logon or lock screen"
            );
            return;
        }
        let mut key_event = KeyEvent::new();
        key_event.mode = KeyboardMode::Legacy.into();
        key_event.press = true;
        key_event.set_seq(password);
        self.input_key(key_event.clone(), false);
        key_event.set_control_key(ControlKey::Return);
        CLICK_TIME.store(get_time(), Ordering::SeqCst);
        MOUSE_MOVE_TIME.store(get_time(), Ordering::SeqCst);
        self.input_key(key_event, true);
    }""", """    #[cfg(any(target_os = "windows", target_os = "macos"))]
    async fn type_auto_login_password(&self, password: String) {
        if !self.stream.is_secured() || !self.is_authed_remote_conn()
            || !self.peer_keyboard_enabled() || password.is_empty()
            || password.chars().any(char::is_control) || password.len() > 1024
        {
            return;
        }
        if crate::md_auto_unlock::submit_password(password).await {
            CLICK_TIME.store(get_time(), Ordering::SeqCst);
            MOUSE_MOVE_TIME.store(get_time(), Ordering::SeqCst);
        }
    }""")

    overlay.literal("Cargo.toml", "Enable process-targeted Core Graphics events",
                    'core-graphics = "0.22"',
                    'core-graphics = { version = "0.22", features = ["elcapitan"] }')
    mac = "src/platform/macos.rs"
    overlay.literal(mac, "Reuse macOS lock detection and distinguish missing status",
                    """pub fn is_locked() -> bool {
    match std::process::Command::new("ioreg")""",
                    """pub fn is_locked() -> bool {
    screen_lock_status() == Some(true)
}

pub(crate) fn screen_lock_status() -> Option<bool> {
    match std::process::Command::new("/usr/sbin/ioreg")""")
    anchor = """            output_str.contains("\\\"CGSSessionScreenIsLocked\\\"=Yes")
                || output_str.contains("\\\"CGSSessionScreenIsLocked\\\"=true")"""
    overlay.literal(mac, "Treat a failed lock-state query as unknown", anchor,
                    """            output.status.success().then(|| {
                output_str.contains("\\\"CGSSessionScreenIsLocked\\\"=Yes")
                    || output_str.contains("\\\"CGSSessionScreenIsLocked\\\"=true")
            })""")
    overlay.literal(mac, "Keep errors separate from an unlocked desktop",
                    """            log::error!("Failed to query ioreg for the lock state: {}", e);
            false""",
                    """            hbb_common::throttled_log!(
                std::time::Duration::from_secs(60),
                error,
                "Failed to query ioreg for the lock state: {}",
                e
            );
            None""")
    anchor = "pub fn is_logon_screen() -> bool {"
    overlay.literal(mac, "Attach targeted loginwindow input", anchor,
                    """mod md_auto_unlock {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/auto_unlock_macos.rs"));
}
pub(crate) use md_auto_unlock::type_lock_screen_password;

""" + anchor)
    windows = "src/platform/windows.rs"
    overlay.literal(windows, "Attach Winlogon desktop input and the WTS lock check", anchor,
                    """mod md_auto_unlock {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/auto_unlock_windows.rs"));
}
pub(crate) use md_auto_unlock::{screen_lock_status, type_lock_screen_password};

""" + anchor)
    overlay.literal("src/server/input_service.rs", "Reuse the installed Windows SAS service",
                    "async fn send_sas() -> ResultType<()> {",
                    "pub(crate) async fn send_sas() -> ResultType<()> {")

    patch_auto_unlock_storage(overlay)
    patch_auto_unlock_flutter(overlay)


def patch_auto_unlock_storage(overlay):
    anchor = "    pub fn get_trusted_device_v2(id: &str) -> crate::ResultType<String> {"
    overlay.literal(CONFIG, "Expose a strict OS-password accessor and atomic option update", anchor,
                    """    pub fn mydesk_os_password(id: &str) -> crate::ResultType<String> {
        let config: Self = try_load_path(Self::path(id))?;
        let Some(value) = config.options.get("os-password") else {
            return Ok(String::new());
        };
        let (password, encrypted, _) = decrypt_str_or_original(value, PASSWORD_ENC_VERSION);
        if encrypted || value.is_empty() {
            Ok(password)
        } else {
            Err(anyhow!("Could not decrypt the OS password"))
        }
    }

    pub fn set_mydesk_os_password(id: &str, password: &str) -> crate::ResultType<()> {
        if id.is_empty() || password.chars().any(char::is_control) || password.len() > 1024 {
            return Err(anyhow!("Invalid OS password or peer ID"));
        }
        let encrypted = if password.is_empty() {
            None
        } else {
            let bytes = crate::password_security::symmetric_crypt(password.as_bytes(), true)
                .map_err(|_| anyhow!("Could not encrypt the OS password"))?;
            Some(PASSWORD_ENC_VERSION.to_owned() + &base64::encode(bytes, base64::Variant::Original))
        };
        let _lock = PEER_CONFIG_WRITE_LOCK.lock().unwrap();
        let mut config: Self = try_load_path(Self::path(id))?;
        if let Some(value) = encrypted {
            config.options.insert("os-password".to_owned(), value);
        } else {
            config.options.remove("os-password");
        }
        store_path(Self::path(id), config)?;
        NEW_STORED_PEER_CONFIG.lock().unwrap().insert(id.to_owned());
        Ok(())
    }

""" + anchor)
    overlay.literal(CONFIG, "Leave the stored OS password in charge of concurrent config writes",
                    """        config.trusted_device_v2 = match try_load_path_for_store::<Self>(Self::path(id)) {
            Ok(stored) => stored.trusted_device_v2,""",
                    """        config.trusted_device_v2 = match try_load_path_for_store::<Self>(Self::path(id)) {
            Ok(mut stored) => {
                if let Some(password) = stored.options.remove("os-password") {
                    config.options.insert("os-password".to_owned(), password);
                } else {
                    config.options.remove("os-password");
                }
                stored.trusted_device_v2
            }""")
    overlay.literal(CONFIG, "Avoid running the general settings encryption over the saved OS password",
                    '        for opt in ["rdp_password", "os-username", "os-password"] {\n            if let Some(v)',
                    '        for opt in ["rdp_password", "os-username"] {\n            if let Some(v)')
    anchor = "    pub fn get_option(&self, k: String) -> String {"
    overlay.literal("src/ui_session_interface.rs", "Read the current OS password in the legacy toolbar", anchor,
                    anchor + """
        if k == crate::md_auto_unlock::PASSWORD {
            return PeerConfig::mydesk_os_password(&self.get_id()).unwrap_or_default();
        }""")
    overlay.literal("src/client.rs", "Keep legacy session password edits on the atomic write path",
                    "    pub fn set_option(&mut self, k: String, v: String) {",
                    """    pub fn set_option(&mut self, k: String, v: String) {
        if k == crate::md_auto_unlock::PASSWORD {
            if PeerConfig::set_mydesk_os_password(&self.id, &v).is_err() {
                log::warn!("Could not update the saved OS password");
            }
            return;
        }""")
    anchor = """    if name == "view_only" { // MYDESK_UI
        c.view_only.v = value == "Y";
    }
"""
    overlay.literal("src/ui_interface.rs", "Keep legacy peer password edits on the atomic write path",
                    anchor, anchor + """    if name == crate::md_auto_unlock::PASSWORD {
        if PeerConfig::set_mydesk_os_password(&id, &value).is_err() {
            log::warn!("Could not update the saved OS password");
        }
        return;
    }""")


def patch_auto_unlock_flutter(overlay):
    anchor = "impl InvokeUiSession for FlutterHandler {"
    overlay.literal("src/flutter.rs", "Emit state updates to all Flutter windows for the session", anchor,
                    anchor + """
    fn md_auto_unlock_changed(&self, state: &str) {
        self.push_event(crate::md_auto_unlock::EVENT, &[("state", state)], &[]);
    }
""")
    anchor = "        let is_first_ui_session = session.session_handlers.read().unwrap().len() == 1;"
    overlay.literal("src/flutter.rs", "Replay the lock state once a session window subscribes", anchor,
                    """        if session.is_default() {
            let unlock = session.md_auto_unlock.lock().unwrap();
            session.push_event_to(
                crate::md_auto_unlock::EVENT,
                &[("state", unlock.published.as_str())],
                &[session_id],
            );
        }
""" + anchor)
    ffi = "src/flutter_ffi.rs"
    anchor = "        session.save_flutter_option(k, v);"
    overlay.literal(ffi, "Route an explicit Flutter unlock to the existing session", anchor,
                    """        if k == crate::md_auto_unlock::EVENT {
            if v == "unlock" {
                session.input_os_password(String::new(), true);
            }
            return;
        }
""" + anchor)
    anchor = "    SyncReturn(get_peer_option(id, key))"
    overlay.literal(ffi, "Read only a presence flag for the saved OS password", anchor,
                    """    if key == crate::md_auto_unlock::SAVED {
        let has_password = hbb_common::config::PeerConfig::mydesk_os_password(&crate::md_auto_unlock::peer_config_id(&id))
            .is_ok_and(|password| !password.is_empty());
        return SyncReturn(if has_password { "Y" } else { "" }.to_owned());
    }
""" + anchor)
    anchor = "    set_peer_option(id, key, value);\n    SyncReturn(true)"
    overlay.literal(ffi, "Return whether the local credential was actually stored", anchor,
                    """    if key == crate::md_auto_unlock::PASSWORD {
        let id = crate::md_auto_unlock::peer_config_id(&id);
        return SyncReturn(hbb_common::config::PeerConfig::set_mydesk_os_password(&id, &value).is_ok());
    }
""" + anchor)

    model = "flutter/lib/models/model.dart"
    anchor = "import 'platform_model.dart';"
    overlay.literal(model, "Import the MyDesk auto-unlock model", anchor,
                    anchor + "\nimport '../mydesk/remote/auto_unlock.dart';")
    anchor = '''      } else {
        final optSession = await bind.sessionGetOption(
            sessionId: sessionId, arg: kOptionTouchMode);
        _touchMode = optSession != '';
      }
'''
    overlay.literal(model, "Set first-image readiness before macOS lock reports", anchor,
                    '''      } else if (mdMacSessionCardsEnabled &&
          connType == ConnType.defaultConn) {
        // Keep peer-info initialization synchronous through the first-image reset.
        _touchMode = bind.sessionGetToggleOptionSync(
            sessionId: sessionId, arg: kOptionTouchMode);
''' + anchor)
    anchor = "import '../mydesk/remote/auto_unlock.dart';"
    overlay.literal(model, "Import the Touch ID protection setting", anchor,
                    anchor + "\nimport '../mydesk/security/touch_id.dart' show mdTouchIdProtect;")
    anchor = ("      if (waitForFirstImage.isTrue && !isRefreshing) {\n"
              "        bind.sessionInputOsPassword(sessionId: sessionId, value: '');")
    overlay.literal(model, "Honor Touch ID protection in the waiting-for-image timer",
                    anchor, anchor.replace("!isRefreshing", "!isRefreshing && !mdTouchIdProtect()"))
    anchor = "      } else if (name == 'peer_info') {"
    overlay.literal(model, "Route an unlock state event to the session notifier", anchor,
                    """      } else if (name == mdAutoUnlockEvent) {
        parent.target?.autoUnlock?.acceptNativeState(evt['state'] as String?);
""" + anchor)
    anchor = "class FFI {"
    overlay.literal(model, "Expose the auto-unlock model on the session FFI", anchor,
                    anchor + """
  MdAutoUnlock? _autoUnlock;
  MdAutoUnlock? get autoUnlock => _autoUnlock;
""")
    anchor = "    final cb = ffiModel.startEventListener(sessionId, id);"
    overlay.literal(model, "Attach the notifier before consuming native session events", anchor,
                    """    if (connType == ConnType.defaultConn) {
      _autoUnlock?.dispose();
      _autoUnlock = MdAutoUnlock(sessionId: sessionId, peerId: id);
    }
""" + anchor)
    anchor = "  Future<void> close({bool closeSession = true}) async {\n    closed = true;"
    overlay.literal(model, "Dispose the auto-unlock notifier when its window closes", anchor,
                    anchor + "\n    _autoUnlock?.dispose();\n    _autoUnlock = null;")


def patch_macos_service_recovery(overlay):
    anchor = "mod update_temp;"
    overlay.literal("src/platform/macos.rs", "macOS service recovery module", anchor,
                    '''pub(crate) mod service_recovery {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/macos_service_recovery.rs"));
}

''' + anchor)
    mac = 'crate::platform::macos::service_recovery'
    anchor = "            crate::platform::macos::try_remove_temp_update_dir(None);"
    overlay.literal("src/core_main.rs", "Start macOS service recovery in the main UI", anchor,
                    anchor + f"\n            {mac}::start();")
    server = "src/server.rs"
    anchor = "    let addr = hbb_common::try_into_v4(addr);"
    overlay.literal(server, "Reserve incoming connections against agent restart", anchor,
                    anchor + '\n    #[cfg(target_os = "macos")]\n'
                    f'    let _incoming = {mac}::admit_incoming()?;')
    anchor = '        crate::common::set_server_running(true);'
    overlay.literal(server, "Capture the agent executable identity before opening IPC", anchor,
                    '        #[cfg(target_os = "macos")]\n'
                    f'        {mac}::started_build();\n' + anchor)
    anchor = '        match crate::ipc::connect(1000, "").await {'
    overlay.literal(server, "Wait for launchd instead of hosting from the installed macOS UI", anchor,
                    f'''        #[cfg(target_os = "macos")]
        let connection = loop {{
            let connection = crate::ipc::connect(1000, "").await;
            if connection.is_ok() || !{mac}::installed() {{
                break connection;
            }}
            hbb_common::sleep(1.0).await;
        }};
        #[cfg(not(target_os = "macos"))]
        let connection = crate::ipc::connect(1000, "").await;
        match connection {{''')
    ipc = "src/ipc.rs"
    anchor = '    OnlineStatus(Option<(i64, bool)>),'
    overlay.literal(ipc, "macOS main IPC agent restart reservation", anchor,
                    anchor + '\n    #[cfg(target_os = "macos")]\n    MyDeskAgentRestart(Option<bool>),')
    anchor = '        Data::Config((name, value)) => match value {'
    overlay.literal(ipc, "Read-only agent build query with legacy response compatibility", anchor,
                    '        #[cfg(target_os = "macos")]\n'
                    f'        Data::Config((name, None)) if name == {mac}::BUILD_QUERY => {{\n'
                    f'            let build = {mac}::started_build().map(str::to_owned);\n'
                    '            allow_err!(stream.send(&Data::Config((name, build))).await);\n'
                    '        }\n' + anchor)
    anchor = '    Config((String, Option<String>)),'
    overlay.literal(ipc, "macOS user worker quit request and acknowledgement", anchor,
                    '    #[cfg(target_os = "macos")]\n    MyDeskAgentQuit,\n' + anchor)
    anchor = ('                                    #[cfg(any(target_os = "linux", target_os = "macos"))]\n'
              '                                    if postfix == crate::POSTFIX_SERVICE {')
    overlay.literal(ipc, "Limit the restart reservation to main IPC", anchor,
                    '                                    #[cfg(target_os = "macos")]\n'
                    '                                    if postfix.is_empty() && matches!(&data, Data::MyDeskAgentRestart(None)) {\n'
                    f'                                        {mac}::reserve_restart(&mut stream).await;\n'
                    '                                        break;\n'
                    '                                    }\n'
                    + anchor)
    anchor = ('                                    #[cfg(target_os = "macos")]\n'
              '                                    if postfix.is_empty() && matches!(&data, Data::MyDeskAgentRestart(None)) {')
    overlay.literal(ipc, "Limit user worker quit to macOS main IPC", anchor,
                    '                                    #[cfg(target_os = "macos")]\n'
                    '                                    if postfix.is_empty() && matches!(&data, Data::MyDeskAgentQuit) {\n'
                    f'                                        {mac}::quit_agent(&mut stream).await;\n'
                    '                                        break;\n'
                    '                                    }\n' + anchor)
    anchor = '    pub(super) fn peer_pid(&self) -> Option<u32> {\n        peer_pid_from_fd(self.inner.get_ref().as_raw_fd())\n    }'
    overlay.literal("src/ipc/auth.rs", "macOS recovery reads kernel peer credentials", anchor,
                    anchor + '''

    #[cfg(target_os = "macos")]
    pub(crate) fn macos_peer_process(&self) -> Option<(u32, u32)> {
        Some((self.peer_uid()?, self.peer_pid()?))
    }''')


def patch_macos_virtual_display(overlay):
    vd = "crate::platform::macos::virtual_display"
    anchor = '    b.flag("-std=c++17").file(file).compile("macos");'
    overlay.literal("build.rs", "compile the macOS virtual display bridge", anchor,
                    anchor + '''
    let virtual_display = "custom/macos_virtual_display.m";
    cc::Build::new()
        .flag("-fobjc-arc")
        .flag("-fobjc-arc-exceptions")
        .file(virtual_display)
        .compile("macos_virtual_display");
    println!("cargo:rerun-if-changed={virtual_display}");''')

    anchor = "mod verified_dmg;"
    overlay.literal("src/platform/macos.rs", "include the macOS virtual display module", anchor,
                    '''pub(crate) mod virtual_display {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/macos_virtual_display.rs"));
}

''' + anchor)

    display = "src/server/display_service.rs"
    anchor = '''    #[cfg(not(windows))]
    let displays = display_service::try_get_displays();'''
    overlay.literal(display, "allow virtual display creation during macOS remote login", anchor,
                    f'''    #[cfg(target_os = "macos")]
    let displays = {vd}::displays_on_login().await;
    #[cfg(not(any(windows, target_os = "macos")))]
    let displays = display_service::try_get_displays();''')
    anchor = '''    check_update_displays(&try_get_displays()?);
    Ok(())
}'''
    overlay.literal(display, "hold the macOS display cache during headless recovery", anchor,
                    f'''    #[cfg(target_os = "macos")]
    if let Some(displays) = {vd}::displays_on_refresh()? {{
        check_update_displays(&displays);
    }}
    #[cfg(not(target_os = "macos"))]
''' + anchor)
    anchor = '''#[cfg(not(windows))]
pub fn try_get_displays() -> ResultType<Vec<Display>> {
    Ok(Display::all()?)
}'''
    overlay.literal(display, "use the macOS virtual display ordering consistently", anchor,
                    f'''#[cfg(target_os = "macos")]
pub fn try_get_displays() -> ResultType<Vec<Display>> {{
    Ok({vd}::displays()?)
}}

#[inline]
#[cfg(not(any(windows, target_os = "macos")))]
pub fn try_get_displays() -> ResultType<Vec<Display>> {{
    Ok(Display::all()?)
}}''')
    anchor = '''pub fn set_last_changed_resolution(display_name: &str, original: (i32, i32), changed: (i32, i32)) {'''
    overlay.literal(display, "skip saving the macOS virtual display's original resolution", anchor,
                    anchor + f'''
    #[cfg(target_os = "macos")]
    if {vd}::is_ours(display_name) {{
        return;
    }}''')
    anchor = '''    #[cfg(not(windows))]
    let is_rustdesk_virtual_display = false;'''
    overlay.literal(display, "skip the resolution cache lookup for the macOS virtual display", anchor,
                    f'''    #[cfg(target_os = "macos")]
    let is_rustdesk_virtual_display = {vd}::is_ours(display_name);
    #[cfg(not(any(windows, target_os = "macos")))]
    let is_rustdesk_virtual_display = false;''')
    anchor = "#[cfg(any(windows, test))]\nmod headless_backoff {"
    overlay.literal(display, "run the pure macOS virtual display tests on other platforms", anchor,
                    '''#[cfg(all(test, not(target_os = "macos")))]
mod macos_virtual_display_policy {
    include!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/custom/macos_virtual_display_policy.rs"
    ));
}

''' + anchor)

    anchor = "    let mut displays = Display::all()?;\n    let ndisplay = displays.len();"
    overlay.literal("src/server/video_service.rs", "capture the advertised macOS display index", anchor,
                    '''    #[cfg(target_os = "macos")]
    let mut displays = super::display_service::try_get_displays()?;
    #[cfg(not(target_os = "macos"))]
''' + anchor)
    anchor = '''            if remote_count == 0 {
                #[cfg(any(target_os = "windows", target_os = "linux"))]
                {
                    *WALLPAPER_REMOVER.lock().unwrap() = None;'''
    overlay.literal("src/server/connection.rs", "release the virtual display after the last remote", anchor,
                    f'''            if remote_count == 0 {{
                #[cfg(target_os = "macos")]
                if self.1 == AuthConnType::Remote {{
                    {vd}::request_cleanup();
                }}
                #[cfg(any(target_os = "windows", target_os = "linux"))]
                {{
                    *WALLPAPER_REMOVER.lock().unwrap() = None;''')


def patch_macos_silent_update(overlay, brand):
    macos = "src/platform/macos.rs"
    module = "crate::platform::macos::silent_update"
    app, org, bundle = (brand[key] for key in ("app_name", "org", "bundle_id_macos"))
    anchor = "mod update_temp;"
    overlay.literal(macos, "macOS silent updater module", anchor, anchor + f'''

pub(crate) mod silent_update {{
    const APP_NAME: &str = "{app}";
    const FULL_NAME: &str = "{org}.{app}";
    const BUNDLE_ID: &str = "{bundle}";
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/macos_silent_update.rs"));
}}

pub fn dispatch_cc_update_worker(args: &[String]) {{
    if args.get(1).map(String::as_str) == Some(silent_update::WORKER_ARG) {{
        if let Err(err) = silent_update::worker(&args[2..]) {{
            eprintln!("CC macOS update worker failed: {{err:#}}");
            std::process::exit(1);
        }}
        std::process::exit(0);
    }}
}}''')
    anchor = '    if let Err(err) = crate::ipc::start("_service") {\n'
    overlay.literal(macos, "restart the daemon after a manual bundle swap", anchor,
                    "    silent_update::watch_replaced_service(); // MYDESK\n" + anchor)
    anchor = "    update_me_from_app_dir(app_dir)\n}"
    overlay.literal(macos, "try the root service for bare macOS --update", anchor,
                    "    if silent_update::try_app(Path::new(&app_dir))? {\n"
                    "        silent_update::reopen_after_cli_update();\n"
                    "        return Ok(());\n"
                    "    }\n" + anchor)
    anchor = "    crate::common::load_custom_client();"
    overlay.literal("src/service.rs", "dispatch the detached macOS transaction worker", anchor,
                    "    librustdesk::platform::dispatch_cc_update_worker(&args);\n" + anchor)

    ipc = "src/ipc.rs"
    anchor = "    MyDeskAgentRestart(Option<bool>),"
    overlay.literal(ipc, "silent macOS update IPC messages", anchor, anchor + f'''
    #[cfg(target_os = "macos")]
    MyDeskUpdateRequest({module}::Request),
    #[cfg(target_os = "macos")]
    MyDeskUpdateReply({module}::Reply),''')
    anchor = '''                    #[cfg(any(target_os = "linux", target_os = "macos"))]
                    if config::is_service_ipc_postfix(&postfix) {'''
    overlay.literal(ipc, "limit staged macOS binaries to the update protocol", anchor, f'''                    #[cfg(target_os = "macos")]
                    let macos_update_only = postfix == crate::POSTFIX_SERVICE
                        && {module}::may_request(stream.peer_uid())
                        && ipc_auth::ensure_peer_executable_matches_current_by_pid_opt(
                            stream.peer_pid(), &postfix,
                        ).is_err();
                    #[cfg(target_os = "linux")]
                    let macos_update_only = false;
                    #[cfg(any(target_os = "linux", target_os = "macos"))]
                    if config::is_service_ipc_postfix(&postfix) && !macos_update_only {{''')
    anchor = "                            match stream.next().await {"
    overlay.literal(ipc, "bound the first frame of an update-only IPC connection", anchor,
                    '''                            #[cfg(target_os = "macos")]
                            let next = if macos_update_only {
                                stream.inner.codec_mut().set_max_packet_length(8192);
                                stream.next_timeout(2000).await
                            } else {
                                stream.next().await
                            };
                            #[cfg(not(target_os = "macos"))]
                            let next = stream.next().await;
                            match next {''')
    anchor = '                                        if matches!(&data, Data::SyncConfig(_)) {'
    overlay.literal(ipc, "dispatch updates only on the protected service socket", anchor,
                    f'''                                        #[cfg(target_os = "macos")]
                                        if let Data::MyDeskUpdateRequest(request) = data {{
                                            {module}::handle(&mut stream, request).await;
                                            break;
                                        }}
                                        if macos_update_only {{
                                            break;
                                        }}
''' + anchor)
    overlay.literal(ipc, "document service IPC allowlist",
                    "the protected `_service` channel is used only for\n"
                    "                                    // syncing config between root service and the active user process.",
                    "the protected `_service` channel handles config sync and\n"
                    "                                    // the separately authorized macOS install protocol.")
    overlay.literal(ipc, "document service socket authorization",
                    "// channel is further restricted by an explicit message allowlist (SyncConfig\n"
                    "                // only).",
                    "// channel is further restricted by an explicit message allowlist.")
    anchor = '''    pub(crate) fn macos_peer_process(&self) -> Option<(u32, u32)> {
        Some((self.peer_uid()?, self.peer_pid()?))
    }'''
    overlay.literal("src/ipc/auth.rs", "pass the authenticated socket to the detached worker", anchor,
                    anchor + '''

    #[cfg(target_os = "macos")]
    pub(crate) fn macos_update_socket(&self) -> std::io::Result<std::os::fd::OwnedFd> {
        let fd = self.inner.get_ref().as_raw_fd();
        // The stream owns the FD for the duration of this borrow.
        unsafe { std::os::fd::BorrowedFd::borrow_raw(fd) }.try_clone_to_owned()
    }''')

    installer = "src/platform/privileges_scripts/install.scpt"
    anchor = '  set sh1 to "echo '
    overlay.literal(installer, "protect the first installed app before starting the root service", anchor,
                    f'''  set app_path to quoted form of "/Applications/{app}.app"
  set protect_app to "test -d " & app_path & " && test ! -L " & app_path & " && /usr/sbin/chown -Rh root:wheel " & app_path & " && /usr/bin/find -P " & app_path & " '(' -type d -o -type f ')' -exec /bin/chmod -N {{}} + && /bin/chmod -R -P go-w " & app_path & " || exit 1;"

  set sh1 to protect_app & "echo ''')

    model = "flutter/lib/mydesk/updater/update_model.dart"
    for anchor, new in (
        ("  bool _canInstallInPlace = false;", "  bool _silentInstall = false;"),
        ("  bool get canInstallInPlace => _canInstallInPlace;",
         "  bool get silentInstall => _silentInstall;"),
        ("      _canInstallInPlace = result['canInstall'] == true;",
         "      _silentInstall = result['silent'] == true;"),
    ):
        overlay.literal(model, "macOS silent updater capability", anchor, anchor + "\n" + new)
    model_test = "flutter/test/mydesk_update_model_test.dart"
    anchor = """            return ++checks == 2 ? '{"failed":true}' : jsonEncode(release);"""
    overlay.literal(model_test, "exercise service install capability in the updater model", anchor,
                    """            return ++checks == 2
                ? '{"failed":true}'
                : jsonEncode({...release, 'silent': true});""")
    anchor = "      await model.check();\n      await model.check();"
    overlay.literal(model_test, "report silent installs to the updater UI", anchor,
                    "      await model.check();\n      expect(model.silentInstall, isTrue);\n"
                    "      await model.check();")
    anchor = "      expect(model.manualOnly, isTrue);"
    overlay.literal(model_test, "preserve checks from older native clients", anchor,
                    anchor + "\n      expect(model.silentInstall, isFalse);")


def patch_windows_setup(overlay):
    overlay.literal("libs/portable/src/main.rs", "click setup executable suffixes",
                    '    let click_setup = args.is_empty() && arg_exe.to_lowercase().ends_with("install.exe");', '''    let exe_name = arg_exe.to_lowercase();
    let legacy_click_setup = args.is_empty() && exe_name.ends_with("install.exe");
    let click_setup = legacy_click_setup || (args.is_empty() && exe_name.ends_with("setup.exe"));''')
    overlay.literal("libs/portable/src/main.rs", "retain the setup payload while its MSI is in use",
                    '        click_setup || args.contains(&"--silent-install".to_owned()),', '''        legacy_click_setup || args.contains(&"--silent-install".to_owned()),''')
    overlay.literal("libs/portable/build.rs", "setup resource build inputs",
                    '        use std::io::Write;', '''        use std::io::Write;
        use winres::VersionInfo;

        println!("cargo:rerun-if-env-changed=MYDESK_SETUP_FILENAME");
        println!("cargo:rerun-if-env-changed=CC_REMOTE_VERSION");
        println!("cargo:rerun-if-changed=../../res/icon.ico");
        println!("cargo:rerun-if-changed=../../res/manifest.xml");
        println!("cargo:rerun-if-changed=Cargo.toml");''')
    overlay.literal("libs/portable/build.rs", "setup release version resources",
                    '            .set_manifest_file("../../res/manifest.xml");', '''            .set_manifest_file("../../res/manifest.xml");
        if let Ok(filename) = std::env::var("MYDESK_SETUP_FILENAME") {
            let release = std::env::var("CC_REMOTE_VERSION").unwrap_or_default();
            let version = release.replace('+', ".");
            let parts: Result<Vec<u32>, _> = version.split('.').map(str::parse).collect();
            let fixed_version = match parts.as_deref() {
                Ok([major, minor, patch, build]) => [major, minor, patch, build]
                    .into_iter()
                    .fold(0, |value, part| (value << 16) | u64::from((*part).min(65535))),
                _ => {
                    eprintln!("Expected a release version in CC_REMOTE_VERSION");
                    std::process::exit(1);
                }
            };
            res.set("OriginalFilename", &filename)
                .set("ProductVersion", &release)
                .set("FileVersion", &version)
                .set_version_info(VersionInfo::PRODUCTVERSION, fixed_version)
                .set_version_info(VersionInfo::FILEVERSION, fixed_version);
        }''')

    windows = "mod msi_registry;"
    overlay.literal("src/platform/windows.rs", "Windows MSI setup backend", windows, windows + """
#[cfg(feature = "flutter")]
pub(crate) mod md_setup {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/windows_setup.rs"));
}""")

    ffi = "pub fn main_get_version() -> String {"
    overlay.literal("src/flutter_ffi.rs", "MyDesk setup bridge", ffi, """
pub fn main_md_setup_info() -> SyncReturn<String> {
    #[cfg(windows)]
    return SyncReturn(crate::platform::md_setup::info());
    #[cfg(not(windows))]
    SyncReturn(r#"{"version":"","defaultPath":"","installedVersion":"","installedPath":"","msiFound":false}"#.to_owned())
}

pub fn main_md_setup_start(path: String, desktop_shortcut: bool, start_menu: bool) -> String {
    #[cfg(windows)]
    return crate::platform::md_setup::start(path, desktop_shortcut, start_menu);
    #[cfg(not(windows))]
    {
        let _ = (path, desktop_shortcut, start_menu);
        "unsupported".to_owned()
    }
}

pub fn main_md_setup_progress() -> SyncReturn<String> {
    #[cfg(windows)]
    return SyncReturn(crate::platform::md_setup::progress());
    #[cfg(not(windows))]
    SyncReturn(r#"{"state":"idle","percent":0,"error":""}"#.to_owned())
}

pub fn main_md_setup_launch() -> bool {
    #[cfg(windows)]
    return crate::platform::md_setup::launch();
    #[cfg(not(windows))]
    false
}

""" + ffi)

    web = "  Future<String> mainGetVersion({dynamic hint}) {"
    overlay.literal("flutter/lib/web/bridge.dart", "MyDesk setup bridge defaults on Web", web, """
  String mainMdSetupInfo({dynamic hint}) =>
      '{"version":"","defaultPath":"","installedVersion":"","installedPath":"","msiFound":false}';

  Future<String> mainMdSetupStart({
    required String path,
    required bool desktopShortcut,
    required bool startMenu,
    dynamic hint,
  }) async => 'unsupported';

  String mainMdSetupProgress({dynamic hint}) =>
      '{"state":"idle","percent":0,"error":""}';

  Future<bool> mainMdSetupLaunch({dynamic hint}) async => false;

""" + web)

    # INSTALLFOLDER historically accepts a parent. A setup page selection or an
    # existing MSI's registered location instead names the final directory.
    folders = "\t\t<!-- INSTALLFOLDER_INNER is defined for compatibility"
    overlay.literal("res/msi/Package/Components/Folders.wxs", "exact MSI setup directory", folders, """
\t\t<Property Id="MDSETUPINSTALLFOLDER" Secure="yes" />
\t\t<SetProperty Action="UseRegisteredInstallFolder" Id="INSTALLFOLDER_INNER" Value="[INSTALLFOLDER]" Before="CostFinalize" Sequence="first" Condition="INSTALLFOLDER AND NOT SavedInstallFolderCmdLineValue AND NOT MDSETUPINSTALLFOLDER AND NOT (INSTALLFOLDER ~&gt;&gt; &quot;\\$(var.Product)\\&quot; OR INSTALLFOLDER ~&gt;&gt; &quot;\\$(var.Product)&quot;)" />
\t\t<SetProperty Action="UseSetupInstallFolder" Id="INSTALLFOLDER_INNER" Value="[MDSETUPINSTALLFOLDER]" Before="CostFinalize" Sequence="execute" Condition="MDSETUPINSTALLFOLDER AND NOT Installed" />

""" + folders)

def patch_connection_stats(overlay):
    client = "src/client.rs"
    loop = "src/client/io_loop.rs"
    session = "src/ui_session_interface.rs"
    flutter = "src/flutter.rs"
    model = "flutter/lib/models/model.dart"
    decoder = "libs/scrap/src/common/codec.rs"

    anchor = "pub mod io_loop;"
    overlay.literal(client, "Include the connection stats helpers", anchor, anchor + '''
pub(crate) mod md_quality_stats {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/quality_stats.rs"));
}''')
    anchor = "    pub chroma: Option<String>,"
    overlay.literal("src/client/helper.rs", "Add a periodic connection stats snapshot",
                    anchor, anchor + "\n    pub(crate) connection_stats: Option<super::md_quality_stats::Snapshot>,")

    anchor = "    pub reconnect_count: Arc<AtomicUsize>,"
    overlay.literal(session, "Keep per-round connection timeline slot with the shared session",
                    anchor, anchor + "\n    pub(crate) md_timeline: Arc<crate::client::md_quality_stats::TimelineSlot>,")
    anchor = '''    fn get_lch(&self) -> Arc<RwLock<LoginConfigHandler>> {
        return self.lc.clone();
    }'''
    overlay.literal(session, "Record client connection timeline marks on the active round",
                    anchor, anchor + '''

    fn md_timeline_mark(
        &self,
        phase: crate::client::md_quality_stats::Phase,
        now: std::time::Instant,
    ) {
        self.md_timeline.current().lock().unwrap().mark_once(phase, now);
    }

    fn md_timeline_commit_leg(&self, leg: crate::client::md_quality_stats::LegMarks) {
        self.md_timeline.current().lock().unwrap().commit_leg(leg);
    }''')

    anchor = "    async fn handle_test_delay(&self, t: TestDelay, peer: &mut Stream);"
    overlay.literal(client, "Add default connection timeline hooks to Interface", anchor, anchor + '''

    fn md_timeline_mark(&self, _phase: md_quality_stats::Phase, _now: std::time::Instant) {}

    fn md_timeline_commit_leg(&self, _leg: md_quality_stats::LegMarks) {}''')

    anchor = '''        let fut = Self::_start_inner(
            peer.to_owned(),
            key.to_owned(),'''
    overlay.literal(client, "Track per-leg timeline marks on the preferred punch attempt", anchor,
                    '''        let preferred_leg = Arc::new(Mutex::new(md_quality_stats::LegMarks::default()));
        let fut = Self::_start_inner(
            peer.to_owned(),
            preferred_leg.clone(),
            key.to_owned(),''')
    anchor = '''            || !tcp_punch_allowed()
        {
            return fut.await;
        }
        let preferred_fut = fut.boxed();
        // This is deliberately a pure TCP punch request: its WebRTC argument must stay `None`.
        // TCP punching closes the rendezvous socket before binding a new connection to the same
        // local address; a WebRTC ICE bridge would retain that socket and break the port reuse.
        // The preferred request retains its own socket for WebRTC signaling.
        let fallback_fut = Self::_start_inner(
            peer.to_owned(),
            key.to_owned(),
            token.to_owned(),
            conn_type,
            interface,'''
    # TCP needs its own signaling request when the preferred request carries UDP or ICE.
    anchor = "        if interface.is_force_relay()\n            || (udp.0.is_none() && !has_webrtc_offerer)\n" + anchor
    overlay.literal(
        client, "Track the automatic TCP fallback leg", anchor,
        '''        if interface.is_force_relay() || (udp.0.is_none() && !has_webrtc_offerer) {
            let res = fut.await;
            if res.is_ok() {
                interface.md_timeline_commit_leg(*preferred_leg.lock().unwrap());
            }
            return res;
        }
        let fallback_leg = Arc::new(Mutex::new(md_quality_stats::LegMarks::default()));
        // TCP punching closes the rendezvous socket and reuses its local address.
        // The preferred request keeps its socket open for WebRTC signaling.
        let fallback_fut = Self::_start_inner(
            peer.to_owned(),
            fallback_leg.clone(),
            key.to_owned(),
            token.to_owned(),
            conn_type,
            interface.clone(),''',
        previous='        if interface.is_force_relay()\n            || (udp.0.is_none() && !has_webrtc_offerer)\n            || !tcp_punch_allowed()\n        {\n            let res = fut.await;\n            if res.is_ok() {\n                interface.md_timeline_commit_leg(*preferred_leg.lock().unwrap());\n            }\n            return res;\n        }\n        let preferred_iface = interface.clone();\n        let preferred_leg_done = preferred_leg.clone();\n        let preferred_fut = async move {\n            let res = fut.await;\n            if res.is_ok() && !has_webrtc_offerer {\n                preferred_iface.md_timeline_commit_leg(*preferred_leg_done.lock().unwrap());\n            }\n            res\n        }\n        .boxed();\n        let fallback_leg = Arc::new(Mutex::new(md_quality_stats::LegMarks::default()));\n        // This is deliberately a pure TCP punch request: its WebRTC argument must stay `None`.\n        // TCP punching closes the rendezvous socket before binding a new connection to the same\n        // local address; a WebRTC ICE bridge would retain that socket and break the port reuse.\n        // The preferred request retains its own socket for WebRTC signaling.\n        let fallback_fut = Self::_start_inner(\n            peer.to_owned(),\n            fallback_leg.clone(),\n            key.to_owned(),\n            token.to_owned(),\n            conn_type,\n            interface.clone(),',
    )
    anchor = '''        if has_webrtc_offerer {
            return race_transports_prefer_webrtc(
                preferred_fut,
                vec![fallback_fut],
                Self::relay_fallback_delay_ms(),
                |result| result.0 .1,
            )
            .await;
        }
        let connect_futures = vec![preferred_fut, fallback_fut];
        match select_ok(connect_futures).await {
            Ok(conn) => Ok((conn.0 .0, conn.0 .1, conn.0 .2)),
            Err(e) => Err(e),
        }'''
    overlay.literal(
        client, "Commit the direct-first transport race winner", anchor,
        '''        let mut alternatives = vec![
            async move { fallback_fut.await.map(|conn| (conn, fallback_leg)) }.boxed()
        ];
        if let Some((rendezvous_server, servers)) = udp_rendezvous {
            let relay_attempt = &relay_attempt;
            let udp_interface = interface.clone();
            alternatives.push(async move {
                let port = udp.1.as_ref().context("UDP socket missing")?;
                let start = Instant::now();
                while *port.lock().unwrap() == 0 {
                    if start.elapsed() >= Self::UDP_NAT_TEST_GRACE {
                        bail!("No UDP mapping");
                    }
                    hbb_common::sleep(0.005).await;
                }
                let leg = Arc::new(Mutex::new(md_quality_stats::LegMarks::default()));
                Self::_start_inner(
                    peer.to_owned(), leg.clone(), key.to_owned(), token.to_owned(),
                    conn_type, udp_interface, udp, stop_udp_tx, None, identity, None,
                    rendezvous_server, servers, contained, relay_attempt,
                ).await.map(|conn| (conn, leg))
            }.boxed());
        }
        let result = race_transports_prefer_direct(
            async move { fut.await.map(|conn| (conn, preferred_leg)) }.boxed(),
            alternatives,
            Self::relay_fallback_delay_ms(),
            |result| result.0 .0 .1,
        )
        .await;
        result.map(|(conn, leg)| {
            interface.md_timeline_commit_leg(*leg.lock().unwrap());
            conn
        })''',
        previous='        let fallback_iface = interface.clone();\n        let fallback_leg_done = fallback_leg.clone();\n        let fallback_fut = async move {\n            let res = fallback_fut.await;\n            if res.is_ok() && !has_webrtc_offerer {\n                fallback_iface.md_timeline_commit_leg(*fallback_leg_done.lock().unwrap());\n            }\n            res\n        }\n        .boxed();\n        if has_webrtc_offerer {\n            let res = race_transports_prefer_webrtc(\n                async move { preferred_fut.await.map(|r| (r, preferred_leg)) }.boxed(),\n                vec![async move { fallback_fut.await.map(|r| (r, fallback_leg)) }.boxed()],\n                Self::relay_fallback_delay_ms(),\n                |result| result.0 .0 .1,\n            )\n            .await;\n            return res.map(|(conn, leg)| {\n                interface.md_timeline_commit_leg(*leg.lock().unwrap());\n                conn\n            });\n        }\n        let (first, remaining) =\n            match hbb_common::futures::future::select(preferred_fut, fallback_fut).await {\n                hbb_common::futures::future::Either::Left(result)\n                | hbb_common::futures::future::Either::Right(result) => result,\n            };\n        match first {\n            Ok(conn) => Ok(conn),\n            Err(first) => remaining\n                .await\n                .map_err(|last| crate::md_relay::prefer_failure(first, last)),\n        }',
    )
    anchor = '''    async fn _start_inner(
        peer: String,
        key: String,'''
    overlay.literal(client, "Receive per-leg timeline marks in _start_inner", anchor,
                    '''    async fn _start_inner(
        peer: String,
        leg_marks: Arc<Mutex<md_quality_stats::LegMarks>>,
        key: String,''')
    anchor = '''                            log::info!("{} Hole Punched {} = {}", punch_type, peer, peer_addr);
                            break 'punch_attempts;'''
    overlay.literal(client, "Mark rendezvous punch result on PunchHoleResponse", anchor,
                    '''                            log::info!("{} Hole Punched {} = {}", punch_type, peer, peer_addr);
                            let now = std::time::Instant::now();
                            leg_marks.lock().unwrap().mark_rendezvous(now);
                            interface.md_timeline_mark(md_quality_stats::Phase::Rendezvous, now);
                            break 'punch_attempts;''')
    anchor = '''                        log::info!(
                            "relay requested from peer, time used: {:?}, relay_server: {}",
                            start.elapsed(),
                            rr.relay_server
                        );
                        start = Instant::now();'''
    overlay.literal(client, "Mark rendezvous result on RelayResponse", anchor,
                    '''                        log::info!(
                            "relay requested from peer, time used: {:?}, relay_server: {}",
                            start.elapsed(),
                            rr.relay_server
                        );
                        let now = std::time::Instant::now();
                        leg_marks.lock().unwrap().mark_rendezvous(now);
                        interface.md_timeline_mark(md_quality_stats::Phase::Rendezvous, now);
                        start = Instant::now();''')
    anchor = '                        log::info!("{:?} used to establish {typ} connection", start.elapsed());'
    overlay.literal(client, "Mark transport established on RelayResponse path", anchor,
                    anchor + "\n                        leg_marks.lock().unwrap().set_transport(std::time::Instant::now());")
    anchor = '''                                })?;
                                let pk = Self::secure_connection('''
    overlay.literal(client, "Mark transport established on RelayResponse WebRTC fallback", anchor,
                    '''                                })?;
                                leg_marks.lock().unwrap().set_transport(std::time::Instant::now());
                                let pk = Self::secure_connection(''')
    anchor = '''                            Err(e) => return Err(e),
                        };
                        // `direct` came from the winning future, which resolved it while the pc was'''
    overlay.literal(client, "Mark secure handshake done on RelayResponse path", anchor,
                    '''                            Err(e) => return Err(e),
                        };
                        if conn.is_secured() {
                            leg_marks.lock().unwrap().set_secure(std::time::Instant::now());
                        }
                        // `direct` came from the winning future, which resolved it while the pc was''')
    anchor = '''            Self::connect(
                my_addr,
                peer_addr,'''
    overlay.literal(client, "Pass per-leg timeline marks into connect", anchor,
                    '''            Self::connect(
                my_addr,
                &leg_marks,
                peer_addr,''')
    anchor = '''    async fn connect(
        local_addr: SocketAddr,
        peer: SocketAddr,'''
    overlay.literal(client, "Receive per-leg timeline marks in connect", anchor,
                    '''    async fn connect(
        local_addr: SocketAddr,
        leg_marks: &Arc<Mutex<md_quality_stats::LegMarks>>,
        peer: SocketAddr,''')
    anchor = '''        log::info!(
            "{:?} used to establish {typ} connection with {} punch",
            start.elapsed(),
            punch_type
        );'''
    overlay.literal(client, "Mark transport established on punch connect path", anchor,
                    anchor + "\n        leg_marks.lock().unwrap().set_transport(std::time::Instant::now());")
    anchor = '''                    Ok(mut relay_conn) => {
                        match Self::secure_connection(peer_id, signed_id_pk, key, &mut relay_conn, Some(identity))'''
    overlay.literal(client, "Mark transport established on punch WebRTC fallback", anchor,
                    '''                    Ok(mut relay_conn) => {
                        leg_marks.lock().unwrap().set_transport(std::time::Instant::now());
                        match Self::secure_connection(peer_id, signed_id_pk, key, &mut relay_conn, Some(identity))''')
    anchor = '''        };
        if typ == "WebRTC" {
            // WebRTC through a TURN server (force_relay, or a TURN pair winning under All'''
    overlay.literal(client, "Mark secure handshake done on punch connect path", anchor,
                    '''        };
        if conn.is_secured() {
            leg_marks.lock().unwrap().set_secure(std::time::Instant::now());
        }
        if typ == "WebRTC" {
            // WebRTC through a TURN server (force_relay, or a TURN pair winning under All''')

    anchor = "/// Media data.\npub enum MediaData {"
    overlay.literal(client, "Carry the receive timestamp with each frame", anchor,
                    "pub type ReceivedVideoFrame = (VideoFrame, std::time::Instant);\n\n" + anchor)
    overlay.literal(client, "Carry the receive timestamp for key frames",
                    "    VideoFrame(Box<VideoFrame>),", "    VideoFrame(Box<ReceivedVideoFrame>),")
    anchor = "    video_queue: Arc<RwLock<ArrayQueue<VideoFrame>>>,"
    timed_queue = anchor.replace("ArrayQueue<VideoFrame>", "ArrayQueue<ReceivedVideoFrame>")
    overlay.literal(client, "Carry the receive timestamp through the decode queue", anchor, timed_queue)
    overlay.literal(loop, "Carry the receive timestamp through the receive queue", anchor,
                    timed_queue.replace("ReceivedVideoFrame", "client::ReceivedVideoFrame"))
    overlay.literal(client, "Pass frame timing and backend to the render handoff",
                    "    F: 'static + FnMut(usize, &mut scrap::ImageRgb, *mut c_void, bool) + Send,", '''    F: 'static
        + FnMut(
            usize,
            &mut scrap::ImageRgb,
            *mut c_void,
            bool,
            std::time::Instant,
            Option<&'static str>,
            Option<&str>,
        )
        + Send,''')
    anchor = "        let mut video_handler = None;"
    overlay.literal(client, "Cache active decoder backend name across frames", anchor,
                    anchor + "\n        let mut last_decoder_backend: (Option<CodecFormat>, Option<String>) = (None, None);")
    overlay.literal(client, "Read the original receive timestamp on both video paths",
                    "                        let vf = match data {",
                    "                        let (vf, received_at) = match data {")
    anchor = '''                                Ok(true) => {
                                    video_callback(
                                        display,
                                        &mut handler.rgb,
                                        handler.texture.texture,
                                        pixelbuffer,
                                    );'''
    overlay.literal(client, "Pass the active decoder and receive time to the handoff", anchor,
                    '''                                Ok(true) => {
                                    let cur_format = handler.decoder.format();
                                    if last_decoder_backend.0 != Some(cur_format) {
                                        last_decoder_backend =
                                            (Some(cur_format), handler.decoder.backend_name());
                                    }
                                    video_callback(
                                        display,
                                        &mut handler.rgb,
                                        handler.texture.texture,
                                        pixelbuffer,
                                        received_at,
                                        handler.decoder.backend_kind(),
                                        last_decoder_backend.1.as_deref(),
                                    );''')

    anchor = "    // rgb [in/out] fmt and stride must be set in ImageRgb\n    pub fn handle_video_frame("
    overlay.literal(decoder, "Read the instantiated decoder backend", anchor, '''    pub fn backend_kind(&self) -> Option<&'static str> {
        #[cfg(feature = "vram")]
        if self.h264_vram.is_some() || self.h265_vram.is_some() {
            return Some("hw");
        }
        #[cfg(feature = "hwcodec")]
        if let Some(decoder) = self.h264_ram.as_ref().or(self.h265_ram.as_ref()) {
            return Some(if matches!(
                decoder.info.hwdevice,
                ::hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE
            ) {
                "sw"
            } else {
                "hw"
            });
        }
        if self.vp8.is_some() || self.vp9.is_some() || self.av1.is_some() {
            return Some("sw");
        }
        // The MediaCodec decoder is selected by MIME type and exposes no acceleration flag here.
        None
    }

    pub fn backend_name(&self) -> Option<String> {
        #[cfg(feature = "vram")]
        if self.h264_vram.is_some() || self.h265_vram.is_some() {
            return Some("vram".to_owned());
        }
        #[cfg(feature = "hwcodec")]
        if let Some(decoder) = self.h264_ram.as_ref().or(self.h265_ram.as_ref()) {
            if matches!(
                decoder.info.hwdevice,
                ::hwcodec::ffmpeg::AVHWDeviceType::AV_HWDEVICE_TYPE_NONE
            ) {
                return Some(decoder.info.name.clone());
            }
            let hw = format!("{:?}", decoder.info.hwdevice).to_lowercase();
            let hw = hw.strip_prefix("av_hwdevice_type_").unwrap_or(&hw);
            return Some(if decoder.info.name.contains(hw) {
                decoder.info.name.clone()
            } else {
                format!("{}/{hw}", decoder.info.name)
            });
        }
        if self.vp8.is_some() || self.vp9.is_some() {
            return Some("libvpx".to_owned());
        }
        if self.av1.is_some() {
            return Some("libaom".to_owned());
        }
        #[cfg(feature = "mediacodec")]
        if self.h264_media_codec.is_some() || self.h265_media_codec.is_some() {
            return Some("mediacodec".to_owned());
        }
        None
    }

''' + anchor)

    anchor = "    video_threads: HashMap<usize, VideoThread>,"
    overlay.literal(loop, "Keep stats with the connection round", anchor, anchor + '''
    md_network_stats: client::md_quality_stats::NetworkStats,
    md_video_stats: Arc<RwLock<client::md_quality_stats::VideoStats>>,
    md_timeline: Arc<std::sync::Mutex<client::md_quality_stats::Timeline>>,''')
    anchor = "            video_threads: Default::default(),"
    overlay.literal(loop, "Start each round with empty stats", anchor, anchor + '''
            md_network_stats: Default::default(),
            md_video_stats: Default::default(),
            md_timeline: Default::default(),''')
    anchor = "        match Client::start("
    overlay.literal(loop, "Start a fresh monotonic connection timeline for this round", anchor,
                    "        self.md_timeline = self.handler.md_timeline.start_round(std::time::Instant::now());\n" + anchor)
    anchor = "                self.handler\n                    .set_connection_type(is_secured, direct, stream_type); // flutter -> connection_ready"
    overlay.literal(loop, "Record winning path and LAN/direct-ip timeline completion", anchor, '''                self.md_timeline.lock().unwrap().record_connected(
                    stream_type,
                    direct,
                    crate::common::is_direct_ip_access(&self.handler.get_id()),
                    is_secured,
                    std::time::Instant::now(),
                );
''' + anchor)
    anchor = "                        self.handler.handle_peer_info(pi);"
    overlay.literal(loop, "Mark login accepted in the session timeline", anchor, '''                        self.md_timeline
                            .lock()
                            .unwrap()
                            .mark_once(client::md_quality_stats::Phase::Login, std::time::Instant::now());
''' + anchor)
    anchor = "                Some(message::Union::VideoFrame(vf)) => {\n                    if !self.first_frame {"
    overlay.literal(loop, "Timestamp the encoded frame before processing or queueing", anchor,
                    '''                Some(message::Union::VideoFrame(vf)) => {
                    let received_at = std::time::Instant::now();
                    self.md_video_stats.write().unwrap().frame_received(received_at);
                    if !self.first_frame {
                        self.md_timeline
                            .lock()
                            .unwrap()
                            .mark_once(client::md_quality_stats::Phase::FirstFrameRx, received_at);''')
    overlay.literal(loop, "Keep the timestamp on the key-frame path",
                    "                            .send(MediaData::VideoFrame(Box::new(vf)))",
                    "                            .send(MediaData::VideoFrame(Box::new((vf, received_at))))")
    overlay.literal(loop, "Keep the timestamp on the queued-frame path",
                    "                        if video_queue.force_push(vf).is_some() {",
                    "                        if video_queue.force_push((vf, received_at)).is_some() {")
    anchor = "        let handler = self.handler.ui_handler.clone();\n        crate::client::start_video_thread("
    overlay.literal(loop, "Share video stats with the handoff callback", anchor,
                    "        let video_stats = self.md_video_stats.clone();\n"
                    "        let timeline = self.md_timeline.clone();\n" + anchor)
    anchor = "                  pixelbuffer: bool| {"
    overlay.literal(loop, "Receive timing and backend in the handoff callback", anchor,
                    '''                  pixelbuffer: bool,
                  received_at: std::time::Instant,
                  decoder: Option<&'static str>,
                  decoder_backend: Option<&str>| {''')
    anchor = "                    handler.on_texture(display, _texture);\n                }\n            },"
    overlay.literal(loop, "Record frames that reached the render handoff", anchor, '''                    handler.on_texture(display, _texture);
                }
                let decoded_at = std::time::Instant::now();
                let elapsed = decoded_at.saturating_duration_since(received_at);
                video_stats.write().unwrap().frame_ready(
                    elapsed,
                    decoder,
                    decoder_backend,
                    pixelbuffer,
                    decoded_at,
                );
                if let Some(line) = timeline.lock().unwrap().record_first_frame_decoded(decoded_at)
                {
                    log::info!("{line}");
                }
            },''')

    anchor = "                    self.handler.handle_test_delay(t, peer).await;"
    overlay.literal(loop, "Collect the peer RTT and match client probe echoes", anchor, '''                    if t.from_client {
                        self.md_network_stats.probes.reply(t.time, std::time::Instant::now());
                    } else {
                        self.md_network_stats.record_peer_delay(t.last_delay);
                        self.handler.handle_test_delay(t, peer).await;
                    }''')
    anchor = """                            self.handler.update_quality_status(QualityStatus {
                                speed: Some(speed),
                                fps,
                                chroma,
                                codec_format,
                                ..Default::default()
                            });"""
    overlay.literal(loop, "Publish and sample connection stats on the existing status tick", anchor, '''                            let now = std::time::Instant::now();
                            self.md_network_stats.probes.expire(now);
                            let target_fps = self.md_target_fps();
                            let timeline = self.md_timeline.lock().unwrap().snapshot();
                            let connection_stats = {
                                let mut video_stats = self.md_video_stats.write().unwrap();
                                video_stats.sample(now);
                                self.md_network_stats
                                    .snapshot(&video_stats, target_fps, timeline)
                            };
                            self.handler.update_quality_status(QualityStatus {
                                speed: Some(speed),
                                fps,
                                chroma,
                                codec_format,
                                connection_stats: Some(connection_stats),
                                ..Default::default()
                            });
                            if cfg!(feature = "flutter")
                                && self.is_connected
                                && (self.handler.is_default() || self.handler.is_view_camera())
                            {
                                self.md_send_quality_probe(&mut peer).await;
                            }''')
    anchor = "    async fn handle_msg_from_peer(&mut self, data: &[u8], peer: &mut Stream) -> bool {"
    overlay.literal(loop, "Use the peer's existing TestDelay echo support", anchor, '''    fn md_target_fps(&self) -> Option<u32> {
        if let Some(auto_fps) = self.last_auto_fps {
            return u32::try_from(auto_fps).ok();
        }
        let configured = *self.handler.lc.read().unwrap().custom_fps.lock().unwrap();
        let fps = configured.unwrap_or(30);
        let effective = if !(5..=120).contains(&fps) { 30 } else { fps };
        u32::try_from(effective).ok()
    }

    async fn md_send_quality_probe(&mut self, peer: &mut Stream) {
        let Some(time) = self.md_network_stats.probes.start(std::time::Instant::now()) else {
            return;
        };
        let mut msg = Message::new();
        msg.set_test_delay(TestDelay {
            time,
            from_client: true,
            ..Default::default()
        });
        if let Err(err) = peer.send(&msg).await {
            self.md_network_stats.probes.send_failed();
            log::trace!("Connection quality probe send failed: {err}");
        }
    }

''' + anchor)

    quality_event_before = '''    fn update_quality_status(&self, status: QualityStatus) {
        const NULL: String = String::new();
        self.push_event(
            "update_quality_status",
            &[
                ("speed", &status.speed.map_or(NULL, |it| it)),
                (
                    "fps",
                    &serde_json::ser::to_string(&status.fps).unwrap_or(NULL.to_owned()),
                ),
                ("delay", &status.delay.map_or(NULL, |it| it.to_string())),
                (
                    "target_bitrate",
                    &status.target_bitrate.map_or(NULL, |it| it.to_string()),
                ),
                (
                    "codec_format",
                    &status.codec_format.map_or(NULL, |it| it.to_string()),
                ),
                ("chroma", &status.chroma.map_or(NULL, |it| it.to_string())),
            ],
            &[],
        );
    }'''
    quality_event_t115 = '''    fn update_quality_status(&self, status: QualityStatus) {
        let mut fields = vec![
            ("speed", status.speed.unwrap_or_default()),
            ("fps", serde_json::ser::to_string(&status.fps).unwrap_or_default()),
            ("delay", status.delay.map(|it| it.to_string()).unwrap_or_default()),
            ("target_bitrate", status.target_bitrate.map(|it| it.to_string()).unwrap_or_default()),
            ("codec_format", status.codec_format.map(|it| it.to_string()).unwrap_or_default()),
            ("chroma", status.chroma.unwrap_or_default()),
        ];
        if let Some(stats) = status.connection_stats {
            fields.extend([
                ("delay_avg", stats.delay_avg.map(|it| format!("{it:.1}")).unwrap_or_default()),
                ("delay_max", stats.delay_max.map(|it| it.to_string()).unwrap_or_default()),
                ("packet_loss", stats.packet_loss.map(|it| format!("{it:.1}%")).unwrap_or_default()),
                ("frame_delay", stats.frame_delay.map(|it| format!("{it:.1}")).unwrap_or_default()),
                ("decoder", stats.decoder.unwrap_or_default().to_owned()),
                // The peer advertises codec support. The active encoder backend is unavailable.
                ("encoder", String::new()),
                ("decoder_backend", stats.decoder_backend.unwrap_or_default()),
                ("decoder_hw", stats.decoder_hw.map(|it| it.to_string()).unwrap_or_default()),
                ("cpu_readback", stats.cpu_readback.map(|it| it.to_string()).unwrap_or_default()),
                ("target_fps", stats.target_fps.map(|it| it.to_string()).unwrap_or_default()),
                ("received_fps", stats.received_fps.map(|it| format!("{it:.1}")).unwrap_or_default()),
                ("decoded_fps", stats.decoded_fps.map(|it| format!("{it:.1}")).unwrap_or_default()),
                ("conn_path", stats.conn_path.unwrap_or_default().to_owned()),
                ("timeline_total_ms", stats.timeline_total_ms.map(|it| it.to_string()).unwrap_or_default()),
                ("timeline_phases", stats.timeline_phases.unwrap_or_default()),
            ]);
        }
        self.push_event("update_quality_status", &fields, &[]);
    }'''
    decoded = '                ("decoded_fps", stats.decoded_fps.map(|it| format!("{it:.1}")).unwrap_or_default()),'
    freeze_fields = (
        '\n                ("freeze_count_60s", stats.freeze_count_60s.to_string()),'
        '\n                ("longest_freeze_ms_60s", stats.longest_freeze_ms_60s.to_string()),'
    )
    overlay.literal(flutter, "Serialize snapshots with the existing quality event",
                    quality_event_before,
                    quality_event_t115.replace(decoded, decoded + freeze_fields),
                    previous=quality_event_t115)

    anchor = "  String? chroma;\n}"
    overlay.literal(model, "Expose nullable connection stats to Flutter", anchor, '''  String? chroma;
  String? delayAvg;
  String? delayMax;
  String? packetLoss;
  String? frameDelay;
  String? decoder;
  String? encoder;
  String? decoderBackend;
  bool? decoderHw;
  bool? cpuReadback;
  int? targetFps;
  double? receivedFps;
  double? decodedFps;
  int? freezeCount60s;
  int? longestFreezeMs60s;
  String? connPath;
  int? timelineTotalMs;
  Map<String, int>? timelinePhases;
}''')
    anchor = "      if (evt.containsKey('target_bitrate') &&"
    overlay.literal(model, "Read periodic connection snapshots from the quality event", anchor, '''      String? metric(String key, String? current) {
        if (!evt.containsKey(key)) return current;
        final value = evt[key];
        return value is String && value.isNotEmpty ? value : null;
      }

      _data.delayAvg = metric('delay_avg', _data.delayAvg);
      _data.delayMax = metric('delay_max', _data.delayMax);
      _data.packetLoss = metric('packet_loss', _data.packetLoss);
      _data.frameDelay = metric('frame_delay', _data.frameDelay);
      _data.decoder = metric('decoder', _data.decoder);
      _data.encoder = metric('encoder', _data.encoder);
      _parsePhaseAndFpsStats(evt, metric);
''' + anchor)
    anchor = '''      if (evt.containsKey('chroma') && (evt['chroma'] as String).isNotEmpty) {
        _data.chroma = evt['chroma'];
      }
      notifyListeners();
    } catch (e) {
      //
    }
  }
}'''
    overlay.literal(model, "Parse phase timeline and FPS breakdown keys in a dedicated helper", anchor, '''      if (evt.containsKey('chroma') && (evt['chroma'] as String).isNotEmpty) {
        _data.chroma = evt['chroma'];
      }
      notifyListeners();
    } catch (e) {
      //
    }
  }

  void _parsePhaseAndFpsStats(
    Map<String, dynamic> evt,
    String? Function(String, String?) metric,
  ) {
    bool? boolMetric(String key, bool? current) {
      if (!evt.containsKey(key)) return current;
      final value = evt[key];
      if (value is! String || value.isEmpty) return null;
      if (value == 'true') return true;
      if (value == 'false') return false;
      return null;
    }

    int? intMetric(String key, int? current) {
      if (!evt.containsKey(key)) return current;
      final value = evt[key];
      return value is String && value.isNotEmpty ? int.tryParse(value) : null;
    }

    double? doubleMetric(String key, double? current) {
      if (!evt.containsKey(key)) return current;
      final value = evt[key];
      return value is String && value.isNotEmpty
          ? double.tryParse(value)
          : null;
    }

    _data.decoderBackend = metric('decoder_backend', _data.decoderBackend);
    _data.decoderHw = boolMetric('decoder_hw', _data.decoderHw);
    _data.cpuReadback = boolMetric('cpu_readback', _data.cpuReadback);
    _data.targetFps = intMetric('target_fps', _data.targetFps);
    _data.receivedFps = doubleMetric('received_fps', _data.receivedFps);
    _data.decodedFps = doubleMetric('decoded_fps', _data.decodedFps);
    _data.freezeCount60s = intMetric('freeze_count_60s', _data.freezeCount60s);
    _data.longestFreezeMs60s =
        intMetric('longest_freeze_ms_60s', _data.longestFreezeMs60s);
    _data.connPath = metric('conn_path', _data.connPath);
    _data.timelineTotalMs = intMetric('timeline_total_ms', _data.timelineTotalMs);
    if (evt.containsKey('timeline_phases')) {
      final raw = evt['timeline_phases'];
      if (raw is String && raw.isNotEmpty) {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          _data.timelinePhases = {
            for (final entry in decoded.entries)
              if (entry.value is num) entry.key: (entry.value as num).toInt(),
          };
        }
      } else {
        _data.timelinePhases = null;
      }
    }
  }
}''')


def patch_video_recovery(overlay):
    proto = "libs/base/protos/message.proto"
    anchor = "  bool port_forward_mux = 3;"
    overlay.literal(proto, "Advertise fast video recovery", anchor,
                    anchor + "\n  bool md_fast_video_refresh = 100;")
    anchor = "message Misc {\n  oneof union {"
    overlay.literal(proto, "Mark an automatic per-display refresh", anchor,
                    "message Misc {\n  bool md_fast_video_refresh = 100;\n  oneof union {")

    anchor = "mod keyboard;"
    overlay.literal("src/lib.rs", "Include the video recovery rate limiter", anchor,
                    anchor + '\n#[path = "../custom/video_recovery.rs"]\nmod md_video_recovery;')

    client = "src/client.rs"
    anchor = "    discard_queue: Arc<RwLock<bool>>,\n    video_callback: F,"
    overlay.literal(client, "Pass the current round's fast refresh sender", anchor,
                    "    discard_queue: Arc<RwLock<bool>>,\n"
                    "    fast_refresh_sender: Option<tokio::sync::mpsc::UnboundedSender<Data>>,\n"
                    "    video_callback: F,")
    anchor = "    let is_view_camera = session.is_view_camera();"
    overlay.literal(client, "Limit decode-error requests per display", anchor, anchor +
                    "\n    let mut fast_refresh = crate::md_video_recovery::RefreshLimit::default();")
    anchor = '''                                    log::error!("handle video frame error, {}", e);
                                    session.refresh_video(display as _);'''
    overlay.literal(client, "Request fast recovery on a hard decode error", anchor, '''                                    log::error!("handle video frame error, {}", e);
                                    if let Some(sender) = &fast_refresh_sender {
                                        if fast_refresh.try_acquire(
                                            std::time::Instant::now(),
                                            crate::md_video_recovery::CONTROLLER_INTERVAL,
                                        )
                                        {
                                            let mut misc = Misc::new();
                                            misc.set_refresh_video_display(display as _);
                                            misc.md_fast_video_refresh = true;
                                            let mut msg = Message::new();
                                            msg.set_misc(misc);
                                            if sender.send(Data::Message(msg)).is_err() {
                                                log::trace!("Video recovery request after session closed");
                                            }
                                        }
                                    } else {
                                        session.refresh_video(display as _);
                                    }''')

    loop = "src/client/io_loop.rs"
    anchor = "    support_terminal: bool,"
    overlay.literal(loop, "Keep fast refresh support with this round's peer info", anchor,
                    anchor + "\n    md_fast_video_refresh: bool,")
    anchor = "        // Check features field for terminal support"
    overlay.literal(loop, "Read the peer's fast refresh capability", anchor, '''        self.peer_info.md_fast_video_refresh = pi
            .features
            .as_ref()
            .is_some_and(|features| features.md_fast_video_refresh);

''' + anchor)
    anchor = "            discard_queue,\n            move |display: usize,"
    overlay.literal(loop, "Enable fast recovery for capable peers", anchor,
                    "            discard_queue,\n"
                    "            self.peer_info.md_fast_video_refresh.then(|| self.sender.clone()),\n"
                    "            move |display: usize,")

    connection = "src/server/connection.rs"
    anchor = "            privacy_mode: privacy_mode::is_privacy_mode_supported(),"
    overlay.literal(connection, "Advertise support on video sessions", anchor,
                    anchor + "\n            md_fast_video_refresh: self.should_handle_render_broadcast_message(),")
    anchor = "                            self.refresh_video_display(Some(display as usize));"
    overlay.literal(connection, "Route the negotiated fast refresh", anchor, '''                            if misc.md_fast_video_refresh {
                                self.request_fast_video_refresh(display as usize);
                            } else {
                                self.refresh_video_display(Some(display as usize));
                            }''')
    anchor = "    fn refresh_video_display(&self, display: Option<usize>) {"
    overlay.literal(connection, "Pass a scoped fast refresh to the video service", anchor, '''    fn request_fast_video_refresh(&self, display: usize) {
        if let Some(server) = self.server.upgrade() {
            video_service::request_fast_refresh(
                &server.read().unwrap(),
                self.video_source(),
                display,
                self.inner.id,
            );
        }
    }

''' + anchor)

    video = "src/server/video_service.rs"
    anchor = "mod static_refresh;"
    overlay.literal(video, "Coalesce fast refresh requests per video service", anchor, anchor + '''

const OPTION_FAST_REFRESH: &str = "md_fast_refresh";

pub(super) fn request_fast_refresh(
    server: &Server,
    source: VideoSource,
    display: usize,
    conn_id: i32,
) {
    let name = get_service_name(source, display);
    if let Some(service) = server.services.get(&name).filter(|s| s.is_subed(conn_id)) {
        service.set_option(OPTION_FAST_REFRESH, service::SERVICE_OPTION_VALUE_TRUE);
    }
}

fn take_fast_refresh(
    sp: &GenericService,
    limit: &mut crate::md_video_recovery::RefreshLimit,
    unfed: bool,
    warmed_up: bool,
    latency_free: bool,
) -> bool {
    // A request that arrives too soon stays pending until the limit allows it:
    // the controller discards deltas until the next keyframe, so it must come.
    if !sp.is_option_true(OPTION_FAST_REFRESH)
        || !refresh_allowed(unfed, warmed_up, latency_free)
        || !limit.try_acquire(Instant::now(), crate::md_video_recovery::HOST_INTERVAL)
    {
        return false;
    }
    sp.set_option_bool(OPTION_FAST_REFRESH, false);
    log::trace!("Restarting video service for decoder recovery: {}", sp.name());
    true
}''')
    anchor = "    GenericService::run(&vs, run);"
    overlay.literal(video, "Keep the host limit across encoder restarts", anchor,
                    "    let mut fast_refresh = crate::md_video_recovery::RefreshLimit::default();\n"
                    "    GenericService::run(&vs, move |vs| run(vs, &mut fast_refresh));")
    anchor = "fn run(vs: VideoService) -> ResultType<()> {"
    overlay.literal(video, "Read the per-service recovery limit", anchor, '''fn run(
    vs: VideoService,
    fast_refresh: &mut crate::md_video_recovery::RefreshLimit,
) -> ResultType<()> {''')
    anchor = "        if codec_format != Encoder::negotiated_codec() {"
    overlay.literal(video, "Restart for decoder recovery without error backoff", anchor, '''        if take_fast_refresh(
            &sp,
            fast_refresh,
            first_frame,
            encoder_warmed_up,
            encoder.latency_free(),
        ) {
            return Ok(());
        }
''' + anchor)
    anchor = "            frame_controller.try_wait_next(&mut fetched_conn_ids, 300);"
    overlay.literal(video, "Check pending fast recovery during the frame fetch wait", anchor, anchor + '''
            if take_fast_refresh(
                &sp,
                fast_refresh,
                first_frame,
                encoder_warmed_up,
                encoder.latency_free(),
            ) {
                return Ok(());
            }''')


def patch_connecting_card(overlay, *, mac_waiting=False):
    """Session window: UU-style connecting card (flutter/lib/mydesk/remote/
    connecting_card.dart) instead of the Connecting... / waiting-for-image
    dialogs."""
    common = "flutter/lib/common.dart"
    anchor = ("    if (tag == null) {\n"
              "      tag = _tagCount.toString();\n"
              "      _tagCount++;\n"
              "    }\n"
              "    show((setState, close, context) {\n"
              "      cancel() {\n")
    previous = anchor.replace("    show((setState, close, context) {\n",
                              "    if (mdShowConnectingCard(this, text, // MYDESK_UI\n"
                              "        showCancel ? () { dismissAll(); onCancel?.call(); } : null, tag)) {\n"
                              "      return tag;\n"
                              "    }\n"
                              "    show((setState, close, context) {\n")
    card = previous
    if mac_waiting:
        card = previous.replace("    if (mdShowConnectingCard(this, text, // MYDESK_UI\n", """    final macWaitingMessage = showCancel && onCancel != null
        ? mdMacRemoteLoadingMessage(this, text)
        : null;
    if (macWaitingMessage == null && mdShowConnectingCard(this, text, // MYDESK_UI
""")
    overlay.literal(common, "MyDesk connecting card", anchor, card, previous=previous)
    model = "flutter/lib/models/model.dart"
    imp = "import 'package:flutter_hbb/utils/scale.dart';\n"
    card_import = imp + "import 'package:flutter_hbb/mydesk/remote/connecting_card.dart'; // MYDESK_UI\n"
    tab_import = "import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart' show DesktopTabController;\n"
    old_msgbox_import = "import 'package:flutter_hbb/mydesk/remote/native_msgbox.dart' show mdConnectionErrorContent;\n"
    msgbox_import = ("import 'package:flutter_hbb/mydesk/remote/native_msgbox.dart'"
                     " show mdConnectionErrorContent, mdMsgTitle;\n")
    overlay.literal(
        model, "MyDesk connecting card import", imp,
        card_import + tab_import + msgbox_import,
        previous=(card_import, card_import + tab_import + old_msgbox_import),
    )
    old = ("    dialogManager.show(\n"
           "      (setState, close, context) => CustomAlertDialog(\n"
           "          title: null,\n"
           "          content: SelectionArea(child: msgboxContent(type, title, text)),\n")
    previous = ("    dialogManager.show(\n"
                "      (setState, close, context) => mdConnectingCardFor( // MYDESK_UI\n"
                "              MdConnectingStage.screen, onClose) ??\n"
                "          CustomAlertDialog(\n"
                "          title: null,\n"
                "          content: SelectionArea(child: msgboxContent(type, title, text)),\n")
    card = previous
    if mac_waiting:
        card = previous.replace("      (setState, close, context) => mdConnectingCardFor( // MYDESK_UI\n",
                                "      (setState, close, context) =>\n"
                                "          mdMacRemoteWaitingForImage(dialogManager, onClose) ??\n"
                                "          mdConnectingCardFor( // MYDESK_UI\n")
    overlay.literal(model, "MyDesk waiting-for-image card", old, card, previous=previous)


def patch_macos_remote_connecting(overlay):
    module = "package:flutter_hbb/mydesk/remote/macos_remote_connecting.dart"
    common = "flutter/lib/common.dart"
    model = "flutter/lib/models/model.dart"
    remote = "flutter/lib/desktop/pages/remote_page.dart"
    for path, anchor in (
        (common, "import 'package:flutter_hbb/mydesk/remote/connecting_card.dart'; // MYDESK_UI\n"),
        (model, "import 'package:flutter_hbb/mydesk/remote/native_msgbox.dart' show mdConnectionErrorContent, mdMsgTitle;\n"),
        (remote, "import 'package:desktop_multi_window/desktop_multi_window.dart';\n"),
    ):
        overlay.literal(path, "import the SwiftUI connection waiting view", anchor,
                        anchor + f"import '{module}'; // MYDESK_UI\n")

    anchor = """      return CustomAlertDialog(
        content: Container(
            constraints: const BoxConstraints(maxWidth: 240),
"""
    overlay.literal(common, "retain the session loading dialog fallback", anchor,
                    anchor.replace("return CustomAlertDialog", "final loading = CustomAlertDialog"))
    anchor = """        onCancel: showCancel ? cancel : null,
      );
    }, tag: tag);
"""
    overlay.literal(common, "show SwiftUI during connection or password submission", anchor,
                    anchor.replace("    }, tag: tag);", """      if (macWaitingMessage == null) return loading;
      final fallback = text == 'Connecting...'
          ? mdConnectingCardFor(MdConnectingStage.connecting, cancel) ?? loading
          : loading;
      return mdMacRemoteWaitingDialog(this, macWaitingMessage, fallback);
    }, tag: tag);"""))

    anchor = "    _ffi.canvasModel.initializeEdgeScrollFallback(this);\n"
    overlay.literal(remote, "associate SwiftUI connection progress with its remote tab", anchor,
                    anchor + "    final macWaitingGeneration = mdAttachMacRemoteConnecting(_ffi);\n")
    anchor = """      _ffi.dialogManager
          .showLoading(translate('Connecting...'), onCancel: closeConnection);
"""
    skip_stale = """      if (macWaitingGeneration != null &&
          (!mounted || !mdMacRemoteInitialWaitingIsCurrent(_ffi, macWaitingGeneration))) {
        return;
      }
"""
    overlay.literal(remote, "cancel initial progress by its remote tab key", anchor,
                    skip_stale + """      final peerId = widget.id;
      _ffi.dialogManager.showLoading(translate('Connecting...'),
          onCancel: isWindows || isMacOS
              ? () => closeConnection(id: peerId)
              : closeConnection);
""", previous=skip_stale + anchor)

    anchor = """    clearPermissions();
    dialogManager.dismissAll();
    dialogManager.showLoading(translate('Connecting...'),
        onCancel: closeConnection);
"""
    overlay.literal(model, "cancel reconnect progress by its remote tab key", anchor,
                    """    clearPermissions();
    dialogManager.dismissAll();
    final peerId = parent.target?.id;
    dialogManager.showLoading(translate('Connecting...'), onCancel: () {
      if ((isWindows || isMacOS) && desktopType == DesktopType.remote) {
        if (peerId != null) closeConnection(id: peerId);
      } else {
        closeConnection();
      }
    });
""")

    anchor = """  void showConnectedWaitingForImage(OverlayDialogManager dialogManager,
      SessionID sessionId, String type, String title, String text) {
    onClose() {
      closeConnection();
    }
"""
    overlay.literal(model, "cancel first-frame progress by its remote tab key", anchor,
                    """  void showConnectedWaitingForImage(OverlayDialogManager dialogManager,
      SessionID sessionId, String type, String title, String text) {
    final peerId = parent.target?.id;
    onClose() {
      if ((isWindows || isMacOS) && desktopType == DesktopType.remote) {
        if (peerId != null) closeConnection(id: peerId);
      } else {
        closeConnection();
      }
    }
""")


def patch_winui_session_disconnect(overlay):
    model = "flutter/lib/models/model.dart"
    anchor = "    final showNoteEdit = noteAllowed && !hasRetry;\n"
    overlay.literal(model, "WinUI explicit disconnect card", anchor, anchor + """    final disconnectFfi = parent.target;
    if (!hasRetry && disconnectFfi != null &&
        mdShowWindowsDisconnected(disconnectFfi, type, title, text, link,
            onClose: () async {
              if (showNoteEdit) {
                await showConnEndAuditDialogCloseCanceled(
                    ffi: disconnectFfi, type: type, title: title, text: text);
              }
              if (!disconnectFfi.closed) closeConnection(id: disconnectFfi.id);
            })) {
      _timer?.cancel();
      _timer = null;
      _reconnects = 1;
      _offlineReconnectStartTime = null;
      return;
    }
""")
    anchor = "import 'package:flutter_hbb/mydesk/remote/macos_remote_connecting.dart'; // MYDESK_UI\n"
    overlay.literal(model, "WinUI disconnect card import", anchor, anchor +
                    "import 'package:flutter_hbb/mydesk/remote/native_msgbox.dart' show mdShowWindowsDisconnected; // MYDESK_UI\n")


def patch_macos_remote_password(overlay):
    model = "flutter/lib/models/model.dart"
    anchor = "import 'package:flutter_hbb/utils/scale.dart';\n"
    overlay.literal(model, "import the SwiftUI remote password bridge", anchor,
                    "import 'package:flutter_hbb/common/formatter/id_formatter.dart' show formatID;\n"
                    "import 'package:flutter_hbb/mydesk/i18n/i18n.dart' show MdI18n, MdLang;\n"
                    "import 'package:flutter_hbb/mydesk/native/md_native.dart'\n"
                    "    show mdNativeAlert, mdNativeAlertsAvailable, mdNativeDismissCount;\n"
                    + anchor)
    anchor = "      parent.target?.inputModel.setRelativeMouseMode(false);\n    }\n\n"
    overlay.literal(model, "route remote desktop passwords to SwiftUI", anchor,
                    anchor + """    if (isMacOS &&
        desktopType == DesktopType.remote &&
        mdNativeAlertsAvailable &&
        (type == 'input-password' || type == 're-input-password')) {
      unawaited(_showMacRemotePassword(
        parent.target!, sessionId, peerId,
        retry: type == 're-input-password'
            ? (title: title as String, message: text as String)
            : null,
      ));
      return;
    }

""")
    overlay.block(model, "handle the SwiftUI remote password reply",
                  "  /// Handle the message box event based on [evt] and [id].\n",
                  """  // MYDESK_MAC_REMOTE_PASSWORD
  Future<void> _showMacRemotePassword(
    FFI session,
    SessionID sessionId,
    String peerId, {
    ({String title, String message})? retry,
  }) async {
    final dialogs = session.dialogManager;
    dialogs.dismissAll();
    final generation = mdNativeDismissCount(dialogs);
    bool current() =>
        !session.closed && mdNativeDismissCount(dialogs) == generation;
    void cancel() => closeConnection(id: peerId);

    if (retry != null) {
      final reply = await mdNativeAlert(
        title: translate(retry.title),
        message: translate(retry.message),
        buttons: [translate('Retry'), translate('Cancel')],
        style: 'remote-password',
        cancel: 1,
        owner: dialogs,
      );
      if (!current()) return;
      if (reply == null) {
        wrongPasswordDialog(sessionId, dialogs, 're-input-password',
            retry.title, retry.message, ffi: session);
        return;
      }
      if (reply.button == 1) cancel();
      if (reply.button != 0) return;
    }

    final remember = await bind.sessionGetRemember(sessionId: sessionId) ?? false;
    if (!current()) return;
    final id = formatID(peerId);
    final (title, message, showPassword, hidePassword) = switch (MdI18n.current) {
      MdLang.zhCN => (
          '输入对方的验证码',
          '正在连接 ID $id。验证码在对方的“远程协助”页里。',
          '显示验证码',
          '隐藏验证码',
        ),
      MdLang.zhTW => (
          '輸入對方的驗證碼',
          '正在連線至 ID $id。驗證碼在對方的「遠端協助」頁面。',
          '顯示驗證碼',
          '隱藏驗證碼',
        ),
      MdLang.en => (
          'Enter the other device’s passcode',
          'Connecting to ID $id. Find the passcode on the other device’s Remote Assistance page.',
          'Show passcode',
          'Hide passcode',
        ),
    };
    final reply = await mdNativeAlert(
      title: title,
      message: message,
      buttons: [translate('Connect'), translate('Cancel')],
      style: 'remote-password',
      cancel: 1,
      checkbox: translate('Remember password'),
      checked: remember,
      input: (
        secure: true,
        placeholder: translate('Verification code'),
        value: '',
      ),
      inputVisibility: (show: showPassword, hide: hidePassword),
      owner: dialogs,
    );
    if (!current()) return;
    if (reply == null) {
      enterPasswordDialog(sessionId, dialogs, ffi: session);
      return;
    }
    if (reply.button == 1) {
      cancel();
      return;
    }
    final password = reply.text.trim();
    if (reply.button == 0 && password.isNotEmpty) {
      session.login('', '', sessionId, password, reply.checked);
      dialogs.showLoading(translate('Logging in...'), onCancel: cancel);
    }
  }
  // MYDESK_MAC_REMOTE_PASSWORD_END

""", "  // MYDESK_MAC_REMOTE_PASSWORD\n", "  // MYDESK_MAC_REMOTE_PASSWORD_END\n")

    alert = "flutter/lib/mydesk/native/md_native.dart"
    for default in ("", " = false"):
        anchor = (f"  bool checked{default},\n"
                  "  ({bool secure, String placeholder, String value})? input,\n")
        overlay.literal(alert, "pass the password visibility labels", anchor,
                        anchor + "  ({String show, String hide})? inputVisibility,\n")
    anchor = "        destructive, checkbox, checked, input, countdown, lanVerification);\n"
    overlay.literal(alert, "forward the password visibility labels", anchor,
                    "        destructive, checkbox, checked, input, inputVisibility, countdown, lanVerification);\n")
    anchor = "        'value': input.value,\n"
    overlay.literal(alert, "send the password visibility labels to AppKit", anchor,
                    anchor + "        if (inputVisibility != null) 'showPassword': inputVisibility.show,\n"
                    "        if (inputVisibility != null) 'hidePassword': inputVisibility.hide,\n")


def patch_windows_session_dialogs(overlay):
    model = "flutter/lib/models/model.dart"
    imp = "import 'package:tuple/tuple.dart';\n"
    overlay.literal(
        model, "MyDesk self-requested session close import", imp,
        imp + "import 'package:flutter_hbb/mydesk/remote_sessions/remote_sessions.dart' show mdSelfRequestedClose;\n",
    )
    anchor = "    final text = evt['text'];\n"
    overlay.literal(
        model, "Close quietly when this device ended its own session", anchor,
        anchor +
        "    if (mdSelfRequestedClose(peerId, text)) { // MYDESK\n"
        "      closeConnection(id: peerId);\n"
        "      return;\n"
        "    }\n",
    )
    anchor = ("    final link = evt['link'];\n\n"
              "    // The peer-gone detector reconnects")
    overlay.literal(
        model, "Ignore late errors after a Windows remote tab closes", anchor,
        "    final link = evt['link'];\n\n"
        "    if (isWindows && desktopType == DesktopType.remote &&\n"
        "        title == 'Connection Error' &&\n"
        "        (!Get.isRegistered<DesktopTabController>() ||\n"
        "            Get.find<DesktopTabController>().widget(peerId) == null)) {\n"
        "      return;\n"
        "    }\n\n"
        "    // The peer-gone detector reconnects",
    )
    anchor = ("    dialogManager.show(tag: '$sessionId-$type', (setState, close, context) {\n"
              "      onClose() {\n"
              "        closeConnection();\n"
              "        close();")
    overlay.literal(
        model, "Clear progress before the Windows relay error", anchor,
        "    final mdConnectionError = isWindows && title == 'Connection Error';\n"
        "    if (mdConnectionError) dialogManager.dismissAll();\n" + anchor,
    )
    anchor = ("      return CustomAlertDialog(\n"
              "        title: null,\n"
              "        content: msgboxContent(type, title, text2),\n")
    relay_body = ("        content: mdConnectionError\n"
                  "            ? mdConnectionErrorContent(text2)\n"
                  "            : msgboxContent(type, title, text2),\n")
    overlay.literal(
        model, "Use the MyDesk title and body for Windows relay errors", anchor,
        "      return CustomAlertDialog(\n"
        "        title: mdConnectionError ? Text(mdMsgTitle(title, text2)) : null,\n" + relay_body,
        previous="      return CustomAlertDialog(\n"
                 "        title: mdConnectionError ? Text(translate(title)) : null,\n" + relay_body,
    )
    anchor = ("  dialogManager.show(\n"
              "    (setState, close, context) => CustomAlertDialog(\n"
              "      title: null,\n"
              "      content: SelectionArea(child: msgboxContent(type, title, text)),\n"
              "      actions: buttons,\n")
    common_conn_error = ("  final mdConnectionError = isWindows && title == 'Connection Error';\n"
                         "  dialogManager.show(\n"
                         "    (setState, close, context) => CustomAlertDialog(\n"
                         "      title: mdConnectionError ? Text(translate(title)) : null,\n"
                         "      content: mdConnectionError\n"
                         "          ? mdConnectionErrorContent(text)\n"
                         "          : SelectionArea(child: msgboxContent(type, title, text)),\n"
                         "      actions: buttons,\n")
    overlay.literal(
        "flutter/lib/common.dart", "Use the MyDesk title and body for Windows connection errors", anchor,
        common_conn_error.replace("Text(translate(title))", "Text(mdMsgTitle(title, text))"),
        previous=common_conn_error,
    )


def patch_overlay_dialog_tracking(overlay):
    """Main-window OverlayDialogManager dialogs keep the macOS native shell
    inert and the Flutter view visible while they are up."""
    anchor = "    overlayState.insert(dialog.entry!);\n"
    overlay.literal(
        "flutter/lib/common.dart", "MyDesk track overlay dialogs", anchor,
        anchor + "    mdTrackOverlayDialog(identical(this, gFFI.dialogManager), // MYDESK_UI\n"
        "        dialog.completer.future);\n",
    )
    # Reusing a tag dropped the old dialog without completing it: its entry
    # stayed in the overlay and the tracked count above never fell back to 0,
    # leaving the native top bar and sidebar inert until a restart.
    anchor = "    final dialog = Dialog<T>();\n    _dialogs[dialogTag] = dialog;\n"
    overlay.literal(
        "flutter/lib/common.dart", "MyDesk close a dialog whose tag is reused", anchor,
        "    _dialogs.remove(dialogTag)?.complete(null); // MYDESK_UI\n" + anchor,
    )


def patch_native_bot_toasts(overlay):
    """Account / address book toasts go through mdBotToast (native HUD on
    macOS with the native shell; BotToast otherwise)."""
    imp = "import 'package:bot_toast/bot_toast.dart';\n"
    for path, count in (("flutter/lib/models/user_model.dart", 1),
                        ("flutter/lib/models/ab_model.dart", 14)):
        overlay.literal(
            path, "MyDesk native toast import", imp,
            "// ignore: unused_import\n" + imp +
            "import '../mydesk/native/md_native.dart' show mdBotToast; // MYDESK_UI\n",
        )
        overlay.literal(path, "MyDesk native toasts", "BotToast.showText(",
                        "mdBotToast(", count=count)


def patch_shared_login_and_password_dialogs(overlay, brand):
    upstream = """// call this directly
Future<bool?> loginDialog() {
  final activeDialog = _activeLoginDialog;
  if (activeDialog != null) {
    return activeDialog;
  }
  final dialog = _openLoginDialogOnce();
  _activeLoginDialog = dialog;
  return dialog;
}

Future<bool?> _openLoginDialogOnce() async {
  try {
    return await _openLoginDialog();
  } finally {"""
    previous = """/// Shares one in-flight login between Flutter and native presenters.
Future<bool?> loginDialog({
  Future<bool?> Function(Future<bool?> Function())? present,
}) {
  final activeDialog = _activeLoginDialog;
  if (activeDialog != null) {
    return activeDialog;
  }
  final dialog = _openLoginDialogOnce(present);
  _activeLoginDialog = dialog;
  return dialog;
}

Future<bool?> _openLoginDialogOnce(
    Future<bool?> Function(Future<bool?> Function())? present) async {
  try {
    return await (present?.call(_openLoginDialog) ?? _openLoginDialog());
  } finally {"""
    replacement = previous
    if brand.get("ui", "mydesk") == "mydesk":
        replacement = previous.replace(
            "    return await (present?.call(_openLoginDialog) ?? _openLoginDialog());",
            """    final presenter = present ??
        (isDesktop && desktopType == DesktopType.main && !bind.isIncomingOnly()
            ? mdPresentLogin
            : null);
    return await (presenter?.call(_openLoginDialog) ?? _openLoginDialog());""",
        )
    overlay.literal(
        "flutter/lib/common/widgets/login.dart",
        "share one in-flight login between Flutter and native presenters",
        upstream, replacement, previous=previous,
    )
    # Callers can wait until the dialog is open (it was fire-and-forget).
    overlay.literal(
        "flutter/lib/desktop/pages/desktop_home_page.dart",
        "setPasswordDialog returns its future",
        "void setPasswordDialog({VoidCallback? notEmptyCallback}) async {",
        "Future<void> setPasswordDialog({VoidCallback? notEmptyCallback}) async {")


def patch_macos_clipboard(overlay):
    source = "src/clipboard.rs"
    context = "libs/clipboard/src/platform/unix/macos/pasteboard_context.rs"
    lock = "        let _lock = ARBOARD_MTX.lock().unwrap();\n"
    host_owner = """        #[cfg(target_os = "macos")]
        if side == ClipboardSide::Host
            && !force
            && formats.iter().any(|f| matches!(f, ClipboardFormat::ImageRgba))
        {
            // Avoid asking AppKit to materialize images we would discard.
            let owner_format = [ClipboardFormat::Special(RUSTDESK_CLIPBOARD_OWNER_FORMAT)];
            if self.get_formats(&owner_format)?.iter().any(|data| {
                matches!(data, ClipboardData::Special((_, owner)) if side.is_owner(owner))
            }) {
                return Ok(vec![]);
            }
        }
"""
    read = """        let data = self.get_formats(formats)?;
        if data.is_empty() {"""
    # Upstream 1.5.5 dropped the file-url ownership probe (#17476: it crashed
    # AppKit); only our own host-owner check remains, under the lock.
    overlay.literal(source, "serialize macOS ownership checks and format reads",
                    lock + read, lock + host_owner + read)

    overlay.literal("libs/clipboard/src/lib.rs", "share the macOS pasteboard mutex",
                    "pub mod platform;\n",
                    """pub mod platform;

/// Serializes AppKit pasteboard access across the clipboard backends.
#[cfg(target_os = "macos")]
pub static MACOS_PASTEBOARD_LOCK: Mutex<()> = Mutex::new(());
""")
    overlay.literal(source, "use the shared pasteboard mutex and local macOS listener",
                    """#[cfg(not(target_os = "android"))]
lazy_static::lazy_static! {
    static ref ARBOARD_MTX: Arc<Mutex<()>> = Arc::new(Mutex::new(()));""",
                    """#[cfg(target_os = "macos")]
use clipboard::MACOS_PASTEBOARD_LOCK as ARBOARD_MTX;
#[cfg(target_os = "macos")]
#[path = "../custom/macos_clipboard.rs"]
mod macos_clipboard;

#[cfg(not(any(target_os = "android", target_os = "macos")))]
lazy_static::lazy_static! {
    static ref ARBOARD_MTX: Arc<Mutex<()>> = Arc::new(Mutex::new(()));
}

#[cfg(not(target_os = "android"))]
lazy_static::lazy_static! {""")
    overlay.literal(source, "serialize opening arboard on macOS",
                    "            board = arboard::Clipboard::new()?;",
                    """            #[cfg(target_os = "macos")]
            let _lock = ARBOARD_MTX.lock().unwrap();
            board = arboard::Clipboard::new()?;""")
    overlay.literal(source, "select the macOS polling backend",
                    "    use clipboard_master::{CallbackResult, ClipboardHandler, Master, Shutdown};",
                    """    #[cfg(target_os = "macos")]
    use super::macos_clipboard::{start as start_clipboard_master_thread, Shutdown};
    use clipboard_master::{CallbackResult, ClipboardHandler};
    #[cfg(not(target_os = "macos"))]
    use clipboard_master::{Master, Shutdown};""")
    overlay.literal(source, "keep clipboard-master on the other platforms",
                    "    fn start_clipboard_master_thread(\n",
                    '    #[cfg(not(target_os = "macos"))]\n    fn start_clipboard_master_thread(\n')

    overlay.literal(context, "serialize opening the macOS file pasteboard",
                    """    let pasteboard: Option<Id<NSPasteboard>> =
        unsafe { msg_send_id![NSPasteboard::class(), generalPasteboard] };""",
                    """    let pasteboard: Option<Id<NSPasteboard>> = {
        let _lock = crate::MACOS_PASTEBOARD_LOCK.lock().unwrap();
        unsafe { msg_send_id![NSPasteboard::class(), generalPasteboard] }
    };""")
    overlay.literal(context, "serialize publishing the lazy file URL",
                    "            self.pasteboard.clearContents();",
                    """            let _lock = crate::MACOS_PASTEBOARD_LOCK.lock().unwrap();
            self.pasteboard.clearContents();""")


def patch_crash_restart(overlay):
    # The crash handler exited with 0, so launchd (KeepAlive SuccessfulExit
    # = false) and other supervisors treated a segfault as a clean quit and
    # never restarted the server: the device stayed offline until reboot.
    overlay.literal("libs/base/src/platform/mod.rs", "exit non-zero after a crash so supervisors restart the server",
                    "            callback()\n        }\n    }\n    exit(0);",
                    "            callback()\n        }\n    }\n    exit(1);")


def patch_graceful_presence(overlay):
    proto = "libs/hbb_common/protos/rendezvous.proto"
    anchor = "  repeated string peers = 2;"
    overlay.literal(proto, "Remember the previous online bitmap", anchor,
                    anchor + "\n  bytes previous_presence = 100;")
    anchor = "message OnlineResponse {\n  bytes states = 1;\n}"
    overlay.literal(proto, "Presence watch capability and quit request", anchor, """message OnlineResponse {
  bytes states = 1;
  bool presence_watch = 100;
}

message PresenceOffline {
  string id = 1;
  bytes proof = 2;
  bool accepted = 3;
}""")
    anchor = "    OnlineResponse online_response = 24;"
    overlay.literal(proto, "Presence offline message", anchor,
                    anchor + "\n    PresenceOffline presence_offline = 101;")
    anchor = "mod rendezvous_mediator;"
    overlay.literal("src/lib.rs", "Add graceful host presence module", anchor,
                    anchor + '''
mod md_presence {
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/presence.rs"));
}''')
    med = "src/rendezvous_mediator.rs"
    anchor = '                && !crate::platform::installing_service()'
    overlay.literal(med, "Keep rendezvous registration stopped during quit", anchor,
                    anchor + '\n                && !crate::md_presence::quitting()')
    for anchor in (
        "        // Throttle register_pk when the device is awaiting deployment:",
        "        let solving = SOLVING_PK_MISMATCH.lock().await;\n        if !(solving.is_empty()",
    ):
        overlay.literal(med, "Stop sending authenticated heartbeats on quit", anchor,
                        """        if crate::md_presence::quitting() {
            return Ok(());
        }
""" + anchor)
    server = "src/server.rs"
    anchor = "    let addr = hbb_common::try_into_v4(addr);"
    overlay.literal(server, "Reject new inputs while the worker quits", anchor,
                    '''    if crate::md_presence::quitting() {
        bail!("The remote-control host is quitting");
    }
''' + anchor)
    ipc = "src/ipc.rs"
    anchor = "    UserSid(Option<u32>),"
    overlay.literal(ipc, "Windows quit differs from a service restart", anchor,
                    '    #[cfg(windows)]\n    MyDeskHostQuit,\n' + anchor)
    anchor = ('                                    #[cfg(target_os = "macos")]\n'
              '                                    if postfix.is_empty() && matches!(&data, Data::MyDeskAgentQuit) {')
    windows_quit = """                                    #[cfg(windows)]
                                    if postfix.is_empty() && is_server() && matches!(&data, Data::MyDeskHostQuit) {
                                        crate::md_presence::announce_quit().await;
                                        crate::server::input_service::fix_key_down_timeout_at_exit();
                                        let _ = privacy_mode::turn_off_privacy(0, Some(PrivacyModeState::OffByPeer));
                                        crate::md_presence::exit_after_quit();
                                    }
"""
    overlay.literal(ipc, "Announce offline only on a user-requested Windows quit", anchor,
                    windows_quit + anchor,
                    previous=windows_quit.replace("crate::md_presence::exit_after_quit();",
                                                  "std::process::exit(0);") + anchor)
    path = "src/client.rs"
    anchor = "pub mod peer_online {"
    overlay.literal(path, "Cache the last presence bitmap for long polling", anchor,
                    anchor + '''
    include!(concat!(env!("CARGO_MANIFEST_DIR"), "/custom/presence_query.rs"));
''')
    anchor = "        msg_out.set_online_request(OnlineRequest {\n            id: Config::get_id(),\n            peers: ids.clone(),"
    overlay.literal(path, "Ask the server to wake when the bitmap changes", anchor,
                    '''        let query_scope = Config::get_rendezvous_server();
        let previous_presence = previous_presence(&query_scope, ids).await;
''' + anchor + "\n            previous_presence,")
    anchor = "                        let mut onlines = Vec::new();\n                        let mut offlines = Vec::new();"
    overlay.literal(path, "Store successful presence updates", anchor,
                    '''                        save_presence(&query_scope, ids, &states, online_response.presence_watch);
''' + anchor)
    anchor = "            let query_timeout = std::time::Duration::from_millis(3_000);"
    overlay.literal(path, "Allow the bounded presence watch to return", anchor,
                    "            let query_timeout = std::time::Duration::from_millis(4_500);")


def patch_fast_presence(overlay):
    # hbbs reports a peer online while its last registration is under 30 s
    # old. Registering every 5 s instead of 15 s makes 上线 appear sooner and,
    # once every device runs this, lets hbbs drop its offline window.
    overlay.literal(CONFIG, "register with hbbs every 5 s",
                    "pub const REG_INTERVAL: i64 = 15_000;",
                    "pub const REG_INTERVAL: i64 = 5_000;")


def patch_mydesk_themes(overlay):
    overlay.literal(
        CONFIG,
        "MyDesk desktop view defaults to adaptive scaling",
        '            #[cfg(not(any(target_os = "android", target_os = "ios")))]\n'
        '            keys::OPTION_VIEW_STYLE => self.get_string(key, "original", vec!["adaptive"]),',
        '            #[cfg(not(any(target_os = "android", target_os = "ios")))]\n'
        '            keys::OPTION_VIEW_STYLE => self.get_string(key, "adaptive", vec!["original"]),',
    )
    main = "flutter/lib/main.dart"
    anchor = "import 'package:flutter_hbb/common/widgets/overlay.dart';\n"
    overlay.literal(main, "macOS MyDesk theme import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/theme.dart' show mdMacDarkTheme;\n")
    for indent in ("      ", "          "):
        theme = f"{indent}theme: MyTheme.lightTheme,\n"
        overlay.literal(main, f"MyDesk dark theme ({len(indent)})",
                        theme + f"{indent}darkTheme: MyTheme.darkTheme,",
                        theme + f"{indent}darkTheme: isMacOS ? mdMacDarkTheme() : "
                        "(isWindows ? MyTheme.darkTheme : MyTheme.lightTheme), // MYDESK_UI",
                        previous=(
                            theme + f"{indent}darkTheme: MyTheme.lightTheme, // MYDESK_UI",
                            theme + f"{indent}darkTheme: isMacOS ? mdMacDarkTheme() : MyTheme.lightTheme, // MYDESK_UI",
                        ))


def patch_file_pane_uu(overlay):
    # UU's panes (#widgetFileTransfer) have no platform tile header and no
    # in-pane send button: names and 发送 live in the window header.
    fm = "flutter/lib/desktop/pages/file_manager_page.dart"
    overlay.literal(fm, "UU panes: no platform header",
                    "          // symbols\n          PreferredSize(",
                    "          // symbols\n          if (isWeb) // MYDESK_UI: UU panes have no platform header\n          PreferredSize(")
    overlay.literal(fm, "UU panes: sending lives in the header",
                    "              Obx(() => ElevatedButton.icon(\n                    style: ButtonStyle(\n                      padding: MaterialStateProperty.all<EdgeInsetsGeometry>(\n                          isLocal",
                    "              if (isWeb) // MYDESK_UI: sending lives in the header\n              Obx(() => ElevatedButton.icon(\n                    style: ButtonStyle(\n                      padding: MaterialStateProperty.all<EdgeInsetsGeometry>(\n                          isLocal")
    overlay.literal(fm, "UU panes: card padding",
                    "      margin: const EdgeInsets.all(16.0),\n      padding: const EdgeInsets.all(8.0),\n      child: Column(\n        crossAxisAlignment: CrossAxisAlignment.start,\n        children: [\n          headTools(),",
                    "      margin: EdgeInsets.all(isWeb ? 16.0 : 0), // MYDESK_UI\n      padding: EdgeInsets.all(isWeb ? 8.0 : 12.0),\n      child: Column(\n        crossAxisAlignment: CrossAxisAlignment.start,\n        children: [\n          headTools(),")


def patch_even_leading(overlay):
    # The theme's body styles use height 1.25 with Flutter's default
    # proportional leading, which hands most of the extra space to the top of
    # PingFang's tall ascent: Chinese labels sat ~1 px low in every pill and
    # button. Split it evenly so text is centred like UU.
    common = "flutter/lib/common.dart"
    ev = ", leadingDistribution: TextLeadingDistribution.even"
    overlay.literal(common, "even leading: light bodySmall",
                    "bodySmall: TextStyle(fontSize: 12, color: Colors.black87, height: 1.25),",
                    f"bodySmall: TextStyle(fontSize: 12, color: Colors.black87, height: 1.25{ev}), // MYDESK_UI")
    overlay.literal(common, "even leading: light bodyMedium",
                    "            TextStyle(fontSize: 14, color: Colors.black87, height: 1.25),",
                    f"            TextStyle(fontSize: 14, color: Colors.black87, height: 1.25{ev}), // MYDESK_UI")
    overlay.literal(common, "even leading: dark bodySmall",
                    "      bodySmall: TextStyle(fontSize: 12, height: 1.25),",
                    f"      bodySmall: TextStyle(fontSize: 12, height: 1.25{ev}), // MYDESK_UI")
    overlay.literal(common, "even leading: dark bodyMedium",
                    "      bodyMedium: TextStyle(fontSize: 14, height: 1.25),",
                    f"      bodyMedium: TextStyle(fontSize: 14, height: 1.25{ev}), // MYDESK_UI")


def patch_file_path_bar_uu(overlay):
    # UU path bar and row icons: flat 36x36 (Windows) / 28x28 (macOS) path
    # buttons, a white 4 px path box, a small chevron between crumbs, the
    # 此电脑 icon and per-type file icons in UU's colours.
    fm = "flutter/lib/desktop/pages/file_manager_page.dart"
    overlay.literal(fm, "UU path bar buttons",
                    "import 'package:flutter_hbb/desktop/widgets/menu_button.dart';\n",
                    "import 'package:flutter_hbb/mydesk/tools/file_path_bar.dart'; // MYDESK_UI: UU path bar buttons and file icons\n")
    overlay.literal(fm, "UU path box",
                    "                    decoration: BoxDecoration(\n                      color: Theme.of(context).cardColor,\n                      borderRadius: BorderRadius.all(\n                        Radius.circular(8.0),\n                      ),\n                    ),\n                    child: Padding(\n                      padding: EdgeInsets.symmetric(vertical: 2.5),",
                    "                    height: isWeb ? null : mdPathBarHeight, // MYDESK_UI: UU path box\n                    decoration: isWeb\n                        ? BoxDecoration(\n                            color: Theme.of(context).cardColor,\n                            borderRadius: BorderRadius.all(\n                              Radius.circular(8.0),\n                            ),\n                          )\n                        : mdPathBoxDecoration(),\n                    child: Padding(\n                      padding: EdgeInsets.symmetric(vertical: isWeb ? 2.5 : 0),")
    overlay.literal(fm, "UU crumb chevron",
                    "                      divider: const Icon(Icons.keyboard_arrow_right_rounded),",
                    "                      divider: isWeb // MYDESK_UI\n                          ? const Icon(Icons.keyboard_arrow_right_rounded)\n                          : mdPathChevron(),")
    overlay.literal(fm, "UU this PC",
                    "  final color = Theme.of(context).iconTheme.color?.withOpacity(0.7);\n  return Row(children: [",
                    "  if (!isWeb) return mdThisPcLabel(translate('This PC'), textStyle); // MYDESK_UI\n  final color = Theme.of(context).iconTheme.color?.withOpacity(0.7);\n  return Row(children: [")
    overlay.literal(fm, "UU file row icons",
                    "                                      child: Row(children: [\n                                        entry.isDrive\n",
                    "                                      child: Row(children: [\n                                        if (!isWeb) // MYDESK_UI: UU file type icons\n                                          MdFileIcon(\n                                                  name: entry.name,\n                                                  isFile: entry.isFile,\n                                                  isDrive: entry.isDrive)\n                                              .marginOnly(left: isWindows ? 4 : 6, right: 8)\n                                        else\n                                        entry.isDrive\n")


def patch_file_list_mac_uu(overlay):
    # UU Mac 文件传输 (measured from its window): 22 pt striped rows, a 28 pt
    # header with lines, the full path with a folder icon in a pop-up bezel
    # and a blue stepper instead of breadcrumbs.
    consts = "flutter/lib/consts.dart"
    overlay.literal(consts, "UU Mac file rows",
                    "const double kDesktopFileTransferRowHeight = 30.0;\nconst double kDesktopFileTransferHeaderHeight = 25.0;",
                    "// MYDESK_UI: UU Mac file lists use 22 pt rows and a 28 pt header.\nfinal double kDesktopFileTransferRowHeight = (!isWeb && isMacOS) ? 22.0 : 30.0;\nfinal double kDesktopFileTransferHeaderHeight = (!isWeb && isMacOS) ? 28.0 : 25.0;")
    fm = "flutter/lib/desktop/pages/file_manager_page.dart"
    overlay.literal(fm, "UU Mac full path",
                    "                    child: BreadCrumb(\n                      items: items,",
                    "                    child: (!isWeb && isMacOS) // MYDESK_UI: UU Mac shows the full path\n                        ? mdMacPathLabel(controller.directory.value.path,\n                            thisPc: controller.options.value.isWindows &&\n                                controller.directory.value.path == '/',\n                            pcLabel: translate('This PC'))\n                        : BreadCrumb(\n                      items: items,")
    overlay.literal(fm, "UU Mac path stepper",
                    "                ActionIcon(\n                  message: \"\",\n                  icon: Icons.keyboard_arrow_down_rounded,",
                    "                mdPathDropButton( // MYDESK_UI: UU Mac pop-up stepper\n                  message: \"\",\n                  icon: Icons.keyboard_arrow_down_rounded,")
    overlay.literal(fm, "UU Mac list header lines",
                    "    return SizedBox(\n      key: _globalHeaderKey,\n      height: kDesktopFileTransferHeaderHeight,",
                    "    return Container(\n      key: _globalHeaderKey,\n      decoration: mdFileHeaderDecoration(), // MYDESK_UI\n      height: kDesktopFileTransferHeaderHeight,")
    overlay.literal(fm, "UU Mac list header text",
                    "                      child: Text(\n                        name,\n                        style: headerTextStyle,",
                    "                      child: Text(\n                        name,\n                        style: mdFileHeaderTextStyle(headerTextStyle), // MYDESK_UI")
    overlay.literal(fm, "UU Mac row stripes",
                    "                  return rows.elementAt(index);",
                    "                  return mdFileRowStripe(index, rows.elementAt(index)); // MYDESK_UI")
    overlay.literal(fm, "UU Mac row tiles",
                    "                      ? MyTheme.button\n                      : Theme.of(context).cardColor,\n                  borderRadius: BorderRadius.all(\n                    Radius.circular(5.0),\n                  ),",
                    "                      ? MyTheme.button\n                      : mdFileRowColor(Theme.of(context).cardColor), // MYDESK_UI\n                  borderRadius: BorderRadius.all(\n                    Radius.circular(mdFileRowRadius),\n                  ),")


def patch_macos_remote_chrome(overlay):
    adapter = "import 'package:flutter_hbb/mydesk/native/md_remote_chrome.dart'"
    main = "flutter/lib/main.dart"
    anchor = "import 'package:flutter_hbb/desktop/screen/desktop_remote_screen.dart';\n"
    overlay.literal(main, "import the native remote presenter", anchor,
                    anchor + adapter + " show MdRemoteChrome;\n")
    anchor = """  WindowController.fromWindowId(kWindowId!).setPreventClose(true);
  if (isMacOS) {
    disableWindowMovable(kWindowId);
  }
  late Widget widget;
"""
    prev_select = """  WindowController.fromWindowId(kWindowId!).setPreventClose(true);
  if (isMacOS) {
    if (appType == kAppTypeDesktopRemote && MdRemoteChrome.requested) {
      await MdRemoteChrome.attach();
    }
    if (!stateGlobal.nativeRemoteChrome) disableWindowMovable(kWindowId);
  }
  late Widget widget;
"""
    overlay.literal(main, "select the remote presenter at window startup", anchor, """  WindowController.fromWindowId(kWindowId!).setPreventClose(true);
  if ((isMacOS || isWindows) &&
      appType == kAppTypeDesktopRemote &&
      MdRemoteChrome.requested) {
    await MdRemoteChrome.attach();
  }
  if (isMacOS && !stateGlobal.nativeRemoteChrome) {
    disableWindowMovable(kWindowId);
  }
  late Widget widget;
""", previous=prev_select)

    state = "flutter/lib/models/state_model.dart"
    anchor = "  double get tabBarHeight => fullscreen.isTrue ? 0 : kDesktopRemoteTabBarHeight;\n"
    prev_state = """  bool nativeRemoteChrome = false;
  double get tabBarHeight =>
      (isWindows && nativeRemoteChrome) ||
              (fullscreen.isTrue && !nativeRemoteChrome)
          ? 0
          : kDesktopRemoteTabBarHeight;
"""
    # UU Mac hides the session title bar in fullscreen and shows the
    # floating ball instead, so the macOS native bar reserves no inset there.
    overlay.literal(state, "native toolbar inset outside fullscreen", anchor, """  bool nativeRemoteChrome = false;
  double get tabBarHeight =>
      (isWindows && nativeRemoteChrome) || fullscreen.isTrue
          ? 0
          : kDesktopRemoteTabBarHeight;
""", previous=prev_state)

    tabs = "flutter/lib/desktop/widgets/tabbar_widget.dart"
    anchor = """    return Column(children: [
      Obx(() {
"""
    prev_tabs = """    return Column(children: [
      if (stateGlobal.nativeRemoteChrome && tabType == DesktopTabType.remoteScreen)
        SizedBox(height: _kTabBarHeight)
      else
      Obx(() {
"""
    prev_tabs2 = """    return Column(children: [
      if (stateGlobal.nativeRemoteChrome && tabType == DesktopTabType.remoteScreen)
        SizedBox(height: isWindows ? 0 : _kTabBarHeight)
      else
      Obx(() {
"""
    prev_tabs3 = """    return Column(children: [
      if (stateGlobal.nativeRemoteChrome && tabType == DesktopTabType.remoteScreen)
        Obx(() => SizedBox(
            height: isWindows || stateGlobal.fullscreen.isTrue ? 0 : _kTabBarHeight))
      else
      Obx(() {
"""
    # macOS hides the native bar in fullscreen (UU Mac), so no inset there.
    overlay.literal(tabs, "keep the canvas inset under the native toolbar", anchor, """    return Column(children: [
      if (stateGlobal.nativeRemoteChrome && tabType == DesktopTabType.remoteScreen)
        isWindows
            ? const SizedBox.shrink()
            : Obx(() => SizedBox(
                height: stateGlobal.fullscreen.isTrue ? 0 : _kTabBarHeight))
      else
      Obx(() {
""", previous=[prev_tabs, prev_tabs2, prev_tabs3])

    canvas_test = """import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hbb/desktop/widgets/tabbar_widget.dart';
import 'package:flutter_hbb/main.dart' show kWindowId;
import 'package:flutter_hbb/models/state_model.dart' show stateGlobal;
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('native Windows chrome gives the remote page the full height',
      (tester) async {
    stateGlobal.nativeRemoteChrome = true;
    kWindowId = 1;
    const window = MethodChannel('mixin.one/flutter_multi_window');
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(window, (_) async => false);
    addTearDown(() {
      stateGlobal.nativeRemoteChrome = false;
      kWindowId = null;
      messenger.setMockMethodCallHandler(window, null);
    });
    const canvas = ValueKey('remote-canvas');
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: DesktopTab(
        controller: DesktopTabController(tabType: DesktopTabType.remoteScreen),
        pageViewBuilder: (_) => const SizedBox.expand(key: canvas),
      ),
    ));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.getSize(find.byKey(canvas)).height,
        tester.getSize(find.byType(DesktopTab)).height);
    expect(tester.takeException(), isNull);
  }, skip: !isWindows);
}
"""
    overlay.asset("flutter/test/windows_native_remote_canvas_test.dart",
                  canvas_test.encode("utf-8"))

    anchor = """  void onWindowFocus() {
    stateGlobal.isFocused.value = true;
  }

  @override
  void onWindowBlur() {
    stateGlobal.isFocused.value = false;
  }
"""
    overlay.literal(tabs, "use key-window and sheet focus in native remote windows", anchor, """  void onWindowFocus() {
    if (!stateGlobal.nativeRemoteChrome) stateGlobal.isFocused.value = true;
  }

  @override
  void onWindowBlur() {
    if (!stateGlobal.nativeRemoteChrome) stateGlobal.isFocused.value = false;
  }
""")

    remote_tab = "flutter/lib/desktop/pages/remote_tab_page.dart"
    anchor = "import 'package:bot_toast/bot_toast.dart';\n"
    overlay.literal(remote_tab, "import the native tab projection", anchor,
                    anchor + adapter + " show MdRemoteChromeHost;\n")
    anchor = """          final ffi = remotePage.ffi;
          bind.setCurSessionId(sessionId: ffi.sessionId);
"""
    overlay.literal(remote_tab, "select a native tab before its page has mounted", anchor, """          final sessionId = stateGlobal.nativeRemoteChrome
              ? remotePage.sessionId
              : remotePage.ffi.sessionId;
          if (sessionId != null) bind.setCurSessionId(sessionId: sessionId);
""")
    anchor = """    final tabWidget = isLinux
        ? buildVirtualWindowFrame(context, child)
        : workaroundWindowBorder(
            context,
            Obx(() => Container(
                  decoration: BoxDecoration(
                    border: Border.all(
                        color: MyTheme.color(context).border!,
                        width: stateGlobal.windowBorderWidth.value),
                  ),
                  child: child,
                )));
    return isMacOS || kUseCompatibleUiMode
        ? tabWidget
        : Obx(() => SubWindowDragToResizeArea("""
    overlay.literal(
        remote_tab,
        "let Windows native remote chrome own the top border and resize edge",
        anchor,
        """    final tabWidget = isLinux
        ? buildVirtualWindowFrame(context, child)
        : isWindows && stateGlobal.nativeRemoteChrome
            ? child
            : workaroundWindowBorder(
                context,
                Obx(() => Container(
                      decoration: BoxDecoration(
                        border: Border.all(
                            color: MyTheme.color(context).border!,
                            width: stateGlobal.windowBorderWidth.value),
                      ),
                      child: child,
                    )));
    return isMacOS ||
            kUseCompatibleUiMode ||
            (isWindows && stateGlobal.nativeRemoteChrome)
        ? tabWidget
        : Obx(() => SubWindowDragToResizeArea(""",
    )

    remote_page = "flutter/lib/desktop/pages/remote_page.dart"
    anchor = "import '../../models/shortcut_model.dart';\n"
    overlay.literal(remote_page, "import native canvas focus", anchor,
                    anchor + adapter + " show MdRemoteChrome;\n")
    anchor = """    required this.toolbarState,
    this.sessionId,
"""
    overlay.literal(remote_page, "accept a session UUID before the native tab mounts", anchor,
                    anchor.replace("this.sessionId", "SessionID? sessionId"))
    anchor = """  }) : super(key: key) {
    initSharedStates(id);
"""
    overlay.literal(remote_page, "allocate native tabs' UUIDs for the existing FFI session", anchor, """  })  : sessionId = sessionId ??
            (stateGlobal.nativeRemoteChrome ? MdRemoteChrome.newSessionId() : null),
        super(key: key) {
    initSharedStates(id);
""")
    anchor = "  StreamSubscription<DesktopTabState>? _tabStateSubscription;\n"
    overlay.literal(remote_page, "track the native canvas focus transition", anchor,
                    anchor + "  bool _nativeCanvasFocused = false;\n")
    anchor = "    Get.put<FFI>(_ffi, tag: widget.id);\n"
    prev_focus_listen = anchor + """    if (stateGlobal.nativeRemoteChrome) {
      MdRemoteChrome.canvasFocused.addListener(_syncNativeCanvasFocus);
      widget.tabController?.state.value.pageController
          .addListener(_syncNativeCanvasFocus);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncNativeCanvasFocus();
      });
    }
"""
    overlay.literal(remote_page, "listen for canvas focus and completed tab switches", anchor,
                    anchor + """    if (stateGlobal.nativeRemoteChrome) {
      MdRemoteChrome.canvasFocused.addListener(_syncNativeCanvasFocus);
      widget.tabController?.state.value.pageController
          .addListener(_syncNativeCanvasFocus);
      _tabStateSubscription ??=
          widget.tabController?.state.listen((_) => _syncNativeCanvasFocus());
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _syncNativeCanvasFocus();
      });
    }
""", previous=prev_focus_listen)
    anchor = "  void _onMacOSTabStateChanged(DesktopTabState _) {\n"
    overlay.literal(remote_page, "release the outgoing native tab before focusing its replacement",
                    anchor, anchor + """    if (stateGlobal.nativeRemoteChrome) {
      _syncNativeCanvasFocus();
      return;
    }
""")
    anchor = "  void _releaseMacOSRemoteInput() {\n"
    previous_focus = """  bool get _wantsNativeCanvasFocus {
    if (!_isSelectedTab || !MdRemoteChrome.canvasFocused.value) return false;
    final tabs = widget.tabController?.state.value;
    final pages = tabs?.pageController;
    return pages != null &&
        pages.hasClients &&
        pages.position.hasContentDimensions &&
        pages.page == tabs?.selected.toDouble();
  }

  void _syncNativeCanvasFocus() {
    if (!_wantsNativeCanvasFocus) {
      if (_nativeCanvasFocused) {
        _nativeCanvasFocused = false;
        _handleWindowBlur();
      }
      return;
    }
    scheduleMicrotask(() {
      if (!mounted || _nativeCanvasFocused || !_wantsNativeCanvasFocus) return;
      _nativeCanvasFocused = true;
      _handleWindowFocus();
    });
  }

""" + anchor
    native_focus = previous_focus.replace(
        "    if (!_isSelectedTab || !MdRemoteChrome.canvasFocused.value) return false;",
        """    if (_macOSInputSuppressed ||
        !_isSelectedTab ||
        !MdRemoteChrome.canvasFocused.value) return false;""",
    ).replace(
        "        _handleWindowBlur();",
        """        _handleWindowBlur();
        if (_ffi.inputModel.relativeMouseMode.value) {
          _ffi.inputModel.setRelativeMouseMode(false);
        }""",
    ).replace(
        "      _handleWindowFocus();",
        """      if (_cursorOverImage.value &&
          !_ffi.dialogManager.hasOverlays &&
          ModalRoute.of(context)?.isCurrent != false) {
        _macOSLocalFocusLost = false;
      }
      _handleWindowFocus();""",
    )
    overlay.literal(remote_page, "apply native focus to the visible selected session",
                    anchor, native_focus, previous=previous_focus)
    for event in ("Blur", "Focus"):
        anchor = f"  void onWindow{event}() {{\n    super.onWindow{event}();\n"
        overlay.literal(remote_page, f"share the existing remote window {event.lower()} transition",
                        anchor, anchor + f"""    if (!stateGlobal.nativeRemoteChrome) _handleWindow{event}();
  }}

  void _handleWindow{event}() {{
""")
    anchor = "    _macOSInputSuppressed = true;\n"
    overlay.literal(remote_page, "release native capture before moving or disposing a tab",
                    anchor, anchor + """    if (stateGlobal.nativeRemoteChrome &&
        _ffi.inputModel.relativeMouseMode.value) {
      _ffi.inputModel.setRelativeMouseMode(false);
    }
""")
    anchor = "      _tabStateSubscription?.cancel();\n"
    overlay.literal(remote_page, "remove this session's native focus listeners", anchor,
                    anchor + """      if (stateGlobal.nativeRemoteChrome) {
        MdRemoteChrome.canvasFocused.removeListener(_syncNativeCanvasFocus);
        widget.tabController?.state.value.pageController
            .removeListener(_syncNativeCanvasFocus);
      }
""")
    anchor = "          if (onEnter == null || onExit == null) return;\n"
    overlay.literal(remote_page, "restore the native Flutter responder on canvas clicks", anchor,
                    anchor + """          if (stateGlobal.nativeRemoteChrome) {
            unawaited(MdRemoteChrome.restoreCanvas());
          }
""")
    anchor = """        } else if (!_rawKeyFocusNode.hasFocus) {
          _rawKeyFocusNode.requestFocus();
        }"""
    overlay.literal(
        remote_page,
        "restore Windows native Flutter focus on canvas clicks",
        anchor,
        """        } else {
          if (isWindows && stateGlobal.nativeRemoteChrome) {
            unawaited(MdRemoteChrome.restoreCanvas());
          }
          if (!_rawKeyFocusNode.hasFocus) {
            _rawKeyFocusNode.requestFocus();
          }
        }""",
    )

    swift = "flutter/macos/Runner/MainFlutterWindow.swift"
    anchor = '                case "enableNativeRelativeMouseMode":\n'
    overlay.literal(swift, "require the native session canvas to own new capture",
                    anchor, anchor + """                    if let owner = RelativeMouseState.shared.deltaChannel, owner !== channel {
                        result(false)
                        return
                    }
                    if #available(macOS 11, *),
                       !MdRemoteChrome.canCaptureRelativeMouse(in: registrar.view?.window) {
                        result(false)
                        return
                    }
""")
    anchor = """                case "disableNativeRelativeMouseMode":
                    self.disableNativeRelativeMouseMode()
"""
    overlay.literal(swift, "release relative capture only from its owning engine", anchor, """                case "disableNativeRelativeMouseMode":
                    if RelativeMouseState.shared.deltaChannel === channel {
                        self.disableNativeRelativeMouseMode()
                    }
""")
    anchor = "                let retryResult = CGAssociateMouseAndMouseCursorPosition(1)\n"
    overlay.literal(swift, "keep a cursor release retry from interrupting newer capture",
                    anchor, "                guard !state.enabled else { return }\n" + anchor)


def patch_macos_file_transfer_window(overlay):
    adapter = "import 'package:flutter_hbb/mydesk/native/md_file_transfer.dart'"
    main = "flutter/lib/main.dart"
    anchor = "import 'package:flutter_hbb/desktop/screen/desktop_file_transfer_screen.dart';\n"
    overlay.literal(main, "import the macOS file-transfer presenter",
                    anchor, anchor + adapter + " show MdFileTransferScreen;\n")
    anchor = """    case kAppTypeDesktopFileTransfer:
      widget = DesktopFileTransferScreen(
        params: argument,
      );"""
    overlay.literal(main, "select the file-transfer presenter before mounting it",
                    anchor, """    case kAppTypeDesktopFileTransfer:
      final native = MdFileTransferScreen.requested(argument)
          ? await MdFileTransferScreen.tryCreate(argument)
          : null;
      widget = native ?? DesktopFileTransferScreen(params: argument);""")

    windows = "flutter/lib/utils/multi_window_manager.dart"
    overlay.literal(
        windows, "UU: every remote device opens in its own window",
        "    bool openInTabs = type != WindowType.RemoteDesktop ||\n"
        "        mainGetLocalBoolOptionSync(kOptionOpenNewConnInTabs);\n",
        "    // MYDESK_UI: UU (Mac and Windows) gives each device its own window;\n"
        "    // its tab strip holds that device's displays, never other devices.\n"
        "    bool openInTabs = type != WindowType.RemoteDesktop;\n",
    )
    anchor = "import 'package:flutter_hbb/models/input_model.dart';\n"
    overlay.literal(windows, "import native file-transfer routing",
                    anchor, anchor + adapter + " show MdFileTransferRoutes;\n")
    anchor = "  final List<int> _fileTransferWindows = List.empty(growable: true);\n"
    overlay.literal(windows, "track native file-transfer windows independently of the Flutter tabs",
                    anchor, anchor + "  final _nativeFileTransfer = MdFileTransferRoutes();\n")
    anchor = "    // separate window for file transfer is not supported"
    prev_route = """    if (isMacOS && type == WindowType.FileTransfer) {
      final id = await _nativeFileTransfer.open(remoteId, windows, () {
        params[MdFileTransferRoutes.launchKey] = true;
        return newSessionWindow(type, remoteId, jsonEncode(params),
            _nativeFileTransfer.windows, false);
      });
      if (id != null) return MultiWindowCallResult(id, null);
    }

""" + anchor
    overlay.literal(windows, "route opted-in native file transfers to per-peer windows",
                    anchor, """    if ((isMacOS || isWindows) && type == WindowType.FileTransfer) {
      final id = await _nativeFileTransfer.open(remoteId, windows, () {
        params[MdFileTransferRoutes.launchKey] = true;
        return newSessionWindow(type, remoteId, jsonEncode(params),
            _nativeFileTransfer.windows, false);
      });
      if (id != null) return MultiWindowCallResult(id, null);
    }

""" + anchor, previous=prev_route)
    anchor = "      windows = _findWindowsByType(type);\n"
    overlay.literal(windows, "include native file transfers when closing all windows",
                    anchor, anchor + """      if (type == WindowType.FileTransfer &&
          _nativeFileTransfer.windows.isNotEmpty) {
        windows = [...windows, ..._nativeFileTransfer.windows];
      }
""")
    anchor = "        await WindowController.fromWindowId(wId).setPreventClose(false);\n"
    overlay.literal(windows, "save native transfer state before shutting down its engine",
                    anchor, """        if (type == WindowType.FileTransfer) {
          await _nativeFileTransfer.prepareClose(wId);
        }
""" + anchor)

    tabs = "flutter/lib/desktop/pages/file_manager_tab_page.dart"
    anchor = "      if (call.method == kWindowEventNewFileTransfer) {\n"
    overlay.literal(tabs, "focus an existing Flutter transfer before opening a native one",
                    anchor, """      if (call.method == kWindowEventActiveSession) {
        final found = tabController.jumpToByKey(call.arguments as String);
        if (found) await windowOnTop(windowId());
        return found;
      }
""" + anchor)

    common = "flutter/lib/common.dart"
    anchor = "import 'models/model.dart';\n"
    overlay.literal(common, "import the native file-transfer close hook",
                    anchor, anchor + adapter + " show MdFileTransferScreen;\n")
    anchor = "      final controller = Get.find<DesktopTabController>();\n"
    prev_close = """      if (isMacOS && MdFileTransferScreen.closeCurrent(id)) return;
""" + anchor
    overlay.literal(common, "route session-dialog close to the native transfer window",
                    anchor, """      if ((isMacOS || isWindows) && MdFileTransferScreen.closeCurrent(id)) return;
""" + anchor, previous=prev_close)
    anchor = "class OverlayDialogManager {\n"
    overlay.literal(common, "let the session presenter reveal its Flutter overlays",
                    anchor, anchor + """  VoidCallback? onOverlayChanged;
  bool get hasOverlays => _dialogs.isNotEmpty;

""")
    anchor = "    }, name: dialogTag);\n    return dialog.completer.future;\n"
    overlay.literal(common, "update the presenter when a Flutter overlay opens or closes",
                    anchor, """    }, name: dialogTag);
    if (onOverlayChanged != null) {
      onOverlayChanged?.call();
      unawaited(dialog.completer.future.then<void>((_) => onOverlayChanged?.call()));
    }
    return dialog.completer.future;
""")

    file_model = "flutter/lib/models/file_model.dart"
    anchor = "  late final FileDialogEventLoop evtLoop;\n"
    overlay.literal(file_model, "native transfer presentation hooks",
                    anchor, anchor + """  Future<void> Function()? nativeReady;
  Future<void> Function()? nativeRefresh;
  VoidCallback? nativeDisconnected;
  Future<({bool? decision, bool remember, bool dismissed})?> Function(
      Map<String, dynamic>)?
      nativeOverwrite;
""")
    anchor = "    fileFetcher.beginRemoteSession();\n    await evtLoop.onReady();\n"
    overlay.literal(file_model, "initialize directories through the native adapter",
                    anchor, """    fileFetcher.beginRemoteSession();
    final ready = nativeReady;
    if (ready != null) {
      await ready();
      return;
    }
    await evtLoop.onReady();
""")
    anchor = "  Future<void> refreshAll() async {\n"
    overlay.literal(file_model, "refresh native transfer panes after job completion",
                    anchor, anchor + """    final refresh = nativeRefresh;
    if (refresh != null) {
      await refresh();
      return;
    }
""")
    anchor = "        if (_directoryRequestGeneration == 0) {\n"
    overlay.literal(file_model, "leave native directory commits to the owning presenter",
                    anchor, """        if (_directoryRequestGeneration == 0 &&
            rootState.target?.fileModel.nativeReady == null) {
""")
    anchor = "    final resp = overrideConfirm ??\n"
    overlay.literal(file_model, "present a native conflict before the Flutter dialog fallback",
                    anchor, """    final present = nativeOverwrite;
    final native = present != null && !skip && overrideConfirm == null
        ? await present(evt)
        : null;
    if (native?.dismissed == true) return;
    if (native != null) fileConfirmCheckboxRemember = native.remember;
    final resp = native != null
        ? native.decision
        : overrideConfirm ??
""")

    anchor = "      final jobID = jobController.addTransferJob(from, isRemoteToLocal);\n"
    overlay.literal(file_model, "provide the native queue with the transfer paths",
                    anchor, anchor + """      if (rootState.target?.fileModel.nativeReady != null) {
        final job = jobController.jobTable.last;
        job.fileName = from.name;
        job.to = PathUtil.join(toPath, from.name, isWindows);
      }
""")

    model = "flutter/lib/models/model.dart"
    anchor = "    // Disable relative mouse mode on any error-type message to ensure cursor is released.\n"
    overlay.literal(model, "invalidate native transfer reads when the peer disconnects",
                    anchor, """    if (title == 'Connection Error' || type == 'restarting' ||
        type == 'restarting-show') {
      parent.target?.fileModel.nativeDisconnected?.call();
    }

""" + anchor)
    anchor = "            debugPrint('Exit session event loop');\n"
    overlay.literal(model, "invalidate native transfer reads when the stream closes",
                    anchor, "            fileModel.nativeDisconnected?.call();\n" + anchor)


def patch_macos_file_transfer_bridge(overlay):
    anchor = """    #[inline]
    pub fn get_sessions() -> Vec<FlutterSession> {
        SESSIONS.read().unwrap().values().cloned().collect()
    }
"""
    overlay.literal(
        "src/flutter.rs", "List existing file-transfer UI sessions for the macOS bridge",
        anchor, anchor + """
    #[cfg(target_os = "macos")]
    pub(crate) fn md_file_transfer_sessions() -> Vec<(SessionID, String)> {
        let sessions = SESSIONS.read().unwrap();
        let mut matches = Vec::new();
        for ((peer_id, conn_type), session) in sessions.iter() {
            if *conn_type == ConnType::FILE_TRANSFER {
                let handlers = session.session_handlers.read().unwrap();
                matches.extend(handlers.keys().map(|id| (*id, peer_id.clone())));
            }
        }
        matches
    }
""",
    )


def patch_macos_swift_bridge(overlay):
    anchor = '#[cfg(target_os = "macos")]\nmod manual_update;'
    older = (
        anchor
        + '\n#[cfg(target_os = "macos")]\n#[path = "../custom/md_swift_bridge.rs"]\nmod md_swift_bridge;'
        + '\n#[cfg(target_os = "macos")]\n#[path = "../custom/md_bridge_events.rs"]\nmod md_bridge_events;'
        + '\n#[cfg(target_os = "macos")]\n#[path = "../custom/md_bridge_onlines.rs"]\nmod md_bridge_onlines;'
    )
    previous = older + '\n#[cfg(target_os = "macos")]\n#[path = "../custom/md_bridge_account.rs"]\nmod md_bridge_account;'
    native_core_module = '#[path = "../custom/native_core/mod.rs"]\nmod native_core;'
    desktop_native_core = (previous
                           + '\n#[cfg(all(any(target_os = "macos", target_os = "windows"), feature = "flutter"))]\n'
                           + native_core_module)
    overlay.literal(
        "src/lib.rs",
        "Include the macOS Swift C-ABI bridge and event hooks",
        anchor,
        desktop_native_core
        + '\n#[cfg(any(target_os = "macos", all(target_os = "windows", feature = "flutter")))]\n'
        + '#[path = "../custom/native_core/peer_rows.rs"]\nmod md_peer_rows;',
        previous=(previous + '\n#[cfg(all(target_os = "macos", feature = "flutter"))]\n'
                  + native_core_module, previous, older, desktop_native_core),
    )
    path = "src/flutter.rs"
    anchor = """pub(super) mod async_tasks {
    use hbb_common::{bail, tokio, ResultType};
    use std::{
        collections::HashMap,
        sync::{
            mpsc::{sync_channel, SyncSender},
            Arc, Mutex,
        },
    };

    type TxQueryOnlines = SyncSender<Vec<String>>;
    lazy_static::lazy_static! {"""
    overlay.literal(
        path, "Share the online query worker between Flutter and Swift on macOS", anchor,
        """pub(super) mod async_tasks {
    #[cfg(target_os = "macos")]
    pub(crate) use crate::md_bridge_onlines::{
        query_flutter as query_onlines, start_flutter as start_flutter_async_runner,
    };
    #[cfg(not(target_os = "macos"))]
    use hbb_common::{bail, tokio, ResultType};
    use std::collections::HashMap;
    #[cfg(not(target_os = "macos"))]
    use std::sync::{
        mpsc::{sync_channel, SyncSender},
        Arc, Mutex,
    };

    #[cfg(not(target_os = "macos"))]
    type TxQueryOnlines = SyncSender<Vec<String>>;
    #[cfg(not(target_os = "macos"))]
    lazy_static::lazy_static! {""",
    )
    for anchor in (
        "    #[inline]\n    pub fn start_flutter_async_runner() {",
        '    #[tokio::main(flavor = "current_thread")]\n    async fn start_flutter_async_runner_() {',
        "    pub fn query_onlines(ids: Vec<String>) -> ResultType<()> {",
    ):
        overlay.literal(
            path, "Keep the upstream online query worker outside macOS", anchor,
            '    #[cfg(not(target_os = "macos"))]\n' + anchor,
        )
    anchor = "    pub fn stop_flutter_async_runner() {\n        let _ = TX_QUERY_ONLINES.lock().unwrap().take();"
    overlay.literal(
        path, "Stop the shared online query worker on macOS", anchor,
        """    pub fn stop_flutter_async_runner() {
        #[cfg(target_os = "macos")]
        crate::md_bridge_onlines::stop_flutter();
        #[cfg(not(target_os = "macos"))]
        let _ = TX_QUERY_ONLINES.lock().unwrap().take();""",
    )
    anchor = "    fn handle_query_onlines(onlines: Vec<String>, offlines: Vec<String>) {"
    overlay.literal(
        path, "Reuse the existing Flutter peer online result callback", anchor,
        anchor.replace("fn ", "pub(crate) fn ", 1),
    )

    anchor = 'dispatch = "0.2"\ncore-foundation = "0.9"\n'
    overlay.literal(
        "Cargo.toml", "macOS peer config observer dependency", anchor,
        anchor + 'fsevent-sys = "4.1"\n',
    )
    anchor = ' "fruitbasket",\n "gtk",\n "hbb_common",\n'
    overlay.literal(
        "Cargo.lock", "macOS peer config observer lock entry", anchor,
        anchor.replace(' "gtk",\n', ' "fsevent-sys",\n "gtk",\n'),
    )

    path = "src/ui_interface.rs"
    anchor = "pub fn store_fav(fav: Vec<String>) {\n    LocalConfig::set_fav(fav);\n"
    overlay.literal(
        path, "Invalidate Swift peers after storing favorites", anchor,
        anchor + '    #[cfg(target_os = "macos")]\n    crate::md_bridge_events::peers_changed();\n',
    )
    anchor = "    let is_cm = crate::common::is_cm();\n\n    loop {\n"
    overlay.literal(
        path, "Start Swift event delivery with main IPC status sync", anchor,
        anchor.replace(
            "\n\n    loop {\n",
            '\n    #[cfg(target_os = "macos")]\n'
            "    let mut bridge_status = (!is_cm).then(|| {\n"
            "        crate::md_bridge_events::start();\n"
            "        UI_STATUS.lock().unwrap().status_num\n"
            "    });\n\n    loop {\n",
        ),
    )
    anchor = (
        "                                };\n"
        "                            }\n"
        "                            Ok(Some(ipc::Data::ControlPermissionsRemoteModify(v))) => {\n"
    )
    overlay.literal(
        path, "Publish Swift online status transitions", anchor,
        anchor.replace(
            "};\n",
            '};\n                                #[cfg(target_os = "macos")]\n'
            "                                crate::md_bridge_events::online_changed(&mut bridge_status, x as i32);\n",
        ),
    )
    anchor = "        };\n        sleep(1.).await;\n    }\n}\n\n#[allow(dead_code)]\npub fn option_synced()"
    overlay.literal(
        path, "Publish Swift offline status after IPC failure", anchor,
        anchor.replace(
            "        sleep(1.).await;",
            '        #[cfg(target_os = "macos")]\n'
            "        crate::md_bridge_events::online_changed(&mut bridge_status, -1);\n"
            "        sleep(1.).await;",
        ),
    )

    anchor = (
        "    pub fn remove(id: &str) {\n"
        "        let _lock = PEER_CONFIG_WRITE_LOCK.lock().unwrap();\n"
        "        fs::remove_file(Self::path(id)).ok();\n"
        "    }\n"
    )
    overlay.literal(
        CONFIG,
        "Add fallible peer alias update and removal helpers for Swift bridge",
        anchor,
        anchor
        + """
    pub fn try_set_alias_at(path: PathBuf, alias: &str) -> crate::ResultType<()> {
        let mut config: Self = match confy::load_path(&path) {
            Ok(config) => config,
            Err(confy::ConfyError::GeneralLoadError(err))
                if err.kind() == std::io::ErrorKind::NotFound =>
            {
                return Err(anyhow!("peer has no local config"));
            }
            Err(confy::ConfyError::BadTomlData(_)) => {
                return Err(anyhow!("Invalid configuration file"));
            }
            Err(err) => return Err(err.into()),
        };
        if config.info.platform.is_empty() {
            return Err(anyhow!("peer has no local config"));
        }
        if alias.is_empty() {
            config.options.remove("alias");
        } else {
            config.options.insert("alias".to_owned(), alias.to_owned());
        }
        store_path(path, config)
    }

    pub fn try_set_alias(id: &str, alias: &str) -> crate::ResultType<()> {
        let _lock = PEER_CONFIG_WRITE_LOCK.lock().unwrap();
        Self::try_set_alias_at(Self::path(id), alias)?;
        NEW_STORED_PEER_CONFIG.lock().unwrap().insert(id.to_owned());
        Ok(())
    }

    pub fn try_remove_at(path: &Path) -> crate::ResultType<()> {
        match fs::remove_file(path) {
            Ok(()) => Ok(()),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(err) => Err(err.into()),
        }
    }

    pub fn try_remove(id: &str) -> crate::ResultType<()> {
        let _lock = PEER_CONFIG_WRITE_LOCK.lock().unwrap();
        Self::try_remove_at(&Self::path(id))
    }
""",
    )

    anchor = (
        "    pub fn get_fav() -> Vec<String> {\n"
        "        LOCAL_CONFIG.read().unwrap().fav.clone()\n"
        "    }\n"
    )
    overlay.literal(
        CONFIG,
        "Add atomic fallible favorite update helper for Swift bridge",
        anchor,
        anchor
        + """
    pub fn update_fav_in_cache(
        cached: &mut Self,
        path: PathBuf,
        id: &str,
        favorite: bool,
    ) -> crate::ResultType<bool> {
        let mut fresh: Self = try_load_path(path.clone())?;
        let changed = if favorite {
            if fresh.fav.iter().any(|existing| existing == id) {
                false
            } else {
                fresh.fav.push(id.to_owned());
                true
            }
        } else {
            let before = fresh.fav.len();
            fresh.fav.retain(|existing| existing != id);
            fresh.fav.len() != before
        };
        if changed {
            store_path(path, &fresh)?;
        }
        *cached = fresh;
        Ok(changed)
    }

    pub fn try_update_fav(id: &str, favorite: bool) -> crate::ResultType<bool> {
        let mut cached = LOCAL_CONFIG.write().unwrap();
        Self::update_fav_in_cache(&mut cached, Config::file_("_local"), id, favorite)
    }
""",
    )


def _c_utf8_literal(text):
    """Encode a string as a pure-ASCII C++ UTF-8 literal body (MSVC C4819-safe)."""
    out = []
    for byte in text.encode("utf-8"):
        if byte >= 0x80:
            out.append(f"\\x{byte:02X}")
        elif byte == 0x5C:
            out.append("\\\\")
        elif byte == 0x22:
            out.append('\\"')
        else:
            out.append(chr(byte))
    return "".join(out)


def patch_windows_ui_font(overlay):
    cmake = "flutter/windows/CMakeLists.txt"
    anchor = 'install(FILES "${FLUTTER_ICU_DATA_FILE}" DESTINATION "${INSTALL_BUNDLE_DATA_DIR}"\n  COMPONENT Runtime)\n'
    # The Windows UI uses the system's Microsoft YaHei UI (like UU); MiSans
    # is no longer bundled.
    overlay.literal(cmake, "no bundled Windows UI font", anchor, anchor,
                    previous=anchor + '''
install(FILES
  "../../custom/windows/fonts/MiSansVF.ttf"
  "../../custom/windows/fonts/MiSans-License.pdf"
  DESTINATION "${INSTALL_BUNDLE_DATA_DIR}/fonts" COMPONENT Runtime)
''')
    main = "flutter/lib/main.dart"
    anchor = "import 'package:flutter/services.dart';\n"
    overlay.literal(main, "Windows UI font import", anchor,
                    anchor + "import 'package:flutter_hbb/mydesk/windows_ui_font.dart'; // MYDESK_UI\n")
    anchor = "  WidgetsFlutterBinding.ensureInitialized();\n"
    overlay.literal(main, "load Windows UI font before the first frame", anchor,
                    anchor + "  if (isWindows) { // MYDESK_UI\n"
                    "    await mdLoadWindowsUiFont();\n"
                    "    MyTheme.lightTheme = mdWindowsUiTheme(MyTheme.lightTheme);\n"
                    "    MyTheme.darkTheme = mdWindowsUiTheme(MyTheme.darkTheme);\n"
                    "  }\n",
                    previous=anchor + "  if (isWindows) await mdLoadWindowsUiFont(); // MYDESK_UI\n")


def patch_windows_native(overlay, brand):
    """Windows W2 native shell: load md_winui.dll in the main FlutterWindow,
    host the WinUI 3 sidebar + top bar + page islands beside Flutter, hide the
    Flutter child HWND when a native page owns the content area, and bridge
    shellAvailable / shellUpdate / shellImage / shellEvent on mydesk/native."""
    name = brand["app_name"]
    display_utf8 = _c_utf8_literal(brand.get("display_name", name))
    runner = "flutter/windows/runner"

    cmake = f"{runner}/CMakeLists.txt"
    overlay.literal(
        cmake, "add md_winui_host.cpp to runner sources",
        '  "win32_window.cpp"\n',
        '  "win32_window.cpp"\n'
        '  "../../../custom/windows/md_winui_host.cpp"\n'
        '  "../../../custom/windows/md_drag_overlay.cpp"\n',
        previous='  "win32_window.cpp"\n'
        '  "../../../custom/windows/md_winui_host.cpp"\n',
    )
    # 被控时拖拽文件显示发送浮窗 (custom/windows/md_drag_overlay.cpp).
    overlay.literal(
        f"{runner}/flutter_window.cpp", "attach the drag-to-send panel channel",
        "  RegisterPlugins(flutter_controller_->engine());\n",
        "  RegisterPlugins(flutter_controller_->engine());\n"
        "  md_drag_overlay::Attach(flutter_controller_->engine()->messenger()); // MyDesk\n",
    )
    overlay.literal(
        f"{runner}/flutter_window.cpp", "include the drag-to-send panel",
        '#include "flutter/generated_plugin_registrant.h"\n',
        '#include "flutter/generated_plugin_registrant.h"\n'
        '#include "md_drag_overlay.h"\n'
        '#include <desktop_drop/desktop_drop_plugin.h>\n',
    )
    overlay.literal(
        cmake, "link shell32 and expose custom/windows headers",
        'target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)\n'
        'target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")',
        'target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app shell32)\n'
        'target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}"\n'
        '  "${CMAKE_CURRENT_SOURCE_DIR}/../../../custom/windows")',
    )

    header = f"{runner}/flutter_window.h"
    w0_header_inc = (
        '#include <flutter/dart_project.h>\n'
        '#include <flutter/flutter_view_controller.h>\n'
        '#include <flutter/method_channel.h>\n'
        '\n'
        '#include "md_winui_host.h"\n'
    )
    overlay.literal(
        header, "include method channel and md_winui_host headers",
        '#include <flutter/dart_project.h>\n'
        '#include <flutter/flutter_view_controller.h>\n',
        '#include <flutter/dart_project.h>\n'
        '#include <flutter/flutter_view_controller.h>\n'
        '#include <flutter/method_channel.h>\n'
        '\n'
        '#include <cstdint>\n'
        '#include <unordered_map>\n'
        '\n'
        '#include "md_winui_host.h"\n',
        previous=w0_header_inc,
    )
    overlay.literal(
        header, "expose native shell flag, pre-translation and shutdown",
        '  explicit FlutterWindow(const flutter::DartProject& project);\n'
        '  virtual ~FlutterWindow();\n',
        '  explicit FlutterWindow(const flutter::DartProject& project,\n'
        '                         bool enable_native_shell = false);\n'
        '  virtual ~FlutterWindow();\n'
        '\n'
        '  bool PreTranslateMessage(MSG* msg) const;\n'
        '  void ShutdownNativeShell();\n',
    )
    w0_header_members = (
        '  // Number of force-redraw attempts made so far.\n'
        '  UINT force_redraw_tries_ = 0;\n'
        '\n'
        '  void UpdateContentLayout();\n'
        '\n'
        '  bool enable_native_shell_ = false;\n'
        '  std::unique_ptr<MdWinuiHost> winui_host_;\n'
        '  std::unique_ptr<flutter::MethodChannel<>> native_channel_;\n'
        '};'
    )
    overlay.literal(
        header, "store native shell host, channel and layout helper",
        '  // Number of force-redraw attempts made so far.\n'
        '  UINT force_redraw_tries_ = 0;\n'
        '};',
        '  // Number of force-redraw attempts made so far.\n'
        '  UINT force_redraw_tries_ = 0;\n'
        '\n'
        '  void UpdateContentLayout();\n'
        '\n'
        '  bool enable_native_shell_ = false;\n'
        '  std::unique_ptr<MdWinuiHost> winui_host_;\n'
        '  std::unique_ptr<flutter::MethodChannel<>> native_channel_;\n'
        '  int64_t next_native_request_id_ = 1;\n'
        '  std::unordered_map<int64_t, std::unique_ptr<flutter::MethodResult<>>>\n'
        '      pending_alert_results_;\n'
        '  std::unordered_map<int64_t, std::unique_ptr<flutter::MethodResult<>>>\n'
        '      pending_menu_results_;\n'
        '};',
        previous=w0_header_members,
    )

    cpp = f"{runner}/flutter_window.cpp"
    w1_on_create = (
        'FlutterWindow::FlutterWindow(const flutter::DartProject& project,\n'
        '                             bool enable_native_shell)\n'
        '    : project_(project), enable_native_shell_(enable_native_shell) {}\n'
        '\n'
        'FlutterWindow::~FlutterWindow() {\n'
        '  ShutdownNativeShell();\n'
        '}\n'
        '\n'
        'bool FlutterWindow::PreTranslateMessage(MSG* msg) const {\n'
        '  return winui_host_ ? winui_host_->PreTranslateMessage(msg) : false;\n'
        '}\n'
        '\n'
        'void FlutterWindow::ShutdownNativeShell() {\n'
        '  if (winui_host_) {\n'
        '    winui_host_->Shutdown();\n'
        '    winui_host_.reset();\n'
        '  }\n'
        '}\n'
        '\n'
        'void FlutterWindow::UpdateContentLayout() {\n'
        '  if (!winui_host_ || !winui_host_->IsAttached()) {\n'
        '    return;\n'
        '  }\n'
        '  RECT frame = GetClientArea();\n'
        '  RECT flutter_rect = frame;\n'
        '  winui_host_->LayoutShell(GetHandle(), frame, &flutter_rect);\n'
        '  if (flutter_controller_ && flutter_controller_->view()) {\n'
        '    HWND flutter_hwnd = flutter_controller_->view()->GetNativeWindow();\n'
        '    if (flutter_hwnd) {\n'
        '      MoveWindow(flutter_hwnd, static_cast<int>(flutter_rect.left),\n'
        '                 static_cast<int>(flutter_rect.top),\n'
        '                 static_cast<int>(flutter_rect.right - flutter_rect.left),\n'
        '                 static_cast<int>(flutter_rect.bottom - flutter_rect.top),\n'
        '                 TRUE);\n'
        '    }\n'
        '  }\n'
        '}\n'
        '\n'
        'bool FlutterWindow::OnCreate() {\n'
        '  if (!Win32Window::OnCreate()) {\n'
        '    return false;\n'
        '  }\n'
        '\n'
        '  RECT frame = GetClientArea();\n'
        '  if (enable_native_shell_) {\n'
        '    auto host = std::make_unique<MdWinuiHost>();\n'
        f'    if (host->Attach(GetHandle(), L"{name}", "{display_utf8}")) {{\n'
        '      winui_host_ = std::move(host);\n'
        '    }\n'
        '  }\n'
        '\n'
        '  // The size here must match the window dimensions to avoid unnecessary surface\n'
        '  // creation / destruction in the startup path.\n'
        '  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(\n'
        '      frame.right - frame.left, frame.bottom - frame.top, project_);\n'
        '  // Ensure that basic setup of the controller was successful.\n'
        '  if (!flutter_controller_->engine() || !flutter_controller_->view()) {\n'
        '    ShutdownNativeShell();\n'
        '    return false;\n'
        '  }'
    )
    w2_on_create = (
        'FlutterWindow::FlutterWindow(const flutter::DartProject& project,\n'
        '                             bool enable_native_shell)\n'
        '    : project_(project), enable_native_shell_(enable_native_shell) {}\n'
        '\n'
        'FlutterWindow::~FlutterWindow() {\n'
        '  ShutdownNativeShell();\n'
        '}\n'
        '\n'
        'bool FlutterWindow::PreTranslateMessage(MSG* msg) const {\n'
        '  return winui_host_ ? winui_host_->PreTranslateMessage(msg) : false;\n'
        '}\n'
        '\n'
        'void FlutterWindow::ShutdownNativeShell() {\n'
        '  if (winui_host_) {\n'
        '    winui_host_->Shutdown();\n'
        '    winui_host_.reset();\n'
        '  }\n'
        '}\n'
        '\n'
        'void FlutterWindow::UpdateContentLayout() {\n'
        '  if (!winui_host_ || !winui_host_->IsAttached()) {\n'
        '    return;\n'
        '  }\n'
        '  RECT frame = GetClientArea();\n'
        '  RECT flutter_rect = frame;\n'
        '  winui_host_->LayoutShell(GetHandle(), frame, &flutter_rect);\n'
        '  if (flutter_controller_ && flutter_controller_->view()) {\n'
        '    HWND flutter_hwnd = flutter_controller_->view()->GetNativeWindow();\n'
        '    if (flutter_hwnd) {\n'
        '      int x = static_cast<int>(flutter_rect.left);\n'
        '      int y = static_cast<int>(flutter_rect.top);\n'
        '      int w = static_cast<int>(flutter_rect.right - flutter_rect.left);\n'
        '      int h = static_cast<int>(flutter_rect.bottom - flutter_rect.top);\n'
        '      bool hide_flutter = winui_host_->ShouldHideFlutter();\n'
        '      bool is_visible =\n'
        '          (GetWindowLongPtr(flutter_hwnd, GWL_STYLE) & WS_VISIBLE) != 0;\n'
        '      if (hide_flutter) {\n'
        '        if (is_visible) {\n'
        '          HWND focused = GetFocus();\n'
        '          if (focused &&\n'
        '              (focused == flutter_hwnd || IsChild(flutter_hwnd, focused))) {\n'
        '            HWND page_hwnd = winui_host_->PageHwnd();\n'
        '            SetFocus(page_hwnd ? page_hwnd : GetHandle());\n'
        '          }\n'
        '        }\n'
        '        SetWindowPos(flutter_hwnd, nullptr, x, y, w, h,\n'
        '                     SWP_NOZORDER | SWP_NOACTIVATE | SWP_HIDEWINDOW);\n'
        '      } else {\n'
        '        MoveWindow(flutter_hwnd, x, y, w, h, TRUE);\n'
        '        if (!is_visible) {\n'
        '          ShowWindow(flutter_hwnd, SW_SHOW);\n'
        '          SetWindowPos(flutter_hwnd, HWND_TOP, 0, 0, 0, 0,\n'
        '                       SWP_NOMOVE | SWP_NOSIZE);\n'
        '          flutter_controller_->ForceRedraw();\n'
        '          InvalidateRect(flutter_hwnd, nullptr, FALSE);\n'
        '          SetFocus(flutter_hwnd);\n'
        '        }\n'
        '      }\n'
        '    }\n'
        '  }\n'
        '}\n'
        '\n'
        'bool FlutterWindow::OnCreate() {\n'
        '  if (!Win32Window::OnCreate()) {\n'
        '    return false;\n'
        '  }\n'
        '\n'
        '  RECT frame = GetClientArea();\n'
        '  if (enable_native_shell_) {\n'
        '    auto host = std::make_unique<MdWinuiHost>();\n'
        f'    if (host->Attach(GetHandle(), L"{name}", "{display_utf8}")) {{\n'
        '      winui_host_ = std::move(host);\n'
        '    }\n'
        '  }\n'
        '\n'
        '  // The size here must match the window dimensions to avoid unnecessary surface\n'
        '  // creation / destruction in the startup path.\n'
        '  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(\n'
        '      frame.right - frame.left, frame.bottom - frame.top, project_);\n'
        '  // Ensure that basic setup of the controller was successful.\n'
        '  if (!flutter_controller_->engine() || !flutter_controller_->view()) {\n'
        '    ShutdownNativeShell();\n'
        '    return false;\n'
        '  }'
    )
    w4_on_create = w2_on_create.replace(
        '        if (is_visible) {\n'
        '          HWND focused = GetFocus();\n'
        '          if (focused &&\n'
        '              (focused == flutter_hwnd || IsChild(flutter_hwnd, focused))) {\n'
        '            HWND page_hwnd = winui_host_->PageHwnd();\n'
        '            SetFocus(page_hwnd ? page_hwnd : GetHandle());\n'
        '          }\n'
        '        }\n'
        '        SetWindowPos(flutter_hwnd, nullptr, x, y, w, h,\n'
        '                     SWP_NOZORDER | SWP_NOACTIVATE | SWP_HIDEWINDOW);\n',
        '        HWND focused = GetFocus();\n'
        '        bool transfer_focus = is_visible && focused &&\n'
        '            (focused == flutter_hwnd || IsChild(flutter_hwnd, focused));\n'
        '        SetWindowPos(flutter_hwnd, nullptr, x, y, w, h,\n'
        '                     SWP_NOZORDER | SWP_NOACTIVATE | SWP_HIDEWINDOW);\n'
        '        if (transfer_focus) {\n'
        '          winui_host_->FocusNativePage();\n'
        '        }\n',
    )
    w5_on_create = (
        w4_on_create.replace(
            'bool FlutterWindow::PreTranslateMessage(MSG* msg) const {\n'
            '  return winui_host_ ? winui_host_->PreTranslateMessage(msg) : false;\n'
            '}\n',
            'bool FlutterWindow::PreTranslateMessage(MSG* msg) const {\n'
            '  return MdWinuiHost::PreTranslateGlobalMessage(msg);\n'
            '}\n',
        ).replace(
            'void FlutterWindow::ShutdownNativeShell() {\n'
            '  if (winui_host_) {\n'
            '    winui_host_->Shutdown();\n'
            '    winui_host_.reset();\n'
            '  }\n'
            '}\n',
            'void FlutterWindow::ShutdownNativeShell() {\n'
            '  if (winui_host_) {\n'
            '    winui_host_->Shutdown();\n'
            '    winui_host_.reset();\n'
            '  }\n'
            '  MdWinuiHost::ShutdownGlobalRuntime();\n'
            '}\n',
        )
    )
    startup_attach = (
        '  if (enable_native_shell_) {\n'
        '    auto host = std::make_unique<MdWinuiHost>();\n'
        f'    if (host->Attach(GetHandle(), L"{name}", "{display_utf8}")) {{\n'
        '      winui_host_ = std::move(host);\n'
        '    }\n'
        '  }\n'
    )
    w5_flutter_first = w5_on_create.replace(
        startup_attach + '\n', '',
    ).replace(
        '  winui_host_->LayoutShell(GetHandle(), frame, &flutter_rect);\n',
        '  bool laid_out = winui_host_->LayoutShell(GetHandle(), frame, &flutter_rect);\n',
    ).replace(
        '          flutter_controller_->ForceRedraw();\n',
        '          ForceChildRefresh(flutter_hwnd);\n'
        '          flutter_controller_->ForceRedraw();\n',
    ).replace(
        '}\n\n'
        'bool FlutterWindow::OnCreate() {',
        '  if (!laid_out && native_channel_) {\n'
        '    native_channel_->InvokeMethod("shellFallback", nullptr);\n'
        '  }\n'
        '}\n\n'
        'bool FlutterWindow::OnCreate() {',
    )
    overlay.literal(
        cpp, "construct FlutterWindow with native shell opt-in and attach island",
        'FlutterWindow::FlutterWindow(const flutter::DartProject& project)\n'
        '    : project_(project) {}\n'
        '\n'
        'FlutterWindow::~FlutterWindow() {}\n'
        '\n'
        'bool FlutterWindow::OnCreate() {\n'
        '  if (!Win32Window::OnCreate()) {\n'
        '    return false;\n'
        '  }\n'
        '\n'
        '  RECT frame = GetClientArea();\n'
        '\n'
        '  // The size here must match the window dimensions to avoid unnecessary surface\n'
        '  // creation / destruction in the startup path.\n'
        '  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(\n'
        '      frame.right - frame.left, frame.bottom - frame.top, project_);\n'
        '  // Ensure that basic setup of the controller was successful.\n'
        '  if (!flutter_controller_->engine() || !flutter_controller_->view()) {\n'
        '    return false;\n'
        '  }',
        w5_flutter_first,
        previous=(w1_on_create, w2_on_create, w4_on_create, w5_on_create),
    )
    overlay.literal(
        cpp, "register mydesk/native channel for desktop_multi_window session windows",
        '  DesktopMultiWindowSetWindowCreatedCallback([](void *controller) {\n'
        '    auto *flutter_view_controller =\n'
        '        reinterpret_cast<flutter::FlutterViewController *>(controller);\n'
        '    auto *registry = flutter_view_controller->engine();\n'
        '    TextureRgbaRendererPluginCApiRegisterWithRegistrar(\n'
        '        registry->GetRegistrarForPlugin("TextureRgbaRendererPlugin"));\n'
        '    FlutterGpuTextureRendererPluginCApiRegisterWithRegistrar(\n'
        '        registry->GetRegistrarForPlugin("FlutterGpuTextureRendererPluginCApi"));\n'
        '  });',
        '  DesktopMultiWindowSetWindowCreatedCallback([](void *controller) {\n'
        '    auto *flutter_view_controller =\n'
        '        reinterpret_cast<flutter::FlutterViewController *>(controller);\n'
        '    auto *registry = flutter_view_controller->engine();\n'
        '    TextureRgbaRendererPluginCApiRegisterWithRegistrar(\n'
        '        registry->GetRegistrarForPlugin("TextureRgbaRendererPlugin"));\n'
        '    FlutterGpuTextureRendererPluginCApiRegisterWithRegistrar(\n'
        '        registry->GetRegistrarForPlugin("FlutterGpuTextureRendererPluginCApi"));\n'
        '    // MyDesk: files dropped on a remote screen are sent to it (remote_drop.dart).\n'
        '    DesktopDropPluginRegisterWithRegistrar(\n'
        '        registry->GetRegistrarForPlugin("DesktopDropPlugin"));\n'
        f'    MdWinuiHost::AttachSessionWindow(flutter_view_controller, L"{name}");\n'
        '  });',
    )
    w1_channel = (
        '  native_channel_ = std::make_unique<flutter::MethodChannel<>>(\n'
        '      flutter_controller_->engine()->messenger(),\n'
        '      "mydesk/native",\n'
        '      &flutter::StandardMethodCodec::GetInstance());\n'
        '  native_channel_->SetMethodCallHandler(\n'
        '      [this](const flutter::MethodCall<>& call,\n'
        '             std::unique_ptr<flutter::MethodResult<>> result) {\n'
        '        const std::string& method = call.method_name();\n'
        '        if (method == "shellAvailable") {\n'
        '          bool available = winui_host_ && winui_host_->IsAttached();\n'
        '          result->Success(flutter::EncodableValue(available));\n'
        '          return;\n'
        '        }\n'
        '        if (method == "shellUpdate") {\n'
        '          if (!winui_host_ || !winui_host_->IsAttached()) {\n'
        '            result->Success(flutter::EncodableValue(false));\n'
        '            return;\n'
        '          }\n'
        '          bool enable = false;\n'
        '          std::string json = "{}";\n'
        '          if (const auto* args = call.arguments()) {\n'
        '            json = MdWinuiHost::EncodableToJson(*args);\n'
        '            if (const auto* map = std::get_if<flutter::EncodableMap>(args)) {\n'
        '              auto it = map->find(flutter::EncodableValue("on"));\n'
        '              if (it != map->end()) {\n'
        '                if (const auto* on_val = std::get_if<bool>(&it->second)) {\n'
        '                  enable = *on_val;\n'
        '                }\n'
        '              }\n'
        '            }\n'
        '          }\n'
        '          std::string reply;\n'
        '          bool called = winui_host_->Call("shellUpdate", json, &reply);\n'
        '          bool ok = called && (reply == "true" ||\n'
        '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
        '          bool next_active = ok && enable;\n'
        '          if (winui_host_->IsShellActive() != next_active) {\n'
        '            winui_host_->SetShellActive(next_active);\n'
        '            UpdateContentLayout();\n'
        '          }\n'
        '          result->Success(flutter::EncodableValue(ok));\n'
        '          return;\n'
        '        }\n'
        '        if (method == "shellImage") {\n'
        '          if (!winui_host_ || !winui_host_->IsAttached() || !call.arguments()) {\n'
        '            result->Success(flutter::EncodableValue(false));\n'
        '            return;\n'
        '          }\n'
        '          std::string json = MdWinuiHost::EncodableToJson(*call.arguments());\n'
        '          std::string reply;\n'
        '          bool called = winui_host_->Call("shellImage", json, &reply);\n'
        '          bool ok = called && (reply == "true" ||\n'
        '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
        '          result->Success(flutter::EncodableValue(ok));\n'
        '          return;\n'
        '        }\n'
        '        result->NotImplemented();\n'
        '      });\n'
        '  if (winui_host_) {\n'
        '    winui_host_->SetTakeFocusHandler([this]() {\n'
        '      if (flutter_controller_ && flutter_controller_->view()) {\n'
        '        HWND flutter_hwnd = flutter_controller_->view()->GetNativeWindow();\n'
        '        if (flutter_hwnd) {\n'
        '          SetFocus(flutter_hwnd);\n'
        '        }\n'
        '      }\n'
        '    });\n'
        '    winui_host_->SetShellEventHandler([this](flutter::EncodableValue payload) {\n'
        '      if (native_channel_) {\n'
        '        native_channel_->InvokeMethod(\n'
        '            "shellEvent",\n'
        '            std::make_unique<flutter::EncodableValue>(std::move(payload)));\n'
        '      }\n'
        '    });\n'
        '  }\n'
        '  SetChildContent(flutter_controller_->view()->GetNativeWindow());\n'
        '  UpdateContentLayout();\n'
    )
    w2_channel = (
        '  native_channel_ = std::make_unique<flutter::MethodChannel<>>(\n'
        '      flutter_controller_->engine()->messenger(),\n'
        '      "mydesk/native",\n'
        '      &flutter::StandardMethodCodec::GetInstance());\n'
        '  native_channel_->SetMethodCallHandler(\n'
        '      [this](const flutter::MethodCall<>& call,\n'
        '             std::unique_ptr<flutter::MethodResult<>> result) {\n'
        '        const std::string& method = call.method_name();\n'
        '        if (method == "shellAvailable") {\n'
        '          bool available = winui_host_ && winui_host_->IsAttached();\n'
        '          result->Success(flutter::EncodableValue(available));\n'
        '          return;\n'
        '        }\n'
        '        if (method == "shellUpdate") {\n'
        '          if (!winui_host_ || !winui_host_->IsAttached()) {\n'
        '            result->Success(flutter::EncodableValue(false));\n'
        '            return;\n'
        '          }\n'
        '          bool enable = false;\n'
        '          bool has_page = false;\n'
        '          bool blocked = false;\n'
        '          bool hide_flutter = false;\n'
        '          std::string json = "{}";\n'
        '          if (const auto* args = call.arguments()) {\n'
        '            json = MdWinuiHost::EncodableToJson(*args);\n'
        '            if (const auto* map = std::get_if<flutter::EncodableMap>(args)) {\n'
        '              auto find_bool = [map](const char* key, bool* out) {\n'
        '                auto it = map->find(flutter::EncodableValue(key));\n'
        '                if (it != map->end()) {\n'
        '                  if (const auto* b = std::get_if<bool>(&it->second)) {\n'
        '                    *out = *b;\n'
        '                  }\n'
        '                }\n'
        '              };\n'
        '              find_bool("on", &enable);\n'
        '              find_bool("blocked", &blocked);\n'
        '              find_bool("hideFlutter", &hide_flutter);\n'
        '              auto pit = map->find(flutter::EncodableValue("page"));\n'
        '              if (pit != map->end()) {\n'
        '                has_page = std::holds_alternative<flutter::EncodableMap>(pit->second);\n'
        '              }\n'
        '            }\n'
        '          }\n'
        '          std::string reply;\n'
        '          bool called = winui_host_->Call("shellUpdate", json, &reply);\n'
        '          bool ok = called && (reply == "true" ||\n'
        '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
        '          bool next_active = ok && enable;\n'
        '          bool next_page_active =\n'
        '              next_active && has_page && hide_flutter && !blocked;\n'
        '          if (winui_host_->IsShellActive() != next_active ||\n'
        '              winui_host_->IsPageActive() != next_page_active) {\n'
        '            winui_host_->SetShellActive(next_active);\n'
        '            winui_host_->SetPageActive(next_page_active);\n'
        '            UpdateContentLayout();\n'
        '          }\n'
        '          result->Success(flutter::EncodableValue(ok));\n'
        '          return;\n'
        '        }\n'
        '        if (method == "shellImage") {\n'
        '          if (!winui_host_ || !winui_host_->IsAttached() || !call.arguments()) {\n'
        '            result->Success(flutter::EncodableValue(false));\n'
        '            return;\n'
        '          }\n'
        '          std::string json = MdWinuiHost::EncodableToJson(*call.arguments());\n'
        '          std::string reply;\n'
        '          bool called = winui_host_->Call("shellImage", json, &reply);\n'
        '          bool ok = called && (reply == "true" ||\n'
        '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
        '          result->Success(flutter::EncodableValue(ok));\n'
        '          return;\n'
        '        }\n'
        '        result->NotImplemented();\n'
        '      });\n'
        '  if (winui_host_) {\n'
        '    winui_host_->SetTakeFocusHandler([this]() {\n'
        '      if (winui_host_ && winui_host_->ShouldHideFlutter()) {\n'
        '        return;\n'
        '      }\n'
        '      if (flutter_controller_ && flutter_controller_->view()) {\n'
        '        HWND flutter_hwnd = flutter_controller_->view()->GetNativeWindow();\n'
        '        if (flutter_hwnd) {\n'
        '          SetFocus(flutter_hwnd);\n'
        '        }\n'
        '      }\n'
        '    });\n'
        '    winui_host_->SetShellEventHandler([this](flutter::EncodableValue payload) {\n'
        '      if (native_channel_) {\n'
        '        native_channel_->InvokeMethod(\n'
        '            "shellEvent",\n'
        '            std::make_unique<flutter::EncodableValue>(std::move(payload)));\n'
        '      }\n'
        '    });\n'
        '  }\n'
        '  SetChildContent(flutter_controller_->view()->GetNativeWindow());\n'
        '  UpdateContentLayout();\n'
    )
    w3_channel = (
        w2_channel.replace(
            '        result->NotImplemented();\n',
            '        if (method == "settingsShow") {\n'
            '          if (!winui_host_ || !winui_host_->IsAttached()) {\n'
            '            result->Success(flutter::EncodableValue(false));\n'
            '            return;\n'
            '          }\n'
            '          std::string json = call.arguments()\n'
            '                                 ? MdWinuiHost::EncodableToJson(*call.arguments())\n'
            '                                 : "{}";\n'
            '          std::string reply;\n'
            '          bool called = winui_host_->Call("settingsShow", json, &reply);\n'
            '          bool ok = called && (reply == "true" ||\n'
            '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
            '          result->Success(flutter::EncodableValue(ok));\n'
            '          return;\n'
            '        }\n'
            '        if (method == "settingsUpdate") {\n'
            '          if (winui_host_ && winui_host_->IsAttached() && call.arguments()) {\n'
            '            std::string json = MdWinuiHost::EncodableToJson(*call.arguments());\n'
            '            winui_host_->Call("settingsUpdate", json);\n'
            '          }\n'
            '          result->Success();\n'
            '          return;\n'
            '        }\n'
            '        if (method == "settingsClose") {\n'
            '          bool ok = false;\n'
            '          if (winui_host_ && winui_host_->IsAttached()) {\n'
            '            std::string reply;\n'
            '            bool called = winui_host_->Call("settingsClose", "{}", &reply);\n'
            '            ok = called && (reply == "true" ||\n'
            '                            reply.find("\\"ok\\":true") != std::string::npos);\n'
            '          }\n'
            '          result->Success(flutter::EncodableValue(ok));\n'
            '          return;\n'
            '        }\n'
            '        if (method == "mainWindowFront") {\n'
            '          HWND hwnd = GetHandle();\n'
            '          if (hwnd && IsWindow(hwnd)) {\n'
            '            if (IsIconic(hwnd)) {\n'
            '              ShowWindow(hwnd, SW_RESTORE);\n'
            '            } else if (!IsWindowVisible(hwnd)) {\n'
            '              ShowWindow(hwnd, SW_SHOW);\n'
            '            }\n'
            '            SetForegroundWindow(hwnd);\n'
            '          }\n'
            '          result->Success();\n'
            '          return;\n'
            '        }\n'
            '        result->NotImplemented();\n',
        ).replace(
            '    winui_host_->SetShellEventHandler([this](flutter::EncodableValue payload) {\n'
            '      if (native_channel_) {\n'
            '        native_channel_->InvokeMethod(\n'
            '            "shellEvent",\n'
            '            std::make_unique<flutter::EncodableValue>(std::move(payload)));\n'
            '      }\n'
            '    });\n',
            '    winui_host_->SetShellEventHandler([this](flutter::EncodableValue payload) {\n'
            '      if (native_channel_) {\n'
            '        native_channel_->InvokeMethod(\n'
            '            "shellEvent",\n'
            '            std::make_unique<flutter::EncodableValue>(std::move(payload)));\n'
            '      }\n'
            '    });\n'
            '    winui_host_->SetSettingsEventHandler([this](flutter::EncodableValue payload) {\n'
            '      if (native_channel_) {\n'
            '        native_channel_->InvokeMethod(\n'
            '            "settingsEvent",\n'
            '            std::make_unique<flutter::EncodableValue>(std::move(payload)));\n'
            '      }\n'
            '    });\n',
        )
    )
    w4_channel = (
        w3_channel.replace(
            '        result->NotImplemented();\n',
            '        if (method == "capabilities") {\n'
            '          flutter::EncodableMap caps;\n'
            '          if (winui_host_ && winui_host_->IsAttached()) {\n'
            '            std::string reply;\n'
            '            flutter::EncodableValue parsed;\n'
            '            if (winui_host_->Call("capabilities", "{}", &reply) &&\n'
            '                MdWinuiHost::JsonToEncodable(reply, &parsed) &&\n'
            '                std::holds_alternative<flutter::EncodableMap>(parsed)) {\n'
            '              const auto& map = std::get<flutter::EncodableMap>(parsed);\n'
            '              if (map.find(flutter::EncodableValue("error")) == map.end()) {\n'
            '                caps = map;\n'
            '              }\n'
            '            }\n'
            '          }\n'
            '          result->Success(flutter::EncodableValue(std::move(caps)));\n'
            '          return;\n'
            '        }\n'
            '        if (method == "sheetShow") {\n'
            '          if (!winui_host_ || !winui_host_->IsAttached()) {\n'
            '            result->Success(flutter::EncodableValue(false));\n'
            '            return;\n'
            '          }\n'
            '          std::string json = call.arguments()\n'
            '                                 ? MdWinuiHost::EncodableToJson(*call.arguments())\n'
            '                                 : "{}";\n'
            '          std::string reply;\n'
            '          bool called = winui_host_->Call("sheetShow", json, &reply);\n'
            '          bool ok = called && (reply == "true" ||\n'
            '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
            '          result->Success(flutter::EncodableValue(ok));\n'
            '          return;\n'
            '        }\n'
            '        if (method == "sheetUpdate") {\n'
            '          if (winui_host_ && winui_host_->IsAttached() && call.arguments()) {\n'
            '            std::string json = MdWinuiHost::EncodableToJson(*call.arguments());\n'
            '            winui_host_->Call("sheetUpdate", json);\n'
            '          }\n'
            '          result->Success();\n'
            '          return;\n'
            '        }\n'
            '        if (method == "sheetClose") {\n'
            '          bool ok = false;\n'
            '          if (winui_host_ && winui_host_->IsAttached()) {\n'
            '            std::string json = call.arguments()\n'
            '                                   ? MdWinuiHost::EncodableToJson(*call.arguments())\n'
            '                                   : "{}";\n'
            '            std::string reply;\n'
            '            bool called = winui_host_->Call("sheetClose", json, &reply);\n'
            '            ok = called && (reply == "true" ||\n'
            '                            reply.find("\\"ok\\":true") != std::string::npos);\n'
            '          }\n'
            '          result->Success(flutter::EncodableValue(ok));\n'
            '          return;\n'
            '        }\n'
            '        if (method == "alert") {\n'
            '          if (!winui_host_ || !winui_host_->IsAttached() || !call.arguments()) {\n'
            '            result->Success();\n'
            '            return;\n'
            '          }\n'
            '          flutter::EncodableMap args_map;\n'
            '          if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {\n'
            '            args_map = *m;\n'
            '          }\n'
            '          int64_t req_id = next_native_request_id_++;\n'
            '          args_map[flutter::EncodableValue("requestId")] =\n'
            '              flutter::EncodableValue(req_id);\n'
            '          pending_alert_results_.emplace(req_id, std::move(result));\n'
            '          std::string json =\n'
            '              MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));\n'
            '          std::string reply;\n'
            '          bool called = winui_host_->Call("alert", json, &reply);\n'
            '          bool ok = called && (reply == "true" ||\n'
            '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
            '          if (!ok) {\n'
            '            auto it = pending_alert_results_.find(req_id);\n'
            '            if (it != pending_alert_results_.end()) {\n'
            '              auto res = std::move(it->second);\n'
            '              pending_alert_results_.erase(it);\n'
            '              if (res) res->Success();\n'
            '            }\n'
            '          }\n'
            '          return;\n'
            '        }\n'
            '        if (method == "dismissAlerts") {\n'
            '          if (winui_host_ && winui_host_->IsAttached()) {\n'
            '            std::string json = call.arguments()\n'
            '                                   ? MdWinuiHost::EncodableToJson(*call.arguments())\n'
            '                                   : "{}";\n'
            '            winui_host_->Call("dismissAlerts", json);\n'
            '          }\n'
            '          result->Success();\n'
            '          return;\n'
            '        }\n'
            '        if (method == "popUpMenu") {\n'
            '          if (!winui_host_ || !winui_host_->IsAttached() || !call.arguments()) {\n'
            '            result->Error("unavailable", "Native popup menu unavailable");\n'
            '            return;\n'
            '          }\n'
            '          flutter::EncodableMap args_map;\n'
            '          if (const auto* m = std::get_if<flutter::EncodableMap>(call.arguments())) {\n'
            '            args_map = *m;\n'
            '          }\n'
            '          int64_t req_id = next_native_request_id_++;\n'
            '          args_map[flutter::EncodableValue("requestId")] =\n'
            '              flutter::EncodableValue(req_id);\n'
            '          HWND view_hwnd =\n'
            '              (flutter_controller_ && flutter_controller_->view())\n'
            '                  ? flutter_controller_->view()->GetNativeWindow()\n'
            '                  : GetHandle();\n'
            '          POINT origin{0, 0};\n'
            '          if (view_hwnd) {\n'
            '            ClientToScreen(view_hwnd, &origin);\n'
            '          }\n'
            '          args_map[flutter::EncodableValue("viewOrigin")] =\n'
            '              flutter::EncodableValue(flutter::EncodableList{\n'
            '                  flutter::EncodableValue(static_cast<int32_t>(origin.x)),\n'
            '                  flutter::EncodableValue(static_cast<int32_t>(origin.y)),\n'
            '              });\n'
            '          args_map[flutter::EncodableValue("dpi")] = flutter::EncodableValue(\n'
            '              static_cast<int32_t>(MdWinuiHost::GetWindowDpi(GetHandle())));\n'
            '          pending_menu_results_.emplace(req_id, std::move(result));\n'
            '          std::string json =\n'
            '              MdWinuiHost::EncodableToJson(flutter::EncodableValue(args_map));\n'
            '          std::string reply;\n'
            '          bool called = winui_host_->Call("popUpMenu", json, &reply);\n'
            '          bool ok = called && (reply == "true" ||\n'
            '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
            '          if (!ok) {\n'
            '            auto it = pending_menu_results_.find(req_id);\n'
            '            if (it != pending_menu_results_.end()) {\n'
            '              auto res = std::move(it->second);\n'
            '              pending_menu_results_.erase(it);\n'
            '              if (res) {\n'
            '                res->Error("unavailable", "Native popup menu unavailable");\n'
            '              }\n'
            '            }\n'
            '          }\n'
            '          return;\n'
            '        }\n'
            '        if (method == "toast") {\n'
            '          if (!winui_host_ || !winui_host_->IsAttached() || !call.arguments()) {\n'
            '            result->Success(flutter::EncodableValue(false));\n'
            '            return;\n'
            '          }\n'
            '          std::string json = MdWinuiHost::EncodableToJson(*call.arguments());\n'
            '          std::string reply;\n'
            '          bool called = winui_host_->Call("toast", json, &reply);\n'
            '          bool ok = called && (reply == "true" ||\n'
            '                               reply.find("\\"ok\\":true") != std::string::npos);\n'
            '          result->Success(flutter::EncodableValue(ok));\n'
            '          return;\n'
            '        }\n'
            '        result->NotImplemented();\n',
        ).replace(
            '    winui_host_->SetSettingsEventHandler([this](flutter::EncodableValue payload) {\n'
            '      if (native_channel_) {\n'
            '        native_channel_->InvokeMethod(\n'
            '            "settingsEvent",\n'
            '            std::make_unique<flutter::EncodableValue>(std::move(payload)));\n'
            '      }\n'
            '    });\n',
            '    winui_host_->SetSettingsEventHandler([this](flutter::EncodableValue payload) {\n'
            '      if (native_channel_) {\n'
            '        native_channel_->InvokeMethod(\n'
            '            "settingsEvent",\n'
            '            std::make_unique<flutter::EncodableValue>(std::move(payload)));\n'
            '      }\n'
            '    });\n'
            '    winui_host_->SetSheetEventHandler([this](flutter::EncodableValue payload) {\n'
            '      if (native_channel_) {\n'
            '        native_channel_->InvokeMethod(\n'
            '            "sheetEvent",\n'
            '            std::make_unique<flutter::EncodableValue>(std::move(payload)));\n'
            '      }\n'
            '    });\n'
            '    winui_host_->SetAlertResultHandler([this](flutter::EncodableValue payload) {\n'
            '      const auto* map = std::get_if<flutter::EncodableMap>(&payload);\n'
            '      if (!map) return;\n'
            '      int64_t req_id = 0;\n'
            '      auto rid_it = map->find(flutter::EncodableValue("requestId"));\n'
            '      if (rid_it != map->end()) {\n'
            '        if (const auto* i32 = std::get_if<int32_t>(&rid_it->second)) {\n'
            '          req_id = *i32;\n'
            '        } else if (const auto* i64 = std::get_if<int64_t>(&rid_it->second)) {\n'
            '          req_id = *i64;\n'
            '        }\n'
            '      }\n'
            '      auto pit = pending_alert_results_.find(req_id);\n'
            '      if (pit == pending_alert_results_.end()) return;\n'
            '      auto res = std::move(pit->second);\n'
            '      pending_alert_results_.erase(pit);\n'
            '      if (!res) return;\n'
            '      bool ok = false;\n'
            '      auto ok_it = map->find(flutter::EncodableValue("ok"));\n'
            '      if (ok_it != map->end()) {\n'
            '        if (const auto* b = std::get_if<bool>(&ok_it->second)) ok = *b;\n'
            '      }\n'
            '      if (!ok) {\n'
            '        res->Success();\n'
            '        return;\n'
            '      }\n'
            '      flutter::EncodableMap reply_map;\n'
            '      auto copy_key = [&](const char* key) {\n'
            '        auto it = map->find(flutter::EncodableValue(key));\n'
            '        if (it != map->end()) {\n'
            '          reply_map.emplace(flutter::EncodableValue(key), it->second);\n'
            '        }\n'
            '      };\n'
            '      copy_key("button");\n'
            '      copy_key("text");\n'
            '      copy_key("checked");\n'
            '      res->Success(flutter::EncodableValue(std::move(reply_map)));\n'
            '    });\n'
            '    winui_host_->SetMenuResultHandler([this](flutter::EncodableValue payload) {\n'
            '      const auto* map = std::get_if<flutter::EncodableMap>(&payload);\n'
            '      if (!map) return;\n'
            '      int64_t req_id = 0;\n'
            '      auto rid_it = map->find(flutter::EncodableValue("requestId"));\n'
            '      if (rid_it != map->end()) {\n'
            '        if (const auto* i32 = std::get_if<int32_t>(&rid_it->second)) {\n'
            '          req_id = *i32;\n'
            '        } else if (const auto* i64 = std::get_if<int64_t>(&rid_it->second)) {\n'
            '          req_id = *i64;\n'
            '        }\n'
            '      }\n'
            '      auto pit = pending_menu_results_.find(req_id);\n'
            '      if (pit == pending_menu_results_.end()) return;\n'
            '      auto res = std::move(pit->second);\n'
            '      pending_menu_results_.erase(pit);\n'
            '      if (!res) return;\n'
            '      bool ok = false;\n'
            '      auto ok_it = map->find(flutter::EncodableValue("ok"));\n'
            '      if (ok_it != map->end()) {\n'
            '        if (const auto* b = std::get_if<bool>(&ok_it->second)) ok = *b;\n'
            '      }\n'
            '      if (!ok) {\n'
            '        res->Error("unavailable", "Native popup menu unavailable");\n'
            '        return;\n'
            '      }\n'
            '      auto ch_it = map->find(flutter::EncodableValue("chosen"));\n'
            '      if (ch_it != map->end()) {\n'
            '        if (const auto* i32 = std::get_if<int32_t>(&ch_it->second)) {\n'
            '          res->Success(flutter::EncodableValue(*i32));\n'
            '          return;\n'
            '        }\n'
            '        if (const auto* i64 = std::get_if<int64_t>(&ch_it->second)) {\n'
            '          res->Success(flutter::EncodableValue(static_cast<int32_t>(*i64)));\n'
            '          return;\n'
            '        }\n'
            '      }\n'
            '      res->Success();\n'
            '    });\n',
        )
    )
    w7_channel = w4_channel.replace(
        '  if (winui_host_) {\n',
        '  if (winui_host_) {\n'
        '    winui_host_->AttachFileTransferProbe(\n'
        '        flutter_controller_->engine()->messenger());\n',
        1,
    )
    child_content = '  SetChildContent(flutter_controller_->view()->GetNativeWindow());\n'
    flutter_first_channel = (
        child_content + startup_attach +
        w7_channel.replace(child_content, '').replace(
            '            UpdateContentLayout();\n'
            '          }\n'
            '          result->Success(flutter::EncodableValue(ok));\n',
            '            UpdateContentLayout();\n'
            '          }\n'
            '          result->Success(flutter::EncodableValue(ok && winui_host_->IsAttached()));\n',
        )
    )
    w9_channel = (
        flutter_first_channel.replace(
            '          bool has_page = false;\n',
            '          bool has_page = false;\n'
            '          bool has_incoming = false;\n',
            1,
        ).replace(
            '              auto pit = map->find(flutter::EncodableValue("page"));\n'
            '              if (pit != map->end()) {\n'
            '                has_page = std::holds_alternative<flutter::EncodableMap>(pit->second);\n'
            '              }\n',
            '              auto pit = map->find(flutter::EncodableValue("page"));\n'
            '              if (pit != map->end()) {\n'
            '                has_page = std::holds_alternative<flutter::EncodableMap>(pit->second);\n'
            '              }\n'
            '              auto fit = map->find(flutter::EncodableValue("full"));\n'
            '              if (fit != map->end()) {\n'
            '                if (const auto* fmap = std::get_if<flutter::EncodableMap>(&fit->second)) {\n'
            '                  auto kit = fmap->find(flutter::EncodableValue("kind"));\n'
            '                  if (kit != fmap->end()) {\n'
            '                    if (const auto* ks = std::get_if<std::string>(&kit->second)) {\n'
            '                      has_incoming = (*ks == "incoming");\n'
            '                    }\n'
            '                  }\n'
            '                }\n'
            '              }\n',
            1,
        ).replace(
            '          bool next_page_active =\n'
            '              next_active && has_page && hide_flutter && !blocked;\n',
            '          bool next_page_active =\n'
            '              next_active && (has_page || has_incoming) && hide_flutter && !blocked;\n',
            1,
        ).replace(
            '        if (method == "shellImage") {\n',
            '        if (method == "shellIncomingTimers") {\n'
            '          if (winui_host_ && winui_host_->IsAttached() && call.arguments()) {\n'
            '            std::string json = MdWinuiHost::EncodableToJson(*call.arguments());\n'
            '            winui_host_->Call("shellIncomingTimers", json);\n'
            '          }\n'
            '          result->Success();\n'
            '          return;\n'
            '        }\n'
            '        if (method == "shellImage") {\n',
            1,
        )
    )
    w10_channel = w9_channel.replace(
        '        if (method == "shellUpdate") {\n',
        '        if (method == "shellUpdate" || method == "nativeBootstrapStart") {\n',
        1,
    ).replace(
        '          if (const auto* args = call.arguments()) {\n',
        '          flutter::EncodableValue bootstrap_report;\n'
        '          const auto* args = call.arguments();\n'
        '          if (method == "nativeBootstrapStart") {\n'
        '            const auto* locale = args ? std::get_if<int32_t>(args) : nullptr;\n'
        '            if (!locale || !MdWinuiHost::ReadNativeBootstrap(*locale, &bootstrap_report)) {\n'
        '              result->Success(flutter::EncodableValue(false));\n'
        '              return;\n'
        '            }\n'
        '            args = &bootstrap_report;\n'
        '          }\n'
        '          if (args) {\n',
        1,
    )
    w11_channel = w9_channel.replace(
        '        if (method == "shellUpdate") {\n',
        '        if (method == "nativeBootstrapReport") {\n'
        '          const auto* args = call.arguments();\n'
        '          const auto* request = args ? std::get_if<std::string>(args) : nullptr;\n'
        '          auto report = request ? MdWinuiHost::ReadNativeBootstrap(*request) : std::string{};\n'
        '          if (report.empty()) result->Success();\n'
        '          else result->Success(flutter::EncodableValue(std::move(report)));\n'
        '          return;\n'
        '        }\n'
        '        if (method == "shellUpdate") {\n',
        1,
    )
    w12_channel = w11_channel.replace(
        '        if (method == "shellUpdate") {\n',
        '        if (method == "appearanceUpdate") {\n'
        '          std::string reply;\n'
        '          bool ok = winui_host_ && call.arguments() &&\n'
        '              winui_host_->Call("appearanceUpdate", MdWinuiHost::EncodableToJson(*call.arguments()), &reply) &&\n'
        '              reply == "true";\n'
        '          result->Success(flutter::EncodableValue(ok));\n'
        '          return;\n'
        '        }\n'
        '        if (method == "shellUpdate") {\n',
        1,
    )
    overlay.literal(
        cpp, "register mydesk/native channel and lay out island beside Flutter",
        child_content,
        w12_channel,
        previous=(w1_channel, w2_channel, w3_channel, w4_channel, w7_channel, flutter_first_channel, w9_channel, w10_channel, w11_channel),
    )
    w0_on_destroy = (
        'void FlutterWindow::OnDestroy() {\n'
        '  KillTimer(GetHandle(), kForceRedrawTimerId);\n'
        '  if (native_channel_) {\n'
        '    native_channel_->SetMethodCallHandler(nullptr);\n'
        '    native_channel_.reset();\n'
        '  }\n'
        '  ShutdownNativeShell();\n'
        '  if (flutter_controller_) {'
    )
    overlay.literal(
        cpp, "tear down mydesk/native channel and island in OnDestroy",
        'void FlutterWindow::OnDestroy() {\n'
        '  KillTimer(GetHandle(), kForceRedrawTimerId);\n'
        '  if (flutter_controller_) {',
        'void FlutterWindow::OnDestroy() {\n'
        '  KillTimer(GetHandle(), kForceRedrawTimerId);\n'
        '  for (auto& kv : pending_alert_results_) {\n'
        '    if (kv.second) kv.second->Success();\n'
        '  }\n'
        '  pending_alert_results_.clear();\n'
        '  for (auto& kv : pending_menu_results_) {\n'
        '    if (kv.second) kv.second->Success();\n'
        '  }\n'
        '  pending_menu_results_.clear();\n'
        '  if (native_channel_) {\n'
        '    native_channel_->SetMethodCallHandler(nullptr);\n'
        '    native_channel_.reset();\n'
        '  }\n'
        '  ShutdownNativeShell();\n'
        '  if (flutter_controller_) {',
        previous=w0_on_destroy,
    )
    w0_messages = (
        '  switch (message) {\n'
        '    case WM_SIZE:\n'
        '      if (winui_host_ && winui_host_->IsAttached()) {\n'
        '        UpdateContentLayout();\n'
        '        return 0;\n'
        '      }\n'
        '      break;\n'
        '    case WM_DPICHANGED:\n'
        '      if (winui_host_ && winui_host_->IsAttached()) {\n'
        '        LRESULT dpi_result =\n'
        '            Win32Window::MessageHandler(hwnd, message, wparam, lparam);\n'
        '        UpdateContentLayout();\n'
        '        return dpi_result;\n'
        '      }\n'
        '      break;\n'
        '    case WM_ACTIVATE:\n'
        '      if (winui_host_ && winui_host_->IsAttached()) {\n'
        '        WORD state = LOWORD(wparam);\n'
        '        if (state == WA_INACTIVE || winui_host_->IsFocusInIsland()) {\n'
        '          return 0;\n'
        '        }\n'
        '        if (state == WA_CLICKACTIVE) {\n'
        '          DWORD pos = GetMessagePos();\n'
        '          POINT pt{static_cast<SHORT>(LOWORD(pos)),\n'
        '                   static_cast<SHORT>(HIWORD(pos))};\n'
        '          if (winui_host_->IsScreenPointInIsland(pt)) {\n'
        '            return 0;\n'
        '          }\n'
        '        }\n'
        '      }\n'
        '      break;\n'
        '    case WM_FONTCHANGE:\n'
    )
    w2_messages = (
        '  switch (message) {\n'
        '    case MdWinuiHost::kWmEvent:\n'
        '      if (winui_host_) {\n'
        '        winui_host_->DrainEvents();\n'
        '        return 0;\n'
        '      }\n'
        '      break;\n'
        '    case WM_SIZE:\n'
        '      if (winui_host_ && winui_host_->IsAttached()) {\n'
        '        UpdateContentLayout();\n'
        '        return 0;\n'
        '      }\n'
        '      break;\n'
        '    case WM_DPICHANGED:\n'
        '      if (winui_host_ && winui_host_->IsAttached()) {\n'
        '        LRESULT dpi_result =\n'
        '            Win32Window::MessageHandler(hwnd, message, wparam, lparam);\n'
        '        UpdateContentLayout();\n'
        '        return dpi_result;\n'
        '      }\n'
        '      break;\n'
        '    case WM_ACTIVATE:\n'
        '      if (winui_host_ && winui_host_->IsAttached()) {\n'
        '        WORD state = LOWORD(wparam);\n'
        '        if (state == WA_INACTIVE || winui_host_->IsFocusInIsland()) {\n'
        '          return 0;\n'
        '        }\n'
        '        if (state == WA_CLICKACTIVE) {\n'
        '          DWORD pos = GetMessagePos();\n'
        '          POINT pt{static_cast<SHORT>(LOWORD(pos)),\n'
        '                   static_cast<SHORT>(HIWORD(pos))};\n'
        '          if (winui_host_->IsScreenPointInIsland(pt)) {\n'
        '            return 0;\n'
        '          }\n'
        '        }\n'
        '      }\n'
        '      break;\n'
        '    case WM_FONTCHANGE:\n'
    )
    overlay.literal(
        cpp, "forward WM_SIZE, WM_DPICHANGED and preserve island focus on WM_ACTIVATE",
        '  switch (message) {\n'
        '    case WM_FONTCHANGE:\n',
        w2_messages.replace(
            '          if (winui_host_->IsScreenPointInIsland(pt)) {\n'
            '            return 0;\n'
            '          }\n'
            '        }\n',
            '          if (winui_host_->IsScreenPointInIsland(pt)) {\n'
            '            return 0;\n'
            '          }\n'
            '        }\n'
            '        if (winui_host_->ShouldHideFlutter()) {\n'
            '          winui_host_->FocusNativePage();\n'
            '          return 0;\n'
            '        }\n',
        ),
        previous=(w0_messages, w2_messages),
    )
    overlay.literal(
        cpp, "skip ForceChildRefresh while Flutter HWND is hidden under a native page",
        '          ForceChildRefresh(flutter_controller_->view()->GetNativeWindow());\n'
        '          KillTimer(hwnd, kForceRedrawTimerId);',
        '          if (!winui_host_ || !winui_host_->ShouldHideFlutter()) {\n'
        '            ForceChildRefresh(flutter_controller_->view()->GetNativeWindow());\n'
        '          }\n'
        '          KillTimer(hwnd, kForceRedrawTimerId);',
    )
    overlay.literal(
        cpp, "skip fallback ForceChildRefresh while Flutter HWND is hidden",
        '        } else {\n'
        '          ForceChildRefresh(flutter_controller_->view()->GetNativeWindow());\n'
        '        }',
        '        } else if (!winui_host_ || !winui_host_->ShouldHideFlutter()) {\n'
        '          ForceChildRefresh(flutter_controller_->view()->GetNativeWindow());\n'
        '        }',
    )

    main_cpp = f"{runner}/main.cpp"
    overlay.literal(
        main_cpp, "enable WinUI shell only for the main window",
        '  FlutterWindow window(project);\n',
        '  FlutterWindow window(project, !is_cm_page && !is_install_page);\n',
    )
    overlay.literal(
        main_cpp, "pre-translate WinUI island messages and shut down before CoUninitialize",
        '  ::MSG msg;\n'
        '  while (::GetMessage(&msg, nullptr, 0, 0))\n'
        '  {\n'
        '    ::TranslateMessage(&msg);\n'
        '    ::DispatchMessage(&msg);\n'
        '  }\n'
        '\n'
        '  ::CoUninitialize();',
        '  ::MSG msg;\n'
        '  while (::GetMessage(&msg, nullptr, 0, 0))\n'
        '  {\n'
        '    if (window.PreTranslateMessage(&msg)) {\n'
        '      continue;\n'
        '    }\n'
        '    ::TranslateMessage(&msg);\n'
        '    ::DispatchMessage(&msg);\n'
        '  }\n'
        '\n'
        '  window.ShutdownNativeShell();\n'
        '  ::CoUninitialize();',
    )

    main_dart = "flutter/lib/main.dart"
    session_imp = "import 'package:flutter_hbb/desktop/screen/desktop_terminal_screen.dart';\n"
    overlay.literal(
        main_dart, "import Windows session-window native capability probe",
        session_imp,
        session_imp +
        "import 'package:flutter_hbb/mydesk/native/md_native.dart' show mdNativeProbeSessionWindow; // MYDESK_UI\n",
    )
    overlay.literal(
        main_dart, "probe Windows native capabilities once per session window engine",
        'void runMultiWindow(\n'
        '  Map<String, dynamic> argument,\n'
        '  String appType,\n'
        ') async {\n'
        '  await initEnv(appType);\n',
        'void runMultiWindow(\n'
        '  Map<String, dynamic> argument,\n'
        '  String appType,\n'
        ') async {\n'
        '  await initEnv(appType);\n'
        '  await mdNativeProbeSessionWindow(); // MYDESK_UI\n',
    )

    dialog = "flutter/lib/common/widgets/dialog.dart"
    anchor = "import '../../models/platform_model.dart';\n"
    password_import = anchor + "import '../../mydesk/remote/windows_remote_password.dart'; // MYDESK_UI\n"
    overlay.literal(
        dialog, "import remote password prompt and dismissal guard", anchor,
        password_import + "import '../../mydesk/native/md_native.dart' show mdNativeDismissCount;\n",
        previous=password_import,
    )
    remote_peer = """  final peerId = (isWindows || isMacOS) && desktopType == DesktopType.remote
      ? ffi?.id
      : null;
"""
    retry = """    OverlayDialogManager dialogManager, type, title, text, {FFI? ffi}) {
  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    cancel() {
      close();
      closeConnection();
    }

    submit() {
      enterPasswordDialog(sessionId, dialogManager, ffi: ffi); // MYDESK_UI
"""
    overlay.literal(
        dialog, "keep cancellation and password retry on the originating remote tab",
        retry.replace(", {FFI? ffi}", "").replace(", ffi: ffi); // MYDESK_UI", ");"),
        retry.replace("  dialogManager.dismissAll();\n", remote_peer + "  dialogManager.dismissAll();\n")
             .replace("      closeConnection();", "      closeConnection(id: peerId);"),
        previous=retry,
    )
    anchor = "    SessionID sessionId, OverlayDialogManager dialogManager) async {\n"
    overlay.literal(
        dialog, "route remote password requests to WinUI when available",
        "void enterPasswordDialog(\n" + anchor,
        "void enterPasswordDialog(SessionID sessionId, OverlayDialogManager dialogManager,\n"
        "    {FFI? ffi}) async {\n"
        "  if (isWindows && ffi != null && await mdShowWindowsRemotePassword(ffi, sessionId)) return; // MYDESK_UI\n",
    )
    anchor = """  await _connectDialog(
    sessionId,
    dialogManager,
    passwordController: TextEditingController(),
  );
}

void enterUserLoginDialog"""
    overlay.literal(dialog, "bind the Flutter verification code form to its remote session",
                    anchor, anchor.replace("""    passwordController: TextEditingController(),
""", """    passwordController: TextEditingController(),
    remoteSession: (isWindows || isMacOS) && desktopType == DesktopType.remote
        ? ffi
        : null,
"""))
    anchor = """  bool waitForAccept = false,
}) async {
  final errUsername = ''.obs;
  var rememberPassword = false;
  if (passwordController != null) {
    rememberPassword =
        await bind.sessionGetRemember(sessionId: sessionId) ?? false;
  }
"""
    overlay.literal(dialog, "preserve the remote tab during the remember-password lookup",
                    anchor, """  bool waitForAccept = false,
  FFI? remoteSession,
}) async {
  final peerId = remoteSession?.id;
  final dismissCount =
      remoteSession == null ? null : mdNativeDismissCount(dialogManager);
  final errUsername = ''.obs;
  var rememberPassword = false;
  if (passwordController != null) {
    rememberPassword =
        await bind.sessionGetRemember(sessionId: sessionId) ?? false;
    if (remoteSession != null &&
        (remoteSession.closed ||
            mdNativeDismissCount(dialogManager) != dismissCount)) {
      passwordController.dispose();
      return;
    }
  }
""")
    anchor = """  dialogManager.dismissAll();
  dialogManager.show((setState, close, context) {
    cancel() {
      close();
      closeConnection();
    }

    submit() {
      if (osUsernameController != null) {
"""
    overlay.literal(dialog, "close the verification code form's remote tab",
                    anchor, "  void cancelConnection() => closeConnection(id: peerId);\n" +
                    anchor.replace("      closeConnection();", "      cancelConnection();"))
    anchor = """        dialogManager.showLoading(translate('Logging in...'),
            onCancel: closeConnection);
      }
    }

    descWidget(String text) {
"""
    overlay.literal(dialog, "keep login progress cancellation on the same remote tab",
                    anchor, anchor.replace("onCancel: closeConnection", "onCancel: cancelConnection"))
    model = "flutter/lib/models/model.dart"
    overlay.literal(
        model, "provide the real session for remote password prompts",
        "      wrongPasswordDialog(sessionId, dialogManager, type, title, text);\n"
        "    } else if (type == 'input-2fa') {\n"
        "      enter2FaDialog(sessionId, dialogManager);\n"
        "    } else if (type == 'input-password') {\n"
        "      enterPasswordDialog(sessionId, dialogManager);\n",
        "      wrongPasswordDialog(sessionId, dialogManager, type, title, text, ffi: parent.target); // MYDESK_UI\n"
        "    } else if (type == 'input-2fa') {\n"
        "      enter2FaDialog(sessionId, dialogManager);\n"
        "    } else if (type == 'input-password') {\n"
        "      enterPasswordDialog(sessionId, dialogManager, ffi: parent.target); // MYDESK_UI\n",
    )


def patch_upstream_flutter_ui(overlay):
    """Settings without per-transport switches (connections choose direct paths
    automatically) and the bundled Windows UI font in upstream Flutter widgets."""
    for path, old, new in (
        ('flutter/lib/common/widgets/keyboard_shortcuts/page_body.dart',
         "import 'package:flutter/material.dart';\n\n",
         "import 'package:flutter/material.dart';\nimport 'package:flutter_hbb/mydesk/windows_ui_font.dart';\n\n"),
        ('flutter/lib/common/widgets/keyboard_shortcuts/page_body.dart',
         "                fontFamily: defaultTargetPlatform == TargetPlatform.windows\n                    ? 'Consolas'\n                    : 'monospace',\n",
         "                fontFamily: defaultTargetPlatform == TargetPlatform.windows\n                    ? mdWindowsUiFontFamily ?? 'Consolas'\n                    : 'monospace',\n"),
        ('flutter/lib/common/widgets/keyboard_shortcuts/page_body.dart',
         "          fontFamily: defaultTargetPlatform == TargetPlatform.windows\n              ? 'Consolas'\n              : 'monospace',\n",
         "          fontFamily: defaultTargetPlatform == TargetPlatform.windows\n              ? mdWindowsUiFontFamily ?? 'Consolas'\n              : 'monospace',\n"),
        ('flutter/lib/common/widgets/overlay.dart',
         "import 'package:flutter/material.dart';\nimport 'package:flutter_hbb/common.dart';\n",
         "import 'package:flutter/material.dart';\nimport 'package:flutter_hbb/mydesk/windows_ui_font.dart';\nimport 'package:flutter_hbb/common.dart';\n"),
        ('flutter/lib/common/widgets/overlay.dart',
         '                translate("Chat"),\n                style: const TextStyle(\n                    color: Colors.white,\n                    fontFamily: \'WorkSans\',\n                    fontWeight: FontWeight.bold,\n',
         '                translate("Chat"),\n                style: TextStyle(\n                    color: Colors.white,\n                    fontFamily: mdWindowsUiFontFamily ?? \'WorkSans\',\n                    fontWeight: FontWeight.bold,\n'),
        ('flutter/lib/desktop/pages/connection_page.dart',
         "import 'package:flutter/material.dart';\nimport 'package:flutter_hbb/common/widgets/connection_page_title.dart';\n",
         "import 'package:flutter/material.dart';\nimport 'package:flutter_hbb/mydesk/windows_ui_font.dart';\nimport 'package:flutter_hbb/common/widgets/connection_page_title.dart';\n"),
        ('flutter/lib/desktop/pages/connection_page.dart',
         "                          focusNode: fieldFocusNode,\n                          style: const TextStyle(\n                            fontFamily: 'WorkSans',\n                            fontSize: 22,\n",
         "                          focusNode: fieldFocusNode,\n                          style: TextStyle(\n                            fontFamily: mdWindowsUiFontFamily ?? 'WorkSans',\n                            fontSize: 22,\n"),
        ('flutter/lib/desktop/pages/desktop_setting_page.dart',
         "          kOptionDirectxCapture,\n        ),\n      if (!isWeb && !incomingOnly) ...[\n        _OptionCheckBox(\n          context,\n          'Enable TCP hole punching',\n          kOptionEnableTcpPunch,\n          isServer: false,\n        ),\n        _OptionCheckBox(\n          context,\n          'Enable UDP hole punching',\n          kOptionEnableUdpPunch,\n          isServer: false,\n        ),\n        _OptionCheckBox(\n          context,\n          'Enable IPv6 P2P connection',\n          kOptionEnableIpv6Punch,\n          isServer: false,\n        ),\n      ],\n      if (!incomingOnly) ...webrtcOptions(context),\n      if (!isWeb && !incomingOnly)\n        Tooltip(\n",
         '          kOptionDirectxCapture,\n        ),\n      if (!isWeb && !incomingOnly)\n        Tooltip(\n'),
        ('flutter/lib/desktop/pages/desktop_setting_page.dart',
         '      ).marginOnly(left: _kContentHMargin);\n    });\n  }\n\n  // How long an already-connected relay is held back to give the direct WebRTC\n  // attempt a chance to win. It only means anything while WebRTC is on, so it\n  // follows the checkbox as an indented sub-option and is hidden outright when\n  // the box is clear — the shape `directIp` uses for its port.\n  List<Widget> webrtcOptions(BuildContext context) {\n    final stored = bind.mainGetLocalOption(key: kOptionRelayFallbackDelay);\n    final controller = TextEditingController(text: stored);\n    // What the field holds against what is saved. Apply is offered only while\n    // the two differ, so an untouched field shows no button at all, and neither\n    // does one typed back to its saved value or cleared when nothing was saved\n    // — the state an "edited" flag alone would still call dirty.\n    final typed = RxString(stored);\n    final saved = RxString(stored);\n    return [\n      _OptionCheckBox(\n        context,\n        \'Enable WebRTC P2P connection\',\n        kOptionEnableWebrtc,\n        isServer: false,\n        update: (_) => setState(() {}),\n      ),\n      () {\n        final enabled = mainGetLocalBoolOptionSync(kOptionEnableWebrtc);\n        final isOptFixed = isOptionFixed(kOptionRelayFallbackDelay);\n        return Offstage(\n          offstage: !enabled,\n          child: Tooltip(\n            message: translate(\'relay-fallback-delay-tip\'),\n            child: _SubLabeledWidget(\n              context,\n              \'Relay fallback delay in seconds\',\n              Row(children: [\n                SizedBox(\n                  width: 95,\n                  child: TextField(\n                    controller: controller,\n                    enabled: enabled && !isOptFixed,\n                    onChanged: (v) => typed.value = v,\n                    inputFormatters: [\n                      // Seconds, at most one decimal. Clearing the field is\n                      // allowed and restores the built-in default.\n                      FilteringTextInputFormatter.allow(\n                          RegExp(r\'^([0-9]|[1-9][0-9])(\\.[0-9]?)?$\')),\n                    ],\n                    decoration: const InputDecoration(\n                      hintText: \'2.5\',\n                      contentPadding:\n                          EdgeInsets.symmetric(vertical: 12, horizontal: 12),\n                    ),\n                  ).workaroundFreezeLinuxMint().marginOnly(right: 15),\n                ),\n                Obx(() => Offstage(\n                      offstage: typed.value.trim() == saved.value.trim(),\n                      child: ElevatedButton(\n                        onPressed: enabled &&\n                                !isOptFixed &&\n                                !typed.value.trim().endsWith(\'.\') &&\n                                double.tryParse(typed.value.trim()) != 0\n                            ? () async {\n                                final v = controller.text.trim();\n                                await bind.mainSetLocalOption(\n                                    key: kOptionRelayFallbackDelay, value: v);\n                                if (controller.text != v) controller.text = v;\n                                typed.value = v;\n                                saved.value = v;\n                              }\n                            : null,\n                        child: Text(translate(\'Apply\')),\n                      ),\n                    ))\n              ]),\n              enabled: enabled && !isOptFixed,\n            ),\n          ),\n        );\n      }(),\n    ];\n  }\n}\n',
         '      ).marginOnly(left: _kContentHMargin);\n    });\n  }\n}\n'),
        ('flutter/lib/mobile/pages/settings_page.dart',
         '  var _enableTrustedDevices = false;\n  var _enableTcpPunch = false;\n  var _enableUdpPunch = false;\n  var _allowInsecureTlsFallback = false;\n  var _disableUdp = false;\n  var _enableIpv6Punch = false;\n  var _enableWebrtc = false;\n  var _isUsingPublicServer = false;\n',
         '  var _enableTrustedDevices = false;\n  var _allowInsecureTlsFallback = false;\n  var _disableUdp = false;\n  var _isUsingPublicServer = false;\n'),
        ('flutter/lib/mobile/pages/settings_page.dart',
         '    _enableTrustedDevices = mainGetBoolOptionSync(kOptionEnableTrustedDevices);\n    _enableTcpPunch = mainGetLocalBoolOptionSync(kOptionEnableTcpPunch);\n    _enableUdpPunch = mainGetLocalBoolOptionSync(kOptionEnableUdpPunch);\n    _enableIpv6Punch = mainGetLocalBoolOptionSync(kOptionEnableIpv6Punch);\n    _enableWebrtc = mainGetLocalBoolOptionSync(kOptionEnableWebrtc);\n    _allowAskForNoteAtEndOfConnection =\n',
         '    _enableTrustedDevices = mainGetBoolOptionSync(kOptionEnableTrustedDevices);\n    _allowAskForNoteAtEndOfConnection =\n'),
        ('flutter/lib/mobile/pages/settings_page.dart',
         "                        _disableUdp = newValue;\n                      });\n                    },\n            ),\n          if (!incomingOnly)\n            SettingsTile.switchTile(\n              title: Text(translate('Enable TCP hole punching')),\n              initialValue: _enableTcpPunch,\n              onToggle: isOptionFixed(kOptionEnableTcpPunch)\n                  ? null\n                  : (v) async {\n                      await mainSetLocalBoolOption(kOptionEnableTcpPunch, v);\n                      final newValue =\n                          mainGetLocalBoolOptionSync(kOptionEnableTcpPunch);\n                      setState(() {\n                        _enableTcpPunch = newValue;\n                      });\n                    },\n            ),\n          if (!incomingOnly)\n            SettingsTile.switchTile(\n              title: Text(translate('Enable UDP hole punching')),\n              initialValue: _enableUdpPunch,\n              onToggle: isOptionFixed(kOptionEnableUdpPunch)\n                  ? null\n                  : (v) async {\n                      await mainSetLocalBoolOption(kOptionEnableUdpPunch, v);\n                      final newValue =\n                          mainGetLocalBoolOptionSync(kOptionEnableUdpPunch);\n                      setState(() {\n                        _enableUdpPunch = newValue;\n                      });\n                    },\n            ),\n          if (!incomingOnly)\n            SettingsTile.switchTile(\n              title: Text(translate('Enable IPv6 P2P connection')),\n              initialValue: _enableIpv6Punch,\n              onToggle: isOptionFixed(kOptionEnableIpv6Punch)\n                  ? null\n                  : (v) async {\n                      await mainSetLocalBoolOption(kOptionEnableIpv6Punch, v);\n                      final newValue =\n                          mainGetLocalBoolOptionSync(kOptionEnableIpv6Punch);\n                      setState(() {\n                        _enableIpv6Punch = newValue;\n                      });\n                    },\n            ),\n          if (!incomingOnly)\n            SettingsTile.switchTile(\n              title: Text(translate('Enable WebRTC P2P connection')),\n              initialValue: _enableWebrtc,\n              onToggle: isOptionFixed(kOptionEnableWebrtc)\n                  ? null\n                  : (v) async {\n                      await mainSetLocalBoolOption(kOptionEnableWebrtc, v);\n                      final newValue =\n                          mainGetLocalBoolOptionSync(kOptionEnableWebrtc);\n                      setState(() {\n                        _enableWebrtc = newValue;\n                      });\n                    },\n            ),\n          SettingsTile(\n              title: Text(translate('Language')),\n              leading: Icon(Icons.translate),\n              onPressed: (context) {\n",
         "                        _disableUdp = newValue;\n                      });\n                    },\n            ),\n          SettingsTile(\n              title: Text(translate('Language')),\n              leading: Icon(Icons.translate),\n              onPressed: (context) {\n"),
    ):
        overlay.literal(path, "Windows UI font and automatic transports in upstream Flutter UI", old, new)


def patch_tool_tab_labels(overlay):
    """File transfer, port forwarding and camera tabs show the device name
    like the remote tabs, not "id@hostname"."""
    overlay.literal(
        TAB_BAR, "MyDesk UI tool tab labels",
        "    final alias = bind.mainGetPeerOptionSync(id: peerId, key: 'alias');\n"
        "    return RxString(getDesktopTabLabel(peerId, alias));\n",
        "    return RxString(myDeskDeviceName(peerId, null)); // MYDESK_UI\n",
        2)
    anchor = "import '../../mydesk/native/md_native.dart'; // MYDESK_UI\n"
    overlay.literal(
        TAB_BAR, "MyDesk UI tool tab labels import", anchor,
        anchor + "import '../../mydesk/remote/session_state.dart' show myDeskDeviceName; // MYDESK_UI\n")
    model = "flutter/lib/models/model.dart"
    overlay.literal(
        model, "MyDesk UI tool tab labels on alias change",
        "    String label = getDesktopTabLabel(peerId, alias);\n",
        "    final label = alias.isNotEmpty ? alias : myDeskDeviceName(peerId, null); // MYDESK_UI\n")
    anchor = "import 'dart:ui' as ui;\n"
    overlay.literal(
        model, "MyDesk UI tool tab labels on alias change import", anchor,
        anchor + "import 'package:flutter_hbb/mydesk/remote/session_state.dart' show myDeskDeviceName; // MYDESK_UI\n")


def patch_cm_hide_peer_id(overlay):
    """Device IDs show only on the remote assistance page: the controlled
    side's connection card keeps the controller's name without its ID."""
    overlay.literal(
        "flutter/lib/desktop/pages/server_page.dart", "MyDesk UI CM card without ID",
        """                FittedBox(
                  child: Text(
                    "(${client.peerId})",
                    style: TextStyle(color: Colors.white, fontSize: 14),
                  ),
                ),
""",
        "                // MYDESK_UI: device IDs show only on the remote assistance page\n")


def patch_mac_tray_icon(overlay):
    """macOS draws the status item as a template (alpha only): the colored,
    opaque app icon from flutter_assets turned into a solid square. Use the
    bundled monochrome tray glyph there."""
    overlay.literal(
        "src/tray.rs", "MyDesk mac tray template glyph",
        "        let image = load_icon_from_asset()\n",
        "        // MyDesk: the opaque app icon renders as a solid square as a template.\n"
        "        #[cfg(target_os = \"macos\")]\n"
        "        let asset: Option<image::DynamicImage> = {\n"
        "            let _ = load_icon_from_asset;\n"
        "            None\n"
        "        };\n"
        "        #[cfg(not(target_os = \"macos\"))]\n"
        "        let asset = load_icon_from_asset();\n"
        "        let image = asset\n",
    )
    # Windows: flutter_assets/assets/icon.png is the opaque Mac-style square,
    # while the taskbar shows the exe's logo-only icon (UU). Use that resource
    # in the tray too, at the size Windows picks for the DPI.
    overlay.literal(
        "src/tray.rs", "MyDesk Windows tray uses the exe icon",
        '    let icon = tray_icon::Icon::from_rgba(icon_rgba, icon_width, icon_height)\n'
        '        .context("Failed to open icon")?;\n',
        '    let icon = tray_icon::Icon::from_rgba(icon_rgba, icon_width, icon_height)\n'
        '        .context("Failed to open icon")?;\n'
        '    #[cfg(windows)]\n'
        '    let icon = md_exe_tray_icon().unwrap_or(icon); // MyDesk: IDI_APP_ICON\n',
        previous='    let icon = tray_icon::Icon::from_rgba(icon_rgba, icon_width, icon_height)\n'
                 '        .context("Failed to open icon")?;\n'
                 '    #[cfg(windows)]\n'
                 '    let icon = tray_icon::Icon::from_resource(101, None).unwrap_or(icon); // MyDesk: IDI_APP_ICON\n',
    )
    # Icon::from_resource looks in the module the tray code lives in
    # (librustdesk.dll), which has no icon 101; the exe has it.
    anchor = "fn load_icon_from_asset() -> Option<image::DynamicImage> {\n"
    overlay.literal(
        "src/tray.rs", "MyDesk Windows tray icon from the exe", anchor,
        '''/// MyDesk: the exe's IDI_APP_ICON at the small-icon size for this DPI.
#[cfg(windows)]
fn md_exe_tray_icon() -> Option<tray_icon::Icon> {
    use winapi::um::libloaderapi::GetModuleHandleW;
    use winapi::um::winuser::{
        GetSystemMetrics, LoadImageW, IMAGE_ICON, MAKEINTRESOURCEW, SM_CXSMICON, SM_CYSMICON,
    };
    unsafe {
        let handle = LoadImageW(
            GetModuleHandleW(std::ptr::null()),
            MAKEINTRESOURCEW(101),
            IMAGE_ICON,
            GetSystemMetrics(SM_CXSMICON),
            GetSystemMetrics(SM_CYSMICON),
            0,
        );
        if handle.is_null() {
            log::warn!("tray: exe icon 101 not loaded: {}", std::io::Error::last_os_error());
            return None;
        }
        Some(tray_icon::Icon::from_handle(handle as isize))
    }
}

''' + anchor)


def patch_fixed_session_shortcuts(overlay):
    """UU's fixed session shortcuts (Windows/Linux: Ctrl+Alt+F fullscreen,
    Ctrl+Alt+G floating ball; macOS: ⌃⌥O ball) are matched in Rust ahead of
    the configurable bindings, so they work whatever the shortcut settings
    say and while the keyboard hook keeps keys away from Flutter."""
    path = "src/keyboard/shortcuts.rs"
    anchor = ("pub fn match_event(event: &rdev::Event) -> Option<String> {\n"
              "    let bindings = current();\n")
    overlay.literal(
        path, "MyDesk fixed session shortcuts", anchor,
        "/// MyDesk: action id of the floating control-center ball toggle.\n"
        "pub const MD_TOGGLE_FLOATING_BALL: &str = \"md_toggle_floating_ball\";\n"
        "\n"
        "fn md_fixed_shortcut(event: &rdev::Event) -> Option<String> {\n"
        "    let rdev::EventType::KeyPress(key) = event.event_type else {\n"
        "        return None;\n"
        "    };\n"
        "    let (alt, ctrl, shift, command) =\n"
        "        crate::keyboard::client::get_modifiers_state(false, false, false, false);\n"
        "    if !alt || !ctrl || shift || command {\n"
        "        return None;\n"
        "    }\n"
        "    #[cfg(not(target_os = \"macos\"))]\n"
        "    if super::MODIFIERS_STATE.lock().unwrap().get(&rdev::Key::AltGr) == Some(&true) {\n"
        "        return None; // AltGr is text input\n"
        "    }\n"
        "    #[cfg(target_os = \"macos\")]\n"
        "    let action = match key {\n"
        "        rdev::Key::KeyO => MD_TOGGLE_FLOATING_BALL,\n"
        "        _ => return None,\n"
        "    };\n"
        "    #[cfg(not(target_os = \"macos\"))]\n"
        "    let action = match key {\n"
        "        rdev::Key::KeyF => action_id::TOGGLE_FULLSCREEN,\n"
        "        rdev::Key::KeyG => MD_TOGGLE_FLOATING_BALL,\n"
        "        _ => return None,\n"
        "    };\n"
        "    log::info!(\"fixed shortcut: {action}\");\n"
        "    Some(action.to_owned())\n"
        "}\n"
        "\n"
        "pub fn match_event(event: &rdev::Event) -> Option<String> {\n"
        "    if let Some(action) = md_fixed_shortcut(event) {\n"
        "        return Some(action);\n"
        "    }\n"
        "    let bindings = current();\n",
    )
    overlay.literal(
        path, "MyDesk shortcut delivery log",
        "            &[session_id],\n"
        "        );\n"
        "    }\n"
        "}\n",
        "            &[session_id],\n"
        "        );\n"
        "    } else {\n"
        "        log::warn!(\"shortcut {action_id}: no session {session_id:?}\");\n"
        "    }\n"
        "}\n",
    )


def patch_wallpaper_assets(overlay):
    """Connecting-screen fallback wallpapers (flutter/lib/mydesk/remote/
    connecting_card.dart)."""
    anchor = "    - assets/mydesk_icons/\n"
    overlay.literal("flutter/pubspec.yaml", "MyDesk wallpaper assets", anchor,
                    anchor + "    - assets/mydesk_wallpapers/\n")


def patch_live_quality_switch(overlay):
    """Control-center 画质 / 帧率 picks take effect at once.

    VideoToolbox (and MediaCodec) read bit_rate only when the encoder opens, so
    set_bitrate is a silent no-op there: report them as unable to change
    quality, and rebuild the encoder for a custom tier as well (a custom ratio
    only changes on a user pick while ABR is off). A raised frame-rate cap
    re-arms the startup doubling instead of creeping up ~2 fps a second; a
    lowered cap applies on the spot.
    """
    overlay.literal(
        "libs/scrap/src/common/hwcodec.rs", "MyDesk live quality: fixed-rate hw encoders",
        '        ["vaapi"].iter().all(|&x| !self.config.name.contains(x))',
        '        // MyDesk: VideoToolbox / MediaCodec ignore bit_rate after open.\n'
        '        ["vaapi", "videotoolbox", "mediacodec"]\n'
        '            .iter()\n'
        '            .all(|&x| !self.config.name.contains(x))',
    )
    video = "src/server/video_service.rs"
    overlay.literal(
        video, "MyDesk live quality: rebuild in place",
        "            if !video_qos.in_vbr_state() && !video_qos.latest_quality().is_custom() {\n"
        "                log::info!(\"switch to change quality\");\n"
        "                bail!(\"SWITCH\");\n"
        "            }",
        "            // MyDesk: custom tiers too (the ratio moves only on a user pick\n"
        "            // here), and without restarting capture: the loop swaps encoders.\n"
        "            if !video_qos.in_vbr_state() {\n"
        "                *md_rebuild = true;\n"
        "            }",
    )
    overlay.literal(
        video, "MyDesk live quality: rebuild flag param",
        "fn check_qos(\n    encoder: &mut Encoder,\n",
        "fn check_qos(\n    encoder: &mut Encoder,\n    md_rebuild: &mut bool,\n",
    )
    overlay.literal(
        video, "MyDesk live quality: swap encoder in the loop",
        "        check_qos(\n"
        "            &mut encoder,\n"
        "            &mut quality,\n"
        "            &mut spf,\n"
        "            client_record,\n"
        "            &mut send_counter,\n"
        "            &mut second_instant,\n"
        "            &sp.name(),\n"
        "        )?;\n",
        "        let mut md_rebuild = false;\n"
        "        check_qos(\n"
        "            &mut encoder,\n"
        "            &mut md_rebuild,\n"
        "            &mut quality,\n"
        "            &mut spf,\n"
        "            client_record,\n"
        "            &mut send_counter,\n"
        "            &mut second_instant,\n"
        "            &sp.name(),\n"
        "        )?;\n"
        "        if md_rebuild {\n"
        "            // MyDesk: same codec and size, new bitrate. The new encoder opens\n"
        "            // with a keyframe the viewer's decoder takes in stride: no\n"
        "            // capture restart, no display-changed round trip, no flash.\n"
        "            encoder = md_encoder_at_quality(&encoder_cfg, quality, use_i444)?;\n"
        "            VIDEO_QOS.lock().unwrap().store_bitrate(encoder.bitrate());\n"
        "            first_frame = true;\n"
        "            encoder_warmed_up = false;\n"
        "            encode_fail_counter = 0;\n"
        "        }\n",
    )
    anchor = "fn check_qos(\n"
    overlay.literal(
        video, "MyDesk live quality: encoder at quality helper", anchor,
        "// MyDesk: a fresh encoder for a new quality ratio, for encoders that only\n"
        "// read their bitrate when they open (VideoToolbox, MediaCodec, VAAPI).\n"
        "fn md_encoder_at_quality(cfg: &EncoderCfg, quality: f32, i444: bool) -> ResultType<Encoder> {\n"
        "    #[cfg(feature = \"hwcodec\")]\n"
        "    if let EncoderCfg::HWRAM(hw) = cfg {\n"
        "        let mut hw = hw.clone();\n"
        "        hw.quality = quality;\n"
        "        log::info!(\"rebuild encoder in place, quality: {quality}\");\n"
        "        return Encoder::new(EncoderCfg::HWRAM(hw), i444);\n"
        "    }\n"
        "    let _ = (cfg, quality, i444);\n"
        "    log::info!(\"switch to change quality\");\n"
        "    bail!(\"SWITCH\");\n"
        "}\n\n" + anchor,
    )
    overlay.literal(
        "src/server/video_qos.rs", "MyDesk live quality: fps cap applies at once",
        "        if let Some(user) = self.users.get_mut(&id) {\n"
        "            user.custom_fps = Some(fps);\n"
        "        }\n",
        "        if let Some(user) = self.users.get_mut(&id) {\n"
        "            // MyDesk: a new cap applies now, not over the next minute.\n"
        "            let old_cap = user.fps_cap();\n"
        "            user.custom_fps = Some(fps);\n"
        "            let cap = user.fps_cap();\n"
        "            if let Some(current) = user.delay.fps {\n"
        "                if current > cap {\n"
        "                    user.delay.fps = Some(cap);\n"
        "                } else if cap > old_cap && user.delay.consecutive_bad_samples == 0 {\n"
        "                    // Double on the next clean reply, as at startup.\n"
        "                    user.delay.startup_good_samples = 1;\n"
        "                }\n"
        "            }\n"
        "        }\n"
        "        self.adjust_fps();\n",
    )


def patch_uu_default_shortcuts(overlay):
    """UU Windows defaults: Ctrl+Alt+F toggles fullscreen and Ctrl+Alt+Right
    switches to the next display until the user saves shortcut settings."""
    rust = "src/keyboard/shortcuts.rs"
    overlay.literal(
        rust, "UU default shortcuts",
        'const LOCAL_CONFIG_KEY: &str = "keyboard-shortcuts";\n',
        'const LOCAL_CONFIG_KEY: &str = "keyboard-shortcuts";\n'
        '// MYDESK: same JSON as kMdDefaultShortcutsRaw (flutter/lib/mydesk/remote/uu_shortcuts.dart).\n'
        'const MYDESK_DEFAULT_SHORTCUTS: &str = r#"{"enabled":true,"pass_through":false,"bindings":['
        '{"action":"toggle_fullscreen","mods":["primary","alt"],"key":"f"},'
        '{"action":"switch_display_next","mods":["primary","alt"],"key":"arrow_right"}]}"#;\n')
    overlay.literal(
        rust, "UU default shortcuts",
        "    let raw = hbb_common::config::LocalConfig::get_option(LOCAL_CONFIG_KEY);\n",
        "    let mut raw = hbb_common::config::LocalConfig::get_option(LOCAL_CONFIG_KEY);\n"
        "    // MYDESK: UU Windows shortcuts apply until the user saves their own.\n"
        "    if raw.is_empty() && cfg!(windows) {\n"
        "        raw = MYDESK_DEFAULT_SHORTCUTS.to_owned();\n"
        "    }\n")
    read = "bind.mainGetLocalOption(key: kShortcutLocalConfigKey)"
    for path, imports, count in (
        ("flutter/lib/models/shortcut_model.dart",
         "import '../models/state_model.dart';\n", 3),
        ("flutter/lib/common/widgets/keyboard_shortcuts/display.dart",
         "import '../../../consts.dart';\nimport '../../../models/platform_model.dart';\n", 1),
    ):
        # display.dart used consts/platform_model only for the config read.
        overlay.literal(
            path, "UU default shortcuts", imports,
            ("" if "display.dart" in path else imports)
            + "import 'package:flutter_hbb/mydesk/remote/uu_shortcuts.dart';\n")
        overlay.literal(path, "UU default shortcuts", read, "mdShortcutConfigRaw()", count)


def patch_account_event_ab(overlay):
    """Address book writes report themselves to the account change feed so
    the account's other devices pull the book at once."""
    model = "flutter/lib/models/ab_model.dart"
    imp = "import '../utils/http_service.dart' as http;\n"
    overlay.literal(
        model, "MyDesk account events import", imp,
        imp + "import '../mydesk/sync/account_events.dart' show mdAccountEventsBump; // MYDESK_UI\n",
    )
    head = "  Future<void> pullNonLegacyAfterChange({String? name}) async {\n"
    legacy = head + "    mdAccountEventsBump('ab'); // MYDESK_UI\n"
    overlay.literal(
        model, "MyDesk report address book changes", head,
        head + "    if (MdNativeAccountData.enabled) return;\n"
        "    mdAccountEventsBump('ab'); // MYDESK_UI\n",
        previous=legacy,
    )
    toast = "    if (ret && toastIfSucc) {\n"
    overlay.literal(
        model, "MyDesk report legacy address book pushes", toast,
        "    if (ret) mdAccountEventsBump('ab'); // MYDESK_UI\n" + toast,
    )


def patch_automatic_transports(overlay):
    common = "src/common.rs"
    client = "src/client.rs"
    transport_getters = "".join(
        f"pub fn get_{transport}_enabled() -> bool {{\n"
        f"    config::option2bool(\n        keys::OPTION_ENABLE_{transport.upper()},\n"
        f"        &get_local_option(keys::OPTION_ENABLE_{transport.upper()}),\n    )\n}}\n\n"
        for transport in ("tcp_punch", "udp_punch", "ipv6_punch", "webrtc")
    )
    local_option = "pub fn get_local_option(key: &str) -> String {\n    let v = LocalConfig::get_option(key);\n"
    overlay.literal(
        common, "Retire user-selected transport defaults",
        transport_getters + local_option + '''    if key == keys::OPTION_ENABLE_UDP_PUNCH
        || key == keys::OPTION_ENABLE_IPV6_PUNCH
        || key == keys::OPTION_ENABLE_WEBRTC
    {
        if v.is_empty() {
            if !is_public(&Config::get_rendezvous_server()) {
                return "N".to_owned();
            }
        }
    }
''',
        local_option,
    )
    anchor = 'impl Client {\n    const CLIENT_CLIPBOARD_NAME'
    overlay.literal(
        client, "TCP hole punching is automatic",
        '''/// TCP punch is a user option like the other direct transports, but it is also the backstop:
/// with every direct transport switched off there would be nothing left to punch with, so it
/// runs regardless. Only the switches decide that — a transport that is enabled but fails to
/// materialize (no public v6 address, offerer setup error) leaves this alone, because the
/// relay fallback already covers a round that ends up with no usable direct transport.
fn tcp_punch_allowed() -> bool {
    crate::get_tcp_punch_enabled()
        || !(crate::get_udp_punch_enabled()
            || crate::get_ipv6_punch_enabled()
            || crate::get_webrtc_enabled())
}

''' + anchor, anchor,
    )
    for name, old, new in (
        ("IPv6 probe",
         "if crate::get_ipv6_punch_enabled() && !interface.is_force_relay() {\n            crate::test_ipv6()",
         "if !interface.is_force_relay() {\n            crate::test_ipv6()"),
        ("IPv6 socket",
         "let ipv6 = if crate::get_ipv6_punch_enabled() && !interface.is_force_relay() {",
         "let ipv6 = if !interface.is_force_relay() {"),
        ("UDP probe",
         "if crate::get_udp_punch_enabled() && !interface.is_force_relay() {\n            if let Ok((socket, addr))",
         "if !interface.is_force_relay() {\n            if let Ok((socket, addr))"),
        ("TCP eligibility",
         "let allow_tcp_punch = tcp_punch_allowed() && request_allows_tcp_punch(&webrtc_sdp_offer);",
         "let allow_tcp_punch = request_allows_tcp_punch(&webrtc_sdp_offer);"),
        ("WebRTC offer",
         """    fn should_create_webrtc_offerer(interface: &impl Interface) -> bool {
        if !crate::get_webrtc_enabled() {
            return false;
        }
        if Config::is_proxy() {""",
         """    fn should_create_webrtc_offerer(interface: &impl Interface) -> bool {
        if Config::is_proxy() {"""),
    ):
        overlay.literal(client, "Attempt " + name + " automatically", old, new)

    overlay.literal(
        client, "Fixed preference window for direct connections",
        '''    /// The delay as the user configured it, falling back to `RELAY_FALLBACK_DELAY_MS`. The
    /// settings field holds seconds, which is what a user reasons about; everything here is
    /// milliseconds. Unparseable, zero or negative all mean "unset", so clearing the field
    /// restores the default instead of collapsing the delay and handing every race to the
    /// relay.
    fn relay_fallback_delay_ms() -> u64 {
        match LocalConfig::get_option(keys::OPTION_RELAY_FALLBACK_DELAY)
            .trim()
            .parse::<f64>()
        {
            Ok(secs) if secs.is_finite() && secs > 0.0 => (secs * 1000.0).round() as u64,
            _ => Self::RELAY_FALLBACK_DELAY_MS,
        }
    }
''',
        '''    const fn relay_fallback_delay_ms() -> u64 {
        Self::RELAY_FALLBACK_DELAY_MS
    }
''',
    )
    overlay.literal(
        client, "Race WebRTC and relay alongside any other available direct path",
        "                        let race_result = if let Some(webrtc) = webrtc_for_connect {\n"
        "                            webrtc_guard = Some(OffererGuard::new(webrtc.clone()));",
        "                        let race_result = if let Some(webrtc) = webrtc_for_connect {\n"
        "                            connect_futures.push(relay_fut);\n"
        "                            webrtc_guard = Some(OffererGuard::new(webrtc.clone()));",
    )
    overlay.literal(
        client, "Give IPv6 direct a chance before using relay without WebRTC",
        '''                        } else {
                            // Run all connection attempts concurrently, take the first success.
                            select_ok(connect_futures).await.map(|r| r.0)
                        };''',
        '''                        } else if connect_futures.is_empty() {
                            relay_fut.await
                        } else {
                            race_transports_prefer_direct(
                                relay_fut,
                                connect_futures,
                                Self::relay_fallback_delay_ms(),
                                |result| result.3,
                            )
                            .await
                        };''',
    )
    overlay.literal(
        client, "Preserve connection errors for races without WebRTC",
        'None if others_fut.is_none() => bail!("WebRTC failed: {}", e),',
        'None if others_fut.is_none() => return Err(e),',
    )
    test_anchor = "    #[tokio::test]\n    async fn webrtc_preferred_over_faster_relay_within_window() {"
    overlay.literal(
        client, "Regression coverage for a direct path without WebRTC", test_anchor,
        '''    #[tokio::test]
    async fn udp_direct_wins_over_a_ready_relay_without_webrtc() {
        let relay = async { Ok(("relay", false)) }.boxed();
        let udp = async {
            tokio::task::yield_now().await;
            Ok(("udp", true))
        }
        .boxed();
        let winner = race_transports_prefer_direct(relay, vec![udp], 2500, |result| result.1)
            .await
            .unwrap();
        assert_eq!(winner, ("udp", true));
    }

''' + test_anchor,
    )
    # New calls and the regression test already use this name.
    source = overlay.read(client)
    old = b"race_transports_prefer_webrtc"
    new = b"race_transports_prefer_direct"
    if source.count(old) == 16 and source.count(new) == 3:
        overlay.outputs[client] = source.replace(old, new)
    elif source.count(old) != 0 or source.count(new) != 19:
        raise PatchError(f"{client}: unexpected set of direct transport race calls")

    # An SDP answer must return on authenticated TCP. The built-in server
    # observes UDP only on an independent, offer-less punch.
    anchor = "        let relay_attempt = AtomicBool::new(false);"
    overlay.literal(client, "Separate measured UDP from encrypted trickle signaling", anchor,
        anchor + """
        let split_udp = has_webrtc_offerer && udp.0.is_some()
            && crate::md_account_gate::configured(&rendezvous_server);
        let udp_rendezvous = split_udp.then(|| (rendezvous_server.clone(), servers.clone()));
        let mut stop_udp_tx = Some(stop_udp_tx);""")
    overlay.literal(client, "Keep the NAT test alive for its own request",
        """            udp.clone(),
            Some(stop_udp_tx),""",
        """            if split_udp { (None, None) } else { udp.clone() },
            if split_udp { None } else { stop_udp_tx.take() },""")
    overlay.literal(client, "Use only a matching NAT server response",
        "            res = udp_socket.recv(&mut buf[..]) => {\n                match res {\n                    Ok(n) => {",
        "            res = udp_socket.recv_from(&mut buf[..]) => {\n                match res {\n                    Ok((_, from)) if from != server_addr => continue,\n                    Ok((n, _)) => {")
    overlay.literal(client, "Validate measured UDP ports before narrowing",
        "                                    *udp_port.lock().unwrap() = response.port as u16;",
        """                                    if !(1..=65535).contains(&response.port) {
                                        continue;
                                    }
                                    *udp_port.lock().unwrap() = response.port as u16;""")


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
        if legacy := brand.get("legacy_app_name"):
            patch_legacy_config(overlay, brand, legacy)
            patch_legacy_uris(overlay, brand, legacy)
        patch_macos_build(overlay, brand)
        patch_macos_services(overlay, brand)
        patch_macos_service_recovery(overlay)
        patch_macos_sysinfo(overlay)
        patch_macos_quartz_capturer(overlay)
        patch_macos_clipboard(overlay)
        patch_shared_login_and_password_dialogs(overlay, brand)
        patch_native_bot_toasts(overlay)
        patch_overlay_dialog_tracking(overlay)
        patch_connecting_card(overlay, mac_waiting=brand.get("ui", "mydesk") == "mydesk")
        patch_servers(overlay, brand)
        patch_live_quality_switch(overlay)
        patch_mac_tray_icon(overlay)
        patch_fixed_session_shortcuts(overlay)
        patch_wallpaper_assets(overlay)
        patch_icons(overlay)
        patch_incoming_sessions(overlay)
        patch_audit_success(overlay)
        patch_ui(overlay, brand)
        patch_md_legacy_dialogs(overlay)
        patch_md_setup_page(overlay)
        patch_windows(overlay, brand)
        patch_windows_recovery(overlay)
        patch_windows_setup(overlay)
        patch_linux(overlay, brand)
        patch_updater(overlay)
        patch_microphone(overlay)
        patch_local_shortcuts(overlay)
        patch_file_offer(overlay)
        patch_idle_pause(overlay)
        patch_rendezvous_tcp_fallback(overlay)
        patch_rendezvous_boot_retry(overlay)
        patch_windows_tray_preload(overlay)
        patch_windows_autostart(overlay)
        patch_resume_service_on_launch(overlay)
        patch_webrtc_close_drain(overlay)
        patch_egress(overlay)
        patch_webrtc_srflx_hook(overlay)
        patch_vault(overlay)
        patch_tailnet_embedded(overlay)
        patch_windows_silent_update(overlay)
        patch_windows_tray(overlay, brand)
        patch_macos_quit_for_run(overlay)
        patch_macos_window_close(overlay)
        patch_macos_cm_click_through(overlay)
        patch_macos_silent_update(overlay, brand)
        patch_macos_virtual_display(overlay)
        patch_wake(overlay, brand)
        patch_wallpaper(overlay)
        patch_verification_method(overlay)
        if brand.get("ui", "mydesk") == "mydesk":
            patch_relay(overlay)
            patch_relay_sync(overlay)
            patch_account_gate(overlay)
            patch_graceful_presence(overlay)
            patch_relay_handoff(overlay)
            patch_lan(overlay)
            patch_rendezvous_lan(overlay)
            patch_same_account(overlay)
            patch_display_names(overlay)
            patch_same_account_cm(overlay)
            patch_auto_unlock(overlay)
            patch_ip_direct(overlay)
            patch_connection_stats(overlay)
            patch_video_recovery(overlay)
            patch_crash_restart(overlay)
            patch_fast_presence(overlay)
            patch_mydesk_themes(overlay)
            patch_macos_appearance(overlay)
            patch_native_display_defaults(overlay)
            patch_file_pane_uu(overlay)
            patch_even_leading(overlay)
            patch_file_path_bar_uu(overlay)
            patch_file_list_mac_uu(overlay)
            patch_macos_native(overlay)
            patch_windows_session_dialogs(overlay)
            patch_macos_swift_bridge(overlay)
            patch_native_core_general(overlay)
            patch_native_core_keyboard(overlay)
            patch_native_core_security(overlay)
            patch_native_core_network(overlay)
            patch_native_core_update(overlay)
            patch_native_core_main_effects(overlay)
            patch_live_native_profile(overlay)
            patch_native_core_sync_commands(overlay)
            patch_native_core_auth(overlay)
            patch_native_core_registration(overlay)
            patch_native_account_data(overlay)
            patch_native_ab_writes(overlay)
            patch_native_directory(overlay)
            patch_native_device_services(overlay)
            patch_native_device_metadata(overlay)
            patch_native_device_wallpaper(overlay)
            patch_native_remote_sessions(overlay)
            patch_native_power_wake(overlay)
            patch_native_device_commands(overlay)
            patch_windows_ui_font(overlay)
            patch_windows_native(overlay, brand)
            patch_fallback_settings(overlay)
            patch_macos_file_transfer_bridge(overlay)
            patch_macos_file_transfer_window(overlay)
            patch_macos_remote_chrome(overlay)
            patch_macos_remote_connecting(overlay)
            patch_winui_session_disconnect(overlay)
            patch_macos_remote_password(overlay)
            patch_automatic_transports(overlay)
            patch_account_event_ab(overlay)
            patch_upstream_flutter_ui(overlay)
            patch_uu_default_shortcuts(overlay)
            patch_tool_tab_labels(overlay)
            patch_cm_hide_peer_id(overlay)
            patch_native_core_bootstrap(overlay)
        overlay.finish(args.dry_run)
    except (PatchError, OSError, UnicodeError, tomllib.TOMLDecodeError) as error:
        print(f"apply.py: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
