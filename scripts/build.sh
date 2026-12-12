#!/bin/sh
# Builds build/Gild.app (release) and signs it with the local identity that
# holds the screen, camera and microphone permissions.
set -eu
cd "$(dirname "$0")/.."

swift build -c release
app=build/Gild.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp "$(swift build -c release --show-bin-path)/Ciak" "$app/Contents/MacOS/Gild"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>dev.ciak.Ciak</string><!-- kept until the final release so permissions stay -->
    <key>CFBundleName</key><string>Gild</string>
    <key>CFBundleDisplayName</key><string>Gild</string>
    <key>CFBundleExecutable</key><string>Gild</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>0.1</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>LSMinimumSystemVersion</key><string>15.0</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSCameraUsageDescription</key><string>Gild records your camera.</string>
    <key>NSMicrophoneUsageDescription</key><string>Gild records your microphone.</string>
</dict>
</plist>
PLIST
codesign --force --sign "Ciak Local Signing" "$app"
echo "built $app"
