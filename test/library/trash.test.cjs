'use strict';
// 最近削除（保管・復元・同期整合・PC保管ファイルと配線）のテスト。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { readMain, readApp } = require('../support/source.cjs');
const Actions = require('../../src/core/library/library-actions.cjs');
const Trash = require('../../src/core/library/trash.cjs');
const { ValidateLibrary } = require('../../src/core/library/library-data.cjs');
const App = require('../../src/core/library/library-app.cjs');
const Eng = require('../../src/core/sync/sync-engine.cjs');
const { TrashStore } = require('../../src/core/library/trash-store.cjs');
const { Store } = require('../../src/core/library/store.cjs');
const { PlanMediaIds, LibraryMediaKey } = require('../../src/core/library/library-identity.cjs');

const id = (kind, n) => `0000000${kind}-0000-4000-8000-${String(n).padStart(12, '0')}`;
const P = n => id(1, n), E = n => id(2, n), M = n => id(3, n);
const NOW = '2026-11-19T12:00:00.000Z';
let counter = 100;
const ctx = { createId: () => id(9, counter++), now: () => NOW, cleanTitle: v => String(v) };
const entry = (n, extra = {}) => ({ id: E(n), mediaId: M(n), type: 'bilibili', title: `曲${n}`, addedAt: '2026-11-14T00:00:00.000Z', url: `https://www.bilibili.com/video/BV1${String(n).padStart(9, 'a')}/`, ...extra });
const list = (n, entries = [], childIds = []) => ({ id: P(n), name: `リスト${n}`, icon: '', entries, childIds, createdAt: '2026-11-14T00:00:00.000Z', lastAddedAt: '', includeInAll: true });
function Library() {
  return {
    version: 3, identityVersion: 2, videoAliases: [], activePlaylistId: P(1), rootPlaylistIds: [P(1), P(5)],
    playlists: [list(1, [entry(1)], [P(2), P(3)]), list(2, [entry(2), entry(3)], [P(4)]), list(3, [entry(4)], [P(4)]), list(4, [entry(5)]), list(5, [entry(6)])],
  };
}
const clone = v => JSON.parse(JSON.stringify(v));
const Delete = (library, action) => {
  const before = clone(library), after = clone(library);
  assert.equal(Actions.Apply(after, action, ctx), true);
  return { before, after, item: Trash.Capture(before, after, action, NOW) };
};
const restore = (library, item) => { const copy = clone(library); Trash.Restore(copy, item); return copy; };

test('restoring songs and playlists reuses media IDs assigned to the same video after deletion', () => {
  for (const action of [{ type: 'remove', playlistId: P(2), entryId: E(2) }, { type: 'delete', playlistId: P(2) }]) {
    const { after, item } = Delete(Library(), action);
    after.playlists.find(p => p.id === P(5)).entries.push(entry(2, { id: E(90), mediaId: M(90) }));
    const result = restore(after, item);
    assert.equal(result.playlists.find(p => p.id === P(2)).entries.find(e => e.id === E(2)).mediaId, M(90));
    ValidateLibrary(result);
    assert.doesNotThrow(() => PlanMediaIds(result.playlists, ctx.createId, LibraryMediaKey(result.videoAliases)));
    assert.equal((item.entry || item.playlist.entries[0]).mediaId, M(2), '保管データは変更しない');
  }
});

test('restoring a playlist shares IDs within its batch and appends when its recorded position is absent', () => {
  const { after, item } = Delete(Library(), { type: 'delete', playlistId: P(2) });
  item.playlist.entries.push(entry(2, { id: E(91), mediaId: M(91) }));
  item.changes[0].before = [P(3)];
  after.playlists[0].childIds.push(P(5));
  const result = restore(after, item), saved = result.playlists.find(p => p.id === P(2));
  assert.equal(saved.entries.at(-1).mediaId, M(2));
  assert.equal(result.playlists[0].childIds.at(-1), P(2));
  assert.doesNotThrow(() => PlanMediaIds(result.playlists, ctx.createId, LibraryMediaKey(result.videoAliases)));
});

