// MetalHDR Player: plays local files through the same pipeline as YouTube.
// content.js is loaded on this page directly (a classic script, before this
// module) and picks up the <video> just as it does on any site; this is only
// the player around it.
//
// Files are played from blob: URLs, so anything Chrome can decode works:
// H.264, HEVC (hardware, including HDR10 which passes through to native HDR),
// VP9 and AV1 in MP4/MOV/WebM/MKV. Chrome doesn't expose what's inside a file
// (subtitle tracks, chapters, audio tracks, HDR metadata), so a Worker
// (demux-worker.js) reads the container headers alongside playback.
//
// Everything the user sees is drawn above the HDR canvas: the <video> itself
// is invisible under it (opacity 0), so its native captions/controls can't be used.
import { $, el, fmtTime, fmtBytes, fmtChannels, baseName, langName, store, clamp } from './player/util.js';
import { AudioFx, MAX_AUDIO_DELAY } from './player/audio.js';
import { Subtitles } from './player/subs.js';
import { SeekPreview } from './player/preview.js';
import { renderInfo } from './player/info.js';
import * as files from './player/files.js';
import { getHelper, HelperSource } from './player/helper-source.js';

const stage = $('stage'), video = $('video'), drop = $('drop'), msg = $('msg'), osdEl = $('osd');
const seekEl = $('seek'), timeEl = $('time'), vol = $('vol'), rate = $('rate'), fileInput = $('file'), folderInput = $('folder');
const menu = $('menu'), side = $('side'), sideBody = $('side-body'), help = $('help'), previewEl = $('preview');
const params = new URLSearchParams(location.search);
const TEST = params.has('test');

const ICON = {
  play: 'M8 5v14l11-7z',
  pause: 'M6 5h4v14H6zm8 0h4v14h-4z',
  prev: 'M6 6h2v12H6zm3.5 6 8.5 6V6z',
  next: 'M6 18l8.5-6L6 6v12zM16 6v12h2V6h-2z',
  vol: 'M3 9v6h4l5 5V4L7 9H3zm13.5 3A4.5 4.5 0 0 0 14 8v8a4.5 4.5 0 0 0 2.5-4z',
  muted: 'M3 9v6h4l5 5V4L7 9H3zm16.6 3 2.1-2.1-1.4-1.4-2.1 2.1-2.1-2.1-1.4 1.4 2.1 2.1-2.1 2.1 1.4 1.4 2.1-2.1 2.1 2.1 1.4-1.4z',
  audio: 'M12 3v10.55A4 4 0 1 0 14 17V7h4V3h-6z',
  chapters: 'M3 5h2v2H3zm4 0h14v2H7zM3 11h2v2H3zm4 0h14v2H7zm-4 6h2v2H3zm4 0h14v2H7z',
  info: 'M11 7h2v2h-2zm0 4h2v6h-2zm1-9a10 10 0 1 0 0 20 10 10 0 0 0 0-20zm0 18a8 8 0 1 1 0-16 8 8 0 0 1 0 16z',
  list: 'M3 6h12v2H3zm0 4h12v2H3zm0 4h8v2H3zm14 0v6l5-3z',
  more: 'M6 10a2 2 0 1 0 0 4 2 2 0 0 0 0-4zm6 0a2 2 0 1 0 0 4 2 2 0 0 0 0-4zm6 0a2 2 0 1 0 0 4 2 2 0 0 0 0-4z',
  open: 'M10 4H4a2 2 0 0 0-2 2v12a2 2 0 0 0 2 2h16a2 2 0 0 0 2-2V8a2 2 0 0 0-2-2h-8z',
  full: 'M5 5h5v2H7v3H5zm9 0h5v5h-2V7h-3zM5 14h2v3h3v2H5zm12 0h2v5h-5v-2h3z',
  exitFull: 'M8 5h2v5H5V8h3zm6 0h2v3h3v2h-5zM5 14h5v5H8v-3H5zm9 0h5v2h-3v3h-2z',
};
const icon = (node, name) => { node.innerHTML = `<svg viewBox="0 0 24 24"><path d="${ICON[name]}"/></svg>`; };
for (const id of ['prev', 'next', 'audio', 'chapters', 'info', 'list', 'more', 'open']) icon($(id), id);

// ---------- Messages ----------
let msgTimer, osdTimer;
function showMsg(text, ms = 0, kind = '') {
  msg.textContent = text;
  msg.className = kind;
  clearTimeout(msgTimer);
  if (ms) msgTimer = setTimeout(() => { msg.textContent = ''; }, ms);
}
function osd(text) {
  osdEl.textContent = text;
  osdEl.classList.add('show');
  clearTimeout(osdTimer);
  osdTimer = setTimeout(() => osdEl.classList.remove('show'), 1500);
}

// ---------- State ----------
let playlist = [], index = -1, cur = null, resumeKey = null, chapters = [];
const fx = new AudioFx(video);
const subs = new Subtitles(video, $('subs'), () => { syncCC(); refreshMenu(); });
const preview = new SeekPreview(previewEl.querySelector('canvas'));

// Per-file settings (subtitle track/delay/size, audio delay, aspect); keyed like the resume position.
const prefsKey = (key) => `metalhdr-file:${key}`;
function savePrefs(patch) {
  if (!cur?.key) return;
  Object.assign(cur.prefs, patch);
  store.set(prefsKey(cur.key), cur.prefs);
}

// ---------- Opening files ----------
async function openEntries(entries, { dir = null, startName = null } = {}) {
  const { items, extraSubs } = files.toPlaylist(entries, dir);
  if (items.length === 1) items[0].subs.push(...extraSubs.filter((f) => !items[0].subs.includes(f)));
  if (items.length) {
    playlist = items;
    playIndex(Math.max(0, startName ? items.findIndex((i) => i.name === startName) : 0));
  } else if (extraSubs.length && cur) {
    // Subtitle files on their own go to what's playing, and the first one is shown.
    let first = null;
    for (const f of extraSubs) { const t = await subs.addFile(f, cur.item?.name); first ??= t; }
    if (first) { chooseSub(first.id, false); showMsg(`Subtitles: ${extraSubs[0].name}`, 1800); }
    else showMsg("Couldn't read those subtitles.", 3000);
  } else if (extraSubs.length) {
    showMsg('Open a video first, then add its subtitles.', 3000);
  } else {
    showMsg("That doesn't look like a video file.", 3000);
  }
}

async function openFolder(dir, startName = null) {
  showMsg(`Reading “${dir.name}”…`);
  let entries;
  try { entries = await files.scanFolder(dir); } catch (e) { showMsg(`Can't read the folder: ${e.message}`, 4000); return; }
  showMsg('');
  if (!entries.some((e) => files.isVideo(e.file))) { showMsg(`No videos in “${dir.name}”.`, 3000); return; }
  await openEntries(entries, { dir, startName });
}

async function openFilesDialog() {
  if (!files.canPickFiles) { fileInput.click(); return; }
  try { await openEntries(await files.pickFiles()); } catch (e) { if (e.name !== 'AbortError') fileInput.click(); }
}
async function openFolderDialog() {
  if (!files.canPickFolder) { folderInput.click(); return; }
  try { await openFolder(await files.pickFolder()); } catch (e) { if (e.name !== 'AbortError') folderInput.click(); }
}

// Everything known about the file that's playing.
function newCur(item, url) {
  return {
    item, key: item.key, url, info: null, notes: [], prefs: item.key ? store.get(prefsKey(item.key), {}) : {},
    userSub: false, extPending: item.subs.length, demuxDone: !item.file, audioPlaying: null, audioChecked: false, artwork: null,
  };
}

function playIndex(i) {
  if (i < 0 || i >= playlist.length) return;
  const item = playlist[i];
  const old = cur;
  old?.worker?.terminate();
  if (old?.helper) {
    old.helper.src?.detach();
    old.helper.h.request('release', { mediaId: old.helper.probe.id }).catch(() => {});
  }
  index = i;
  cur = newCur(item, item.file ? URL.createObjectURL(item.file) : null);
  subs.reset();
  chapters = [];
  ab = { a: null, b: null };
  frameMeta = stepTo = null;
  leaving = [];
  drawMarks();
  drawAb();
  applyPrefs();
  if (item.file) {
    loadUrl(cur.url, item.name, item.key);
    preview.setSource(cur.url);
    startDemux(cur);
  } else {
    // A file on disk (Open With MetalHDR): the helper reads it.
    const c = cur;
    video.removeAttribute('src');
    preview.setSource(null);
    updateTitle(item.name);
    document.title = `${item.name} · MetalHDR`;
    drop.hidden = true;
    showMsg('Opening with the MetalHDR Helper…');
    playViaHelper(c).then((ok) => {
      if (!ok && cur === c) { showMsg(`Can't open “${item.name}”: ${helperStatus || 'the MetalHDR Helper is not available'}.`, 0, 'error'); drop.hidden = false; }
    });
  }
  if (old?.url?.startsWith('blob:')) URL.revokeObjectURL(old.url); // both <video>s have switched to the new URL
  for (const f of item.subs) subs.addFile(f, item.name).finally(() => { if (cur?.item === item) { cur.extPending--; autoSelectSubs(); } });
  rememberRecent(item);
  updateNav();
  refreshSide();
}

