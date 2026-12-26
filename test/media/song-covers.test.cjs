'use strict';
// 自分で選んだサムネイル（song-covers.cjs）と、一覧・再生画面の画像への反映。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { SongCovers } = require('../../src/core/media/song-covers.cjs');
const { Thumbnails } = require('../../src/core/media/thumbnail.cjs');
const jpeg = text => `data:image/jpeg;base64,${Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.from(text)]).toString('base64')}`;
const song = (type, n = 1) => ({ id: `e-${type}-${n}`, type: 'local', fileName: `00000000-0000-4000-8000-00000000000${n}.${type}` });
function Folder(t) { const root = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-covers-')); t.after(() => fs.rmSync(root, { recursive: true, force: true })); return path.join(root, 'song-covers'); }

test('音声ファイルの曲に設定でき、開き直しても残り、替える前の画像を返す', t => {
  const directory = Folder(t), covers = new SongCovers(directory), wav = song('wav'), mp3 = song('mp3', 2);
  assert.deepEqual(covers.Names(), []); assert.equal(fs.existsSync(directory), false, '設定するまでフォルダーを作らない');
  assert.equal(covers.Set(wav, jpeg('1枚目')), null); assert.equal(covers.Set(wav, jpeg('2枚目')), jpeg('1枚目')); covers.Set(mp3, jpeg('mp3'));
  const again = new SongCovers(directory); assert.deepEqual(again.Names().sort(), [wav.fileName, mp3.fileName].sort()); assert.equal(again.Read(wav), jpeg('2枚目'));
  assert.equal(again.Set(wav, null), jpeg('2枚目')); assert.equal(again.Read(wav), null); assert.equal(again.Set(wav, null), null); assert.deepEqual(fs.readdirSync(directory), [`${mp3.fileName}.jpg`]);
  for (const type of ['flac', 'm4a', 'ogg']) { const entry = song(type, 3); again.Set(entry, jpeg(type)); assert.equal(new SongCovers(directory).Read(entry), jpeg(type), type); }
});
test('対象外の曲、JPEGではないデータ、大きすぎる画像は断り、今の画像を変えない', t => {
  const directory = Folder(t), covers = new SongCovers(directory), wav = song('wav'); covers.Set(wav, jpeg('今の画像'));
  for (const entry of [song('mp4'), song('m4v'), song('webm'), { ...song('mp3'), type: 'bilibili' }, { type: 'local', fileName: '../../library.mp3' }, { type: 'local', fileName: `..\\${song('wav').fileName}` }, { type: 'local' }]) assert.throws(() => covers.Set(entry, jpeg('x')), /音声ファイルの曲だけ/);
  for (const data of [undefined, '', 'data:image/jpeg;base64,', jpeg('x').replace('jpeg', 'png'), `data:image/jpeg;base64,${Buffer.from('文章').toString('base64')}`, jpeg('x'.repeat(3 * 1024 * 1024))]) assert.throws(() => covers.Set(wav, data), /サムネイル/);
  assert.equal(covers.Read(wav), jpeg('今の画像')); assert.deepEqual(fs.readdirSync(directory), [`${wav.fileName}.jpg`]); assert.doesNotThrow(() => covers.Set(wav, jpeg('x'.repeat(2900000))));
});
test('選んだ画像を最優先で使い、替えた直後から新しい画像になり、外すと元の表示に戻る', async t => {
  const covers = new SongCovers(Folder(t)), mp3 = song('mp3'), other = song('mp3', 2); let frames = 0;
  const thumbnails = new Thumbnails(null, null, 'ffmpeg-なし', 'media-なし', { own: covers, resize: data => `小:${data}`, picker: { Pick: async () => { frames++; return { use: 'scene', seconds: 1 }; } }, extract: async () => '元の画像' });
  assert.equal(await thumbnails.GetPreview(mp3), '小:元の画像'); assert.equal(frames, 1);
  covers.Set(mp3, jpeg('1枚目')); assert.equal(thumbnails.HasCached(mp3), false); assert.equal(await thumbnails.Get(mp3), jpeg('1枚目')); assert.equal(await thumbnails.GetPreview(mp3), `小:${jpeg('1枚目')}`);
  covers.Set(mp3, jpeg('2枚目')); assert.equal(await thumbnails.GetPreview(mp3), `小:${jpeg('2枚目')}`); assert.equal(await thumbnails.GetPreview(other), '小:元の画像', 'ほかの曲は変わらない');
  covers.Set(mp3, null); assert.equal(await thumbnails.GetPreview(mp3), '小:元の画像');
});
test('iPhoneへ渡すために読んでいる間でも、別の画像へ替えられる', async t => {
  const covers = new SongCovers(Folder(t)), mp3 = song('mp3'), Hash = async () => (await covers.Info(mp3)).hash; assert.equal(await covers.Info(mp3), null); covers.Set(mp3, jpeg('1枚目')); const first = await Hash();
  const reading = covers.Bytes(mp3), listing = covers.Info(mp3); covers.Set(mp3, jpeg('2枚目'));
  assert.equal(`data:image/jpeg;base64,${(await reading).toString('base64')}`, jpeg('1枚目'), '読み始めた画像を、最後まで渡す'); assert.equal((await listing).hash, first);
  assert.notEqual(await Hash(), first, '次に調べたときは、新しい画像'); assert.equal(covers.Read(mp3), jpeg('2枚目'));
});
test('設定すると、同じファイルの曲がある全リストへ知らせ、再生中なら再生画面の画像も読み直す', async t => {
  const handlers = new Map(), sent = []; let loads = 0; const covers = new SongCovers(Folder(t)), wav = song('wav'), playlists = [{ id: 'p1', entries: [wav, song('mp3', 2)] }, { id: 'p2', entries: [{ ...wav, id: 'copy' }, { id: 'online', type: 'bilibili' }] }];
  const ctx = { Handle: (name, run) => handlers.set(name, run), Emit: (type, value) => sent.push([type, value]), LoadThumbnail: async () => { loads++; }, songCovers: covers, current: null, store: { data: { playlists }, Entry: (p, e) => playlists.find(x => x.id === p).entries.find(x => x.id === e) } };
  require('../../src/main/ipc-library.cjs')(ctx); const set = handlers.get('library:song-cover');
  assert.deepEqual(set('p1', wav.id, jpeg('1枚目')), { covers: [wav.fileName], before: null }); assert.deepEqual(sent, [['thumbnails', [wav.id, 'copy']]]); assert.equal(loads, 0);
  ctx.current = { entry: { ...wav, id: 'copy' } }; assert.deepEqual(set('p1', wav.id, null), { covers: [], before: jpeg('1枚目') }); assert.equal(loads, 1);
  ctx.current = { entry: playlists[1].entries[1] }; set('p1', wav.id, jpeg('2枚目')); assert.equal(loads, 1, 'ほかの曲を再生中なら読み直さない');
  sent.length = 0; assert.throws(() => set('p2', 'online', jpeg('x')), /音声ファイルの曲だけ/); assert.deepEqual(sent, []);
});
test('自動の画像を取得している間に設定しても、再生画面は、あとから届いた古い画像へ戻らない', async t => {
  const source = fs.readFileSync(path.join(__dirname, '../../src/main.cjs'), 'utf8'), from = source.indexOf('let thumbnailLoads'), to = source.indexOf('function ScheduleAutoDownload'); assert.ok(from > 0 && to > from);
  const covers = new SongCovers(Folder(t)), mp3 = song('mp3'), sent = []; let release;
  const thumbnails = new Thumbnails(null, null, 'ffmpeg-なし', 'media-なし', { own: covers, picker: { Pick: () => new Promise(resolve => { release = resolve; }) }, extract: async () => '古い画像' });
  const context = { thumbnails, current: { entryId: mp3.id, entry: mp3 }, store: { data: { settings: { thumbnailMode: true } } }, generation: 1, offline: null, thumbnail: null, Emit: (_type, value) => sent.push(value.image) };
  vm.createContext(context); vm.runInContext(source.slice(from, to), context);
  const first = context.LoadThumbnail(); await new Promise(setImmediate); covers.Set(mp3, jpeg('選んだ画像')); await context.LoadThumbnail(); release({ use: 'scene', seconds: 1 }); await first;
  assert.equal(sent.at(-1), jpeg('選んだ画像')); assert.equal(sent.includes('古い画像'), false); assert.equal(context.thumbnail.image, jpeg('選んだ画像'));
});
