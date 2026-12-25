'use strict';
// サムネイルに選んだ場面の共有：2台が別々に選んでも、同期のあとは同じ場面になること。PC版の選び直し（ThumbnailRefresh）と、偽のSupabase（schema.sqlと同じ規則）をつないで確かめる。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
const X = require('../../src/core/sync/sync-supabase.cjs');
const { SyncExtras } = require('../../src/core/sync/sync-counts.cjs');
const { PlayCounts } = require('../../src/core/playback/play-counts.cjs');
const { SharedCoverStore, CoverBatch } = require('../../src/core/media/shared-cover-store.cjs');
const { ThumbnailRefresh } = require('../../src/core/downloads/thumbnail-refresh.cjs');
const { THUMBNAIL_RULE } = require('../../src/core/media/thumbnail-rule.cjs');
const { CONFIG, FakeServer } = require('../support/fake-supabase.cjs');

const URL_OF = (id, part = 1) => `https://www.bilibili.com/video/${id}/${part > 1 ? `?p=${part}` : ''}`, SONG = 'BV1aaaaaaaaa', KEY = `bili:${SONG}:p1`;
const PUBLIC = 'https://i0.hdslb.com/bfs/archive/public.jpg', FIRST = 'https://i0.hdslb.com/bfs/storyff/a.jpg';
const View = (seconds, crop = null) => ({ at: seconds === null ? null : seconds * 1000, crop });

// 1台分。choose(record)：この端末が自分で選ぶ場面の秒（null は公開されているサムネイル）。画像は、どの場面かを表す文字列。
function Device(t, name, server, choose, options = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), `favecus-covers-${name}-`)); t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const records = new Map(), images = new Map(), counts = new PlayCounts(path.join(root, 'ledger.json')), file = path.join(root, 'shared-covers.json'); let session = null, aliases = options.aliases || [];
  const d = { records, images, counts, server, scans: 0, details: 0, offline: false, decided: [], file };
  const library = {
    records, File: token => ({ path: `/${token}.mp4` }), Cover: token => images.get(token) || null, Limited() {},
    async ReplaceCover(seen, image, { url, pick }) { const record = records.get(seen.token); if (!record) return false; images.set(seen.token, image); records.set(seen.token, { ...record, thumbnailURL: url || record.thumbnailURL, thumbnailPick: { rule: THUMBNAIL_RULE, ...pick } }); return true; },
    MarkCovers(items) { for (const { seen, pick } of items) records.set(seen.token, { ...records.get(seen.token), thumbnailPick: { rule: THUMBNAIL_RULE, ...pick } }); return true; }
  };
  d.open = () => { d.store = new SharedCoverStore(file, { records: () => records.values(), songs: () => d.songs, aliases: () => aliases }); return d; }; d.songs = []; d.open();
  d.setAliases = value => { aliases = value; };
  d.add = (id = SONG, { kind = 'video', part = 1, thumbnailURL = PUBLIC, duration = 200, ...extra } = {}) => { const token = `${id}-${part}-${kind}`; records.set(token, { token, url: URL_OF(id, part), kind, file: token, duration, height: kind === 'video' ? 360 : null, thumbnailURL, thumbnail: { file: token }, ...extra }); images.set(token, 'cover'); return token; };
  d.refresh = async (extra = {}) => {
    const refresh = new ThumbnailRefresh({
      library, coverInterval: 0, songInterval: 0, retry: 5, shared: record => d.store.For(record), decided: end => d.decided.push(!!end),
      pick: async ({ file: source }) => { d.scans++; const record = [...records.values()].find(item => source?.includes(item.token)), seconds = source ? choose(record) : null; return seconds === null ? { use: 'cover', seconds: null, crop: null, found: 'title', flat: false } : { use: 'scene', seconds, crop: null, found: 'title', flat: false }; },
      extract: async (source, seconds, crop) => { if (options.extract) return options.extract(seconds); return `scene-${seconds}${crop ? `-${crop}` : ''}`; },
      details: async () => { d.details++; if (d.offline) throw new Error('通信に失敗しました。'); return { pic: PUBLIC, pages: [{ page: 1, first_frame: FIRST }] }; }, loadImage: async () => 'cover',
      sharp: options.sharp === null ? null : async ({ seconds, crop, reference }) => { if (d.offline) throw new Error('通信に失敗しました。'); if (reference !== null) assert.ok(reference.startsWith('scene-')); return `scene-${seconds}${crop ? `-${crop}` : ''}`; }, ...extra
    });
    await refresh.Run(); refresh.Close();
  };
  d.sync = async (to = d.server) => {
    if (to !== d.server) { d.server = server = to; session = null; }
    if (!session) { await X.SendCode(CONFIG, server.request, 'me@example.com'); session = await X.VerifyCode(CONFIG, server.request, 'me@example.com', '123456', () => server.now); }
    const repository = new X.SupabaseSyncRepository({ config: CONFIG, request: server.request, session: { get: () => session, set: value => { session = value; } }, now: () => server.now });
    return SyncExtras({
      Read: async () => counts.SyncRead({ weighted: true, at: 0 }), Apply: async ({ rows, epoch, cursor }) => { counts.SyncApply({ rows, epoch, cursor }); }, Pushed: async () => counts.SyncPushed(),
      thumbnails: { Read: async () => d.store.SyncRead(counts.ledger.deviceId), Apply: async value => { d.store.SyncApply(value); }, Rows: async () => d.store.SyncRows() }
    }, repository);
  };
  d.image = token => images.get(token); d.view = token => records.get(token).thumbnailPick?.view;
  return d;
}
const Pushes = server => server.requests.filter(request => request.method === 'POST' && request.rawUrl.includes('/sync_thumbnails'));

