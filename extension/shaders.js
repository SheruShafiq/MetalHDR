// WGSL for the MetalHDR frame pipeline. Three passes per video frame:
//
//   1. CLEAN   (source resolution)  external video frame -> rgba16float
//              VSR artifact reduction (edge-preserving deblock) + HDR debanding.
//              Output is the video's raw gamma signal (see 'raw' below) with
//              sub-8-bit precision.
//   2. UPSCALE (output resolution)  only when the picture is shown larger than
//              the source. Edge-directed anisotropic Lanczos-2 upscaler
//              following AMD FSR 1 EASU (MIT, see THIRD_PARTY_NOTICES.md).
//   3. FINAL   (output resolution)  contrast-adaptive sharpening (FSR 1 RCAS) on
//              the upscaled image, then inverse tone mapping (SDR -> HDR), and
//              writes extended-sRGB values to an rgba16float canvas whose
//              toneMapping is 'extended' (1.0 = SDR white, >1.0 = EDR headroom).

var METALHDR_WGSL_COMMON = /* wgsl */ `
struct VsOut { @builtin(position) pos: vec4f };

@vertex
fn vs(@builtin(vertex_index) i: u32) -> VsOut {
  var p = array<vec2f, 3>(vec2f(-1.0, -1.0), vec2f(3.0, -1.0), vec2f(-1.0, 3.0));
  var o: VsOut;
  o.pos = vec4f(p[i], 0.0, 1.0);
  return o;
}
`;

// Transfer functions. Chrome hands BT.709-tagged frames over re-encoded as sRGB
// (BT.709 inverse OETF to linear, then the sRGB curve), so a 50% signal reads
// as ~55%. The pipeline undoes that once in CLEAN and works on the raw signal
// (what the file contains, and what RTX HDR and upscaling networks expect).
var METALHDR_WGSL_TRANSFER = /* wgsl */ `
fn srgbToLinear(c: vec3f) -> vec3f {
  return select(pow((c + 0.055) / 1.055, vec3f(2.4)), c / 12.92, c <= vec3f(0.04045));
}
fn bt709Oetf(l: vec3f) -> vec3f {
  return select(1.099 * pow(l, vec3f(0.45)) - 0.099, 4.5 * l, l < vec3f(0.018));
}
fn bt709InvOetf(v: vec3f) -> vec3f {
  return select(pow((v + 0.099) / 1.099, vec3f(1.0 / 0.45)), v / 4.5, v < vec3f(0.081));
}
`;

// ---------------------------------------------------------------- pass 1
var METALHDR_WGSL_CLEAN = METALHDR_WGSL_COMMON + METALHDR_WGSL_TRANSFER + /* wgsl */ `
struct CleanU {
  srcSize: vec2f,
  deblock: f32,       // bilateral range sigma in gamma-luma units; 0 = off
  deband: f32,        // 1 = on
  debandThr: f32,     // max deviation (gamma units) still treated as a smooth gradient
  debandRadius: f32,  // source pixels
  raw: f32,           // 1 = convert Chrome's sRGB re-encoding back to the raw BT.709 signal
  _pad: f32,
};

@group(0) @binding(0) var src: texture_external;
@group(0) @binding(1) var<uniform> cu: CleanU;

fn ld(p: vec2i) -> vec3f {
  let q = clamp(p, vec2i(0), vec2i(cu.srcSize) - vec2i(1));
  let c = textureLoad(src, q).rgb;
  if (cu.raw > 0.5) { return clamp(bt709Oetf(srgbToLinear(c)), vec3f(0.0), vec3f(1.0)); }
  return c;
}

fn luma(c: vec3f) -> f32 { return dot(c, vec3f(0.2126, 0.7152, 0.0722)); }

fn pcg(v: u32) -> u32 {
  let s = v * 747796405u + 2891336453u;
  let w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
  return (w >> 22u) ^ w;
}
fn rand(p: vec2u, salt: u32) -> f32 {
  return f32(pcg(p.x + pcg(p.y + pcg(salt)))) / 4294967295.0;
}

@fragment
fn fs(in: VsOut) -> @location(0) vec4f {
  let p = vec2i(in.pos.xy);
  let c = ld(p);
  var col = c;

  // Deblock / de-ring: 3x3 bilateral. Spatial gaussian (sigma 1), range kernel
  // on luma difference, so compression noise and block edges (small steps)
  // are smoothed while real edges (big steps) are kept.
  if (cu.deblock > 0.0) {
    let lc = luma(c);
    let k = 1.0 / (2.0 * cu.deblock * cu.deblock);
    var acc = vec3f(0.0);
    var wsum = 0.0;
    for (var j = -1; j <= 1; j++) {
      for (var i = -1; i <= 1; i++) {
        let s = ld(p + vec2i(i, j));
        let d = luma(s) - lc;
        let n = abs(i) + abs(j);
        let ws = select(select(0.3679, 0.6065, n == 1), 1.0, n == 0);
        let w = ws * exp(-d * d * k);
        acc += s * w;
        wsum += w;
      }
    }
    col = acc / wsum;
  }

  // Deband: SDR's 8-bit steps become visible bands once highlights are
  // stretched into HDR. Compare against 4 samples on a random cross; if they
  // are all within a few code values this is a smooth gradient, so replace
  // the pixel with the local average (which carries the sub-8-bit value).
  if (cu.deband > 0.0) {
    let pu = vec2u(p);
    let a = rand(pu, 1u) * 6.2831853;
    let r = cu.debandRadius * (0.5 + 0.5 * rand(pu, 2u));
    let o1 = vec2i(round(vec2f(cos(a), sin(a)) * r));
    let o2 = vec2i(-o1.y, o1.x);
    let s1 = ld(p + o1);
    let s2 = ld(p - o1);
    let s3 = ld(p + o2);
    let s4 = ld(p - o2);
    let dv = max(max(abs(s1 - col), abs(s2 - col)), max(abs(s3 - col), abs(s4 - col)));
    let m = max(dv.r, max(dv.g, dv.b));
    let t = 1.0 - smoothstep(cu.debandThr * 0.5, cu.debandThr, m);
    let avg = (s1 + s2 + s3 + s4 + col) * 0.2;
    col = mix(col, avg, t);
  }

  return vec4f(col, 1.0);
}
`;

