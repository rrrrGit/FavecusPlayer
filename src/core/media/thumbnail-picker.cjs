'use strict';
// サムネイルの場面選びの窓口（本体側）。計算は別スレッド（scene-worker.cjs）で行い、画面と再生を止めない。
// 使い終わってしばらくすると、別スレッドと顔検出の補助プロセスを終了する。
const path = require('node:path');
const { Worker } = require('node:worker_threads');

const IDLE_MS = 30000;
const Bytes = data => { const bytes = new Uint8Array(Buffer.from(String(data || '').split(',')[1] || '', 'base64')); return bytes.length ? bytes : null; };
class ThumbnailPicker {
  constructor({ ffmpeg, idle = IDLE_MS, createWorker = options => new Worker(path.join(__dirname, 'scene-worker.cjs'), options) }) {
    Object.assign(this, { ffmpeg, idle, createWorker }); this.jobs = new Map(); this.next = 1; this.worker = null; this.timer = null; this.closed = false;
  }
  // image：今の画像（data URL。なければ null）。official：公開されている動画のサムネイルのとき true。file：動画（なければ null）。clips：動画の代わりに調べる部分 [{ file, offset }]。
  // 戻り値は scene-scan.cjs の ChooseThumbnail と同じ。
  Pick({ image = null, official = false, file = null, duration = 0, clips = null, signal = null }) { return this.Ask({ op: 'pick', request: { image: Bytes(image), official, file, duration, clips } }, signal); }
  // 2枚の画像（data URL）が、同じ場面のものか。
  Same(a, b, { signal = null } = {}) { return this.Ask({ op: 'same', request: { a: Bytes(a), b: Bytes(b) } }, signal); }
  Ask(message, signal) {
    if (this.closed) return Promise.reject(new Error('終了処理中です。'));
    if (signal?.aborted) return Promise.reject(signal.reason);
    return new Promise((resolve, reject) => {
      const id = this.next++, worker = this.Start();
      const abort = () => { worker.postMessage({ op: 'abort', id }); this.Finish(id, signal.reason || new Error('中止しました。')); };
      this.jobs.set(id, { resolve, reject, release: () => signal?.removeEventListener('abort', abort) });
      signal?.addEventListener('abort', abort, { once: true });
      worker.postMessage({ ...message, id });
    });
  }
  Start() {
    clearTimeout(this.timer);
    if (this.worker) { this.worker.ref?.(); return this.worker; }
    const worker = this.worker = this.createWorker({ workerData: { ffmpeg: this.ffmpeg } });
    const lost = error => { if (this.worker !== worker) return; this.worker = null; for (const id of [...this.jobs.keys()]) this.Finish(id, error instanceof Error ? error : new Error('サムネイルの処理が終了しました。')); };
    worker.on('message', ({ id, value, error }) => this.Finish(id, error ? new Error(error) : null, value));
    worker.once('error', lost); worker.once('exit', lost);
    return worker;
  }
  Finish(id, error, value) {
    const job = this.jobs.get(id); if (!job) return;
    this.jobs.delete(id); job.release(); if (error) job.reject(error); else job.resolve(value);
    if (!this.jobs.size && this.worker) { this.worker.unref?.(); clearTimeout(this.timer); this.timer = setTimeout(() => this.Stop(), this.idle); this.timer.unref?.(); }
  }
  Stop() { clearTimeout(this.timer); const worker = this.worker; this.worker = null; for (const id of [...this.jobs.keys()]) this.Finish(id, new Error('サムネイルの処理を終了しました。')); worker?.postMessage({ op: 'close' }); }
  Close() { this.closed = true; this.Stop(); }
}
module.exports = { ThumbnailPicker };
