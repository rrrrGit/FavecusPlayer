'use strict';
// Bilibili DASH (fMP4) の 1080p 動画ストリームから、指定時刻の 1 セグメントだけを HTTP Range 取得して高画質 1 コマを切り出す（PC版）。
// 動画全体はダウンロードしない。Cookie は送信せず、許可済み配信先（MediaURL）のみへ接続する。
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { MediaURL } = require('../bilibili/bilibili-resolve.cjs');
const { ParseSidx, PickSegment, RepresentativeSeconds } = require('./mp4-sidx.cjs');
const { LocalImage, CandidateStages, COVER_BONUS } = require('./thumbnail.cjs');

const MAX_HEADER_BYTES = 256 * 1024;
const MAX_SEGMENT_BYTES = 8 * 1024 * 1024;
const RANGE_TIMEOUT_MS = 15000;

async function FetchRange(fetch, urls, start, end, referer, signal, maxBytes = MAX_SEGMENT_BYTES) {
  if (!Array.isArray(urls) || !urls.length) throw new Error('配信先がありません。');
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || end < start) throw new Error('バイト範囲が正しくありません。');
  const wanted = end - start + 1;
  if (wanted > maxBytes) throw new Error('セグメントサイズが上限を超えています。');

  let lastError = null;
  for (const candidate of [...new Set(urls)].slice(0, 2)) {
    signal?.throwIfAborted?.();
    let url;
    try { url = MediaURL(candidate); } catch (e) { lastError = e; continue; }
    const timeout = AbortSignal.timeout(RANGE_TIMEOUT_MS);
    const combined = signal ? AbortSignal.any([signal, timeout]) : timeout;
    try {
      let response = null;
      for (let redirects = 0; redirects <= 5; redirects++) {
        response = await fetch(url, {
          credentials: 'omit',
          redirect: 'manual',
          signal: combined,
          headers: { Referer: referer || 'https://www.bilibili.com/', Origin: 'https://www.bilibili.com', Range: `bytes=${start}-${end}` }
        });
        if (![301, 302, 303, 307, 308].includes(response.status)) break;
        const location = response.headers.get('location');
        await response.body?.cancel();
        if (!location || redirects === 5) throw new Error('配信先の転送を確認できません。');
        url = MediaURL(new URL(location, url).href);
      }
      if (!response || (response.status !== 206 && response.status !== 200) || !response.body) {
        await response?.body?.cancel().catch(() => {});
        const status = response?.status || null;
        throw Object.assign(new Error(`Range取得に失敗しました（HTTP ${status || '不明'}）。`), { httpStatus: status, stopBatch: [401, 412, 429].includes(status) });
      }
      let expected206Len = null;
      if (response.status === 206) {
        const rangeHeader = response.headers.get('content-range');
        if (rangeHeader) {
          const match = /^\s*bytes\s+(\d+)-(\d+)\/(\d+|\*)\s*$/i.exec(rangeHeader);
          if (!match) {
            await response.body.cancel().catch(() => {});
            throw new Error('Range応答のヘッダーが正しくありません。');
          }
          const rStart = Number(match[1]), rEnd = Number(match[2]);
          if (rStart !== start || rEnd < rStart || rEnd > end) {
            await response.body.cancel().catch(() => {});
            throw new Error('要求したバイト範囲と異なる応答が返されました。');
          }
          expected206Len = rEnd - rStart + 1;
        }
      }
      const advertised = Number(response.headers.get('content-length')) || 0;
      const limit = response.status === 200 ? Math.min(maxBytes, end + 1) : maxBytes;
      if (advertised > limit || (expected206Len !== null && advertised > 0 && advertised !== expected206Len)) {
        await response.body.cancel().catch(() => {});
        throw new Error('セグメント応答が上限または要求範囲と一致しません。');
      }
      const reader = response.body.getReader();
      const chunks = [];
      let received = 0;
      try {
        for (;;) {
          const { done, value } = await reader.read();
          if (done) break;
          received += value.length;
          if (received > limit) throw new Error('セグメント応答が上限を超えています。');
          chunks.push(Buffer.from(value));
        }
      } finally { await reader.cancel().catch(() => {}); }
      let buffer = Buffer.concat(chunks);
      if (response.status === 200) {
        if (buffer.length <= start) throw new Error('要求したバイト範囲が返されませんでした。');
        buffer = buffer.subarray(start, Math.min(buffer.length, end + 1));
      } else if (expected206Len !== null && buffer.length !== expected206Len) {
        throw new Error('要求したバイト範囲が途中で途切れました。');
      }
      if (!buffer.length) throw new Error('セグメントが空です。');
      return buffer;
    } catch (error) {
      if (signal?.aborted) throw signal.reason || error;
      if (error && error.stopBatch) throw error;
      lastError = error;
    }
  }
  throw lastError || new Error('Range取得に失敗しました。');
}

