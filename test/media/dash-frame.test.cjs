'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { THUMBNAIL_RULE, SceneTimes } = require('../../src/core/media/thumbnail-rule.cjs');
const { ParseByteRange, ParseSidx, PickSegment } = require('../../src/core/media/mp4-sidx.cjs');
const { SelectStreams } = require('../../src/core/bilibili/bilibili-resolve.cjs');
const { CreateDashFrameExtractor, ImproveDownloadedThumbnail } = require('../../src/core/media/dash-frame.cjs');
const { OfflineLibrary } = require('../../src/core/downloads/offline-library.cjs');

function BuildSidx({ version = 0, timescale = 1000, earliest = 0, firstOffset = 0, entries = [] }) {
  const headerLen = version === 0 ? 32 : 40;
  const size = headerLen + entries.length * 12;
  const buf = Buffer.alloc(size);
  buf.writeUInt32BE(size, 0);
  buf.write('sidx', 4, 'ascii');
  buf.writeUInt8(version, 8);
  buf.writeUInt32BE(1, 12); // reference_ID
  buf.writeUInt32BE(timescale, 16);
  let cursor = 20;
  if (version === 0) {
    buf.writeUInt32BE(earliest, cursor);
    buf.writeUInt32BE(firstOffset, cursor + 4);
    cursor += 8;
  } else {
    buf.writeBigUInt64BE(BigInt(earliest), cursor);
    buf.writeBigUInt64BE(BigInt(firstOffset), cursor + 8);
    cursor += 16;
  }
  buf.writeUInt16BE(0, cursor);
  buf.writeUInt16BE(entries.length, cursor + 2);
  cursor += 4;
  for (const e of entries) {
    const w0 = (((e.refType || 0) & 1) << 31) | (e.size & 0x7fffffff);
    buf.writeUInt32BE(w0 >>> 0, cursor);
    buf.writeUInt32BE(e.duration, cursor + 4);
    buf.writeUInt32BE(0x90000000, cursor + 8);
    cursor += 12;
  }
  return buf;
}

const PNG_1X1 = Buffer.from('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+aYl8AAAAASUVORK5CYII=', 'base64');
const PNG_DATA_URL = `data:image/png;base64,${PNG_1X1.toString('base64')}`;

test('ParseByteRange and ParseSidx (v0 and v1) resolve exact segment byte offsets', () => {
  assert.deepEqual(ParseByteRange('0-980'), { start: 0, end: 980 });
  assert.equal(ParseByteRange('980-10'), null);
  assert.equal(ParseByteRange('0-9999999', 1024), null);

  const sidxV0 = BuildSidx({
    version: 0,
    timescale: 1000,
    earliest: 0,
    firstOffset: 0,
    entries: [
      { size: 5000, duration: 4000 },
      { size: 7000, duration: 5000 },
      { size: 6000, duration: 4000 }
    ]
  });
  const parsed0 = ParseSidx(sidxV0, 1999);
  assert.equal(parsed0.segments.length, 3);
  assert.deepEqual(parsed0.segments[0], { startTime: 0, endTime: 4, startByte: 2000, endByte: 6999 });
  assert.deepEqual(parsed0.segments[1], { startTime: 4, endTime: 9, startByte: 7000, endByte: 13999 });
  assert.deepEqual(parsed0.segments[2], { startTime: 9, endTime: 13, startByte: 14000, endByte: 19999 });

  const pick = PickSegment(parsed0, 6.5);
  assert.equal(pick.startByte, 7000);
  assert.equal(pick.endByte, 13999);
  assert.equal(pick.offsetInSegment, 2.5);
  assert.equal(PickSegment(parsed0, 999).startByte, 14000);

  const sidxV1 = BuildSidx({
    version: 1,
    timescale: 90000,
    earliest: 90000,
    firstOffset: 100,
    entries: [
      { size: 4000, duration: 180000 },
      { size: 3000, duration: 180000 }
    ]
  });
  const parsed1 = ParseSidx(sidxV1, 999);
  assert.equal(parsed1.segments[0].startByte, 1100);
  assert.equal(parsed1.segments[0].startTime, 1);
  assert.equal(parsed1.segments[0].endTime, 3);
});

