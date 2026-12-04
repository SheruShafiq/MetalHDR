// Text subtitle formats -> cues for the MetalHDR player.
// Shared by the demuxer worker (embedded tracks) and the player page
// (external files); no DOM, so it also runs under Node for the tests.
//
// A cue is { start, end, text, top }: times in seconds, text in WebVTT cue
// markup restricted to <i>, <b>, <u> (the player turns it into DOM nodes with
// VTTCue.getCueAsHTML, never innerHTML), top = draw at the top of the picture.

const ENTITY = /^&(amp|lt|gt|nbsp|lrm|rlm|#\d+|#x[0-9a-f]+);/i;
const escapeText = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');

// Keep <i>/<b>/<u>, drop every other tag, escape stray & and <.
export function sanitizeMarkup(s) {
  let out = '';
  for (let i = 0; i < s.length; i++) {
    const ch = s[i];
    if (ch === '<') {
      const close = s.indexOf('>', i);
      if (close < 0) { out += '&lt;'; continue; }
      const m = /^<\s*(\/?)\s*([biu])\s*>$/i.exec(s.slice(i, close + 1));
      if (m) out += `<${m[1]}${m[2].toLowerCase()}>`;
      i = close;
    } else if (ch === '&') {
      out += ENTITY.test(s.slice(i, i + 12)) ? '&' : '&amp;';
    } else if (ch === '>') {
      out += '&gt;';
    } else {
      out += ch;
    }
  }
  return out.trim();
}

// SRT files often carry ASS-style position tags ({\an8}); honour that one, drop the rest.
export function srtText(raw) {
  let top = false;
  const text = raw.replace(/\{\\([^}]*)\}/g, (_, tags) => {
    const an = /(?:^|\\)an(\d)/.exec(tags), a = !an && /(?:^|\\)a(\d+)/.exec(tags);
    if ((an ? Number(an[1]) : a ? ssaAlign(Number(a[1])) : 2) >= 7) top = true;
    return '';
  });
  return { text: sanitizeMarkup(text.replace(/<br\s*\/?>/gi, '\n')), top };
}

// 1:02:03,456 / 02:03.456 / 1:02:03.45 -> seconds
function clock(s) {
  const m = /(?:(\d+):)?(\d{1,2}):(\d{1,2})(?:[.,](\d{1,3}))?/.exec(s);
  if (!m) return NaN;
  const frac = m[4] ? Number(m[4]) / 10 ** m[4].length : 0;
  return Number(m[1] || 0) * 3600 + Number(m[2]) * 60 + Number(m[3]) + frac;
}

const ARROW = /^\s*((?:\d+:)?\d{1,2}:\d{1,2}(?:[.,]\d{1,3})?)\s*-->\s*((?:\d+:)?\d{1,2}:\d{1,2}(?:[.,]\d{1,3})?)(.*)$/;

export function parseSrt(text) {
  const lines = text.replace(/^﻿/, '').replace(/\r\n?/g, '\n').split('\n');
  const cues = [];
  for (let i = 0; i < lines.length; i++) {
    const m = ARROW.exec(lines[i]);
    if (!m) continue;
    const body = [];
    let j = i + 1;
    // Text runs to the next blank line that is followed by a new cue (or EOF);
    // a stray blank line inside a cue is common in hand-made files.
    for (; j < lines.length; j++) {
      if (ARROW.test(lines[j])) { if (body.length && /^\d+$/.test(body[body.length - 1].trim())) body.pop(); break; }
      body.push(lines[j]);
    }
    while (body.length && !body[body.length - 1].trim()) body.pop();
    const { text: t, top } = srtText(body.join('\n'));
    const start = clock(m[1]), end = clock(m[2]);
    if (t && end > start) cues.push({ start, end, text: t, top });
    i = j - 1;
  }
  return cues.sort((a, b) => a.start - b.start);
}

