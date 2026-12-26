'use strict';
// 完全な1枚絵（ほぼ静止画）動画の自動判別（PC版）。
// 動画全体をダウンロードせず、最低画質（360p等）の DASH ストリームから2段階で部分 Range 取得して比較する。
// 第1段階（25%, 70%）で動きがあれば即打ち切り（false）。一致時のみ第2段階（10%, 50%, 90%）とセグメント内比較で最終判定する。
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { randomUUID } = require('node:crypto');
const { FetchRange, MAX_HEADER_BYTES, MAX_SEGMENT_BYTES } = require('./dash-frame.cjs');
const { ParseSidx, PickSegment, StillImageProbeStages, CompareFrameBitmaps } = require('./mp4-sidx.cjs');

const PROBE_W = 160;
const PROBE_H = 90;
const PROBE_BYTES = PROBE_W * PROBE_H * 3;
const FFMPEG_TIMEOUT_MS = 12000;

function ExtractRgbFrame(executable, file, seekSeconds = 0, signal = null) {
  if (signal?.aborted) return Promise.reject(signal.reason || new Error('判定を中止しました。'));
  const seek = Number.isFinite(seekSeconds) && seekSeconds > 0 ? seekSeconds.toFixed(3) : '';
  return new Promise((resolve, reject) => {
    const args = [
      '-nostdin', '-v', 'error',
      ...(seek ? ['-ss', seek] : []),
      '-protocol_whitelist', 'file,pipe',
      '-i', path.resolve(file),
      '-map', '0:v:0',
      '-frames:v', '1',
      '-vf', `scale=${PROBE_W}:${PROBE_H}:flags=fast_bilinear`,
      '-f', 'rawvideo', '-pix_fmt', 'rgb24', 'pipe:1'
    ];
    const child = spawn(executable, args, { windowsHide: true, stdio: ['ignore', 'pipe', 'ignore'] });
    const chunks = [];
    let size = 0, settled = false;
    const finish = (err, buf) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      signal?.removeEventListener?.('abort', onAbort);
      if (err) reject(err); else resolve(buf);
    };
    const onAbort = () => { try { child.kill(); } catch {} finish(signal.reason || new Error('判定を中止しました。')); };
    signal?.addEventListener?.('abort', onAbort, { once: true });
    const timer = setTimeout(() => { try { child.kill(); } catch {} finish(new Error('フレーム抽出が時間内に終わりませんでした。')); }, FFMPEG_TIMEOUT_MS);
    child.stdout.on('data', chunk => {
      if (settled) return;
      size += chunk.length;
      if (size > PROBE_BYTES * 2) { try { child.kill(); } catch {} finish(new Error('フレームサイズが上限を超えました。')); }
      else chunks.push(chunk);
    });
    child.once('error', err => finish(err));
    child.once('close', code => {
      if (code !== 0) return finish(new Error('フレームを抽出できませんでした。'));
      const out = Buffer.concat(chunks);
      if (out.length < PROBE_BYTES) return finish(new Error('フレームデータが不足しています。'));
      finish(null, out.subarray(0, PROBE_BYTES));
    });
    if (signal?.aborted) onAbort();
  });
}

async function LoadDashHeader(fetch, stream, referer, signal) {
  if (!stream || !Array.isArray(stream.urls) || !stream.urls.length) return null;
  const { initStart, initEnd, indexStart, indexEnd } = stream;
  if (![initStart, initEnd, indexStart, indexEnd].every(n => Number.isSafeInteger(n) && n >= 0)) return null;
  const minStart = Math.min(initStart, indexStart), maxEnd = Math.max(initEnd, indexEnd);
  let initBytes, indexBytes;
  if (maxEnd - minStart + 1 <= MAX_HEADER_BYTES) {
    const merged = await FetchRange(fetch, stream.urls, minStart, maxEnd, referer, signal, MAX_HEADER_BYTES);
    initBytes = merged.subarray(initStart - minStart, initEnd - minStart + 1);
    indexBytes = merged.subarray(indexStart - minStart, indexEnd - minStart + 1);
  } else {
    initBytes = await FetchRange(fetch, stream.urls, initStart, initEnd, referer, signal, MAX_HEADER_BYTES);
    indexBytes = await FetchRange(fetch, stream.urls, indexStart, indexEnd, referer, signal, MAX_HEADER_BYTES);
  }
  const sidx = ParseSidx(indexBytes, indexEnd);
  if (!sidx || !initBytes.length) return null;
  return { initBytes, sidx };
}

