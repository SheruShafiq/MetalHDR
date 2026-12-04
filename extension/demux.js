// MetalHDR demuxer: reads what a player needs to know from Matroska/WebM and
// MP4/MOV files without loading them. The file is a Blob and only headers
// (and, for subtitles, the blocks around them) are read through slices, so
// many-GB files are fine. Runs in a Worker in the player (demux-worker.js) and
// under Node in the tests; no DOM.
//
//   demux(blob, { onInfo, onCues, onProgress }) -> { info, cues }
//
// onInfo(info) fires as soon as tracks and chapters are known; text subtitle
// cues follow (onCues(trackId, newCues) in batches, onProgress(done, total)
// while Matroska clusters are walked).

import { assBlock, parseAssHeader, srtText, tx3gText, vttCueText } from './subtitle-format.js';

const MB = 1 << 20;
const utf8 = new TextDecoder('utf-8');

class Reader {
  constructor(blob) { this.blob = blob; this.size = blob.size; this.reads = 0; this.bytes = 0; }
  async read(pos, len) {
    pos = Math.max(0, pos);
    const end = Math.min(this.size, pos + len);
    if (end <= pos) return new Uint8Array(0);
    this.reads++;
    this.bytes += end - pos;
    return new Uint8Array(await this.blob.slice(pos, end).arrayBuffer());
  }
}

// Run fn over items with at most n reads in flight (blob slices are cheap but not free).
async function pool(items, n, fn) {
  let i = 0;
  const run = async () => { while (i < items.length) { const k = i++; await fn(items[k], k); } };
  await Promise.all(Array.from({ length: Math.min(n, items.length) }, run));
}

export async function demux(blob, opts = {}) {
  const r = new Reader(blob);
  const head = await r.read(0, 64);
  const ctx = {
    r,
    chunkSize: opts.chunkSize || 16 * MB,
    forceWalk: !!opts.forceWalk,
    onInfo: opts.onInfo || (() => {}),
    onCues: opts.onCues || (() => {}),
    onProgress: opts.onProgress || (() => {}),
    cues: {},
  };
  let info;
  if (head[0] === 0x1a && head[1] === 0x45 && head[2] === 0xdf && head[3] === 0xa3) info = await matroska(ctx);
  else if (isMp4(head)) info = await mp4(ctx);
  else {
    info = { container: sniff(head, blob.name || ''), size: r.size, duration: null, title: null, tracks: [], chapters: [], parsed: false };
    ctx.onInfo(info);
  }
  return { info, cues: ctx.cues, stats: { reads: r.reads, bytes: r.bytes } };
}

function isMp4(h) {
  const t = String.fromCharCode(h[4], h[5], h[6], h[7]);
  return ['ftyp', 'moov', 'mdat', 'free', 'wide', 'skip', 'pnot', 'uuid'].includes(t);
}

function sniff(h, name) {
  const s = String.fromCharCode(...h.subarray(0, 16));
  if (s.startsWith('RIFF') && s.slice(8, 12) === 'AVI ') return 'AVI';
  if (s.startsWith('RIFF') && s.slice(8, 12) === 'WAVE') return 'WAV';
  if (s.startsWith('OggS')) return 'Ogg';
  if (s.startsWith('FLV')) return 'Flash Video (FLV)';
  if (s.startsWith('fLaC')) return 'FLAC';
  if (s.startsWith('ID3') || (h[0] === 0xff && (h[1] & 0xe0) === 0xe0)) return 'MPEG audio';
  if (h[0] === 0x30 && h[1] === 0x26 && h[2] === 0xb2 && h[3] === 0x75) return 'Windows Media (ASF)';
  if (h[0] === 0 && h[1] === 0 && h[2] === 1 && h[3] === 0xba) return 'MPEG program stream';
  if (h[0] === 0x47 || h[4] === 0x47) return /\.m2ts$|\.mts$/i.test(name) ? 'MPEG-TS (Blu-ray M2TS)' : 'MPEG transport stream';
  return 'Unknown';
}

// ---------------------------------------------------------------- shared tables

// ITU-T H.273 code points (used by Matroska Colour and MP4 colr/vpcC alike).
const PRIMARIES = { 1: 'BT.709', 4: 'BT.470M', 5: 'BT.601 PAL', 6: 'BT.601 NTSC', 7: 'SMPTE 240M', 8: 'Film', 9: 'BT.2020', 10: 'XYZ', 11: 'DCI-P3', 12: 'Display P3', 22: 'EBU 3213' };
const TRANSFER = { 1: 'BT.709', 4: 'Gamma 2.2', 5: 'Gamma 2.8', 6: 'BT.601', 7: 'SMPTE 240M', 8: 'Linear', 11: 'xvYCC', 13: 'sRGB', 14: 'BT.2020 10-bit', 15: 'BT.2020 12-bit', 16: 'PQ (SMPTE ST 2084)', 17: 'SMPTE ST 428', 18: 'HLG (ARIB STD-B67)' };
const MATRIX = { 0: 'RGB', 1: 'BT.709', 4: 'FCC', 5: 'BT.601 PAL', 6: 'BT.601 NTSC', 7: 'SMPTE 240M', 8: 'YCgCo', 9: 'BT.2020 non-constant', 10: 'BT.2020 constant', 14: 'ICtCp' };

function colourInfo(c) {
  if (!c) return null;
  const out = {};
  if (PRIMARIES[c.primaries]) out.primaries = PRIMARIES[c.primaries];
  if (TRANSFER[c.transfer]) out.transfer = TRANSFER[c.transfer];
  if (MATRIX[c.matrix]) out.matrix = MATRIX[c.matrix];
  if (c.range === 1 || c.range === 2) out.range = c.range === 2 ? 'full' : 'limited';
  if (c.maxCLL) out.maxCLL = c.maxCLL;
  if (c.maxFALL) out.maxFALL = c.maxFALL;
  if (c.mastering && c.mastering.maxLum) {
    const m = c.mastering;
    const rx = m.rx || 0;
    out.mastering = {
      primaries: !rx ? null : Math.abs(rx - 0.708) < 0.01 ? 'BT.2020' : Math.abs(rx - 0.68) < 0.01 ? 'Display P3' : Math.abs(rx - 0.64) < 0.01 ? 'BT.709' : null,
      maxLum: m.maxLum, minLum: m.minLum,
    };
  }
  out.transferId = c.transfer;
  return Object.keys(out).length > 1 ? out : null;
}

function hdrFormat(colour, dv) {
  if (dv) {
    const base = { 1: ', HDR10 compatible', 2: ', SDR compatible', 4: ', HLG compatible', 6: ', BT.2100 compatible' }[dv.compat] || '';
    return `Dolby Vision profile ${dv.profile}${base}`;
  }
  if (colour?.transferId === 16) return colour.mastering || colour.maxCLL ? 'HDR10' : 'HDR (PQ)';
  if (colour?.transferId === 18) return 'HLG';
  return null;
}

// Dolby Vision decoder configuration record (MP4 dvcC/dvvC, Matroska BlockAddIDExtraData).
function dvConfig(u8) {
  if (!u8 || u8.length < 5) return null;
  return { profile: u8[2] >> 1, level: ((u8[2] & 1) << 5) | (u8[3] >> 3), compat: u8[4] >> 4 };
}

const hex2 = (n) => n.toString(16).toUpperCase().padStart(2, '0');
const AVC_PROFILES = { 66: 'Baseline', 77: 'Main', 88: 'Extended', 100: 'High', 110: 'High 10', 122: 'High 4:2:2', 244: 'High 4:4:4' };

function avcConfig(u8) {
  if (!u8 || u8.length < 4 || u8[0] !== 1) return {};
  const profile = AVC_PROFILES[u8[1]];
  return {
    profile: profile ? `${profile}@L${(u8[3] / 10).toFixed(1).replace(/\.0$/, '')}` : null,
    mime: `video/mp4; codecs="avc1.${hex2(u8[1])}${hex2(u8[2])}${hex2(u8[3])}"`,
    bitDepth: u8[1] === 110 || u8[1] === 122 || u8[1] === 244 ? 10 : 8,
  };
}

function hevcConfig(u8, tag = 'hvc1') {
  if (!u8 || u8.length < 23) return {};
  const space = u8[1] >> 6, tier = (u8[1] >> 5) & 1, idc = u8[1] & 31;
  let compat = ((u8[2] << 24) | (u8[3] << 16) | (u8[4] << 8) | u8[5]) >>> 0, rev = 0;
  for (let i = 0; i < 32; i++) { rev = (rev << 1) | (compat & 1); compat >>>= 1; }
  const cons = [...u8.subarray(6, 12)];
  while (cons.length && !cons[cons.length - 1]) cons.pop();
  const level = u8[12];
  const name = { 1: 'Main', 2: 'Main 10', 3: 'Main Still Picture', 4: 'Range Extensions' }[idc] || `profile ${idc}`;
  const bitDepth = (u8[17] & 7) + 8;
  const codec = [`${tag}.${['', 'A', 'B', 'C'][space]}${idc}`, (rev >>> 0).toString(16).toUpperCase(), `${tier ? 'H' : 'L'}${level}`, ...cons.map((b) => b.toString(16).toUpperCase())].join('.');
  return { profile: `${name}@L${(level / 30).toFixed(1).replace(/\.0$/, '')}${tier ? ' High tier' : ''}`, mime: `video/mp4; codecs="${codec}"`, bitDepth };
}

function av1Config(u8) {
  if (!u8 || u8.length < 4) return {};
  const profile = u8[1] >> 5, level = u8[1] & 31, tier = u8[2] >> 7, high = (u8[2] >> 6) & 1, twelve = (u8[2] >> 5) & 1;
  const bitDepth = twelve ? 12 : high ? 10 : 8;
  return {
    profile: `${['Main', 'High', 'Professional'][profile] || profile}`,
    mime: `video/mp4; codecs="av01.${profile}.${String(level).padStart(2, '0')}${tier ? 'H' : 'M'}.${String(bitDepth).padStart(2, '0')}"`,
    bitDepth,
  };
}

