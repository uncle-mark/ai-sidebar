#!/bin/bash
set -eu
cd "$(dirname "$0")"
app="AI-Sidebar.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp Info.plist "$app/Contents/"
cp Resources/AppIcon.icns "$app/Contents/Resources/"
xcrun swiftc -O -target "$(uname -m)-apple-macos12.0" -module-cache-path "${TMPDIR:-/tmp}/sidebar-swift-cache" Sources/*.swift -o "$app/Contents/MacOS/Sidebar"
codesign --force --sign - "$app"