test('restoring deleted playlists restores promoted children, multi-parent refs, and root/last positions', () => {
  const { before, after, item } = Delete(Library(), { type: 'delete', playlistId: P(2) });
  assert.notDeepEqual(after, before);
  assert.equal(item.kind, 'playlist');
  assert.match(item.label, /リスト2/);
  assert.deepEqual(restore(after, item), before);
  ValidateLibrary(restore(after, item));

  const multi = Library();
  multi.playlists[0].childIds = [P(2), P(3), P(4)];
  const r2 = Delete(multi, { type: 'delete', playlistId: P(4) });
  assert.equal(r2.item.changes.length, 3);
  assert.deepEqual(restore(r2.after, r2.item), r2.before);

  for (const target of [P(5), P(1), P(3)]) {
    const r3 = Delete(Library(), { type: 'delete', playlistId: target });
    const result = restore(r3.after, r3.item);
    assert.deepEqual({ ...result, activePlaylistId: 0 }, { ...r3.before, activePlaylistId: 0 });
    assert.equal(result.activePlaylistId, r3.after.activePlaylistId);
  }
});

test('changes made after delete are preserved when restoring (moved child is not pulled back)', () => {
  const { after, item } = Delete(Library(), { type: 'delete', playlistId: P(2) });
  const moved = clone(after);
  assert.equal(Actions.Apply(moved, { type: 'playlist-move', playlistId: P(4), parentId: P(5) }, ctx), true);
  const result = restore(moved, item);
  assert.deepEqual(result.playlists.find(p => p.id === P(5)).childIds, [P(4)]);
  assert.deepEqual(result.playlists.find(p => p.id === P(2)).childIds, []);
  assert.ok(result.playlists.find(p => p.id === P(1)).childIds.includes(P(2)));
  assert.equal(result.activePlaylistId, moved.activePlaylistId);
  ValidateLibrary(result);
});

test('restoring a removed song restores position once and refuses conflicts or forged items without mutating library', () => {
  const r = Delete(Library(), { type: 'remove', playlistId: P(2), entryId: E(2) });
  assert.deepEqual(restore(r.after, r.item), r.before);
  assert.throws(() => Trash.Restore(restore(r.after, r.item), r.item), /すでに戻っています/);

  const { after, item } = Delete(Library(), { type: 'delete', playlistId: P(2) });
  const revived = clone(after); revived.playlists.push(list(2));
  assert.throws(() => Trash.Restore(revived, item), /すでに戻っています/);
  const dup = clone(after); dup.playlists[0].entries.push(entry(2));
  const dupBefore = clone(dup);
  assert.throws(() => Trash.Restore(dup, item), /すでに別の場所/);
  assert.deepEqual(dup, dupBefore);

  const songRemoval = Delete(Library(), { type: 'remove', playlistId: P(5), entryId: E(6) });
  const noList = clone(songRemoval.after);
  noList.playlists = noList.playlists.filter(p => p.id !== P(5));
  noList.rootPlaylistIds = [P(1)];
  assert.throws(() => Trash.Restore(noList, songRemoval.item), /元のプレイリストがない/);
  const same = clone(songRemoval.after);
  same.playlists.find(p => p.id === P(5)).entries.push(entry(99, { url: entry(6).url, mediaId: M(6) }));
  assert.throws(() => Trash.Restore(same, songRemoval.item), /同じ動画/);

  for (const bad of [null, {}, { ...item, kind: 'x' }, { ...item, playlist: { ...item.playlist, id: 'not-an-id' } }, { ...item, changes: 'x' }, { ...item, position: -1 }, { ...item, deletedAt: 'never' }]) {
    assert.throws(() => Trash.Restore(clone(after), bad), /正しくない/);
  }
});