// WebVTT cue settings: a small line number or percentage means "at the top".
function vttTop(settings) {
  const m = /(?:^|\s)line:(-?[\d.]+)(%?)/.exec(settings || '');
  if (!m) return false;
  const v = Number(m[1]);
  return m[2] ? v < 40 : v >= 0 && v < 4;
}

export function vttCueText(text, settings) {
  return { text: sanitizeMarkup(text.replace(/<v(?:\.[^\s>]*)?\s+[^>]*>/g, '')), top: vttTop(settings) };
}

export function parseVtt(text) {
  const blocks = text.replace(/^﻿/, '').replace(/\r\n?/g, '\n').split(/\n{2,}/);
  const cues = [];
  for (const block of blocks) {
    const lines = block.split('\n');
    const at = lines.findIndex((l) => l.includes('-->'));
    if (at < 0 || /^(NOTE|STYLE|REGION)\b/.test(lines[0])) continue;
    const m = ARROW.exec(lines[at]);
    if (!m) continue;
    const { text: t, top } = vttCueText(lines.slice(at + 1).join('\n'), m[3]);
    const start = clock(m[1]), end = clock(m[2]);
    if (t && end > start) cues.push({ start, end, text: t, top });
  }
  return cues.sort((a, b) => a.start - b.start);
}

// ---------- ASS / SSA ----------

function splitFields(line, n) {
  const out = [];
  let p = 0;
  for (let i = 0; i < n - 1; i++) {
    const c = line.indexOf(',', p);
    if (c < 0) break;
    out.push(line.slice(p, c).trim());
    p = c + 1;
  }
  out.push(line.slice(p));
  return out;
}

// [Script Info] + [V4(+) Styles] -> what the cue converter needs from each style.
export function parseAssHeader(text) {
  const styles = new Map();
  let section = '', format = null;
  for (const raw of text.replace(/\r\n?/g, '\n').split('\n')) {
    const line = raw.trim();
    if (/^\[.*\]$/.test(line)) { section = line.toLowerCase(); format = null; continue; }
    if (!section.includes('styles')) continue;
    const m = /^(Format|Style)\s*:\s*(.*)$/i.exec(line);
    if (!m) continue;
    if (/^format$/i.test(m[1])) { format = m[2].split(',').map((f) => f.trim().toLowerCase()); continue; }
    if (!format) continue;
    const f = splitFields(m[2], format.length);
    const get = (k) => f[format.indexOf(k)];
    const on = (v) => v !== undefined && Number(v) !== 0;
    let align = Number(get('alignment')) || 2;
    if (!section.includes('+')) align = ssaAlign(align); // V4 (SSA) uses the old numbering
    styles.set((get('name') || '').trim().toLowerCase(), { bold: on(get('bold')), italic: on(get('italic')), underline: on(get('underline')), align });
  }
  return { styles };
}

// SSA alignment: 1-3 bottom, 5-7 top, 9-11 middle -> numpad (ASS)
const ssaAlign = (a) => (a >= 9 ? a - 5 : a >= 5 ? a + 2 : a);
const DEFAULT_STYLE = { bold: false, italic: false, underline: false, align: 2 };

