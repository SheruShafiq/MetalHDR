# Changelog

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
