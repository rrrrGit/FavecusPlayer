'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path'), os = require('node:os');
const { Store } = require('../../src/core/library/store.cjs');
const { OfflineLibrary, Key } = require('../../src/core/downloads/offline-library.cjs');
const { ThumbnailRefresh } = require('../../src/core/downloads/thumbnail-refresh.cjs');
const { THUMBNAIL_RULE } = require('../../src/core/media/thumbnail-rule.cjs');
const { ParseBilibili } = require('../../src/core/bilibili/urls.cjs');

const png = fs.readFileSync(path.join(__dirname, '../../build/music.png'));
const Jpeg = mark => `data:image/jpeg;base64,${Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0, 16, 0x4a, 0x46, 0x49, 0x46, mark, 0xff, 0xd9]).toString('base64')}`;
const FIRST = 'https://i0.hdslb.com/bfs/storyff/a.jpg', PUBLIC = 'https://i0.hdslb.com/bfs/archive/public.jpg';
const COVER = { at: null, crop: null }, At = (seconds, crop = null) => ({ at: seconds * 1000, crop });
const keep = (found = null, flat = false) => ({ use: 'cover', seconds: null, crop: null, found, flat }), scene = (seconds, found = 'person', crop = null) => ({ use: 'scene', seconds, crop, found, flat: false });

function Fixture(t, options = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-refresh-')); let library;
  const store = new Store(path.join(root, 'data'), { committed: () => library?.ScheduleCleanup() });
  const settings = { directory: path.join(root, 'downloads'), settingsFile: path.join(root, 'settings.json'), ffmpeg: process.execPath, libraryData: () => store.data, referenceData: () => store.SavedData() };
  library = new OfflineLibrary(settings);
  const h = { root, library, asked: [], details: [], loaded: [], changed: [], extracted: [], sharp: [] }, open = [];
  t.after(() => { for (const refresh of open) refresh.Close(); library.cleanup.Dispose(); fs.rmSync(root, { recursive: true, force: true }); });
  h.seed = (id, { kind = 'video', part = 1, thumbnailURL = PUBLIC, cover = null, ...extra } = {}) => {
    const url = ParseBilibili(`https://www.bilibili.com/video/${id}?p=${part}`).url; store.Apply({ type: 'add', playlistId: store.data.activePlaylistId, urls: url });
    const file = `media/${id}-p${part}/${kind}.${kind === 'video' ? 'mp4' : 'm4a'}`, image = cover || `media/${id}-p${part}/cover-${kind}.png`;
    fs.mkdirSync(path.dirname(library.ResolvePath(file)), { recursive: true }); fs.writeFileSync(library.ResolvePath(file), 'media'); if (!cover) fs.writeFileSync(library.ResolvePath(image), png);
    const record = { token: `${Key(url, kind)}.${path.extname(file).slice(1)}`, url, kind, layout: 4, file, bytes: 5, duration: 120, thumbnailURL, thumbnail: { file: image, bytes: png.length }, ...extra };
    library.records.set(record.token, record); library.CommitRecords(new Map(library.records)); return record;
  };
  h.get = record => library.records.get(record.token);
  h.images = record => fs.readdirSync(path.dirname(library.ResolvePath(record.file))).filter(name => /\.(png|jpeg)$/.test(name));
  h.open = (extra = {}) => {
    const refresh = new ThumbnailRefresh({
      library, coverInterval: 0, songInterval: 0, retry: 5,
      pick: async request => { h.asked.push(request); const answer = (options.pick || (() => keep()))(request, h.asked.length); if (answer instanceof Error) throw answer; return answer; },
      extract: async (file, seconds, crop) => { h.extracted.push(crop ? [seconds, crop] : seconds); return Jpeg(1); },
      details: async id => { h.details.push(id); return (options.details || (() => ({ pic: PUBLIC, pages: [{ page: 1, first_frame: FIRST }] })))(id); },
      loadImage: async url => { h.loaded.push(url); return (options.loadImage || (() => Jpeg(2)))(url); }, changed: record => h.changed.push(record.token),
      ...(options.sharp ? { sharp: async request => { h.sharp.push([request.record.url.match(/av\d+/)[0], request.seconds, request.crop]); assert.equal(request.reference, Jpeg(1), '見比べるための、手元の画質の同じ場面'); return options.sharp(request); } } : {}), ...extra
    });
    open.push(refresh); return refresh;
  };
  return h;
}
const cover = (h, record) => h.library.Cover(record.token);

