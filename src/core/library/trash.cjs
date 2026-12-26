'use strict';
// 最近削除（v0.7.3 F4）：プレイリストの削除・曲の「このリストから外す」を、30日間、端末内に保管して、元に戻せるようにする。規則は、PC版・iPhone版で共通。
// ・保管は端末内だけ（同期しない）。復元は、同じIDで戻す（同期は、同じIDの再登録を、新しい登録として扱うため、他の端末にも戻る）。
// ・プレイリストは複数の親を持てるため、削除の前後の「親ごとの子の並び」を記録する。
// ・復元は、全部成功か何もしない（呼び出し側が、失敗したときに元の状態へ戻す）。同じIDがすでにある場合などは、理由を出して復元しない。
const Tree = require('../../ui/library-tree.js');
const { MAX_PLAYLISTS, MAX_ENTRIES, ValidatePlaylistCount } = require('./library-data.cjs');
const { LibraryMediaKey, MEDIA_ID } = require('./library-identity.cjs');

const RETENTION_DAYS = 30;
const MAX_ITEMS = MAX_ENTRIES; // 曲ごとに1件と数えるため、一度に外せる最大の曲数（全リスト合計の上限）まで保管する
const UUID = /^[a-f0-9-]{36}$/;
const KINDS = ['playlist', 'entry'];

const Clone = value => JSON.parse(JSON.stringify(value));
const Same = (a, b) => a.length === b.length && a.every((value, index) => value === b[index]);
const ListOf = (library, parentId) => (parentId === null ? library.rootPlaylistIds : (library.playlists.find(p => p.id === parentId)?.childIds || null));
const Text = value => typeof value === 'string' && value.length > 0 && value.length <= 400;

// 削除の前後のライブラリから、保管する内容を作る。対象外の操作・対象がない場合は null。
function Capture(before, after, action, now) {
  if (!before || !after || !action || typeof now !== 'string') return null;
  const list = before.playlists.find(p => p.id === action.playlistId);
  if (!list) return null;
  if (action.type === 'remove') {
    const index = list.entries.findIndex(e => e.id === action.entryId);
    if (index < 0) return null;
    const entry = Clone(list.entries[index]);
    return { id: `${now}-${entry.id}`, kind: 'entry', deletedAt: now, playlistId: list.id, index, entry, label: `曲「${entry.title || entry.videoId || 'ローカルファイル'}」（${list.name}）` };
  }
  if (action.type === 'delete') {
    if (after.playlists.some(p => p.id === list.id)) return null; // 実際には削除されていない
    const parents = [];
    if (before.rootPlaylistIds.includes(list.id)) parents.push(null);
    for (const other of before.playlists) if (other.id !== list.id && other.childIds.includes(list.id)) parents.push(other.id);
    const changes = parents.map(parentId => ({ parentId, before: [...ListOf(before, parentId)], after: [...(ListOf(after, parentId) || [])] }));
    const retained = new Set(after.playlists.map(p => p.id));
    const subtree = action.includeChildren === true ? before.playlists.flatMap((p, position) =>
      p.id !== list.id && !retained.has(p.id) ? [{ playlist: Clone(p), position }] : []) : null;
    const totalSongs = list.entries.length + (subtree ? subtree.reduce((sum, part) => sum + part.playlist.entries.length, 0) : 0);
    const label = subtree && subtree.length
      ? `プレイリスト「${list.name}」（子孫${subtree.length}件・計${totalSongs}曲）`
      : `プレイリスト「${list.name}」（${list.entries.length}曲）`;
    return { ...(subtree ? { subtree } : {}), id: `${now}-${list.id}`, kind: 'playlist', deletedAt: now, playlist: Clone(list), position: before.playlists.findIndex(p => p.id === list.id), changes, label };
  }
  return null;
}

// 複数の曲を外した操作（remove-many）は、曲ごとの保管（単独の remove と同じ形）に分ける。それ以外は、Capture の1件。
function CaptureMany(before, after, action, now) {
  if (action && action.type === 'remove-many' && Array.isArray(action.entryIds)) {
    const items = [];
    for (const entryId of new Set(action.entryIds)) { const item = Capture(before, after, { type: 'remove', playlistId: action.playlistId, entryId }, now); if (item) items.push(item); }
    return items;
  }
  const one = Capture(before, after, action, now);
  return one ? [one] : [];
}

