#!/bin/sh
# Builds Menu Bar for Jira.app.
#   ./build.sh                  → ~/Applications/Menu Bar for Jira.app
#   ./build.sh /Applications    → somewhere else
#   ZIP=1 ./build.sh            → also writes dist/menu-bar-for-jira.zip
set -e
cd "$(dirname "$0")"

BUNDLE_ID="io.github.miguelpruivo.mbfj"
VERSION="${VERSION:-1.0.0}"
MIN_MACOS="14.0"
ARCHS="${ARCHS:-arm64 x86_64}"
APP="${1:-$HOME/Applications}/Menu Bar for Jira.app"

BUILD="$(mktemp -d)"
trap 'rm -rf "$BUILD"' EXIT
for arch in $ARCHS; do
    swiftc -O -swift-version 5 -target "$arch-apple-macos$MIN_MACOS" main.swift -o "$BUILD/mbfj-$arch"
done

rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
lipo -create "$BUILD"/mbfj-* -output "$APP/Contents/MacOS/mbfj"
cp mbfj.py "$APP/Contents/Resources/"
cp -R Localization/*.lproj "$APP/Contents/Resources/"
cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleIdentifier</key>
    <string>$BUNDLE_ID</string>
    <key>CFBundleName</key>
    <string>Menu Bar for Jira</string>
    <key>CFBundleDisplayName</key>
    <string>Menu Bar for Jira</string>
    <key>CFBundleExecutable</key>
    <string>mbfj</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>$VERSION</string>
    <key>CFBundleVersion</key>
    <string>$VERSION</string>
    <key>CFBundleDevelopmentRegion</key>
    <string>en</string>
    <key>LSMinimumSystemVersion</key>
    <string>$MIN_MACOS</string>
    <key>LSUIElement</key>
    <true/>
</dict>
</plist>
PLIST
codesign --force -s - "$APP"
echo "built $APP"

if [ -n "$ZIP" ]; then
    rm -rf dist && mkdir -p dist
    ditto -c -k --norsrc --noextattr --keepParent "$APP" dist/menu-bar-for-jira.zip
    echo "zipped dist/menu-bar-for-jira.zip"
fi
