#!/usr/bin/env bash
set -euo pipefail

# Build a static iOS device XCFramework (aarch64-apple-ios) for OcPlayerCoreFFI.
repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
output_xcframework="${1:-$repo_root/bindings/apple/OcPlayerCore/Vendor/OcPlayerCore.xcframework}"
stage_dir="$(mktemp -d "${TMPDIR:-/tmp}/ocplayer-ios-xcframework.XXXXXX")"
trap 'rm -rf "$stage_dir"' EXIT

if ! command -v xcodebuild >/dev/null 2>&1; then
  echo "xcodebuild is required to create the iOS XCFramework" >&2
  exit 1
fi

target="aarch64-apple-ios"
target_installed() {
  if command -v rustup >/dev/null 2>&1; then
    rustup target list --installed | grep -qx "$1"
  else
    test -d "$(rustc --print sysroot)/lib/rustlib/$1"
  fi
}

if ! target_installed "$target"; then
  echo "Missing Rust target $target (install with: rustup target add $target)" >&2
  exit 1
fi

cd "$repo_root"
export CARGO_INCREMENTAL=0
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$repo_root/target}"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-16.0}"
export CARGO_ENCODED_RUSTFLAGS="$(python3 - "$repo_root" <<'PY'
import os, sys
flags = os.environ.get('CARGO_ENCODED_RUSTFLAGS')
items = flags.split('\x1f') if flags is not None else os.environ.get('RUSTFLAGS', '').split()
items = [item for item in items if item]
items.append('--remap-path-prefix=' + sys.argv[1] + '=ocplayer-core')
print('\x1f'.join(items), end='')
PY
)"

mkdir -p "$CARGO_TARGET_DIR"
CARGO_TARGET_DIR="$(cd "$CARGO_TARGET_DIR" && pwd)"

mkdir -p "$stage_dir/headers"
if command -v cbindgen >/dev/null 2>&1; then
  cbindgen --config cbindgen.toml --crate ocp-ffi --output "$stage_dir/headers/ocplayer_core.h"
else
  cp "$repo_root/include/ocplayer_core.h" "$stage_dir/headers/ocplayer_core.h"
fi
cat > "$stage_dir/headers/module.modulemap" <<'MODULE'
module OcPlayerCoreFFI {
  header "ocplayer_core.h"
  export *
}
MODULE

cargo build --locked --release -p ocp-ffi --target "$target"
library="$CARGO_TARGET_DIR/$target/release/libocp_ffi.a"
if [[ ! -f "$library" ]]; then
  echo "Expected static library was not produced: $library" >&2
  exit 1
fi

xcodebuild -create-xcframework \
  -library "$library" -headers "$stage_dir/headers" \
  -output "$stage_dir/OcPlayerCore.xcframework" >/dev/null

mkdir -p "$(dirname "$output_xcframework")"
rm -rf "$output_xcframework"
mv "$stage_dir/OcPlayerCore.xcframework" "$output_xcframework"
echo "$output_xcframework"