// ---------------------------------------------------------------- pass 1b
// Local brightness map at 1/16 resolution (each texel = mean linear luminance
// of a 16x16 source block, 4x4 point samples). Used by Specular pop to tell a
// small bright detail (much brighter than its surroundings) from a large
// bright area (about as bright as its surroundings).
var METALHDR_WGSL_LUM = METALHDR_WGSL_COMMON + METALHDR_WGSL_TRANSFER + /* wgsl */ `
struct LumU { srcSize: vec2f, raw: f32, _pad: f32 };

@group(0) @binding(0) var tex: texture_2d<f32>;
@group(0) @binding(1) var<uniform> lu: LumU;

fn toLin(c: vec3f) -> vec3f {
  if (lu.raw > 0.5) { return bt709InvOetf(c); }
  return srgbToLinear(c);
}

@fragment
fn fs(in: VsOut) -> @location(0) vec4f {
  let base = vec2i(in.pos.xy) * 16;
  var acc = 0.0;
  for (var j = 0; j < 4; j++) {
    for (var i = 0; i < 4; i++) {
      let q = clamp(base + vec2i(i * 4 + 2, j * 4 + 2), vec2i(0), vec2i(lu.srcSize) - vec2i(1));
      acc += dot(toLin(textureLoad(tex, q, 0).rgb), vec3f(0.2126, 0.7152, 0.0722));
    }
  }
  return vec4f(acc / 16.0, 0.0, 0.0, 1.0);
}
`;

// ---------------------------------------------------------------- pass 2
var METALHDR_WGSL_UPSCALE = METALHDR_WGSL_COMMON + /* wgsl */ `
struct UpU { srcSize: vec2f, dstSize: vec2f };

@group(0) @binding(0) var tex: texture_2d<f32>;
@group(0) @binding(1) var<uniform> uu: UpU;

fn L(p: vec2i) -> vec3f {
  let q = clamp(p, vec2i(0), vec2i(uu.srcSize) - vec2i(1));
  return textureLoad(tex, q, 0).rgb;
}
fn lumaE(c: vec3f) -> f32 { return c.b * 0.5 + (c.r * 0.5 + c.g); }

@fragment
fn fs(in: VsOut) -> @location(0) vec4f {
  // Source position in texel space (texel centers at integers).
  let pp = in.pos.xy * (uu.srcSize / uu.dstSize) - vec2f(0.5);
  let fp = floor(pp);
  let f = pp - fp;
  let base = vec2i(fp);

  // 4x4 neighbourhood, index = j*4 + i, texel = base + (i-1, j-1).
  var c: array<vec3f, 16>;
  var l: array<f32, 16>;
  for (var j = 0; j < 4; j++) {
    for (var i = 0; i < 4; i++) {
      let s = L(base + vec2i(i - 1, j - 1));
      c[j * 4 + i] = s;
      l[j * 4 + i] = lumaE(s);
    }
  }

  // Edge direction and strength from the 4 centre texels, bilinearly weighted.
  var dir = vec2f(0.0);
  var len = 0.0;
  for (var k = 0; k < 4; k++) {
    let i = 1 + (k & 1);
    let j = 1 + (k >> 1u);
    let w = select(1.0 - f.x, f.x, i == 2) * select(1.0 - f.y, f.y, j == 2);
    let lc = l[j * 4 + i];
    let lw = l[j * 4 + i - 1];
    let le = l[j * 4 + i + 1];
    let ln = l[(j - 1) * 4 + i];
    let ls = l[(j + 1) * 4 + i];

    let dx = le - lw;
    var lenX = max(abs(le - lc), abs(lc - lw));
    lenX = clamp(abs(dx) / max(lenX, 1e-5), 0.0, 1.0);
    dir.x += dx * w;
    len += lenX * lenX * w;

    let dy = ls - ln;
    var lenY = max(abs(ls - lc), abs(lc - ln));
    lenY = clamp(abs(dy) / max(lenY, 1e-5), 0.0, 1.0);
    dir.y += dy * w;
    len += lenY * lenY * w;
  }
  let r2 = dot(dir, dir);
  if (r2 < 1.0 / 32768.0) { dir = vec2f(1.0, 0.0); } else { dir = dir * inverseSqrt(r2); }
  len = len * 0.5;
  len = len * len;

  // Anisotropic kernel: narrow across the edge, stretched (up to 2x) along it.
  let stretch = 1.0 / max(abs(dir.x), abs(dir.y));          // 1 axis-aligned .. sqrt2 diagonal
  let len2 = vec2f(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
  let lob = 0.5 + ((0.25 - 0.04) - 0.5) * len;               // negative-lobe strength
  let clp = 1.0 / lob;

  var acc = vec3f(0.0);
  var aw = 0.0;
  for (var j = 0; j < 4; j++) {
    for (var i = 0; i < 4; i++) {
      if ((i == 0 || i == 3) && (j == 0 || j == 3)) { continue; } // 12-tap footprint
      let off = vec2f(f32(i - 1), f32(j - 1)) - f;
      let v = vec2f(dot(off, dir), dot(off, vec2f(-dir.y, dir.x))) * len2;
      let d2 = min(dot(v, v), clp);
      // Polynomial approximation of a windowed Lanczos-2.
      var wb = 0.4 * d2 - 1.0;
      var wa = lob * d2 - 1.0;
      wb = 1.5625 * wb * wb - 0.5625;
      let w = wb * wa * wa;
      acc += c[j * 4 + i] * w;
      aw += w;
    }
  }
  // De-ring: never overshoot the 2x2 texels around the sample point.
  let mn = min(min(c[5], c[6]), min(c[9], c[10]));
  let mx = max(max(c[5], c[6]), max(c[9], c[10]));
  let col = clamp(acc / max(aw, 1e-4), mn, mx);
  return vec4f(col, 1.0);
}
`;