function loadUrl(url, name, key, setSrc = null) {
  resumeKey = key;
  posReady = false;
  showMsg('');
  if (setSrc) setSrc(); else video.src = url;
  updateTitle(name);
  document.title = `${name} · MetalHDR`;
  drop.hidden = true;
  video.play().catch(() => {});
}

function updateTitle(name = cur?.item.name) {
  const t = cur?.info?.title && cur.info.title !== baseName(name || '') ? `${cur.info.title}  —  ${name}` : name;
  $('title').textContent = playlist.length > 1 ? `${t}   (${index + 1}/${playlist.length})` : t || '';
}

function updateNav() {
  $('prev').hidden = $('next').hidden = playlist.length < 2;
}

function applyPrefs() {
  const p = cur.prefs;
  subs.setDelay(p.subDelay || 0);
  subs.setScale(p.subSize ?? store.get('metalhdr-subsize', 1));
  fx.delay = p.audioDelay || 0;
  fx.apply();
  setAspect(p.aspect || 0, false);
}

fileInput.addEventListener('change', () => { if (fileInput.files.length) openEntries([...fileInput.files].map((file) => ({ file }))); fileInput.value = ''; });
folderInput.addEventListener('change', () => { if (folderInput.files.length) openEntries(files.folderFromInput(folderInput.files)); folderInput.value = ''; });
drop.addEventListener('click', (e) => { if (!e.target.closest('.box')) openFilesDialog(); });
$('open-files').addEventListener('click', openFilesDialog);
$('open-folder').addEventListener('click', openFolderDialog);

let dragDepth = 0;
window.addEventListener('dragenter', (e) => { e.preventDefault(); dragDepth++; stage.classList.add('dragging'); });
window.addEventListener('dragleave', () => { if (--dragDepth <= 0) { dragDepth = 0; stage.classList.remove('dragging'); } });
window.addEventListener('dragover', (e) => e.preventDefault());
window.addEventListener('drop', (e) => {
  e.preventDefault();
  dragDepth = 0;
  stage.classList.remove('dragging');
  if (!e.dataTransfer) return;
  files.readDrop(e.dataTransfer).then(async ({ dirs, entries }) => {
    if (dirs.length && !entries.some((x) => files.isVideo(x.file))) await openFolder(dirs[0]);
    else if (entries.length) await openEntries(entries);
  });
});

// ---------- Recent files ----------
let recent = [];
async function refreshRecent() {
  recent = await files.listRecent();
  const box = $('recent');
  box.hidden = !recent.length;
  box.querySelector('ul').replaceChildren(...recent.map((r) => {
    const key = r.kind === 'dir' ? r.lastKey : r.key;
    const pos = Number(store.get(`metalhdr-pos:${key}`, 0)), dur = Number(store.get(`metalhdr-dur:${key}`, 0));
    return el('li', { title: r.kind === 'dir' ? `Folder “${r.name}”, last played ${r.last}` : r.name, onclick: () => openRecent(r) },
      el('span', null, r.kind === 'dir' ? '📁' : '🎞'),
      el('span', { className: 'name' }, r.kind === 'dir' ? `${r.name} / ${r.last}` : r.name),
      pos > 0 && dur > 0 ? el('span', { className: 'bar' }, el('i', { style: `width:${clamp((pos / dur) * 100, 0, 100)}%` })) : null,
      el('span', { className: 'meta' }, pos > 0 ? `${fmtTime(pos)}${dur ? ` / ${fmtTime(dur)}` : ''}` : dur ? fmtTime(dur) : ''),
      el('button', { className: 'x', title: 'Remove from list', type: 'button', onclick: (e) => { e.stopPropagation(); files.forgetRecent(r.id).then(refreshRecent); } }, '×'));
  }));
  refreshMenu();
}

async function openRecent(r) {
  try {
    if (!(await files.hasPermission(r.handle, true))) { showMsg('Chrome needs your permission to read it again.', 3000); return; }
    if (r.kind === 'dir') await openFolder(r.handle, r.last);
    else await openEntries([{ file: await r.handle.getFile(), handle: r.handle }]);
  } catch (e) {
    showMsg(`Can't open “${r.name}”: ${e.name === 'NotFoundError' ? 'it was moved or deleted' : e.message}`, 4000);
  }
}

async function rememberRecent(item) {
  let ok = false;
  if (item.dir && typeof item.dir.queryPermission === 'function') {
    ok = await files.saveRecent({ id: `d:${item.dir.name}`, kind: 'dir', name: item.dir.name, handle: item.dir, last: item.name, lastKey: item.key });
  } else if (item.handle) {
    ok = await files.saveRecent({ id: `f:${item.key}`, kind: 'file', name: item.name, handle: item.handle, key: item.key });
  }
  if (ok) refreshRecent();
}

// ---------- Container info (Worker) ----------
function startDemux(c) {
  let w;
  try { w = new Worker(new URL('demux-worker.js', import.meta.url), { type: 'module' }); } catch (e) { console.warn('[MetalHDR player] no demuxer:', e); return; }
  c.worker = w;
  const finish = () => {
    c.demuxDone = true;
    w.terminate();
    c.worker = null;
    if (cur !== c) return;
    subs.finishEmbedded();
    autoSelectSubs();
    refreshSide();
  };
  w.onmessage = ({ data: m }) => {
    if (cur !== c) { w.terminate(); return; }
    if (m.type === 'info') onInfo(m.info);
    else if (m.type === 'cues') subs.addCues(m.track, m.cues, m.final);
    else if (m.type === 'progress') subs.progress(m.total ? m.done / m.total : 1);
    else if (m.type === 'done') finish();
    else if (m.type === 'error') { console.warn('[MetalHDR player] could not read the container:', m.message); finish(); }
  };
  w.onerror = (e) => { e.preventDefault(); console.warn('[MetalHDR player] demuxer failed:', e.message); finish(); };
  w.postMessage(c.item.file ? { file: c.item.file } : { url: c.helper.fileUrl, size: c.helper.probe.size, name: c.item.name });
}

function onInfo(info) {
  cur.info = info;
  for (const t of info.tracks) if (t.type === 'subtitle') subs.addEmbedded(t);
  chapters = info.chapters || [];
  $('chapters').hidden = !chapters.length;
  drawMarks();
  syncTime();
  checkCodecs();
  checkPicture();
  autoSelectSubs();
  updateTitle();
  updateMediaSession();
  refreshSide();
  refreshMenu();
  if (video.error && !cur.helperPending) explainError();
}

// Which subtitle track to show when the user hasn't picked one: their last
// choice for this file, else an external file next to the video, else an
// embedded track flagged default or forced (what mpv and VLC do).
function autoSelectSubs() {
  if (!cur || cur.userSub) return;
  const p = cur.prefs.sub;
  const settled = cur.demuxDone && cur.extPending <= 0;
  if (p !== undefined) {
    if (p === 'off') { if (subs.current) subs.select(null); return; }
    if (subs.get(p) && !subs.get(p).unsupported) { if (subs.current !== p) subs.select(p); return; }
    if (!settled) return;
  }
  const ext = subs.tracks.find((t) => t.kind === 'file');
  const emb = subs.selectable.filter((t) => t.kind === 'embedded');
  const want = ext || emb.find((t) => t.isDefault) || emb.find((t) => t.forced);
  if (want && subs.current !== want.id) subs.select(want.id);
}

function chooseSub(id, announce = true) {
  if (cur) { cur.userSub = true; savePrefs({ sub: id || 'off' }); }
  subs.select(id);
  if (announce) osd(id ? `Subtitles: ${subs.get(id)?.label}` : 'Subtitles off');
}

// ---------- What Chrome can't decode ----------
const canCache = new Map();
function decodable(t) {
  if (!t?.codecKey) return null;
  if (t.decodable === false) return false;
  if (!t.mime) return null;
  if (!canCache.has(t.mime)) canCache.set(t.mime, video.canPlayType(t.mime) !== '');
  return canCache.get(t.mime);
}
const trackName = (t, i) => [`track ${i + 1}`, t.name || langName(t.language)].filter(Boolean).join(', ');

