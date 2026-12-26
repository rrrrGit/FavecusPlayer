'use strict';
// 届いたファイルを、同期済み・取り込み済みの「ファイルのない曲」へ入れること（リストは二重にしない）。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { randomUUID } = require('node:crypto');
const { Store } = require('../../src/core/library/store.cjs');
const { LibraryArchive } = require('../../src/core/transfer/library-archive.cjs');
const { OfflineLibrary, Key } = require('../../src/core/downloads/offline-library.cjs');
const { ParseBilibili } = require('../../src/core/bilibili/urls.cjs');
const T = require('../../src/core/transfer/library-transfer.cjs');
const App = require('../../src/core/library/library-app.cjs');
const Engine = require('../../src/core/sync/sync-engine.cjs');
const Merge = require('../../src/core/sync/sync-merge.cjs');

const T0 = Date.UTC(2026, 11, 26), Copy = value => JSON.parse(JSON.stringify(value));
const Local = (title, fileName = `${randomUUID()}.mp3`) => ({ id: randomUUID(), mediaId: randomUUID(), title, addedAt: '2026-11-13T00:00:00.000Z', type: 'local', fileName });
const Video = (title, letter) => ({ id: randomUUID(), mediaId: randomUUID(), title, addedAt: '2026-11-13T00:00:00.000Z', type: 'bilibili', ...ParseBilibili(`BV1${letter.repeat(9)}`) });
const List = (name, entries, childIds = []) => ({ id: randomUUID(), name, entries, childIds, createdAt: '2026-11-13T00:00:00.000Z', lastAddedAt: '', includeInAll: true });
const Library = (playlists, roots = playlists.map(p => p.id)) => ({ version: 3, identityVersion: 2, videoAliases: [], rootPlaylistIds: roots, playlists, activePlaylistId: roots[0] || null });
const Outline = library => library.playlists.map(p => `${p.name}: ${p.entries.map(e => e.title).join('・')}`).sort();

// 同期する2台（実際のアプリと同じ合成を通す）。
function Devices(pc) {
  const repo = new Engine.MemorySyncRepository(), devices = { pc: Engine.NewDevice('pc'), phone: Engine.NewDevice('phone') }, libraries = { pc: Copy(pc), phone: Library([]) };
  let clock = T0;
  Engine.Initialize(devices.pc, libraries.pc, clock, Merge.ContextOf(libraries.pc));
  const Edit = (name, library) => { libraries[name] = library; Engine.Edit(devices[name], library, clock += 1000, Merge.ContextOf(library)); };
  const Sync = async (...order) => {
    clock += 1000;
    for (let i = 0; i < 3; i++) for (const name of order.length ? order : ['pc', 'phone']) {
      const result = await Engine.Sync(devices[name], repo, clock, Merge.ContextOf(libraries[name])); assert.equal(result.ok, true);
      libraries[name] = { ...libraries[name], ...Merge.MergeView(libraries[name], devices[name].view).next };
    }
  };
  return { libraries, Edit, Sync };
}
const PlanOf = (library, available, mode = 'media') => {
  const out = T.Export({ library, mode, available });
  return T.Prepare(T.BuildShareInput(JSON.parse(out.identity), out.records.map(r => JSON.parse(r.text)))).plan;
};

test('after a sync, an archive fills the songs that have no file and adds no lists on either device', async () => {
  const song = Local('手持ちの曲'), d = Devices(Library([List('PCの曲', [song]), List('動画だけ', [Video('動画', 'a')])]));
  await d.Sync();
  const before = Copy(d.libraries.phone), wanted = `${song.id}.mp3`, plan = PlanOf(d.libraries.pc, [song.fileName]);
  assert.equal(before.playlists.flatMap(p => p.entries).find(e => e.id === song.id).fileName, wanted);
  assert.deepEqual(new Set(T.IdenticalIds(before, plan)), new Set(before.playlists.map(p => p.id)), 'ファイル名が端末ごとに違っても、同じリストと分かる');
  const request = { text: JSON.stringify(before), plan, ids: [], available: [song.fileName], existing: [], fillOnly: true, newIds: [], now: '2026-12-26T00:00:00.000Z' };
  const result = App.TransferImport(request);
  assert.equal(result.error, undefined); assert.equal(result.text, request.text); assert.equal(result.imported, 0);
  assert.deepEqual(result.fills, [{ from: song.fileName, to: wanted }]);
  assert.deepEqual(App.TransferImport({ ...request, existing: [wanted] }).fills, [], 'ファイルがあれば、入れ直さない');
  d.Edit('phone', JSON.parse(result.text)); await d.Sync();
  for (const name of ['pc', 'phone']) assert.deepEqual(Outline(d.libraries[name]), ['PCの曲: 手持ちの曲', '動画だけ: 動画']);
  assert.equal(d.libraries.pc.playlists.flatMap(p => p.entries).find(e => e.id === song.id).fileName, song.fileName, 'PC側のファイル名は変わらない');
});

