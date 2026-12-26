'use strict';
// サムネイルの場面選びを行う別スレッド。thumbnail-picker.cjs から起動する。1件ずつ順に処理する。
const { parentPort, workerData } = require('node:worker_threads');
const { ChooseThumbnail, SameImage } = require('./scene-scan.cjs');
const { WindowsFaces } = require('./windows-face.cjs');

const faces = new WindowsFaces(), jobs = new Map(); let tail = Promise.resolve();
parentPort.on('message', message => {
  if (message.op === 'abort') { jobs.get(message.id)?.abort(new Error('中止しました。')); return; }
  if (message.op === 'close') { for (const job of jobs.values()) job.abort(new Error('中止しました。')); faces.Close(); parentPort.close(); return; }
  const { id, request } = message, controller = new AbortController(); jobs.set(id, controller);
  tail = tail.then(async () => {
    try {
      const Image = bytes => bytes ? Buffer.from(bytes) : null, common = { ffmpeg: workerData.ffmpeg, signal: controller.signal };
      const value = message.op === 'same' ? await SameImage({ ...common, a: Image(request.a), b: Image(request.b) }) : await ChooseThumbnail({ ...common, faces, ...request, image: Image(request.image) });
      parentPort.postMessage({ id, value });
    } catch (error) { parentPort.postMessage({ id, error: String(error?.message || error) }); }
    finally { jobs.delete(id); }
  });
});