test('prune drops >30d items and caps count; capture filters non-deletes; shared App.Apply restores', () => {
  const make = (iso, n) => ({ ...Delete(Library(), { type: 'remove', playlistId: P(2), entryId: E(2) }).item, id: `t${n}`, deletedAt: iso });
  const kept = Trash.Prune([make('2026-10-01T00:00:00.000Z', 1), make('2026-11-18T00:00:00.000Z', 2), make('2026-11-10T00:00:00.000Z', 3)], NOW);
  assert.deepEqual(kept.map(i => i.id), ['t2', 't3']);
  assert.equal(Trash.Summary(kept[0], NOW).daysLeft, 29);
  assert.equal(Trash.Prune(Array.from({ length: Trash.MAX_ITEMS + 50 }, (_, n) => make('2026-11-18T00:00:00.000Z', n)), NOW).length, Trash.MAX_ITEMS);

  const lib = Library();
  assert.equal(Trash.Capture(lib, lib, { type: 'rename', playlistId: P(2), name: 'x' }, NOW), null);
  assert.equal(Trash.Capture(lib, lib, { type: 'delete', playlistId: P(2) }, NOW), null);
  assert.equal(Trash.Capture(lib, lib, { type: 'remove', playlistId: P(2), entryId: 'missing' }, NOW), null);

  const { before, after, item } = Delete(Library(), { type: 'delete', playlistId: P(2) });
  const result = App.Apply({ text: JSON.stringify(after), action: { type: 'restore', item }, ids: [], now: NOW });
  assert.equal(result.error, undefined);
  assert.deepEqual(JSON.parse(result.text), before);
});

const T0 = Date.UTC(2026, 10, 13);
const SetupSync = base => {
  const repo = new Eng.MemorySyncRepository(), devices = ['devA', 'devB'].map(n => Eng.NewDevice(n));
  for (const d of devices) Eng.Initialize(d, base, T0);
  return { repo, devices };
};
const SyncAll = async (repo, devices, now) => { for (let round = 0; round < 3; round++) for (const d of devices) assert.equal((await Eng.Sync(d, repo, now)).ok, true); };
const Canon = view => JSON.stringify({ roots: view.rootPlaylistIds, lists: view.playlists.map(p => [p.id, p.name, p.childIds, p.entries.map(e => e.id)]).sort() });
const syncLibrary = () => { const l = Library(); delete l.activePlaylistId; return l; };

test('sync: restoring a deleted playlist converges on both devices with songs, order, and children intact', async () => {
  const { repo, devices: [a, b] } = SetupSync(syncLibrary());
  await SyncAll(repo, [a, b], T0);
  const original = Canon(a.view);
  const view = clone(a.view), action = { type: 'delete', playlistId: P(2) }, before = clone(view);
  assert.equal(Actions.Apply(view, action, ctx), true);
  const item = Trash.Capture(before, view, action, NOW);
  Eng.Edit(a, view, T0 + 1000);
  await SyncAll(repo, [a, b], T0 + 2000);
  assert.equal(b.view.playlists.some(p => p.id === P(2)), false);
  const restored = clone(a.view); Trash.Restore(restored, item);
  Eng.Edit(a, restored, T0 + 3000);
  await SyncAll(repo, [a, b], T0 + 4000);
  assert.equal(Canon(b.view), original);
  assert.equal(Canon(a.view), Canon(b.view));
  ValidateLibrary(clone(b.view));
});

