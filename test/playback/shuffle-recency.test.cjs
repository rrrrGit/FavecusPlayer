'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
const History = require('../../src/core/playback/play-history.cjs');
const { HistoryStore } = require('../../src/core/playback/play-history-store.cjs');
const App = require('../../src/core/library/library-app.cjs');
const key = 'bili:BV1aaaaaaaaa:p1';
const local = 'local:a.m4a';

test('旧履歴は時刻を復元して一度だけ全件を再取得し、500件を超えても時刻を残す', t => {
  const folder = fs.mkdtempSync(path.join(os.tmpdir(), 'fp-history-'));
  t.after(() => fs.rmSync(folder, { recursive: true, force: true }));
  const file = path.join(folder, 'play-history.json');
  const legacy = { version: 1, items: [{ key, at: 11 }, { key, at: 9 }, { key: local, at: 5 }], syncCursor: 101 };
  fs.writeFileSync(file, JSON.stringify(legacy));
  const store = new HistoryStore(file);
  assert.deepEqual(JSON.parse(App.HistoryOpen({ text: JSON.stringify(legacy) }).text), store.state);
  assert.equal(store.state.syncCursor, 0);
  assert.equal(store.state.lastPlayed[key], 11);
  const rows = Array.from({ length: 620 }, (_, i) => ({ key: 'bili-av:' + (i + 1) + ':p1', at: 100 + i }));
  store.SyncApply({ rows, cursor: 721 });
  const reopened = new HistoryStore(file);
  assert.equal(reopened.state.syncCursor, 721);
  assert.equal(reopened.items.length, 500);
  assert.equal(reopened.Keys(500).includes(key), false);
  assert.equal(reopened.state.lastPlayed[key], 11);
  assert.equal(reopened.state.lastPlayed[local], 5);
  assert.equal(reopened.SyncRead('pc').rows.length, 621);
  assert.equal(reopened.SyncRead('pc').rows.some(r => r.key === local), false);
});

test('最終再生時刻は別表記を統合しても逆行せず、同期クリアは端末専用の時刻に影響しない', () => {
  let s = History.OpenState({ lastPlayed: { [key]: 3, 'bili-av:123:p1': 7, [local]: 4 } });
  s = History.MigrateAliases(s, id => id === 'bili-av:123:p1' ? key : id).state;
  assert.deepEqual(s.lastPlayed, { [key]: 7, [local]: 4 });
  s = History.MergeState(s, { rows: [{ key, at: 5 }] }).state;
  assert.equal(s.lastPlayed[key], 7);
  s = History.MergeState(s, { clearedAt: 8, rows: [{ key, at: 7 }] }).state;
  assert.deepEqual(s.lastPlayed, { [local]: 4 });
  assert.deepEqual(History.ClearState(s, 9).lastPlayed, {});
});
