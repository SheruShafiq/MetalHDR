// Media info panel (I): what the container says (from the demuxer) next to
// what Chrome actually decodes (video size, decoder colour space, dropped frames).
import { el, fmtTime, fmtBytes, fmtBitrate, fmtChannels, fmtFps, langName } from './util.js';

const row = (label, value, cls) => (value === undefined || value === null || value === '' ? null : el('div', { className: `row${cls ? ` ${cls}` : ''}` }, el('span', { className: 'k' }, label), el('span', { className: 'v' }, String(value))));
const section = (title, ...rows) => el('section', null, el('h3', null, title), ...rows);
const flags = (t) => [t.default && 'default', t.forced && 'forced', t.hearingImpaired && 'SDH', t.commentary && 'commentary', t.enabled === false && 'disabled'].filter(Boolean).join(', ');
const lang = (t) => { const n = langName(t.language); return n ? `${n} (${t.language})` : ''; };

function colourText(c) {
  if (!c) return '';
  return [c.primaries && `primaries ${c.primaries}`, c.transfer && `transfer ${c.transfer}`, c.matrix && `matrix ${c.matrix}`, c.range && `${c.range} range`].filter(Boolean).join(', ');
}

// Read the colour space Chrome's decoder reports for the current frame.
export function decoderColour(video) {
  if (!video.videoWidth || video.readyState < 2 || typeof VideoFrame !== 'function') return null;
  let vf;
  try {
    vf = new VideoFrame(video);
    const cs = vf.colorSpace;
    return { primaries: cs.primaries, transfer: cs.transfer, matrix: cs.matrix, fullRange: cs.fullRange, format: vf.format };
  } catch { return null; } finally { vf?.close(); }
}

export function renderInfo(box, { item, info, video, subs, notes, audioPlaying, decodable, helper }) {
  const out = [];
  const file = item?.file || (item?.size ? { size: item.size } : null);
  const dur = info?.duration || video.duration;
  out.push(section('File',
    row('Name', item?.name),
    row(item?.diskPath ? 'Path' : 'Folder path', item?.diskPath || (item?.path && item.path.includes('/') ? item.path : null)),
    row('Size', file ? `${fmtBytes(file.size)} (${file.size.toLocaleString()} bytes)` : null),
    row('Container', info?.container),
    row('Title', info?.title),
    row('Duration', Number.isFinite(dur) ? fmtTime(dur, true) : null),
    row('Overall bitrate', fmtBitrate(info?.bitrate || (file && dur ? (file.size * 8) / dur : 0))),
    row('Muxer', info?.app),
    row('Chapters', info?.chapters?.length || null),
  ));
  const tracks = info?.tracks || [];
  const vids = tracks.filter((t) => t.type === 'video');
  const q = video.getVideoPlaybackQuality?.();
  const dc = decoderColour(video);
  if (vids.length || video.videoWidth) {
    const v = vids[0] || {};
    out.push(section(vids.length > 1 ? `Video (${vids.length} tracks)` : 'Video',
      row('Codec', [v.codec, v.profile].filter(Boolean).join(', ')),
      row('Resolution', v.width ? `${v.width} × ${v.height}${v.displayWidth ? ` (displayed ${v.displayWidth} × ${v.displayHeight})` : ''}${v.interlaced ? ', interlaced' : ''}` : null),
      row('Decoded by Chrome', video.videoWidth ? `${video.videoWidth} × ${video.videoHeight}` : vids.length ? 'not decoded' : null, video.videoWidth ? '' : 'bad'),
      row('Frame rate', fmtFps(v.fps)),
      row('Bit depth', v.bitDepth ? `${v.bitDepth}-bit` : null),
      row('Bitrate', fmtBitrate(v.bitrate)),
      row('HDR', v.hdr),
      row('Colour (container)', colourText(v.colour)),
      row('Mastering display', v.colour?.mastering ? `${v.colour.mastering.primaries || '?'}, ${v.colour.mastering.minLum}–${v.colour.mastering.maxLum} nits` : null),
      row('MaxCLL / MaxFALL', v.colour?.maxCLL ? `${v.colour.maxCLL} / ${v.colour.maxFALL} nits` : null),
      row('Dolby Vision', v.dolbyVision ? `profile ${v.dolbyVision.profile}, level ${v.dolbyVision.level}` : null),
      row('Decoder colour space', dc ? `${dc.primaries} / ${dc.transfer} / ${dc.matrix}${dc.fullRange ? ', full range' : ''}${dc.format ? ` (${dc.format})` : ''}` : null),
      row('Dropped frames', q ? `${q.droppedVideoFrames} of ${q.totalVideoFrames}` : null),
      row('Chrome can decode', decodable(v) === false ? 'no' : decodable(v) ? 'yes' : null, decodable(v) === false ? 'bad' : ''),
    ));
  }
  const auds = tracks.filter((t) => t.type === 'audio');
  auds.forEach((a, i) => {
    const can = decodable(a);
    out.push(section(`Audio ${i + 1}${a.name ? `: ${a.name}` : ''}`,
      row('Codec', a.codec),
      row('Channels', [fmtChannels(a.channels), a.sampleRate ? `${(a.sampleRate / 1000).toFixed(a.sampleRate % 1000 ? 1 : 0)} kHz` : '', a.bitDepth ? `${a.bitDepth}-bit` : ''].filter(Boolean).join(', ')),
      row('Language', lang(a)),
      row('Bitrate', fmtBitrate(a.bitrate)),
      row('Flags', flags(a)),
      row('In Chrome', audioPlaying === a.id ? 'playing' : can === false ? "can't decode" : 'not selected (Chrome plays one track)', can === false ? 'bad' : audioPlaying === a.id ? 'good' : ''),
    ));
  });
  if (!auds.length && video.webkitAudioDecodedByteCount > 0) out.push(section('Audio', row('Decoded', fmtBytes(video.webkitAudioDecodedByteCount))));
  const st = tracks.filter((t) => t.type === 'subtitle');
  const ext = subs.tracks.filter((t) => t.kind === 'file');
  if (st.length || ext.length) {
    out.push(section('Subtitles',
      ...st.map((t) => row(`#${t.id} ${t.name || lang(t) || ''}`.trim(), [t.codec, lang(t) && t.name ? lang(t) : '', flags(t), t.text ? `${t.cueCount ?? subs.get(`e:${t.id}`)?.cues.length ?? 0} cues` : 'not supported'].filter(Boolean).join(', '), t.text ? '' : 'bad')),
      ...ext.map((t) => row(t.label, `${t.detail}, ${t.cues.length} cues`)),
    ));
  }
  if (notes?.length) out.push(section('Notes', ...notes.map((n) => el('p', { className: 'note' }, n))));
  if (helper) {
    out.push(section('MetalHDR Helper',
      row('Playing via', helper.mode),
      row('Video', helper.video),
      row('Audio', helper.audio),
      row('Helper', helper.status),
    ));
  }
  if (!info) out.push(el('p', { className: 'dim' }, item ? (helper?.probe ? 'No container details for this format (ffmpeg plays it).' : 'Reading the file…') : 'Nothing open.'));
  box.replaceChildren(...out.filter(Boolean));
}