const AAC_TYPES = { 1: 'AAC Main', 2: 'AAC LC', 3: 'AAC SSR', 4: 'AAC LTP', 5: 'HE-AAC', 23: 'AAC LD', 29: 'HE-AAC v2', 39: 'AAC ELD', 42: 'xHE-AAC' };
const AAC_RATES = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350];
function aacConfig(u8) {
  if (!u8 || u8.length < 2) return { codec: 'AAC', mime: 'audio/mp4; codecs="mp4a.40.2"' };
  let aot = u8[0] >> 3, bit = 5;
  if (aot === 31) { aot = 32 + (((u8[0] & 7) << 3) | (u8[1] >> 5)); bit = 11; }
  const bits = (n) => { let v = 0; for (let i = 0; i < n; i++, bit++) v = (v << 1) | ((u8[bit >> 3] >> (7 - (bit & 7))) & 1); return v; };
  const si = bits(4);
  if (si === 15) bits(24);
  const ch = bits(4);
  return { codec: AAC_TYPES[aot] || 'AAC', mime: `audio/mp4; codecs="mp4a.40.${aot}"`, sampleRate: AAC_RATES[si], channels: ch === 7 ? 8 : ch || null };
}

// AC-3 acmod -> full-band channels
const AC3_CH = [2, 1, 2, 3, 3, 4, 4, 5];

const AUDIO = {
  aac: { codec: 'AAC', mime: 'audio/mp4; codecs="mp4a.40.2"' },
  ac3: { codec: 'AC-3 (Dolby Digital)', mime: 'audio/mp4; codecs="ac-3"' },
  eac3: { codec: 'E-AC-3 (Dolby Digital Plus)', mime: 'audio/mp4; codecs="ec-3"' },
  ac4: { codec: 'AC-4', mime: 'audio/mp4; codecs="ac-4"' },
  dts: { codec: 'DTS', mime: 'audio/mp4; codecs="dtsc"' },
  dtshd: { codec: 'DTS-HD', mime: 'audio/mp4; codecs="dtsh"' },
  dtsma: { codec: 'DTS-HD Master Audio', mime: 'audio/mp4; codecs="dtsl"' },
  dtse: { codec: 'DTS Express', mime: 'audio/mp4; codecs="dtse"' },
  dtsx: { codec: 'DTS:X', mime: 'audio/mp4; codecs="dtsx"' },
  truehd: { codec: 'Dolby TrueHD', mime: 'audio/mp4; codecs="mlpa"' },
  mp3: { codec: 'MP3', mime: 'audio/mpeg' },
  mp2: { codec: 'MP2', mime: null },
  mp1: { codec: 'MP1', mime: null },
  flac: { codec: 'FLAC', mime: 'audio/flac' },
  opus: { codec: 'Opus', mime: 'audio/webm; codecs="opus"' },
  vorbis: { codec: 'Vorbis', mime: 'audio/webm; codecs="vorbis"' },
  pcm: { codec: 'PCM', mime: 'audio/wav; codecs="1"' },
  alac: { codec: 'ALAC (Apple Lossless)', mime: 'audio/mp4; codecs="alac"' },
  wma: { codec: 'Windows Media Audio', mime: null },
  tta: { codec: 'TTA', mime: null },
  wavpack: { codec: 'WavPack', mime: null },
  real: { codec: 'RealAudio', mime: null },
  mpegh: { codec: 'MPEG-H 3D Audio', mime: 'audio/mp4; codecs="mhm1.0x0D"' },
};
const VIDEO = {
  avc: { codec: 'H.264 (AVC)', mime: 'video/mp4; codecs="avc1.640028"' },
  hevc: { codec: 'HEVC (H.265)', mime: 'video/mp4; codecs="hvc1.1.6.L120.90"' },
  av1: { codec: 'AV1', mime: 'video/mp4; codecs="av01.0.08M.08"' },
  vp9: { codec: 'VP9', mime: 'video/webm; codecs="vp9"' },
  vp8: { codec: 'VP8', mime: 'video/webm; codecs="vp8"' },
  vvc: { codec: 'VVC (H.266)', mime: 'video/mp4; codecs="vvc1.1.L51.CQA"' },
  mpeg2: { codec: 'MPEG-2 Video', mime: null },
  mpeg1: { codec: 'MPEG-1 Video', mime: null },
  mpeg4: { codec: 'MPEG-4 Part 2 (DivX/Xvid)', mime: null },
  msmpeg4: { codec: 'MS MPEG-4 (DivX 3)', mime: null },
  vc1: { codec: 'VC-1 / WMV', mime: null },
  theora: { codec: 'Theora', mime: 'video/ogg; codecs="theora"' },
  prores: { codec: 'Apple ProRes', mime: null },
  ffv1: { codec: 'FFV1', mime: null },
  mjpeg: { codec: 'Motion JPEG', mime: null },
  real: { codec: 'RealVideo', mime: null },
  h263: { codec: 'H.263', mime: null },
  raw: { codec: 'Uncompressed', mime: null },
};
// Chrome-relevant facts about well-known codecs it can't decode at all (no
// canPlayType string to ask about). The player uses `decodable` when `mime` is null.
const LOSSLESS = new Set(['pcm', 'flac', 'alac', 'truehd', 'dtsma', 'wavpack', 'tta']);
const NEVER = new Set(['mpeg2', 'mpeg1', 'mpeg4', 'msmpeg4', 'vc1', 'prores', 'ffv1', 'real', 'h263', 'wma', 'tta', 'wavpack', 'mp1']);

function codecEntry(kind, key, extra = {}) {
  const base = (kind === 'video' ? VIDEO : AUDIO)[key] || { codec: key, mime: null };
  return { codecKey: key, codec: base.codec, mime: base.mime, ...(NEVER.has(key) ? { decodable: false } : {}), ...extra };
}

const SUBS = {
  srt: 'SubRip (SRT)', ass: 'ASS', ssa: 'SSA', vtt: 'WebVTT', tx3g: 'Timed Text (tx3g)', qttext: 'QuickTime text',
  pgs: 'PGS (Blu-ray, bitmap)', vobsub: 'VobSub (DVD, bitmap)', dvb: 'DVB (bitmap)', textst: 'Blu-ray TextST', ttml: 'TTML', cea608: 'CEA-608 captions', cea708: 'CEA-708 captions', kate: 'Kate', usf: 'USF', arib: 'ARIB', bmp: 'Bitmap',
};
const BITMAP = new Set(['pgs', 'vobsub', 'dvb', 'bmp', 'arib']);
function subEntry(key) {
  const text = ['srt', 'ass', 'ssa', 'vtt', 'tx3g', 'qttext'].includes(key) ? key : null;
  return { codecKey: key, codec: SUBS[key] || key, text, bitmap: BITMAP.has(key) };
}

// ---------------------------------------------------------------- Matroska

const M = {
  EBML: 0x1a45dfa3, DocType: 0x4282, Segment: 0x18538067,
  SeekHead: 0x114d9b74, Seek: 0x4dbb, SeekID: 0x53ab, SeekPosition: 0x53ac,
  Info: 0x1549a966, TimestampScale: 0x2ad7b1, Duration: 0x4489, Title: 0x7ba9, MuxingApp: 0x4d80, WritingApp: 0x5741, DateUTC: 0x4461,
  Tracks: 0x1654ae6b, TrackEntry: 0xae,
  Cluster: 0x1f43b675, Timestamp: 0xe7, SimpleBlock: 0xa3, BlockGroup: 0xa0, Block: 0xa1, BlockDuration: 0x9b,
  BlockAdditions: 0x75a1, BlockMore: 0xa6, BlockAdditional: 0xa5,
  Cues: 0x1c53bb6b, CuePoint: 0xbb, CueTime: 0xb3, CueTrackPositions: 0xb7, CueTrack: 0xf7, CueClusterPosition: 0xf1, CueRelativePosition: 0xf0, CueDuration: 0xb2,
  Chapters: 0x1043a770, EditionEntry: 0x45b9, EditionFlagDefault: 0x45db, EditionFlagHidden: 0x45bd, ChapterAtom: 0xb6, ChapterTimeStart: 0x91, ChapterTimeEnd: 0x92,
  ChapterFlagHidden: 0x98, ChapterFlagEnabled: 0x4598, ChapterDisplay: 0x80, ChapString: 0x85,
  Tags: 0x1254c367, Tag: 0x7373, Targets: 0x63c0, TagTrackUID: 0x63c5, SimpleTag: 0x67c8, TagName: 0x45a3, TagString: 0x4487,
  Attachments: 0x1941a469,
};
const TOP_LEVEL = new Set([M.SeekHead, M.Info, M.Tracks, M.Cluster, M.Cues, M.Chapters, M.Tags, M.Attachments]);
const WANT = new Set([M.SeekHead, M.Info, M.Tracks, M.Cues, M.Chapters, M.Tags]);

function vint(u8, p, end, keepMarker) {
  if (p >= end) return null;
  const b = u8[p];
  if (!b) return null;
  const n = Math.clz32(b) - 23;
  if (p + n > end) return null;
  let v = keepMarker ? b : b & (0xff >> n);
  let ones = v === 0xff >> n;
  for (let i = 1; i < n; i++) { v = v * 256 + u8[p + i]; if (u8[p + i] !== 0xff) ones = false; }
  return { v, n, unknown: !keepMarker && ones };
}

function ebmlHeader(u8, p, end = u8.length) {
  const id = vint(u8, p, end, true);
  if (!id || id.n > 4) return null;
  const sz = vint(u8, p + id.n, end, false);
  if (!sz) return null;
  return { id: id.v, size: sz.unknown ? -1 : sz.v, hlen: id.n + sz.n };
}

function* children(u8, s, e) {
  let p = s;
  while (p < e) {
    const h = ebmlHeader(u8, p, e);
    if (!h) return;
    const ds = p + h.hlen;
    const de = h.size < 0 ? e : Math.min(e, ds + h.size);
    yield { id: h.id, s: ds, e: de };
    p = de;
  }
}

const uint = (u8, s, e) => { let v = 0; for (let i = s; i < e; i++) v = v * 256 + u8[i]; return v; };
const uidOf = (u8, s, e) => [...u8.subarray(s, e)].map(hex2).join('').replace(/^0+/, '');
const float = (u8, s, e) => {
  const dv = new DataView(u8.buffer, u8.byteOffset + s, e - s);
  return e - s === 4 ? dv.getFloat32(0) : e - s === 8 ? dv.getFloat64(0) : 0;
};
const str = (u8, s, e) => utf8.decode(u8.subarray(s, e)).replace(/\0+$/, '');

