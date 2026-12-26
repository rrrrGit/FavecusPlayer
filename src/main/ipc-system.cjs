'use strict';
// IPC：同期・初期状態・再生統計・自動リスト設定・リスト表示設定・ライブラリ点検・ミニプレイヤー
module.exports = function RegisterSystem(ctx) {
  const S = ctx;
  const { Emit, FavoriteIds, Foreground, Handle, LibraryAudit, QueueState, ResumeOffer, SyncPlayingQueue, ViewContext, app, fs, path, shell } = ctx;

  Handle('sync:run', async command => {
    if (!command || typeof command !== 'object' || Array.isArray(command) || typeof command.action !== 'string') throw new Error('対応していない操作です。');
    const kind = command.action;
    if (kind === 'status') return S.sync.Status();
    if (kind === 'configure') S.sync.Configure({ url: command.url, anonKey: command.anonKey });
    else if (kind === 'send-code') await S.sync.SendCode(command.email);
    else if (kind === 'verify') await S.sync.VerifyCode(command.email, command.code);
    else if (kind === 'enable') { const result = await S.sync.Enable(); if (!result.ok) throw new Error(result.error); }
    else if (kind === 'disable') S.sync.Disable();
    else if (kind === 'now') { const result = await S.sync.SyncNow(); if (!result.ok) throw new Error(result.error); }
    else if (kind === 'sign-out') S.sync.SignOut();
    else if (kind === 'reset') S.sync.ResetLink();
    else if (kind === 'unblock') { const result = await S.sync.Unblock(command.mode); if (!result.ok) throw new Error(result.error); }
    else throw new Error('対応していない操作です。');
    return S.sync.Status();
  });

  Handle('app:state', () => ({
    listViews: S.listViews ? S.listViews.All() : {},
    speed: S.speedStore ? S.speedStore.Get() : 1,
    favorites: FavoriteIds(),
    sleep: S.sleepTimer?.State() || { mode: 'off' },
    resume: ResumeOffer(),
    state: S.store.Snapshot(),
    statuses: S.statuses,
    current: S.current,
    playback: S.playback,
    thumbnail: S.thumbnail,
    songCovers: S.songCovers ? S.songCovers.Names() : [],
    queue: QueueState(),
    downloads: S.offline.Snapshot(),
    foreground: Foreground(),
    accounts: S.accountStatus,
    version: app.getVersion(),
    platform: process.platform
  }));

  Handle('autolist:settings', value => (value === undefined || value === null ? S.autoListSettings.Get() : S.autoListSettings.Set(value)));
  Handle('history:clear', () => { S.historyStore.Clear(); return true; });
  Handle('stats:get', () => {
    const stats = S.playCounts.Stats({ topLimit: 20, months: 12 }), byKey = new Map();
    const time = S.playTimeStore ? S.playTimeStore.Stats({ months: 12 }) : { totalSeconds: 0, months: [] };
    const secondsByMonth = new Map(time.months.map(m => [m.month, m.seconds]));
    for (const list of S.store.data.playlists) {
      for (const entry of list.entries) {
        const key = S.playCounts.KeyOf(entry);
        if (key && !byKey.has(key)) byKey.set(key, entry);
      }
    }
    const name = ({ key, count }) => {
      const entry = byKey.get(key);
      return { count, title: entry ? (entry.title || entry.videoId || 'ローカルファイル') : '（ライブラリにない曲）', found: !!entry };
    };
    return {
      total: stats.total,
      totalSeconds: time.totalSeconds,
      months: stats.months.map(m => ({ ...m, seconds: secondsByMonth.get(m.month) || 0 })),
      top: stats.top.map(name),
      thisMonthTop: stats.thisMonthTop.map(name)
    };
  });

  Handle('library:audit', () => {
    let files = [];
    try { files = fs.readdirSync(S.store.media); } catch { /* メディアの置き場がまだない */ }
    return LibraryAudit.Audit(S.store.data, files);
  });

  Handle('list:view-set', (playlistId, view) => {
    S.store.Playlist(String(playlistId));
    const saved = S.listViews.Set(String(playlistId), view);
    Emit('list-views', S.listViews.All());
    SyncPlayingQueue();
    return saved;
  });

  Handle('list:stats', playlistId => {
    const context = ViewContext(), result = {};
    for (const entry of S.store.Entries(String(playlistId))) {
      const savedKind = context.savedKind(entry);
      result[entry.id] = {
        count: context.count(entry),
        favorite: context.favorite(entry),
        saved: entry.type === 'local' || !!savedKind,
        savedKind
      };
    }
    return result;
  });

  Handle('window:mini', () => S.mini.Show());
  Handle('app:taskbar-log', async () => {
    const error = await shell.openPath(path.join(app.getPath('userData'), 'taskbar.log'));
    if (error) throw new Error('診断記録を開けませんでした。一度、下向き矢印から埋め込みを実行してください。');
  });
};
