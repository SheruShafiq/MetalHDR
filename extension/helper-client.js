// Connection to the MetalHDR Helper, the native app in native/ (Chrome native
// messaging). Each connection starts its own helper process; the background
// worker keeps one open (role 'main': display brightness, Open With requests),
// and the player opens its own for playback.
export const HELPER_HOST = 'com.metalhdr.helper';

export class MetalHelper {
  // Resolves to a connected helper, or rejects (e.g. "Specified native
  // messaging host not found." when it isn't installed).
  static async connect(role = 'page', timeoutMs = 5000) {
    const h = new MetalHelper(chrome.runtime.connectNative(HELPER_HOST));
    try {
      h.info = await h.request('hello', { role }, timeoutMs);
      return h;
    } catch (e) {
      h.close();
      throw new Error(h.error || e.message);
    }
  }

  constructor(port) {
    this.port = port;
    this.seq = 0;
    this.pending = new Map();
    this.listeners = new Map();
    this.closed = false;
    this.error = null;
    this.info = null;
    port.onMessage.addListener((m) => {
      if (m.type === 'reply') {
        const p = this.pending.get(m.id);
        if (!p) return;
        this.pending.delete(m.id);
        clearTimeout(p.timer);
        if (m.ok) p.resolve(m.result); else p.reject(new Error(m.error));
      } else {
        this.emit(m.type, m);
      }
    });
    port.onDisconnect.addListener(() => {
      this.closed = true;
      this.error = chrome.runtime.lastError?.message || 'MetalHDR Helper disconnected';
      for (const p of this.pending.values()) { clearTimeout(p.timer); p.reject(new Error(this.error)); }
      this.pending.clear();
      this.emit('disconnect', { error: this.error });
    });
  }

  emit(type, m) { for (const fn of this.listeners.get(type) ?? []) fn(m); }

  on(type, fn) {
    if (!this.listeners.has(type)) this.listeners.set(type, new Set());
    this.listeners.get(type).add(fn);
    return () => this.listeners.get(type).delete(fn);
  }

  request(cmd, args = {}, timeoutMs = 30000) {
    if (this.closed) return Promise.reject(new Error(this.error || 'MetalHDR Helper not connected'));
    const id = ++this.seq;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => { this.pending.delete(id); reject(new Error(`MetalHDR Helper: ${cmd} timed out`)); }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer });
      this.port.postMessage({ id, cmd, ...args });
    });
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    try { this.port.disconnect(); } catch { /* already gone */ }
  }
}
