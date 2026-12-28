#!/bin/bash
# Builds native/player/build/MetalHDR Player.app (the native player) with the Swift command-line tools.
# Needs macOS 26+ (Apple's VideoToolbox super resolution).
set -euo pipefail
cd "$(dirname "$0")"
# METALHDR_BUILD_DIR builds somewhere else (tests do, so they don't replace a player that's in use).
out="${METALHDR_BUILD_DIR:-$PWD/build}"
app="$out/MetalHDR Player.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
swiftc -O -swift-version 5 -target "$(uname -m)-apple-macos26.0" \
  -o "$app/Contents/MacOS/MetalHDR Player" Sources/*.swift ../Sources/Util.swift ../Sources/Displays.swift ../Sources/Media.swift \
  -framework AppKit -framework Metal -framework AVFoundation -framework VideoToolbox -framework CoreVideo
cp Info.plist "$app/Contents/Info.plist"
# The neural upscalers (models/*.mlpackage, made by tools/make_coreml.py), compiled for Core ML.
"$app/Contents/MacOS/MetalHDR Player" --compile-models models "$app/Contents/Resources/models" >/dev/null
codesign --force --sign - "$app" >/dev/null 2>&1
echo "$app"