test('SelectStreams attaches highest <=1080p thumbnailVideo when segment_base is present even for 360p or audio', () => {
  const info = {
    dash: {
      audio: [{ codecs: 'mp4a.40.2', bandwidth: 128000, baseUrl: 'https://upos.bilivideo.com/a.m4s' }],
      video: [
        { id: 16, height: 360, codecs: 'avc1.64001e', bandwidth: 300000, baseUrl: 'https://upos.bilivideo.com/360.m4s', segment_base: { initialization: '0-800', index_range: '801-1500' } },
        { id: 80, height: 1080, codecs: 'avc1.640028', bandwidth: 2500000, baseUrl: 'https://upos.bilivideo.com/1080-hi.m4s', segment_base: { initialization: '0-900', index_range: '901-2000' } },
        { id: 80, height: 1080, codecs: 'avc1.640028', bandwidth: 1600000, baseUrl: 'https://upos.bilivideo.com/1080-lo.m4s', SegmentBase: { Initialization: '0-900', indexRange: '901-1999' } },
        { id: 112, height: 2160, codecs: 'avc1.640033', bandwidth: 9000000, baseUrl: 'https://upos.bilivideo.com/4k.m4s', segment_base: { initialization: '0-900', index_range: '901-2000' } }
      ]
    }
  };
  const v360 = SelectStreams(info, 'video', 360);
  assert.equal(v360.height, 360);
  assert.equal(v360.thumbnailVideo.height, 1080);
  assert.equal(v360.thumbnailVideo.urls[0], 'https://upos.bilivideo.com/1080-lo.m4s');
  assert.equal(v360.thumbnailVideo.initEnd, 900);
  assert.equal(v360.thumbnailVideo.indexEnd, 1999);

  const audio = SelectStreams(info, 'audio', 720);
  assert.equal(audio.streams.length, 1);
  assert.equal(audio.thumbnailVideo.height, 1080);
});

test('CreateDashFrameExtractor performs 1 combined header Range + 1 segment Range without cookies', async () => {
  const initBytes = Buffer.alloc(100, 0x11);
  const sidxBytes = BuildSidx({
    version: 0,
    timescale: 1000,
    entries: [
      { size: 200, duration: 5000 },
      { size: 300, duration: 5000 }
    ]
  });
  const seg0 = Buffer.alloc(200, 0x22);
  const seg1 = Buffer.alloc(300, 0x33);
  const full = Buffer.concat([initBytes, sidxBytes, seg0, seg1]);
  const indexStart = initBytes.length;
  const indexEnd = indexStart + sidxBytes.length - 1;

  const ranges = [];
  const fakeFetch = async (url, opts) => {
    assert.equal(opts.credentials, 'omit');
    assert.equal(opts.headers.Referer, 'https://www.bilibili.com/video/BV1xx411c7mD/');
    ranges.push(opts.headers.Range);
    const [, s, e] = /^bytes=(\d+)-(\d+)$/.exec(opts.headers.Range);
    const slice = full.subarray(Number(s), Number(e) + 1);
    return new Response(slice, { status: 206, headers: { 'content-length': String(slice.length) } });
  };

  let receivedClip = null;
  const extractor = CreateDashFrameExtractor({
    fetch: fakeFetch,
    stream: { urls: ['https://upos.bilivideo.com/v1080.m4s'], height: 1080, initStart: 0, initEnd: initBytes.length - 1, indexStart, indexEnd },
    referer: 'https://www.bilibili.com/video/BV1xx411c7mD/',
    extract: clip => { receivedClip = clip; return PNG_DATA_URL; }
  });

  const out = await extractor.ExtractAt(7.2);
  assert.equal(out, PNG_DATA_URL);
  assert.equal(ranges.length, 2, 'header 1回 + 該当セグメント 1回のみ');
  assert.equal(ranges[0], `bytes=0-${indexEnd}`);
  assert.equal(ranges[1], `bytes=${indexEnd + 1 + 200}-${indexEnd + 1 + 200 + 300 - 1}`);
  assert.deepEqual(receivedClip, Buffer.concat([initBytes, seg1]));
});

