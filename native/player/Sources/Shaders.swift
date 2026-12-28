// Metal port of extension/shaders.js (same passes, same maths), compiled at
// launch (the command-line tools have no offline Metal compiler).
//
//   CLEAN    (source res)  YCbCr video frame -> raw R'G'B' signal, deblock + deband
//   LUM      (1/16 res)    local brightness map for Specular pop
//   UPSCALE  (output res)  FSR 1 EASU-style edge-directed upscaler
//   RESAMPLE (output res)  Catmull-Rom, when the scaled frame is close to the output size
//   NNLUMA   (padded source res)  luma of CLEAN for the network (edges repeated into the padding)
//   NNMERGE  (2x source res)      network luma + bilinear colour (extension's metalHdrNetShuffleWgsl, 'absolute')
//   FINAL    (output res)  RCAS sharpen + inverse tone mapping (RTX HDR curve) + wide colour
//
// Unlike Chrome, the player gets the decoder's YCbCr planes, so CLEAN computes
// the raw BT.709 signal directly (the extension has to undo Chrome's sRGB
// re-encoding to get there). FINAL writes linear extended Display P3 to an
// rgba16Float CAMetalLayer (1.0 = SDR white, above = EDR headroom).
let metalShaderSource = #"""
#include <metal_stdlib>
using namespace metal;

struct VsOut { float4 pos [[position]]; };

vertex VsOut vs(uint i [[vertex_id]]) {
  float2 p[3] = { float2(-1.0, -1.0), float2(3.0, -1.0), float2(-1.0, 3.0) };
  VsOut o; o.pos = float4(p[i], 0.0, 1.0); return o;
}

static float3 srgbToLinear(float3 c) {
  return select(pow((c + 0.055) / 1.055, float3(2.4)), c / 12.92, c <= float3(0.04045));
}
static float3 bt709InvOetf(float3 v) {
  v = max(v, float3(0.0));
  return select(pow((v + 0.099) / 1.099, float3(1.0 / 0.45)), v / 4.5, v < float3(0.081));
}
static float luma709(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }

// ---------------------------------------------------------------- YCbCr
struct YuvU {
  float2 size;      // luma plane size
  float fullRange;  // 1 = full range, 0 = video range
  float kr, kb;     // matrix coefficients (BT.709: 0.2126 / 0.0722, BT.601: 0.299 / 0.114)
  float bits;       // 8 or 10 (both planes are read as normalized)
  float transfer;   // 0 = SDR, 1 = PQ (HDR10), 2 = HLG
  float _pad;
};

// An HDR film's signal -> the SDR signal its SDR version would have (100-nit white, highlights
// rolled off, BT.709 colours), which FINAL then expands like any SDR video.
static float3 hdrToSdrSignal(float3 v, float transfer) {
  float3 nits;
  if (transfer < 1.5) {
    float3 p = pow(v, float3(1.0 / 78.84375));
    nits = 10000.0 * pow(max(p - 0.8359375, 0.0) / (18.8515625 - 18.6875 * p), float3(1.0 / 0.1593017578125));
  } else {
    float3 e = select((exp((v - 0.55991073) / 0.17883277) + 0.28466892) / 12.0, v * v / 3.0, v <= float3(0.5));
    nits = 1000.0 * e * pow(max(dot(e, float3(0.2627, 0.6780, 0.0593)), 1e-6), 0.2);
  }
  float3 x = nits / 100.0;
  float m = max(x.r, max(x.g, x.b));
  if (m > 0.5) {   // straight up to half of white, then a shoulder that reaches white at 1000 nits
    float t = (m - 0.5) * 2.0;
    const float T = 19.0;
    x *= min(0.5 + 0.5 * t * (1.0 + t / (T * T)) / (1.0 + t), 1.0) / m;
  }
  float3x3 to709 = float3x3(float3(1.660491, -0.124550, -0.018151), float3(-0.587641, 1.132900, -0.100579), float3(-0.072850, -0.008349, 1.118730));
  float3 c = to709 * x;
  float l = luma709(c), mn = min(c.r, min(c.g, c.b));
  if (mn < 0.0) c = l + (c - l) * (l / max(l - mn, 1e-6));   // outside BT.709: less saturated, same hue
  float mx = max(c.r, max(c.g, c.b));
  if (mx > 1.0) c /= mx;
  return pow(max(c, 0.0), float3(1.0 / 2.4));
}

