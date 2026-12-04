// Getting files into the player: the File System Access pickers (with a
// plain <input type=file> fallback), folders, drag and drop, matching
// subtitle files to videos, and the recent-files list (handles in IndexedDB,
// so a file can be reopened later after a permission prompt).
import { baseName } from './util.js';

export const VIDEO_EXT = /\.(mp4|m4v|mov|mkv|mk3d|webm|ogv|ts|m2ts|mts|3gp|mpg|mpeg|avi|wmv|flv|m4a|mp3|flac|opus|oga|ogg|wav)$/i;
export const SUB_EXT = /\.(srt|vtt|ass|ssa)$/i;
export const isVideo = (f) => VIDEO_EXT.test(f.name) || (/^(video|audio)\//.test(f.type) && !SUB_EXT.test(f.name));
export const isSub = (f) => SUB_EXT.test(f.name);
export const fileKey = (f) => `${f.name}:${f.size}`;
export const canPickFiles = typeof window.showOpenFilePicker === 'function';
export const canPickFolder = typeof window.showDirectoryPicker === 'function';

const natural = (a, b) => a.localeCompare(b, undefined, { numeric: true, sensitivity: 'base' });

export async function pickFiles() {
  const handles = await window.showOpenFilePicker({
    id: 'metalhdr-open', multiple: true,
    types: [
      { description: 'Videos', accept: { 'video/*': ['.mkv', '.mp4', '.m4v', '.mov', '.webm', '.ts', '.m2ts', '.avi'] } },
      { description: 'Subtitles', accept: { 'text/plain': ['.srt', '.vtt', '.ass', '.ssa'] } },
    ],
  });
  return Promise.all(handles.map(async (handle) => ({ file: await handle.getFile(), handle })));
}

export const pickFolder = () => window.showDirectoryPicker({ id: 'metalhdr-folder', mode: 'read' });

// Folder -> its videos and subtitles, plus subtitle subfolders ("Subs/",
// "Subs/<video name>/English.srt"). Getting a File is cheap: nothing is read.
const SUB_DIRS = /^(subs?|subtitles?|untertitel|sous-titres|subtitulos)$/i;
export async function scanFolder(dir) {
  const found = [];
  for await (const h of dir.values()) {
    if (h.kind === 'file') {
      if (VIDEO_EXT.test(h.name) || SUB_EXT.test(h.name)) found.push({ handle: h, path: h.name });
    } else if (SUB_DIRS.test(h.name)) {
      for await (const s of h.values()) {
        if (s.kind === 'file' && SUB_EXT.test(s.name)) found.push({ handle: s, path: `${h.name}/${s.name}`, inSubDir: true });
        else if (s.kind === 'directory') {
          for await (const t of s.values()) if (t.kind === 'file' && SUB_EXT.test(t.name)) found.push({ handle: t, path: `${h.name}/${s.name}/${t.name}`, inSubDir: true, group: s.name });
        }
      }
    }
  }
  return Promise.all(found.map(async (e) => ({ ...e, file: await e.handle.getFile() })));
}

// Subtitle files that belong to a video: movie.srt, movie.en.srt,
// movie_eng_forced.srt, Subs/movie/English.srt, or anything in Subs/ when the
// folder has a single video.
export function matchSubs(videoName, subs, videoCount) {
  const base = baseName(videoName).toLowerCase();
  return subs.filter((s) => {
    const sb = baseName(s.file.name).toLowerCase();
    if (sb === base || (sb.startsWith(base) && /^[._\-\s]/.test(sb.slice(base.length)))) return true;
    if (s.group && s.group.toLowerCase() === base) return true;
    return videoCount === 1 && !!s.inSubDir;
  }).sort((a, b) => natural(a.file.name, b.file.name));
}

// Entries ({ file, handle?, path?, ... }) -> sorted playlist items with their subtitles.
export function toPlaylist(entries, dir = null) {
  const vids = entries.filter((e) => isVideo(e.file)).sort((a, b) => natural(a.file.name, b.file.name));
  const subs = entries.filter((e) => isSub(e.file));
  const used = new Set();
  const items = vids.map((v) => {
    const s = matchSubs(v.file.name, subs, vids.length);
    s.forEach((x) => used.add(x));
    return { file: v.file, handle: v.handle || null, name: v.file.name, path: v.path || null, key: fileKey(v.file), subs: s.map((x) => x.file), dir };
  });
  return { items, extraSubs: subs.filter((s) => !used.has(s)).map((s) => s.file) };
}

// Drag and drop. Handles must be requested synchronously inside the drop
// event (the DataTransfer is emptied afterwards), so this returns a promise
// for { dirs, entries }.
export function readDrop(dt) {
  const items = [...(dt.items || [])].filter((i) => i.kind === 'file');
  const pending = items.map((i) => (typeof i.getAsFileSystemHandle === 'function' ? i.getAsFileSystemHandle().catch(() => null) : Promise.resolve(null)));
  const legacy = items.map((i) => (typeof i.webkitGetAsEntry === 'function' ? i.webkitGetAsEntry() : null));
  const plain = [...dt.files];
  return (async () => {
    const handles = await Promise.all(pending);
    const dirs = [], entries = [];
    if (handles.some(Boolean)) {
      for (const h of handles) {
        if (h?.kind === 'directory') dirs.push(h);
        else if (h?.kind === 'file') entries.push({ file: await h.getFile(), handle: h });
      }
    } else {
      for (const e of legacy) if (e?.isDirectory) dirs.push(entryAsHandle(e));
      for (const f of plain) if (isVideo(f) || isSub(f)) entries.push({ file: f });
    }
    return { dirs, entries };
  })();
}

// Wrap an old-style FileSystemDirectoryEntry so scanFolder() can walk it.
function entryAsHandle(entry) {
  return {
    kind: entry.isDirectory ? 'directory' : 'file',
    name: entry.name,
    getFile: () => new Promise((res, rej) => entry.file(res, rej)),
    async *values() {
      const reader = entry.createReader();
      for (;;) {
        const batch = await new Promise((res, rej) => reader.readEntries(res, rej));
        if (!batch.length) break;
        for (const e of batch) yield entryAsHandle(e);
      }
    },
  };
}

// <input type=file webkitdirectory> fallback: rebuild the folder from relative paths.
export function folderFromInput(fileList) {
  const out = [];
  for (const f of fileList) {
    const parts = (f.webkitRelativePath || f.name).split('/').slice(1);
    if (parts.length === 1 && (VIDEO_EXT.test(f.name) || SUB_EXT.test(f.name))) out.push({ file: f, path: parts[0] });
    else if (parts.length >= 2 && SUB_DIRS.test(parts[0]) && SUB_EXT.test(f.name)) out.push({ file: f, path: parts.join('/'), inSubDir: true, group: parts.length === 3 ? parts[1] : undefined });
  }
  return out;
}

export async function hasPermission(handle, ask) {
  if (typeof handle.queryPermission !== 'function') return true;
  if ((await handle.queryPermission({ mode: 'read' })) === 'granted') return true;
  return ask && (await handle.requestPermission({ mode: 'read' })) === 'granted';
}

// ---------- recent files (IndexedDB: handles can be stored, Files can't be reopened otherwise)
const MAX_RECENT = 12;
let dbp = null;
function db() {
  dbp ??= new Promise((resolve, reject) => {
    const req = indexedDB.open('metalhdr-player', 1);
    req.onupgradeneeded = () => req.result.createObjectStore('recent', { keyPath: 'id' });
    req.onsuccess = () => resolve(req.result);
    req.onerror = () => reject(req.error);
  });
  return dbp;
}
async function run(mode, fn) {
  const d = await db();
  return new Promise((resolve, reject) => {
    const tx = d.transaction('recent', mode);
    const req = fn(tx.objectStore('recent'));
    tx.oncomplete = () => resolve(req?.result);
    tx.onerror = tx.onabort = () => reject(tx.error);
  });
}

export async function listRecent() {
  try { return ((await run('readonly', (s) => s.getAll())) || []).sort((a, b) => b.time - a.time); } catch { return []; }
}

// { id, kind: 'file'|'dir', name, handle, key?, size?, last?, lastKey? }
export async function saveRecent(entry) {
  try {
    await run('readwrite', (s) => s.put({ ...entry, time: Date.now() }));
    const all = await listRecent();
    for (const old of all.slice(MAX_RECENT)) await run('readwrite', (s) => s.delete(old.id));
    return true;
  } catch (e) {
    // Handles that aren't real FileSystemHandles (e.g. old-style drop entries) can't be stored.
    return false;
  }
}

export async function forgetRecent(id) { try { await run('readwrite', (s) => s.delete(id)); } catch {} }