test('ImproveDownloadedThumbnail keeps the cover unless the saved video has a better scene, and takes only that scene in high quality', async () => {
  const dash = [], local = [], asked = [];
  const base = {
    file: '/v.mp4', kind: 'video', height: 360, duration: 200, image: 'cover',
    thumbnailVideo: { urls: ['https://upos.bilivideo.com/1080.m4s'], height: 1080 },
    dashExtractor: { async ExtractAt(seconds) { dash.push(seconds); return `dash-${seconds}`; } },
    localExtract: async (_file, seconds, { maxSide }) => { local.push([seconds, maxSide]); return `local-${seconds}`; }
  };
  const run = (answers, extra = {}) => {
    dash.length = local.length = asked.length = 0;
    return ImproveDownloadedThumbnail({ ...base, pick: async request => { asked.push(request); const answer = answers[asked.length - 1]; if (answer instanceof Error) throw answer; return answer; }, ...extra });
  };
  const scene = (seconds, face) => ({ use: 'scene', seconds, face, flat: false }), cover = face => ({ use: 'cover', seconds: null, face, flat: false });

  // 表紙に顔がある・動画にも顔がない：表紙のまま。通信も切り出しもしない
  for (const face of ['anime', null]) {
    const kept = await run([cover(face)]);
    assert.deepEqual([kept.image, kept.source, kept.pick], ['cover', 'cover', { face, scanned: true }]);
    assert.deepEqual([dash, local, asked.length], [[], [], 1]);
  }
  assert.equal(asked[0].file, '/v.mp4'); assert.equal(asked[0].image, 'cover');

  // 動画の中に顔：その1場面だけを高画質で取り出し、もう一度確かめてから使う
  const high = await run([scene(82, 'anime'), scene(82, 'anime')]);
  assert.deepEqual([high.image, high.source, high.pick], ['dash-82', 'dash-1080', { face: 'anime', scanned: true }]);
  assert.deepEqual([dash, local], [[82], []]);
  assert.deepEqual(asked[1].frames, [{ seconds: 82, image: 'dash-82' }]);

  // 高画質の場面に顔が残っていない・不良・取得できない：保存した動画から取り出す
  for (const answer of [scene(82, null), { use: 'none', seconds: null, face: null, flat: true }]) {
    const fallback = await run([scene(82, 'anime'), answer]);
    assert.deepEqual([fallback.image, fallback.source], ['local-82', 'local-video']);
    assert.deepEqual(local, [[82, 1920]]);
  }
  const failed = await run([scene(82, 'anime')], { dashExtractor: { async ExtractAt() { throw new Error('404'); } } });
  assert.equal(failed.image, 'local-82'); assert.equal(failed.pick.rough, 82, 'あとで裏で取り直す');
  assert.equal('rough' in high.pick, false); assert.equal('rough' in (await run([scene(82, 'anime'), scene(82, null)])).pick, false);
  // 制限の応答のあと（配信先を渡されない）：手元の画質で決めて、あとで取り直す
  const later = await run([scene(82, 'anime')], { thumbnailVideo: null, refused: true }); assert.deepEqual([later.image, later.pick.rough, dash], ['local-82', 82, []]);
  // 制限の応答は、握りつぶさずに伝える
  await assert.rejects(run([scene(82, 'anime')], { dashExtractor: { async ExtractAt() { throw Object.assign(new Error('412'), { stopBatch: true }); } } }), /412/);

  // 保存した画質が配信と同じなら、通信しない
  const same = await run([scene(82, 'real')], { height: 1080 });
  assert.deepEqual([same.image, dash], ['local-82', []]);
});

