'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { AutoDownloadStore, NormalizeRule } = require('../../src/core/downloads/auto-downloads.cjs');
const { Store } = require('../../src/core/library/store.cjs');

test('AutoDownloadStore persists rules atomically, recovers from broken JSON, and prunes deleted playlists', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-autodl-'));
  try {
    const file = path.join(dir, 'auto-downloads.json');
    const id1 = '00000001-0000-4000-8000-000000000001';
    const id2 = '00000001-0000-4000-8000-000000000002';

    assert.equal(NormalizeRule({ kind: 'off' }), null);
    assert.deepEqual(NormalizeRule({ kind: 'video', height: 1080, includeChildren: true }), { kind: 'video', height: 1080, includeChildren: true });
    assert.deepEqual(NormalizeRule({ kind: 'video', height: 1080, includeChildren: true, audioForStillVideo: true }), { kind: 'video', height: 1080, includeChildren: true, audioForStillVideo: true });
    assert.deepEqual(NormalizeRule({ kind: 'audio', includeChildren: false, audioForStillVideo: true }), { kind: 'audio', height: 720, includeChildren: false });
    assert.deepEqual(NormalizeRule({ kind: 'video', height: 480, includeChildren: false }), { kind: 'video', height: 480, includeChildren: false });
    assert.deepEqual(NormalizeRule({ kind: 'video', height: 999 }), { kind: 'video', height: 720, includeChildren: false });

    const store = new AutoDownloadStore(file);
    store.Set(id1, { kind: 'audio', includeChildren: false });
    store.Set(id2, { kind: 'video', height: 1080, includeChildren: true });
    assert.equal(store.Get(id1).kind, 'audio');
    assert.equal(store.Get(id2).height, 1080);

    // 再読み込みで復元される
    const reloaded = new AutoDownloadStore(file);
    assert.deepEqual(reloaded.Get(id2), { kind: 'video', height: 1080, includeChildren: true });

    // 削除済みプレイリストは Prune で掃除される
    assert.equal(reloaded.Prune([id1]), true);
    assert.equal(reloaded.Get(id2), null);
    assert.equal(reloaded.Get(id1).kind, 'audio');

    // オフにするとルールが消える
    assert.equal(reloaded.Set(id1, null), null);
    assert.equal(reloaded.Get(id1), null);

    // 破損ファイルは退避されクラッシュせず起動できる
    fs.writeFileSync(file, '{ broken json', 'utf8');
    fs.rmSync(`${file}.bak`, { force: true });
    const recovered = new AutoDownloadStore(file);
    assert.deepEqual(recovered.All(), {});
    assert.ok(fs.readdirSync(dir).some(name => name.startsWith('auto-downloads.json.broken-')));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('AutoDownloadStore.NextPendingBatch skips saved tracks, attempted tracks, and respects includeChildren', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-autodl-batch-'));
  try {
    const lib = new Store(dir);
    const rootId = lib.data.activePlaylistId;
    lib.Apply({ type: 'create', name: '子リスト', parentId: rootId });
    const childId = lib.data.activePlaylistId;
    lib.AddItems([rootId], [
      { type: 'bilibili', videoId: 'BV1xx411c7mD', part: 1, url: 'https://www.bilibili.com/video/BV1xx411c7mD/', title: '保存済み曲' },
      { type: 'bilibili', videoId: 'BV1yy411c7mD', part: 1, url: 'https://www.bilibili.com/video/BV1yy411c7mD/', title: '未保存曲1' },
      { type: 'local', fileName: '00000001-0000-4000-8000-000000000099.mp3', title: 'ローカル曲' }
    ]);
    lib.AddItems([childId], [
      { type: 'bilibili', videoId: 'BV1zz411c7mD', part: 1, url: 'https://www.bilibili.com/video/BV1zz411c7mD/', title: '子リスト未保存曲' }
    ]);

    const auto = new AutoDownloadStore(path.join(dir, 'auto-downloads.json'));
    const fakeOffline = {
      Find: (entry, kind) => entry.videoId === 'BV1xx411c7mD' && kind === 'audio' ? { kind: 'audio' } : null
    };

    // 子リストなし
    auto.Set(rootId, { kind: 'audio', includeChildren: false });
    const batch1 = auto.NextPendingBatch(lib, fakeOffline, new Set());
    assert.equal(batch1.kind, 'audio');
    assert.deepEqual(batch1.entries.map(e => e.videoId), ['BV1yy411c7mD']);

    // 子リストあり
    auto.Set(rootId, { kind: 'audio', includeChildren: true });
    const batch2 = auto.NextPendingBatch(lib, fakeOffline, new Set());
    assert.deepEqual(batch2.entries.map(e => e.videoId), ['BV1yy411c7mD', 'BV1zz411c7mD']);

    // すでに試行済みの曲は再投入しない（無限リトライ防止）
    const attempted = new Set(batch2.attemptKeys);
    assert.equal(auto.NextPendingBatch(lib, fakeOffline, attempted), null);

    // 1枚絵のみ音声保存ルール：キャッシュに1枚絵判定があり音声保存済みの曲はスキップされる
    auto.Set(rootId, { kind: 'video', height: 720, includeChildren: false, audioForStillVideo: true });
    const fakeStillCache = { Get: key => key === 'bili:BV1xx411c7mD:p1' ? true : null };
    const fakeOfflineWithStill = {
      Find: (entry, kind) => entry.videoId === 'BV1xx411c7mD' && kind === 'audio' ? { kind: 'audio' } : null,
      StillCacheKey: entry => `bili:${entry.videoId}:p${entry.part || 1}`
    };
    const batchStill = auto.NextPendingBatch(lib, fakeOfflineWithStill, new Set(), fakeStillCache);
    assert.equal(batchStill.kind, 'video');
    assert.equal(batchStill.audioForStillVideo, true);
    assert.deepEqual(batchStill.entries.map(e => e.videoId), ['BV1yy411c7mD']);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('AutoDownloadStore recovers previous rules from .bak when main file is corrupted', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-autodl-bak-'));
  try {
    const file = path.join(dir, 'auto-downloads.json');
    const id1 = '00000001-0000-4000-8000-000000000001';
    const id2 = '00000001-0000-4000-8000-000000000002';
    const store = new AutoDownloadStore(file);
    store.Set(id1, { kind: 'audio', includeChildren: false });
    store.Set(id2, { kind: 'video', height: 720, includeChildren: true });
    assert.ok(fs.existsSync(`${file}.bak`), '.bak が生成されている');

    // 本体を破損させると .bak から復旧し破損ファイルが退避される
    fs.writeFileSync(file, '{ broken', 'utf8');
    const recovered = new AutoDownloadStore(file);
    assert.equal(recovered.Get(id1)?.kind, 'audio');
    assert.ok(fs.readdirSync(dir).some(name => name.startsWith('auto-downloads.json.broken-') || name.startsWith('auto-downloads.json.damaged-')));
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('PC IPC, preload, and ListMenu wire auto-downloads', () => {
  const root = path.join(__dirname, '../..');
  const read = rel => fs.readFileSync(path.join(root, rel), 'utf8');
  assert.match(read('src/main/ipc-downloads.cjs'), /Handle\('downloads:auto-get'/);
  assert.match(read('src/main/ipc-downloads.cjs'), /Handle\('downloads:auto-set'/);
  assert.match(read('src/preloads/ui.cjs'), /autoDownloadsGet: invoke\('downloads:auto-get'\)/);
  assert.match(read('src/preloads/ui.cjs'), /autoDownloadsSet: invoke\('downloads:auto-set'\)/);
  assert.match(read('src/ui/app/02-add.js'), /api\.autoDownloadsSet\(id, next\)/);
});