// Raw R'G'B' signal (gamma domain, 0..1) at integer luma pixel p.
static float3 yuvAt(texture2d<float> yT, texture2d<float> cT, sampler s, constant YuvU &u, int2 p) {
  int2 q = clamp(p, int2(0), int2(u.size) - 1);
  float y = yT.read(uint2(q)).r;
  float2 c = cT.sample(s, (float2(q) + 0.5) / u.size).rg;
  if (u.bits > 8.5) {   // 10-bit, in the top bits of 16
    y *= 65535.0 / 64.0; c *= 65535.0 / 64.0;
    y = u.fullRange < 0.5 ? (y - 64.0) / 876.0 : y / 1023.0;
    c = (c - 512.0) / (u.fullRange < 0.5 ? 896.0 : 1023.0);
  } else if (u.fullRange < 0.5) {
    y = (y - 16.0 / 255.0) * (255.0 / 219.0);
    c = (c - 128.0 / 255.0) * (255.0 / 224.0);
  } else {
    c = c - 128.0 / 255.0;
  }
  float kg = 1.0 - u.kr - u.kb;
  float r = y + 2.0 * (1.0 - u.kr) * c.y;
  float b = y + 2.0 * (1.0 - u.kb) * c.x;
  float g = (y - u.kr * r - u.kb * b) / kg;
  float3 rgb = clamp(float3(r, g, b), 0.0, 1.0);
  return u.transfer > 0.5 ? hdrToSdrSignal(rgb, u.transfer) : rgb;
}

// ---------------------------------------------------------------- CLEAN
struct CleanU {
  float deblock;      // bilateral range sigma in gamma-luma units; 0 = off
  float deband;       // 1 = on
  float debandThr;
  float debandRadius;
};

static uint pcg(uint v) {
  uint s = v * 747796405u + 2891336453u;
  uint w = ((s >> ((s >> 28u) + 4u)) ^ s) * 277803737u;
  return (w >> 22u) ^ w;
}
static float rnd(uint2 p, uint salt) { return float(pcg(p.x + pcg(p.y + pcg(salt)))) / 4294967295.0; }

fragment float4 clean(VsOut in [[stage_in]], texture2d<float> yT [[texture(0)]], texture2d<float> cT [[texture(1)]],
                      constant YuvU &yu [[buffer(0)]], constant CleanU &cu [[buffer(1)]]) {
  constexpr sampler s(filter::linear, address::clamp_to_edge);
  int2 p = int2(in.pos.xy);
  float3 c = yuvAt(yT, cT, s, yu, p);
  float3 col = c;
  if (cu.deblock > 0.0) {
    float lc = luma709(c);
    float k = 1.0 / (2.0 * cu.deblock * cu.deblock);
    float3 acc = 0.0; float wsum = 0.0;
    for (int j = -1; j <= 1; j++) for (int i = -1; i <= 1; i++) {
      float3 sm = yuvAt(yT, cT, s, yu, p + int2(i, j));
      float d = luma709(sm) - lc;
      int n = abs(i) + abs(j);
      float ws = n == 0 ? 1.0 : (n == 1 ? 0.6065 : 0.3679);
      float w = ws * exp(-d * d * k);
      acc += sm * w; wsum += w;
    }
    col = acc / wsum;
  }
  if (cu.deband > 0.0) {
    uint2 pu = uint2(p);
    float a = rnd(pu, 1u) * 6.2831853;
    float r = cu.debandRadius * (0.5 + 0.5 * rnd(pu, 2u));
    int2 o1 = int2(round(float2(cos(a), sin(a)) * r));
    int2 o2 = int2(-o1.y, o1.x);
    float3 s1 = yuvAt(yT, cT, s, yu, p + o1), s2 = yuvAt(yT, cT, s, yu, p - o1);
    float3 s3 = yuvAt(yT, cT, s, yu, p + o2), s4 = yuvAt(yT, cT, s, yu, p - o2);
    float3 dv = max(max(abs(s1 - col), abs(s2 - col)), max(abs(s3 - col), abs(s4 - col)));
    float m = max(dv.r, max(dv.g, dv.b));
    float t = 1.0 - smoothstep(cu.debandThr * 0.5, cu.debandThr, m);
    col = mix(col, (s1 + s2 + s3 + s4 + col) * 0.2, t);
  }
  return float4(col, 1.0);
}