function CreateDashFrameExtractor({ fetch, ffmpeg, stream, referer, signal, maxSide = 1920, format = 'jpeg', extract }) {
  let headerPromise = null;

  async function loadHeader() {
    if (headerPromise) return headerPromise;
    headerPromise = (async () => {
      if (!stream || !Array.isArray(stream.urls) || !stream.urls.length) return null;
      const { initStart, initEnd, indexStart, indexEnd } = stream;
      if (![initStart, initEnd, indexStart, indexEnd].every(n => Number.isSafeInteger(n) && n >= 0)) return null;
      const minStart = Math.min(initStart, indexStart), maxEnd = Math.max(initEnd, indexEnd);
      let initBytes, indexBytes;
      // 初期化ヘッダと sidx が隣接・近接していれば 1 回の Range リクエストでまとめて取得する。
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
    })().catch(error => { headerPromise = null; throw error; });
    return headerPromise;
  }

  async function ExtractAt(seconds) {
    const header = await loadHeader();
    if (!header) return null;
    const seg = PickSegment(header.sidx, seconds);
    if (!seg || (seg.endByte - seg.startByte + 1) > MAX_SEGMENT_BYTES) return null;
    const segBytes = await FetchRange(fetch, stream.urls, seg.startByte, seg.endByte, referer, signal, MAX_SEGMENT_BYTES);
    const clip = Buffer.concat([header.initBytes, segBytes]);
    if (typeof extract === 'function') return extract(clip, seg);
    if (!ffmpeg) return null;
    const tmpFile = path.join(os.tmpdir(), `favecus-dash-thumb-${randomUUID()}.mp4`);
    try {
      await fs.promises.writeFile(tmpFile, clip, { flag: 'wx' });
      const seekOffset = Number.isFinite(seg.offsetInSegment) && seg.offsetInSegment > 0 ? seg.offsetInSegment : 0;
      return await LocalImage(ffmpeg, tmpFile, seekOffset, { maxSide, format, signal });
    } finally {
      await fs.promises.rm(tmpFile, { force: true }).catch(() => {});
    }
  }

  return { ExtractAt };
}

async function ExtractDashFrame(options, seconds) {
  return CreateDashFrameExtractor(options).ExtractAt(seconds);
}

