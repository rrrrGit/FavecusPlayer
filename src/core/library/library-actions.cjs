'use strict';
// プレイリストの編集操作（階層・名前・並び順・曲の削除/並べ替え）。Windows版のStoreとiPhone版（共通JS）が同じ規則を使うための、端末APIを使わない純粋な処理。
// 状態（data）をその場で書き換える。保存・検証の確定（Tree.ValidateGraph・Save）は呼び出し側が行う。
// ctx：{ createId(), now()（ISO文字列）, cleanTitle(text) }。乱数・時刻・曲名の整形は注入する。
// URLからの追加・移動/コピー（Transfer）・ZIP・設定は端末ごとの処理のため、ここには含めない。
const Tree = require('../../ui/library-tree.js');
const { MAX_PLAYLISTS, MAX_ENTRIES, CleanText, ValidatePlaylistCount } = require('./library-data.cjs');
const { ValidateTitleWords, TitleCleaner } = require('../media/title-cleanup.cjs');
const { LibraryMediaKey, PlanMediaIds } = require('./library-identity.cjs');
const { ParseBilibili } = require('../bilibili/urls.cjs');
const Trash = require('./trash.cjs');

const TYPES = new Set(['create', 'select', 'rename', 'playlist-properties', 'playlist-lock', 'delete', 'playlist-move', 'playlist-attach', 'playlist-reorder', 'remove', 'title', 'move', 'reorder', 'add-video', 'replace-url', 'restore', 'remove-many', 'entries-transfer', 'title-cleanup-words']);

