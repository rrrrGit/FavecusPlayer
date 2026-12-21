'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { Readable, Transform } = require('node:stream');
const { pipeline } = require('node:stream/promises');
const { spawn } = require('node:child_process');
const { setTimeout: delay } = require('node:timers/promises');
const { DownloadDiagnostic, IsStopBatchError } = require('./download-errors.cjs');
const { MediaURL } = require('../bilibili/bilibili-download.cjs');
const MAX_FILE_BYTES = 8 * 1024 ** 3;
function FullContentRange(header) {
  const match = String(header || '').trim().match(/^bytes 0-(\d+)\/(\d+)$/i);
  if (!match) return null;
  const end = Number(match[1]), total = Number(match[2]);
  return Number.isSafeInteger(total) && total > 0 && end === total - 1 ? total : null;
}
async function DownloadStream(fetch, stream, file, referer, signal, progress, pause = delay, options = {}) {
  let lastError;
  const candidates = [...new Set(stream.urls)].slice(0, 3);
  const maxAttempts = Number.isInteger(options?.maxAttempts) && options.maxAttempts >= 1 ? options.maxAttempts : 2;
  for (let attempt = 0; attempt < maxAttempts; attempt++) {
  for (const candidate of candidates) {
    signal.throwIfAborted(); let url = MediaURL(candidate);
    try {
      const timeout = new AbortController(), combined = AbortSignal.any([signal, timeout.signal]);
      let timer, received = 0; const arm = () => { clearTimeout(timer); timer = setTimeout(() => timeout.abort(Object.assign(new Error('通信が45秒間進まないため中断しました。'), { downloadCode: 'FP-DOWNLOAD-TIMEOUT' })), 45000); };
      try {
        arm(); let response;
        for (let redirects = 0; redirects <= 5; redirects++) {
          response = await fetch(url, { credentials: 'omit', redirect: 'manual', signal: combined, headers: { Referer: referer, Origin: 'https://www.bilibili.com', Range: 'bytes=0-' } });
          if (![301, 302, 303, 307, 308].includes(response.status)) break;
          const location = response.headers.get('location'); await response.body?.cancel();
          if (!location || redirects === 5) throw new Error('配信先の転送を確認できません。');
          url = MediaURL(new URL(location, url).href);
        }
        if ((response.status !== 200 && response.status !== 206) || !response.body) { await response.body?.cancel(); throw Object.assign(new Error(`動画データを取得できません（HTTP ${response.status}）。`), { httpStatus: response.status, stopBatch: [401, 412, 429].includes(response.status) }); }
        const contentLength = Number(response.headers.get('content-length')) || 0;
        let advertised = contentLength;
        if (response.status === 206) {
          const rangeTotal = FullContentRange(response.headers.get('content-range'));
          if (!rangeTotal || (contentLength > 0 && contentLength !== rangeTotal)) { await response.body.cancel(); throw Object.assign(new Error('動画データが途中までしか返されませんでした。'), { downloadCode: 'FP-DOWNLOAD-INCOMPLETE' }); }
          advertised = rangeTotal;
        }
        const expected = stream.size || advertised;
        if (expected > MAX_FILE_BYTES || advertised > MAX_FILE_BYTES) { await response.body.cancel(); throw new Error('1ファイル8GBを超える保存には対応していません。'); }
        const count = new Transform({ transform(chunk, _encoding, callback) { received += chunk.length; arm(); progress(received, expected); callback(received > MAX_FILE_BYTES ? new Error('1ファイル8GBを超えたため中断しました。') : null, chunk); } });
        await pipeline(Readable.fromWeb(response.body), count, fs.createWriteStream(file, { flags: 'wx' }), { signal: combined });
        if (!received || expected && received !== expected || advertised && received !== advertised) throw Object.assign(new Error('動画データが途中までしか保存されませんでした。'), { downloadCode: 'FP-DOWNLOAD-INCOMPLETE' });
        return received;
      } catch (error) { if (timeout.signal.aborted && !signal.aborted) throw timeout.signal.reason; throw error; }
      finally { clearTimeout(timer); }
    } catch (error) {
      await fs.promises.rm(file, { force: true }).catch(() => {}); signal.throwIfAborted();
      if (IsStopBatchError(error, 'transfer')) { error.stopBatch = true; throw error; }
      lastError = error;
    }
  }
    const code = DownloadDiagnostic(lastError, 'transfer').code;
    if (!['FP-DOWNLOAD-CONNECTION', 'FP-DOWNLOAD-TIMEOUT', 'FP-DOWNLOAD-INCOMPLETE'].includes(code) && !(lastError?.httpStatus >= 500)) break;
    if (attempt + 1 < maxAttempts) await pause(700, null, { signal });
  }
  throw lastError || new Error('動画データを取得できません。');
}
function FFmpeg(executable, args, signal) {
  signal.throwIfAborted();
  return new Promise((resolve, reject) => {
    const child = spawn(executable, ['-nostdin', '-hide_banner', ...args], { windowsHide: true, stdio: ['ignore', 'ignore', 'pipe'] });
    let output = '', aborted = false, timedOut = false;
    const abort = () => { aborted = true; child.kill(); }; signal.addEventListener('abort', abort, { once: true });
    const timer = setTimeout(() => { timedOut = true; child.kill(); }, 30 * 60 * 1000), cleanup = () => { clearTimeout(timer); signal.removeEventListener('abort', abort); };
    child.stderr.on('data', chunk => { output = (output + chunk.toString()).slice(-12000); });
    child.once('error', error => { cleanup(); reject(error); });
    child.once('close', code => { cleanup(); if (aborted) reject(signal.reason || new Error('保存を中止しました。')); else if (timedOut) reject(new Error('保存形式の処理が時間内に完了しませんでした。')); else resolve({ code, output }); });
    if (signal.aborted) abort();
  });
}
async function Assemble(executable, plan, files, destination, signal) {
  const args = ['-v', 'error', '-xerror'];
  let segmentsFile = null;
  if (plan.layout === 'segments') {
    segmentsFile = path.join(path.dirname(destination), 'segments.txt');
    const escaped = f => path.basename(f).replace(/'/g, "'\\''");
    await fs.promises.writeFile(segmentsFile, files.map(f => `file '${escaped(f)}'`).join('\n'));
    args.push('-protocol_whitelist', 'file,pipe', '-f', 'concat', '-safe', '1', '-i', segmentsFile);
  }
  else for (const file of files) args.push('-protocol_whitelist', 'file,pipe', '-i', file);
  if (plan.kind === 'video') args.push('-map', '0:v:0', '-map', plan.layout === 'dash' ? '1:a:0' : '0:a:0', '-c', 'copy', '-f', 'mp4');
  else args.push('-map', '0:a:0', '-vn', '-c:a', 'copy', '-f', 'ipod');
  args.push('-map_metadata', '-1', '-movflags', '+faststart', '-n', destination);
  try {
    const assembled = await FFmpeg(executable, args, signal);
    if (assembled.code !== 0) {
      if (/no space left on device/i.test(assembled.output)) throw Object.assign(new Error('空き容量が不足しています。'), { code: 'ENOSPC', stopBatch: true });
      if (/permission denied|read-only file system/i.test(assembled.output)) throw Object.assign(new Error('保存先に書き込めません。'), { code: 'EACCES', stopBatch: true });
      throw new Error('保存形式へまとめられませんでした。未対応の形式か、不完全なデータです。');
    }
    const probe = await FFmpeg(executable, ['-protocol_whitelist', 'file,pipe', '-i', destination], signal), match = probe.output.match(/Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)/);
    const duration = match ? Number(match[1]) * 3600 + Number(match[2]) * 60 + Number(match[3]) : 0;
    if (plan.kind === 'video' && (!/Stream #.*Audio:/i.test(probe.output) || !/Stream #.*Video:/i.test(probe.output))) throw new Error('動画と音声の両方を確認できません。');
    if (!(duration > 0) || plan.duration > 0 && Math.abs(duration - plan.duration) > Math.max(3, plan.duration * .02)) throw new Error('保存ファイルの再生時間を確認できません。途中のデータは保存済みにしません。');
    return duration;
  } finally {
    if (segmentsFile) await fs.promises.rm(segmentsFile, { force: true }).catch(() => {});
  }
}
module.exports = { DownloadStream, Assemble };
