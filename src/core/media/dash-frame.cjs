'use strict';
// Bilibili DASH (fMP4) の 1080p 動画ストリームから、指定時刻の 1 セグメントだけを HTTP Range 取得して高画質 1 コマを切り出す（PC版）。
// 動画全体はダウンロードしない。Cookie は送信せず、許可済み配信先（MediaURL）のみへ接続する。
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { MediaURL } = require('../bilibili/bilibili-resolve.cjs');
const { ParseSidx, PickSegment } = require('./mp4-sidx.cjs');
const { SceneImage } = require('./thumbnail.cjs');
const { THUMBNAIL_RULE, ProbeTimes } = require('./thumbnail-rule.cjs');
const { COVER_VIEW, SceneView, ViewScene } = require('./shared-cover.cjs');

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

function CreateDashFrameExtractor({ fetch, ffmpeg, stream, referer, signal, extract }) {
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

  // 指定時刻を含む、再生できる1区間（ヘッダを付けたもの）。戻り値：{ bytes, start（区間の始まりの秒）, end, seek（区間の中での位置） } または null。
  async function ClipAt(seconds) {
    const header = await loadHeader();
    if (!header) return null;
    const seg = PickSegment(header.sidx, seconds);
    if (!seg || (seg.endByte - seg.startByte + 1) > MAX_SEGMENT_BYTES) return null;
    const segBytes = await FetchRange(fetch, stream.urls, seg.startByte, seg.endByte, referer, signal, MAX_SEGMENT_BYTES);
    return { bytes: Buffer.concat([header.initBytes, segBytes]), start: seg.startTime, end: seg.endTime, seek: seg.offsetInSegment > 0 ? seg.offsetInSegment : 0 };
  }

  async function ExtractAt(seconds, crop = null) {
    const clip = await ClipAt(seconds);
    if (!clip) return null;
    if (typeof extract === 'function') return extract(clip.bytes, clip);
    if (!ffmpeg) return null;
    const tmpFile = path.join(os.tmpdir(), `favecus-dash-thumb-${randomUUID()}.mp4`);
    try {
      await fs.promises.writeFile(tmpFile, clip.bytes, { flag: 'wx' });
      return await SceneImage(ffmpeg, tmpFile, clip.seek, { crop, signal });
    } finally {
      await fs.promises.rm(tmpFile, { force: true }).catch(() => {});
    }
  }

  return { ClipAt, ExtractAt };
}

// 配信から、選んだ1場面だけを高画質で取り出す。crop：切り抜く範囲（なければ null）。reference：手元の画質で取り出した、同じ時刻・同じ範囲の画像。同じ場面だと確かめられなければ null。取得に失敗したときは投げる。
// reference が null のとき（音声だけを保存した曲で、ほかの端末が選んだ場面を使うとき）は、確かめずに使う。
// same(a, b, { signal })：2枚が同じ場面か（ThumbnailPicker の Same）。
async function SharpScene({ fetch, ffmpeg, same, stream, seconds, crop = null, reference, referer = '', signal, extractor }) {
  const image = await (extractor || CreateDashFrameExtractor({ fetch, ffmpeg, stream, referer, signal })).ExtractAt(seconds, crop);
  return image && (reference === null || await same(image, reference, { signal })) ? image : null;
}