test('two devices that chose different scenes before syncing end up with the scene that reached the server first, and nothing is sent back', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), phone = Device(t, 'phone', server, () => 90.5), a = pc.add(), b = phone.add();
  await pc.refresh(); await phone.refresh(); assert.deepEqual([pc.image(a), phone.image(b)], ['scene-42', 'scene-90.5']);
  assert.equal((await pc.sync()).ok, true); assert.equal((await phone.sync()).ok, true);
  await phone.refresh(); assert.equal(phone.image(b), 'scene-42'); assert.equal(phone.scans, 1, '動画の中は調べ直さない'); assert.deepEqual(phone.view(b), View(42));
  const sent = Pushes(server).length; for (let i = 0; i < 3; i++) { await pc.sync(); await phone.sync(); await pc.refresh(); await phone.refresh(); }
  assert.equal(Pushes(server).length, sent, '同じになったあとは、何も送らない'); assert.deepEqual([pc.image(a), phone.image(b), pc.scans, phone.scans], ['scene-42', 'scene-42', 1, 1]);
  const [row] = server.thumbnails.values(); assert.deepEqual([row.media_key, row.rule, row.grade, row.at_ms, row.crop], [KEY, THUMBNAIL_RULE, 1, 42000, null]);
});

test('a device that syncs first uses the shared scene without looking through the video', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), phone = Device(t, 'phone', server, () => assert.fail('選び直さない')); pc.add(); const b = phone.add();
  await pc.refresh(); await pc.sync(); await phone.sync(); await phone.refresh();
  assert.deepEqual([phone.image(b), phone.scans, phone.records.get(b).thumbnailPick.scanned], ['scene-42', 0, true]);
});

test('losing the race to the server: the row that arrived first stays, and the loser takes it over at the next sync', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), phone = Device(t, 'phone', server, () => 90), a = pc.add(), b = phone.add();
  await pc.refresh(); await phone.refresh();
  // 2台が、まだ何もないサーバーを読んでから、続けて送る
  const request = server.request; let release, waited = new Promise(resolve => { release = resolve; });
  server.request = async (method, url, options) => { if (method === 'POST' && url.includes('/sync_thumbnails') && options.body[0].at_ms === 42000) await waited; return request(method, url, options); };
  const slow = pc.sync(); await phone.sync(); release(); await slow; server.request = request;
  assert.equal([...server.thumbnails.values()][0].at_ms, 90000);
  await pc.sync(); await pc.refresh(); assert.equal(pc.image(a), 'scene-90'); assert.equal(phone.image(b), 'scene-90');
});

test('a video looked through to the end replaces a choice made from sound only, on both devices', async t => {
  const server = FakeServer(), phone = Device(t, 'phone', server, () => null), pc = Device(t, 'pc', server, () => 42), sound = phone.add(SONG, { kind: 'audio' });
  await phone.refresh(); await phone.sync(); assert.deepEqual([...server.thumbnails.values()].map(row => [row.grade, row.at_ms]), [[0, null]]);
  const video = pc.add(); await pc.sync(); assert.equal(pc.store.For(pc.records.get(video)), null, '音声だけで決めた結果は、動画には使わない');
  await pc.refresh(); await pc.sync(); await phone.sync(); await phone.refresh();
  assert.deepEqual([pc.image(video), phone.image(sound)], ['scene-42', 'scene-42']); assert.equal(phone.records.get(sound).thumbnailPick.scanned, true);
  await phone.sync(); await pc.sync(); assert.equal([...server.thumbnails.values()][0].at_ms, 42000);
  // 音声だけの端末どうしは、公開されているサムネイルでも場面でも、同じものにそろう
  const other = Device(t, 'other', server, () => null), song = other.add(SONG, { kind: 'audio' }); await other.sync(); await other.refresh(); assert.equal(other.image(song), 'scene-42');
});

