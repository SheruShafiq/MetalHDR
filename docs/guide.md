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
| **Zero Delay (Experimental)** | For games: HDR with no added delay while a chosen app fills the screen (see Games) |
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

MetalHDR has to capture the screen and redraw it, so it adds about two screen refreshes of delay (around 17 ms at 120 Hz). In fast games, such as fighting games and competitive shooters, turn on Zero Delay for the game, or leave HDR off.

**Zero Delay (experimental).** Tick a game under **Zero Delay (Experimental)** in the menu. While that game fills the screen, macOS itself applies the HDR look as it draws the screen: nothing is captured, so the capture delay is gone. The menu shows **Running · zero delay** while it's active. It comes on a moment after the game fills the screen (0.6 seconds; 2 if it just had to leave) and goes the instant the game leaves full screen. Until it's on, or if you play in a window, the screen is plain SDR while the game is in front: a Zero Delay game never gets the normal capture and its delay. Untick it to have HDR in a window. The trade-offs:

- The picture is simpler. Peak, Middle grey, Contrast and Colorful highlights work as usual. Saturation and Wide color are applied to every colour alike (skin tones aren't spared), and a very bright scene is dimmed as a whole. Deband and Specular pop don't work.
- It still costs the game something. With anything drawn over a full-screen game, macOS composes the screen itself instead of passing the game's frames straight to the display. In Genshin Impact that took the game from 72 to 63 fps. Frame times were no more uneven than without it.
- It covers the whole screen, including anything shown over the game.
- Don't use it for apps that play HDR video of their own (browsers, video players): it would brighten that video too.

**Backlight Boost (experimental).** For a game where even that cost is too much, on a MacBook Pro's own XDR display. Tick the game under **Backlight Boost (Experimental)** in the menu (a game has one or the other, not both). While it fills the screen, MetalHDR draws nothing over it at all and raises the display's backlight limit instead, so the game runs exactly as it does without MetalHDR.

- It isn't the HDR look. The whole picture gets brighter by one factor: white goes from 600 to as much as 1000 nits, black stays black. The sliders don't apply; if the mid-tones are too bright, lower the game's own gamma or brightness setting.
- It starts late. macOS keeps the limit up for about 15 seconds after HDR was last on screen, and the boost can only come once it lets go. The menu shows **Running · backlight boost** with the limit in nits, or that it is waiting. An HDR video left open on the same screen keeps it waiting.
- The brightness keys still work: the boost is a multiple of whatever macOS sets.
- When the game leaves the screen, MetalHDR puts macOS's own limit back. If MetalHDR was killed first, it does so the next time it starts.
- It writes a value macOS normally manages itself. A macOS update can stop it working, in which case the menu says macOS didn't take it and nothing changes.
- It relies on parts of macOS that Apple doesn't document, so a macOS update could break it. The normal mode is always there.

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