// 保存した直後の、サムネイルの決定。規則は thumbnail-rule.cjs（題名ロゴか人物がはっきり分かる画像を選ぶ）。
// ・動画の保存：保存したファイルを最初から最後まで調べる。選んだ1場面だけは、保存した画質より高画質な配信（1080pまで）があれば、そこから取り出す。
// ・音声だけの保存：公開されているサムネイルで題名も人物も分からないときだけ、最も低い画質の配信から、題名の出やすい時刻の数か所を部分取得して調べ、選んだ1場面だけを高画質で取り出す。
// 高画質の取得に失敗したとき（refused：制限の応答で、この一括保存では場面を取得しない）は、手元の画質で決めて pick.rough に場面の時刻（pick.crop に切り抜く範囲）を残し、あとで裏で取り直す。
// pick・same：ThumbnailPicker の Pick・Same。official：image が、公開されている動画のサムネイルのとき true。
// report：配信から取得できなかった理由（診断の記録用。黙って手元の画質に替えると、不具合に気づけない）。
// shared：ほかの端末が選んだ、この曲に使う決定（shared-cover.cjs。なければ null）。調べずに、同じ場面を取り出す。取り出せないときは自分で選ぶ（あとで裏でもう一度試す）。
// 戻り値：{ image, improved, source, seconds?, pick: { found, scanned, view?, scene?, rough?, crop? } }。image は、替えないとき今の画像のまま。view：画像がどの場面か（分からなければ、ない）。
const SHARP_HEIGHT = 1080, MAX_PROBE_FAILURES = 2;
async function ImproveDownloadedThumbnail({ fetch, ffmpeg, pick, same, image = null, official = false, file, kind, height = 0, duration = 0, thumbnailVideo = null, probeVideo = null, referer = '', signal, refused = false, shared = null, report = () => {}, localExtract = SceneImage, dashExtractor, probeExtractor }) {
  const published = official && IsPublishedImage(image), scene = shared && shared.view.at !== null ? { found: null, ...ViewScene(shared.view) } : null;
  const keep = (found, scanned) => ({ image, improved: !!image, source: 'cover', pick: { found, scanned, ...(published ? { view: COVER_VIEW } : {}) } });
  const extractorFor = stream => CreateDashFrameExtractor({ fetch, ffmpeg, stream, referer, signal });
  let failed = refused;
  const highQuality = async ({ seconds, crop }, reference) => {
    try { return await SharpScene({ fetch, ffmpeg, same, stream: thumbnailVideo, seconds, crop, reference, referer, signal, extractor: dashExtractor }); }
    catch (error) { if (signal?.aborted) throw error; report(error); if (error?.stopBatch) throw error; failed = true; return null; }
  };
  const settle = (chosen, scanned, local, better, source) => ({ image: better || local, improved: true, source: better ? 'dash-1080' : source, seconds: chosen.seconds, pick: { found: chosen.found, scanned, view: SceneView(chosen.seconds, chosen.crop), scene: true, ...(!better && failed ? { rough: chosen.seconds, ...(chosen.crop ? { crop: chosen.crop } : {}) } : {}) } });
  if (kind === 'video') {
    if (!file) return keep(null, false);
    if (shared && !scene && published) return keep(null, true);
    let chosen = null, local = null, better = null; const saved = Number(height) || 0;
    if (scene) {
      try { local = await localExtract(ffmpeg, file, scene.seconds, { crop: scene.crop, signal }); chosen = scene; }
      catch (error) { if (signal?.aborted) throw error; }
    }
    if (!chosen) {
      chosen = await pick({ image, official, file, duration, signal });
      if (chosen.use !== 'scene') return keep(chosen.found, true);
      local = await localExtract(ffmpeg, file, chosen.seconds, { crop: chosen.crop, signal });
    }
    if (thumbnailVideo && Number(thumbnailVideo.height) > saved) {
      try { better = await highQuality(chosen, local); }
      catch (error) {
        if (error?.stopBatch) { failed = true; error.fallback = settle(chosen, true, local, null, 'local-video'); }
        throw error;
      }
    }
    if (saved >= SHARP_HEIGHT) failed = false;
    return settle(chosen, true, local, better, 'local-video');
  }
  if (kind === 'audio') {
    if (shared && !scene && published) return keep(null, shared.grade === 1);
    if (scene && !refused && (dashExtractor || thumbnailVideo)) {
      const image = await highQuality(scene, null);
      if (image) return settle(scene, shared.grade === 1, null, image, 'dash-1080');
    }
    const cover = image ? await pick({ image, official, signal }) : null, stream = probeVideo || thumbnailVideo;
    if (cover?.found || !(stream || probeExtractor)) return keep(cover?.found || null, false);
    const extractor = probeExtractor || extractorFor(stream), folder = await fs.promises.mkdtemp(path.join(os.tmpdir(), 'favecus-scenes-')), clips = []; let failures = 0;
    try {
      for (const seconds of ProbeTimes(duration)) {
        signal?.throwIfAborted?.();
        if (clips.some(clip => seconds >= clip.offset && seconds < clip.end)) continue; // 取得済みの区間に含まれる
        try {
          const clip = await extractor.ClipAt(seconds); if (!clip || clips.some(known => known.offset === clip.start)) continue;
          const target = path.join(folder, `${clips.length}.mp4`); await fs.promises.writeFile(target, clip.bytes, { flag: 'wx' }); clips.push({ file: target, offset: clip.start, end: clip.end });
        } catch (error) { if (signal?.aborted) throw error; if (!failures) report(error); if (error?.stopBatch) throw error; if (++failures === MAX_PROBE_FAILURES) break; } // 1か所の失敗は飛ばす。続くときは通信できないとみなし、取得できた分から選ぶ
      }
      if (!clips.length) return keep(null, false);
      const chosen = await pick({ image, official, clips: clips.map(({ file: target, offset }) => ({ file: target, offset })), signal });
      if (chosen.use !== 'scene') return keep(chosen.found, false);
      const matched = clips.filter(item => item.offset <= chosen.seconds);
      const clip = matched.length ? matched.reduce((a, b) => b.offset > a.offset ? b : a) : clips[0];
      const local = await localExtract(ffmpeg, clip.file, Math.max(0, chosen.seconds - clip.offset), { crop: chosen.crop, signal });
      const wantsHigh = dashExtractor || (thumbnailVideo && Number(thumbnailVideo.height) > (Number(stream?.height) || 0));
      let better = null;
      if (wantsHigh) {
        try { better = await highQuality(chosen, local); }
        catch (error) {
          if (error?.stopBatch) { failed = true; error.fallback = settle(chosen, false, local, null, 'dash-probe'); }
          throw error;
        }
      }
      return settle(chosen, false, local, better, 'dash-probe');
    } finally { await fs.promises.rm(folder, { recursive: true, force: true }).catch(() => {}); }
  }
  return keep(null, false);
}