test('a published thumbnail chosen on one device replaces a scene on the other', async t => {
  const server = FakeServer(), phone = Device(t, 'phone', server, () => null), pc = Device(t, 'pc', server, () => 42), b = phone.add(), a = pc.add();
  await phone.refresh(); await pc.refresh(); await phone.sync(); await pc.sync(); await pc.refresh();
  assert.deepEqual([pc.image(a), pc.view(a), phone.view(b), pc.records.get(a).thumbnailPick.scene], ['cover', View(null), View(null), undefined]);
  const again = Pushes(server).length; await pc.sync(); await phone.sync(); assert.equal(Pushes(server).length, again);
});

test('a choice by a newer rule is taken, and a choice by an older rule is ignored', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), a = pc.add();
  const Row = (rule, seconds) => server.thumbnails.set(KEY, { media_key: KEY, rule, grade: 1, at_ms: seconds * 1000, crop: null, device_id: 'x', seq: ++server.thumbnailsSeq });
  Row(THUMBNAIL_RULE - 1, 5); await pc.sync(); await pc.refresh(); assert.equal(pc.image(a), 'scene-42'); await pc.sync(); assert.equal([...server.thumbnails.values()][0].at_ms, 42000, '新しい規則の結果で置き換える');
  Row(THUMBNAIL_RULE + 1, 7); await pc.sync(); await pc.refresh(); assert.equal(pc.image(a), 'scene-7'); await pc.sync(); assert.equal([...server.thumbnails.values()][0].at_ms, 7000);
});

test('when the rule changes, a song that already shows the shared scene is settled without looking through the video again', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => assert.fail('調べ直さない')), old = { rule: THUMBNAIL_RULE - 1, found: 'title', scanned: true, scene: true, view: View(42) }, a = pc.add(SONG, { thumbnailPick: old });
  server.thumbnails.set(KEY, { media_key: KEY, rule: THUMBNAIL_RULE, grade: 1, at_ms: 42000, crop: null, device_id: 'x', seq: ++server.thumbnailsSeq }); await pc.sync(); await pc.refresh();
  assert.deepEqual([pc.image(a), pc.records.get(a).thumbnailPick.rule, pc.scans], ['scene-42', THUMBNAIL_RULE, 0]); assert.equal(pc.store.For(pc.records.get(a)), null);
  // 音声だけで決めた場面が、動画で調べた結果と同じだった：画像は替えずに、調べ終えた印だけを付ける
  const phone = Device(t, 'phone', server, () => null, { sharp: null }), b = phone.add(SONG, { kind: 'audio', thumbnailPick: { ...old, rule: THUMBNAIL_RULE, scanned: false } }); await phone.sync(); await phone.refresh();
  assert.deepEqual([phone.image(b), phone.records.get(b).thumbnailPick.scanned], ['cover', true]); assert.equal(phone.store.For(phone.records.get(b)), null);
});

test('without the table the rest of the sync goes on and each device keeps its own choice', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), a = pc.add(); server.thumbnailsTable = false; await pc.refresh();
  const result = await pc.sync(); assert.equal(result.missing, true); assert.match(result.error, /schema\.sql/); assert.equal(pc.image(a), 'scene-42');
  server.thumbnailsTable = true; assert.equal((await pc.sync()).ok, true); assert.equal(server.thumbnails.size, 1, '表ができたら、選び終えた分も送る');
});

test('what cannot be shared is never sent: unverified covers, unknown pictures, and covers of videos with several parts', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), pick = { rule: THUMBNAIL_RULE, found: 'title', scanned: true };
  pc.add('BV1bbbbbbbbb', { thumbnailPick: { ...pick, scene: true, wait: true, view: View(3) } }); pc.add('BV1ccccccccc', { thumbnailPick: pick }); pc.add('BV1ddddddddd', { thumbnailPick: { ...pick, rule: THUMBNAIL_RULE - 1, view: View(3) } });
  for (const part of [1, 2]) pc.add('BV1eeeeeeeee', { part, thumbnailPick: { ...pick, view: View(null) } }); pc.add('BV1fffffffff', { part: 2, thumbnailPick: { ...pick, view: View(null) } });
  assert.deepEqual(pc.store.SyncRows(), []); await pc.sync(); assert.equal(Pushes(server).length, 0);
  pc.add('BV1eeeeeeeee', { part: 2, thumbnailPick: { ...pick, scene: true, view: View(8) } }); assert.deepEqual(pc.store.SyncRows(), [{ key: 'bili:BV1eeeeeeeee:p2', rule: THUMBNAIL_RULE, grade: 1, view: View(8) }], '場面は、パートごとに共有できる');
});

