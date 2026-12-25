'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { THUMBNAIL_RULE, ProbeTimes } = require('../../src/core/media/thumbnail-rule.cjs');
const { ParseByteRange, ParseSidx, PickSegment } = require('../../src/core/media/mp4-sidx.cjs');
const { SelectStreams } = require('../../src/core/bilibili/bilibili-resolve.cjs');
const { CreateDashFrameExtractor, SharpScene, IsOfficialCover, ImproveDownloadedThumbnail } = require('../../src/core/media/dash-frame.cjs');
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
  assert.deepEqual(await extractor.ClipAt(1.5), { bytes: Buffer.concat([initBytes, seg0]), start: 0, end: 5, seek: 1.5 }); assert.equal(ranges.length, 3, 'header は1回だけ');
});

const COVER = { at: null, crop: null };
test('ImproveDownloadedThumbnail keeps the picture unless the saved video has a better scene, and takes only that scene in high quality', async () => {
  const dash = [], local = [], asked = [], compared = [];
  const base = {
    file: '/v.mp4', kind: 'video', height: 360, duration: 200, image: 'cover', official: true, same: async (a, b) => { compared.push([a, b]); return true; },
    thumbnailVideo: { urls: ['https://upos.bilivideo.com/1080.m4s'], height: 1080 },
    dashExtractor: { async ExtractAt(seconds, crop) { dash.push([seconds, crop]); return `dash-${seconds}`; } },
    localExtract: async (_ffmpeg, file, seconds, { crop }) => { local.push([file, seconds, crop]); return `local-${seconds}`; }
  };
  const run = (answer, extra = {}) => { dash.length = local.length = asked.length = compared.length = 0; return ImproveDownloadedThumbnail({ ...base, pick: async request => { asked.push(request); return answer; }, ...extra }); };
  const crop = [0.2, 0.2, 0.6, 0.6], scene = { use: 'scene', seconds: 82, crop, found: 'title', flat: false };

  // 今の画像のまま：通信も切り出しもしない
  for (const found of ['person', null]) {
    const kept = await run({ use: 'cover', seconds: null, crop: null, found, flat: false });
    assert.deepEqual([kept.image, kept.source, kept.pick], ['cover', 'cover', { found, scanned: true, view: COVER }]); assert.deepEqual([dash, local], [[], []]);
  }
  assert.deepEqual([asked[0].file, asked[0].image, asked[0].official], ['/v.mp4', 'cover', true]);

  // 動画の中によい場面：その1場面だけを、同じ範囲で高画質に取り出し、手元の画質の同じ場面と見比べてから使う
  const high = await run(scene);
  assert.deepEqual([high.image, high.source, high.pick], ['dash-82', 'dash-1080', { found: 'title', scanned: true, view: { at: 82000, crop: [200, 200, 600, 600] }, scene: true }]);
  assert.deepEqual([dash, local, compared, asked.length], [[[82, crop]], [['/v.mp4', 82, crop]], [['dash-82', 'local-82']], 1]);

  // 別の場面だった・取得できなかった：保存した動画から取り出した画像を使う
  const other = await run(scene, { same: async () => false }); assert.deepEqual([other.image, other.source, 'rough' in other.pick], ['local-82', 'local-video', false]);
  const reports = [], failed = await run(scene, { report: error => reports.push(error.message), dashExtractor: { async ExtractAt() { throw new Error('404'); } } });
  assert.equal(failed.image, 'local-82'); assert.deepEqual([failed.pick.rough, failed.pick.crop, reports], [82, crop, ['404']], 'あとで裏で取り直す');
  // 制限の応答のあと（配信先を渡されない）：手元の画質で決めて、あとで取り直す
  const later = await run({ ...scene, crop: null }, { thumbnailVideo: null, refused: true }); assert.deepEqual([later.image, later.pick, dash], ['local-82', { found: 'title', scanned: true, view: { at: 82000, crop: null }, scene: true, rough: 82 }, []]);
  // 制限の応答は、握りつぶさずに伝える（作成済みの手元結果があれば fallback に載せ、動画全体の再走査を避ける）
  await assert.rejects(run(scene, { dashExtractor: { async ExtractAt() { throw Object.assign(new Error('412'), { stopBatch: true }); } } }), error => {
    assert.match(error.message, /412/);
    assert.deepEqual([error.fallback.image, error.fallback.pick], ['local-82', { found: 'title', scanned: true, view: { at: 82000, crop: [200, 200, 600, 600] }, scene: true, rough: 82, crop }]);
    return true;
  });
  // 保存した画質が配信と同じなら、通信しない
  const same = await run(scene, { height: 1080 }); assert.deepEqual([same.image, dash, 'rough' in same.pick], ['local-82', [], false]);
});

