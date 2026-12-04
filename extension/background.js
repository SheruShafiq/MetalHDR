// Keeps a connection to the MetalHDR Helper (if installed) for as long as
// Chrome runs. An open native port also keeps this service worker alive.
//   - Live display info (macOS brightness, EDR headroom) goes to
//     storage.session 'metalHdrLive', which content scripts and the popup read.
//   - Files sent with Finder's "Open With > MetalHDR" open in the player.
import { MetalHelper } from './helper-client.js';

const LIVE = 'metalHdrLive';
let helper = null;
let connecting = null;
let retryTimer = null;
let live = { connected: false };

chrome.storage.session.setAccessLevel({ accessLevel: 'TRUSTED_AND_UNTRUSTED_CONTEXTS' }).catch(() => {});

async function setLive(patch) {
  live = { ...live, ...patch, t: Date.now() };
  await chrome.storage.session.set({ [LIVE]: live });
}

function connect() {
  if (!chrome.runtime.connectNative) return Promise.resolve(null);   // Web Store version: no Helper
  if (helper && !helper.closed) return Promise.resolve(helper);
  if (connecting) return connecting;
  connecting = (async () => {
    try {
      const h = await MetalHelper.connect('main');
      helper = h;
      h.on('displays', (m) => setLive({ connected: true, displays: m.displays }));
      h.on('open', (m) => openInPlayer(m.paths));
      h.on('disconnect', ({ error }) => {
        if (helper === h) helper = null;
        setLive({ connected: false, error });
        // It was working, so it crashed or was replaced: try again shortly.
        clearTimeout(retryTimer);
        retryTimer = setTimeout(connect, 5000);
      });
      await setLive({ connected: true, error: null, version: h.info.version, ffmpeg: h.info.ffmpeg, displays: h.info.displays });
      return h;
    } catch (e) {
      // Not installed (or broken): stay quiet until something asks again.
      await setLive({ connected: false, error: e.message, displays: null });
      return null;
    } finally {
      connecting = null;
    }
  })();
  return connecting;
}

async function openInPlayer(paths) {
  if (!Array.isArray(paths) || !paths.length) return;
  const key = `open-${crypto.randomUUID()}`;
  await chrome.storage.session.set({ [key]: paths });
  const tab = await chrome.tabs.create({ url: chrome.runtime.getURL(`player.html?open=${key}`), active: true });
  if (tab?.windowId != null) chrome.windows.update(tab.windowId, { focused: true }).catch(() => {});
}

chrome.runtime.onStartup.addListener(connect);
chrome.runtime.onInstalled.addListener(connect);
chrome.runtime.onMessage.addListener((msg, sender, sendResponse) => {
  if (msg?.metalHdrHelper !== 'status') return false;
  connect().then(() => sendResponse(live));
  return true;
});
connect();
