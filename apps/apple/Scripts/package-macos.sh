#!/usr/bin/env bash

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "$ROOT/../.." && pwd -P)"

# 内核版本唯一事实源：Config/Erika.version（见该文件注释）。
# 环境变量 ERIKA_VERSION 仍可覆盖，用于临时试版本。
erika_version_from_config() {
    local file="$ROOT/Config/Erika.version"
    [[ -f "$file" ]] || { echo "✗ 缺少 $file（内核版本唯一事实源）" >&2; exit 3; }
    local value
    value="$(awk -F= '/^[[:space:]]*ERIKA_VERSION[[:space:]]*=/ {sub(/^[^=]*=[[:space:]]*/, ""); print; exit}' "$file")"
    [[ -n "$value" ]] || { echo "✗ $file 里没有 ERIKA_VERSION=" >&2; exit 3; }
    printf '%s\n' "$value"
}
# 不带参数时从 App.xcconfig 读版本号（唯一事实源），避免脚本里再硬编码一份漂移。
XCCONFIG_VERSION="$(sed -n 's/^MARKETING_VERSION *= *//p' "$ROOT/Config/App.xcconfig" | head -1 | tr -d '[:space:]')"

# Git 信息与构建号推导：
# 1. 提交总数作为默认 Build 号（严格单调递增，符合 Apple CFBundleVersion 规范）
# 2. 短 commit hash 与 dirty 标记（方便测试追踪具体代码改动）
GIT_COUNT="$(git -C "$ROOT" rev-list --count HEAD 2>/dev/null || echo 1)"
GIT_COMMIT="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo "unknown")"
if [[ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]]; then
    GIT_DIRTY="-dirty"
else
    GIT_DIRTY=""
fi
GIT_INFO="${GIT_COMMIT}${GIT_DIRTY}"
BUILD_NUMBER="${BUILD_NUMBER:-${GITHUB_RUN_NUMBER:-$GIT_COUNT}}"