function note(text, show = true) {
  if (!cur || cur.notes.includes(text)) return;
  cur.notes.push(text);
  if (show) showMsg(text, 9000, 'warn');
  refreshSide();
}

function checkCodecs() {
  const info = cur.info;
  const vids = info.tracks.filter((t) => t.type === 'video');
  const auds = info.tracks.filter((t) => t.type === 'audio');
  const v = vids[0];
  const msgs = [];
  let trouble = false; // something the helper (ffmpeg) would play better
  if (cur.helper?.src) {
    // ffmpeg converts what Chrome can't decode; the audio playing is the one the helper streams.
    const p = cur.helper.probe.audio.indexOf(cur.helper.src.a);
    cur.audioPlaying = auds[p]?.id ?? null;
  } else if (!cur.helper) {
    if (v && decodable(v) === false) {
      trouble = true;
      msgs.push(`Video is ${v.codec}${v.profile ? ` (${v.profile})` : ''}: Chrome can't decode it${auds.length ? ', so only the sound plays' : ''}.`);
    }
    if (auds.length) {
      const ok = auds.map(decodable);
      // Chrome plays the first audio track it can decode (and ignores the default flag).
      const playing = ok.findIndex((x) => x !== false);
      const wanted = Math.max(0, auds.findIndex((a) => a.default));
      cur.audioPlaying = playing >= 0 ? auds[playing].id : null;
      if (playing !== wanted) trouble = true;
      if (playing < 0) {
        const names = [...new Set(auds.map((a) => a.codec.replace(/ \(.*\)$/, '')))].join(' / ');
        msgs.push(`Audio is ${names}: Chrome can't decode it, so this plays without sound.`);
      } else if (playing > 0) {
        msgs.push(`Chrome plays audio ${trackName(auds[playing], playing)} (${auds[playing].codec.replace(/ \(.*\)$/, '')}): track 1 is ${auds[0].codec.replace(/ \(.*\)$/, '')}, which it can't decode.`);
      }
    }
  }
  if (v?.dolbyVision?.profile === 5) msgs.push("Dolby Vision profile 5 has no HDR10 base layer: Chrome can't show its colours correctly (green/purple tint).");
  if (info.tracks.some((t) => t.encrypted)) { trouble = false; msgs.push('This file is encrypted (DRM): it can only be played by the app that made it.'); }
  const c = cur;
  if (trouble && c.item.file && !c.helperTried) {
    playViaHelper(c, { why: msgs[0] }).then((ok) => { if (!ok && cur === c) msgs.forEach((m) => note(m)); });
  } else {
    msgs.forEach((m) => note(m));
  }
}

// Runtime check for what the container check can't know: no decoded audio after playing a while.
function checkSound() {
  if (!cur || cur.audioChecked || !cur.info || video.paused || cur.playStart === undefined || video.currentTime < cur.playStart + 1.5) return;
  cur.audioChecked = true;
  const auds = cur.info.tracks.filter((t) => t.type === 'audio');
  if (!auds.length || typeof video.webkitAudioDecodedByteCount !== 'number' || video.webkitAudioDecodedByteCount > 0) return;
  if (cur.notes.some((n) => n.startsWith('Audio is'))) return;
  note(`No sound: Chrome couldn't decode the audio (${[...new Set(auds.map((a) => a.codec))].join(', ')}).`);
}

function explainError() {
  const e = video.error;
  if (!e || !video.getAttribute('src') || cur?.helperPending) return;
  const info = cur?.info;
  let text = `Playback error: ${e.message || e.code}`;
  if (e.code === MediaError.MEDIA_ERR_SRC_NOT_SUPPORTED || e.code === MediaError.MEDIA_ERR_DECODE) {
    const v = info?.tracks.find((t) => t.type === 'video');
    if (info && !info.parsed) text = `Chrome can't open ${info.container === 'Unknown' ? 'this kind of' : info.container} files. Remux it to MKV or MP4 (ffmpeg -i in -c copy out.mkv) or use a native player.`;
    else if (v && decodable(v) === false) text = `Video is ${v.codec}${v.profile ? ` (${v.profile})` : ''}: Chrome can't decode it.`;
    else if (info?.tracks.some((t) => t.encrypted)) text = "This file is encrypted (DRM), so it can't be played here.";
    else text = "Chrome can't decode this file. It plays H.264, HEVC, VP9 and AV1 video with AAC, MP3, Opus or FLAC audio.";
  }
  showMsg(text, 0, 'error');
  drop.hidden = false;
}
video.addEventListener('error', () => {
  const c = cur;
  // Chrome can't open it at all (AVI, MPEG-2 in MPEG-PS, ...): ffmpeg can.
  if (c?.item.file && !c.helperTried && !c.helper && (video.error?.code === MediaError.MEDIA_ERR_SRC_NOT_SUPPORTED || video.error?.code === MediaError.MEDIA_ERR_DECODE)) {
    playViaHelper(c).then((ok) => { if (!ok && cur === c) explainError(); });
    return;
  }
  explainError();
});
// The container has a video track but Chrome decoded none (checked when both are known).
function checkPicture() {
  if (!cur?.info || cur.helperPending || video.readyState < 1 || video.videoWidth || cur.notes.some((n) => n.startsWith('Video is'))) return;
  if (cur.info.tracks.some((t) => t.type === 'video')) note("Audio only: Chrome can't decode this file's video track.");
}
video.addEventListener('loadedmetadata', () => {
  checkPicture();
  if (resumeKey && Number.isFinite(video.duration)) { store.set(`metalhdr-dur:${resumeKey}`, Math.round(video.duration)); }
  restorePosition();
  drawMarks();
});
video.addEventListener('playing', () => { if (cur && cur.playStart === undefined) cur.playStart = video.currentTime; });

// ---------- Resume where you left off ----------
const posKey = () => resumeKey && `metalhdr-pos:${resumeKey}`;
// Saving starts once the new file's position is restored: timeupdates fired
// while switching files (time 0, or the old file's time) mustn't overwrite it.
let posReady = false, restoreSkip = false;
function restorePosition() {
  posReady = true;
  if (restoreSkip) { restoreSkip = false; return; } // the helper stream already started there
  if (!resumeKey) return;
  const t = Number(store.get(posKey(), 0));
  if (t > 10 && t < video.duration - 10) { video.currentTime = t; showMsg(`Resumed at ${fmtTime(t)}`, 1800); }
}
let lastSave = 0;
video.addEventListener('timeupdate', () => {
  const now = performance.now();
  if (!resumeKey || !posReady || now - lastSave < 3000) return;
  lastSave = now;
  store.set(posKey(), Math.round(video.currentTime * 10) / 10);
});
video.addEventListener('ended', () => {
  if (resumeKey) store.del(posKey());
  if (index + 1 < playlist.length) playIndex(index + 1);
});

// ---------- MetalHDR Helper (ffmpeg) ----------
// What Chrome can't play (AC-3 / DTS / TrueHD audio, MPEG-2 / VC-1 video, AVI,
// a default audio track that isn't the first) plays through the native helper
// when it's installed: it finds the file on disk and streams it through ffmpeg,
// copying what Chrome decodes and converting the rest.
let helperStatus = null;
async function playViaHelper(c, { why = '' } = {}) {
  if (!metalHdrCanUseHelper()) return false;
  if (c.helperTried) return !!c.helper;
  c.helperTried = true;
  c.helperPending = true;
  try { return await openHelper(c, why); } finally { c.helperPending = false; if (cur === c) refreshSide(); }
}