test('PlanFill serves every song that shares one file, and never replaces files or mixes formats', () => {
  const file = `${randomUUID()}.mp3`, a = Local('A', file), b = Local('B', file), c = Local('C'), d = Local('D'), other = Local('別の曲');
  const library = Library([List('一覧', [{ ...a, fileName: `${a.id}.mp3` }, { ...b, fileName: `${b.id}.mp3` }, c, { ...d, fileName: `${d.id}.flac` }, other])]);
  const fills = T.PlanFill({ library, incoming: [a, b, c, d], existing: [c.fileName] });
  assert.deepEqual(fills, [{ from: file, to: `${a.id}.mp3` }, { from: file, to: `${b.id}.mp3` }]);
  const twice = Library([List('1', [{ ...a, fileName: c.fileName }]), List('2', [{ ...b, fileName: c.fileName }])]);
  assert.equal(T.PlanFill({ library: twice, incoming: [a, b], existing: [] }).length, 1, '同じファイルを使う曲には、1回だけ入れる');
});

test('information archives never fill, and a declared file that is not in the archive is left out', () => {
  const song = Local('曲'), library = Library([List('一覧', [song])]), missing = Copy(library); missing.playlists[0].entries[0].fileName = `${song.id}.mp3`;
  const options = { library: missing, ids: [], existing: [], fillOnly: true, createId: randomUUID };
  assert.deepEqual(T.Import({ ...options, plan: PlanOf(library, [], 'information'), available: [] }).fills, []);
  assert.deepEqual(T.Import({ ...options, plan: PlanOf(library, []), available: [] }).fills, [], '相手にもファイルがない');
  assert.deepEqual(T.Import({ ...options, plan: PlanOf(library, [song.fileName]), available: [] }).fills, []);
});

test('a changed child brings neither its unchanged siblings nor their copies, unless they are chosen directly', () => {
  const a1 = List('A1', [Video('e', 'e')]), a = List('A', [Video('a', 'a')], [a1.id]), b = List('B', [Video('b', 'b')]), p = List('P', [], [a.id, b.id]), library = Library([p, a, a1, b], [p.id]);
  const edited = Copy(library); edited.playlists[3].entries.push(Video('c', 'c'));
  const plan = PlanOf(edited, []), names = ids => T.Import({ library, plan, ids, available: [], createId: randomUUID }).library.playlists.slice(4).map(q => q.name).sort();
  assert.deepEqual(new Set(T.IdenticalIds(library, plan)), new Set([a.id, a1.id]));
  assert.deepEqual(names([p.id, b.id]), ['B（取り込み1）', 'P（取り込み1）']); assert.deepEqual(names([p.id]), ['B（取り込み1）', 'P（取り込み1）']);
  assert.deepEqual(names([p.id, a.id]), ['A1（取り込み1）', 'A（取り込み1）', 'B（取り込み1）', 'P（取り込み1）'], '直接選んだリストは、中のリストも一緒に増やす');
});

test('a copy of a synced list never takes over songs that have not been synced yet', async () => {
  for (const order of [['pc', 'phone'], ['phone', 'pc']]) {
    const list = List('L', [Video('a', 'a'), Video('b', 'b')]), d = Devices(Library([list]));
    await d.Sync();
    const edited = Copy(d.libraries.pc); edited.playlists[0].entries.push(Video('c', 'c')); d.Edit('pc', edited);
    const imported = T.Import({ library: Copy(d.libraries.phone), plan: PlanOf(edited, []), ids: [list.id], available: [], createId: randomUUID });
    d.Edit('phone', imported.library); await d.Sync(...order);
    for (const name of ['pc', 'phone']) assert.deepEqual(Outline(d.libraries[name]), ['L: a・b・c', 'L（取り込み1）: a・b・c'], order.join());
  }
});

// Windows版（実際のZIPとフォルダー）
function Machine(t, library) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-fill-')); t.after(() => fs.rmSync(directory, { recursive: true, force: true }));
  const store = new Store(directory, {}); store.data = { ...store.data, ...Copy(library) }; store.Save();
  const offline = new OfflineLibrary({ directory: path.join(directory, 'downloads'), settingsFile: path.join(directory, 'download-settings.json'), ffmpeg: process.execPath, libraryData: () => store.data });
  return { directory, store, offline, archive: new LibraryArchive(store, offline) };
}
function Seed(offline, value, content) {
  const video = ParseBilibili(value), token = `${Key(video.url, 'video')}.mp4`, file = `media/${video.videoId}-p1/video.mp4`, full = path.join(offline.directory, file);
  fs.mkdirSync(path.dirname(full), { recursive: true }); fs.writeFileSync(full, content);
  offline.CommitRecord({ token, url: video.url, aliases: [video.url], file, layout: 4, kind: 'video', bytes: Buffer.byteLength(content), duration: 10, height: 720, requestedHeight: 720, savedAt: '2026-11-13T00:00:00.000Z' });
}
// PCと、同じリストを同期で受け取った（実体のない）もう1台
async function Pair(t) {
  const song = Local('手持ちの曲'), video = Video('動画', 'a'), lists = [List('まとめ', [song, video])], source = Machine(t, Library(lists));
  fs.writeFileSync(path.join(source.store.media, song.fileName), 'local audio'); Seed(source.offline, video.url, 'saved video');
  const synced = Copy(lists); synced[0].entries[0].fileName = `${song.id}.mp3`;
  const target = Machine(t, Library(synced)), file = path.join(source.directory, 'out.zip');
  await source.archive.Export(file, undefined, { mode: 'media' });
  return { source, target, file, song, video, place: path.join(target.store.media, `${song.id}.mp3`) };
}

