'use strict';
// v0.7.4 G：お気に入り（シャッフルの重み・保存・つなぎ）。
const { test } = require('node:test');
const { readMain, readApp } = require('../support/source.cjs');
const assert = require('node:assert/strict');
const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
const Ledger = require('../../src/core/playback/play-ledger.cjs');
const App = require('../../src/core/library/library-app.cjs');
const { FavoriteStore, ValidKey } = require('../../src/core/library/favorites.cjs');

const { ShuffleWeights } = require('../../src/core/playback/shuffle-weight.cjs');
test('お気に入りは同じ未再生条件で通常曲の1.1倍、直近に聴いた曲は後回し', () => {
  const [plain, favorite, recent] = ShuffleWeights([{}, { favorite: true }, { favorite: true, playedAt: 100 }]);
  assert.equal(favorite, plain * 1.1);
  assert.ok(recent < plain);
});

test('the shared ledger call applies the favorite boost only to the listed keys (and is unchanged without favorites)', () => {
  const text = JSON.stringify(Ledger.NewLedger('devA'));
  const plain = App.LedgerCounts({ text, keys: ['bili:BV1aaaaaaaaa:p1', 'local:a.mp3'], favorites: [] });
  assert.equal(plain.weights['bili:BV1aaaaaaaaa:p1'], plain.weights['local:a.mp3']);
  const reduced = App.LedgerCounts({ text, keys: ['local:a.mp3'], favorites: ['local:a.mp3'], reduced: ['local:a.mp3'] });
  assert.equal(reduced.weights['local:a.mp3'], plain.weights['local:a.mp3'] * 1.1);
  const boosted = App.LedgerCounts({ text, keys: ['bili:BV1aaaaaaaaa:p1', 'local:a.mp3'], favorites: ['local:a.mp3', 'not-in-keys'] });
  assert.equal(boosted.weights['local:a.mp3'], plain.weights['local:a.mp3'] * 1.1);
  assert.equal(boosted.weights['bili:BV1aaaaaaaaa:p1'], plain.weights['bili:BV1aaaaaaaaa:p1']);
  assert.deepEqual(boosted.counts, plain.counts, '再生回数は、変わらない');
});

test('over many shuffles a favorite comes first a little more often than an ordinary song (and never always)', () => {
  const { Queue } = require('../../src/core/playback/queue.cjs');
  let seed = 12345; const rng = () => { seed = (seed * 1664525 + 1013904223) % 4294967296; return seed / 4294967296; };
  const entries = ['a', 'b', 'c', 'd'].map((id, n) => ({ id, playlistId: 'p', url: `u${n}` }));
  const stats = items => items.map(entry => ({ favorite: entry.id === 'a' }));
  let firsts = 0; const rounds = 20000;
  for (let i = 0; i < rounds; i++) { const queue = new Queue(rng, null, null, stats); if (queue.ShuffleStart('p', entries) === 'a') firsts++; }
  const share = firsts / rounds; // 期待値 1.1 / 4.1 ≒ 0.268
  assert.ok(share > 0.25 && share < 0.29, 'お気に入りの先頭率 ' + share);
});

test('the favorite store keeps keys across a restart, rejects bad keys, and ignores a damaged file', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-fav-')); t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'favorites.json');
  const store = new FavoriteStore(file);
  assert.equal(store.Set('bili:BV1aaaaaaaaa:p1', true), true);
  assert.equal(store.Set('local:song.mp3', true), true);
  assert.deepEqual(new FavoriteStore(file).List().sort(), ['bili:BV1aaaaaaaaa:p1', 'local:song.mp3']);
  assert.equal(store.Set('local:song.mp3', false), false);
  assert.equal(new FavoriteStore(file).Has('local:song.mp3'), false);
  for (const bad of ['', null, 'a b', 'x'.repeat(201), '../etc']) assert.throws(() => store.Set(bad, true), /お気に入りにできません/);
  assert.equal(ValidKey('bili:BV1aaaaaaaaa:p1'), true);
  fs.writeFileSync(file, '{ not json');
  assert.deepEqual(new FavoriteStore(file).List().sort(), ['bili:BV1aaaaaaaaa:p1', 'local:song.mp3'], '本体破損時は直前の.bakから復旧する');
  fs.rmSync(`${file}.bak`, { force: true });
  fs.writeFileSync(file, '{ not json');
  assert.deepEqual(new FavoriteStore(file).List(), []);
  fs.writeFileSync(file, JSON.stringify({ version: 1, keys: ['ok:1', 'bad key', 5, null] })); assert.deepEqual(new FavoriteStore(file).List(), ['ok:1']);
});