// ---------------------------------------------------------------- pass 3
var METALHDR_WGSL_FINAL = METALHDR_WGSL_COMMON + METALHDR_WGSL_TRANSFER + /* wgsl */ `
struct FinalU {
  outSize: vec2f,
  upscaled: u32,     // 1 = read pass-2 texture (+ sharpen), 0 = sample pass-1 texture
  view: u32,         // 0 normal, 1 split (left = untouched original), 2 EDR test strip
  sharpen: f32,      // 0..1 RCAS strength
  hdr: u32,          // 1 = inverse tone map
  // The shared look (settings.js metalHdrLook), then:
  gamma: f32, paperWhite: f32, pRel: f32, peak: f32, saturation: f32, colorMix: f32,
  undo709: u32,      // 1 = source is BT.709/601-tagged: pipeline values are the raw signal
  wideColor: f32, specPop: f32, toe: f32, black: f32, areaLimit: f32,
  _p0: u32,
};

@group(0) @binding(0) var samp: sampler;
@group(0) @binding(1) var src: texture_external;
@group(0) @binding(2) var cleanTex: texture_2d<f32>;
@group(0) @binding(3) var upTex: texture_2d<f32>;
@group(0) @binding(4) var<uniform> fu: FinalU;
@group(0) @binding(5) var lumTex: texture_2d<f32>;

// The canvas is Display P3. Rec.709/sRGB linear -> P3 linear (exact, same colour).
fn toP3(c: vec3f) -> vec3f {
  let m = mat3x3f(
    vec3f(0.8224621, 0.0331941, 0.0170827),
    vec3f(0.1775380, 0.9668058, 0.0723974),
    vec3f(0.0, 0.0, 0.9105199));
  return m * c;
}

fn linearToSrgb(c: vec3f) -> vec3f {
  let a = abs(c);
  let e = select(1.055 * pow(a, vec3f(1.0 / 2.4)) - 0.055, a * 12.92, a <= vec3f(0.0031308));
  return sign(c) * e;
}
fn luma709(c: vec3f) -> f32 { return dot(c, vec3f(0.2126, 0.7152, 0.0722)); }

// Display-linear light of a pipeline value: CLEAN stored the raw BT.709 signal
// for BT.709 sources (decode like Chrome does), else Chrome's sRGB values.
fn toDisplayLinear(c: vec3f) -> vec3f {
  if (fu.undo709 == 1u) { return bt709InvOetf(c); }
  return srgbToLinear(c);
}

fn U(p: vec2i) -> vec3f {
  let q = clamp(p, vec2i(0), vec2i(fu.outSize) - vec2i(1));
  return textureLoad(upTex, q, 0).rgb;
}

// Robust contrast-adaptive sharpening: the sharpening lobe is limited so the
// result can't leave the [0,1] range of its 4 neighbours (no halos/clipping).
fn sharpen(p: vec2i) -> vec3f {
  let e = U(p);
  if (fu.sharpen <= 0.0) { return e; }
  let b = U(p + vec2i(0, -1));
  let d = U(p + vec2i(-1, 0));
  let f = U(p + vec2i(1, 0));
  let h = U(p + vec2i(0, 1));
  let mn4 = min(min(b, d), min(f, h));
  let mx4 = max(max(b, d), max(f, h));
  let hitMin = min(mn4, e) / (4.0 * mx4 + 1e-5);
  let hitMax = (1.0 - max(mx4, e)) / (4.0 * mn4 - 4.0 - 1e-5);
  let lobeRGB = max(-hitMin, hitMax);
  let lobe = max(-0.1875, min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * fu.sharpen;
  return (lobe * (b + d + f + h) + e) / (4.0 * lobe + 1.0);
}

// The shared look: a port of look() in native/player/Sources/Shaders.swift (keep them the same).
// Linear BT.709 SDR light (1 = SDR white) -> linear Display P3 HDR light.
fn toOklab(c: vec3f) -> vec3f {
  var l = vec3f(dot(c, vec3f(0.4122214708, 0.5363325363, 0.0514459929)), dot(c, vec3f(0.2119034982, 0.6806995451, 0.1073969566)), dot(c, vec3f(0.0883024619, 0.2817188376, 0.6299787005)));
  l = pow(max(l, vec3f(0.0)), vec3f(1.0 / 3.0));
  return vec3f(dot(l, vec3f(0.2104542553, 0.7936177850, -0.0040720468)), dot(l, vec3f(1.9779984951, -2.4285922050, 0.4505937099)), dot(l, vec3f(0.0259040371, 0.7827717662, -0.8086757660)));
}
fn oklabToP3(k0: vec3f, chroma: f32) -> vec3f {
  let k = vec3f(k0.x, k0.yz * chroma);
  var l = vec3f(k.x + 0.3963377774 * k.y + 0.2158037573 * k.z, k.x - 0.1055613458 * k.y - 0.0638541728 * k.z, k.x - 0.0894841775 * k.y - 1.2914855480 * k.z);
  l = l * l * l;
  return toP3(vec3f(dot(l, vec3f(4.0767416621, -3.3077115913, 0.2309699292)), dot(l, vec3f(-1.2684380046, 2.6097574011, -0.3413193965)), dot(l, vec3f(-0.0041960863, -0.7034186147, 1.7076147010))));
}
fn minc(v: vec3f) -> f32 { return min(v.r, min(v.g, v.b)); }
fn look(lin: vec3f, spec: f32, area: f32) -> vec3f {
  let mx = max(lin.r, max(lin.g, lin.b));
  let mn = min(lin.r, min(lin.g, lin.b));
  let drive = mix(luma709(lin), mx, fu.colorMix);
  if (drive <= 1e-6) { return vec3f(0.0); }
  // Contrast: brightness only, pivoting on 50% grey. Darks go down (the darkest to 0), lights go up.
  let m = 0.2140411;
  var y = clamp(drive, 0.0, 1.0);
  if (y < m) { y = m * pow(max(y - fu.black, 0.0) / (m - fu.black), fu.gamma); }
  else { y = 1.0 - (1.0 - m) * pow(max((1.0 - y) / (1.0 - m), 0.0), fu.gamma); }
  if (y <= 0.0) { return vec3f(0.0); }
  // SDR plus a highlight boost; the toe keeps near-black deep; a bright picture gets less boost.
  let yt = y * (y * y / (y * y + fu.toe * fu.toe));
  let boost = max(fu.peak - fu.paperWhite, 0.0) * (1.0 - fu.areaLimit * smoothstep(0.25, 0.8, area));
  let base = fu.paperWhite * yt + boost * pow(y, fu.pRel);
  let outDrive = mix(base, max(base, fu.paperWhite + boost), clamp(spec * y, 0.0, 1.0));
  // Colour: vibrance for muted colours, Wide color for saturated ones, skin spared, clean highlights.
  let lab = toOklab(lin);
  let C = length(lab.yz) / max(lab.x, 1e-4);
  let sat = (mx - mn) / mx;
  let t = (lin.g - lin.b) / max(lin.r - lin.b, 1e-6);
  let warm = select(0.0, 1.0, lin.r >= lin.g && lin.g >= lin.b);
  let skin = warm * smoothstep(0.1, 0.3, t) * (1.0 - smoothstep(0.55, 0.75, t)) * (1.0 - smoothstep(0.6, 0.95, sat));
  var gain = (1.0 + 0.14 * (1.0 - smoothstep(0.02, 0.35, C)) * (1.0 - 0.6 * skin)) * (1.0 + 0.3 * fu.wideColor * sat * sat * (1.0 - 0.8 * skin));
  gain = 1.0 + (gain - 1.0) * (1.0 - 0.5 * smoothstep(0.6, 1.0, y));
  let chroma = fu.saturation * gain;
  var p3 = oklabToP3(lab, chroma);
  if (chroma > 1.0 && minc(p3) < 0.0) {   // more than the screen can show: the most it can, same hue
    var lo = 1.0; var hi = chroma; var below = minc(p3); var above = max(minc(oklabToP3(lab, 1.0)), 0.0);
    for (var i = 0; i < 6; i++) {
      let c = 0.5 * (lo + hi);
      let v = minc(oklabToP3(lab, c));
      if (v < 0.0) { hi = c; below = v; } else { lo = c; above = v; }
    }
    p3 = oklabToP3(lab, mix(lo, hi, above / (above - below)));
  }
  p3 = max(p3, vec3f(0.0)) * (outDrive / drive);
  return p3 * min(1.0, fu.peak / max(max(p3.r, max(p3.g, p3.b)), 1e-6));   // dim rather than clip
}

@fragment
fn fs(in: VsOut) -> @location(0) vec4f {
  let p = vec2i(in.pos.xy);
  let uv = in.pos.xy / fu.outSize;

  if (fu.view == 1u && uv.x < 0.5) {
    // Split view: untouched original on the left (exact colour, converted to P3).
    let o = toP3(srgbToLinear(textureSampleBaseClampToEdge(src, samp, uv).rgb));
    let edge = select(1.0, 0.0, uv.x > 0.5 - 1.5 / fu.outSize.x);
    return vec4f(linearToSrgb(o) * edge, 1.0);
  }

  var g: vec3f;
  if (fu.upscaled == 1u) {
    g = sharpen(p);
  } else {
    g = textureSampleLevel(cleanTex, samp, uv, 0.0).rgb;
  }

  let sig = clamp(g, vec3f(0.0), vec3f(1.0));
  let lin = toDisplayLinear(sig);
  var outP3: vec3f;
  if (fu.hdr == 1u) {
    // Specular pop: small bright details are several times brighter than their surroundings.
    let o = 1.0 / vec2f(textureDimensions(lumTex));
    let pl = luma709(lin);
    var spec = 0.0;
    if (fu.specPop > 0.0) {
      let m = (2.0 * textureSampleLevel(lumTex, samp, uv, 0.0).r
        + textureSampleLevel(lumTex, samp, uv + vec2f(o.x, 0.0), 0.0).r
        + textureSampleLevel(lumTex, samp, uv - vec2f(o.x, 0.0), 0.0).r
        + textureSampleLevel(lumTex, samp, uv + vec2f(0.0, o.y), 0.0).r
        + textureSampleLevel(lumTex, samp, uv - vec2f(0.0, o.y), 0.0).r) / 6.0;
      spec = fu.specPop * smoothstep(1.3, 4.0, pl / max(m, 0.005)) * smoothstep(0.2, 0.6, pl);
    }
    // The frame's mean brightness, from a grid over the luminance map.
    var mean = 0.0;
    for (var j = 0; j < 4; j++) {
      for (var i = 0; i < 4; i++) { mean += textureSampleLevel(lumTex, samp, (vec2f(f32(i), f32(j)) + 0.5) / 4.0, 0.0).r; }
    }
    outP3 = look(lin, spec, mean / 16.0);
  } else {
    outP3 = toP3(lin);
  }

  if (fu.view == 2u && uv.x > 0.85) {
    // EDR test: patches at 1, 2, 4, 8, 16 x SDR white.
    outP3 = vec3f(exp2(floor(uv.y * 5.0)));
  }
  return vec4f(linearToSrgb(outP3), 1.0);
}
`;

