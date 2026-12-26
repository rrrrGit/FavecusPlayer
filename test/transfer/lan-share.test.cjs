'use strict';
// 同じWi-Fiでの受け渡し：PC側の待ち受け（証明書・合言葉・渡してよいファイルの範囲）とQRコード。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), https = require('node:https'), net = require('node:net'), os = require('node:os'), path = require('node:path');
const { X509Certificate, createHash, randomUUID } = require('node:crypto');
const { Store } = require('../../src/core/library/store.cjs');
const { OfflineLibrary, Key } = require('../../src/core/downloads/offline-library.cjs');
const { ParseBilibili } = require('../../src/core/bilibili/urls.cjs');
const { LanShare, Hosts, IsPrivate } = require('../../src/core/transfer/lan-share.cjs');
const { SelfSigned } = require('../../src/core/transfer/lan-certificate.cjs');
const { QrCode } = require('../../src/core/transfer/qr-code.cjs');
const { SongCovers } = require('../../src/core/media/song-covers.cjs');

// 中身が読めない形で保存されることも確かめるための、暗号化の代わり
const Safe = (available = true) => ({ isEncryptionAvailable: () => available, encryptString: text => Buffer.from(text, 'utf8').map(b => b ^ 0x5a), decryptString: data => Buffer.from(data).map(b => b ^ 0x5a).toString('utf8') });
const Interfaces = () => ({ 'vEthernet (WSL)': [{ family: 'IPv4', address: '172.20.0.1', internal: false }], 'Wi-Fi': [{ family: 'IPv6', address: 'fe80::1', internal: false }, { family: 'IPv4', address: '192.168.1.10', internal: false }], Loopback: [{ family: 'IPv4', address: '127.0.0.1', internal: true }] });
async function FreePorts(count) {
  const servers = await Promise.all(Array.from({ length: count }, () => new Promise(resolve => { const s = net.createServer().listen(0, '127.0.0.1', () => resolve(s)); })));
  const ports = servers.map(s => s.address().port); await Promise.all(servers.map(s => new Promise(resolve => s.close(resolve)))); return ports;
}
async function Setup(t, { safe = Safe(), ports } = {}) {
  const directory = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-lan-')), store = new Store(directory, {});
  const offline = new OfflineLibrary({ directory: path.join(directory, 'downloads'), settingsFile: path.join(directory, 'download-settings.json'), ffmpeg: process.execPath, libraryData: () => store.data, referenceData: () => store.data, fetch: async () => { throw new Error('通信しない'); } });
  const file = `${randomUUID()}.mp3`, absent = `${randomUUID()}.mp3`, stray = `${randomUUID()}.mp3`, video = ParseBilibili('BV1aaaaaaaaa');
  const entry = value => ({ id: randomUUID(), mediaId: randomUUID(), addedAt: '', ...value });
  const local = entry({ type: 'local', title: '手持ち', fileName: file }), gone = entry({ type: 'local', title: 'ファイルなし', fileName: absent });
  store.data.playlists = [{ id: randomUUID(), name: '一覧', icon: '', childIds: [], createdAt: '2026-11-13T00:00:00.000Z', lastAddedAt: '', includeInAll: true, entries: [local, gone, entry({ type: 'bilibili', title: '動画', ...video })] }];
  store.data.rootPlaylistIds = [store.data.playlists[0].id]; store.Save();
  fs.writeFileSync(path.join(store.media, file), 'local audio'); fs.writeFileSync(path.join(store.media, stray), 'not in the library');
  const token = `${Key(video.url, 'video')}.mp4`, bytes = Buffer.alloc(300000, 7);
  fs.mkdirSync(offline.directory, { recursive: true }); fs.writeFileSync(path.join(offline.directory, token), bytes);
  offline.records.set(token, { token, url: video.url, aliases: [], kind: 'video', file: token, bytes: bytes.length, duration: 12, height: 720, requestedHeight: 720 });
  const songCovers = new SongCovers(path.join(directory, 'song-covers'));
  const events = [], make = () => new LanShare({ directory, safe, store, offline, songCovers, hostname: 'TEST-PC', interfaces: Interfaces, ports, address: '127.0.0.1', onActive: on => events.push(on) });
  ports ||= await FreePorts(3);
  const share = make(), all = [share]; t.after(() => { for (const s of all) s.Dispose(); offline.cleanup?.Dispose?.(); fs.rmSync(directory, { recursive: true, force: true }); });
  return { directory, store, offline, songCovers, share, make: () => { const s = make(); all.push(s); return s; }, local, file, absent, stray, token, bytes, events, ports };
}
// iPhone側と同じ約束：証明書はQRコードの指紋だけで確かめる
function Get(share, url, { token = share.saved.token, method = 'GET', fingerprint = share.saved.fingerprint } = {}) {
  return new Promise((resolve, reject) => {
    const request = https.request({ host: '127.0.0.1', port: share.port, path: url, method, rejectUnauthorized: false, agent: false, headers: token ? { Authorization: `Bearer ${token}` } : {} }, response => {
      const got = createHash('sha256').update(response.socket.getPeerCertificate().raw).digest('base64url'); if (got !== fingerprint) { request.destroy(new Error('証明書が違う')); return; }
      const parts = []; response.on('data', part => parts.push(part)); response.on('error', reject); response.on('end', () => { const body = Buffer.concat(parts); resolve({ status: response.statusCode, body, json: () => JSON.parse(body.toString('utf8')) }); });
    });
    request.on('error', reject); request.end();
  });
}