// ---------------------------------------------------------------- LUM (1/16)
fragment float4 lum(VsOut in [[stage_in]], texture2d<float> tex [[texture(0)]]) {
  int2 base = int2(in.pos.xy) * 16;
  int2 mx = int2(tex.get_width(), tex.get_height()) - 1;
  float acc = 0.0;
  for (int j = 0; j < 4; j++) for (int i = 0; i < 4; i++) {
    int2 q = clamp(base + int2(i * 4 + 2, j * 4 + 2), int2(0), mx);
    acc += luma709(bt709InvOetf(tex.read(uint2(q)).rgb));
  }
  return float4(acc / 16.0, 0.0, 0.0, 1.0);
}

// ---------------------------------------------------------------- UPSCALE (EASU)
struct UpU { float2 srcSize; float2 dstSize; };
static float lumaE(float3 c) { return c.b * 0.5 + (c.r * 0.5 + c.g); }

fragment float4 upscale(VsOut in [[stage_in]], texture2d<float> tex [[texture(0)]], constant UpU &uu [[buffer(0)]]) {
  int2 mx = int2(uu.srcSize) - 1;
  float2 pp = in.pos.xy * (uu.srcSize / uu.dstSize) - 0.5;
  float2 fp = floor(pp);
  float2 f = pp - fp;
  int2 base = int2(fp);
  float3 c[16]; float l[16];
  for (int j = 0; j < 4; j++) for (int i = 0; i < 4; i++) {
    float3 sm = tex.read(uint2(clamp(base + int2(i - 1, j - 1), int2(0), mx))).rgb;
    c[j * 4 + i] = sm; l[j * 4 + i] = lumaE(sm);
  }
  float2 dir = 0.0; float len = 0.0;
  for (int k = 0; k < 4; k++) {
    int i = 1 + (k & 1), j = 1 + (k >> 1);
    float w = (i == 2 ? f.x : 1.0 - f.x) * (j == 2 ? f.y : 1.0 - f.y);
    float lc = l[j * 4 + i], lw = l[j * 4 + i - 1], le = l[j * 4 + i + 1], ln = l[(j - 1) * 4 + i], ls = l[(j + 1) * 4 + i];
    float dx = le - lw;
    float lenX = clamp(abs(dx) / max(max(abs(le - lc), abs(lc - lw)), 1e-5), 0.0, 1.0);
    dir.x += dx * w; len += lenX * lenX * w;
    float dy = ls - ln;
    float lenY = clamp(abs(dy) / max(max(abs(ls - lc), abs(lc - ln)), 1e-5), 0.0, 1.0);
    dir.y += dy * w; len += lenY * lenY * w;
  }
  float r2 = dot(dir, dir);
  dir = r2 < 1.0 / 32768.0 ? float2(1.0, 0.0) : dir * rsqrt(r2);
  len = len * 0.5; len = len * len;
  float stretch = 1.0 / max(abs(dir.x), abs(dir.y));
  float2 len2 = float2(1.0 + (stretch - 1.0) * len, 1.0 - 0.5 * len);
  float lob = 0.5 + ((0.25 - 0.04) - 0.5) * len;
  float clp = 1.0 / lob;
  float3 acc = 0.0; float aw = 0.0;
  for (int j = 0; j < 4; j++) for (int i = 0; i < 4; i++) {
    if ((i == 0 || i == 3) && (j == 0 || j == 3)) continue;
    float2 off = float2(float(i - 1), float(j - 1)) - f;
    float2 v = float2(dot(off, dir), dot(off, float2(-dir.y, dir.x))) * len2;
    float d2 = min(dot(v, v), clp);
    float wb = 0.4 * d2 - 1.0, wa = lob * d2 - 1.0;
    wb = 1.5625 * wb * wb - 0.5625;
    float w = wb * wa * wa;
    acc += c[j * 4 + i] * w; aw += w;
  }
  float3 mn = min(min(c[5], c[6]), min(c[9], c[10]));
  float3 mxc = max(max(c[5], c[6]), max(c[9], c[10]));
  return float4(clamp(acc / max(aw, 1e-4), mn, mxc), 1.0);
}

// ---------------------------------------------------------------- RESAMPLE (Catmull-Rom)
static float4 cr(float x) {
  float x2 = x * x, x3 = x2 * x;
  return float4(-0.5 * x3 + x2 - 0.5 * x, 1.5 * x3 - 2.5 * x2 + 1.0, -1.5 * x3 + 2.0 * x2 + 0.5 * x, 0.5 * x3 - 0.5 * x2);
}
fragment float4 resample(VsOut in [[stage_in]], texture2d<float> tex [[texture(0)]], constant UpU &ru [[buffer(0)]]) {
  float2 pp = in.pos.xy * (ru.srcSize / ru.dstSize) - 0.5;
  float2 fp = floor(pp), f = pp - fp;
  float4 wx = cr(f.x), wy = cr(f.y);
  int2 b = int2(fp) - 1, mx = int2(ru.srcSize) - 1;
  float3 acc = 0.0;
  for (int j = 0; j < 4; j++) {
    float3 row = 0.0;
    for (int i = 0; i < 4; i++) row += wx[i] * tex.read(uint2(clamp(b + int2(i, j), int2(0), mx))).rgb;
    acc += wy[j] * row;
  }
  return float4(clamp(acc, 0.0, 1.0), 1.0);
}

