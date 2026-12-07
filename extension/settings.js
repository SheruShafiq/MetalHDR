// Shared by the content script and the popup. One global profile.
//
// HDR controls mean the same as in the MetalHDR app (same look, see metalHdrLook):
//   Peak brightness  nits of the brightest highlight, at full screen brightness
//   Middle grey      nits of a 50% SDR grey, at full screen brightness (130 = as in SDR; 160 lifts greys a little)
//   Contrast         light against dark around middle grey; colours keep their hue
//   Saturation       colour strength in Oklab (hue kept); 0 = none extra
// macOS EDR is relative to the current SDR white, so nits are converted using
// the current SDR white: read live from macOS by the MetalHDR Helper
// ('brightnessAuto'), or from 'brightness' (where the user says the macOS
// slider is) on the chosen 'display'.
// The Chrome Web Store version has no nativeMessaging permission, so no Helper.
function metalHdrCanUseHelper() { return !!chrome.runtime.getManifest().permissions?.includes('nativeMessaging'); }

// Test hooks for local test pages; release packages set this to false.
var METALHDR_TEST_HOOKS = true;

var METALHDR_DEFAULTS = Object.freeze({
  enabled: true,

  // RTX Video HDR
  hdr: true,
  peakNits: 1600,       // 400..1600, at full screen brightness (scales with it, like the app)
  midGreyNits: 160,     // 10..200, at full screen brightness: 130 = greys as in SDR, 160 a little lifted
  contrast: 0,          // -50..50; 0 is already a little deeper than SDR
  saturation: 0,        // -50..50; 0 = no extra (Wide color and vibrance still apply)
  brightnessAuto: true, // extra: follow the real macOS brightness (needs the MetalHDR Helper)
  brightness: 60,       // extra: where the macOS brightness slider is, 0..100 % (manual / no helper)
  display: 'xdr',       // extra: key of METALHDR_DISPLAYS
  customSdrMax: 600,    // extra: SDR white at 100% brightness for display 'custom'
  colorfulHighlights: 25, // extra: 0 = expand by luminance only, 100 = by brightest channel
  wideColor: 40,        // extra: saturated colours reach into Display P3, 0..100
  specularPop: 30,      // extra: push small bright details (glints, lights) toward peak, 0..100
  deband: true,         // extra

  // RTX Video Super Resolution: -1 = auto, 0 = off, 1-4 = quality
  vsr: -1,
  upscaler: 'neural',   // 'neural' (learned network, falls back to classic) | 'classic' (FSR 1-style)

  // view / debug
  view: 'normal',       // 'normal' | 'split' | 'edr-test'
  showHud: true,
  hideOriginal: true,
  lookVersion: 3,       // settings from before 0.9.4's look are moved over once
});

// Per-quality VSR parameters. Higher levels clean compression artifacts harder
// and sharpen more after upscaling. Level 1 = upscale only, no cleanup.
// Neural upscaler (ArtCNN, see extension/models): 'model' is the network for
// the level, 'nnGain' scales the detail it adds (vs bilinear), 'nnDeblock' is
// the cleanup before it and 'nnSharpen' the (lighter) RCAS pass after it.
//   artcnn_c4f16     neutral luma doubler: crispest, also sharpens leftover blocking
//   artcnn_c4f16_dn  trained to denoise: cleaner, softer (RCAS restores some bite)
//   artcnn_c4f16_ds  trained to denoise and sharpen: cleanest edges, flatter texture
var METALHDR_VSR_LEVELS = Object.freeze([
  /* 0 */ { deblock: 0, sharpen: 0, model: null, nnGain: 0, nnDeblock: 0, nnSharpen: 0 },
  /* 1 */ { deblock: 0, sharpen: 0.25, model: 'artcnn_c4f16', nnGain: 0.85, nnDeblock: 0, nnSharpen: 0 },
  /* 2 */ { deblock: 0.012, sharpen: 0.4, model: 'artcnn_c4f16', nnGain: 1.0, nnDeblock: 0.01, nnSharpen: 0.1 },
  /* 3 */ { deblock: 0.022, sharpen: 0.55, model: 'artcnn_c4f16_dn', nnGain: 1.0, nnDeblock: 0.012, nnSharpen: 0.3 },
  /* 4 */ { deblock: 0.035, sharpen: 0.7, model: 'artcnn_c4f16_ds', nnGain: 1.0, nnDeblock: 0.02, nnSharpen: 0.15 },
]);

// SDR white (nits) at 100% brightness with automatic brightness off. Measured
// on an M5 Pro MacBook Pro: at 100%, macOS reports 2.67x EDR headroom on the
// 1600-nit panel => 600 nits. Apple specs give 500 for the 2021-22 models.
// peakNits: the panel's brightest HDR output; Peak brightness is capped to it.
var METALHDR_DISPLAYS = Object.freeze({
  xdr:     { label: 'MacBook Pro XDR (2023 or later)', sdrMax: 600, peakNits: 1600 },
  xdr2021: { label: 'MacBook Pro XDR (2021–2022)', sdrMax: 500, peakNits: 1600 },
  other:   { label: 'Other Mac display', sdrMax: 500, peakNits: null },
  custom:  { label: 'Custom…', sdrMax: null, peakNits: null },
});

