<div align="center">

<img src="native/screen/icon/icon.png" width="160" alt="MetalHDR icon: a sun, grey on the left half and glowing on the right">

# MetalHDR

**Turns SDR games, videos and apps into HDR on your Mac.**

[**Download**](../../releases/latest) · [Guide](docs/guide.md) · [How it works](docs/how-it-works.md) · [Changelog](CHANGELOG.md)

<a href="https://cdn.jsdelivr.net/gh/SheruShafiq/MetalHDR@810ca2f/docs/images/comparison-hdr.mp4"><img src="docs/images/comparison.webp" width="900" alt="The same film scenes side by side: plain SDR on the left, MetalHDR on the right, with a moving divider"></a>

This preview is simulated for SDR screens. [**Watch it in real HDR**](https://cdn.jsdelivr.net/gh/SheruShafiq/MetalHDR@810ca2f/docs/images/comparison-hdr.mp4) on an HDR display.<br>
<sub>Film: <a href="https://studio.blender.org/films/charge/">CHARGE</a>, (CC) Blender Foundation, <a href="https://creativecommons.org/licenses/by/4.0/">CC BY 4.0</a>. HDR processing added.</sub>

</div>

Most games and videos on the Mac use a fraction of what an XDR display can show. MetalHDR expands their highlights and colours into real HDR, live, for the apps you choose. The idea comes from NVIDIA's RTX HDR on Windows.

- **Works with ordinary apps:** games, browser games, video in any tab, video players. The app doesn't need to support HDR.
- **Per app:** turn it on only where you want it, with separate settings for each app.
- **Leaves real HDR alone:** HDR video and photos show through untouched.
- **Follows your brightness:** dim the screen and the HDR picture dims with it.
- **Private:** MetalHDR saves nothing from your screen and makes no network connections. [Privacy policy](docs/privacy.md)

<div align="center">
<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/images/settings-dark.png">
  <img src="docs/images/settings-light.png" width="460" alt="MetalHDR's settings window, with sliders for brightness, contrast and colour">
</picture>
</div>

## What you need

- A Mac with Apple silicon and macOS 15 or later
- An HDR display. The XDR display in a 14- or 16-inch MacBook Pro is what MetalHDR is made for.

This is a beta. It has been tested on one Mac so far: a 16-inch MacBook Pro with M5 Pro. [Reports from other Macs](../../issues) are very welcome.

## Install

1. [Download the latest version](../../releases/latest), open it and drag **MetalHDR** into **Applications**.
2. Open MetalHDR. If macOS says it can't check the app, click **Done**, then go to **System Settings → Privacy & Security** and click **Open Anyway**.
3. Allow **Screen Recording** when asked. MetalHDR needs to see an app's picture to brighten it.

## Use it

1. Bring a game or app to the front.
2. Click the sun in the menu bar and choose **HDR for “your app”**.

To adjust the picture, choose **Settings…** in the same menu. The [guide](docs/guide.md) explains each slider and covers common problems.

## Good to know

- Protected video (Netflix, Apple TV+) appears black. Leave HDR off for those apps.
- Screenshots and screen sharing can include the HDR effect.
- MetalHDR adds about two screen refreshes of delay (around 17 ms at 120 Hz). You'll notice it in fast games such as fighting and competitive shooters. The experimental Zero Delay mode (see the [guide](docs/guide.md#games)) is built to avoid it in full-screen games.
- MetalHDR doesn't modify games or read their memory. Anti-cheat systems set their own rules about overlays, though, so check before playing online.

## Build it yourself

You only need Apple's command line tools (`xcode-select --install`):

```bash
native/screen/build.sh
```

See [CONTRIBUTING.md](CONTRIBUTING.md). There's also an experimental [Chrome extension and video player](docs/extension-and-player.md); the extension is available as a zip with [the latest release](../../releases/latest).

## Licence

[MIT](LICENSE). Includes work based on AMD FSR 1 and ArtCNN; see [third-party notices](THIRD_PARTY_NOTICES.md).

MetalHDR is an independent project, not affiliated with or endorsed by Apple or NVIDIA. Metal is a trademark of Apple Inc. RTX is a trademark of NVIDIA Corporation.
