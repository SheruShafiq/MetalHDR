// Plays a file through the MetalHDR Helper (native/): ffmpeg remuxes it to
// fragmented MP4 (copying what Chrome can decode, converting the rest:
// AC-3 / DTS / TrueHD audio to FLAC, MPEG-2 / VC-1 / MPEG-4 video to HEVC) and
// this feeds it to a MediaSource. Seeking outside what's buffered, or picking
// another audio track, restarts ffmpeg at that time.
import { MetalHelper } from '../helper-client.js';

let helperPromise = null;
// One helper connection for the player page (null if it isn't installed).
export function getHelper() {
  helperPromise ??= MetalHelper.connect('page').then((h) => {
    h.on('disconnect', () => { helperPromise = null; });
    return h;
  }, (e) => { helperPromise = null; throw e; });
  return helperPromise;
}

const AHEAD = 60, BEHIND = 30; // seconds kept buffered ahead of / behind the playhead
const supported = (mime) => typeof MediaSource !== 'undefined' && MediaSource.isTypeSupported(mime);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

export class HelperSource {
  // probe: the helper's probe result (tracks, server, id).
  constructor(video, probe) {
    this.video = video;
    this.probe = probe;
    this.v = probe.video.find((t) => t.index === probe.defaultVideo) || probe.video[0] || null;
    this.a = probe.audio.find((t) => t.index === probe.defaultAudio) || probe.audio[0] || null;
    this.ms = null;
    this.sb = null;
    this.ctl = null;
    this.gen = 0;
    this.lo = 0;
    this.done = false;
    this.error = null;
    this.onError = null;
    this.chooseModes();
    this.onSeeking = () => this.seeking();
    this.onTime = () => this.wake?.();
  }

  // What to copy and what to convert, from what this Chrome's MediaSource takes.
  chooseModes() {
    const v = this.v, a = this.a;
    if (v) {
      if (v.copy && supported(`video/mp4; codecs="${v.mime}"`)) { this.vMode = 'copy'; this.vMime = v.mime; }
      else if (supported(`video/mp4; codecs="${v.transcodeMime}"`)) { this.vMode = 'hevc'; this.vMime = v.transcodeMime; }
      else { this.vMode = 'h264'; this.vMime = 'avc1.640033'; }
    }
    if (a) {
      if (a.copy && supported(`audio/mp4; codecs="${a.mime}"`)) { this.aMode = 'copy'; this.aMime = a.mime; }
      else if (supported('audio/mp4; codecs="flac"')) { this.aMode = 'flac'; this.aMime = 'flac'; }
      else { this.aMode = 'aac'; this.aMime = 'mp4a.40.2'; }
    }
  }

  get mime() {
    return `${this.v ? 'video' : 'audio'}/mp4; codecs="${[this.v && this.vMime, this.a && this.aMime].filter(Boolean).join(',')}"`;
  }

  // What the info panel shows.
  get summary() {
    const what = (t, mode, kind) => (!t ? null : mode === 'copy' ? `${t.codec} (copied)` : `${t.codec} → ${mode === 'flac' ? 'FLAC' : mode === 'aac' ? 'AAC' : mode === 'hevc' ? 'HEVC' : 'H.264'} (${kind})`);
    return { video: what(this.v, this.vMode, 'VideoToolbox'), audio: what(this.a, this.aMode, 'lossless'), audioIndex: this.a?.index ?? null };
  }

  url(t) {
    const q = new URLSearchParams({ t: t.toFixed(3), v: this.v?.index ?? -1, a: this.a?.index ?? -1, vc: this.vMode || 'copy', ac: this.aMode || 'copy' });
    return `${this.probe.server}/stream/${this.probe.id}?${q}`;
  }

  // Attaches to the <video> and starts streaming at `start` seconds.
  attach(start = 0) {
    const ms = new MediaSource();
    this.ms = ms;
    this.objectUrl = URL.createObjectURL(ms);
    ms.addEventListener('sourceopen', () => {
      URL.revokeObjectURL(this.objectUrl);
      if (this.ms !== ms || this.sb) return;
      try {
        if (this.probe.duration > 0) ms.duration = this.probe.duration;
        this.sb = ms.addSourceBuffer(this.mime);
        this.sb.mode = 'segments';
      } catch (e) { this.fail(`MediaSource: ${e.message}`); return; }
      this.video.addEventListener('seeking', this.onSeeking);
      this.video.addEventListener('timeupdate', this.onTime);
      if (start > 0) this.video.currentTime = start;
      this.restart(start);
    }, { once: true });
    this.video.src = this.objectUrl;
    return this.objectUrl;
  }

  detach() {
    this.gen++;
    this.ctl?.abort();
    this.video.removeEventListener('seeking', this.onSeeking);
    this.video.removeEventListener('timeupdate', this.onTime);
    this.wake?.();
    this.ms = this.sb = null;
  }

