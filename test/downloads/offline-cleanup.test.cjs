'use strict';
const { test } = require('node:test');
const { Needs } = require('../support/env.cjs');
const assert = require('node:assert/strict');
const fs = require('node:fs'), path = require('node:path'), os = require('node:os');
const { randomUUID } = require('node:crypto');
const { Store } = require('../../src/core/library/store.cjs');
const { OfflineLibrary, Key } = require('../../src/core/downloads/offline-library.cjs');
const { ParseBilibili } = require('../../src/core/bilibili/urls.cjs');
const { LibraryArchive } = require('../../src/core/transfer/library-archive.cjs');
const { ZipReader } = require('../../src/core/transfer/zip.cjs');
const image = fs.readFileSync(path.join(__dirname, '../../build/music.png'));
function Fixture(t, extra = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-cleanup-')); let library;
  const store = new Store(path.join(root, 'data'), { committed: () => library?.ScheduleCleanup() });
  const options = { directory: path.join(root, 'downloads'), settingsFile: path.join(root, 'settings.json'), ffmpeg: process.execPath, libraryData: () => store.data, referenceData: () => store.SavedData(), ...extra };
  library = new OfflineLibrary(options);
  const libraries = [library]; t.after(() => { for (const value of libraries) value.cleanup.Dispose(); fs.rmSync(root, { recursive: true, force: true }); });
  const add = (id = 'av123', playlistId = store.data.activePlaylistId, part = 1) => {
    store.Apply({ type: 'add', playlistId, urls: `https://www.bilibili.com/video/${id}?p=${part}` }); return store.Playlist(playlistId).entries.at(-1);
  };
  const seed = (id = 'av123', kind = 'video', part = 1, sharedCover) => {
    const url = ParseBilibili(`https://www.bilibili.com/video/${id}?p=${part}`).url, ext = kind === 'video' ? 'mp4' : 'm4a', file = `media/${id}-p${part}/${kind}-${randomUUID()}.${ext}`;
    fs.mkdirSync(path.dirname(library.ResolvePath(file)), { recursive: true }); fs.writeFileSync(library.ResolvePath(file), 'media');
    const cover = sharedCover || `${path.posix.dirname(file)}/cover-${randomUUID()}.png`; if (!sharedCover) fs.writeFileSync(library.ResolvePath(cover), image);
    const record = { token: `${Key(url, kind)}.${ext}`, url, kind, layout: 4, file, bytes: 5, thumbnail: { file: cover, bytes: image.length } }; library.CommitRecord(record); return record;
  };
  const restart = () => { library.cleanup.Dispose(); const next = new OfflineLibrary(options); libraries.push(next); return next; };
  return { root, store, library, options, add, seed, restart, remove: entry => store.Apply({ type: 'remove', playlistId: entry.playlistId || store.data.activePlaylistId, entryId: entry.id }) };
}
test('重複音声の整理は確認・動画健全性・使用状況を検証し、再起動後も動画とサムネイルを保持する', async t => {
  const { OrganizeAudio, DuplicateAudioSummary } = require('../../src/core/downloads/duplicate-audio.cjs');
  const h = Fixture(t), lib = h.library;
  h.add();
  const video = h.seed(), audio = h.seed('av123', 'audio', 1, video.thumbnail.file);
  for (const r of [video, audio]) lib.CommitRecord({ ...r, duration: 120 });
  assert.deepEqual(DuplicateAudioSummary(lib), { count: 1, bytes: 5 });
  const yes = async (n, bytes) => { assert.equal(n, 1); assert.equal(bytes, 5); return true; };
  // 確認キャンセル時は何もしない
  await OrganizeAudio(lib, async () => false, async () => true);
  assert.ok(lib.File(audio.token));
  // 動画破損・検証失敗時は削除せず見送る
  await OrganizeAudio(lib, yes, async () => false);
  assert.ok(lib.File(audio.token));
  // 再生中（ピン留め中）は見送る
  const release = lib.Pin(audio);
  await OrganizeAudio(lib, yes, async () => true);
  assert.ok(lib.File(audio.token));
  release();
  // 健全な動画と確認できた場合だけ単独音声を整理対象へ登録する
  const summary = await OrganizeAudio(lib, yes, async () => true);
  assert.match(summary, /整理対象に登録 1件/);
  lib.FlushCleanup();
  const restarted = h.restart();
  assert.ok(restarted.File(video.token));
  assert.ok(restarted.Cover(video.token));
  assert.equal(restarted.File(audio.token), null);
  assert.equal(fs.existsSync(lib.ResolvePath(audio.file)), false);
});
test('mergeAudioVideo設定オフ時は既存音声を再利用・削除せず、オン時は再利用して統合する', async t => {
  for (const merge of [false, true]) {
    let transferredStreams = [];
    const h = Fixture(t, {
      resolve: async (entry, kind) => ({
        kind, layout: 'dash', url: entry.url, duration: 120,
        streams: [{ urls: ['https://upos.bilivideo.com/v.m4s'], bandwidth: 500000 }, { urls: ['https://upos.bilivideo.com/a.m4s'], bandwidth: 128000 }]
      }),
      transfer: async (_f, stream, file) => { transferredStreams.push(stream.urls[0]); fs.writeFileSync(file, 'raw'); return 3; },
      assemble: async (_f, _p, _i, file) => { fs.writeFileSync(file, 'media'); return 120; }
    });
    h.store.Apply({ type: 'settings', settings: { mergeAudioVideo: merge } });
    const entry = h.add();
    const audio = h.seed('av123', 'audio', 1);
    const bigAudio = Buffer.alloc(600000, 1);
    fs.writeFileSync(h.library.ResolvePath(audio.file), bigAudio);
    h.library.CommitRecord({ ...audio, bytes: bigAudio.length, duration: 120 });

    h.library.Start([entry], { kind: 'video', height: 720, playlistId: entry.playlistId, playlistName: 'List' });
    await h.library.done;
    assert.equal(h.library.job.status, 'completed');
    h.library.FlushCleanup();
    if (merge) {
      assert.deepEqual(transferredStreams, ['https://upos.bilivideo.com/v.m4s'], 'オン時は既存音声を再利用し映像のみDLする');
      assert.equal(h.library.File(audio.token), null, 'オン時は完了後に重複音声を整理する');
    } else {
      assert.deepEqual(transferredStreams, ['https://upos.bilivideo.com/v.m4s', 'https://upos.bilivideo.com/a.m4s'], 'オフ時は音声も独立DLする');
      assert.ok(h.library.File(audio.token), 'オフ時は既存の単独音声を保持する');
    }
  }
});
test('video, audio and their shared cover survive until the final registration is removed', t => {
  const h = Fixture(t), first = h.store.data.activePlaylistId, a = h.add();
  h.store.Apply({ type: 'create', parentId: first, name: '子' }); const child = h.store.data.activePlaylistId, b = h.add();
  const video = h.seed(), audio = h.seed('av123', 'audio', 1, video.thumbnail.file);
  h.store.Apply({ type: 'playlist-properties', playlistId: child, name: '子', includeInAll: false });
  h.store.Apply({ type: 'remove', playlistId: first, entryId: a.id }); h.library.FlushCleanup(); assert.ok(h.library.File(video.token)); assert.ok(h.library.File(audio.token));
  h.store.Apply({ type: 'remove', playlistId: child, entryId: b.id }); h.library.FlushCleanup();
  assert.equal(h.library.records.size, 0); assert.equal(h.library.cleanupRecords.length, 0); assert.equal(fs.existsSync(h.library.ResolvePath(video.file)), false); assert.equal(fs.existsSync(h.library.ResolvePath(video.thumbnail.file)), false);
});
test('single and batch moves commit all destinations before reference cleanup runs', t => {
  const h = Fixture(t), source = h.store.data.activePlaylistId, entry = h.add(), record = h.seed();
  h.store.Apply({ type: 'create', name: '移動先' }); const destination = h.store.data.activePlaylistId;
  const moved = h.store.Transfer({ playlistId: source, entryId: entry.id, destinationIds: [destination], mode: 'move' }); h.library.FlushCleanup();
  assert.equal(h.library.File(record.token).file, record.file);
  h.store.TransferMany({ entries: [{ playlistId: destination, entryId: moved.destinations[0].entryId }], destinationIds: [source] }); h.library.FlushCleanup(); assert.ok(h.library.File(record.token));
});
test('deleting a parent retains a promoted child reference and deleting that child clears the last reference', t => {
  const h = Fixture(t), parent = h.store.data.activePlaylistId; h.store.Apply({ type: 'create', parentId: parent, name: '子' }); const child = h.store.data.activePlaylistId;
  h.add(); const record = h.seed(); h.store.Apply({ type: 'create', name: '残すリスト' });
  h.store.Apply({ type: 'delete', playlistId: parent }); h.library.FlushCleanup(); assert.ok(h.library.File(record.token));
  h.store.Apply({ type: 'delete', playlistId: child }); h.library.FlushCleanup(); assert.equal(h.library.File(record.token), null);
});
test('confirmed aliases share references while other parts and unknown notation remain separate', t => {
  const h = Fixture(t); h.add('BV1xx411c7mD'); h.store.RememberVideo('av123', { aid: '123', bvid: 'BV1xx411c7mD' });
  const kept = h.seed(), otherPart = h.seed('av123', 'video', 2), unknown = h.seed('av456'); h.library.FlushCleanup();
  assert.ok(h.library.File(kept.token)); assert.equal(h.library.File(otherPart.token), null); assert.equal(h.library.File(unknown.token), null);
});
test('independent reader pins are idempotent and delay cleanup and directory changes until all readers finish', t => {
  const h = Fixture(t), entry = h.add(), record = h.seed(), first = h.library.Pin(record), second = h.library.Pin(record);
  h.remove(entry); h.library.FlushCleanup(); assert.ok(h.library.File(record.token));
  assert.throws(() => h.library.SetDirectory(path.join(h.root, 'other')), /再生/);
  first(); first(); h.library.FlushCleanup(); assert.ok(h.library.File(record.token)); second(); h.library.FlushCleanup(); assert.equal(h.library.File(record.token), null);
});
test('downloads, export/import and migration busy states defer cleanup', t => {
  for (const property of ['controller', 'importing', 'migrationDone']) {
    const h = Fixture(t), record = h.seed(); h.library[property] = true; h.library.FlushCleanup(); assert.ok(h.library.File(record.token));
    h.library[property] = null; h.library.FlushCleanup(); assert.equal(h.library.File(record.token), null);
  }
});
test('removing the last reference during an export retains its source until the archive has finished', async t => {
  const h = Fixture(t), entry = h.add(), record = h.seed(), output = path.join(h.root, 'export.zip'); let release, entered;
  const gate = new Promise(resolve => release = resolve), started = new Promise(resolve => entered = resolve), mkdir = fs.promises.mkdtemp;
  const mock = t.mock.method(fs.promises, 'mkdtemp', async prefix => { if (prefix.includes('.favecus-export-')) { entered(); await gate; } return mkdir(prefix); });
  const saving = new LibraryArchive(h.store, h.library).Export(output);
  try { await started; h.remove(entry); h.library.FlushCleanup(); assert.ok(h.library.File(record.token)); release(); await saving; }
  finally { release(); mock.mock.restore(); }
  h.library.FlushCleanup(); assert.equal(h.library.File(record.token), null);
  const zip = await new ZipReader().Open(output); assert.equal((await zip.Content(`downloads/media/${record.token}`)).toString(), 'media'); await zip.Close();
});
test('a registration deleted during download leaves no orphan after the job finishes', async t => {
  let entered, release; const started = new Promise(resolve => entered = resolve), gate = new Promise(resolve => release = resolve);
  const h = Fixture(t, { resolve: async (entry, kind) => ({ kind, url: entry.url, streams: [{}], duration: 1 }), transfer: async (_f, _s, file) => { entered(); await gate; fs.writeFileSync(file, 'raw'); return 3; }, assemble: async (_f, _p, _i, file) => { fs.writeFileSync(file, 'media'); return 1; } });
  const entry = h.add(); h.library.Start([entry], { kind: 'video' }); await started; h.remove(entry); h.library.FlushCleanup(); release(); await h.library.done;
  assert.equal(h.library.job.status, 'completed'); assert.equal(h.library.records.size, 0); assert.equal(h.library.cleanupRecords.length, 0);
});
test('quality replacement persists retired paths and keeps an old reader and the current shared cover intact', t => {
  const h = Fixture(t); h.add(); const old = h.seed(), release = h.library.Pin(old), current = h.seed('av123', 'video', 1, old.thumbnail.file);
  assert.equal(h.library.cleanupRecords.length, 1); assert.equal(JSON.parse(fs.readFileSync(path.join(h.library.directory, 'index.json'))).cleanupVersion, 1);
  h.library.FlushCleanup(); assert.ok(fs.existsSync(h.library.ResolvePath(old.file))); release(); h.library.FlushCleanup();
  assert.equal(fs.existsSync(h.library.ResolvePath(old.file)), false); assert.equal(h.library.File(current.token).file, current.file); assert.ok(h.library.Cover(current.token));
});
test('画像を1枚差し替えたあとの整理は、ほかの曲のファイルを確かめ直さない', t => {
  const h = Fixture(t), records = Array.from({ length: 12 }, (_, n) => { h.add(`av${500 + n}`); return h.seed(`av${500 + n}`); }), old = records[3];
  const next = `${path.posix.dirname(old.file)}/cover-next.png`; fs.writeFileSync(h.library.ResolvePath(next), image);
  h.library.CommitRecord({ ...old, thumbnail: { file: next, bytes: image.length } });
  const checked = [], file = h.library.File.bind(h.library); h.library.File = token => { checked.push(token); return file(token); };
  h.library.FlushCleanup();
  assert.deepEqual([...new Set(checked)], [old.token]); assert.equal(h.library.cleanupRecords.length, 0);
  assert.equal(fs.existsSync(h.library.ResolvePath(old.thumbnail.file)), false); assert.ok(h.library.Cover(old.token)); assert.equal(h.library.records.size, 12);
});
test('locked files leave a durable deletion record and are retried after restart', t => {
  const h = Fixture(t), record = h.seed(), unlink = fs.unlinkSync;
  const mock = t.mock.method(fs, 'unlinkSync', file => { if (file === h.library.ResolvePath(record.file)) throw Object.assign(new Error('busy'), { code: 'EBUSY' }); return unlink(file); });
  try { h.library.FlushCleanup(); } finally { mock.mock.restore(); }
  assert.equal(h.library.records.size, 0); assert.equal(h.library.cleanupRecords.length, 1); assert.ok(fs.existsSync(h.library.ResolvePath(record.file)));
  const restarted = h.restart(); restarted.FlushCleanup(); assert.equal(restarted.cleanupRecords.length, 0); assert.equal(fs.existsSync(restarted.ResolvePath(record.file)), false);
});
test('a re-added reference restores a still-available pending record instead of deleting its media', t => {
  const h = Fixture(t), record = h.seed(), unlink = fs.unlinkSync;
  const mock = t.mock.method(fs, 'unlinkSync', file => { if (file === h.library.ResolvePath(record.file)) throw Object.assign(new Error('busy'), { code: 'EBUSY' }); return unlink(file); });
  try { h.library.FlushCleanup(); } finally { mock.mock.restore(); }
  h.add(); const restarted = h.restart(); restarted.FlushCleanup(); assert.equal(restarted.File(record.token).file, record.file); assert.equal(restarted.cleanupRecords.length, 0);
});
test('a failure while finishing deletion keeps enough durable state to finish after restart', t => {
  const h = Fixture(t), record = h.seed(), commit = h.library.CommitRecords.bind(h.library); let calls = 0;
  h.library.CommitRecords = (...args) => { if (++calls === 2) throw new Error('finish failed'); commit(...args); };
  h.library.FlushCleanup(); assert.equal(fs.existsSync(h.library.ResolvePath(record.file)), false); assert.equal(h.library.cleanupRecords.length, 1);
  const restarted = h.restart(); restarted.FlushCleanup(); assert.equal(restarted.cleanupRecords.length, 0); assert.equal(restarted.cleanup.warning, '');
});
test('failed catalog persistence prevents physical deletion and an externally edited catalog is never overwritten', t => {
  for (const change of ['failure', 'external']) {
    const h = Fixture(t), record = h.seed(), index = path.join(h.library.directory, 'index.json'); let bytes = fs.readFileSync(index, 'utf8');
    if (change === 'failure') h.library.CommitRecords = () => { throw new Error('disk full'); };
    else { bytes += '\n'; fs.writeFileSync(index, bytes); }
    h.library.FlushCleanup(); assert.equal(fs.readFileSync(index, 'utf8'), bytes); assert.ok(fs.existsSync(h.library.ResolvePath(record.file)));
  }
});
test('a failed Store save or external library edit cannot turn committed references into garbage', t => {
  for (const change of ['failed-save', 'external']) {
    const h = Fixture(t), entry = h.add(), record = h.seed();
    if (change === 'failed-save') { h.store.Save = () => { throw new Error('save failed'); }; assert.throws(() => h.remove(entry), /save failed/); }
    else fs.writeFileSync(h.store.file, '{}');
    h.library.FlushCleanup(); assert.ok(h.library.File(record.token)); assert.ok(fs.existsSync(h.library.ResolvePath(record.file)));
  }
});
test('unmanaged files, symlinks and changed file identities are preserved', { skip: Needs.symlink }, t => {
  const h = Fixture(t), record = h.seed(), extra = path.join(path.dirname(h.library.ResolvePath(record.file)), 'keep.txt'); fs.writeFileSync(extra, 'unmanaged');
  const unlink = fs.unlinkSync, mock = t.mock.method(fs, 'unlinkSync', file => { if (file === h.library.ResolvePath(record.file)) throw Object.assign(new Error('busy'), { code: 'EBUSY' }); return unlink(file); });
  try { h.library.FlushCleanup(); } finally { mock.mock.restore(); }
  fs.writeFileSync(h.library.ResolvePath(record.file), 'OTHER'); h.library.FlushCleanup(); assert.equal(fs.readFileSync(h.library.ResolvePath(record.file), 'utf8'), 'OTHER'); assert.equal(fs.readFileSync(extra, 'utf8'), 'unmanaged');
  const other = Fixture(t), link = other.seed(), target = path.join(other.library.directory, 'unmanaged.mp4'); fs.renameSync(other.library.ResolvePath(link.file), target); fs.symlinkSync(target, other.library.ResolvePath(link.file));
  other.library.FlushCleanup(); assert.ok(fs.lstatSync(other.library.ResolvePath(link.file)).isSymbolicLink()); assert.ok(fs.existsSync(target));
});
test('a missing managed file is removed from the index without touching a new file that appears at the same path', t => {
  const h = Fixture(t), record = h.seed(); fs.unlinkSync(h.library.ResolvePath(record.file));
  const commit = h.library.CommitRecords.bind(h.library); let created = false;
  h.library.CommitRecords = (...args) => { commit(...args); if (!created) { created = true; fs.writeFileSync(h.library.ResolvePath(record.file), 'foreign'); } };
  h.library.FlushCleanup(); assert.equal(fs.readFileSync(h.library.ResolvePath(record.file), 'utf8'), 'foreign'); assert.equal(h.library.cleanupRecords.length, 1);
});
test('unknown deletion metadata preserves the original index and automatic cleanup requires explicit wiring', t => {
  const h = Fixture(t), record = h.seed(), index = path.join(h.library.directory, 'index.json'), data = JSON.parse(fs.readFileSync(index)); data.cleanupVersion = 99; data.cleanup = [];
  fs.writeFileSync(index, JSON.stringify(data)); const restarted = h.restart(); restarted.FlushCleanup(); assert.ok(restarted.indexError); assert.ok(fs.existsSync(restarted.ResolvePath(record.file)));
  const disabled = Fixture(t, { referenceData: undefined }), kept = disabled.seed(); disabled.library.FlushCleanup(); assert.ok(disabled.library.File(kept.token));
});
test('orphan cleanup is processed in bounded batches without dropping the remaining work', t => {
  const h = Fixture(t); for (let i = 1; i <= 105; i++) h.seed(`av${i}`);
  h.library.FlushCleanup(); assert.equal(h.library.records.size, 5); h.library.FlushCleanup(); assert.equal(h.library.records.size, 0); assert.equal(h.library.cleanupRecords.length, 0);
});

