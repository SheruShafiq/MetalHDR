# Browser extension, Helper and Player

Experimental extras, built from source. Most people want the [MetalHDR menu bar app](../README.md).

The extension adds SDR-to-HDR and super resolution to video on any website in Chrome on Apple silicon
Macs with XDR displays, and includes a player for local video files. It works on the **decoded video frame at source
resolution**, before the browser scales it to the window:

```
<video> --(requestVideoFrameCallback)--> importExternalTexture (zero-copy, source res)
  1. CLEAN    source res   deblock (VSR level) + deband (HDR)          -> rgba16float
  1b. LUM     1/16 res     local brightness map (Specular pop only)    -> r16float
  2a. NEURAL  source res   ArtCNN luma doubler (7 conv passes) -> 2x   -> rgba16float   (if enlarged >= 1.3x)
  2. UPSCALE  output res   edge-directed Lanczos-2 to the final size   -> rgba16float   (if enlarged >= 1.1x)
  3. FINAL    output res   RCAS-style sharpen + inverse tone map       -> rgba16float Display P3 canvas,
                           + specular pop + wide color                    toneMapping: 'extended'
  --> EDR headroom on the XDR panel (values > 1.0 = brighter than SDR white)
```

## Status: phase 1 (hand-written HDR, neural + classic VSR) + local player