function mkvCodec(t) {
  const id = t.codecId, cp = t.codecPrivate;
  if (t.type === 'video') {
    if (id === 'V_MPEG4/ISO/AVC') return codecEntry('video', 'avc', avcConfig(cp));
    if (id === 'V_MPEGH/ISO/HEVC') return codecEntry('video', 'hevc', hevcConfig(cp));
    if (id === 'V_AV1') return codecEntry('video', 'av1', av1Config(cp?.length >= 4 ? cp : null));
    if (id === 'V_VP9') {
      // CodecPrivate: list of (id, len, value) features; 1 profile, 2 level, 3 bit depth
      const f = {};
      for (let p = 0; cp && p + 2 < cp.length; p += 2 + cp[p + 1]) f[cp[p]] = cp[p + 2];
      const extra = f[1] !== undefined ? { mime: `video/webm; codecs="vp09.${String(f[1]).padStart(2, '0')}.${String(f[2] || 10).padStart(2, '0')}.${String(f[3] || 8).padStart(2, '0')}"`, profile: `Profile ${f[1]}`, bitDepth: f[3] } : {};
      return codecEntry('video', 'vp9', extra);
    }
    if (id === 'V_VP8') return codecEntry('video', 'vp8');
    if (id === 'V_MPEGI/ISO/VVC') return codecEntry('video', 'vvc');
    if (id === 'V_MPEG2') return codecEntry('video', 'mpeg2');
    if (id === 'V_MPEG1') return codecEntry('video', 'mpeg1');
    if (id.startsWith('V_MPEG4/ISO/')) return codecEntry('video', 'mpeg4');
    if (id.startsWith('V_MPEG4/MS/')) return codecEntry('video', 'msmpeg4');
    if (id === 'V_THEORA') return codecEntry('video', 'theora');
    if (id === 'V_PRORES') return codecEntry('video', 'prores');
    if (id === 'V_FFV1') return codecEntry('video', 'ffv1');
    if (id === 'V_MJPEG') return codecEntry('video', 'mjpeg');
    if (id.startsWith('V_REAL/')) return codecEntry('video', 'real');
    if (id === 'V_UNCOMPRESSED') return codecEntry('video', 'raw');
    if (id === 'V_MS/VFW/FOURCC' && cp?.length >= 20) {
      const cc = String.fromCharCode(cp[16], cp[17], cp[18], cp[19]).toUpperCase();
      const key = /^(XVID|DIVX|DX50|FMP4|MP4V)$/.test(cc) ? 'mpeg4' : /^(MP4[123]|DIV3|MP43)$/.test(cc) ? 'msmpeg4'
        : /^(WMV[123]|WVC1|WMVA)$/.test(cc) ? 'vc1' : /^(H264|AVC1|X264)$/.test(cc) ? 'avc' : /^MJPG$/.test(cc) ? 'mjpeg' : null;
      return key ? codecEntry('video', key) : { codecKey: cc, codec: `VfW ${cc}`, mime: null };
    }
    return { codecKey: id, codec: id, mime: null };
  }
  if (t.type === 'audio') {
    if (id.startsWith('A_AAC')) {
      const c = aacConfig(cp);
      if (!cp && /SBR/.test(id)) c.codec = 'HE-AAC';
      return codecEntry('audio', 'aac', c);
    }
    if (id === 'A_AC3' || id.startsWith('A_AC3/')) return codecEntry('audio', 'ac3');
    if (id === 'A_EAC3') return codecEntry('audio', 'eac3');
    if (id === 'A_AC4') return codecEntry('audio', 'ac4');
    if (id === 'A_DTS') return codecEntry('audio', 'dts');
    if (id === 'A_DTS/EXPRESS') return codecEntry('audio', 'dtse');
    if (id === 'A_DTS/LOSSLESS') return codecEntry('audio', 'dtsma');
    if (id === 'A_TRUEHD' || id === 'A_MLP') return codecEntry('audio', 'truehd');
    if (id === 'A_MPEG/L3') return codecEntry('audio', 'mp3');
    if (id === 'A_MPEG/L2') return codecEntry('audio', 'mp2');
    if (id === 'A_MPEG/L1') return codecEntry('audio', 'mp1');
    if (id === 'A_FLAC') return codecEntry('audio', 'flac');
    if (id === 'A_OPUS') return codecEntry('audio', 'opus');
    if (id === 'A_VORBIS') return codecEntry('audio', 'vorbis');
    if (id.startsWith('A_PCM/')) return codecEntry('audio', 'pcm', { codec: id.includes('FLOAT') ? 'PCM (float)' : 'PCM' });
    if (id === 'A_ALAC') return codecEntry('audio', 'alac');
    if (id === 'A_TTA1') return codecEntry('audio', 'tta');
    if (id === 'A_WAVPACK4') return codecEntry('audio', 'wavpack');
    if (id.startsWith('A_REAL/')) return codecEntry('audio', 'real');
    if (id === 'A_MS/ACM' && cp?.length >= 2) {
      const tag = cp[0] | (cp[1] << 8);
      const key = { 0x1: 'pcm', 0x3: 'pcm', 0x55: 'mp3', 0x50: 'mp2', 0x2000: 'ac3', 0x2001: 'dts', 0xff: 'aac', 0x1610: 'aac', 0x161: 'wma', 0x162: 'wma', 0x163: 'wma', 0xf1ac: 'flac' }[tag];
      return key ? codecEntry('audio', key) : { codecKey: `acm${tag}`, codec: `ACM 0x${tag.toString(16)}`, mime: null };
    }
    return { codecKey: id, codec: id, mime: null };
  }
  if (t.type === 'subtitle') {
    const key = {
      'S_TEXT/UTF8': 'srt', 'S_TEXT/ASCII': 'srt', 'S_TEXT/SSA': 'ssa', 'S_SSA': 'ssa', 'S_TEXT/ASS': 'ass', 'S_ASS': 'ass',
      'S_TEXT/WEBVTT': 'vtt', 'D_WEBVTT/SUBTITLES': 'vtt', 'D_WEBVTT/CAPTIONS': 'vtt', 'D_WEBVTT/DESCRIPTIONS': 'vtt',
      'S_HDMV/PGS': 'pgs', 'S_VOBSUB': 'vobsub', 'S_DVBSUB': 'dvb', 'S_HDMV/TEXTST': 'textst', 'S_KATE': 'kate', 'S_TEXT/USF': 'usf', 'S_IMAGE/BMP': 'bmp', 'S_ARIBSUB': 'arib',
    }[id];
    return key ? subEntry(key) : { codecKey: id, codec: id, text: null, bitmap: false };
  }
  return { codecKey: id, codec: id, mime: null };
}

function parseMkvTrack(u8, s, e) {
  const t = { number: 0, uid: '', type: 0, codecId: '', codecPrivate: null, codecName: '', language: 'eng', bcp47: null, name: '',
    default: true, forced: false, enabled: true, hearingImpaired: false, commentary: false, defaultDuration: 0, video: null, audio: null, encodings: [], dv: null };
  for (const c of children(u8, s, e)) {
    switch (c.id) {
      case 0xd7: t.number = uint(u8, c.s, c.e); break;
      case 0x73c5: t.uid = uidOf(u8, c.s, c.e); break;
      case 0x83: t.type = uint(u8, c.s, c.e); break;
      case 0xb9: t.enabled = !!uint(u8, c.s, c.e); break;
      case 0x88: t.default = !!uint(u8, c.s, c.e); break;
      case 0x55aa: t.forced = !!uint(u8, c.s, c.e); break;
      case 0x55ab: t.hearingImpaired = !!uint(u8, c.s, c.e); break;
      case 0x55af: t.commentary = !!uint(u8, c.s, c.e); break;
      case 0x536e: t.name = str(u8, c.s, c.e); break;
      case 0x22b59c: t.language = str(u8, c.s, c.e); break;
      case 0x22b59d: t.bcp47 = str(u8, c.s, c.e); break;
      case 0x86: t.codecId = str(u8, c.s, c.e); break;
      case 0x63a2: t.codecPrivate = u8.slice(c.s, c.e); break;
      case 0x258688: t.codecName = str(u8, c.s, c.e); break;
      case 0x23e383: t.defaultDuration = uint(u8, c.s, c.e); break;
      case 0xe0: t.video = parseMkvVideo(u8, c.s, c.e); break;
      case 0xe1: t.audio = parseMkvAudio(u8, c.s, c.e); break;
      case 0x6d80: t.encodings = parseMkvEncodings(u8, c.s, c.e); break;
      case 0x41e4: { // BlockAdditionMapping: Dolby Vision configuration lives here
        let type = 0, extra = null;
        for (const d of children(u8, c.s, c.e)) {
          if (d.id === 0x41e7) type = uint(u8, d.s, d.e);
          if (d.id === 0x41ed) extra = u8.slice(d.s, d.e);
        }
        if (type === 0x64766343 || type === 0x64767643) t.dv = dvConfig(extra);
        break;
      }
    }
  }
  return t;
}

function parseMkvVideo(u8, s, e) {
  const v = { width: 0, height: 0, displayWidth: 0, displayHeight: 0, displayUnit: 0, interlaced: 0, frameRate: 0, colour: null, crop: [0, 0, 0, 0] };
  for (const c of children(u8, s, e)) {
    switch (c.id) {
      case 0xb0: v.width = uint(u8, c.s, c.e); break;
      case 0xba: v.height = uint(u8, c.s, c.e); break;
      case 0x54b0: v.displayWidth = uint(u8, c.s, c.e); break;
      case 0x54ba: v.displayHeight = uint(u8, c.s, c.e); break;
      case 0x54b2: v.displayUnit = uint(u8, c.s, c.e); break;
      case 0x9a: v.interlaced = uint(u8, c.s, c.e); break;
      case 0x2383e3: v.frameRate = float(u8, c.s, c.e); break;
      case 0x55b0: v.colour = parseMkvColour(u8, c.s, c.e); break;
    }
  }
  return v;
}

function parseMkvColour(u8, s, e) {
  const c = { matrix: 2, primaries: 2, transfer: 2, range: 0, bits: 0, maxCLL: 0, maxFALL: 0, mastering: null };
  for (const d of children(u8, s, e)) {
    switch (d.id) {
      case 0x55b1: c.matrix = uint(u8, d.s, d.e); break;
      case 0x55b2: c.bits = uint(u8, d.s, d.e); break;
      case 0x55b9: c.range = uint(u8, d.s, d.e); break;
      case 0x55ba: c.transfer = uint(u8, d.s, d.e); break;
      case 0x55bb: c.primaries = uint(u8, d.s, d.e); break;
      case 0x55bc: c.maxCLL = uint(u8, d.s, d.e); break;
      case 0x55bd: c.maxFALL = uint(u8, d.s, d.e); break;
      case 0x55d0: {
        const m = {};
        for (const x of children(u8, d.s, d.e)) {
          if (x.id === 0x55d1) m.rx = float(u8, x.s, x.e);
          if (x.id === 0x55d9) m.maxLum = float(u8, x.s, x.e);
          if (x.id === 0x55da) m.minLum = float(u8, x.s, x.e);
        }
        c.mastering = m;
        break;
      }
    }
  }
  return c;
}