test('a clear scene replaces the old picture for the video and its audio, and only the old picture is deleted', async t => {
  const h = Fixture(t, { pick: () => scene(42) }), video = h.seed('av123'), audio = h.seed('av123', { kind: 'audio', cover: video.thumbnail.file });
  await h.open().Run();
  assert.deepEqual(h.asked.map(request => path.basename(request.file)), ['video.mp4'], '画像を共有する音声は、もう一度調べない'); assert.deepEqual(h.extracted, [42]); assert.deepEqual(h.details, []);
  assert.equal(cover(h, video), Jpeg(1)); assert.equal(cover(h, audio), Jpeg(1)); assert.equal(h.get(video).thumbnail.file, h.get(audio).thumbnail.file);
  for (const record of [video, audio]) assert.deepEqual(h.get(record).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, view: At(42), scene: true });
  assert.deepEqual(h.changed, [video.token]); h.library.FlushCleanup();
  assert.equal(h.images(video).length, 1); assert.ok(h.library.File(video.token)); assert.ok(h.library.File(audio.token));
  // 起動し直しても、もう一度は調べない
  const count = h.asked.length; await h.open().Run(); assert.equal(h.asked.length, count);
  // 印を書き込む前でも、画像を共有する音声は調べない
  const shared = Fixture(t), pair = shared.seed('av124'); shared.seed('av124', { kind: 'audio', cover: pair.thumbnail.file }); await shared.open().Run();
  assert.equal(shared.asked.length, 1); assert.equal(shared.get(pair).thumbnailPick.scanned, true);
  const saved = JSON.parse(fs.readFileSync(path.join(h.library.directory, 'index.json'), 'utf8')).files; assert.ok(saved.every(record => record.thumbnailPick.rule === THUMBNAIL_RULE));
});

test('a chosen scene is taken from the high quality stream, reusing the video details that were already asked for', async t => {
  const seen = [], h = Fixture(t, { pick: () => scene(42), sharp: ({ details }) => { seen.push(details.pages.length); return Jpeg(9); } });
  const single = h.seed('av210', { thumbnailURL: FIRST, height: 360 }), known = h.seed('av211', { height: 360 }), sharpEnough = h.seed('av212', { height: 1080 });
  await h.open().Run();
  assert.deepEqual(h.sharp, [['av210', 42, null], ['av211', 42, null]], '1080pで保存した曲は、通信しない'); assert.deepEqual(h.details, ['av210', 'av211'], '同じ動画の情報を、続けて2度は問い合わせない'); assert.deepEqual(seen, [1, 1]);
  assert.equal(cover(h, single), Jpeg(9)); assert.equal(cover(h, known), Jpeg(9)); assert.equal(cover(h, sharpEnough), Jpeg(1)); assert.deepEqual(h.extracted, [42, 42, 42]);
  for (const record of [single, known, sharpEnough]) assert.deepEqual(h.get(record).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, view: At(42), scene: true });
  await h.open().Run(); assert.equal(h.sharp.length, 2);
});

test('when the high quality stream cannot be reached the saved video is used for now, and only the picture is replaced at the next start', async t => {
  let answer = () => { throw Object.assign(new Error('412'), { stopBatch: true }); };
  const CROP = [0.2, 0.2, 0.6, 0.6], h = Fixture(t, { pick: () => scene(42, 'person', CROP), sharp: () => answer() }), songs = [h.seed('av220', { height: 360 }), h.seed('av221', { height: 360 })], audio = h.seed('av220', { kind: 'audio', cover: songs[0].thumbnail.file });
  await h.open().Run();
  assert.equal(h.sharp.length, 1, '制限の応答のあとは、問い合わせない');
  for (const record of [...songs, audio]) { assert.equal(cover(h, record), Jpeg(1)); assert.deepEqual(h.get(record).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, view: At(42, [200, 200, 600, 600]), scene: true, rough: 42, crop: CROP }); }
  const asked = h.asked.length; answer = () => Jpeg(9); h.sharp.length = 0; await h.open().Run();
  assert.equal(h.asked.length, asked, '場面は選び直さない'); assert.deepEqual(h.sharp, [['av220', 42, CROP], ['av221', 42, CROP]]); assert.deepEqual(h.extracted, Array(4).fill([42, CROP]), '切り抜く範囲も覚えておく');
  for (const record of [...songs, audio]) { assert.equal(cover(h, record), Jpeg(9)); assert.deepEqual(h.get(record).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, view: At(42, [200, 200, 600, 600]), scene: true }); }
  h.library.FlushCleanup(); assert.equal(h.images(songs[0]).length, 1); await h.open().Run(); assert.equal(h.sharp.length, 2);
});