test('ImproveDownloadedThumbnail looks into the stream for audio only when the picture shows neither a title nor a person', async () => {
  const probe = [], dash = [], asked = [], local = []; let folder = null;
  const Clip = seconds => { const start = Math.floor(seconds / 5) * 5; return { bytes: Buffer.from(`clip-${start}`), start, end: start + 5, seek: seconds - start }; };
  const base = {
    kind: 'audio', image: 'cover', official: true, duration: 200, thumbnailVideo: { height: 1080 }, probeVideo: { height: 360 }, same: async () => true,
    probeExtractor: { async ClipAt(seconds) { probe.push(seconds); if (probe.length === 2) throw new Error('timeout'); return Clip(seconds); } },
    dashExtractor: { async ExtractAt(seconds, crop) { dash.push([seconds, crop]); return `dash-${seconds}`; } },
    localExtract: async (_ffmpeg, file, seconds, { crop }) => { local.push([fs.readFileSync(file, 'utf8'), seconds, crop]); return `local-${seconds}`; }
  };
  const run = (answers, extra = {}) => { probe.length = dash.length = asked.length = local.length = 0; return ImproveDownloadedThumbnail({ ...base, pick: async request => { asked.push(request); if (request.clips) { folder = path.dirname(request.clips[0].file); assert.ok(request.clips.every(clip => fs.existsSync(clip.file))); } return answers[asked.length - 1]; }, ...extra }); };
  const cover = found => ({ use: 'cover', seconds: null, crop: null, found, flat: false }), crop = [0.1, 0.1, 0.8, 0.8], found = { use: 'scene', seconds: 31.5, crop, found: 'title', flat: false };

  const kept = await run([cover('person')]); assert.deepEqual([kept.image, kept.pick, probe, dash], ['cover', { found: 'person', scanned: false, view: COVER }, [], []]);

  // 分からない：低い画質で、題名の出やすい時刻だけを調べ（取得できない区間は飛ばす）、選んだ1場面だけを高画質で取得
  const better = await run([cover(null), found]), times = ProbeTimes(200);
  assert.deepEqual(probe, times); assert.deepEqual(asked[1].clips.map(clip => clip.offset), times.filter((_, i) => i !== 1).map(seconds => Math.floor(seconds / 5) * 5)); assert.deepEqual([asked[1].image, asked[1].official], ['cover', true]);
  assert.deepEqual([better.image, better.source, better.pick], ['dash-31.5', 'dash-1080', { found: 'title', scanned: false, view: { at: 31500, crop: [100, 100, 800, 800] }, scene: true }]); assert.deepEqual([dash, local], [[[31.5, crop]], [['clip-30', 1.5, crop]]]); assert.equal(fs.existsSync(folder), false, '取得した区間は残さない');
  const low = await run([cover(null), found], { same: async () => false }); assert.deepEqual([low.image, low.source, 'rough' in low.pick], ['local-1.5', 'dash-probe', false]);
  const slow = await run([cover(null), found], { dashExtractor: { async ExtractAt() { throw new Error('timeout'); } } }); assert.deepEqual([slow.source, slow.pick.rough, slow.pick.crop], ['dash-probe', 31.5, crop]);

  const none = await run([cover(null), cover(null)]); assert.deepEqual([none.image, none.pick, dash], ['cover', { found: null, scanned: false, view: COVER }, []]);
  const offline = await run([cover(null)], { probeExtractor: { async ClipAt() { return null; } } }); assert.equal(offline.image, 'cover'); assert.equal(asked.length, 1);
  const down = await run([cover(null)], { probeExtractor: { async ClipAt(seconds) { probe.push(seconds); throw new Error('timeout'); } } }); assert.deepEqual([down.image, probe.length, asked.length], ['cover', 2, 1], '通信できないときは、残りの場所を試し続けない');
  await assert.rejects(run([cover(null)], { probeExtractor: { async ClipAt() { throw Object.assign(new Error('412'), { stopBatch: true }); } } }), /412/);
  const stream = await run([cover(null)], { probeExtractor: null, probeVideo: null, thumbnailVideo: null }); assert.deepEqual([stream.image, asked.length], ['cover', 1], '配信先がなければ今の画像のまま');
  // 1つの長い区間に、次の時刻も入っていれば、もう一度は取得しない
  await run([cover(null), cover(null)], { probeExtractor: { async ClipAt(seconds) { probe.push(seconds); return { bytes: Buffer.from('x'), start: 0, end: 60, seek: seconds }; } } }); assert.deepEqual(probe, times.filter((seconds, i) => !i || seconds >= 60).slice(0, probe.length)); assert.equal(asked[1].clips.length, 1);
  // 選んだ時刻が最初の区間の始まりより少し前（負のPTS）でも落ちずに先頭から切り出す
  const neg = await run([cover(null), { use: 'scene', seconds: -0.1, crop: null, found: 'title', flat: false }], { probeExtractor: { async ClipAt(seconds) { return { bytes: Buffer.from(`clip-${seconds}`), start: 5, end: 10, seek: 0 }; } }, dashExtractor: null, thumbnailVideo: { height: 360 } });
  assert.deepEqual([neg.image, neg.source, local[0][1]], ['local-0', 'dash-probe', 0], '同じ360pしか配信がないときは高画質取得を行わない');
});

