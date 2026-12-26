'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { Index, Page, PAGE_SIZE } = require('../../src/ui/library-search.js');
function Data() {
  const song = (id, title, part = 1) => ({ id, title, type: 'bilibili', videoId: 'av123', part, url: `https://www.bilibili.com/video/av123/?p=${part}` });
  return { settings: {}, rootPlaylistIds: ['a', 'b'], playlists: [
    { id: 'a', name: '親A', childIds: ['shared'], includeInAll: false, entries: [song('a1', 'サクラの曲')] },
    { id: 'b', name: '親B', childIds: ['shared'], entries: [song('b1', 'サクラの曲')] },
    { id: 'shared', name: '共有の子', childIds: ['leaf'], entries: [song('s1', '別名の同じ動画'), song('s2', 'ＡＢＣ１２３', 2)] },
    { id: 'leaf', name: '孫', childIds: [], entries: [{ id: 'local', type: 'local', title: 'ローカルの曲', fileName: 'missing.mp3', missing: true }] }
  ] };
}
test('search includes excluded and collapsed descendants and keeps duplicate media memberships separate', () => {
  const data = Data(), before = structuredClone(data), index = Index(data), result = Page(index, 'av123');
  assert.equal(result.total, 4); assert.deepEqual(result.items.map(r => r.entry.id), ['a1', 's1', 's2', 'b1']);
  assert.deepEqual(result.items.map(r => r.playlistId), ['a', 'shared', 'shared', 'b']);
  assert.equal(result.items[1].pathText, 'ホーム ＞ 親A ＞ 共有の子');
  assert.equal(Page(index, 'ローカル').items[0].entry.missing, true); assert.deepEqual(data, before);
});
test('search normalizes width, case and kana and combines title, membership, URL and part terms', () => {
  const index = Index(Data());
  assert.equal(Page(index, 'abc123 p2').total, 1); assert.equal(Page(index, 'さくら 親B').items[0].entry.id, 'b1');
  assert.equal(Page(index, '孫 ローカル').items[0].entry.id, 'local'); assert.equal(Page(index, 'bilibili.com p2').items[0].entry.id, 's2');
  assert.equal(Page(index, '   ').total, 0); assert.equal(Page(index, '<script>').total, 0);
  const data = Data(); data.settings.playlistSort = 'name'; data.playlists[0].name = 'Zの親'; data.playlists[1].name = 'Aの親';
  assert.equal(Page(Index(data), 'abc123').items[0].pathText, 'ホーム ＞ Zの親 ＞ 共有の子');
});
test('search reaches all 10000 registrations with fixed-size pages and no media deduplication', () => {
  const data = { rootPlaylistIds: ['list'], playlists: [{ id: 'list', name: '大量', childIds: [], entries: Array.from({ length: 10000 }, (_, n) => ({ id: `entry${n}`, type: 'bilibili', title: `検索用${n}`, url: 'https://www.bilibili.com/video/av123/' })) }] };
  const index = Index(data), seen = [];
  for (let page = 0; page < 200; page++) { const result = Page(index, '検索用', page); assert.equal(result.items.length, PAGE_SIZE); assert.equal(result.total, 10000); seen.push(...result.items.map(r => r.entry.id)); }
  assert.equal(new Set(seen).size, 10000); assert.equal(seen.at(-1), 'entry9999');
  assert.equal(Page(index, '検索用', Infinity).page, 0); assert.equal(Page(index, '検索用', 999).page, 199); assert.equal(Page(index, '検索用9999', 199).page, 0);
});
test('search handles 999-level paths, shared graphs and cyclic or disconnected input without route explosion', () => {
  const data = { rootPlaylistIds: ['p0'], playlists: Array.from({ length: 999 }, (_, n) => ({ id: `p${n}`, name: `階層${n}`, childIds: n < 998 ? [`p${n + 1}`] : [], entries: n === 998 ? [{ id: 'last', title: '末端の曲', type: 'bilibili' }] : [] })) };
  const result = Page(Index(data), '末端'); assert.equal(result.total, 1); assert.match(result.items[0].pathText, /階層997 ＞ 階層998$/);
  for (let n = 0; n < 997; n++) data.playlists[n].childIds.push(`p${n + 2}`);
  data.playlists[998].childIds.push('p0'); assert.equal(Index(data).records.length, 1);
});
test('a new snapshot rebuilds membership paths after rename, move and deletion without retaining stale results', () => {
  const data = Data(), oldIndex = Index(data); data.playlists[0].name = '<b>改名</b>'; data.playlists[0].childIds = []; data.playlists[1].name = '移動先';
  const moved = Page(Index(data), 'abc123'); assert.equal(moved.items[0].pathText, 'ホーム ＞ 移動先 ＞ 共有の子');
  assert.equal(Page(oldIndex, '親A').total, 4);
  data.playlists[2].entries = []; assert.equal(Page(Index(data), 'abc123').total, 0);
});
test('App.Search exposes shared search contract, rejects broken JSON, and is wired for iPhone', () => {
  const fs = require('node:fs'), path = require('node:path');
  const App = require('../../src/core/library/library-app.cjs');
  const text = JSON.stringify({ version: 3, playlists: [{ id: 'p1', name: 'お気に入りの歌', childIds: [], entries: [{ id: 'a1', type: 'bilibili', title: 'ＡＢＣのうた', videoId: 'BVa1', url: 'https://www.bilibili.com/video/BVa1', part: 1 }] }], settings: {} });
  const res = App.Search({ text, query: 'abc 歌' });
  assert.deepEqual(res.items.map(i => i.entryId), ['a1']);
  assert.ok(App.Search({ text: '{', query: 'a' }).error);
  const bundle = fs.readFileSync(path.join(__dirname, '../..', 'scripts', 'build-shared-bundle.cjs'), 'utf8');
  const runner = fs.readFileSync(path.join(__dirname, '../..', 'shared', 'runtime', 'fixture-runner.js'), 'utf8');
  assert.match(bundle, /Search: function \(json\)/);
  assert.match(runner, /const Search = json =>/);
});
test('Places lists only songs found in two or more lists, with the same paths as search and the tree', () => {
  const { Places, MediaOf } = require('../../src/ui/library-search.js'), Tree = require('../../src/ui/library-tree.js');
  const data = Data(), song = (id, extra) => ({ id, type: 'bilibili', title: id, url: 'https://www.bilibili.com/video/av9/', ...extra });
  data.playlists[0].entries = [song('x1', { mediaId: 'm1' }), song('x2', { mediaId: 'm1' })];
  data.playlists[1].entries = [{ id: 'l1', type: 'local', title: 'l', fileName: 'a.mp3' }];
  data.playlists[2].entries = [song('x3', { mediaId: 'm1', url: 'https://www.bilibili.com/video/BV1xx411c7mD/' }), song('once')];
  data.playlists[3].entries = [{ id: 'l2', type: 'local', title: 'l', fileName: 'a.mp3' }];
  const before = structuredClone(data), places = Places(data);
  assert.deepEqual([...places.keys()].sort(), ['local:a.mp3', 'm1']);
  assert.deepEqual(places.get('m1').map(p => p.playlistId), ['a', 'shared']);
  const shared = places.get('m1')[1];
  assert.equal(shared.pathText, Index(data).records.find(r => r.entry.id === 'x3').pathText);
  assert.equal(shared.pathText, ['ホーム', ...Tree.Path(data, 'shared').map(p => p.name)].join(' ＞ '));
  assert.equal(MediaOf(data.playlists[0].entries[0]), 'm1');
  assert.deepEqual(data, before);
});
test('App.SongPlaces returns one list worth of places and is wired for iPhone', () => {
  const fs = require('node:fs'), path = require('node:path');
  const App = require('../../src/core/library/library-app.cjs');
  const entry = id => ({ id, type: 'bilibili', title: id, url: 'https://www.bilibili.com/video/av5/' });
  const text = JSON.stringify({ version: 3, rootPlaylistIds: ['p1'], playlists: [{ id: 'p1', name: '親', childIds: ['p2'], entries: [entry('a'), { ...entry('solo'), url: 'https://www.bilibili.com/video/av6/' }] }, { id: 'p2', name: '子', childIds: [], entries: [entry('b')] }], settings: {} });
  const result = App.SongPlaces({ text, playlistId: 'p1' });
  assert.deepEqual(Object.keys(result.entries), ['a']);
  assert.deepEqual(result.entries.a[1], { playlistId: 'p2', entryId: 'b', path: 'ホーム ＞ 親 ＞ 子', chain: ['p1', 'p2'] });
  assert.ok(App.SongPlaces({ text: '{', playlistId: 'p1' }).error);
  const read = (...parts) => fs.readFileSync(path.join(__dirname, '../..', ...parts), 'utf8');
  assert.match(read('scripts', 'build-shared-bundle.cjs'), /SongPlaces: function \(json\)/);
  assert.match(read('shared', 'runtime', 'fixture-runner.js'), /const SongPlaces = json =>/);
});
test('App.ListSearch follows the PC list search: collapsed descendants, list names, hidden non-matching lists', () => {
  const App = require('../../src/core/library/library-app.cjs'), Tree = require('../../src/ui/library-tree.js');
  const song = (id, title, extra) => ({ id, type: 'bilibili', title, url: `https://www.bilibili.com/video/${id}/`, ...extra });
  const data = { version: 3, rootPlaylistIds: ['top'], settings: { playlistSort: 'name' }, playlists: [
    { id: 'top', name: '全曲', childIds: ['z', 'a', 'named', 'none'], entries: [song('t1', 'ホシゾラ'), song('t2', '別の曲'), song('t3', '星空 ほしぞら', { part: 2 })] },
    { id: 'z', name: 'Z', childIds: ['deep', 'shared'], entries: [song('z1', '朝')] }, { id: 'a', name: 'A', childIds: ['shared'], entries: [] },
    { id: 'named', name: 'ほしぞら集', childIds: [], entries: [song('n1', '夜')] }, { id: 'none', name: '対象外', childIds: [], entries: [song('x1', '昼')] },
    { id: 'deep', name: '孫', childIds: [], entries: [song('d1', '昼'), song('d2', 'ﾎｼｿﾞﾗの歌')] }, { id: 'shared', name: '共有', childIds: [], entries: [song('s1', 'ほしぞら共有')] }
  ] };
  const text = JSON.stringify(data), run = options => App.ListSearch({ text, playlistId: 'top', query: 'ほしぞら', ...options }).rows, short = rows => rows.map(r => r.list || r.entry);
  const rows = run();
  // PC版の「リスト内を検索」（library-tree.js の Rows。並べ替えなし）と、行・順番・深さが同じ
  const pc = Tree.Rows({ ...data, settings: {} }, 'top', new Set(), 'ほしぞら');
  assert.deepEqual(rows.map(r => [r.list || r.entry, r.owner || null, r.depth]), pc.map(r => [r.playlist?.id || r.entry.id, r.entry?.playlistId || null, r.depth]));
  assert.deepEqual(short(rows), ['z', 'deep', 'd2', 'shared', 's1', 'a', 'shared', 's1', 'named', 't1', 't3']);
  assert.deepEqual(rows[1], { key: 'top/z/deep', depth: 1, list: 'deep', chain: ['top', 'z', 'deep'] });
  assert.deepEqual(rows[2], { key: 'd2', depth: 2, entry: 'd2', owner: 'deep', number: 2 });
  assert.equal(new Set(rows.map(r => r.key)).size, rows.length); // 共有の子は2回出るが、行の印は重ならない
  // 画面の子リストの順・絞り込みと、曲の並べ替え・絞り込みに合わせる。このリストの子でないIDは無視する
  assert.deepEqual(short(run({ children: { top: ['a', 'z', 'other'] } })), ['a', 'shared', 's1', 'z', 'deep', 'd2', 'shared', 's1', 't1', 't3']);
  assert.deepEqual(short(run({ ids: ['t3', 's1', 't1'], children: { top: ['a'] } })), ['a', 'shared', 's1', 't3', 't1']);
  assert.deepEqual(short(run({ children: { z: ['shared', 'deep'] } })).slice(0, 5), ['z', 'shared', 's1', 'deep', 'd2']); // 孫から先の順も指定できる
  // 空白区切りのAND・パート番号・URL
  assert.deepEqual(short(run({ query: '　歌 ほしぞら ' })), ['z', 'deep', 'd2']); assert.deepEqual(short(run({ query: 'ホシゾラ P2' })), ['t3']); assert.deepEqual(short(run({ query: 'video/x1' })), ['none', 'x1']);
  assert.deepEqual(run({ query: ' 　' }), []); assert.deepEqual(run({ query: '見つからない' }), []); assert.deepEqual(run({ playlistId: 'missing' }), []);
  assert.ok(App.ListSearch({ text: '{', query: 'a' }).error); assert.equal(JSON.stringify(data), text);
});
test('App.SongPlaces covers collapsed descendants only when asked', () => {
  const App = require('../../src/core/library/library-app.cjs'), entry = (id, video) => ({ id, type: 'bilibili', title: id, url: `https://www.bilibili.com/video/${video}/` });
  const text = JSON.stringify({ version: 3, rootPlaylistIds: ['p1', 'p3'], playlists: [{ id: 'p1', name: '親', childIds: ['p2'], entries: [entry('solo', 'av6')] }, { id: 'p2', name: '子', childIds: [], entries: [entry('b', 'av5')] }, { id: 'p3', name: '別', childIds: [], entries: [entry('c', 'av5')] }], settings: {} });
  assert.deepEqual(App.SongPlaces({ text, playlistId: 'p1' }).entries, {});
  assert.deepEqual(App.SongPlaces({ text, playlistId: 'p1', includeChildren: true }).entries.b.map(p => p.playlistId), ['p2', 'p3']);
});