test('Windows: fill-only imports put local files and saved videos into the existing songs without touching the library', async t => {
  const h = await Pair(t), before = fs.readFileSync(path.join(h.target.directory, 'library.json'), 'utf8'), plan = await h.target.archive.Prepare(h.file);
  assert.equal(plan.fillable, 2); assert.ok(plan.playlists.every(p => p.identical));
  const result = await h.target.archive.Commit(plan.id, [], { fillOnly: true });
  assert.equal(result.filled, 1); assert.equal(result.downloaded, 1); assert.equal(result.imported, 0);
  assert.equal(fs.readFileSync(h.place, 'utf8'), 'local audio'); assert.equal(result.state.playlists[0].entries[0].missing, false);
  assert.equal(fs.readFileSync(h.target.offline.Find(h.video, 'video', true).path, 'utf8'), 'saved video');
  assert.equal(fs.readFileSync(path.join(h.target.directory, 'library.json'), 'utf8'), before);
  assert.deepEqual(fs.readdirSync(h.target.store.media), [path.basename(h.place)], '一時フォルダーを残さない');
  const again = await h.target.archive.Prepare(h.file); assert.equal(again.fillable, 0);
  const repeated = await h.target.archive.Commit(again.id, [], { fillOnly: true }); assert.equal(repeated.filled + repeated.downloaded, 0);
});

test('Windows: a chosen list is still copied, and the existing songs are filled at the same time', async t => {
  const h = await Pair(t), plan = await h.target.archive.Prepare(h.file), result = await h.target.archive.Commit(plan.id, plan.playlists.map(p => p.id));
  assert.equal(result.imported, 1); assert.equal(result.filled, 1); assert.equal(result.downloaded, 1);
  assert.equal(result.state.playlists.length, 2); assert.ok(result.state.playlists.flatMap(p => p.entries).filter(e => e.type === 'local').every(e => !e.missing));
  assert.equal(fs.readdirSync(h.target.store.media).length, 2);
});

test('Windows: a damaged or absent file of another song does not stop the chosen list', async t => {
  const h = await Pair(t), other = List('別のリスト', [Video('別の曲', 'z')]); h.source.store.data.playlists.push(other); h.source.store.data.rootPlaylistIds.push(other.id); h.source.store.Save();
  await h.source.archive.Export(h.file, undefined, { mode: 'media' });
  const bytes = fs.readFileSync(h.file), at = bytes.indexOf('local audio'); assert.ok(at > 0); bytes[at] ^= 0xff; fs.writeFileSync(h.file, bytes);
  const plan = await h.target.archive.Prepare(h.file), result = await h.target.archive.Commit(plan.id, [other.id]);
  assert.equal(result.imported, 1); assert.equal(result.unreadable, 1); assert.equal(result.filled, 0); assert.equal(result.downloaded, 1); assert.deepEqual(fs.readdirSync(h.target.store.media), []);
  // 宣言だけがあり、実体のフォルダーが添えられていないJSON
  const folder = (await h.source.store.Export(h.source.directory)).folder, json = path.join(folder, 'favecus-player-library.json'), moved = path.join(h.target.directory, 'only.json'); fs.copyFileSync(json, moved);
  const bare = await h.target.archive.Prepare(moved); assert.equal(bare.fillable, 0); await h.target.archive.Cancel(bare.id);
  const beside = await h.target.archive.Prepare(json); assert.equal(beside.fillable, 1);
  const filled = await h.target.archive.Commit(beside.id, [], { fillOnly: true }); assert.equal(filled.filled, 1); assert.equal(fs.readFileSync(h.place, 'utf8'), 'local audio');
});

test('Windows: a failure removes only the files this import placed, and an existing file is never replaced', async t => {
  const h = await Pair(t), broken = await h.target.archive.Prepare(h.file);
  h.target.offline.CommitRecords = () => { throw new Error('保存できません'); };
  await assert.rejects(h.target.archive.Commit(broken.id, [], { fillOnly: true }), /保存できません/);
  assert.deepEqual(fs.readdirSync(h.target.store.media), []); delete h.target.offline.CommitRecords;
  // 調べたあと、取り出している間に同じ名前のファイルが置かれた
  const plan = await h.target.archive.Prepare(h.file), link = fs.promises.link;
  t.after(() => { fs.promises.link = link; });
  fs.promises.link = async (from, to) => { if (to === h.place && !fs.existsSync(to)) fs.writeFileSync(to, 'placed by someone else'); return link(from, to); };
  const result = await h.target.archive.Commit(plan.id, [], { fillOnly: true });
  assert.equal(result.filled, 0); assert.equal(result.downloaded, 1); assert.equal(fs.readFileSync(h.place, 'utf8'), 'placed by someone else');
});
