# Guide

## The menu

Click the sun in the menu bar.

| Item | What it does |
|---|---|
| **HDR** | Turns MetalHDR on or off everywhere |
| **HDR for “app”** | Turns it on or off for the app in front |
| **Apps** | The same for any running app. **HDR for apps without their own setting** covers everything else |
| **Settings…** | Picture settings, for all apps or one |
| **Settings Over Games** (Control-Option-H) | The picture settings in a panel above full-screen games, for the game in front |
| **Show Where HDR Applies** | Tints the parts of the screen being changed |
| **Open at Login** | Starts MetalHDR when you log in |

## Picture settings

Choose an app under **Settings for** and tick **Own settings** to give it its own look. Brightness values are what you get with the screen at full brightness; they scale down as you dim it.

| Setting | What it changes |
|---|---|
| Peak brightness | How bright white and highlights get |
| Middle grey | Overall brightness of the picture. 130 is close to the original; the default 160 lifts it a little |
| Contrast | Higher makes dark areas darker and bright areas brighter, without losing shadow detail |
| Saturation | 0 is slightly vivid; −25 is neutral |
| Colorful highlights | How strongly bright colours, such as neon and fire, are brightened |
| Wide color | Pushes strong colours beyond the standard range |
| Specular pop | Extra brightness for small glints and lights |
| Deband | Smooths visible steps in skies and gradients |

**Reset these settings** goes back to the standard look.

## Games

Press **Control-Option-H** while a game is in front. The settings open in a panel above the game, without switching away from it, so you see every change live. Anything you change there is saved for that game alone. Press Control-Option-H again to hide the panel.

While a game fills the screen, MetalHDR switches to **game mode** by itself: a lighter capture and a solid overlay, for steadier frame times. The menu shows **Game mode: on** while it's active, and the delay MetalHDR adds.

MetalHDR has to capture the screen and redraw it, so it adds about two screen refreshes of delay (around 17 ms at 120 Hz). In fast games, such as fighting games and competitive shooters, you may prefer HDR off.

Windows games running in CrossOver or Wine have no Mac app identity. MetalHDR keeps their settings under the game's program name (for example `DBXV2.exe`), so they work the same each time you start the game.

## Common problems

**macOS won't open MetalHDR.** Click **Done**, then go to System Settings → Privacy & Security and click **Open Anyway**. This is needed for versions that Apple hasn't notarized.

**Nothing changes.** Check that **HDR** and **HDR for “app”** are both ticked. Then choose **Show Where HDR Applies**: if the app isn't tinted, MetalHDR isn't processing it. Content that is already HDR is left alone on purpose.

**It asks for Screen Recording again.** Allow it in System Settings → Privacy & Security → Screen & System Audio Recording, then reopen MetalHDR. macOS also asks you to confirm this from time to time.

**“No HDR display found.”** The display, or its current mode, doesn't offer extra brightness to apps.

**The screen is too bright.** Lower **Peak brightness** and **Middle grey**, or turn HDR off for apps with a lot of white, such as documents.

**The video is black.** It's copy-protected. Turn HDR off for that app.

**The recording indicator stays on.** macOS shows it while MetalHDR is processing an app. It goes away when no app with HDR on is running.

## Uninstall

Untick **Open at Login**, quit MetalHDR and move it to the Trash. To remove its settings and logs as well:

```bash
defaults delete com.metalhdr.app; rm -rf ~/Library/Logs/MetalHDR
```