// 0.8.1までの版は、1080pの場面を取得できず、保存した動画の1コマを長辺1920pxへ引き伸ばして保存していた。その画像か（公開されているサムネイルではないので、今の画像として残さず、場面から選び直す）。
function IsEnlargedFrame(record, image) {
  if (record.kind !== 'video' || !record.thumbnailImproved || record.thumbnailPick || Number(record.height) >= SHARP_HEIGHT) return false;
  const bytes = Buffer.from(/^data:image\/jpeg;base64,(.*)$/s.exec(image || '')?.[1] || '', 'base64');
  if (!bytes.subarray(0, 400).includes('Lavc')) return false; // FFmpegで作った画像
  for (let i = 2; i + 9 < bytes.length && bytes[i] === 0xff; i += 2 + bytes.readUInt16BE(i + 2)) if (bytes[i + 1] >= 0xc0 && bytes[i + 1] <= 0xc3) return Math.max(bytes.readUInt16BE(i + 5), bytes.readUInt16BE(i + 7)) === 1920;
  return false;
}

// 公開されているサムネイルのまま（FFmpegで動画から作った画像ではない）か。古い版の記録は、場面から作った画像でも、サムネイルのURLが残っている。
const IsPublishedImage = image => !!image && !Buffer.from(String(image).slice(0, 1000).split(',')[1] || '', 'base64').includes('Lavc');
// 今の画像が、公開されている動画のサムネイルか（動画の場面から選んだ画像・先頭のコマではないか）。
function IsOfficialCover(record) {
  const pick = record.thumbnailPick;
  return /\/bfs\/archive\//.test(record.thumbnailURL || '') && (!pick || pick.rule === THUMBNAIL_RULE && !pick.scene);
}

module.exports = { IsEnlargedFrame, IsOfficialCover, IsPublishedImage, FetchRange, CreateDashFrameExtractor, SharpScene, ImproveDownloadedThumbnail, SHARP_HEIGHT, MAX_HEADER_BYTES, MAX_SEGMENT_BYTES };
