#!/bin/zsh
# Builds a universal Release binary and wraps it in "build/Android Explorer.app". The Makefile is
# the way in; this is the part that turns a SwiftPM executable into an app bundle.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=$(cat VERSION)
BUILD=(swift build -c release --product AndroidExplorer --arch arm64 --arch x86_64)
"${BUILD[@]}"

APP="build/Android Explorer.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$("${BUILD[@]}" --show-bin-path)/AndroidExplorer" "$APP/Contents/MacOS/AndroidExplorer"
# SwiftPM records the deployment target as the SDK the binary was built with, and macOS runs an
# app built against an SDK older than 26 in compatibility mode, without Liquid Glass. Record the
# SDK it was really built with; the minimum stays 14.
vtool -set-build-version macos 14.0 "$(xcrun --sdk macosx --show-sdk-version)" -replace \
    -output "$APP/Contents/MacOS/AndroidExplorer" "$APP/Contents/MacOS/AndroidExplorer"
cp Assets/AppIcon.icns "$APP/Contents/Resources/AppIcon.icns"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleName</key><string>Android Explorer</string>
    <key>CFBundleDisplayName</key><string>Android Explorer</string>
    <key>CFBundleIdentifier</key><string>com.armendu.AndroidExplorer</string>
    <key>CFBundleExecutable</key><string>AndroidExplorer</string>
    <key>CFBundleIconFile</key><string>AppIcon</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>${VERSION}</string>
    <key>CFBundleVersion</key><string>${VERSION}</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSPrincipalClass</key><string>NSApplication</string>
    <key>NSHumanReadableCopyright</key><string>© $(date +%Y) Armend Ukëhaxhaj.</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$APP"
echo "Built $APP ($VERSION)"