function parseMkvAudio(u8, s, e) {
  const a = { sampleRate: 8000, outputSampleRate: 0, channels: 1, bitDepth: 0 };
  for (const c of children(u8, s, e)) {
    if (c.id === 0xb5) a.sampleRate = float(u8, c.s, c.e);
    if (c.id === 0x78b5) a.outputSampleRate = float(u8, c.s, c.e);
    if (c.id === 0x9f) a.channels = uint(u8, c.s, c.e);
    if (c.id === 0x6264) a.bitDepth = uint(u8, c.s, c.e);
  }
  return a;
}

function parseMkvEncodings(u8, s, e) {
  const out = [];
  for (const enc of children(u8, s, e)) {
    if (enc.id !== 0x6240) continue;
    const x = { order: 0, scope: 1, type: 0, algo: 0, settings: null };
    for (const c of children(u8, enc.s, enc.e)) {
      if (c.id === 0x5031) x.order = uint(u8, c.s, c.e);
      if (c.id === 0x5032) x.scope = uint(u8, c.s, c.e);
      if (c.id === 0x5033) x.type = uint(u8, c.s, c.e);
      if (c.id === 0x5034) {
        for (const d of children(u8, c.s, c.e)) {
          if (d.id === 0x4254) x.algo = uint(u8, d.s, d.e);
          if (d.id === 0x4255) x.settings = u8.slice(d.s, d.e);
        }
      }
      if (c.id === 0x5035) x.type = 1;
    }
    out.push(x);
  }
  return out.sort((a, b) => b.order - a.order); // decode highest order first
}

async function inflate(u8) {
  const ds = new DecompressionStream('deflate');
  const out = new Response(new Blob([u8]).stream().pipeThrough(ds));
  return new Uint8Array(await out.arrayBuffer());
}

// Undo Matroska content encodings (zlib, header stripping) for frames or CodecPrivate.
async function decode(u8, encodings, scopeBit) {
  for (const enc of encodings) {
    if (!(enc.scope & scopeBit)) continue;
    if (enc.type !== 0) return null; // encrypted
    if (enc.algo === 0) u8 = await inflate(u8);
    else if (enc.algo === 3) { const s = enc.settings || new Uint8Array(0); const o = new Uint8Array(s.length + u8.length); o.set(s); o.set(u8, s.length); u8 = o; }
    else return null; // bzlib / lzo: not worth supporting for subtitles
  }
  return u8;
}

function parseMkvChapters(u8, s, e) {
  let chosen = null;
  for (const ed of children(u8, s, e)) {
    if (ed.id !== M.EditionEntry) continue;
    let isDefault = false, hidden = false;
    const atoms = [];
    for (const c of children(u8, ed.s, ed.e)) {
      if (c.id === M.EditionFlagDefault) isDefault = !!uint(u8, c.s, c.e);
      if (c.id === M.EditionFlagHidden) hidden = !!uint(u8, c.s, c.e);
      if (c.id === M.ChapterAtom) atoms.push(parseMkvAtom(u8, c.s, c.e));
    }
    if (!chosen || (isDefault && !chosen.isDefault) || (chosen.hidden && !hidden)) chosen = { isDefault, hidden, atoms };
  }
  if (!chosen) return [];
  let atoms = chosen.atoms.filter((a) => !a.hidden && a.enabled);
  // A single wrapper chapter with sub-chapters: show the sub-chapters.
  if (atoms.length === 1 && atoms[0].children.length > 1) atoms = atoms[0].children.filter((a) => !a.hidden && a.enabled);
  return atoms.map((a) => ({ start: a.start / 1e9, end: a.end ? a.end / 1e9 : null, title: a.title })).sort((a, b) => a.start - b.start);
}

function parseMkvAtom(u8, s, e) {
  const a = { start: 0, end: 0, title: '', hidden: false, enabled: true, children: [] };
  for (const c of children(u8, s, e)) {
    if (c.id === M.ChapterTimeStart) a.start = uint(u8, c.s, c.e);
    if (c.id === M.ChapterTimeEnd) a.end = uint(u8, c.s, c.e);
    if (c.id === M.ChapterFlagHidden) a.hidden = !!uint(u8, c.s, c.e);
    if (c.id === M.ChapterFlagEnabled) a.enabled = !!uint(u8, c.s, c.e);
    if (c.id === M.ChapterDisplay && !a.title) for (const d of children(u8, c.s, c.e)) if (d.id === M.ChapString) a.title = str(u8, d.s, d.e);
    if (c.id === M.ChapterAtom) a.children.push(parseMkvAtom(u8, c.s, c.e));
  }
  return a;
}

// Per-track statistics written by mkvmerge/ffmpeg (BPS, NUMBER_OF_FRAMES, DURATION).
function parseMkvTags(u8, s, e, out) {
  for (const tag of children(u8, s, e)) {
    if (tag.id !== M.Tag) continue;
    let uid = '';
    const vals = {};
    for (const c of children(u8, tag.s, tag.e)) {
      if (c.id === M.Targets) for (const d of children(u8, c.s, c.e)) if (d.id === M.TagTrackUID) uid = uidOf(u8, d.s, d.e);
      if (c.id === M.SimpleTag) {
        let name = '', value = '';
        for (const d of children(u8, c.s, c.e)) {
          if (d.id === M.TagName) name = str(u8, d.s, d.e).toUpperCase();
          if (d.id === M.TagString) value = str(u8, d.s, d.e);
        }
        if (name) vals[name] = value;
      }
    }
    const key = uid || 'global';
    out[key] = { ...(out[key] || {}), ...vals };
  }
}

function parseMkvCues(u8, s, e, want) {
  const out = [];
  for (const cp of children(u8, s, e)) {
    if (cp.id !== M.CuePoint) continue;
    let time = 0;
    const positions = [];
    for (const c of children(u8, cp.s, cp.e)) {
      if (c.id === M.CueTime) time = uint(u8, c.s, c.e);
      if (c.id === M.CueTrackPositions) {
        const p = { track: 0, cluster: -1, rel: -1, duration: -1 };
        for (const d of children(u8, c.s, c.e)) {
          if (d.id === M.CueTrack) p.track = uint(u8, d.s, d.e);
          if (d.id === M.CueClusterPosition) p.cluster = uint(u8, d.s, d.e);
          if (d.id === M.CueRelativePosition) p.rel = uint(u8, d.s, d.e);
          if (d.id === M.CueDuration) p.duration = uint(u8, d.s, d.e);
        }
        positions.push(p);
      }
    }
    for (const p of positions) if (want.has(p.track)) out.push({ time, ...p });
  }
  return out;
}

const parseDuration = (s) => { const m = /^(\d+):(\d+):([\d.]+)/.exec(s || ''); return m ? Number(m[1]) * 3600 + Number(m[2]) * 60 + Number(m[3]) : 0; };

