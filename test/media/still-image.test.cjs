'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { StillImageProbeStages, CompareFrameBitmaps } = require('../../src/core/media/mp4-sidx.cjs');
const { SelectStreams, SelectProbeVideo } = require('../../src/core/bilibili/bilibili-resolve.cjs');
const { DetectStillImageVideo } = require('../../src/core/media/still-image.cjs');
const { StillImageCache } = require('../../src/core/downloads/still-image-cache.cjs');
const { OfflineLibrary } = require('../../src/core/downloads/offline-library.cjs');

function BuildSidx({ timescale = 1000, entries = [] }) {
  const size = 32 + entries.length * 12;
  const buf = Buffer.alloc(size);
  buf.writeUInt32BE(size, 0);
  buf.write('sidx', 4, 'ascii');
  buf.writeUInt8(0, 8);
  buf.writeUInt32BE(1, 12);
  buf.writeUInt32BE(timescale, 16);
  buf.writeUInt32BE(0, 20);
  buf.writeUInt32BE(0, 24);
  buf.writeUInt16BE(0, 28);
  buf.writeUInt16BE(entries.length, 30);
  let cursor = 32;
  for (const e of entries) {
    buf.writeUInt32BE(e.size & 0x7fffffff, cursor);
    buf.writeUInt32BE(e.duration, cursor + 4);
    buf.writeUInt32BE(0x90000000, cursor + 8);
    cursor += 12;
  }
  return buf;
}

function MakeRgbImage(width, height, pixelFn) {
  const out = Buffer.alloc(width * height * 3);
  for (let y = 0; y < height; y++) {
    for (let x = 0; x < width; x++) {
      const [r, g, b] = pixelFn(x, y);
      const o = (y * width + x) * 3;
      out[o] = r;
      out[o + 1] = g;
      out[o + 2] = b;
    }
  }
  return out;
}

function MakeDashFixture(segmentCount = 10, segDurationMs = 20000, segSize = 120) {
  const initBytes = Buffer.alloc(80, 0x11);
  const sidxBytes = BuildSidx({
    timescale: 1000,
    entries: Array.from({ length: segmentCount }, () => ({ size: segSize, duration: segDurationMs }))
  });
  const segments = Array.from({ length: segmentCount }, (_, i) => Buffer.alloc(segSize, 0x20 + i));
  const full = Buffer.concat([initBytes, sidxBytes, ...segments]);
  const indexStart = initBytes.length;
  const indexEnd = indexStart + sidxBytes.length - 1;
  return {
    full,
    stream: {
      urls: ['https://upos.bilivideo.com/probe360.m4s'],
      height: 360,
      initStart: 0,
      initEnd: initBytes.length - 1,
      indexStart,
      indexEnd
    }
  };
}

test('StillImageProbeStages computes 2-stage timestamps and skips very short clips', () => {
  assert.deepEqual(StillImageProbeStages(0), { stage1: [], stage2: [] });
  assert.deepEqual(StillImageProbeStages(3.9), { stage1: [], stage2: [] });
  assert.deepEqual(StillImageProbeStages(200), { stage1: [50, 140], stage2: [20, 100, 180] });
  const short = StillImageProbeStages(10);
  assert.ok(short.stage1.length >= 2);
  assert.ok(short.stage2.length >= 2);
});