test('the list names only what can be sent, and each file arrives unchanged', async t => {
  const h = await Setup(t); await h.share.SetEnabled(true);
  const list = (await Get(h.share, '/v1/list')).json();
  assert.equal(list.version, 1); assert.equal(list.name, 'TEST-PC'); assert.deepEqual(list.hosts, ['192.168.1.10', '172.20.0.1']);
  assert.deepEqual(list.locals, [{ id: h.local.id, fileName: h.file, bytes: 11 }], '実体のない曲は載せない');
  assert.equal(list.downloads.length, 1); assert.equal(list.downloads[0].token, h.token); assert.equal(list.downloads[0].bytes, h.bytes.length); assert.equal(list.downloads[0].cover, undefined);
  assert.ok(!JSON.stringify(list).includes(h.directory) && !JSON.stringify(list).includes(JSON.stringify(h.directory).slice(1, -1)), 'PCのフォルダーの場所は渡さない');
  assert.equal((await Get(h.share, `/v1/file/local/${h.file}`)).body.toString(), 'local audio');
  assert.ok((await Get(h.share, `/v1/file/saved/${h.token}`)).body.equals(h.bytes));
  for (let i = 0; i < 100 && h.share.active; i++) await new Promise(resolve => setTimeout(resolve, 5)); // 相手が受け取り終えてから、PC側の後片付けが済むまで
  const status = h.share.Status(); assert.equal(status.sent, 2); assert.equal(status.sending, false); assert.deepEqual(h.events, [true]);
});

