// Small helpers shared by the player modules.

export const $ = (id) => document.getElementById(id);

// el('div', { className: 'x', title: '…' }, 'text', child) — text is always
// set as text, never parsed as HTML (file names and tags are untrusted).
export function el(tag, props, ...kids) {
  const n = document.createElement(tag);
  if (props) for (const [k, v] of Object.entries(props)) {
    if (v === undefined || v === null || v === false) continue;
    if (k === 'dataset') Object.assign(n.dataset, v);
    else if (k === 'style') n.style.cssText = v;
    else if (k.startsWith('on')) n.addEventListener(k.slice(2), v);
    else if (k in n) n[k] = v;
    else n.setAttribute(k, v === true ? '' : v);
  }
  for (const c of kids.flat()) if (c !== null && c !== undefined && c !== false) n.append(c);
  return n;
}

export function fmtTime(t, ms = false) {
  if (!Number.isFinite(t)) return '0:00';
  const neg = t < 0;
  t = Math.abs(t);
  const whole = Math.floor(t);
  const h = Math.floor(whole / 3600), m = Math.floor(whole / 60) % 60, s = whole % 60;
  let out = `${h ? `${h}:${String(m).padStart(2, '0')}` : m}:${String(s).padStart(2, '0')}`;
  if (ms) out += `.${String(Math.floor((t - whole) * 1000)).padStart(3, '0')}`;
  return (neg ? '-' : '') + out;
}

export const fmtBytes = (n) => {
  if (!Number.isFinite(n)) return '?';
  const u = ['B', 'KB', 'MB', 'GB', 'TB'];
  let i = 0;
  while (n >= 1000 && i < u.length - 1) { n /= 1000; i++; }
  return `${n.toFixed(n < 10 && i ? 2 : n < 100 && i ? 1 : 0)} ${u[i]}`;
};
export const fmtBitrate = (bps) => (!bps ? '' : bps >= 1e6 ? `${(bps / 1e6).toFixed(bps >= 1e7 ? 1 : 2)} Mb/s` : `${Math.round(bps / 1000)} kb/s`);
export const fmtChannels = (n) => ({ 1: 'mono', 2: 'stereo', 3: '2.1', 6: '5.1', 7: '6.1', 8: '7.1' }[n] || (n ? `${n} ch` : ''));
export const fmtFps = (f) => (!f ? '' : `${Number.isInteger(f) ? f : f.toFixed(3).replace(/0+$/, '')} fps`);
export const baseName = (name) => name.replace(/\.[^.]+$/, '');

let names;
export function langName(code) {
  if (!code || code === 'und' || code === 'zxx' || code === 'mul') return '';
  try {
    names ??= new Intl.DisplayNames([navigator.language, 'en'], { type: 'language' });
    const n = names.of(code);
    return n && n !== 'root' ? n : code;
  } catch { return code; }
}

// localStorage with JSON and without throwing (private mode, quota).
export const store = {
  get(key, def) { try { const v = localStorage.getItem(key); return v === null ? def : JSON.parse(v); } catch { return def; } },
  set(key, v) { try { localStorage.setItem(key, JSON.stringify(v)); } catch {} },
  del(key) { try { localStorage.removeItem(key); } catch {} },
};

export const clamp = (v, lo, hi) => Math.min(Math.max(v, lo), hi);
