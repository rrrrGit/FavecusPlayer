'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path'), os = require('node:os');
const { randomUUID } = require('node:crypto');
const { Store } = require('../../src/core/library/store.cjs');
const { OfflineLibrary, Key } = require('../../src/core/downloads/offline-library.cjs');
const { ParseBilibili } = require('../../src/core/bilibili/urls.cjs');
const RegisterDownloads = require('../../src/main/ipc-downloads.cjs');
const image = fs.readFileSync(path.join(__dirname, '../../build/music.png'));

function Fixture(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-removal-')); let library;
  const store = new Store(path.join(root, 'data'), { committed: () => library?.ScheduleCleanup() });
  const options = { directory: path.join(root, 'downloads'), settingsFile: path.join(root, 'settings.json'), ffmpeg: process.execPath, libraryData: () => store.data, referenceData: () => store.SavedData() };
  library = new OfflineLibrary(options); const libraries = [library];
  t.after(() => { for (const value of libraries) value.cleanup.Dispose(); fs.rmSync(root, { recursive: true, force: true }); });
  const handlers = {}, rules = {}, main = store.data.activePlaylistId;
  RegisterDownloads({ Handle: (name, run) => { handlers[name] = run; }, ParseBilibili, store, offline: library, autoDownloads: { All: () => rules } });
  const add = (id, playlistId = main) => { store.Apply({ type: 'add', playlistId, urls: `https://www.bilibili.com/video/${id}` }); return store.Playlist(playlistId).entries.at(-1); };
  const seed = (id, kind = 'video', cover, aliases) => {
    const url = ParseBilibili(`https://www.bilibili.com/video/${id}`).url, ext = kind === 'video' ? 'mp4' : 'm4a', file = `media/${id}/${kind}-${randomUUID()}.${ext}`;
    fs.mkdirSync(path.dirname(library.ResolvePath(file)), { recursive: true }); fs.writeFileSync(library.ResolvePath(file), 'media');
    cover ||= `media/${id}/cover-${randomUUID()}.png`; fs.writeFileSync(library.ResolvePath(cover), image);
    const record = { token: `${Key(url, kind)}.${ext}`, url, ...(aliases ? { aliases: [url, ...aliases] } : {}), kind, layout: 4, file, bytes: 5, thumbnail: { file: cover, bytes: image.length } }; library.CommitRecord(record); return record;
  };
  const list = name => { store.Apply({ type: 'create', name }); return store.data.playlists.find(p => p.name === name).id; };
  const exists = name => fs.existsSync(library.ResolvePath(name));
  const restart = () => { library.cleanup.Dispose(); const next = new OfflineLibrary(options); libraries.push(next); return next; };
  return { store, library, handlers, rules, main, add, seed, list, exists, restart, song: entry => ({ playlistId: main, entryId: entry.id, entryURL: entry.url }) };
}
const call = (h, name, options) => h.handlers[`downloads:${name}`](options);