// ---------------------------------------------------------------- RGB source (for the scaler's RGB output, if any)
// The frame scaled by Apple's scaler is YCbCr again; CLEAN reads it like a decoded frame.

// ---------------------------------------------------------------- FINAL
struct FinalU {
  float2 outSize;
  float upscaled;    // 1 = read upTex (+ sharpen), 0 = sample cleanTex
  float view;        // 0 normal, 1 split, 2 EDR test strip
  float sharpen;
  float hdr;
  float gamma;
  float paperWhite;
  float pRel;
  float peak;
  float saturation;
  float colorMix;
  float wideColor;
  float specPop;
  float2 _pad;
};

static float3 toP3(float3 c) {
  float3x3 m = float3x3(float3(0.8224621, 0.0331941, 0.0170827), float3(0.1775380, 0.9668058, 0.0723974), float3(0.0, 0.0, 0.9105199));
  return m * c;
}
// ---------------------------------------------------------------- THE LOOK (shared by the player and system-wide HDR)
// Linear BT.709 SDR light (1 = SDR white) -> linear extended Display P3 HDR light.
struct Look {
  float gamma, paperWhite, pRel, peak;          // tone curve (Settings.swift: makeLook)
  float saturation, colorMix, wideColor, specPop;
  float toe, black, areaLimit, deband;
};

// Oklab, where changing a colour's strength leaves its hue alone (in plain RGB, orange turns red).
static float3 toOklab(float3 c) {
  float3 l = float3(dot(c, float3(0.4122214708, 0.5363325363, 0.0514459929)), dot(c, float3(0.2119034982, 0.6806995451, 0.1073969566)), dot(c, float3(0.0883024619, 0.2817188376, 0.6299787005)));
  l = pow(max(l, 0.0), float3(1.0 / 3.0));
  return float3(dot(l, float3(0.2104542553, 0.7936177850, -0.0040720468)), dot(l, float3(1.9779984951, -2.4285922050, 0.4505937099)), dot(l, float3(0.0259040371, 0.7827717662, -0.8086757660)));
}
static float3 oklabToP3(float3 k, float chroma) {
  k.yz *= chroma;
  float3 l = float3(k.x + 0.3963377774 * k.y + 0.2158037573 * k.z, k.x - 0.1055613458 * k.y - 0.0638541728 * k.z, k.x - 0.0894841775 * k.y - 1.2914855480 * k.z);
  l = l * l * l;
  return toP3(float3(dot(l, float3(4.0767416621, -3.3077115913, 0.2309699292)), dot(l, float3(-1.2684380046, 2.6097574011, -0.3413193965)), dot(l, float3(-0.0041960863, -0.7034186147, 1.7076147010))));
}

// Brightness near a pixel, from the 1/16-size luminance map (for Specular pop).
static float nearLight(texture2d<float> lumT, float2 uv) {
  constexpr sampler s(filter::linear, address::clamp_to_edge);
  float2 o = 1.0 / float2(lumT.get_width(), lumT.get_height());
  return (2.0 * lumT.sample(s, uv).r + lumT.sample(s, uv + float2(o.x, 0)).r + lumT.sample(s, uv - float2(o.x, 0)).r
        + lumT.sample(s, uv + float2(0, o.y)).r + lumT.sample(s, uv - float2(0, o.y)).r) / 6.0;
}

// Averages blocks of a luminance map: 1/16 map -> smaller -> 1x1 (the whole picture's mean,
// which sets how much highlight boost a bright screen gets, evenly, so no halos).
fragment float4 lum_down(VsOut in [[stage_in]], texture2d<float> src [[texture(0)]], constant uint2 &block [[buffer(0)]]) {
  uint2 b = uint2(in.pos.xy) * block, sz = uint2(src.get_width(), src.get_height());
  float acc = 0.0; float n = 0.0;
  for (uint j = 0; j < block.y; j++) for (uint i = 0; i < block.x; i++) {
    uint2 q = b + uint2(i, j);
    if (q.x < sz.x && q.y < sz.y) { acc += src.read(q).r; n += 1.0; }
  }
  return float4(acc / max(n, 1.0), 0.0, 0.0, 1.0);
}