test('CompareFrameBitmaps allows compression noise and rejects subtitles, waveform edges, and scene changes', () => {
  const w = 160, h = 90;
  const base = MakeRgbImage(w, h, (x, y) => [Math.floor((x * 255) / w), Math.floor((y * 255) / h), 120]);
  const noisy = Buffer.from(base);
  for (let i = 0; i < noisy.length; i += 3) noisy[i] = Math.min(255, noisy[i] + 2);

  assert.equal(CompareFrameBitmaps(base, base, w, h, 3).same, true);
  assert.equal(CompareFrameBitmaps(base, noisy, w, h, 3).same, true);

  // 下部の歌詞・字幕変化（局所ブロック平均差分で検知）
  const subtitle = Buffer.from(base);
  for (let y = 76; y < 88; y++) {
    for (let x = 20; x < 140; x++) {
      const o = (y * w + x) * 3;
      subtitle[o] = 255; subtitle[o + 1] = 255; subtitle[o + 2] = 255;
    }
  }
  const subCmp = CompareFrameBitmaps(base, subtitle, w, h, 3);
  assert.equal(subCmp.same, false);
  assert.ok(subCmp.maxBlockMad > 10);

  // 左端のオーディオスペクトラム波形変化
  const wave = Buffer.from(base);
  for (let y = 10; y < 80; y++) {
    for (let x = 2; x < 16; x++) {
      const o = (y * w + x) * 3;
      wave[o] = 240; wave[o + 1] = 40; wave[o + 2] = 200;
    }
  }
  assert.equal(CompareFrameBitmaps(base, wave, w, h, 3).same, false);

  // 別シーン
  const scene2 = MakeRgbImage(w, h, (x, y) => [255 - Math.floor((x * 255) / w), 40, Math.floor((y * 255) / h)]);
  assert.equal(CompareFrameBitmaps(base, scene2, w, h, 3).same, false);
});

test('SelectStreams attaches the lowest-bandwidth 360p avc1 probeVideo to video and audio', () => {
  const info = {
    dash: {
      audio: [{ codecs: 'mp4a.40.2', bandwidth: 128000, baseUrl: 'https://upos.bilivideo.com/a.m4s' }],
      video: [
        { id: 16, height: 360, codecs: 'avc1.64001e', bandwidth: 450000, baseUrl: 'https://upos.bilivideo.com/360-hi.m4s', segment_base: { initialization: '0-800', index_range: '801-1500' } },
        { id: 16, height: 360, codecs: 'avc1.64001e', bandwidth: 250000, baseUrl: 'https://upos.bilivideo.com/360-lo.m4s', segment_base: { initialization: '0-800', index_range: '801-1500' } },
        { id: 64, height: 720, codecs: 'avc1.640028', bandwidth: 1200000, baseUrl: 'https://upos.bilivideo.com/720.m4s', segment_base: { initialization: '0-900', index_range: '901-2000' } },
        { id: 80, height: 1080, codecs: 'avc1.640028', bandwidth: 2000000, baseUrl: 'https://upos.bilivideo.com/1080.m4s', segment_base: { initialization: '0-900', index_range: '901-2000' } }
      ]
    }
  };
  const probe = SelectProbeVideo(info);
  assert.equal(probe.height, 360);
  assert.equal(probe.urls[0], 'https://upos.bilivideo.com/360-lo.m4s');

  const v720 = SelectStreams(info, 'video', 720);
  assert.equal(v720.probeVideo.height, 360);
  assert.equal(v720.probeVideo.urls[0], 'https://upos.bilivideo.com/360-lo.m4s');

  const audio = SelectStreams(info, 'audio', 720);
  assert.equal(audio.probeVideo.urls[0], 'https://upos.bilivideo.com/360-lo.m4s', '音声だけの保存でも、サムネイルの場面探しに使う');
});

