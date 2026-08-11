#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
IOS_DIR="$PROJECT_ROOT/ios"
DIST_DIR="$PROJECT_ROOT/dist"
BUILD_DIR="$IOS_DIR/build/ipa"
OBJ_DIR="$IOS_DIR/build/ipa-obj"
DIST_APP="$DIST_DIR/CCSwitchRemote.app"
DIST_IPA="$DIST_DIR/CCSwitchRemote.ipa"
DIST_ARCHIVE="$DIST_DIR/CCSwitchRemote.xcarchive"
DIST_CHECKSUMS="$DIST_DIR/SHA256SUMS.txt"
PACKAGE_DIR=""

cleanup() {
  if [[ -n "$PACKAGE_DIR" && -d "$PACKAGE_DIR" ]]; then
    rm -rf "$PACKAGE_DIR"
  fi
}
trap cleanup EXIT

for required_command in cargo xcodegen xcodebuild; do
  if ! command -v "$required_command" >/dev/null; then
    echo "缺少构建命令：$required_command" >&2
    exit 1
  fi
done

mkdir -p "$DIST_DIR" "$IOS_DIR/build"
rm -rf "$BUILD_DIR" "$OBJ_DIR"
PACKAGE_DIR="$(mktemp -d "$IOS_DIR/build/ipa-package.XXXXXX")"
PACKAGE_APP="$PACKAGE_DIR/CCSwitchRemote.app"
PACKAGE_IPA="$PACKAGE_DIR/CCSwitchRemote.ipa"
PACKAGE_ARCHIVE="$PACKAGE_DIR/CCSwitchRemote.xcarchive"
PACKAGE_CHECKSUMS="$PACKAGE_DIR/SHA256SUMS.txt"
IPA_STAGE="$PACKAGE_DIR/ipa-stage"
SOURCE_APP="$BUILD_DIR/Release-iphoneos/CCSwitchRemote.app"
SOURCE_DSYM="$BUILD_DIR/Release-iphoneos/CCSwitchRemote.app.dSYM"
APP_ICON_SOURCE="$IOS_DIR/CCSwitchRemote/Assets.xcassets/AppIcon.appiconset/AppIcon.png"

cd "$IOS_DIR"
xcodegen generate

test -f "$APP_ICON_SOURCE"
APP_ICON_ALPHA="$(/usr/bin/sips -g hasAlpha "$APP_ICON_SOURCE" | awk '/hasAlpha:/ { print $2 }')"
APP_ICON_WIDTH="$(/usr/bin/sips -g pixelWidth "$APP_ICON_SOURCE" | awk '/pixelWidth:/ { print $2 }')"
APP_ICON_HEIGHT="$(/usr/bin/sips -g pixelHeight "$APP_ICON_SOURCE" | awk '/pixelHeight:/ { print $2 }')"
if [[ "$APP_ICON_ALPHA" != "no" || "$APP_ICON_WIDTH" != "1024" || "$APP_ICON_HEIGHT" != "1024" ]]; then
  echo "AppIcon.png 必须是不含 Alpha 通道的 1024x1024 RGB PNG。" >&2
  exit 1
fi

BUILD_SETTINGS="$(xcodebuild \
  -project CCSwitchRemote.xcodeproj \
  -target CCSwitchRemote \
  -sdk iphoneos \
  -configuration Release \
  -showBuildSettings)"

EXPECTED_VERSION="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '$1 ~ /^[[:space:]]*MARKETING_VERSION$/ { print $2; exit }')"
EXPECTED_BUILD="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '$1 ~ /^[[:space:]]*CURRENT_PROJECT_VERSION$/ { print $2; exit }')"
EXPECTED_BUNDLE_ID="$(printf '%s\n' "$BUILD_SETTINGS" | awk -F ' = ' '$1 ~ /^[[:space:]]*PRODUCT_BUNDLE_IDENTIFIER$/ { print $2; exit }')"
AGENT_VERSION="$(cargo metadata \
  --manifest-path "$PROJECT_ROOT/mac-agent/Cargo.toml" \
  --no-deps \
  --format-version 1 | /usr/bin/plutil -extract packages.0.version raw -o - -- -)"

if [[ -z "$EXPECTED_VERSION" || -z "$EXPECTED_BUILD" || -z "$EXPECTED_BUNDLE_ID" ]]; then
  echo "无法从 Xcode Release 配置读取版本或 Bundle ID。" >&2
  exit 1