test('a video without a better stream keeps the saved scene for good, and one refused song does not stop the others', async t => {
  const none = Fixture(t, { pick: () => scene(7), sharp: () => null }), record = none.seed('av230', { height: 360 }); await none.open().Run(); await none.open().Run();
  assert.equal(none.sharp.length, 1); assert.equal(cover(none, record), Jpeg(1)); assert.equal('rough' in none.get(record).thumbnailPick, false);
  const some = Fixture(t, { pick: () => scene(7), sharp: ({ record }) => { if (/av231/.test(record.url)) throw Object.assign(new Error('会員限定'), { apiCode: -10403 }); return Jpeg(9); } });
  const [paid, open] = [some.seed('av231', { height: 360 }), some.seed('av232', { height: 360 })]; await some.open().Run();
  assert.equal(cover(some, paid), Jpeg(1)); assert.equal(some.get(paid).thumbnailPick.rough, 7); assert.equal(cover(some, open), Jpeg(9));
  // 動画の情報を取得できなかった曲では、続けて配信を問い合わせない
  for (const [error, waits] of [[Object.assign(new Error('gone'), { apiCode: -404 }), false], [new Error('timeout'), true]]) {
    const h = Fixture(t, { pick: () => scene(7), details: () => { throw error; }, sharp: () => Jpeg(9) }), song = h.seed('av233', { thumbnailURL: FIRST, height: 360 }); await h.open().Run();
    assert.equal(h.details.length, 1); assert.equal(h.sharp.length, 0); assert.equal(cover(h, song), Jpeg(1));
    assert.deepEqual(h.get(song).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, view: At(7), scene: true, ...(waits ? { wait: true, rough: 7 } : {}) });
  }
});

test('scene failures are counted apart from covers, and a refusal while saving also stops the requests of the same start', async t => {
  const h = Fixture(t, { pick: () => scene(5), sharp: () => { throw new Error('通信に失敗しました。'); } });
  for (let i = 0; i < 5; i++) h.seed(`av24${i}`, { thumbnailURL: FIRST, height: 360 });
  const reasons = []; await h.open({ report: error => reasons.push(error.message) }).Run(); assert.deepEqual(reasons, Array(3).fill('通信に失敗しました。')); assert.equal(h.sharp.length, 3, '表紙を取得できていても、場面の失敗が続けば止める'); assert.equal(h.details.length, 3);
  const off = Fixture(t, { pick: () => scene(5), sharp: () => Jpeg(9) }), song = off.seed('av250', { thumbnailURL: FIRST, height: 360 }); off.library.Limited(); off.library.scenesOff = false; /* 次の保存が始まっても、裏の選び直しでは問い合わせない */ await off.open().Run();
  assert.equal(off.details.length + off.sharp.length, 0); assert.equal(cover(off, song), Jpeg(1)); assert.deepEqual(off.get(song).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, view: At(5), scene: true, wait: true, rough: 5 });
});

test('a rough scene is made again from the saved file when there is no better stream', async t => {
  const crop = [0.1, 0.1, 0.7, 0.7], h = Fixture(t, { sharp: () => Jpeg(9) }), song = h.seed('av260', { height: 1080, thumbnailPick: { rule: THUMBNAIL_RULE, found: 'title', scanned: true, scene: true, rough: 8, crop } }); await h.open().Run();
  assert.deepEqual(h.extracted, [[8, crop]]); assert.equal(h.asked.length, 0, '場面は選び直さない'); assert.equal(h.sharp.length, 0); assert.equal(cover(h, song), Jpeg(1)); assert.deepEqual(h.get(song).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'title', scanned: true, scene: true });
});

test('a picture chosen by the previous rule may be a scene, so the published thumbnail is asked for again before judging', async t => {
  const old = { rule: THUMBNAIL_RULE - 1, face: 'anime', scanned: true, rough: 8 }, h = Fixture(t, { pick: request => request.official ? keep('title') : keep('person') });
  const song = h.seed('av261', { height: 360, thumbnailPick: old }), never = h.seed('av262', { height: 360 }); await h.open().Run();
  assert.deepEqual(h.details, ['av261']); assert.equal(cover(h, song), Jpeg(2)); for (const record of [song, never]) assert.deepEqual(h.get(record).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'title', scanned: true, view: COVER });
  // 今は確かめられないとき：今の画像は、公開されているものとはみなさずに調べる。画像が前のままなら、取得待ちの印も残す
  const off = Fixture(t, { pick: request => { assert.equal(request.official, false); return keep('person'); }, details: () => { throw Object.assign(new Error('412'), { stopBatch: true }); } }), kept = off.seed('av263', { height: 360, thumbnailPick: old }); await off.open().Run();
  assert.equal(off.get(kept).thumbnail.file, kept.thumbnail.file); assert.deepEqual(off.get(kept).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, wait: true, rough: 8 });
});

