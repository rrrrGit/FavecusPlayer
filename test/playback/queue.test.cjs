'use strict';
// 再生キュー・シャッフル・重み・並べ替え・ジャンプ・割り込み再生・IPC配線の統合テスト。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { Queue } = require('../../src/core/playback/queue.cjs');
const App = require('../../src/core/library/library-app.cjs');
const Ledger = require('../../src/core/playback/play-ledger.cjs');
const { Store } = require('../../src/core/library/store.cjs');
const { readMain, readApp } = require('../support/source.cjs');

const read = file => fs.readFileSync(path.join(__dirname, '../..', file), 'utf8');
const Entries = ids => ids.split('').map(id => ({ id }));
const E = id => ({ id, playlistId: 'p', title: id });
function RNG(seed = 17) {
  return () => {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    return seed / 4294967296;
  };
}
function started(ids = ['a', 'b', 'c', 'd'], current = 'a') {
  const queue = new Queue(null, () => 1, () => 0);
  queue.Start('p', ids.map(E), current, false);
  return queue;
}

const mkId = (kind, n) => `0000000${kind}-0000-4000-8000-${String(n).padStart(12, '0')}`;
const mkEntry = n => ({
  id: mkId(2, n),
  mediaId: mkId(3, n),
  type: 'bilibili',
  title: `曲${n}`,
  addedAt: '2026-11-14T00:00:00.000Z',
  url: `https://www.bilibili.com/video/BV1${String(n).padStart(9, 'a')}/`,
});
const sixEntries = [1, 2, 3, 4, 5, 6].map(mkEntry);
const sixScope = mkId(1, 1);
const sixLibraryText = JSON.stringify({
  version: 3,
  identityVersion: 2,
  videoAliases: [],
  activePlaylistId: sixScope,
  rootPlaylistIds: [sixScope],
  playlists: [{ id: sixScope, name: 'リスト', icon: '', entries: sixEntries, childIds: [], createdAt: '2026-11-14T00:00:00.000Z', lastAddedAt: '', includeInAll: true }],
});
const sixPlayable = sixEntries.map(e => e.id);
const fiveEntries = sixEntries.slice(0, 5);
const fivePlayable = fiveEntries.map(e => e.id);
const fiveLibraryText = JSON.stringify({
  version: 3,
  identityVersion: 2,
  videoAliases: [],
  activePlaylistId: sixScope,
  rootPlaylistIds: [sixScope],
  playlists: [{ id: sixScope, name: 'リスト', icon: '', entries: fiveEntries, childIds: [], createdAt: '2026-11-14T00:00:00.000Z', lastAddedAt: '', includeInAll: true }],
});

test('shuffle traversal preserves played history on edits, excludes last anchor per repeat round, and retraces prev/next', () => {
  const q1 = new Queue(RNG());
  q1.Start('p', Entries('abcdef'), 'c', true);
  const first = q1.ids.slice();
  assert.equal(first[0], 'c');
  const played = [first[0], q1.Move(1, 'off')];
  q1.Sync('p', Entries('fedcbag'), played.at(-1), true);
  assert.deepEqual(q1.ids.slice(0, 2), played);
  assert.equal(q1.ids.length, 7);
  let next;
  while ((next = q1.Move(1, 'off')) !== null) {
    assert.ok(!played.includes(next));
    played.push(next);
  }
  assert.equal(new Set(played).size, 7);
  assert.deepEqual([...played].sort(), 'abcdefg'.split(''));

  const q2 = new Queue(RNG(2));
  q2.Start('p', Entries('abcd'), 'a', true);
  const rounds = [q2.ids.slice()];
  for (let i = 1; i < 4; i++) q2.Move(1, 'all');
  let previousLast = rounds[0].at(-1);
  for (let round = 0; round < 30; round++) {
    const head = q2.Move(1, 'all');
    assert.notEqual(head, previousLast);
    const order = [head, q2.Move(1, 'all'), q2.Move(1, 'all')];
    assert.equal(new Set(order).size, 3);
    assert.ok(!order.includes(previousLast));
    assert.deepEqual([...order].sort(), 'abcd'.split('').filter(x => x !== previousLast));
    previousLast = order.at(-1);
    rounds.push(order);
  }
  assert.ok(q2.cycles.length <= 3);
  assert.ok(rounds.slice(2).some(order => order.includes(rounds[0].at(-1))));

  const q3 = new Queue(RNG(9));
  q3.Start('p', Entries('abc'), 'a', true);
  q3.Move(1, 'all');
  const anchor = q3.Move(1, 'all');
  const firstNew = q3.Move(1, 'all');
  const remaining = q3.ids.slice();
  q3.Sync('p', Entries('dcba'), firstNew, true);
  assert.ok(!q3.ids.includes(anchor));
  assert.ok(q3.ids.includes('d'));
  assert.equal(q3.Move(-1, 'all'), anchor);
  assert.equal(q3.Move(1, 'all'), firstNew);
  assert.deepEqual(q3.ids.filter(id => id !== 'd'), remaining);
});

