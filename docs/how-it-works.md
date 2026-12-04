# How it works

```
screen ──ScreenCaptureKit──▶ capture ──Metal──▶ HDR picture ──▶ click-through overlay
                              window list ──▶ mask (which app owns each pixel)
```

1. **Capture.** ScreenCaptureKit delivers each HDR-capable display as linear half-float frames. MetalHDR's overlay is left out; otherwise it would process its own output.
2. **Mask.** The window list, drawn back to front, marks which app owns each pixel and which settings apply. A window with HDR off covers one with HDR on correctly.
3. **Tone curve.** An inverse tone-mapping curve keeps shadows and midtones close to their SDR brightness, keeps near-black deep, and raises highlights smoothly to the chosen peak. Contrast changes brightness only, around middle grey. Saturation and Wide color work in Oklab, so colours get stronger without changing hue.
4. **Overlay.** The result is drawn in a transparent window above apps and below the menu bar, using extended dynamic range. Pixels brighter than normal white are already HDR, so the overlay stays transparent there.

Capture runs only while an app with HDR on is running.

## Cost

Measured on an M5 Pro at 3456×2234: 0.7 ms of GPU time per frame in the synthetic test, and about 3 ms with real screen content. A frame lasts 8.3 ms at 120 Hz. Added display delay and battery use haven't been measured.

## Known limits

- The edges of a window can trail slightly while you drag it.
- Windows are treated as rounded rectangles, so unusual shapes aren't followed exactly.
- The brightness reading uses a private macOS framework (DisplayServices). Without it, MetalHDR falls back to the **Mac brightness** slider.

## Ideas for later

- A keyboard shortcut to turn HDR on and off in full-screen games
- Control per browser tab or site
- Measured delay, and a low-delay mode

## Where things are

| Path | What it is |
|---|---|
| `native/screen/Sources/Engine.swift` | When capture starts and stops |
| `native/screen/Sources/Session.swift` | Capture, mask and overlay for one display |
| `native/screen/Sources/ScreenShaders.swift` | The GPU passes |
| `native/screen/Sources/Control.swift` | Command-line control, such as `MetalHDR --ctl '{"cmd":"status"}'` |
| `native/player/Sources/Settings.swift` | Settings and display readings, shared with the player |
