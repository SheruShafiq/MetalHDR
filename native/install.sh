#!/bin/bash
# Builds the MetalHDR Helper and installs it for your user:
#   /Applications/MetalHDR Helper.app      (also adds "Open With > MetalHDR Helper" for videos in Finder)
#   Chrome's NativeMessagingHosts/com.metalhdr.helper.json  (lets the extension talk to it)
#   /Applications/MetalHDR.app             system-wide HDR for chosen apps (menu bar; macOS 15+)
#   /Applications/MetalHDR Player.app      the native player (macOS 26+; "Open With > MetalHDR Player")
# Usage: native/install.sh [extension-id]
# The extension id defaults to the one Chrome gives this repo's unpacked extension/ folder.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
root="$(dirname "$here")"

if ! command -v swiftc >/dev/null; then
  echo "Needs the Swift compiler: run 'xcode-select --install' first." >&2; exit 1
fi
[ -x /opt/homebrew/bin/ffmpeg ] || [ -x /usr/local/bin/ffmpeg ] || echo "note: ffmpeg not found; install it (brew install ffmpeg) to play every format."

# A local signing certificate, so macOS keeps MetalHDR's Screen Recording permission across rebuilds.
"$here/signing.sh" setup >/dev/null
"$here/build.sh" >/dev/null
# /Applications when it's writable (admin accounts), else ~/Applications.
apps=/Applications
[ -w "$apps" ] || { apps="$HOME/Applications"; mkdir -p "$apps"; }
lsreg=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# Earlier installs: ~/Applications, and the helper's old name.
for old in "$HOME/Applications/MetalHDR.app" "$HOME/Applications/MetalHDR Helper.app" "$HOME/Applications/MetalHDR Player.app"; do
  if [ -d "$old" ] && [ "$(dirname "$old")" != "$apps" ]; then "$lsreg" -u "$old" 2>/dev/null; rm -rf "$old"; fi
done
dest="$apps/MetalHDR Helper.app"
rm -rf "$dest"
cp -R "$here/build/MetalHDR Helper.app" "$dest"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$dest"

# Chrome derives an unpacked extension's id from its folder path.
ext_id="${1:-$(printf '%s' "$root/extension" | shasum -a 256 | cut -c1-32 | tr '0-9a-f' 'a-p')}"
manifest=$(cat <<JSON
{
  "name": "com.metalhdr.helper",
  "description": "MetalHDR Helper",
  "path": "$dest/Contents/MacOS/MetalHDR",
  "type": "stdio",
  "allowed_origins": ["chrome-extension://$ext_id/"]
}
JSON
)
installed=0
for browser in "Google/Chrome" "Google/Chrome Beta" "Google/Chrome Canary" "Chromium"; do
  base="$HOME/Library/Application Support/$browser"
  [ -d "$base" ] || continue
  mkdir -p "$base/NativeMessagingHosts"
  printf '%s\n' "$manifest" > "$base/NativeMessagingHosts/com.metalhdr.helper.json"
  echo "registered with $browser"
  installed=1
done
[ "$installed" = 1 ] || echo "warning: no Chrome profile folder found; open Chrome once and run this again." >&2

# The native player (needs macOS 26 for Apple's super resolution).
if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 26 ]; then
  "$here/player/build.sh" >/dev/null
  pdest="$apps/MetalHDR Player.app"
  rm -rf "$pdest"
  cp -R "$here/player/build/MetalHDR Player.app" "$pdest"
  /System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$pdest"
  echo "Installed $pdest"
else
  echo "note: the native player needs macOS 26 or later; skipped."
fi

# System-wide HDR (menu bar app). If it's running, quit it so the new build takes over.
if [ "$(sw_vers -productVersion | cut -d. -f1)" -ge 15 ]; then
  "$here/screen/build.sh" >/dev/null
  sdest="$apps/MetalHDR.app"
  if [ -x "$sdest/Contents/MacOS/MetalHDR" ]; then "$sdest/Contents/MacOS/MetalHDR" --ctl '{"cmd":"quit"}' >/dev/null 2>&1 && sleep 1; fi
  rm -rf "$sdest"
  cp -R "$here/screen/build/MetalHDR.app" "$sdest"
  "$lsreg" -f "$sdest"
  echo "Installed $sdest"
fi

echo "Installed $dest for extension $ext_id."
echo "Now reload MetalHDR in chrome://extensions (the reload icon on its card)."
