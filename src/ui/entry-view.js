'use strict';
// プレイリスト内の曲の「並べ替え」と「絞り込み」（v0.7.4。PC版・iPhone版で同じ規則）。表示と、そのリストを再生するときの順に使う。
// 保存されている手動の並び（ライブラリの entries の順）は変えない。ブラウザ（classic script）・Node・共通JS（iPhone）の どこでも読める。
(function (root) {
  const SORTS = ['manual', 'title', 'count-desc', 'count-asc', 'added-desc', 'added-asc', 'duration-desc', 'duration-asc', 'favorite-first'];
  const FILTERS = Object.freeze({
    favorite: ['any', 'on', 'off'],
    saved: ['any', 'saved', 'unsaved', 'audio', 'video'],
    source: ['any', 'bilibili', 'local'],
    played: ['any', 'played', 'unplayed']
  });
  const DEFAULT = Object.freeze({ sort: 'manual', favorite: 'any', saved: 'any', source: 'any', played: 'any' });

  // 知らない値・足りない項目は、既定（並べ替えなし・絞り込みなし）にする。
  function Normalize(view) {
    const input = view && typeof view === 'object' ? view : {}, result = { ...DEFAULT };
    if (SORTS.includes(input.sort)) result.sort = input.sort;
    for (const key of Object.keys(FILTERS)) if (FILTERS[key].includes(input[key])) result[key] = input[key];
    return result;
  }
  function IsActive(view) { const v = Normalize(view); return v.sort !== 'manual' || Object.keys(FILTERS).some(key => v[key] !== 'any'); }
  function IsFiltering(view) { const v = Normalize(view); return Object.keys(FILTERS).some(key => v[key] !== 'any'); }

  let jaCollator = null;
  const JaCollator = () => jaCollator || (jaCollator = new Intl.Collator('ja', { numeric: true, sensitivity: 'base' }));
  const text = entry => String(entry.title || entry.videoId || '');

  // items：並べ替える対象（getEntry(item) で、曲を取り出す。既定は、曲そのもの）。
  // ctx：{ count(entry)＝再生回数, favorite(entry)＝お気に入り, saved(entry)＝この端末に保存済み }。ない関数は、0・false として扱う。
  // 返すのは、新しい配列。元の配列は変えない。同じ値の曲は、元の順を保つ。
  function Apply(items, view, ctx = {}, getEntry = item => item) {
    const v = Normalize(view);
    const needCount = v.played !== 'any' || v.sort === 'count-desc' || v.sort === 'count-asc';
    const needFav = v.favorite !== 'any' || v.sort === 'favorite-first';
    const needSaved = v.saved !== 'any';
    const rows = [];
    for (let index = 0; index < items.length; index++) {
      const item = items[index], entry = getEntry(item);
      if (v.source !== 'any' && (entry.type === 'local' ? 'local' : 'bilibili') !== v.source) continue;
      const fav = needFav ? ctx.favorite?.(entry) === true : false;
      if (v.favorite !== 'any' && fav !== (v.favorite === 'on')) continue;
      if (v.saved === 'audio' || v.saved === 'video') {
        if (ctx.savedKind?.(entry) !== v.saved) continue;
      } else if (needSaved && (ctx.saved?.(entry) === true) !== (v.saved === 'saved')) continue;
      const cnt = needCount ? Math.max(0, Number(ctx.count?.(entry)) || 0) : 0;
      if (v.played !== 'any' && (cnt > 0) !== (v.played === 'played')) continue;
      rows.push({ item, index, entry, cnt, fav, title: v.sort === 'title' ? text(entry) : '' });
    }
    const collator = v.sort === 'title' ? JaCollator() : null;
    const by = {
      title: (a, b) => collator.compare(a.title, b.title),
      'count-desc': (a, b) => b.cnt - a.cnt,
      'count-asc': (a, b) => a.cnt - b.cnt,
      'added-desc': (a, b) => String(b.entry.addedAt || '').localeCompare(String(a.entry.addedAt || '')),
      'added-asc': (a, b) => String(a.entry.addedAt || '').localeCompare(String(b.entry.addedAt || '')),
      // 長さが分からない曲（0）は、どちらの向きでも、最後に置く
      'duration-desc': (a, b) => (!(a.entry.duration > 0) - !(b.entry.duration > 0)) || (b.entry.duration || 0) - (a.entry.duration || 0),
      'duration-asc': (a, b) => (!(a.entry.duration > 0) - !(b.entry.duration > 0)) || (a.entry.duration || 0) - (b.entry.duration || 0),
      'favorite-first': (a, b) => Number(b.fav) - Number(a.fav)
    }[v.sort];
    if (by) rows.sort((a, b) => by(a, b) || a.index - b.index);
    return rows.map(row => row.item);
  }

  const Labels = Object.freeze({
    sort: { manual: '保存した順', title: '曲名', 'count-desc': '再生回数が多い順', 'count-asc': '再生回数が少ない順', 'added-desc': '追加が新しい順', 'added-asc': '追加が古い順', 'duration-desc': '長い順', 'duration-asc': '短い順', 'favorite-first': 'お気に入りを先に' },
    favorite: { any: 'すべて', on: 'お気に入りだけ', off: 'お気に入り以外' },
    saved: { any: 'すべて', saved: '保存済みだけ', unsaved: '未保存だけ', audio: '音声のみ保存', video: '動画保存済み' },
    source: { any: 'すべて', bilibili: 'Bilibiliだけ', local: 'ローカルだけ' },
    played: { any: 'すべて', played: '再生したことがある', unplayed: '未再生だけ' }
  });

  const api = { SORTS, FILTERS, DEFAULT, Labels, Normalize, IsActive, IsFiltering, Apply };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.FavecusEntryView = api;
})(globalThis);
