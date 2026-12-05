// MetalHDR content script.
//
// For every <video> on the page we put a WebGPU canvas exactly over the
// video's picture. Each time the video presents a new frame
// (requestVideoFrameCallback) we import that decoded frame at source
// resolution (importExternalTexture, zero-copy) and run three passes
// (see shaders.js): clean (deblock/deband) -> upscale (only when the picture
// is shown larger than the source) -> sharpen + inverse tone map into an
// rgba16float canvas with extended tone mapping, so values above 1.0 reach
// the XDR panel's EDR headroom.
(() => {
  'use strict';
  if (window.__metalHdrLoaded) return;
  window.__metalHdrLoaded = true;

  const LOG = '[MetalHDR]';
  // Test hooks: local test pages, and our own player page opened with ?test.
  // Release packages turn them off (tools/package-extension.mjs).
  const IS_TEST_HOST = METALHDR_TEST_HOOKS && (location.hostname === 'localhost' || location.hostname === '127.0.0.1'
    || (location.protocol === 'chrome-extension:' && new URLSearchParams(location.search).has('test')));
  let settings = { ...METALHDR_DEFAULTS };
  const sessions = new Map(); // HTMLVideoElement -> Session
  const MIN_W = 160, MIN_H = 90;  // CSS pixels

  // While our canvas shows the picture, the original <video> is made invisible
  // so the compositor doesn't draw the same frame twice. (An attribute plus
  // !important so the site's own inline style writes can't undo it.)
  const HIDE_CSS = 'video[data-metalhdr-active] { opacity: 0 !important; }';
  const style = document.createElement('style');
  style.textContent = HIDE_CSS;
  (document.head || document.documentElement).appendChild(style);
  // A video inside a shadow root isn't reached by the page's style sheet: give the root its own.
  const styledRoots = new WeakSet();
  function styleRoot(v) {
    const root = v.getRootNode();
    if (!(root instanceof ShadowRoot) || styledRoots.has(root)) return;
    styledRoots.add(root);
    const st = document.createElement('style');
    st.textContent = HIDE_CSS;
    root.appendChild(st);
  }

  // ---------- GPU (shared by all videos on the page) ----------
  let gpuPromise = null;
  function getGpu() {
    if (!gpuPromise) {
      gpuPromise = (async () => {
        if (!navigator.gpu) throw new Error('WebGPU unavailable in this browser');
        const adapter = await navigator.gpu.requestAdapter({ powerPreference: 'high-performance' });
        if (!adapter) throw new Error('No WebGPU adapter');
        // shader-f16 lets the neural upscaler do its math in half precision.
        const device = await adapter.requestDevice({ requiredFeatures: adapter.features.has('shader-f16') ? ['shader-f16'] : [] });
        device.lost.then((info) => {
          console.warn(LOG, 'GPU device lost:', info.message);
          gpuPromise = null;
          for (const s of sessions.values()) s.destroy();
          sessions.clear();
          if (info.reason !== 'destroyed') scan();
        });
        device.addEventListener('uncapturederror', (e) => console.error(LOG, 'GPU error:', e.error.message));
        const make = (code, format = 'rgba16float') => {
          const module = device.createShaderModule({ code });
          return device.createRenderPipelineAsync({
            layout: 'auto',
            vertex: { module, entryPoint: 'vs' },
            fragment: { module, entryPoint: 'fs', targets: [{ format }] },
            primitive: { topology: 'triangle-list' },
          });
        };
        const [clean, lum, upscale, resample, final] = await Promise.all([
          make(METALHDR_WGSL_CLEAN), make(METALHDR_WGSL_LUM, 'r16float'),
          make(METALHDR_WGSL_UPSCALE), make(METALHDR_WGSL_RESAMPLE), make(METALHDR_WGSL_FINAL),
        ]);
        const sampler = device.createSampler({ magFilter: 'linear', minFilter: 'linear' });
        const dummy = device.createTexture({ size: [1, 1], format: 'rgba16float', usage: GPUTextureUsage.TEXTURE_BINDING });
        const gpu = { device, pipelines: { clean, lum, upscale, resample, final }, sampler, dummy, dummyView: dummy.createView(), nets: new Map() };
        return gpu;
      })();
      gpuPromise.catch((e) => console.error(LOG, e));
    }
    return gpuPromise;
  }

  // ---------- Neural upscaler models ----------
  // Loaded (and compiled) on first use in the background; until a model is
  // ready, or if it fails, videos use the classic upscaler.
  function getNet(gpu, name) {
    const entry = gpu.nets.get(name);
    if (entry) return entry.net;
    const e = { net: null };
    gpu.nets.set(name, e);
    (async () => {
      const res = await fetch(chrome.runtime.getURL(`models/${name}.json`));
      if (!res.ok) throw new Error(`model fetch ${res.status}`);
      const model = await res.json();
      e.net = await MetalHdrNet.create(gpu.device, model);
      console.info(LOG, `neural upscaler ready: ${model.name} (${e.net.macs} MAC per source pixel${e.net.f16 ? ', f16' : ''})`);
      for (const s of sessions.values()) s.refresh();
    })().catch((err) => console.warn(LOG, `neural upscaler ${name} unavailable, using classic:`, err?.message ?? err));
    return null;
  }

  // ---------- Session (one per video element) ----------
  class Session {
    constructor(video, gpu) {
      this.video = video;
      this.gpu = gpu;
      this.dead = false;
      this.error = null;
      this.hdrSource = null;      // null = unknown, else transfer string
      this.hdrCheckKey = '';
      this.upscaling = false;
      this.stats = { frames: 0, missed: 0, lastPresented: null, fps: 0, windowStart: performance.now(), windowFrames: 0, cpuMs: 0, gpuMs: 0 };

      const { device } = gpu;
      this.canvas = document.createElement('canvas');
      this.canvas.className = 'metalhdr-canvas';
      Object.assign(this.canvas.style, {
        position: 'absolute', pointerEvents: 'none', margin: '0', padding: '0',
        border: '0', display: 'none',
      });
      this.hud = document.createElement('div');
      this.hud.className = 'metalhdr-hud';
      Object.assign(this.hud.style, {
        position: 'absolute', pointerEvents: 'none', zIndex: '2147483647',
        font: '11px/1.35 ui-monospace, Menlo, monospace', color: '#fff',
        background: 'rgba(0,0,0,0.6)', padding: '4px 6px', borderRadius: '4px',
        whiteSpace: 'pre', display: 'none',
      });
      styleRoot(video);
      video.insertAdjacentElement('afterend', this.canvas);
      this.canvas.insertAdjacentElement('afterend', this.hud);

      this.ctx = this.canvas.getContext('webgpu');
      this.ctx.configure({
        device,
        format: 'rgba16float',
        colorSpace: 'display-p3', // XDR panels are P3; lets Wide color go beyond Rec.709
        toneMapping: { mode: 'extended' },
        alphaMode: 'opaque',
        // COPY_SRC only on the local test page (lets tests read back real HDR values).
        usage: GPUTextureUsage.RENDER_ATTACHMENT | (IS_TEST_HOST ? GPUTextureUsage.COPY_SRC : 0),
      });
      const cfg = this.ctx.getConfiguration ? this.ctx.getConfiguration() : null;
      this.extended = cfg ? cfg.toneMapping?.mode === 'extended' : null;

      const ub = (size) => device.createBuffer({ size, usage: GPUBufferUsage.UNIFORM | GPUBufferUsage.COPY_DST });
      this.ubClean = ub(32);
      this.ubUp = ub(16);
      this.ubFinal = ub(80);
      this.ubLum = ub(16);
      this.ubNn = ub(16);
      this.nn = null;          // neural runner (own feature textures)
      this.nnTex = null;       // 2x neural result
      this.neural = false;
      this.cleanTex = null;
      this.upTex = null;
      this.lumTex = null;
      this.upBind = null;
      this.lumBind = null;

      this.onFrame = this.onFrame.bind(this);
      this.refresh = this.refresh.bind(this);
      this.ro = new ResizeObserver(this.refresh);
      this.ro.observe(video);
      for (const ev of ['loadeddata', 'seeked', 'resize', 'emptied']) video.addEventListener(ev, this.refresh);
      window.addEventListener('resize', this.refresh);
      document.addEventListener('fullscreenchange', this.refresh);

      // Layout is NOT measured per frame (that forces a synchronous layout of
      // the whole page 30-60x/s). Resize/fullscreen events cover most changes;
      // this slow poll catches pure position moves.
      this.layoutTimer = setInterval(() => { if (this.shown) this.layout(); }, 500);
      this.shown = false;

      this.rvfcId = video.requestVideoFrameCallback(this.onFrame);
      this.refresh();
    }

    setShown(on) {
      // (refresh() shows the canvas to measure it, so set display even when unchanged.)
      this.shown = on;
      this.canvas.style.display = on ? 'block' : 'none';
      const hide = on && settings.hideOriginal;
      if (hide !== this.video.hasAttribute('data-metalhdr-active')) {
        if (hide) this.video.setAttribute('data-metalhdr-active', '');
        else this.video.removeAttribute('data-metalhdr-active');
      }
    }

    // HDR sources (PQ/HLG) are left to Chrome's native HDR path, like NVIDIA
    // skips them. Checked once per source/resolution change.
    checkHdrSource() {
      const v = this.video;
      const key = `${v.currentSrc}|${v.videoWidth}x${v.videoHeight}`;
      if (key === this.hdrCheckKey) return;
      this.hdrCheckKey = key;
      this.hdrSource = null;
      try {
        const vf = new VideoFrame(v);
        this.hdrSource = vf.colorSpace?.transfer || 'unknown';
        vf.close();
      } catch {
        this.hdrSource = 'unknown';
      }
    }
    isHdrSource() { return this.hdrSource === 'pq' || this.hdrSource === 'hlg'; }

    active() {
      const v = this.video;
      if (!(settings.enabled && !this.error && v.isConnected && v.readyState >= 2 && v.videoWidth > 0)) return false;
      // If the <video> element itself is fullscreen, our overlay can't follow it.
      if (document.fullscreenElement === v) return false;
      this.checkHdrSource();
      return !this.isHdrSource();
    }

    // Position the canvas over the video's actual picture (object-fit aware).
    layout() {
      const v = this.video;
      const parent = this.canvas.offsetParent;
      if (!parent) return false;
      const vr = v.getBoundingClientRect();
      // Small videos (previews, thumbnails, decorations) aren't worth the GPU time.
      if (vr.width < MIN_W || vr.height < MIN_H) return false;
      const pr = parent.getBoundingClientRect();

      let dx = 0, dy = 0, dw = vr.width, dh = vr.height;
      const fit = getComputedStyle(v).objectFit;
      if (fit !== 'fill') { // 'contain' (default) / 'scale-down' fit inside; 'cover' fills and overflows (parent clips)
        const s = (fit === 'cover' ? Math.max : Math.min)(vr.width / v.videoWidth, vr.height / v.videoHeight);
        dw = v.videoWidth * s;
        dh = v.videoHeight * s;
        dx = (vr.width - dw) / 2;
        dy = (vr.height - dh) / 2;
      }
      const left = vr.left - pr.left - parent.clientLeft + parent.scrollLeft + dx;
      const top = vr.top - pr.top - parent.clientTop + parent.scrollTop + dy;
      const st = this.canvas.style;
      st.left = `${left}px`; st.top = `${top}px`;
      st.width = `${dw}px`; st.height = `${dh}px`;
      // (With object-fit: cover the picture overflows; keep the HUD on screen.)
      this.hud.style.left = `${Math.max(left, vr.left - pr.left) + 8}px`;
      this.hud.style.top = `${Math.max(top, vr.top - pr.top) + 8}px`;

      const dpr = window.devicePixelRatio || 1;
      const w = Math.max(1, Math.round(dw * dpr));
      const h = Math.max(1, Math.round(dh * dpr));
      if (this.canvas.width !== w || this.canvas.height !== h) {
        this.canvas.width = w;
        this.canvas.height = h;
      }
      return true;
    }

    // Called on layout/settings changes (also while paused, when no new frames arrive).
    refresh() {
      if (this.dead) return;
      if (!this.active()) {
        this.setShown(false);
        this.updateHud();
        return;
      }
      // Canvas must be in layout (display:block) to measure its offsetParent;
      // the video is only hidden once we've actually drawn a frame.
      this.canvas.style.display = 'block';
      if (this.layout() && this.render()) this.setShown(true);
      else this.setShown(false);
      this.updateHud();
    }

    onFrame(now, meta) {
      if (this.dead) return;
      this.rvfcId = this.video.requestVideoFrameCallback(this.onFrame);
      const s = this.stats;
      if (s.lastPresented !== null && meta.presentedFrames > s.lastPresented + 1) {
        s.missed += meta.presentedFrames - s.lastPresented - 1;
      }
      s.lastPresented = meta.presentedFrames;
      s.windowFrames++;
      this.tickStats();
      if (!this.active()) { this.setShown(false); return; }
      if (!this.shown) { this.refresh(); if (!this.shown) return; }
      else if (!this.render()) return;
      s.frames++;
    }

    // Once a second: fps (of presented video frames) and HUD refresh. Runs
    // even while the effect is off so the HUD can be used for A/B drop rates.
    tickStats() {
      const s = this.stats;
      const t = performance.now();
      if (t - s.windowStart >= 1000) {
        s.fps = (s.windowFrames * 1000) / (t - s.windowStart);
        s.windowStart = t;
        s.windowFrames = 0;
        this.updateHud();
      }
    }

    ensureTextures(sw, sh, ow, oh, upscale, net) {
      const { device, pipelines } = this.gpu;
      const usage = GPUTextureUsage.RENDER_ATTACHMENT | GPUTextureUsage.TEXTURE_BINDING;
      let changed = false;
      if (!this.cleanTex || this.cleanTex.width !== sw || this.cleanTex.height !== sh) {
        this.cleanTex?.destroy();
        this.cleanTex = device.createTexture({ size: [sw, sh], format: 'rgba16float', usage });
        this.cleanView = this.cleanTex.createView();
        changed = true;
      }
      if (upscale && (!this.upTex || this.upTex.width !== ow || this.upTex.height !== oh)) {
        this.upTex?.destroy();
        this.upTex = device.createTexture({ size: [ow, oh], format: 'rgba16float', usage });
        this.upView = this.upTex.createView();
        changed = true;
      }
      if (changed || !this.upBind) {
        this.upBind = device.createBindGroup({
          layout: pipelines.upscale.getBindGroupLayout(0),
          entries: [
            { binding: 0, resource: this.cleanView },
            { binding: 1, resource: { buffer: this.ubUp } },
          ],
        });
      }
      // Neural 2x result (source x2) and the passes that scale it to the output.
      if (net) {
        if (!this.nn || Object.getPrototypeOf(this.nn) !== net) { this.nn?.destroy(); this.nn = net.runner(); }
        this.nn.ensure(sw, sh);
        if (!this.nnTex || this.nnTex.width !== sw * 2 || this.nnTex.height !== sh * 2) {
          this.nnTex?.destroy();
          this.nnTex = device.createTexture({ size: [sw * 2, sh * 2], format: 'rgba16float', usage });
          this.nnView = this.nnTex.createView();
          const entries = [{ binding: 0, resource: this.nnView }, { binding: 1, resource: { buffer: this.ubNn } }];
          this.nnUpBind = device.createBindGroup({ layout: pipelines.upscale.getBindGroupLayout(0), entries });
          this.nnRsBind = device.createBindGroup({ layout: pipelines.resample.getBindGroupLayout(0), entries });
        }
      }
      // 1/16-resolution brightness map for Specular pop.
      const lw = Math.ceil(sw / 16), lh = Math.ceil(sh / 16);
      if (!this.lumTex || this.lumTex.width !== lw || this.lumTex.height !== lh || changed) {
        if (!this.lumTex || this.lumTex.width !== lw || this.lumTex.height !== lh) {
          this.lumTex?.destroy();
          this.lumTex = device.createTexture({ size: [lw, lh], format: 'r16float', usage });
          this.lumView = this.lumTex.createView();
        }
        this.lumBind = device.createBindGroup({
          layout: pipelines.lum.getBindGroupLayout(0),
          entries: [
            { binding: 0, resource: this.cleanView },
            { binding: 1, resource: { buffer: this.ubLum } },
          ],
        });
      }
    }

    render() {
      const { device, pipelines, sampler, dummy } = this.gpu;
      const v = this.video;
      const t0 = performance.now();
      let ext;
      try {
        ext = device.importExternalTexture({ source: v });
      } catch (e) {
        // e.g. SecurityError for cross-origin/DRM video; we can't touch those frames.
        this.error = `${e.name}: ${e.message}`;
        console.warn(LOG, 'cannot import video frame:', e);
        this.setShown(false);
        this.updateHud();
        return false;
      }

      const sw = v.videoWidth, sh = v.videoHeight;
      const ow = this.canvas.width, oh = this.canvas.height;
      const level = metalHdrVsrLevel(settings.vsr, sh);
      const vsr = METALHDR_VSR_LEVELS[level] || METALHDR_VSR_LEVELS[0];
      const upscale = level > 0 && ow >= sw * METALHDR_UPSCALE_MIN && oh >= sh * METALHDR_UPSCALE_MIN;
      // Neural: the network doubles the source, then that is scaled to the output.
      const wantNeural = upscale && settings.upscaler === 'neural' && !!vsr.model && sw * sh <= METALHDR_NEURAL_MAX_PIXELS
        && ow >= sw * METALHDR_NEURAL_MIN && oh >= sh * METALHDR_NEURAL_MIN;
      const net = wantNeural ? getNet(this.gpu, vsr.model) : null;
      const neural = !!net;
      this.upscaling = upscale;
      this.neural = neural ? net.model.name : null;
      this.vsrLevel = level;
      this.ensureTextures(sw, sh, ow, oh, upscale, neural ? net : null);

      // BT.709/601 sources: CLEAN converts Chrome's sRGB re-encoding back to the
      // raw signal and everything after it works on that.
      const raw = this.hdrSource === 'bt709' || this.hdrSource === 'smpte170m';

      // Uniforms.
      const c = new DataView(new ArrayBuffer(32));
      c.setFloat32(0, sw, true); c.setFloat32(4, sh, true);
      c.setFloat32(8, neural ? vsr.nnDeblock : vsr.deblock, true);
      c.setFloat32(12, settings.hdr && settings.deband ? 1 : 0, true);
      c.setFloat32(16, 3.0 / 255.0, true);
      c.setFloat32(20, Math.max(4, 16 * sh / 1080), true);
      c.setFloat32(24, raw ? 1 : 0, true);
      device.queue.writeBuffer(this.ubClean, 0, c.buffer);
      if (upscale) {
        device.queue.writeBuffer(this.ubUp, 0, new Float32Array([sw, sh, ow, oh]));
      }
      const f = new DataView(new ArrayBuffer(80));
      f.setFloat32(0, ow, true); f.setFloat32(4, oh, true);
      f.setUint32(8, upscale ? 1 : 0, true);
      f.setUint32(12, { normal: 0, split: 1, 'edr-test': 2 }[settings.view] ?? 0, true);
      f.setFloat32(16, neural ? vsr.nnSharpen : vsr.sharpen, true);
      f.setUint32(20, settings.hdr ? 1 : 0, true);
      const lk = curveParams();
      f.setFloat32(24, lk.gamma, true);
      f.setFloat32(28, lk.paperWhite, true);
      f.setFloat32(32, lk.pRel, true);
      f.setFloat32(36, lk.peak, true);
      f.setFloat32(40, lk.saturation, true);
      f.setFloat32(44, lk.colorMix, true);
      f.setUint32(48, raw ? 1 : 0, true);
      f.setFloat32(52, lk.wideColor, true);
      const specPop = settings.hdr ? lk.specPop : 0;
      f.setFloat32(56, specPop, true);
      f.setFloat32(60, lk.toe, true);
      f.setFloat32(64, lk.black, true);
      f.setFloat32(68, lk.areaLimit, true);
      device.queue.writeBuffer(this.ubFinal, 0, f.buffer);
      const useLum = settings.hdr;   // Specular pop and the frame's mean brightness
      if (useLum) device.queue.writeBuffer(this.ubLum, 0, new Float32Array([sw, sh, raw ? 1 : 0, 0]));

      const enc = device.createCommandEncoder();
      const draw = (pipeline, bind, view) => {
        const pass = enc.beginRenderPass({
          colorAttachments: [{ view, loadOp: 'clear', storeOp: 'store', clearValue: { r: 0, g: 0, b: 0, a: 1 } }],
        });
        pass.setPipeline(pipeline);
        pass.setBindGroup(0, bind);
        pass.draw(3);
        pass.end();
      };

      // 1. clean (source res)
      draw(pipelines.clean, device.createBindGroup({
        layout: pipelines.clean.getBindGroupLayout(0),
        entries: [
          { binding: 0, resource: ext },
          { binding: 1, resource: { buffer: this.ubClean } },
        ],
      }), this.cleanView);

      // 1b. local brightness map (1/16 res), only when Specular pop is on
      if (useLum) draw(pipelines.lum, this.lumBind, this.lumView);

      // 2. upscale (output res)
      if (neural) {
        this.nn.encode(enc, this.cleanView, this.nnView, vsr.nnGain);
        device.queue.writeBuffer(this.ubNn, 0, new Float32Array([sw * 2, sh * 2, ow, oh]));
        const easu = ow >= sw * 2 * METALHDR_UPSCALE_MIN;
        draw(easu ? pipelines.upscale : pipelines.resample, easu ? this.nnUpBind : this.nnRsBind, this.upView);
      } else if (upscale) {
        draw(pipelines.upscale, this.upBind, this.upView);
      }

      // 3. sharpen + HDR (output res) -> canvas
      const canvasTex = this.ctx.getCurrentTexture();
      draw(pipelines.final, device.createBindGroup({
        layout: pipelines.final.getBindGroupLayout(0),
        entries: [
          { binding: 0, resource: sampler },
          { binding: 1, resource: ext },
          { binding: 2, resource: this.cleanView },
          { binding: 3, resource: upscale ? this.upView : this.gpu.dummyView },
          { binding: 4, resource: { buffer: this.ubFinal } },
          { binding: 5, resource: useLum ? this.lumView : this.gpu.dummyView },
        ],
      }), canvasTex.createView());

      const readback = this.pendingReadback ? this.encodeReadback(enc, canvasTex) : null;
      device.queue.submit([enc.finish()]);
      if (readback) this.finishReadback(readback);

      const t1 = performance.now();
      this.stats.cpuMs = this.stats.cpuMs * 0.9 + (t1 - t0) * 0.1;
      device.queue.onSubmittedWorkDone().then(() => {
        this.stats.gpuMs = this.stats.gpuMs * 0.9 + (performance.now() - t1) * 0.1;
      });
      return true;
    }

    // ----- test-only readback of the real fp16 output (localhost only) -----
    encodeReadback(enc, tex) {
      const req = this.pendingReadback;
      this.pendingReadback = null;
      const w = tex.width, h = tex.height;
      const bytesPerRow = Math.ceil((w * 8) / 256) * 256;
      const buffer = this.gpu.device.createBuffer({ size: bytesPerRow * h, usage: GPUBufferUsage.COPY_DST | GPUBufferUsage.MAP_READ });
      enc.copyTextureToBuffer({ texture: tex }, { buffer, bytesPerRow }, [w, h]);
      return { req, buffer, w, h, bytesPerRow };
    }

    async finishReadback({ req, buffer, w, h, bytesPerRow }) {
      await buffer.mapAsync(GPUMapMode.READ);
      const u16 = new Uint16Array(buffer.getMappedRange());
      const half = (x) => {
        const s = x & 0x8000 ? -1 : 1, e = (x >> 10) & 31, m = x & 1023;
        if (e === 0) return s * 2 ** -14 * (m / 1024);
        if (e === 31) return m ? NaN : s * Infinity;
        return s * 2 ** (e - 15) * (1 + m / 1024);
      };
      const toLin = (x) => { const a = Math.abs(x); return Math.sign(x) * (a <= 0.04045 ? a / 12.92 : ((a + 0.055) / 1.055) ** 2.4); };
      const stride = bytesPerRow / 2;
      const px = (x, y) => { const o = y * stride + x * 4; return [half(u16[o]), half(u16[o + 1]), half(u16[o + 2])].map(toLin); };
      let maxLin = 0, sum = 0, n = 0;
      for (let y = 0; y < h; y += 2) for (let x = 0; x < w; x += 2) {
        const p = px(x, y);
        maxLin = Math.max(maxLin, p[0], p[1], p[2]);
        sum += 0.2126 * p[0] + 0.7152 * p[1] + 0.0722 * p[2];
        n++;
      }
      const points = (req.points || []).map(([u, v]) => px(Math.min(w - 1, Math.floor(u * w)), Math.min(h - 1, Math.floor(v * h))));
      buffer.unmap();
      buffer.destroy();
      window.postMessage({ metalHdrReadbackResult: { w, h, maxLin, meanLuma: sum / n, points, upscaling: this.upscaling } }, '*');
    }

    updateHud() {
      const r = this.video.getBoundingClientRect();
      if (!settings.showHud || this.dead || !this.video.isConnected || r.width < MIN_W || r.height < MIN_H) { this.hud.style.display = 'none'; return; }
      const v = this.video;
      const q = v.getVideoPlaybackQuality ? v.getVideoPlaybackQuality() : null;
      const s = this.stats;
      const scale = v.videoWidth ? this.canvas.width / v.videoWidth : 0;
      const hdrLine = !settings.enabled ? 'OFF'
        : this.isHdrSource() ? `HDR source (${this.hdrSource}): bypass, native HDR`
        : settings.hdr ? `HDR peak ${Math.round(curveParams().peakNits)} nits  mid grey ${settings.midGreyNits}  (SDR white ~${Math.round(curveParams().sdrWhite)})${settings.deband ? '  deband' : ''}`
        : 'HDR off';
      const lvl = this.vsrLevel ?? metalHdrVsrLevel(settings.vsr, v.videoHeight);
      const vsrName = settings.vsr < 0 ? `VSR auto->${lvl}` : `VSR ${lvl}`;
      const vsrLine = lvl === 0 ? 'VSR off'
        : this.upscaling ? `${vsrName}  ${this.neural ? `neural (${this.neural})` : 'classic'} upscaling ${scale.toFixed(2)}x`
        : `${vsrName}  cleanup only (${scale.toFixed(2)}x)`;
      const lines = [
        `MetalHDR  ${hdrLine}${settings.view !== 'normal' ? `  [${settings.view}]` : ''}`,
        `${vsrLine}`,
        `src ${v.videoWidth}x${v.videoHeight} (${this.hdrSource ?? '?'})  ->  out ${this.canvas.width}x${this.canvas.height}`,
        `${s.fps.toFixed(1)} fps  missed ${s.missed}  hide-original ${settings.hideOriginal ? 'on' : 'off'}`,
        // This is the number YouTube watches to decide its quality cap.
        `chrome dropped ${q ? `${q.droppedVideoFrames}/${q.totalVideoFrames} (${(100 * q.droppedVideoFrames / Math.max(1, q.totalVideoFrames)).toFixed(1)}%)` : '?'}`,
        `cpu ${s.cpuMs.toFixed(2)} ms  gpu<= ${s.gpuMs.toFixed(2)} ms`,
        `canvas extended: ${this.extended === null ? '?' : this.extended ? 'yes' : 'NO'}  display HDR: ${matchMedia('(dynamic-range: high)').matches ? 'yes' : 'no'}`,
        brightnessLine(),
      ];
      if (this.error) lines.push(`error: ${this.error}`);
      this.hud.textContent = lines.join('\n');
      this.hud.style.display = 'block';
    }

    destroy() {
      this.dead = true;
      clearInterval(this.layoutTimer);
      this.video.removeAttribute('data-metalhdr-active');
      try { this.video.cancelVideoFrameCallback(this.rvfcId); } catch {}
      this.ro.disconnect();
      for (const ev of ['loadeddata', 'seeked', 'resize', 'emptied']) this.video.removeEventListener(ev, this.refresh);
      window.removeEventListener('resize', this.refresh);
      document.removeEventListener('fullscreenchange', this.refresh);
      try { this.ctx.unconfigure(); } catch {}
      this.canvas.remove();
      this.hud.remove();
      for (const b of [this.ubClean, this.ubUp, this.ubFinal, this.ubLum, this.ubNn]) b.destroy();
      this.nn?.destroy();
      this.nnTex?.destroy();
      this.cleanTex?.destroy();
      this.upTex?.destroy();
      this.lumTex?.destroy();
    }
  }

  // ---------- Discovery ----------
  // Every <video> on any site, including ones inside open shadow roots (web-component
  // players). Walking shadow roots means visiting every element, so it runs at most
  // every few seconds; the page's own videos are found at once.
  let scanQueued = false, lastDeep = 0;
  function shadowVideos() {
    const out = [];
    const walk = (root) => {
      for (const el of root.querySelectorAll('*')) {
        if (el.shadowRoot) { out.push(...el.shadowRoot.querySelectorAll('video')); walk(el.shadowRoot); }
      }
    };
    walk(document);
    return out;
  }
  async function scan() {
    scanQueued = false;
    for (const [v, s] of sessions) {
      if (!v.isConnected) { s.destroy(); sessions.delete(v); }
    }
    const videos = [...document.querySelectorAll('video')];
    if (performance.now() - lastDeep > 3000) { lastDeep = performance.now(); videos.push(...shadowVideos()); }
    if (!videos.length) return;
    let gpu;
    try { gpu = await getGpu(); } catch { return; }
    for (const v of videos) {
      // Pages can opt a <video> out (e.g. the player's hidden seek-preview video).
      if (!sessions.has(v) && v.isConnected && !v.hasAttribute('data-metalhdr-ignore')) {
        sessions.set(v, new Session(v, gpu));
        console.info(LOG, 'attached to video', v);
      }
    }
  }
  function queueScan() {
    if (scanQueued) return;
    scanQueued = true;
    setTimeout(scan, 100);
  }
  new MutationObserver(queueScan).observe(document.documentElement, { childList: true, subtree: true });
  // Mutations inside shadow roots aren't observed; a video starting to play there is found here.
  setInterval(() => { if (document.visibilityState === 'visible') queueScan(); }, 3000);

  // ---------- Settings ----------
  // live: what the MetalHDR Helper reports (macOS brightness, EDR headroom),
  // via the background worker; null without the helper.
  let live = null;
  let curveCache = null;
  let curveKey = '';
  function liveDisplay() { return metalHdrLiveDisplay(live, window); }
  function curveParams() {
    const d = liveDisplay();
    // The window can move to another display, so the cache is keyed by it.
    const key = d ? `${d.id}:${d.linear}:${d.edrPotential}` : '';
    if (!curveCache || key !== curveKey) { curveCache = metalHdrLook(settings, d); curveKey = key; }
    return curveCache;
  }
  function brightnessLine() {
    const d = liveDisplay();
    if (settings.brightnessAuto && d && Number.isFinite(d.linear)) {
      return `brightness auto ${Math.round(d.brightness * 100)}% (helper)  EDR headroom now ${d.edrNow}x, max ${d.edrPotential}x`;
    }
    return `brightness manual ${settings.brightness}%${live?.connected || !metalHdrCanUseHelper() ? '' : '  (MetalHDR Helper not connected)'}`;
  }
  function setLive(v) {
    live = v ?? null;
    applySettings();
  }
  try {
    chrome.storage.session.get('metalHdrLive').then((r) => setLive(r.metalHdrLive), () => {});
  } catch { /* no session-storage access yet; the worker's reply below covers it */ }
  // Also wakes the background worker, which connects to the helper.
  chrome.runtime.sendMessage({ metalHdrHelper: 'status' }).then(setLive, () => {});
  function applySettings() {
    curveCache = null;
    for (const s of sessions.values()) s.refresh();
  }
  chrome.storage.sync.get(METALHDR_DEFAULTS, (stored) => {
    const m = metalHdrMigrate(stored);
    if (m) chrome.storage.sync.set(m);
    settings = { ...METALHDR_DEFAULTS, ...stored, ...(m ?? {}) };
    curveCache = null;
    scan();
  });
  chrome.storage.onChanged.addListener((changes, area) => {
    if (area === 'session' && changes.metalHdrLive) return setLive(changes.metalHdrLive.newValue);
    if (area !== 'sync') return;
    for (const [k, { newValue }] of Object.entries(changes)) {
      settings[k] = newValue === undefined ? METALHDR_DEFAULTS[k] : newValue;
    }
    applySettings();
  });

  // Alt+Shift+H: toggle on/off for quick A/B comparison.
  window.addEventListener('keydown', (e) => {
    if (e.altKey && e.shiftKey && !e.metaKey && !e.ctrlKey && e.code === 'KeyH') {
      e.preventDefault();
      e.stopPropagation();
      chrome.storage.sync.set({ enabled: !settings.enabled });
    }
  }, true);

  // Test hooks (localhost pages only): change settings, read back output.
  if (IS_TEST_HOST) {
    window.addEventListener('message', (e) => {
      if (e.source !== window || !e.data) return;
      if (e.data.metalHdrSet) chrome.storage.sync.set(e.data.metalHdrSet);
      if (e.data.metalHdrReadback) {
        const s = sessions.values().next().value;
        if (s) { s.pendingReadback = e.data.metalHdrReadback; s.refresh(); }
      }
    });
  }
})();
