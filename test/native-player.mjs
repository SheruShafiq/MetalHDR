// Headless tests for the native player (native/player), no window opened:
//  1. the Metal pipeline's HDR curve matches the extension's (settings.js)
//  2. offscreen renders: SDR→HDR reaches the expected EDR values, both upscalers run
//  3. playback through AVPlayer of the test media (direct, converted with ffmpeg, HDR passthrough)
//  4. upscaling fidelity: classic vs Apple (hybrid) vs Apple with its own chroma, PSNR against a reference
//  6. the window: keeps its size, controls fit in it at every width (drawn offscreen)
//  5. subtitles (SRT, ASS, MP4 text, Blu-ray pictures, files beside the video), chapters, track choice
//
// Usage: node test/native-player.mjs [curve|render|play|fidelity|tracks|ui ...]   (default: all; needs macOS 26)
// Builds native/player into test/out/native first (METALHDR_TEST_APP=<app> uses that build instead), so a
// player that's running isn't replaced, and keeps its cache there too, away from the user's films.
import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync, writeFileSync, mkdirSync, existsSync, copyFileSync } from 'node:fs';
import vm from 'node:vm';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '..');
const media = path.join(here, 'player-media');
const out = path.join(here, 'out', 'native');
mkdirSync(out, { recursive: true });
process.env.METALHDR_PLAYER_CACHE = path.join(out, 'cache');
process.env.METALHDR_BUILD_DIR = path.join(out, 'build');
mkdirSync(process.env.METALHDR_PLAYER_CACHE, { recursive: true });
const only = process.argv.slice(2);
const part = (name) => !only.length || only.includes(name);

let failed = 0;
const check = (ok, msg) => { console.log(`${ok ? 'PASS' : 'FAIL'}  ${msg}`); if (!ok) failed++; };

