// Checks the packed extensions (node tools/package-extension.mjs first) in headless
// Chrome: a made-up page on https://www.youtube.com plays a test video, and the
// popup and player open without errors. Nothing is fetched from YouTube.
import { execSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const here = path.dirname(fileURLToPath(import.meta.url));
const puppeteer = createRequire(path.join(execSync('npm root -g').toString().trim(), 'noop.js'))('puppeteer');
let failed = 0;
const check = (ok, msg) => { console.log(`${ok ? 'PASS' : 'FAIL'}  ${msg}`); if (!ok) failed++; };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

for (const name of ['MetalHDR-extension', 'webstore']) {
  const dir = fs.realpathSync(path.join(here, '../dist', name));
  const id = [...createHash('sha256').update(dir).digest('hex').slice(0, 32)].map((c) => String.fromCharCode(97 + parseInt(c, 16))).join('');
  const b = await puppeteer.launch({ headless: true, enableExtensions: [dir], args: ['--enable-unsafe-webgpu', '--autoplay-policy=no-user-gesture-required'] });
  const errors = [];
  const watch = (p) => { p.on('pageerror', (e) => errors.push(String(e))); p.on('console', (m) => { if (m.type() === 'error' && !/favicon|Failed to load resource/.test(m.text())) errors.push(m.text()); }); };
  const p = await b.newPage(); watch(p);
  await p.setViewport({ width: 1000, height: 660, deviceScaleFactor: 2 });
  await p.setRequestInterception(true);
  p.on('request', (r) => {
    const u = new URL(r.url());
    if (u.protocol === 'chrome-extension:' || u.protocol === 'blob:' || u.protocol === 'data:') return r.continue();
    const f = path.join(here, u.pathname === '/watch' ? 'index.html' : u.pathname);
    if (u.hostname !== 'www.youtube.com' || !fs.existsSync(f)) return r.respond({ status: 404 });
    r.respond({ status: 200, contentType: f.endsWith('.webm') ? 'video/webm' : 'text/html', body: fs.readFileSync(f) });
  });
  await p.goto('https://www.youtube.com/watch?src=lowres.webm');
  await p.waitForSelector('canvas.metalhdr-canvas', { timeout: 10000 }).catch(() => {});
  await sleep(3000);
  const s = await p.evaluate(() => { const c = document.querySelector('canvas.metalhdr-canvas'), h = document.querySelector('.metalhdr-hud'); return { on: c && getComputedStyle(c).display !== 'none' && getComputedStyle(document.querySelector('video')).opacity === '0', w: c?.width, hud: !!h && getComputedStyle(h).display !== 'none' && !!h.textContent }; });
  check(s.on, `${name}: processes a video on youtube.com (${s.w} px wide)`);
  check(!s.hud, `${name}: no stats overlay by default`);
  const pop = await b.newPage(); watch(pop);
  await pop.goto(`chrome-extension://${id}/popup.html`); await sleep(500);
  const text = await pop.evaluate(() => document.body.innerText);
  check(/Peak brightness/.test(text) && (name !== 'webstore' || !/Helper|install\.sh/.test(text)), `${name}: popup opens${name === 'webstore' ? ' and mentions no Helper' : ''}`);
  const pl = await b.newPage(); watch(pl);
  await pl.goto(`chrome-extension://${id}/player.html`); await sleep(800);
  check(errors.length === 0, `${name}: no errors${errors.length ? ': ' + errors.slice(0, 3).join(' | ') : ''}`);
  await b.close();
}
process.exit(failed ? 1 : 0);