test('a cover that shows nothing, sent without looking into the video, would replace a found scene, so it is not sent', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), pick = { rule: THUMBNAIL_RULE, found: null, scanned: false, view: View(null) }, token = pc.add(SONG, { kind: 'audio', thumbnailPick: pick });
  assert.deepEqual(pc.store.SyncRows(), []);
  for (const better of [{ found: 'person' }, { scanned: true }]) { pc.records.get(token).thumbnailPick = { ...pick, ...better }; assert.deepEqual(pc.store.SyncRows().map(row => row.view), [View(null)]); } // 分かる表紙と、動画を最後まで調べた結果は送る
});

test('a part that is only in the library also makes the shared cover ambiguous', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42); pc.add(SONG, { thumbnailPick: { rule: THUMBNAIL_RULE, found: 'title', scanned: true, view: View(null) } });
  assert.equal(pc.store.SyncRows().length, 1); pc.songs = [{ type: 'local' }, { url: URL_OF(SONG) }]; assert.equal(pc.store.SyncRows().length, 1);
  pc.songs.push({ url: URL_OF(SONG, 2) }); assert.deepEqual(pc.store.SyncRows(), []);
});

test('a song without a picture gets its own one while the shared cover cannot be fetched', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => null), phone = Device(t, 'phone', server, () => 42); pc.add(); const b = phone.add(); phone.images.delete(b);
  await pc.refresh(); await pc.sync(); await phone.sync(); phone.offline = true; await phone.refresh();
  assert.deepEqual([phone.image(b), phone.scans, phone.records.get(b).thumbnailPick.declined], ['scene-42', 1, undefined]); await phone.sync(); assert.equal([...server.thumbnails.values()][0].at_ms, null);
  phone.offline = false; await phone.refresh(); assert.deepEqual([phone.image(b), phone.view(b)], ['cover', View(null)], '次の起動で同じ画像にする');
});

test('a song still waiting for its cover is settled by a decision for the same scene, without asking for the cover', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), phone = Device(t, 'phone', server, () => assert.fail('調べ直さない')); pc.add(); await pc.refresh(); await pc.sync();
  const b = phone.add(SONG, { thumbnailPick: { rule: THUMBNAIL_RULE, found: 'title', scanned: true, scene: true, wait: true, rough: 42, view: View(42) } }); phone.images.set(b, 'scene-42'); await phone.sync(); await phone.refresh();
  const { wait, rough, view } = phone.records.get(b).thumbnailPick; assert.deepEqual([wait, rough, view, phone.scans, phone.details], [undefined, 42, View(42), 0, 0]); assert.equal(phone.store.For(phone.records.get(b)), null);
  await phone.refresh(); assert.deepEqual([phone.records.get(b).thumbnailPick.rough, phone.view(b), phone.image(b)], [undefined, View(42), 'scene-42'], '高画質の取得待ちは、次の起動で行う');
});

test('a scene that cannot be fetched for a song saved as sound only waits, and is not overwritten by a new choice', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), phone = Device(t, 'phone', server, () => null); pc.add(); const b = phone.add(SONG, { kind: 'audio' });
  await phone.refresh(); await pc.refresh(); await pc.sync(); await phone.sync(); phone.offline = true; const scans = phone.scans; await phone.refresh();
  assert.deepEqual([phone.image(b), phone.scans, phone.view(b)], ['cover', scans, View(null)], '今の画像のまま待つ'); await phone.sync(); assert.equal([...server.thumbnails.values()][0].at_ms, 42000);
  phone.offline = false; await phone.refresh(); assert.equal(phone.image(b), 'scene-42', '次の起動で取り直す');
});

