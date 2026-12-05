const $ = (id) => document.getElementById(id);
const set = (obj) => chrome.storage.sync.set(obj);

const signed = (x) => `${x > 0 ? '+' : ''}${x}`;
const SLIDERS = {
  peakNits: (x) => `${x} nits`,
  midGreyNits: (x) => `${x} nits`,
  contrast: signed,
  saturation: signed,
  brightness: (x) => `${x}%`,
  customSdrMax: (x) => `${x} nits`,
  colorfulHighlights: (x) => `${x}%`,
  wideColor: (x) => `${x}%`,
  specularPop: (x) => `${x}%`,
};

for (const [key, d] of Object.entries(METALHDR_DISPLAYS)) {
  $('display').add(new Option(d.label, key));
}

// Live readout of the current SDR white, from the MetalHDR Helper when it's
// connected (real macOS brightness) or from the slider.
let current = { ...METALHDR_DEFAULTS };
let live = null;
function showSdrWhite() {
  const s = { ...current, brightness: Number($('brightness').value), customSdrMax: Number($('customSdrMax').value),
    display: $('display').value, brightnessAuto: $('brightnessAuto').checked };
  const d = metalHdrLiveDisplay(live, null);
  const auto = s.brightnessAuto && d && Number.isFinite(d.linear);
  $('brightnessRow').style.opacity = auto ? 0.45 : 1;
  $('brightness').disabled = !!auto;
  if (auto) $('brightnessVal').textContent = `${Math.round(d.brightness * 100)}%`;
  $('brightnessHint').textContent = auto ? 'Following your Mac\'s brightness.' : 'Set it to where your Mac\'s brightness slider is (Control Center).';
  const cp = metalHdrLook(s, d);
  $('sdrWhiteInfo').textContent = `SDR white ≈ ${Math.round(cp.sdrWhite)} nits; highlights up to ${Math.round(cp.peakNits)} nits.`;
  $('customRow').style.display = s.display === 'custom' ? '' : 'none';
  $('helperInfo').textContent = !metalHdrCanUseHelper() ? '' : live?.connected
    ? `MetalHDR Helper ${live.version ?? ''} connected${live.ffmpeg ? '' : ' (ffmpeg missing: brew install ffmpeg)'}.`
    : 'MetalHDR Helper not installed: run native/install.sh for automatic brightness and VLC-level file support.';
}
const CHECKS = ['enabled', 'hdr', 'deband', 'showHud', 'hideOriginal', 'brightnessAuto'];

function show(s) {
  for (const id of CHECKS) $(id).checked = s[id];
  for (const [id, fmt] of Object.entries(SLIDERS)) {
    $(id).value = s[id];
    $(`${id}Val`).textContent = fmt(Number(s[id]));
  }
  $('vsr').value = String(s.vsr);
  $('upscaler').value = s.upscaler;
  $('view').value = s.view;
  $('display').value = s.display;
  current = s;
  showSdrWhite();
}

if (!metalHdrCanUseHelper()) $('brightnessAuto').closest('label').style.display = 'none';

const load = () => chrome.storage.sync.get(METALHDR_DEFAULTS, (stored) => {
  const m = metalHdrMigrate(stored);
  if (m) set(m);
  show({ ...stored, ...(m ?? {}) });
});
load();
chrome.storage.onChanged.addListener((changes, area) => {
  if (area === 'session' && changes.metalHdrLive) { live = changes.metalHdrLive.newValue ?? null; showSdrWhite(); }
  else if (area === 'sync') load();
});
// Asking the background worker also (re)connects the helper.
chrome.runtime.sendMessage({ metalHdrHelper: 'status' }).then((v) => { live = v ?? null; showSdrWhite(); }, () => {});

for (const id of CHECKS) $(id).addEventListener('change', (e) => set({ [id]: e.target.checked }));
for (const [id, fmt] of Object.entries(SLIDERS)) {
  $(id).addEventListener('input', (e) => { $(`${id}Val`).textContent = fmt(Number(e.target.value)); showSdrWhite(); });
  // storage.sync has a write quota (~120/min), so only commit on release.
  $(id).addEventListener('change', (e) => set({ [id]: Number(e.target.value) }));
}
$('vsr').addEventListener('change', (e) => set({ vsr: Number(e.target.value) }));
$('upscaler').addEventListener('change', (e) => set({ upscaler: e.target.value }));
$('view').addEventListener('change', (e) => set({ view: e.target.value }));
$('display').addEventListener('change', (e) => { showSdrWhite(); set({ display: e.target.value }); });
$('openPlayer').addEventListener('click', () => chrome.tabs.create({ url: chrome.runtime.getURL('player.html') }));
$('reset').addEventListener('click', () => chrome.storage.sync.clear(() => set({ ...METALHDR_DEFAULTS })));
