// Checks MetalHdrNet (WebGPU) against a straightforward CPU implementation of
// the same network, and times it. Driven by test/nn.mjs (or by run.mjs).
'use strict';

function rng(seed) { let s = seed >>> 0; return () => ((s = (s * 1664525 + 1013904223) >>> 0) / 4294967296); }

function randomModel(seed, widths, k = 3, opts = {}) {
  const r = rng(seed);
  const layers = [];
  for (let i = 0; i + 1 < widths.length; i++) {
    const inC = widths[i], out = widths[i + 1];
    const n = out * inC * k * k, std = Math.sqrt(2 / (inC * k * k));
    const last = i + 2 === widths.length;
    layers.push({
      k, in: inC, out, act: last ? 'none' : (i === 0 ? 'prelu' : 'relu'),
      w: Array.from({ length: n }, () => (r() * 2 - 1) * std * (last ? 0.2 : 1)),
      b: Array.from({ length: out }, () => (r() * 2 - 1) * 0.05),
      alpha: Array.from({ length: out }, () => r() * 0.3),
    });
  }
  return { scale: 2, input: 'luma', range: 'full', output: 'residual-bilinear', layers, ...opts };
}

// ---------------- CPU reference
function cpuForward(model, rgb, w, h) {
  const lw = [0.2126, 0.7152, 0.0722];
  let x = [new Float32Array(w * h)];
  for (let i = 0; i < w * h; i++) {
    let y = rgb[i * 4] * lw[0] + rgb[i * 4 + 1] * lw[1] + rgb[i * 4 + 2] * lw[2];
    if (model.range === 'limited') y = y * 0.8588235 + 0.0627451;
    x[0][i] = y;
  }
  const cl = (v, m) => Math.min(Math.max(v, 0), m - 1);
  const zero = model.padding === 'zero';
  const outs = [];
  for (const L of model.layers) {
    const r = (L.k - 1) >> 1;
    if (L.addInput != null) x = x.map((ch, i) => ch.map((v, j) => v + outs[L.addInput][i][j]));
    const out = Array.from({ length: L.out }, () => new Float32Array(w * h));
    for (let o = 0; o < L.out; o++) {
      const dst = out[o];
      for (let py = 0; py < h; py++) for (let px = 0; px < w; px++) {
        let a = L.b[o];
        for (let i = 0; i < L.in; i++) {
          const src = x[i];
          for (let ky = 0; ky < L.k; ky++) for (let kx = 0; kx < L.k; kx++) {
            const sy = py + ky - r, sx = px + kx - r;
            if (zero && (sy < 0 || sy >= h || sx < 0 || sx >= w)) continue;
            a += L.w[((o * L.in + i) * L.k + ky) * L.k + kx] * src[cl(sy, h) * w + cl(sx, w)];
          }
        }
        if (L.act === 'relu') a = Math.max(a, 0);
        else if (L.act === 'prelu') a = a >= 0 ? a : a * L.alpha[o];
        dst[py * w + px] = a;
      }
    }
    outs.push(out);
    x = out;
  }
  // depth-to-space + bilinear RGB base
  const W2 = w * 2, H2 = h * 2, res = new Float32Array(W2 * H2 * 3);
  const px = (cx, cy, c) => rgb[(cl(cy, h) * w + cl(cx, w)) * 4 + c];
  for (let y = 0; y < H2; y++) for (let xq = 0; xq < W2; xq++) {
    const d = x[(y & 1) * 2 + (xq & 1)][(y >> 1) * w + (xq >> 1)];
    const u = (xq + 0.5) / 2 - 0.5, v = (y + 0.5) / 2 - 0.5;
    const x0 = Math.floor(u), y0 = Math.floor(v), fx = u - x0, fy = v - y0;
    let lum = 0;
    const base = [0, 1, 2].map((c) => {
      const val = (px(x0, y0, c) * (1 - fx) + px(x0 + 1, y0, c) * fx) * (1 - fy) + (px(x0, y0 + 1, c) * (1 - fx) + px(x0 + 1, y0 + 1, c) * fx) * fy;
      lum += val * lw[c];
      return val;
    });
    let delta = d;
    if (model.output === 'absolute') delta = (model.range === 'limited' ? (d - 0.0627451) * 1.1643836 : d) - lum;
    else if (model.range === 'limited') delta = d * 1.1643836;
    for (let c = 0; c < 3; c++) res[(y * W2 + xq) * 3 + c] = Math.min(Math.max(base[c] + delta, 0), 1);
  }
  return res;
}

