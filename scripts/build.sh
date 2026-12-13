#!/bin/sh
# Builds build/Gild.app (release, arm64) and signs it.
#
# Environment variables (all optional):
#   VERSION                CFBundleShortVersionString (default: from VERSION)
#   BUILD                  CFBundleVersion (default: from VERSION)
#   GILD_SIGNING_IDENTITY  codesign identity. Default: the local self-signed
#                          "Ciak Local Signing" cert if it is in the keychain
#                          (keeps macOS screen/camera/mic permissions across
#                          rebuilds and updates), otherwise "-" (ad-hoc).
#                          A "Developer ID Application" identity enables the
#                          hardened runtime for notarization.
set -eu
cd "$(dirname "$0")/.."

# Version and build number live in the VERSION file ("0.1.1 2"); the
# environment can override them.
read -r file_version file_build < "$(dirname "$0")/../VERSION"
VERSION="${VERSION:-$file_version}"
BUILD="${BUILD:-$file_build}"
LOCAL_IDENTITY="Ciak Local Signing"
if [ -n "${GILD_SIGNING_IDENTITY:-}" ]; then
    SIGNING_IDENTITY="$GILD_SIGNING_IDENTITY"
elif security find-certificate -c "$LOCAL_IDENTITY" >/dev/null 2>&1; then
    SIGNING_IDENTITY="$LOCAL_IDENTITY"
else
    SIGNING_IDENTITY="-"
fi
BUNDLE_ID="com.faustozamparelli.gild"

swift build -c release --arch arm64
app=build/Gild.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp Resources/Watermark.png "$app/Contents/Resources/Watermark.png"
if [ -f THIRD_PARTY_LICENSES.txt ]; then
    cp THIRD_PARTY_LICENSES.txt "$app/Contents/Resources/THIRD_PARTY_LICENSES.txt"
fi
cp "$(swift build -c release --arch arm64 --show-bin-path)/Gild" "$app/Contents/MacOS/Gild"
xcrun strip -x "$app/Contents/MacOS/Gild"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>${BUNDLE_ID}</string>
    <key>CFBundleName</key><string>Gild</string>
    <key>CFBundleDisplayName</key><string>Gild</string>
    <key>CFBundleExecutable</key><string>Gild</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${BUILD}</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.video</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSHumanReadableCopyright</key><string>Copyright © 2026 Fausto Zamparelli.</string>
    <key>NSCameraUsageDescription</key><string>Gild records your camera.</string>
    <key>NSMicrophoneUsageDescription</key><string>Gild records your microphone.</string>
    <key>NSScreenCaptureUsageDescription</key><string>Gild records your screen and system audio.</string>
</dict>
</plist>
PLIST

case "$SIGNING_IDENTITY" in
    "Developer ID Application"*)
        codesign --force --options runtime --timestamp \
            --entitlements Resources/Gild.entitlements --sign "$SIGNING_IDENTITY" "$app" ;;
    *)
        codesign --force --sign "$SIGNING_IDENTITY" "$app" ;;
esac
codesign --verify --deep --strict "$app"
echo "built $app (v${VERSION} build ${BUILD}, signed with ${SIGNING_IDENTITY})"
