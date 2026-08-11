#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
IOS_DIR="$PROJECT_ROOT/ios"
BUILD_DIR="$IOS_DIR/build/simulator-signed"
OBJ_DIR="$IOS_DIR/build/simulator-signed-obj"
APP_PATH="$BUILD_DIR/Debug-iphonesimulator/CCSwitchRemote.app"
APP_BINARY="$APP_PATH/CCSwitchRemote"
APP_PLIST="$APP_PATH/Info.plist"
APP_ICON_SOURCE="$IOS_DIR/CCSwitchRemote/Assets.xcassets/AppIcon.appiconset/AppIcon.png"
ACTION="${1:-build}"

if [[ "$ACTION" != "build" && "$ACTION" != "install" ]]; then
  echo "用法：$0 [build|install]" >&2
  exit 1
fi

for required_command in xcodegen xcodebuild xcrun codesign; do
  if ! command -v "$required_command" >/dev/null; then
    echo "缺少构建命令：$required_command" >&2
    exit 1
  fi
done

case "$(uname -m)" in
  arm64|x86_64) SIMULATOR_ARCH="$(uname -m)" ;;
  *)
    echo "不支持的 Mac 架构：$(uname -m)" >&2
    exit 1
    ;;
esac

mkdir -p "$IOS_DIR/build"
rm -rf "$BUILD_DIR" "$OBJ_DIR"

cd "$IOS_DIR"
xcodegen generate

# 必须保留签名步骤。iOS 26 Simulator 的 Keychain 会拒绝没有
# application-identifier 的 CODE_SIGNING_ALLOWED=NO 测试包。
xcodebuild \
  -project CCSwitchRemote.xcodeproj \
  -target CCSwitchRemote \
  -sdk iphonesimulator \
  -configuration Debug \
  ARCHS="$SIMULATOR_ARCH" \
  ONLY_ACTIVE_ARCH=YES \
  ASSETCATALOG_COMPILER_APPICON_NAME= \
  CODE_SIGNING_ALLOWED=YES \
  CODE_SIGN_IDENTITY=- \
  SYMROOT="$BUILD_DIR" \
  OBJROOT="$OBJ_DIR" \
  build

test -x "$APP_BINARY"
test -f "$APP_PLIST"

# Xcode 26.5 SDK 无法用本机 26.4 Runtime 编译 AppIcon。补回标准图标后重新
# 计算 bundle 签名；Simulator entitlement 已由链接器写入 Mach-O，不会丢失。
/usr/bin/sips -z 120 120 "$APP_ICON_SOURCE" --out "$APP_PATH/AppIcon60x60@2x.png" >/dev/null
/usr/bin/sips -z 180 180 "$APP_ICON_SOURCE" --out "$APP_PATH/AppIcon60x60@3x.png" >/dev/null
/usr/bin/plutil -replace CFBundleIconFiles -json '["AppIcon60x60"]' "$APP_PLIST" 2>/dev/null || \
  /usr/bin/plutil -insert CFBundleIconFiles -json '["AppIcon60x60"]' "$APP_PLIST"
/usr/bin/plutil -replace CFBundleIcons -json '{"CFBundlePrimaryIcon":{"CFBundleIconFiles":["AppIcon60x60"]}}' "$APP_PLIST" 2>/dev/null || \
  /usr/bin/plutil -insert CFBundleIcons -json '{"CFBundlePrimaryIcon":{"CFBundleIconFiles":["AppIcon60x60"]}}' "$APP_PLIST"
/usr/bin/codesign --force --sign - --timestamp=none --generate-entitlement-der "$APP_PATH"

/usr/bin/codesign --verify --deep --strict "$APP_PATH"
if ! /usr/bin/otool -l "$APP_BINARY" | /usr/bin/grep -q '__entitlements'; then
  echo "Simulator App 缺少内嵌 application-identifier entitlement。" >&2
  exit 1
fi

echo "Simulator App 构建通过：$APP_PATH"

if [[ "$ACTION" == "install" ]]; then
  if ! xcrun simctl list devices booted | /usr/bin/grep -q '(Booted)'; then
    echo "没有已启动的 iOS Simulator。" >&2
    exit 1
  fi
  xcrun simctl install booted "$APP_PATH"
  xcrun simctl launch booted io.ccswitch.remote
  echo "已安装并启动到当前 Simulator。"
fi
