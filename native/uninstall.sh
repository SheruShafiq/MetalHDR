#!/bin/bash
# Removes everything native/install.sh added.
set -uo pipefail
lsreg=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
for d in /Applications "$HOME/Applications"; do
  for a in "MetalHDR Helper.app" "MetalHDR Player.app"; do
    [ -d "$d/$a" ] && "$lsreg" -u "$d/$a" && rm -rf "$d/$a"
  done
done
rm -rf "$HOME/Applications/MetalHDR.app"   # the helper's old name
# System-wide HDR app: quit it, then remove it (macOS drops its login item with it).
for d in /Applications "$HOME/Applications"; do
  if [ -x "$d/MetalHDR.app/Contents/MacOS/MetalHDR" ]; then
    "$d/MetalHDR.app/Contents/MacOS/MetalHDR" --ctl '{"cmd":"quit"}' >/dev/null 2>&1; sleep 1
    "$lsreg" -u "$d/MetalHDR.app"; rm -rf "$d/MetalHDR.app"
  fi
done
defaults delete com.metalhdr.app >/dev/null 2>&1
for browser in "Google/Chrome" "Google/Chrome Beta" "Google/Chrome Canary" "Chromium"; do
  rm -f "$HOME/Library/Application Support/$browser/NativeMessagingHosts/com.metalhdr.helper.json"
done
rm -rf "$HOME/Library/Application Support/MetalHDR"
rm -rf "$HOME/Library/Caches/com.metalhdr.player"
defaults delete com.metalhdr.player >/dev/null 2>&1
echo "MetalHDR, its Helper and Player removed (logs remain in ~/Library/Logs/MetalHDR)."