// 0.8.1までの版が、保存した動画の1コマを引き伸ばして作った画像（FFmpegのJPEG）
const Frame = (width, height, maker = 'Lavc61.0') => { const comment = Buffer.from(maker), sof = Buffer.from([0xff, 0xc0, 0, 17, 8, height >> 8, height & 255, width >> 8, width & 255, 3, 1, 0x22, 0, 2, 0x11, 1, 3, 0x11, 1]); return Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xfe, 0, comment.length + 2]), comment, sof, Buffer.from([0xff, 0xd9])]); };

test('a saved frame that an older version enlarged to 1920px is not kept as a cover: the published thumbnail is asked for again', async t => {
  const h = Fixture(t, { pick: () => scene(42), sharp: () => Jpeg(9) }), seed = (id, bytes, extra) => { const record = h.seed(id, { height: 360, thumbnailImproved: true, cover: `media/${id}-p1/old.jpeg`, ...extra }); fs.writeFileSync(h.library.ResolvePath(record.thumbnail.file), bytes); record.thumbnail.bytes = bytes.length; return record; };
  const cases = [['av270', Frame(1920, 1080), {}, true], ['av271', Frame(1440, 1920), {}, true], ['av272', Frame(1280, 720), {}, false], ['av273', Frame(1920, 1080, 'other'), {}, false], ['av274', Frame(1920, 1080), { height: 1080 }, false], ['av275', Frame(1920, 1080), { thumbnailImproved: undefined }, false]];
  for (const [id, bytes, extra] of cases) seed(id, bytes, extra);
  await h.open().Run(); const given = new Map(h.asked.map(request => [/av\d+/.exec(request.file)[0], request.image]));
  for (const [id, , , enlarged] of cases) assert.equal(given.get(id) === Jpeg(2), enlarged, id);
  assert.deepEqual(h.loaded, [PUBLIC, PUBLIC], '記録のURLが公開サムネイルのままでも、引き伸ばした画像の曲だけ取り直す');
  // 今は確かめられないとき：場面を選んでおき、次の起動で公開サムネイルを確かめる
  let down = true; const later = Fixture(t, { pick: request => request.image === Jpeg(2) ? keep('person') : scene(42), details: () => { if (down) throw new Error('通信に失敗しました。'); return { pic: PUBLIC, pages: [{ page: 1, first_frame: FIRST }] }; } });
  const song = later.seed('av276', { height: 360, thumbnailImproved: true, cover: 'media/av276-p1/old.jpeg' }); fs.writeFileSync(later.library.ResolvePath(song.thumbnail.file), Frame(1920, 1080)); song.thumbnail.bytes = Frame(1920, 1080).length;
  await later.open().Run(); assert.equal(later.asked[0].image, null); assert.equal(cover(later, song), Jpeg(1)); assert.equal(later.get(song).thumbnailPick.wait, true);
  down = false; await later.open().Run(); assert.equal(cover(later, song), Jpeg(2)); assert.deepEqual(later.get(song).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, view: COVER });
  const count = later.details.length; await later.open().Run(); assert.equal(later.details.length, count, '確かめ終えた曲は、もう一度問い合わせない');
});