async function SampleSegmentFrames({ fetch, ffmpeg, stream, header, seconds, referer, signal, decodeSegment }) {
  const seg = PickSegment(header.sidx, seconds);
  if (!seg || (seg.endByte - seg.startByte + 1) > MAX_SEGMENT_BYTES) return null;
  const segBytes = await FetchRange(fetch, stream.urls, seg.startByte, seg.endByte, referer, signal, MAX_SEGMENT_BYTES);
  const clip = Buffer.concat([header.initBytes, segBytes]);
  const segDuration = Math.max(0, (seg.endTime || 0) - (seg.startTime || 0));
  if (typeof decodeSegment === 'function') {
    return await decodeSegment(clip, seg, segDuration);
  }
  if (!ffmpeg) return null;
  const tmpFile = path.join(os.tmpdir(), `favecus-still-${randomUUID()}.mp4`);
  try {
    await fs.promises.writeFile(tmpFile, clip, { flag: 'wx' });
    const first = await ExtractRgbFrame(ffmpeg, tmpFile, 0, signal);
    const frames = first ? [first] : [];
    // セグメント長が2秒以上あれば追加通信ゼロで同一セグメント末尾側も抽出し、細かい波形・字幕切替を見抜く。
    if (first && segDuration >= 2.0) {
      const tailOffset = Math.max(0.5, segDuration - 0.35);
      try {
        const tail = await ExtractRgbFrame(ffmpeg, tmpFile, tailOffset, signal);
        if (tail) frames.push(tail);
      } catch (error) {
        if (signal?.aborted) throw error;
      }
    }
    return { segmentStart: seg.startByte, frames };
  } finally {
    await fs.promises.rm(tmpFile, { force: true }).catch(() => {});
  }
}

// 戻り値：true = 完全な1枚絵（ほぼ静止画）、false = 動きあり、null = 判定不能（安全側で動画保存する）
// report：判定できなかった理由（診断の記録用）
async function DetectStillImageVideo({ fetch, ffmpeg, stream, duration, referer = '', signal = null, report = () => {}, decodeSegment = null, width = PROBE_W, height = PROBE_H, channels = 3 }) {
  const stages = StillImageProbeStages(duration);
  if (!stages.stage1.length || !stream) return null;
  let header;
  try {
    header = await LoadDashHeader(fetch, stream, referer, signal);
  } catch (error) {
    if (!signal?.aborted) report(error);
    if (signal?.aborted || error?.stopBatch) throw error;
    return null;
  }
  if (!header) return null;

  const seenSegments = new Set();
  let reference = null;
  let sampledPoints = 0;

  const inspectStage = async secondsList => {
    for (const sec of secondsList) {
      signal?.throwIfAborted?.();
      const seg = PickSegment(header.sidx, sec);
      if (!seg || seenSegments.has(seg.startByte)) continue;
      seenSegments.add(seg.startByte);
      let sampled = null;
      try {
        sampled = await SampleSegmentFrames({ fetch, ffmpeg, stream, header, seconds: sec, referer, signal, decodeSegment });
      } catch (error) {
        if (!signal?.aborted) report(error);
        if (signal?.aborted || error?.stopBatch) throw error;
        return null;
      }
      if (!sampled || !Array.isArray(sampled.frames) || !sampled.frames.length) return null;
      sampledPoints++;
      for (const frame of sampled.frames) {
        if (!reference) {
          reference = frame;
          continue;
        }
        const cmp = CompareFrameBitmaps(reference, frame, width, height, channels);
        if (!cmp.same) return false;
      }
    }
    return true;
  };

  const s1 = await inspectStage(stages.stage1);
  if (s1 === false) return false;
  if (s1 === null) return null;

  const s2 = await inspectStage(stages.stage2);
  if (s2 === false) return false;
  if (s2 === null) return null;

  return sampledPoints >= 3 ? true : null;
}

module.exports = { DetectStillImageVideo, ExtractRgbFrame, PROBE_W, PROBE_H };