async function openHelper(c, why) {
  let h;
  try {
    h = await getHelper();
    helperStatus = `version ${h.info.version}${h.info.ffmpeg ? '' : ', ffmpeg missing (brew install ffmpeg)'}`;
  } catch (e) {
    helperStatus = `not installed or not reachable (${e.message})`;
    if (cur === c && why) note('The MetalHDR Helper plays files like this with ffmpeg: install it with native/install.sh.', false);
    return false;
  }
  if (cur !== c) return false;
  const item = c.item;
  let path = item.diskPath;
  if (!path && item.file) {
    showMsg('Finding the file for the MetalHDR Helper…');
    const f = item.file;
    path = (await h.request('locate', { name: f.name, size: f.size, mtime: f.lastModified }, 60000).catch(() => null))?.path;
    if (cur !== c) return false;
    showMsg('');
    if (!path) { note(`The MetalHDR Helper couldn't find “${f.name}” on disk (Spotlight), so it can't play it with ffmpeg.`, false); return false; }
    item.diskPath = path;
  }
  let probe;
  try { probe = await h.request('probe', { path }, 60000); } catch (e) {
    helperStatus = e.message;
    if (cur === c) note(`MetalHDR Helper: ${e.message}`, false);
    return false;
  }
  if (cur !== c) { h.request('release', { mediaId: probe.id }).catch(() => {}); return false; }
  const fileUrl = `${probe.server}/file/${probe.id}`;
  c.helper = { h, probe, fileUrl, src: null, mode: '' };
  c.notes = c.notes.filter((n) => !/Chrome can't|Chrome plays audio|No sound|Audio only/.test(n));
  if (!item.file) {
    // Opened from Finder: now that the size is known it gets the usual key (resume position, per-file settings).
    item.size = probe.size;
    item.key = c.key = files.fileKey({ name: item.name, size: probe.size });
    c.prefs = store.get(prefsKey(c.key), {});
    applyPrefs();
  }
  let start = item.file ? video.currentTime : 0;
  if (!item.file) {
    const saved = Number(store.get(`metalhdr-pos:${c.key}`, 0));
    if (saved > 10 && saved < probe.duration - 10) start = saved;
  }
  const wasPaused = item.file && video.paused;
  video.crossOrigin = 'anonymous'; // the helper's server sends CORS headers, so WebGPU can read the frames
  if (probe.direct) {
    // Chrome decodes it as is (an MP4 opened from Finder): read it straight from disk.
    c.helper.mode = 'the file, read from disk (Chrome decodes it)';
    c.url = fileUrl;
    loadUrl(fileUrl, item.name, c.key);
    preview.setSource(fileUrl);
  } else {
    const src = new HelperSource(video, probe);
    src.onError = (m) => { if (cur === c) showMsg(`MetalHDR Helper: ${m}`, 0, 'error'); };
    c.helper.src = src;
    c.helper.mode = 'ffmpeg → MediaSource';
    restoreSkip = true;
    loadUrl(null, item.name, c.key, () => { c.url = src.attach(start); });
    if (start > 1 && !item.file) showMsg(`Resumed at ${fmtTime(start)}`, 1800);
    // Seek thumbnails read the file itself, when Chrome can decode its video.
    if (!item.file) preview.setSource(src.vMode === 'copy' ? fileUrl : null);
  }
  if (wasPaused) video.pause();
  if (!item.file && !c.info) { c.demuxDone = false; startDemux(c); }
  else if (c.info) checkCodecs();
  refreshMenu();
  return true;
}

function helperAudio(index) {
  const src = cur?.helper?.src;
  if (!src) return;
  const p = src.probe.audio.findIndex((a) => a.index === index);
  const a = src.probe.audio[p];
  src.setAudio(index).then(() => { if (cur?.info) checkCodecs(); refreshMenu(); refreshSide(); });
  osd(`Audio: track ${p + 1}${a?.title || a?.lang ? `, ${a.title || langName(a.lang) || a.lang}` : ''}`);
}

function helperInfo() {
  const hp = cur?.helper;
  if (!hp) return cur?.helperTried ? { status: helperStatus } : null;
  const sum = hp.src?.summary;
  return { probe: hp.probe, mode: hp.mode, video: sum?.video, audio: sum?.audio, status: helperStatus };
}

// ---------- Subtitles ----------
function syncCC() {
  const cc = $('cc');
  cc.classList.toggle('on', !!subs.current && subs.visible);
  cc.classList.toggle('off', !subs.tracks.length);
}
function toggleSubs() {
  if (!subs.current) {
    const t = subs.get(cur?.prefs.lastSub) || subs.selectable[0];
    if (!t) { osd('No subtitles'); return; }
    chooseSub(t.id);
    return;
  }
  subs.setVisible(!subs.visible);
  osd(subs.visible ? 'Subtitles on' : 'Subtitles off');
}
function nextSub() {
  if (!subs.selectable.length) { osd('No subtitles'); return; }
  const ids = [null, ...subs.selectable.map((t) => t.id)];
  chooseSub(ids[(ids.indexOf(subs.current) + 1) % ids.length]);
}
const fmtDelay = (d) => `${d > 0 ? '+' : d < 0 ? '−' : ''}${Math.abs(Math.round(d * 1000))} ms`;
function nudgeSubDelay(d) {
  subs.setDelay(clamp(subs.delay + d, -60, 60));
  savePrefs({ subDelay: subs.delay });
  osd(`Subtitle delay ${fmtDelay(subs.delay)}`);
}
function nudgeSubSize(f) {
  subs.setScale(subs.scale + f);
  savePrefs({ subSize: subs.scale });
  store.set('metalhdr-subsize', subs.scale);
  osd(`Subtitle size ${Math.round(subs.scale * 100)}%`);
}
$('cc').addEventListener('click', () => openMenu('subs', $('cc')));

// ---------- Transport ----------
const togglePlay = () => { if (!video.getAttribute('src')) return openFilesDialog(); video.paused ? video.play().catch(() => {}) : video.pause(); };
const syncPlay = () => icon($('play'), video.paused ? 'play' : 'pause');
video.addEventListener('play', syncPlay);
video.addEventListener('pause', syncPlay);
syncPlay();
$('play').addEventListener('click', togglePlay);
$('prev').addEventListener('click', () => playIndex(index - 1));
$('next').addEventListener('click', () => playIndex(index + 1));
video.addEventListener('click', () => { if (swallowClick) swallowClick = false; else togglePlay(); });
video.addEventListener('dblclick', () => toggleFull());

const skip = (dt) => { if (video.duration) video.currentTime = clamp(video.currentTime + dt, 0, video.duration - 0.05); };

let showRemaining = false;
timeEl.addEventListener('click', () => { showRemaining = !showRemaining; syncTime(); });
const duration = () => (Number.isFinite(video.duration) ? video.duration : cur?.info?.duration || 0);

// Seek bar: click/drag to seek, hover for a thumbnail, chapter marks, A-B range.
const playedEl = seekEl.querySelector('.played'), knobEl = seekEl.querySelector('.knob'), marksEl = seekEl.querySelector('.marks'), abEl = seekEl.querySelector('.ab');
let dragging = false, dragTime = null;
function syncTime() {
  const d = duration(), t = dragging && dragTime !== null ? dragTime : video.currentTime;
  timeEl.textContent = `${showRemaining ? fmtTime(t - d) : fmtTime(t)} / ${fmtTime(d)}`;
  const pct = d ? `${clamp((t / d) * 100, 0, 100)}%` : '0%';
  playedEl.style.width = pct;
  knobEl.style.left = pct;
  syncChapter(t);
}
video.addEventListener('timeupdate', () => { syncTime(); checkSound(); grabArtwork(); });
video.addEventListener('durationchange', () => { syncTime(); drawMarks(); });
video.addEventListener('seeked', syncTime);
const timeAt = (x) => { const r = seekEl.getBoundingClientRect(); return clamp((x - r.left) / r.width, 0, 1) * duration(); };
// While dragging, only one seek is in flight (seeking a long-GOP 4K file can take a while).
function dragSeek(t) {
  dragTime = t;
  syncTime();
  if (!video.seeking) video.currentTime = t;
}
video.addEventListener('seeked', () => { if (dragging && dragTime !== null && Math.abs(video.currentTime - dragTime) > 0.05) video.currentTime = dragTime; });
seekEl.addEventListener('pointerdown', (e) => {
  if (!duration() || e.button !== 0) return;
  dragging = true;
  seekEl.setPointerCapture(e.pointerId);
  dragSeek(timeAt(e.clientX));
});
seekEl.addEventListener('pointermove', (e) => {
  const t = timeAt(e.clientX);
  if (dragging) dragSeek(t);
  showPreview(e.clientX, t);
});
const endDrag = (e) => {
  if (!dragging) return;
  dragging = false;
  video.currentTime = timeAt(e.clientX);
  dragTime = null;
};
seekEl.addEventListener('pointerup', endDrag);
seekEl.addEventListener('pointercancel', endDrag);
seekEl.addEventListener('pointerleave', () => { if (!dragging) previewEl.hidden = true; });

function showPreview(x, t) {
  const d = duration();
  if (!d) return;
  const r = seekEl.getBoundingClientRect();
  previewEl.hidden = false;
  const thumb = video.videoWidth > 0 && preview.request(t, d) && !preview.failed;
  previewEl.classList.toggle('nothumb', !thumb);
  const half = thumb ? 99 : 40;
  previewEl.style.left = `${clamp(x - r.left, half - r.left + 4, r.width - half + (innerWidth - r.right) - 4)}px`;
  previewEl.querySelector('.ptime').textContent = fmtTime(t);
  previewEl.querySelector('.pchap').textContent = chapterAt(t)?.title || '';
}

// ---------- Chapters ----------
const chapterAt = (t) => { let c = null; for (const ch of chapters) { if (ch.start <= t + 0.001) c = ch; else break; } return c; };
let shownChapter;
function syncChapter(t) {
  const c = chapterAt(t);
  if (c === shownChapter) return;
  shownChapter = c;
  $('chapter').textContent = c?.title || '';
  if (menuKind === 'chapters') refreshMenu();
}
function drawMarks() {
  const d = duration();
  marksEl.replaceChildren(...(d ? chapters.filter((c) => c.start > 0.25 && c.start < d) : []).map((c) => el('i', { className: 'chapter-mark', style: `left:${(c.start / d) * 100}%` })));
  $('chapters').hidden = !chapters.length;
}
function gotoChapter(dir) {
  if (!chapters.length) { skip(dir * 60); return; }
  const t = video.currentTime;
  let target;
  if (dir > 0) target = chapters.find((c) => c.start > t + 0.5);
  else {
    const curc = chapterAt(t), i = chapters.indexOf(curc);
    // Like a CD player: back to the start of this chapter, or the previous one if we're at its start.
    target = curc && t - curc.start > 3 ? curc : chapters[Math.max(0, i - 1)];
  }
  if (!target) return;
  video.currentTime = target.start;
  osd(target.title || `Chapter ${chapters.indexOf(target) + 1}`);
}
$('chapters').addEventListener('click', () => openMenu('chapters', $('chapters')));

// ---------- Volume (0-200%, through Web Audio above 100%) ----------
fx.volume = clamp(Number(store.get('metalhdr-volume', 1)) || 0, 0, 2);
fx.night = !!store.get('metalhdr-night', false);
video.muted = !!store.get('metalhdr-muted', false);
const syncVol = () => {
  icon($('mute'), video.muted || fx.volume === 0 ? 'muted' : 'vol');
  vol.value = String(Math.round((video.muted ? 0 : fx.volume) * 100));
  const pct = $('volpct');
  pct.textContent = `${Math.round(fx.volume * 100)}%`;
  pct.classList.toggle('boost', fx.volume > 1);
};
function setVolume(v, announce = true) {
  fx.volume = clamp(Math.round(v * 100) / 100, 0, 2);
  video.muted = fx.volume === 0;
  fx.apply();
  store.set('metalhdr-volume', fx.volume);
  syncVol();
  if (announce) osd(`Volume ${Math.round(fx.volume * 100)}%${fx.volume > 1 ? ' (boost)' : ''}`);
}
video.addEventListener('volumechange', () => { store.set('metalhdr-muted', video.muted); syncVol(); });
video.addEventListener('loadedmetadata', syncVol); // volumechange doesn't fire before a source is set
$('mute').addEventListener('click', () => { video.muted = !video.muted; });
vol.addEventListener('input', () => setVolume(Number(vol.value) / 100, false));
const nudgeVol = (d) => { video.muted = false; setVolume(fx.volume + d); };
function toggleNight() {
  fx.night = !fx.night;
  fx.apply();
  store.set('metalhdr-night', fx.night);
  osd(`Night mode ${fx.night ? 'on' : 'off'}`);
  refreshMenu();
}
function nudgeAudioDelay(d) {
  fx.delay = clamp(Math.round((fx.delay + d) * 1000) / 1000, 0, MAX_AUDIO_DELAY);
  fx.apply();
  savePrefs({ audioDelay: fx.delay });
  osd(`Audio delay ${fmtDelay(fx.delay)}${fx.delay === 0 && d < 0 ? ' (can only delay)' : ''}`);
  refreshMenu();
}
const AUDIO_DELAY_TIP = `Plays the sound later, up to ${MAX_AUDIO_DELAY} s, for when it comes before the picture. `
  + "Sound that lags behind the picture can't be pulled earlier: the browser can't play audio it hasn't decoded yet.";
syncVol();
fx.apply();
$('audio').addEventListener('click', () => openMenu('audio', $('audio')));

// Audio tracks: Chrome plays one (the first it can decode). Switching needs the
// AudioVideoTracks API, which stable Chrome only has behind a flag.
const audioSwitchable = () => !!video.audioTracks && video.audioTracks.length > 1;
function switchAudio(i) {
  const at = video.audioTracks;
  for (let k = 0; k < at.length; k++) at[k].enabled = k === i;
  const a = cur?.info?.tracks.filter((t) => t.type === 'audio')[i];
  if (a) cur.audioPlaying = a.id;
  osd(`Audio: ${a ? trackName(a, i) : `track ${i + 1}`}`);
  refreshMenu();
}

// ---------- Speed ----------
const RATES = [0.25, 0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3, 4];
function syncRate() {
  const r = video.playbackRate;
  const list = RATES.includes(r) ? RATES : [...RATES, r].sort((a, b) => a - b);
  rate.replaceChildren(...list.map((x) => el('option', { value: String(x), selected: x === r }, `${x}×`)));
}
function setRate(r) {
  r = Math.round(clamp(r, 0.25, 4) * 100) / 100;
  video.playbackRate = r;
  osd(`Speed ${r}×`);
}
video.addEventListener('ratechange', () => { syncRate(); updatePosition(); });
rate.addEventListener('change', () => { video.playbackRate = Number(rate.value); });
syncRate();

// ---------- Frame step ----------
// requestVideoFrameCallback reports the presented frame's real timestamp
// (mediaTime). Seeking to the middle of the neighbouring frame lands on it
// exactly, even with millisecond-rounded Matroska timestamps. While a step is
// landing, the frame it started from can be presented again: such frames are
// ignored, and a further step continues from where the pending one lands.
let frameMeta = null, stepTo = null, stepSeek = false, leaving = [], frameWatch = 0;
const frameDur = () => 1 / (cur?.info?.tracks.find((t) => t.type === 'video')?.fps || 30);
function captureFrame() {
  if (!('requestVideoFrameCallback' in video)) return;
  const id = ++frameWatch;
  const cb = (now, m) => {
    if (id !== frameWatch) return;
    if (!leaving.some((t) => Math.abs(t - m.mediaTime) < 1e-4)) {
      frameMeta = { mediaTime: m.mediaTime, at: video.currentTime };
      stepTo = null;
      leaving = [];
    }
    // While paused this only runs when a seek presents a frame.
    if (video.paused) video.requestVideoFrameCallback(cb);
  };
  video.requestVideoFrameCallback(cb);
}
// Registered when the seek starts: the new frame can be presented before 'seeked' fires.
video.addEventListener('seeking', () => {
  if (!stepSeek) { stepTo = null; leaving = []; }
  stepSeek = false;
  if (video.paused) captureFrame();
});
function stepFrame(dir) {
  if (!video.duration) return;
  video.pause();
  const d = frameDur();
  let base = stepTo;
  if (base === null && frameMeta && Math.abs(frameMeta.at - video.currentTime) < 1e-6) base = frameMeta.mediaTime;
  let target = video.currentTime + dir * d;
  if (base !== null) {
    if (dir < 0 ? base < d / 2 : base + d >= video.duration - 1e-3) return; // first / last frame
    leaving.push(base);
    stepTo = base + dir * d;
    target = stepTo + d / 2;
  }
  stepSeek = true;
  video.currentTime = clamp(target, 0, video.duration - 0.001);
}

// ---------- Loops ----------
let ab = { a: null, b: null };
function drawAb() {
  const d = duration();
  abEl.hidden = ab.a === null || !d;
  if (abEl.hidden) return;
  const b = ab.b ?? video.currentTime;
  abEl.style.left = `${(Math.min(ab.a, b) / d) * 100}%`;
  abEl.style.width = `${(Math.abs(b - ab.a) / d) * 100}%`;
}
function abPress() {
  const t = video.currentTime;
  if (ab.a === null) { ab.a = t; osd(`A-B loop: A at ${fmtTime(t, true)}, press B again for B`); }
  else if (ab.b === null) {
    if (Math.abs(t - ab.a) < 0.1) return;
    ab = { a: Math.min(ab.a, t), b: Math.max(ab.a, t) };
    osd(`A-B loop ${fmtTime(ab.a)} – ${fmtTime(ab.b)}`);
    watchAb();
    if (video.currentTime >= ab.b) video.currentTime = ab.a;
  } else { ab = { a: null, b: null }; osd('A-B loop off'); }
  drawAb();
  refreshMenu();
}
// Checked per presented frame only while a loop is set (timeupdate is only ~4 Hz).
function watchAb() {
  if (ab.b === null || !('requestVideoFrameCallback' in video)) return;
  video.requestVideoFrameCallback((now, m) => {
    if (ab.b === null) return;
    if (m.mediaTime >= ab.b) video.currentTime = ab.a;
    watchAb();
  });
}
video.addEventListener('timeupdate', () => { if (ab.b !== null && video.currentTime >= ab.b) video.currentTime = ab.a; });
function toggleLoop() { video.loop = !video.loop; osd(`Loop file ${video.loop ? 'on' : 'off'}`); refreshMenu(); }

// ---------- Aspect ratio ----------
// Forced ratios size the <video> box itself and stretch the picture into it
// (object-fit: fill), so content.js keeps its canvas exactly on the picture.
const ASPECTS = [
  { label: 'Fit', fit: 'contain' }, { label: 'Fill (crop)', short: 'Fill', fit: 'cover' }, { label: 'Stretch', fit: 'fill' },
  { label: '16:9', ratio: 16 / 9 }, { label: '4:3', ratio: 4 / 3 }, { label: '2.39:1', ratio: 2.39 }, { label: '1.85:1', ratio: 1.85 },
];
let aspect = 0;
function layoutVideo() {
  const a = ASPECTS[aspect], s = video.style;
  if (a.ratio) {
    const W = stage.clientWidth, H = stage.clientHeight;
    let w = W, h = W / a.ratio;
    if (h > H) { h = H; w = H * a.ratio; }
    Object.assign(s, { left: `${(W - w) / 2}px`, top: `${(H - h) / 2}px`, width: `${w}px`, height: `${h}px`, right: 'auto', bottom: 'auto', objectFit: 'fill' });
  } else {
    Object.assign(s, { left: '', top: '', width: '', height: '', right: '', bottom: '', objectFit: a.fit });
  }
  // A change of object-fit alone doesn't resize the element; content.js re-measures on window resize.
  window.dispatchEvent(new Event('resize'));
}
function setAspect(i, announce = true) {
  aspect = (i + ASPECTS.length) % ASPECTS.length;
  layoutVideo();
  $('aspect').textContent = ASPECTS[aspect].short || ASPECTS[aspect].label;
  $('aspect').classList.toggle('on', aspect !== 0);
  if (announce) { osd(`Aspect: ${ASPECTS[aspect].label}`); savePrefs({ aspect }); refreshMenu(); }
}
new ResizeObserver(() => { if (ASPECTS[aspect].ratio) layoutVideo(); }).observe(stage);
$('aspect').addEventListener('click', () => setAspect(aspect + 1));

// ---------- Snapshot (Shift+S): the decoded frame at full resolution, as PNG ----------
async function snapshotBlob() {
  if (!video.videoWidth) return null;
  const c = new OffscreenCanvas(video.videoWidth, video.videoHeight);
  c.getContext('2d').drawImage(video, 0, 0);
  return c.convertToBlob({ type: 'image/png' });
}
function snapshotName() {
  const t = video.currentTime, whole = Math.floor(t);
  const two = (n) => String(n).padStart(2, '0');
  const stamp = `${two(Math.floor(whole / 3600))}-${two(Math.floor(whole / 60) % 60)}-${two(whole % 60)}.${String(Math.floor((t - whole) * 1000)).padStart(3, '0')}`;
  return `${baseName(cur?.item.name || $('title').textContent || 'snapshot')}-${stamp}.png`;
}
async function snapshot() {
  const blob = await snapshotBlob();
  if (!blob) { osd('No picture to save'); return; }
  const a = el('a', { href: URL.createObjectURL(blob), download: snapshotName() });
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), 30000);
  osd(`Saved ${a.download}`);
}