test('DetectStillImageVideo aborts early on Stage 1 motion, confirms still image across all stages, checks in-segment motion, and propagates HTTP 412 stopBatch', async () => {
  const { full, stream } = MakeDashFixture();
  const w = 160, h = 90;
  const imgA = MakeRgbImage(w, h, (x, y) => [Math.floor((x * 200) / w), Math.floor((y * 200) / h), 100]);
  const imgB = MakeRgbImage(w, h, (x, y) => [200 - Math.floor((x * 200) / w), 180, 40]);

  const makeFetch = (ranges, statusOverride = null) => async (_url, opts) => {
    assert.equal(opts.credentials, 'omit');
    ranges.push(opts.headers.Range);
    if (statusOverride) return new Response('', { status: statusOverride });
    const [, s, e] = /^bytes=(\d+)-(\d+)$/.exec(opts.headers.Range);
    const slice = full.subarray(Number(s), Number(e) + 1);
    return new Response(slice, { status: 206, headers: { 'content-length': String(slice.length) } });
  };

  // 1) 第1段階で動きあり → 第2段階へ進まず即 false（header 1 + stage1 2 = 計3回通信）
  const r1 = [];
  const motion = await DetectStillImageVideo({
    fetch: makeFetch(r1),
    stream,
    duration: 200,
    referer: 'https://www.bilibili.com/video/BV1xx411c7mD/',
    decodeSegment: async (_clip, seg) => ({ segmentStart: seg.startByte, frames: [seg.startTime < 100 ? imgA : imgB] })
  });
  assert.equal(motion, false);
  assert.equal(r1.length, 3, '第1段階で動き検出したら第2段階を取得しない');

  // 2) 全5時点＋セグメント内2フレームとも一致 → true（header 1 + 5セグメント = 6回通信）
  const r2 = [];
  const still = await DetectStillImageVideo({
    fetch: makeFetch(r2),
    stream,
    duration: 200,
    referer: 'https://www.bilibili.com/video/BV1xx411c7mD/',
    decodeSegment: async (_clip, seg) => ({ segmentStart: seg.startByte, frames: [imgA, imgA] })
  });
  assert.equal(still, true);
  assert.equal(r2.length, 6);

  // 3) 同一セグメント内の先頭と末尾で変化がある場合は即 false（header 1 + 1セグメント = 2回通信）
  const r3 = [];
  const inSegMotion = await DetectStillImageVideo({
    fetch: makeFetch(r3),
    stream,
    duration: 200,
    referer: 'https://www.bilibili.com/video/BV1xx411c7mD/',
    decodeSegment: async (_clip, seg) => ({ segmentStart: seg.startByte, frames: [imgA, imgB] })
  });
  assert.equal(inSegMotion, false);
  assert.equal(r3.length, 2);

  // 4) HTTP 412 は stopBatch を維持したまま例外送出
  const r4 = [], reasons = [], report = error => reasons.push(error.httpStatus || error.message);
  await assert.rejects(
    () => DetectStillImageVideo({ fetch: makeFetch(r4, 412), stream, duration: 200, report }),
    err => err?.stopBatch === true
  );
  // 5) 判定できないとき（動画のまま保存する）も、理由を知らせる
  assert.equal(await DetectStillImageVideo({ fetch: async () => { throw new Error('通信に失敗'); }, stream, duration: 200, report }), null);
  assert.equal(await DetectStillImageVideo({ fetch: makeFetch([]), stream, duration: 200, report, decodeSegment: async () => { throw new Error('取り出せない'); } }), null);
  assert.equal(reasons.length, 3); assert.equal(reasons[0], 412); assert.equal(reasons[2], '取り出せない');
});

test('StillImageCache persists atomically, recovers from .bak, and quarantines corrupt JSON', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-still-cache-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'still-image-cache.json');

  const cache = new StillImageCache(file);
  assert.equal(cache.Get('bili:BV1a:p1'), null);
  cache.Set('bili:BV1a:p1', true);
  cache.Set('bili:BV1b:p1', false);
  assert.ok(fs.existsSync(`${file}.bak`), '.bak が生成される');

  const reloaded = new StillImageCache(file);
  assert.equal(reloaded.Get('bili:BV1a:p1'), true);
  assert.equal(reloaded.Get('bili:BV1b:p1'), false);

  // 本体破損時は .bak から復旧
  fs.writeFileSync(file, '{ broken', 'utf8');
  const fromBak = new StillImageCache(file);
  assert.equal(fromBak.Get('bili:BV1a:p1'), true);
  assert.ok(fs.readdirSync(dir).some(name => name.startsWith('still-image-cache.json.broken-')));

  // .bak もない破損は空初期化して退避
  fs.rmSync(`${file}.bak`, { force: true });
  fs.writeFileSync(file, '{ broken2', 'utf8');
  const empty = new StillImageCache(file);
  assert.equal(empty.Get('bili:BV1a:p1'), null);
});

