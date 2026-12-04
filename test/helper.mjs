// End-to-end tests for the MetalHDR Helper (native/) with the extension, in
// headless Chrome for Testing. The helper is registered in a throwaway Chrome
// profile (its NativeMessagingHosts folder), so nothing in your own Chrome is
// touched. Display brightness is pinned with METALHDR_FAKE_DISPLAYS.
//
// Usage: node test/helper.mjs   (builds native/ first)
import { createServer } from 'node:http';
import { readFile, mkdir, mkdtemp, writeFile, rm } from 'node:fs/promises';
import { execSync, execFileSync, spawn } from 'node:child_process';
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '..');
const extDir = path.join(root, 'extension');
const media = path.join(here, 'player-media');
const outDir = path.join(here, 'out');
await mkdir(outDir, { recursive: true });
const require = createRequire(path.join(execSync('npm root -g').toString().trim(), 'noop.js'));
const puppeteer = require('puppeteer');

let failed = 0;
const check = (ok, msg) => { console.log(`${ok ? 'PASS' : 'FAIL'}  ${msg}`); if (!ok) failed++; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const waitFor = async (fn, ms = 10000, step = 200) => {
  const t0 = Date.now();
  let v;
  while (Date.now() - t0 < ms) { v = await fn(); if (v) return v; await sleep(step); }
  return v;
};

console.log('# build');
const bin = path.join(root, 'native/build/MetalHDR Helper.app/Contents/MacOS/MetalHDR');
execFileSync(path.join(root, 'native/build.sh'), { stdio: 'pipe' });
check(true, 'native helper builds');

const extId = [...createHash('sha256').update(extDir).digest('hex').slice(0, 32)].map((c) => String.fromCharCode(97 + parseInt(c, 16))).join('');
const profile = await mkdtemp(path.join(tmpdir(), 'metalhdr-profile-'));
const spool = await mkdtemp(path.join(tmpdir(), 'metalhdr-spool-'));
await mkdir(path.join(profile, 'NativeMessagingHosts'), { recursive: true });
await writeFile(path.join(profile, 'NativeMessagingHosts/com.metalhdr.helper.json'), JSON.stringify({
  name: 'com.metalhdr.helper', description: 'MetalHDR Helper (test)', path: bin, type: 'stdio',
  allowed_origins: [`chrome-extension://${extId}/`],
}));
const FAKE = [{ id: 1, name: 'Test XDR', builtin: true, x: 0, y: 0, w: 4000, h: 3000, brightness: 0.5, linear: 0.25, edrNow: 1, edrPotential: 16 }];
const env = { ...process.env, METALHDR_SPOOL: spool, METALHDR_FAKE_DISPLAYS: JSON.stringify(FAKE) };

// ---------------------------------------------------------------- protocol (no browser)
console.log('\n# helper protocol');
{
  const p = spawn(bin, [`chrome-extension://${extId}/`], { stdio: ['pipe', 'pipe', 'ignore'], env });
  let buf = Buffer.alloc(0);
  const waiters = new Map(), pushed = [];
  p.stdout.on('data', (d) => {
    buf = Buffer.concat([buf, d]);
    while (buf.length >= 4 && buf.length >= 4 + buf.readUInt32LE(0)) {
      const n = buf.readUInt32LE(0), m = JSON.parse(buf.subarray(4, 4 + n));
      buf = buf.subarray(4 + n);
      if (m.type === 'reply') waiters.get(m.id)?.(m); else pushed.push(m);
    }
  });
  let seq = 0;
  const req = (cmd, a = {}) => new Promise((r) => {
    const id = ++seq; waiters.set(id, r);
    const b = Buffer.from(JSON.stringify({ id, cmd, ...a })), h = Buffer.alloc(4);
    h.writeUInt32LE(b.length); p.stdin.write(Buffer.concat([h, b]));
  });
  const hello = (await req('hello', { role: 'page' })).result;
  check(hello?.version && hello.ffmpeg && /^http:\/\/127\.0\.0\.1:\d+\/[0-9a-f]{32}$/.test(hello.server), `hello: version ${hello?.version}, ffmpeg ${hello?.ffmpeg}, server on 127.0.0.1`);
  check(hello?.displays?.[0]?.linear === 0.25, 'displays reported (fake brightness pinned)');
  await sleep(700);
  check(pushed.some((m) => m.type === 'displays'), 'display info is pushed');
  const ac3 = (await req('probe', { path: path.join(media, 'ac3.mkv') })).result;
  check(ac3 && ac3.direct === false && ac3.audio[0].codec === 'ac3' && ac3.audio[0].copy === false && ac3.video[0].copy === true,
    'probe: AC-3 MKV needs the helper (video copied, audio converted)');
  const mp4 = (await req('probe', { path: path.join(media, 'movie.mp4') })).result;
  check(mp4?.direct === true, 'probe: plain MP4 plays directly');
  const two = (await req('probe', { path: path.join(media, 'twoaudio-default2.mkv') })).result;
  check(two?.direct === false && two.defaultAudio === 2, 'probe: default audio that isn\'t the first track goes through the helper (Chrome would pick track 1)');
  const bad = await req('probe', { path: path.join(media, 'nope.mkv') });
  check(bad.ok === false && /not found/.test(bad.error), `probe of a missing file fails cleanly (${bad.error})`);
  const st = execFileSync('stat', ['-f', '%m', path.join(media, 'ac3.mkv')]).toString().trim();
  const loc = (await req('locate', { name: 'ac3.mkv', size: ac3.size, mtime: Number(st) * 1000 })).result;
  check(loc?.path === path.join(media, 'ac3.mkv'), `locate finds a dropped file by name/size/date (${loc?.path || 'not found'})`);
  // Server: token, CORS, ranges, ffmpeg stream.
  const base = hello.server, origin = `chrome-extension://${extId}`;
  check((await fetch(base.replace(/[0-9a-f]{32}$/, 'f'.repeat(32)) + '/ping')).status === 403, 'server rejects a wrong token');
  const fr = await fetch(`${base}/file/${mp4.id}`, { headers: { Range: 'bytes=0-99', Origin: origin } });
  check(fr.status === 206 && fr.headers.get('content-range')?.startsWith('bytes 0-99/') && (await fr.arrayBuffer()).byteLength === 100
    && fr.headers.get('access-control-allow-origin') === origin, 'file endpoint: Range requests + CORS for the extension');
  const sr = await fetch(`${base}/stream/${ac3.id}?t=2&v=0&a=1&ac=flac`, { headers: { Origin: origin } });
  const body = Buffer.from(await sr.arrayBuffer());
  await writeFile(path.join(outDir, 'helper-stream.mp4'), body);
  const streams = execFileSync('ffprobe', ['-v', 'error', '-show_entries', 'stream=codec_name,channels', '-of', 'csv=p=0', path.join(outDir, 'helper-stream.mp4')]).toString().trim().split('\n');
  check(sr.status === 200 && body.toString('latin1', 4, 8) === 'ftyp' && streams.includes('h264') && streams.some((s) => s.startsWith('flac,6')),
    `stream endpoint: fragmented MP4, H.264 copied + 5.1 FLAC (${streams.join(' | ')})`);
  p.stdin.end();
  await sleep(300);
  check(p.exitCode === 0, 'helper exits when Chrome closes the port');
}

// ---------------------------------------------------------------- with Chrome
const types = { '.html': 'text/html', '.webm': 'video/webm', '.mp4': 'video/mp4' };
const server = createServer(async (req, res) => {
  try {
    const p = path.join(here, decodeURIComponent(new URL(req.url, 'http://x').pathname));
    const b = await readFile(p.endsWith('/') ? path.join(p, 'index.html') : p);
    res.writeHead(200, { 'content-type': types[path.extname(p)] || 'application/octet-stream', 'access-control-allow-origin': '*' });
    res.end(b);
  } catch { res.writeHead(404); res.end(); }
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const webOrigin = `http://127.0.0.1:${server.address().port}`;

const browser = await puppeteer.launch({
  headless: true, userDataDir: profile, env, enableExtensions: [extDir],
  args: ['--enable-unsafe-webgpu', '--autoplay-policy=no-user-gesture-required', '--window-size=1100,700'],
});
const errors = [];
const track = (page) => {
  page.on('pageerror', (e) => errors.push(String(e)));
  page.on('console', (m) => { if (m.type() === 'error' && /MetalHDR/.test(m.text())) errors.push(m.text()); });
};
try {
  console.log('\n# extension + helper');
  const swTarget = await browser.waitForTarget((t) => t.type() === 'service_worker' && t.url().includes(extId), { timeout: 10000 });
  const sw = await swTarget.worker();
  const live = await waitFor(() => sw.evaluate(() => chrome.storage.session.get('metalHdrLive').then((r) => r.metalHdrLive)).then((l) => (l?.connected ? l : null)));
  check(live?.connected && live.version && live.displays?.[0]?.linear === 0.25, `background worker connects to the helper (version ${live?.version})`);

  const page = await browser.newPage();
  track(page);
  await page.setViewport({ width: 1000, height: 660, deviceScaleFactor: 2 });
  await page.goto(`${webOrigin}/index.html?src=lowres.webm`);
  await page.waitForSelector('canvas.metalhdr-canvas', { timeout: 10000 });
  const set = async (s) => { await page.evaluate((s) => window.postMessage({ metalHdrSet: s }, '*'), s); await sleep(600); };
  await set({ display: 'xdr', brightnessAuto: true, peakNits: 1000, showHud: true });
  const hud = () => page.evaluate(() => document.querySelector('.metalhdr-hud')?.textContent || '');
  let h = await waitFor(async () => { const x = await hud(); return /brightness auto/.test(x) ? x : null; }, 5000);
  check(/brightness auto 50% \(helper\)/.test(h ?? ''), `content script follows macOS brightness (${(h ?? '').split('\n').find((l) => l.startsWith('brightness'))})`);
  check(/SDR white ~150\)/.test(h ?? ''), 'SDR white = 600 nits x linear brightness 0.25 = 150 nits');
  await set({ brightnessAuto: false, brightness: 100 });
  h = await hud();
  check(/brightness manual 100%/.test(h) && /SDR white ~600\)/.test(h), 'turning it off goes back to the manual slider');
  await set({ brightnessAuto: true, peakNits: 2000 });
  h = await hud();
  check(/HDR peak 1600 nits/.test(h), 'Peak is capped to the panel (2000 requested -> 1600 on XDR)');
  await page.close();

  console.log('\n# Open With (spool -> player tab)');
  const before = (await browser.pages()).length;
  const out = execFileSync(bin, ['--open', path.join(media, 'movie.mp4'), '--no-launch'], { env }).toString().trim();
  check(out === 'delivered', `MetalHDR --open hands the file to the running extension (${out})`);
  const playerTarget = await browser.waitForTarget((t) => t.url().startsWith(`chrome-extension://${extId}/player.html?open=`), { timeout: 5000 }).catch(() => null);
  check(!!playerTarget && (await browser.pages()).length > before, 'a player tab opens for it');
  if (playerTarget) {
    const pp = await playerTarget.page();
    track(pp);
    globalThis.playerPage = pp;
  }

  console.log('\n# playback through the helper (ffmpeg -> MediaSource)');
  // Opens files the way Open With does, on a player page with test hooks.
  const openPaths = async (names) => {
    const key = `open-test-${Math.random().toString(36).slice(2)}`;
    await sw.evaluate((key, paths) => chrome.storage.session.set({ [key]: paths }), key, names.map((n) => path.join(media, n)));
    const pp = await browser.newPage();
    track(pp);
    await pp.goto(`chrome-extension://${extId}/player.html?open=${key}&test`);
    return pp;
  };
  const state = (pp) => pp.evaluate(() => {
    const p = window.metalPlayer, v = p?.video;
    return v && { helper: p.helper, t: v.currentTime, paused: v.paused, err: v.error?.message || null, w: v.videoWidth,
      audio: v.webkitAudioDecodedByteCount, dur: v.duration, info: !!p.cur?.info, msg: document.getElementById('msg').textContent };
  });
  const playing = (pp, minT = 1, needAudio = true) => waitFor(async () => {
    const s = await state(pp);
    return s && s.t > minT && s.w > 0 && (!needAudio || s.audio > 0) ? s : null;
  }, 20000, 250).then(async (s) => s || state(pp));
  const show = (s) => JSON.stringify(s && { mode: s.helper?.mode, v: s.helper?.vMode, a: s.helper?.aMode, t: s.t?.toFixed(2), w: s.w, audio: s.audio, err: s.err || s.helper?.error, msg: s.msg });

  for (const [file, what] of [['ac3.mkv', 'AC-3 5.1 audio'], ['dts.mkv', 'DTS audio'], ['mpeg2.mkv', 'MPEG-2 video'], ['clip.avi', 'AVI container, MPEG-4 Part 2, no audio']]) {
    const pp = await openPaths([file]);
    const silent = file === 'clip.avi';
    const s = await playing(pp, 1, !silent);
    check(s?.helper?.mode?.startsWith('ffmpeg') && s.t > 1 && s.w > 0 && (silent || s.audio > 0) && !s.err, `${file} (${what}) plays${silent ? '' : ' with picture and sound'}: ${show(s)}`);
    if (file === 'ac3.mkv') {
      check(s?.helper?.vMode === 'copy' && s.helper.aMode === 'flac', 'H.264 is copied, only the audio is converted');
      check(await pp.evaluate(() => window.metalPlayer.cur.info?.container === 'Matroska'), 'container details are read through the helper (demuxer over HTTP ranges)');
      const d = await pp.evaluate(() => window.metalPlayer.video.duration);
      check(Math.abs(d - 4) < 0.3, `duration from the probe (${d})`);
      await pp.evaluate(() => { const v = window.metalPlayer.video; v.loop = false; v.currentTime = 0.3; });
      const s1 = await waitFor(async () => { const x = await state(pp); return x.t > 0.6 && x.t < 2 ? x : null; }, 8000);
      check(!!s1, `seeking back plays from there (${s1?.t?.toFixed(2)})`);
      await pp.evaluate(() => { window.metalPlayer.video.currentTime = 2.5; });
      const s2 = await waitFor(async () => { const x = await state(pp); return x.t > 2.7 && x.t < 3.9 ? x : null; }, 8000);
      check(!!s2 && !s2.err, `seek to 2.5 s keeps playing (${s2?.t?.toFixed(2)})`);
      const ended = await waitFor(() => pp.evaluate(() => window.metalPlayer.video.ended), 8000);
      check(ended, 'the stream ends (endOfStream)');
    }
    await pp.close();
  }

  {
    const pp = await openPaths(['twoaudio-default2.mkv']);
    const s = await playing(pp, 0.5);
    check(s?.helper?.audio === 2, `the default audio track (2nd) plays, as in VLC (stream ${s?.helper?.audio})`);
    const before = s?.t ?? 0;
    await pp.evaluate(() => window.metalPlayer.helperAudio(1));
    const s2 = await waitFor(async () => { const x = await state(pp); return x.helper?.audio === 1 && x.t > before + 0.4 && !x.err ? x : null; }, 10000);
    check(!!s2, `switching to audio track 1 keeps playing from the same point (${before.toFixed(2)} -> ${s2?.t?.toFixed(2)})`);
    await pp.close();
  }

  {
    const pp = await openPaths(['movie.mp4']);
    const s = await playing(pp, 0.5, false);
    check(/read from disk/.test(s?.helper?.mode || '') && s.t > 0.5 && s.w > 0, `an MP4 from Finder plays straight from disk: ${show(s)}`);
    await pp.close();
  }

  {
    // A dropped / picked file Chrome can't fully play: the helper finds it on disk and takes over.
    const pp = await browser.newPage();
    track(pp);
    await pp.goto(`chrome-extension://${extId}/player.html?test`);
    const input = await pp.$('#file');
    await input.uploadFile(path.join(media, 'ac3.mkv'));
    const s = await playing(pp);
    check(s?.helper?.mode?.startsWith('ffmpeg') && s.audio > 0, `a picked AC-3 file switches to the helper and has sound: ${show(s)}`);
    await pp.close();
  }
} finally {
  if (!process.env.KEEP) {
    await browser.close();
    server.close();
    await rm(profile, { recursive: true, force: true });
    await rm(spool, { recursive: true, force: true });
  }
}
check(errors.length === 0, `no page errors${errors.length ? `: ${errors.slice(0, 3).join(' | ')}` : ''}`);
console.log(failed ? `\n${failed} check(s) failed` : '\nall checks passed');
process.exit(failed ? 1 : 0);
