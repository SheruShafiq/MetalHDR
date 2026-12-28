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

## Zero delay (experimental)

The capture route can't get under about two refreshes of delay: the screen has to be drawn, captured, processed and drawn again. Zero delay takes another route for a game that fills the screen. macOS's compositor can filter what lies beneath a window (the mechanism behind blur and vibrancy), and those filters keep values above SDR white. MetalHDR puts one such layer over the game:

```
gain map = cubic curve of the brightness of the pixels beneath     (filters: colorMatrix, curves)
screen   = pixels beneath × gain map                               (blend: multiply)
```

Every colour channel gets the same gain, so hues are kept, as in the normal look. The cubic is fitted to the normal look's tone curve for the current settings: greys land within a few percent of it and white lands on the peak (measured from HDR screenshots). The compositor does this in the pass that draws the screen, so nothing is captured. The capture is paused and macOS's recording indicator goes out.

A second layer above it filters the finished picture: Saturation and Wide color as one colour matrix (every colour alike; the normal look spares skin and treats muted and saturated colours differently), and the bright-screen limit as the compositor's own average-brightness limiter (`limitAveragePixelLuminance`). Measured: it leaves a picture alone until its average passes SDR white, and above that dims the whole picture so the average loses the set share of its excess.

What it costs. A full-screen game with nothing over it has its frames passed straight to the display, at whatever moment they're ready. Any visible layer over it ends that: macOS composes the screen at 120 Hz. Measured in Genshin Impact by switching the layer on and off every 2.5 seconds: 72 fps without, 63 to 64 with. Frame intervals move from mostly 8.3 / 12.5 / 16.7 ms to mostly 8.3 / 16.7 / 25 ms, but their spread stays the same (standard deviation 5.1 to 5.2 ms without, 5.3 to 5.8 ms with), so the cost is frame rate, not evenness. The filter itself isn't the cost: a plain layer with a blend mode and no filter cost the same, and the second layer added nothing measurable (63.4 fps with one layer, 64.3 with two).

Routes with nothing over the game, tried on an M5 Pro with macOS 27.2: the display's transfer table (`CGSetDisplayTransferByTable`) does nothing here. The call succeeds and the table reads back as set (clamped at 1.0), but a table at half brightness left the screen unchanged, as others have reported for M5 Pro and Max displays. So there is no curve to be had at the display, in either direction. Raising the backlight limit in the IO registry (`BLNitsCap`, `IOMFBBrightnessLevel`, in 16.16 fixed-point nits) only has room once HDR is off the screen: while MetalHDR shows HDR the limit sits at the panel's 1600 nits, and macOS keeps it there for about 15 seconds after the HDR leaves before ramping it down over 2 to 3 seconds (to 720 nits here: SDR white at 600 with the 1.2 headroom macOS keeps for itself). From there a write of 1000 nits was accepted, read back as 1000 and held without macOS taking it back, the screen was visibly brighter, and the old values went back in cleanly.

Backlight Boost is built on that (`Backlight.swift`). It uses zero delay's own switch (same test for a game filling the screen, same settle times, same waiting) but shows no layer at all; the overlay window stays, empty, which costs nothing and doesn't hold headroom. Twenty times a second it reads the two numbers. Once the limit is below 1000 nits and has held still for a quarter of a second, it writes 1000/600 times the limit, at most 1000 nits: the limit first, then the level. If macOS changes the limit (a brightness key), it waits for it to hold still again and writes the same multiple of the new value. When the game leaves, it writes macOS's own value back, the level first. The value it replaced is kept in the settings until then, so a copy that was killed mid-boost is cleaned up by the next launch.

The layer sits in the overlay's own window, next to the Metal layer of the capture route. Switching routes hides one and shows the other in a single step, with no window appearing or leaving: macOS animates windows that do, and a filter layer caught mid-fade shows its gain map as a picture, which is a white flash over the whole screen. Measured on a test picture, when the capture takes over again the picture is plain SDR for 30 to 60 ms until it is back.

Zero delay comes on once the game's window has filled the screen for 0.6 seconds and leaves the moment it doesn't (over a desktop the filter would be wrong). If it had to leave within 10 seconds of coming on, it waits 2 seconds before the next try, so the picture doesn't flicker while a game is still changing its window (starting up, switching modes). The log says why it left.

While a zero delay app is in front, the capture route never runs. When its window doesn't fill the screen, or hasn't for long enough, MetalHDR waits: nothing is drawn and nothing is captured. It used to fall back to the capture, which put its delay into the first 1.5 to 6 seconds after every return to the game. The capture comes back when another app comes to the front. A system alert, Spotlight or Control Center over the game doesn't count as another app; the lock screen does.

An app with HDR off that fills the screen gets the same treatment: the overlay is hidden and the capture paused, because even an empty layer over a full-screen game costs it frames.

In a synthetic test (a GPU load running flat out while the whole screen redraws at 120 Hz), the filter slowed the load by about 4%; the capture route's figure from `--bench` is about 16%. Input delay itself hasn't been measured with a camera or a latency tester.

What a gain map can't do: deband, Specular pop, the bright-screen limit, Saturation and Wide color, and telling HDR pixels from SDR ones (so it's chosen per app, for games). `CABackdropLayer` and `CAFilter` are private classes; MetalHDR looks them up by name and doesn't offer the mode when they're missing.

## Known limits

- The edges of a window can trail slightly while you drag it.
- Windows are treated as rounded rectangles, so unusual shapes aren't followed exactly.
- The brightness reading uses a private macOS framework (DisplayServices). Without it, MetalHDR falls back to the **Mac brightness** slider.

## Ideas for later

- A keyboard shortcut to turn HDR on and off in full-screen games
- Control per browser tab or site
- Zero delay for windowed apps too: the same compositor filter, one layer per window, which would end screen capture altogether
- HDR inside DXMT (CrossOver) for Windows games

## Where things are

| Path | What it is |
|---|---|
| `native/screen/Sources/Engine.swift` | When capture starts and stops |
| `native/screen/Sources/Session.swift` | Capture, mask and overlay for one display |
| `native/screen/Sources/ScreenShaders.swift` | The GPU passes |
| `native/screen/Sources/Control.swift` | Command-line control, such as `MetalHDR --ctl '{"cmd":"status"}'` |
| `native/player/Sources/Settings.swift` | Settings and display readings, shared with the player |