// Current SDR white in nits.
// live: this display's entry from the MetalHDR Helper ({ brightness, linear,
// edrNow, edrPotential }) or null. 'linear' is macOS's own brightness as a
// fraction of the panel's brightest SDR white, so that's exact. Without the
// helper, the slider position is mapped perceptually: a 2.2 power between the
// panel's dimmest (~2 nits) and brightest SDR white (exact at 100%).
function metalHdrSdrWhiteNits(s, live = null) {
  const d = METALHDR_DISPLAYS[s.display] ?? METALHDR_DISPLAYS.xdr;
  const max = d.sdrMax ?? s.customSdrMax;
  const min = 2;
  if (s.brightnessAuto && live && Number.isFinite(live.linear)) return Math.max(min, max * live.linear);
  const b = Math.min(Math.max(s.brightness / 100, 0), 1);
  return min + (max - min) * Math.pow(b, 2.2);
}

// Pick the helper's entry for the display a window is on (frames are in
// points from the primary display's top-left, like window.screenX/Y).
function metalHdrLiveDisplay(live, win) {
  const ds = live && live.connected ? live.displays : null;
  if (!ds || !ds.length) return null;
  if (win) {
    const cx = win.screenX + win.outerWidth / 2, cy = win.screenY + win.outerHeight / 2;
    const hit = ds.find((d) => cx >= d.x && cx < d.x + d.w && cy >= d.y && cy < d.y + d.h);
    if (hit) return hit;
  }
  return ds.find((d) => d.builtin) ?? ds[0];
}

// Auto: lower-resolution sources are usually more compressed, so they get
// stronger cleanup.
function metalHdrVsrLevel(setting, srcHeight) {
  if (setting >= 0) return setting;
  if (srcHeight <= 480) return 4;
  if (srcHeight <= 720) return 3;
  if (srcHeight <= 1080) return 2;
  return 1;
}

// Upscaling kicks in when the picture is shown at least this much larger than
// the source (RTX VSR only does artifact reduction at ~1:1).
var METALHDR_UPSCALE_MIN = 1.1;
// The neural path runs from this ratio up (below it, 2x then downscaling is wasted work).
var METALHDR_NEURAL_MIN = 1.3;
// Sources up to this size use the neural path (ArtCNN C4F16 on an M5 Pro:
// ~1.7 ms at 480p, 3.5 ms at 720p, 7.6 ms at 1080p); larger ones use classic.
var METALHDR_NEURAL_MAX_PIXELS = 1920 * 1088;


// Settings saved before 0.9.4 used older meanings of the HDR sliders (Contrast crushed
// shadows, Colorful highlights and Wide color went neon). Move them to the new defaults once.
function metalHdrMigrate(stored) {
  if (stored.lookVersion === 3) return null;
  const d = METALHDR_DEFAULTS;
  return { lookVersion: 3, peakNits: d.peakNits, midGreyNits: d.midGreyNits, contrast: d.contrast, saturation: d.saturation,
           colorfulHighlights: d.colorfulHighlights, wideColor: d.wideColor, specularPop: d.specularPop };
}

// The shared look (native/player/Sources/Shaders.swift look(), Settings.swift makeLook()):
// parameters in EDR units (1.0 = current SDR white). The nits settings are what you get at
// full screen brightness and scale down with it, as in the app.
function metalHdrLook(s, live = null) {
  const d = METALHDR_DISPLAYS[s.display] ?? METALHDR_DISPLAYS.xdr;
  const full = d.sdrMax ?? s.customSdrMax;
  const sdrWhite = metalHdrSdrWhiteNits(s, live);
  const peakNits = d.peakNits ? Math.min(s.peakNits, d.peakNits) : s.peakNits;
  let peak = peakNits / full;
  if (live && live.edrPotential > 1) peak = Math.min(peak, live.edrPotential);
  const midGrey = s.midGreyNits / full;
  const srgbToLin = (v) => (v <= 0.04045 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4));
  const c = s.contrast, boost = 3.5;   // Contrast 0 keeps SDR's shadows; gentle both ways
  const gamma = 1 + c / (c > 0 ? 250 : 400);
  const x = srgbToLin(0.5), xb = Math.pow(x, boost);
  const paperWhite = Math.min(Math.max((midGrey - peak * xb) / (x - xb), 0.01), peak);
  return {
    sdrWhite,                        // nits, for display
    peakNits: peak * sdrWhite,       // nits actually targeted
    gamma, paperWhite, pRel: boost, peak,
    saturation: s.saturation >= 0 ? 1 + s.saturation / 200 : 1 + s.saturation / 50,
    colorMix: s.colorfulHighlights / 100 * 0.4,   // 100 is still a clear effect, not a neon glow
    wideColor: s.wideColor / 100 * 0.5,
    specPop: s.specularPop / 100,
    toe: 0.214 * Math.pow(0.0008 / 0.214, gamma),
    black: srgbToLin((2 / 255) * Math.max(c, 0) / 50),
    areaLimit: 0.55,
  };
}
