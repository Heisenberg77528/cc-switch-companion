# 重新签名并安装 IPA

`dist/CCSwitchRemote.ipa` 是 unsigned iPhoneOS IPA，不能直接安装。其 Bundle ID 为 `io.ccswitch.remote`，最低 iOS 17.0。

## 推荐方式：用你的 Team 重新归档

最可靠的方式是在 Xcode 打开 `ios/CCSwitchRemote.xcodeproj`：

1. 选择 `CCSwitchRemote` target 的 Signing & Capabilities。
2. 设置企业 Team，并将 Bundle Identifier 改为企业 Provisioning Profile 允许的 ID。
3. 选择 Generic iOS Device，执行 Product > Archive。
4. 在 Organizer 选择企业/Ad Hoc/Development 分发方式导出已签名 IPA。

也可以通过命令行生成已签名归档：

```bash
xcodebuild -project ios/CCSwitchRemote.xcodeproj \
  -scheme CCSwitchRemote \
  -destination 'generic/platform=iOS' \
  -configuration Release \
  DEVELOPMENT_TEAM=YOURTEAMID \
  PRODUCT_BUNDLE_IDENTIFIER=com.yourcompany.ccswitchremote \
  archive -archivePath build/CCSwitchRemote.xcarchive
```

归档完成后，在 Xcode Organizer 选择企业、Ad Hoc 或 Development 分发方式导出 IPA。只执行 `archive` 不会自动生成可安装 IPA。

## 直接重新签名已交付 IPA

这一方式适合 Bundle ID 为 `io.ccswitch.remote` 的精确 App ID Provisioning Profile。若 Profile 不覆盖该 Bundle ID，或需要改 Bundle ID，请使用上面的 Xcode 重建方式。

准备对应的企业 Provisioning Profile 和 Apple Distribution identity：

```bash
RESIGN_DIR="$(mktemp -d)"
unzip -q dist/CCSwitchRemote.ipa -d "$RESIGN_DIR"
APP_PATH="$RESIGN_DIR/Payload/CCSwitchRemote.app"

cp /path/to/Enterprise.mobileprovision "$APP_PATH/embedded.mobileprovision"
security cms -D -i /path/to/Enterprise.mobileprovision > "$RESIGN_DIR/profile.plist"
plutil -extract Entitlements xml1 -o "$RESIGN_DIR/entitlements.plist" "$RESIGN_DIR/profile.plist"

PROFILE_APP_ID="$(plutil -extract Entitlements.application-identifier raw -o - "$RESIGN_DIR/profile.plist")"
case "$PROFILE_APP_ID" in
  *.io.ccswitch.remote) ;;
  *) echo "Provisioning Profile 不匹配 io.ccswitch.remote" >&2; exit 1 ;;
esac

rm -rf "$APP_PATH/_CodeSignature"

codesign --force --timestamp=none \
  --sign "Apple Distribution: Your Company (TEAMID)" \
  --entitlements "$RESIGN_DIR/entitlements.plist" \
  "$APP_PATH"

cd "$RESIGN_DIR"
COPYFILE_DISABLE=1 zip -qry CCSwitchRemote-signed.ipa Payload
```

当前 App 没有扩展或内嵌第三方 Framework；未来若加入这些目标，必须先逐个从内到外签名，再签主 App。不要只修改成品 `Info.plist` 来更换 Bundle ID，因为签名、Provisioning Profile 与 Keychain Access Group 必须保持一致。

验证签名与包结构：

```bash
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
codesign -d --entitlements :- "$APP_PATH"
unzip -tq CCSwitchRemote-signed.ipa
unzip -Z1 CCSwitchRemote-signed.ipa | head
```

## 安装

- 企业 MDM：上传已签名 IPA 并分配给设备。
- Apple Configurator：连接 iPhone，将已签名 IPA 拖到设备。
- Xcode：Window > Devices and Simulators，选择设备并添加已签名 App/IPA。
- 企业 OTA：通过 HTTPS manifest 安装，并确保企业证书在设备上受信任。

安装失败时优先检查 Bundle ID/Profile、证书有效期、设备是否包含在 Ad Hoc Profile、企业证书信任状态和最低 iOS 版本。