// ---------------------------------------------------------------- resample
// Catmull-Rom bicubic resample, for scaling the neural 2x result to the output
// size when that is between ~0.5x and 1.1x of it (EASU handles larger ratios).
var METALHDR_WGSL_RESAMPLE = METALHDR_WGSL_COMMON + /* wgsl */ `
struct RsU { srcSize: vec2f, dstSize: vec2f };
@group(0) @binding(0) var tex: texture_2d<f32>;
@group(0) @binding(1) var<uniform> ru: RsU;

fn cr(x: f32) -> vec4f {
  // weights for taps at -1, 0, 1, 2 given fractional position x
  let x2 = x * x; let x3 = x2 * x;
  return vec4f(-0.5 * x3 + x2 - 0.5 * x, 1.5 * x3 - 2.5 * x2 + 1.0, -1.5 * x3 + 2.0 * x2 + 0.5 * x, 0.5 * x3 - 0.5 * x2);
}

@fragment
fn fs(in: VsOut) -> @location(0) vec4f {
  let pp = in.pos.xy * (ru.srcSize / ru.dstSize) - vec2f(0.5);
  let fp = floor(pp);
  let f = pp - fp;
  let wx = cr(f.x); let wy = cr(f.y);
  let b = vec2i(fp) - vec2i(1);
  let dmax = vec2i(ru.srcSize) - vec2i(1);
  var acc = vec3f(0.0);
  for (var j = 0; j < 4; j++) {
    var row = vec3f(0.0);
    for (var i = 0; i < 4; i++) {
      row += wx[i] * textureLoad(tex, clamp(b + vec2i(i, j), vec2i(0), dmax), 0).rgb;
    }
    acc += wy[j] * row;
  }
  return vec4f(clamp(acc, vec3f(0.0), vec3f(1.0)), 1.0);
}
`;