test('a scene chosen on another device is taken from the saved file or the stream without looking through the video', async () => {
  const dash = [], asked = [], local = [], shared = (at, crop = null, grade = 1) => ({ rule: THUMBNAIL_RULE, grade, view: { at, crop } }), SHARED = { at: 82000, crop: [200, 200, 600, 600] }, crop = [0.2, 0.2, 0.6, 0.6];
  const base = {
    file: '/v.mp4', kind: 'video', height: 360, duration: 200, image: 'cover', official: true, thumbnailVideo: { height: 1080 }, probeVideo: { height: 360 }, same: async () => true,
    dashExtractor: { async ExtractAt(seconds, area) { dash.push([seconds, area]); return `dash-${seconds}`; } }, probeExtractor: { async ClipAt() { return null; } },
    localExtract: async (_ffmpeg, _file, seconds) => { local.push(seconds); if (seconds > 200) throw new Error('終わりより後ろ'); return `local-${seconds}`; }
  };
  const run = extra => { dash.length = asked.length = local.length = 0; return ImproveDownloadedThumbnail({ ...base, pick: async request => { asked.push(request); return { use: 'scene', seconds: 5, crop: null, found: 'title', flat: false }; }, ...extra }); };
  const video = await run({ shared: shared(82000, SHARED.crop) }); assert.deepEqual([video.image, video.pick, dash, asked.length], ['dash-82', { found: null, scanned: true, view: SHARED, scene: true }, [[82, crop]], 0]);
  const rough = await run({ shared: shared(82000), thumbnailVideo: null, dashExtractor: null, refused: true }); assert.deepEqual([rough.image, rough.pick.rough, asked.length], ['local-82', 82, 0]);
  const cover = await run({ shared: shared(null) }); assert.deepEqual([cover.image, cover.pick, asked.length, dash], ['cover', { found: null, scanned: true, view: COVER }, 0, []]);
  // 公開されているサムネイルを取得できていない曲・取り出せない場面は、自分で選んでおき、あとで裏で合わせる
  for (const extra of [{ shared: shared(null), image: null }, { shared: shared(null), official: false }, { shared: shared(300000) }]) { const own = await run(extra); assert.deepEqual([own.image, own.pick.view, asked.length], ['dash-5', { at: 5000, crop: null }, 1]); }
  // 音声だけの曲：手元に見比べる画像がないため、配信の同じ時刻をそのまま使う
  const sound = await run({ kind: 'audio', file: null, height: 0, shared: shared(82000, SHARED.crop), same: () => assert.fail('見比べる画像がない') }); assert.deepEqual([sound.image, sound.pick, asked.length], ['dash-82', { found: null, scanned: true, view: SHARED, scene: true }, 0]);
  const kept = await run({ kind: 'audio', shared: shared(null, null, 0) }); assert.deepEqual([kept.image, kept.pick, asked.length], ['cover', { found: null, scanned: false, view: COVER }, 0]);
  const failed = await run({ kind: 'audio', shared: shared(82000), dashExtractor: { async ExtractAt() { throw new Error('timeout'); } }, pick: async () => ({ use: 'cover', seconds: null, crop: null, found: 'title', flat: false }) }); assert.deepEqual([failed.image, failed.pick], ['cover', { found: 'title', scanned: false, view: COVER }]);
  await assert.rejects(run({ kind: 'audio', shared: shared(82000), dashExtractor: { async ExtractAt() { throw Object.assign(new Error('412'), { stopBatch: true }); } } }), /412/);
  // FFmpegで動画から作った画像は、記録のURLが公開サムネイルのままでも、公開サムネイルとはみなさない
  const made = `data:image/jpeg;base64,${Buffer.from('....Lavc61.3.100').toString('base64')}`, unknown = await run({ image: made, pick: async () => ({ use: 'cover', seconds: null, crop: null, found: 'title', flat: false }) }); assert.deepEqual(unknown.pick, { found: 'title', scanned: true });
});