// ---------- Media Session (macOS Now Playing, media keys) ----------
const ms = navigator.mediaSession;
function updateMediaSession() {
  if (!ms || !cur) return;
  try {
    ms.metadata = new MediaMetadata({
      title: cur.info?.title || baseName(cur.item.name),
      artist: playlist.length > 1 ? `${index + 1} of ${playlist.length}` : 'MetalHDR Player',
      album: cur.item.dir?.name || '',
      artwork: cur.artwork ? [{ src: cur.artwork.src, sizes: cur.artwork.sizes, type: 'image/jpeg' }] : [],
    });
  } catch {}
}
function updatePosition() {
  if (!ms?.setPositionState || !(video.duration > 0) || !Number.isFinite(video.duration)) return;
  try { ms.setPositionState({ duration: video.duration, playbackRate: video.playbackRate, position: clamp(video.currentTime, 0, video.duration) }); } catch {}
}
if (ms) {
  const handlers = {
    play: () => video.play().catch(() => {}),
    pause: () => video.pause(),
    stop: () => video.pause(),
    seekbackward: (d) => skip(-(d.seekOffset || 10)),
    seekforward: (d) => skip(d.seekOffset || 10),
    seekto: (d) => { video.currentTime = d.seekTime; },
    previoustrack: () => (playlist.length > 1 ? playIndex(index - 1) : gotoChapter(-1)),
    nexttrack: () => (playlist.length > 1 ? playIndex(index + 1) : gotoChapter(1)),
  };
  for (const [k, fn] of Object.entries(handlers)) { try { ms.setActionHandler(k, fn); } catch {} }
  for (const ev of ['loadedmetadata', 'seeked', 'play', 'pause']) video.addEventListener(ev, updatePosition);
  video.addEventListener('play', () => { ms.playbackState = 'playing'; });
  video.addEventListener('pause', () => { ms.playbackState = 'paused'; });
  video.addEventListener('loadedmetadata', updateMediaSession);
}
// Artwork: one small frame grab per file, once it has played a little (frame 0 is often black).
function grabArtwork() {
  if (!ms || !cur || cur.artwork !== null || !video.videoWidth || video.currentTime < Math.min(2, duration() / 4)) return;
  const c = cur;
  c.artwork = false;
  const w = 320, h = Math.round((320 * video.videoHeight) / video.videoWidth);
  const cv = new OffscreenCanvas(w, h);
  cv.getContext('2d').drawImage(video, 0, 0, w, h);
  cv.convertToBlob({ type: 'image/jpeg', quality: 0.8 }).then((blob) => new Promise((res) => {
    const r = new FileReader();
    r.onload = () => res(r.result);
    r.readAsDataURL(blob);
  })).then((src) => {
    if (cur !== c) return;
    c.artwork = { src, sizes: `${w}x${h}` };
    updateMediaSession();
  }).catch(() => {});
}

