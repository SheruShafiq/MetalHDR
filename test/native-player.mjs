// Headless tests for the native player (native/player), no window opened:
//  1. the Metal pipeline's HDR curve matches the extension's (settings.js)
//  2. offscreen renders: SDR→HDR reaches the expected EDR values, both upscalers run
//  3. playback through AVPlayer of the test media (direct, converted with ffmpeg, HDR passthrough)
//  4. upscaling fidelity: classic vs Apple (hybrid) vs Apple with its own chroma, PSNR against a reference
//
// Usage: node test/native-player.mjs   (builds native/player first; needs macOS 26)
import { execFileSync, spawnSync } from 'node:child_process';
import { readFileSync, mkdirSync, existsSync } from 'node:fs';
import vm from 'node:vm';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '..');
const media = path.join(here, 'player-media');
const out = path.join(here, 'out', 'native');
mkdirSync(out, { recursive: true });

let failed = 0;
const check = (ok, msg) => { console.log(`${ok ? 'PASS' : 'FAIL'}  ${msg}`); if (!ok) failed++; };

console.log('Building…');
const app = execFileSync(path.join(root, 'native/player/build.sh'), { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim().split('\n').pop();
const bin = path.join(app, 'Contents/MacOS/MetalHDR Player');
const run = (args, timeout = 600000) => JSON.parse(execFileSync(bin, args, { encoding: 'utf8', timeout, stdio: ['ignore', 'pipe', 'pipe'] }).trim().split('\n').pop());

// The extension's settings code, loaded as the browser would.
const ctx = vm.createContext({ Math, Number, Object });
vm.runInContext(readFileSync(path.join(root, 'extension/settings.js'), 'utf8') + '\nthis.D = METALHDR_DEFAULTS; this.curve = metalHdrLook;', ctx);

// 1. Curve parity.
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

// 2. Offscreen renders.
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

// 3. Playback.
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
];
for (const [f, want] of plays) {
  const p = path.join(media, f);
  if (!existsSync(p)) { console.log(`SKIP  ${f} (missing)`); continue; }
  let r;
  try { r = run(['--play-test', p, '--seconds', '1.5']); } catch (e) { check(false, `${f}: ${e.stderr || e.message}`); continue; }
  const frames = want.hdr ? r.lastPts > 0.5 : r.frames >= 10 && r.framesAfterSeek >= 5;
  const ok = r.ok && r.status_ok && frames
    && (want.prepared === undefined || r.prepared === want.prepared)
    && (!want.hdr || r.hdrSource)
    && (!want.audio || r.audioTracks.length === want.audio);
  check(ok, `${f}: ${want.hdr ? `HDR passthrough (${r.hdrSource}), clock ${r.lastPts?.toFixed(2)} s` : `${r.frames} frames, ${r.framesAfterSeek} after seek to ${r.seekTo.toFixed(1)} s`}${r.prepared ? ', converted' : ''}, audio ${JSON.stringify(r.audioTracks)}, open ${r.openMs} ms`);
}

// 4. Fidelity: downscale a sharp reference, upscale it back 2×, compare.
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
if (apple.appleSupported) {
  const hy = psnr('apple'), own = psnr('apple', { METALHDR_APPLE_CHROMA: '1' });
  row('Apple, our colour', hy);
  row('Apple, its own colour', own);
  check(hy.db >= own.db - 0.05, 'keeping our chroma is no worse than Apple’s own');
}

console.log(failed ? `\n${failed} FAILED` : '\nAll native player tests passed.');
process.exit(failed ? 1 : 0);