async function matroska(ctx) {
  const { r } = ctx;
  const u8 = await r.read(0, 4096);
  const eh = ebmlHeader(u8, 0);
  let docType = 'matroska';
  for (const c of children(u8, eh.hlen, Math.min(u8.length, eh.hlen + eh.size))) if (c.id === M.DocType) docType = str(u8, c.s, c.e);

  // Segment (skipping any junk before it)
  let pos = eh.hlen + eh.size, seg = null;
  for (let guard = 0; guard < 32 && pos < r.size; guard++) {
    const h = ebmlHeader(await r.read(pos, 16), 0);
    if (!h) break;
    if (h.id === M.Segment) { seg = { start: pos + h.hlen, end: h.size < 0 ? r.size : Math.min(r.size, pos + h.hlen + h.size) }; break; }
    if (h.size < 0) break;
    pos += h.hlen + h.size;
  }
  if (!seg) throw new Error('Matroska file without a Segment');

  // Top-level elements: walk them up to the first Cluster, then follow the
  // SeekHead(s) for anything stored after the clusters (Cues, Tags, sometimes Chapters).
  const loaded = new Map(); // id -> [{ u8 }]
  const visited = new Set();
  const seeks = [];
  let firstCluster = -1;
  const load = async (at, expect) => {
    if (visited.has(at) || at >= seg.end) return null;
    visited.add(at);
    const h = ebmlHeader(await r.read(at, 16), 0);
    if (!h || (expect && h.id !== expect)) return null;
    if (!WANT.has(h.id) || h.size < 0 || h.size > 256 * MB) return h;
    const body = await r.read(at + h.hlen, h.size);
    if (h.id === M.SeekHead) {
      for (const sk of children(body, 0, body.length)) {
        if (sk.id !== M.Seek) continue;
        let id = 0, p = -1;
        for (const c of children(body, sk.s, sk.e)) {
          if (c.id === M.SeekID) id = uint(body, c.s, c.e);
          if (c.id === M.SeekPosition) p = uint(body, c.s, c.e);
        }
        if (p >= 0) seeks.push({ id, pos: seg.start + p });
      }
    } else {
      if (!loaded.has(h.id)) loaded.set(h.id, []);
      loaded.get(h.id).push(body);
    }
    return h;
  };
  pos = seg.start;
  for (let n = 0; n < 4096 && pos < seg.end; n++) {
    const h = ebmlHeader(await r.read(pos, 16), 0);
    if (!h) break;
    if (h.id === M.Cluster) { firstCluster = pos; break; }
    if (h.size < 0) break;
    await load(pos);
    pos += h.hlen + h.size;
  }
  while (seeks.length) {
    const s = seeks.shift();
    if (s.id === M.Cluster && firstCluster < 0) firstCluster = s.pos;
    if (WANT.has(s.id)) await load(s.pos, s.id);
  }

  // Info
  let scale = 1e6, durationTicks = 0, title = null, muxingApp = '', writingApp = '', date = null;
  for (const b of loaded.get(M.Info) || []) {
    for (const c of children(b, 0, b.length)) {
      if (c.id === M.TimestampScale) scale = uint(b, c.s, c.e) || 1e6;
      if (c.id === M.Duration) durationTicks = float(b, c.s, c.e);
      if (c.id === M.Title) title = str(b, c.s, c.e) || null;
      if (c.id === M.MuxingApp) muxingApp = str(b, c.s, c.e);
      if (c.id === M.WritingApp) writingApp = str(b, c.s, c.e);
      if (c.id === M.DateUTC) {
        const dv = new DataView(b.buffer, b.byteOffset + c.s, c.e - c.s);
        if (c.e - c.s === 8) date = new Date(Date.UTC(2001, 0, 1) + Number(dv.getBigInt64(0) / 1000000n)).toISOString();
      }
    }
  }
  const tags = {};
  for (const b of loaded.get(M.Tags) || []) parseMkvTags(b, 0, b.length, tags);
  if (!title && tags.global?.TITLE) title = tags.global.TITLE;

  const raw = [];
  for (const b of loaded.get(M.Tracks) || []) for (const c of children(b, 0, b.length)) if (c.id === M.TrackEntry) raw.push(parseMkvTrack(b, c.s, c.e));
  let chapters = [];
  for (const b of loaded.get(M.Chapters) || []) { chapters = parseMkvChapters(b, 0, b.length); if (chapters.length) break; }

  const duration = durationTicks ? (durationTicks * scale) / 1e9 : null;
  chapters.forEach((c, i) => { if (c.end === null) c.end = chapters[i + 1]?.start ?? duration; });
  const tracks = [];
  for (const t of raw) {
    t.type = { 1: 'video', 2: 'audio', 17: 'subtitle', 33: 'metadata' }[t.type] || 'other';
    const st = tags[t.uid] || {};
    const out = {
      id: t.number, type: t.type, codecId: t.codecId, ...mkvCodec(t),
      language: t.bcp47 || t.language || 'und', name: t.name, default: t.default, forced: t.forced, enabled: t.enabled,
      hearingImpaired: t.hearingImpaired, commentary: t.commentary,
      bitrate: Number(st.BPS) || null, frames: Number(st.NUMBER_OF_FRAMES) || null,
    };
    if (t.encodings.some((x) => x.type !== 0)) out.encrypted = true;
    if (t.type === 'video' && t.video) {
      const v = t.video;
      Object.assign(out, { width: v.width, height: v.height });
      if (v.displayWidth && v.displayHeight && v.displayUnit === 0 && (v.displayWidth !== v.width || v.displayHeight !== v.height)) {
        Object.assign(out, { displayWidth: v.displayWidth, displayHeight: v.displayHeight });
      }
      const fps = t.defaultDuration ? 1e9 / t.defaultDuration : v.frameRate
        || (out.frames && st.DURATION ? out.frames / parseDuration(st.DURATION) : 0);
      if (fps) out.fps = Math.round(fps * 1000) / 1000;
      if (v.interlaced === 1) out.interlaced = true;
      if (v.colour?.bits) out.bitDepth = v.colour.bits;
      out.colour = colourInfo(v.colour);
      if (t.dv) out.dolbyVision = t.dv;
      out.hdr = hdrFormat(out.colour, t.dv);
    }
    if (t.type === 'audio' && t.audio) {
      out.channels = out.channels && t.audio.channels === 1 ? out.channels : t.audio.channels;
      out.sampleRate = t.audio.outputSampleRate || t.audio.sampleRate || out.sampleRate;
      if (t.audio.bitDepth && LOSSLESS.has(out.codecKey)) out.bitDepth = t.audio.bitDepth;
    }
    tracks.push({ ...out, _enc: t.encodings, _cp: t.codecPrivate, _dd: t.defaultDuration });
  }
  const app = [muxingApp, writingApp].filter(Boolean).join(' / ');
  const info = {
    container: docType === 'webm' ? 'WebM' : 'Matroska', size: r.size, duration, title, app, date,
    bitrate: duration ? Math.round((r.size * 8) / duration) : null,
    tracks: tracks.map(({ _enc, _cp, _dd, ...t }) => t), chapters, parsed: true,
  };
  ctx.onInfo(info);

  // ----- text subtitles
  const text = tracks.filter((t) => t.type === 'subtitle' && t.text && !t.encrypted);
  if (!text.length || firstCluster < 0) return info;
  const states = new Map();
  for (const t of text) {
    let header = null;
    if (t.text === 'ass' || t.text === 'ssa') {
      const cp = t._cp ? await decode(t._cp, t._enc, 2) : null;
      header = parseAssHeader(cp ? utf8.decode(cp) : '');
    }
    states.set(t.id, { track: t, header, cues: [], pending: null, sent: 0, dd: t._dd / 1e9 });
    ctx.cues[t.id] = [];
  }

  // Fast path: Cues that index every subtitle block (mkvmerge and ffmpeg both
  // write one per subtitle frame) let us read just those blocks.
  let done = false;
  const cueBufs = loaded.get(M.Cues) || [];
  if (!ctx.forceWalk && cueBufs.length) {
    const entries = [];
    for (const b of cueBufs) entries.push(...parseMkvCues(b, 0, b.length, new Set(states.keys())));
    const complete = text.every((t) => {
      const n = entries.filter((e) => e.track === t.id && e.rel >= 0).length;
      return n > 0 && (!t.frames || n >= t.frames);
    });
    if (complete) done = await mkvFromCues(ctx, seg, scale, entries, states);
  }
  if (!done) await mkvWalk(ctx, seg, firstCluster, scale, states);
  for (const st of states.values()) flushState(ctx, st, true);
  for (const t of info.tracks) if (states.has(t.id)) t.cueCount = ctx.cues[t.id].length;
  return info;
}

async function blockCue(st, time, dur, payload, additions) {
  const t = st.track;
  let u8 = payload;
  if (t._enc.length) { u8 = await decode(u8, t._enc, 1); if (!u8) return; }
  const s = utf8.decode(u8);
  let cue;
  if (t.text === 'srt') cue = srtText(s);
  else if (t.text === 'ass' || t.text === 'ssa') cue = assBlock(s, st.header);
  else if (t.text === 'vtt') cue = vttCueText(s, additions ? utf8.decode(additions).split('\n')[0] : '');
  if (st.pending) { // previous cue had no duration: it lasts until this one
    const p = st.pending;
    p.end = Math.min(time, p.start + 10);
    if (p.end > p.start) st.cues.push(p);
    st.pending = null;
  }
  if (!cue || !cue.text) return;
  if (!dur && st.dd) dur = st.dd;
  const c = { start: time, end: time + (dur || 0), ...cue };
  if (dur) st.cues.push(c); else st.pending = c;
}

function flushState(ctx, st, final) {
  if (final && st.pending) { st.pending.end = st.pending.start + 5; st.cues.push(st.pending); st.pending = null; }
  const fresh = st.cues.slice(st.sent);
  st.sent = st.cues.length;
  if (final) st.cues.sort((a, b) => a.start - b.start);
  ctx.cues[st.track.id] = st.cues;
  if (fresh.length || final) ctx.onCues(st.track.id, fresh, final);
}

// Block payload: track number (vint), int16 timecode, flags, data.
function parseBlock(u8, s, e) {
  const tn = vint(u8, s, e, false);
  if (!tn || s + tn.n + 3 > e) return null;
  const p = s + tn.n;
  const rel = ((u8[p] << 8) | u8[p + 1]) << 16 >> 16;
  const flags = u8[p + 2];
  return { track: tn.v, rel, laced: (flags & 0x06) !== 0, data: u8.subarray(p + 3, e) };
}

// BlockGroup -> block, duration, BlockAdditional (WebVTT settings)
function parseGroup(u8, s, e) {
  let block = null, dur = 0, add = null;
  for (const c of children(u8, s, e)) {
    if (c.id === M.Block) block = parseBlock(u8, c.s, c.e);
    if (c.id === M.BlockDuration) dur = uint(u8, c.s, c.e);
    if (c.id === M.BlockAdditions) {
      for (const m of children(u8, c.s, c.e)) if (m.id === M.BlockMore) for (const d of children(u8, m.s, m.e)) if (d.id === M.BlockAdditional) add = u8.slice(d.s, d.e);
    }
  }
  return block && { ...block, dur, add };
}

async function mkvFromCues(ctx, seg, scale, entries, states) {
  const { r } = ctx;
  const clusterHdr = new Map();
  const blocks = [];
  let ok = true;
  entries.sort((a, b) => a.cluster - b.cluster || a.rel - b.rel);
  await pool(entries, 8, async (en) => {
    if (!ok) return;
    const cpos = seg.start + en.cluster;
    let hl = clusterHdr.get(cpos);
    if (hl === undefined) {
      const h = ebmlHeader(await r.read(cpos, 16), 0);
      hl = h && h.id === M.Cluster ? h.hlen : -1;
      clusterHdr.set(cpos, hl);
    }
    if (hl < 0) { ok = false; return; }
    const bpos = cpos + hl + en.rel;
    let u8 = await r.read(bpos, 4096);
    const h = ebmlHeader(u8, 0);
    if (!h || h.size < 0 || (h.id !== M.SimpleBlock && h.id !== M.BlockGroup)) { ok = false; return; }
    if (h.hlen + h.size > u8.length) u8 = await r.read(bpos, h.hlen + h.size);
    const b = h.id === M.SimpleBlock ? parseBlock(u8, h.hlen, h.hlen + h.size) : parseGroup(u8, h.hlen, h.hlen + h.size);
    if (!b || b.track !== en.track) { ok = false; return; }
    const dur = b.dur ? b.dur : en.duration >= 0 ? en.duration : 0;
    blocks.push({ st: states.get(en.track), time: (en.time * scale) / 1e9, dur: (dur * scale) / 1e9, data: b.laced ? null : b.data.slice(), add: b.add });
  });
  if (!ok) return false;
  blocks.sort((a, b) => a.time - b.time);
  for (const b of blocks) if (b.data) await blockCue(b.st, b.time, b.dur, b.data, b.add);
  return true;
}