// 曲の保存から始める試験用の保存一覧
function Saving(t, options) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-saving-')), store = new Store(path.join(root, 'data'), { committed: () => {} }), given = [];
  const library = new OfflineLibrary({ directory: path.join(root, 'downloads'), settingsFile: path.join(root, 'settings.json'), ffmpeg: process.execPath, libraryData: () => store.data, referenceData: () => store.SavedData(), retryDelayMs: 0, interTrackDelayMs: 0,
    resolve: async entry => ({ url: entry.url, kind: 'video', height: 480, layout: 'dash', streams: [{ urls: ['v'] }, { urls: ['a'] }], probeVideo: {}, thumbnailURL: PUBLIC, duration: 100, aliases: [] }),
    transfer: async (_fetch, _stream, file) => { fs.writeFileSync(file, 'a'); return 1; }, assemble: async (_ffmpeg, _plan, _files, output) => { fs.writeFileSync(output, 'a'); return 100; },
    thumbnail: async () => Jpeg(2), improveCover: async ({ coverData }) => { given.push(coverData); return { image: null, pick: { found: 'person', scanned: true } }; }, ...options });
  t.after(() => { library.cleanup.Dispose(); fs.rmSync(root, { recursive: true, force: true }); });
  const save = async (id, extra = {}) => {
    const url = ParseBilibili(`https://www.bilibili.com/video/${id}`).url; if (!store.data.playlists[0].entries.some(entry => entry.url === url)) store.Apply({ type: 'add', playlistId: store.data.activePlaylistId, urls: url });
    library.Start([store.data.playlists[0].entries.find(entry => entry.url === url)], { kind: 'video', height: 480, playlistId: store.data.activePlaylistId, playlistName: 'p', ...extra }); await library.done; return library.records.get(`${Key(url, 'video')}.mp4`);
  };
  return { library, given, save };
}

test('saving a song again does not take an enlarged frame for its cover, and keeps the picture when the published one is out of reach', async t => {
  const Old = async (h, id) => { const record = await h.save(id); fs.writeFileSync(h.library.ResolvePath(record.thumbnail.file), Frame(1920, 1080)); const { thumbnailPick, ...rest } = record; h.library.CommitRecords(new Map([[record.token, { ...rest, height: 360, requestedHeight: 360, thumbnailImproved: true, thumbnail: { file: record.thumbnail.file, bytes: Frame(1920, 1080).length } }]])); h.given.length = 0; return record; };
  const h = Saving(t), song = await Old(h, 'av280'); const saved = await h.save('av280');
  assert.deepEqual(h.given, [Jpeg(2)], '公開サムネイルを取り直して渡す'); assert.equal(h.library.Cover(song.token), Jpeg(2)); assert.equal(saved.thumbnailPick.found, 'person');
  let down = false; const off = Saving(t, { thumbnail: async () => { if (down) throw new Error('通信に失敗しました。'); return Jpeg(2); }, improveCover: async ({ coverData }) => { off.given.push(coverData); return { image: null, pick: { found: null, scanned: true } }; } }), kept = await Old(off, 'av281');
  down = true; await off.save('av281'); assert.deepEqual(off.given, [null], '引き伸ばした画像は表紙として渡さない'); assert.match(off.library.Cover(kept.token), /^data:image\/jpeg/, '取り直せなくても、今の画像は残る');
});

test('画像のファイルだけがなくなった曲は、表紙を取り直したあと、もう一度選び直す', async t => {
  const h = Fixture(t, { pick: () => scene(42) }), video = h.seed('av331'); await h.open().Run();
  assert.equal(h.get(video).thumbnailPick.scene, true); h.library.FlushCleanup();
  fs.rmSync(h.library.ResolvePath(h.get(video).thumbnail.file)); h.library.thumbnail = async () => Jpeg(7);
  const saved = await h.library.SaveCover(h.get(video), PUBLIC, new AbortController().signal); h.library.CommitRecord(saved);
  assert.equal(cover(h, video), Jpeg(7)); assert.equal(h.get(video).thumbnailPick, undefined, '前の画像で決めた場面の記録を、新しい表紙に付けない');
  await h.open().Run(); assert.equal(cover(h, video), Jpeg(1)); assert.deepEqual(h.get(video).thumbnailPick.view, At(42));
});

test('a refusal during any part of a save stops the background requests of the same start, even after the next save begins', async t => {
  const refusal = () => Object.assign(new Error('412'), { httpStatus: 412, stopBatch: true }); let calls = 0;
  const scenes = Saving(t, { improveCover: async () => { if (!calls++) throw refusal(); return { pick: { found: null, scanned: true } }; } }); await scenes.save('av290');
  assert.equal(scenes.library.job.status, 'completed'); assert.equal(scenes.library.limited, true); await scenes.save('av291'); assert.equal(scenes.library.scenesOff, false, '次の保存では、場面の取得をもう一度試す'); assert.equal(scenes.library.limited, true);
  const probe = Saving(t, { stillImageCache: { Get: () => null, Set() {} }, detectStillImage: async () => { throw refusal(); } }); await probe.save('av292', { audioForStillVideo: true }); assert.equal(probe.library.job.status, 'failed'); assert.equal(probe.library.limited, true);
  const broken = Saving(t, { transfer: async () => { throw Object.assign(new Error('途中で切れました。'), { code: 'ENOSPC' }); } }); await broken.save('av293'); assert.ok(!broken.library.limited, '空き容量の不足は、制限の応答ではない');
});

