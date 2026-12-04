#!/bin/bash
# Builds native/build/MetalHDR Helper.app with the Swift command-line tools.
set -euo pipefail
cd "$(dirname "$0")"
app="build/MetalHDR Helper.app"
rm -rf build
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos13.0" \
  -o "$app/Contents/MacOS/MetalHDR" Sources/*.swift \
  -framework AppKit -framework Network
cp Info.plist "$app/Contents/Info.plist"
codesign --force --sign - "$app" >/dev/null 2>&1
echo "$PWD/$app"
