#!/bin/bash
# Makes dist/MetalHDR-<version>.dmg and its SHA-256, ready to attach to a GitHub release.
#
#   native/screen/release.sh
#       signed with the local certificate: people must allow it once in
#       System Settings > Privacy & Security > Open Anyway
#   DEVELOPER_ID="Developer ID Application: …" NOTARY_PROFILE=metalhdr native/screen/release.sh
#       signed and notarized by Apple: opens normally (see docs/releasing.md)
set -euo pipefail
cd "$(dirname "$0")"
[ -z "${METALHDR_DEBUG:-}" ] || { echo "Unset METALHDR_DEBUG: debug builds can take screenshots for other programs." >&2; exit 1; }
[ -z "${DEVELOPER_ID:-}" ] || [ -n "${NOTARY_PROFILE:-}" ] || { echo "Set NOTARY_PROFILE too (see docs/releasing.md)." >&2; exit 1; }
version=$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' Info.plist)
root="$(cd ../.. && pwd)"; dist="$root/dist"; dmg="$dist/MetalHDR-$version.dmg"
[ -f "$root/docs/releases/v$version.md" ] || { echo "Write docs/releases/v$version.md first." >&2; exit 1; }

./build.sh >/dev/null 2>&1 || { ./build.sh; exit 1; }
app=build/MetalHDR.app
"$app/Contents/MacOS/MetalHDR" --self-test >/dev/null || { echo "Self-test failed: $app/Contents/MacOS/MetalHDR --self-test" >&2; exit 1; }
# No screenshot command in a public build.
if strings "$app/Contents/MacOS/MetalHDR" | grep -q 'metalhdr-snapshot'; then echo "This is a debug build; not releasing it." >&2; exit 1; fi

stage=$(mktemp -d); trap 'rm -rf "$stage"' EXIT
if [ -n "${DEVELOPER_ID:-}" ]; then
  codesign --force --options runtime --timestamp --sign "$DEVELOPER_ID" "$app"
  ditto -c -k --keepParent "$app" "$stage/app.zip"
  xcrun notarytool submit "$stage/app.zip" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$app"
  rm "$stage/app.zip"
fi
codesign --verify --strict "$app"

mkdir -p "$dist"; rm -f "$dmg"
ditto "$app" "$stage/MetalHDR.app"
ln -s /Applications "$stage/Applications"
[ -n "${DEVELOPER_ID:-}" ] || cat > "$stage/How to open MetalHDR.txt" <<'TXT'
1. Drag MetalHDR into Applications and open it.
2. macOS says it can't check the app. Click Done.
3. Open System Settings > Privacy & Security, scroll down and click Open Anyway.

You only need to do this once per download. MetalHDR isn't notarized by Apple yet.
TXT
hdiutil create -quiet -volname "MetalHDR $version" -srcfolder "$stage" -format UDZO -ov "$dmg"
if [ -n "${DEVELOPER_ID:-}" ]; then
  codesign --timestamp --sign "$DEVELOPER_ID" "$dmg"
  xcrun notarytool submit "$dmg" --keychain-profile "$NOTARY_PROFILE" --wait
  xcrun stapler staple "$dmg"
fi
(cd "$dist" && shasum -a 256 "MetalHDR-$version.dmg" | tee "MetalHDR-$version.dmg.sha256")
[ -n "${DEVELOPER_ID:-}" ] && echo "Notarized: $dmg" || echo "NOT notarized: $dmg"
