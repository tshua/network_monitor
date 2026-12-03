#!/bin/bash
# Build menubar/build/网络流量.app from NetMonBar.swift (needs Xcode command line tools).
set -euo pipefail
cd "$(dirname "$0")"
APP="build/网络流量.app"
rm -rf "$APP" build/NetMonBar.app
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -swift-version 5 -target arm64-apple-macosx14.0 \
  NetMonBar.swift -o "$APP/Contents/MacOS/NetMonBar"

# app icon
ICONSET="build/AppIcon.iconset"
rm -rf "$ICONSET"
swift make_icon.swift "$ICONSET" >/dev/null
iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
rm -rf "$ICONSET"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>local.network-monitor.menubar</string>
  <key>CFBundleName</key><string>网络流量</string>
  <key>CFBundleDisplayName</key><string>网络流量</string>
  <key>CFBundleExecutable</key><string>NetMonBar</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>2.0</string>
  <key>CFBundleVersion</key><string>2</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
EOF
codesign --force --sign - "$APP" >/dev/null 2>&1 || true
echo "built $(pwd)/$APP"