test('explicit shuffle redraws first row; normal order, repeat-one, single-entry, and empty playlists stay well-defined', () => {
  const q = new Queue(RNG());
  const starts = new Set();
  for (let i = 0; i < 50; i++) {
    const first = q.ShuffleStart('p', Entries('abcde'));
    starts.add(first);
    assert.equal(q.index, 0);
    assert.equal(q.cycles.length, 1);
    assert.deepEqual([...q.ids].sort(), 'abcde'.split(''));
    assert.equal(q.cycles[0].seen.size, 1);
    q.Move(1, 'all');
  }
  assert.equal(starts.size, 5);

  q.Start('p', Entries('abc'), 'b', false);
  assert.equal(q.Move(1, 'one', true), 'b');
  assert.equal(q.Move(1, 'off'), 'c');
  assert.equal(q.Move(1, 'all'), 'a');
  q.ShuffleStart('p', Entries('a'));
  for (let i = 0; i < 8; i++) assert.equal(q.Move(1, 'all'), 'a');
  q.Sync('p', [], 'a', true);
  assert.equal(q.Move(1, 'all'), null);
  assert.equal(q.ShuffleStart('p', []), null);
  q.Start('p', Entries('abcde'), 'a', true);
  const current = q.Move(1, 'off');
  const edited = q.ids.filter(id => id === 'a' || id === current).map(id => ({ id }));
  q.Sync('p', edited, current, true);
  assert.equal(q.Move(1, 'off'), null);
});

test('next-track previews are stable across reads and update cleanly after edits at round boundaries', () => {
  const q = new Queue(RNG(6));
  q.ShuffleStart('p', Entries('abcde'));
  for (let n = 0; n < 80; n++) {
    const current = q.ids[q.index];
    const seen = [...q.cycles[q.cycleIndex].seen];
    const peek = q.Peek('all');
    for (let i = 0; i < 10; i++) assert.equal(q.Peek('all'), peek);
    assert.equal(q.ids[q.index], current);
    assert.deepEqual([...q.cycles[q.cycleIndex].seen], seen);
    const copy = q.Clone();
    assert.equal(copy.Move(1, 'all'), peek);
    assert.equal(q.Move(1, 'all'), peek);
  }
  assert.equal(q.Peek('one'), q.ids[q.index]);

  const q2 = new Queue(RNG(4));
  q2.Start('p', Entries('abc'), 'a', true);
  q2.Move(1, 'all');
  const oldLast = q2.Move(1, 'all');
  q2.Peek('all');
  q2.Sync('p', Entries('abcd'), oldLast, true);
  assert.equal(q2.Peek('all'), 'd');
  assert.equal(q2.Move(1, 'all'), 'd');
  const next = q2.Peek('all');
  assert.notEqual(next, 'd');
  assert.equal(q2.Move(1, 'all'), next);
  assert.ok(!q2.ids.includes('d'));
  assert.equal(q2.ids.length, 3);
  const normal = new Queue();
  normal.Start('x', Entries('ab'), 'b', false);
  assert.equal(normal.Peek('off'), null);
  assert.equal(normal.Peek('all'), 'a');
});

test('reordering and jumping work on a cloned queue and leave the original untouched when refused', () => {
  const queue = started();
  const copy = queue.Clone();
  assert.equal(copy.Reorder(0, 2), true);
  assert.deepEqual(copy.Upcoming(), ['c', 'd', 'b']);
  assert.deepEqual(queue.Upcoming(), ['b', 'c', 'd'], '元のキューは変わらない');
  assert.equal(queue.Clone().Reorder(0, 9), false);
  const jump = queue.Clone();
  assert.equal(jump.JumpTo('d'), 'd');
  assert.equal(jump.JumpTo('a'), null, '再生済みの曲へは移らない');
});

test('PlayNext and AddToEnd arrange upcoming songs, move played songs, survive cross-playlist Sync, and preserve clones', () => {
  const queue = started();
  assert.equal(queue.PlayNext(E('d')), true);
  assert.deepEqual(queue.Upcoming(), ['d', 'b', 'c']);
  assert.equal(queue.AddToEnd(E('b')), true);
  assert.deepEqual(queue.Upcoming(), ['d', 'c', 'b']);
  assert.equal(queue.PlayNext(E('a')), false, '再生中の曲は動かさない');
  assert.equal(queue.PlayNext({}), false);
  assert.equal(queue.Move(1, 'off'), 'd');

  const played = started(['a', 'b', 'c', 'd'], 'c');
  assert.equal(played.PlayNext(E('a')), true);
  assert.equal(played.ids[played.index], 'c');
  assert.deepEqual(played.Upcoming(), ['a', 'd']);

  const cross = started();
  assert.equal(cross.PlayNext({ id: 'x', playlistId: 'other', title: 'x' }), true);
  assert.deepEqual(cross.Upcoming(), ['x', 'b', 'c', 'd']);
  cross.Sync('p', ['a', 'b', 'c', 'd'].map(E), 'a', false);
  assert.ok(cross.Upcoming().includes('x'));
  assert.equal(cross.ids[cross.index], 'a');
  assert.equal(cross.Move(1, 'off'), 'x');
  cross.Sync('p', ['a', 'b', 'c', 'd'].map(E), 'x', false);
  assert.equal(cross.ids[cross.index], 'x');

  assert.equal(typeof App.QueueInsert, 'function');
  const orig = started();
  const copy = orig.Clone();
  copy.PlayNext(E('c'));
  assert.deepEqual(orig.Upcoming(), ['b', 'c', 'd']);
  assert.deepEqual(copy.Upcoming(), ['c', 'b', 'd']);

  // シャッフル＋全曲リピートで次サイクルを先取り確定した後、Reorder / Insert で末尾曲が変わったら次サイクルを引き直して連続再生を防ぐ
  const shuf = new Queue(null, null, () => 0);
  shuf.Start('p', ['a', 'b', 'c'].map(E), 'a', true);
  while (shuf.Upcoming().length) shuf.Move(1, 'all');
  const firstNext = shuf.Peek('all');
  assert.ok(firstNext && firstNext !== shuf.ids.at(-1));
  shuf.Start('p', ['a', 'b', 'c'].map(E), 'a', true);
  shuf.PrepareNextCycle();
  const oldTail = shuf.ids.at(-1);
  shuf.cycles[shuf.cycleIndex + 1] = { ids: [shuf.ids[1], oldTail], seen: new Set([oldTail]), anchor: oldTail };
  assert.equal(shuf.Reorder(0, 1), true);
  assert.equal(shuf.cycles.length, 1, 'Reorder で末尾曲が変わったら先取り次サイクルを破棄する');
  shuf.PrepareNextCycle();
  const tail2 = shuf.ids.at(-1);
  shuf.cycles[shuf.cycleIndex + 1] = { ids: ['x', tail2], seen: new Set([tail2]), anchor: tail2 };
  assert.equal(shuf.AddToEnd(E('x')), true);
  assert.equal(shuf.cycles.length, 1, 'AddToEnd で末尾曲が変わったら先取り次サイクルを破棄する');
});