// ---------- Full screen ----------
// Requested on the stage, not the <video>: a full-screen <video> is
// composited by the browser itself and our canvas can't cover it.
const toggleFull = () => (document.fullscreenElement ? document.exitFullscreen() : stage.requestFullscreen());
const syncFull = () => icon($('full'), document.fullscreenElement ? 'exitFull' : 'full');
document.addEventListener('fullscreenchange', syncFull);
syncFull();
$('full').addEventListener('click', toggleFull);

// ---------- MetalHDR quick toggles ----------
let hdrSettings = { ...METALHDR_DEFAULTS };
const syncToggles = () => {
  $('hdr').classList.toggle('on', !!hdrSettings.enabled);
  $('split').classList.toggle('on', hdrSettings.view === 'split');
};
chrome.storage.sync.get(METALHDR_DEFAULTS, (s) => { hdrSettings = s; syncToggles(); });
chrome.storage.onChanged.addListener((changes, area) => {
  if (area !== 'sync') return;
  for (const [k, { newValue }] of Object.entries(changes)) hdrSettings[k] = newValue === undefined ? METALHDR_DEFAULTS[k] : newValue;
  syncToggles();
});
const toggleHdr = () => chrome.storage.sync.set({ enabled: !hdrSettings.enabled });
const toggleSplit = () => chrome.storage.sync.set({ view: hdrSettings.view === 'split' ? 'normal' : 'split' });
$('hdr').addEventListener('click', toggleHdr);
$('split').addEventListener('click', toggleSplit);