test('sync: a song added offline by B while A deleted the playlist is neither lost nor duplicated after restore', async () => {
  const { repo, devices: [a, b] } = SetupSync(syncLibrary());
  await SyncAll(repo, [a, b], T0);
  const viewB = clone(b.view); viewB.playlists.find(p => p.id === P(2)).entries.push(entry(50));
  Eng.Edit(b, viewB, T0 + 1500);
  const view = clone(a.view), action = { type: 'delete', playlistId: P(2) }, before = clone(view);
  Actions.Apply(view, action, ctx);
  const item = Trash.Capture(before, view, action, NOW);
  Eng.Edit(a, view, T0 + 1000);
  await SyncAll(repo, [a, b], T0 + 2000);
  const restored = clone(a.view); Trash.Restore(restored, item);
  Eng.Edit(a, restored, T0 + 3000);
  await SyncAll(repo, [a, b], T0 + 4000);
  assert.equal(Canon(a.view), Canon(b.view));
  const all = a.view.playlists.flatMap(p => p.entries.map(e => e.id));
  assert.equal(all.filter(x => x === E(50)).length, 1);
  for (const n of [2, 3]) assert.equal(all.filter(x => x === E(n)).length, 1);
  ValidateLibrary(clone(a.view));
});

test('PC TrashStore persists across restarts, drops damaged/expired items, and counts trashed entries as references', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-trash-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'trash.json');
  const { item } = Delete(Library(), { type: 'delete', playlistId: P(2) });
  const store = new TrashStore(file, () => NOW);
  assert.equal(store.Add({ ...item, kind: 'x' }), false);
  assert.equal(store.Add(item), true);
  assert.deepEqual(store.Entries().map(e => e.id), [E(2), E(3)]);
  const again = new TrashStore(file, () => NOW);
  assert.equal(again.List().length, 1);
  assert.equal(again.List()[0].daysLeft, 30);
  assert.deepEqual(again.Get(item.id).playlist.id, P(2));
  fs.writeFileSync(file, JSON.stringify({ version: 1, items: [item, { id: 'broken' }, null] }));
  assert.equal(new TrashStore(file, () => NOW).List().length, 1);
  // 本体破損時は .bak から復旧し、破損原本を .damaged-* へ退避する
  fs.writeFileSync(file, '{ not json');
  assert.equal(new TrashStore(file, () => NOW).List().length, 1);
  assert.ok(fs.readdirSync(dir).some(name => name.startsWith('trash.json.damaged-')));
  // 本体・.bak とも破損・不在なら空へ安全にフォールバックする
  fs.rmSync(`${file}.bak`, { force: true });
  fs.writeFileSync(file, '{ not json');
  assert.equal(new TrashStore(file, () => NOW).List().length, 0);
  fs.writeFileSync(file, JSON.stringify({ version: 1, items: [item] }));
  assert.equal(new TrashStore(file, () => '2027-01-01T00:00:00.000Z').List().length, 0);
  again.Remove(item.id);
  assert.equal(new TrashStore(file, () => NOW).List().length, 0);
});

