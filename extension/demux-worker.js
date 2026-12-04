// Runs the demuxer off the main thread (the GPU pipeline needs it free):
// the player posts a File, and gets the track list first, then subtitle cues
// in batches with progress while Matroska clusters are walked.
import { demux } from './demux.js';

// A file the MetalHDR Helper serves (Open With, or a dropped file it found on
// disk): the demuxer reads it through Range requests, like a Blob.
class HttpBlob {
  constructor(url, size, name, start = 0, end = size) { this.url = url; this.name = name; this.start = start; this.end = end; }
  get size() { return this.end - this.start; }
  slice(s = 0, e = this.size) { return new HttpBlob(this.url, 0, this.name, this.start + s, this.start + Math.min(e, this.size)); }
  async arrayBuffer() {
    if (this.end <= this.start) return new ArrayBuffer(0);
    const r = await fetch(this.url, { headers: { Range: `bytes=${this.start}-${this.end - 1}` } });
    if (!r.ok) throw new Error(`helper: ${r.status}`);
    return r.arrayBuffer();
  }
}

self.onmessage = async (e) => {
  try {
    const d = e.data;
    await demux(d.file || new HttpBlob(d.url, d.size, d.name), {
      onInfo: (info) => self.postMessage({ type: 'info', info }),
      onCues: (track, cues, final) => self.postMessage({ type: 'cues', track, cues, final }),
      onProgress: (done, total) => self.postMessage({ type: 'progress', done, total }),
    });
    self.postMessage({ type: 'done' });
  } catch (err) {
    self.postMessage({ type: 'error', message: String(err?.message || err) });
  }
};