// ---------------------------------------------------------------- neural upscaler
// Runs a small convolutional super-resolution network on the GPU. The model is
// plain data (extension/models/*.json: conv layers, activations, a final
// depth-to-space), so any network of this shape can be dropped in.
//
// Each conv layer is one render pass at source resolution. Feature maps live in
// rgba16float textures (4 channels each, up to 4 per pass = 16 channels, the
// default 32-byte colour-attachment budget). Weights are compiled into the WGSL
// as constants, which is the fastest form for the shader compiler. The last
// pass does depth-to-space at 2x and adds the predicted luma to a bilinear
// upscale of the RGB input, so colour comes from the source and the network
// only has to predict detail.
//
// Model JSON:
//   { scale: 2, input: 'luma', range: 'full' | 'limited',
//     output: 'residual-bilinear' | 'residual-nearest' | 'absolute',
//     padding: 'replicate' (default) | 'zero',
//     layers: [{ k, in, out, act: 'relu' | 'prelu' | 'none', w: [OIHW], b: [out], alpha?: [out],
//                addInput?: j }] }   // addInput: this layer's input is (previous output + layer j's output)
var METALHDR_LUMA = 'vec3f(0.2126, 0.7152, 0.0722)';

function metalHdrWgslFloat(x) {
  if (!Number.isFinite(x)) throw new Error(`non-finite weight ${x}`);
  if (x === 0) return '0.0';
  const s = Number(x).toPrecision(7);
  return /[.e]/.test(s) ? s : `${s}.0`;
}

