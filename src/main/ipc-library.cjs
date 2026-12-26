'use strict';
// IPC：ライブラリの操作・追加・取り込み・書き出し・サムネイル
// main.cjs から分けたもの（動作は同じ）。状態（store・current など）は、ctx 経由で、その都度読む（S.store など）。
module.exports = function RegisterLibrary(ctx) {
  const S = ctx;
  const { fs, ScanFolder, ReadTags, AcceptPlayback, Configure, Emit, ExpandShortBilibiliURLs, FavoriteIds, FollowMovedCurrent, Handle, LoadEntry, LoadThumbnail, LocalDuration, MEDIA_EXTENSIONS, RefreshLeveling, RefreshVideo, ScheduleAutoDownload, ShareMode, SmallImage, SyncPlayingQueue, SyncShortcuts, ViewBounds, dialog, nativeImage, path } = ctx;
  // iPhoneへ送る（同じWi-Fi）
  Handle('lan:run', async command => {
    const run = { status: () => S.lan.Status(), enable: () => S.lan.SetEnabled(true), disable: () => S.lan.SetEnabled(false), renew: () => S.lan.Renew() };
    if (typeof command !== 'string' || !Object.hasOwn(run, command)) throw new Error('対応していない操作です。');
    return run[command]();
  });
  Handle('library:thumbnail', async (playlistId, entryId, scope = S.store.data.activePlaylistId) => {
    const entry = structuredClone(S.store.Entry(playlistId, entryId));
    const saved = S.offline.Find(entry);
    if (saved) {
      const cacheKey = `saved:${saved.thumbnail?.file || saved.token}`; // 画像を差し替えるとファイル名が変わる
      S.thumbnailRefresh?.Prefer(saved);
      const cachedPreview = S.thumbnails.previews?.get(cacheKey);
      if (cachedPreview && cachedPreview.expires > (S.thumbnails.now ? S.thumbnails.now() : Date.now())) {
        return cachedPreview.image;
      }
      const cover = S.offline.Cover(entry);
      return cover ? (S.thumbnails.PreviewFromData ? S.thumbnails.PreviewFromData(cacheKey, cover) : SmallImage(cover, nativeImage)) : null;
    }
    const active = () => !!S.win && !S.win.isDestroyed() && (scope === '*' || scope === S.store.data.activePlaylistId && S.store.Entries(scope).some(e => e.id === entryId)) && !!S.store.data.playlists.find(p => p.id === playlistId)?.entries.some(e => e.id === entryId);
    return S.thumbnails.GetPreview(entry, active);
  });
  // 自分で選んだサムネイル（PCに追加した wav・mp3 の曲だけ）。data：JPEGのデータURL。null なら外す。
  Handle('library:song-cover', (playlistId, entryId, data) => {
    const entry = S.store.Entry(playlistId, entryId), before = S.songCovers.Set(entry, data), same = other => other?.type === 'local' && other.fileName === entry.fileName;
    Emit('thumbnails', S.store.data.playlists.flatMap(p => p.entries).filter(same).map(other => other.id));
    if (same(S.current?.entry)) void LoadThumbnail();
    return { covers: S.songCovers.Names(), before };
  });
  Handle('library:action', async action => {
    let state = S.store.Apply(action);
    if (S.current?.playlistId && !['select', 'rename', 'title', 'settings'].includes(action.type)) SyncPlayingQueue(false);
    if (S.current?.playlistId && ((action.type === 'title' && S.current.entryId === action.entryId && S.current.playlistId === action.playlistId) || (action.type === 'settings' && Object.hasOwn(action.settings || {}, 'titleCleanupWords')))) {
      S.current.entry.title = S.store.Entry(S.current.playlistId, S.current.entryId).title;
      Emit('current-update', S.current);
      if (S.playback) { S.playback.title = S.current.entry.title || S.store.CleanTitle(S.playback.title) || S.current.entry.videoId || 'ローカル動画'; AcceptPlayback(S.playback); }
      S.mini?.Update();
    }
    if (action.type === 'settings') {
      if (['shuffle', 'playlistSort'].some(key => Object.hasOwn(action.settings || {}, key))) SyncPlayingQueue(false);
      await Configure();
      ViewBounds(); SyncShortcuts();
      if (Object.hasOwn(action.settings || {}, 'thumbnailMode')) { void LoadThumbnail().catch(() => {}); if (!state.settings.thumbnailMode) RefreshVideo(); }
      if (Object.hasOwn(action.settings || {}, 'volumeLeveling') && state.settings.volumeLeveling !== false) RefreshLeveling?.();
      if (['titleCleanupWords', 'weightedShuffle', 'shuffle'].some(key => Object.hasOwn(action.settings || {}, key))) S.sync?.ScheduleExtras();
      S.backgroundMode?.Refresh();
    }
    Emit('state', state);
    if (S.favorites && !['select', 'rename', 'title', 'settings'].includes(action.type)) Emit('favorites', FavoriteIds());
    return state;
  });
  Handle('library:prepare-add', async action => {
    if (action?.type === 'add' && typeof action.urls === 'string') {
      const expanded = await ExpandShortBilibiliURLs(action.urls);
      if (expanded !== action.urls) return S.additionReview.Prepare({ ...action, urls: expanded });
    }
    return S.additionReview.Prepare(action);
  });
  // フォルダ追加時は埋め込みの曲名を優先する。
  Handle('library:prepare-folder', async destinationIds => {
    S.store.Targets(destinationIds);
    const selected = await dialog.showOpenDialog(S.win, { title: 'フォルダから動画・音楽を追加', properties: ['openDirectory'] });
    if (selected.canceled || !selected.filePaths[0]) return null;
    const found = await ScanFolder(selected.filePaths[0]);
    if (!found.files.length) throw new Error('そのフォルダに、追加できる動画・音楽ファイルが見つかりません。');
    const plan = await S.additionReview.PrepareFiles(destinationIds, found.files, { describe: async file => { const tags = await ReadTags(S.ffmpeg, file); return { title: tags.title }; } });
    const notes = [];
    if (found.truncated) notes.push('ファイルが多いため、先頭の2000件までを対象にしました。');
    if (found.skipped) notes.push(`リンク・読めない場所・深い階層の${found.skipped}項目は、飛ばしました。`);
    return { ...plan, warnings: [...(plan.warnings || []), ...notes] };
  });
  Handle('library:prepare-files', async destinationIds => {
    S.store.Targets(destinationIds);
    const selected = await dialog.showOpenDialog(S.win, { title: '動画・音楽ファイルを追加', properties: ['openFile', 'multiSelections'], filters: [{ name: '動画・音楽', extensions: [...MEDIA_EXTENSIONS].map(x => x.slice(1)) }] });
    return selected.canceled ? null : S.additionReview.PrepareFiles(destinationIds, selected.filePaths);
  });
  const PublishLibraryUpdate = state => { SyncPlayingQueue(false); Emit('state', state); if (S.favorites) Emit('favorites', FavoriteIds()); ScheduleAutoDownload?.('library', 1500, true); };
  Handle('library:commit-add', async (id, allowedIds) => {
    const result = await S.additionReview.Commit(id, allowedIds);
    PublishLibraryUpdate(result.state); return result;
  });
  Handle('library:cancel-add', id => { S.additionReview.Cancel(id); return true; });
  Handle('library:transfer', action => {
    const result = S.store.Transfer(action);
    if (result.moved && S.current?.playlistId === action.playlistId && S.current?.entryId === action.entryId) FollowMovedCurrent(result.destinations[0]);
    PublishLibraryUpdate(result.state); return result;
  });
  Handle('library:move-tracks', action => {
    const result = S.store.TransferMany(action);
    const moved = result.mappings.find(m => m.playlistId === S.current?.playlistId && m.entryId === S.current?.entryId);
    if (moved) FollowMovedCurrent(moved.destinations[0]);
    PublishLibraryUpdate(result.state); return result;
  });
  Handle('library:replace-url', async ({ playlistId, entryId, url, applyAll = true } = {}) => {
    const rawURL = String(url || '').trim();
    if (!rawURL) throw new Error('差し替え先のURLを入力してください。');
    const expanded = await ExpandShortBilibiliURLs(rawURL);
    const beforeEntry = structuredClone(S.store.Entry(playlistId, entryId));
    if (beforeEntry.type !== 'bilibili') throw new Error('ローカル曲のURLは差し替えできません。');
    const oldKey = S.playCounts?.KeyOf(beforeEntry) || '';
    const keyOf = S.store.IdentityKey();
    const oldIdentity = keyOf(beforeEntry);
    const beforeMatchCount = applyAll
      ? S.store.data.playlists.reduce((n, p) => n + p.entries.filter(e => e.type === 'bilibili' && keyOf(e) === oldIdentity).length, 0)
      : 1;
    let duration = null;
    try {
      const resolved = await S.biliAccount?.Resolve?.(expanded);
      if (resolved?.video?.duration > 0) duration = resolved.video.duration;
    } catch { /* タイトル/長さ取得に失敗しても、URL構文が有効なら差し替えを続行する */ }
    const state = S.store.Apply({ type: 'replace-url', playlistId, entryId, url: expanded, applyAll: applyAll !== false, ...(duration ? { duration } : {}) });
    const updatedEntry = S.store.Entry(playlistId, entryId);
    const newKey = S.playCounts?.KeyOf(updatedEntry) || '';
    let transferredCounts = 0, transferredFavorite = false;
    if (oldKey && newKey && oldKey !== newKey) {
      transferredCounts = S.playCounts?.TransferKey(oldKey, newKey) || 0;
      const oldStillUsed = S.store.data.playlists.some(p => p.entries.some(e => e.type === 'bilibili' && S.playCounts?.KeyOf(e) === oldKey));
      if (S.favorites?.Has(oldKey)) {
        try {
          S.favorites.Set(newKey, true);
          if (!oldStillUsed) S.favorites.Set(oldKey, false);
          transferredFavorite = true;
        } catch { /* お気に入り引き継ぎ失敗は差し替えを妨げない */ }
      }
      if (S.historyStore) {
        const oldHist = (S.historyStore.items || []).find(item => item.key === oldKey);
        if (oldHist) {
          try { S.historyStore.Add(newKey, oldHist.at || Date.now(), false); } catch { /* 履歴引き継ぎ失敗は差し替えを妨げない */ }
        }
      }
    }
    if (S.current?.playlistId && S.current?.entryId) {
      const liveCurrent = S.store.data.playlists.find(p => p.id === S.current.playlistId)?.entries.find(e => e.id === S.current.entryId);
      if (liveCurrent && liveCurrent.url !== S.current.entry?.url) {
        const wasBilibili = S.current.source === 'bilibili';
        S.current.entry = structuredClone(liveCurrent);
        Emit('current-update', S.current);
        if (wasBilibili && typeof LoadEntry === 'function') {
          try { await LoadEntry(S.current.playlistId, S.current.entryId, S.current.pageMode, { forceNew: true, preserveCount: true }); }
          catch { /* 差し替え自体は確定済み。再読込失敗時はユーザー操作で再試行可能 */ }
        }
      }
    }
    PublishLibraryUpdate(state);
    Emit('extras-updated', { counts: transferredCounts > 0, favorites: transferredFavorite });
    return { state, replacedCount: beforeMatchCount, oldKey, newKey, transferredCounts, transferredFavorite };
  });
  let exporting = false;
  Handle('library:export', async (options = {}) => {
    const mode = ShareMode(options), information = mode === 'information';
    if (exporting) throw new Error('別の出力処理が進行中です。完了後にもう一度お試しください。');
    exporting = true;
    try {
      const result = await dialog.showSaveDialog(S.win, { title: information ? 'プレイリスト情報のみ出力' : 'DLデータを含めて出力',
        defaultPath: `FavecusPlayer-playlists-${information ? 'information' : 'media'}-${new Date().toISOString().slice(0, 10)}.${information ? 'json' : 'zip'}`,
        filters: information ? [{ name: 'プレイリスト情報（JSON）', extensions: ['json'] }, { name: 'ZIPアーカイブ', extensions: ['zip'] }] : [{ name: 'ZIPアーカイブ', extensions: ['zip'] }] });
      return result.canceled ? null : await S.archive.Export(result.filePath, undefined, { mode });
    } finally { exporting = false; }
  });
  Handle('library:import', async () => {
    const result = await dialog.showOpenDialog(S.win, { title: 'プレイリストのJSON・ZIPを選択', properties: ['openFile'], filters: [{ name: 'Favecus Playerのプレイリスト', extensions: ['zip', 'json'] }] });
    return result.canceled || !result.filePaths?.[0] ? null : S.archive.Prepare(result.filePaths[0]);
  });
  Handle('library:import-commit', async (id, ids, options) => { const result = await S.archive.Commit(id, ids, options); PublishLibraryUpdate(result.state); return result; });
  Handle('library:import-cancel', id => S.archive.Cancel(id));
  Handle('library:duration', async (playlistId, entryId) => {
    const entry = S.store.Entry(playlistId, entryId); if (entry.duration) return entry.duration;
    const value = S.offline.Find(entry)?.duration || (entry.type === 'bilibili' ? (await S.biliAccount.Resolve(entry.url)).video?.duration : await LocalDuration(S.ffmpeg, path.join(S.store.media, entry.fileName)));
    if (value > 0) S.store.SetEntryDuration(playlistId, entryId, value);
    return value || null;
  });
};
