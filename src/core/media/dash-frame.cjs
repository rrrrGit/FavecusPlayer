'use strict';
// Bilibili DASH (fMP4) の 1080p 動画ストリームから、指定時刻の 1 セグメントだけを HTTP Range 取得して高画質 1 コマを切り出す（PC版）。
// 動画全体はダウンロードしない。Cookie は送信せず、許可済み配信先（MediaURL）のみへ接続する。
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { MediaURL } = require('../bilibili/bilibili-resolve.cjs');
const { ParseSidx, PickSegment } = require('./mp4-sidx.cjs');
const { LocalImage } = require('./thumbnail.cjs');
const { SceneTimes } = require('./thumbnail-rule.cjs');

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

// 配信から、選んだ1場面だけを高画質で取り出す。選んだ場面と同じ条件（不良でない・顔がある）を満たさないときは null。取得に失敗したときは投げる。
async function SharpScene({ fetch, ffmpeg, pick, stream, seconds, face, referer = '', signal, extractor }) {
  const image = await (extractor || CreateDashFrameExtractor({ fetch, ffmpeg, stream, referer, signal, maxSide: 1920, format: 'jpeg' })).ExtractAt(seconds);
  if (!image) return null;
  const checked = await pick({ frames: [{ seconds, image }], signal });
  return checked.use === 'scene' && (!face || face === 'real' || checked.face === face) ? image : null;
}

// 保存した直後の、サムネイルの決定。規則は thumbnail-rule.cjs（表紙に顔があれば表紙 → 動画の中の顔のある場面 → 表紙）。
// ・動画の保存：保存したファイルの中を調べる。選んだ1場面だけは、保存した画質より高画質な配信（1080pまで）があれば、そこから取り出す。
// ・音声だけの保存：表紙に顔がないときだけ、最も低い画質の配信から数場面を部分取得して調べ、選んだ1場面だけを高画質で取り出す。
// 高画質の取得に失敗したとき（refused：制限の応答で、この一括保存では場面を取得しない）は、手元の画質で決めて pick.rough に場面の時刻を残し、あとで裏で取り直す。
// pick：ThumbnailPicker の Pick。report：配信から取得できなかった理由（診断の記録用。黙って手元の画質に替えると、不具合に気づけない）。戻り値：{ image, improved, source, seconds?, pick: { face, scanned, rough? } }。image は、替えないとき表紙のまま。
const AUDIO_SCENES = 8, SHARP_HEIGHT = 1080;
async function ImproveDownloadedThumbnail({ fetch, ffmpeg, pick, image = null, file, kind, height = 0, duration = 0, thumbnailVideo = null, probeVideo = null, referer = '', signal, refused = false, report = () => {}, localExtract, dashExtractor, probeExtractor }) {
  const keep = (face, scanned) => ({ image, improved: !!image, source: 'cover', pick: { face, scanned } });
  const extractorFor = stream => CreateDashFrameExtractor({ fetch, ffmpeg, stream, referer, signal, maxSide: 1920, format: 'jpeg' });
  let failed = refused;
  const highQuality = async (seconds, face) => {
    try { return await SharpScene({ fetch, ffmpeg, pick, stream: thumbnailVideo, seconds, face, referer, signal, extractor: dashExtractor }); }
    catch (error) { if (signal?.aborted) throw error; report(error); if (error?.stopBatch) throw error; failed = true; return null; }
  };
  if (kind === 'video') {
    if (!file) return keep(null, false);
    const chosen = await pick({ image, file, duration, signal });
    if (chosen.use !== 'scene') return keep(chosen.face, true);
    const result = { improved: true, seconds: chosen.seconds, pick: { face: chosen.face, scanned: true } };
    if (thumbnailVideo && Number(thumbnailVideo.height) > (Number(height) || 0)) {
      const frame = await highQuality(chosen.seconds, chosen.face);
      if (frame) return { ...result, image: frame, source: 'dash-1080' };
    }
    if (failed && (Number(height) || 0) < SHARP_HEIGHT) result.pick.rough = chosen.seconds;
    const extract = localExtract || ((target, seconds, options) => LocalImage(ffmpeg, target, seconds, options));
    return { ...result, image: await extract(file, chosen.seconds, { maxSide: 1920, format: 'jpeg', signal }), source: 'local-video' };
  }
  if (kind === 'audio') {
    const cover = image ? await pick({ image, signal }) : null, stream = probeVideo || thumbnailVideo;
    if (cover?.face || !(stream || probeExtractor)) return keep(cover?.face || null, false);
    const extractor = probeExtractor || extractorFor(stream), frames = []; let reported = false;
    for (const seconds of SceneTimes(duration, AUDIO_SCENES)) {
      signal?.throwIfAborted?.();
      try { const frame = await extractor.ExtractAt(seconds); if (frame) frames.push({ seconds, image: frame }); }
      catch (error) { if (signal?.aborted) throw error; if (!reported) report(error); reported = true; if (error?.stopBatch) throw error; }
    }
    if (!frames.length) return keep(null, false);
    const chosen = await pick({ image, frames, signal });
    if (chosen.use !== 'scene') return keep(chosen.face, false);
    const better = thumbnailVideo && stream !== thumbnailVideo || dashExtractor ? await highQuality(chosen.seconds, chosen.face) : null;
    return { image: better || frames.find(frame => frame.seconds === chosen.seconds).image, improved: true, source: better ? 'dash-1080' : 'dash-probe', seconds: chosen.seconds, pick: { face: chosen.face, scanned: false, ...(!better && failed ? { rough: chosen.seconds } : {}) } };
  }
  return keep(null, false);
}

// 0.8.1までの版は、1080pの場面を取得できず、保存した動画の1コマを長辺1920pxへ引き伸ばして保存していた。その画像か（公開されているサムネイルではないので、表紙として残さず、場面から選び直す）。
function IsEnlargedFrame(record, image) {
  if (record.kind !== 'video' || !record.thumbnailImproved || record.thumbnailPick || Number(record.height) >= SHARP_HEIGHT) return false;
  const bytes = Buffer.from(/^data:image\/jpeg;base64,(.*)$/s.exec(image || '')?.[1] || '', 'base64');
  if (!bytes.subarray(0, 400).includes('Lavc')) return false; // FFmpegで作った画像
  for (let i = 2; i + 9 < bytes.length && bytes[i] === 0xff; i += 2 + bytes.readUInt16BE(i + 2)) if (bytes[i + 1] >= 0xc0 && bytes[i + 1] <= 0xc3) return Math.max(bytes.readUInt16BE(i + 5), bytes.readUInt16BE(i + 7)) === 1920;
  return false;
}

module.exports = { IsEnlargedFrame, FetchRange, CreateDashFrameExtractor, ExtractDashFrame, SharpScene, ImproveDownloadedThumbnail, SHARP_HEIGHT, MAX_HEADER_BYTES, MAX_SEGMENT_BYTES };
