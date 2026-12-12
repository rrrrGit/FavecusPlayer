'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { ShuffleWeights } = require('../../src/core/playback/shuffle-weight.cjs');

const newest = 0.0051101428, halfway = 0.122248923, oldest = 3.887751077;
function close(actual, expected) {
  assert.ok(Math.abs(actual - expected) < 1e-9, String(actual) + ' ≠ ' + expected);
}
function noTie() { assert.fail('異なる時刻・未再生の順位決定には乱数を使わない'); }

test('空の候補と単曲では順位の分母がゼロにならない', () => {
  assert.deepEqual(ShuffleWeights([]), []);
  close(ShuffleWeights([{ count: 42, playedAt: 17 }])[0], oldest);
  close(ShuffleWeights([{ favorite: true }])[0], oldest * 1.1);
});

test('未再生は全て最古、再生済みの順位の分母は未再生を含む全曲数から1を引く', () => {
  const items = [{ playedAt: 20 }, {}, { playedAt: 10 }, { playedAt: 0 }, { playedAt: 30 }];
  const weights = ShuffleWeights(items, noTie);
  close(weights[0], 0.0086442048);
  close(weights[1], oldest);
  close(weights[2], halfway);
  close(weights[3], oldest);
  close(weights[4], newest);
  assert.deepEqual(weights, ShuffleWeights(items.map(item => ({ playedAt: item.playedAt * 12345 })), noTie));
});

test('偶数区分の中央値は中央2値の平均で、単独のお気に入りは通常曲の偏りを受けない', () => {
  const weights = ShuffleWeights([{ count: 2 }, { count: 250, favorite: true }, { count: 3 }]);
  close(weights[0], oldest * Math.exp(0.15));
  close(weights[1], oldest * 1.1);
  close(weights[2], oldest * Math.exp(-0.15));
});

test('奇数区分では極端な回数が中央値を動かさず、補正の両端を制限する', () => {
  const weights = ShuffleWeights([{ count: Number.MAX_SAFE_INTEGER }, { count: 0 }, { count: 3000 }]);
  close(weights[0], oldest * 0.5);
  close(weights[1], oldest * 1.5);
  close(weights[2], oldest);
});

test('お気に入りは古さを1.3倍して1で止め、さらに重みを1.1倍する', () => {
  const weights = ShuffleWeights([6, 5, 4, 3, 2, 1].map(playedAt => ({ playedAt, favorite: true })), noTie);
  close(weights[0], newest * 1.1);
  close(weights[3], (0.005 + 4 / (1 + Math.exp(-0.42))) * 1.1);
  close(weights[4], oldest * 1.1);
  close(weights[5], oldest * 1.1);
});

test('同時刻の曲だけを無作為に入れ替え、入力の順序と値は保つ', () => {
  const items = Object.freeze([40, 20, 10, 20, 20].map(playedAt => Object.freeze({ playedAt })));
  const draws = [];
  const a = ShuffleWeights(items, max => { draws.push(max); return 0; });
  const b = ShuffleWeights(items, max => max - 1);
  assert.deepEqual(draws, [3, 2]);
  assert.deepEqual(a, [b[0], b[4], b[2], b[1], b[3]]);
  assert.equal(new Set(a).size, 5);
});

test('スキップ済みの0回と時刻欠落の再生済みを区別し、将来用の控えめはまだ選択しない', () => {
  const [a, b] = ShuffleWeights([{ count: 0, playedAt: 10 }, { count: 1, reduced: true }]);
  close(a, newest * Math.exp(0.15));
  close(b, oldest * Math.exp(-0.15));
});

test('1万曲を一括で計算し、無効な入力値があっても全曲が正の有限値になる', () => {
  const items = Array.from({ length: 10000 }, (_, i) => ({ playedAt: i, count: i ** 2, favorite: i % 4 === 0 }));
  items[0] = { count: NaN, playedAt: Infinity };
  items[1] = { count: -1, playedAt: -1 };
  const weights = ShuffleWeights(items, noTie);
  assert.equal(weights.length, items.length);
  assert.ok(weights.every(w => Number.isFinite(w) && w > 0 && w <= 4.005 * 1.5 * 1.1));
});
