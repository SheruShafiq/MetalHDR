// Neural runner test: WebGPU output vs CPU reference, plus timing.
// Usage: node test/nn.mjs [--bench]
import { createServer } from 'node:http';
import { readFile } from 'node:fs/promises';
import { execSync } from 'node:child_process';
import { createRequire } from 'node:module';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const require = createRequire(path.join(execSync('npm root -g').toString().trim(), 'noop.js'));
const puppeteer = require('puppeteer');
const types = { '.html': 'text/html', '.js': 'text/javascript', '.json': 'application/json' };
const server = createServer(async (req, res) => {
  try {
    const p = path.join(root, decodeURIComponent(new URL(req.url, 'http://x').pathname));
    if (!p.startsWith(root)) throw new Error('outside');
    const body = await readFile(p);
    res.writeHead(200, { 'content-type': types[path.extname(p)] || 'application/octet-stream' });
    res.end(body);
  } catch { res.writeHead(404); res.end(); }
});
await new Promise((r) => server.listen(0, '127.0.0.1', r));
const browser = await puppeteer.launch({ headless: true, args: ['--enable-unsafe-webgpu'] });
let failed = 0;
const check = (ok, msg) => { console.log(`${ok ? 'PASS' : 'FAIL'}  ${msg}`); if (!ok) failed++; };
try {
  const page = await browser.newPage();
  page.on('pageerror', (e) => console.log('pageerror', e.message));
  await page.goto(`http://127.0.0.1:${server.address().port}/test/nn.html`);
  const benchCfg = process.argv.includes('--bench') ? [
    [[1, 16, 16, 16, 4], 1280, 720], [[1, 16, 16, 16, 16, 16, 4], 1280, 720],
    [[1, 16, 16, 16, 4], 1920, 1080], [[1, 16, 16, 16, 16, 16, 4], 1920, 1080], [[1, 32, 32, 32, 4], 1280, 720],
  ] : [];
  const models = ['artcnn_c4f16', 'artcnn_c4f16_dn', 'artcnn_c4f16_ds'].map((n) => `/extension/models/${n}.json`);
  const r = await page.evaluate((b, m) => window.runNnTests(b, m), benchCfg, models);
  for (const k of Object.keys(r).filter((k) => /^f(16|32) /.test(k))) {
    const x = r[k];
    // f16 math: ~3 significant digits, so allow more error (still far below 1 code value = 3.9e-3 for f32).
    check(x.maxErr < (k.startsWith('f16') ? 1.5e-2 : 4e-3) && x.meanDelta > 5 * x.meanErr, `${k}: GPU matches CPU (max err ${x.maxErr.toExponential(2)}, mean ${x.meanErr.toExponential(2)}; network changes pixels by ${x.meanDelta.toExponential(2)} on average)`);
  }
  check(r.errors.length === 0, `no WebGPU errors${r.errors.length ? `: ${r.errors.slice(0, 2).join(' | ')}` : ''}`);
  for (const b of r.bench) console.log(`  bench ${b.widths.padEnd(22)} ${b.w}x${b.h}: ${b.ms.toFixed(2)} ms  (${b.gmacs.toFixed(1)} GMAC, ${(b.gmacs * 2 / b.ms).toFixed(1)} TFLOP/s)`);
  console.log(`  adapter features: ${r.features.join(', ')}`);
} finally { await browser.close(); server.close(); }
console.log(failed ? `\n${failed} check(s) failed` : '\nall checks passed');
process.exit(failed ? 1 : 0);