// ---------- Menus ----------
let menuKind = null, menuAnchor = null;
function openMenu(kind, anchor) {
  if (menuKind === kind) { closeMenu(); return; }
  menuKind = kind;
  menuAnchor = anchor;
  menu.hidden = false;
  refreshMenu();
  poke();
}
function closeMenu() { menuKind = null; menu.hidden = true; }
function refreshMenu() {
  if (!menuKind) return;
  const items = MENUS[menuKind]().filter(Boolean);
  menu.replaceChildren(...items.map(menuItem));
  const r = menuAnchor.getBoundingClientRect(), s = stage.getBoundingClientRect();
  menu.style.right = `${clamp(s.right - r.right - 60, 8, s.width - menu.offsetWidth - 8)}px`;
}
function menuItem(it) {
  if (it.head) return el('div', { className: 'head' }, it.head);
  if (it.hr) return el('hr');
  if (it.note) return el('div', { className: 'note' }, it.note);
  if (it.step) {
    return el('div', { className: 'step', title: it.title || '' },
      el('span', { className: 'lbl' }, it.step),
      el('button', { type: 'button', onclick: it.minus, title: 'Less' }, '−'),
      el('span', { className: 'val' }, it.value),
      el('button', { type: 'button', onclick: it.plus, title: 'More' }, '+'));
  }
  return el('button', {
    type: 'button', className: 'item', disabled: !!it.disabled, title: it.title || '',
    onclick: () => { it.onClick?.(); if (!it.keep) closeMenu(); else refreshMenu(); },
  }, el('span', { className: 'check' }, it.checked ? '✓' : ''), el('span', null, it.label, it.sub ? el('span', { className: 'sub' }, it.sub) : null));
}

const MENUS = {
  subs: () => [
    { head: 'Subtitles' },
    { label: 'Off', checked: !subs.current, onClick: () => chooseSub(null) },
    ...subs.tracks.map((t) => ({
      label: t.label, checked: subs.current === t.id, disabled: !!t.unsupported, onClick: () => chooseSub(t.id),
      sub: t.unsupported || [t.detail, !t.done ? `reading ${Math.round(t.progress * 100)}%` : `${t.cues.length} lines`].filter(Boolean).join(' · '),
    })),
    { label: 'Add subtitle file…', onClick: () => fileInput.click() },
    { hr: true },
    { step: 'Delay', value: fmtDelay(subs.delay), minus: () => nudgeSubDelay(-0.1), plus: () => nudgeSubDelay(0.1), title: 'Z / X: −/+ 100 ms. Positive = subtitles later.' },
    { step: 'Size', value: `${Math.round(subs.scale * 100)}%`, minus: () => nudgeSubSize(-0.1), plus: () => nudgeSubSize(0.1), title: 'Shift+G / G' },
  ],
  audio: () => {
    const auds = cur?.info?.tracks.filter((t) => t.type === 'audio') || [];
    const sw = audioSwitchable();
    const hs = cur?.helper?.src;
    return [
      { head: 'Audio tracks' },
      // Through the helper every track can be picked (ffmpeg converts it if needed).
      ...(hs ? hs.probe.audio.map((a, i) => ({
        label: `${i + 1}. ${a.title || langName(a.lang) || `Track ${i + 1}`}`,
        sub: [a.codec.toUpperCase(), fmtChannels(a.channels), a.title && langName(a.lang), a.default && 'default', !a.copy && 'converted by the helper'].filter(Boolean).join(' · '),
        checked: hs.a === a, onClick: () => helperAudio(a.index),
      })) : auds.map((a, i) => ({
        label: `${i + 1}. ${a.name || langName(a.language) || `Track ${a.id}`}`,
        sub: [a.codec, fmtChannels(a.channels), a.name && langName(a.language), decodable(a) === false && "Chrome can't decode this"].filter(Boolean).join(' · '),
        checked: cur.audioPlaying === a.id, disabled: !sw || decodable(a) === false, onClick: sw ? () => switchAudio(i) : null,
      }))),
      !hs && !auds.length && { note: cur?.info ? 'No audio tracks.' : 'Reading the file…' },
      !hs && !sw && auds.length > 1 && { note: "Chrome plays the first audio track it can decode and can't switch tracks (it needs chrome://flags → Experimental Web Platform features)." },
      { hr: true },
      { label: 'Night mode', sub: 'Quieter loud scenes, clearer dialogue (D)', checked: fx.night, keep: true, onClick: toggleNight },
      { step: 'Volume', value: `${Math.round(fx.volume * 100)}%`, minus: () => { nudgeVol(-0.05); refreshMenu(); }, plus: () => { nudgeVol(0.05); refreshMenu(); }, title: '↑ / ↓. Above 100% boosts the sound.' },
      { step: 'Delay', value: fmtDelay(fx.delay), minus: () => nudgeAudioDelay(-0.05), plus: () => nudgeAudioDelay(0.05), title: AUDIO_DELAY_TIP },
      { note: 'Delay only moves sound later (when it comes before the picture). Hover for why.' },
    ];
  },
  chapters: () => {
    const c = chapterAt(video.currentTime);
    return [{ head: 'Chapters' }, ...chapters.map((ch, i) => ({
      label: ch.title || `Chapter ${i + 1}`, sub: fmtTime(ch.start), checked: ch === c, onClick: () => { video.currentTime = ch.start; },
    })), { note: 'PgUp / PgDn: previous / next chapter' }];
  },
  more: () => [
    { head: 'Picture' },
    ...ASPECTS.map((a, i) => ({ label: a.label, checked: aspect === i, keep: true, onClick: () => setAspect(i) })),
    { label: 'Save snapshot (PNG)', sub: 'Shift+S', onClick: snapshot },
    { hr: true },
    { head: 'Playback' },
    { step: 'Speed', value: `${video.playbackRate}×`, minus: () => { setRate(video.playbackRate / 1.1); refreshMenu(); }, plus: () => { setRate(video.playbackRate * 1.1); refreshMenu(); }, title: '[ / ], Backspace = 1×' },
    { label: 'Loop this file', sub: 'Shift+L', checked: video.loop, keep: true, onClick: toggleLoop },
    { label: ab.a === null ? 'A-B loop: set A here' : ab.b === null ? 'A-B loop: set B here' : `A-B loop ${fmtTime(ab.a)} – ${fmtTime(ab.b)}: clear`, sub: 'B', checked: ab.b !== null, keep: true, onClick: abPress },
    { label: 'Keyboard shortcuts', sub: '?', onClick: toggleHelp },
  ],
  open: () => [
    { label: 'Open files…', sub: 'O', onClick: openFilesDialog },
    { label: 'Open folder…', sub: 'Shift+O', onClick: openFolderDialog },
    recent.length && { hr: true },
    recent.length && { head: 'Recent' },
    ...recent.slice(0, 8).map((r) => {
      const key = r.kind === 'dir' ? r.lastKey : r.key, pos = Number(store.get(`metalhdr-pos:${key}`, 0));
      return { label: r.kind === 'dir' ? `${r.name} / ${r.last}` : r.name, sub: [r.kind === 'dir' && 'folder', pos > 0 && `at ${fmtTime(pos)}`].filter(Boolean).join(' · '), onClick: () => openRecent(r) };
    }),
  ],
};
$('more').addEventListener('click', () => openMenu('more', $('more')));
$('open').addEventListener('click', () => openMenu('open', $('open')));
// A click outside an open menu only closes it (it doesn't also play/pause).
let swallowClick = false;
window.addEventListener('pointerdown', (e) => {
  swallowClick = false;
  if (menuKind && !menu.contains(e.target) && !e.target.closest('#controls button')) { closeMenu(); swallowClick = e.target === video; }
}, true);

// ---------- Side panel: media info / playlist ----------
let sideKind = null, sideTimer;
function openSide(kind) {
  if (sideKind === kind) { closeSide(); return; }
  sideKind = kind;
  side.hidden = false;
  clearInterval(sideTimer);
  // Live values (dropped frames, decoder colour space) refresh once a second while open.
  if (kind === 'info') sideTimer = setInterval(refreshSide, 1000);
  refreshSide();
}
function closeSide() { sideKind = null; side.hidden = true; clearInterval(sideTimer); }
function refreshSide() {
  if (sideKind === 'info') {
    $('side-title').textContent = 'Media info';
    renderInfo(sideBody, { item: cur?.item, info: cur?.info, video, subs, notes: cur?.notes, audioPlaying: cur?.audioPlaying, decodable, helper: helperInfo() });
  } else if (sideKind === 'playlist') {
    $('side-title').textContent = `Playlist (${playlist.length})`;
    sideBody.replaceChildren(playlist.length ? el('ol', null, ...playlist.map((it, i) => {
      const pos = Number(store.get(`metalhdr-pos:${it.key}`, 0)), dur = Number(store.get(`metalhdr-dur:${it.key}`, 0));
      return el('li', { className: i === index ? 'cur' : '', onclick: () => playIndex(i), title: it.name },
        el('span', { className: 'n' }, String(i + 1)),
        el('span', { className: 'name' }, it.name, it.subs.length ? el('span', { className: 'meta' }, `  +${it.subs.length} sub${it.subs.length > 1 ? 's' : ''}`) : null),
        el('span', { className: 'meta' }, i === index ? 'playing' : pos > 0 ? `${fmtTime(pos)}${dur ? ` / ${fmtTime(dur)}` : ''}` : dur ? fmtTime(dur) : ''));
    })) : el('p', { className: 'dim' }, 'Open several files or a folder to get a playlist.'));
  }
}
$('side-close').addEventListener('click', closeSide);
$('info').addEventListener('click', () => openSide('info'));
$('list').addEventListener('click', () => openSide('playlist'));