IS_LOCAL_BUILD=0
if [[ $# -eq 0 ]]; then
    IS_LOCAL_BUILD=1
    RELEASE_TAG="${XCCONFIG_VERSION:+v$XCCONFIG_VERSION}"
else
    RELEASE_TAG="$1"
fi

ERIKA_VERSION="${ERIKA_VERSION:-$(erika_version_from_config)}"
BUILD_ROOT="${BUILD_ROOT:-$ROOT/.local-build/release}"
DIST_DIR="${DIST_DIR:-$ROOT/dist}"
APP_NAME="OcPlayer"
SCHEME="OcPlayer-macOS"

SAFE_TAG="$(printf '%s' "$RELEASE_TAG" | tr -c 'A-Za-z0-9._-' '-')"
if [[ "$IS_LOCAL_BUILD" -eq 1 ]]; then
    SAFE_BUILD="$(printf '%s' "$GIT_INFO" | tr -c 'A-Za-z0-9._-' '-')"
    ARTIFACT_BASE="$APP_NAME-$SAFE_TAG-b$BUILD_NUMBER-$SAFE_BUILD-macOS-arm64"
else
    ARTIFACT_BASE="$APP_NAME-$SAFE_TAG-macOS-arm64"
fi
ZIP_PATH="$DIST_DIR/$ARTIFACT_BASE.zip"
DMG_PATH="$DIST_DIR/$ARTIFACT_BASE.dmg"
CHECKSUM_PATH="$DIST_DIR/SHA256SUMS.txt"
# 符号单独成一个资产，不塞进 app zip：普通用户下载体积不变，需要符号的人多下一个文件。
# 缺了 dSYM 的后果是「所有用户崩溃日志永远无法符号化」，所以下面既有硬断言、也进发布资产。
DSYM_PATH="$BUILD_ROOT/DerivedData/Build/Products/Release/$APP_NAME.app.dSYM"
DSYM_ZIP_PATH="$DIST_DIR/$ARTIFACT_BASE.dSYM.zip"

if [[ "$RELEASE_TAG" =~ ^v?([0-9]+\.[0-9]+\.[0-9]+)([-+][A-Za-z0-9.-]+)?$ ]]; then
    MARKETING_VERSION="${BASH_REMATCH[1]}"
else
    echo "Release tag must use semantic versioning, for example v0.1.0" >&2
    exit 2
fi

# SKIP_ERIKA_FETCH=1：使用 Vendor 里现成的内核（自编译/实验分支产物），
# 不跑 fetch-erika.sh —— 后者会从上游 Release 拉官方包**覆盖**本地产物。
if [[ "${SKIP_ERIKA_FETCH:-0}" != "1" ]]; then
    "$ROOT/Scripts/fetch-erika.sh" "$ERIKA_VERSION"
else
    # 自编译产物至少要带新 API 符号对应的头，防呆：头文件不对就尽早失败。
    grep -q "ErikaOpenOptions" "$ROOT/Packages/ErikaKit/Sources/CErika/include/erika.h" || {
        echo "SKIP_ERIKA_FETCH=1 但 CErika 头里没有 ErikaOpenOptions —— Vendor 不是自编译内核？" >&2
        exit 2
    }
    echo "· 跳过 fetch-erika（使用 Vendor 现有内核）"
fi

mkdir -p "$BUILD_ROOT" "$DIST_DIR"
rm -f "$ZIP_PATH" "$DMG_PATH" "$CHECKSUM_PATH" "$DSYM_ZIP_PATH"

CORE_DYLIB="${OCP_CORE_DYLIB_PATH:-}"
if [[ -z "$CORE_DYLIB" ]]; then
    CORE_DYLIB_DIR="$BUILD_ROOT/CoreLibrary"
    mkdir -p "$CORE_DYLIB_DIR"
    CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$REPO_ROOT/core/target}" \
    CARGO_BUILD_TARGET="aarch64-apple-darwin" \
        "$REPO_ROOT/core/Scripts/build-apple-dylib.sh" "$CORE_DYLIB_DIR"
    CORE_DYLIB="$CORE_DYLIB_DIR/libocp_ffi.dylib"
fi
if [[ ! -f "$CORE_DYLIB" ]]; then
    echo "Missing macOS Rust Core library: $CORE_DYLIB" >&2
    exit 1
fi

# ⚠️ 不要在这里传 `DEBUG_INFORMATION_FORMAT`：工程 Release 配置就是 `dwarf-with-dsym`，
# 历史上这里写过 `DEBUG_INFORMATION_FORMAT=dwarf`，把符号从发版产物里抹掉了 ——
# 结果所有用户的崩溃日志都无法符号化，而构建本身一切正常，没有任何报错。
xcodebuild \
    -project "$ROOT/OcPlayer.xcodeproj" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination "generic/platform=macOS" \
    -derivedDataPath "$BUILD_ROOT/DerivedData" \
    ARCHS=arm64 \
    ONLY_ACTIVE_ARCH=NO \
    CODE_SIGNING_ALLOWED=NO \
    MARKETING_VERSION="$MARKETING_VERSION" \
    CURRENT_PROJECT_VERSION="$BUILD_NUMBER" \
    RELEASE_TAG="$RELEASE_TAG" \
    GIT_COMMIT_HASH="$GIT_INFO" \
    build

APP_PATH="$BUILD_ROOT/DerivedData/Build/Products/Release/$APP_NAME.app"
if [[ ! -d "$APP_PATH" ]]; then
    echo "Build succeeded but $APP_PATH was not produced" >&2
    exit 1
fi
# 发版不带符号 = 用户崩溃日志永远查不了。构建能过、包也能发，所以必须在这里钉死。
if [[ ! -d "$DSYM_PATH" ]]; then
    echo "Build succeeded but no dSYM at $DSYM_PATH (release symbols would be lost)" >&2
    exit 1
fi

# Third-party license compliance: ship Erika's bundled notices and every
# resolved SwiftPM dependency license with the app.
# 签名放在许可证拷贝之后只做一次：先签再改 bundle 会作废签名，前一次纯浪费。
NOTICES_DIR="$APP_PATH/Contents/Resources/THIRD_PARTY_LICENSES"
ERIKA_MAC_EXTRACTED="$ROOT/Vendor/extracted/erika-capi-macos-arm64"
SWIFTPM_CHECKOUTS="$BUILD_ROOT/DerivedData/SourcePackages/checkouts"
if [[ ! -d "$ERIKA_MAC_EXTRACTED/licenses" ]]; then
    echo "Missing Erika license texts under $ERIKA_MAC_EXTRACTED/licenses" >&2
    exit 1
fi
if [[ ! -d "$SWIFTPM_CHECKOUTS" ]]; then
    echo "Missing SwiftPM checkouts under $SWIFTPM_CHECKOUTS" >&2
    exit 1
fi

copy_license() {
    local source_path="$1"
    local destination_path="$2"
    if [[ ! -f "$source_path" ]]; then
        echo "Missing third-party license: $source_path" >&2
        exit 1
    fi
    mkdir -p "$(dirname "$destination_path")"
    cp "$source_path" "$destination_path"
}

verify_sha256() {
    local file_path="$1"
    local expected="$2"
    local actual
    actual="$(shasum -a 256 "$file_path" | awk '{print $1}')"
    if [[ "$actual" != "$expected" ]]; then
        echo "SHA-256 mismatch for $file_path" >&2
        echo "Expected: $expected" >&2
        echo "Actual:   $actual" >&2
        exit 1
    fi
}

rm -rf "$NOTICES_DIR"
mkdir -p "$NOTICES_DIR/erika"
copy_license "$ERIKA_MAC_EXTRACTED/LICENSE" "$NOTICES_DIR/erika/LICENSE"
copy_license "$ERIKA_MAC_EXTRACTED/MANIFEST.txt" "$NOTICES_DIR/erika/MANIFEST.txt"
copy_license "$ERIKA_MAC_EXTRACTED/THIRD_PARTY_NOTICES.md" "$NOTICES_DIR/erika/THIRD_PARTY_NOTICES.md"
cp -R "$ERIKA_MAC_EXTRACTED/licenses/." "$NOTICES_DIR/erika/licenses/"

# jellyfin-sdk-swift identifies its sources as MPL-2.0 but does not ship a
# top-level LICENSE file. Erika's LICENSE is the canonical, unmodified MPL-2.0
# text. Verify that exact standard text before reusing it; no network fetch is
# needed during packaging.
verify_sha256 \
    "$ERIKA_MAC_EXTRACTED/LICENSE" \
    "3f3d9e0024b1921b067d6f7f88deb4a60cbe7a78e76c64e3f1d7fc3b779b9d04"
copy_license \
    "$ERIKA_MAC_EXTRACTED/LICENSE" \
    "$NOTICES_DIR/swiftpm/jellyfin-sdk-swift/LICENSE-MPL-2.0"
copy_license \
    "$SWIFTPM_CHECKOUTS/Get/LICENSE" \
    "$NOTICES_DIR/swiftpm/Get/LICENSE"
copy_license \
    "$SWIFTPM_CHECKOUTS/swift-nio-transport-services/LICENSE.txt" \
    "$NOTICES_DIR/swiftpm/swift-nio-transport-services/LICENSE.txt"
copy_license \
    "$SWIFTPM_CHECKOUTS/swift-nio/LICENSE.txt" \
    "$NOTICES_DIR/swiftpm/swift-nio/LICENSE.txt"
copy_license \
    "$SWIFTPM_CHECKOUTS/swift-nio/NOTICE.txt" \
    "$NOTICES_DIR/swiftpm/swift-nio/NOTICE.txt"
copy_license \
    "$SWIFTPM_CHECKOUTS/swift-atomics/LICENSE.txt" \
    "$NOTICES_DIR/swiftpm/swift-atomics/LICENSE.txt"
copy_license \
    "$SWIFTPM_CHECKOUTS/swift-collections/LICENSE.txt" \
    "$NOTICES_DIR/swiftpm/swift-collections/LICENSE.txt"
copy_license \
    "$SWIFTPM_CHECKOUTS/swift-system/LICENSE.txt" \
    "$NOTICES_DIR/swiftpm/swift-system/LICENSE.txt"
copy_license \
    "$SWIFTPM_CHECKOUTS/GRDB.swift/LICENSE" \
    "$NOTICES_DIR/swiftpm/GRDB.swift/LICENSE"
copy_license \
    "$ROOT/OcPlayer.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved" \
    "$NOTICES_DIR/swiftpm/Package.resolved"

# Vendored 本地包（Packages/ 下带 PROVENANCE.md 的第三方代码）也在随包分发之列。
copy_license \
    "$ROOT/Packages/DanmakuRenderKit/LICENSE" \
    "$NOTICES_DIR/DanmakuRenderKit/LICENSE"
copy_license \
    "$ROOT/Packages/DanmakuRenderKit/PROVENANCE.md" \
    "$NOTICES_DIR/DanmakuRenderKit/PROVENANCE.md"

# File-library Core is embedded as libocp_ffi.dylib and statically links pinned libsmb2 (LGPL-2.1).
CORE_ROOT="$ROOT/../../core"
copy_license "$CORE_ROOT/LICENSE" "$NOTICES_DIR/OcPlayerCore/LICENSE"
copy_license "$CORE_ROOT/crates/ocp-smb/vendor/README.md" "$NOTICES_DIR/OcPlayerCore/libsmb2/PROVENANCE.md"
copy_license "$CORE_ROOT/crates/ocp-smb/vendor/libsmb2/COPYING" "$NOTICES_DIR/OcPlayerCore/libsmb2/COPYING"
copy_license "$CORE_ROOT/crates/ocp-smb/vendor/libsmb2/LICENCE-LGPL-2.1.txt" "$NOTICES_DIR/OcPlayerCore/libsmb2/LICENCE-LGPL-2.1.txt"

# The license list above is hand-written, so a new SwiftPM dependency would
# otherwise ship without its notice. Fail the build when a resolved checkout has
# no corresponding entry under THIRD_PARTY_LICENSES.
for checkout in "$SWIFTPM_CHECKOUTS"/*; do
    [[ -d "$checkout" ]] || continue
    name="$(basename "$checkout")"
    if [[ ! -d "$NOTICES_DIR/swiftpm/$name" ]]; then
        echo "SwiftPM dependency '$name' has no license bundled under $NOTICES_DIR/swiftpm" >&2
        echo "Add a copy_license entry for it in Scripts/package-macos.sh" >&2
        exit 1
    fi
done

# 本地 vendored 包（有 PROVENANCE.md）不在 SWIFTPM_CHECKOUTS 里，上面那个循环
# 看不到它们——单独校验：漏登记 / 漏拷贝直接让打包失败。
for pkg in "$ROOT"/Packages/*; do
    [[ -d "$pkg" ]] || continue
    name="$(basename "$pkg")"
    [[ -f "$pkg/PROVENANCE.md" ]] || continue
    if [[ ! -d "$NOTICES_DIR/$name" ]]; then
        echo "Vendored package '$name' has no license bundled under $NOTICES_DIR/$name" >&2
        echo "Add a copy_license entry for it in Scripts/package-macos.sh" >&2
        exit 1
    fi
done
# Embed Rust Core (libocp_ffi.dylib + OcpCoreEnabled=true) and sign bottom-up.
"$REPO_ROOT/core/Scripts/embed-macos-core.sh" "$APP_PATH" "$CORE_DYLIB"
if [[ ! -f "$APP_PATH/Contents/Frameworks/libocp_ffi.dylib" ]]; then
    echo "Bundled Rust Core library missing under $APP_PATH/Contents/Frameworks" >&2
    exit 1
fi
if [[ "$(/usr/libexec/PlistBuddy -c 'Print :OcpCoreEnabled' "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)" != "true" ]]; then
    echo "OcpCoreEnabled is not enabled in $APP_PATH/Contents/Info.plist" >&2
    exit 1
fi

ditto -c -k --sequesterRsrc --keepParent "$APP_PATH" "$ZIP_PATH"
ditto -c -k --sequesterRsrc --keepParent "$DSYM_PATH" "$DSYM_ZIP_PATH"

DMG_STAGE="$(mktemp -d "${TMPDIR:-/tmp}/ocplayer-dmg.XXXXXX")"
trap 'rm -rf "$DMG_STAGE"' EXIT
ditto "$APP_PATH" "$DMG_STAGE/$APP_NAME.app"
ln -s /Applications "$DMG_STAGE/Applications"
hdiutil create \
    -volname "$APP_NAME" \
    -srcfolder "$DMG_STAGE" \
    -format UDZO \
    -ov \
    "$DMG_PATH" >/dev/null

(
    cd "$DIST_DIR"
    shasum -a 256 "$(basename "$ZIP_PATH")" "$(basename "$DMG_PATH")" "$(basename "$DSYM_ZIP_PATH")" > "$(basename "$CHECKSUM_PATH")"
)

echo "Release artifacts (v$MARKETING_VERSION Build $BUILD_NUMBER · $GIT_INFO):"
printf '  %s\n' "$ZIP_PATH" "$DMG_PATH" "$DSYM_ZIP_PATH" "$CHECKSUM_PATH"
