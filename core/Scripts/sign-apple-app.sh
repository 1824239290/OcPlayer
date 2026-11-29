#!/usr/bin/env bash
set -euo pipefail

app="${1:?Usage: sign-apple-app.sh /path/OcPlayer.app [signing-identity]}"
identity="${2:--}"
[[ -d "$app" && "$app" == *.app ]] || { echo 'A built Apple application bundle is required' >&2; exit 2; }
app="$(cd "$app" && pwd -P)"
sign_args=(--force --sign "$identity" --preserve-metadata=identifier,entitlements,flags --generate-entitlement-der --verbose=4)
if [[ "$identity" == "-" ]]; then
  sign_args+=(--timestamp=none)
else
  sign_args+=(--options runtime --timestamp)
fi
find "$app" -depth \( \( -type d \( -name '*.framework' -o -name '*.xctest' \) \) \
  -o \( -type f -name '*.dylib' \) \) -print0 |
while IFS= read -r -d '' component; do
  codesign "${sign_args[@]}" "$component"
  codesign --verify --strict --verbose=4 "$component"
done
codesign "${sign_args[@]}" "$app"
codesign --verify --deep --strict --verbose=4 "$app"
