#!/bin/bash
set -e
cd "$(dirname "$0")"

BIN=".build/release/VpnRouterMac"
if [ ! -f "$BIN" ]; then
    echo "Сначала собери проект: ./build.sh"
    exit 1
fi

APP="VpnRouterMac.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"
cp "$BIN" "$APP/Contents/MacOS/VpnRouterMac"

cat > "$APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key>
    <string>VpnRouterMac</string>
    <key>CFBundleIdentifier</key>
    <string>local.vpnroutermac</string>
    <key>CFBundleName</key>
    <string>VPN Router</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>LSUIElement</key>
    <true/>
    <key>LSMinimumSystemVersion</key>
    <string>12.0</string>
</dict>
</plist>
PLIST

echo "Готово: $APP"
echo "Перетащи в /Applications или запусти: open \"$APP\""
