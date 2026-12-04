// Shared by the content script and the popup. One global profile.
//
// HDR controls follow NVIDIA RTX HDR's semantics (community-measured; NVIDIA
// doesn't document them):
//   Peak brightness  nits of SDR white after expansion (the brightest highlight)
//   Middle grey      nits of a 50% SDR signal. Default 50 => ~200 nit paper white
//   Contrast         decoding gamma: 0 => 2.0, +25 => 2.2, +50 => 2.4, -50 => 1.6
//   Saturation       0 = RTX default (slightly oversaturated), -25 = neutral
// macOS EDR is relative to the current SDR white, so nits are converted using
// the current SDR white: read live from macOS by the MetalHDR Helper
// ('brightnessAuto'), or from 'brightness' (where the user says the macOS
// slider is) on the chosen 'display'.
// The Chrome Web Store version has no nativeMessaging permission, so no Helper.
function metalHdrCanUseHelper() { return !!chrome.runtime.getManifest().permissions?.includes('nativeMessaging'); }

var METALHDR_DEFAULTS = Object.freeze({
  enabled: true,

  // RTX Video HDR
  hdr: true,
  peakNits: 1000,       // 400..1600 (XDR: 1000 sustained full-screen, 1600 peak)
  midGreyNits: 50,      // 10..100
  contrast: 0,          // -50..50
  saturation: 0,        // -50..50
  brightnessAuto: true, // extra: follow the real macOS brightness (needs the MetalHDR Helper)
  brightness: 60,       // extra: where the macOS brightness slider is, 0..100 % (manual / no helper)
  display: 'xdr',       // extra: key of METALHDR_DISPLAYS
  customSdrMax: 600,    // extra: SDR white at 100% brightness for display 'custom'
  colorfulHighlights: 35, // extra: 0 = expand by luminance only, 100 = by brightest channel
  wideColor: 30,        // extra: Rec.709 -> P3 gamut expansion of saturated colours, 0..100
  specularPop: 30,      // extra: push small bright details (glints, lights) toward peak, 0..100
  deband: true,         // extra

  // RTX Video Super Resolution: -1 = auto, 0 = off, 1-4 = quality
  vsr: -1,
  upscaler: 'neural',   // 'neural' (learned network, falls back to classic) | 'classic' (FSR 1-style)

  // view / debug
  view: 'normal',       // 'normal' | 'split' | 'edr-test'
  showHud: true,
  hideOriginal: true,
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

// Turn the user-facing HDR settings into shader parameters (all in EDR units,
// 1.0 = current SDR white).
//
// Curve (see shaders.js itm): out = w * L(y; P/w), an inverse extended
// Reinhard that is ~linear for small y and reaches exactly 'peak' at y = 1.
// 'w' (effective paper white) is solved so a 50% SDR signal lands exactly on
// the requested middle-grey nits.
function metalHdrCurveParams(s, live = null) {
  const gamma = 2.0 + (s.contrast / 25) * 0.2;
  const sdrWhite = metalHdrSdrWhiteNits(s, live);
  // Never ask for more than the panel can show (XDR: 1600 nits, and macOS's
  // EDR headroom limit when the helper reports it).
  const panelPeak = (METALHDR_DISPLAYS[s.display] ?? METALHDR_DISPLAYS.xdr).peakNits;
  const peakNits = panelPeak ? Math.min(s.peakNits, panelPeak) : s.peakNits;
  let peak = peakNits / sdrWhite;
  if (live && live.edrPotential > 1) peak = Math.min(peak, live.edrPotential);
  const mid = s.midGreyNits / sdrWhite;
  const yMid = Math.pow(0.5, gamma);
  const L = (y, P) => { const om = 1 - y; return (2 * y) / (Math.sqrt(om * om + (4 * y) / (P * P)) + om); };
  const f = (w) => w * L(yMid, Math.max(peak / w, 1.0001));
  let lo = 1e-4, hi = Math.max(peak, 1e-3);
  if (f(hi) <= mid) lo = hi;
  else for (let i = 0; i < 50; i++) { const m = (lo + hi) / 2; if (f(m) < mid) lo = m; else hi = m; }
  const w = lo;
  return {
    sdrWhite,                             // nits, for display
    peakNits: peak * sdrWhite,            // nits actually targeted (after the panel cap)
    gamma,
    paperWhite: w,                        // EDR value of SDR white before highlight expansion
    pRel: Math.max(peak / w, 1.0001),     // expansion ratio at SDR white
    peak,                                 // EDR cap
    saturation: 1 + (s.saturation + 25) / 150,
    colorMix: s.colorfulHighlights / 100,
  };
}