test('a thumbnail set on this PC is offered with its size and digest, and follows changes', async t => {
  const h = await Setup(t), jpeg = text => Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.from(text)]), SetCover = bytes => h.songCovers.Set(h.local, bytes && `data:image/jpeg;base64,${bytes.toString('base64')}`);
  await h.share.SetEnabled(true); const url = `/v1/file/cover/${h.file}`, Covers = async () => (await Get(h.share, '/v1/list')).json().covers, hash = bytes => createHash('sha256').update(bytes).digest('base64url');
  assert.deepEqual(await Covers(), []); assert.equal((await Get(h.share, url)).status, 404);
  const first = jpeg('1枚目'), second = jpeg('2枚目'); SetCover(first); h.store.data.playlists[0].entries.push({ ...h.local, id: randomUUID() });
  assert.deepEqual(await Covers(), [{ fileName: h.file, bytes: first.length, hash: hash(first) }], '同じファイルの曲が2つあっても、画像は1件'); assert.ok((await Get(h.share, url)).body.equals(first));
  SetCover(second); assert.equal(first.length, second.length); assert.equal((await Covers())[0].hash, hash(second), '同じ大きさの画像に替えても、違う画像だと分かる'); assert.ok((await Get(h.share, url)).body.equals(second));
  assert.equal((await Get(h.share, url, { token: 'x' })).status, 401);
  for (const name of [h.absent, h.stray, 'library.json', '..%2flibrary.json', `${h.file}.jpg`]) assert.equal((await Get(h.share, `/v1/file/cover/${name}`)).status, 404, name);
  for (let i = 0; i < 100 && h.share.active; i++) await new Promise(resolve => setTimeout(resolve, 5));
  assert.equal(h.share.Status().sent, 2); assert.equal(h.share.Status().sending, false);
  SetCover(null); assert.deepEqual(await Covers(), []); assert.equal((await Get(h.share, url)).status, 404);
  SetCover(first); fs.writeFileSync(h.songCovers.Path(h.local), '画像ではない'); assert.deepEqual(await Covers(), [], '読めない画像は載せない'); assert.equal((await Get(h.share, url)).status, 404);
  h.store.data.playlists[0].entries = h.store.data.playlists[0].entries.filter(e => e.fileName !== h.file); SetCover(first); assert.equal((await Get(h.share, url)).status, 404, 'リストから外した曲の画像は渡さない');
});

test('finding the PC is cheap, simultaneous lists are made once, and errors do not tell where files are', async t => {
  const h = await Setup(t); await h.share.SetEnabled(true); const list = h.share.List.bind(h.share); let made = 0; h.share.List = () => { made++; return list(); };
  assert.deepEqual((await Get(h.share, '/v1/ping')).json(), { version: 1 }); assert.equal(made, 0); assert.equal((await Get(h.share, '/v1/ping', { token: 'x' })).status, 401);
  let go; const wait = new Promise(resolve => { go = resolve; }); h.share.List = async () => { made++; await wait; return list(); };
  const both = [Get(h.share, '/v1/list'), Get(h.share, '/v1/list')]; while (h.share.sockets.size < 2) await new Promise(resolve => setTimeout(resolve, 5)); await new Promise(resolve => setTimeout(resolve, 100)); go();
  for (const answer of await Promise.all(both)) assert.equal(answer.json().locals.length, 1); assert.equal(made, 1);
  h.share.List = async () => { throw new Error(`EBUSY: open '${h.directory}'`); }; const failed = await Get(h.share, '/v1/list'); assert.equal(failed.status, 500); assert.ok(!failed.body.toString().includes('EBUSY'));
  h.share.List = list; assert.equal((await Get(h.share, '/v1/list')).status, 200, '失敗を覚えたままにしない');
});

test('turning off finishes at once even if a connection never completed its handshake', async t => {
  const h = await Setup(t); await h.share.SetEnabled(true); const socket = net.connect(h.share.port, '127.0.0.1'); socket.on('error', () => {}); t.after(() => socket.destroy());
  while (!h.share.sockets.size) await new Promise(resolve => setTimeout(resolve, 5));
  const start = Date.now(); assert.equal((await h.share.SetEnabled(false)).running, false); assert.ok(Date.now() - start < 5000); assert.equal((await h.share.SetEnabled(true)).running, true);
});

