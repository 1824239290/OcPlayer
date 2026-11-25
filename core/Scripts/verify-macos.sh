#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
apple_root="${1:?Usage: verify-macos.sh /path/to/OcPlayer [output-directory]}"
output_dir="${2:-$repo_root/artifacts/macos-verification}"
phase="${3:-all}"
case "$phase" in
  all|contracts|packages|app) ;;
  *) echo "Unknown verification phase: $phase (expected all, contracts, packages or app)" >&2; exit 2 ;;
esac
# CI may select a package shard; release verification keeps the complete default.
core_packages=(OcPlayerCore JellyfinKit MetadataKit MoviePilotKit BangumiKit PlaybackKit DanmakuKit DiagnosticsKit)
if [[ -n "${OCP_CORE_TEST_PACKAGES:-}" ]]; then
  [[ "$phase" == packages ]] || { echo 'Package selection requires the packages phase' >&2; exit 2; }
  read -r -a core_packages <<< "$OCP_CORE_TEST_PACKAGES"
  [[ ${#core_packages[@]} -gt 0 ]] || { echo 'Select at least one Core test package' >&2; exit 2; }
  for package in "${core_packages[@]}"; do
    case "$package" in
      OcPlayerCore|JellyfinKit|MetadataKit|MoviePilotKit|BangumiKit|PlaybackKit|DanmakuKit|DiagnosticsKit) ;;
      *) echo "Unknown Core test package: $package" >&2; exit 2 ;;
    esac
  done
fi
[[ -f "$apple_root/OcPlayer.xcodeproj/project.pbxproj" ]] || { echo 'OcPlayer Apple source checkout is required' >&2; exit 1; }
mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$repo_root/target}"
cd "$repo_root"
if [[ "$phase" == all || "$phase" == contracts ]]; then
  cargo fmt --all -- --check > "$output_dir/rust-format.log" 2>&1
  cargo test --workspace --locked > "$output_dir/rust-tests.log" 2>&1
fi
# CI can reuse the real library already built for the ordinary macOS AppTests.
if [[ -z "${OCP_CORE_LIBRARY_PATH:-}" ]]; then
  Scripts/build-apple-dylib.sh "$output_dir" > "$output_dir/rust-build.log" 2>&1
  export OCP_CORE_LIBRARY_PATH="$output_dir/libocp_ffi.dylib"
fi
[[ -f "$OCP_CORE_LIBRARY_PATH" ]] || { echo "Missing Core library: $OCP_CORE_LIBRARY_PATH" >&2; exit 1; }
export OCP_CORE_ENABLED=1
if [[ "$phase" == all || "$phase" == packages ]]; then
  cc -dynamiclib "$repo_root/tests/fixtures/apple_boundary_echo.c" -o "$output_dir/apple-boundary-echo.dylib" > "$output_dir/apple-boundary-fixture-build.log" 2>&1
  cc -dynamiclib -DFIXTURE_MISSING_EXPORT "$repo_root/tests/fixtures/apple_boundary_echo.c" -o "$output_dir/apple-boundary-echo.dylib.missing.dylib" >> "$output_dir/apple-boundary-fixture-build.log" 2>&1
  cc -dynamiclib -DFIXTURE_ABI_VERSION=2 "$repo_root/tests/fixtures/apple_boundary_echo.c" -o "$output_dir/apple-boundary-echo.dylib.version.dylib" >> "$output_dir/apple-boundary-fixture-build.log" 2>&1
  export OCP_CORE_ECHO_LIBRARY_PATH="$output_dir/apple-boundary-echo.dylib"
