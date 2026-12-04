// Web Audio processing for the player's <video>: volume above 100%, a night
// mode compressor and an audio delay.
//
// The graph is only built once one of those is used: routing a media element
// through Web Audio can't be undone, adds a little output latency, and needs
// a running AudioContext (autoplay rules), so plain playback stays untouched.
//
//   element -> DelayNode -> [compressor -> make-up gain] -> GainNode -> speakers

export const MAX_AUDIO_DELAY = 5; // s

export class AudioFx {
  constructor(video) {
    this.video = video;
    this.ctx = null;
    this.error = null;
    this.volume = 1;   // 0..2
    this.night = false;
    this.delay = 0;    // s, >= 0
    // A context created without a user gesture starts suspended; resume on the next one.
    const resume = () => { if (this.ctx?.state === 'suspended') this.ctx.resume().catch(() => {}); };
    for (const ev of ['pointerdown', 'keydown']) window.addEventListener(ev, resume, true);
    video.addEventListener('play', resume);
  }

  get active() { return !!this.ctx; }
  get needed() { return this.volume > 1 || this.night || this.delay > 0; }

  build() {
    if (this.ctx || this.error) return !!this.ctx;
    try {
      const ctx = new AudioContext();
      const src = ctx.createMediaElementSource(this.video);
      this.delayNode = ctx.createDelay(MAX_AUDIO_DELAY);
      // Night mode: squeeze explosions and lift dialogue (fixed ratio, quick
      // attack, slow release so it doesn't pump), then make up the lost level.
      this.comp = ctx.createDynamicsCompressor();
      this.comp.threshold.value = -30;
      this.comp.knee.value = 20;
      this.comp.ratio.value = 6;
      this.comp.attack.value = 0.005;
      this.comp.release.value = 0.35;
      this.makeup = ctx.createGain();
      this.makeup.gain.value = 2; // +6 dB
      this.gain = ctx.createGain();
      src.connect(this.delayNode);
      this.gain.connect(ctx.destination);
      this.src = src;
      this.ctx = ctx;
      this.route();
      if (ctx.state === 'suspended') ctx.resume().catch(() => {});
      return true;
    } catch (e) {
      this.error = String(e?.message || e);
      console.warn('[MetalHDR player] audio graph unavailable:', e);
      return false;
    }
  }

  buildOnGesture() {
    if (this.waiting) return;
    this.waiting = true;
    const go = () => {
      window.removeEventListener('pointerdown', go, true);
      window.removeEventListener('keydown', go, true);
      this.waiting = false;
      this.apply();
    };
    window.addEventListener('pointerdown', go, true);
    window.addEventListener('keydown', go, true);
  }

  route() {
    if (!this.ctx) return;
    this.delayNode.disconnect();
    this.comp.disconnect();
    this.makeup.disconnect();
    if (this.night) {
      this.delayNode.connect(this.comp);
      this.comp.connect(this.makeup);
      this.makeup.connect(this.gain);
    } else {
      this.delayNode.connect(this.gain);
    }
  }

  // Apply the current settings, building the graph if they need it. Without
  // a user gesture yet (e.g. a saved 150% volume at page load) the context
  // would start suspended and silence the video, so wait for one.
  apply() {
    if (this.needed && !this.ctx) {
      if (navigator.userActivation && !navigator.userActivation.hasBeenActive) this.buildOnGesture();
      else this.build();
    }
    this.video.volume = Math.min(this.volume, 1);
    if (!this.ctx) return;
    const t = this.ctx.currentTime;
    this.gain.gain.setTargetAtTime(Math.max(this.volume, 1), t, 0.02);
    this.delayNode.delayTime.setTargetAtTime(this.delay, t, 0.02);
    this.route();
  }

  // Test hook: a tap on the output so tests can see that sound flows.
  analyser() {
    if (!this.build()) return null;
    if (!this.an) {
      this.an = this.ctx.createAnalyser();
      this.an.fftSize = 4096;
      this.gain.connect(this.an);
    }
    return this.an;
  }

  state() {
    return { built: !!this.ctx, state: this.ctx?.state ?? null, volume: this.volume, gain: this.gain?.gain.value ?? null,
      night: this.night, compressorConnected: !!this.ctx && this.night, delay: this.delayNode?.delayTime.value ?? 0, error: this.error };
  }
}