test('nothing is served without the token, and only library files can be named', async t => {
  const h = await Setup(t); await h.share.SetEnabled(true);
  for (const token of [null, '', 'x', `${h.share.saved.token}x`]) for (const url of ['/v1/list', `/v1/file/local/${h.file}`, '/']) assert.equal((await Get(h.share, url, { token })).status, 401);
  assert.equal((await Get(h.share, '/v1/list', { method: 'POST' })).status, 405);
  fs.writeFileSync(path.join(h.directory, 'secret.txt'), 'secret');
  for (const url of ['/', '/v1', '/v2/list', '/v1/list/x', `/v1/file/local/${h.stray}`, `/v1/file/local/${h.absent}`, '/v1/file/local/..%2fsecret.txt', '/v1/file/local/../secret.txt', '/v1/file/local/..%5csecret.txt', '/v1/file/local/library.json', '/v1/file/saved/index.json', `/v1/file/saved/${'0'.repeat(64)}.mp4`, `/v1/file/other/${h.file}`, `/v1/file/local/${h.file}/x`, `/v1/file/local/${h.file}?x=1`])
    assert.equal((await Get(h.share, url)).status, 404, url);
});

test('a saved video whose file is gone or changed is neither listed nor sent', async t => {
  const h = await Setup(t); await h.share.SetEnabled(true);
  fs.writeFileSync(path.join(h.offline.directory, h.token), 'short');
  assert.deepEqual((await Get(h.share, '/v1/list')).json().downloads, []); assert.equal((await Get(h.share, `/v1/file/saved/${h.token}`)).status, 404);
});

test('it is off at first, comes back after a restart, and stops when turned off', async t => {
  const h = await Setup(t); await h.share.Start();
  assert.deepEqual([h.share.Status().enabled, h.share.Status().running, h.share.Status().code], [false, false, null]);
  const on = await h.share.SetEnabled(true); assert.equal(on.running, true); assert.ok(on.code.length > 20); const { token, fingerprint } = h.share.saved, port = h.share.port;
  await h.share.Close();
  const again = h.make(); await again.Start(); assert.deepEqual([again.saved.token, again.saved.fingerprint, again.port], [token, fingerprint, port], '一度読み取ったiPhoneは、そのまま使える');
  assert.equal((await Get(again, '/v1/list')).status, 200);
  assert.equal((await again.SetEnabled(false)).running, false); await assert.rejects(Get(again, '/v1/list')); assert.equal(again.Status().code, null);
  const last = h.make(); await last.Start(); assert.equal(last.Status().running, false, 'オフのまま起動する');
});

test('renewing makes a new certificate and token, so earlier phones are refused', async t => {
  const h = await Setup(t); await h.share.SetEnabled(true); const old = { ...h.share.saved };
  await h.share.Renew(); assert.notEqual(h.share.saved.token, old.token); assert.notEqual(h.share.saved.fingerprint, old.fingerprint);
  assert.equal((await Get(h.share, '/v1/list', { token: old.token })).status, 401); await assert.rejects(Get(h.share, '/v1/list', { fingerprint: old.fingerprint }), /証明書が違う/);
  assert.equal((await Get(h.share, '/v1/list')).status, 200);
});

test('a busy port moves to the next one, and is reported when none is free', async t => {
  const ports = await FreePorts(2), busy = await Promise.all(ports.map(port => new Promise(resolve => { const s = net.createServer().listen(port, '127.0.0.1', () => resolve(s)); })));
  t.after(() => busy.forEach(s => s.close()));
  const h = await Setup(t, { ports }), failed = await h.share.SetEnabled(true);
  assert.equal(failed.running, false); assert.match(failed.error, /ほかのアプリ/); assert.equal(failed.enabled, true);
  await new Promise(resolve => busy[1].close(resolve)); const ok = await h.share.SetEnabled(true); assert.equal(ok.running, true); assert.equal(ok.error, ''); assert.equal(h.share.port, ports[1]);
});