test('OfflineLibrary falls back to audio (M4A) for still-image videos when enabled and bypasses for single video saves', async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-still-offline-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const fakeFfmpeg = path.join(dir, 'ffmpeg.exe');
  fs.writeFileSync(fakeFfmpeg, 'stub');

  const stillCache = new StillImageCache(path.join(dir, 'still-cache.json'));
  const transferredUrls = [];
  let resolveCalls = 0;
  let detectCalls = 0;

  const lib = new OfflineLibrary({
    directory: path.join(dir, 'dl'),
    settingsFile: path.join(dir, 'settings.json'),
    stillImageCache: stillCache,
    fetch: async () => new Response(''),
    ffmpeg: fakeFfmpeg,
    resolve: async (_entry, kind, _signal, { height = 720 } = {}) => {
      resolveCalls++;
      return {
        layout: 'dash',
        kind,
        height: kind === 'video' ? height : 0,
        duration: 180,
        url: 'https://www.bilibili.com/video/BV1xx411c7mD/',
        aliases: ['https://www.bilibili.com/video/BV1xx411c7mD/'],
        thumbnailURL: '',
        streams: kind === 'video'
          ? [
              { urls: ['https://upos.bilivideo.com/v720.m4s'], size: 1000, ext: 'mp4' },
              { urls: ['https://upos.bilivideo.com/a128.m4s'], size: 200, ext: 'm4a' }
            ]
          : [{ urls: ['https://upos.bilivideo.com/a128.m4s'], size: 200, ext: 'm4a' }],
        probeVideo: { urls: ['https://upos.bilivideo.com/v360.m4s'], height: 360, initStart: 0, initEnd: 10, indexStart: 11, indexEnd: 30 }
      };
    },
    detectStillImage: async ({ plan }) => {
      detectCalls++;
      assert.equal(plan.probeVideo.height, 360);
      return true;
    },
    transfer: async (_fetch, stream, file) => {
      transferredUrls.push(stream.urls[0]);
      fs.writeFileSync(file, 'media-bytes');
      return 11;
    },
    assemble: async (_ffmpeg, _plan, _files, output) => {
      fs.writeFileSync(output, 'assembled-media');
      return 180;
    },
    changed: () => {}
  });

  const entry = { type: 'bilibili', title: '1枚絵サントラ', videoId: 'BV1xx411c7mD', part: 1, url: 'https://www.bilibili.com/video/BV1xx411c7mD/' };

  // 1) 一括保存で audioForStillVideo: true → 追加 resolve なしで音声のみ（M4A）保存
  lib.Start([entry], { kind: 'video', height: 720, playlistId: 'p1', playlistName: 'テスト', audioForStillVideo: true });
  await lib.done;
  assert.equal(lib.job.completed, 1);
  assert.equal(lib.job.stillAudioCount, 1);
  assert.equal(resolveCalls, 1, '追加の Bilibili resolve を発生させない');
  assert.equal(detectCalls, 1);
  assert.deepEqual(transferredUrls, ['https://upos.bilivideo.com/a128.m4s'], '映像はダウンロードせず音声のみ取得');
  assert.ok(lib.Find(entry, 'audio', true), '音声レコードが保存されている');
  assert.equal(lib.Find(entry, 'video', true), null, '動画レコードは作られない');
  assert.equal(stillCache.Get(lib.StillCacheKey(entry)), true);

  // 2) 2回目の一括保存（audioForStillVideo: true）→ キャッシュ＋音声保存済みなので完全スキップ
  lib.Start([entry], { kind: 'video', height: 720, playlistId: 'p1', playlistName: 'テスト', audioForStillVideo: true });
  await lib.done;
  assert.equal(lib.job.skipped, 1);
  assert.equal(resolveCalls, 1);
  assert.equal(detectCalls, 1);

  // 3) 個別1曲の動画保存（entryId あり・audioForStillVideo: true でもバイパス）→ 動画として保存可能
  lib.Start([entry], { kind: 'video', height: 720, playlistId: 'p1', playlistName: 'テスト', entryId: 'e1', audioForStillVideo: true });
  await lib.done;
  assert.equal(lib.job.completed, 1);
  assert.equal(lib.job.stillAudioCount, 0);
  assert.equal(detectCalls, 1, '個別保存では1枚絵判定を呼ばない');
  assert.ok(lib.Find(entry, 'video', true), '動画レコードが保存されている');
});