// 保管ファイルは外部入力として扱い、形を検証する（壊れたものは、使わない）。
function ValidItem(item) {
  try {
    if (!item || typeof item !== 'object' || !KINDS.includes(item.kind) || !Text(item.id) || !Text(item.label) || !Number.isFinite(Date.parse(item.deletedAt))) return false;
    const entryOk = e => e && typeof e === 'object' && typeof e.id === 'string' && UUID.test(e.id) && ['bilibili', 'local'].includes(e.type) && typeof e.title === 'string';
    if (item.kind === 'entry') return typeof item.playlistId === 'string' && UUID.test(item.playlistId) && Number.isInteger(item.index) && item.index >= 0 && entryOk(item.entry);
    if (item.subtree !== undefined) {
      if (!Array.isArray(item.subtree) || item.subtree.length > 10000 ||
          !item.subtree.every(part => part && ValidItem({ ...item, subtree: undefined,
            playlist: part.playlist, position: part.position, changes: [] }))) return false;
    }
    const p = item.playlist;
    if (!p || typeof p.id !== 'string' || !UUID.test(p.id) || typeof p.name !== 'string' || !Array.isArray(p.entries) || p.entries.length > MAX_ENTRIES || !Array.isArray(p.childIds) || !p.childIds.every(id => typeof id === 'string' && UUID.test(id))) return false;
    if (!Number.isInteger(item.position) || item.position < 0 || !p.entries.every(entryOk) || !Array.isArray(item.changes) || item.changes.length > MAX_PLAYLISTS + 1) return false;
    const ids = list => Array.isArray(list) && list.length <= 20000 && list.every(id => typeof id === 'string' && UUID.test(id));
    return item.changes.every(c => c && (c.parentId === null || (typeof c.parentId === 'string' && UUID.test(c.parentId))) && ids(c.before) && ids(c.after));
  } catch { return false; }
}

// 復元の判定に使う索引。曲を続けて戻すときは使い回し、1曲ごとに全曲を調べ直さない。
function RestoreIndex(library) {
  const keyOf = LibraryMediaKey(library.videoAliases || []);
  const mediaIds = new Map(), usedMediaIds = new Set(), existingEntryIds = new Set(), playlistIds = new Set(), listKeys = new Map();
  let totalEntries = 0;
  for (const p of library.playlists) {
    playlistIds.add(p.id);
    for (const e of p.entries) {
      totalEntries++;
      existingEntryIds.add(e.id);
      if (e.mediaId) {
        mediaIds.set(keyOf(e), e.mediaId);
        usedMediaIds.add(e.mediaId);
      }
    }
  }
  const KeysOf = list => { if (!listKeys.has(list.id)) listKeys.set(list.id, new Set(list.entries.map(keyOf))); return listKeys.get(list.id); };
  return { keyOf, mediaIds, usedMediaIds, existingEntryIds, playlistIds, KeysOf, totalEntries };
}

