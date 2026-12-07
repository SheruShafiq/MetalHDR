# Changelog

## 0.9.5 (2026-12-07)

- Game mode: while one game fills the screen, MetalHDR captures at half the data and draws a solid overlay, for steadier frame times and less GPU cost. The menu shows when it's on.
- Less delay: one refresh less waiting in the display queue.
- The menu shows the delay MetalHDR adds.

## 0.9.4 (2026-12-07)

- A new default look: shadows keep their detail and sit a little brighter than SDR, and colours look natural. The HDR sliders are gentler at their extremes: Contrast no longer crushes shadows to black, and Colorful highlights and Wide color no longer make colours glow.
- Settings saved by earlier versions are reset to the new look once. A copy of the old settings is kept in `~/Library/Application Support/MetalHDR/settings-before-0.9.4.json`.
- Settings Over Games (Control-Option-H): the picture settings in a panel above full-screen games, without switching away from them.
- Windows games in CrossOver or Wine can be turned on and off and get their own settings, kept under the game's program name.
- Fixed: no HDR in full-screen games and streams that cover the menu bar, such as Moonlight at the Mac's full resolution and Windows games under CrossOver or Wine.

## 0.9.3 (2026-12-05)

- A new default look: deeper blacks, brighter small highlights, and colours that are richer without looking oversaturated. White pages and other bright screens stay comfortable.
- Less GPU work per frame, and MetalHDR no longer queues up frames, so games lose less frame rate.
- The Chrome extension now looks the same as the app. Its Peak slider stops at 1600 nits, the brightest the XDR display shows.
- The Chrome extension works on video on any website, not just YouTube.
- Saturation is gentler: +50 now means 1.5× instead of 1.8×.

## 0.9.2 (2026-12-05)

- Fixed: colours changed hue at high settings, such as orange turning red. Contrast, Saturation and Wide color now keep every hue.
- Contrast now changes light and dark instead of colour, and is much stronger: darks get darker (the darkest go fully black) and lights get brighter, around middle grey.

## 0.9.1 (2026-12-04)

- Fixed: no HDR in full-screen games and streams that cover the menu bar, such as Moonlight at the Mac's native resolution.
- Fixed: dark areas lost detail. Shadows now keep close to their SDR brightness, black stays black, and highlights rise to the same peak.

## 0.9.0 (2026-12-04)

First public beta: system-wide SDR to HDR with per-app control. See the [release notes](docs/releases/v0.9.0.md).