- `extension/`: Manifest V3 Chrome extension.
  - `shaders.js`: the three WGSL passes.
    - **HDR**: inverse extended-Reinhard curve. Shadows and midtones stay near-linear, and highlights rise smoothly to exactly *Peak* at SDR white. The curve is driven by a luminance/max-RGB mix, so saturated highlights expand too; hue is preserved.
    - **VSR (classic)**: edge-directed anisotropic upscaler (the same family as AMD FSR1 EASU, written from the published algorithm), then contrast-adaptive sharpening that can't overshoot.
    - **VSR (neural)**: `MetalHdrNet`, a small WebGPU convolutional-network runner (one render pass per layer, weights compiled into the shader, half-precision math where the GPU supports it). It runs [ArtCNN](https://github.com/Artoriuz/ArtCNN) (MIT), the network that tops mpv's real-time upscaler comparisons, on the luma channel at source resolution; colour comes from the source.
  - `models/`: ArtCNN C4F16 weights in three trainings, converted by `tools/artcnn2json.py` from the project's mpv shaders. VSR 1–2 use the neutral one, 3 the denoising one (DN), 4 denoise + sharpen (DS).
  - `content.js`: finds `<video>` elements, overlays the canvas, runs the passes per presented frame, and passes PQ/HLG sources through untouched. It also shows the stats HUD.
  - `settings.js`: defaults, the brightness-slider → nits mapping, and the per-level VSR parameters.
  - `popup.*`: one global profile.
  - `player.*`: the MetalHDR Player for local files (see below).
- `test/`: headless tests (`node test/run.mjs`). They read back the real fp16 canvas values from the GPU to check the HDR curve, and compare detail levels to check VSR. `node test/nn.mjs [--bench]` checks the WebGPU network runner (including the real ArtCNN models) against a CPU implementation and times it.

## Settings

The HDR controls follow NVIDIA RTX HDR's semantics. NVIDIA doesn't document these; they're community-measured.

| Setting | What it does |
|---|---|
| Peak brightness (nits) | Where SDR white ends up after expansion: the brightest highlight. Default 1000 |
| Middle grey (nits) | Brightness of a 50% video signal. Default 50 (≈200-nit paper white) |
| Contrast | Decoding gamma: 0 = 2.0, +25 ≈ 2.2, +50 = 2.4, −50 = 1.6. Pivots around middle grey |
| Saturation | 0 = RTX default (slightly oversaturated), −25 = neutral |
| *Extra:* Follow macOS brightness | With the MetalHDR Helper installed (on by default), the real brightness is read from macOS and the slider below is ignored |
| *Extra:* Mac brightness | Set it to where your Mac's brightness slider is (without the helper). macOS HDR is relative to the current SDR white, so this converts nits into EDR. Default 60% |
| *Extra:* Display | Which panel the slider refers to: what SDR white is at 100%. MacBook Pro XDR 2023+ = 600 nits (measured: at 100%, macOS reports 2.67× headroom on the 1600-nit panel), 2021–22 = 500, or Custom |
| *Extra:* Colorful highlights | How much saturated lights (neon, fire) expand, not just white ones |
| *Extra:* Wide color | Moves already-vivid colours out from Rec.709 toward the panel's P3 primaries. Weighted by saturation², so greys and pastels stay exact; skin tones are protected. Default 30 |
| *Extra:* Specular pop | Details much brighter than their surroundings (glints, reflections, lamps) are pushed further toward Peak. Large bright areas (sky, walls) are left alone. Default 30 |
| *Extra:* Deband | Smooths 8-bit gradient steps before they're stretched into HDR |
| Super Resolution | Auto, Off, or 1–4. Higher levels clean compression artifacts harder and sharpen more. Auto picks by source resolution (≤480p → 4, 720p → 3, 1080p → 2, else 1). Upscaling runs only when the video is shown ≥1.1× larger; otherwise only the cleanup runs (as with RTX VSR) |
| *Extra:* Upscaler | Neural (ArtCNN, default) or Classic (FSR 1-style). Neural runs for sources up to 1080p shown ≥1.3× larger; other cases use Classic. Cost on an M5 Pro: ~1.7 ms per frame at 480p, 3.5 ms at 720p, 7.6 ms at 1080p |
| View | Normal, Split (left half = untouched original), EDR test patches |

Chrome shows BT.709-tagged video (i.e. YouTube) through the BT.709 inverse OETF, so a 50% signal displays at ~55%. The HDR path undoes that to work on the raw signal like RTX does. HDR-off and the split-view original keep Chrome's normal look.

The classic upscaler and the sharpener follow AMD FSR 1 (EASU + RCAS); the neural upscaler runs ArtCNN's weights. See [THIRD_PARTY_NOTICES.md](../THIRD_PARTY_NOTICES.md).

ArtCNN was trained on clean images (anime), not on video compression, so it reconstructs edges and lines very well but doesn't remove blocking by itself; MetalHDR's deblock pass runs before it, and levels 3–4 use the denoising trainings. Tested on a downscaled, H.264-compressed photo it beats bicubic by 0.1–0.45 dB PSNR, and on text and line art the difference is clearly visible.

Without the helper, the brightness slider maps to nits with a perceptual 2.2 power curve: exact at 100%, approximate in between. With the helper, SDR white = 600 nits × macOS's linear brightness, read twice a second, and Peak is capped to the panel's 1600 nits.

Alt+Shift+H toggles everything on/off.

## MetalHDR Player (local files)

Click **Open a video file…** in the popup, then drop a file onto the page (or click to choose). Add an `.srt`/`.vtt` file for subtitles. Several videos at once become a playlist.

- On its own it plays what Chrome decodes: H.264, HEVC (incl. HDR10, passed to native HDR), VP9 and AV1, in MP4/MOV/WebM and most MKVs, with AAC, MP3, Opus or FLAC audio.
- With the MetalHDR Helper it also plays what VLC does: AC-3/E-AC-3/DTS/TrueHD audio (converted losslessly to FLAC), MPEG-2/VC-1/MPEG-4/… video (converted to HEVC on the Media Engine), AVI and other containers, the default audio track when it isn't the first, and switching between audio tracks. Video Chrome can decode is copied untouched.
- Remembers where you stopped in each file.
- Keys: Space/K play, ←/→ 5 s, J/L 10 s, `,`/`.` frame step, ↑/↓ volume, M mute, F full screen, C subtitles, S split compare, N/P next/previous, 0–9 jump.
- Subtitles are drawn above the HDR canvas at SDR white, like a real HDR player.

## MetalHDR Helper (native, optional)

A small Swift app in `native/` that the extension talks to through Chrome native messaging. It adds:

- **Automatic brightness:** reads the real display brightness and EDR headroom from macOS, so HDR follows the brightness keys, and caps Peak at what the panel can show.
- **ffmpeg playback:** files Chrome can't play are streamed through ffmpeg (from 127.0.0.1, protected by a random token) into the player. The player switches over by itself when you drop such a file (it finds it on disk with Spotlight).
- **Open With MetalHDR Helper** in Finder (right-click a video → Open With). It opens the file in the player in Chrome. Chrome starts the helper when the extension needs it, so it doesn't need to run at login; opened on its own, it just says what it is.

Install (needs the Xcode command-line tools and `brew install ffmpeg`):

```bash
native/install.sh
```

It builds `/Applications/MetalHDR Helper.app` (and, on macOS 26, `/Applications/MetalHDR Player.app`; `~/Applications` if `/Applications` isn't writable), registers it with Launch Services (for Open With) and writes `com.metalhdr.helper.json` into Chrome's `NativeMessagingHosts` folder for the extension loaded from `extension/`. If you loaded the extension from somewhere else, pass its ID: `native/install.sh <extension-id>`. Then reload the extension in `chrome://extensions`. The popup then shows "MetalHDR Helper … connected". `native/uninstall.sh` removes all of it. Logs: `~/Library/Logs/MetalHDR/helper.log`.

## MetalHDR Player app (native, macOS 26+)

`/Applications/MetalHDR Player.app` is a native Metal video player (in `native/player/`). It runs the extension's pipeline, ported from WGSL to Metal: deblock, deband, FSR-style upscale, sharpen, then SDR→HDR with the same curve. It draws into an EDR `CAMetalLayer` (linear extended Display P3), so highlights go above SDR white without a browser in between.

- Opens anything: AVFoundation decodes on the Media Engine. Files it can't open (MKV, AVI, DTS, MPEG-2, …) are converted once with ffmpeg first, and the window shows progress. Video Apple decodes and AC-3/E-AC-3/AAC audio are copied; the rest becomes HEVC / lossless ALAC. Copies are cached in `~/Library/Caches/com.metalhdr.player` (the last 3).
- **Picture** (H): for HDR10, HLG and Dolby Vision films, choose the video's own HDR (shown by macOS, the default), MetalHDR or SDR, also while playing. For MetalHDR, the 10-bit HDR signal is first brought to what an SDR version would look like (100-nit white, highlights rolled off) and then expanded like any SDR video. Split compare (S) shows the video's own HDR on the left and MetalHDR on the right. Dolby Vision profile 5 has no HDR10 base, so only macOS can show it, and only when the file is labelled as Dolby Vision: files that call it plain HEVC, and MKVs, are copied with the right label first (needs ffmpeg). The timeline preview has no picture for these films.
- **Subtitles** (C): every SRT, ASS, WebVTT, MP4 text and Blu-ray (PGS) track in the file, plus `.srt`, `.vtt`, `.ass` and `.sup` files: found beside the video (or in `Subs`), dropped on the window, or added from the menu. Size, height, brightness, outline or box, and timing (G / ⇧G) can be changed. ASS keeps its placement and colours, not its animations. DVD and DVB picture subtitles aren't supported.
- **Audio** (A): tracks by language, name and format. The player remembers the audio and subtitle languages you chose.
- Chapters, speed (0.25–3×), zoom and aspect ratio, repeat, jump to time, stay on top, and a preview picture over the timeline. Right-click the video for everything.
- Open with **File ▸ Open**, by dropping files on the window, or with Finder's **Open With ▸ MetalHDR Player**. Several files make a playlist. It remembers where you stopped.
- Settings are in a panel (⌘,) with the popup's controls and the subtitles' look. **Follow macOS brightness** reads the real SDR white from the display, like the helper does.
- Keys: Space play, ←/→ 5 s, J/L 10 s, `,`/`.` frame step, ↑/↓ volume, M mute, F full screen, N/P next/previous file, 0–9 jump to 0–90 %, ⇧←/⇧→ chapters, `[`/`]` speed, T jump to time, C subtitles, A audio track, G/⇧G subtitles later/sooner, Z zoom, H picture, S split compare, V super-resolution level, U upscaler, I stats overlay. U cycles Neural / Classic / Apple.

**Upscalers.** Three are available; Neural is the default, as in the extension:

- **Neural (ArtCNN):** the extension's networks, converted to Core ML. The model follows the quality level: C4F16 at 1–2, DN (denoise) at 3, DS (denoise + sharpen) at 4. It doubles the luma; colour comes from a Catmull-Rom 2× of the cleaned frame, and the result is then scaled to the window. It runs from 1.3× up, on sources up to 1920×1088; outside that range, or while a model loads (30–200 ms the first time), Classic is used.
  - **Where it runs:** on the Neural Engine by default. You can switch it to the GPU in Settings → "Network runs on". On an M5 Pro both run it at about the same speed, because the M5's GPU has its own neural accelerators. The Neural Engine leaves the GPU free and is the more power-efficient choice.

    | Source | Neural Engine | GPU |
    |---|---|---|
    | 640×360 | 1.3 ms | 1.2 ms |
    | 1280×720 | 3.6 ms | 3.3 ms |
    | 1920×1088 | 8.8 ms | 7.5 ms |

  - **Sizes:** the Neural Engine only runs fixed sizes; a flexible-size model ran on the CPU at 21 ms for 720p. So each model has one function per common size (360p, 480p, 540p, 720p, 1920×816/872, 1440×1080, 1080p, …), and other sizes are padded up to the nearest one.
  - **Fidelity** (2× from a compressed 360p/540p H.264, luma PSNR vs the original): photo +0.4 to +0.6 dB over Classic, text +0.8 to +3.9 dB. Colour matches Classic.
  - **Regenerating the models:** run `native/player/tools/make_coreml.py`, which needs `coremltools`. Create the environment first: `uv venv -p 3.12 native/player/tools/.venv && uv pip install -p native/player/tools/.venv/bin/python coremltools`. The generated `.mlpackage` files are in `native/player/models/`, and `build.sh` compiles them into the app.
- **Classic:** FSR 1-style, the fallback.
- **Apple (VideoToolbox):** macOS 26's `VTLowLatencySuperResolutionScaler`, which only upscales the brightness here. Measured against Classic:
  - **Brightness detail:** about equal on photos (−0.4 to −0.6 dB), +0.04 dB on text.
  - **Its own colour:** −1.2 to −1.6 dB. It washes colours out, puts colour fringes on black-and-white text, and shifts saturated colours (pure red comes out as (204,15,9)). Even its brightness darkens strong yellow.
  - **Limits:** sources up to 1280 px wide at 1.5×, 960 at 2× and 480 at 4×, so 1080p never uses it.
  - **Apple's HQ scaler** (`VTSuperResolutionScaler`): 4× only, about 38 ms per frame, and no sharper.

Build without installing: `native/player/build.sh`. Tests: `node test/native-player.mjs` (headless: curve parity with the extension, offscreen renders, playback of every test file, subtitles and tracks, upscaler PSNR including Neural vs Classic); add `curve`, `render`, `play`, `tracks` or `fidelity` to run one part. The Dolby Vision profile 5 check needs a real film: `METALHDR_TEST_DV5=<film>`, and `METALHDR_TEST_DV5_AT=<seconds>` for a scene that isn't blue. `--ui-shot` draws the player's window to a PNG without opening it (see `UIShot.swift`).

## Try it in Chrome

1. Open `chrome://extensions` and turn on **Developer mode**.
2. Click **Load unpacked** and choose the `extension/` folder. After pulling changes, click the extension's reload icon.
3. Play a video on any website. The stats overlay in the top-left shows what's running.

## Known limits

- DRM video (Netflix, Disney+, YouTube paid movies) can't be read by any extension. That's by design of Widevine, and this project doesn't try to get around it.
- Videos smaller than 160×90 are skipped, and so are videos from another site that the page itself isn't allowed to read (no CORS); those show as normal. Videos inside web components (open shadow roots) are found within a few seconds.
- A `<video>` put into full screen by itself (rather than its container) is composited by Chrome directly, so it shows without processing.
- HDR (PQ/HLG) videos are passed through to Chrome's native HDR path. VSR doesn't apply to them yet.
- Without the helper, Chrome doesn't expose the panel's brightness, so it's set by hand. Values above the headroom clip.
- Seeking a file that plays through the helper restarts ffmpeg (about a quarter of a second); converting HEVC is done by the Media Engine and is lighter than the decode itself.
- Headless Chrome, and tabs driven by browser automation, render video at reduced, erratic frame rates. Smoothness can only be judged in a normal tab.

## Roadmap

- **Native player:** progressive conversion (start playing while ffmpeg converts), and running the network ahead of display (it currently blocks the frame for 1–9 ms).
- **Phase 2:** fine-tune the ArtCNN architecture (or train an HDR network) on compressed video, so the network also removes YouTube's artifacts; `MetalHdrNet` already runs any network of that shape from a JSON file.