fi
if [[ "$AGENT_VERSION" != "$EXPECTED_VERSION" ]]; then
  echo "版本不一致：iOS App 为 $EXPECTED_VERSION，Mac Agent 为 $AGENT_VERSION。" >&2
  exit 1
fi

xcodebuild \
  -project CCSwitchRemote.xcodeproj \
  -target CCSwitchRemote \
  -sdk iphoneos \
  -configuration Release \
  SYMROOT="$BUILD_DIR" \
  OBJROOT="$OBJ_DIR" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  'EXCLUDED_SOURCE_FILE_NAMES=Assets.xcassets' \
  ASSETCATALOG_COMPILER_APPICON_NAME= \
  build

SOURCE_PLIST="$SOURCE_APP/Info.plist"

test -x "$SOURCE_APP/CCSwitchRemote"
test -f "$SOURCE_PLIST"
test -d "$SOURCE_DSYM"

# 本机 Xcode 26.5 SDK 与 26.4 Simulator Runtime 不匹配，actool 会拒绝资源目录。
# App 目前只有图标资源，因此构建时跳过目录，再写入标准 iPhone 2x/3x 图标和 plist 映射。
/usr/bin/sips -z 120 120 "$APP_ICON_SOURCE" --out "$SOURCE_APP/AppIcon60x60@2x.png" >/dev/null
/usr/bin/sips -z 180 180 "$APP_ICON_SOURCE" --out "$SOURCE_APP/AppIcon60x60@3x.png" >/dev/null
/usr/bin/plutil -replace CFBundleIconFiles -json '["AppIcon60x60"]' "$SOURCE_PLIST" 2>/dev/null || \
  /usr/bin/plutil -insert CFBundleIconFiles -json '["AppIcon60x60"]' "$SOURCE_PLIST"
/usr/bin/plutil -replace CFBundleIcons -json '{"CFBundlePrimaryIcon":{"CFBundleIconFiles":["AppIcon60x60"]}}' "$SOURCE_PLIST" 2>/dev/null || \
  /usr/bin/plutil -insert CFBundleIcons -json '{"CFBundlePrimaryIcon":{"CFBundleIconFiles":["AppIcon60x60"]}}' "$SOURCE_PLIST"

for packaged_icon in "$SOURCE_APP/AppIcon60x60@2x.png" "$SOURCE_APP/AppIcon60x60@3x.png"; do
  if [[ "$(/usr/bin/sips -g hasAlpha "$packaged_icon" | awk '/hasAlpha:/ { print $2 }')" != "no" ]]; then
    echo "打包图标仍含 Alpha 通道：$packaged_icon" >&2
    exit 1
  fi
done

APP_VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$SOURCE_PLIST")"
APP_BUILD="$(/usr/bin/plutil -extract CFBundleVersion raw -o - "$SOURCE_PLIST")"
APP_BUNDLE_ID="$(/usr/bin/plutil -extract CFBundleIdentifier raw -o - "$SOURCE_PLIST")"
APP_PLATFORM="$(/usr/bin/plutil -extract CFBundleSupportedPlatforms.0 raw -o - "$SOURCE_PLIST")"
APP_ARCHS="$(/usr/bin/lipo -archs "$SOURCE_APP/CCSwitchRemote")"

if [[ "$APP_VERSION" != "$EXPECTED_VERSION" || "$APP_BUILD" != "$EXPECTED_BUILD" ]]; then
  echo "归档版本不一致：期望 $EXPECTED_VERSION ($EXPECTED_BUILD)，实际 $APP_VERSION ($APP_BUILD)。" >&2
  exit 1
fi
if [[ "$APP_BUNDLE_ID" != "$EXPECTED_BUNDLE_ID" ]]; then
  echo "归档 Bundle ID 不一致：期望 $EXPECTED_BUNDLE_ID，实际 $APP_BUNDLE_ID。" >&2
  exit 1
fi
if [[ "$APP_PLATFORM" != "iPhoneOS" || "$APP_ARCHS" != "arm64" ]]; then
  echo "归档不是 arm64 iPhoneOS App：platform=$APP_PLATFORM, archs=$APP_ARCHS。" >&2
  exit 1
fi
if ! /usr/bin/plutil -extract CFBundleIcons xml1 -o /dev/null "$SOURCE_PLIST" 2>/dev/null; then
  echo "归档缺少 CFBundleIcons，不能交付无图标 App。" >&2
  exit 1
