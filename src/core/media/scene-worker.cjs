'use strict';
// サムネイルの場面選びを行う別スレッド。thumbnail-picker.cjs から起動する。1件ずつ順に処理する。
const { parentPort, workerData } = require('node:worker_threads');
const { ChooseThumbnail } = require('./scene-scan.cjs');
const { WindowsFaces } = require('./windows-face.cjs');

const faces = new WindowsFaces(), jobs = new Map(); let tail = Promise.resolve();
parentPort.on('message', message => {
  if (message.op === 'abort') { jobs.get(message.id)?.abort(new Error('中止しました。')); return; }
  if (message.op === 'close') { for (const job of jobs.values()) job.abort(new Error('中止しました。')); faces.Close(); parentPort.close(); return; }
  const { id, request } = message, controller = new AbortController(); jobs.set(id, controller);
  tail = tail.then(async () => {
    try {
      const value = await ChooseThumbnail({ ffmpeg: workerData.ffmpeg, faces, signal: controller.signal, ...request, image: request.image ? Buffer.from(request.image) : null, frames: request.frames?.map(frame => ({ ...frame, image: Buffer.from(frame.image) })) });
      parentPort.postMessage({ id, value });
    } catch (error) { parentPort.postMessage({ id, error: String(error?.message || error) }); }
    finally { jobs.delete(id); }
  });
});
