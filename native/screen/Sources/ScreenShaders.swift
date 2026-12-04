// Shaders for system-wide HDR, appended to the player's (Shaders.swift), whose
// colour maths they reuse (wide(), luma709, rnd, the RTX curve).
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
  float deband, toe, _b, _c;
};
struct ScrU { float2 size; float debandThr; float debandRadius; float showMask; float _a, _b, _c; };

static float3 itmP(float3 signal, float spec, ScrProfile f) {
  float3 lin = pow(srgbEotf(signal), float3(f.gamma));
  float y709 = luma709(lin);
  float mx = max(lin.r, max(lin.g, lin.b));
  float drive = mix(y709, mx, f.colorMix);
  if (drive <= 1e-6) return lin * f.paperWhite;
  float y = clamp(drive, 0.0, 1.0);
  // The SDR picture, plus a boost that lifts white to the peak and is next to nothing in the shadows.
  // The toe keeps near-black deep (SDR's own curve lifts it) and is gone by the first real shadow detail.
  float yt = y * (y * y / (y * y + f.toe * f.toe));
  float base = f.paperWhite * yt + max(f.peak - f.paperWhite, 0.0) * pow(y, f.pRel);
  float outDrive = mix(base, f.peak, clamp(spec * y, 0.0, 1.0));
  float3 rgb = lin * (outDrive / drive);
  float yo = luma709(rgb);
  rgb = float3(yo) + (rgb - float3(yo)) * f.saturation;
  return max(rgb, float3(0.0));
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
  return float4(wide(itmP(clamp(col, 0.0, 1.0), spec, f), f.wideColor), 1.0);
}
"""#