if (!process.env.METALHDR_TEST_APP) console.log('Building…');
const app = process.env.METALHDR_TEST_APP || execFileSync(path.join(root, 'native/player/build.sh'), { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim().split('\n').pop();
const bin = path.join(app, 'Contents/MacOS/MetalHDR Player');
const run = (args, timeout = 600000) => JSON.parse(execFileSync(bin, args, { encoding: 'utf8', timeout, stdio: ['ignore', 'pipe', 'pipe'] }).trim().split('\n').pop());

// The extension's settings code, loaded as the browser would.
const ctx = vm.createContext({ Math, Number, Object });
vm.runInContext(readFileSync(path.join(root, 'extension/settings.js'), 'utf8') + '\nthis.D = METALHDR_DEFAULTS; this.curve = metalHdrLook;', ctx);

// 1. Curve parity.
if (part('curve')) {
console.log('\n# the shared look: player vs the extension');
const cases = [
  [{}, 0.5],
  [{ peakNits: 1600, midGreyNits: 30, contrast: 25 }, 0.8],
  [{ peakNits: 600, midGreyNits: 80, contrast: -50 }, 0.25],
  [{ brightnessAuto: false, brightness: 60 }, null],
  [{ display: 'xdr2021', brightnessAuto: false, brightness: 100 }, null],
];
// Render a single source frame; any file will do since only the curve is compared.
for (const [over, linear] of cases) {
  const s = { ...ctx.D, ...over };
  const js = ctx.curve(s, linear == null ? null : { linear, edrPotential: 16 });
  const args = ['--render', path.join(media, 'movie.mp4'), '--at', '1', '--settings', JSON.stringify(s), '--edr', '16'];
  if (linear != null) args.push('--linear', String(linear));
  const m = run(args).curve;
  const keys = ['sdrWhite', 'peakNits', 'gamma', 'paperWhite', 'pRel', 'peak', 'toe', 'black', 'saturation'];
  const worst = Math.max(...keys.map((k) => Math.abs(m[k] - js[k]) / Math.max(1e-6, Math.abs(js[k]))));
  check(worst < 1e-4, `curve ${JSON.stringify(over)} linear=${linear}: max rel diff ${worst.toExponential(1)} (paper white ${m.paperWhite.toFixed(3)}, peak ${m.peak.toFixed(2)})`);
}

}

// 2. Offscreen renders.
const appleSupported = run(['--render', path.join(media, 'movie.mp4'), '--at', '1']).appleSupported;
if (part('render')) {
console.log('\n# Offscreen renders');
const lowres = path.join(out, 'lowres-360p.mp4');
if (!existsSync(lowres)) {
  execFileSync('ffmpeg', ['-nostdin', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=640x360:rate=24:duration=3', '-c:v', 'libx264', '-crf', '23', '-pix_fmt', 'yuv420p', lowres]);
}
const hdrOn = run(['--render', lowres, '--at', '1', '--size', '1280x720', '--linear', '0.5', '--edr', '16', '--settings', JSON.stringify({ ...ctx.D, upscaler: 'classic' })]);
check(hdrOn.max > 1.5, `SDR→HDR: brightest pixel ${hdrOn.max.toFixed(2)}× SDR white (> 1.5)`);
check(hdrOn.upscaler === 'classic' && hdrOn.level > 0, `classic upscale 640x360 → 1280x720: level ${hdrOn.level}, ${hdrOn.gpuMs.toFixed(2)} ms`);
const hdrOff = run(['--render', lowres, '--at', '1', '--size', '1280x720', '--settings', JSON.stringify({ ...ctx.D, hdr: false })]);
check(hdrOff.max <= 1.01, `HDR off stays within SDR white (max ${hdrOff.max.toFixed(3)})`);
const apple = run(['--render', lowres, '--at', '1', '--size', '1280x720', '--linear', '0.5', '--settings', JSON.stringify({ ...ctx.D, upscaler: 'apple' })]);
if (apple.appleSupported) check(apple.upscaler.startsWith('apple') && !apple.appleError, `Apple upscaler ran: ${apple.upscaler}, ${apple.gpuMs.toFixed(2)} ms`);
else console.log('SKIP  Apple super resolution not supported on this Mac');
for (const units of ['ane', 'gpu']) {
  const n = run(['--render', lowres, '--at', '1', '--size', '1920x1080', '--frames', '10', '--settings', JSON.stringify({ ...ctx.D, upscaler: 'neural', neuralUnits: units })]);
  check(/^ArtCNN/.test(n.upscaler) && !n.neuralError && n.neuralMs > 0, `neural upscaler on ${units === 'gpu' ? 'the GPU' : 'the Neural Engine'}: ${n.upscaler}, network ${n.neuralMs.toFixed(2)} ms + GPU ${n.gpuMs.toFixed(2)} ms`);
}
const odd = run(['--render', lowres, '--at', '1', '--size', '768x432', '--settings', JSON.stringify({ ...ctx.D, upscaler: 'neural' })]);
check(odd.upscaler === 'classic', `below 1.3x the network is skipped (1.2x → ${odd.upscaler})`);
const big = run(['--render', path.join(media, 'movie.mp4'), '--at', '1', '--size', '3840x2160', '--settings', JSON.stringify({ ...ctx.D, upscaler: 'apple' })]);
check(big.upscaler !== '' && !big.appleError, `12× upscale (beyond Apple's 2×) falls back cleanly: ${big.upscaler}`);

const film = path.join(media, 'hdr10.mp4');
const own = run(['--render', film, '--at', '0.5', '--linear', '0.5', '--edr', '16', '--settings', JSON.stringify({ ...ctx.D, hdr: false })]);
const ours = run(['--render', film, '--at', '0.5', '--linear', '0.5', '--edr', '16', '--settings', JSON.stringify(ctx.D)]);
check(own.pixelFormat === 'x420' && own.max <= 1.01 && own.meanG > 0.01, `HDR10 → SDR: 10-bit source, max ${own.max.toFixed(2)}, mean ${own.meanG.toFixed(3)}`);
check(ours.max > own.max * 1.2, `HDR10 → MetalHDR: brightest pixel ${ours.max.toFixed(2)}× SDR white`);
}

// 3. Playback.
if (part('play')) {
console.log('\n# Playback (muted, offscreen)');
const plays = [
  ['movie.mp4', { prepared: false }],
  ['movie.mov', { prepared: false }],
  ['ac3.mkv', { prepared: true }],
  ['dts.mkv', { prepared: true }],
  ['mpeg2.mkv', { prepared: true }],
  ['clip.avi', { prepared: true }],
  ['twoaudio-default2.mkv', { prepared: true, audio: 2 }],
  ['hdr10.mp4', { hdr: true }],
  ['hdr10.mkv', { hdr: true }],
  ['hdr10.mp4', { hdr: true, settings: { hdrVideo: 'metalhdr' } }],
  ['hdr10.mp4', { hdr: true, settings: { hdrVideo: 'sdr' } }],
];
for (const [f, want] of plays) {
  const p = path.join(media, f);
  if (!existsSync(p)) { console.log(`SKIP  ${f} (missing)`); continue; }
  let r;
  try { r = run(['--play-test', p, '--seconds', '1.5', ...(want.settings ? ['--settings', JSON.stringify(want.settings)] : [])]); } catch (e) { check(false, `${f}: ${e.stderr || e.message}`); continue; }
  const frames = want.hdr && !want.settings ? r.lastPts > 0.5 && r.frames === 0 : r.frames >= 10 && r.framesAfterSeek >= 5;
  const ok = r.ok && r.status_ok && frames
    && (want.prepared === undefined || r.prepared === want.prepared)
    && (!want.hdr || (r.hdrSource && r.switched.length === 2 && r.switched.every(Boolean)))
    && (!want.audio || r.audioTracks.length === want.audio);
  check(ok, `${f}: ${want.hdr && !want.settings ? `the video's own HDR (${r.hdrSource}), clock ${r.lastPts?.toFixed(2)} s` : `${r.frames} frames, ${r.framesAfterSeek} after seek to ${r.seekTo.toFixed(1)} s`}${want.settings ? ` as ${want.settings.hdrVideo}` : ''}${r.prepared ? ', converted' : ''}, audio ${JSON.stringify(r.audioTracks)}, open ${r.openMs} ms`);
}
// Dolby Vision profile 5, under each label it comes with. ffmpeg can't make such a video, so this needs a real one:
//   METALHDR_TEST_DV5=<film> [METALHDR_TEST_DV5_AT=<seconds, a well-lit scene>]
// Read as plain HEVC the picture turns purple: more blue than green. (Choose a scene that isn't blue itself.)
const dv5 = process.env.METALHDR_TEST_DV5;
if (!dv5) console.log('SKIP  Dolby Vision profile 5 (set METALHDR_TEST_DV5 to a film)');
else {
  for (const [name, ...tag] of [['dv5-hev1.mp4', '-tag:v', 'hev1'], ['dv5-hvc1.mp4', '-tag:v', 'hvc1'], ['dv5-dvh1.mp4', '-tag:v', 'dvh1'], ['dv5.mkv']]) {
    const p = path.join(out, name);
    execFileSync('ffmpeg', ['-nostdin', '-loglevel', 'error', '-y', '-ss', process.env.METALHDR_TEST_DV5_AT || '600', '-i', dv5, '-t', '8', '-map', '0:v:0', '-c', 'copy', '-strict', 'unofficial', ...tag, p]);
    const r = run(['--play-test', p, '--seconds', '1', '--layer-png', p + '.png']);
    const [red, green, blue] = r.layerMean;
    check(r.ok && r.status_ok && r.hdrSource === 'Dolby Vision' && !r.canProcess && r.prepared === (name !== 'dv5-dvh1.mp4') && blue < green,
      `${name}: ${r.hdrSource}${r.prepared ? ', converted' : ''}, mean colour ${[red, green, blue].map((x) => x?.toFixed(4)).join(' ')}`);
  }
}

}

// 4. Fidelity: downscale a sharp reference, upscale it back 2×, compare.
if (part('fidelity')) {
console.log('\n# Upscaling fidelity (PSNR vs reference, higher is better)');
const ref = path.join(out, 'ref.png'), refMp4 = path.join(out, 'ref-720p.mp4'), low = path.join(out, 'low-360p.mp4');
if (!existsSync(low)) {
  execFileSync('ffmpeg', ['-nostdin', '-loglevel', 'error', '-y', '-f', 'lavfi', '-i', 'testsrc2=size=1280x720:rate=24:duration=2', '-frames:v', '1', ref]);
  execFileSync('ffmpeg', ['-nostdin', '-loglevel', 'error', '-y', '-loop', '1', '-i', ref, '-t', '2', '-r', '24', '-vf', 'scale=640:360:flags=lanczos', '-c:v', 'libx264', '-crf', '27', '-pix_fmt', 'yuv420p', low]);
}
const psnr = (upscaler, env) => {
  try {
    const png = path.join(out, `up-${upscaler}${env?.METALHDR_APPLE_CHROMA ? '-chroma' : ''}.png`);
    const r = JSON.parse(execFileSync(bin, ['--render', low, '--at', '1', '--size', '1280x720', '--signal-png', png,
      '--settings', JSON.stringify({ ...ctx.D, upscaler, vsr: 2 })], { encoding: 'utf8', env: { ...process.env, ...env } }).trim().split('\n').pop());
    const log = spawnSync('ffmpeg', ['-nostdin', '-hide_banner', '-i', png, '-i', ref, '-lavfi', '[0]format=yuv444p[a];[1]format=yuv444p[b];[a][b]psnr', '-f', 'null', '-'], { encoding: 'utf8' }).stderr;
    return { r, db: Number(/average:([\d.]+)/.exec(log)?.[1]), y: Number(/ y:([\d.]+)/.exec(log)?.[1]) };
  } catch (e) { return { r: {}, db: NaN, err: String(e.stderr || e.message) }; }
};
const row = (label, p) => console.log(`      ${label.padEnd(30)} luma ${p.y.toFixed(2)} dB, all ${p.db.toFixed(2)} dB  (${p.r.upscaler})`);
const classic = psnr('classic');
row('classic', classic);
check(classic.db > 25, 'classic upscale is sane');
const nnP = psnr('neural');
row('neural (ArtCNN)', nnP);
check(nnP.y > classic.y, `neural beats classic on luma (+${(nnP.y - classic.y).toFixed(2)} dB)`);
if (appleSupported) {
  const hy = psnr('apple'), own = psnr('apple', { METALHDR_APPLE_CHROMA: '1' });
  row('Apple, our colour', hy);
  row('Apple, its own colour', own);
  check(hy.db >= own.db - 0.05, 'keeping our chroma is no worse than Apple’s own');
}

}

// 5. Tracks.
if (part('tracks')) {
console.log('\n# Subtitles, chapters and tracks');
// A Blu-ray subtitle: an 80x20 box (opaque white, a transparent line across) at 100,900 of 1920x1080, from 1 s to 2.5 s.
const seg = (pts, type, body) => { const h = Buffer.alloc(13); h.write('PG'); h.writeUInt32BE(pts * 90000, 2); h[10] = type; h.writeUInt16BE(body.length, 11); return Buffer.concat([h, Buffer.from(body)]); };
const w = (n) => [n >> 8, n & 255];
const rle = []; for (let y = 0; y < 20; y++) rle.push(...(y === 10 ? [0, 0x40, 80] : [0, 0xc0, 80, 1]), 0, 0);
const pcs = (n, state, objs) => [...w(1920), ...w(1080), 0x10, ...w(n), state, 0, 0, objs.length, ...objs.flat()];
const sup = path.join(out, 'pictures.sup');
writeFileSync(sup, Buffer.concat([
  seg(1, 0x16, pcs(0, 0x80, [[...w(0), 0, 0, ...w(100), ...w(900)]])), seg(1, 0x17, [1, 0, ...w(100), ...w(900), ...w(80), ...w(20)]),
  seg(1, 0x14, [0, 0, 1, 235, 128, 128, 255]), seg(1, 0x15, [...w(0), 0, 0xc0, 0, ...w(rle.length + 4), ...w(80), ...w(20), ...rle]), seg(1, 0x80, []),
  seg(2.5, 0x16, pcs(1, 0, [])), seg(2.5, 0x17, [1, 0, ...w(100), ...w(900), ...w(80), ...w(20)]), seg(2.5, 0x80, []),
]));
const ff = (...a) => execFileSync('ffmpeg', ['-nostdin', '-loglevel', 'error', '-y', ...a]);
const mkv = path.join(out, 'tracks.mkv'), mp4 = path.join(out, 'text.mp4'), side = path.join(out, 'side.mp4');
// (-copyts: otherwise ffmpeg moves the .sup, which starts at 1 s, to 0)
ff('-copyts', '-i', path.join(media, 'twoaudio-default2.mkv'), '-i', path.join(media, 'subs.srt'), '-i', path.join(media, 'subs.ass'), '-i', sup, '-i', path.join(media, 'chapters.txt'),
  '-map', '0:v', '-map', '0:a', '-map', '1', '-map', '2', '-map', '3', '-map_chapters', '4', '-c', 'copy',
  '-metadata:s:a:0', 'language=eng', '-metadata:s:a:1', 'language=fra',
  '-metadata:s:s:0', 'language=eng', '-metadata:s:s:1', 'language=fra', '-metadata:s:s:2', 'language=ger', '-disposition:s:0', '0', mkv);
ff('-i', path.join(media, 'movie.mp4'), '-i', path.join(media, 'subs.srt'), '-map', '0:v', '-map', '1', '-c:v', 'copy', '-c:s', 'mov_text', mp4);
copyFileSync(path.join(media, 'movie.mp4'), side);
copyFileSync(path.join(media, 'subs.srt'), path.join(out, 'side.fr.srt'));
const open = (f, ...a) => run(['--play-test', f, '--seconds', '0.3', ...a]);
const first = readFileSync(path.join(media, 'subs.srt'), 'utf8').split(/\r?\n/)[2].replace(/<[^>]*>/g, '');

const none = open(mkv);
check(none.subtitles.length === 3 && none.subtitles.every((t) => t.usable), `tracks found: ${none.subtitles.map((t) => t.label).join(', ')}`);
check(none.subtitle === 'off', 'nothing shown until a track is chosen');
check(none.chapters.length > 1, `chapters: ${none.chapters.join(', ')}`);
const en = open(mkv, '--sub', 'en');
check(en.cues[0]?.text.startsWith(first), `SRT, chosen by language: “${en.cues[0]?.text}” at ${en.cues[0]?.start} s`);
const fr = open(mkv, '--sub', 'fr', '--audio', 'en');
const c = fr.cues;
check(c[0]?.text === 'Bonjour le monde\nligne deux' && c[0].start === 1 && c[0].end === 2.5, `ASS: ${JSON.stringify(c[0]?.text)}`);
check(c.some((x) => x.text === 'En haut, avec virgule' && x.align === 8) && c.some((x) => x.text === 'Panneau' && x.align === 8), 'ASS placement: from a tag and from a style');
check(!c.some((x) => /\bm 0 0/.test(x.text)), 'ASS drawings are left out');
check(fr.audio === 0 && [1, 2, 3, 4, 5].every(() => open(mkv, '--audio', 'fr').audio === 1), 'audio chosen by language, both ways, every time');
const de = open(mkv, '--sub', 'de').cues[0];
check(de && Math.abs(de.start - 1) < 0.01 && Math.abs(de.end - 2.5) < 0.01 && de.decodes && String(de.objects) === '100,900,80,20', `Blu-ray pictures: ${JSON.stringify(de)}`);
const mt = open(mp4, '--sub', mpTrack(open(mp4)));
check(mt.cues[0]?.text.startsWith(first), `MP4 text: “${mt.cues[0]?.text}”`);
const sd = open(side);
check(sd.subtitle.endsWith('side.fr.srt') && sd.cueCount > 0, `a file beside the video is found and shown: ${sd.subtitles[0]?.label}`);
check(open(side, '--sub', 'off').subtitle === 'off', '…unless subtitles were turned off');
function mpTrack(r) { return r.subtitles[0]?.id ?? 'off'; }
}

// 6. The window.
if (part('ui')) {
console.log('\n# The player window');
const long = path.join(out, 'two-audio-named.mkv');
execFileSync('ffmpeg', ['-nostdin', '-loglevel', 'error', '-y', '-i', path.join(media, 'twoaudio-default2.mkv'), '-i', path.join(media, 'subs.srt'), '-i', path.join(media, 'chapters.txt'), '-map', '0', '-map', '1', '-map_chapters', '2', '-c', 'copy',
  '-metadata:s:a:0', 'language=por', '-metadata:s:a:1', 'language=por', '-metadata:s:s:0', 'language=por', long]);
for (const size of ['400x240', '480x300', '620x400', '700x400', '892x500', '1280x720', '1720x1000']) {
  const r = run(['--ui-shot', path.join(out, `ui-${size}.png`), long, '--at', '1', '--size', size, '--sub', 'pt', '--audio', 'pt']);
  check(r.size.join('x') === size && r.barInside, `${size}: window ${r.size.join('x')}, controls ${r.barInside ? 'fit' : 'stick out'}`);
}
}

console.log(failed ? `\n${failed} FAILED` : '\nAll native player tests passed.');
process.exit(failed ? 1 : 0);