function Playlist(data, id) {
  const result = data.playlists.find(p => p.id === id);
  if (!result) throw new Error('再生リストが見つかりません。');
  return result;
}
function Entry(data, playlistId, entryId) {
  const result = Playlist(data, playlistId).entries.find(e => e.id === entryId);
  if (!result) throw new Error('動画が見つかりません。');
  return result;
}
function NewPlaylist(ctx, name = 'お気に入り') {
  return { id: ctx.createId(), name: CleanText(name, 60) || '無題のリスト', entries: [], childIds: [], createdAt: ctx.now(), lastAddedAt: '', includeInAll: true };
}
// idを親（parentId、なければ最上位）の子にする。move=trueなら元の親から外す。
function Parent(data, ctx, id, parentId, move) {
  Playlist(data, id); const parent = parentId ? Playlist(data, parentId) : null;
  if (!Tree.CanParent(data, id, parentId)) throw new Error('自分自身や子孫を親にはできません。');
  if (move) { data.rootPlaylistIds = data.rootPlaylistIds.filter(x => x !== id); for (const p of data.playlists) p.childIds = p.childIds.filter(x => x !== id); }
  const siblings = parent ? parent.childIds : data.rootPlaylistIds;
  if (!siblings.includes(id)) { siblings.push(id); if (parent) parent.lastAddedAt = ctx.now(); }
}
// 複数の曲を、別のプレイリストへ移動・コピーする（v0.7.4。複数選択の一括操作。1曲の移動・コピー＝Store.Transfer と同じ規則）。
// { playlistId（元）, entryIds[], destinationIds[], mode: 'copy'|'move' }。同じ動画が移動先にすでにあれば、追加せず、飛ばす（移動のときは、元から外す）。
// 全部成功か、例外（呼び出し側が操作前へ戻す）。戻り値：{ added, skipped, moved, moves: [{ entryId, destinations: [{ playlistId, entryId }] }] }。
function TransferEntries(data, ctx, { playlistId, entryIds, destinationIds, mode } = {}) {
  if (!['copy', 'move'].includes(mode) || !Array.isArray(destinationIds) || !destinationIds.length || destinationIds.length > MAX_PLAYLISTS - 1) throw new Error('移動・追加先のプレイリストを選んでください。');
  if (!Array.isArray(entryIds) || !entryIds.length || entryIds.length > MAX_ENTRIES) throw new Error('移動・追加する曲を選んでください。');
  const source = Playlist(data, playlistId), ids = [...new Set(entryIds)], keyOf = LibraryMediaKey(data.videoAliases || []);
  const targets = [...new Set(destinationIds)].map(id => { if (id === playlistId) throw new Error('元のプレイリスト以外を選んでください。'); return Playlist(data, id); });
  const entries = ids.map(id => Entry(data, playlistId, id));
  const entryKeys = entries.map(entry => keyOf(entry));
  const targetMaps = targets.map(target => {
    const map = new Map();
    for (const e of target.entries) { const k = keyOf(e); if (!map.has(k)) map.set(k, e); }
    return map;
  });
  const count = data.playlists.reduce((n, p) => n + p.entries.length, 0);
  const uniqueEntryKeys = [...new Set(entryKeys)];
  let planned = 0;
  for (const key of uniqueEntryKeys) for (const map of targetMaps) if (!map.has(key)) planned++;
  if (count + planned - (mode === 'move' ? entries.length : 0) > MAX_ENTRIES) throw new Error('登録数の上限は10000件です。');
  let added = 0, skipped = 0; const moves = [];
  for (let i = 0; i < entries.length; i++) {
    const entry = entries[i], key = entryKeys[i];
    let retainedId = false; const destinations = [];
    for (let j = 0; j < targets.length; j++) {
      const target = targets[j], map = targetMaps[j];
      const existing = map.get(key);
      const item = existing || { ...structuredClone(entry), title: ctx.cleanTitle(entry.title), id: mode === 'move' && !retainedId ? entry.id : ctx.createId() };
      if (existing) skipped++; else { retainedId = true; added++; target.entries.push(item); map.set(key, item); target.lastAddedAt = ctx.now(); }
      destinations.push({ playlistId: target.id, entryId: item.id });
    }
    moves.push({ entryId: entry.id, destinations });
  }
  if (mode === 'move') { const moved = new Set(ids); source.entries = source.entries.filter(e => !moved.has(e.id)); }
  return { added, skipped, moved: mode === 'move', moves };
}
// 対象の操作なら実行してtrueを返す。それ以外（または対象のリストがない場合）はfalse（呼び出し側が別の処理・エラーにする）。
function Apply(data, action, ctx) {
  if (!action || typeof action !== 'object' || !TYPES.has(action.type)) return false;
  // 最近削除からの復元（規則は trash.cjs）。全部成功か、例外（呼び出し側が操作前へ戻す）。
  if (action.type === 'restore') { if (action.items) Trash.RestoreMany(data, action.items, ctx.createId); else Trash.Restore(data, action.item, ctx.createId); return true; }
  if (action.type === 'title-cleanup-words') {
    const words = ValidateTitleWords(action.words);
    data.settings = { ...(data.settings && typeof data.settings === 'object' ? data.settings : {}), titleCleanupWords: words };
    if (Number.isFinite(action.updatedAt) && action.updatedAt >= 0) {
      data.settings.titleCleanupWordsUpdatedAt = Math.floor(action.updatedAt);
    }
    if (action.applyExisting === true) {
      const cleanTitle = TitleCleaner(words);
      for (const list of data.playlists) for (const entry of list.entries) entry.title = cleanTitle(entry.title);
    }
    return true;
  }
  if (action.type === 'entries-transfer') { TransferEntries(data, ctx, action); return true; }
  if (action.type === 'remove-many') {
    // 複数の曲を、このリストから外す（最近削除には、曲ごとに保管する）。見つかった曲だけ外し、1つも見つからなければ例外。
    const list = Playlist(data, action.playlistId), wanted = new Set(Array.isArray(action.entryIds) ? action.entryIds : []);
    if (!wanted.size || wanted.size > MAX_ENTRIES) throw new Error('外す曲を選んでください。');
    const before = list.entries.length;
    list.entries = list.entries.filter(e => !wanted.has(e.id));
    if (list.entries.length === before) throw new Error('外す曲が見つかりません。');
    return true;
  }
  const p = action.playlistId ? Playlist(data, action.playlistId) : null;
  if (action.type === 'create') {
    ValidatePlaylistCount(data.playlists.length + 1);
    const parent = action.parentId ? Playlist(data, action.parentId) : null;
    const created = NewPlaylist(ctx, action.name); data.playlists.push(created);
    (parent ? parent.childIds : data.rootPlaylistIds).push(created.id);
    if (parent) parent.lastAddedAt = created.createdAt;
    if (action.select !== false) data.activePlaylistId = created.id;
    return true;
  }
  if (!p) return false;
  if (action.type === 'select') data.activePlaylistId = p.id;
  else if (action.type === 'rename') p.name = CleanText(action.name, 60) || p.name;
  else if (action.type === 'playlist-properties') {
    if (typeof action.includeInAll !== 'boolean') throw new Error('全体再生の設定が正しくありません。');
    p.name = CleanText(action.name, 60) || p.name; p.includeInAll = action.includeInAll;
  } else if (action.type === 'playlist-lock') {
    if (typeof action.locked !== 'boolean' || (action.includeChildren !== undefined && typeof action.includeChildren !== 'boolean')) throw new Error('ロックの指定が正しくありません。');
    // 旧操作は範囲を省略する。設定時は子孫込み、解除時はこのリストの鍵だけを外す。
    const children = action.includeChildren ?? action.locked;
    if (!action.locked && children && Tree.LockValue(p) !== true) throw new Error('ロックの範囲が変わりました。鍵を開き直してください。');
    Tree.SetLock(data, p, action.locked, children);
  } else if (action.type === 'delete') {
    const inherited = Tree.InheritedLocks(data);
    const removing = new Set([p.id]);
    if (action.includeChildren === true) {
      // 起点を除いてもルートから辿れる子孫は、他の親にも属するので残す。
      const remaining = { playlists: data.playlists.filter(list => list.id !== p.id) };
      const shared = new Set(Tree.RawWalk(remaining, data.rootPlaylistIds.filter(id => id !== p.id)).map(list => list.id));
      for (const list of Tree.RawWalk(data, [p.id])) if (!shared.has(list.id)) removing.add(list.id);
    }
    const lockedLists = data.playlists.filter(list => removing.has(list.id) && (list.locked || inherited.has(list.id)));
    if (lockedLists.length) {
      const ownLocked = lockedLists.filter(list => list.locked);
      if (!ownLocked.length) throw new Error(`「${p.name}」は上のリストでロックされています。先に上のリストのロックを解除してください。`);
      if (ownLocked.length === 1 && ownLocked[0].id === p.id) throw new Error(`「${p.name}」はロックされています。先にロックを解除してください。`);
      const shown = ownLocked.slice(0, 3).map(list => `「${list.name}」`).join('・');
      const rest = ownLocked.length - Math.min(ownLocked.length, 3);
      throw new Error(`${shown}${rest > 0 ? `ほか${rest}件` : ''}がロックされているため削除できません。先にロックを解除してください。`);
    }
    if (removing.size === data.playlists.length) throw new Error('最後の再生リストは削除できません。');
    const parent = Tree.Parent(data, p.id);
    data.playlists = data.playlists.filter(x => !removing.has(x.id));
    const promote = siblings => [...new Set(siblings.flatMap(id => removing.has(id) ? (action.includeChildren === true ? [] : p.childIds) : [id]))];
    data.rootPlaylistIds = promote(data.rootPlaylistIds);
    for (const list of data.playlists) list.childIds = promote(list.childIds);
    if (removing.has(data.activePlaylistId)) data.activePlaylistId = (action.includeChildren !== true && p.childIds[0]) || parent || data.playlists[0].id;
  } else if (action.type === 'playlist-move') Parent(data, ctx, p.id, action.parentId || null, true);
  else if (action.type === 'playlist-attach') {
    if (!Array.isArray(action.ids) || !action.ids.length || action.ids.length > MAX_PLAYLISTS) throw new Error('取り込むプレイリストを選んでください。');
    const ids = [...new Set(action.ids)], descendants = new Set(ids.flatMap(id => Tree.RawWalk(data, [id]).slice(1).map(child => child.id)));
    for (const id of ids.filter(id => !descendants.has(id))) Parent(data, ctx, id, p.id, action.removeOriginal === true);
  } else if (action.type === 'playlist-reorder') {
    const siblings = action.parentId ? Playlist(data, action.parentId).childIds : data.rootPlaylistIds;
    if (!siblings.includes(p.id) || !siblings.includes(action.targetId)) throw new Error('同じ階層のリストを指定してください。');
    if (p.id !== action.targetId) { siblings.splice(siblings.indexOf(p.id), 1); siblings.splice(siblings.indexOf(action.targetId) + (action.after ? 1 : 0), 0, p.id); }
  } else if (action.type === 'remove') p.entries = p.entries.filter(e => e.id !== action.entryId);
  else if (action.type === 'title') Entry(data, p.id, action.entryId).title = ctx.cleanTitle(action.title);
  else if (action.type === 'move') {
    const index = p.entries.findIndex(e => e.id === action.entryId);
    const target = index + (action.direction === -1 ? -1 : 1);
    if (index >= 0 && target >= 0 && target < p.entries.length) [p.entries[index], p.entries[target]] = [p.entries[target], p.entries[index]];
  } else if (action.type === 'add-video') {
    // Bilibiliの動画1件を、このリストの末尾へ追加（iPhone版の「曲を追加」）。同じ動画（av/BVの別表記を含む）がこのリストにあれば追加しない。
    const item = ParseBilibili(action.url), keyOf = LibraryMediaKey(data.videoAliases || []), itemKey = keyOf(item);
    if (p.entries.some(e => keyOf(e) === itemKey)) throw new Error('この動画は、このリストにすでにあります。');
    if (data.playlists.reduce((n, q) => n + q.entries.length, 0) >= MAX_ENTRIES) throw new Error('登録数の上限は全リスト合計10000件です。');
    const duration = Number.isFinite(action.duration) && action.duration > 0 ? { duration: Math.min(action.duration, 604800) } : {};
    const added = { ...item, title: ctx.cleanTitle(action.title) || item.videoId, ...duration, id: ctx.createId(), addedAt: ctx.now() };
    let reusedMediaId = null, allHaveMediaId = true;
    const usedMediaIds = new Set();
    for (const q of data.playlists) for (const e of q.entries) {
      if (e.mediaId) {
        usedMediaIds.add(e.mediaId);
        if (!reusedMediaId && keyOf(e) === itemKey) reusedMediaId = e.mediaId;
      } else {
        allHaveMediaId = false;
      }
    }
    p.entries.push(added);
    p.lastAddedAt = ctx.now();
    if (allHaveMediaId) {
      let assignedMediaId = reusedMediaId;
      if (!assignedMediaId) {
        do { assignedMediaId = ctx.createId(); } while (usedMediaIds.has(assignedMediaId));
      }
      added.mediaId = assignedMediaId;
    } else {
      for (const [entry, mediaId] of PlanMediaIds(data.playlists, ctx.createId, keyOf)) if (!Object.hasOwn(entry, 'mediaId')) entry.mediaId = mediaId;
    }
  } else if (action.type === 'replace-url') {
    // リンク切れ等でBilibili動画のURLのみを差し替える。曲名・登録曲ID・並び順・所属リストを維持し、mediaIdの一対一制約も保つ。
    const target = Entry(data, p.id, action.entryId);
    if (target.type !== 'bilibili') throw new Error('ローカル曲のURLは差し替えできません。');
    const parsed = ParseBilibili(action.url), keyOf = LibraryMediaKey(data.videoAliases || []);
    const oldKey = keyOf(target), newKey = keyOf(parsed);
    if (oldKey === newKey) throw new Error('現在と同じ動画・パートです。別のURLを指定してください。');
    const applyAll = action.applyAll !== false;
    const targets = [];
    for (const q of data.playlists) {
      for (const e of q.entries) {
        if (applyAll ? (e.type === 'bilibili' && keyOf(e) === oldKey) : (q.id === p.id && e.id === target.id)) {
          targets.push({ playlist: q, entry: e });
        }
      }
    }
    const targetSet = new Set(targets.map(t => t.entry));
    for (const { playlist } of targets) {
      if (playlist.entries.some(e => !targetSet.has(e) && e.type === 'bilibili' && keyOf(e) === newKey)) {
        throw new Error(`「${playlist.name}」には差し替え先の動画がすでに登録されています。`);
      }
    }
    let existingNewMediaId = null, oldRemains = false;
    const usedMediaIds = new Set();
    for (const q of data.playlists) for (const e of q.entries) {
      if (e.mediaId) usedMediaIds.add(e.mediaId);
      if (!targetSet.has(e)) {
        const k = keyOf(e);
        if (!existingNewMediaId && k === newKey && e.mediaId) existingNewMediaId = e.mediaId;
        if (k === oldKey) oldRemains = true;
      }
    }
    let nextMediaId = existingNewMediaId;
    if (!nextMediaId) {
      if (!oldRemains && target.mediaId) nextMediaId = target.mediaId;
      else { do { nextMediaId = ctx.createId(); } while (usedMediaIds.has(nextMediaId)); }
    }
    const nextDuration = Number.isFinite(action.duration) && action.duration > 0 ? Math.min(action.duration, 604800) : null;
    for (const { entry } of targets) {
      entry.url = parsed.url;
      entry.videoId = parsed.videoId;
      entry.part = parsed.part;
      if (nextMediaId) entry.mediaId = nextMediaId;
      if (nextDuration !== null) entry.duration = nextDuration;
      else delete entry.duration;
    }
  } else if (action.type === 'reorder') {
    const index = p.entries.findIndex(e => e.id === action.entryId);
    const target = p.entries.findIndex(e => e.id === action.targetId);
    if (index < 0 || target < 0) throw new Error('並べ替える動画が見つかりません。');
    if (index !== target) {
      const [entry] = p.entries.splice(index, 1);
      const insert = p.entries.findIndex(e => e.id === action.targetId) + (action.after === true ? 1 : 0);
      p.entries.splice(insert, 0, entry);
    }
  }
  return true;
}
module.exports = { TYPES, Apply, TransferEntries, NewPlaylist, Parent, Playlist, Entry };
