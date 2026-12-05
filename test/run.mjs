// Headless tests for the MetalHDR extension.
// Loads the unpacked extension into Chrome for Testing (headless), serves the
// local test page, and checks attachment/alignment, VSR upscaling, the HDR
// curve (by reading back the real fp16 canvas values from the GPU), and that
// HDR sources are passed through untouched.
//
// Usage: node test/run.mjs
import { createServer } from 'node:http';
import { readFile, mkdir } from 'node:fs/promises';
import { execSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { createHash } from 'node:crypto';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const extDir = path.resolve(here, '../extension');
const outDir = path.join(here, 'out');
await mkdir(outDir, { recursive: true });

const require = createRequire(path.join(execSync('npm root -g').toString().trim(), 'noop.js'));
const puppeteer = require('puppeteer');

const types = { '.html': 'text/html', '.webm': 'video/webm', '.mp4': 'video/mp4' };
const server = createServer(async (req, res) => {
  try {
    const p = path.join(here, decodeURIComponent(new URL(req.url, 'http://x').pathname));
    const body = await readFile(p.endsWith('/') ? path.join(p, 'index.html') : p);
    // CORS so the extension's player page (chrome-extension:// origin) can read frames.
    res.writeHead(200, { 'content-type': types[path.extname(p)] || 'application/octet-stream', 'access-control-allow-origin': '*' });
    res.end(body);
  } catch { res.writeHead(404); res.end(); }
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const origin = `http://127.0.0.1:${server.address().port}`;
const base = `${origin}/index.html`;
// Chrome derives an unpacked extension's id from its path.
const extId = [...createHash('sha256').update(extDir).digest('hex').slice(0, 32)].map((c) => String.fromCharCode(97 + parseInt(c, 16))).join('');

const browser = await puppeteer.launch({
  headless: true,
  enableExtensions: [extDir],
  args: ['--enable-unsafe-webgpu', '--autoplay-policy=no-user-gesture-required', '--window-size=1100,700'],
});

let failed = 0;
const check = (ok, msg) => { console.log(`${ok ? 'PASS' : 'FAIL'}  ${msg}`); if (!ok) failed++; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const gpuErrors = [];

async function openPage(src, dpr = 2, url = `${base}?src=${src}`) {
  const page = await browser.newPage();
  await page.setViewport({ width: 1000, height: 660, deviceScaleFactor: dpr });
  page.on('console', (m) => {
    const t = m.text();
    if (/GPU error|WGSL|pipeline|Error/i.test(t) && t.includes('MetalHDR')) gpuErrors.push(t);
  });
  page.on('pageerror', (e) => gpuErrors.push(String(e)));
  await page.goto(url);
  await page.waitForSelector('canvas.metalhdr-canvas', { timeout: 10000 });
  await sleep(2500);
  return page;
}
const set = async (page, s) => { await page.evaluate((s) => window.postMessage({ metalHdrSet: s }, '*'), s); await sleep(500); };
const hud = (page) => page.evaluate(() => document.querySelector('.metalhdr-hud')?.textContent || '');
// Neural models load and compile in the background on first use.
const waitHud = async (page, re, ms = 8000) => {
  const t0 = Date.now();
  let h = '';
  while (Date.now() - t0 < ms) { h = await hud(page); if (re.test(h)) return h; await sleep(200); }
  return h;
};
const pauseAt = (page, t) => page.evaluate(async (t) => {
  const v = document.querySelector('video'); v.pause(); v.currentTime = t;
  await new Promise((r) => v.addEventListener('seeked', r, { once: true }));
}, t);
const readback = (page, points = []) => page.evaluate((points) => new Promise((resolve) => {
  const on = (e) => { if (e.data?.metalHdrReadbackResult) { window.removeEventListener('message', on); resolve(e.data.metalHdrReadbackResult); } };
  window.addEventListener('message', on);
  window.postMessage({ metalHdrReadback: { points } }, '*');
}), points);
const clip = { x: 20, y: 50, width: 960, height: 540 };
const shot = async (page, name) => { const f = path.join(outDir, `${name}.png`); await page.screenshot({ path: f, clip }); return f; };
const magick = (args) => execSync(`magick ${args}`, { stdio: 'pipe' }).toString().trim();
const rmse = (a, b) => {
  try { execSync(`magick compare -metric RMSE "${a}" "${b}" null:`, { stdio: 'pipe' }); return 0; }
  catch (e) { return Number(/\(([\d.e-]+)\)/.exec(e.stderr.toString())?.[1] ?? 1); }
};
// Detail measure: std-dev of the Laplacian (higher = more fine detail/edges).
const detail = (f) => Number(magick(`"${f}" -colorspace Gray -morphology Convolve Laplacian:0 -format "%[fx:standard_deviation]" info:`));

// Load the extension's settings.js (defaults + curve math) to compute expected values.
const sandbox = {};
(await import('node:vm')).runInNewContext(`${await readFile(path.join(extDir, 'settings.js'), 'utf8')}
  this.D = METALHDR_DEFAULTS; this.curve = metalHdrLook; this.sdrWhite = metalHdrSdrWhiteNits;`, sandbox);
// Test baseline: SDR white exactly 200 nits, the newer 'pop' effects off (tested separately).
const DEFAULTS = { ...sandbox.D, vsr: 4, display: 'custom', customSdrMax: 200, brightness: 100, wideColor: 0, specularPop: 0 };
// Expected EDR output for a neutral grey of linear light y in a frame of mean brightness
// 'area', mirroring look() in shaders.js (neutral, so no colour steps).
const bt709 = (v) => (v < 0.081 ? v / 4.5 : Math.pow((v + 0.099) / 1.099, 1 / 0.45));
const smooth = (a, b, x) => { const t = Math.min(Math.max((x - a) / (b - a), 0), 1); return t * t * (3 - 2 * t); };
const expectLook = (s, y0, area) => {
  const c = sandbox.curve({ ...DEFAULTS, ...s }), m = 0.2140411;
  let y = Math.min(Math.max(y0, 0), 1);
  y = y < m ? m * Math.pow(Math.max(y - c.black, 0) / (m - c.black), c.gamma) : 1 - (1 - m) * Math.pow((1 - y) / (1 - m), c.gamma);
  const yt = y * (y * y / (y * y + c.toe * c.toe));
  const boost = Math.max(c.peak - c.paperWhite, 0) * (1 - c.areaLimit * smooth(0.25, 0.8, area));
  return Math.min(c.paperWhite * yt + boost * Math.pow(y, c.pRel), c.peak);
};

try {
  // ------------------------------------------------ brightness slider -> SDR white
  console.log('\n# Mac brightness slider -> SDR white nits');
  const sw = (display, brightness) => sandbox.sdrWhite({ ...sandbox.D, display, brightness });
  const curveOk = [0, 10, 25, 50, 75, 90, 100].map((b) => sw('xdr', b)).every((v, i, a) => i === 0 || v > a[i - 1]);
  console.log(`  XDR: 0% ${sw('xdr', 0).toFixed(0)}  25% ${sw('xdr', 25).toFixed(0)}  50% ${sw('xdr', 50).toFixed(0)}  75% ${sw('xdr', 75).toFixed(0)}  100% ${sw('xdr', 100).toFixed(0)} nits`);
  check(Math.abs(sw('xdr', 100) - 600) < 0.01 && Math.abs(sw('xdr2021', 100) - 500) < 0.01, '100% = measured/spec SDR max (XDR 600, 2021 XDR 500)');
  check(curveOk && sw('xdr', 0) < 5, 'brightness curve is monotonic from ~2 nits');
  check(Math.abs(sandbox.sdrWhite({ ...sandbox.D, display: 'custom', customSdrMax: 750, brightness: 100 }) - 750) < 0.01, 'custom display max is honoured');

  // ------------------------------------------------ 640x360 source, 3x upscale
  console.log('\n# low-res source (640x360 shown at 1920x1080)');
  let page = await openPage('lowres.webm');
  await set(page, DEFAULTS);
  await sleep(1500);
  const info = await page.evaluate(() => {
    const c = document.querySelector('canvas.metalhdr-canvas');
    const v = document.querySelector('video');
    const cr = c.getBoundingClientRect(), vr = v.getBoundingClientRect();
    return { gpu: !!navigator.gpu, display: c.style.display, opacity: getComputedStyle(v).opacity,
      rel: { left: cr.left - vr.left, top: cr.top - vr.top, width: cr.width, height: cr.height }, backing: [c.width, c.height] };
  });
  let h = await hud(page);
  console.log(h.split('\n').map((l) => `  | ${l}`).join('\n'));
  check(info.gpu, 'WebGPU available');
  check(info.display === 'block' && info.opacity === '0', 'canvas shown, original hidden');
  check(Math.abs(info.rel.top - 30) < 1 && Math.abs(info.rel.width - 960) < 1 && Math.abs(info.rel.height - 540) < 1, `canvas matches letterboxed picture ${JSON.stringify(info.rel)}`);
  check(info.backing[0] === 1920 && info.backing[1] === 1080, `backing store at device pixels (${info.backing})`);
  check(/upscaling 3\.00x/.test(h), 'VSR reports 3x upscaling');
  // Each level's network becomes active once loaded (and stays loaded for the shots below).
  const want = { 1: 'ArtCNN C4F16\\)', 3: 'ArtCNN C4F16_DN', 4: 'ArtCNN C4F16_DS' };
  for (const lv of [1, 3, 4]) {
    await set(page, { vsr: lv });
    const hl = (await waitHud(page, new RegExp(`neural \\(${want[lv]}`))).split('\n')[1];
    check(new RegExp(`neural \\(${want[lv]}`).test(hl), `VSR ${lv}: neural upscaler active (${hl})`);
  }
  await set(page, { upscaler: 'classic' });
  check(/classic upscaling/.test(await hud(page)), 'Upscaler: classic switches back to EASU');
  await set(page, { upscaler: 'neural' });
  check(/canvas extended: yes/.test(h), 'canvas accepted toneMapping: extended');
  // Headless presentation is erratic (0-5 misses between identical runs), so allow up to 10%.
  const missed = Number(/missed (\d+)/.exec(h)?.[1] ?? -1);
  const decoded = Number(/chrome dropped \d+\/(\d+)/.exec(h)?.[1] ?? 0);
  check(missed >= 0 && missed <= Math.max(2, decoded * 0.1), `kept up with presented frames (missed ${missed} of ${decoded})`);

  await pauseAt(page, 2.0);
  await set(page, { enabled: false, showHud: false });
  const fOrig = await shot(page, 'original');
  await set(page, { enabled: true, hdr: false, deband: false, vsr: 0 });
  const fPlain = await shot(page, 'plain');
  await set(page, { vsr: 4 });
  const fVsr4 = await shot(page, 'vsr4');
  await set(page, { vsr: 1 });
  const fVsr1 = await shot(page, 'vsr1');
  await set(page, { vsr: 4, upscaler: 'classic' });
  const fClassic4 = await shot(page, 'vsr4-classic');
  await set(page, { vsr: 1 });
  const fClassic1 = await shot(page, 'vsr1-classic');
  await set(page, { upscaler: 'neural' });
  const dOrig = detail(fOrig), dPlain = detail(fPlain), dV1 = detail(fVsr1), dV4 = detail(fVsr4), dC1 = detail(fClassic1), dC4 = detail(fClassic4);
  console.log(`  detail: original ${dOrig.toFixed(4)}  plain-bilinear ${dPlain.toFixed(4)}  neural vsr1 ${dV1.toFixed(4)} vsr4 ${dV4.toFixed(4)}  classic vsr1 ${dC1.toFixed(4)} vsr4 ${dC4.toFixed(4)}`);
  console.log(`  RMSE original-vs-plain ${rmse(fOrig, fPlain).toFixed(4)}  plain-vs-vsr4 ${rmse(fPlain, fVsr4).toFixed(4)}  plain-vs-classic4 ${rmse(fPlain, fClassic4).toFixed(4)}`);
  check(rmse(fOrig, fPlain) < 0.03, 'no-processing path matches the browser\'s own rendering');
  check(dV4 > dPlain * 1.1 && dV1 > dPlain * 1.1, 'neural VSR output has more detail than bilinear');
  check(dC4 > dPlain * 1.1 && dC4 >= dC1, 'classic VSR 4 output has more detail than bilinear and VSR 1');
  check(rmse(fPlain, fVsr4) < 0.08 && rmse(fPlain, fClassic4) < 0.08, 'VSR output stays close to the source (no artifacts/garbage)');

  // HDR on real content: read back real fp16 values. (SDR white 200 nits, so 800 nits = 4x.)
  await set(page, { vsr: 4, hdr: false });
  const rbSdr = await readback(page);
  await set(page, { hdr: true, peakNits: 800 });
  const rb4 = await readback(page);
  await set(page, { contrast: 40 });
  const rbCon = await readback(page);
  await set(page, { contrast: 0, colorfulHighlights: 100 });
  const rbCol = await readback(page);
  await set(page, { colorfulHighlights: DEFAULTS.colorfulHighlights });
  console.log(`  readback max/mean linear: sdr ${rbSdr.maxLin.toFixed(3)}/${rbSdr.meanLuma.toFixed(3)}  800nits ${rb4.maxLin.toFixed(3)}/${rb4.meanLuma.toFixed(3)}  contrast+40 ${rbCon.meanLuma.toFixed(3)}  colorful100 ${rbCol.meanLuma.toFixed(3)}`);
  check(rbSdr.maxLin <= 1.01, `HDR off stays within SDR (max ${rbSdr.maxLin.toFixed(3)})`);
  check(rb4.maxLin > 2.5 && rb4.maxLin <= 4.05, `800 nits on 200-nit SDR white: highlights reach EDR, capped at 4x (max ${rb4.maxLin.toFixed(3)})`);
  check(rb4.meanLuma > rbSdr.meanLuma, 'HDR raises average brightness');
  // Contrast pivots around the fixed middle grey (darks down, brights up), so only require a change.
  check(Math.abs(rbCon.meanLuma - rb4.meanLuma) > 0.01, 'contrast changes the image');
  check(rbCol.meanLuma > rb4.meanLuma, 'colorful highlights boosts saturated areas');

  // Split view + EDR test render without errors.
  await set(page, { view: 'split' });
  await shot(page, 'split');
  await set(page, { view: 'edr-test' });
  const rbEdr = await readback(page, [[0.95, 0.1], [0.95, 0.9]]);
  check(rbEdr.points[1][0] > 15, `EDR test patch writes 16x SDR white (${rbEdr.points[1][0].toFixed(2)})`);
  await set(page, DEFAULTS);
  await shot(page, 'hdr-default');
  await page.close();

  // ------------------------------------------------ exact nits mapping on flat grey/white
  console.log('\n# grey (50% signal) / white halves: exact nits mapping of the shared look');
  page = await openPage('greywhite.webm');
  await set(page, { ...DEFAULTS, showHud: false });
  await pauseAt(page, 1.0);
  const pts = [[0.25, 0.5], [0.75, 0.5]];
  const cases = [
    { name: 'defaults (1600 nits, mid grey 130, SDR white 200)', s: {} },
    { name: 'mid grey 100', s: { midGreyNits: 100 } },
    { name: 'peak 400', s: { peakNits: 400 } },
    { name: 'contrast +25', s: { contrast: 25 } },
    { name: 'SDR white 400', s: { customSdrMax: 400 } },
    { name: 'Mac brightness 100% on MacBook Pro XDR (SDR white 600)', s: { display: 'xdr', brightness: 100 } },
    { name: 'Mac brightness 60% on MacBook Pro XDR', s: { display: 'xdr', brightness: 60 } },
    { name: 'shipping defaults incl. wide color + specular pop', s: { wideColor: sandbox.D.wideColor, specularPop: sandbox.D.specularPop } },
    { name: 'wide color 100 + specular pop 100 leave flat neutrals alone', s: { wideColor: 100, specularPop: 100 } },
  ];
  for (const { name, s } of cases) {
    await set(page, { ...DEFAULTS, showHud: false, ...s });
    const rb = await readback(page, pts);
    const [grey, white] = rb.points.map((p) => p[1]);
    // Half grey, half white: the frame's mean brightness sets how much boost white gets.
    const area = (bt709(127 / 255) + 1) / 2;
    const lo = expectLook(s, bt709(126 / 255), area) * 0.97, hi = expectLook(s, bt709(128 / 255), area) * 1.03, wantWhite = expectLook(s, 1, area);
    const c = sandbox.curve({ ...DEFAULTS, ...s });
    const greyNits = grey * c.sdrWhite, whiteNits = white * c.sdrWhite;
    check(grey >= lo && grey <= hi && Math.abs(white - wantWhite) / wantWhite < 0.04,
      `${name}: grey ${greyNits.toFixed(1)} nits (want ${(lo / 0.97 * c.sdrWhite).toFixed(1)}), white ${whiteNits.toFixed(0)} nits (want ${(wantWhite * c.sdrWhite).toFixed(0)})`);
  }
  await set(page, { ...DEFAULTS, hdr: false, showHud: false });
  const rbOff = await readback(page, pts);
  // Chrome shows a BT.709 50% signal as linear ~0.26 (BT.709 inverse OETF); HDR off must match that.
  check(Math.abs(rbOff.points[1][1] - 1) < 0.01 && rbOff.points[0][1] > 0.245 && rbOff.points[0][1] < 0.27,
    `HDR off: white = SDR white (${rbOff.points[1][1].toFixed(3)}), grey matches Chrome's own rendering (${rbOff.points[0][1].toFixed(3)})`);
  await page.close();

  // ------------------------------------------------ specular pop
  console.log('\n# specular pop: small bright dots vs a large bright box of the same grey');
  page = await openPage('specular.webm');
  await set(page, { ...DEFAULTS, showHud: false });
  await pauseAt(page, 1.0);
  const spPts = [[160 / 640, 180 / 360], [404 / 640, 104 / 360], [20 / 640, 20 / 360]]; // box, dot, background
  const spOff = await readback(page, spPts);
  await set(page, { ...DEFAULTS, showHud: false, specularPop: 100 });
  const spOn = await readback(page, spPts);
  const [boxOff, dotOff, bgOff] = spOff.points.map((p) => p[1]);
  const [boxOn, dotOn, bgOn] = spOn.points.map((p) => p[1]);
  console.log(`  box ${boxOff.toFixed(3)} -> ${boxOn.toFixed(3)}   dot ${dotOff.toFixed(3)} -> ${dotOn.toFixed(3)}   bg ${bgOff.toFixed(4)} -> ${bgOn.toFixed(4)}`);
  check(Math.abs(dotOff - boxOff) / boxOff < 0.05, 'without pop, dot and box are the same brightness');
  check(dotOn > boxOn * 1.5, `with pop, the small dot goes brighter than the large box (${(dotOn / boxOn).toFixed(2)}x)`);
  check(Math.abs(boxOn - boxOff) / boxOff < 0.03 && Math.abs(bgOn - bgOff) < 0.002, 'large bright areas and background are left alone');
  await shot(page, 'specular-pop');
  await page.close();

  // ------------------------------------------------ wide color
  console.log('\n# wide color: saturated red vs skin tone');
  page = await openPage('colors.webm');
  await set(page, { ...DEFAULTS, showHud: false });
  await pauseAt(page, 1.0);
  const wcPts = [[0.25, 0.5], [0.75, 0.5]];
  const wcOff = await readback(page, wcPts);
  await set(page, { ...DEFAULTS, showHud: false, wideColor: 100 });
  const wcOn = await readback(page, wcPts);
  const fmt3 = (p) => p.map((x) => x.toFixed(3)).join(',');
  console.log(`  red  ${fmt3(wcOff.points[0])} -> ${fmt3(wcOn.points[0])}   skin ${fmt3(wcOff.points[1])} -> ${fmt3(wcOn.points[1])}  (linear P3)`);
  const gr = (p) => p[1] / p[0];
  check(gr(wcOn.points[0]) < gr(wcOff.points[0]) * 0.8, `red gets more saturated, toward the P3 primary (green/red ${gr(wcOff.points[0]).toFixed(3)} -> ${gr(wcOn.points[0]).toFixed(3)})`);
  const skinDelta = Math.max(...wcOn.points[1].map((v, i) => Math.abs(v - wcOff.points[1][i]) / Math.max(wcOff.points[1][i], 1e-3)));
  check(skinDelta < 0.03, `skin tone protected (max change ${(skinDelta * 100).toFixed(1)}%)`);
  await page.close();

  // ------------------------------------------------ VSR auto
  console.log('\n# VSR auto');
  page = await openPage('lowres.webm');
  await set(page, { ...DEFAULTS, vsr: -1 });
  await sleep(800);
  check(/VSR auto->4  .*upscaling/.test(await hud(page)), 'auto picks level 4 for 360p');
  await page.close();
  page = await openPage('test.webm', 1);
  await set(page, { ...DEFAULTS, vsr: -1 });
  await sleep(800);
  h = await hud(page);
  check(/VSR auto->3  cleanup only/.test(h), `auto picks level 3 for 720p, cleanup only when not enlarged (${h.split('\n')[1]})`);
  await page.close();

  // ------------------------------------------------ HDR (PQ) source: bypass
  console.log('\n# PQ HDR source');
  page = await openPage('hdr-pq.webm');
  await sleep(1000);
  h = await hud(page);
  const st = await page.evaluate(() => ({ canvas: document.querySelector('canvas.metalhdr-canvas').style.display, opacity: getComputedStyle(document.querySelector('video')).opacity }));
  console.log(h.split('\n').slice(0, 1).map((l) => `  | ${l}`).join('\n'));
  check(/HDR source \(pq\): bypass/.test(h), 'PQ source detected');
  check(st.canvas === 'none' && st.opacity === '1', `PQ source left to Chrome's native HDR path (${JSON.stringify(st)})`);
  await page.close();

  // ------------------------------------------------ any site, not just YouTube
  console.log('\n# Other sites: plain, shadow-DOM, small and cross-origin videos');
  page = await openPage(null, 2, `${origin}/sites.html`);
  await set(page, { ...DEFAULTS });
  await sleep(3500);   // shadow roots are searched every few seconds
  const sites = await page.evaluate(() => {
    const st = (v) => {
      const c = v.nextElementSibling?.matches?.('canvas.metalhdr-canvas') ? v.nextElementSibling : null;
      return { canvas: c ? c.style.display : 'none', opacity: getComputedStyle(v).opacity, w: c?.width };
    };
    return {
      plain: st(document.getElementById('plain')),
      shadow: st(document.getElementById('sp').shadowRoot.querySelector('video')),
      small: st(document.getElementById('small')),
      xorigin: st(document.getElementById('xorigin')),
    };
  });
  check(sites.plain.canvas === 'block' && sites.plain.opacity === '0', `plain <video> on any page is processed (${JSON.stringify(sites.plain)})`);
  check(sites.shadow.canvas === 'block' && sites.shadow.opacity === '0', `video inside a shadow root is processed and hidden (${JSON.stringify(sites.shadow)})`);
  check(sites.small.canvas === 'none' && sites.small.opacity === '1', `small preview video is left alone (${JSON.stringify(sites.small)})`);
  check(sites.xorigin.canvas === 'none' && sites.xorigin.opacity === '1', `cross-origin video without CORS stays visible, untouched (${JSON.stringify(sites.xorigin)})`);
  await page.screenshot({ path: path.join(outDir, 'sites.png') });
  await page.close();
  // The cross-origin video's SecurityError is expected, not a GPU error.
  for (let i = gpuErrors.length - 1; i >= 0; i--) if (/SecurityError|cannot import video frame/.test(gpuErrors[i])) gpuErrors.splice(i, 1);

  // ------------------------------------------------ local-file player page
  console.log('\n# MetalHDR Player (extension page)');
  page = await openPage(null, 2, `chrome-extension://${extId}/player.html?test&src=${encodeURIComponent(`${origin}/lowres.webm`)}`);
  await set(page, { ...DEFAULTS });
  await sleep(800);
  h = await hud(page);
  const pl = await page.evaluate(() => {
    const c = document.querySelector('canvas.metalhdr-canvas'), v = document.querySelector('video');
    const b = document.getElementById('play').getBoundingClientRect();
    return { display: c.style.display, opacity: getComputedStyle(v).opacity, backing: [c.width, c.height],
      topEl: document.elementFromPoint(b.x + b.width / 2, b.y + b.height / 2)?.closest('button')?.id };
  });
  check(pl.display === 'block' && pl.opacity === '0', 'player: canvas over the video');
  check(/upscaling 3\.13x/.test(h), `player: VSR upscaling (${h.split('\n')[1]})`);
  check(pl.topEl === 'play', 'player: controls stay clickable above the HDR canvas');
  const rbPl = await readback(page);
  check(rbPl.maxLin > 2.5, `player: HDR reaches EDR (max ${rbPl.maxLin.toFixed(2)})`);
  await (await page.$('#file')).uploadFile(path.join(here, 'sample.srt'));
  await page.evaluate(() => { const v = document.querySelector('video'); v.currentTime = 1.5; v.play(); });
  await sleep(1200);
  const subText = await page.evaluate(() => document.getElementById('subs').textContent);
  check(subText.includes('Hello HDR'), `player: .srt subtitles drawn above the canvas ("${subText}")`);
  await set(page, { showHud: false });
  await page.mouse.move(500, 400);
  await sleep(300);
  await page.screenshot({ path: path.join(outDir, 'player.png') });
  await page.close();

  check(gpuErrors.length === 0, `no GPU/shader errors${gpuErrors.length ? `: ${gpuErrors.slice(0, 3).join(' | ')}` : ''}`);
  console.log(`\n  screenshots in ${outDir}`);
} finally {
  await browser.close();
  server.close();
}
console.log(failed ? `\n${failed} check(s) failed` : '\nall checks passed');
process.exit(failed ? 1 : 0);
