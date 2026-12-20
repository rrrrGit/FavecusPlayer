'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const net = require('node:net');
const { once } = require('node:events');
const { ParseBilibili, PlayerURL, IsAllowedRemote } = require('../../src/core/bilibili/urls.cjs');
const { Store, ValidateLibrary } = require('../../src/core/library/store.cjs');
const { Queue } = require('../../src/core/playback/queue.cjs');
const { EncodeFrame, FrameDecoder, DiscordPresence, BuildActivity } = require('../../src/core/desktop/discord.cjs');
const { ParseRange, MediaResponse } = require('../../src/core/storage/files.cjs');

function Temp(t) { const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-test-')); t.after(() => fs.rmSync(directory, { recursive: true, force: true })); return directory; }
test('media response releases short-lived requests exactly once on HEAD, invalid range and missing data', async t => {
  const file = path.join(Temp(t), 'media.mp4'); fs.writeFileSync(file, 'media');
  for (const [name, options, status] of [[file, { method: 'HEAD' }, 200], [file, { headers: { Range: 'bytes=99-' } }, 416], [file + '.missing', {}, 404]]) {
    let releases = 0; const response = await MediaResponse(new Request('http://example.test', options), name, () => releases++); assert.equal(response.status, status); assert.equal(releases, 1);
  }
});
test('media response releases a stream when consumed or cancelled and on an already-aborted request', { timeout: 3000 }, async t => {
  const file = path.join(Temp(t), 'media.mp4'); fs.writeFileSync(file, Buffer.alloc(1024 * 1024));
  for (const action of ['read', 'cancel', 'abort']) {
    let releases = 0, complete; const released = new Promise(resolve => complete = resolve), controller = new AbortController(); if (action === 'abort') controller.abort();
    const response = await MediaResponse(new Request('http://example.test', { signal: controller.signal }), file, () => { releases++; complete(); });
    if (action === 'read') await response.arrayBuffer(); else if (action === 'cancel') await response.body.cancel(); else await assert.rejects(response.arrayBuffer());
    await released; assert.equal(releases, 1, action);
  }
});

test('Bilibili URL preserves the selected part and removes tracking', () => {
  const entry = ParseBilibili('https://www.bilibili.com/video/BV1B7411m7LV/?p=3&spm_id_from=abc');
  assert.equal(entry.part, 3); assert.equal(entry.url, 'https://www.bilibili.com/video/BV1B7411m7LV/?p=3');
  const player = new URL(PlayerURL(entry));
  assert.equal(player.origin, 'https://player.bilibili.com'); assert.equal(player.searchParams.get('p'), '3');
  assert.equal(player.searchParams.get('danmaku'), '0'); assert.equal(player.searchParams.get('autoplay'), '1');
  assert.equal(ParseBilibili(player.href).url, entry.url);
});
test('BV/av identifiers work and unsafe hosts, schemes and part values fail', () => {
  assert.equal(ParseBilibili('BV1B7411m7LV').videoId, 'BV1B7411m7LV');
  assert.equal(new URL(PlayerURL(ParseBilibili('av12345'))).searchParams.get('aid'), '12345');
  for (const input of ['javascript:alert(1)', 'file:///etc/passwd', 'https://www.bilibili.com.evil.test/video/BV1B7411m7LV', 'https://evil.test@www.bilibili.com/video/BV1B7411m7LV', 'https://www.bilibili.com/video/BV1B7411m7LV?p=0', 'https://www.bilibili.com/video/BV1B7411m7LV?p=NaN']) assert.throws(() => ParseBilibili(input));
  assert.equal(IsAllowedRemote('https://accounts.google.com/', 'youtube'), false);
  assert.equal(IsAllowedRemote('https://accounts.google.com.evil.test/', 'youtube'), false);
});
test('queue stops at the end, repeats one automatically and keeps manual next', () => {
  const q = new Queue(); q.Start('list', [{id:'a'},{id:'b'},{id:'c'}], 'b', false);
  assert.equal(q.Move(1, 'one', true), 'b'); assert.equal(q.Move(1, 'one', false), 'c');
  assert.equal(q.Move(1, 'off', true), null); assert.equal(q.Move(1, 'all', true), 'a');
  assert.equal(q.Move(-1, 'all'), 'c');
});
test('shuffle contains every item once and previous retraces that order', () => {
  const q = new Queue(() => .25), entries = ['a','b','c','d'].map(id => ({id}));
  q.Start('list', entries, 'c', true); assert.equal(q.ids[0], 'c'); assert.equal(new Set(q.ids).size, 4);
  const next = q.Move(1, 'off'); assert.notEqual(next, 'c'); assert.equal(q.Move(-1, 'off'), 'c');
});
test('playlists persist titles/order/settings and reject an entire invalid add batch', t => {
  const root = Temp(t), store = new Store(root), id = store.data.activePlaylistId;
  store.Apply({ type:'add', playlistId:id, urls:'BV1B7411m7LV\nav12345' });
  const entryId = store.Playlist(id).entries[1].id;
  store.Apply({ type:'title', playlistId:id, entryId, title:'お気に入りの音楽' });
  store.Apply({ type:'move', playlistId:id, entryId, direction:-1 });
  assert.throws(() => store.Apply({ type:'add', playlistId:id, urls:'av222\ninvalid' }));
  const restored = new Store(root);
  assert.equal(restored.Playlist(id).entries.length, 2); assert.equal(restored.Playlist(id).entries[0].title, 'お気に入りの音楽');
  assert.equal(Object.hasOwn(restored.Snapshot(), 'bridgeToken'), false);
});
test('a corrupt primary store restores the backup and preserves damaged bytes', t => {
  const root = Temp(t), store = new Store(root), id = store.data.activePlaylistId;
  store.Apply({type:'rename', playlistId:id, name:'バックアップ'});
  store.Apply({type:'rename', playlistId:id, name:'現在'});
  fs.writeFileSync(store.file, '{broken');
  const restored = new Store(root);
  assert.equal(restored.Playlist(id).name, 'バックアップ'); assert.match(restored.warning, /バックアップ/);
  assert.ok(fs.readdirSync(root).some(x => x.includes('.damaged-')));
});
test('export and import carry media bytes and keep account/Discord keys out', async t => {
  const root = Temp(t), store = new Store(path.join(root, 'first')), id = store.data.activePlaylistId;
  const media = path.join(root, 'sample.mp4'); fs.writeFileSync(media, 'test media bytes');
  await store.AddFiles(id, [media]); store.Apply({type:'add',playlistId:id,urls:'BV1B7411m7LV'});
  const exported = await store.Export(root), manifest = path.join(exported.folder, 'favecus-player-library.json');
  const raw = fs.readFileSync(manifest,'utf8'); assert.ok(!raw.includes('bridgeToken')); assert.ok(!raw.includes('settings'));
  const second = new Store(path.join(root, 'second')); const result = await second.Import(manifest);
  assert.equal(result.missing,0); assert.equal(second.data.playlists.length,2);
  const added = second.Playlist(second.data.activePlaylistId); assert.equal(added.id,id);
  assert.equal(fs.readFileSync(path.join(second.media,added.entries[0].fileName),'utf8'),'test media bytes');
  assert.equal(added.entries[1].videoId,'BV1B7411m7LV');
});
test('import blocks traversal and does not follow media symlinks', async t => {
  for (const name of ['../../secret.mp4','C:\\secret.mp4','file:///etc/passwd']) assert.throws(() => ValidateLibrary({version:1,playlists:[{entries:[{type:'local',fileName:name}]}]}));
  const root=Temp(t), source=path.join(root,'package'), filename='12345678-1234-1234-1234-123456789012.mp4';
  fs.mkdirSync(path.join(source,'media'),{recursive:true}); fs.writeFileSync(path.join(root,'secret'),'private');
  try { fs.symlinkSync(path.join(root,'secret'),path.join(source,'media',filename)); }
  catch(error) { if(['EPERM','EACCES','ENOSYS'].includes(error.code)) { t.skip('This OS does not permit symlink creation for this user'); return; } throw error; }
  const manifest=path.join(source,'favecus-player-library.json');
  fs.writeFileSync(manifest,JSON.stringify({version:1,playlists:[{name:'test',entries:[{type:'local',fileName:filename}]}]}));
  const store=new Store(path.join(root,'app')); const result=await store.Import(manifest);
  assert.equal(result.missing,1); assert.equal(fs.readdirSync(store.media).length,0);
});
test('media ranges support seeking, suffix ranges, and reject invalid ranges', async t => {
  assert.deepEqual(ParseRange('bytes=3-5',10),{start:3,end:5}); assert.deepEqual(ParseRange('bytes=-3',10),{start:7,end:9});
  for (const value of ['bytes=15-','bytes=4-2','bytes=0-1,4-5','bytes=-0']) assert.throws(()=>ParseRange(value,10));
  const file=path.join(Temp(t),'movie.mp4'); fs.writeFileSync(file,'0123456789');
  const response=await MediaResponse(new Request('http://example.test',{headers:{Range:'bytes=3-5'}}),file);
  assert.equal(response.status,206); assert.equal(await response.text(),'345'); assert.equal(response.headers.get('content-range'),'bytes 3-5/10');
});
test('Discord frames tolerate fragmented and joined input', () => {
  const first=EncodeFrame(1,{evt:'READY'}), second=EncodeFrame(3,{ping:1}), decoder=new FrameDecoder();
  assert.deepEqual(decoder.Push(first.subarray(0,3)),[]);
  assert.deepEqual(decoder.Push(Buffer.concat([first.subarray(3),second])),[{opcode:1,data:{evt:'READY'}},{opcode:3,data:{ping:1}}]);
  const invalid=Buffer.alloc(8);invalid.writeUInt32LE(2*1024*1024,4); assert.throws(()=>new FrameDecoder().Push(invalid));
});
test('Discord activity uses real time and clears for pause, ads, or ended playback', () => {
  const media={source:'bilibili',title:'曲名',artist:'作者',position:12,duration:200,paused:false};
  const value=BuildActivity(media,true,1000000); assert.equal(value.type,2); assert.deepEqual(value.timestamps,{start:988,end:1188});
  assert.equal(BuildActivity({...media,paused:true},true),null); assert.equal(BuildActivity({...media,isAd:true},false),null); assert.equal(BuildActivity({...media,ended:true},false),null);
  assert.equal(BuildActivity({...media,playbackRate:2},false).timestamps,undefined);
  assert.ok(Buffer.byteLength(BuildActivity({...media,title:'長い日本語'.repeat(100)},false).details)<=120);
});
test('Discord frame exchange over mock transport handshakes, sends and clears', {timeout:8000}, async t => {
  const server=net.createServer(); await new Promise(r=>server.listen(0,'127.0.0.1',r));
  const socketPath={host:'127.0.0.1',port:server.address().port};
  t.after(()=>server.close()); let connection;
  const commands=[]; let resolveSet,resolveClear;
  const sent=new Promise(r=>resolveSet=r), cleared=new Promise(r=>resolveClear=r);
  server.on('connection',socket=>{
    connection=socket; const decoder=new FrameDecoder();
    socket.on('data',chunk=>{ for(const frame of decoder.Push(chunk)) {
      commands.push(frame);
      if(frame.opcode===0) socket.write(EncodeFrame(1,{evt:'READY'}));
      if(frame.data?.cmd==='SET_ACTIVITY') { if(frame.data.args.activity) resolveSet(frame.data); else resolveClear(frame.data); }
    }});
  });
  const client=new DiscordPresence(()=>{}, {paths:[socketPath]}); t.after(()=>{client.Stop();connection?.destroy();});
  client.SetActivity({details:'動画名',state:'Bilibili',type:3}); client.Configure(true,'123456789012345678');
  const message=await sent; assert.equal(message.args.activity.details,'動画名');assert.equal(commands[0].data.client_id,'123456789012345678');
  client.SetActivity(null); const clear=await cleared;assert.equal(clear.args.activity,null);
});
test('DiscordPresence sends a new track immediately after clear, suppresses tiny timestamp jitter, and refreshes updated thumbnails quickly', {timeout:8000}, async t => {
  const server=net.createServer(); await new Promise(r=>server.listen(0,'127.0.0.1',r));
  const socketPath={host:'127.0.0.1',port:server.address().port};
  t.after(()=>server.close()); let connection;
  const activities=[];
  const waitForCount = n => new Promise((resolve, reject) => {
    const start = Date.now();
    const poll = () => {
      if (activities.length >= n) return resolve();
      if (Date.now() - start > 5000) return reject(new Error(`expected ${n} activities, got ${activities.length}`));
      setTimeout(poll, 20);
    };
    poll();
  });
  server.on('connection',socket=>{
    connection=socket; const decoder=new FrameDecoder();
    socket.on('data',chunk=>{ for(const frame of decoder.Push(chunk)) {
      if(frame.opcode===0) socket.write(EncodeFrame(1,{evt:'READY'}));
      if(frame.data?.cmd==='SET_ACTIVITY') activities.push(frame.data.args.activity);
    }});
  });
  const client=new DiscordPresence(()=>{}, {paths:[socketPath]}); t.after(()=>{client.Stop();connection?.destroy();});
  const trackA = { type: 2, details: '曲A', state: 'Bilibili', assets: { large_image: 'https://i0.hdslb.com/old.jpg' }, timestamps: { start: 1000, end: 1200 } };
  client.SetActivity(trackA); client.Configure(true,'123456789012345678');
  await waitForCount(1);
  // ±2秒以内のタイムスタンプ揺らぎでは不要な再送をしない
  client.SetActivity({ ...trackA, timestamps: { start: 1001, end: 1201 } });
  await new Promise(r => setTimeout(r, 80));
  assert.equal(activities.length, 1);
  // 曲切替（クリア→新曲）は15秒待たずに即座に反映される
  const switchedAt = Date.now();
  client.SetActivity(null);
  await waitForCount(2);
  const trackBNoThumb = { type: 2, details: '曲B', state: 'Bilibili', assets: { large_image: 'favecus_player_music' }, timestamps: { start: 1300, end: 1500 } };
  client.SetActivity(trackBNoThumb);
  await waitForCount(3);
  assert.equal(activities[2].details, '曲B');
  assert.ok(Date.now() - switchedAt < 1000, 'クリア直後の新曲は15秒待たず即座に送信される');
  // 後から最新サムネイルURLが届いた場合も15秒待たず2秒前後で反映される
  const thumbStart = Date.now();
  client.SetActivity({ ...trackBNoThumb, assets: { large_image: 'https://i0.hdslb.com/new.jpg' } });
  await waitForCount(4);
  assert.equal(activities[3].assets.large_image, 'https://i0.hdslb.com/new.jpg');
  assert.ok(Date.now() - thumbStart < 3500, 'サムネイル更新は15秒待たず速やかに反映される');
});

test('P1-25: DiscordPresence keeps opcode=2 error status without overwriting with waiting on close', { timeout: 5000 }, async t => {
  const socketPath = process.platform === 'win32' ? `\\\\.\\pipe\\favecus-test-err-${process.pid}-${Date.now()}` : path.join(Temp(t), 'discord-err.sock');
  const server = net.createServer();
  await new Promise(resolve => server.listen(socketPath, resolve));
  t.after(() => server.close());
  server.on('connection', socket => {
    socket.once('data', () => socket.write(EncodeFrame(2, { code: 4000, message: 'Invalid Client ID' })));
  });
  const states = [];
  const client = new DiscordPresence((code, text) => states.push({ code, text }), { paths: [socketPath] });
  t.after(() => client.Stop());
  client.Configure(true, '123456789012345678');
  await new Promise(r => setTimeout(r, 150));
  assert.equal(states.at(-1)?.code, 'error');
  assert.match(states.at(-1)?.text || '', /Application ID/);
});

test('リンク切れURL差し替えで曲名・ID・並び順・複数所属・同期Diff・再生回数を引き継ぎ、重複先は拒否する', t => {
  const dir = Temp(t);
  const store = new Store(dir);
  const p1 = store.data.activePlaylistId;
  store.Apply({ type: 'create', name: 'サブ' });
  const p2 = store.data.activePlaylistId;
  store.Apply({ type: 'add', playlistId: p1, urls: 'https://www.bilibili.com/video/BV1xx411c7mD/\nhttps://www.bilibili.com/video/BV1yy411c7mD/' });
  store.Apply({ type: 'add', playlistId: p2, urls: 'https://www.bilibili.com/video/BV1xx411c7mD/' });
  const orig1 = store.Playlist(p1).entries[0];
  const orig2 = store.Playlist(p2).entries[0];
  store.Apply({ type: 'title', playlistId: p1, entryId: orig1.id, title: '大切な曲名' });

  // すでにリスト内にある動画への差し替えは拒否される
  assert.throws(() => store.Apply({
    type: 'replace-url', playlistId: p1, entryId: orig1.id,
    url: 'https://www.bilibili.com/video/BV1yy411c7mD/', applyAll: true
  }), /すでに登録されています/);

  const beforeSnap = store.Snapshot();
  const SyncLib = require('../../src/core/sync/sync-library.cjs');
  const SyncState = require('../../src/core/sync/sync-state.cjs');
  const Clock = require('../../src/core/sync/sync-clock.cjs');
  let seq = 0;
  const tick = () => Clock.Tick(Clock.GENESIS, 1700000000000 + (++seq) * 1000, 'dev1');
  const syncState = { records: {} };
  for (const rec of SyncLib.FromLibrary(beforeSnap, Clock.GENESIS)) syncState.records[rec.id] = rec;

  // 新URLへ2リストまとめて差し替え
  store.Apply({
    type: 'replace-url', playlistId: p1, entryId: orig1.id,
    url: 'https://www.bilibili.com/video/BV1zz411c7mD/?p=2', applyAll: true, duration: 245
  });
  const after1 = store.Playlist(p1).entries[0];
  const after2 = store.Playlist(p2).entries[0];
  assert.equal(after1.id, orig1.id, '登録曲IDと並び順を維持する');
  assert.equal(after1.title, '大切な曲名', '編集済み曲名を維持する');
  assert.equal(after1.videoId, 'BV1zz411c7mD');
  assert.equal(after1.part, 2);
  assert.equal(after1.duration, 245);
  assert.equal(after2.id, orig2.id);
  assert.equal(after2.videoId, 'BV1zz411c7mD');
  assert.equal(after1.mediaId, after2.mediaId, '同一新動画は同一mediaIdを共有する');

  // 同期Diffがurl更新レコードを生成する
  const diffs = SyncLib.Diff(beforeSnap, store.Snapshot(), syncState, tick);
  const trackDiff1 = diffs.find(r => r.id === SyncState.TrackId(orig1.id));
  assert.ok(trackDiff1?.f?.url?.[0]?.includes('BV1zz411c7mD'), '同期Diffに新URLの変更が含まれる');

  // PlayCounts.TransferKey で旧キーの再生回数が新キーへ引き継がれる
  const { PlayCounts } = require('../../src/core/playback/play-counts.cjs');
  const counts = new PlayCounts(path.join(dir, 'play-ledger.json'));
  const Ledger = require('../../src/core/playback/play-ledger.cjs');
  const oldKey = 'bili:BV1xx411c7mD:p1', newKey = 'bili:BV1zz411c7mD:p2';
  Ledger.Increment(counts.ledger, oldKey, 1700000000000);
  Ledger.Increment(counts.ledger, oldKey, 1700000060000);
  counts.InvalidateCache();
  assert.equal(counts.TransferKey(oldKey, newKey), 2);
  assert.equal(Ledger.Count(counts.ledger, newKey), 2);

  // iPhone版共通入口 LibraryApp.Apply の replace-url でも videoAliases を反映した oldKey / newKey / oldStillUsed を返す
  const LibraryApp = require('../../src/core/library/library-app.cjs');
  const aliasLib = {
    version: 3, identityVersion: 2,
    videoAliases: [{ aid: '170001', bvid: 'BV17x411w7KC' }, { aid: '240002', bvid: 'BV19x411w7KD' }],
    activePlaylistId: p1, rootPlaylistIds: [p1, p2],
    playlists: [
      { id: p1, name: 'メイン', icon: '', childIds: [], createdAt: '2026-12-01T00:00:00.000Z', lastAddedAt: '', includeInAll: true,
        entries: [{ id: orig1.id, mediaId: '00000000-0000-4000-8000-000000000901', title: '曲A', addedAt: '2026-12-01T00:00:00.000Z', type: 'bilibili', url: 'https://www.bilibili.com/video/av170001/', videoId: 'av170001', part: 1 }] },
      { id: p2, name: 'サブ', icon: '', childIds: [], createdAt: '2026-12-01T00:00:00.000Z', lastAddedAt: '', includeInAll: true,
        entries: [{ id: orig2.id, mediaId: '00000000-0000-4000-8000-000000000901', title: '曲A別表記', addedAt: '2026-12-01T00:00:00.000Z', type: 'bilibili', url: 'https://www.bilibili.com/video/BV17x411w7KC/', videoId: 'BV17x411w7KC', part: 1 }] }
    ]
  };
  const singleRes = LibraryApp.Apply({
    text: JSON.stringify(aliasLib),
    ids: ['00000000-0000-4000-8000-000000000999'],
    now: '2026-12-14T00:00:00.000Z',
    action: { type: 'replace-url', playlistId: p1, entryId: orig1.id, url: 'https://www.bilibili.com/video/av240002/?p=3', applyAll: false, duration: 198 }
  });
  assert.equal(singleRes.error, undefined);
  assert.deepEqual(singleRes.replaced, {
    oldKey: 'bili:BV17x411w7KC:p1',
    newKey: 'bili:BV19x411w7KD:p3',
    oldStillUsed: true
  });
  const allRes = LibraryApp.Apply({
    text: JSON.stringify(aliasLib),
    ids: ['00000000-0000-4000-8000-000000000998'],
    now: '2026-12-14T00:00:00.000Z',
    action: { type: 'replace-url', playlistId: p1, entryId: orig1.id, url: 'https://www.bilibili.com/video/av240002/?p=3', applyAll: true }
  });
  assert.deepEqual(allRes.replaced, {
    oldKey: 'bili:BV17x411w7KC:p1',
    newKey: 'bili:BV19x411w7KD:p3',
    oldStillUsed: false
  });
});