test('a scene in high quality is used only when it shows the same picture, and scene pictures are never taken for the published thumbnail', async () => {
  const extractor = { async ExtractAt(seconds, crop) { return seconds > 5 ? `sharp-${seconds}-${crop}` : null; } }, Same = answer => async (image, reference) => { assert.equal(reference, 'now'); return answer; };
  assert.equal(await SharpScene({ extractor, seconds: 9, crop: null, reference: 'now', same: Same(true) }), 'sharp-9-null'); assert.equal(await SharpScene({ extractor, seconds: 9, reference: 'now', same: Same(false) }), null);
  assert.equal(await SharpScene({ extractor, seconds: 2, reference: 'now', same: () => assert.fail('画像がなければ見比べない') }), null);
  const published = 'https://i0.hdslb.com/bfs/archive/a.jpg', first = 'https://i0.hdslb.com/bfs/storyff/a.jpg', rule = THUMBNAIL_RULE;
  for (const [record, expected] of [[{ thumbnailURL: published }, true], [{ thumbnailURL: first }, false], [{}, false], [{ thumbnailURL: published, thumbnailPick: { rule } }, true], [{ thumbnailURL: published, thumbnailPick: { rule, scene: true } }, false], [{ thumbnailURL: published, thumbnailPick: { rule: rule - 1 } }, false]]) assert.equal(IsOfficialCover(record), expected, JSON.stringify(record));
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
    improveCover: async ({ plan, coverData }) => { calls.push(!!plan.probeVideo); if (plan.probeVideo) throw Object.assign(new Error('412'), { stopBatch: true }); return { image: coverData, improved: true, pick: { found: null, scanned: false } }; }
  });
  t.after(() => lib.cleanup.Dispose());
  const entries = ['BV1xx411c7mD', 'BV1GJ411x7h7', 'BV1Q541167Qg'].map((videoId, i) => ({ id: `e${i}`, type: 'bilibili', title: videoId, url: `https://www.bilibili.com/video/${videoId}/`, videoId, part: 1, playlistId: 'p1' }));
  const save = async (list, kind) => { lib.Start(list, { kind, height: 360, playlistId: 'p1', playlistName: 'List' }); await lib.done; assert.equal(lib.job.status, 'completed'); };
  await save(entries, 'audio');
  assert.deepEqual(calls, [true, false, false, false], '制限のあとは、場面を取得しない'); for (const entry of entries) assert.equal(lib.Find(entry, 'audio', true).thumbnailPick.found, null);

  // 前の規則の音声があり、動画の保存で公開サムネイルの取得が断られたとき：音声と同じ画像を使う
  const [entry] = entries, audio = lib.Find(entry, 'audio', true), { path: _path, thumbnailPick: _pick, ...old } = audio; lib.records.set(audio.token, old); lib.CommitRecords(new Map(lib.records));
  refuseCover = true; coverURL = 'https://i0.hdslb.com/bfs/archive/public.png'; calls.length = 0; await save([entry], 'video');
  const video = lib.Find(entry, 'video', true); assert.equal(video.thumbnail.file, audio.thumbnail.file); lib.FlushCleanup(); assert.equal(lib.Cover(video.token), PNG_DATA_URL); assert.deepEqual(calls, [false]);

  // 動画保存の1080p取得で制限応答を受けたとき、error.fallback があれば動画全体を再走査せず、並列保存中の全ワーカーで fallback を保持する
  let videoImproveCalls = 0, gateResolve;
  const bothEntered = new Promise(resolve => { gateResolve = resolve; });
  const fallbackImg = `data:image/jpeg;base64,${Buffer.from([0xff, 0xd8, 0xff, 0xe0, 9, 8, 7]).toString('base64')}`;
  const parallelEntries = [entries[0], { id: 'e2', playlistId: 'p1', type: 'bilibili', title: 'Song 2', url: 'https://www.bilibili.com/video/BV1yy411c7mE/' }];
  const lib2 = new OfflineLibrary({
    directory: path.join(dir, 'dl2'), settingsFile: path.join(dir, 'settings2.json'), ffmpeg, concurrency: 2, fetch: async () => new Response(PNG_1X1),
    libraryData: () => ({ settings: {}, playlists: [{ id: 'p1', name: 'List', entries: [] }], videoAliases: [] }),
    resolve: async (e, kind) => ({ layout: 'dash', kind, height: 360, duration: 120, url: e.url, aliases: [e.url], thumbnailURL: coverURL, thumbnailVideo: { height: 1080 }, probeVideo: { height: 360 }, streams: Array(2).fill({ urls: ['https://upos.bilivideo.com/a.m4s'], size: 50 }) }),
    transfer: async (_fetch, _stream, file) => { fs.writeFileSync(file, 'media'); return 5; }, assemble: async (_ffmpeg, _plan, _files, output) => { fs.writeFileSync(output, 'assembled'); return 120; },
    thumbnail: async () => PNG_DATA_URL,
    improveCover: async () => { if (++videoImproveCalls >= 2) gateResolve(); await bothEntered; throw Object.assign(new Error('412'), { stopBatch: true, fallback: { image: fallbackImg, improved: true, source: 'local-video', pick: { found: 'title', scanned: true, scene: true, rough: 12 } } }); }
  });
  t.after(() => lib2.cleanup.Dispose());
  lib2.Start(parallelEntries, { kind: 'video', height: 360, playlistId: 'p1', playlistName: 'List' }); await lib2.done;
  assert.equal(videoImproveCalls, 2, '作成済みの手元結果を使って再走査しない');
  assert.equal(lib2.limited, true);
  for (const item of parallelEntries) {
    assert.equal(lib2.Cover(lib2.Find(item, 'video', true).token), fallbackImg);
    assert.deepEqual(lib2.Find(item, 'video', true).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'title', scanned: true, scene: true, rough: 12 });
  }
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