test('a scene chosen for the audio is still known as a scene when the video is judged and the picture stays', async t => {
  const h = Fixture(t, { pick: () => keep('title') }), record = h.seed('av40', { thumbnailPick: { rule: THUMBNAIL_RULE, found: 'title', scanned: false, scene: true } }), refresh = h.open();
  await refresh.Run(); assert.deepEqual(h.get(record).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'title', scanned: true, scene: true }); assert.equal(h.asked[0].official, false);
});

test('songs whose picture stays are marked together, and failures leave the picture for the next start', async t => {
  let writes = 0; const h = Fixture(t, { pick: request => /av3/.test(request.file) ? new Error('ffmpeg') : keep(/av1/.test(request.file) ? 'real' : null) });
  const songs = [h.seed('av1'), h.seed('av2'), h.seed('av3')], commit = h.library.CommitRecords.bind(h.library); h.library.CommitRecords = (...args) => { writes++; return commit(...args); };
  await h.open().Run();
  assert.equal(writes, 1); assert.deepEqual(songs.map(record => h.get(record).thumbnailPick?.found), ['real', null, undefined]); assert.deepEqual(h.changed, []);
  assert.equal(h.asked.filter(request => /av3/.test(request.file)).length, 2, '同じ起動の中では2回まで');
  for (const record of songs) assert.equal(h.get(record).thumbnail.file, record.thumbnail.file); assert.deepEqual(h.images(songs[2]), ['cover-video.png']);
});

test('the published thumbnail is fetched once for a single video saved with its first frame, and used when it is good', async t => {
  const h = Fixture(t, { pick: request => request.image === Jpeg(2) ? keep('person') : keep() }), one = h.seed('av10', { thumbnailURL: FIRST }), known = h.seed('av11'), parts = [h.seed('av12', { thumbnailURL: FIRST }), h.seed('av12', { part: 2, thumbnailURL: FIRST })];
  await h.open().Run();
  assert.deepEqual(h.details, ['av10'], '複数パートの動画と、すでに公開サムネイルの曲は問い合わせない'); assert.deepEqual(h.loaded, [PUBLIC]);
  assert.equal(cover(h, one), Jpeg(2)); assert.equal(h.get(one).thumbnailURL, PUBLIC); assert.equal(h.get(known).thumbnailURL, PUBLIC);
  for (const record of parts) assert.equal(h.get(record).thumbnail.file, record.thumbnail.file);
});

test('without a title or a person the published thumbnail still replaces a first frame, but a bad one does not', async t => {
  for (const [flat, expected] of [[false, true], [true, false]]) {
    const h = Fixture(t, { pick: () => keep(null, flat) }), record = h.seed('av10', { thumbnailURL: FIRST }); await h.open().Run();
    assert.equal(cover(h, record) === Jpeg(2), expected); assert.equal(h.get(record).thumbnailPick.found, null);
  }
});

test('a refused request stops every further request, songs are still judged, and the next start asks again', async t => {
  let refuse = true;
  const h = Fixture(t, { pick: request => request.image === Jpeg(2) ? keep('person') : scene(9, 'real'), details: () => { if (refuse) throw Object.assign(new Error('412'), { stopBatch: true }); return { pic: PUBLIC, pages: [{ page: 1 }] }; } });
  const songs = [h.seed('av21', { thumbnailURL: FIRST }), h.seed('av22', { thumbnailURL: FIRST }), h.seed('av23', { thumbnailURL: FIRST })];
  await h.open().Run();
  assert.equal(h.details.length, 1); for (const record of songs) { assert.equal(cover(h, record), Jpeg(1)); assert.equal(h.get(record).thumbnailPick.wait, true); }
  refuse = false; h.asked.length = 0; await h.open().Run();
  assert.equal(h.details.length, 4); for (const record of songs) { assert.equal(cover(h, record), Jpeg(2)); assert.deepEqual(h.get(record).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: true, view: COVER }); }
  await h.open().Run(); assert.equal(h.details.length, 4);
});

