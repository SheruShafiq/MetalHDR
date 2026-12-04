// Subtitle tracks for the player: embedded tracks (cues from the demuxer) and
// external files, one selected at a time, with a delay and a size.
//
// The <video> is hidden under the HDR canvas, so Chrome's own caption
// rendering would be invisible. Cues go into a hidden TextTrack instead (Chrome
// still does the timing and fires cuechange exactly at cue boundaries) and are
// drawn in a layer above the canvas with VTTCue.getCueAsHTML, which only ever
// creates text and <i>/<b>/<u> nodes, so subtitle files can't inject markup.
import { parseSubtitleFile, decodeText } from '../subtitle-format.js';
import { langName, baseName } from './util.js';

export class Subtitles {
  constructor(video, layer, onChange) {
    this.video = video;
    this.layer = layer;
    this.topEl = layer.querySelector('.top');
    this.bottomEl = layer.querySelector('.bottom');
    this.onChange = onChange;
    this.track = video.addTextTrack('subtitles', 'MetalHDR', '');
    this.track.mode = 'hidden';
    this.track.addEventListener('cuechange', () => this.render());
    this.tracks = [];   // { id, kind: 'embedded'|'file', label, detail, lang, forced, isDefault, cues, done, progress, unsupported }
    this.current = null;
    this.visible = true;
    this.delay = 0;     // s, positive = later
    this.scale = 1;
  }

  reset() {
    this.tracks = [];
    this.current = null;
    this.clearCues();
    this.render();
    this.onChange();
  }

  get(id) { return this.tracks.find((t) => t.id === id); }
  get selectable() { return this.tracks.filter((t) => !t.unsupported); }

  addEmbedded(t) {
    const id = `e:${t.id}`;
    if (this.get(id)) return;
    const flags = [t.forced && 'forced', t.hearingImpaired && 'SDH', t.commentary && 'commentary'].filter(Boolean);
    const lang = langName(t.language);
    this.tracks.push({
      id, kind: 'embedded', lang: t.language, forced: t.forced, isDefault: t.default && t.enabled !== false,
      label: [t.name || lang || `Track ${t.id}`, t.name && lang && !t.name.toLowerCase().includes(lang.toLowerCase()) ? lang : ''].filter(Boolean).join(' · '),
      detail: [t.codec, ...flags].join(', '),
      unsupported: !t.text ? (t.bitmap ? `${t.codec}: bitmap subtitles aren't supported` : `${t.codec} isn't supported`) : t.encrypted ? 'encrypted' : null,
      cues: [], done: false, progress: 0,
    });
    this.onChange();
  }

  // Demuxer batches for an embedded track (appended while the file is walked).
  addCues(trackId, cues, final) {
    const t = this.get(`e:${trackId}`);
    if (!t) return;
    t.cues.push(...cues);
    if (final) { t.cues.sort((a, b) => a.start - b.start); t.done = true; t.progress = 1; }
    if (this.current === t.id) {
      if (final) this.rebuild(); else this.addToTrack(cues);
    }
    this.onChange();
  }

  progress(frac) {
    for (const t of this.tracks) if (t.kind === 'embedded' && !t.done) t.progress = frac;
    this.onChange();
  }

  finishEmbedded() {
    for (const t of this.tracks) if (t.kind === 'embedded' && !t.done && !t.unsupported) { t.done = true; t.progress = 1; }
    this.onChange();
  }

  // External file: movie.en.srt -> "English (movie.en.srt)"
  async addFile(file, videoName) {
    const id = `x:${file.name}`;
    const existing = this.get(id);
    if (existing) return existing;
    const cues = parseSubtitleFile(file.name, decodeText(await file.arrayBuffer()));
    if (!cues) return null;
    const meta = fileMeta(file.name, videoName);
    const t = { id, kind: 'file', label: meta.label, detail: file.name, lang: meta.lang, forced: meta.forced, cues, done: true, progress: 1, unsupported: null, isDefault: false };
    this.tracks.push(t);
    this.onChange();
    return t;
  }