// ---------- Keyboard ----------
const KEYS = [
  ['Playback', [
    [['space', 'k'], 'Space / K', 'Play / pause', togglePlay],
    [['arrowleft', 'arrowright'], '← / →', 'Back / forward 5 s', (k) => skip(k === 'arrowleft' ? -5 : 5)],
    [['shift+arrowleft', 'shift+arrowright'], 'Shift+← / →', 'Back / forward 1 s', (k) => skip(k === 'shift+arrowleft' ? -1 : 1)],
    [['j', 'l'], 'J / L', 'Back / forward 10 s', (k) => skip(k === 'j' ? -10 : 10)],
    [[',', '.'], ', / .', 'Previous / next frame', (k) => stepFrame(k === ',' ? -1 : 1)],
    [['[', ']'], '[ / ]', 'Slower / faster', (k) => setRate(k === '[' ? video.playbackRate / 1.1 : video.playbackRate * 1.1)],
    [['backspace'], 'Backspace', 'Normal speed', () => setRate(1)],
    [['0', '1', '2', '3', '4', '5', '6', '7', '8', '9'], '0 – 9', 'Jump to 0 – 90%', (k) => { if (video.duration) video.currentTime = (Number(k) / 10) * video.duration; }],
    [['home', 'end'], 'Home / End', 'Start / end', (k) => (k === 'home' ? (video.currentTime = 0) : skip(Infinity))],
    [['pageup', 'pagedown'], 'PgUp / PgDn', 'Previous / next chapter', (k) => gotoChapter(k === 'pageup' ? -1 : 1)],
    [['p', 'n'], 'P / N', 'Previous / next file', (k) => playIndex(index + (k === 'n' ? 1 : -1))],
    [['b'], 'B', 'A-B loop: set A, set B, clear', abPress],
    [['shift+l'], 'Shift+L', 'Loop this file', toggleLoop],
  ]],
  ['Picture', [
    [['f'], 'F', 'Full screen', toggleFull],
    [['a'], 'A', 'Aspect: Fit, Fill, Stretch, 16:9, 4:3, 2.39, 1.85', () => setAspect(aspect + 1)],
    [['s'], 'S', 'Split compare (left = original)', toggleSplit],
    [['shift+s'], 'Shift+S', 'Save snapshot (PNG)', snapshot],
    [[], 'Alt+Shift+H', 'MetalHDR on / off', null],
  ]],
  ['Subtitles', [
    [['c'], 'C', 'Subtitles on / off', toggleSubs],
    [['v'], 'V', 'Next subtitle track', nextSub],
    [['z', 'x'], 'Z / X', 'Subtitle delay −/+ 100 ms', (k) => nudgeSubDelay(k === 'z' ? -0.1 : 0.1)],
    [['g', 'shift+g'], 'G / Shift+G', 'Subtitles larger / smaller', (k) => nudgeSubSize(k === 'g' ? 0.1 : -0.1)],
  ]],
  ['Sound', [
    [['arrowup', 'arrowdown'], '↑ / ↓', 'Volume (up to 200%)', (k) => nudgeVol(k === 'arrowup' ? 0.05 : -0.05)],
    [['m'], 'M', 'Mute', () => { video.muted = !video.muted; osd(video.muted ? 'Muted' : 'Sound on'); }],
    [['d'], 'D', 'Night mode (compressor)', toggleNight],
    [['shift+z', 'shift+x'], 'Shift+Z / X', 'Audio delay −/+ 50 ms', (k) => nudgeAudioDelay(k === 'shift+z' ? -0.05 : 0.05)],
  ]],
  ['Panels', [
    [['i'], 'I', 'Media info', () => openSide('info')],
    [['shift+p'], 'Shift+P', 'Playlist', () => openSide('playlist')],
    [['o'], 'O', 'Open files', openFilesDialog],
    [['shift+o'], 'Shift+O', 'Open folder', openFolderDialog],
    [['?'], '?', 'This help', () => toggleHelp()],
    [['escape'], 'Esc', 'Close panels', () => closeAll()],
  ]],
];
const KEYMAP = new Map();
for (const [, rows] of KEYS) for (const [keys, , , fn] of rows) for (const k of keys) KEYMAP.set(k, fn);

function closeAll() {
  const any = menuKind || sideKind || !help.hidden;
  closeMenu();
  closeSide();
  help.hidden = true;
  return any;
}
function toggleHelp() {
  if (!help.hidden) { help.hidden = true; return; }
  if (!help.firstChild) {
    help.append(el('div', { className: 'box' }, el('h2', null, 'Keyboard shortcuts'),
      ...KEYS.flatMap(([group, rows]) => [el('h3', null, group), ...rows.map(([, keys, label]) => el('div', { className: 'k' }, el('span', null, keys), el('span', null, label)))])));
    help.addEventListener('click', () => { help.hidden = true; });
  }
  help.hidden = false;
}

function keyName(e) {
  let k = e.key === ' ' ? 'space' : e.key.toLowerCase();
  // Letters and named keys take Shift as a modifier; symbols (? [ ]) already include it.
  if (e.shiftKey && (/^[a-z]$/.test(k) || k.length > 1)) k = `shift+${k}`;
  return k;
}
let handledKey = null;
window.addEventListener('keydown', (e) => {
  handledKey = null;
  if (e.metaKey || e.ctrlKey || e.altKey || e.target instanceof HTMLSelectElement) return;
  const k = keyName(e);
  if (k === 'escape') { if (closeAll()) e.preventDefault(); return; }
  const act = KEYMAP.get(k);
  if (!act) return;
  e.preventDefault();
  handledKey = e.code;
  act(k);
  poke();
}, true);
// A focused button (the last one clicked) would also act on Space's keyup.
window.addEventListener('keyup', (e) => { if (e.code === handledKey) { e.preventDefault(); handledKey = null; } }, true);

// ---------- Auto-hiding controls ----------
let idleTimer;
function poke() {
  stage.classList.remove('idle');
  clearTimeout(idleTimer);
  if (!video.paused && !menuKind) idleTimer = setTimeout(() => { if (!$('controls').matches(':hover') && !menuKind) stage.classList.add('idle'); }, 2500);
}
stage.addEventListener('mousemove', poke);
video.addEventListener('play', poke);
video.addEventListener('pause', poke);

// ---------- Start ----------
refreshRecent();
syncCC();

// Tests: ?src=<url>&test plays a URL directly.
if (params.get('src')) {
  video.crossOrigin = 'anonymous'; // keep the frame readable by WebGPU
  video.muted = true;
  video.loop = true;
  const name = params.get('src').split('/').pop();
  cur = newCur({ name, key: null, subs: [], file: null }, params.get('src'));
  loadUrl(cur.url, name, null);
}
// Files sent from Finder (Open With MetalHDR) through the helper and the background worker.
if (params.get('open')) {
  const key = params.get('open');
  chrome.storage.session.get(key).then((r) => {
    const paths = r[key];
    if (!Array.isArray(paths) || !paths.length) { showMsg('Those files are no longer available here: open them again from Finder.', 6000); return; }
    playlist = paths.map((p) => ({ name: p.split('/').pop(), diskPath: p, key: null, subs: [], file: null }));
    playIndex(0);
  });
}
// Test hooks (only with ?test).
if (TEST) {
  window.metalPlayer = {
    video, subs, fx, preview,
    get cur() { return cur; }, get playlist() { return playlist; }, get index() { return index; }, get chapters() { return chapters; },
    get frame() { return frameMeta; }, get aspect() { return ASPECTS[aspect].label; }, get ab() { return ab; },
    openEntries, openFolder, openRecent, playIndex, snapshotBlob, snapshotName, decodable, helperAudio,
    get helper() { const h = cur?.helper; return h ? { mode: h.mode, audio: h.src?.a?.index ?? null, aMode: h.src?.aMode, vMode: h.src?.vMode, error: h.src?.error ?? null } : null; },
    recent: () => files.listRecent(), analyser: () => fx.analyser(),
  };
}