test('a deleted video keeps its judged picture without asking again, and an unreachable picture waits for the next start', async t => {
  let answer = 'gone';
  const h = Fixture(t, { details: () => { if (answer === 'gone') throw Object.assign(new Error('Bilibili: 啥都木有'), { apiCode: -404 }); return { pic: PUBLIC, pages: [{ page: 1 }] }; }, loadImage: () => { throw answer === 'missing' ? Object.assign(new Error('サムネイルを取得できません（HTTP 404）。'), { httpStatus: 404 }) : Number(answer) ? Object.assign(new Error(`サムネイルを取得できません（HTTP ${answer}）。`), { httpStatus: answer }) : new Error('fetch failed'); } });
  const gone = h.seed('av31', { thumbnailURL: FIRST }); await h.open().Run(); assert.deepEqual(h.get(gone).thumbnailPick, { rule: THUMBNAIL_RULE, found: null, scanned: true });
  for (const status of [503, 408]) { answer = status; const later = h.seed(`av3${status}`, { thumbnailURL: FIRST }); await h.open().Run(); assert.equal(h.get(later).thumbnailPick.wait, true, '一時的な失敗は、画像なしと決めつけない'); h.library.records.delete(later.token); }
  h.details.length = 1; answer = 'offline'; const waiting = h.seed('av32', { thumbnailURL: FIRST }); await h.open().Run(); assert.equal(h.get(waiting).thumbnailPick.wait, true); assert.equal(h.details.length, 2);
  answer = 'missing'; h.asked.length = 0; await h.open().Run(); assert.equal(h.get(waiting).thumbnailPick.wait, undefined); assert.equal(h.asked.length, 0, '表紙が得られなければ、動画は調べ直さない'); assert.deepEqual(h.images(waiting), ['cover-video.png']);
});

test('requests stop after three failures in a row, or at once when Bilibili refuses with a code', async t => {
  const run = async (details, loadImage) => { const h = Fixture(t, { details, loadImage }); for (let i = 1; i <= 6; i++) h.seed(`av90${i}`, { thumbnailURL: FIRST }); await h.open().Run(); assert.equal(h.asked.filter(request => request.file).length, 6); return h.details.length; };
  assert.equal(await run(() => { throw new Error('timeout'); }), 3); assert.equal(await run(undefined, () => { throw new Error('fetch failed'); }), 3);
  assert.equal(await run(() => { throw Object.assign(new Error('risk'), { apiCode: -352 }); }), 1);
  let count = 0; assert.equal(await run(undefined, () => { if (++count % 3) throw new Error('fetch failed'); return Jpeg(2); }), 6, '間に成功があれば続ける');
});

test('when the list cannot be written the work halts instead of judging and asking again', async t => {
  const h = Fixture(t); for (let i = 1; i <= 25; i++) h.seed(`av80${i}`, { thumbnailURL: i > 3 ? FIRST : PUBLIC, cover: null });
  h.library.CommitRecords = () => { throw new Error('ENOSPC'); }; h.library.CommitRecord = () => { throw new Error('ENOSPC'); };
  const refresh = h.open({ loadImage: async () => { throw Object.assign(new Error('サムネイルを取得できません（HTTP 404）。'), { httpStatus: 404 }); } }); await refresh.Run();
  assert.ok(h.asked.length <= 25, String(h.asked.length)); assert.equal(new Set(h.details).size, h.details.length); const count = h.asked.length;
  refresh.Start(); await new Promise(resolve => setTimeout(resolve, 20)); assert.equal(h.asked.length, count);
});

test('when nothing is clear anywhere the published thumbnail is used unless it is bad or the old picture is clear', async t => {
  for (const kind of ['video', 'audio']) for (const [published, now, replaced, found] of [[keep(), keep(), true, null], [keep(), keep(null, true), true, null], [keep(null, true), keep(), false, null], [keep(), keep('person'), false, 'person']]) {
    const h = Fixture(t, { pick: request => request.image === Jpeg(2) ? published : now }), record = h.seed('av42', { kind, thumbnailURL: FIRST }); await h.open().Run();
    assert.equal(cover(h, record) === Jpeg(2), replaced, `${kind} ${JSON.stringify([published, now])}`); assert.ok(cover(h, record)); assert.equal(h.get(record).thumbnailPick.found, found);
  }
});