test('the key and token are kept only in encrypted form', async t => {
  const h = await Setup(t); await h.share.SetEnabled(true); const raw = fs.readFileSync(path.join(h.directory, 'lan-share.bin')).toString('latin1');
  assert.ok(!raw.includes(h.share.saved.token) && !raw.includes('PRIVATE KEY'));
  const none = await Setup(t, { safe: Safe(false) }); await assert.rejects(none.share.SetEnabled(true), /安全に保存できない/);
  assert.equal(none.share.Status().available, false); assert.equal(none.share.Status().running, false); assert.equal(fs.existsSync(path.join(none.directory, 'lan-share.bin')), false);
});

test('only private addresses are offered and accepted, real adapters first', () => {
  assert.deepEqual(Hosts(Interfaces()), ['192.168.1.10', '172.20.0.1']);
  assert.deepEqual(Hosts({ Ethernet: [{ family: 'IPv4', address: '203.0.113.5', internal: false }] }), []);
  for (const ip of ['10.0.0.2', '172.16.0.1', '172.31.255.1', '192.168.0.1', '169.254.1.1', '127.0.0.1', '::ffff:192.168.0.9']) assert.equal(IsPrivate(ip), true, ip);
  for (const ip of ['8.8.8.8', '172.32.0.1', '192.169.0.1', '2001:db8::1', '', undefined, '10.0.0.1.evil']) assert.equal(IsPrivate(ip), false, String(ip));
});

test('the certificate is a valid P-256 server certificate', () => {
  const { key, cert, fingerprint } = SelfSigned(), x = new X509Certificate(cert);
  assert.equal(x.verify(x.publicKey), true); assert.equal(x.ca, false); assert.equal(x.publicKey.asymmetricKeyDetails.namedCurve, 'prime256v1'); assert.match(key, /PRIVATE KEY/);
  assert.equal(createHash('sha256').update(x.raw).digest('base64url'), fingerprint); assert.ok(new Date(x.validFrom) < new Date() && new Date(x.validTo) > new Date(Date.now() + 10 * 365 * 86400000));
  assert.notEqual(SelfSigned().fingerprint, fingerprint);
});

test('QR codes grow with the text, keep the finder patterns, and refuse what does not fit', () => {
  const small = QrCode('a'), large = QrCode('a'.repeat(412)); assert.equal(small.length, 21); assert.equal(large.length, 77); assert.throws(() => QrCode('a'.repeat(413)), /長すぎます/);
  for (const grid of [small, QrCode('日本語'.repeat(20)), large]) for (const [x, y] of [[0, 0], [grid.length - 7, 0], [0, grid.length - 7]])
    assert.equal(Array.from({ length: 7 }, (_, i) => Array.from({ length: 7 }, (_, j) => grid[y + i][x + j] ? 1 : 0).join('')).join(), '1111111,1000001,1011101,1011101,1011101,1000001,1111111');
});

test('a long library is listed in full, and a song used in several lists is offered once', async t => {
  const h = await Setup(t); await h.share.SetEnabled(true);
  const A = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz', first = h.store.data.playlists[0].entries.find(e => e.type === 'bilibili');
  const songs = Array.from({ length: 230 }, (_, i) => ({ id: randomUUID(), mediaId: randomUUID(), title: `曲${i}`, addedAt: '', type: 'bilibili', ...ParseBilibili(`BV1bbbbbbb${A[Math.floor(i / 58)]}${A[i % 58]}`) }));
  for (const song of songs) { const token = `${Key(song.url, 'audio')}.m4a`; fs.writeFileSync(path.join(h.offline.directory, token), 'audio'); h.offline.records.set(token, { token, url: song.url, aliases: [], kind: 'audio', file: token, bytes: 5, duration: 10, height: 0, requestedHeight: 0 }); }
  h.store.data.playlists[0].entries.push(...songs, { ...first, id: randomUUID() }, { ...songs[0], id: randomUUID() });
  const { downloads } = (await Get(h.share, '/v1/list')).json(), tokens = downloads.map(d => d.token);
  assert.equal(tokens.length, 231); assert.equal(new Set(tokens).size, 231);
});
