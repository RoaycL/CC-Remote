#!/usr/bin/env bash
set -euo pipefail

APP_PATH=$1
entitlements=$2
identity=-
identity_args=(find-identity -p codesigning)
app_sign_args=(--entitlements "$entitlements")
if [[ -n "${MYDESK_SIGN_KEYCHAIN:-}" ]]; then
  identity_args+=("$MYDESK_SIGN_KEYCHAIN")
fi

if [[ -n "${MYDESK_SIGN_IDENTITY:-}" ]]; then
  # Include the matching identities even when the codesigning policy marks them invalid.
  identities=$(security "${identity_args[@]}")
  matches=$(awk -F '"' -v name="$MYDESK_SIGN_IDENTITY" '
    $1 ~ /^[[:space:]]*[0-9]+\)/ && length($2) {
      split($1, fields, " ")
      fingerprint = toupper(fields[2])
      if ($2 == name || (length(name) == 40 && toupper(name) == fingerprint)) {
        print fingerprint
      }
    }
  ' <<< "$identities" | sort -u)
  if [[ -z "$matches" ]]; then
    if [[ -n "${MYDESK_SIGN_KEYCHAIN:-}" ]]; then
      echo "::error::The imported MyDesk signing identity was not found." >&2
      exit 1
    fi
    echo "MyDesk signing identity was not found. Using ad-hoc signing." >&2
  elif [[ "$matches" =~ ^[[:xdigit:]]{40}$ ]]; then
    identity=$matches
  else
    echo "Multiple MyDesk signing identities match. Use the certificate fingerprint." >&2
    exit 1
  fi
fi

sign_args=(--force --sign "$identity")
if [[ "$identity" != - ]]; then
  # Keep the same runtime settings as the ad-hoc build.
  sign_args+=(--timestamp=none)
  if [[ -n "${MYDESK_SIGN_KEYCHAIN:-}" ]]; then
    sign_args+=(--keychain "$MYDESK_SIGN_KEYCHAIN")
  fi
  bundle_id=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP_PATH/Contents/Info.plist")
  if [[ ! "$bundle_id" =~ ^[A-Za-z0-9.-]+$ ]]; then
    echo "Invalid app bundle identifier." >&2
    exit 1
  fi
  app_sign_args+=(-r "=designated => identifier \"$bundle_id\" and certificate leaf = H\"$identity\"")
fi

main_executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP_PATH/Contents/Info.plist")
main_binary="$APP_PATH/Contents/MacOS/$main_executable"
test -f "$main_binary"
test -f "$APP_PATH/Contents/MacOS/service"

find "$APP_PATH/Contents/Frameworks" "$APP_PATH/Contents/MacOS" -depth -print0 |
  while IFS= read -r -d '' code; do
    if [[ "$code" == "$main_binary" || -L "$code" ]]; then
      continue
    fi
    if [[ -d "$code" && "$code" == *.framework ]]; then
      if [[ -d "$code/Versions" ]]; then
        for version_dir in "$code"/Versions/*; do
          if [[ -d "$version_dir" && ! -L "$version_dir" ]]; then
            codesign "${sign_args[@]}" --bundle-version "${version_dir##*/}" "$code"
          fi
        done
      else
        codesign "${sign_args[@]}" "$code"
      fi
    elif [[ -f "$code" ]]; then
      file_type=$(file -b "$code")
      if [[ "$file_type" == Mach-O* ]]; then
        codesign "${sign_args[@]}" "$code"
      fi
    fi
  done

codesign "${sign_args[@]}" "${app_sign_args[@]}" "$APP_PATH"
codesign --verify --deep --strict "$APP_PATH"
codesign -d --entitlements - --xml "$APP_PATH" | python3 -c '
import plistlib
import sys

signed = sys.stdin.buffer.read()
with open(sys.argv[1], "rb") as expected:
    if not signed or plistlib.loads(signed) != plistlib.load(expected):
        sys.exit("Signed app entitlements differ from Release.entitlements")
' "$entitlements"

if [[ "$identity" != - ]]; then
  requirement=$(codesign -dr - "$APP_PATH" 2>&1)
  printf '%s\n' "$requirement"
  if ! awk -v leaf="$identity" '
    /^designated => / && index(toupper($0), "CERTIFICATE LEAF = H\"" leaf "\"") { found = 1 }
    END { exit !found }
  ' <<< "$requirement"; then
    echo "The signed app is missing the expected leaf certificate requirement." >&2
    exit 1
  fi
fi
