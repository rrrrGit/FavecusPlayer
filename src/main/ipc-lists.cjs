'use strict';
// IPC：自動リスト・お気に入り・最近削除
// main.cjs から分けたもの（動作は同じ）。状態（store・current など）は、ctx 経由で、その都度読む（S.store など）。
module.exports = function RegisterLists(ctx) {
  const S = ctx;
  const { AutoEntries, AutoPlay, BuildAutoLists, Emit, FavoriteIds, Handle, Notify, SyncPlayingQueue } = ctx;
  Handle('library:auto-list', kind => {
    if (!kind) { const lists = BuildAutoLists(); return { frequent: lists.frequent.length, recent: lists.recent.length, unplayed: lists.unplayed.length, favorites: lists.favorites.length, history: lists.history.length }; }
    return AutoEntries(kind).map(e => ({ id: e.id, playlistId: e.playlistId, title: e.title || e.videoId || 'ローカルファイル', type: e.type, count: S.playCounts?.Count(e) || 0 }));
  });
  Handle('player:auto-play', (kind, entryId, shuffled) => AutoPlay(kind, typeof entryId === 'string' ? entryId : null, shuffled === true));
  // 最近削除（一覧・元に戻す・完全に削除）。元に戻すのは共通の規則（core/library/trash.cjs）。失敗したときは、保管を残して、理由を返す。
  // お気に入り：曲のメディア単位（同じ動画・パートは、どのリストにあっても共通）。ローカルの曲はこの端末内のみ、Bilibiliの曲は同期する。
  // 選んだ曲をまとめて、お気に入りにする・外す（曲のメディア単位。全曲の検証後に一括で保存する）
  Handle('library:favorite-many', (refs, value) => {
    if (!Array.isArray(refs) || refs.length > 10000) throw new Error('曲を選んでください。');
    const keys = refs.map(ref => S.playCounts?.KeyOf(S.store.Entry(String(ref?.playlistId), String(ref?.entryId))));
    S.favorites.SetMany(keys, value === true);
    SyncPlayingQueue();
    const ids = FavoriteIds(); Emit('favorites', ids); return ids;
  });
  Handle('library:favorite', (playlistId, entryId, value) => {
    const entry = S.store.Entry(String(playlistId), String(entryId)), key = S.playCounts?.KeyOf(entry);
    S.favorites.Set(key, value === true);
    SyncPlayingQueue();
    const ids = FavoriteIds(); Emit('favorites', ids); return ids;
  });
  Handle('trash:list', () => { const list = S.trashStore.List(); if (S.trashStore.TakePruned()) S.offline?.ScheduleCleanup(); return list; });
  // 1件のID、またはIDの配列（まとめて外した曲の「元に戻す」）。配列では、戻せなかった項目だけを保管に残す。
  Handle('trash:restore', input => {
    const items = [...new Set([input].flat().map(String))].map(id => S.trashStore.Get(id)).filter(Boolean);
    if (!items.length) throw new Error('この項目は、すでに保管の期限が切れたか、なくなっています。');
    const Present = () => { const ids = new Set(S.store.data.playlists.flatMap(p => [p.id, ...p.entries.map(e => e.id)])); return item => ids.has((item.entry || item.playlist).id); };
    const before = Present(), state = S.store.Apply(items.length === 1 ? { type: 'restore', item: items[0] } : { type: 'restore', items }), after = Present();
    if (!S.trashStore.Remove(items.filter(item => !before(item) && after(item)).map(item => item.id))) Notify('復元しましたが、最近削除の一覧を保存できませんでした。');
    SyncPlayingQueue(false); Emit('state', state);
    if (S.favorites) Emit('favorites', FavoriteIds());
    return S.trashStore.List();
  });
  Handle('trash:delete', id => { if (!S.trashStore.Remove(String(id))) throw new Error('最近削除の更新を保存できませんでした。'); S.offline?.ScheduleCleanup(); return S.trashStore.List(); }); // 完全に削除したあと、参照のなくなった保存済みメディアを整理する
  Handle('trash:clear', () => { if (!S.trashStore.Clear()) throw new Error('最近削除の削除を保存できませんでした。'); S.offline?.ScheduleCleanup(); return []; });
};