test('PC: the shuffle weight uses the favorite rule, the toggle is on the current song and the song menu', () => {
  const read = file => fs.readFileSync(path.join(__dirname, '../..', file), 'utf8');
  const main = readMain();
  assert.match(main, /favorite: !!key && !!favorites\?\.Has\(key\)/);
  assert.match(main, /weightedShuffle === false\) return null/);
  assert.doesNotMatch(readApp(), /shuffleReduced/);
  assert.match(main, /Handle\('library:favorite'/);
  assert.match(main, /favorites\.Set\(key, value === true\)/);
  assert.match(read('src/preloads/ui.cjs'), /favorite: invoke\('library:favorite'\)/);
  assert.match(read('src/ui/index.html'), /id="favorite"/);
  assert.match(readApp(), /お気に入りにする/);
});

test('FavoriteStore.SetMany validates atomically, rolls back on failure, notifies once, and MigrateAliases merges av to BV', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-favmany-'));
  t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'favorites.json');
  const store = new FavoriteStore(file, { now: () => 1000 });
  const events = [];
  store.onChange = info => events.push(info);

  assert.deepEqual(store.SetMany(['bili:BV1aaaaaaaaa:p1', 'bili:BV1bbbbbbbbb:p1', 'local:track.mp3'], true), { fav: true, changed: 3 });
  assert.equal(events.length, 1);
  assert.equal(events[0].syncable, true);
  assert.deepEqual(new FavoriteStore(file).List().sort(), ['bili:BV1aaaaaaaaa:p1', 'bili:BV1bbbbbbbbb:p1', 'local:track.mp3']);

  assert.throws(() => store.SetMany(['bili:BV1ccccccccc:p1', 'invalid key with spaces'], true), /お気に入りにできません/);
  assert.equal(store.Has('bili:BV1ccccccccc:p1'), false);
  assert.equal(new FavoriteStore(file).Has('bili:BV1ccccccccc:p1'), false);
  assert.equal(events.length, 1);

  const origSave = store.Save.bind(store);
  store.Save = () => false;
  assert.throws(() => store.SetMany(['bili:BV1ddddddddd:p1'], true), /保存できませんでした/);
  assert.equal(store.Has('bili:BV1ddddddddd:p1'), false);
  assert.equal(events.length, 1);
  store.Save = origSave;

  store.Set('bili-av:123:p1', true);
  assert.equal(store.MigrateAliases([{ aid: '123', bvid: 'BV1aaaaaaaaa' }]), true);
  assert.equal(store.Has('bili:BV1aaaaaaaaa:p1'), true);
  assert.equal(store.Has('bili-av:123:p1'), false);
});

test('favorites-core and list-views reject prototype pollution keys safely', () => {
  const FavCore = require('../../src/core/library/favorites-core.cjs');
  const { ListViewStore } = require('../../src/core/library/list-views.cjs');
  assert.equal(FavCore.ValidKey('__proto__'), false);
  assert.equal(FavCore.ValidKey('constructor'), false);
  assert.equal(FavCore.ValidKey('prototype'), false);
  const { doc } = FavCore.Clean({ version: 1, states: { ['__proto__']: { fav: true, at: 10 }, constructor: { fav: true, at: 10 }, toString: { fav: true, at: 10 } } });
  assert.equal(Object.getPrototypeOf(doc.states), null);
  assert.deepEqual(doc.keys, ['toString']);
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-lv-proto-'));
  try {
    const lv = new ListViewStore(path.join(dir, 'lv.json'));
    assert.equal(lv.Get('toString'), null);
    assert.throws(() => lv.Set('__proto__', { sort: 'added' }), /正しくありません/);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
