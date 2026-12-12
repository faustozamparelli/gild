#!/bin/sh
# Builds build/Ciak.app (release) and signs it with the local identity that
# holds the screen, camera and microphone permissions.
set -eu
cd "$(dirname "$0")/.."

swift build -c release
app=build/Ciak.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS"
cp "$(swift build -c release --show-bin-path)/Ciak" "$app/Contents/MacOS/Ciak"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>dev.ciak.Ciak</string>
    <key>CFBundleName</key><string>Ciak</string>
    <key>CFBundleDisplayName</key><string>Ciak</string>
    <key>CFBundleExecutable</key><string>Ciak</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCameraUsageDescription</key><string>Ciak records your camera.</string>
    <key>NSMicrophoneUsageDescription</key><string>Ciak records your microphone.</string>
</dict>
</plist>
PLIST
codesign --force --sign "Ciak Local Signing" "$app"
echo "built $app"