// ダウンロード直後の高画質サムネイル判定（PC版・iPhone版と同一方針）：
// ・音声保存・動画保存のどちらも共通：既存表紙が正常（!flat）なら追加通信・動画探索を行わずそのまま維持する
//   （音声のみ保存時と動画追加保存時でサムネイルが変わったり別ファイルが増えたりするのを防ぐ）。
// ・表紙が未取得・不良（暗転・白飛び・単色等）のときだけ、動画保存ではローカル2段階探索（6→12候補）→必要に応じ1080p Range 1セグメント、
//   音声保存では代表3時点の1080p Range取得から最良1コマを1920px上限で採用する。
async function ImproveDownloadedThumbnail({ fetch, ffmpeg, analyze, image, file, kind, height = 0, duration = 0, thumbnailVideo = null, referer = '', signal, localExtract, dashExtractor }) {
  if (typeof analyze !== 'function') return { image: image || null, improved: false, source: 'cover' };
  const existing = image ? analyze(image) : null;

  if (kind === 'video') {
    if (existing && !existing.flat) {
      return { image, improved: true, source: 'cover' };
    }
    if (!file) return { image: image || null, improved: false, source: 'cover' };
    const extract = localExtract || ((target, seconds, opts) => LocalImage(ffmpeg, target, seconds, opts));
    const { stage1, stage2 } = CandidateStages(Number(duration));
    let best = null, foundStrongFace = false;
    const scan = async list => {
      let cursor = 0;
      const runWorker = async () => {
        while (cursor < list.length) {
          signal?.throwIfAborted?.();
          const seconds = list[cursor++];
          let frame = null;
          try { frame = await extract(file, seconds, { maxSide: 720, format: 'jpeg' }); } catch { continue; }
          if (!frame) continue;
          const info = analyze(frame);
          if (!info || info.flat) continue;
          if (info.strongFace ?? info.hasFace) foundStrongFace = true;
          if (!best || info.score > best.score) best = { image: frame, score: info.score, hasFace: !!info.hasFace, seconds };
        }
      };
      await Promise.all(Array.from({ length: Math.min(3, list.length) }, () => runWorker()));
    };
    await scan(stage1);
    if (!foundStrongFace && stage2.length) await scan(stage2);
    if (!best) return { image: image || null, improved: false, source: 'cover' };

    const wins = !existing || existing.flat || best.score > existing.score + COVER_BONUS;
    if (!wins) return { image, improved: true, source: 'cover' };

    // 保存動画より高画質な DASH ストリーム（例：360p保存に対して1080p）があるときは、勝った 1 箇所だけ Range 取得する。
    if (thumbnailVideo && Number(thumbnailVideo.height) > (Number(height) || 0)) {
      try {
        const extractor = dashExtractor || CreateDashFrameExtractor({ fetch, ffmpeg, stream: thumbnailVideo, referer, signal, maxSide: 1920, format: 'jpeg' });
        const hiRes = await extractor.ExtractAt(best.seconds);
        const hiInfo = hiRes ? analyze(hiRes) : null;
        if (hiRes && hiInfo && !hiInfo.flat && (!existing || existing.flat || hiInfo.score > existing.score + COVER_BONUS)) {
          return { image: hiRes, improved: true, source: 'dash-1080', seconds: best.seconds };
        }
      } catch (error) {
        if (signal?.aborted || error?.stopBatch) throw error;
      }
    }
    // 1080p Range 取得不可または元動画がすでに十分高画質なときは、ローカル動画の勝った 1 箇所を 1920px 上限で切り出す。
    try {
      const localHi = await extract(file, best.seconds, { maxSide: 1920, format: 'jpeg' });
      if (localHi) return { image: localHi, improved: true, source: 'local-video', seconds: best.seconds };
    } catch (error) {
      if (signal?.aborted) throw error;
    }
    return { image: best.image, improved: true, source: 'local-video', seconds: best.seconds };
  }

  if (kind === 'audio') {
    if (existing && !existing.flat) return { image, improved: true, source: 'cover' };
    if (!thumbnailVideo) return { image: image || null, improved: false, source: 'cover' };
    const extractor = dashExtractor || CreateDashFrameExtractor({ fetch, ffmpeg, stream: thumbnailVideo, referer, signal, maxSide: 1920, format: 'jpeg' });
    let best = null;
    for (const seconds of RepresentativeSeconds(duration)) {
      signal?.throwIfAborted?.();
      let frame = null;
      try { frame = await extractor.ExtractAt(seconds); }
      catch (error) { if (signal?.aborted || error?.stopBatch) throw error; continue; }
      if (!frame) continue;
      const info = analyze(frame);
      if (!info || info.flat) continue;
      if (!best || info.score > best.score) best = { image: frame, score: info.score, seconds };
    }
    if (best) return { image: best.image, improved: true, source: 'dash-audio-fallback', seconds: best.seconds };
    return { image: image || null, improved: false, source: 'cover' };
  }

  return { image: image || null, improved: false, source: 'cover' };
}

module.exports = { FetchRange, CreateDashFrameExtractor, ExtractDashFrame, ImproveDownloadedThumbnail, MAX_HEADER_BYTES, MAX_SEGMENT_BYTES };
