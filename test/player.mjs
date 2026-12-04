// Tests for the MetalHDR Player page (extension/player.html): the container
// demuxer under Node, then the player UI in headless Chrome for Testing with
// the unpacked extension loaded (same harness as run.mjs).
//
// Usage: node test/player.mjs
// Test media is generated with ffmpeg into test/player-media/ when missing.
import { createServer } from 'node:http';
import { readFile, writeFile, mkdir, rm, readdir, access } from 'node:fs/promises';
import { openAsBlob } from 'node:fs';
import { execSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { deflateSync } from 'node:zlib';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const extDir = path.resolve(here, '../extension');
const mediaDir = path.join(here, 'player-media');
const outDir = path.join(here, 'out');
const shotDir = path.join(outDir, 'player-snapshots');
await mkdir(mediaDir, { recursive: true });
await mkdir(outDir, { recursive: true });

let failed = 0;
const check = (ok, msg) => { console.log(`${ok ? 'PASS' : 'FAIL'}  ${msg}`); if (!ok) failed++; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const near = (a, b, eps = 0.002) => Math.abs(a - b) <= eps;
const exists = (f) => access(f).then(() => true, () => false);

// ------------------------------------------------------------------ test media
const SRT = `1
00:00:00,500 --> 00:00:01,500
First <i>line</i>

2
00:00:02,000 --> 00:00:03,000
Second & last

3
00:00:04,000 --> 00:00:05,200
Third
Two lines
`;
const ASS = `[Script Info]
ScriptType: v4.00+
PlayResX: 384
PlayResY: 288

[V4+ Styles]
Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
Style: Default,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,2,0,2,10,10,10,1
Style: Sign,Arial,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,-1,0,0,0,100,100,0,0,1,2,0,8,10,10,10,1

[Events]
Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
Dialogue: 0,0:00:01.00,0:00:02.50,Default,,0,0,0,,{\\i1}Bonjour{\\i0} le monde\\Nligne deux
Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,{\\an8}En haut, avec virgule
Dialogue: 0,0:00:03.00,0:00:04.00,Default,,0,0,0,,{\\b1}Gras{\\b0} {\\fs30\\c&H00FF00&}couleur
Dialogue: 0,0:00:04.50,0:00:05.50,Sign,,0,0,0,,Panneau
Dialogue: 0,0:00:04.50,0:00:05.50,Default,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100 0 100{\\p0}
`;
const CHAPTERS = `;FFMETADATA1
title=Test Movie

[CHAPTER]
TIMEBASE=1/1000
START=0
END=2000
title=Intro

[CHAPTER]
TIMEBASE=1/1000
START=2000
END=4000
title=Middle part

[CHAPTER]
TIMEBASE=1/1000
START=4000
END=6000
title=Finale
`;
const V6 = '-f lavfi -i testsrc2=size=320x180:rate=25:duration=6';
const V4 = '-f lavfi -i testsrc2=size=320x180:rate=25:duration=4';
const VENC = '-c:v libx264 -pix_fmt yuv420p -g 25 -preset veryfast';
// setparams tags the frames, so both the bitstream and the container carry the colour description.
const BT709 = '-vf setparams=color_primaries=bt709:color_trc=bt709:colorspace=bt709';
const S440 = (d) => `-f lavfi -i sine=frequency=440:duration=${d}`;
const S880 = (d) => `-f lavfi -i sine=frequency=880:duration=${d}`;
const MEDIA = [
  ['movie.mkv', `${V6} ${S440(6)} ${S880(6)} -i subs.srt -i subs.ass -i chapters.txt -map 0:v -map 1:a -map 2:a -map 3 -map 4 -map_metadata 5 -map_chapters 5 ${BT709} ${VENC} `
    + '-c:a aac -ac:a:0 2 -ac:a:1 6 -b:a 96k -c:s:0 srt -c:s:1 ass -metadata:s:a:0 language=eng -metadata:s:a:0 "title=English Stereo" -metadata:s:a:1 language=ger -metadata:s:a:1 "title=Deutsch 5.1" '
    + '-metadata:s:s:0 language=eng -metadata:s:s:0 title=English -metadata:s:s:1 language=fre -metadata:s:s:1 "title=Français (ASS)" -disposition:a:0 default -disposition:a:1 0 -disposition:s:0 default -disposition:s:1 forced movie.mkv'],
  ['movie.mp4', `${V6} ${S440(6)} -i subs.srt -i chapters.txt -map 0:v -map 1:a -map 2 -map_metadata 3 -map_chapters 3 ${BT709} ${VENC} -c:a aac -b:a 96k -c:s mov_text -metadata:s:s:0 language=eng -metadata:s:a:0 language=eng movie.mp4`],
  ['movie.mov', `${V6} ${S440(6)} -i subs.srt -i chapters.txt -map 0:v -map 1:a -map 2 -map_metadata 3 -map_chapters 3 ${BT709} ${VENC} -c:a aac -b:a 96k -c:s mov_text -metadata:s:s:0 language=spa movie.mov`],
  ['faststart.mp4', '-i movie.mp4 -map 0 -c copy -movflags +faststart faststart.mp4'],
  ['ac3.mkv', `${V4} ${S440(4)} -map 0 -map 1 ${VENC} -c:a ac3 -ac 6 ac3.mkv`],
  ['dts.mkv', `${V4} ${S440(4)} -map 0 -map 1 ${VENC} -c:a dca -strict -2 -ac 2 dts.mkv`],
  ['ac3.mp4', `${V4} ${S440(4)} -map 0 -map 1 ${VENC} -c:a ac3 ac3.mp4`],
  ['eac3.mp4', `${V4} ${S440(4)} -map 0 -map 1 ${VENC} -c:a eac3 eac3.mp4`],
  ['ac3-aac.mkv', `${V4} ${S440(4)} ${S880(4)} -map 0 -map 1 -map 2 ${VENC} -c:a:0 ac3 -c:a:1 aac ac3-aac.mkv`],
  ['twoaudio-default2.mkv', `${V4} ${S440(4)} ${S880(4)} -map 0 -map 1 -map 2 ${VENC} -c:a:0 aac -c:a:1 aac -disposition:a:0 0 -disposition:a:1 default twoaudio-default2.mkv`],
  ['mpeg2.mkv', `${V4} ${S440(4)} -map 0 -map 1 -c:v mpeg2video -q:v 8 -c:a aac mpeg2.mkv`],
  ['clip.avi', `${V4} -map 0 -c:v mpeg4 -q:v 8 clip.avi`],
  ['long.mp4', `-f lavfi -i testsrc2=size=160x90:rate=10:duration=30 ${S440(30)} -map 0 -map 1 -c:v libx264 -pix_fmt yuv420p -crf 38 -preset veryfast -c:a aac -b:a 32k long.mp4`],
  ['hdr10.mp4', '-f lavfi -i testsrc2=size=256x144:rate=24:duration=1 -vf setparams=color_primaries=bt2020:color_trc=smpte2084:colorspace=bt2020nc -c:v libx265 -tag:v hvc1 -pix_fmt yuv420p10le '
    + '-x265-params "log-level=error:hdr10=1:repeat-headers=1:colorprim=bt2020:transfer=smpte2084:colormatrix=bt2020nc:master-display=G(8500,39850)B(6550,2300)R(35400,14600)WP(15635,16450)L(10000000,1):max-cll=1000,400" '
    + '-movflags +write_colr hdr10.mp4'],
  ['hdr10.mkv', '-i hdr10.mp4 -c copy hdr10.mkv'],
];
async function ensureMedia() {
  for (const [name, body] of [['subs.srt', SRT], ['subs.ass', ASS], ['chapters.txt', CHAPTERS], ['long.fr.srt', SRT]]) {
    if (!(await exists(path.join(mediaDir, name)))) await writeFile(path.join(mediaDir, name), body);
  }
  for (const [name, args] of MEDIA) {
    if (await exists(path.join(mediaDir, name))) continue;
    console.log(`  generating ${name}`);
    execSync(`ffmpeg -v error -y ${args}`, { cwd: mediaDir, stdio: 'pipe', shell: '/bin/bash' });
  }
}

// ------------------------------------------------------------------ synthetic files
// Matroska elements, built by hand to cover what ffmpeg doesn't write:
// unknown-size Segment/Cluster, SeekHead to Tracks/Chapters after the
// clusters, zlib and header-stripped subtitle blocks, a PGS bitmap track,
// HDR mastering metadata, a Dolby Vision mapping, nested/hidden chapters.
const mk = {
  id: (id) => { const b = []; while (id) { b.unshift(id % 256); id = Math.floor(id / 256); } return Buffer.from(b); },
  size(n) {
    for (let len = 1; len <= 8; len++) {
      if (n >= 2 ** (7 * len) - 1) continue;
      const b = Buffer.alloc(len);
      for (let i = len - 1, v = n; i >= 0; i--, v = Math.floor(v / 256)) b[i] = v % 256;
      b[0] |= 0x80 >> (len - 1);
      return b;
    }
    throw new Error('too big');
  },
  el: (id, ...kids) => { const body = Buffer.concat(kids.map((k) => (Buffer.isBuffer(k) ? k : Buffer.from(k)))); return Buffer.concat([mk.id(id), mk.size(body.length), body]); },
  unknown: (id, ...kids) => Buffer.concat([mk.id(id), Buffer.from([0x01, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]), ...kids]),
  u: (id, v, width = 0) => { const b = []; do { b.unshift(v % 256); v = Math.floor(v / 256); } while (v > 0); while (b.length < width) b.unshift(0); return mk.el(id, Buffer.from(b)); },
  f: (id, v) => { const b = Buffer.alloc(8); b.writeDoubleBE(v); return mk.el(id, b); },
  s: (id, v) => mk.el(id, Buffer.from(v, 'utf8')),
  block: (track, rel, flags, data) => Buffer.concat([Buffer.from([0x80 | track, (rel >> 8) & 0xff, rel & 0xff, flags]), Buffer.from(data)]),
};
function syntheticMkv() {
  const { el, u, f, s, block } = mk;
  const assHeader = ASS.slice(0, ASS.indexOf('[Events]'));
  const hvcC = Buffer.from([1, 0x02, 0x20, 0, 0, 0, 0xb0, 0, 0, 0, 0, 0, 150, 0xf0, 0, 0xfc, 0xfd, 0xfa, 0xfa, 0, 0, 0x0f, 0]);
  const dvcC = Buffer.alloc(24); dvcC.set([1, 0, (8 << 1) | (6 >> 5), ((6 & 31) << 3) | 4 | 1, 1 << 4]);
  const encoding = (scope, algo, settings) => el(0x6d80, el(0x6240, u(0x5031, 0), u(0x5032, scope), u(0x5033, 0),
    el(0x5034, u(0x4254, algo), settings ? el(0x4255, settings) : Buffer.alloc(0))));
  const tracks = el(0x1654ae6b,
    el(0xae, u(0xd7, 1), el(0x73c5, Buffer.from([0, 0, 0, 0, 0, 0, 0x12, 0x34])), u(0x83, 1), s(0x86, 'V_MPEGH/ISO/HEVC'), el(0x63a2, hvcC),
      u(0x23e383, 41708333),
      el(0xe0, u(0xb0, 3840), u(0xba, 2160),
        el(0x55b0, u(0x55b1, 9), u(0x55b2, 10), u(0x55b9, 1), u(0x55ba, 16), u(0x55bb, 9), u(0x55bc, 1000), u(0x55bd, 400),
          el(0x55d0, f(0x55d1, 0.708), f(0x55d9, 1000), f(0x55da, 0.0001)))),
      el(0x41e4, u(0x41e7, 0x64766343), el(0x41ed, dvcC))),
    el(0xae, u(0xd7, 2), u(0x73c5, 2), u(0x83, 17), s(0x86, 'S_TEXT/UTF8'), s(0x22b59c, 'ita'), s(0x536e, 'Stripped'), u(0x88, 0),
      encoding(1, 3, Buffer.from('Line: '))),
    el(0xae, u(0xd7, 3), u(0x73c5, 3), u(0x83, 17), s(0x86, 'S_TEXT/ASS'), s(0x22b59c, 'jpn'), u(0x55aa, 1),
      el(0x63a2, deflateSync(Buffer.from(assHeader))), encoding(3, 0)),
    el(0xae, u(0xd7, 4), u(0x73c5, 4), u(0x83, 17), s(0x86, 'S_HDMV/PGS'), s(0x22b59c, 'eng')),
    el(0xae, u(0xd7, 5), u(0x73c5, 5), u(0x83, 2), s(0x86, 'A_DTS'), el(0xe1, f(0xb5, 48000), u(0x9f, 6))));
  const atom = (title, start, end, ...extra) => el(0xb6, u(0x73c4, Math.floor(Math.random() * 1e9) + 1), u(0x91, start * 1e9), end !== null ? u(0x92, end * 1e9) : Buffer.alloc(0),
    ...extra, el(0x80, s(0x85, title), s(0x437c, 'eng')));
  const chapters = el(0x1043a770,
    el(0x45b9, u(0x45bd, 1), atom('Hidden edition', 0, 4)),
    el(0x45b9, u(0x45db, 1), atom('Movie', 0, 4,
      atom('Opening', 0, null), atom('Secret', 1, null, u(0x98, 1)), atom('Middle', 2, null), atom('End', 3, null))));
  const tags = el(0x1254c367, el(0x7373, el(0x63c0, u(0x63c5, 0x1234)), el(0x67c8, s(0x45a3, 'BPS'), s(0x4487, '25000000'))));
  const info = el(0x1549a966, u(0x2ad7b1, 1000000), f(0x4489, 4000), s(0x7ba9, 'Synthetic HDR'), s(0x4d80, 'test'), s(0x5741, 'player.mjs'));
  const cluster1 = mk.unknown(0x1f43b675, u(0xe7, 0),
    el(0xa0, el(0xa1, block(2, 500, 0, 'stripped one')), u(0x9b, 1000)),
    el(0xa0, el(0xa1, block(3, 1000, 0, deflateSync(Buffer.from('0,0,Sign,,0,0,0,,Zipped {\\i1}sign')))), u(0x9b, 1500)),
    el(0xa3, block(4, 1200, 0x80, Buffer.alloc(64, 7))),
    el(0xa3, block(5, 0, 0x80, Buffer.alloc(512, 1))));
  const junk = Buffer.alloc(6); // corrupt bytes between clusters: the walk must resync
  const cluster2 = el(0x1f43b675, u(0xe7, 2000),
    el(0xa3, block(1, 0, 0x80, Buffer.alloc(300000, 3))), // a big video frame to skip
    el(0xa3, block(2, 0, 0x80, 'two')),
    el(0xa3, block(2, 1000, 0x80, 'three')));
  const seekHead = (pos) => el(0x114d9b74, ...[[0x1654ae6b, pos.tracks], [0x1043a770, pos.chapters], [0x1254c367, pos.tags]].map(([id, p]) => el(0x4dbb, el(0x53ab, mk.id(id)), u(0x53ac, p, 8))));
  const after = [info, cluster1, junk, cluster2];
  const headLen = seekHead({ tracks: 0, chapters: 0, tags: 0 }).length;
  const tPos = headLen + after.reduce((n, b) => n + b.length, 0);
  const pos = { tracks: tPos, chapters: tPos + tracks.length, tags: tPos + tracks.length + chapters.length };
  const body = Buffer.concat([seekHead(pos), ...after, tracks, chapters, tags]);
  return Buffer.concat([el(0x1a45dfa3, u(0x4286, 1), s(0x4282, 'matroska'), u(0x4287, 4)), mk.unknown(0x18538067, body)]);
}

// Add mdcv/clli to an MP4's first video sample entry (ffmpeg doesn't write
// them for x265 output). moov comes after mdat, so no chunk offsets move.
function addHdrBoxes(buf) {
  const box = (type, payload) => { const b = Buffer.alloc(8 + payload.length); b.writeUInt32BE(b.length); b.write(type, 4, 'latin1'); payload.copy(b, 8); return b; };
  const mdcv = Buffer.alloc(24);
  [8500, 39850, 6550, 2300, 35400, 14600, 15635, 16450].forEach((v, i) => mdcv.writeUInt16BE(v, i * 2));
  mdcv.writeUInt32BE(10000000, 16); mdcv.writeUInt32BE(1, 20);
  const clli = Buffer.alloc(4); clli.writeUInt16BE(1000, 0); clli.writeUInt16BE(400, 2);
  const extra = Buffer.concat([box('mdcv', mdcv), box('clli', clli)]);
  const chain = [];
  let s = 0, e = buf.length;
  for (const type of ['moov', 'trak', 'mdia', 'minf', 'stbl', 'stsd', 'hvc1']) {
    let p = s, found = -1;
    while (p + 8 <= e) {
      if (buf.toString('latin1', p + 4, p + 8) === type) { found = p; break; }
      p += buf.readUInt32BE(p);
    }
    if (found < 0) throw new Error(`no ${type} box`);
    chain.push(found);
    s = found + (type === 'stsd' ? 16 : type === 'hvc1' ? 86 : 8);
    e = found + buf.readUInt32BE(found);
  }
  const out = Buffer.concat([buf.subarray(0, e), extra, buf.subarray(e)]);
  for (const off of chain) out.writeUInt32BE(out.readUInt32BE(off) + extra.length, off);
  return out;
}

// ================================================================== Node: subtitle formats + demuxer
await ensureMedia();
const fmt = await import(path.join(extDir, 'subtitle-format.js'));
const { demux } = await import(path.join(extDir, 'demux.js'));
const media = (n) => openAsBlob(path.join(mediaDir, n));
const textOf = (cues) => cues.map((c) => `${c.start}-${c.end}${c.top ? '^' : ''}:${c.text}`);

console.log('\n# subtitle formats');
{
  const srt = fmt.parseSubtitleFile('a.srt', `﻿1\r\n00:00:01,000 --> 00:00:02,500\r\n<font color="red">Red</font> & <b>bold</b> <script>x</script>\r\n\r\n2\r\n00:00:03,000 --> 00:00:04,000 X1:0\r\n{\\an8}Top line<br>two\r\n`);
  check(JSON.stringify(textOf(srt)) === JSON.stringify(['1-2.5:Red &amp; <b>bold</b> x', '3-4^:Top line\ntwo']), `SRT: BOM, CRLF, tags kept/dropped, {\\an8} -> top (${JSON.stringify(textOf(srt))})`);
  const vtt = fmt.parseSubtitleFile('a.vtt', 'WEBVTT\n\nNOTE skip me\n\n00:01.000 --> 00:02.000 line:0\n<v Bob><i>Hi</i></v> &lt;3\n\nid2\n00:00:03.000 --> 00:00:04.000\n<c.yellow>Plain</c>\n');
  check(JSON.stringify(textOf(vtt)) === JSON.stringify(['1-2^:<i>Hi</i> &lt;3', '3-4:Plain']), `WebVTT: line:0 -> top, voice/class tags dropped (${JSON.stringify(textOf(vtt))})`);
  const ass = fmt.parseSubtitleFile('a.ass', ASS);
  check(JSON.stringify(textOf(ass)) === JSON.stringify(['1-2.5:<i>Bonjour</i> le monde\nligne deux', '3-4^:En haut, avec virgule', '3-4:<b>Gras</b> couleur', '4.5-5.5^:<b>Panneau</b>']),
    `ASS: \\i \\b, \\N newline, \\an8 and top-aligned style, drawings dropped (${JSON.stringify(textOf(ass))})`);
  const latin1 = fmt.decodeText(Uint8Array.from([0x43, 0x61, 0x66, 0xe9]).buffer);
  const utf16 = fmt.decodeText(Uint8Array.from([0xff, 0xfe, 0x48, 0, 0x69, 0]).buffer);
  check(latin1 === 'Café' && utf16 === 'Hi', `text decoding: windows-1252 fallback (${latin1}), UTF-16 BOM (${utf16})`);
}

console.log('\n# demuxer: files written by ffmpeg');
{
  const r = await demux(await media('movie.mkv'));
  const { info, cues } = r;
  const t = (id) => info.tracks.find((x) => x.id === id);
  check(info.container === 'Matroska' && near(info.duration, 6.023, 0.01) && info.title === 'Test Movie', `MKV: container, duration ${info.duration}, title "${info.title}"`);
  check(t(1).codec === 'H.264 (AVC)' && t(1).width === 320 && t(1).height === 180 && t(1).fps === 25 && /avc1\.64/.test(t(1).mime), `MKV video: ${t(1).codec} ${t(1).profile} ${t(1).width}x${t(1).height} ${t(1).fps} fps`);
  check(t(2).codec === 'AAC LC' && t(2).channels === 2 && t(2).language === 'eng' && t(2).name === 'English Stereo' && t(2).default
    && t(3).channels === 6 && t(3).language === 'ger' && !t(3).default, 'MKV audio: AAC stereo eng default + 5.1 ger');
  check(t(4).text === 'srt' && t(4).default && t(5).text === 'ass' && t(5).forced && t(5).name === 'Français (ASS)', 'MKV subtitles: SRT default, ASS forced with name');
  check(JSON.stringify(info.chapters.map((c) => [c.start, c.end, c.title])) === JSON.stringify([[0, 2, 'Intro'], [2, 4, 'Middle part'], [4, 6, 'Finale']]), 'MKV chapters');
  check(JSON.stringify(textOf(cues[4])) === JSON.stringify(['0.5-1.5:First <i>line</i>', '2-3:Second &amp; last', '4-5.2:Third\nTwo lines']), 'MKV SRT cues');
  check(cues[5].length === 4 && cues[5][1].top && cues[5][3].text === '<b>Panneau</b>' && cues[5][3].top, 'MKV ASS cues (top alignment, style bold, drawing dropped)');
  check(r.stats.bytes < info.size / 3, `MKV: subtitles read via Cues, not the whole file (${r.stats.bytes} of ${info.size} bytes)`);
  const walk = await demux(await media('movie.mkv'), { forceWalk: true });
  const tiny = await demux(await media('movie.mkv'), { forceWalk: true, chunkSize: 97 });
  const same = (a, b) => JSON.stringify(a.cues) === JSON.stringify(b.cues);
  check(same(r, walk) && same(r, tiny), 'MKV: cluster walk (16 MB and 97-byte windows) gives the same cues as the Cues fast path');
  let order = [];
  await demux(await media('movie.mkv'), { forceWalk: true, chunkSize: 4096, onInfo: () => order.push('info'), onCues: (id, c, final) => order.push(final ? `final${id}` : 'cues'), onProgress: () => order.push('progress') });
  check(order[0] === 'info' && order.includes('progress') && order.indexOf('final4') > order.lastIndexOf('progress') - 1, `tracks first, then progress and cues (${[...new Set(order)].join(' ')})`);

  for (const name of ['movie.mp4', 'faststart.mp4']) {
    const m = await demux(await media(name));
    const v = m.info.tracks.find((x) => x.type === 'video'), a = m.info.tracks.find((x) => x.type === 'audio'), s = m.info.tracks.find((x) => x.type === 'subtitle');
    check(m.info.container === 'MPEG-4 (MP4)' && near(m.info.duration, 6, 0.05) && m.info.title === 'Test Movie' && v.fps === 25 && v.width === 320 && a.codec === 'AAC LC' && a.sampleRate === 44100,
      `${name}: container, duration, title, video, audio`);
    check(m.info.chapters.length === 3 && m.info.chapters[1].title === 'Middle part' && m.info.chapters[2].end === 6 && !m.info.tracks.some((x) => x.codec === 'QuickTime text' && x.type === 'subtitle' && !x.default && x.name === 'Chapters'),
      `${name}: chapters (${m.info.chapters.map((c) => c.title).join(', ')})`);
    check(s?.codec === 'Timed Text (tx3g)' && JSON.stringify(textOf(m.cues[s.id])) === JSON.stringify(['0.5-1.5:First <i>line</i>', '2-3:Second &amp; last', '4-5.2:Third\nTwo lines']), `${name}: tx3g cues`);
  }
  const mov = await demux(await media('movie.mov'));
  const ms = mov.info.tracks.find((x) => x.type === 'subtitle');
  check(mov.info.container === 'QuickTime (MOV)' && mov.info.tracks.find((x) => x.type === 'audio').codec === 'AAC LC' && ms.language === 'spa' && mov.cues[ms.id]?.length === 3 && mov.info.chapters.length === 3,
    `MOV: audio esds inside 'wave', ${ms.codec} (spa) cues, chapters`);

  const codecs = {};
  for (const n of ['ac3.mkv', 'dts.mkv', 'ac3.mp4', 'eac3.mp4', 'mpeg2.mkv']) {
    const x = await demux(await media(n));
    codecs[n] = x.info.tracks.filter((q) => q.type !== 'subtitle').map((q) => `${q.codec}${q.channels ? `/${q.channels}ch` : ''}`).join(' + ');
  }
  check(/AC-3.*6ch/.test(codecs['ac3.mkv']) && /DTS\/2ch/.test(codecs['dts.mkv']) && /AC-3/.test(codecs['ac3.mp4']) && /E-AC-3/.test(codecs['eac3.mp4']) && /MPEG-2 Video/.test(codecs['mpeg2.mkv']),
    `codec names: ${JSON.stringify(codecs)}`);
  const avi = await demux(await media('clip.avi'));
  check(avi.info.container === 'AVI' && avi.info.parsed === false, `unsupported container named (${avi.info.container})`);

  const hdr = await demux(await media('hdr10.mp4'));
  const hv = hdr.info.tracks[0];
  check(hv.codec === 'HEVC (H.265)' && hv.bitDepth === 10 && /hvc1\.2\.4\.L\d+/.test(hv.mime) && hv.colour?.transfer === 'PQ (SMPTE ST 2084)' && hv.colour?.primaries === 'BT.2020' && hv.hdr === 'HDR (PQ)',
    `HEVC Main 10 PQ in MP4: ${hv.profile}, ${hv.mime}, ${hv.hdr}`);
  const patched = await demux(new Blob([addHdrBoxes(await readFile(path.join(mediaDir, 'hdr10.mp4')))]));
  const pc = patched.info.tracks[0].colour;
  check(patched.info.tracks[0].hdr === 'HDR10' && pc.mastering?.primaries === 'BT.2020' && pc.mastering.maxLum === 1000 && pc.mastering.minLum === 0.0001 && pc.maxCLL === 1000 && pc.maxFALL === 400,
    `MP4 mdcv/clli -> HDR10, mastering ${JSON.stringify(pc.mastering)}, MaxCLL ${pc.maxCLL}/${pc.maxFALL}`);
  const webm = await demux(await openAsBlob(path.join(here, 'hdr-pq.webm')));
  check(webm.info.container === 'WebM' && webm.info.tracks[0].colour?.transfer === 'PQ (SMPTE ST 2084)', `WebM PQ colour (${webm.info.tracks[0].codec}, ${webm.info.tracks[0].hdr})`);
}

console.log('\n# demuxer: synthetic Matroska');
{
  const file = syntheticMkv();
  for (const chunkSize of [undefined, 97]) {
    const progress = [];
    const { info, cues } = await demux(new Blob([file]), { chunkSize, onProgress: (d, t) => progress.push(d / t) });
    const t = (id) => info.tracks.find((x) => x.id === id);
    const tag = chunkSize ? ' (97-byte windows)' : '';
    if (!chunkSize) {
      const v = t(1);
      check(info.title === 'Synthetic HDR' && info.duration === 4 && v.width === 3840 && v.fps === 23.976 && v.bitDepth === 10, 'unknown-size Segment, Tracks found through the SeekHead after the clusters');
      check(v.mime === 'video/mp4; codecs="hvc1.2.4.L150.B0"' && v.profile === 'Main 10@L5', `HEVC codec string from hvcC (${v.mime}, ${v.profile})`);
      check(v.colour.primaries === 'BT.2020' && v.colour.matrix === 'BT.2020 non-constant' && v.colour.range === 'limited' && v.colour.maxCLL === 1000 && v.colour.mastering.primaries === 'BT.2020' && v.colour.mastering.minLum === 0.0001,
        'Colour + MasteringMetadata');
      check(v.dolbyVision?.profile === 8 && v.dolbyVision.level === 6 && v.hdr === 'Dolby Vision profile 8, HDR10 compatible', `Dolby Vision from BlockAdditionMapping (${v.hdr})`);
      check(v.bitrate === 25000000, 'Tags: BPS matched to TrackUID despite leading zero bytes');
      check(t(4).bitmap && !t(4).text && t(4).codec === 'PGS (Blu-ray, bitmap)' && t(5).codec === 'DTS' && t(5).channels === 6, 'PGS reported as bitmap (unsupported), DTS 5.1');
      check(JSON.stringify(info.chapters.map((c) => [c.start, c.end, c.title])) === JSON.stringify([[0, 2, 'Opening'], [2, 3, 'Middle'], [3, 4, 'End']]),
        `chapters: default edition, wrapper chapter unwrapped, hidden chapter skipped (${info.chapters.map((c) => c.title).join(', ')})`);
    }
    check(JSON.stringify(textOf(cues[2])) === JSON.stringify(['0.5-1.5:Line: stripped one', '2-3:Line: two', '3-8:Line: three']), `header-stripped SRT, durations from the next cue${tag} (${JSON.stringify(textOf(cues[2]))})`);
    check(JSON.stringify(textOf(cues[3])) === JSON.stringify(['1-2.5^:<b>Zipped <i>sign</i></b>']), `zlib ASS, styles from zlib CodecPrivate${tag} (${JSON.stringify(textOf(cues[3]))})`);
    check(!cues[4] && progress.at(-1) === 1, `bitmap track not decoded, progress reaches 100%${tag}`);
  }
}

// ================================================================== headless Chrome: the player page
const require = createRequire(path.join(execSync('npm root -g').toString().trim(), 'noop.js'));
const puppeteer = require('puppeteer');
const types = { '.html': 'text/html', '.webm': 'video/webm', '.mp4': 'video/mp4', '.mkv': 'video/x-matroska', '.srt': 'text/plain' };
const server = createServer(async (req, res) => {
  try {
    const p = path.join(here, decodeURIComponent(new URL(req.url, 'http://x').pathname));
    const body = await readFile(p);
    res.writeHead(200, { 'content-type': types[path.extname(p)] || 'application/octet-stream', 'access-control-allow-origin': '*' });
    res.end(body);
  } catch { res.writeHead(404); res.end(); }
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const origin = `http://127.0.0.1:${server.address().port}`;
const extId = [...createHash('sha256').update(extDir).digest('hex').slice(0, 32)].map((c) => String.fromCharCode(97 + parseInt(c, 16))).join('');
const playerUrl = `chrome-extension://${extId}/player.html?test`;

await rm(shotDir, { recursive: true, force: true });
await mkdir(shotDir, { recursive: true });
const browser = await puppeteer.launch({
  headless: true,
  enableExtensions: [extDir],
  // --mute-audio: the media pipeline and Web Audio still run, nothing reaches the speakers.
  args: ['--enable-unsafe-webgpu', '--autoplay-policy=no-user-gesture-required', '--mute-audio', '--window-size=1100,700'],
});
const pageErrors = [], gpuNotes = new Set();
const W = 1000, H = 660;

async function newPlayer() {
  const page = await browser.newPage();
  await page.setViewport({ width: W, height: H, deviceScaleFactor: 1 });
  page.on('console', (m) => {
    const t = m.text();
    const url = m.location()?.url || '';
    // The VSR model files belong to the GPU pipeline (content.js), not the player.
    if (m.type() === 'error' && /\/models\//.test(url)) gpuNotes.add(`${t} ${url}`);
    else if (m.type() === 'error') pageErrors.push(`${t} ${url}`);
    else if (m.type() === 'warn' && /MetalHDR player/.test(t)) console.log(`  (warn) ${t}`);
  });
  page.on('pageerror', (e) => pageErrors.push(String(e)));
  page.on('error', (e) => { pageErrors.push(`renderer: ${e}`); console.log(`  renderer error: ${e}`); });
  await page.goto(playerUrl);
  await page.waitForFunction(() => window.metalPlayer, { timeout: 10000 });
  return page;
}

try {
  const page = await newPlayer();
  const cdp = await browser.target().createCDPSession();
  await cdp.send('Browser.setDownloadBehavior', { behavior: 'allow', downloadPath: shotDir });

  const open = async (names, { ready = true } = {}) => {
    names = [].concat(names);
    const video = names.find((n) => !/\.(srt|ass|vtt)$/.test(n));
    await (await page.$('#file')).uploadFile(...names.map((n) => path.join(mediaDir, n)));
    await page.waitForFunction((name, ready) => {
      const c = metalPlayer.cur;
      return c?.item?.name === name && c.info && c.demuxDone && c.extPending <= 0 && (!ready || metalPlayer.video.readyState >= 2);
    }, { timeout: 15000 }, video, ready);
    await sleep(200);
  };
  const seek = (t) => page.evaluate(async (t) => {
    const v = metalPlayer.video;
    v.pause();
    if (Math.abs(v.currentTime - t) > 1e-6) { v.currentTime = t; await new Promise((r) => v.addEventListener('seeked', r, { once: true })); }
    await new Promise((r) => setTimeout(r, 150));
  }, t);
  const key = async (k, mods = []) => {
    for (const m of mods) await page.keyboard.down(m);
    await page.keyboard.press(k);
    for (const m of [...mods].reverse()) await page.keyboard.up(m);
    await sleep(80);
  };
  const subsNow = () => page.evaluate(() => ({ top: document.querySelector('#subs .top').innerText, bottom: document.querySelector('#subs .bottom').innerText,
    html: document.querySelector('#subs').innerHTML }));
  const text = (sel) => page.$eval(sel, (e) => e.innerText);
  const P = (fn, ...a) => page.evaluate(fn, ...a);

  // ------------------------------------------------ MKV: subtitles
  console.log('\n# player: embedded subtitles (movie.mkv)');
  await open('movie.mkv');
  check(await P(() => metalPlayer.subs.current) === 'e:4', 'default embedded SRT track selected automatically');
  await seek(1.0);
  let s = await subsNow();
  check(s.bottom === 'First line' && s.html.includes('<i>line</i>'), `cue at 1.0 s with italics ("${s.bottom}")`);
  await seek(1.7);
  check((await subsNow()).bottom === '', 'nothing at 1.7 s (cue ended at 1.5)');
  for (let i = 0; i < 3; i++) await key('x');
  check(await P(() => metalPlayer.subs.delay) === 0.3 && /Subtitle delay \+300 ms/.test(await text('#osd')), 'X x3: subtitle delay +300 ms');
  check((await subsNow()).bottom === 'First line', 'with +300 ms the cue shows at 1.7 s (0.8-1.8)');
  await seek(0.7);
  check((await subsNow()).bottom === '', '...and not yet at 0.7 s');
  for (let i = 0; i < 3; i++) await key('z');
  check(await P(() => metalPlayer.subs.delay) === 0 && (await subsNow()).bottom === 'First line', 'Z x3: back to 0 ms, cue at 0.7 s');
  await key('v');
  check(await P(() => metalPlayer.subs.current) === 'e:5', 'V: next track (ASS)');
  await seek(3.5);
  s = await subsNow();
  check(s.top === 'En haut, avec virgule' && s.bottom === 'Gras couleur' && s.html.includes('<b>Gras</b>'), `ASS: \\an8 drawn at the top, bold kept (top "${s.top}", bottom "${s.bottom}")`);
  await seek(5.0);
  s = await subsNow();
  check(s.top === 'Panneau' && s.bottom === '', 'ASS: top-aligned style, vector drawing not shown');
  await key('c');
  check((await subsNow()).top === '' && /Subtitles off/.test(await text('#osd')), 'C hides subtitles');
  await key('c');
  check((await subsNow()).top === 'Panneau', 'C shows them again');
  await key('g');
  check(await P(() => document.getElementById('subs').style.getPropertyValue('--sub-scale')) === '1.1', 'G: subtitles 110%');
  await key('g', ['Shift']);
  await key('v');
  check(await P(() => metalPlayer.subs.current) === null, 'V: past the last track = off');
  await key('v');
  for (let i = 0; i < 2; i++) await key('x');
  await page.click('#cc');
  const menuText = await text('#menu');
  check(/Off/.test(menuText) && /English/.test(menuText) && /Français \(ASS\) · French/.test(menuText) && /\+200 ms/.test(menuText), 'subtitle menu lists Off, both tracks, delay');
  await page.click('#cc');
  // Per-file settings survive reopening the file.
  await open('movie.mkv');
  check(await P(() => [metalPlayer.subs.current, metalPlayer.subs.delay].join()) === 'e:4,0.2', 'track and delay remembered for the file');
  for (let i = 0; i < 2; i++) await key('z');
  // External file added while playing.
  await (await page.$('#file')).uploadFile(path.join(mediaDir, 'subs.ass'));
  await page.waitForFunction(() => metalPlayer.subs.current === 'x:subs.ass', { timeout: 5000 });
  await seek(3.5);
  check((await subsNow()).top === 'En haut, avec virgule', 'dropped/opened .ass file is added and shown');
  await key('v'); await key('v');
  check(await P(() => metalPlayer.subs.current) === 'e:4', 'V cycles external file -> off -> embedded SRT');

  // ------------------------------------------------ chapters
  console.log('\n# player: chapters');
  const marks = await P(() => [...document.querySelectorAll('#seek .marks i')].map((m) => parseFloat(m.style.left).toFixed(1)));
  check(marks.length === 2 && near(Number(marks[0]), (2 / 6.023) * 100, 0.2) && near(Number(marks[1]), (4 / 6.023) * 100, 0.2), `chapter marks on the seek bar at ${marks.join('%, ')}%`);
  await seek(2.5);
  check(await text('#chapter') === 'Middle part', 'current chapter title shown');
  await key('PageDown');
  await sleep(300);
  check(near(await P(() => metalPlayer.video.currentTime), 4, 0.01) && await text('#chapter') === 'Finale', 'PgDn: next chapter');
  await key('PageUp');
  await sleep(300);
  check(near(await P(() => metalPlayer.video.currentTime), 2, 0.01), 'PgUp at a chapter start: previous chapter');
  await page.click('#chapters');
  const chapMenu = await P(() => [...document.querySelectorAll('#menu .item')].map((b) => (b.querySelector('.check').textContent ? '*' : '') + b.lastChild.innerText.replace(/\s+/g, ' ')));
  check(chapMenu.length === 3 && chapMenu[1].startsWith('*Middle part'), `chapter menu ${JSON.stringify(chapMenu)}`);
  await P(() => [...document.querySelectorAll('#menu .item')][2].click());
  await sleep(300);
  check(near(await P(() => metalPlayer.video.currentTime), 4, 0.01), 'chapter menu seeks');

  // ------------------------------------------------ media info
  console.log('\n# player: media info panel');
  await seek(1.0);
  await key('i');
  await sleep(300);
  const infoText = await page.$eval('#side-body', (e) => [...e.querySelectorAll('h3, .row')].map((r) => r.textContent).join('\n'));
  const vfColour = await P(() => { const vf = new VideoFrame(metalPlayer.video); const c = vf.colorSpace; vf.close(); return `${c.primaries} / ${c.transfer} / ${c.matrix}`; });
  const want = ['movie.mkv', 'Matroska', 'Test Movie', 'H.264 (AVC), High@L1.2', '320 × 180', '25 fps', 'English Stereo', 'stereo, 44.1 kHz', 'Deutsch 5.1', '5.1', 'German (ger)', 'playing',
    'SubRip (SRT)', 'Decoder colour space', 'Dropped frames', 'Chapters'];
  await page.screenshot({ path: path.join(outDir, 'player-info.png') });
  const missing = want.filter((w) => !infoText.includes(w));
  check(!missing.length, `info panel shows container, codecs, tracks, decoder colour${missing.length ? ` (missing ${missing.join(', ')})` : ''}`);
  const dcRow = /Decoder colour space([^\n]*)/.exec(infoText)?.[1] || '';
  check(dcRow.startsWith(vfColour) && vfColour === 'bt709 / bt709 / bt709', `decoder colour space from VideoFrame (${dcRow})`);
  await key('Escape');
  check(await P(() => document.getElementById('side').hidden), 'Esc closes the panel');

  // ------------------------------------------------ seek preview
  console.log('\n# player: seek preview');
  const sb = await P(() => { const r = document.getElementById('seek').getBoundingClientRect(); return { x: r.x, y: r.y, w: r.width, h: r.height }; });
  await page.mouse.move(sb.x + sb.w * 0.5 - 2, sb.y + sb.h / 2);
  await page.mouse.move(sb.x + sb.w * 0.5, sb.y + sb.h / 2);
  await page.waitForFunction(() => metalPlayer.preview.drawn !== null, { timeout: 5000 }).catch(() => {});
  const pv = await P(() => {
    const el = document.getElementById('preview'), c = el.querySelector('canvas');
    const d = c.getContext('2d').getImageData(0, 0, c.width, c.height).data;
    let sum = 0, sq = 0;
    for (let i = 0; i < d.length; i += 4) { const y = (d[i] + d[i + 1] + d[i + 2]) / 3; sum += y; sq += y * y; }
    const n = d.length / 4, mean = sum / n;
    return { hidden: el.hidden, thumb: !el.classList.contains('nothumb'), time: el.querySelector('.ptime').textContent, chap: el.querySelector('.pchap').textContent,
      mean, sd: Math.sqrt(sq / n - mean * mean), canvases: document.querySelectorAll('canvas.metalhdr-canvas').length, videos: document.querySelectorAll('video').length };
  });
  check(!pv.hidden && pv.thumb && pv.sd > 20, `thumbnail drawn (luma mean ${pv.mean.toFixed(0)}, sd ${pv.sd.toFixed(0)})`);
  check(pv.time === '0:03' && pv.chap === 'Middle part', `preview shows time and chapter ("${pv.time}", "${pv.chap}")`);
  check(pv.canvases === 1 && pv.videos === 1, 'preview video is not processed by MetalHDR (one canvas, one <video> in the page)');
  await page.mouse.move(500, 300);

  // ------------------------------------------------ aspect modes
  console.log('\n# player: aspect modes keep the HDR canvas on the picture');
  const vr = 320 / 180;
  const fitBox = (r) => { let w = W, h = W / r; if (h > H) { h = H; w = H * r; } return [(W - w) / 2, (H - h) / 2, w, h]; };
  const expectRect = {
    Fit: fitBox(vr), 'Fill (crop)': (() => { const s = Math.max(W / 320, H / 180); return [(W - 320 * s) / 2, (H - 180 * s) / 2, 320 * s, 180 * s]; })(), Stretch: [0, 0, W, H],
    '16:9': fitBox(16 / 9), '4:3': fitBox(4 / 3), '2.39:1': fitBox(2.39), '1.85:1': fitBox(1.85),
  };
  const canvasRect = () => P(() => {
    const c = document.querySelector('canvas.metalhdr-canvas'), r = c.getBoundingClientRect();
    return { label: metalPlayer.aspect, display: c.style.display, rect: [r.x, r.y, r.width, r.height] };
  });
  const seen = [];
  for (let i = 0; i < 7; i++) {
    const m = await canvasRect();
    const e = expectRect[m.label];
    const ok = m.display === 'block' && e && m.rect.every((v, k) => Math.abs(v - e[k]) < 1.5);
    seen.push(m.label);
    check(ok, `${m.label}: canvas at ${m.rect.map((v) => v.toFixed(1)).join(',')} (want ${e?.map((v) => v.toFixed(1)).join(',')})`);
    if (m.label === '4:3') await page.screenshot({ path: path.join(outDir, 'player-aspect-4x3.png') });
    await key('a');
    await sleep(700);
  }
  check(seen.join('|') === 'Fit|Fill (crop)|Stretch|16:9|4:3|2.39:1|1.85:1' && (await canvasRect()).label === 'Fit', 'A cycles Fit, Fill, Stretch, 16:9, 4:3, 2.39, 1.85 and back');

  // ------------------------------------------------ frame step
  console.log('\n# player: frame step');
  await seek(1.0);
  await page.waitForFunction(() => metalPlayer.frame && Math.abs(metalPlayer.frame.at - metalPlayer.video.currentTime) < 1e-6, { timeout: 3000 }).catch(() => {});
  const frameAfter = async (k) => {
    const before = await P(() => metalPlayer.frame?.mediaTime ?? null);
    await key(k);
    await page.waitForFunction((b) => metalPlayer.frame && metalPlayer.frame.mediaTime !== b && Math.abs(metalPlayer.frame.at - metalPlayer.video.currentTime) < 1e-6, { timeout: 3000 }, before).catch(() => {});
    return P(() => metalPlayer.frame?.mediaTime ?? null);
  };
  const f0 = await P(() => metalPlayer.frame?.mediaTime ?? null);
  const f1 = await frameAfter('.');
  const f2 = await frameAfter('.');
  const f3 = await frameAfter(',');
  const f4 = await frameAfter(',');
  const f5 = await frameAfter(',');
  check(f0 !== null && near(f0, 1.0, 0.001), `paused frame reported by requestVideoFrameCallback (${f0})`);
  check(near(f1 - f0, 0.04, 0.001) && near(f2 - f1, 0.04, 0.001), `. steps forward exactly one frame (${f0} -> ${f1} -> ${f2})`);
  check(near(f3, f1, 0.001) && near(f4, f0, 0.001) && near(f5, f0 - 0.04, 0.001), `, steps back exactly one frame (${f3}, ${f4}, ${f5})`);
  // Key repeat: steps pressed before the previous one has landed still move one frame each.
  await seek(2.0);
  await page.waitForFunction(() => metalPlayer.frame && Math.abs(metalPlayer.frame.at - metalPlayer.video.currentTime) < 1e-6, { timeout: 3000 }).catch(() => {});
  for (let i = 0; i < 5; i++) await page.keyboard.press('.');
  await page.waitForFunction(() => Math.abs(metalPlayer.frame?.mediaTime - 2.2) < 1e-3 && !metalPlayer.video.seeking, { timeout: 3000 }).catch(() => {});
  await sleep(300);
  const rep = await P(() => metalPlayer.frame?.mediaTime);
  for (let i = 0; i < 3; i++) await page.keyboard.press(',');
  await page.waitForFunction(() => Math.abs(metalPlayer.frame?.mediaTime - 2.08) < 1e-3 && !metalPlayer.video.seeking, { timeout: 3000 }).catch(() => {});
  await sleep(300);
  const rep2 = await P(() => metalPlayer.frame?.mediaTime);
  check(near(rep, 2.2, 0.001) && near(rep2, 2.08, 0.001), `rapid presses: 5 x . from 2.0 -> ${rep}, then 3 x , -> ${rep2}`);
  await seek(0);
  await page.waitForFunction(() => metalPlayer.frame && Math.abs(metalPlayer.frame.at - metalPlayer.video.currentTime) < 1e-6, { timeout: 3000 }).catch(() => {});
  await key(',');
  await sleep(300);
  check(await P(() => metalPlayer.video.currentTime) === 0 && near(await P(() => metalPlayer.frame?.mediaTime), 0, 0.001), ', on the first frame stays there');

  // ------------------------------------------------ audio: Web Audio graph, boost, night mode, delay
  console.log('\n# player: audio');
  await seek(0.2);
  await P(() => metalPlayer.video.play());
  await key('d');
  await sleep(600);
  let st = await P(() => metalPlayer.fx.state());
  check(st.built && st.night && st.compressorConnected && st.error === null && st.state === 'running', `D: night mode builds the graph (${JSON.stringify(st)})`);
  // Polls for up to 3 s: the audio clock runs on its own thread.
  const level = await P(async () => {
    const an = metalPlayer.analyser(), ctx = metalPlayer.fx.ctx, t0 = ctx.currentTime;
    const buf = new Float32Array(an.fftSize);
    let peak = 0;
    for (let i = 0; i < 100 && peak <= 0.01; i++) { an.getFloatTimeDomainData(buf); for (const x of buf) peak = Math.max(peak, Math.abs(x)); await new Promise((r) => setTimeout(r, 30)); }
    return { peak, clock: ctx.currentTime - t0, decoded: metalPlayer.video.webkitAudioDecodedByteCount };
  });
  check(level.peak > 0.01 && level.decoded > 0, `sound flows through the graph (peak ${level.peak.toFixed(3)}, audio clock +${level.clock.toFixed(2)} s, ${level.decoded} audio bytes decoded)`);
  for (let i = 0; i < 4; i++) await key('ArrowUp');
  await page.waitForFunction(() => Math.abs(metalPlayer.fx.state().gain - 1.2) < 0.01, { timeout: 3000 }).catch(() => {});
  st = await P(() => metalPlayer.fx.state());
  check(near(st.volume, 1.2) && near(st.gain, 1.2, 0.01) && await text('#volpct') === '120%' && await P(() => metalPlayer.video.volume) === 1, `↑ x4: 120% boost through the gain node (gain ${st.gain?.toFixed(3)})`);
  check(await P(() => localStorage.getItem('metalhdr-volume')) === '1.2', 'volume saved globally');
  await key('X', ['Shift']);
  await page.waitForFunction(() => Math.abs(metalPlayer.fx.state().delay - 0.05) < 0.002, { timeout: 3000 }).catch(() => {});
  check(near((await P(() => metalPlayer.fx.state())).delay, 0.05, 0.002), 'Shift+X: audio delay +50 ms');
  await key('Z', ['Shift']); await key('Z', ['Shift']);
  check(/can only delay/.test(await text('#osd')) && (await P(() => metalPlayer.fx.delay)) === 0, 'Shift+Z below 0: explains it can only delay');
  for (let i = 0; i < 4; i++) await key('ArrowDown');
  await key('d');
  st = await P(() => metalPlayer.fx.state());
  check(!st.night && !st.compressorConnected && near(st.volume, 1), 'night mode off, 100% again');
  await page.click('#audio');
  const audioMenu = await text('#menu');
  check(/English Stereo/.test(audioMenu) && /Deutsch 5\.1/.test(audioMenu) && /can't switch tracks|switch/i.test(audioMenu), 'audio menu lists both tracks (switching explained)');
  check(await P(() => document.querySelector('#menu .step[title^="Plays the sound later"]') !== null), 'audio delay has its limitation tooltip');
  await page.click('#audio');

  // ------------------------------------------------ media session + artwork
  console.log('\n# player: Media Session');
  await page.waitForFunction(() => navigator.mediaSession.metadata?.artwork?.length > 0, { timeout: 6000 }).catch(() => {});
  const msd = await P(() => ({ title: navigator.mediaSession.metadata?.title, artist: navigator.mediaSession.metadata?.artist, art: navigator.mediaSession.metadata?.artwork?.[0]?.src.slice(0, 23), state: navigator.mediaSession.playbackState }));
  check(msd.title === 'Test Movie' && msd.art === 'data:image/jpeg;base64,' && msd.state === 'playing', `metadata title "${msd.title}", artwork thumbnail, state ${msd.state}`);

  // ------------------------------------------------ A-B loop, loop file, speed
  console.log('\n# player: loops and speed');
  await seek(1.0);
  await key('b');
  await seek(1.6);
  await key('b');
  const ab = await P(() => metalPlayer.ab);
  check(near(ab.a, 1.0, 0.01) && near(ab.b, 1.6, 0.01) && await P(() => !document.querySelector('#seek .ab').hidden), 'B, B: A-B range set and drawn');
  await seek(1.0);
  await P(() => metalPlayer.video.play());
  const times = [];
  for (let i = 0; i < 15; i++) { await sleep(100); times.push(await P(() => metalPlayer.video.currentTime)); }
  check(times.every((t) => t >= 0.99 && t < 1.75) && times.some((t, i) => i && t < times[i - 1]), `A-B loop keeps playback in 1.0-1.6 s (${Math.min(...times).toFixed(2)}-${Math.max(...times).toFixed(2)}, wrapped)`);
  await key('b');
  check(await P(() => metalPlayer.ab.a === null && document.querySelector('#seek .ab').hidden), 'B again clears it');
  const loop0 = await P(() => metalPlayer.video.loop);
  await key('L', ['Shift']);
  check(await P(() => metalPlayer.video.loop) === !loop0, 'Shift+L toggles loop file');
  await key('L', ['Shift']);
  await key(']');
  check(near(await P(() => metalPlayer.video.playbackRate), 1.1), '] = 1.1x');
  for (let i = 0; i < 20; i++) await key(']');
  check(await P(() => metalPlayer.video.playbackRate) === 4, '] caps at 4x');
  await key('Backspace');
  await key('[');
  check(near(await P(() => metalPlayer.video.playbackRate), 0.91), 'Backspace = 1x, [ = 0.91x');
  await key('Backspace');
  // Space toggles play even when the last clicked button still has focus.
  await seek(1.0);
  await page.click('#info');
  await key('Escape');
  await key('Space');
  await sleep(200);
  const sp = await P(() => ({ playing: !metalPlayer.video.paused, focus: document.activeElement?.id, side: !document.getElementById('side').hidden }));
  await key('k');
  check(sp.playing && !sp.side && await P(() => metalPlayer.video.paused), `Space plays (focused #${sp.focus} not re-activated), K pauses`);

  // ------------------------------------------------ snapshot, split, help
  console.log('\n# player: snapshot, split, help');
  await seek(1.0);
  await key('S', ['Shift']);
  const snap = path.join(shotDir, 'movie-00-00-01.000.png');
  for (let i = 0; i < 30 && !(await exists(snap)); i++) await sleep(100);
  const dims = (await exists(snap)) ? execSync(`magick identify -format "%wx%h" "${snap}"`).toString() : 'missing';
  check(dims === '320x180', `Shift+S saves movie-00-00-01.000.png at the video's own size (${dims}; downloads: ${(await readdir(shotDir)).join(', ')})`);
  await key('s');
  await sleep(200);
  check(await P(() => new Promise((r) => chrome.storage.sync.get({ view: 'normal' }, (x) => r(x.view)))) === 'split', 'S: split compare on');
  await key('s');
  await sleep(200);
  check(await P(() => new Promise((r) => chrome.storage.sync.get({ view: 'normal' }, (x) => r(x.view)))) === 'normal', 'S again: off');
  await key('?');
  const help = await P(() => ({ shown: !document.getElementById('help').hidden, rows: document.querySelectorAll('#help .k').length, text: document.getElementById('help').innerText }));
  check(help.shown && help.rows >= 30 && /Previous \/ next frame/.test(help.text) && /Subtitle delay/.test(help.text), `? shows the shortcut overlay (${help.rows} rows)`);
  await key('Escape');
  check(await P(() => document.getElementById('help').hidden), 'Esc closes it');

  // ------------------------------------------------ MP4 / MOV
  console.log('\n# player: MP4 and MOV');
  await open('movie.mp4');
  await seek(2.5);
  s = await subsNow();
  check(s.bottom === 'Second & last' && await P(() => metalPlayer.chapters.length) === 3 && await P(() => document.querySelectorAll('#seek .marks i').length) === 2, `mov_text subtitles and chapters in MP4 ("${s.bottom}")`);
  await open('movie.mov');
  await seek(4.5);
  check((await subsNow()).bottom === 'Third\nTwo lines', 'MOV: subtitles, two lines');

  // ------------------------------------------------ what Chrome can't decode
  console.log('\n# player: codecs Chrome can\'t decode');
  const probe = await P(() => Object.fromEntries(['audio/mp4; codecs="ac-3"', 'audio/mp4; codecs="ec-3"', 'audio/mp4; codecs="dtsc"', 'audio/mp4; codecs="mp4a.40.2"', 'video/mp4; codecs="hvc1.2.4.L60.90"', 'video/mp4; codecs="avc1.6E001E"']
    .map((m) => [m, metalPlayer.video.canPlayType(m) || '""'])));
  console.log(`  canPlayType: ${JSON.stringify(probe)}`);
  await open('dts.mkv');
  await sleep(1500);
  let st2 = await P(() => ({ msg: document.getElementById('msg').textContent, cls: document.getElementById('msg').className, w: metalPlayer.video.videoWidth, err: metalPlayer.video.error?.code ?? null,
    audio: metalPlayer.video.webkitAudioDecodedByteCount, t: metalPlayer.video.currentTime }));
  check(/^Audio is DTS: Chrome can't decode it, so this plays without sound\.$/.test(st2.msg) && st2.cls === 'warn', `DTS: "${st2.msg}"`);
  check(st2.w === 320 && st2.err === null && st2.audio === 0 && st2.t > 0.5, `DTS: Chrome plays the picture silently, no error (decoded audio bytes ${st2.audio})`);
  await open('ac3.mkv');
  check(/^Audio is AC-3: Chrome can't decode it/.test(await text('#msg')), `AC-3: "${await text('#msg')}"`);
  await open('ac3-aac.mkv');
  await sleep(1200);
  st2 = await P(() => ({ msg: document.getElementById('msg').textContent, audio: metalPlayer.video.webkitAudioDecodedByteCount, playing: metalPlayer.cur.audioPlaying }));
  check(/Chrome plays audio track 2 \(AAC LC\): track 1 is AC-3, which it can't decode/.test(st2.msg) && st2.audio > 0 && st2.playing === 3, `AC-3 + AAC: falls back to track 2 ("${st2.msg}", ${st2.audio} bytes decoded)`);
  await open('mpeg2.mkv', { ready: false });
  await sleep(800);
  check(/Video is MPEG-2 Video: Chrome can't decode it/.test(await text('#msg')), `MPEG-2: "${await text('#msg')}"`);
  await open('clip.avi', { ready: false });
  await page.waitForFunction(() => metalPlayer.video.error, { timeout: 5000 }).catch(() => {});
  await sleep(300);
  check(/Chrome can't open AVI files\. Remux it/.test(await text('#msg')), `AVI: "${await text('#msg')}"`);

  // ------------------------------------------------ HEVC HDR10
  console.log('\n# player: HEVC HDR10');
  await open('hdr10.mkv', { ready: false });
  await sleep(1500);
  const hevc = await P(() => {
    const v = metalPlayer.cur.info.tracks[0];
    return { mime: v.mime, can: metalPlayer.decodable(v), w: metalPlayer.video.videoWidth, err: metalPlayer.video.error?.code ?? null, msg: document.getElementById('msg').textContent };
  });
  await key('i');
  await sleep(400);
  const hInfo = await text('#side-body');
  await key('Escape');
  console.log(`  ${hevc.mime}: canPlayType ${hevc.can ? 'yes' : 'no'}, decoded ${hevc.w ? 'yes' : 'no'}`);
  check(/HEVC \(H\.265\), Main 10/.test(hInfo) && /PQ \(SMPTE ST 2084\)/.test(hInfo) && /10-bit/.test(hInfo), 'info panel: HEVC Main 10, PQ');
  check(hevc.can === !!hevc.w && (hevc.w ? !/Video is/.test(hevc.msg) : /Video is HEVC/.test(hevc.msg)), `decodability prediction matches Chrome (${hevc.w ? 'plays' : `"${hevc.msg}"`})`);
  if (hevc.w) check(/Decoder colour space\s*bt2020\s*\/\s*pq/.test(hInfo), `decoder reports BT.2020 / PQ (${/Decoder colour space\s*([^\n]*)/.exec(hInfo)?.[1]})`);

  // ------------------------------------------------ external subtitles matched by name, resume position
  console.log('\n# player: external subtitles by name, resume');
  const longSize = (await readFile(path.join(mediaDir, 'long.mp4'))).length;
  await P((k) => {
    localStorage.setItem(`metalhdr-pos:long.mp4:${k}`, '15');
    // Messages are transient; record every one shown.
    window.msgLog = [];
    new MutationObserver(() => msgLog.push(document.getElementById('msg').textContent)).observe(document.getElementById('msg'), { childList: true, characterData: true, subtree: true });
  }, longSize);
  await open(['long.mp4', 'long.fr.srt']);
  await sleep(300);
  const lr = await P(() => ({ t: metalPlayer.video.currentTime, msg: msgLog.find((m) => m.startsWith('Resumed')) || msgLog.join('|'), sub: metalPlayer.subs.current, label: metalPlayer.subs.get(metalPlayer.subs.current)?.label }));
  check(lr.t >= 15 && lr.t < 16.5 && /Resumed at 0:15/.test(lr.msg), `resumes at the saved position (${lr.t.toFixed(2)} s, "${lr.msg}")`);
  check(lr.sub === 'x:long.fr.srt' && lr.label === 'French', `long.fr.srt matched to long.mp4 and shown ("${lr.label}")`);

  // ------------------------------------------------ drag and drop
  console.log('\n# player: drag and drop');
  await P(async (origin) => {
    const get = async (u, name) => new File([await (await fetch(`${origin}/player-media/${u}`)).blob()], name);
    const dt = new DataTransfer();
    dt.items.add(await get('movie.mp4', 'Clip.mp4'));
    dt.items.add(await get('subs.srt', 'Clip.srt'));
    window.dispatchEvent(new DragEvent('drop', { dataTransfer: dt, bubbles: true, cancelable: true }));
  }, origin);
  await page.waitForFunction(() => metalPlayer.cur?.item.name === 'Clip.mp4' && metalPlayer.cur.demuxDone && metalPlayer.cur.extPending <= 0, { timeout: 10000 }).catch(() => {});
  check(await P(() => `${metalPlayer.cur?.item.name}|${metalPlayer.subs.current}|${metalPlayer.subs.tracks.length}`) === 'Clip.mp4|x:Clip.srt|2', 'dropped video + same-name .srt: plays with the external subtitles selected');

  // ------------------------------------------------ folders (OPFS handles), playlist, recents
  console.log('\n# player: folder playlist and recent files');
  await P(async (origin) => {
    const root = await navigator.storage.getDirectory();
    await root.removeEntry('Show', { recursive: true }).catch(() => {});
    const dir = await root.getDirectoryHandle('Show', { create: true });
    const put = async (d, name, url) => {
      const w = await (await d.getFileHandle(name, { create: true })).createWritable();
      await w.write(await (await fetch(url)).blob());
      await w.close();
    };
    await put(dir, 'S01E10.mp4', `${origin}/player-media/movie.mp4`);
    await put(dir, 'S01E02.mkv', `${origin}/player-media/movie.mkv`);
    await put(dir, 'S01E01.mp4', `${origin}/player-media/long.mp4`);
    await put(dir, 'S01E01.en.srt', `${origin}/player-media/subs.srt`);
    await put(dir, 'notes.txt', `${origin}/player-media/chapters.txt`);
    const sub = await (await dir.getDirectoryHandle('Subs', { create: true })).getDirectoryHandle('S01E10', { create: true });
    await put(sub, 'English.srt', `${origin}/player-media/subs.srt`);
    metalPlayer.openFolder(dir);
  }, origin);
  await page.waitForFunction(() => metalPlayer.playlist.length === 3 && metalPlayer.cur?.demuxDone && metalPlayer.cur.extPending <= 0 && metalPlayer.video.readyState >= 2, { timeout: 15000 });
  const pl = await P(() => metalPlayer.playlist.map((i) => `${i.name}+${i.subs.map((f) => f.name).join('/')}`));
  check(JSON.stringify(pl) === JSON.stringify(['S01E01.mp4+S01E01.en.srt', 'S01E02.mkv+', 'S01E10.mp4+English.srt']), `folder -> sorted playlist with matched subtitles ${JSON.stringify(pl)}`);
  check(await P(() => metalPlayer.subs.current) === 'x:S01E01.en.srt' && /\(1\/3\)/.test(await text('#title')), 'first episode plays with its subtitles, title shows 1/3');
  await key('n');
  await page.waitForFunction(() => metalPlayer.index === 1 && metalPlayer.cur.demuxDone && metalPlayer.video.readyState >= 2, { timeout: 10000 });
  await key('P', ['Shift']);
  await sleep(200);
  const side = await P(() => [...document.querySelectorAll('#side li')].map((li) => (li.classList.contains('cur') ? '*' : '') + li.querySelector('.name').textContent));
  check(side.length === 3 && side[1] === '*S01E02.mkv' && side[2].includes('+1 sub'), `N: next file; Shift+P playlist ${JSON.stringify(side)}`);
  await key('Escape');
  await sleep(500);
  const rec = await P(async () => (await metalPlayer.recent()).map((r) => `${r.kind}:${r.name}:${r.last || ''}`));
  check(rec[0] === 'dir:Show:S01E02.mkv', `folder remembered in recent files (${JSON.stringify(rec)})`);
  await page.reload();
  await page.waitForFunction(() => window.metalPlayer && !document.getElementById('recent').hidden, { timeout: 5000 }).catch(() => {});
  const recentUi = await P(() => [...document.querySelectorAll('#recent li .name')].map((n) => n.textContent));
  await page.screenshot({ path: path.join(outDir, 'player-start.png') });
  check(recentUi[0] === 'Show / S01E02.mkv', `start screen lists recents ${JSON.stringify(recentUi)}`);
  await page.click('#recent li');
  await page.waitForFunction(() => metalPlayer.playlist.length === 3 && metalPlayer.cur?.item.name === 'S01E02.mkv' && metalPlayer.video.readyState >= 2, { timeout: 10000 }).catch(() => {});
  check(await P(() => `${metalPlayer.playlist.length}:${metalPlayer.cur?.item.name}`) === '3:S01E02.mkv', 'clicking it reopens the folder at the last file');
  await sleep(500);
  check(await text('#chapter') === 'Intro', 'chapter title shown from the start');
  await page.click('#cc');
  await page.screenshot({ path: path.join(outDir, 'player-ui.png') });
  await page.close();

  // ------------------------------------------------ ?src test mode (run.mjs) still works
  console.log('\n# player: ?src= test mode');
  const p2 = await browser.newPage();
  await p2.setViewport({ width: W, height: H, deviceScaleFactor: 1 });
  p2.on('pageerror', (e) => pageErrors.push(String(e)));
  await p2.goto(`chrome-extension://${extId}/player.html?test&src=${encodeURIComponent(`${origin}/lowres.webm`)}`);
  await p2.waitForSelector('canvas.metalhdr-canvas', { timeout: 10000 });
  await sleep(1500);
  const srcMode = await p2.evaluate(() => ({ playing: !metalPlayer.video.paused, w: metalPlayer.video.videoWidth, drop: document.getElementById('drop').hidden, title: document.getElementById('title').textContent }));
  check(srcMode.playing && srcMode.w === 640 && srcMode.drop && srcMode.title === 'lowres.webm', `?src plays the URL (${JSON.stringify(srcMode)})`);
  await p2.close();

  for (const n of gpuNotes) console.log(`  note (GPU pipeline, not the player): ${n}`);
  check(pageErrors.length === 0, `no console errors${pageErrors.length ? `: ${pageErrors.slice(0, 5).join(' | ')}` : ''}`);
} finally {
  await browser.close();
  server.close();
}
console.log(failed ? `\n${failed} check(s) failed` : '\nall checks passed');
process.exit(failed ? 1 : 0);