test('a scene this device cannot make is given up once, its own choice is used, and it is not tried again', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 150), phone = Device(t, 'phone', server, () => 42); pc.add(); const b = phone.add(SONG, { duration: 60 });
  await pc.refresh(); await pc.sync(); await phone.sync(); await phone.refresh();
  assert.equal(phone.image(b), 'scene-42', '長さの違う動画には、同じ場面がない'); assert.deepEqual(phone.records.get(b).thumbnailPick.declined, View(150));
  const scans = phone.scans; await phone.refresh(); await phone.sync(); assert.equal(phone.scans, scans); assert.equal([...server.thumbnails.values()][0].at_ms, 150000, 'ほかの端末の決定は変えない');
  // すでに自分で選んでいた曲も、画像を変えずに印だけを残す。読み出しに失敗するときは、2度目であきらめる
  let broken = 0; const other = Device(t, 'other', server, () => 42, { extract: seconds => { if (seconds === 150) { broken++; throw new Error('読み出せません'); } return `scene-${seconds}`; } }), c = other.add(); await other.refresh(); await other.sync(); await other.refresh();
  assert.deepEqual([other.image(c), broken, other.records.get(c).thumbnailPick.declined, other.view(c)], ['scene-42', 2, View(150), View(42)]); await other.refresh(); assert.equal(broken, 2);
});

test('the received scenes survive a restart, a damaged file is received again, and a reset sends the own choices to the new account', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), phone = Device(t, 'phone', server, () => 90); pc.add(); const b = phone.add(); await pc.refresh(); await pc.sync(); await phone.sync();
  assert.equal(phone.open().store.cursor, server.thumbnailsSeq); assert.deepEqual(phone.store.Get(URL_OF(SONG)).view, View(42));
  for (const name of [phone.file, `${phone.file}.bak`]) if (fs.existsSync(name)) fs.writeFileSync(name, '{broken'); phone.open(); assert.equal(phone.store.cursor, 0); await phone.sync(); await phone.refresh(); assert.equal(phone.image(b), 'scene-42');
  phone.store.ResetSync(); const next = FakeServer(); assert.equal((await phone.sync(next)).ok, true);
  assert.deepEqual([...next.thumbnails.values()].map(row => [row.media_key, row.rule, row.grade, row.at_ms]), [[KEY, THUMBNAIL_RULE, 1, 42000]]); assert.equal(server.thumbnails.size, 1);
});

test('the av and BV names of one video are the same song, also when the pair becomes known later', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42), phone = Device(t, 'phone', server, () => 90), pair = [{ aid: '123456', bvid: SONG }]; pc.add('av123456'); const b = phone.add(SONG);
  await pc.refresh(); await pc.sync(); assert.deepEqual([...server.thumbnails.keys()], ['bili-av:123456:p1']); await phone.sync(); assert.equal(phone.store.For(phone.records.get(b)), null);
  phone.setAliases(pair); await phone.refresh(); assert.equal(phone.image(b), 'scene-42'); await phone.sync(); assert.equal(server.thumbnails.size, 1);
});

test('rows this version cannot read are skipped, and the cursor still moves on', async t => {
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42); let seq = 0;
  for (const row of [{ media_key: 'other:1', rule: 3, grade: 1, at_ms: 1, crop: null }, { media_key: KEY, rule: 3, grade: 7, at_ms: 1, crop: null }, { media_key: 'bili:BV1bbbbbbbbb:p1', rule: 3, grade: 1, at_ms: 1500, crop: [0, 0, 500, 500] }]) server.thumbnails.set(row.media_key, { ...row, seq: ++seq });
  server.thumbnailsSeq = seq; await pc.sync(); assert.deepEqual([pc.store.cursor, [...pc.store.items.keys()]], [3, ['bili:BV1bbbbbbbbb:p1']]);
});

test('finished songs are sent in batches, not one by one', async t => {
  t.mock.timers.enable({ apis: ['setTimeout'] }); let sent = 0; const batch = new CoverBatch(() => { sent++; }, { limit: 3, wait: 1000 });
  batch.Flush(); assert.equal(sent, 0); batch.Add(); batch.Add(); assert.equal(sent, 0); batch.Add(); assert.equal(sent, 1); batch.Add(); t.mock.timers.tick(1000); assert.equal(sent, 2); batch.Add(); batch.Flush(); t.mock.timers.tick(1000); assert.equal(sent, 3); batch.Add(); batch.Dispose(); t.mock.timers.tick(1000); assert.equal(sent, 3); t.mock.timers.reset();
  const server = FakeServer(), pc = Device(t, 'pc', server, () => 42); pc.add(); let ready = false; await pc.refresh({ ready: async () => { ready = true; assert.equal(pc.scans, 0); } }); assert.equal(ready, true); assert.deepEqual(pc.decided, [false, true]);
});
