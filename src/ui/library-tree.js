'use strict';
(function (root) {
  function Roots(data) {
    const children = new Set(data.playlists.flatMap(p => p.childIds || []));
    return (data.rootPlaylistIds || data.playlists.map(p => p.id)).filter(id => !children.has(id));
  }
  const SortModes = ['manual', 'name', 'count-desc', 'count-asc', 'added', 'created-desc', 'created-asc'];
  const Normalize = value => String(value || '').normalize('NFKC').toLowerCase().replace(/[ァ-ヶ]/g, c => String.fromCharCode(c.charCodeAt(0) - 0x60));
  const Matches = (value, query) => Normalize(value).includes(Normalize(query).trim());
  let jaCollator = null;
  const JaCollator = () => jaCollator || (jaCollator = new Intl.Collator('ja', { numeric: true, sensitivity: 'base' }));
  function WalkFromMap(map, start) {
    const result = [], seen = new Set();
    const visit = id => { const p = map.get(id); if (!p || seen.has(id)) return; seen.add(id); result.push(p); for (const child of p.childIds || []) visit(child); };
    for (const id of start) visit(id); return result;
  }
  function RawWalk(data, start) {
    return WalkFromMap(new Map(data.playlists.map(p => [p.id, p])), start);
  }
  // 従来の locked:true は子孫まで保護。個別の鍵と親からの保護は独立させる。
  function LockValue(list) {
    return list?.locked === true ? (list.lockSelfOnly === true ? 'self' : true) : false;
  }
  function LockFields(value) {
    if (value === 'self') return { locked: true, lockSelfOnly: true };
    return value === true ? { locked: true } : {};
  }
  // 一括解除は現在の子孫だけを辿り、共有の子は1回だけ処理する。別の親の鍵は触らない。
  function SetLock(data, list, locked, includeChildren) {
    const targets = !locked && includeChildren ? RawWalk(data, [list.id]) : [list];
    for (const target of targets) {
      delete target.locked;
      delete target.lockSelfOnly;
    }
    if (locked) Object.assign(list, LockFields(includeChildren ? true : 'self'));
  }
  function InheritedLocks(data) {
    const children = data.playlists.filter(p => LockValue(p) === true).flatMap(p => p.childIds || []);
    return new Set(RawWalk(data, children).map(p => p.id));
  }
  function OrderedWithMap(data, ids, mode, map) {
    if (mode === 'manual' || ids.length <= 1) return [...ids];
    const collator = mode === 'name' ? JaCollator() : null;
    const number = date => Date.parse(date) || 0, category = name => /^\d/.test(name) ? 0 : /^[a-z]/.test(name) ? 1 : /^[ぁ-ん]/.test(name) ? 2 : 3;
    const keys = new Map();
    if (mode === 'name') {
      for (const id of ids) {
        const item = map.get(id);
        if (!item) continue;
        const n = Normalize(item.p.name);
        keys.set(id, { n, cat: category(n), index: item.index });
      }
    } else if (mode.startsWith('count') || mode === 'added') {
      const pMap = new Map();
      for (const [id, item] of map) pMap.set(id, item.p);
      for (const id of ids) {
        const lists = WalkFromMap(pMap, [id]);
        let count = 0, added = 0;
        for (const p of lists) {
          count += p.entries.length;
          const la = number(p.lastAddedAt); if (la > added) added = la;
          for (const e of p.entries) { const ea = number(e.addedAt); if (ea > added) added = ea; }
        }
        keys.set(id, { count, added, index: map.get(id)?.index ?? 0 });
      }
    } else {
      for (const id of ids) {
        const item = map.get(id);
        if (item) keys.set(id, { created: number(item.p.createdAt), index: item.index });
      }
    }
    return [...ids].sort((a, b) => {
      const x = keys.get(a), y = keys.get(b); if (!x || !y) return 0;
      if (mode === 'name') return x.cat - y.cat || collator.compare(x.n, y.n) || x.index - y.index;
      if (mode.startsWith('count')) return (x.count - y.count) * (mode === 'count-desc' ? -1 : 1) || x.index - y.index;
      if (mode === 'added') return y.added - x.added || x.index - y.index;
      return (x.created - y.created || x.index - y.index) * (mode === 'created-desc' ? -1 : 1);
    });
  }
  function Ordered(data, ids, mode = data.settings?.playlistSort || 'manual') {
    if (mode === 'manual' || ids.length <= 1) return [...ids];
    const map = new Map(data.playlists.map((p, index) => [p.id, { p, index }]));
    return OrderedWithMap(data, ids, mode, map);
  }
  function Walk(data, start = Roots(data), eligible = false) {
    const mode = data.settings?.playlistSort || 'manual';
    const map = new Map(data.playlists.map((p, index) => [p.id, { p, index }])), seen = new Set(), result = [];
    const visit = id => {
      if (seen.has(id) || !map.has(id)) return;
      const p = map.get(id).p;
      if (eligible && p.includeInAll === false) return;
      seen.add(id); result.push(p);
      for (const child of OrderedWithMap(data, p.childIds || [], mode, map)) visit(child);
    };
    for (const id of OrderedWithMap(data, start, mode, map)) visit(id);
    return result;
  }
  function ExpandTo(data, target, expanded) {
    const map = new Map(data.playlists.map(p => [p.id, p]));
    const visit = (id, path, seen) => {
      if (id === target) return true;
      if (seen.has(id)) return false; seen.add(id);
      for (const child of map.get(id)?.childIds || []) if (visit(child, `${path}/${child}`, seen)) { expanded.add(path); return true; }
      return false;
    };
    for (const id of Roots(data)) if (visit(id, id, new Set())) break;
  }
  function AllLists(data) {
    if (data.settings?.playlistSort && data.settings.playlistSort !== 'manual') return Ordered(data, data.playlists.map(p => p.id));
    const ids = Walk(data).map(p => p.id), seen = new Set(ids);
    return [...ids, ...data.playlists.filter(p => !seen.has(p.id)).map(p => p.id)];
  }
  function Path(data, target, scope = '*') {
    const map = new Map(data.playlists.map(p => [p.id, p]));
    const find = (starts, end) => {
      const seen = new Set();
      const visit = id => {
        const p = map.get(id); if (!p || seen.has(id)) return null; seen.add(id);
        if (id === end) return [p];
        for (const child of p.childIds || []) { const path = visit(child); if (path) return [p, ...path]; }
        return null;
      };
      for (const id of starts) { const path = visit(id); if (path) return path; }
      return null;
    };
    if (scope && scope !== '*') {
      const prefix = find(Roots(data), scope), suffix = find([scope], target);
      if (prefix && suffix) return [...prefix.slice(0, -1), ...suffix];
    }
    return find(Roots(data), target) || [];
  }
  function CanParent(data, id, parentId) { return !parentId || (id !== parentId && !Walk(data, [id]).some(p => p.id === parentId)); }
  function Entries(data, scope) {
    const all = scope === '*', seen = new Set(), entries = [];
    for (const p of Walk(data, all ? Roots(data) : [scope], all)) for (const entry of p.entries) {
      const key = entry.type === 'local' ? `local:${entry.fileName}` : entry.url;
      if (all && seen.has(key)) continue;
      seen.add(key); entries.push({ ...entry, playlistId: p.id });
    }
    return entries;
  }
  // arrange(playlist, rows)：その リストの曲の行（{ entry, index, depth }）を、並べ替え・絞り込みした配列にして返す（省略すると、保存した順）。
  // matches(text, query, entry)：一致の判定（省略すると、検索語をまるごと含むか）。entry は曲のときだけ渡す。
  function Rows(data, scope, expanded = new Set(), query = '', arrange = null, matches = Matches) {
    const map = new Map(data.playlists.map(p => [p.id, p]));
    const songs = (p, depth) => p.entries.map((entry, index) => ({ entry: { ...entry, playlistId: p.id }, index, depth }))
      .filter(({ entry }) => matches(`${entry.title || entry.videoId || 'ローカルファイル'} ${entry.url || ''}`, query, entry));
    const arranged = (p, depth) => { const rows = songs(p, depth); return arrange ? arrange(p, rows) : rows; };
    const visit = (id, depth, path, ancestors) => {
      const p = map.get(id); if (!p || ancestors.has(id)) return [];
      const open = !!query || expanded.has(path), descendants = [];
      if (open) {
        const next = new Set([...ancestors, id]);
        for (const child of Ordered(data, p.childIds || [])) descendants.push(...visit(child, depth + 1, `${path}/${child}`, next));
        descendants.push(...arranged(p, depth + 1));
      }
      if (query && !matches(p.name, query) && !descendants.length) return [];
      return [{ playlist: p, depth, path, expanded: open }, ...descendants];
    };
    const list = map.get(scope), rows = [];
    for (const id of Ordered(data, scope === '*' ? Roots(data) : list?.childIds || [])) rows.push(...visit(id, 0, `${scope}/${id}`, new Set()));
    if (list) rows.push(...arranged(list, 0));
    return rows;
  }
  const Parent = (data, id) => Path(data, id).at(-2)?.id || null;
  // skip：もう同じものがあるリスト。上のリストと一緒には選ばない（idsで直接選んだものは、その中のリストも含めて入れる）。
  function Selection(data, ids, skip = []) {
    const known = new Set(skip), open = known.size ? { playlists: data.playlists.map(p => ({ ...p, childIds: (p.childIds || []).filter(id => !known.has(id)) })) } : data;
    const content = new Set([...RawWalk(open, ids.filter(id => !known.has(id))), ...RawWalk(data, ids.filter(id => known.has(id)))].map(p => p.id)), included = new Set(content), parents = new Map();
    for (const p of data.playlists) for (const child of p.childIds || []) {
      const owners = parents.get(child) || []; owners.push(p.id); parents.set(child, owners);
    }
    // 子だけを選んでも祖先を器として残し、無関係な兄弟や祖先の曲は取り込まない。
    const pending = [...content];
    while (pending.length) for (const parent of parents.get(pending.pop()) || []) {
      if (!included.has(parent)) { included.add(parent); pending.push(parent); }
    }
    const playlists = data.playlists.filter(p => included.has(p.id)).map(p => ({ ...p,
      childIds: (p.childIds || []).filter(id => included.has(id)), entries: content.has(p.id) ? p.entries : [] }));
    return { playlists, rootPlaylistIds: Roots(data).filter(id => included.has(id)),
      contentIds: [...content], ancestorIds: playlists.filter(p => !content.has(p.id)).map(p => p.id) };
  }
  function ValidateGraph(playlists, roots) {
    const map = new Map(playlists.map(p => [p.id, p])), done = new Set(), stack = new Set();
    function visit(id) {
      if (!map.has(id)) throw new Error('存在しないプレイリストへの参照があります。');
      if (stack.has(id)) throw new Error('自分自身や子孫を親にはできません。');
      if (done.has(id)) return;
      stack.add(id); const children = map.get(id).childIds || [];
      if (!Array.isArray(children) || new Set(children).size !== children.length) throw new Error('子プレイリストの指定が正しくありません。');
      for (const child of children) visit(child);
      stack.delete(id); done.add(id);
    }
    if (!Array.isArray(roots) || !roots.length || new Set(roots).size !== roots.length) throw new Error('最上位プレイリストの指定が正しくありません。');
    for (const id of roots) visit(id);
    if (done.size !== playlists.length) throw new Error('表示できないプレイリストが含まれています。');
  }
  const api = { LockValue, LockFields, SetLock, InheritedLocks, Roots, Walk, RawWalk, Ordered, AllLists, SortModes, Normalize, Matches, ExpandTo, Path, CanParent, Entries, Rows, Parent, Selection, ValidateGraph };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.FavecusTree = api;
})(globalThis);
