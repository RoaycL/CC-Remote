#!/usr/bin/env python3
"""Ensure a root-owned release bundle is usable by unprivileged LaunchAgents."""
import os
import stat
import sys
from pathlib import Path


def check(bundle):
    main = bundle / "Contents" / "MacOS"
    paths = [bundle, main / "CC-Remote", main / "service"]
    if not bundle.is_dir() or not all(path.is_file() for path in paths[1:]):
        raise SystemExit(f"macOS app or required executables missing: {bundle}")

    def fail(error):
        raise error

    for folder, _, files in os.walk(bundle, followlinks=False, onerror=fail):
        path = Path(folder)
        mode = stat.S_IMODE(path.stat().st_mode)
        if mode & 0o555 != 0o555 or mode & 0o022:
            raise SystemExit(f"Non-traversable or writable app directory: {path} ({mode:04o})")
        for name in files:
            path = Path(folder) / name
            entry = path.lstat()
            if not stat.S_ISREG(entry.st_mode):
                continue
            mode = stat.S_IMODE(entry.st_mode)
            required = 0o555 if path in paths[1:] or mode & 0o111 else 0o444
            if mode & required != required or mode & 0o022:
                raise SystemExit(f"Unreadable, non-executable, or writable app file: {path} ({mode:04o})")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        raise SystemExit("Usage: check-macos-bundle-modes.py path/to/CC-Remote.app")
    check(Path(sys.argv[1]))
    print("macOS application permissions verified")