  select(id) {
    const t = id && this.get(id);
    this.current = t && !t.unsupported ? t.id : null;
    if (this.current) this.visible = true;
    this.rebuild();
    this.onChange();
  }

  // Cycle Off -> track 1 -> track 2 ... -> Off
  next() {
    const ids = [null, ...this.selectable.map((t) => t.id)];
    this.select(ids[(ids.indexOf(this.current) + 1) % ids.length]);
    return this.get(this.current);
  }

  setDelay(d) { this.delay = Math.round(d * 1000) / 1000; this.rebuild(); this.onChange(); }
  setScale(s) { this.scale = Math.round(Math.min(Math.max(s, 0.5), 2.5) * 100) / 100; this.layer.style.setProperty('--sub-scale', this.scale); this.onChange(); }
  setVisible(v) { this.visible = v; this.render(); this.onChange(); }

  clearCues() {
    const list = this.track.cues;
    if (list) for (const c of [...list]) this.track.removeCue(c);
  }

  addToTrack(cues) {
    for (const c of cues) {
      const start = Math.max(0, c.start + this.delay), end = c.end + this.delay;
      if (end <= start) continue;
      const v = new VTTCue(start, end, c.text);
      if (c.top) v.line = 0;
      this.track.addCue(v);
    }
  }

  rebuild() {
    this.clearCues();
    const t = this.get(this.current);
    if (t) this.addToTrack(t.cues);
    this.render();
    // Cue changes while paused don't always fire cuechange; render again once the track updates.
    setTimeout(() => this.render(), 0);
  }

  render() {
    const top = [], bottom = [];
    if (this.visible && this.current) {
      for (const cue of this.track.activeCues || []) {
        const div = document.createElement('div');
        div.append(cue.getCueAsHTML());
        (cue.line === 0 ? top : bottom).push(div);
      }
    }
    this.topEl.replaceChildren(...top);
    this.bottomEl.replaceChildren(...bottom);
  }
}

// What a subtitle file name says next to the video's: language, forced, SDH.
export function fileMeta(name, videoName) {
  let rest = baseName(name);
  const vb = videoName ? baseName(videoName) : '';
  if (vb && rest.toLowerCase().startsWith(vb.toLowerCase())) rest = rest.slice(vb.length);
  const tokens = rest.split(/[._\-\s]+/).map((t) => t.replace(/^\d+_?/, '')).filter(Boolean);
  let lang = '', forced = false, sdh = false;
  for (const tok of tokens) {
    const low = tok.toLowerCase();
    if (low === 'forced') forced = true;
    else if (/^(sdh|cc|hi)$/.test(low)) sdh = true;
    else if (!lang && /^[a-z]{2,3}(-[a-z0-9]{2,4})?$/i.test(tok) && langName(tok) !== tok) lang = tok;
    else if (!lang && tok.length > 3 && LANG_WORDS.has(low)) lang = LANG_WORDS.get(low);
  }
  const lname = lang ? langName(lang) : '';
  const label = [lname || (tokens.join(' ') || baseName(name)), forced && 'forced', sdh && 'SDH'].filter(Boolean).join(' · ');
  return { lang, forced, sdh, label };
}

// Release folders often name subtitle files by language ("Subs/English.srt").
const LANG_WORDS = new Map(Object.entries({
  english: 'en', german: 'de', deutsch: 'de', french: 'fr', francais: 'fr', spanish: 'es', espanol: 'es', italian: 'it', italiano: 'it',
  portuguese: 'pt', brazilian: 'pt-BR', dutch: 'nl', swedish: 'sv', norwegian: 'no', danish: 'da', finnish: 'fi', polish: 'pl', russian: 'ru',
  japanese: 'ja', korean: 'ko', chinese: 'zh', arabic: 'ar', hebrew: 'he', turkish: 'tr', greek: 'el', czech: 'cs', hungarian: 'hu',
  romanian: 'ro', ukrainian: 'uk', vietnamese: 'vi', thai: 'th', indonesian: 'id', hindi: 'hi',
}));
