#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
version=$(cat VERSION)
IFS=. read -r major minor patch < VERSION
build=$((major * 1000000 + minor * 1000 + patch + 1))
swift build -c release "$@"
app="$PWD/.build/Beanview.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Assets/Beanview.icns "$app/Contents/Resources/"
cp "$(swift build -c release "$@" --show-bin-path)/Beanview" "$app/Contents/MacOS/Beanview.new"
mv -f "$app/Contents/MacOS/Beanview.new" "$app/Contents/MacOS/Beanview"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Beanview</string>
<key>CFBundleName</key><string>Beanview</string>
<key>CFBundleIconFile</key><string>Beanview.icns</string>
<key>CFBundleIdentifier</key><string>app.beanview.mac</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleVersion</key><string>$build</string>
<key>CFBundleShortVersionString</key><string>$version</string>
<key>LSMinimumSystemVersion</key><string>14.0</string>
<key>NSHighResolutionCapable</key><true/>
</dict></plist>
PLIST
codesign --force --sign - "$app"
echo "$app"
