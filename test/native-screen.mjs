// Tests for system-wide HDR (native/screen, /Applications/MetalHDR.app).
//
//   node test/native-screen.mjs            headless: the GPU pipeline on synthetic captures
//                                          (curve, per-app mask, rounded corners, HDR pass-through)
//   node test/native-screen.mjs --live [bundle-id]
//       with a debug build of MetalHDR running (METALHDR_DEBUG=1 native/install.sh)
//       and Screen Recording allowed:
//       turns HDR on for an app with a window on screen (default: the frontmost app),
//       takes an HDR screenshot and checks that app's pixels went above SDR white,
//       then puts the setting back.
import { execFileSync } from 'node:child_process';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const root = path.resolve(here, '..');
let failed = 0;
const check = (ok, msg) => { console.log(`${ok ? 'PASS' : 'FAIL'}  ${msg}`); if (!ok) failed++; };

const live = process.argv.includes('--live');
if (!live) {
  console.log('Building…');
  const app = execFileSync(path.join(root, 'native/screen/build.sh'), { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }).trim().split('\n').pop();
  const bin = path.join(app, 'Contents/MacOS/MetalHDR');
  let out;
  try { out = execFileSync(bin, ['--self-test'], { encoding: 'utf8' }); } catch (e) { out = e.stdout; }
  const r = JSON.parse(out);
  for (const c of r.checks) check(c.ok, c.check + (c.ok ? '' : `: ${c.detail}`));
  const t = r.timing;
  console.log(`      full pipeline at ${t.size?.join('x')}: ${t.gpuMsMedian} ms GPU per frame (${(1000 / t.refreshHz).toFixed(1)} ms per frame at ${t.refreshHz} Hz); window list ${t.windowListMs} ms`);
  check(t.gpuMsMedian < 1000 / t.refreshHz / 2, 'fits in half a frame');
} else {
  const bin = '/Applications/MetalHDR.app/Contents/MacOS/MetalHDR';
  const ctl = (o) => JSON.parse(execFileSync(bin, ['--ctl', JSON.stringify(o)], { encoding: 'utf8' }));
  const st = ctl({ cmd: 'status' });
  check(st.ok && st.status.permission, `MetalHDR running with Screen Recording permission (${JSON.stringify(st.status.permission)})`);
  const bundleArg = process.argv[process.argv.indexOf('--live') + 1];
  const bundle = bundleArg && !bundleArg.startsWith('-') ? bundleArg
    : execFileSync('osascript', ['-e', 'id of app (path to frontmost application as text)'], { encoding: 'utf8' }).trim();
  const had = st.status.appsSet.includes(bundle), was = st.status.appsOn.includes(bundle);
  ctl({ cmd: 'enable', bundle, on: false });   // a clean "before", even if HDR is on by default
  const off = ctl({ cmd: 'snapshot', path: path.join(here, 'out', 'screen-off.exr') });
  ctl({ cmd: 'enable', bundle, on: true });
  await new Promise((r) => setTimeout(r, 1500));
  const s2 = ctl({ cmd: 'status' });
  check(s2.status.running, `capture running for ${bundle}: ${JSON.stringify(s2.status.displays)}`);
  const on = ctl({ cmd: 'snapshot', path: path.join(here, 'out', 'screen-on.exr') });
  ctl(had ? { cmd: 'enable', bundle, on: was } : { cmd: 'forget', bundle });   // as it was
  console.log(`      before: max ${off.snapshot?.max?.toFixed(2)}, ${(100 * (off.snapshot?.fractionAboveSDR ?? 0)).toFixed(1)}% of pixels above SDR white`);
  console.log(`      after:  max ${on.snapshot?.max?.toFixed(2)}, ${(100 * (on.snapshot?.fractionAboveSDR ?? 0)).toFixed(1)}% of pixels above SDR white`);
  check(on.ok && on.snapshot.fractionAboveSDR > (off.snapshot?.fractionAboveSDR ?? 0) + 0.01, `HDR on for ${bundle} raises its pixels above SDR white`);
}
console.log(failed ? `\n${failed} FAILED` : '\nAll passed.');
process.exit(failed ? 1 : 0);
