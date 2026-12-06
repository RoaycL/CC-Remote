#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../../.." && pwd)"

ENV_SH="/Volumes/ExternalSSD/Developer/MyDesk/docs/env.sh"
if [[ -f "$ENV_SH" ]]; then
    # shellcheck disable=SC1090
    source "$ENV_SH"
fi

TARGET_DIR="${MD_BRIDGE_TARGET_DIR:-/Volumes/ExternalSSD/Developer/MyDesk/wt/t123-target}"
export CARGO_TARGET_DIR="$TARGET_DIR"

cd "$REPO_ROOT"

echo "==> Building librustdesk (debug, --features flutter --lib)"
cargo build --features flutter --lib

LIB_DIR="$TARGET_DIR/debug"
DYLIB="$LIB_DIR/liblibrustdesk.dylib"
OUT_BIN="$TARGET_DIR/bridge_smoke"

if [[ ! -f "$DYLIB" ]]; then
    echo "error: expected dynamic library not found at $DYLIB" >&2
    exit 1
fi

echo "==> Compiling bridge_smoke with swiftc"
swiftc \
    -import-objc-header "$REPO_ROOT/custom/macos/md_swift_bridge.h" \
    "$REPO_ROOT/custom/macos/MdBridge.swift" \
    "$REPO_ROOT/custom/macos/bridge_smoke/main.swift" \
    -L "$LIB_DIR" \
    -llibrustdesk \
    -Xlinker -rpath -Xlinker "$LIB_DIR" \
    -o "$OUT_BIN"

echo "==> Running bridge_smoke"
"$OUT_BIN"