// One conv layer, output channel groups [g0, g0 + count) (4 channels each).
// f16: do the math in half precision (needs the 'shader-f16' device feature;
// about twice the throughput on Apple GPUs).
function metalHdrNetLayerWgsl(model, li, g0, count, f16 = false) {
  const L = model.layers[li];
  const k = L.k, r = (k - 1) >> 1;
  const first = li === 0;
  const inGroups = first ? 1 : Math.ceil(L.in / 4);
  const F = metalHdrWgslFloat;
  const W = (o, i, ky, kx) => (o < L.out && i < L.in ? L.w[((o * L.in + i) * k + ky) * k + kx] : 0);
  const B = (o) => (o < L.out ? L.b[o] : 0);
  const A = (o) => (o < L.out && L.alpha ? L.alpha[o] : 0);
  const limited = model.range === 'limited';
  const zero = model.padding === 'zero';
  const add = !first && L.addInput != null;
  const v4 = f16 ? 'vec4h' : 'vec4f', m4 = f16 ? 'mat4x4h' : 'mat4x4f', sc = f16 ? 'f16' : 'f32';

  let s = (f16 ? 'enable f16;\n' : '') + METALHDR_WGSL_COMMON;
  for (let g = 0; g < inGroups; g++) s += `@group(0) @binding(${g}) var in${g}: texture_2d<f32>;\n`;
  if (add) for (let g = 0; g < inGroups; g++) s += `@group(0) @binding(${inGroups + g}) var sk${g}: texture_2d<f32>;\n`;
  s += `struct Out { ${Array.from({ length: count }, (_, j) => `@location(${j}) o${j}: vec4f`).join(', ')} };\n`;
  s += '@fragment\nfn fs(v: VsOut) -> Out {\n  let p = vec2i(v.pos.xy);\n  let dmax = vec2i(textureDimensions(in0)) - vec2i(1);\n';
  for (let j = 0; j < count; j++) {
    const o = (g0 + j) * 4;
    s += `  var a${j} = ${v4}(${[0, 1, 2, 3].map((c) => F(B(o + c))).join(', ')});\n`;
  }
  for (let ky = 0; ky < k; ky++) {
    for (let kx = 0; kx < k; kx++) {
      s += `  {\n    let q0 = p + vec2i(${kx - r}, ${ky - r});\n    let q = clamp(q0, vec2i(0), dmax);\n`;
      // Zero padding: taps outside the frame read 0 (as in Keras/PyTorch 'same' convs).
      const pad = (e) => (zero ? `select(${f16 && first ? 'f16(0.0)' : first ? '0.0' : `${v4}(0.0)`}, ${e}, all(q == q0))` : e);
      if (first) {
        // Input is the cleaned RGB frame; the network sees luma only.
        s += `    let y = ${pad(`${sc}(dot(textureLoad(in0, q, 0).rgb, ${METALHDR_LUMA})${limited ? ' * 0.8588235 + 0.0627451' : ''})`)};\n`;
        for (let j = 0; j < count; j++) {
          const o = (g0 + j) * 4;
          s += `    a${j} += ${v4}(${[0, 1, 2, 3].map((c) => F(W(o + c, 0, ky, kx))).join(', ')}) * y;\n`;
        }
      } else {
        for (let g = 0; g < inGroups; g++) {
          const ld = `textureLoad(in${g}, q, 0)${add ? ` + textureLoad(sk${g}, q, 0)` : ''}`;
          s += `    let x${g} = ${pad(f16 ? `vec4h(${ld})` : ld)};\n`;
        }
        for (let j = 0; j < count; j++) {
          const o = (g0 + j) * 4;
          for (let g = 0; g < inGroups; g++) {
            // mat4x4f is column-major: column c holds the weights from input channel c.
            const m = [];
            for (let c = 0; c < 4; c++) for (let rr = 0; rr < 4; rr++) m.push(W(o + rr, g * 4 + c, ky, kx));
            if (m.every((x) => x === 0)) continue;
            s += `    a${j} += ${m4}(${m.map(F).join(', ')}) * x${g};\n`;
          }
        }
      }
      s += '  }\n';
    }
  }
  s += '  var o: Out;\n';
  for (let j = 0; j < count; j++) {
    const o = (g0 + j) * 4;
    let e = `a${j}`;
    if (L.act === 'relu') e = `max(a${j}, ${v4}(0.0))`;
    else if (L.act === 'prelu') e = `max(a${j}, ${v4}(0.0)) + ${v4}(${[0, 1, 2, 3].map((c) => F(A(o + c))).join(', ')}) * min(a${j}, ${v4}(0.0))`;
    else if (L.act !== 'none') throw new Error(`unsupported activation ${L.act}`);
    s += `  o.o${j} = vec4f(${e});\n`;
  }
  return `${s}  return o;\n}\n`;
}

