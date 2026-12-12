'use strict';

// Windows と iPhone で共有する抽選係数。控えめは将来用で、現在の区分選択には使わない。
const PROFILES = Object.freeze({
  normal: Object.freeze({ k: 1, boost: 1 }),
  favorite: Object.freeze({ k: 1.3, boost: 1.1 }),
  reduced: Object.freeze({ k: 0.8, boost: 0.85 })
});

function Median(values) {
  values.sort((a, b) => a - b);
  const mid = Math.floor(values.length / 2);
  return values.length % 2 ? values[mid] : (values[mid - 1] + values[mid]) / 2;
}

// 同時刻の曲だけを Fisher–Yates で並べ替える。未再生は全曲が p=1 なので乱数を使わない。
function RankPlayed(played, size, randomIndex) {
  played.sort((a, b) => b.at - a.at);
  for (let start = 0; start < played.length;) {
    let end = start + 1;
    while (end < played.length && played[end].at === played[start].at) end++;
    for (let i = end - 1; i > start; i--) {
      const j = start + randomIndex(i - start + 1);
      [played[i], played[j]] = [played[j], played[i]];
    }
    start = end;
  }
  if (size > 1) played.forEach((row, rank) => { row.p = rank / (size - 1); });
}

// 1回の抽選範囲を入力順のまま重みに変換する。playedAt は最終再生時刻（ミリ秒）。
// 区分ごとに回数を集計し、順位の分母には未再生も含める。入力や再生台帳は変更しない。
function ShuffleWeights(items, randomIndex = max => Math.floor(Math.random() * max)) {
  const groups = new Map(), played = [];
  const rows = items.map(item => {
    const profile = item.favorite === true ? PROFILES.favorite : PROFILES.normal;
    const count = Number.isFinite(item.count) && item.count > 0 ? item.count : 0;
    const row = { profile, count, at: item.playedAt, p: 1 };
    if (!groups.has(profile)) groups.set(profile, []);
    groups.get(profile).push(count);
    if (Number.isFinite(row.at) && row.at > 0) played.push(row);
    return row;
  });
  RankPlayed(played, rows.length, randomIndex);
  const medians = new Map();
  for (const [profile, counts] of groups) medians.set(profile, Median(counts));
  return rows.map(({ profile, count, p }) => {
    const a = Math.min(1, profile.k * p);
    const age = 0.005 + 4 / (1 + Math.exp(-14 * (a - 0.75)));
    const correction = Math.exp(-0.3 * (count - medians.get(profile)));
    return age * Math.max(0.5, Math.min(1.5, correction)) * profile.boost;
  });
}

module.exports = { ShuffleWeights };
