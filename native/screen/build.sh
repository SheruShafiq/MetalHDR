#!/bin/bash
# Builds native/screen/build/MetalHDR.app (system-wide HDR, menu bar).
# Signed with a local self-signed certificate when one exists (see
# signing.sh), so macOS keeps the Screen Recording permission across
# rebuilds; otherwise ad-hoc (permission must be granted again after each build).
set -euo pipefail
cd "$(dirname "$0")"
app=build/MetalHDR.app
rm -rf build
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
# METALHDR_DEBUG=1 adds HDR screenshots through the control socket and --render-ui (never for releases).
swiftc -O -swift-version 5 -target arm64-apple-macos15.0 ${METALHDR_DEBUG:+-D METALHDR_DEBUG} \
  -o "$app/Contents/MacOS/MetalHDR" Sources/*.swift \
  ../player/Sources/Shaders.swift ../player/Sources/Settings.swift ../Sources/Displays.swift ../Sources/Util.swift \
  -framework AppKit -framework Metal -framework ScreenCaptureKit -framework CoreVideo -framework CoreMedia -framework ServiceManagement -framework Carbon
cp Info.plist "$app/Contents/Info.plist"
cp icon/MetalHDR.icns ../../LICENSE ../../THIRD_PARTY_NOTICES.md "$app/Contents/Resources/"
../signing.sh sign "$app"
echo "$PWD/$app"