// ---------------- GPU helpers
const half = (x) => {
  const s = x & 0x8000 ? -1 : 1, e = (x >> 10) & 31, m = x & 1023;
  if (e === 0) return s * 2 ** -14 * (m / 1024);
  if (e === 31) return m ? NaN : s * Infinity;
  return s * 2 ** (e - 15) * (1 + m / 1024);
};
function toHalf(v) {
  const f = new Float32Array([v]), i = new Uint32Array(f.buffer)[0];
  const s = (i >> 16) & 0x8000, e = ((i >> 23) & 0xff) - 112, m = i & 0x7fffff;
  if (e <= 0) return s;
  if (e >= 31) return s | 0x7c00;
  return s | (e << 10) | ((m + 0x1000) >> 13);
}

async function readTexture(device, tex, w, h) {
  const bpr = Math.ceil((w * 8) / 256) * 256;
  const buf = device.createBuffer({ size: bpr * h, usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ });
  const enc = device.createCommandEncoder();
  enc.copyTextureToBuffer({ texture: tex }, { buffer: buf, bytesPerRow: bpr }, [w, h]);
  device.queue.submit([enc.finish()]);
  await buf.mapAsync(GPUMapMode.READ);
  const u = new Uint16Array(buf.getMappedRange());
  const out = new Float32Array(w * h * 3);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) for (let c = 0; c < 3; c++) out[(y * w + x) * 3 + c] = half(u[y * (bpr / 2) + x * 4 + c]);
  buf.unmap(); buf.destroy();
  return out;
}

function makeInput(device, w, h, seed) {
  const r = rng(seed);
  // Smooth-ish image plus noise and a hard edge, so all activations get exercised.
  const rgb = new Float32Array(w * h * 4);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const i = (y * w + x) * 4, edge = x > w * 0.6 ? 0.4 : 0;
    for (let c = 0; c < 3; c++) rgb[i + c] = Math.min(1, Math.max(0, 0.3 + 0.25 * Math.sin(x * 0.4 + c) * Math.cos(y * 0.3) + edge + (r() - 0.5) * 0.1));
    rgb[i + 3] = 1;
  }
  // Round to half precision so CPU and GPU see identical inputs.
  const hv = new Uint16Array(rgb.length);
  for (let i = 0; i < rgb.length; i++) { hv[i] = toHalf(rgb[i]); rgb[i] = half(hv[i]); }
  const tex = device.createTexture({ size: [w, h], format: 'rgba16float', usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.COPY_DST | GPUTextureUsage.RENDER_ATTACHMENT });
  device.queue.writeTexture({ texture: tex }, hv, { bytesPerRow: w * 8 }, [w, h]);
  return { tex, rgb };
}

async function checkModel(device, model, w, h, f16 = false) {
  const net = await MetalHdrNet.create(device, model, { f16 });
  net.ensure(w, h);
  const { tex, rgb } = makeInput(device, w, h, 7);
  const out = device.createTexture({ size: [w * 2, h * 2], format: 'rgba16float', usage: GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.COPY_SRC | GPUTextureUsage.TEXTURE_BINDING });
  const enc = device.createCommandEncoder();
  net.encode(enc, tex.createView(), out.createView());
  device.queue.submit([enc.finish()]);
  const gpu = await readTexture(device, out, w * 2, h * 2);
  const cpu = cpuForward(model, rgb, w, h);
  let maxErr = 0, sumErr = 0, sumDelta = 0;
  for (let i = 0; i < gpu.length; i++) { const e = Math.abs(gpu[i] - cpu[i]); maxErr = Math.max(maxErr, e); sumErr += e; }
  // How much the network changed the picture (vs plain bilinear), to show the check isn't trivial.
  const flat = cpuForward({ ...model, layers: model.layers.map((L, i) => (i === model.layers.length - 1 ? { ...L, w: L.w.map(() => 0), b: L.b.map(() => 0) } : L)) }, rgb, w, h);
  for (let i = 0; i < cpu.length; i++) sumDelta += Math.abs(cpu[i] - flat[i]);
  net.destroy(); tex.destroy(); out.destroy();
  return { maxErr, meanErr: sumErr / gpu.length, meanDelta: sumDelta / cpu.length, macs: net.macs };
}

