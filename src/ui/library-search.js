'use strict';
(function (root) {
  const tree = typeof module !== 'undefined' && module.exports ? require('./library-tree.js') : root.FavecusTree;
  const PAGE_SIZE = 50;
  // 同じ曲かの判定。保存済みの mediaId（av/BVの対応を反映済み）を使い、無い旧データはURL・ファイル名で見る。
  const MediaOf = entry => entry.mediaId || (entry.type === 'local' ? `local:${entry.fileName}` : entry.url) || entry.id;
  // 各リストを一度だけ、親子の登録順でたどる（共有の子は最初の経路。循環・孤立も1回）。検索と「曲があるリスト」で同じ経路を使う。
  function Routes(data, found) {
    const map = new Map(data.playlists.map(p => [p.id, p])), visited = new Set();
    const pending = tree.Roots(data).reverse().map(id => ({ id, parent: null }));
    function visit() {
      while (pending.length) {
        const route = pending.pop(), p = map.get(route.id); if (!p || visited.has(p.id)) continue;
        visited.add(p.id); route.name = p.name;
        if (p.entries.length) {
          const path = []; for (let link = route; link; link = link.parent) path.push(link.name);
          found(p, ['ホーム', ...path.reverse()].join(' ＞ '));
        }
        for (const id of [...(p.childIds || [])].reverse()) pending.push({ id, parent: route });
      }
    }
    visit();
    for (const p of data.playlists) if (!visited.has(p.id)) { pending.push({ id: p.id, parent: null }); visit(); }
  }
  function Index(data) {
    const records = [];
    Routes(data, (p, pathText) => {
      const pathSearch = tree.Normalize(pathText);
      for (const entry of p.entries) records.push({ playlistId: p.id, playlistName: p.name, entry, pathText, pathSearch,
        text: tree.Normalize(`${entry.title || entry.videoId || 'ローカルファイル'} ${entry.videoId || ''} ${entry.url || ''} P${entry.part || 1}`) });
    });
    return { records };
  }
  // 2つ以上のリストにある曲だけを返す：曲の判定キー → [{ playlistId, entryId, pathText }]（同じリスト内の重複は1件）。
  function Places(data) {
    const all = new Map();
    Routes(data, (p, pathText) => {
      for (const entry of p.entries) {
        const key = MediaOf(entry), list = all.get(key);
        if (!list) all.set(key, [{ playlistId: p.id, entryId: entry.id, pathText }]);
        else if (list[list.length - 1].playlistId !== p.id) list.push({ playlistId: p.id, entryId: entry.id, pathText });
      }
    });
    for (const [key, list] of all) if (list.length < 2) all.delete(key);
    return all;
  }
  function Page(index, query, page = 0) {
    const terms = tree.Normalize(query).trim().split(/\s+/).filter(Boolean);
    const matches = terms.length ? index.records.filter(item => terms.every(term => item.text.includes(term) || item.pathSearch.includes(term))) : [];
    const pages = Math.max(1, Math.ceil(matches.length / PAGE_SIZE));
    page = Math.max(0, Math.min(pages - 1, Number.isFinite(page) ? Math.trunc(page) : 0));
    return { total: matches.length, page, pages, items: matches.slice(page * PAGE_SIZE, (page + 1) * PAGE_SIZE) };
  }
  const api = { PAGE_SIZE, Index, Page, Places, MediaOf };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.FavecusSearch = api;
})(globalThis);
