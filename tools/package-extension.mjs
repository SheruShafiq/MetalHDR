// Packs the Chrome extension for the public:
//   dist/MetalHDR-extension-<version>.zip   GitHub releases ("Load unpacked"; works with the Helper)
//   dist/MetalHDR-webstore-<version>.zip    Chrome Web Store (no Helper, so no nativeMessaging permission)
// Both leave out the test pages' localhost access and start with the stats overlay off.
import { execFileSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const dist = path.join(root, 'dist');
const INSTALL = `MetalHDR for Chrome (experimental)

1. Keep this folder somewhere permanent. Chrome loads the extension from it.
2. Open chrome://extensions in Chrome and turn on Developer mode (top right).
3. Click Load unpacked and choose this folder.
4. Play a video on any website. Alt+Shift+H turns the effect on and off.

To update, replace the folder's contents and click the reload icon on MetalHDR's card.

If you also use the MetalHDR menu bar app, turn HDR off for Chrome there, so the
picture isn't processed twice.

More: https://github.com/SheruShafiq/MetalHDR/blob/main/docs/extension-and-player.md
`;

for (const kind of ['extension', 'webstore']) {
  const dir = path.join(dist, kind === 'extension' ? 'MetalHDR-extension' : 'webstore');
  fs.rmSync(dir, { recursive: true, force: true });
  fs.cpSync(path.join(root, 'extension'), dir, { recursive: true, filter: (f) => path.basename(f) !== '.DS_Store' });
  for (const f of ['LICENSE', 'THIRD_PARTY_NOTICES.md']) fs.copyFileSync(path.join(root, f), path.join(dir, f));

  const mf = path.join(dir, 'manifest.json'), m = JSON.parse(fs.readFileSync(mf, 'utf8'));
  // Released builds have no test hooks.
  if (kind === 'webstore') m.permissions = m.permissions.filter((p) => p !== 'nativeMessaging');
  else fs.writeFileSync(path.join(dir, 'How to install.txt'), INSTALL);
  fs.writeFileSync(mf, JSON.stringify(m, null, 2) + '\n');

  const sf = path.join(dir, 'settings.js'), s = fs.readFileSync(sf, 'utf8');
  if (!s.includes('showHud: true')) throw new Error('settings.js: showHud default not found');
  if (!s.includes('METALHDR_TEST_HOOKS = true')) throw new Error('settings.js: METALHDR_TEST_HOOKS not found');
  fs.writeFileSync(sf, s.replace('showHud: true', 'showHud: false').replace('METALHDR_TEST_HOOKS = true', 'METALHDR_TEST_HOOKS = false'));

  const zip = path.join(dist, `MetalHDR-${kind}-${m.version}.zip`);
  fs.rmSync(zip, { force: true });
  // The store wants manifest.json at the top of the zip; people unzipping by hand want a folder.
  if (kind === 'webstore') execFileSync('zip', ['-qrX', zip, '.'], { cwd: dir });
  else execFileSync('zip', ['-qrX', zip, path.basename(dir)], { cwd: dist });
  console.log(zip, `${(fs.statSync(zip).size / 1024).toFixed(0)} KB`, m.permissions.join(','));
}
