# How it works

```
screen ──ScreenCaptureKit──▶ capture ──Metal──▶ HDR picture ──▶ click-through overlay
                              window list ──▶ mask (which app owns each pixel)
```

1. **Capture.** ScreenCaptureKit delivers each HDR-capable display as linear half-float frames. MetalHDR's overlay is left out; otherwise it would process its own output.
2. **Mask.** The window list, drawn back to front, marks which app owns each pixel and which settings apply. A window with HDR off covers one with HDR on correctly.
3. **Tone curve.** An inverse tone-mapping curve keeps shadows and midtones close to their SDR brightness, takes near-black to true black, and raises highlights smoothly to the chosen peak. Middle grey lands at the **Middle grey** setting. Contrast changes brightness only, around middle grey. A mostly bright picture, such as a white web page, gets less highlight boost, so it stays comfortable (about 1000 nits at the default 1600) while small highlights still reach the peak. Colour work happens in Oklab, so colours get stronger without changing hue: muted colours gain a little, already strong ones and skin tones much less, and colours stay inside Display P3 instead of clipping. The app, the Player and the Chrome extension share this code, so they look the same.
4. **Overlay.** The result is drawn in a transparent window above apps and below the menu bar, using extended dynamic range. Pixels brighter than normal white are already HDR, so the overlay stays transparent there.

Capture runs only while an app with HDR on is running.

## Cost

Measured on an M5 Pro at 3456×2234: 0.6 ms of GPU time per frame for MetalHDR's own passes. A frame lasts 8.3 ms at 120 Hz. MetalHDR works on one frame at a time; if the screen changes faster than that, it skips to the newest frame instead of queueing, so it can't pile up work on the GPU while a game is using it.

`MetalHDR --bench` runs a synthetic GPU-heavy game alone and then with MetalHDR's work for every screen frame, and prints how much each game frame slows down. The capture copy and the compositor are part of that cost, not just MetalHDR's passes. Battery use hasn't been measured.

The menu shows the added delay live: from a frame appearing on screen to MetalHDR's processed copy of it appearing (ScreenCaptureKit's display time to the drawable's presented time). It's about two refreshes, around 17 ms at 120 Hz.

**Game mode.** While one app with HDR on fills the display, MetalHDR captures in 8-bit instead of 16-bit (half the memory traffic; nothing on screen needs already-HDR detection) and makes its overlay solid, redrawing the whole screen, so the compositor doesn't blend it over the game. It switches on after the game has filled the screen for a second, and off as soon as anything else is visible.

## Known limits

- The edges of a window can trail slightly while you drag it.
- Windows are treated as rounded rectangles, so unusual shapes aren't followed exactly.
- The brightness reading uses a private macOS framework (DisplayServices). Without it, MetalHDR falls back to the **Mac brightness** slider.

## Ideas for later

- A keyboard shortcut to turn HDR on and off in full-screen games
- Control per browser tab or site
- Less delay: presenting closer to the next refresh
- HDR inside DXMT (CrossOver) for Windows games, with no capture delay

## Where things are

| Path | What it is |
|---|---|
| `native/screen/Sources/Engine.swift` | When capture starts and stops |
| `native/screen/Sources/Session.swift` | Capture, mask and overlay for one display |
| `native/screen/Sources/ScreenShaders.swift` | The GPU passes |
| `native/screen/Sources/Control.swift` | Command-line control, such as `MetalHDR --ctl '{"cmd":"status"}'` |
| `native/player/Sources/Settings.swift` | Settings and display readings, shared with the player |
