'use strict';
// iPhone版の「PCから受け取る」のテスト用に、Windows版の実際の待ち受け（LanShare）を、このMacの中だけ（127.0.0.1）で立てる（CIのテストの間だけ動かす）。
// 実データ・実在の動画は含まない。動画・音声は、iPhone側のテストが作って渡す（再生できるかまで確かめるため）。
// 使い方: node scripts/lan-test-server.cjs <やり取りするフォルダー>
// 受け取る: audio.m4a・video.mp4・cover.jpg・ready（書き終えた印）　渡す: server.json（QRコードの中身と、iPhoneに同期済みのライブラリ）・cut（1回だけ通信を切った印）
const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
const { Store } = require('../src/core/library/store.cjs');
const { OfflineLibrary, Key } = require('../src/core/downloads/offline-library.cjs');
const { ParseBilibili } = require('../src/core/bilibili/urls.cjs');
const { LanShare } = require('../src/core/transfer/lan-share.cjs');
const { SongCovers } = require('../src/core/media/song-covers.cjs');

const folder = path.resolve(process.argv[2] || 'lan-test'), directory = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-lan-server-'));
const id = (kind, n) => `0000000${kind}-0000-4000-8000-${String(n).padStart(12, '0')}`, Sleep = ms => new Promise(resolve => setTimeout(resolve, ms));
async function main() {
  while (!fs.existsSync(path.join(folder, 'ready'))) await Sleep(100);
  const store = new Store(directory, {}), offline = new OfflineLibrary({ directory: path.join(directory, 'downloads'), settingsFile: path.join(directory, 'download-settings.json'), ffmpeg: process.execPath, libraryData: () => store.data, referenceData: () => store.data, fetch: async () => { throw new Error('通信しない'); } });
  const entry = (n, title, value) => ({ id: id(2, n), mediaId: id(3, n), title, addedAt: '', ...value }), local = (n, title, file) => entry(n, title, { type: 'local', fileName: file });
  const video = (n, title, bv) => entry(n, title, { type: 'bilibili', ...ParseBilibili(bv) }), files = [1, 2].map(n => `${id(4, n)}.wav`);
  const list = (n, name, entries, childIds = []) => ({ id: id(1, n), name, icon: '', entries, childIds, createdAt: '2026-12-01T00:00:00.000Z', lastAddedAt: '', includeInAll: true });
  // PCにある曲：手持ちの2曲、音声だけ保存した曲、動画と音声を保存した曲、保存していない曲
  const songs = names => [list(1, '親', [local(1, '手持ち', names[0]), video(2, '音声だけ', 'BV1aaaaaaaaa')], [id(1, 2)]), list(2, '子', [video(3, '動画と音声', 'BV1bbbbbbbbb'), video(4, '保存なし', 'BV1ccccccccc')]), list(3, '別のリスト', [local(5, '途中で切れる曲', names[1])])];
  store.data = { ...store.data, activePlaylistId: id(1, 1), rootPlaylistIds: [id(1, 1), id(1, 3)], playlists: songs(files) }; store.Save();
  fs.writeFileSync(path.join(store.media, files[0]), 'a file from the PC'); fs.writeFileSync(path.join(store.media, files[1]), Buffer.alloc(3_000_000, 5));
  fs.mkdirSync(offline.directory, { recursive: true });
  for (const [bv, kind] of [['BV1aaaaaaaaa', 'audio'], ['BV1bbbbbbbbb', 'audio'], ['BV1bbbbbbbbb', 'video']]) {
    const { url } = ParseBilibili(bv), token = Key(url, kind) + (kind === 'video' ? '.mp4' : '.m4a'), bytes = fs.readFileSync(path.join(folder, kind === 'video' ? 'video.mp4' : 'audio.m4a'));
    fs.writeFileSync(path.join(offline.directory, token), bytes);
    offline.records.set(token, { token, url, aliases: [], kind, file: token, bytes: bytes.length, duration: 2, height: kind === 'video' ? 720 : 0, requestedHeight: 0 });
  }
  // 「手持ち」には、PCでサムネイルを設定してある
  const songCovers = new SongCovers(path.join(directory, 'song-covers')); songCovers.Set(store.data.playlists[0].entries[0], `data:image/jpeg;base64,${fs.readFileSync(path.join(folder, 'cover.jpg')).toString('base64')}`);
  const safe = { isEncryptionAvailable: () => true, encryptString: text => Buffer.from(text), decryptString: data => data.toString('utf8') };
  const share = new LanShare({ directory, safe, store, offline, songCovers, hostname: 'テスト用のPC', address: '127.0.0.1', interfaces: () => ({ test: [{ family: 'IPv4', address: '127.0.0.1', internal: false }] }) });
  // 「途中で切れる曲」は、初めの1回だけ、半分送ったところで通信を切り、しばらくつながらなくする
  const send = share.Send.bind(share), mark = path.join(folder, 'cut');
  share.Send = async (kind, name, response, reply) => {
    if (name !== files[1] || fs.existsSync(mark)) return send(kind, name, response, reply);
    fs.writeFileSync(mark, ''); response.writeHead(200, { 'Content-Length': 3_000_000 }); await new Promise(resolve => response.write(Buffer.alloc(1_500_000, 5), resolve));
    await Sleep(300); await share.SetEnabled(false); await Sleep(2500); await share.SetEnabled(true);
  };
  const status = await share.SetEnabled(true); if (!status.running) throw new Error(status.error);
  // iPhoneには、同じ曲が同期済み。手持ちの曲は、iPhoneでの名前がPCと違い、ファイルはまだない
  const library = { version: store.data.version, identityVersion: store.data.identityVersion, videoAliases: [], activePlaylistId: id(1, 1), rootPlaylistIds: store.data.rootPlaylistIds, playlists: songs([1, 5].map(n => `${id(2, n)}.wav`)) };
  fs.writeFileSync(path.join(folder, 'server.json.tmp'), JSON.stringify({ link: share.qr.link, code: status.code, library })); fs.renameSync(path.join(folder, 'server.json.tmp'), path.join(folder, 'server.json'));
  console.log('ready');
}
for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => { fs.rmSync(directory, { recursive: true, force: true }); process.exit(0); });
main().catch(error => { console.error(error); process.exit(1); });