// 元に戻す。library をその場で書き換える（失敗したときは、例外を投げる。呼び出し側が、操作前の状態へ戻す）。
// index は、曲の復元のあとは次へ使い回せる（プレイリストの復元のあとは、作り直す）。
function Restore(library, item, createId = null, index = RestoreIndex(library)) {
  if (!ValidItem(item)) throw new Error('保管されたデータが正しくないため、元に戻せません。');
  const { keyOf, mediaIds, usedMediaIds, existingEntryIds, playlistIds } = index;
  let totalEntries = index.totalEntries, fallbackSeq = 0;
  const nextMediaId = seed => {
    if (typeof createId === 'function') {
      for (let i = 0; i < 64; i++) {
        const candidate = createId();
        if (typeof candidate === 'string' && MEDIA_ID.test(candidate) && !usedMediaIds.has(candidate)) return candidate;
      }
    }
    // createId 未指定（旧 2 引数呼び出し）でも一意の UUID 形式を生成し、mediaId 衝突による起動不能を防ぐ。
    for (;;) {
      fallbackSeq++;
      let h1 = 0x811c9dc5, h2 = 0x9e3779b9, h3 = 0x85ebca6b, h4 = 0xc2b2ae35;
      const text = `${seed}|${fallbackSeq}|${usedMediaIds.size}`;
      for (let i = 0; i < text.length; i++) {
        const k = text.charCodeAt(i);
        h1 = Math.imul(h1 ^ k, 16777619) >>> 0; h2 = Math.imul(h2 ^ k, 2246822519) >>> 0;
        h3 = Math.imul(h3 ^ k, 3266489917) >>> 0; h4 = Math.imul(h4 ^ k, 668265263) >>> 0;
      }
      const hex = [h1, h2, h3, h4].map(n => n.toString(16).padStart(8, '0')).join('');
      const candidate = `${hex.slice(0, 8)}-${hex.slice(8, 12)}-4${hex.slice(13, 16)}-8${hex.slice(17, 20)}-${hex.slice(20, 32)}`;
      if (!usedMediaIds.has(candidate)) return candidate;
    }
  };
  const restoreEntry = entry => {
    const restored = Clone(entry), key = keyOf(restored);
    if (mediaIds.has(key)) {
      restored.mediaId = mediaIds.get(key);
    } else {
      const validOwn = typeof restored.mediaId === 'string' && MEDIA_ID.test(restored.mediaId) && !usedMediaIds.has(restored.mediaId);
      if (!validOwn) restored.mediaId = nextMediaId(key);
      mediaIds.set(key, restored.mediaId);
      usedMediaIds.add(restored.mediaId);
    }
    return restored;
  };
  if (item.kind === 'entry') {
    const list = library.playlists.find(p => p.id === item.playlistId);
    if (!list) throw new Error('元のプレイリストがないため、曲を戻せません。先にプレイリストを戻してください。');
    if (existingEntryIds.has(item.entry.id)) throw new Error('この曲は、すでに戻っています。');
    const targetKey = keyOf(item.entry), listKeys = index.KeysOf(list);
    if (listKeys.has(targetKey)) throw new Error('同じ動画が、そのプレイリストにすでにあります。');
    if (totalEntries + 1 > MAX_ENTRIES) throw new Error('登録数の上限は全リスト合計10000件です。');
    list.entries.splice(Math.min(item.index, list.entries.length), 0, restoreEntry(item.entry));
    existingEntryIds.add(item.entry.id); listKeys.add(targetKey); index.totalEntries++;
    return;
  }
  if (item.subtree) {
    const parts = [item, ...item.subtree].sort((a, b) => a.position - b.position);
    ValidatePlaylistCount(library.playlists.length + parts.length);
    for (const { playlist } of parts) {
      if (playlistIds.has(playlist.id)) throw new Error('このリストはすでに存在します。');
      playlistIds.add(playlist.id);
      for (const entry of playlist.entries) {
        if (existingEntryIds.has(entry.id) || ++totalEntries > MAX_ENTRIES) throw new Error('登録上限または曲の重複のため復元できません。');
        existingEntryIds.add(entry.id);
      }
    }
    const root = item.playlist.id;
    let placed = false;
    for (const change of item.changes) {
      const current = ListOf(library, change.parentId);
      if (!current) continue;
      if (!current.includes(root)) {
        const at = change.before.indexOf(root);
        current.splice(at < 0 ? current.length : Math.min(at, current.length), 0, root);
      }
      placed = true;
    }
    if (!placed) library.rootPlaylistIds.push(root);
    for (const { playlist, position } of parts) {
      const saved = Clone(playlist);
      saved.entries = saved.entries.map(restoreEntry);
      saved.childIds = saved.childIds.filter(id => playlistIds.has(id));
      library.playlists.splice(position, 0, saved);
    }
    Tree.ValidateGraph(library.playlists, library.rootPlaylistIds);
    return;
  }
  const saved = Clone(item.playlist);
  saved.entries = saved.entries.map(restoreEntry);
  if (playlistIds.has(saved.id)) throw new Error('このプレイリストは、すでに戻っています。');
  if (saved.entries.some(e => existingEntryIds.has(e.id))) throw new Error('このプレイリストの曲が、すでに別の場所にあるため、戻せません。');
  if (totalEntries + saved.entries.length > MAX_ENTRIES) throw new Error('登録数の上限は全リスト合計10000件です。');
  ValidatePlaylistCount(library.playlists.length + 1);
  const exists = id => playlistIds.has(id);
  const taken = new Set();
  let placed = false;
  for (const change of item.changes) {
    const current = ListOf(library, change.parentId);
    if (!current) continue; // 元の親が、もうない
    if (Same(current, change.after)) {
      // 削除の直後のまま：元の並びへ戻す（いまもあるものだけ）
      for (const child of saved.childIds) if (change.after.includes(child)) taken.add(child);
      current.splice(0, current.length, ...change.before.filter(id => id === saved.id || exists(id)));
    } else {
      // そのあとに変更されている：削除で繰り上がった子（削除前は直接の子でなかった子）だけを取り戻し、元の位置へ入れる
      for (const child of saved.childIds) {
        const at = current.indexOf(child);
        if (at >= 0 && change.after.includes(child)) {
          if (!change.before.includes(child)) current.splice(at, 1);
          taken.add(child);
        }
      }
      if (!current.includes(saved.id)) {
        const at = change.before.indexOf(saved.id);
        current.splice(at < 0 ? current.length : Math.min(at, current.length), 0, saved.id);
      }
    }
    placed = true;
  }
  if (!placed) library.rootPlaylistIds.push(saved.id); // 元の親が、すべてない：最上位へ
  saved.childIds = saved.childIds.filter(id => taken.has(id) && exists(id));
  library.playlists.splice(Math.min(item.position, library.playlists.length), 0, saved); // 配列の元の位置へ
  Tree.ValidateGraph(library.playlists, library.rootPlaylistIds);
}

