#!/bin/bash
# Builds build/Eva.app. Installs and starts nothing.
# Signs with $SIGN_IDENTITY when set, otherwise ad hoc. An ad hoc signature changes with every build,
# so macOS asks for Accessibility and Screen Recording again after each one.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
assets="$root/Assets"
app="$root/build/Eva.app"
cd "$root"

version="$(sed -n 's/^public let evaVersion = "\(.*\)"$/\1/p' Sources/EvaApp/Updates.swift)"
[ -n "$version" ] || { echo "evaVersion not found in Updates.swift" >&2; exit 1; }

swift build -c release --product eva
binary="$(swift build -c release --product eva --show-bin-path)/eva"

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources/fonts"
cp "$binary" "$app/Contents/MacOS/eva"
# The code looks for these in Contents/Resources first and in Assets in a source build.
cp "$assets/menubar.png" "$assets/logo.png" "$assets/Eva.icns" "$app/Contents/Resources/"
cp "$assets"/fonts/Inter-Regular.ttf "$assets"/fonts/Inter-SemiBold.ttf "$assets"/fonts/Inter-LICENSE.txt \
    "$app/Contents/Resources/fonts/"
printf 'APPL????' > "$app/Contents/PkgInfo"

cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key><string>com.eva.app</string>
    <key>CFBundleName</key><string>Eva</string>
    <key>CFBundleIconFile</key><string>Eva</string>
    <key>CFBundleDisplayName</key><string>Eva</string>
    <key>CFBundleExecutable</key><string>eva</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
    <key>CFBundleDevelopmentRegion</key><string>en</string>
    <key>CFBundleShortVersionString</key><string>$version</string>
    <key>CFBundleVersion</key><string>$version</string>
    <key>LSMinimumSystemVersion</key><string>14.0</string>
    <key>LSUIElement</key><true/>
    <key>NSHighResolutionCapable</key><true/>
    <key>NSMicrophoneUsageDescription</key>
    <string>Eva listens to your spoken commands while its microphone is on.</string>
    <key>NSSpeechRecognitionUsageDescription</key>
    <string>Eva turns your spoken commands into text on this Mac.</string>
    <key>NSAppTransportSecurity</key>
    <dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST
plutil -lint -s "$app/Contents/Info.plist"

xattr -cr "$app"
codesign --force --sign "${SIGN_IDENTITY:--}" "$app"
codesign --verify --deep --strict "$app"
echo "$app"