test('1曲の動画だけを消すと、音声・共有の表紙・曲は残り、残りも消すとフォルダーごと片付く', async t => {
  const h = Fixture(t), entry = h.add('av1'), video = h.seed('av1'), audio = h.seed('av1', 'audio', video.thumbnail.file), other = h.seed('av2'); h.add('av2');
  assert.deepEqual(await call(h, 'saved-summary', h.song(entry)), { count: 2, bytes: 10, kinds: { video: 5, audio: 5 }, shared: 0, auto: false });
  assert.deepEqual(await call(h, 'remove-saved', { ...h.song(entry), kinds: ['video'] }), { removed: 1, freed: 5, kept: 0 });
  assert.equal(h.exists(video.file), false); assert.ok(h.library.File(audio.token)); assert.ok(h.library.Cover(audio.token));
  assert.equal((await call(h, 'remove-saved', h.song(entry))).removed, 1);
  assert.equal(h.exists('media/av1'), false); assert.ok(h.library.File(other.token));
  h.library.FlushCleanup();
  const next = h.restart(); assert.equal(next.indexError, ''); assert.equal(next.records.size, 1);
  assert.equal(h.store.Playlist(h.main).entries.length, 2, '曲はリストに残る');
});
test('リスト単位では、ほかのリストにもある曲の保存を残し、件数を知らせる', async t => {
  const h = Fixture(t); h.add('av1'); h.add('av2'); h.add('av2', h.list('別'));
  const own = h.seed('av1'), shared = h.seed('av2');
  const info = await call(h, 'saved-summary', { playlistId: h.main }); assert.equal(info.count, 1); assert.equal(info.shared, 1);
  assert.equal((await call(h, 'remove-saved', { playlistId: h.main })).removed, 1);
  assert.equal(h.library.File(own.token), null); assert.ok(h.library.File(shared.token));
});
test('ほかのリストに別の表記（av・BV）で入っている曲の保存も、リスト単位では残す', async t => {
  const h = Fixture(t), bv = 'https://www.bilibili.com/video/BV1xx411c7mD/', a = h.add('av170001'), b = h.add('BV1xx411c7mD', h.list('別')), own = h.seed('av2'), record = h.seed('av170001', 'video', undefined, [bv]); h.add('av2');
  assert.equal(h.library.Find(b, 'video', true)?.token, record.token, '記録の別名で、どちらの表記からも使える');
  const info = await call(h, 'saved-summary', { playlistId: h.main }); assert.equal(info.count, 1); assert.equal(info.shared, 1);
  assert.equal((await call(h, 'remove-saved', { playlistId: h.main })).removed, 1); assert.equal(h.library.File(own.token), null); assert.ok(h.library.Find(b, 'video', true)); assert.ok(h.library.Find(a, 'video', true));
  assert.equal((await call(h, 'remove-saved', h.song(a))).removed, 1, '1曲を選んだときは、別の表記の保存も消す'); assert.equal(h.library.Find(b, 'video', true), null);
});
test('消している間は保存を始めず、ほかの処理が始まったときは、理由を付けて途中で止める', async t => {
  const h = Fixture(t); for (let i = 0; i < 150; i++) { h.add(`av${1000 + i}`); h.seed(`av${1000 + i}`); } let started;
  setImmediate(() => { started = 0; try { h.library.Start(h.store.Playlist(h.main).entries, { kind: 'audio', playlistId: h.main }); } catch (error) { started = error.message; } h.library.importing = true; });
  await assert.rejects(call(h, 'remove-saved', { all: true }), /100件を消したところで.*止めました/); h.library.importing = false;
  assert.match(started, /終わってから/); assert.equal(h.library.controller, null); assert.equal(h.library.records.size, 50);
  assert.equal((await call(h, 'remove-saved', { all: true })).removed, 50); assert.equal(h.library.removing, false);
});
test('すべて消しても、使用中のもの・中身が変わったもの・管理外のファイルは残す', async t => {
  const h = Fixture(t), many = Array.from({ length: 230 }, (_, i) => { h.add(`av${1000 + i}`); return h.seed(`av${1000 + i}`); });
  const [playing, changed] = many, foreign = path.join(h.library.directory, 'media', 'my-own.mp4'); fs.writeFileSync(foreign, 'mine');
  fs.writeFileSync(h.library.ResolvePath(changed.file), 'changed!'); const release = h.library.Pin(playing);
  assert.deepEqual(await call(h, 'remove-saved', { all: true }), { removed: 228, freed: 1140, kept: 1 });
  assert.ok(h.library.File(playing.token)); assert.ok(h.library.Cover(playing.token)); assert.equal(h.exists(changed.file), true); assert.equal(fs.readFileSync(foreign, 'utf8'), 'mine');
  release(); assert.equal((await call(h, 'remove-saved', { all: true })).removed, 1); assert.equal(h.exists(playing.file), false);
  assert.equal(h.library.organizing, false);
});
test('削除待ちの音声が残っている曲を消しても、後の整理で音声が戻らない', async t => {
  const h = Fixture(t), entry = h.add('av1'), video = h.seed('av1'), audio = { ...h.seed('av1', 'audio', video.thumbnail.file), duration: 9 };
  h.library.CommitRecord(audio); h.library.CommitRecord({ ...video, duration: 9 }, audio); assert.equal(h.library.cleanupRecords.length, 1);
  assert.equal((await call(h, 'remove-saved', h.song(entry))).removed, 2);
  h.library.FlushCleanup(); assert.equal(h.library.records.size, 0); assert.equal(h.exists(audio.file), false); assert.equal(h.library.cleanupRecords.length, 0);
});
test('動画だけを消しても、まだ片付いていない音声と、その表紙は使える', async t => {
  const h = Fixture(t), entry = h.add('av1'), video = h.seed('av1'), audio = { ...h.seed('av1', 'audio', video.thumbnail.file), duration: 9 };
  h.library.CommitRecord(audio); const release = h.library.Pin({ file: audio.file }); h.library.CommitRecord({ ...video, duration: 9 }, audio); // 音声を再生している間に、動画の保存が終わった
  assert.equal((await call(h, 'remove-saved', { ...h.song(entry), kinds: ['video'] })).removed, 1); release(); h.library.FlushCleanup();
  assert.equal(h.exists(video.file), false); assert.ok(h.library.File(audio.token)); assert.ok(h.library.Cover(audio.token), '表紙は音声が使っている');
});
test('件数が多く、途中で自動の整理が動いても、消し残さない', async t => {
  const h = Fixture(t); h.add('av1'); const video = h.seed('av1'), audio = { ...h.seed('av1', 'audio', video.thumbnail.file), duration: 9 };
  h.library.CommitRecord(audio); h.library.CommitRecord({ ...video, duration: 9 }, audio); for (let i = 0; i < 150; i++) { h.add(`av${1000 + i}`); h.seed(`av${1000 + i}`); }
  clearImmediate(h.library.cleanup.scheduled); h.library.cleanup.scheduled = null; assert.equal(h.library.cleanupRecords.length, 1);
  setImmediate(() => h.library.FlushCleanup()); await call(h, 'remove-saved', { all: true });
  assert.equal(h.library.records.size, 0); assert.equal(h.exists(audio.file), false); assert.equal(h.library.cleanupRecords.length, 0);
});
test('消せなかったファイルは記録を残し、表紙だけ消せないときは削除待ちに入れる', async t => {
  const h = Fixture(t), a = h.add('av1'), b = h.add('av2'), locked = h.seed('av1'), cover = h.seed('av2'), unlink = fs.unlinkSync;
  const blocked = [locked.file, cover.thumbnail.file].map(name => h.library.ResolvePath(name));
  t.mock.method(fs, 'unlinkSync', file => { if (blocked.includes(file)) throw Object.assign(new Error('busy'), { code: 'EBUSY' }); return unlink(file); });
  assert.deepEqual(await call(h, 'remove-saved', h.song(a)), { removed: 0, freed: 0, kept: 1 }); assert.ok(h.library.File(locked.token));
  assert.equal((await call(h, 'remove-saved', h.song(b))).removed, 1);
  assert.equal(h.library.records.has(cover.token), false); assert.equal(h.library.cleanupRecords.length, 1); const next = h.restart(); assert.equal(next.indexError, '');
  next.FlushCleanup(); assert.equal(next.cleanupRecords.length, 1); blocked.length = 0; next.FlushCleanup();
  assert.equal(next.cleanupRecords.length, 0, '使用中でなくなれば、後の整理で片付く'); assert.equal(h.exists(cover.thumbnail.file), false); assert.ok(next.File(locked.token));
});
test('保存中・一覧の先行変更・曲の変更があるときは、何も消さずに断る', async t => {
  const h = Fixture(t), entry = h.add('av1'), record = h.seed('av1');
  h.library.controller = new AbortController(); await assert.rejects(call(h, 'remove-saved', { all: true }), /終わってから/); h.library.controller = null;
  await assert.rejects(async () => call(h, 'remove-saved', { ...h.song(entry), entryURL: 'https://example.com/' }), /対象の曲が変わりました/);
  await assert.rejects(async () => call(h, 'remove-saved', { ...h.song(entry), kinds: ['other'] }), /形式/);
  await assert.rejects(async () => call(h, 'remove-saved', undefined));
  fs.appendFileSync(h.library.ResolvePath('index.json'), ' '); await assert.rejects(call(h, 'remove-saved', { all: true }), /保存一覧が変わりました/);
  assert.ok(h.library.File(record.token)); assert.equal(h.library.organizing, false);
});
test('自動で保存するリストの曲が入っているときは、確認で知らせる', async t => {
  const h = Fixture(t), entry = h.add('av1'); h.seed('av1');
  assert.equal((await call(h, 'saved-summary', h.song(entry))).auto, false);
  h.rules[h.main] = { kind: 'audio', includeChildren: false };
  for (const target of [h.song(entry), { playlistId: h.main }, { all: true }]) assert.equal((await call(h, 'saved-summary', target)).auto, true);
});
