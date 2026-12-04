// Shaders for system-wide HDR, appended to the player's (Shaders.swift), whose
// colour maths they reuse (toP3(), luma709(), rnd()).
//
//   SIG    (display res)  captured pixels -> sRGB-encoded SDR signal; alpha 0 marks
//                         pixels that are already HDR (above SDR white), left alone
//   LUM    (1/16 res)     local brightness for Specular pop (the player's pass)
//   MASK   (display res)  which app profile owns each pixel: window rectangles drawn
//                         back to front (rounded corners), 0 = leave alone
//   FINAL  (display res)  per-pixel profile: deband + inverse tone mapping + wide colour,
//                         linear extended Display P3; alpha 0 where the mask is 0
let screenShaderSource = #"""

// ---------------------------------------------------------------- SIG
struct ScrIn { float linearInput; float _a, _b, _c; };   // 1 = extended linear Display P3 (HDR capture), 0 = sRGB-encoded

static float3 p3To709(float3 c) {
  float3x3 m = float3x3(float3(1.22494, -0.0420568, -0.0196377), float3(-0.2249401, 1.0420569, -0.078636), float3(0.0, 0.0, 1.0982736));
  return m * c;
}
static float3 srgbOetf(float3 l) {
  l = clamp(l, 0.0, 1.0);
  return select(1.055 * pow(l, float3(1.0 / 2.4)) - 0.055, l * 12.92, l <= float3(0.0031308));
}
static float3 srgbEotf(float3 v) {
  return select(pow((v + 0.055) / 1.055, float3(2.4)), v / 12.92, v <= float3(0.04045));
}

fragment float4 scr_sig(VsOut in [[stage_in]], texture2d<float> cap [[texture(0)]], constant ScrIn &si [[buffer(0)]]) {
  float4 c = cap.read(uint2(in.pos.xy));
  if (si.linearInput > 0.5) {
    float mx = max(c.r, max(c.g, c.b));
    return float4(srgbOetf(max(p3To709(c.rgb), 0.0)), mx > 1.004 ? 0.0 : 1.0);
  }
  return float4(c.rgb, 1.0);
}

// ---------------------------------------------------------------- MASK
struct MaskRect { float4 r; uint idx; float radius; float2 _p; };   // r = x0, y0, x1, y1 in pixels
struct MaskOut { float4 pos [[position]]; float2 px; float4 r [[flat]]; uint idx [[flat]]; float radius [[flat]]; };

vertex MaskOut mask_vs(uint vid [[vertex_id]], uint iid [[instance_id]], constant MaskRect *rs [[buffer(0)]], constant float2 &size [[buffer(1)]]) {
  const float2 k[6] = { float2(0, 0), float2(1, 0), float2(0, 1), float2(1, 0), float2(1, 1), float2(0, 1) };
  MaskRect m = rs[iid];
  MaskOut o;
  o.px = mix(m.r.xy, m.r.zw, k[vid]);
  float2 ndc = o.px / size * 2.0 - 1.0;
  o.pos = float4(ndc.x, -ndc.y, 0.0, 1.0);
  o.r = m.r; o.idx = m.idx; o.radius = m.radius;
  return o;
}

fragment uint mask_fs(MaskOut in [[stage_in]]) {
  // Rounded window corners: what's outside the corner arc belongs to what's behind.
  float rad = in.radius;
  if (rad > 0.0) {
    float2 c = clamp(in.px, in.r.xy + rad, in.r.zw - rad);
    if (distance(in.px, c) > rad) discard_fragment();
  }
  return in.idx;
}

// ---------------------------------------------------------------- FINAL
struct ScrProfile {
  float gamma, paperWhite, pRel, peak;   // see screenCurve in Session.swift
  float saturation, colorMix, wideColor, specPop;
  float deband, toe, black, _c;
};
struct ScrU { float2 size; float debandThr; float debandRadius; float showMask; float _a, _b, _c; };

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