static float3 look(float3 lin, float spec, float area, Look f) {
  float mx = max(lin.r, max(lin.g, lin.b)), mn = min(lin.r, min(lin.g, lin.b));
  float drive = mix(luma709(lin), mx, f.colorMix);
  if (drive <= 1e-6) return float3(0.0);
  // Contrast: brightness only, pivoting on 50% grey. Darks go down (the darkest to 0), lights go up.
  const float m = 0.2140411;
  float y = clamp(drive, 0.0, 1.0);
  y = y < m ? m * pow(max(y - f.black, 0.0) / (m - f.black), f.gamma) : 1.0 - (1.0 - m) * pow((1.0 - y) / (1.0 - m), f.gamma);
  if (y <= 0.0) return float3(0.0);
  // The SDR picture, plus a boost that lifts white to the peak and is next to nothing in the shadows.
  // The toe keeps near-black deep (SDR's own curve lifts it). Small highlights get the whole boost;
  // a bright screen (a white page) less, so it glows instead of glaring. area = the picture's mean.
  float yt = y * (y * y / (y * y + f.toe * f.toe));
  float boost = max(f.peak - f.paperWhite, 0.0) * (1.0 - f.areaLimit * smoothstep(0.25, 0.8, area));
  float base = f.paperWhite * yt + boost * pow(y, f.pRel);
  float outDrive = mix(base, max(base, f.paperWhite + boost), clamp(spec * y, 0.0, 1.0));   // pop up to what white gets
  // Colour: muted colours gain a little (vibrance), saturated ones reach into Display P3
  // (Wide color), skin is mostly spared, and near-white highlights stay clean.
  float3 lab = toOklab(lin);
  float C = length(lab.yz) / max(lab.x, 1e-4);
  float sat = (mx - mn) / mx;
  float t = (lin.g - lin.b) / max(lin.r - lin.b, 1e-6);
  float warm = (lin.r >= lin.g && lin.g >= lin.b) ? 1.0 : 0.0;
  float skin = warm * smoothstep(0.1, 0.3, t) * (1.0 - smoothstep(0.55, 0.75, t)) * (1.0 - smoothstep(0.6, 0.95, sat));
  float gain = (1.0 + 0.14 * (1.0 - smoothstep(0.02, 0.35, C)) * (1.0 - 0.6 * skin)) * (1.0 + 0.3 * f.wideColor * sat * sat * (1.0 - 0.8 * skin));
  gain = 1.0 + (gain - 1.0) * (1.0 - 0.5 * smoothstep(0.6, 1.0, y));
  float chroma = f.saturation * gain;
  float3 p3 = oklabToP3(lab, chroma);
  if (chroma > 1.0 && min(p3.r, min(p3.g, p3.b)) < 0.0) {   // more than the screen can show: the most it can, same hue
    float3 p1 = oklabToP3(lab, 1.0);
    float lo = 1.0, hi = chroma, below = min(p3.r, min(p3.g, p3.b)), above = max(min(p1.r, min(p1.g, p1.b)), 0.0);
    for (int i = 0; i < 6; i++) {
      float c = 0.5 * (lo + hi);
      float3 q = oklabToP3(lab, c);
      float v = min(q.r, min(q.g, q.b));
      if (v < 0.0) { hi = c; below = v; } else { lo = c; above = v; }
    }
    p3 = oklabToP3(lab, mix(lo, hi, above / (above - below)));
  }
  p3 = max(p3, 0.0) * (outDrive / drive);
  return p3 * min(1.0, f.peak / max(max(p3.r, max(p3.g, p3.b)), 1e-6));   // dim rather than clip, which would change the hue
}


// ---------------------------------------------------------------- neural upscaler I/O
struct NnU { float2 srcSize; float gain; float _p; };

fragment float nnluma(VsOut in [[stage_in]], texture2d<float> clean [[texture(0)]], constant NnU &nu [[buffer(0)]]) {
  int2 q = clamp(int2(in.pos.xy), int2(0), int2(nu.srcSize) - 1);
  return luma709(clean.read(uint2(q)).rgb);
}