test('an audio download keeps a clear picture when the published thumbnail is not clear', async t => {
  const h = Fixture(t, { pick: request => request.image === Jpeg(2) || request.file ? keep() : keep('person') }), record = h.seed('av41', { kind: 'audio', thumbnailURL: FIRST }); await h.open().Run();
  assert.equal(h.asked[0].file, null); assert.equal(h.get(record).thumbnail.file, record.thumbnail.file); assert.deepEqual(h.get(record).thumbnailPick, { rule: THUMBNAIL_RULE, found: 'person', scanned: false });
  // 音声の側だけで決めた印が動画にも写っていたら、動画の中を調べる
  const video = h.seed('av42', { thumbnailPick: { rule: THUMBNAIL_RULE, found: null, scanned: false } }); await h.open().Run();
  assert.equal(path.basename(h.asked.at(-1).file), 'video.mp4'); assert.equal(h.get(video).thumbnailPick.scanned, true);
});

test('it waits while songs are being saved, and never overwrites a song that was saved again meanwhile', async t => {
  const h = Fixture(t, { pick: () => scene(5) }), record = h.seed('av51'), refresh = h.open(); h.library.controller = new AbortController();
  await refresh.Run(); assert.equal(h.asked.length, 0); h.library.controller = null;
  for (let i = 0; i < 100 && !h.changed.length; i++) await new Promise(resolve => setTimeout(resolve, 5));
  assert.equal(cover(h, record), Jpeg(1), '保存が終わると自動で再開する'); await refresh.running;

  const again = h.seed('av52'), other = h.open({ extract: async () => { const now = h.get(again); h.library.records.set(again.token, { ...now, file: 'media/av52-p1/new.mp4' }); return Jpeg(1); } });
  fs.writeFileSync(h.library.ResolvePath('media/av52-p1/new.mp4'), 'media'); await assert.rejects(other.Refresh(again), /更新/);
  assert.equal(h.get(again).thumbnail.file, again.thumbnail.file); assert.deepEqual(h.images(again), ['cover-video.png'], '作りかけの画像を残さない');
});

test('a picture in use is kept until it is released, and a failed save of the list restores the old picture', async t => {
  const h = Fixture(t, { pick: () => scene(5) }), record = h.seed('av61'), release = h.library.Pin(h.library.File(record.token));
  await h.open().Run(); h.library.FlushCleanup(); assert.equal(cover(h, record), Jpeg(1)); assert.ok(fs.existsSync(h.library.ResolvePath(record.file)));
  release?.(); h.library.FlushCleanup(); assert.equal(h.images(record).length, 1); assert.ok(h.library.File(record.token));

  const failed = h.seed('av62'), commit = h.library.CommitRecord; h.library.CommitRecord = () => { throw new Error('disk full'); };
  await assert.rejects(h.library.ReplaceCover(h.get(failed), Jpeg(1), { pick: {} }), /disk full/); h.library.CommitRecord = commit;
  assert.deepEqual(h.images(failed), ['cover-video.png']); assert.equal(h.get(failed).thumbnail.file, failed.thumbnail.file);
});

test('a changed download folder or a running clean-up is never written to', async t => {
  const h = Fixture(t, { pick: () => scene(5) }), record = h.seed('av63'), other = path.join(h.root, 'other'); fs.cpSync(h.library.directory, other, { recursive: true });
  const save = h.library.SaveCoverData.bind(h.library), from = h.library.directory; h.library.SaveCoverData = async (...args) => { const made = await save(...args); h.library.SetDirectory(other); return made; };
  assert.equal(await h.library.ReplaceCover(record, Jpeg(1), { pick: {} }), false); assert.equal(h.library.directory, other); assert.equal(h.get(record).thumbnail.file, record.thumbnail.file);
  assert.ok(cover(h, record)); assert.deepEqual(fs.readdirSync(path.dirname(path.join(from, record.file))).sort(), ['cover-video.png', 'video.mp4']);
  h.library.SaveCoverData = save; h.library.organizing = true; assert.equal(h.open().Busy(), true); assert.equal(await h.library.ReplaceCover(h.get(record), Jpeg(1), { pick: {} }), false); assert.equal(h.library.MarkCovers([]), false);
});

test('songs on screen go first, and closing stops the work and keeps finished marks', async t => {
  let refresh; const h = Fixture(t, { pick: (_request, count) => { if (count === 2) refresh.Close(); return keep(); } }), songs = ['av71', 'av72', 'av73'].map(id => h.seed(id));
  refresh = h.open(); refresh.Prefer(h.get(songs[2])); await refresh.Run();
  assert.match(h.asked[0].file, /av73/); assert.equal(h.asked.length, 2); assert.deepEqual(songs.map(record => !!h.get(record).thumbnailPick), [false, false, true]);
  refresh.Start(); await new Promise(resolve => setTimeout(resolve, 10)); assert.equal(h.asked.length, 2);
});