test('ImproveDownloadedThumbnail looks into the stream for audio only when the cover has no face', async () => {
  const probe = [], dash = [], asked = [];
  const base = {
    kind: 'audio', image: 'cover', duration: 200, thumbnailVideo: { height: 1080 }, probeVideo: { height: 360 },
    probeExtractor: { async ExtractAt(seconds) { probe.push(seconds); if (probe.length === 2) throw new Error('timeout'); return `probe-${seconds}`; } },
    dashExtractor: { async ExtractAt(seconds) { dash.push(seconds); return `dash-${seconds}`; } }
  };
  const run = (answers, extra = {}) => { probe.length = dash.length = asked.length = 0; return ImproveDownloadedThumbnail({ ...base, pick: async request => { asked.push(request); return answers[asked.length - 1]; }, ...extra }); };
  const cover = face => ({ use: 'cover', seconds: null, face, flat: false });

  const kept = await run([cover('real')]);
  assert.deepEqual([kept.image, kept.pick, probe, dash], ['cover', { face: 'real', scanned: false }, [], []]);

  // 顔がない：低い画質で8場面を調べ（取得できない場面は飛ばす）、選んだ1場面だけを高画質で取得
  const times = SceneTimes(200, 8), found = { use: 'scene', seconds: times[3], face: 'anime', flat: false };
  const better = await run([cover(null), found, found]);
  assert.deepEqual(probe, times); assert.equal(asked[1].frames.length, 7); assert.equal(asked[1].image, 'cover');
  assert.deepEqual([better.image, better.source, better.pick], [`dash-${times[3]}`, 'dash-1080', { face: 'anime', scanned: false }]);
  assert.deepEqual(dash, [times[3]]);
  const low = await run([cover(null), found, cover(null)]);
  assert.deepEqual([low.image, low.source], [`probe-${times[3]}`, 'dash-probe']);

  assert.equal('rough' in low.pick, false);
  const slow = await run([cover(null), found], { dashExtractor: { async ExtractAt() { throw new Error('timeout'); } } }); assert.deepEqual([slow.source, slow.pick.rough], ['dash-probe', times[3]]);

  const none = await run([cover(null), cover(null)]);
  assert.deepEqual([none.image, none.pick, dash], ['cover', { face: null, scanned: false }, []]);
  const offline = await run([cover(null)], { probeExtractor: { async ExtractAt() { return null; } } });
  assert.equal(offline.image, 'cover'); assert.equal(asked.length, 1);
  await assert.rejects(run([cover(null)], { probeExtractor: { async ExtractAt() { throw Object.assign(new Error('412'), { stopBatch: true }); } } }), /412/);
  const stream = await run([cover(null)], { probeExtractor: null, probeVideo: null, thumbnailVideo: null });
  assert.deepEqual([stream.image, asked.length], ['cover', 1], '配信先がなければ表紙のまま');
});

test('after a refused request the rest of the job saves songs without fetching scenes, and a shared picture survives', async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-refused-')); t.after(() => fs.rmSync(dir, { recursive: true, force: true })); const ffmpeg = path.join(dir, 'ffmpeg.exe'); fs.writeFileSync(ffmpeg, 'stub');
  const calls = []; let refuseCover = false, coverURL = 'https://i0.hdslb.com/bfs/storyff/a.png';
  const lib = new OfflineLibrary({
    directory: path.join(dir, 'dl'), settingsFile: path.join(dir, 'settings.json'), ffmpeg, concurrency: 1, fetch: async () => new Response(PNG_1X1),
    libraryData: () => ({ settings: {}, playlists: [{ id: 'p1', name: 'List', entries: [] }], videoAliases: [] }),
    resolve: async (entry, kind) => ({ layout: 'dash', kind, height: kind === 'video' ? 360 : null, duration: 120, url: entry.url, aliases: [entry.url], thumbnailURL: coverURL, thumbnailVideo: { height: 1080 }, probeVideo: { height: 360 }, streams: Array(kind === 'video' ? 2 : 1).fill({ urls: ['https://upos.bilivideo.com/a.m4s'], size: 50 }) }),
    transfer: async (_fetch, _stream, file) => { fs.writeFileSync(file, 'media'); return 5; }, assemble: async (_ffmpeg, _plan, _files, output) => { fs.writeFileSync(output, 'assembled'); return 120; },
    thumbnail: async () => { if (refuseCover) throw Object.assign(new Error('412'), { stopBatch: true, httpStatus: 412 }); return PNG_DATA_URL; },
    improveCover: async ({ plan, coverData }) => { calls.push(!!plan.probeVideo); if (plan.probeVideo) throw Object.assign(new Error('412'), { stopBatch: true }); return { image: coverData, improved: true, pick: { face: null, scanned: false } }; }
  });
  t.after(() => lib.cleanup.Dispose());
  const entries = ['BV1xx411c7mD', 'BV1GJ411x7h7', 'BV1Q541167Qg'].map((videoId, i) => ({ id: `e${i}`, type: 'bilibili', title: videoId, url: `https://www.bilibili.com/video/${videoId}/`, videoId, part: 1, playlistId: 'p1' }));
  const save = async (list, kind) => { lib.Start(list, { kind, height: 360, playlistId: 'p1', playlistName: 'List' }); await lib.done; assert.equal(lib.job.status, 'completed'); };
  await save(entries, 'audio');
  assert.deepEqual(calls, [true, false, false, false], '制限のあとは、場面を取得しない'); for (const entry of entries) assert.equal(lib.Find(entry, 'audio', true).thumbnailPick.face, null);

  // 前の規則の音声があり、動画の保存で公開サムネイルの取得が断られたとき：音声と同じ画像を使う
  const [entry] = entries, audio = lib.Find(entry, 'audio', true), { path: _path, thumbnailPick: _pick, ...old } = audio; lib.records.set(audio.token, old); lib.CommitRecords(new Map(lib.records));
  refuseCover = true; coverURL = 'https://i0.hdslb.com/bfs/archive/public.png'; calls.length = 0; await save([entry], 'video');
  const video = lib.Find(entry, 'video', true); assert.equal(video.thumbnail.file, audio.thumbnail.file); lib.FlushCleanup(); assert.equal(lib.Cover(video.token), PNG_DATA_URL); assert.deepEqual(calls, [false]);
});

