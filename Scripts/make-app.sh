#!/bin/sh
# Assembles MacMTP.app from the release build: a plain bundle with an Info.plist, signed
# ad hoc so it runs on this Mac. Distributing it needs proper signing; this script doesn't.
#
# The app holds no helper bundles yet. When the Finder-volume extension lands, it goes into
# Contents/PlugIns/ here too.
#
# Usage: Scripts/make-app.sh [OUTPUT-DIRECTORY]
#
# The bundle lands in OUTPUT-DIRECTORY, the repository's root folder unless said, so a copy to
# ship can be built without touching the one already running from there.

set -eu
cd "$(dirname "$0")/.."

APP_NAME="MacMTP"
# The name of what gets built, which isn't the app's name: two products called "MacMTP" and
# "macmtp" would share a folder on a case-insensitive disk. See the note in Package.swift.
PRODUCT="${APP_NAME}App"
BUNDLE_ID="com.dparksports.macmtp"
VERSION="0.2.0"
BUILD_DATE="2026-12-09"   # set when a release is cut; shown as the build number, and by the app
OUT_DIR="${1:-.}"

# The icon is committed, so this only draws it again if it has been thrown away.
if [ ! -f Resources/MacMTP.icns ]; then
    swift Scripts/make-icon.swift
fi

swift build -c release --product "$PRODUCT"
BIN=".build/release/$PRODUCT"

rm -rf "$OUT_DIR/$APP_NAME.app"
mkdir -p "$OUT_DIR/$APP_NAME.app/Contents/MacOS" "$OUT_DIR/$APP_NAME.app/Contents/Resources"
cp "$BIN" "$OUT_DIR/$APP_NAME.app/Contents/MacOS/$APP_NAME"
cp Resources/MacMTP.icns "$OUT_DIR/$APP_NAME.app/Contents/Resources/MacMTP.icns"

cat > "$OUT_DIR/$APP_NAME.app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>CFBundleDisplayName</key>
    <string>MacMTP</string>
    <key>CFBundleExecutable</key>
    <string>$APP_NAME</string>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>$APP_NAME</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$BUILD_DATE</string>
    <key>CFBundleIconFile</key>
    <string>MacMTP</string>
    <key>LSMinimumSystemVersion</key>
    <string>14.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSPrincipalClass</key>
    <string>NSApplication</string>
    <key>NSHumanReadableCopyright</key>
    <string>Copyright © 2026 Dan Park. Licensed under the Apache License, Version 2.0.</string>
    <key>NSPhotoLibraryAddUsageDescription</key>
    <string>MacMTP adds the photos you import to your photo library when you ask it to.</string>
</dict>
</plist>
PLIST

codesign --force --sign - "$OUT_DIR/$APP_NAME.app"

echo "Built $OUT_DIR/$APP_NAME.app ($(du -sh "$OUT_DIR/$APP_NAME.app" | cut -f1))"
