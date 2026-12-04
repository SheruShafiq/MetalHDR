// Draws the app icon and writes MetalHDR.icns, icon.png (README) and icon.svg.
//   node native/screen/icon/make-icon.mjs      (needs Playwright's headless Chromium)
import { execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
const here = path.dirname(fileURLToPath(import.meta.url));
const require = createRequire(path.join(process.env.NODE_PATH || here, 'x.js'));
const { chromium } = require(process.env.NODE_PATH ? path.join(process.env.NODE_PATH, 'playwright') : 'playwright');

// macOS icon shape: 824 px continuous-corner square centred on a 1024 px canvas.
const pts = [];
for (let i = 0; i < 360; i++) {
  const a = (i * Math.PI) / 180, n = 5, c = Math.cos(a), s = Math.sin(a);
  pts.push(`${(512 + 412 * Math.sign(c) * Math.abs(c) ** (2 / n)).toFixed(1)},${(512 + 412 * Math.sign(s) * Math.abs(s) ** (2 / n)).toFixed(1)}`);
}
const shape = `M${pts.join('L')}Z`;
const rays = (color, right) => Array.from({ length: 12 }, (_, i) => i * 30 + 15).filter((d) => (Math.sin((d * Math.PI) / 180) > 0) === right)
  .map((d) => `<rect x="493" y="204" width="38" height="92" rx="19" fill="${color}" transform="rotate(${d} 512 512)"/>`).join('');

const svg = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">
<defs>
  <clipPath id="shape"><path d="${shape}"/></clipPath>
  <clipPath id="L"><rect x="0" y="0" width="512" height="1024"/></clipPath>
  <clipPath id="R"><rect x="512" y="0" width="512" height="1024"/></clipPath>
  <linearGradient id="bg" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#23242c"/><stop offset="1" stop-color="#0c0c11"/></linearGradient>
  <radialGradient id="glow" gradientUnits="userSpaceOnUse" cx="512" cy="512" r="470">
    <stop offset="0" stop-color="#fff3c4"/><stop offset=".36" stop-color="#ffb52e"/><stop offset=".6" stop-color="#ff5a36"/><stop offset=".82" stop-color="#c2257a"/><stop offset="1" stop-color="#4a1d8f"/></radialGradient>
  <radialGradient id="core" gradientUnits="userSpaceOnUse" cx="512" cy="512" r="178"><stop offset="0" stop-color="#fff"/><stop offset=".7" stop-color="#fffbe8"/><stop offset="1" stop-color="#ffe9a3"/></radialGradient>
  <filter id="blur" x="-50%" y="-50%" width="200%" height="200%"><feGaussianBlur stdDeviation="26"/></filter>
</defs>
<g clip-path="url(#shape)">
  <rect width="1024" height="1024" fill="url(#bg)"/>
  <g clip-path="url(#R)">
    <rect width="1024" height="1024" fill="url(#glow)"/>
    <g filter="url(#blur)" opacity=".85"><circle cx="512" cy="512" r="190" fill="#fff0b8"/>${rays('#ffe08a', true)}</g>
    <circle cx="512" cy="512" r="166" fill="url(#core)"/>${rays('#fffaf0', true)}
  </g>
  <g clip-path="url(#L)"><circle cx="512" cy="512" r="166" fill="#83858f"/>${rays('#6b6d77', false)}</g>
  <path d="${shape}" fill="none" stroke="#fff" stroke-opacity=".14" stroke-width="5"/>
</g></svg>`;
fs.writeFileSync(path.join(here, 'icon.svg'), svg);

const b = await chromium.launch();
const set = fs.mkdtempSync(path.join(os.tmpdir(), 'icon-')) + '/MetalHDR.iconset';
fs.mkdirSync(set);
for (const px of [16, 32, 64, 128, 256, 512, 1024]) {
  const p = await b.newPage({ viewport: { width: px, height: px } });
  await p.setContent(`<style>*{margin:0}body{background:transparent}svg{width:${px}px;height:${px}px;display:block}</style>${svg}`);
  const png = await p.screenshot({ omitBackground: true });
  if (px <= 512 && px !== 64) fs.writeFileSync(`${set}/icon_${px}x${px}.png`, png);
  if (px >= 32 && px !== 128 || px === 256) fs.writeFileSync(`${set}/icon_${px / 2}x${px / 2}@2x.png`, png);
  if (px === 512) fs.writeFileSync(path.join(here, 'icon.png'), png);
  await p.close();
}
execFileSync('iconutil', ['-c', 'icns', set, '-o', path.join(here, 'MetalHDR.icns')]);
console.log(fs.readdirSync(set).join(' '));
await b.close();