test('OfflineLibrary SaveEntry stores upgraded 1080p thumbnail and marks thumbnailImproved', async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-dash-off-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const fakeFfmpeg = path.join(dir, 'ffmpeg.exe');
  fs.writeFileSync(fakeFfmpeg, 'stub');

  const upgradedJpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 0xff, 0xd9]);
  const upgradedUrl = `data:image/jpeg;base64,${upgradedJpeg.toString('base64')}`;

  const lib = new OfflineLibrary({
    directory: path.join(dir, 'dl'),
    settingsFile: path.join(dir, 'settings.json'),
    fetch: async () => new Response(PNG_1X1),
    ffmpeg: fakeFfmpeg,
    resolve: async () => ({
      layout: 'dash',
      kind: 'video',
      height: 360,
      duration: 120,
      url: 'https://www.bilibili.com/video/BV1xx411c7mD/',
      aliases: ['https://www.bilibili.com/video/BV1xx411c7mD/'],
      thumbnailURL: 'https://i0.hdslb.com/cover.png',
      streams: [{ urls: ['https://upos.bilivideo.com/v.m4s'], size: 100 }],
      thumbnailVideo: { urls: ['https://upos.bilivideo.com/1080.m4s'], height: 1080, initStart: 0, initEnd: 10, indexStart: 11, indexEnd: 50 }
    }),
    transfer: async (_fetch, _stream, file) => { fs.writeFileSync(file, 'video-bytes'); return 11; },
    assemble: async (_ffmpeg, _plan, _files, output) => { fs.writeFileSync(output, 'assembled-mp4'); return 120; },
    thumbnail: async () => PNG_DATA_URL,
    improveCover: async ({ plan, coverData }) => {
      assert.equal(plan.thumbnailVideo.height, 1080);
      assert.equal(coverData, PNG_DATA_URL);
      return { image: upgradedUrl, improved: true, source: 'dash-1080' };
    }
  });

  const entry = { id: 'e1', type: 'bilibili', title: 'Test', url: 'https://www.bilibili.com/video/BV1xx411c7mD/', videoId: 'BV1xx411c7mD', part: 1, playlistId: 'p1' };
  lib.Start([entry], { kind: 'video', height: 360, playlistId: 'p1', playlistName: 'List' });
  await lib.done;
  assert.equal(lib.job.status, 'completed');
  const saved = lib.Find(entry, 'video', true);
  assert.ok(saved);
  assert.equal(saved.thumbnailImproved, true);
  assert.equal(lib.Cover(saved.token), upgradedUrl);
  // 差し替え前の旧 PNG カバーが残骸として残っていないこと
  const folder = path.dirname(saved.path);
  const thumbs = fs.readdirSync(folder).filter(n => n.includes('.thumbnail-'));
  assert.equal(thumbs.length, 1);
  assert.ok(thumbs[0].endsWith('.jpeg'));
});