// Depth-to-space (x2) + reconstruction of the RGB picture at 2x.
function metalHdrNetShuffleWgsl(model) {
  const limited = model.range === 'limited';
  const mode = model.output || 'residual-bilinear';
  let delta;
  if (mode === 'absolute') delta = `${limited ? '(d - 0.0627451) * 1.1643836' : 'd'} - dot(rgb, ${METALHDR_LUMA})`;
  else delta = limited ? 'd * 1.1643836' : 'd';
  return `${METALHDR_WGSL_COMMON}
struct ShU { outSize: vec2f, gain: f32, _p: f32 };
@group(0) @binding(0) var res: texture_2d<f32>;
@group(0) @binding(1) var base: texture_2d<f32>;
@group(0) @binding(2) var samp: sampler;
@group(0) @binding(3) var<uniform> su: ShU;

@fragment
fn fs(v: VsOut) -> @location(0) vec4f {
  let p = vec2i(v.pos.xy);
  let c = textureLoad(res, p / 2, 0);
  let sub = (p.y & 1) * 2 + (p.x & 1);
  var d = c.x;
  if (sub == 1) { d = c.y; } else if (sub == 2) { d = c.z; } else if (sub == 3) { d = c.w; }
  ${mode === 'residual-nearest'
    ? 'let rgb = textureLoad(base, p / 2, 0).rgb;'
    : 'let rgb = textureSampleLevel(base, samp, v.pos.xy / su.outSize, 0.0).rgb;'}
  _ = samp; // keep the binding in the auto layout in every output mode
  let delta = ${delta};
  return vec4f(clamp(rgb + vec3f(delta * su.gain), vec3f(0.0), vec3f(1.0)), 1.0);
}
`;
}

