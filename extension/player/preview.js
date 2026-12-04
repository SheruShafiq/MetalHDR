// Seek-bar thumbnails from a second, never-displayed <video> on the same blob
// URL (data-metalhdr-ignore, so content.js doesn't process it). Only one seek
// is in flight at a time and thumbnails are cached on a time grid, so hovering
// costs at most one keyframe decode per ~80 ms, and none when re-hovering.

const W = 192, H = 108, MAX_CACHE = 150, MIN_GAP_MS = 80;

export class SeekPreview {
  constructor(canvas) {
    this.canvas = canvas;
    this.ctx = canvas.getContext('2d');
    this.url = null;
    this.v = null;
    this.cache = new Map();
    this.want = null;
    this.busy = false;
    this.failed = false;
    this.drawn = null;
  }

  setSource(url) {
    this.url = url;
    for (const bmp of this.cache.values()) bmp.close();
    this.cache.clear();
    this.want = null;
    this.failed = false;
    this.drawn = null;
    if (this.v) { this.v.removeAttribute('src'); this.v.load(); this.v = null; }
    this.busy = false;
  }

  ensureVideo() {
    if (this.v || !this.url) return this.v;
    const v = document.createElement('video');
    v.setAttribute('data-metalhdr-ignore', '');
    v.muted = true;
    v.preload = 'auto';
    v.playsInline = true;
    v.addEventListener('seeked', () => this.onSeeked(v));
    v.addEventListener('error', () => { this.failed = true; this.busy = false; });
    if (/^https?:/.test(this.url)) v.crossOrigin = 'anonymous'; // the helper's file server (CORS), so frames stay readable
    v.src = this.url;
    this.v = v;
    return v;
  }

  // Show the thumbnail for time t (seconds) of a video `duration` long.
  request(t, duration) {
    if (!this.url || this.failed || !(duration > 0)) return false;
    const grid = Math.max(0.5, duration / 400);
    const slot = Math.round(t / grid);
    this.slot = slot;
    const hit = this.cache.get(slot);
    if (hit) { this.paint(hit, slot); return true; }
    this.want = { slot, t: Math.min(slot * grid, Math.max(0, duration - 0.1)) };
    this.pump();
    return true;
  }

  pump() {
    if (this.busy || !this.want) return;
    const v = this.ensureVideo();
    if (!v) return;
    const { slot, t } = this.want;
    this.want = null;
    this.busy = true;
    this.pendingSlot = slot;
    const go = () => { v.currentTime = t; };
    if (v.readyState >= 1) go(); else v.addEventListener('loadedmetadata', go, { once: true });
  }

  async onSeeked(v) {
    const slot = this.pendingSlot;
    try {
      if (v.videoWidth) {
        const bmp = await createImageBitmap(v, { resizeWidth: W, resizeHeight: H, resizeQuality: 'medium' });
        if (this.v === v) {
          this.cache.set(slot, bmp);
          if (this.cache.size > MAX_CACHE) { const k = this.cache.keys().next().value; this.cache.get(k).close(); this.cache.delete(k); }
          if (this.slot === slot || !this.drawn) this.paint(bmp, slot);
        } else bmp.close();
      }
    } catch { this.failed = !v.videoWidth; }
    setTimeout(() => { this.busy = false; this.pump(); }, MIN_GAP_MS);
  }

  paint(bmp, slot) {
    this.ctx.drawImage(bmp, 0, 0, this.canvas.width, this.canvas.height);
    this.drawn = slot;
  }
}