// ASS dialogue text -> cue markup. Override blocks are dropped except the
// basics a plain-text renderer can honour: italic, bold, underline, \an / \a
// (top vs bottom), \r (reset) and \p (vector drawings, which are skipped).
export function assText(raw, styleName, header) {
  const styleOf = (name) => header?.styles.get((name || '').trim().toLowerCase().replace(/^\*/, '')) || header?.styles.get('default') || DEFAULT_STYLE;
  const base = styleOf(styleName);
  let st = { ...base }, drawing = false, align = base.align;
  let out = '';
  const re = /\{([^}]*)\}|([^{]+)|\{/g;
  let m;
  while ((m = re.exec(raw))) {
    if (m[1] !== undefined) {
      for (const tag of m[1].split('\\').slice(1)) {
        let t;
        if ((t = /^an(\d)/.exec(tag))) align = Number(t[1]);
        else if ((t = /^a(\d+)/.exec(tag))) align = ssaAlign(Number(t[1]));
        else if ((t = /^i(\d*)$/.exec(tag))) st.italic = t[1] === '' ? base.italic : t[1] !== '0';
        else if ((t = /^b(\d*)$/.exec(tag))) st.bold = t[1] === '' ? base.bold : t[1] !== '0' && (Number(t[1]) === 1 || Number(t[1]) >= 500);
        else if ((t = /^u(\d*)$/.exec(tag))) st.underline = t[1] === '' ? base.underline : t[1] !== '0';
        else if ((t = /^p(\d+)/.exec(tag))) drawing = Number(t[1]) > 0;
        else if ((t = /^r(.*)$/.exec(tag))) st = { ...(t[1] ? styleOf(t[1]) : base) };
      }
    } else if (m[2] !== undefined && !drawing) {
      let seg = escapeText(m[2].replace(/\\N/g, '\n').replace(/\\n/g, ' ').replace(/\\h/g, ' '));
      if (!seg) continue;
      if (st.underline) seg = `<u>${seg}</u>`;
      if (st.italic) seg = `<i>${seg}</i>`;
      if (st.bold) seg = `<b>${seg}</b>`;
      out += seg;
    }
  }
  // Each run is wrapped on its own; join neighbours ("<b>a </b><b><i>b</i></b>" -> "<b>a <i>b</i></b>").
  for (let prev = ''; prev !== out;) { prev = out; out = out.replace(/<\/([biu])><\1>/g, ''); }
  out = out.replace(/[ \t]+\n/g, '\n').replace(/\n[ \t]+/g, '\n').trim();
  // Only formatting tags and whitespace left (e.g. a drawing): nothing to show.
  if (!out.replace(/<\/?[biu]>/g, '').replace(/ /g, ' ').trim()) return null;
  return { text: out, top: align >= 7 };
}

// One Matroska ASS/SSA block: "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text".
export function assBlock(payload, header) {
  const f = splitFields(payload, 9);
  if (f.length < 9) return assText(payload, 'Default', header);
  return assText(f[8], f[2], header);
}

export function parseAss(text) {
  const header = parseAssHeader(text);
  const cues = [];
  let section = '', format = null;
  for (const raw of text.replace(/^﻿/, '').replace(/\r\n?/g, '\n').split('\n')) {
    const line = raw.trim();
    if (/^\[.*\]$/.test(line)) { section = line.toLowerCase(); continue; }
    if (section !== '[events]') continue;
    const m = /^(Format|Dialogue)\s*:\s*(.*)$/i.exec(line);
    if (!m) continue;
    if (/^format$/i.test(m[1])) { format = m[2].split(',').map((f) => f.trim().toLowerCase()); continue; }
    const fmt = format || ['layer', 'start', 'end', 'style', 'name', 'marginl', 'marginr', 'marginv', 'effect', 'text'];
    const f = splitFields(m[2], fmt.length);
    const get = (k) => f[fmt.indexOf(k)];
    const start = clock(get('start') || ''), end = clock(get('end') || '');
    const cue = assText(get('text') || '', get('style'), header);
    if (cue && end > start) cues.push({ start, end, ...cue });
  }
  return cues.sort((a, b) => a.start - b.start);
}

// 3GPP timed text (MP4 tx3g / QuickTime text) sample -> cue markup. The text
// is UTF-8 or UTF-16 (BOM); 'styl' boxes mark bold/italic/underline by character range.
export function tx3gText(u8) {
  if (u8.length < 2) return null;
  const len = (u8[0] << 8) | u8[1];
  if (!len || len + 2 > u8.length) return null;
  const body = u8.subarray(2, 2 + len);
  let text;
  if (body[0] === 0xfe && body[1] === 0xff) text = new TextDecoder('utf-16be').decode(body.subarray(2));
  else if (body[0] === 0xff && body[1] === 0xfe) text = new TextDecoder('utf-16le').decode(body.subarray(2));
  else text = decodeUtf8OrMac(body);
  const flags = []; // per code point
  let p = 2 + len;
  while (p + 8 <= u8.length) {
    const size = ((u8[p] << 24) | (u8[p + 1] << 16) | (u8[p + 2] << 8) | u8[p + 3]) >>> 0;
    const type = String.fromCharCode(u8[p + 4], u8[p + 5], u8[p + 6], u8[p + 7]);
    if (size < 8 || p + size > u8.length) break;
    if (type === 'styl' && size >= 10) {
      const n = (u8[p + 8] << 8) | u8[p + 9];
      for (let i = 0; i < n; i++) {
        const r = p + 10 + i * 12;
        if (r + 12 > p + size) break;
        const a = (u8[r] << 8) | u8[r + 1], b = (u8[r + 2] << 8) | u8[r + 3], face = u8[r + 6];
        for (let k = a; k < b; k++) flags[k] = (flags[k] || 0) | face;
      }
    }
    p += size;
  }
  const chars = [...text.replace(/\r\n?/g, '\n')];
  let out = '', cur = 0, run = '';
  const wrap = (s, f) => { if (f & 4) s = `<u>${s}</u>`; if (f & 2) s = `<i>${s}</i>`; if (f & 1) s = `<b>${s}</b>`; return s; };
  chars.forEach((ch, i) => {
    const f = flags[i] || 0;
    if (f !== cur && run) { out += wrap(escapeText(run), cur); run = ''; }
    cur = f;
    run += ch;
  });
  if (run) out += wrap(escapeText(run), cur);
  out = out.trim();
  return out ? { text: out, top: false } : null;
}

function decodeUtf8OrMac(u8) {
  try { return new TextDecoder('utf-8', { fatal: true }).decode(u8); } catch {}
  try { return new TextDecoder('macintosh').decode(u8); } catch {}
  return new TextDecoder('latin1').decode(u8);
}

// External subtitle files come in any encoding: BOMs, UTF-16 without BOM,
// then strict UTF-8, else Windows-1252 (the usual legacy Western encoding).
export function decodeText(buf) {
  const u8 = buf instanceof Uint8Array ? buf : new Uint8Array(buf);
  if (u8[0] === 0xef && u8[1] === 0xbb && u8[2] === 0xbf) return new TextDecoder('utf-8').decode(u8.subarray(3));
  if (u8[0] === 0xff && u8[1] === 0xfe) return new TextDecoder('utf-16le').decode(u8.subarray(2));
  if (u8[0] === 0xfe && u8[1] === 0xff) return new TextDecoder('utf-16be').decode(u8.subarray(2));
  let zeroEven = 0, zeroOdd = 0;
  const n = Math.min(u8.length, 4000);
  for (let i = 0; i < n; i++) if (!u8[i]) { if (i & 1) zeroOdd++; else zeroEven++; }
  if (zeroOdd > n / 8 && zeroEven < n / 100) return new TextDecoder('utf-16le').decode(u8);
  if (zeroEven > n / 8 && zeroOdd < n / 100) return new TextDecoder('utf-16be').decode(u8);
  try { return new TextDecoder('utf-8', { fatal: true }).decode(u8); } catch {}
  return new TextDecoder('windows-1252').decode(u8);
}

// File name + contents -> cues (null if the format isn't one we read).
export function parseSubtitleFile(name, text) {
  const ext = (/\.([a-z0-9]+)$/i.exec(name)?.[1] || '').toLowerCase();
  if (ext === 'vtt' || /^WEBVTT/.test(text.replace(/^﻿/, ''))) return parseVtt(text);
  if (ext === 'ass' || ext === 'ssa' || /^\s*\[Script Info\]/i.test(text)) return parseAss(text);
  if (ext === 'srt' || ARROW.test(text.split(/\r?\n/, 20).find((l) => l.includes('-->')) || '')) return parseSrt(text);
  return null;
}