for (const mode of ['reuse', 'fallback', 'failure']) test('動画保存の音声再利用と保存確定前の保護 ' + mode, async t => {
  let transfers = 0, attempts = 0, pinnedDuringReuse = false, audioPath = '';
  const h = Fixture(t, {
    maxRetries: 0, cover: async () => null,
    resolve: async (entry, kind) => ({ kind, url: entry.url, layout: 'dash', streams: [{}, {}], duration: 30 }),
    transfer: async (_f, _s, file) => { transfers++; fs.writeFileSync(file, 'raw'); return 3; },
    assemble: async (_f, _p, inputs, file) => {
      attempts++;
      if (attempts === 1) pinnedDuringReuse = h.library.cleanup.leases.has(audioPath);
      assert.equal(fs.readFileSync(inputs[1], 'utf8'), attempts === 1 ? 'media' : 'raw');
      if (mode === 'failure' || (mode === 'fallback' && attempts === 1)) throw new Error('mux failed');
      fs.writeFileSync(file, 'video'); return 30;
    }
  });
  const entry = h.add(), audio = h.seed('av123', 'audio');
  audioPath = h.library.ResolvePath(audio.file);
  h.library.CommitRecord({ ...audio, duration: 30 });
  h.library.Start([entry], { kind: 'video' }); await h.library.done;
  assert.equal(pinnedDuringReuse, true, '合成中は再利用元の旧音声をピン留めして保護する');
  assert.equal(h.library.cleanup.leases.has(audioPath), false, '完了・失敗後はリースを解放する');
  assert.equal(transfers, mode === 'reuse' ? 1 : 2);
  assert.equal(fs.existsSync(audioPath), mode === 'failure');
  assert.equal(h.library.Find(entry)?.kind, mode === 'failure' ? 'audio' : 'video');
  h.library.Start([entry], { kind: 'audio' }); await h.library.done;
  assert.equal(h.library.job.skipped, 1);
  assert.equal(h.library.records.size, 1);
});
test('どのリストにもない保存データを数え、確認したときだけ、使用中と管理外のファイルを残して整理する', async t => {
  const h = Fixture(t), lib = h.library, entry = h.add();
  const kept = h.seed(), playing = h.seed('av456'), unused = Array.from({ length: 130 }, (_, i) => h.seed(`av${1000 + i}`, i % 2 ? 'audio' : 'video'));
  const foreign = path.join(lib.directory, 'media', 'my-own.mp4'); fs.writeFileSync(foreign, 'mine');
  const release = lib.Pin(playing), each = 5 + image.length;
  assert.deepEqual(lib.UnusedSummary(), { count: 131, bytes: 131 * each, held: 1 });
  assert.equal(await lib.OrganizeUnused(async () => false), null);
  assert.ok(lib.File(unused[0].token), '確認で取り消したら何も消さない');
  const result = await lib.OrganizeUnused(async info => { assert.equal(info.count, 131); return true; });
  assert.deepEqual(result, { count: 1, bytes: each, held: 1, removed: 130, freed: 130 * each });
  for (const record of unused) { assert.equal(lib.File(record.token), null); assert.equal(fs.existsSync(lib.ResolvePath(record.file)), false); }
  assert.ok(lib.File(kept.token)); assert.ok(lib.File(playing.token)); assert.equal(fs.readFileSync(foreign, 'utf8'), 'mine');
  release(); assert.equal((await lib.OrganizeUnused(async () => true)).count, 0); assert.equal(fs.existsSync(lib.ResolvePath(playing.file)), false);
  assert.equal((await lib.OrganizeUnused(() => assert.fail('対象がなければ確認を出さない'))).removed, 0);
  assert.ok(entry);
});
test('自動の整理は「最近削除」の曲の保存データを残し、手動の整理では件数を確認して削除する', async t => {
  let h, trashed = [];
  const withTrash = () => { const data = h.store.SavedData(); return data && { ...data, playlists: data.playlists.map((p, i) => i ? p : { ...p, entries: [...p.entries, ...trashed] }) }; };
  h = Fixture(t, { referenceData: () => withTrash(), listedData: () => h.store.SavedData() });
  const removed = h.add(), kept = h.add('av456'), many = Array.from({ length: 120 }, (_, i) => h.seed(`av${2000 + i}`));
  trashed = [removed, ...many.map(r => ({ type: 'bilibili', url: r.url }))];
  const old = h.seed(), used = h.seed('av456');
  h.remove(removed); h.library.FlushCleanup();
  assert.ok(h.library.File(old.token), '自動の整理では残す');
  assert.equal(h.library.UnusedSummary().count, 121);
  assert.equal((await h.library.OrganizeUnused(async () => true)).removed, 121);
  assert.equal(h.library.records.size, 1); assert.ok(h.library.File(used.token)); assert.ok(kept);
  assert.equal(h.library.cleanup.listedOnly, false);
});
test('曲の一覧を確認できないとき・保存中は、参照のない保存データの整理を断る', async t => {
  const h = Fixture(t, { referenceData: () => null }); h.seed();
  assert.throws(() => h.library.UnusedSummary(), /曲の一覧を確認できない/);
  await assert.rejects(h.library.OrganizeUnused(async () => true), /曲の一覧を確認できない/);
  const busy = Fixture(t), record = busy.seed(); busy.library.controller = new AbortController();
  await assert.rejects(busy.library.OrganizeUnused(async () => true), /終わってから/); busy.library.controller = null;
  assert.ok(busy.library.File(record.token));
});