async function bench(device, model, w, h, f16, iters = 30) {
  const net = await MetalHdrNet.create(device, model, { f16 });
  net.ensure(w, h);
  const { tex } = makeInput(device, Math.min(w, 64), Math.min(h, 64), 1);
  const inp = device.createTexture({ size: [w, h], format: 'rgba16float', usage: GPUTextureUsage.TEXTURE_BINDING | GPUTextureUsage.RENDER_ATTACHMENT });
  const out = device.createTexture({ size: [w * 2, h * 2], format: 'rgba16float', usage: GPUTextureUsage.RENDER_ATTACHMENT });
  const iv = inp.createView(), ov = out.createView();
  const run = async (n) => {
    for (let i = 0; i < n; i++) { const enc = device.createCommandEncoder(); net.encode(enc, iv, ov); device.queue.submit([enc.finish()]); }
    await device.queue.onSubmittedWorkDone();
  };
  await run(3);
  const t0 = performance.now();
  await run(iters);
  const ms = (performance.now() - t0) / iters;
  net.destroy(); tex.destroy(); inp.destroy(); out.destroy();
  return { ms, gmacs: (net.macs * w * h) / 1e9 };
}

window.runNnTests = async (benchConfigs = [], modelUrls = []) => {
  const realModels = await Promise.all(modelUrls.map((u) => fetch(u).then((r) => r.json())));
  const adapter = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' });
  const device = await adapter.requestDevice({ requiredFeatures: adapter.features.has('shader-f16') ? ['shader-f16'] : [] });
  const errors = [];
  device.addEventListener('uncapturederror', (e) => errors.push(e.error.message));
  const results = {};
  for (const f16 of [false, true]) {
    const p = f16 ? 'f16 ' : 'f32 ';
    results[`${p}small`] = await checkModel(device, randomModel(1, [1, 8, 4]), 21, 13, f16);
    results[`${p}deep`] = await checkModel(device, randomModel(2, [1, 16, 16, 12, 4]), 37, 23, f16);
    results[`${p}wide`] = await checkModel(device, randomModel(3, [1, 24, 20, 4], 3), 19, 17, f16); // >16 channels: split passes
    results[`${p}k5`] = await checkModel(device, randomModel(4, [1, 8, 8, 4], 5, { output: 'absolute', range: 'limited' }), 15, 11, f16);
    // ArtCNN shape: zero padding and a long skip (last layer's input = previous output + first layer's output)
    const sk = randomModel(5, [1, 8, 8, 8, 4], 3, { output: 'absolute', padding: 'zero' });
    sk.layers[3].addInput = 0;
    results[`${p}skip+zero`] = await checkModel(device, sk, 23, 15, f16);
    for (const m of realModels) results[`${p}${m.name}`] = await checkModel(device, m, 24, 16, f16);
  }
  results.bench = [];
  for (const [widths, w, h] of benchConfigs) {
    for (const f16 of [false, true]) results.bench.push({ widths: `${widths.join('-')} ${f16 ? 'f16' : 'f32'}`, w, h, ...(await bench(device, randomModel(9, widths), w, h, f16)) });
  }
  if (benchConfigs.length) {
    for (const m of realModels) for (const [w, h] of [[854, 480], [1280, 720], [1920, 1080]]) {
      for (const f16 of [false, true]) results.bench.push({ widths: `${m.name} ${f16 ? 'f16' : 'f32'}`, w, h, ...(await bench(device, m, w, h, f16)) });
    }
  }
  results.errors = errors;
  results.features = [...adapter.features];
  return results;
};
