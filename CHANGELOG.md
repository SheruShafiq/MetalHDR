# Changelog

## 0.9.6 (2027-01-01)

- Zero Delay (experimental), for games: while a chosen app fills the screen, macOS's own compositor applies the HDR look in the pass that draws the screen. No screen capture and none of its delay. It isn't free: macOS has to compose the screen instead of handing the game's frames straight to the display, which in Genshin Impact cost about a tenth of the frame rate (72 to 63 fps). Frame times were no more uneven than without it. The picture is simpler: no deband or Specular pop, and Saturation and Wide color are applied to every colour alike. Choose apps under **Zero Delay (Experimental)** in the menu. A chosen app never gets screen capture while it's in front: when its window doesn't fill the screen, it simply runs without HDR.
- An app with HDR off that fills the screen is now left alone: MetalHDR draws nothing over it and captures nothing, so it runs as if MetalHDR weren't there.
- Backlight Boost (experimental), for games on a MacBook's own XDR display: while a chosen app fills the screen, MetalHDR draws nothing over it and raises the backlight limit instead (white from 600 to as much as 1000 nits). The game loses nothing, because its frames still go straight to the display. It isn't the HDR look: the whole picture gets brighter by one factor and black stays black. It starts about 15 seconds after HDR was last on screen, follows the brightness keys, and puts macOS's own limit back when the game leaves. Choose apps under **Backlight Boost (Experimental)** in the menu.
- Player (built from source): subtitles, choosing between the video's own HDR, MetalHDR and SDR, audio tracks by language, chapters, and a new control bar with timeline previews.
- Player: Dolby Vision profile 5 films (common in web downloads) no longer turn purple and green when the file labels them as plain HEVC or comes as an MKV. They now play as Dolby Vision. The timeline preview shows only the time for these films, because macOS's still pictures of them have the wrong colours.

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