test('a scene chosen when the video is added later also replaces the picture of the audio saved before, as one file', async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-later-video-')); t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const scene = `data:image/jpeg;base64,${Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]).toString('base64')}`, url = 'https://www.bilibili.com/video/BV1xx411c7mD/', asked = [];
  const lib = new OfflineLibrary({
    directory: path.join(dir, 'dl'), settingsFile: path.join(dir, 'settings.json'), ffmpeg: path.join(dir, 'ffmpeg.exe'), fetch: async () => new Response(PNG_1X1),
    libraryData: () => ({ settings: { mergeAudioVideo: false }, playlists: [{ id: 'p1', name: 'List', entries: [] }], videoAliases: [] }),
    resolve: async (_entry, kind) => ({ layout: 'dash', kind, height: kind === 'video' ? 720 : null, duration: 120, url, aliases: [url], thumbnailURL: 'https://i0.hdslb.com/cover.png', streams: [{ urls: ['https://upos.bilivideo.com/a.m4s'], size: 50 }] }),
    transfer: async (_fetch, _stream, file) => { fs.writeFileSync(file, 'media-bytes'); return 11; }, assemble: async (_ffmpeg, _plan, _files, output) => { fs.writeFileSync(output, 'assembled'); return 120; },
    thumbnail: async () => PNG_DATA_URL,
    improveCover: async ({ plan, coverData }) => { asked.push([plan.kind, coverData]); return plan.kind === 'video' ? { image: scene, improved: true, pick: { found: 'title', scanned: true, scene: true } } : { image: coverData, improved: true, pick: { found: null, scanned: false } }; }
  });
  fs.writeFileSync(lib.ffmpeg, 'stub');
  const entry = { id: 'e1', type: 'bilibili', title: 'Test', url, videoId: 'BV1xx411c7mD', part: 1, playlistId: 'p1' }, Save = async kind => { lib.Start([entry], { kind, height: 720, playlistId: 'p1', playlistName: 'List' }); await lib.done; return ['audio', 'video'].map(item => lib.Find(entry, item, true)); };
  const [before] = await Save('audio'); assert.equal(lib.Cover(before.token), PNG_DATA_URL);
  const [audio, video] = await Save('video');
  assert.deepEqual(asked, [['audio', PNG_DATA_URL], ['video', PNG_DATA_URL]], '動画が保存されたら、中を調べて決め直す');
  for (const record of [audio, video]) { assert.equal(record.thumbnail.file, video.thumbnail.file); assert.equal(lib.Cover(record.token), scene); assert.deepEqual(record.thumbnailPick, { rule: THUMBNAIL_RULE, found: 'title', scanned: true, scene: true }); }
  assert.equal(fs.readdirSync(path.dirname(video.path)).filter(name => name.includes('.thumbnail-')).length, 1, '前の画像は残らない');
});