var MetalHdrNet = class {
  // Compiles all passes up front (async, so pages don't hitch).
  static async create(device, model, { f16 = device.features.has('shader-f16') } = {}) {
    if (model.scale !== 2) throw new Error('only x2 models are supported');
    const last = model.layers[model.layers.length - 1];
    if (last.out !== 4) throw new Error('last layer must output 4 channels (2x2 depth-to-space of luma)');
    if (model.input !== 'luma') throw new Error('only luma-input models are supported');
    const net = new MetalHdrNet();
    net.device = device;
    net.model = model;
    // Texture routing. Sets 0 and 1 ping-pong; a layer whose output is used
    // again later (addInput) gets a set of its own so it isn't overwritten.
    // route[li] = { src (-1 = input frame), dst, skip (-1 = none) }
    const savedIds = new Map();
    model.layers.forEach((L, li) => {
      if (L.addInput == null) return;
      const j = L.addInput, S = model.layers[j];
      if (!(j >= 0 && j < li) || !S || S.out !== L.in) throw new Error(`layer ${li}: bad addInput ${j}`);
      if (!savedIds.has(j)) savedIds.set(j, 2 + savedIds.size);
    });
    net.setGroups = [0, 0];
    for (const j of savedIds.keys()) net.setGroups.push(Math.ceil(model.layers[j].out / 4));
    net.route = [];
    let cur = -1;
    model.layers.forEach((L, li) => {
      const dst = savedIds.has(li) ? savedIds.get(li) : cur === 0 ? 1 : 0;
      if (dst < 2) net.setGroups[dst] = Math.max(net.setGroups[dst], Math.ceil(L.out / 4));
      net.route.push({ src: cur, dst, skip: L.addInput != null ? savedIds.get(L.addInput) : -1 });
      cur = dst;
    });
    const mk = async (code, targets) => {
      const module = device.createShaderModule({ code });
      return device.createRenderPipelineAsync({
        layout: 'auto',
        vertex: { module, entryPoint: 'vs' },
        fragment: { module, entryPoint: 'fs', targets: Array.from({ length: targets }, () => ({ format: 'rgba16float' })) },
        primitive: { topology: 'triangle-list' },
      });
    };
    // passes[li] = [{ pipeline, g0, count }] (layers wider than 16 channels are split)
    net.passes = await Promise.all(model.layers.map((L, li) => {
      const groups = Math.ceil(L.out / 4);
      const parts = [];
      for (let g0 = 0; g0 < groups; g0 += 4) {
        const count = Math.min(4, groups - g0);
        // Measured on M5 Pro: f16 is ~30% faster for <=16 input channels, slower for 32.
        const half = f16 && L.in <= 16;
        parts.push(mk(metalHdrNetLayerWgsl(model, li, g0, count, half), count).then((pipeline) => ({ pipeline, g0, count })));
      }
      return Promise.all(parts);
    }));
    net.shuffle = await mk(metalHdrNetShuffleWgsl(model), 1);
    net.sampler = device.createSampler({ magFilter: 'linear', minFilter: 'linear' });
    net.ub = device.createBuffer({ size: 16, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
    // multiply-accumulates per source pixel, for the HUD / budget
    net.macs = model.layers.reduce((n, L) => n + L.k * L.k * L.in * L.out, 0);
    net.f16 = f16;
    return net;
  }

  // A runner shares the compiled pipelines but has its own feature textures,
  // so several videos on a page can each run the network at their own size.
  runner() {
    const r = Object.create(this);
    r.ub = this.device.createBuffer({ size: 16, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
    r.sets = null;
    r.w = r.h = 0;
    return r;
  }

  // Feature textures for a source size (two ping-pong sets + saved skip outputs).
  ensure(w, h) {
    if (this.w === w && this.h === h) return;
    this.destroyTextures();
    this.w = w; this.h = h;
    const usage = GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING;
    this.sets = this.setGroups.map((n) => Array.from({ length: n }, () => this.device.createTexture({ size: [w, h], format: 'rgba16float', usage })));
    this.views = this.sets.map((set) => set.map((t) => t.createView()));
    this.bindCache = new Map();
  }

  bind(pipeline, key, entries) {
    let b = this.bindCache.get(key);
    if (!b) {
      b = this.device.createBindGroup({ layout: pipeline.getBindGroupLayout(0), entries: entries.map((resource, binding) => ({ binding, resource })) });
      this.bindCache.set(key, b);
    }
    return b;
  }

  // input: view of the cleaned RGB frame (w x h). out: view of a (2w x 2h) rgba16float target.
  encode(enc, inputView, outView, gain = 1) {
    const { w, h } = this;
    this.device.queue.writeBuffer(this.ub, 0, new Float32Array([w * 2, h * 2, gain, 0]));
    const draw = (pipeline, bindGroup, views) => {
      const pass = enc.beginRenderPass({ colorAttachments: views.map((view) => ({ view, loadOp: 'clear', storeOp: 'store', clearValue: [0, 0, 0, 0] })) });
      pass.setPipeline(pipeline);
      pass.setBindGroup(0, bindGroup);
      pass.draw(3);
      pass.end();
    };
    this.model.layers.forEach((L, li) => {
      const { src, dst, skip } = this.route[li];
      const n = Math.ceil(L.in / 4);
      const inViews = src < 0 ? [inputView] : this.views[src].slice(0, n);
      if (skip >= 0) inViews.push(...this.views[skip].slice(0, n));
      for (const { pipeline, g0, count } of this.passes[li]) {
        // The input frame's view changes every frame, so the first layer isn't cached.
        const bg = src < 0
          ? this.device.createBindGroup({ layout: pipeline.getBindGroupLayout(0), entries: [{ binding: 0, resource: inputView }] })
          : this.bind(pipeline, `${li}:${g0}`, inViews);
        draw(pipeline, bg, this.views[dst].slice(g0, g0 + count));
      }
    });
    const cur = this.route[this.route.length - 1].dst;
    const sbg = this.device.createBindGroup({ layout: this.shuffle.getBindGroupLayout(0), entries: [
      { binding: 0, resource: this.views[cur][0] }, { binding: 1, resource: inputView },
      { binding: 2, resource: this.sampler }, { binding: 3, resource: { buffer: this.ub } }] });
    draw(this.shuffle, sbg, [outView]);
  }

  destroyTextures() {
    for (const set of this.sets ?? []) for (const t of set) t.destroy();
    this.sets = null;
    this.w = this.h = 0;
  }

  destroy() {
    this.destroyTextures();
    this.ub?.destroy();
  }
};