fragment float4 nnmerge(VsOut in [[stage_in]], texture2d<float> net [[texture(0)]], texture2d<float> clean [[texture(1)]],
                        constant NnU &nu [[buffer(0)]]) {
  // Colour base: Catmull-Rom 2x of CLEAN (sharper colour than bilinear, measured +0.1-0.2 dB on U/V).
  float d = net.read(uint2(in.pos.xy)).r;
  float2 pp = in.pos.xy * 0.5 - 0.5;
  float2 fp = floor(pp), f = pp - fp;
  float4 wx = cr(f.x), wy = cr(f.y);
  int2 b = int2(fp) - 1, mx = int2(nu.srcSize) - 1;
  float3 rgb = 0.0;
  for (int j = 0; j < 4; j++) {
    float3 row = 0.0;
    for (int i = 0; i < 4; i++) row += wx[i] * clean.read(uint2(clamp(b + int2(i, j), int2(0), mx))).rgb;
    rgb += wy[j] * row;
  }
  rgb = clamp(rgb, 0.0, 1.0);
  return float4(clamp(rgb + (d - luma709(rgb)) * nu.gain, 0.0, 1.0), 1.0);
}


fragment float4 final_(VsOut in [[stage_in]],
                       texture2d<float> cleanTex [[texture(0)]], texture2d<float> upTex [[texture(1)]],
                       texture2d<float> lumTex [[texture(2)]], texture2d<float> origY [[texture(3)]], texture2d<float> origC [[texture(4)]],
                       constant FinalU &fu [[buffer(0)]], constant YuvU &ou [[buffer(1)]], constant Look &lk [[buffer(2)]]) {
  constexpr sampler s(filter::linear, address::clamp_to_edge);
  int2 p = int2(in.pos.xy);
  float2 uv = in.pos.xy / fu.outSize;

  if (fu.view == 1.0 && uv.x < 0.5) {
    // Split view: the untouched original on the left (decoded like the HDR-off path).
    float3 o = yuvAt(origY, origC, s, ou, int2(uv * ou.size));
    float edge = uv.x > 0.5 - 1.5 / fu.outSize.x ? 0.0 : 1.0;
    return float4(toP3(bt709InvOetf(o)) * edge, 1.0);
  }

  float3 g;
  if (fu.upscaled > 0.5) {
    int2 mx = int2(fu.outSize) - 1;
    float3 e = upTex.read(uint2(p)).rgb;
    g = e;
    if (fu.sharpen > 0.0) {
      float3 b = upTex.read(uint2(clamp(p + int2(0, -1), int2(0), mx))).rgb;
      float3 d = upTex.read(uint2(clamp(p + int2(-1, 0), int2(0), mx))).rgb;
      float3 f = upTex.read(uint2(clamp(p + int2(1, 0), int2(0), mx))).rgb;
      float3 h = upTex.read(uint2(clamp(p + int2(0, 1), int2(0), mx))).rgb;
      float3 mn4 = min(min(b, d), min(f, h)), mx4 = max(max(b, d), max(f, h));
      float3 hitMin = min(mn4, e) / (4.0 * mx4 + 1e-5);
      float3 hitMax = (1.0 - max(mx4, e)) / (4.0 * mn4 - 4.0 - 1e-5);
      float3 lobeRGB = max(-hitMin, hitMax);
      float lobe = max(-0.1875, min(max(lobeRGB.r, max(lobeRGB.g, lobeRGB.b)), 0.0)) * fu.sharpen;
      g = (lobe * (b + d + f + h) + e) / (4.0 * lobe + 1.0);
    }
  } else {
    g = cleanTex.sample(s, uv).rgb;
  }

  float3 sig = clamp(g, 0.0, 1.0);
  float3 lin = bt709InvOetf(sig);
  float3 outP3;
  if (fu.hdr > 0.5) {
    float pl = luma709(lin);
    float spec = lk.specPop > 0.0 ? lk.specPop * smoothstep(1.3, 4.0, pl / max(nearLight(lumTex, uv), 0.005)) * smoothstep(0.2, 0.6, pl) : 0.0;
    // The frame's mean brightness, from a grid over the luminance map.
    float mean = 0.0;
    for (int j = 0; j < 4; j++) for (int i = 0; i < 4; i++) mean += lumTex.sample(s, (float2(i, j) + 0.5) / 4.0).r;
    outP3 = look(lin, spec, mean / 16.0, lk);
  } else {
    outP3 = toP3(lin);
  }
  if (fu.view == 2.0 && uv.x > 0.85) outP3 = float3(exp2(floor(uv.y * 5.0)));
  return float4(outP3, 1.0); // linear extended Display P3
}
"""#