test('a rough scene saved with the audio keeps its marks when the video is added later and the picture stays, so it is made sharp afterwards', async t => {
  const url = 'https://www.bilibili.com/video/BV1xx411c7mD/', crop = [0.1, 0.1, 0.8, 0.8], sharp = `data:image/jpeg;base64,${Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]).toString('base64')}`;
  const Kept = async answer => {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-rough-later-')); t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
    const lib = new OfflineLibrary({
      directory: path.join(dir, 'dl'), settingsFile: path.join(dir, 'settings.json'), ffmpeg: path.join(dir, 'ffmpeg.exe'), fetch: async () => new Response(PNG_1X1),
      libraryData: () => ({ settings: { mergeAudioVideo: false }, playlists: [{ id: 'p1', name: 'List', entries: [] }], videoAliases: [] }),
      resolve: async (_entry, kind) => ({ layout: 'dash', kind, height: kind === 'video' ? 720 : null, duration: 120, url, aliases: [url], thumbnailURL: 'https://i0.hdslb.com/bfs/archive/cover.png', streams: [{ urls: ['https://upos.bilivideo.com/a.m4s'], size: 50 }] }),
      transfer: async (_fetch, _stream, file) => { fs.writeFileSync(file, 'media-bytes'); return 11; }, assemble: async (_ffmpeg, _plan, _files, output) => { fs.writeFileSync(output, 'assembled'); return 120; },
      thumbnail: async () => PNG_DATA_URL,
      improveCover: async ({ plan, coverData }) => plan.kind === 'video' ? answer(coverData) : { image: PNG_DATA_URL, improved: true, pick: { found: 'title', scanned: false, scene: true, rough: 31.5, crop } }
    });
    fs.writeFileSync(lib.ffmpeg, 'stub');
    const entry = { id: 'e1', type: 'bilibili', title: 'Test', url, videoId: 'BV1xx411c7mD', part: 1, playlistId: 'p1' }, Save = async kind => { lib.Start([entry], { kind, height: 720, playlistId: 'p1', playlistName: 'List' }); await lib.done; return lib.Find(entry, 'video', true); };
    await Save('audio'); return Save('video');
  };
  const kept = await Kept(coverData => ({ image: coverData, improved: true, pick: { found: 'title', scanned: true } })); assert.deepEqual(kept.thumbnailPick, { rule: THUMBNAIL_RULE, found: 'title', scanned: true, scene: true, rough: 31.5, crop }); assert.equal(IsOfficialCover(kept), false, '場面の画像を、公開されているサムネイルとみなさない');
  const replaced = await Kept(() => ({ image: sharp, improved: true, pick: { found: 'title', scanned: true, scene: true } })); assert.deepEqual(replaced.thumbnailPick, { rule: THUMBNAIL_RULE, found: 'title', scanned: true, scene: true }, '画像が替わったら、前の印は残さない');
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
      return { image: coverData, improved: true, source: 'cover', pick: { found: 'person', scanned: true } };
    }
  });

  const entry = { id: 'e1', type: 'bilibili', title: 'Test', url: 'https://www.bilibili.com/video/BV1xx411c7mD/', videoId: 'BV1xx411c7mD', part: 1, playlistId: 'p1' };
  // 1) 先に音声のみ保存
  lib.Start([entry], { kind: 'audio', height: 720, playlistId: 'p1', playlistName: 'List' });
  await lib.done;
  const audioSaved = lib.Find(entry, 'audio', true);
  assert.ok(audioSaved?.thumbnail?.file);
  assert.equal(audioSaved.thumbnailImproved, true);
  assert.deepEqual(audioSaved.thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true });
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