test('PC Store keeps successful deletes, restores cleanly, and main/UI wire trash with offline references', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-store-trash-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const kept = [], store = new Store(dir, { trash: items => kept.push(...items) });
  store.Apply({ type: 'create', name: '消すリスト', select: false });
  const target = store.data.playlists.find(p => p.name === '消すリスト');
  store.Apply({ type: 'delete', playlistId: target.id });
  assert.equal(kept.length, 1);
  assert.equal(kept[0].kind, 'playlist');
  assert.equal(store.data.playlists.some(p => p.id === target.id), false);
  store.Apply({ type: 'restore', item: kept[0] });
  assert.equal(store.data.playlists.some(p => p.id === target.id), true);
  assert.throws(() => store.Apply({ type: 'restore', item: kept[0] }), /すでに戻っています/);
  const count = kept.length, rest = store.data.playlists.map(p => p.id);
  for (const pid of rest.slice(0, -1)) store.Apply({ type: 'delete', playlistId: pid });
  assert.throws(() => store.Apply({ type: 'delete', playlistId: store.data.playlists[0].id }), /最後/);
  assert.equal(kept.length, count + rest.length - 1);

  const read = file => fs.readFileSync(path.join(__dirname, '../..', file), 'utf8');
  const main = readMain();
  assert.match(main, /trash: items => \{ if \(!trashStore\.Add\(items\)\) Notify\(/);
  assert.match(main, /referenceData: \(\) => WithTrashedEntries\(store\.SavedData\(\)\)/);
  assert.match(read('src/preloads/ui.cjs'), /trashRestore: invoke\('trash:restore'\)/);
  assert.match(readApp(), /\['trash',\s*'最近削除',\s*TrashSettings/);
});

test('親の鍵は共有の子孫にも及び、鍵のある子孫の一括削除は変更前に止める', () => {
  const data = Library();
  Actions.Apply(data, { type: 'playlist-lock', playlistId: P(2), locked: true }, ctx);
  const before = clone(data);
  assert.throws(() => Actions.Apply(data, { type: 'delete', playlistId: P(4) }, ctx), /ロック/);
  assert.throws(() => Actions.Apply(data, { type: 'delete', playlistId: P(1), includeChildren: true }, ctx), /ロック/);
  assert.deepEqual(data, before);
  Actions.Apply(data, { type: 'playlist-lock', playlistId: P(2), locked: false }, ctx);
  assert.deepEqual(data, Library());
});

test('一括削除は別の親から辿れる子を保持し、最近削除から階層と順序を復元する', () => {
  for (const shared of [true, false]) {
    const data = Library();
    if (shared) data.playlists.at(-1).childIds = [P(3)];
    const { after, item } = Delete(data, { type: 'delete', playlistId: P(1), includeChildren: true });
    assert.deepEqual(after.playlists.map(p => p.id), shared ? [P(3), P(4), P(5)] : [P(5)]);
    assert.deepEqual(restore(after, item).playlists, data.playlists);
    assert.deepEqual(restore(after, item).rootPlaylistIds, data.rootPlaylistIds);
    ValidateLibrary(after);
  }
});

test('このリストだけの鍵は保存後も子に波及せず、対象を含む一括削除を止める', () => {
  const data = Library();
  Actions.Apply(data, { type: 'playlist-lock', playlistId: P(2), locked: true, includeChildren: false }, ctx);
  data.playlists = ValidateLibrary(data);
  const before = clone(data);
  for (const playlistId of [P(1), P(2)]) {
    assert.throws(() => Actions.Apply(data, { type: 'delete', playlistId, includeChildren: true }, ctx), /ロック/);
    assert.deepEqual(data, before);
  }
  assert.throws(() => Actions.Apply(data, { type: 'playlist-lock', playlistId: P(2), locked: true, includeChildren: 'no' }, ctx));
  assert.deepEqual(data, before);
  Actions.Apply(data, { type: 'delete', playlistId: P(4) }, ctx);
  assert.equal(data.playlists.some(p => p.id === P(4)), false);
});

test('共有の子はどちらかの親の保護を継承し、親を解除しても個別の鍵は残る', () => {
  const data = Library(), tree = require('../../src/ui/library-tree.js');
  const set = (n, locked, includeChildren) => Actions.Apply(data, { type: 'playlist-lock', playlistId: P(n), locked, includeChildren }, ctx);
  set(2, true, true);
  set(3, true, true);
  set(4, true, false);
  set(2, true, false);
  assert.ok(tree.InheritedLocks(data).has(P(4)));
  set(3, false);
  assert.ok(!tree.InheritedLocks(data).has(P(4)));
  assert.throws(() => Actions.Apply(data, { type: 'delete', playlistId: P(4) }, ctx), /ロック/);
  set(4, false);
  set(2, false);
  assert.deepEqual(data, Library());
});

test('子孫込みの再タップで孫まで個別の鍵を解除し、別の親からの保護は残す', () => {
  const data = Library(), tree = require('../../src/ui/library-tree.js');
  data.playlists.at(-1).childIds = [P(4)];
  const lock = (n, locked, includeChildren) => Actions.Apply(data, { type: 'playlist-lock', playlistId: P(n), locked, includeChildren }, ctx);
  lock(5, true, true);
  lock(4, true, false);
  lock(2, true, true);
  lock(1, true, false);
  lock(1, false, false);
  assert.equal(tree.LockValue(data.playlists[1]), true);
  assert.equal(tree.LockValue(data.playlists[3]), 'self');
  lock(1, true, true);
  lock(1, false, true);
  assert.deepEqual(data.playlists.map(tree.LockValue), [false, false, false, false, true]);
  assert.deepEqual([...tree.InheritedLocks(data)], [P(4)]);
  assert.throws(() => lock(1, false, true), /範囲/);
});

test('削除ロック拒否時に対象名と親由来を明示し、一括削除の最近削除ラベルに子孫件数と合計曲数を示す', () => {
  const data = Library();
  Actions.Apply(data, { type: 'playlist-lock', playlistId: P(2), locked: true, includeChildren: true }, ctx);
  assert.throws(() => Actions.Apply(data, { type: 'delete', playlistId: P(4) }, ctx), /「リスト4」は上のリストでロック/);
  assert.throws(() => Actions.Apply(data, { type: 'delete', playlistId: P(1), includeChildren: true }, ctx), /「リスト2」がロックされているため削除できません/);
  assert.throws(() => Actions.Apply(data, { type: 'delete', playlistId: P(2) }, ctx), /「リスト2」はロックされています/);

  const single = Delete(Library(), { type: 'delete', playlistId: P(2) });
  assert.equal(single.item.label, 'プレイリスト「リスト2」（2曲）');
  const bulk = Delete(Library(), { type: 'delete', playlistId: P(1), includeChildren: true });
  assert.equal(bulk.item.label, 'プレイリスト「リスト1」（子孫3件・計5曲）');
});

test('P0-2/P1-14: ゴミ箱復元はURL差し替え後のmediaId衝突を再採番し、DAG共有子リストの既存親子リンクを保持する', () => {
  const data = Library();
  // 共有子P(4)をP(1)にも直接繋いだ状態で、P(2)を削除→P(1)に別の子を追加してから復元しても、P(1)->P(4)が失われない
  data.playlists.find(p => p.id === P(1)).childIds.push(P(4));
  const { after, item } = Delete(data, { type: 'delete', playlistId: P(2) });
  // P(1)を変更して復元時のelse分岐（変更済み親からの復元）を通す
  after.playlists.find(p => p.id === P(1)).childIds.push(P(5));
  const restored = restore(after, item);
  assert.ok(restored.playlists.find(p => p.id === P(1)).childIds.includes(P(4)), '既存直接リンクP(1)->P(4)が保持される');
  ValidateLibrary(clone(restored));

  // URL差し替えで同じmediaIdが別曲に使われていても、ゴミ箱復元時に衝突回避して再採番されValidateLibraryを通る
  const lib = Library();
  const list1 = lib.playlists.find(p => p.id === P(1));
  const originalEntry = clone(list1.entries[0]);
  const delRes = Delete(lib, { type: 'remove', playlistId: P(1), entryId: originalEntry.id });
  const list5 = delRes.after.playlists.find(p => p.id === P(5));
  list5.entries.push({ ...entry(99), mediaId: originalEntry.mediaId });
  let nextId = 800;
  const restoredLib = clone(delRes.after);
  Trash.Restore(restoredLib, delRes.item, () => id(9, nextId++));
  ValidateLibrary(clone(restoredLib));
  const restoredEntry = restoredLib.playlists.find(p => p.id === P(1)).entries.find(e => e.id === originalEntry.id);
  assert.ok(restoredEntry);
  assert.notEqual(restoredEntry.mediaId, originalEntry.mediaId, '衝突したmediaIdは再採番される');

  // App.Apply 経由の復元でも PlanMediaIds 検証を通して整合性を保つ
  const applied = App.Apply({
    text: JSON.stringify(delRes.after),
    action: { type: 'restore', item: delRes.item },
    ids: [id(9, 901), id(9, 902), id(9, 903)],
    now: NOW,
  });
  ValidateLibrary(JSON.parse(applied.text));
});

test('TrashStore recovers previous items from .bak when main file is corrupted', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-trash-bak-'));
  try {
    const file = path.join(dir, 'trash.json');
    const trash = new TrashStore(file, () => NOW);
    const r1 = Delete(Library(), { type: 'remove', playlistId: P(2), entryId: E(2) });
    const r2 = Delete(Library(), { type: 'remove', playlistId: P(2), entryId: E(3) });
    trash.Add(r1.item);
    trash.Add(r2.item);
    assert.ok(fs.existsSync(`${file}.bak`), '2回目の保存で .bak が生成されている');

    fs.writeFileSync(file, '{ corrupted json', 'utf8');
    const recovered = new TrashStore(file, () => NOW);
    assert.ok(recovered.List().length >= 1, '.bak から退避項目が復元される');
    assert.ok(fs.readdirSync(dir).some(name => name.startsWith('trash.json.damaged-') || name.startsWith('trash.json.broken-')));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('まとめて外した曲は200曲を超えてもすべて保管され、保存は1回だけで、元の並びに戻せる', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-trash-many-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const trash = new TrashStore(path.join(dir, 'trash.json')), store = new Store(dir, { trash: items => trash.Add(items) });
  const id = store.data.activePlaylistId, ids = () => store.Playlist(id).entries.map(e => e.id);
  store.Apply({ type: 'add-videos', playlistId: id, videos: Array.from({ length: 302 }, (_, n) => ({ url: `https://www.bilibili.com/video/av${1000 + n}/`, title: `曲${n}` })) });
  const original = ids();
  store.Apply({ type: 'remove', playlistId: id, entryId: original[0] });
  const removedAt = Date.now(); while (Date.now() <= removedAt); // 次の削除を別の時刻にする（同じ時刻の削除は、1回の操作として元の位置の順に並ぶ）
  let saves = 0; const save = trash.Save; trash.Save = function () { saves++; return save.call(this); };
  // 選んだ順がばらばらでも、一覧と復元は元の並びに従う
  store.Apply({ type: 'remove-many', playlistId: id, entryIds: original.slice(1, 301).reverse() });
  assert.equal(saves, 1);
  assert.equal(trash.List().length, 301, '先に外した1曲も押し出されない');
  assert.equal(new TrashStore(trash.file).List().length, 301);
  assert.deepEqual(trash.items.slice(0, 2).map(item => item.entry.id), original.slice(1, 3));
  store.Apply({ type: 'restore', items: [...trash.items].reverse() });
  assert.deepEqual(ids(), original);
  assert.throws(() => store.Apply({ type: 'restore', items: trash.items }), /すでに戻っています/);
  assert.deepEqual(ids(), original);
});

test('まとめた復元は戻せない項目だけを飛ばし、続けて外した曲も新しい順に戻す', () => {
  const before = Library(), list = before.playlists.find(p => p.entries.length >= 2), [a, b] = list.entries;
  const after = clone(before), rest = after.playlists.find(p => p.id === list.id);
  const first = Trash.Capture(after, after, { type: 'remove', playlistId: list.id, entryId: a.id }, '2026-11-18T00:00:00.000Z'); rest.entries.shift();
  const second = Trash.Capture(after, after, { type: 'remove', playlistId: list.id, entryId: b.id }, '2026-11-18T00:00:01.000Z'); rest.entries.shift();
  const orphan = { ...clone(first), id: 'orphan', playlistId: P(99), entry: { ...clone(a), id: E(99) } };
  Trash.RestoreMany(after, [first, orphan, second]);
  assert.deepEqual(after, before);
  assert.throws(() => Trash.RestoreMany(clone(before), [orphan]), /元のプレイリストがない/);
  assert.throws(() => Trash.RestoreMany(clone(before), []), /正しくない/);
});