// SDR signal -> linear Display P3 (1 = SDR white).
static float3 itmP(float3 signal, float spec, ScrProfile f) {
  float3 lin = srgbEotf(signal);
  float mx = max(lin.r, max(lin.g, lin.b)), mn = min(lin.r, min(lin.g, lin.b));
  float drive = mix(luma709(lin), mx, f.colorMix);
  if (drive <= 1e-6) return float3(0.0);
  // Contrast: brightness only, pivoting on 50% grey. Darks go down (the darkest to 0), lights go up.
  const float m = 0.2140411;
  float y = clamp(drive, 0.0, 1.0);
  y = y < m ? m * pow(max(y - f.black, 0.0) / (m - f.black), f.gamma) : 1.0 - (1.0 - m) * pow((1.0 - y) / (1.0 - m), f.gamma);
  if (y <= 0.0) return float3(0.0);
  // The SDR picture, plus a boost that lifts white to the peak and is next to nothing in the shadows.
  // The toe keeps near-black deep (SDR's own curve lifts it) and is gone by the first real shadow detail.
  float yt = y * (y * y / (y * y + f.toe * f.toe));
  float base = f.paperWhite * yt + max(f.peak - f.paperWhite, 0.0) * pow(y, f.pRel);
  float outDrive = mix(base, f.peak, clamp(spec * y, 0.0, 1.0));
  // Colour strength: Saturation, and Wide color for what is already colourful (skin mostly left alone).
  float sat = (mx - mn) / mx;
  float t = (lin.g - lin.b) / max(lin.r - lin.b, 1e-6);
  float warm = (lin.r >= lin.g && lin.g >= lin.b) ? 1.0 : 0.0;
  float skin = warm * smoothstep(0.1, 0.3, t) * (1.0 - smoothstep(0.55, 0.75, t)) * (1.0 - smoothstep(0.6, 0.95, sat));
  float chroma = f.saturation * (1.0 + 0.25 * f.wideColor * sat * sat * (1.0 - 0.8 * skin));
  float3 lab = toOklab(lin);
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

fragment float4 scr_final(VsOut in [[stage_in]], texture2d<float> sig [[texture(0)]], texture2d<float> lumT [[texture(1)]],
                          texture2d<uint> mask [[texture(2)]], constant ScrU &u [[buffer(0)]], constant ScrProfile *profs [[buffer(1)]]) {
  uint2 p = uint2(in.pos.xy);
  uint idx = mask.read(p).r;
  if (u.showMask > 0.5) return idx == 0 ? float4(0.0) : float4(0.0, 0.4, 0.0, 0.4);
  if (idx == 0) return float4(0.0);
  float4 c = sig.read(p);
  if (c.a < 0.5) return float4(0.0);           // already HDR: the real pixels show through
  ScrProfile f = profs[idx];
  float3 col = c.rgb;
  int2 mx = int2(u.size) - 1;
  if (f.deband > 0.5) {
    float a = rnd(p, 1u) * 6.2831853;
    float r = u.debandRadius * (0.5 + 0.5 * rnd(p, 2u));
    int2 o1 = int2(round(float2(cos(a), sin(a)) * r)), o2 = int2(-o1.y, o1.x);
    int2 q = int2(p);
    float3 s1 = sig.read(uint2(clamp(q + o1, int2(0), mx))).rgb, s2 = sig.read(uint2(clamp(q - o1, int2(0), mx))).rgb;
    float3 s3 = sig.read(uint2(clamp(q + o2, int2(0), mx))).rgb, s4 = sig.read(uint2(clamp(q - o2, int2(0), mx))).rgb;
    float3 dv = max(max(abs(s1 - col), abs(s2 - col)), max(abs(s3 - col), abs(s4 - col)));
    float m = max(dv.r, max(dv.g, dv.b));
    float t = 1.0 - smoothstep(u.debandThr * 0.5, u.debandThr, m);
    col = mix(col, (s1 + s2 + s3 + s4 + col) * 0.2, t);
  }
  float spec = 0.0;
  if (f.specPop > 0.0) {
    constexpr sampler s(filter::linear, address::clamp_to_edge);
    float2 uv = in.pos.xy / u.size;
    float2 o = 1.0 / float2(lumT.get_width(), lumT.get_height());
    float m = (2.0 * lumT.sample(s, uv).r + lumT.sample(s, uv + float2(o.x, 0)).r + lumT.sample(s, uv - float2(o.x, 0)).r
             + lumT.sample(s, uv + float2(0, o.y)).r + lumT.sample(s, uv - float2(0, o.y)).r) / 6.0;
    float pl = luma709(bt709InvOetf(col));
    spec = f.specPop * smoothstep(1.3, 4.0, pl / max(m, 0.005)) * smoothstep(0.2, 0.6, pl);
  }
  return float4(itmP(clamp(col, 0.0, 1.0), spec, f), 1.0);
}
"""#
