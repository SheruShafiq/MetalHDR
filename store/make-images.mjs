// Draws the Chrome Web Store pictures (store/*.png). Run `node tools/package-extension.mjs` first.
// The comparison is real extension output: an original drawing, compressed to 360p video and played back.
import { execFileSync, execSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { createRequire } from 'node:module';
import { createServer } from 'node:http';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const here = path.dirname(fileURLToPath(import.meta.url)), root = path.join(here, '..');
const puppeteer = createRequire(path.join(execSync('npm root -g').toString().trim(), 'noop.js'))('puppeteer');
const tmp = fs.realpathSync(fs.mkdtempSync(path.join(os.tmpdir(), 'store-')));
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const icon = `data:image/png;base64,${fs.readFileSync(path.join(root, 'native/screen/icon/icon.png')).toString('base64')}`;

let seed = 7; const rnd = () => (seed = (seed * 16807) % 2147483647) / 2147483647;
let city = '';
for (const [layer, base, color, lit] of [[0, 660, '#3b2a63', .25], [1, 760, '#231a45', .4], [2, 870, '#110e26', .5]]) {
  for (let x = -20; x < 1940;) {
    const w = 70 + rnd() * 110, h = 130 + rnd() * (layer === 1 ? 420 : 300), y = base - h;
    city += `<rect x="${x}" y="${y}" width="${w}" height="${1080 - y}" fill="${color}"/>`;
    if (rnd() > .6) city += `<path d="M${x + w / 2} ${y}v-70" stroke="${color}" stroke-width="5"/><circle cx="${x + w / 2}" cy="${y - 70}" r="5" fill="#ff5a5a"/>`;
    for (let wy = y + 16; wy < base - 10; wy += 24) for (let wx = x + 12; wx < x + w - 16; wx += 20) if (rnd() < lit) city += `<rect x="${wx}" y="${wy}" width="9" height="13" fill="${['#ffd98a', '#ffb45e', '#8fe3ff', '#fff3d0'][Math.floor(rnd() * 4)]}"/>`;
    x += w + rnd() * 14;
  }
}
const sign = (x, y, t, c) => `<g transform="translate(${x} ${y})"><rect width="${t.length * 34 + 36}" height="74" rx="10" fill="#0b0918" stroke="${c}" stroke-width="5"/><text x="18" y="54" font-family="Helvetica Neue" font-weight="700" font-size="50" fill="${c}">${t}</text></g>`;
const scene = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1920 1080" width="1920" height="1080"><defs><linearGradient id="s" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#1b1147"/><stop offset=".4" stop-color="#8a2d7c"/><stop offset=".62" stop-color="#ff7a45"/><stop offset=".75" stop-color="#ffd07a"/></linearGradient></defs>
<rect width="1920" height="1080" fill="url(#s)"/><circle cx="960" cy="470" r="170" fill="#fff0c0"/>${city}${sign(560, 690, 'RAMEN', '#ff4fa0')}${sign(1070, 640, 'HOTEL', '#4fe0ff')}${sign(1330, 800, 'ARCADE', '#ffe14f')}${sign(200, 800, 'OPEN 24H', '#7dff9a')}</svg>`;

const b0 = await puppeteer.launch({ headless: true });
const shot = async (html, file, w, h, scale = 1) => { const p = await b0.newPage(); await p.setViewport({ width: w, height: h, deviceScaleFactor: scale }); await p.setContent(html); await sleep(200); await p.screenshot({ path: file }); await p.close(); };
await shot(`<style>*{margin:0}svg{display:block}</style>${scene}`, `${tmp}/scene.png`, 1920, 1080);
execFileSync('ffmpeg', ['-v', 'error', '-y', '-loop', '1', '-i', `${tmp}/scene.png`, '-t', '4', '-r', '24', '-vf', 'scale=640:360:flags=lanczos', '-c:v', 'libvpx-vp9', '-b:v', '700k', '-pix_fmt', 'yuv420p', '-color_primaries', 'bt709', '-color_trc', 'bt709', '-colorspace', 'bt709', `${tmp}/v.webm`], { stdio: ['ignore', 'inherit', 'inherit'] });

// Real output: left half original, right half MetalHDR (HDR itself can't be shown in a PNG, so super resolution only).
const ext = path.join(root, 'extension');
const srv = createServer((q, r) => { const v = q.url.includes('.webm'); r.writeHead(200, { 'content-type': v ? 'video/webm' : 'text/html' }); r.end(v ? fs.readFileSync(`${tmp}/v.webm`) : '<style>*{margin:0}body{background:#000}div{position:relative;width:1280px;height:720px}video{position:absolute;width:1280px;height:720px}</style><div><video src="v.webm" muted loop autoplay></video></div>'); });
await new Promise((r) => srv.listen(0, '127.0.0.1', r));
const b = await puppeteer.launch({ headless: true, enableExtensions: [ext], args: ['--enable-unsafe-webgpu', '--autoplay-policy=no-user-gesture-required'] });
const p = await b.newPage(); await p.setViewport({ width: 1280, height: 720 });
await p.goto(`http://127.0.0.1:${srv.address().port}/`); await p.waitForSelector('canvas.metalhdr-canvas'); await sleep(1500);
await p.evaluate(() => window.postMessage({ metalHdrSet: { hdr: false, vsr: 4, upscaler: 'neural', view: 'split', showHud: false } }, '*')); await sleep(4000);
await p.screenshot({ path: `${tmp}/split.png` }); await b.close(); srv.close();

const pack = fs.realpathSync(path.join(root, 'dist/webstore'));
const id = [...createHash('sha256').update(pack).digest('hex').slice(0, 32)].map((c) => String.fromCharCode(97 + parseInt(c, 16))).join('');
const b2 = await puppeteer.launch({ headless: true, enableExtensions: [pack] });
const q = await b2.newPage(); await q.setViewport({ width: 328, height: 640, deviceScaleFactor: 2 });
await q.goto(`chrome-extension://${id}/popup.html`); await sleep(500); await q.screenshot({ path: `${tmp}/popup.png` }); await b2.close();

const img = (f) => `data:image/png;base64,${fs.readFileSync(`${tmp}/${f}`).toString('base64')}`;
const css = `<style>*{margin:0;box-sizing:border-box}body{font-family:-apple-system,system-ui;color:#fff;background:#101015}</style>`;
await shot(`${css}<style>img{display:block}header{height:80px;display:flex;align-items:center;justify-content:space-between;padding:0 32px;font-size:24px;font-weight:600}header span{opacity:.75}header b{font-weight:700}</style><header><span>Original 360p video</span><b>With MetalHDR super resolution</b></header><img src="${img('split.png')}" width="1280" height="720">`, `${here}/screenshot-1-super-resolution.png`, 1280, 800);
await shot(`${css}<style>body{display:flex;width:1280px;height:800px;align-items:center;justify-content:center;gap:100px;background:linear-gradient(120deg,#15151c 45%,#6b1f6b 80%,#ff7a45)}h1{font-size:54px;line-height:1.1;letter-spacing:-1px;margin:26px 0 18px}p{font-size:23px;line-height:1.45;opacity:.85}div{width:520px}.pop{border-radius:14px;box-shadow:0 24px 70px #0009}</style><div><img src="${icon}" width="110"><h1>HDR and sharper video on YouTube</h1><p>Set the brightness, contrast and colour to suit your screen. Press Alt+Shift+H to compare with the original.</p></div><img class="pop" src="${img('popup.png')}" width="328">`, `${here}/screenshot-2-settings.png`, 1280, 800);
await shot(`${css}<style>body{width:440px;height:280px;display:flex;flex-direction:column;align-items:center;justify-content:center;background:linear-gradient(120deg,#15151c 40%,#6b1f6b 78%,#ff7a45)}h1{font-size:38px;letter-spacing:-.5px}p{font-size:17px;opacity:.9;margin-top:4px}</style><img src="${icon}" width="130"><h1>MetalHDR</h1><p>HDR and sharper video on your Mac</p>`, `${here}/promo-440x280.png`, 440, 280);
await b0.close();
for (const f of fs.readdirSync(here).filter((f) => f.endsWith('.png'))) execFileSync('magick', [path.join(here, f), '-alpha', 'off', '-strip', `PNG24:${path.join(here, f)}`]);
fs.rmSync(tmp, { recursive: true });