  fail(msg) {
    if (this.error) return;
    this.error = msg;
    console.warn('[MetalHDR player] helper stream:', msg);
    this.onError?.(msg);
  }

  buffered(t) {
    const b = this.sb?.buffered;
    if (!b) return null;
    for (let i = 0; i < b.length; i++) if (b.start(i) <= t + 0.2 && t < b.end(i)) return { start: b.start(i), end: b.end(i) };
    return null;
  }

  seeking() {
    const t = this.video.currentTime;
    if (this.buffered(t)) return;
    // Data for it is on its way (the stream started at or before it and is close).
    const b = this.sb?.buffered;
    const fed = b?.length ? b.end(b.length - 1) : this.lo;
    if (!this.done && t >= this.lo - 0.01 && t <= fed + 4) return;
    this.restart(t);
  }

  async setAudio(index) {
    const a = this.probe.audio.find((t) => t.index === index);
    if (!a || a === this.a) return;
    const old = this.mime;
    this.a = a;
    this.chooseModes();
    const t = this.video.currentTime;
    await this.stop();
    if (this.mime !== old) {
      try { this.sb.changeType(this.mime); } catch (e) { this.fail(`changeType: ${e.message}`); return; }
    }
    this.restart(t, true);
  }

  async idle() { while (this.sb?.updating) await new Promise((r) => this.sb.addEventListener('updateend', r, { once: true })); }

  async stop() {
    this.gen++;
    this.ctl?.abort();
    this.wake?.();
    await this.idle();
    if (this.ms?.readyState === 'open') try { this.sb.abort(); } catch { /* not parsing */ }
  }

  // (Re)starts ffmpeg at t: drops what's buffered and appends the new stream.
  async restart(t, stopped = false) {
    if (!stopped) await this.stop();
    const gen = ++this.gen;
    const sb = this.sb;
    if (!sb) return;
    this.lo = t;
    this.done = false;
    try {
      if (sb.buffered.length) { sb.remove(0, Infinity); await this.idle(); }
    } catch { /* closed */ }
    if (gen !== this.gen) return;
    const ctl = new AbortController();
    this.ctl = ctl;
    let res;
    try {
      res = await fetch(this.url(t), { signal: ctl.signal });
      if (!res.ok) throw new Error(`${res.status} ${(await res.text()).slice(0, 200)}`);
    } catch (e) {
      if (gen === this.gen && e.name !== 'AbortError') this.fail(`can't start the stream: ${e.message}`);
      return;
    }
    const reader = res.body.getReader();
    let pending = [], size = 0;
    const flush = async () => {
      if (!size) return true;
      const buf = new Uint8Array(size);
      let o = 0;
      for (const p of pending) { buf.set(p, o); o += p.length; }
      pending = []; size = 0;
      for (let tries = 0; ; tries++) {
        if (gen !== this.gen) return false;
        try { sb.appendBuffer(buf); await this.idle(); return gen === this.gen; } catch (e) {
          if (e.name !== 'QuotaExceededError' || tries > 20) { this.fail(`append: ${e.message}`); return false; }
          await this.evict(true);
          await this.waitRoom(gen);
        }
      }
    };
    try {
      for (;;) {
        const { done, value } = await reader.read();
        if (gen !== this.gen) { reader.cancel().catch(() => {}); return; }
        if (done) break;
        pending.push(value); size += value.length;
        if (size < 256 * 1024 && !sb.updating) { if (!(await flush())) return; continue; }
        if (size >= 256 * 1024 && !(await flush())) return;
        await this.evict();
        await this.waitRoom(gen);
      }
      if (!(await flush())) return;
    } catch (e) {
      if (gen === this.gen && e.name !== 'AbortError') this.fail(`stream: ${e.message}`);
      return;
    }
    if (gen !== this.gen) return;
    this.done = true;
    await this.idle();
    if (gen === this.gen && this.ms?.readyState === 'open') try { this.ms.endOfStream(); } catch { /* still updating */ }
  }

  // Waits while enough is buffered ahead (ffmpeg blocks on the pipe meanwhile).
  async waitRoom(gen) {
    for (;;) {
      if (gen !== this.gen) return;
      const b = this.sb?.buffered;
      const end = b?.length ? b.end(b.length - 1) : 0;
      if (end - this.video.currentTime < AHEAD) return;
      await new Promise((r) => { this.wake = r; setTimeout(r, 1000); });
      this.wake = null;
    }
  }

  // Frees what's well behind the playhead.
  async evict(hard = false) {
    const sb = this.sb, b = sb?.buffered;
    if (!b?.length || sb.updating) return;
    const cut = this.video.currentTime - (hard ? 5 : BEHIND);
    if (b.start(0) < cut - (hard ? 0 : 10)) {
      try { sb.remove(0, cut); await this.idle(); this.lo = Math.max(this.lo, cut); } catch { /* closed */ }
    }
  }
}