fi
if [[ "$phase" == all || "$phase" == contracts ]]; then
  cp "$repo_root/tests/fixtures/native_http_probe.swift" "$output_dir/native-http-probe.swift"
  swiftc "$output_dir/native-http-probe.swift" -o "$output_dir/native-http-probe" > "$output_dir/native-http-probe-build.log" 2>&1
  export OCP_NATIVE_HTTP_PROBE_PATH="$output_dir/native-http-probe"
  Scripts/check-apple-binding.sh "$apple_root" > "$output_dir/apple-binding-layout.log" 2>&1
  cmp tests/media_projection_server.py "$apple_root/Packages/JellyfinKit/Tests/JellyfinKitTests/Fixtures/media_projection_server.py" > "$output_dir/media-projection-fixture-equivalence.log" 2>&1
  cmp tests/media_nullable_server.py "$apple_root/Packages/JellyfinKit/Tests/JellyfinKitTests/Fixtures/media_nullable_server.py" > "$output_dir/media-nullable-fixture-equivalence.log" 2>&1
  cmp tests/playback_preparation_server.py "$apple_root/Packages/JellyfinKit/Tests/JellyfinKitTests/Fixtures/playback_preparation_server.py" > "$output_dir/playback-preparation-fixture-equivalence.log" 2>&1
  cmp tests/intro_provider_server.py "$apple_root/Packages/DanmakuKit/Tests/DanmakuKitTests/Fixtures/intro_provider_server.py" > "$output_dir/intro-provider-fixture-equivalence.log" 2>&1
  cmp tests/standalone_danmaku_server.py bindings/apple/OcPlayerCore/Tests/OcPlayerCoreTests/Fixtures/standalone_danmaku_server.py > "$output_dir/standalone-fixture-equivalence.log" 2>&1
  cmp tests/tmdb_wire_server.py bindings/apple/OcPlayerCore/Tests/OcPlayerCoreTests/Fixtures/tmdb_wire_server.py > "$output_dir/tmdb-wire-fixture-equivalence.log" 2>&1
  cmp tests/tmdb_wire_server.py "$apple_root/Packages/MetadataKit/Tests/MetadataKitTests/Fixtures/tmdb_wire_server.py" >> "$output_dir/tmdb-wire-fixture-equivalence.log" 2>&1
  cmp tests/tmdb_enrichment_server.py "$apple_root/Packages/MetadataKit/Tests/MetadataKitTests/Fixtures/tmdb_enrichment_server.py" > "$output_dir/tmdb-enrichment-fixture-equivalence.log" 2>&1
  python3 Scripts/run-contracts.py --output-directory "$output_dir" \
    tests/transport_fidelity_contract.py \
    tests/bangumi_progress_contract.py \
    tests/bangumi_auth_flow_contract.py \
    tests/playback_tracks_contract.py \
    tests/playback_preparation_contract.py \
    tests/bangumi_sync_contract.py \
    tests/bangumi_account_contract.py \
    tests/bangumi_contract.py \
    tests/network_contract.py \
    tests/moviepilot_contract.py \
    tests/moviepilot_account_contract.py \
    tests/moviepilot_flow_contract.py \
    tests/settings_backup_contract.py \
    tests/diagnostic_export_contract.py \
    tests/media_projection_contract.py \
    tests/media_nullable_contract.py \
    tests/media_login_contract.py \
    tests/danmaku_contract.py \
    tests/danmaku_policy_contract.py \
    tests/danmaku_cache_contract.py \
    tests/intro_contract.py \
    tests/intro_provider_contract.py \
    tests/intro_identity_contract.py \
    tests/danmaku_flow_contract.py \
    tests/standalone_danmaku_contract.py \
    tests/tmdb_matcher_contract.py \
    tests/tmdb_wire_contract.py \
    tests/tmdb_enrichment_contract.py \
    tests/media_repository_contract.py \
    tests/repository_progress_contract.py \
    tests/repository_composition_contract.py \
    tests/repository_flow_contract.py
fi
if [[ "$phase" == all || "$phase" == packages ]]; then
  for package in "${core_packages[@]}"; do
    echo "==> Core-enabled $package"
    if [[ "$package" == OcPlayerCore ]]; then
      swift test --package-path bindings/apple/OcPlayerCore > "$output_dir/apple-binding-tests.log" 2>&1
    else
      swift test --package-path "$apple_root/Packages/$package" --skip-update > "$output_dir/$package-tests.log" 2>&1
    fi
  done
fi
if [[ "$phase" == all || "$phase" == app ]]; then
  derived_data="${OCP_APP_DERIVED_DATA_PATH:-$output_dir/DerivedData}"
  xcodebuild -project "$apple_root/OcPlayer.xcodeproj" -scheme OcPlayer-macOS \
    -configuration Debug -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$derived_data" -disableAutomaticPackageResolution \
    CODE_SIGNING_ALLOWED=NO build > "$output_dir/macos-build.log" 2>&1
  TEST_RUNNER_OCP_CORE_ENABLED=1 TEST_RUNNER_OCP_CORE_LIBRARY_PATH="$OCP_CORE_LIBRARY_PATH" \
  xcodebuild -project "$apple_root/OcPlayer.xcodeproj" -scheme OcPlayer-macOS \
    -configuration Debug -destination 'platform=macOS,arch=arm64' \
    -derivedDataPath "$derived_data" -disableAutomaticPackageResolution \
    -parallel-testing-enabled NO CODE_SIGNING_ALLOWED=NO test > "$output_dir/macos-app-tests.log" 2>&1
  Scripts/embed-macos-core.sh "$derived_data/Build/Products/Debug/OcPlayer.app" \
    "$OCP_CORE_LIBRARY_PATH" > "$output_dir/macos-embed.log" 2>&1
  python3 tests/public_command_contract.py > "$output_dir/public-command-contract-tests.log" 2>&1
fi
if [[ "$phase" == all ]]; then
  echo "macOS build and package checks passed; complete raw logs: $output_dir"
else
  echo "macOS $phase checks passed; complete raw logs: $output_dir"
fi
