'use strict';
// IPC：プレイヤー制御・出力デバイス・再生速度・おやすみタイマー・再生ビュー境界およびメディア状態受信
module.exports = function RegisterPlayer(ctx) {
  const S = ctx;
  const {
    AcceptPlayback, AllPlay, ChangeVolume, Command, Emit, ExitVideoFullscreen,
    Handle, MatchesCurrentURL, NormalizeMedia, Notify, ParseBilibili, Play,
    PlayerDiagnostic, ResumeOffer, SecureIPC, SendToPlayer, Shortcut,
    PlayInParent, ShufflePlay, Step, StopPlayer, SyncPlayerExtras, SyncShortcuts,
    ToggleVideoFullscreen, TrustedMediaEvent, ViewBounds, ipcMain, shell
  } = ctx;

  Handle('player:reset-counts', () => { S.playCounts.Reset(); return true; });
  Handle('player:play', (playlistId, entryId) => Play(playlistId, entryId));
  Handle('player:resume-last', () => {
    const saved = S.resumeStore?.Get();
    if (!saved || !ResumeOffer()) throw new Error('前回の続きがありません。');
    return Play(saved.scope, saved.entryId, saved.position > 0 ? { position: saved.position, paused: false } : null);
  });
  Handle('player:play-in-parent', (playlistId, entryId) => PlayInParent(playlistId, entryId));
  Handle('player:shuffle', ShufflePlay);
  Handle('player:fullscreen', () => ToggleVideoFullscreen());
  Handle('player:all', AllPlay);
  Handle('player:command', Command);
  Handle('player:shortcut', Shortcut);
  Handle('player:volume', ChangeVolume);

  Handle('output:get', () => S.outputStore.Get());
  Handle('output:set', label => { const saved = S.outputStore.Set(label); SyncPlayerExtras(); return saved; });

  Handle('player:speed', value => { const speed = S.speedStore.Set(value); SyncPlayerExtras(); Emit('speed', speed); return speed; });
  Handle('player:sleep', command => {
    if (command?.cancel) S.sleepTimer.Cancel();
    else if (command?.song) S.sleepTimer.StartEndOfSong();
    else S.sleepTimer.Start(Number(command?.minutes));
    return S.sleepTimer.State();
  });
  Handle('player:official', () => {
    if (S.current?.entry.type === 'bilibili') return shell.openExternal(ParseBilibili(S.current.entry.url).url);
  });

  ipcMain.on('view:bounds', (event, bounds) => {
    if (!SecureIPC(event) || !bounds || !['x', 'y', 'width', 'height'].every(k => Number.isFinite(bounds[k]) && Math.abs(bounds[k]) < 20000)) return;
    // 画面側が動画を表示しないと報告したとき（モーダル・ホーム・曲モード等）は、拡大を残さない。
    if (S.videoFullscreen && !bounds.visible) ExitVideoFullscreen();
    S.visibleBounds = { x: bounds.x, y: bounds.y, width: bounds.width, height: bounds.height, visible: !!bounds.visible, modalOpen: !!bounds.modalOpen };
    ViewBounds(); SyncShortcuts();
  });

  // ローカル再生画面（favecus://app/local.html）の拡大・画質ボタン。Bilibiliなど外部ページには公開しない（preload側でも同じ条件）。
  const TrustedLocalPlayer = event => TrustedMediaEvent(event) && /^favecus:\/\/app\/local\.html(?:\?|$)/.test(String(event.senderFrame?.url || ''));
  ipcMain.on('media:fullscreen', event => { if (TrustedLocalPlayer(event)) ToggleVideoFullscreen(); });
  ipcMain.on('media:quality', event => {
    if (!TrustedLocalPlayer(event) || S.current?.offline?.kind !== 'video' || !S.current.playlistId || !S.current.entryId) return;
    ExitVideoFullscreen(); Emit('change-quality', { playlistId: S.current.playlistId, entryId: S.current.entryId });
  });
  ipcMain.on('media:shortcut', (event, input) => {
    if (TrustedMediaEvent(event)) void Shortcut(input).catch(error => Notify(error.message));
  });

  let lastMediaError = '', mediaErrorAt = 0;
  ipcMain.on('media:error', (event, message) => {
    if (!TrustedMediaEvent(event)) return;
    const text = String(message).slice(0, 200);
    if (text !== lastMediaError || Date.now() - mediaErrorAt > 10000) {
      lastMediaError = text;
      mediaErrorAt = Date.now();
      PlayerDiagnostic('media-error', { message: text });
      Notify(`[FP-PLAYER-MEDIA-ERROR] ${text}`);
    }
  });
  ipcMain.on('media:health', (event, input) => {
    if (!TrustedMediaEvent(event) || !input) return;
    if (S.current.source === 'bilibili' && !MatchesCurrentURL(input.url)) return;
    S.recovery?.Observe(S.generation, input);
  });
  ipcMain.on('media:state', (event, input) => {
    if (!TrustedMediaEvent(event)) return;
    let data;
    try { data = NormalizeMedia(input, S.current.source); } catch { return; }
    if (S.current.source === 'bilibili' && !MatchesCurrentURL(input.url)) return;
    if (S.current.playlistId) data.title = S.current.entry.title || S.store.CleanTitle(data.title) || S.current.entry.videoId || 'ローカル動画';
    if (S.current.playlistId && S.current.source !== 'local' && !S.current.entry.title && data.title !== S.current.entry.videoId && data.title.length > 1) {
      try {
        S.store.Apply({ type: 'title', playlistId: S.current.playlistId, entryId: S.current.entryId, title: data.title });
        S.current.entry.title = S.store.Entry(S.current.playlistId, S.current.entryId).title;
        Emit('current-update', S.current); Emit('state', S.store.Snapshot());
      } catch {}
    }
    if (data.duration > 0 && S.current?.playlistId && Math.abs((S.current.entry.duration || 0) - data.duration) > 1) {
      const prevDuration = S.current.entry.duration;
      try {
        if (S.store.SetEntryDuration(S.current.playlistId, S.current.entryId, data.duration)) {
          S.current.entry.duration = S.store.Entry(S.current.playlistId, S.current.entryId).duration;
          Emit('duration', { entryId: S.current.entryId, duration: S.current.entry.duration });
        }
      } catch {
        if (S.current?.entry) S.current.entry.duration = prevDuration;
      }
    }
    AcceptPlayback(data);
    if (data.ended && S.current.playlistId) {
      SendToPlayer('media:command', { type: 'pause' });
      if (S.sleepTimer?.ConsumeEndOfSong()) return; // 「曲の終わりまで」：次の曲へ進まず、ここで止める
      void Step(1, true).catch(error => { StopPlayer(); Notify(error.message); });
    }
  });
};
