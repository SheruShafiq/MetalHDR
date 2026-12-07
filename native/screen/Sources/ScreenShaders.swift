// Shaders for system-wide HDR, appended to the player's (Shaders.swift), whose
// look() they share: the same picture in the player and system-wide.
//
//   LUM    (1/16 res)     local brightness, read straight from the capture; then its mean (1x1)
//   MASK   (display res)  which app profile owns each pixel: window rectangles drawn
//                         back to front (rounded corners), 0 = leave alone
//   FINAL  (display res)  per pixel, from the capture: deband + look(), linear extended
//                         Display P3; alpha 0 where the mask is 0 or the pixel is already HDR
let screenShaderSource = #"""

// ---------------------------------------------------------------- capture -> SDR signal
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
// The captured pixel as an sRGB-encoded SDR signal; alpha 0 marks pixels already HDR (above SDR white), left alone.
static float4 capSig(texture2d<float> cap, uint2 p, float linearInput) {
  float4 c = cap.read(p);
  if (linearInput > 0.5) {
    float mx = max(c.r, max(c.g, c.b));
    return float4(srgbOetf(max(p3To709(c.rgb), 0.0)), mx > 1.004 ? 0.0 : 1.0);
  }
  return float4(c.rgb, 1.0);
}

// ---------------------------------------------------------------- LUM (1/16 res, linear luminance)
fragment float4 scr_lum(VsOut in [[stage_in]], texture2d<float> cap [[texture(0)]], constant float &linearInput [[buffer(0)]]) {
  int2 base = int2(in.pos.xy) * 16;
  int2 mx = int2(cap.get_width(), cap.get_height()) - 1;
  float acc = 0.0;
  for (int j = 0; j < 4; j++) for (int i = 0; i < 4; i++)
    acc += luma709(srgbEotf(capSig(cap, uint2(clamp(base + int2(i * 4 + 2, j * 4 + 2), int2(0), mx)), linearInput).rgb));
  return float4(acc / 16.0, 0.0, 0.0, 1.0);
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
struct ScrU { float2 size; float debandThr; float debandRadius; float showMask; float linearInput, opaque, _c; };
// Solid overlay (one game fills the screen): pixels we don't change are copied as they are.
static float4 asIs(float4 c, bool lin_in) { return float4(lin_in ? c.rgb : toP3(srgbEotf(clamp(c.rgb, 0.0, 1.0))), 1.0); }

fragment float4 scr_final(VsOut in [[stage_in]], texture2d<float> cap [[texture(0)]], texture2d<float> lumT [[texture(1)]],
                          texture2d<uint> mask [[texture(2)]], texture2d<float> meanT [[texture(3)]], constant ScrU &u [[buffer(0)]], constant Look *profs [[buffer(1)]]) {
  uint2 p = uint2(in.pos.xy);
  uint idx = mask.read(p).r;
  if (u.showMask > 0.5) return idx == 0 ? float4(0.0) : float4(0.0, 0.4, 0.0, 0.4);
  bool lin_in = u.linearInput > 0.5, solid = u.opaque > 0.5;
  if (idx == 0) return solid ? asIs(cap.read(p), lin_in) : float4(0.0);
  // Deband in the capture's own format (cheap), then convert once.
  float4 c0 = cap.read(p);
  if (lin_in && max(c0.r, max(c0.g, c0.b)) > 1.004) return solid ? asIs(c0, lin_in) : float4(0.0);   // already HDR: the real pixels show through
  Look f = profs[idx];
  float3 col = c0.rgb;
  if (f.deband > 0.5) {
    int2 mx = int2(u.size) - 1;
    float a = rnd(p, 1u) * 6.2831853;
    float r = u.debandRadius * (0.5 + 0.5 * rnd(p, 2u));
    int2 o1 = int2(round(float2(cos(a), sin(a)) * r)), o2 = int2(-o1.y, o1.x);
    int2 q = int2(p);
    float3 s1 = cap.read(uint2(clamp(q + o1, int2(0), mx))).rgb, s2 = cap.read(uint2(clamp(q - o1, int2(0), mx))).rgb;
    float3 s3 = cap.read(uint2(clamp(q + o2, int2(0), mx))).rgb, s4 = cap.read(uint2(clamp(q - o2, int2(0), mx))).rgb;
    // Compared as gamma-encoded values (a square root is close enough to sRGB here).
    float3 e = lin_in ? sqrt(max(col, 0.0)) : col;
    float3 d1 = abs((lin_in ? sqrt(max(s1, 0.0)) : s1) - e), d2 = abs((lin_in ? sqrt(max(s2, 0.0)) : s2) - e);
    float3 d3 = abs((lin_in ? sqrt(max(s3, 0.0)) : s3) - e), d4 = abs((lin_in ? sqrt(max(s4, 0.0)) : s4) - e);
    float3 dv = max(max(d1, d2), max(d3, d4));
    float m = max(dv.r, max(dv.g, dv.b));
    float t = 1.0 - smoothstep(u.debandThr * 0.5, u.debandThr, m);
    col = mix(col, (s1 + s2 + s3 + s4 + col) * 0.2, t);
  }
  float3 lin = lin_in ? clamp(p3To709(col), 0.0, 1.0) : srgbEotf(clamp(col, 0.0, 1.0));
  float pl = luma709(lin);
  float spec = f.specPop > 0.0 ? f.specPop * smoothstep(1.3, 4.0, pl / max(nearLight(lumT, in.pos.xy / u.size), 0.005)) * smoothstep(0.2, 0.6, pl) : 0.0;
  return float4(look(lin, spec, meanT.read(uint2(0)).r, f), 1.0);
}
"""#