// 復元する順（一覧の順も同じ）：新しい削除が先。同じ操作で外した曲は、元の位置が小さい順（この順に戻すと、元の並びになる）。
const RestoreOrder = (a, b) => Date.parse(b.deletedAt) - Date.parse(a.deletedAt) || (a.index ?? 0) - (b.index ?? 0);

// まとめて元に戻す。戻せない項目は飛ばし、1件も戻せないときだけ、最初の理由を投げる。
function RestoreMany(library, items, createId = null) {
  if (!Array.isArray(items) || !items.length || items.length > MAX_ITEMS || !items.every(ValidItem)) throw new Error('保管されたデータが正しくないため、元に戻せません。');
  let restored = 0, failure = null, index = RestoreIndex(library);
  for (const item of [...items].sort(RestoreOrder)) {
    const backup = item.kind === 'playlist' ? Clone(library) : null; // 曲の復元は、書き換える前にすべて検証する
    try { Restore(library, item, createId, index); restored++; }
    catch (error) { if (backup) Object.assign(library, backup); failure ||= error; }
    if (backup) index = RestoreIndex(library);
  }
  if (!restored) throw failure;
}

// 保管の期限（30日）・件数（MAX_ITEMS）で整理する。新しいものを残す。
function Prune(items, now) {
  const limit = Date.parse(now) - RETENTION_DAYS * 24 * 60 * 60 * 1000;
  return items.filter(item => Date.parse(item.deletedAt) > limit).sort(RestoreOrder).slice(0, MAX_ITEMS);
}

// 画面に出す一覧用の要約（残り日数つき）。
function Summary(item, now) {
  const left = Math.max(0, Math.ceil((Date.parse(item.deletedAt) + RETENTION_DAYS * 24 * 60 * 60 * 1000 - Date.parse(now)) / (24 * 60 * 60 * 1000)));
  return { id: item.id, kind: item.kind, label: item.label, deletedAt: item.deletedAt, daysLeft: left };
}

module.exports = { Capture, CaptureMany, Restore, RestoreMany, ValidItem, Prune, Summary, RETENTION_DAYS, MAX_ITEMS };