fi
if /usr/bin/codesign -dv "$SOURCE_APP" >/dev/null 2>&1; then
  echo "归档 App 已被签名；本脚本只交付 unsigned/re-signable 产物。" >&2
  exit 1
fi

/usr/bin/ditto "$SOURCE_APP" "$PACKAGE_APP"
mkdir -p "$IPA_STAGE/Payload"
/usr/bin/ditto "$SOURCE_APP" "$IPA_STAGE/Payload/CCSwitchRemote.app"
cd "$IPA_STAGE"
COPYFILE_DISABLE=1 /usr/bin/zip -qry "$PACKAGE_IPA" Payload

mkdir -p "$PACKAGE_ARCHIVE/Products/Applications" "$PACKAGE_ARCHIVE/dSYMs"
/usr/bin/ditto "$SOURCE_APP" "$PACKAGE_ARCHIVE/Products/Applications/CCSwitchRemote.app"
/usr/bin/ditto "$SOURCE_DSYM" "$PACKAGE_ARCHIVE/dSYMs/CCSwitchRemote.app.dSYM"

ARCHIVE_PLIST="$PACKAGE_ARCHIVE/Info.plist"
/usr/bin/plutil -create xml1 "$ARCHIVE_PLIST"
/usr/bin/plutil -insert ArchiveVersion -integer 2 "$ARCHIVE_PLIST"
/usr/bin/plutil -insert CreationDate -date "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$ARCHIVE_PLIST"
/usr/bin/plutil -insert Name -string CCSwitchRemote "$ARCHIVE_PLIST"
/usr/bin/plutil -insert SchemeName -string CCSwitchRemote "$ARCHIVE_PLIST"
/usr/bin/plutil -insert ApplicationProperties -dictionary "$ARCHIVE_PLIST"
/usr/bin/plutil -insert ApplicationProperties.ApplicationPath -string "Applications/CCSwitchRemote.app" "$ARCHIVE_PLIST"
/usr/bin/plutil -insert ApplicationProperties.Architectures -json '["arm64"]' "$ARCHIVE_PLIST"
/usr/bin/plutil -insert ApplicationProperties.CFBundleIdentifier -string "$APP_BUNDLE_ID" "$ARCHIVE_PLIST"
/usr/bin/plutil -insert ApplicationProperties.CFBundleShortVersionString -string "$APP_VERSION" "$ARCHIVE_PLIST"
/usr/bin/plutil -insert ApplicationProperties.CFBundleVersion -string "$APP_BUILD" "$ARCHIVE_PLIST"

/usr/bin/unzip -tq "$PACKAGE_IPA"
IPA_ROOTS="$(/usr/bin/unzip -Z1 "$PACKAGE_IPA" | awk -F / 'NF { print $1 }' | sort -u)"
IPA_APP_PLISTS="$(/usr/bin/unzip -Z1 "$PACKAGE_IPA" | awk -F / 'NF == 3 && $1 == "Payload" && $2 ~ /[.]app$/ && $3 == "Info.plist" { print }')"
if [[ "$IPA_ROOTS" != "Payload" || "$IPA_APP_PLISTS" != "Payload/CCSwitchRemote.app/Info.plist" ]]; then
  echo "IPA 目录结构无效；必须且只能包含 Payload/CCSwitchRemote.app。" >&2
  exit 1
fi

cd "$PACKAGE_DIR"
/usr/bin/shasum -a 256 CCSwitchRemote.ipa > "$PACKAGE_CHECKSUMS"

# 只有新产物全部通过验证后，才替换上一版 dist，避免失败构建破坏可用交付物。
rm -rf "$DIST_APP" "$DIST_ARCHIVE"
rm -f "$DIST_IPA" "$DIST_CHECKSUMS" "$DIST_DIR/.DS_Store"
mv "$PACKAGE_APP" "$DIST_APP"
mv "$PACKAGE_IPA" "$DIST_IPA"
mv "$PACKAGE_ARCHIVE" "$DIST_ARCHIVE"
mv "$PACKAGE_CHECKSUMS" "$DIST_CHECKSUMS"

echo "已生成 unsigned/re-signable 产物："
echo "  版本：$APP_VERSION ($APP_BUILD)"
echo "  Bundle ID：$APP_BUNDLE_ID"
echo "  $DIST_APP"
echo "  $DIST_IPA"
echo "  $DIST_ARCHIVE"
echo "  $DIST_CHECKSUMS"
