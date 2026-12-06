#!/bin/bash
# Builds SystemMonitor.app from SystemMonitor.swift (same folder) and installs it to /Applications.
set -e
cd "$(dirname "$0")"

APP="SystemMonitor.app"
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS"

swiftc -parse-as-library -O SystemMonitor.swift -o "$APP/Contents/MacOS/SystemMonitor"

cat > "$APP/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key><string>SystemMonitor</string>
    <key>CFBundleDisplayName</key><string>System Monitor</string>
    <key>CFBundleIdentifier</key><string>com.local.systemmonitor</string>
    <key>CFBundleExecutable</key><string>SystemMonitor</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>LSMinimumSystemVersion</key><string>13.0</string>
    <key>LSUIElement</key><true/>
</dict>
</plist>
EOF

codesign --force --sign - "$APP"

rm -rf "/Applications/$APP"
cp -R "$APP" /Applications/
open "/Applications/$APP"
echo "Installed to /Applications and launched."