// Walk every cluster, reading the file in large sequential chunks and parsing
// only element headers; only subtitle blocks are decoded. Payloads that lie
// entirely beyond the current chunk are skipped without being read.
async function mkvWalk(ctx, seg, start, scale, states) {
  const { r, chunkSize } = ctx;
  let win = new Uint8Array(0), winPos = 0;
  const have = (p, n) => p >= winPos && p + n <= winPos + win.length;
  const ensure = async (p, n) => {
    if (have(p, Math.min(n, seg.end - p))) return true;
    win = await r.read(p, Math.max(n, chunkSize));
    winPos = p;
    return win.length > 0;
  };
  const at = (p) => p - winPos;
  let pos = start, clusterEnd = -1, clusterTime = 0, lastFlush = Date.now(), lastProgress = 0;
  const total = seg.end - start;
  const resync = async (from) => {
    // Corrupt data: look for the next Cluster ID (1F 43 B6 75).
    for (let p = from; p < seg.end;) {
      await ensure(p, 4);
      const o = at(p);
      for (let i = o; i + 3 < win.length; i++) {
        if (win[i] === 0x1f && win[i + 1] === 0x43 && win[i + 2] === 0xb6 && win[i + 3] === 0x75) return winPos + i;
      }
      p = winPos + Math.max(1, win.length - 3);
      if (win.length < 4) break;
    }
    return -1;
  };
  while (pos < seg.end) {
    if (!(await ensure(pos, 12))) break;
    const h = ebmlHeader(win, at(pos), win.length);
    if (!h) { pos = await resync(pos + 1); clusterEnd = -1; if (pos < 0) break; continue; }
    const data = pos + h.hlen;
    if (clusterEnd >= 0 && (pos >= clusterEnd || TOP_LEVEL.has(h.id))) clusterEnd = -1;
    if (clusterEnd < 0) {
      if (h.id === M.Cluster) { clusterEnd = h.size < 0 ? seg.end : data + h.size; clusterTime = 0; pos = data; continue; }
      if (h.size < 0) { pos = await resync(data); if (pos < 0) break; continue; }
      pos = data + h.size;
      continue;
    }
    if (h.size < 0) { pos = await resync(data); clusterEnd = -1; if (pos < 0) break; continue; }
    if (h.id === M.Timestamp) {
      await ensure(data, h.size);
      clusterTime = uint(win, at(data), at(data) + h.size);
    } else if (h.id === M.SimpleBlock || h.id === M.BlockGroup) {
      // Which track? SimpleBlock: right at the start. BlockGroup: inside its first child (Block).
      await ensure(data, 16);
      let tn = null;
      if (h.id === M.SimpleBlock) tn = vint(win, at(data), win.length, false);
      else {
        const ch = ebmlHeader(win, at(data), win.length);
        if (ch && ch.id === M.Block) tn = vint(win, at(data) + ch.hlen, win.length, false);
        else tn = { v: -1 }; // unusual order: parse the whole group
      }
      if (tn && (tn.v === -1 || states.has(tn.v)) && h.size < 64 * MB) {
        await ensure(data, h.size);
        const b = h.id === M.SimpleBlock ? parseBlock(win, at(data), at(data) + h.size) : parseGroup(win, at(data), at(data) + h.size);
        const st = b && states.get(b.track);
        if (st && !b.laced) await blockCue(st, ((clusterTime + b.rel) * scale) / 1e9, ((b.dur || 0) * scale) / 1e9, b.data.slice(), b.add);
      }
    }
    pos = data + h.size;
    const now = Date.now();
    if (now - lastProgress > 250) { lastProgress = now; ctx.onProgress(Math.min(total, pos - start), total); }
    if (now - lastFlush > 1500) { lastFlush = now; for (const st of states.values()) flushState(ctx, st, false); }
  }
  ctx.onProgress(total, total);
}

// ---------------------------------------------------------------- MP4 / MOV

const u16 = (u8, p) => (u8[p] << 8) | u8[p + 1];
const u32 = (u8, p) => ((u8[p] << 24) | (u8[p + 1] << 16) | (u8[p + 2] << 8) | u8[p + 3]) >>> 0;
const u64 = (u8, p) => u32(u8, p) * 2 ** 32 + u32(u8, p + 4);
const fourcc = (u8, p) => String.fromCharCode(u8[p], u8[p + 1], u8[p + 2], u8[p + 3]);

function* boxes(u8, s, e) {
  let p = s;
  while (p + 8 <= e) {
    let size = u32(u8, p), hl = 8;
    const type = fourcc(u8, p + 4);
    if (size === 1) { size = u64(u8, p + 8); hl = 16; } else if (size === 0) size = e - p;
    if (size < hl || p + size > e) return;
    yield { type, s: p + hl, e: p + size };
    p += size;
  }
}
const child = (u8, b, type) => { for (const c of boxes(u8, b.s, b.e)) if (c.type === type) return c; return null; };
const path = (u8, b, ...types) => { for (const t of types) { b = b && child(u8, b, t); } return b; };

// ISO-639-2/T packed in 15 bits, or an old QuickTime Macintosh language code.
const MAC_LANG = ['eng', 'fra', 'deu', 'ita', 'nld', 'swe', 'spa', 'dan', 'por', 'nor', 'heb', 'jpn', 'ara', 'fin', 'ell', 'isl', 'mlt', 'tur', 'hrv', 'zho', 'urd', 'hin', 'tha', 'kor', 'lit', 'pol', 'hun', 'est', 'lav'];
function mp4Lang(code) {
  if (code === 0x7fff || code === 0x55c4) return 'und';
  if (code < 0x400) return MAC_LANG[code] || 'und';
  return String.fromCharCode(((code >> 10) & 31) + 0x60, ((code >> 5) & 31) + 0x60, (code & 31) + 0x60);
}

const MP4_VIDEO = {
  avc1: 'avc', avc3: 'avc', hvc1: 'hevc', hev1: 'hevc', dvh1: 'hevc', dvhe: 'hevc', dva1: 'avc', dvav: 'avc', av01: 'av1', dav1: 'av1',
  vp09: 'vp9', vp08: 'vp8', vvc1: 'vvc', vvi1: 'vvc', mp4v: 'mpeg4', 'mp2v': 'mpeg2', m2v1: 'mpeg2', xdvc: 'mpeg2', s263: 'h263', h263: 'h263',
  apch: 'prores', apcn: 'prores', apcs: 'prores', apco: 'prores', ap4h: 'prores', ap4x: 'prores', jpeg: 'mjpeg', mjpa: 'mjpeg', mjpb: 'mjpeg', raw: 'raw', 'raw ': 'raw', '2vuy': 'raw', v210: 'raw', WVC1: 'vc1',
};
const MP4_AUDIO = {
  'ac-3': 'ac3', 'ec-3': 'eac3', 'ac-4': 'ac4', dtsc: 'dts', dtsh: 'dtshd', dtsl: 'dtsma', dtse: 'dtse', dtsx: 'dtsx', mlpa: 'truehd', Opus: 'opus', opus: 'opus',
  fLaC: 'flac', alac: 'alac', lpcm: 'pcm', sowt: 'pcm', twos: 'pcm', in24: 'pcm', in32: 'pcm', fl32: 'pcm', fl64: 'pcm', '.mp3': 'mp3', mhm1: 'mpegh', mha1: 'mpegh',
};
const MP4_TEXT = { tx3g: 'tx3g', text: 'qttext', wvtt: 'vtt', stpp: 'ttml', c608: 'cea608', c708: 'cea708' };

// MPEG-4 descriptor: tag, then a size coded 7 bits per byte.
function descriptor(u8, p, e) {
  if (p >= e) return null;
  const tag = u8[p++];
  let size = 0;
  for (let i = 0; i < 4 && p < e; i++) { const b = u8[p++]; size = (size << 7) | (b & 0x7f); if (!(b & 0x80)) break; }
  return { tag, s: p, e: Math.min(e, p + size) };
}

function esds(u8, b) {
  let d = descriptor(u8, b.s + 4, b.e);
  if (!d || d.tag !== 3) return null;
  let p = d.s + 2;
  const flags = u8[p++];
  if (flags & 0x80) p += 2;
  if (flags & 0x40) p += 1 + u8[p];
  if (flags & 0x20) p += 2;
  const dc = descriptor(u8, p, d.e);
  if (!dc || dc.tag !== 4) return null;
  const oti = u8[dc.s];
  const avgBitrate = u32(u8, dc.s + 9);
  const dsi = descriptor(u8, dc.s + 13, dc.e);
  return { oti, avgBitrate, dsi: dsi && dsi.tag === 5 ? u8.subarray(dsi.s, dsi.e) : null };
}

function sampleEntry(u8, entry, handler) {
  const fmt = entry.type;
  const out = { fmt };
  let kids;
  if (handler === 'vide') {
    out.width = u16(u8, entry.s + 24);
    out.height = u16(u8, entry.s + 26);
    kids = { s: entry.s + 78, e: entry.e };
  } else if (handler === 'soun') {
    const ver = u16(u8, entry.s + 8);
    out.channels = u16(u8, entry.s + 16);
    out.sampleRate = u32(u8, entry.s + 24) / 65536;
    out.bitDepth = u16(u8, entry.s + 18);
    let o = entry.s + 28;
    if (ver === 1) o += 16;
    if (ver === 2) {
      const dv = new DataView(u8.buffer, u8.byteOffset + entry.s + 32, 12);
      out.sampleRate = dv.getFloat64(0);
      out.channels = dv.getUint32(8);
      o += 36;
    }
    kids = { s: o, e: entry.e };
  } else {
    return out; // text entries: their config boxes aren't needed
  }
  for (const c of boxes(u8, kids.s, kids.e)) out[c.type] = u8.subarray(c.s, c.e);
  // QuickTime sound descriptions keep the codec config inside a 'wave' atom.
  if (out.wave) for (const c of boxes(out.wave, 0, out.wave.length)) if (!out[c.type]) out[c.type] = out.wave.subarray(c.s, c.e);
  // Encrypted entries (encv/enca) keep the real format in sinf/frma.
  if ((fmt === 'encv' || fmt === 'enca') && out.sinf) {
    const frma = child(out.sinf, { s: 0, e: out.sinf.length }, 'frma');
    if (frma) out.fmt = fourcc(out.sinf, frma.s);
    out.encrypted = true;
    for (const c of boxes(u8, kids.s, kids.e)) out[c.type] = u8.subarray(c.s, c.e);
  }
  return out;
}

function mp4Colour(se) {
  const c = { primaries: 2, transfer: 2, matrix: 2, range: 0, maxCLL: 0, maxFALL: 0, mastering: null };
  let any = false;
  if (se.colr && se.colr.length >= 10) {
    const kind = fourcc(se.colr, 0);
    if (kind === 'nclx' || kind === 'nclc') {
      c.primaries = u16(se.colr, 4); c.transfer = u16(se.colr, 6); c.matrix = u16(se.colr, 8);
      if (kind === 'nclx' && se.colr.length >= 11) c.range = se.colr[10] & 0x80 ? 2 : 1;
      any = true;
    }
  }
  if (se.vpcC && se.vpcC.length >= 12) { // vpcC v1: profile, level, depth/chroma/range, primaries, transfer, matrix
    const v = se.vpcC;
    if (!any) { c.primaries = v[7]; c.transfer = v[8]; c.matrix = v[9]; c.range = v[6] & 1 ? 2 : 1; any = true; }
  }
  if (se.mdcv && se.mdcv.length >= 24) { // G, B, R primaries (0.00002), white point, max/min luminance (0.0001 cd/m2)
    c.mastering = { rx: u16(se.mdcv, 8) * 0.00002, maxLum: u32(se.mdcv, 16) / 10000, minLum: u32(se.mdcv, 20) / 10000 };
    any = true;
  } else if (se.SmDm && se.SmDm.length >= 28) { // R, G, B (0.16 fixed), white, max (24.8), min (18.14)
    c.mastering = { rx: u16(se.SmDm, 4) / 65536, maxLum: u32(se.SmDm, 20) / 256, minLum: u32(se.SmDm, 24) / 16384 };
    any = true;
  }
  const clli = se.clli || (se.CoLL && se.CoLL.subarray(4));
  if (clli && clli.length >= 4) { c.maxCLL = u16(clli, 0); c.maxFALL = u16(clli, 2); any = true; }
  return any ? c : null;
}

