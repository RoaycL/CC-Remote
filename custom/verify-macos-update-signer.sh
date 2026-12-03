#!/bin/sh
set -eu

installed=$1
candidate=$2
certificate_prefix="$3/update-signer-"

/usr/bin/codesign --verify --deep --strict "$candidate"
if [ ! -e "$installed" ]; then
    installed=${4:?Missing current app for signing certificate verification}
fi
installed_signature=$(/usr/bin/codesign --display --verbose=2 "$installed" 2>&1)
if printf '%s\n' "$installed_signature" | /usr/bin/grep -qx 'Signature=adhoc'; then
    exit 0
fi

/usr/bin/codesign --display --extract-certificates="$certificate_prefix" "$installed"
if [ ! -s "${certificate_prefix}0" ]; then
    echo 'Installed app is missing its signing certificate' >&2
    exit 1
fi

if ! /usr/bin/codesign --verify -R="certificate leaf = \"${certificate_prefix}0\"" "$candidate"; then
    echo 'Update app signing certificate differs from the installed app' >&2
    exit 1
fi