test('Adding video after audio preserves the exact same cover image and keeps a single thumbnail file on disk', async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-same-cover-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const fakeFfmpeg = path.join(dir, 'ffmpeg.exe');
  fs.writeFileSync(fakeFfmpeg, 'stub');

  let coverFetchCount = 0;
  let improveCalls = 0;
  const lib = new OfflineLibrary({
    directory: path.join(dir, 'dl'),
    settingsFile: path.join(dir, 'settings.json'),
    libraryData: () => ({ settings: { mergeAudioVideo: false }, playlists: [{ id: 'p1', name: 'List', entries: [] }], videoAliases: [] }),
    fetch: async () => new Response(PNG_1X1),
    ffmpeg: fakeFfmpeg,
    resolve: async (_entry, kind, _signal, { height = 720 } = {}) => ({
      layout: 'dash',
      kind,
      height: kind === 'video' ? height : null,
      duration: 120,
      url: 'https://www.bilibili.com/video/BV1xx411c7mD/',
      aliases: ['https://www.bilibili.com/video/BV1xx411c7mD/'],
      thumbnailURL: 'https://i0.hdslb.com/cover.png',
      streams: kind === 'video'
        ? [{ urls: ['https://upos.bilivideo.com/v.m4s'], size: 100 }, { urls: ['https://upos.bilivideo.com/a.m4s'], size: 50 }]
        : [{ urls: ['https://upos.bilivideo.com/a.m4s'], size: 50 }]
    }),
    transfer: async (_fetch, _stream, file) => { fs.writeFileSync(file, 'media-bytes'); return 11; },
    assemble: async (_ffmpeg, _plan, _files, output) => { fs.writeFileSync(output, 'assembled'); return 120; },
    thumbnail: async () => { coverFetchCount++; return PNG_DATA_URL; },
    improveCover: async ({ coverData }) => {
      improveCalls++;
      return { image: coverData, improved: true, source: 'cover', pick: { face: 'anime', scanned: false } };
    }
  });

  const entry = { id: 'e1', type: 'bilibili', title: 'Test', url: 'https://www.bilibili.com/video/BV1xx411c7mD/', videoId: 'BV1xx411c7mD', part: 1, playlistId: 'p1' };
  // 1) 先に音声のみ保存
  lib.Start([entry], { kind: 'audio', height: 720, playlistId: 'p1', playlistName: 'List' });
  await lib.done;
  const audioSaved = lib.Find(entry, 'audio', true);
  assert.ok(audioSaved?.thumbnail?.file);
  assert.equal(audioSaved.thumbnailImproved, true);
  assert.deepEqual(audioSaved.thumbnailPick, { rule: THUMBNAIL_RULE, face: 'anime', scanned: false });
  assert.equal(coverFetchCount, 1);
  assert.equal(improveCalls, 1);

  // 2) 後から動画を追加保存しても表紙を再取得・差し替えせず、同一ファイル参照を共有する
  lib.Start([entry], { kind: 'video', height: 720, playlistId: 'p1', playlistName: 'List' });
  await lib.done;
  const videoSaved = lib.Find(entry, 'video', true);
  assert.ok(videoSaved);
  assert.equal(videoSaved.thumbnail.file, audioSaved.thumbnail.file, '音声と動画で同一のサムネイルファイルを共有する');
  assert.equal(lib.Cover(videoSaved.token), lib.Cover(audioSaved.token), '表示されるサムネイル画像が変わらない');
  assert.equal(coverFetchCount, 1, '表紙を再ダウンロードしない');
  assert.equal(improveCalls, 1, '確定済みサムネイルを再判定しない');

  const folder = path.dirname(videoSaved.path);
  const thumbs = fs.readdirSync(folder).filter(n => n.includes('.thumbnail-'));
  assert.equal(thumbs.length, 1, 'ディスク上のサムネイルキャッシュは1曲1枚のみ');

  // 3) 既存の別ファイル重複（旧版データ想定）も DeduplicateCovers で1枚へ統合・掃除される
  const dupRel = `${audioSaved.file.slice(0, audioSaved.file.lastIndexOf('.'))}.thumbnail-deadbeef.png`;
  fs.writeFileSync(lib.ResolvePath(dupRel), PNG_1X1);
  const mutated = new Map(lib.records);
  mutated.set(audioSaved.token, { ...mutated.get(audioSaved.token), thumbnail: { file: dupRel, bytes: PNG_1X1.length } });
  lib.CommitRecords(mutated);
  assert.equal(fs.readdirSync(folder).filter(n => n.includes('.thumbnail-')).length, 2);

  const deduped = await lib.DeduplicateCovers();
  assert.equal(deduped, 1);
  assert.equal(lib.Find(entry, 'audio', true).thumbnail.file, videoSaved.thumbnail.file);
  assert.equal(fs.readdirSync(folder).filter(n => n.includes('.thumbnail-')).length, 1, '重複サムネイルファイルが削除されている');
});