function mp4Codec(handler, se) {
  const fmt = se.fmt;
  if (handler === 'vide') {
    const key = MP4_VIDEO[fmt];
    if (key === 'avc') return codecEntry('video', 'avc', avcConfig(se.avcC));
    if (key === 'hevc') return codecEntry('video', 'hevc', hevcConfig(se.hvcC, fmt === 'hev1' || fmt === 'dvhe' ? 'hev1' : 'hvc1'));
    if (key === 'av1') return codecEntry('video', 'av1', av1Config(se.av1C));
    if (key === 'vp9' && se.vpcC?.length >= 8) {
      const v = se.vpcC, depth = v[6] >> 4;
      return codecEntry('video', 'vp9', { mime: `video/mp4; codecs="vp09.${String(v[4]).padStart(2, '0')}.${String(v[5]).padStart(2, '0')}.${String(depth).padStart(2, '0')}"`, profile: `Profile ${v[4]}`, bitDepth: depth });
    }
    if (key === 'mpeg4' && se.esds) {
      const d = esds(se.esds, { s: 0, e: se.esds.length });
      if (d && (d.oti === 0x60 || d.oti === 0x61 || (d.oti >= 0x60 && d.oti <= 0x65))) return codecEntry('video', 'mpeg2');
      if (d && d.oti === 0x6a) return codecEntry('video', 'mpeg1');
    }
    if (key) return codecEntry('video', key);
    return { codecKey: fmt, codec: fmt, mime: null };
  }
  if (handler === 'soun') {
    if (fmt === 'mp4a' && se.esds) {
      const d = esds(se.esds, { s: 0, e: se.esds.length });
      if (d) {
        if (d.oti === 0x40 || (d.oti >= 0x66 && d.oti <= 0x68)) return codecEntry('audio', 'aac', { ...aacConfig(d.dsi), avgBitrate: d.avgBitrate });
        if (d.oti === 0x69 || d.oti === 0x6b) return codecEntry('audio', 'mp3');
        if (d.oti === 0xa5) return codecEntry('audio', 'ac3');
        if (d.oti === 0xa6) return codecEntry('audio', 'eac3');
        if (d.oti >= 0xa9 && d.oti <= 0xac) return codecEntry('audio', 'dts');
        if (d.oti === 0xad) return codecEntry('audio', 'opus');
        if (d.oti === 0xdd) return codecEntry('audio', 'vorbis');
      }
      return codecEntry('audio', 'aac');
    }
    const key = MP4_AUDIO[fmt];
    if (key === 'ac3' && se.dac3?.length >= 3) {
      const b = (se.dac3[1] << 8) | se.dac3[2];
      const acmod = (b >> 11) & 7, lfe = (b >> 10) & 1;
      return codecEntry('audio', 'ac3', { channels: AC3_CH[acmod] + lfe });
    }
    if (key === 'eac3' && se.dec3?.length >= 5) {
      const d = se.dec3, acmod = (d[3] >> 1) & 7, lfe = d[3] & 1, depSub = (d[4] >> 1) & 15;
      // Dependent substreams add channels (chan_loc: Lc/Rc, Lrs/Rrs, Cs, Ts, Lsd/Rsd, Lw/Rw, Lvh/Rvh, Cvh, LFE2).
      let channels = AC3_CH[acmod] + lfe;
      if (depSub && d.length > 5) {
        const loc = ((d[4] & 1) << 8) | d[5];
        [2, 2, 1, 1, 2, 2, 2, 1, 1].forEach((w, i) => { if (loc & (0x100 >> i)) channels += w; });
      }
      // Atmos (JOC) sets flag_ec3_extension_type_a after the substream.
      const ext = depSub ? 6 : 5;
      const atmos = d.length > ext && d[ext] & 1;
      return codecEntry('audio', 'eac3', { channels, codec: `E-AC-3 (Dolby Digital Plus${atmos ? ', Atmos' : ''})` });
    }
    if (key) return codecEntry('audio', key);
    return { codecKey: fmt, codec: fmt, mime: null };
  }
  const key = MP4_TEXT[fmt];
  return key ? subEntry(key) : { codecKey: fmt, codec: fmt, text: null, bitmap: false };
}

// Sample table -> [{ pos, size, time, dur }] in seconds (only for small tracks: subtitles, chapters).
function samples(u8, stbl, timescale, shift) {
  const stsz = child(u8, stbl, 'stsz'), stz2 = child(u8, stbl, 'stz2');
  const stco = child(u8, stbl, 'stco'), co64 = child(u8, stbl, 'co64');
  const stsc = child(u8, stbl, 'stsc'), stts = child(u8, stbl, 'stts'), ctts = child(u8, stbl, 'ctts');
  if (!(stsz || stz2) || !(stco || co64) || !stsc || !stts) return [];
  const sizes = [];
  if (stsz) {
    const fixed = u32(u8, stsz.s + 4), n = u32(u8, stsz.s + 8);
    for (let i = 0; i < n; i++) sizes.push(fixed || u32(u8, stsz.s + 12 + i * 4));
  } else {
    const bits = u8[stz2.s + 7], n = u32(u8, stz2.s + 8);
    for (let i = 0; i < n; i++) {
      const o = stz2.s + 12;
      sizes.push(bits === 16 ? u16(u8, o + i * 2) : bits === 8 ? u8[o + i] : (u8[o + (i >> 1)] >> (i & 1 ? 0 : 4)) & 15);
    }
  }
  const chunks = [];
  if (stco) for (let i = 0, n = u32(u8, stco.s + 4); i < n; i++) chunks.push(u32(u8, stco.s + 8 + i * 4));
  else for (let i = 0, n = u32(u8, co64.s + 4); i < n; i++) chunks.push(u64(u8, co64.s + 8 + i * 8));
  const sc = [];
  for (let i = 0, n = u32(u8, stsc.s + 4); i < n; i++) sc.push([u32(u8, stsc.s + 8 + i * 12), u32(u8, stsc.s + 12 + i * 12)]);
  const out = [];
  let si = 0;
  for (let c = 0; c < chunks.length && si < sizes.length; c++) {
    let per = 0;
    for (const [first, n] of sc) { if (first <= c + 1) per = n; else break; }
    let p = chunks[c];
    for (let k = 0; k < per && si < sizes.length; k++, si++) { out.push({ pos: p, size: sizes[si] }); p += sizes[si]; }
  }
  let t = 0, i = 0;
  for (let k = 0, n = u32(u8, stts.s + 4); k < n; k++) {
    const count = u32(u8, stts.s + 8 + k * 8), delta = u32(u8, stts.s + 12 + k * 8);
    for (let j = 0; j < count && i < out.length; j++, i++) { out[i].time = t; out[i].dur = delta; t += delta; }
  }
  if (ctts) {
    i = 0;
    for (let k = 0, n = u32(u8, ctts.s + 4); k < n; k++) {
      const count = u32(u8, ctts.s + 8 + k * 8), off = u32(u8, ctts.s + 12 + k * 8) | 0;
      for (let j = 0; j < count && i < out.length; j++, i++) out[i].time += off;
    }
  }
  return out.filter((s) => s.time !== undefined).map((s) => ({ pos: s.pos, size: s.size, time: s.time / timescale + shift, dur: s.dur / timescale }));
}

// Totals for the media info: sample count, bytes, duration in media units.
function tableStats(u8, stbl) {
  const stsz = child(u8, stbl, 'stsz'), stts = child(u8, stbl, 'stts');
  let bytes = 0, count = 0, ticks = 0;
  if (stsz) {
    const fixed = u32(u8, stsz.s + 4);
    count = u32(u8, stsz.s + 8);
    if (fixed) bytes = fixed * count;
    else for (let i = 0; i < count; i++) bytes += u32(u8, stsz.s + 12 + i * 4);
  }
  if (stts) for (let k = 0, n = u32(u8, stts.s + 4); k < n; k++) ticks += u32(u8, stts.s + 8 + k * 8) * u32(u8, stts.s + 12 + k * 8);
  return { bytes, count, ticks };
}

// ilst / QuickTime udta strings
function udtaString(u8, b) {
  const data = child(u8, b, 'data');
  if (data) return utf8.decode(u8.subarray(data.s + 8, data.e));
  if (b.e - b.s > 4) { const len = u16(u8, b.s); return utf8.decode(u8.subarray(b.s + 4, Math.min(b.e, b.s + 4 + len))); }
  return '';
}

function metaBox(u8, meta) {
  // MP4 'meta' is a FullBox; QuickTime's isn't.
  const s = u32(u8, meta.s) === 0 ? meta.s + 4 : meta.s;
  return { s, e: meta.e };
}