test('queue controls (reorder, jump, insert) are wired from UI through preload and IPC to shared Queue', () => {
  const main = readMain();
  const preload = read('src/preloads/ui.cjs');
  const app = readApp();
  assert.match(preload, /queueReorder: invoke\('queue:reorder'\)/);
  assert.match(preload, /queueJump: invoke\('queue:jump'\)/);
  assert.match(preload, /queueInsert: invoke\('queue:insert'\)/);
  assert.match(main, /Handle\('queue:reorder'/);
  assert.match(main, /Handle\('queue:jump'/);
  assert.match(main, /Handle\('queue:insert'/);
  assert.match(main, /next\.Reorder\(/);
  assert.match(main, /next\.JumpTo\(/);
  assert.match(main, /AddToEnd\(/);
  assert.match(main, /PlayNext\(/);
  assert.match(main, /nextQueue\.catalog\.get\(id\)/);
  assert.match(app, /api\.queueReorder\(/);
  assert.match(app, /api\.queueRemove\(/);
  assert.match(app, /api\.queueClear\(/);
  assert.match(app, /api\.queueJump\(/);
  assert.match(app, /api\.queueInsert\(/);
  assert.match(preload, /queueRemove: invoke\('queue:remove'\)/);
  assert.match(preload, /queueClear: invoke\('queue:clear'\)/);
  assert.match(main, /Handle\('queue:remove'/);
  assert.match(main, /Handle\('queue:clear'/);
});

test('RemoveUpcoming and ClearUpcoming remove queued tracks without disturbing current playback and survive Sync', () => {
  const queue = started(['a', 'b', 'c', 'd'], 'a');
  const copy = queue.Clone();
  assert.equal(copy.RemoveUpcoming(1), true);
  assert.deepEqual(copy.Upcoming(), ['b', 'd']);
  assert.deepEqual(queue.Upcoming(), ['b', 'c', 'd'], 'クローン元のキューは不変');
  assert.equal(copy.RemoveUpcoming(-1), false);
  assert.equal(copy.RemoveUpcoming(9), false);

  // Sync でライブラリ同期しても手動で外した曲 c は復活せず、PlayNext で明示追加すれば再投入できる
  copy.Sync('p', ['a', 'b', 'c', 'd'].map(E), 'a', false);
  assert.deepEqual(copy.Upcoming(), ['b', 'd']);
  assert.equal(copy.PlayNext(E('c')), true);
  assert.deepEqual(copy.Upcoming(), ['c', 'b', 'd']);

  // ClearUpcoming は再生中の曲だけ残し、Sync しても復活せず repeat=off で終了する
  assert.equal(copy.ClearUpcoming(), true);
  assert.deepEqual(copy.Upcoming(), []);
  assert.equal(copy.ids[copy.index], 'a');
  assert.equal(copy.Move(1, 'off'), null);
  assert.deepEqual(copy.Timeline('all').upcoming, [], 'クリア後は repeat=all でも次周プレビューが復活しない');
  copy.Sync('p', ['a', 'b', 'c', 'd'].map(E), 'a', false);
  assert.deepEqual(copy.Upcoming(), []);
  assert.equal(copy.ids[copy.index], 'a');
  // クリア後に新しく「次に再生」で足せば、その曲だけ予定に入る
  assert.equal(copy.AddToEnd(E('d')), true);
  assert.deepEqual(copy.Upcoming(), ['d']);
  assert.equal(copy.ClearUpcoming(), true);
  assert.equal(copy.ClearUpcoming(), false, 'すでに空なら false');
  assert.equal(typeof App.QueueRemove, 'function');
  assert.equal(typeof App.QueueClear, 'function');
});

test('library-app QueueStart/QueueSync/QueuePeek guard failed starts and report stopped only when current disappears', () => {
  const pid = mkId(1, 1);
  const eid = n => mkId(2, n);
  const local = n => ({ id: eid(n), mediaId: mkId(3, n), type: 'local', title: `曲${n}`, addedAt: '', fileName: `${mkId(4, n)}.mp3` });
  const text = JSON.stringify({
    version: 3, identityVersion: 2, videoAliases: [], activePlaylistId: pid, rootPlaylistIds: [pid],
    playlists: [{ id: pid, name: 'L', icon: '', entries: [local(1), local(2), local(3)], childIds: [], createdAt: '', lastAddedAt: '', includeInAll: true }],
  });
  const playable = [eid(1), eid(2), eid(3)];
  assert.equal(App.QueueStart({ text, scope: pid, entryId: eid(1), shuffle: false, playable }).id, eid(1));
  assert.equal(App.QueueStart({ text, scope: pid, entryId: eid(2), shuffle: false, playable: [eid(1), eid(3)] }).id, null);
  assert.equal(App.QueueMove({ direction: 1, repeat: 'off' }).id, eid(2));

  App.QueueStart({ text, scope: pid, entryId: eid(2), shuffle: false, playable });
  assert.equal(App.QueueSync({ text, scope: pid, entryId: eid(2), shuffle: false, playable, ownScope: pid }).stopped, false);
  assert.equal(App.QueueSync({ text, scope: pid, entryId: eid(2), shuffle: false, playable: [eid(1), eid(3)], ownScope: pid }).stopped, true);
  assert.equal(App.QueueMove({ direction: 1, repeat: 'off' }).id, null);
  assert.doesNotThrow(() => App.QueuePeek(undefined));
});

test('library-app QueueList, QueueReorder, and QueueJump preserve custom order across Sync and shuffle mode', () => {
  const ids = n => fiveEntries[n - 1].id;
  const start = (extra = {}) => App.QueueStart({ text: fiveLibraryText, scope: sixScope, entryId: ids(1), shuffle: false, playable: fivePlayable, ...extra });

  start();
  assert.equal(App.QueueList().current, ids(1));
  assert.deepEqual(App.QueueList().upcoming, [ids(2), ids(3), ids(4), ids(5)]);

  assert.equal(App.QueueReorder({ from: 3, to: 0 }).ok, true);
  assert.deepEqual(App.QueueList().upcoming, [ids(5), ids(2), ids(3), ids(4)]);
  assert.equal(App.QueueMove({ direction: 1, repeat: 'off' }).id, ids(5));
  assert.equal(App.QueueReorder({ from: 9, to: 0 }).ok, false);
  assert.equal(App.QueueReorder({ from: 0, to: -1 }).ok, false);
  assert.deepEqual(App.QueueList().upcoming, [ids(2), ids(3), ids(4)]);

  start();
  App.QueueReorder({ from: 2, to: 0 });
  const sync = { text: fiveLibraryText, scope: sixScope, entryId: ids(1), ownScope: sixScope, shuffle: false, playable: fivePlayable };
  assert.equal(App.QueueMove({ direction: 1, repeat: 'off', sync }).id, ids(4));
  assert.deepEqual(App.QueueList().upcoming, [ids(2), ids(3), ids(5)]);

  start();
  const jumped = App.QueueJump({ id: ids(4) });
  assert.equal(jumped.id, ids(4));
  assert.equal(jumped.playlistId, sixScope);
  assert.equal(App.QueueList().current, ids(4));
  assert.deepEqual(App.QueueList().upcoming, [ids(5)]);
  assert.equal(App.QueueJump({ id: ids(2) }).id, null);

  start({ shuffle: true, seed: 7 });
  const before = App.QueueList().upcoming;
  assert.equal(App.QueueReorder({ from: 0, to: before.length - 1 }).ok, true);
  const after = App.QueueList().upcoming;
  assert.deepEqual([...after].sort(), [...before].sort());
  assert.equal(after.at(-1), before[0]);
});

test('weighted shuffle favors rarely played songs, falls back to 1 for unknown weights, and covers every song once', () => {
  function firstCounts(weights, rounds = 400) {
    const firsts = new Map();
    for (let seed = 1; seed <= rounds; seed++) {
      const result = App.QueueStart({ text: sixLibraryText, scope: '*', entryId: sixEntries[5].id, shuffle: true, playable: sixPlayable, weights, seed });
      const next = App.QueueMove({ direction: 1, repeat: 'off', automatic: false });
      assert.ok(result.id && next.id);
      firsts.set(next.id, (firsts.get(next.id) || 0) + 1);
    }
    return firsts;
  }
  const uniform = firstCounts(undefined);
  for (const e of sixEntries.slice(0, 5)) assert.ok((uniform.get(e.id) || 0) > 40);
  const weights = {};
  for (const e of sixEntries) weights[e.id] = e.id === sixEntries[0].id ? 0.02 : 1;
  const weighted = firstCounts(weights);
  assert.ok((weighted.get(sixEntries[0].id) || 0) < (uniform.get(sixEntries[0].id) || 0) / 3);

  App.QueueStart({ text: sixLibraryText, scope: '*', entryId: sixEntries[0].id, shuffle: true, playable: sixPlayable, weights: { [sixEntries[1].id]: 0.01 }, seed: 3 });
  const seen = new Set([sixEntries[0].id]);
  for (let i = 0; i < 5; i++) seen.add(App.QueueMove({ direction: 1, repeat: 'off', automatic: false }).id);
  assert.equal(seen.size, 6);
});

test('randomStart picks every song across seeds, respects weights, and leaves explicit entryId unchanged', () => {
  const firsts = new Map();
  for (let seed = 1; seed <= 300; seed++) {
    const result = App.QueueStart({ text: sixLibraryText, scope: sixScope, shuffle: true, randomStart: true, playable: sixPlayable, seed });
    assert.ok(result.id && result.playlistId);
    firsts.set(result.id, (firsts.get(result.id) || 0) + 1);
  }
  for (const e of sixEntries) assert.ok((firsts.get(e.id) || 0) > 20);

  const first = App.QueueStart({ text: sixLibraryText, scope: sixScope, shuffle: true, randomStart: true, playable: sixPlayable, seed: 5 });
  const seen = new Set([first.id]);
  for (let i = 0; i < 5; i++) seen.add(App.QueueMove({ direction: 1, repeat: 'off', automatic: false }).id);
  assert.equal(seen.size, 6);

  const weights = {};
  for (const e of sixEntries) weights[e.id] = e.id === sixEntries[0].id ? 0.02 : 1;
  let heavy = 0;
  for (let seed = 1; seed <= 300; seed++) {
    if (App.QueueStart({ text: sixLibraryText, scope: sixScope, shuffle: true, randomStart: true, playable: sixPlayable, weights, seed }).id === sixEntries[0].id) heavy++;
  }
  assert.ok(heavy < 15);

  assert.equal(App.QueueStart({ text: sixLibraryText, scope: sixScope, entryId: sixEntries[2].id, shuffle: true, playable: sixPlayable, seed: 1 }).id, sixEntries[2].id);
});

test('library-app QueueSync updates weights when provided and clears on null', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-qsync-w-'));
  try {
    const store = new Store(dir);
    const pid = store.data.activePlaylistId;
    store.Apply({ type: 'add', playlistId: pid, urls: 'av1\nav2\nav3\nav4' });
    const entries = store.data.playlists[0].entries;
    const text = JSON.stringify(store.Snapshot());
    const playable = entries.map(e => e.id);

    const start = App.QueueStart({ text, scope: pid, entryId: entries[0].id, shuffle: false, playable, seed: 42 });
    assert.equal(start.id, entries[0].id);

    const favTarget = entries[3].id;
    const weights = { [entries[1].id]: 0.001, [entries[2].id]: 0.001, [favTarget]: 10000 };
    const synced = App.QueueSync({ text, scope: pid, entryId: entries[0].id, ownScope: pid, shuffle: true, playable, weights });
    assert.equal(synced.stopped, false);
    assert.equal(App.QueueList().upcoming[0], favTarget);

    const cleared = App.QueueSync({ text, scope: pid, entryId: entries[0].id, ownScope: pid, shuffle: false, playable, weights: null });
    assert.equal(cleared.stopped, false);
    assert.deepEqual(App.QueueList().upcoming, [entries[1].id, entries[2].id, entries[3].id]);

    let sawNonFavFirst = false;
    for (let i = 0; i < 20; i++) {
      App.QueueSync({ text, scope: pid, entryId: entries[0].id, ownScope: pid, shuffle: false, playable });
      App.QueueSync({ text, scope: pid, entryId: entries[0].id, ownScope: pid, shuffle: true, playable });
      if (App.QueueList().upcoming[0] !== favTarget) { sawNonFavFirst = true; break; }
    }
    assert.equal(sawNonFavFirst, true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});

test('Queue shuffle + repeat all with empty available and remaining extra entries falls back cleanly', () => {
  const q = new Queue();
  q.Start('p1', [{ id: 'a' }, { id: 'b' }], 'a', false);
  q.Insert({ id: 'x', playlistId: 'p2', title: 'X' }, 'next');
  q.Move(1, 'all', false);
  assert.equal(q.ids[q.index], 'x');
  q.Sync('p1', [], 'x', true);
  const peeked = q.Peek('all', true);
  assert.equal(peeked, 'x');
  const moved = q.Move(1, 'all', false);
  assert.equal(moved, 'x');
});

test('QueueList exposes played history and QueueJumpHistory jumps back while restoring upcoming order', () => {
  const ids = n => fiveEntries[n - 1].id;
  assert.equal(App.QueueStart({ text: fiveLibraryText, scope: sixScope, entryId: ids(1), shuffle: false, playable: fivePlayable }).id, ids(1));
  assert.deepEqual(App.QueueList().history, []);

  assert.equal(App.QueueMove({ direction: 1, repeat: 'off' }).id, ids(2));
  assert.equal(App.QueueMove({ direction: 1, repeat: 'off' }).id, ids(3));
  assert.deepEqual(App.QueueList().history, [ids(1), ids(2)]);
  assert.equal(App.QueueList().current, ids(3));
  assert.deepEqual(App.QueueList().upcoming, [ids(4), ids(5)]);

  // 再生済み履歴から1曲目へさかのぼると、2曲目以降が upcoming として復元される
  const back = App.QueueJumpHistory({ id: ids(1) });
  assert.equal(back.id, ids(1));
  assert.equal(back.playlistId, sixScope);
  assert.equal(App.QueueList().current, ids(1));
  assert.deepEqual(App.QueueList().upcoming, [ids(2), ids(3), ids(4), ids(5)]);
  assert.deepEqual(App.QueueList().history, [ids(1), ids(2), ids(3)]);
  // 未再生の曲IDにはさかのぼれない
  assert.equal(App.QueueJumpHistory({ id: ids(5) }).id, null);
});

test('同じ乱数で対象曲だけの一括計算とiPhoneの再生キューが一致し、OFFは従来の順番を維持', () => {
  const { ShuffleWeights } = require('../../src/core/playback/shuffle-weight.cjs');
  const keys = App.MediaKeys({ entries: sixEntries }).keys;
  const playable = sixPlayable.slice(0, 4);
  const ledger = Ledger.NewLedger('devA');
  Ledger.Increment(ledger, keys[1], 1700000000000);
  const history = { lastPlayed: { [keys[1]]: 5, [keys[2]]: 4, [keys[4]]: 8 }, skippedAt: { [keys[0]]: 9 } };
  const shuffleData = { ledger: JSON.stringify(ledger), history: JSON.stringify(history), favorites: [keys[2], keys[5]] };
  const values = ShuffleWeights([{ playedAt: 9 }, { count: 1, playedAt: 5 }, { favorite: true, playedAt: 4 }, {}]);
  const weights = Object.fromEntries(playable.map((id, i) => [id, values[i]]));
  for (let seed = 1; seed <= 90; seed++) {
    const spec = { text: sixLibraryText, scope: sixScope, playable, shuffle: true, seed, randomStart: seed % 2 === 0, entryId: playable[0] };
    const run = extra => {
      const first = App.QueueStart({ ...spec, ...extra });
      assert.ok(first.id);
      return [first.id, ...App.QueueList().upcoming];
    };
    assert.deepEqual(run({ shuffleData }), run({ weights }));
    assert.deepEqual(run({ shuffleData: null }), run({}));
  }
});

test('確定済みの予定を維持し、新しい候補を加えた時だけ範囲全体で再計算する', () => {
  const pools = [];
  const q = new Queue(() => 0.6, null, null, entries => {
    pools.push(entries.map(e => e.id));
    return entries.map(() => ({}));
  });
  q.Start(sixScope, sixEntries.slice(0, 4), sixPlayable[0], true);
  const before = q.Upcoming();
  q.Sync(sixScope, sixEntries.slice(0, 4), sixPlayable[0], true);
  assert.deepEqual(q.Upcoming(), before);
  q.Sync(sixScope, sixEntries, sixPlayable[0], true);
  assert.deepEqual(pools, [sixPlayable.slice(0, 4), sixPlayable]);
  assert.deepEqual(q.Upcoming().filter(id => before.includes(id)), before);
});

test('QueueSyncはshuffleData省略時に直前の統計を維持し、nullで均等抽選へ戻す', () => {
  const keys = App.MediaKeys({ entries: sixEntries }).keys;
  const ledger = Ledger.NewLedger('devA');
  for (let i = 0; i < 40; i++) Ledger.Increment(ledger, keys[1], 1700000000000 + i * 1000);
  const shuffleData = {
    ledger: JSON.stringify(ledger),
    history: JSON.stringify({ lastPlayed: { [keys[1]]: 1700000099000 } }),
    favorites: [keys[2]]
  };
  const run = withOmission => {
    App.QueueStart({ text: sixLibraryText, scope: sixScope, entryId: sixPlayable[0], shuffle: false, playable: sixPlayable, seed: 77, shuffleData });
    const sync = { text: sixLibraryText, scope: sixScope, entryId: sixPlayable[0], ownScope: sixScope, shuffle: true, playable: sixPlayable };
    if (!withOmission) sync.shuffleData = shuffleData;
    assert.equal(App.QueueSync(sync).stopped, false);
    return App.QueueList().upcoming;
  };
  assert.deepEqual(run(true), run(false));

  // shuffleData: null で重み付けを解除できる
  App.QueueStart({ text: sixLibraryText, scope: sixScope, entryId: sixPlayable[0], shuffle: false, playable: sixPlayable, seed: 77, shuffleData });
  assert.equal(App.QueueSync({ text: sixLibraryText, scope: sixScope, entryId: sixPlayable[0], ownScope: sixScope, shuffle: true, playable: sixPlayable, shuffleData: null }).stopped, false);
  const clearedOrder = App.QueueList().upcoming;
  App.QueueStart({ text: sixLibraryText, scope: sixScope, entryId: sixPlayable[0], shuffle: false, playable: sixPlayable, seed: 77 });
  assert.equal(App.QueueSync({ text: sixLibraryText, scope: sixScope, entryId: sixPlayable[0], ownScope: sixScope, shuffle: true, playable: sixPlayable }).stopped, false);
  assert.deepEqual(clearedOrder, App.QueueList().upcoming);

  // PC 版の Queue 生成も重みオフ時は Fisher-Yates 経路を使う
  const main = require('node:fs').readFileSync(require('node:path').join(__dirname, '../../src/main.cjs'), 'utf8');
  assert.doesNotMatch(main, /new Queue\(null,\s*\(\)\s*=>\s*1/);
});

test('P0-6/P1-13: QueueSyncは自動リストのownScope継続とextra曲を維持し、ClearUpcoming後の履歴復帰でindex=-1にならない', () => {
  const ids = n => fiveEntries[n - 1].id;
  // P0-6(1): 自動リスト（entryIds指定）で再生中の曲が自動リストから外れても ownScope 継続で停止しない
  App.QueueStart({ text: fiveLibraryText, scope: 'auto:unplayed', entryId: ids(1), shuffle: false, playable: fivePlayable, entryIds: [ids(1), ids(2)] });
  const resAuto = App.QueueSync({ text: fiveLibraryText, scope: 'auto:unplayed', entryId: ids(1), ownScope: sixScope, shuffle: false, playable: fivePlayable, entryIds: [ids(2)] });
  assert.equal(resAuto.stopped, false);
  assert.equal(App.QueueList().current, ids(1));

  // P0-6(2): 割り込み曲（extra）を再生中に QueueSync が走っても停止・破棄されない
  App.QueueStart({ text: fiveLibraryText, scope: sixScope, entryId: ids(1), shuffle: false, playable: [ids(1), ids(2)], entryIds: [ids(1), ids(2)] });
  assert.equal(App.QueueInsert({ entry: { ...fiveEntries[4], playlistId: sixScope }, where: 'next' }).ok, true);
  assert.equal(App.QueueMove({ direction: 1, repeat: 'off' }).id, ids(5));
  const resExtra = App.QueueSync({ text: fiveLibraryText, scope: sixScope, entryId: ids(5), ownScope: sixScope, shuffle: false, playable: fivePlayable, entryIds: [ids(1), ids(2)] });
  assert.equal(resExtra.stopped, false);
  assert.equal(App.QueueList().current, ids(5));

  // P1-13: ClearUpcoming() -> JumpToHistory() -> シャッフル解除の Sync で index が -1 に壊れない
  const q = new Queue(() => 0.3);
  q.Start('p', ['a', 'b', 'c'].map(E), 'a', true);
  q.Move(1, 'off');
  const second = q.ids[q.index];
  assert.equal(q.ClearUpcoming(), true);
  assert.equal(q.JumpToHistory('a'), 'a');
  q.Sync('p', ['a', 'b', 'c'].map(E), 'a', false);
  assert.ok(q.index >= 0, 'Sync後も有効な index を維持する');
  assert.equal(q.ids[q.index], 'a');
  assert.notEqual(second, 'a');
});

test('「次に再生」で足した範囲の外の曲は、ライブラリから消えたらキューからも外れ、別のリストへ移ったら移り先で再生する', () => {
  const ids = n => fiveEntries[n - 1].id, library = JSON.parse(fiveLibraryText), base = { scope: sixScope, entryId: ids(1), ownScope: sixScope, shuffle: false, playable: fivePlayable, entryIds: [ids(1), ids(2)] };
  const Start = () => {
    App.QueueStart({ text: fiveLibraryText, ...base });
    for (const n of [4, 5]) assert.equal(App.QueueInsert({ entry: { ...fiveEntries[n - 1], playlistId: sixScope }, where: 'next' }).ok, true);
    assert.deepEqual(App.QueueList().upcoming, [ids(5), ids(4), ids(2)]);
  };
  const Edited = change => { const copy = structuredClone(library), entry = copy.playlists.flatMap(p => p.entries).find(e => e.id === ids(5)); for (const p of copy.playlists) p.entries = p.entries.filter(e => e !== entry); change(copy, entry); return JSON.stringify(copy); };
  Start(); const plain = App.QueueMove({ direction: 1, repeat: 'off', sync: { ...base, text: fiveLibraryText } });
  assert.deepEqual([plain.id, plain.playlistId], [ids(5), sixScope], '範囲の外の曲でも、所属リストを返す（返さないと、iPhone版は最後まで再生した扱いで止まる）');
  Start(); const removed = App.QueueMove({ direction: 1, repeat: 'off', sync: { ...base, text: Edited(() => {}) } });
  assert.equal(removed.id, ids(4), '消した曲で止まらず、その次の曲へ進む');
  Start(); const moved = App.QueueMove({ direction: 1, repeat: 'off', sync: { ...base, text: Edited((copy, entry) => copy.playlists.push({ id: 'other', name: '移り先', entries: [entry] })) } });
  assert.deepEqual([moved.id, moved.playlistId], [ids(5), 'other']);
});

test('Replace はキューの位置・再生済み・履歴を保ってIDを置き換え、同じ曲を重複させない', () => {
  const E = (...ids) => ids.map(id => ({ id, playlistId: 'A' })), queue = new Queue();
  queue.Start('A', E('a', 'b', 'c', 'n'), 'a', false); queue.PlayNext({ id: 'x', playlistId: 'B' }); queue.Move(1, 'off');
  assert.equal(queue.Replace('missing', { id: 'n' }), false); assert.equal(queue.Replace('x', { id: 'x' }), false);
  assert.equal(queue.Replace('x', { id: 'n', playlistId: 'A' }), true);
  assert.deepEqual(queue.ids, ['a', 'n', 'b', 'c']); assert.equal(queue.ids[queue.index], 'n'); assert.equal(queue.extra.size, 0);
  assert.equal(queue.Sync('A', E('a', 'b', 'c', 'n'), 'n', false), 'n'); assert.deepEqual(queue.Upcoming(), ['b', 'c']);
  queue.Move(1, 'off'); assert.deepEqual(queue.history, ['a', 'n']);
  assert.equal(queue.Replace('n', { id: 'm', playlistId: 'B' }), true); assert.deepEqual(queue.history, ['a', 'm']); assert.equal(queue.ids[queue.index], 'b');
});

test('周の最後の曲を統合しても、次の周で同じ曲が続けて流れない', () => {
  for (let n = 0; n < 200; n++) {
    const queue = new Queue(), entries = ['a', 'b', 'n', 'x'].map(id => ({ id, playlistId: 'A' }));
    queue.Start('A', entries, 'a', true); while (queue.index < queue.ids.length - 1) queue.Move(1, 'all');
    const last = queue.ids.at(-1), next = entries.find(e => e.id !== last);
    assert.ok(queue.Peek('all')); // 次の周を確定させる
    queue.Replace(last, next);
    assert.notEqual(queue.Peek('all'), next.id);
  }
});

test('一度進んで戻った次の周も、つなぎ目で同じ曲が続くなら引き直す（シャッフル＋全曲リピート）', () => {
  const song = id => ({ id, playlistId: 'A' }), entries = ['a', 'b', 'c', 'd'].map(song);
  const Returned = () => { // 次の周の1曲目へ進み、前の周の最後の曲へ戻った状態
    const queue = new Queue(RNG()); queue.Start('A', entries, 'a', true);
    while (queue.index < queue.ids.length - 1) queue.Move(1, 'all');
    const last = queue.ids.at(-1), first = queue.Move(1, 'all'); assert.equal(queue.Move(-1, 'all'), last);
    return { queue, last, first };
  };
  const kept = Returned(); assert.equal(kept.queue.Move(1, 'all'), kept.first, '何も変えなければ、同じ順でたどれる');

  const added = Returned(); assert.equal(added.queue.AddToEnd(song(added.first)), true);
  assert.equal(added.queue.Move(1, 'all'), added.first); assert.notEqual(added.queue.Move(1, 'all'), added.first);

  // 2つ先の周まで決めたあとに次の周の最後の曲が消えても、その先のつなぎ目で続かない
  for (let n = 0; n < 50; n++) {
    const queue = new Queue(RNG(n + 1)); queue.Start('A', entries, 'a', true); queue.PrepareNextCycle(0); queue.PrepareNextCycle(1);
    const gone = queue.cycles[1].ids.at(-1); if (gone === 'a') continue;
    queue.Sync('A', entries.filter(e => e.id !== gone), 'a', true);
    for (let k = 0, before = 'a'; k < 8; k++) { const next = queue.Move(1, 'all'); assert.notEqual(next, before); before = next; }
  }
});

test('キューから外した曲は次の周でも流さず、戻って再生している間にライブラリが変わってもキューを失わない', () => {
  const song = id => ({ id, playlistId: 'A' }), entries = ['a', 'b', 'c', 'd'].map(song);
  const queue = new Queue(RNG()); queue.Start('A', entries, 'a', true);
  queue.PrepareNextCycle(); const removed = queue.Upcoming()[0]; assert.equal(queue.RemoveUpcoming(0), true);
  const played = []; for (let k = 0; k < 9; k++) played.push(queue.Move(1, 'all'));
  assert.ok(!played.includes(removed), '次の周にも出ない');
  assert.equal(queue.AddToEnd(song(removed)), true); assert.ok(queue.Upcoming().includes(removed), '追加し直せば、また流れる');

  // 次の周を決めたあとに外して戻しても、次の周から抜けない（先の周へ一度進んで戻ったあとも同じ）
  for (let n = 0; n < 60; n++) for (const visited of [false, true]) for (const add of ['PlayNext', 'AddToEnd']) {
    const again = new Queue(RNG(n + 1)); again.Start('A', entries, 'a', true); again.PrepareNextCycle();
    if (visited) { while (again.cycleIndex === 0) again.Move(1, 'all'); again.JumpToHistory('a'); }
    const id = again.Upcoming()[0], played = visited && again.cycles[1].seen.has(id); again.RemoveUpcoming(0); assert.equal(again[add](song(id)), true);
    again.PrepareNextCycle(); const [now, later] = again.cycles;
    if (!played) assert.ok(later.ids.includes(id) || now.ids.at(-1) === id, `${add} ${n} ${visited}`);
  }

  // 前の周で再生した曲を今の周から外し、前の周へ戻ってその曲を再生する
  const back = new Queue(RNG()); back.Start('A', entries, 'a', true); while (back.cycleIndex === 0) back.Move(1, 'all');
  const target = back.Upcoming()[0]; assert.equal(back.RemoveUpcoming(0), true); assert.equal(back.JumpToHistory(target), target);
  assert.equal(back.Sync('A', [...entries, song('e')], target, true), target);
  assert.equal(back.ids[back.index], target); assert.ok(back.Peek('all'), '続きの曲がある');
  assert.equal(back.Sync('A', entries.filter(e => e.id !== target), target, true), null, 'リストから消えた曲は残さない');

  // 並べ替えた順は、次の周の予定の表示と実際の再生で同じ
  const order = new Queue(); order.Start('A', entries, 'a', false); order.Reorder(0, 2); order.RemoveUpcoming(0); while (order.Upcoming().length) order.Move(1, 'all');
  const plan = order.Timeline('all').upcoming; assert.deepEqual(plan, plan.map(() => order.Move(1, 'all')));
});

test('乱数の操作を続けても、同じ曲が続かず、予定と実際の再生が一致し、再生中の曲を失わない', () => {
  for (let seed = 1; seed <= 1500; seed++) {
    const random = RNG(seed), Pick = n => Math.floor(random() * n);
    let count = 0; const Song = () => ({ id: `s${++count}`, playlistId: 'A' });
    let songs = Array.from({ length: 3 + Pick(4) }, Song); const queue = new Queue(random), log = [];
    let current = queue.Start('A', songs, songs[Pick(songs.length)].id, true);
    for (let step = 0; step < 40; step++) {
      const action = Pick(12), any = songs[Pick(songs.length)], rest = queue.Upcoming().length; log.push(`${action}:${any.id}`);
      if (action < 4) {
        const plan = queue.Peek('all'), listed = queue.available.length > 0, shown = queue.Timeline('all').upcoming[0], next = queue.Move(1, 'all', true);
        assert.equal(next, plan, `seed ${seed} ${log.join(' ')}`); if (listed) assert.equal(shown, plan, `seed ${seed} ${log.join(' ')}`); // リストの曲をすべて外したときの予定欄は空
        if (queue.available.filter(x => !queue.dismissed.has(x)).length > 1) assert.notEqual(next, current, `seed ${seed} ${log.join(' ')}`);
        current = next ?? current;
      } else if (action < 7) {
        const crossed = queue.index === 0 && queue.cycles.slice(0, queue.cycleIndex + 1).some(c => c.ids.some(x => x !== current)), back = queue.Move(-1, 'all');
        if (crossed) assert.notEqual(back, current, `seed ${seed} ${log.join(' ')}`);
        current = back ?? current;
      }
      else if (action === 7) queue.AddToEnd(any);
      else if (action === 8) queue.PlayNext(any);
      else if (action === 9) { if (rest) { if (Pick(2)) queue.Reorder(Pick(rest), Pick(rest)); else queue.RemoveUpcoming(Pick(rest)); } }
      else if (action === 10) { songs = Pick(2) || songs.length < 4 ? [...songs, Song()] : songs.filter(s => s.id === current || Pick(4)); assert.equal(queue.Sync('A', songs, current, true), current, `seed ${seed} ${log.join(' ')}`); }
      else {
        const to = Pick(2) ? Song() : songs[Pick(songs.length)];
        if (to.id !== any.id && queue.Replace(any.id, to)) { songs = songs.filter(s => s.id !== to.id).map(s => (s.id === any.id ? to : s)); if (current === any.id) current = to.id; }
      }
      assert.equal(queue.ids[queue.index], current, `seed ${seed} ${log.join(' ')}`);
    }
  }
});