async function mp4(ctx) {
  const { r } = ctx;
  let pos = 0, moov = null, brand = '', fragmented = false;
  for (let n = 0; n < 100000 && pos + 8 <= r.size; n++) {
    const h = await r.read(pos, 16);
    let size = u32(h, 0), hl = 8;
    const type = fourcc(h, 4);
    if (size === 1) { size = u64(h, 8); hl = 16; } else if (size === 0) size = r.size - pos;
    if (size < hl) break;
    if (type === 'ftyp') brand = fourcc(await r.read(pos + hl, 4), 0);
    if (type === 'moov') { moov = await r.read(pos, size); break; }
    if (type === 'moof') fragmented = true;
    pos += size;
  }
  const container = brand === 'qt  ' ? 'QuickTime (MOV)' : /^M4V/.test(brand) ? 'MPEG-4 (M4V)' : /^3g/.test(brand) ? '3GPP' : /^M4A/.test(brand) ? 'MPEG-4 audio (M4A)' : 'MPEG-4 (MP4)';
  if (!moov) {
    const info = { container, size: r.size, duration: null, title: null, tracks: [], chapters: [], parsed: false };
    ctx.onInfo(info);
    return info;
  }
  const u8 = moov;
  const root = { s: 8, e: u8.length };
  let timescale = 1000, duration = 0;
  const mvhd = child(u8, root, 'mvhd');
  if (mvhd) {
    const v = u8[mvhd.s];
    timescale = u32(u8, mvhd.s + (v === 1 ? 20 : 12));
    duration = v === 1 ? u64(u8, mvhd.s + 24) : u32(u8, mvhd.s + 16);
  }
  const mvex = child(u8, root, 'mvex');
  if (mvex) {
    fragmented = true;
    const mehd = child(u8, mvex, 'mehd');
    if (mehd && !duration) duration = u8[mehd.s] === 1 ? u64(u8, mehd.s + 4) : u32(u8, mehd.s + 4);
  }
  let title = null, app = '';
  const udta = child(u8, root, 'udta');
  let chpl = null;
  if (udta) {
    chpl = child(u8, udta, 'chpl');
    const meta = child(u8, udta, 'meta');
    const ilst = meta && child(u8, metaBox(u8, meta), 'ilst');
    for (const src of [ilst, udta].filter(Boolean)) {
      for (const b of boxes(u8, src.s, src.e)) {
        if (b.type === '©nam' && !title) title = udtaString(u8, b) || null;
        if ((b.type === '©too' || b.type === '©enc') && !app) app = udtaString(u8, b);
      }
    }
  }

  const traks = [];
  for (const trak of boxes(u8, root.s, root.e)) {
    if (trak.type !== 'trak') continue;
    const tkhd = child(u8, trak, 'tkhd'), mdhd = path(u8, trak, 'mdia', 'mdhd'), hdlr = path(u8, trak, 'mdia', 'hdlr');
    const stbl = path(u8, trak, 'mdia', 'minf', 'stbl');
    if (!tkhd || !mdhd || !hdlr || !stbl) continue;
    const tv = u8[tkhd.s];
    const id = u32(u8, tkhd.s + (tv === 1 ? 20 : 12));
    const flags = u32(u8, tkhd.s) & 0xffffff;
    const mv = u8[mdhd.s];
    const mts = u32(u8, mdhd.s + (mv === 1 ? 20 : 12));
    const mdur = mv === 1 ? u64(u8, mdhd.s + 24) : u32(u8, mdhd.s + 16);
    const lang = u16(u8, mdhd.s + (mv === 1 ? 32 : 20));
    const handler = fourcc(u8, hdlr.s + 8);
    let hname = utf8.decode(u8.subarray(hdlr.s + 24, hdlr.e)).replace(/\0.*$/s, '');
    if (hname && hname.charCodeAt(0) === hname.length - 1) hname = hname.slice(1); // QuickTime Pascal string
    let name = '';
    const tudta = child(u8, trak, 'udta');
    if (tudta) for (const b of boxes(u8, tudta.s, tudta.e)) if (b.type === 'name' || b.type === '©nam') name = b.type === 'name' ? utf8.decode(u8.subarray(b.s, b.e)).replace(/\0+$/, '') : udtaString(u8, b);
    if (!name && hname && !/handler|^core media|gpac|apple|mainconcept|^l-smash|^bento|^(video|sound|audio|subtitle|text)\s/i.test(hname)) name = hname;
    const elng = path(u8, trak, 'mdia', 'elng');
    const chap = [];
    const tref = child(u8, trak, 'tref');
    const chapBox = tref && child(u8, tref, 'chap');
    if (chapBox) for (let p = chapBox.s; p + 4 <= chapBox.e; p += 4) chap.push(u32(u8, p));
    // Edit list: an initial empty edit delays the track, a media_time skips into it.
    let shift = 0;
    const elst = path(u8, trak, 'edts', 'elst');
    if (elst) {
      const v = u8[elst.s], n = u32(u8, elst.s + 4), w = v === 1 ? 20 : 12;
      const entry = (k) => {
        const o = elst.s + 8 + k * w;
        return v === 1 ? { dur: u64(u8, o), media: Number(BigInt.asIntN(64, (BigInt(u32(u8, o + 8)) << 32n) | BigInt(u32(u8, o + 12)))) } : { dur: u32(u8, o), media: u32(u8, o + 4) | 0 };
      };
      let k = 0;
      if (n > 0 && entry(0).media === -1) { shift += entry(0).dur / timescale; k = 1; }
      if (k < n && entry(k).media > 0) shift -= entry(k).media / mts;
    }
    const stsd = child(u8, stbl, 'stsd');
    const first = stsd && boxes(u8, stsd.s + 8, stsd.e).next().value;
    const se = first ? sampleEntry(u8, first, handler) : { fmt: '' };
    traks.push({ id, flags, mts, mdur, lang: elng ? utf8.decode(u8.subarray(elng.s + 4, elng.e)).replace(/\0+$/, '') : mp4Lang(lang), handler, name, chap, shift, stbl, se, tkhd, tv });
  }

  const chapterIds = new Set(traks.flatMap((t) => t.chap));
  const tracks = [];
  for (const t of traks) {
    if (chapterIds.has(t.id) && (t.handler === 'text' || t.handler === 'sbtl')) continue; // QuickTime chapter track
    const type = { vide: 'video', soun: 'audio', sbtl: 'subtitle', subt: 'subtitle', text: 'subtitle', clcp: 'subtitle' }[t.handler] || 'other';
    const se = t.se;
    const out = { id: t.id, type, codecId: se.fmt, ...mp4Codec(t.handler, se), language: t.lang, name: t.name, default: !!(t.flags & 1), forced: false, enabled: !!(t.flags & 1) };
    if (se.encrypted) out.encrypted = true;
    const stats = tableStats(u8, t.stbl);
    const tdur = t.mdur ? t.mdur / t.mts : stats.ticks / t.mts;
    if (stats.bytes && tdur) out.bitrate = Math.round((stats.bytes * 8) / tdur);
    if (type === 'video') {
      const tw = u32(u8, t.tkhd.e - 8) / 65536, th = u32(u8, t.tkhd.e - 4) / 65536;
      Object.assign(out, { width: se.width, height: se.height });
      if (se.pasp && se.pasp.length >= 8) {
        const h = u32(se.pasp, 0), v = u32(se.pasp, 4);
        if (h && v && h !== v) Object.assign(out, { displayWidth: Math.round((se.width * h) / v), displayHeight: se.height });
      } else if (tw && th && (Math.round(tw) !== se.width || Math.round(th) !== se.height) && Math.abs(tw / th - se.width / se.height) > 0.01) {
        Object.assign(out, { displayWidth: Math.round(tw), displayHeight: Math.round(th) });
      }
      if (stats.count && stats.ticks) out.fps = Math.round((stats.count / (stats.ticks / t.mts)) * 1000) / 1000;
      out.colour = colourInfo(mp4Colour(se));
      const dv = dvConfig(se.dvcC || se.dvvC || se.dvwC);
      if (dv) out.dolbyVision = dv;
      out.hdr = hdrFormat(out.colour, dv);
    }
    if (type === 'audio') {
      if (!out.channels) out.channels = se.channels;
      if (!out.sampleRate) out.sampleRate = se.sampleRate;
      if (out.codecKey === 'pcm' && se.bitDepth) out.bitDepth = se.bitDepth;
      if (!out.bitrate && out.avgBitrate) out.bitrate = out.avgBitrate;
    }
    delete out.avgBitrate;
    tracks.push({ ...out, _t: t });
  }

  // Chapters: Nero 'chpl' (100 ns units), else the QuickTime chapter text track.
  let chapters = [];
  if (chpl) {
    const v = u8[chpl.s];
    let p = chpl.s + 4 + (v ? 4 : 0);
    const n = u8[p++];
    for (let i = 0; i < n && p + 9 <= chpl.e; i++) {
      const start = u64(u8, p) / 1e7, len = u8[p + 8];
      chapters.push({ start, end: null, title: utf8.decode(u8.subarray(p + 9, p + 9 + len)) });
      p += 9 + len;
    }
  }
  if (!chapters.length && chapterIds.size) {
    const ct = traks.find((t) => chapterIds.has(t.id));
    if (ct) {
      const ss = samples(u8, ct.stbl, ct.mts, 0);
      await pool(ss, 8, async (s) => { const c = tx3gText(await r.read(s.pos, s.size)); s.title = c ? c.text.replace(/<\/?[biu]>/g, '').replace(/&amp;/g, '&').replace(/&lt;/g, '<').replace(/&gt;/g, '>') : ''; });
      chapters = ss.map((s) => ({ start: s.time, end: s.time + s.dur, title: s.title }));
    }
  }
  const dur = duration ? duration / timescale : null;
  chapters.sort((a, b) => a.start - b.start);
  chapters.forEach((c, i) => { if (c.end === null) c.end = chapters[i + 1]?.start ?? dur; });

  const info = {
    container, size: r.size, duration: dur, title, app, brand: brand.trim(), fragmented,
    bitrate: dur ? Math.round((r.size * 8) / dur) : null,
    tracks: tracks.map(({ _t, ...t }) => t), chapters, parsed: true,
  };
  ctx.onInfo(info);

  // ----- text subtitles: read each sample (they're tiny and scattered through mdat).
  for (const t of tracks) {
    if (t.type !== 'subtitle' || !t.text || t.encrypted) continue;
    const ss = samples(u8, t._t.stbl, t._t.mts, t._t.shift).filter((s) => s.size > 2);
    const cues = [];
    await pool(ss, 8, async (s) => {
      const data = await r.read(s.pos, s.size);
      if (t.text === 'vtt') {
        for (const b of boxes(data, 0, data.length)) {
          if (b.type !== 'vttc') continue;
          const payl = child(data, b, 'payl'), sttg = child(data, b, 'sttg');
          if (!payl) continue;
          const c = vttCueText(utf8.decode(data.subarray(payl.s, payl.e)), sttg ? utf8.decode(data.subarray(sttg.s, sttg.e)) : '');
          if (c.text) cues.push({ start: s.time, end: s.time + s.dur, ...c });
        }
      } else {
        const c = tx3gText(data);
        if (c) cues.push({ start: s.time, end: s.time + s.dur, ...c });
      }
    });
    cues.sort((a, b) => a.start - b.start);
    ctx.cues[t.id] = cues;
    const it = info.tracks.find((x) => x.id === t.id);
    it.cueCount = cues.length;
    ctx.onCues(t.id, cues, true);
  }
  return info;
}
