'use strict';
const { app, BrowserWindow, WebContentsView, ipcMain, dialog, shell, session, protocol, net, Menu, Notification, nativeImage, crashReporter, powerSaveBlocker, safeStorage, globalShortcut } = require('electron');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const fs = require('node:fs');
const { randomUUID, randomInt } = require('node:crypto');
const { Store, MEDIA_NAME, ValidateLibrary } = require('./core/library/store.cjs');
const { LibraryMediaKey } = require('./core/library/library-identity.cjs');
const { SyncService, StoreAdapter } = require('./core/sync/sync-service.cjs');
const { LanShare } = require('./core/transfer/lan-share.cjs');
const { SessionVault } = require('./core/sync/sync-storage.cjs');
const { LocalDuration } = require('./core/media/media-duration.cjs');
const { LibraryArchive } = require('./core/transfer/library-archive.cjs');
const { ShareMode } = require('./core/transfer/library-share.cjs');
const { Queue } = require('./core/playback/queue.cjs');
const { PlayCounts } = require('./core/playback/play-counts.cjs');
const { ShuffleTime } = require('./core/playback/play-history.cjs');
const Keys = require('./ui/keybindings.js');
const { DriveURL } = require('./core/desktop/releases.cjs');
const { OfflineLibrary } = require('./core/downloads/offline-library.cjs');
const { DownloadFetch } = require('./core/downloads/download-fetch.cjs');
const { BilibiliDownloadSource } = require('./core/bilibili/bilibili-download.cjs');
const { BackgroundMode } = require('./core/desktop/background-mode.cjs');
const { AdditionReview } = require('./core/library/addition-review.cjs');
const { ExpandShortBilibiliURLs } = require('./core/bilibili/short-url.cjs');
const { ThumbarController } = require('./core/desktop/thumbar.cjs');
const { TrackNotice } = require('./core/desktop/track-notice.cjs');
const { AutoDownloadStore } = require('./core/downloads/auto-downloads.cjs');
const { StillImageCache } = require('./core/downloads/still-image-cache.cjs');
const { DetectStillImageVideo } = require('./core/media/still-image.cjs');
const { BilibiliBrowser } = require('./core/bilibili/bilibili-browser.cjs');
const { PlayerRecovery } = require('./core/playback/player-recovery.cjs');
const { StartCrashDiagnostics } = require('./core/desktop/crash-diagnostics.cjs');
const { MediaChannel } = require('./core/media/media-channel.cjs');
const { PlayerURL, ParseBilibili, IsAllowedRemote, MEDIA_EXTENSIONS } = require('./core/bilibili/urls.cjs');
const { SameVideo } = require('./core/media/media-identity.cjs');
const { DiscordPresence, BuildActivity } = require('./core/desktop/discord.cjs');
const { NormalizeMedia } = require('./core/playback/playback.cjs');
const { MiniPlayer } = require('./core/desktop/mini-player.cjs');
const { MediaResponse } = require('./core/storage/files.cjs');
const { ConvertWma } = require('./core/transfer/audio-import.cjs');
const { BilibiliAccount } = require('./core/bilibili/bilibili.cjs');
const { Thumbnails, SmallImage, SceneImage, RemoteImage } = require('./core/media/thumbnail.cjs');
const { ThumbnailPicker } = require('./core/media/thumbnail-picker.cjs');
const { ScenePicks } = require('./core/media/scene-picks.cjs');
const { SongCovers } = require('./core/media/song-covers.cjs');
const { ThumbnailRefresh } = require('./core/downloads/thumbnail-refresh.cjs');
const { DownloadDiagnostic } = require('./core/downloads/download-errors.cjs');
const { ImproveDownloadedThumbnail, SharpScene, IsOfficialCover } = require('./core/media/dash-frame.cjs');
const { SharedCoverStore, CoverBatch } = require('./core/media/shared-cover-store.cjs');
const { SleepTimer } = require('./core/playback/sleep-timer.cjs');
const { ResumeStore } = require('./core/playback/resume-point.cjs');
const AutoListsCore = require('./core/library/auto-lists.cjs');
const PlaybackSpeed = require('./core/playback/playback-speed.cjs');
const MediaKeys = require('./core/desktop/media-keys.cjs');
const EntryView = require('./ui/entry-view.js');
const Tree = require('./ui/library-tree.js');
const LibraryAudit = require('./core/library/library-audit.cjs');
const { ScanFolder } = require('./core/transfer/folder-scan.cjs');
const { ReadTags } = require('./core/media/media-tags.cjs');
const { OutputDeviceStore } = require('./core/playback/output-device.cjs');
const { HistoryStore } = require('./core/playback/play-history-store.cjs');
const { PlayTimeStore } = require('./core/playback/play-time-store.cjs');
const { AutoListSettingsStore } = require('./core/library/auto-list-settings-store.cjs');
const { ListViewStore } = require('./core/library/list-views.cjs');
const { TrashStore } = require('./core/library/trash-store.cjs');
const { LoudnessStore } = require('./core/playback/loudness.cjs');
const { FavoriteStore } = require('./core/library/favorites.cjs');
const { APP_ID, ConfigureTaskbar, PreviousInstallRoots } = require('./core/desktop/windows-identity.cjs');

protocol.registerSchemesAsPrivileged([{ scheme: 'favecus', privileges: { standard: true, secure: true, supportFetchAPI: true, stream: true } }]);
app.setName('Favecus Player');
const isSmoke = process.argv.includes('--smoke-test');
let win, store, presence, remoteView, mini, volumeSaveTimer, backgroundMode, sync, lan, thumbar, trackNotice, autoDownloads, stillImageCache, autoDownloadTimer = null, autoDownloadPaused = false;
const autoDownloadAttempted = new Set();
let viewVisible = false;
let current = null, playback = null;
let thumbnails, songCovers = null, thumbnailPicker = null, thumbnailRefresh = null, sharedCovers = null, coverBatch = null, thumbnail = null, sleepTimer = null, resumeStore = null, trashStore = null, loudness = null, songGain = 1, favorites = null, speedStore = null, mediaKeys = null, listViews = null, historyStore = null, playTimeStore = null, autoListSettings = null, outputStore = null;
let visibleBounds = { x: 0, y: 0, width: 0, height: 0, visible: false };
let statuses = { discord: { code: 'off', text: 'Discord連携はオフです' }, taskbar: { code: 'off', text: '下向き矢印を押すと埋め込みを試します' } };
let playCounts;
// シャッフルの重み：最終再生順位と区分別回数中央値から算出（共通の規則：shuffle-weight.cjs）
function ShuffleStats(entries) {
  if (store?.data.settings.weightedShuffle === false) return null;
  return entries.map(entry => {
    const key = playCounts?.KeyOf(entry);
    return { count: playCounts?.Count(entry) || 0, favorite: !!key && !!favorites?.Has(key), playedAt: ShuffleTime(historyStore?.state, key) };
  });
}
function IsFavorite(entry) { const key = playCounts?.KeyOf(entry); return !!key && !!favorites?.Has(key); }
// お気に入りの曲の、登録曲ID（画面の表示用。同じメディアの曲は、すべて）。
function FavoriteIds() {
  const ids = [];
  for (const list of store?.data.playlists || []) for (const entry of list.entries) if (IsFavorite(entry)) ids.push(entry.id);
  return ids;
}
let queue = new Queue(null, null, randomInt, ShuffleStats);
const playbackMetadata = new Map(), metadataPending = new Map(), officialPreferred = new Set();
let generation = 0, loadRequest = 0, lastPlayerCommand = null, nativeDiagnostics;
let biliAccount, additionReview, biliBrowser, recovery, archive, helpWindow, offline;
let accountRefresh = null, accountStatus = {}, accountCheckedAt = 0;
const accountWindows = new Map();
const mediaChannels = new WeakMap();
const Emit = (type, value) => {
  if (win && !win.isDestroyed()) {
    win.webContents.send('app:event', { type, value });
    if (store && ['state', 'current', 'current-update'].includes(type)) win.webContents.send('app:event', { type: 'queue', value: QueueState() });
  }
  if (store && (type === 'state' || type === 'list-views') && !current) UpdateThumbar();
  mini?.Update();
};
// 自動リスト（よく聴く曲・最近追加した曲・未再生）。保存せず、その都度、共通の規則（core/library/auto-lists.cjs）で選ぶ。
// 再生するときは、そのときの曲の並び（スナップショット）を再生範囲（auto:…）にする。再生回数が増えても、再生中の並びは変わらない。
const AUTO_NAMES = { 'auto:frequent': 'よく聴く曲', 'auto:recent': '最近追加した曲', 'auto:unplayed': '未再生', 'auto:favorites': 'お気に入り', 'auto:history': '最近聴いた曲' };
const autoSnapshots = new Map();
function BuildAutoLists() {
  const keys = {}, counts = {};
  for (const list of store.data.playlists) for (const entry of list.entries) {
    const key = playCounts?.KeyOf(entry);
    if (key) { keys[entry.id] = key; if (!(key in counts)) counts[key] = playCounts.Count(entry); }
  }
  // 件数・条件は、自動リストの設定（この端末内。既定は、これまでの動き）。最近聴いた曲は、再生履歴から。
  const settings = autoListSettings ? autoListSettings.Get() : null;
  return AutoListsCore.Select({ library: store.data, keys, counts, favorites: favorites ? favorites.List() : [], history: historyStore ? historyStore.Keys(500) : [], ...(settings ? { limits: settings.limits, frequentMin: settings.frequentMin, recentDays: settings.recentDays } : {}) });
}
function AutoEntries(kind) {
  const scope = `auto:${kind}`;
  if (!AUTO_NAMES[scope]) throw new Error('自動リストの種類が正しくありません。');
  const selected = BuildAutoLists()[kind] || [];
  if (!selected.length) { autoSnapshots.set(scope, []); return []; }
  const wanted = new Set(selected.map(item => item.id)), owners = new Map();
  for (const list of store.data.playlists) for (const entry of list.entries) if (wanted.has(entry.id) && !owners.has(entry.id)) owners.set(entry.id, { ...entry, playlistId: list.id });
  const entries = selected.map(item => owners.get(item.id)).filter(Boolean);
  autoSnapshots.set(scope, entries);
  return entries;
}
// 並べ替え・絞り込みの材料（再生回数・お気に入り・保存済み）。表示（list:stats）と再生順の両方が、同じ規則（ui/entry-view.js）を使う。
const ViewContext = () => ({ count: entry => playCounts?.Count(entry) || 0, favorite: entry => IsFavorite(entry), savedKind: entry => offline?.Find(entry)?.kind, saved: entry => entry.type === 'local' || !!offline?.Find(entry) });
// リストの曲を、そのリストに選んだ並べ替え・絞り込みの順にする（選んでいなければ、保存した順のまま。すべて（*）は対象外）。
// 画面と同じ規則：リストごとに、そのリスト自身の曲へ、そのリスト自身の選択を適用し、リストの順（親→子）に並べる。
const ArrangedEntries = scope => {
  if (scope === '*' || !listViews) return store.Entries(scope);
  const context = ViewContext(), result = [];
  for (const list of Tree.Walk(store.data, [scope])) {
    const rows = list.entries.map(entry => ({ ...entry, playlistId: list.id })), view = listViews.Get(list.id);
    result.push(...(view ? EntryView.Apply(rows, view, context) : rows));
  }
  return result;
};
// 再生中の曲が、並べ替え・絞り込みから外れても（未再生だけ、などで、再生すると外れる）、再生の範囲から消さない（先頭に置いて続ける）。
const KeepCurrent = (scope, list) => {
  if (!current || scope === '*' || list.some(entry => entry.id === current.entryId)) return list;
  const raw = store.Entries(scope).find(entry => entry.id === current.entryId);
  return raw ? [raw, ...list] : list;
};
const AutoScopeEntries = scope => {
  const idsByPlaylist = new Map(store.data.playlists.map(p => [p.id, new Set(p.entries.map(x => x.id))]));
  return (autoSnapshots.get(scope) || []).filter(e => idsByPlaylist.get(e.playlistId)?.has(e.id));
};
const ScopeEntries = scope => AUTO_NAMES[scope]
  ? AutoScopeEntries(scope)
  : KeepCurrent(scope, ArrangedEntries(scope));
const CanPlay = entry => !!entry && (entry.type !== 'local' || fs.existsSync(path.join(store.media, entry.fileName)));
// ファイルのない曲で止まらないよう、再生できる曲に当たるまで送る（飛ばした曲は、再生済みの履歴に入れず、この周ではもう流さない）。ひと回りしてもなければ、そのまま返す。
function SkipMissing(target, id, direction, repeat) {
  let skipped = 0;
  for (let left = target.ids.length + target.available.length + target.extra.size; id && left > 0 && !CanPlay(target.catalog.get(id)); left--) {
    id = target.Move(direction, repeat); skipped++;
    if (id) target.history.pop();
  }
  return { id, skipped };
}
const FirstPlayable = entries => entries.find(CanPlay) || entries[0];
async function StartShuffled(scope, entries) {
  if (!entries.length) throw new Error('再生する曲がありません。');
  const nextQueue = new Queue(null, null, randomInt, ShuffleStats), drawn = nextQueue.ShuffleStart(scope, entries), first = SkipMissing(nextQueue, drawn, 1, 'off').id || drawn, selected = entries.find(e => e.id === first);
  PlayableEntry(selected.playlistId, first);
  const previousQueue = queue.Clone(), previousSettings = { shuffle: store.data.settings.shuffle, repeat: store.data.settings.repeat };
  const settings = { shuffle: true };
  if (store.data.settings.repeat === 'one') settings.repeat = 'off';
  const state = store.Apply({ type: 'settings', settings }); queue = nextQueue; Emit('state', state);
  if (!previousSettings.shuffle) sync?.ScheduleExtras();
  const request = loadRequest;
  try { return await LoadEntry(selected.playlistId, first); }
  catch (error) {
    if (loadRequest > request + 1) throw error;
    queue = previousQueue;
    try { const restored = store.Apply({ type: 'settings', settings: previousSettings }); Emit('state', restored); } catch {}
    Emit('queue', QueueState());
    throw error;
  }
}
async function RunWithQueueRollback(previousQueue, fn) {
  const request = loadRequest;
  try { return await fn(); }
  catch (error) { if (loadRequest <= request + 1) { queue = previousQueue; Emit('queue', QueueState()); } throw error; }
}
async function AutoPlay(kind, entryId, shuffled) {
  const entries = AutoEntries(kind), scope = `auto:${kind}`;
  if (shuffled) return StartShuffled(scope, entries);
  if (!entries.length) throw new Error('再生する曲がありません。');
  const selected = entries.find(e => e.id === entryId) || FirstPlayable(entries);
  PlayableEntry(selected.playlistId, selected.id);
  const previousQueue = queue.Clone();
  queue.Start(scope, entries, selected.id, store.data.settings.shuffle);
  return RunWithQueueRollback(previousQueue, () => LoadEntry(selected.playlistId, selected.id));
}
// 最近削除に保管中の曲も、保存済みメディアの整理では「参照されている」ものとして数える（元に戻したときに、保存済みの動画・音声が残るように）。
function WithTrashedEntries(data) {
  const extra = trashStore?.Entries() || [];
  if (!data || !Array.isArray(data.playlists) || !extra.length) return data;
  return { ...data, playlists: [...data.playlists, { id: 'trash', name: 'trash', entries: extra, childIds: [] }] };
}
// 以前に保存した曲は起動後に順番に測る。再生時は記録を読むだけ。
let audioScan = 0;
const savedAudioPaths = new Set(), audioPins = new Set();
async function PrepareSavedAudio() {
  const scan = ++audioScan;
  savedAudioPaths.clear();
  for (const record of offline.records.values()) savedAudioPaths.add(path.resolve(offline.directory, record.file));
  for (const token of [...offline.records.keys()]) {
    await new Promise(resolve => setImmediate(resolve));
    if (scan !== audioScan) return;
    const record = offline.File(token);
    if (!record || loudness.Cached(record.path) !== null) continue;
    const release = offline.Pin(record); audioPins.add(release);
    try { await loudness.GainFor(record.path); } catch {} finally { audioPins.delete(release); release(); }
  }
}
// 測定中の保護で保存先の変更を断らないよう、先に走査を止めて保護を外す（変更後の一覧の通知で、新しい保存先を測り直す）。
function SetDownloadDirectory(directory) {
  audioScan++;
  for (const release of audioPins) release();
  audioPins.clear();
  try { return offline.SetDirectory(directory); }
  catch (error) { void PrepareSavedAudio().catch(() => {}); throw error; }
}
async function LevelCurrent(request, file, saved) {
  if (!file || !loudness || store.data.settings.volumeLeveling === false) return;
  try {
    const gain = saved ? loudness.Cached(file) ?? 1 : await loudness.GainFor(file);
    if (request === loadRequest && gain !== songGain) { songGain = gain; SetVolume(); }
  } catch { /* 測れなくても、再生は妨げない */ }
}
function RefreshLeveling() {
  if (!current || !store || store.data.settings.volumeLeveling === false) return;
  const saved = current.offline ? offline?.File(current.offline.token) : null;
  const file = saved?.path || (current.entry?.type === 'local' ? path.join(store.media, current.entry.fileName) : null);
  if (file) void LevelCurrent(loadRequest, file);
}
function QueueState() {
  if (!current?.playlistId) return null;
  const scope = queue.playlistId, entries = ScopeEntries(scope), nextId = queue.Peek(store.data.settings.repeat);
  const next = entries.find(entry => entry.id === nextId) || queue.catalog.get(nextId); // 「次に再生」で足した、ほかのリストの曲も
  const timeline = queue.Timeline(store.data.settings.repeat);
  const byId = new Map(entries.map(e => [e.id, e]));
  const describe = id => { const e = byId.get(id) || queue.catalog.get(id); return e ? { id, playlistId: e.playlistId, title: e.title || e.videoId || 'ローカルファイル', duration: Number(e.duration) > 0 ? Number(e.duration) : 0 } : { id, title: '一覧から削除された曲', duration: 0 }; };
  return { playlistId: scope, name: scope === '*' ? '全プレイリスト' : AUTO_NAMES[scope] || store.data.playlists.find(p => p.id === scope)?.name || '', shuffle: queue.shuffle, repeat: store.data.settings.repeat,
    editableUpcoming: queue.Upcoming().length,
    timeline: { history: timeline.history.map(describe), current: timeline.current ? describe(timeline.current) : null, upcoming: timeline.upcoming.map(describe) },
    next: next ? { id: next.id, playlistId: next.playlistId, title: next.title || next.videoId || 'ローカルファイル', index: entries.indexOf(next) + 1 } : null }; // index：この範囲にない曲は0
}
function Foreground() { return !!win && !win.isDestroyed() && win.isFocused?.() !== false && win.isVisible?.() !== false && !win.isMinimized?.(); }
function UpdateForeground(value = Foreground()) { backgroundMode?.SetForeground(value); Emit('foreground', value); SyncShortcuts(); }
function LivePlayer() { const wc = remoteView?.webContents; return wc && !wc.isDestroyed() ? wc : null; }
function SendToPlayer(channel, value) {
  if (!remoteView?.navigationReady) return false;
  const wc = LivePlayer(); return !!wc && !!mediaChannels.get(wc)?.Send(channel, value);
}
function SuspendPlayer() {
  if (!remoteView) return;
  remoteView.navigationReady = false;
  const wc = remoteView.webContents;
  if (wc) mediaChannels.get(wc)?.Suspend();
}
function SyncShortcuts() { SendToPlayer('media:shortcuts', { bindings: store?.data.settings.keybindings, enabled: Foreground() && !visibleBounds.modalOpen }); }
const ensuredDiagnosticDirs = new Set();
function EnsureDiagnosticDir(directory) {
  if (ensuredDiagnosticDirs.has(directory)) return;
  fs.mkdirSync(directory, { recursive: true });
  ensuredDiagnosticDirs.add(directory);
}
function DownloadDiagnosticLog(record) {
  try {
    const directory = process.env.FAVECUS_INSTALL_ROOT ? path.join(process.env.FAVECUS_INSTALL_ROOT, 'runtime/logs') : app.getPath('userData');
    EnsureDiagnosticDir(directory); const file = path.join(directory, 'download-diagnostics.jsonl');
    if (fs.existsSync(file) && fs.statSync(file).size > 2 * 1024 * 1024) fs.renameSync(file, `${file}.previous`);
    fs.appendFileSync(file, JSON.stringify({ version: app.getVersion(), ...record }) + '\n');
  } catch {}
}
function PlayerDiagnostic(reason, details = {}) {
  try {
    nativeDiagnostics?.Annotate({ event: reason, generation, source: current?.source, video: current?.entry.videoId, part: current?.entry.part, command: lastPlayerCommand });
    const memory = process.memoryUsage?.();
    const logs = process.env.FAVECUS_INSTALL_ROOT ? path.join(process.env.FAVECUS_INSTALL_ROOT, 'runtime/logs') : app.getPath('userData');
    EnsureDiagnosticDir(logs); const file = path.join(logs, 'player-diagnostics.jsonl');
    if (fs.existsSync(file) && fs.statSync(file).size > 512 * 1024) fs.renameSync(file, `${file}.old`);
    fs.appendFileSync(file, JSON.stringify({ at: new Date().toISOString(), version: app.getVersion(), runId: process.env.FAVECUS_RUN_ID || null, eventCode: `FP-PLAYER-${reason.toUpperCase()}`, reason, generation, source: current?.source, saved: !!current?.offline, lastCommand: lastPlayerCommand, attempt: current?.recoveryAttempt || 0, videoId: current?.entry.videoId, part: current?.entry.part, official: !!current?.officialPlayer, memory, ...details }) + '\n');
  } catch {}
}
function TrustedMediaEvent(event) {
  try { const wc = LivePlayer(); return !!wc && remoteView.navigationReady && !!current && event.sender === wc && event.senderFrame === wc.mainFrame; } catch { return false; }
}
async function Shortcut(input) {
  if (!Foreground() || visibleBounds.modalOpen) return false;
  const action = Keys.Action(store.data.settings.keybindings, input); if (!action) return false;
  if (action === 'volumeUp' || action === 'volumeDown') await ChangeVolume(Math.round((store.data.settings.volume + (action === 'volumeUp' ? .02 : -.02)) * 100) / 100);
  else if (action === 'toggle' && !current && input.scope === '*') await AllPlay(false);
  else { if (['next', 'previous', 'toggle'].includes(action)) Emit('shortcut-follow', true); await Command({ forward: 'forward-ten', backward: 'back-ten' }[action] || action); }
  return true;
}

const Notify = text => Emit('notice', text);
function Status(kind, code, text) { statuses[kind] = { code, text }; Emit('status', statuses); }
function ViewBounds() {
  if (!LivePlayer() || !win || win.isDestroyed()) return;
  const [width, height] = win.getContentSize();
  // 拡大中でも、モーダル・曲モード・音声のみ・再生なしのときは拡大を解除する（古い拡大状態を残さない）。
  if (videoFullscreen && (visibleBounds.modalOpen || store?.data.settings.thumbnailMode || current?.offline?.kind === 'audio' || !current)) { ExitVideoFullscreen(); return; }
  const b = videoFullscreen ? { x: 0, y: 0, width, height, visible: true } : visibleBounds;
  const x = Math.min(width, Math.max(0, Math.ceil(b.x))), y = Math.min(height, Math.max(0, Math.ceil(b.y)));
  const bounds = { x, y, width: Math.max(0, Math.min(width, Math.floor(b.x + b.width)) - x), height: Math.max(0, Math.min(height, Math.floor(b.y + b.height)) - y) };
  const visible = !!b.visible && !store?.data.settings.thumbnailMode && current?.offline?.kind !== 'audio' && bounds.width > 0 && bounds.height > 0;
  remoteView.setBounds(bounds); remoteView.setVisible(visible);
  if (visible && !viewVisible) RefreshVideo();
  viewVisible = visible;
}
// 動画の拡大（画面全体）。状態はmainだけが持つ。HTMLの全画面（Bilibili自身のボタン）・アプリ内の拡大ボタン・ローカル再生画面の拡大ボタンのどれからでも同じ状態へ入り、
// Esc・動画の入れ替え・モーダル・曲モード・ウィンドウの非表示/全画面解除で必ず解除する。
function EnterVideoFullscreen(byApp) {
  const wc = LivePlayer();
  if (videoFullscreen) return true;
  if (!wc || !win || win.isDestroyed() || !viewVisible || visibleBounds.modalOpen || store?.data.settings.thumbnailMode || current?.offline?.kind === 'audio') return false;
  videoFullscreen = true; fullscreenHtml = byApp ? null : wc;
  if (byApp && !win.isFullScreen()) { fullscreenByApp = true; win.setFullScreen(true); }
  ViewBounds(); try { wc.focus(); } catch {}
  return true;
}
function ExitVideoFullscreen() {
  if (!videoFullscreen) return;
  videoFullscreen = false;
  // Bilibili自身のHTML全画面で入っていた場合は、ページ側の全画面（とElectronが行ったウィンドウの全画面）も解除する。Escを横取りしているため、ここで解除しないと残る。
  const html = fullscreenHtml; fullscreenHtml = null;
  if (html && !html.isDestroyed()) html.executeJavaScript('document.fullscreenElement && document.exitFullscreen()').catch(() => {});
  if (fullscreenByApp) { fullscreenByApp = false; if (win && !win.isDestroyed() && win.isFullScreen()) win.setFullScreen(false); }
  ViewBounds();
}
const ToggleVideoFullscreen = () => { if (videoFullscreen) ExitVideoFullscreen(); else EnterVideoFullscreen(true); return videoFullscreen; };
// 曲モード・非表示から動画モードへ戻したあと、音は進むのに映像だけが止まる状態が稀に起きる（実ElectronのBilibili再生で確認。再現は不安定）。
// 戻した少し後に、映像のフレームが進んでいるかを再生ビュー内で数え、止まっていれば既存の復旧（公式プレイヤーへ切り替えて同じ位置から再開）へつなぐ。
const FRAME_PROBE = `new Promise(resolve => { const v = document.querySelector('video'); if (!v || v.paused || v.ended || typeof v.requestVideoFrameCallback !== 'function') { resolve(true); return; }
  let frames = 0, running = true; const tick = () => { if (!running) return; frames++; v.requestVideoFrameCallback(tick); }; v.requestVideoFrameCallback(tick); const start = v.currentTime;
  setTimeout(() => { running = false; resolve(frames >= 4 || v.currentTime - start < .5); }, 1500); })`;
const frameChecks = new WeakMap();
function VerifyVideoFrames(view) {
  const wc = view?.webContents;
  if (!wc || wc.isDestroyed() || current?.source !== 'bilibili' || current.pageMode) return;
  clearTimeout(frameChecks.get(view)); // 連続した復帰（表示・フォーカス・曲モード解除）では、最後の復帰から数える
  const timer = setTimeout(async () => {
    frameChecks.delete(view);
    const live = () => remoteView === view && viewVisible && !store?.data.settings.thumbnailMode && !wc.isDestroyed() && win && !win.isDestroyed() && win.isVisible() && !win.isMinimized();
    const token = generation;
    // 復旧は一度しか使えないため、誤検知で使い切らないよう、間をおいて2回続けて止まっているときだけ復旧する。
    for (let attempt = 0; attempt < 2; attempt++) {
      if (!live() || token !== generation) return;
      let ok = true;
      try { ok = await wc.executeJavaScript(FRAME_PROBE); } catch { return; }
      if (ok !== false) return;
      if (attempt === 0) await new Promise(resolve => setTimeout(resolve, 1500));
    }
    if (!live() || token !== generation) return;
    PlayerDiagnostic('frame-stall'); recovery?.Trigger(token, 'frame-stall');
  }, 2500);
  timer.unref?.(); frameChecks.set(view, timer);
}
function RefreshVideo() {
  const view = remoteView, wc = view?.webContents;
  if (!view?.navigationReady || !wc || wc.isDestroyed() || store?.data.settings.thumbnailMode) return;
  wc.invalidate?.(); SendToPlayer('media:command', { type: 'refresh-display' });
  VerifyVideoFrames(view);
}
const retiredPlayers = new Map(), playbackRoutes = new Map(); let quitting = false, sessionEnding = false, sessionTimer = null, presenceTimer = null;
let videoFullscreen = false, fullscreenByApp = false, fullscreenHtml = null;
function DisposePlayer(view) {
  const retired = retiredPlayers.get(view);
  if (!retired || retired.closing) return;
  clearImmediate(retired.timer); retired.closing = true;
  const wc = retired.contents;
  try { if (win && !win.isDestroyed()) win.contentView.removeChildView(view); } catch (error) { PlayerDiagnostic('detach-failed', { message: error.message }); }
  try { if (wc && !wc.isDestroyed()) wc.close({ waitForBeforeUnload: false }); }
  catch (error) { retired.closing = false; PlayerDiagnostic('close-failed', { message: error.message }); }
  // close中にview.webContentsが消えるため、取得済みの参照だけを使う。
  if (!wc || wc.isDestroyed()) { const release = view.releaseOffline; view.releaseOffline = null; release?.(); retiredPlayers.delete(view); }
}
function CloseView() {
  ExitVideoFullscreen();
  generation++; viewVisible = false; recovery?.Cancel();
  const old = remoteView; remoteView = null;
  if (!old) return;
  clearTimeout(frameChecks.get(old)); frameChecks.delete(old);
  old.navigationReady = false;
  const wc = old.webContents;
  if (wc && !wc.isDestroyed()) {
    mediaChannels.get(wc)?.Suspend();
    try { wc.setAudioMuted(true); } catch {}
  }
  // Viewの切り離しもIPC・終了イベントから抜けた後に行う。
  retiredPlayers.set(old, { contents: wc, closing: false, timer: quitting ? null : setImmediate(() => DisposePlayer(old)) });
  if (quitting) DisposePlayer(old);
}
function LookupMetadata(entry) {
  if (entry?.type !== 'bilibili') return null;
  if (playbackMetadata.has(entry.videoId)) return playbackMetadata.get(entry.videoId);
  const alias = (store?.data.videoAliases || []).find(pair => pair.bvid === entry.videoId || `av${pair.aid}` === entry.videoId);
  if (!alias) return null;
  return playbackMetadata.get(alias.bvid) || playbackMetadata.get(`av${alias.aid}`) || null;
}
function UpdatePresence() {
  const internal = playback && Date.now() - playback.receivedAt < 15000 ? playback : null;
  const entry = current?.entry, details = LookupMetadata(entry);
  const thumbnailURL = internal && store.data.settings.discordThumbnail
    ? (details?.pic || (current?.offline && offline?.File(current.offline.token)?.thumbnailURL) || null)
    : null;
  presence?.SetActivity(BuildActivity(internal ? { ...internal, source: entry?.type || internal.source, thumbnailURL, videoURL: store.data.settings.discordVideoLink && entry?.type === 'bilibili' ? entry.url : null } : null, store.data.settings.hideWhenPaused, Date.now(), store.data.settings.discordImageKey, store.data.settings.discordThumbnailSize));
}
// 裏で選び直した画像を、開いている画面に反映する。
function ThumbnailReplaced(record) {
  const keyOf = LibraryMediaKey(store.data.videoAliases), key = keyOf({ type: 'bilibili', url: record.url });
  Emit('thumbnails', store.data.playlists.flatMap(p => p.entries).filter(entry => entry.type === 'bilibili' && keyOf(entry) === key).map(entry => entry.id));
  if (current?.offline && current.entry?.type === 'bilibili' && keyOf(current.entry) === key) void LoadThumbnail();
}
let thumbnailLoads = 0; // 画像を読み直すたびに増える番号。前の読み込みが後から終わっても、新しい画像を上書きさせない
async function LoadThumbnail() {
  try {
    if (!current || (!store.data.settings.thumbnailMode && current.offline?.kind !== 'audio') || !thumbnails) return;
    if (current.offline) {
      const image = offline?.Cover(current.offline.token);
      thumbnail = { entryId: current.entryId, image, pending: false }; Emit('thumbnail', thumbnail); return;
    }
    const gen = generation, load = ++thumbnailLoads;
    const active = () => !!current && generation === gen && load === thumbnailLoads && store.data.settings.thumbnailMode;
    if (!thumbnails.HasCached?.(current.entry)) {
      thumbnail = { entryId: current.entryId, image: null, pending: true }; Emit('thumbnail', thumbnail);
    }
    const image = await thumbnails.Get(current.entry, active);
    if (!active()) return;
    thumbnail = { entryId: current.entryId, image, pending: false }; Emit('thumbnail', thumbnail);
  } catch {}
}
function ScheduleAutoDownload(reason = 'auto', delayMs = 1500, resetPause = false) {
  if (isSmoke || quitting || !autoDownloads || !offline || !store) return;
  if (resetPause) {
    autoDownloadPaused = false;
    if (reason === 'setting') autoDownloadAttempted.clear();
  }
  if (autoDownloadPaused) return;
  if (autoDownloadTimer) { clearTimeout(autoDownloadTimer); autoDownloadTimer = null; }
  autoDownloadTimer = setTimeout(() => {
    autoDownloadTimer = null;
    if (isSmoke || quitting || autoDownloadPaused || !autoDownloads || !offline || !store) return;
    if (offline.controller || offline.estimateController) return;
    autoDownloads.Prune(store.data.playlists.map(p => p.id));
    const batch = autoDownloads.NextPendingBatch(store, offline, autoDownloadAttempted, stillImageCache);
    if (!batch || !batch.entries.length) return;
    try {
      offline.Start(batch.entries, { kind: batch.kind, height: batch.height, audioForStillVideo: batch.audioForStillVideo === true, playlistId: batch.playlistId, playlistName: `自動保存：${batch.playlistName}` });
      for (const key of batch.attemptKeys) autoDownloadAttempted.add(key);
    } catch { /* 手動保存の直後や競合時は次トリガーへ委ねる */ }
  }, Math.max(100, delayMs));
  autoDownloadTimer.unref?.();
}
function HasPlayableEntry(scope) {
  if (!store) return false;
  if (scope === '*' || !listViews) return Tree.RawWalk(store.data, scope === '*' ? Tree.Roots(store.data) : [scope]).some(l => l.entries.length > 0);
  const lists = Tree.RawWalk(store.data, [scope]);
  if (lists.every(l => !listViews.Get(l.id))) return lists.some(l => l.entries.length > 0);
  return ArrangedEntries(scope).length > 0;
}
function UpdateThumbar() {
  if (!thumbar || !win || !store) return;
  const active = store.data.playlists.find(p => p.id === store.data.activePlaylistId) || null;
  thumbar.Update(win, { hasTrack: !!current, playing: !!current && playback?.paused === false, canPlay: !!current || !!(active && HasPlayableEntry(active.id)) });
}
let playedBeforeMove = false;
function AcceptPlayback(data) {
  if (data.paused === false && data.position > 0) playedBeforeMove = true;
  playback = data; playCounts?.Observe(data); playTimeStore?.Observe(data); Emit('playback', data); UpdatePresence(); UpdateThumbar();
  if (current?.entryId && store) {
    const playlistName = AUTO_NAMES[queue?.playlistId] || store.data.playlists.find(p => p.id === current.playlistId)?.name || '';
    trackNotice?.Observe({ entryId: current.entryId, title: current.entry?.title || data.title || current.entry?.videoId || '', playlistName, foreground: Foreground(), enabled: store.data.settings.trackChangeNotice === true, paused: data.paused === true });
  }
  // 前回の続きから再生：曲・再生範囲・位置を、この端末にだけ保存する（約10秒ごと・一時停止の瞬間）
  if (current?.playlistId && queue?.playlistId) resumeStore?.Observe({ entryId: current.entryId, playlistId: current.playlistId, scope: AUTO_NAMES[queue.playlistId] ? current.playlistId : queue.playlistId, position: data.position, duration: data.duration }, data.paused === true);
  if (current?.officialPlayer && !data.paused && data.position >= 3) { officialPreferred.add(current.entry.videoId); const season = playbackMetadata.get(current.entry.videoId)?.ugc_season?.id; if (season) officialPreferred.add(`season:${season}`); if (officialPreferred.size > 1000) officialPreferred.delete(officialPreferred.values().next().value); }
}
function StopPlayer() {
  loadRequest++;
  playTimeStore?.Stop();
  CloseView(); current = null; playback = null; thumbnail = null; queue.Clear();
  Emit('current', null); Emit('playback', null); Emit('resume', ResumeOffer()); UpdatePresence(); UpdateThumbar(); trackNotice?.Reset(); backgroundMode?.Refresh();
}
// 「前回の続きから」の案内（再生中でなく、保存した曲がライブラリにあるときだけ）。位置は、規則で補正済み。
function ResumeOffer() {
  const saved = resumeStore?.Get();
  if (!saved || current || !store) return null;
  let entry = null;
  try { entry = ArrangedEntries(saved.scope).find(e => e.id === saved.entryId) || null; } catch {}
  if (!entry) return null;
  return { title: entry.title || entry.videoId || 'ローカル動画', position: saved.position, duration: saved.duration };
}
// factor：おやすみタイマーの終わりの音量の倍率（1＝設定の音量。設定の値は変えない）。
function SetVolume(factor = 1) {
  // 曲ごとの補正とスリープタイマーのフェードを併用する。
  const volume = store.data.settings.volume * factor * (store.data.settings.volumeLeveling === false ? 1 : songGain); biliBrowser?.SetVolume(store.data.settings.volume * factor);
  for (const wc of [remoteView?.webContents, ...[...accountWindows.values()].filter(w => w && !w.isDestroyed()).map(w => w.webContents)].filter(Boolean)) {
    if (!wc.isDestroyed()) {
      const channel = mediaChannels.get(wc);
      wc.setAudioMuted(volume === 0 || !channel?.ready);
      channel?.Send('media:command', { type: 'volume', value: wc === remoteView?.webContents ? volume : store.data.settings.volume * factor, onlineLeveling: wc === remoteView?.webContents && store.data.settings.volumeLeveling !== false });
    }
  }
}
function SyncPlayerExtras() {
  const wc = remoteView?.webContents;
  if (!wc || wc.isDestroyed()) return;
  const channel = mediaChannels.get(wc);
  if (String(wc.getURL?.() || '').startsWith('favecus://app/local.html')) channel?.Send('media:command', { type: 'sink', label: outputStore ? outputStore.Get() : '' }); // 出力デバイス（保存済み・ローカルの再生だけ）
  channel?.Send('media:command', { type: 'rate', value: speedStore ? speedStore.Get() : 1 }); // 再生速度も、読み込み・変更時に合わせ直す
}
function ChangeVolume(value) {
  const next = store.SetVolume(value, { persist: false });
  SetVolume(); Emit('volume', next);
  clearTimeout(volumeSaveTimer);
  volumeSaveTimer = setTimeout(() => { volumeSaveTimer = null; try { store.PersistVolume(); } catch (error) { Notify(`音量を保存できません: ${error.message}`); } }, 150);
  return next;
}
function MiniState() {
  const list = store?.data.playlists.find(p => p.id === store.data.activePlaylistId);
  return { title: playback?.title || current?.entry?.title || current?.entry?.videoId || list?.name || 'Favecus Player',
    artist: current ? (playback?.artist || (current.source === 'local' ? 'ローカルファイル' : 'Bilibili')) : '動画を選んで再生',
    paused: playback?.paused !== false, canToggle: !!current || !!(list && ArrangedEntries(list.id).length), canStop: !!current, canStep: !!current?.playlistId, volume: store?.data.settings.volume ?? 1 };
}
async function Accounts(force = true) {
  if (accountRefresh) return accountRefresh;
  if (!force && Date.now() - accountCheckedAt < 30000) return accountStatus;
  accountRefresh = (async () => {
    let profile;
    try { profile = await biliAccount.Profile(); }
    catch (error) { profile = { loggedIn: false, error: error.message }; }
    accountStatus = { bilibili: profile }; accountCheckedAt = Date.now(); Emit('accounts', accountStatus);
    return accountStatus;
  })();
  try { return await accountRefresh; } finally { accountRefresh = null; }
}

function OpenAccount(source, favorites = false) {
  if (source !== 'bilibili') throw new Error('サービスが正しくありません。');
  const old = accountWindows.get(source);
  if (old && !old.isDestroyed()) {
    if (favorites) {
      void (async () => {
        const p = await biliAccount.Profile();
        const url = p.loggedIn ? `https://space.bilibili.com/${p.uid}/favlist` : 'https://passport.bilibili.com/login';
        if (!old.isDestroyed() && !old.webContents.isDestroyed()) await old.webContents.loadURL(url);
      })().catch(error => Notify(error.message));
    }
    old.focus(); return;
  }
  const account = new BrowserWindow({ width: 1040, height: 800, parent: win, title: 'Bilibili · アカウント', autoHideMenuBar: true,
    webPreferences: { partition: `persist:favecus-${source}`, preload: path.join(__dirname, 'preloads/media.cjs'), nodeIntegration: false, contextIsolation: true, sandbox: true, webSecurity: true } });
  accountWindows.set(source, account);
  const wc = account.webContents;
  const channel = new MediaChannel(wc, { suspended: () => { if (!wc.isDestroyed()) wc.setAudioMuted(true); } });
  mediaChannels.set(wc, channel); wc.setAudioMuted(true);
  wc.setWindowOpenHandler(({ url }) => { if (IsAllowedRemote(url, source)) { channel.Suspend(); wc.loadURL(url).catch(() => {}); } return { action: 'deny' }; });
  for (const event of ['will-navigate', 'will-redirect']) wc.on(event, (e, url) => { if (!IsAllowedRemote(url, source)) e.preventDefault(); });
  wc.on('dom-ready', () => { channel.Ready(); SetVolume(); });
  wc.on('did-finish-load', SetVolume);
  account.on('closed', () => { accountWindows.delete(source); void Accounts().catch(() => {}); });
  const open = async () => {
    let url = 'https://passport.bilibili.com/login';
    if (favorites) { const p = await biliAccount.Profile(); url = p.loggedIn ? `https://space.bilibili.com/${p.uid}/favlist` : url; }
    if (account.isDestroyed() || wc.isDestroyed()) return;
    await wc.loadURL(url);
  };
  void open().catch(error => Notify(error.message));
}
function SecureSession(partition) {
  const s = session.fromPartition(partition);
  s.setPermissionRequestHandler((_contents, permission, callback) => callback(['fullscreen', 'mediaKeySystem'].includes(permission)));
  s.setPermissionCheckHandler((_contents, permission) => ['fullscreen', 'mediaKeySystem'].includes(permission));
  s.on('will-download', event => { event.preventDefault(); Notify('動画の保存は、左下の「動画・音声の保存」から行えます。'); });
}
function MatchesCurrentURL(raw) {
  if (!current?.entry || current.entry.type !== 'bilibili') return false;
  try {
    const entry = current.entry;
    return SameVideo(entry, raw, playbackMetadata.get(entry.videoId));
  } catch { return false; }
}
function MakeView(source, forceNew = false, officialPlayer = false) {
  if (!win || win.isDestroyed()) return null;
  if (!forceNew && current?.source === source && !current.pageMode && current.officialPlayer === officialPlayer && LivePlayer()) {
    generation++; recovery?.Cancel();
    SuspendPlayer(); remoteView.pendingToggle = false;
    remoteView.webContents.setAudioMuted(true);
    remoteView.webContents.stop();
    return remoteView;
  }
  CloseView();
  if (!win || win.isDestroyed()) return null;
  const view = new WebContentsView({ webPreferences: {
    preload: path.join(__dirname, 'preloads/media.cjs'),
    additionalArguments: ['--favecus-start-at-zero', ...(source === 'bilibili' ? ['--favecus-quality-360p'] : []), ...(officialPlayer ? ['--favecus-official-player'] : [])],
    partition: source === 'local' ? undefined : `persist:favecus-${source}`,
    nodeIntegration: false, contextIsolation: true, sandbox: true,
    webSecurity: true, allowRunningInsecureContent: false, backgroundThrottling: false
  } });
  remoteView = view; view.navigationReady = false; win.contentView.addChildView(view); ViewBounds();
  const wc = view.webContents;
  const channel = new MediaChannel(wc, {
    suspended: () => { view.navigationReady = false; if (!wc.isDestroyed()) wc.setAudioMuted(true); },
    failed: error => PlayerDiagnostic('send-failed', { message: error.message }),
    sending: (name, value) => nativeDiagnostics?.Annotate({ operation: `${name}:${value?.type || 'settings'}` })
  });
  mediaChannels.set(wc, channel);
  wc.once('destroyed', () => {
    const release = view.releaseOffline; view.releaseOffline = null; release?.();
    retiredPlayers.delete(view);
    if (remoteView !== view) return;
    view.navigationReady = false; viewVisible = false;
    if (quitting) return;
    PlayerDiagnostic('view-destroyed');
    if (current?.source === 'bilibili') recovery?.Trigger(generation, 'view-destroyed');
    else { StopPlayer(); Notify('[FP-PLAYER-VIEW-DESTROYED] 再生画面が閉じられました。曲を選び直して再生できます。'); }
  });
  wc.on('focus', () => { if (remoteView === view) UpdateForeground(); });
  // Bilibili自身の全画面ボタン（HTMLの全画面）も、同じ拡大状態へ入る。入れないとき（動画が見えていない等）はHTML側を解除する。
  wc.on('enter-html-full-screen', () => { if (remoteView !== view) return; if (!EnterVideoFullscreen(false)) wc.executeJavaScript('document.fullscreenElement && document.exitFullscreen()').catch(() => {}); });
  wc.on('leave-html-full-screen', () => { if (remoteView !== view) return; fullscreenHtml = null; ExitVideoFullscreen(); });
  wc.on('before-input-event', (event, input) => { if (remoteView === view && videoFullscreen && input.type === 'keyDown' && input.key === 'Escape') { event.preventDefault(); ExitVideoFullscreen(); } });
  wc.setAudioMuted(true);
  wc.setWindowOpenHandler(({ url }) => {
    if (IsAllowedRemote(url, source)) {
      if (source === 'bilibili' && new URL(url).hostname === 'passport.bilibili.com') { channel.Suspend(); wc.loadURL(url).catch(() => {}); }
      else Notify('外部ページは上部の「ブラウザーで開く」から開けます。');
    }
    return { action: 'deny' };
  });
  const allowedNavigation = url => {
    if (source === 'local' || !IsAllowedRemote(url, source)) return false;
    if (source === 'bilibili') {
      try {
        const host = new URL(url).hostname;
        return MatchesCurrentURL(url) || host === 'passport.bilibili.com' || host === 'player.bilibili.com';
      } catch { return false; }
    }
    return true;
  };
  wc.on('will-navigate', (event, url) => {
    if (!allowedNavigation(event.url || url)) { event.preventDefault(); if (source === 'bilibili') Notify('別の動画はURLを再生リストへ追加して再生してください。'); }
  });
  wc.on('will-redirect', (event, url, _inPlace, mainFrame) => {
    url = event.url || url;
    if (!allowedNavigation(url)) event.preventDefault();
    else if ((event.isMainFrame ?? mainFrame) && remoteView === view) view.requestedURL = url;
  });
  wc.on('dom-ready', () => {
    if (remoteView !== view || wc.isDestroyed() || !view.requestedURL) return;
    const currentURL = wc.getURL();
    if (currentURL !== view.requestedURL && !(source === 'bilibili' && MatchesCurrentURL(currentURL))) return;
    channel.Ready(); view.navigationReady = true;
    PlayerDiagnostic('document-ready');
    SetVolume(); SyncPlayerExtras(); UpdateForeground(); RefreshVideo();
    if (view.resume) { SendToPlayer('media:command', { type: 'restore', ...view.resume }); view.resume = null; }
    if (view.pendingToggle) { view.pendingToggle = false; SendToPlayer('media:command', { type: 'toggle' }); }
  });
  wc.on('did-finish-load', () => { if (remoteView === view && view.navigationReady) { SetVolume(); SyncPlayerExtras(); Emit('loaded', true); } });
  wc.on('did-fail-load', (_event, code, description, url, mainFrame) => {
    if (mainFrame && code !== -3 && remoteView === view && url === view.requestedURL) {
      PlayerDiagnostic('load-error', { code, description }); recovery?.Trigger(generation, 'load-error'); UpdatePresence(); Notify(`[FP-PLAYER-LOAD-ERROR] ページを開けませんでした（${code}: ${description}）。`);
    }
  });
  wc.on('render-process-gone', (_event, details = {}) => { if (remoteView === view) { view.navigationReady = false; PlayerDiagnostic('renderer-exited', { exitReason: details.reason, exitCode: details.exitCode }); if (current?.source === 'bilibili') recovery?.Trigger(generation, 'renderer-exited'); else { StopPlayer(); Notify('[FP-PLAYER-RENDERER-EXITED] 再生画面が終了しました。動画を選び直してください。'); } } });
  wc.on('unresponsive', () => { if (remoteView === view) { PlayerDiagnostic('unresponsive'); recovery?.Trigger(generation, 'unresponsive'); } });
  return view;
}
function PlayableEntry(playlistId, entryId) {
  const entry = store.Entry(playlistId, entryId);
  if (entry.type === 'local' && !fs.existsSync(path.join(store.media, entry.fileName))) throw new Error('動画ファイルが見つかりません。「ファイル追加」で再登録してください。');
  return entry;
}
function MigrateAliases() {
  const aliases = store?.data.videoAliases || [];
  playCounts?.InvalidateCache();
  const favChanged = !!favorites?.MigrateAliases(aliases);
  const histChanged = !!historyStore?.MigrateAliases(aliases);
  return { favChanged, histChanged };
}
function RememberVideo(entry, details) {
  try {
    if (store.RememberVideo(entry, details)) {
      const { histChanged } = MigrateAliases();
      SyncPlayingQueue(false);
      Emit('state', store.Snapshot());
      if (favorites) Emit('favorites', FavoriteIds());
      if (histChanged) Emit('extras-updated', { history: true });
      Emit('extras-updated', { counts: true });
      if (offline) Emit('downloads', offline.Snapshot());
    }
  }
  catch (error) { Notify(`動画の対応情報を保存できません: ${error.message}`); }
}
function NeedsCurrentMetadata() {
  if (!current?.entry || current.entry.type !== 'bilibili') return false;
  return current.source === 'bilibili' || !!(store?.data.settings.discordEnabled && store?.data.settings.discordThumbnail);
}
function WarmMetadata(entry) {
  if (entry?.type !== 'bilibili') return Promise.resolve(null);
  const cached = LookupMetadata(entry);
  if (cached) return Promise.resolve(cached);
  if (!metadataPending.has(entry.videoId) && metadataPending.size >= 2) return Promise.resolve(null);
  if (!metadataPending.has(entry.videoId)) metadataPending.set(entry.videoId, biliAccount.Details(entry.videoId).then(details => {
    RememberVideo(entry, details);
    const keys = [...new Set([entry.videoId, details?.bvid, details?.aid ? `av${details.aid}` : null].filter(Boolean))];
    for (const key of keys) {
      if (playbackMetadata.size >= 200 && !playbackMetadata.has(key)) playbackMetadata.delete(playbackMetadata.keys().next().value);
      playbackMetadata.set(key, details);
    }
    if (current?.entry?.type === 'bilibili' && keys.includes(current.entry.videoId)) UpdatePresence();
    return details;
  }).catch(() => null).finally(() => {
    metadataPending.delete(entry.videoId);
    // 連続スキップ中に上限で飛ばされた現在曲があれば、枠が空いたタイミングで追いかけて取得する。
    if (!quitting && NeedsCurrentMetadata() && !LookupMetadata(current.entry) && !metadataPending.has(current.entry.videoId) && current.entry.videoId !== entry.videoId) {
      void WarmMetadata(current.entry);
    }
  }));
  return metadataPending.get(entry.videoId);
}
async function LoadEntry(playlistId, entryId, pageMode = false, { allowRecovery = true, forceNew = false, useSaved = true, officialPlayer = null, recoveryAttempt = 0, resume = null, preserveCount = false, skippedKey = null } = {}) {
  PlayableEntry(playlistId, entryId);
  const request = ++loadRequest; generation++; recovery?.Cancel();
  SuspendPlayer();
  if (remoteView) { remoteView.requestedURL = null; remoteView.pendingToggle = false; }
  // ended等の通知中に同じネイティブ画面を操作せず、連打では最後の要求を採用する。
  await new Promise(resolve => setImmediate(resolve));
  if (quitting || request !== loadRequest) return { cancelled: true };
  const entry = PlayableEntry(playlistId, entryId);
  const saved = useSaved && !pageMode && offline?.preferSaved ? offline.Find(entry, store.data.settings.thumbnailMode ? 'audio' : 'video') : null;
  const source = saved ? 'local' : entry.type;
  const details = LookupMetadata(entry);
  officialPlayer = source === 'bilibili' && !pageMode && (officialPlayer ?? (officialPreferred.has(entry.videoId) || officialPreferred.has(`season:${details?.ugc_season?.id}`)));
  const release = saved ? offline.Pin(saved) : null; let view;
  try { view = MakeView(source, forceNew || pageMode || !!saved || !!remoteView?.offlineRoute, officialPlayer); }
  catch (error) { release?.(); throw error; }
  if (!view) { release?.(); return { cancelled: true }; }
  if (saved) {
    const id = randomUUID(); view.offlineRoute = id; playbackRoutes.set(id, { record: saved });
    view.releaseOffline = () => { playbackRoutes.delete(id); release(); };
  }
  const gen = generation; view.resume = resume;
  if (!preserveCount) { playedBeforeMove = false; playCounts?.Begin(entry); }
  playTimeStore?.Begin();
  songGain = 1; void LevelCurrent(request, saved ? offline.ResolvePath(saved.file) : entry.type === 'local' ? path.join(store.media, entry.fileName) : null, saved);
  current = { source, queuePlaylistId: queue.playlistId, playlistId, entryId, entry: structuredClone(entry), pageMode, officialPlayer, recoveryAttempt, offline: saved ? { token: saved.token, kind: saved.kind, height: saved.height } : null };
  if (skippedKey) {
    try { historyStore?.Add(skippedKey, Date.now(), true); }
    catch (error) { Notify(error.message); }
  }
  PlayerDiagnostic('track-change', { source, saved: !!saved });
  playback = null; thumbnail = null; UpdatePresence(); UpdateForeground(); Emit('current', current); void LoadThumbnail(); backgroundMode?.Refresh();
  recovery?.Begin(gen, source === 'bilibili' && !pageMode && allowRecovery);
  const url = saved ? `favecus://app/local.html?offline=${saved.token}&playback=${view.offlineRoute}&kind=${saved.kind === 'audio' ? 'audio' : 'video'}${Number.isInteger(saved.height) && saved.height > 0 && saved.height < 10000 ? `&height=${saved.height}` : ''}` : entry.type === 'local' ? `favecus://app/local.html?media=${encodeURIComponent(entry.fileName)}` : pageMode ? entry.url : officialPlayer ? `${entry.url}${entry.url.includes('?') ? '&' : '?'}autoplay=1` : PlayerURL(entry, details);
  view.requestedURL = url;
  if (source === 'bilibili') { void WarmMetadata(entry); const upcoming = queue.Timeline(store.data.settings.repeat).upcoming.slice(0, 2); for (const id of upcoming) void WarmMetadata(queue.catalog.get(id)); }
  else if (entry.type === 'bilibili' && store.data.settings.discordEnabled && store.data.settings.discordThumbnail) { void WarmMetadata(entry); }
  PlayerDiagnostic('navigation-start'); nativeDiagnostics?.Annotate({ operation: 'load-url' });
  try { await view.webContents.loadURL(url); }
  catch (error) { if (gen === generation && error.code !== 'ERR_ABORTED') { PlayerDiagnostic('navigation-error', { code: error.code, message: String(error.message).slice(0, 200) }); Notify('[FP-PLAYER-NAVIGATION-ERROR] 再生ページを読み込めませんでした。「再読み込み」または「ブラウザーで開く」を使用してください。'); } }
  return current;
}
async function Step(direction, automatic = false) {
  lastPlayerCommand = automatic ? 'auto-next' : direction > 0 ? 'next' : 'previous';
  if (!current?.playlistId) return;
  const repeat = store.data.settings.repeat, nextQueue = queue.Clone(), moved = nextQueue.Move(direction, repeat, automatic);
  const { id, skipped } = automatic && repeat === 'one' ? { id: moved, skipped: 0 } : SkipMissing(nextQueue, moved, direction, repeat);
  if (!id) {
    if (automatic) { StopPlayer(); Notify(skipped ? `再生リストの最後まで再生しました（ファイルが見つからない${skipped}曲を飛ばしました）。` : '再生リストの最後まで再生しました。'); }
    else if (skipped) throw new Error('この先に再生できる曲がありません。動画ファイルが見つかりません。');
    return;
  }
  const next = ScopeEntries(nextQueue.playlistId).find(e => e.id === id) || nextQueue.catalog.get(id); // 「次に再生」で足した、ほかのリストの曲も
  if (!next) return;
  PlayableEntry(next.playlistId, id);
  const previousQueue = queue.Clone(); queue = nextQueue;
  const skippedKey = !automatic && playedBeforeMove && current.entryId !== id ? playCounts?.KeyOf(current.entry) : null;
  if (skipped) Notify(`ファイルが見つからない${skipped}曲を飛ばしました。`);
  await RunWithQueueRollback(previousQueue, () => LoadEntry(next.playlistId, id, false, { skippedKey }));
}
// 再生中の曲が別のリストへ移ったとき、再生を止めずに、新しい所属（同じ動画と統合されたときは新しいID）へ合わせる。
function FollowMovedCurrent(target) {
  const entry = store.Entry(target.playlistId, target.entryId);
  queue.Replace(current.entryId, { ...entry, playlistId: target.playlistId });
  current.playlistId = target.playlistId; current.entryId = target.entryId; current.entry = structuredClone(entry);
  if (thumbnail) thumbnail.entryId = target.entryId;
  Emit('current-update', current);
  if (playback) { playback.title = current.entry.title || playback.title; AcceptPlayback(playback); }
}
function SyncPlayingQueue(notify = true) {
  if (!current?.playlistId) return;
  const Owns = p => p?.entries.some(e => e.id === current.entryId);
  let list = store.data.playlists.find(p => p.id === current.playlistId);
  // 別の端末での移動を同期で受け取ったときなど、曲が別のリストへ移っていれば、再生を続ける
  if (!Owns(list)) { list = store.data.playlists.find(Owns); if (list) FollowMovedCurrent({ playlistId: list.id, entryId: current.entryId }); }
  if (!list) StopPlayer();
  else {
    const scope = queue.playlistId === '*' || AUTO_NAMES[queue.playlistId] || store.data.playlists.some(p => p.id === queue.playlistId) ? queue.playlistId : list.id;
    const entries = ScopeEntries(scope), inScope = entries.some(e => e.id === current.entryId);
    // 「次に再生」などでほかのリストから割り込んだ曲の再生中は、元のキューを保つ（共通JSの QueueSyncState と同じ）
    const inserted = !inScope && scope === queue.playlistId && queue.extra.has(current.entryId);
    queue.RefreshExtras(id => { for (const p of store.data.playlists) { const hit = p.entries.find(e => e.id === id); if (hit) return { ...hit, playlistId: p.id }; } return null; });
    if (!inScope && !inserted) { if (scope === '*') { StopPlayer(); return; } queue.Start(list.id, store.Entries(list.id), current.entryId, store.data.settings.shuffle); }
    else queue.Sync(scope, entries, current.entryId, store.data.settings.shuffle);
    current.queuePlaylistId = queue.playlistId;
    if (notify) Emit('queue', QueueState());
  }
}
function SecureIPC(event) {
  try { return win && !win.isDestroyed() && !win.webContents.isDestroyed() && event.sender === win.webContents && event.senderFrame === win.webContents.mainFrame && event.senderFrame.url === 'favecus://app/index.html'; } catch { return false; }
}
function Handle(channel, callback) {
  ipcMain.handle(channel, async (event, ...args) => {
    if (!SecureIPC(event)) return { ok: false, error: '許可されていない操作です。' };
    try { return { ok: true, value: await callback(...args) }; }
    catch (error) { return { ok: false, error: error.message || '操作に失敗しました。' }; }
  });
}
function SyncMediaKeys() {
  const enabled = store?.data?.settings?.mediaKeysEnabled !== false;
  if (enabled) { if (!mediaKeys) mediaKeys = MediaKeys.Register(globalShortcut, command => Command(command)); }
  else { mediaKeys?.Dispose(); mediaKeys = null; }
}
async function Configure() {
  const settings = store.data.settings;
  presence.Configure(settings.discordEnabled, settings.discordClientId);
  if (NeedsCurrentMetadata()) void WarmMetadata(current.entry);
  UpdatePresence();
  SetVolume();
  SyncMediaKeys();
  await mini?.Configure?.();
}
function Resources(folder) { return app.isPackaged ? path.join(process.resourcesPath, folder) : path.join(app.getAppPath(), folder); }
async function Play(playlistId, entryId, resume = null) {
  const entries = ArrangedEntries(playlistId), selected = entries.find(e => e.id === entryId) || (!entryId ? FirstPlayable(entries) : null);
  if (!selected) throw new Error('再生する曲がありません。');
  PlayableEntry(selected.playlistId, selected.id);
  const previousQueue = queue.Clone();
  queue.Start(playlistId, entries, selected.id, store.data.settings.shuffle);
  return RunWithQueueRollback(previousQueue, () => LoadEntry(selected.playlistId, selected.id, false, resume ? { resume } : {}));
}
async function ShufflePlay(playlistId) {
  const entries = ArrangedEntries(playlistId);
  return StartShuffled(playlistId, entries);
}
// 子のリスト（または選んだ曲）から始めて、親のリスト全体（同じ親の、ほかの子も含む）を続けて再生する。
async function PlayInParent(playlistId, entryId = null) {
  const parentId = Tree.Parent(store.data, playlistId);
  if (!parentId) throw new Error('このリストは、ほかのリストに入っていません。');
  const included = new Set(ArrangedEntries(parentId).map(e => e.id));
  const start = entryId || FirstPlayable(ArrangedEntries(playlistId).filter(e => included.has(e.id)))?.id;
  if (!start || !included.has(start)) throw new Error('上のリストの絞り込みで、この曲は再生の対象から外れています。');
  return Play(parentId, start);
}
async function AllPlay(shuffle) {
  if (shuffle) return ShufflePlay('*');
  const previousShuffle = store.data.settings.shuffle, request = loadRequest;
  const state = store.Apply({ type: 'settings', settings: { shuffle: false } }); Emit('state', state);
  if (previousShuffle) sync?.ScheduleExtras();
  try { return await Play('*'); }
  catch (error) {
    if (loadRequest <= request + 1) {
      try { Emit('state', store.Apply({ type: 'settings', settings: { shuffle: previousShuffle } })); } catch {}
    }
    throw error;
  }
}
function CloseChildWindows() {
  for (const window of [...accountWindows.values(), helpWindow]) if (window && !window.isDestroyed()) window.close();
  accountWindows.clear(); helpWindow = null;
}
function OpenHelp(page = 'GUIDE.html') {
  if (!['GUIDE.html', 'TASKBAR.html', 'DISCORD.html'].includes(page)) return;
  if (helpWindow && !helpWindow.isDestroyed()) { void helpWindow.loadFile(path.join(Resources('docs'), page)).catch(() => {}); helpWindow.show(); helpWindow.focus(); return; }
  helpWindow = new BrowserWindow({ width: 1000, height: 780, parent: win, title: 'Favecus Player · 使い方', autoHideMenuBar: true,
    webPreferences: { nodeIntegration: false, contextIsolation: true, sandbox: true, webSecurity: true } });
  const window = helpWindow, wc = window.webContents;
  const allowed = raw => { try { const u = new URL(raw); return ['GUIDE.html', 'TASKBAR.html', 'DISCORD.html'].some(name => u.href.split('#')[0] === pathToFileURL(path.join(Resources('docs'), name)).href); } catch { return false; } };
  wc.on('will-navigate', (event, url) => { if (!allowed(url)) event.preventDefault(); });
  wc.setWindowOpenHandler(() => ({ action: 'deny' })); window.on('closed', () => { helpWindow = null; });
  return window.loadFile(path.join(Resources('docs'), page));
}
async function Command(command, value) {
  lastPlayerCommand = String(command).slice(0, 40);
  if (command === 'toggle' && !current) {
    const list = store.Playlist(store.data.activePlaylistId);
    if (ArrangedEntries(list.id).length) await Play(list.id);
    return;
  }
  if (!current) return;
  if (command === 'pause') SendToPlayer('media:command', { type: 'pause' });
  else if (command === 'stop') StopPlayer();
  else if (command === 'next' || command === 'previous') await Step(command === 'next' ? 1 : -1);
  else if (command === 'toggle') {
    if (!LivePlayer()) await LoadEntry(current.playlistId, current.entryId, current.pageMode, { forceNew: true, officialPlayer: current.officialPlayer, preserveCount: true, resume: { position: current.resumeAfterFailure?.position || 0, paused: false } });
    else if (!remoteView.navigationReady) remoteView.pendingToggle = !remoteView.pendingToggle;
    else SendToPlayer('media:command', { type: 'toggle' });
  }
  else if (command === 'seek' && Number.isFinite(value) && playback?.duration > 0) SendToPlayer('media:command', { type: 'seek', value: Math.max(0, Math.min(value, playback.duration)) });
  else if (command === 'back-ten' || command === 'forward-ten') {
    if (playback?.duration > 0) SendToPlayer('media:command', { type: 'seek-relative', value: command === 'back-ten' ? -10 : 10 });
  }
  else if (command === 'reload') {
    await LoadEntry(current.playlistId, current.entryId, current.pageMode, { forceNew: true, officialPlayer: current.officialPlayer, preserveCount: true, resume: playback ? { position: playback.position, paused: playback.paused } : current.resumeAfterFailure || null });
  }
  else if (command === 'online' && current?.entry.type === 'bilibili') await LoadEntry(current.playlistId, current.entryId, false, { forceNew: true, useSaved: false });
  else if (command === 'page-mode' && current?.source === 'bilibili') await LoadEntry(current.playlistId, current.entryId, !current.pageMode, { forceNew: true });
}

// src/main/ipc-*.cjs へ渡す文脈。状態（再代入される変数）は、読むたびに最新の値を返す（queue だけは、書き込みもできる）。
function MakeContext() {
  return {
    get accountStatus() { return accountStatus; },
    get additionReview() { return additionReview; },
    get archive() { return archive; },
    get autoDownloads() { return autoDownloads; },
    get autoListSettings() { return autoListSettings; },
    get backgroundMode() { return backgroundMode; },
    get biliAccount() { return biliAccount; },
    get biliBrowser() { return biliBrowser; },
    get current() { return current; },
    get favorites() { return favorites; },
    get generation() { return generation; },
    get historyStore() { return historyStore; },
    get lan() { return lan; },
    get listViews() { return listViews; },
    get loadRequest() { return loadRequest; },
    get mini() { return mini; },
    get offline() { return offline; },
    get outputStore() { return outputStore; },
    get playCounts() { return playCounts; },
    get playTimeStore() { return playTimeStore; },
    get playback() { return playback; },
    get queue() { return queue; }, set queue(value) { queue = value; },
    get recovery() { return recovery; },
    get resumeStore() { return resumeStore; },
    get sleepTimer() { return sleepTimer; },
    get songCovers() { return songCovers; },
    get speedStore() { return speedStore; },
    get statuses() { return statuses; },
    get store() { return store; },
    get sync() { return sync; },
    get thumbnail() { return thumbnail; },
    get thumbnails() { return thumbnails; },
    get thumbnailRefresh() { return thumbnailRefresh; },
    get trashStore() { return trashStore; },
    get videoFullscreen() { return videoFullscreen; },
    get visibleBounds() { return visibleBounds; }, set visibleBounds(value) { visibleBounds = value; },
    get win() { return win; },
    AcceptPlayback, Accounts, AllPlay, AutoEntries, AutoPlay, BuildAutoLists,
    ChangeVolume, Command, Configure, DriveURL, Emit,
    ExitVideoFullscreen, ExpandShortBilibiliURLs, FavoriteIds, Foreground,
    Handle, LibraryAudit, LoadEntry, LoadThumbnail, LocalDuration,
    MEDIA_EXTENSIONS, MatchesCurrentURL, NormalizeMedia, Notify, OpenAccount,
    OpenHelp, ParseBilibili, Play, PlayInParent, PlayableEntry, PlayerDiagnostic, QueueState,
    ReadTags, RefreshLeveling, RefreshVideo, Resources, ResumeOffer, ScanFolder,
    ScheduleAutoDownload, ScopeEntries, SecureIPC, SendToPlayer, SetDownloadDirectory, ShareMode,
    Shortcut, ShufflePlay, SmallImage, Step, StopPlayer, SyncPlayerExtras,
    FollowMovedCurrent, SyncPlayingQueue, SyncShortcuts, ToggleVideoFullscreen, TrustedMediaEvent,
    ViewBounds, ViewContext, app, dialog, fs, ipcMain, nativeImage, path, shell
  };
}
async function Start() {
  const ffmpeg = process.env.FAVECUS_INSTALL_ROOT ? path.join(process.env.FAVECUS_INSTALL_ROOT, 'runtime', 'ffmpeg', 'ffmpeg.exe') : app.isPackaged ? path.join(process.resourcesPath, 'ffmpeg', process.platform === 'win32' ? 'ffmpeg.exe' : 'ffmpeg') : path.join(app.getAppPath(), 'runtime', 'ffmpeg', process.platform === 'win32' ? 'ffmpeg.exe' : 'ffmpeg');
  trashStore = new TrashStore(path.join(app.getPath('userData'), 'trash.json'));
  favorites = new FavoriteStore(path.join(app.getPath('userData'), 'favorites.json'));
  loudness = new LoudnessStore(path.join(app.getPath('userData'), 'loudness.json'), ffmpeg, { downloads: savedAudioPaths });
  store = new Store(app.getPath('userData'), { trash: items => { if (!trashStore.Add(items)) Notify('最近削除に保管できなかったため、この削除は元に戻せません。空き容量を確認してください。'); }, committed: () => { offline?.ScheduleCleanup(); sync?.Changed(); }, convertWma: (source, destination) => ConvertWma(ffmpeg, source, destination) });

  // プレイリストの同期（既定はオフ。利用者が設定で有効にしたときだけ動く）。library.jsonが正本で、同期の状態はuserData/sync/にある。
  const syncDirectory = path.join(app.getPath('userData'), 'sync');
  sync = new SyncService({
    directory: syncDirectory, adapter: StoreAdapter(store, { validateLibrary: input => ValidateLibrary(input), mediaKey: LibraryMediaKey }), vault: new SessionVault(syncDirectory, safeStorage),
    request: async (method, url, { headers, body }) => { const response = await net.fetch(url, { method, headers, body: body === undefined ? undefined : JSON.stringify(body), signal: AbortSignal.timeout(30000) }); return { status: response.status, json: await response.json().catch(() => null) }; },
    // 再生回数・設定・お気に入り・再生履歴の同期（ライブラリの同期のあとに行う）
    extras: () => ({
      Read: async () => playCounts.SyncRead({
        weighted: store.data.settings.weightedShuffle !== false,
        at: store.data.settings.weightedShuffleAt || 0,
        shuffle: !!store.data.settings.shuffle,
        shuffleAt: store.data.settings.shuffleAt || 0,
      }),
      Apply: async ({ rows, epoch, cursor, prefs }) => {
        const changed = playCounts.SyncApply({ rows, epoch, cursor });
        if (prefs) {
          const prevShuffle = !!store.data.settings.shuffle;
          const nextSettings = { weightedShuffle: prefs.weighted, weightedShuffleAt: prefs.at };
          if (typeof prefs.shuffle === 'boolean') {
            nextSettings.shuffle = prefs.shuffle;
            nextSettings.shuffleAt = Number.isSafeInteger(prefs.shuffleAt) ? prefs.shuffleAt : 0;
          }
          Emit('state', sync.SuppressChanged(() => store.Apply({ type: 'settings', settings: nextSettings })));
          if (typeof prefs.shuffle === 'boolean' && prefs.shuffle !== prevShuffle && current?.playlistId) {
            SyncPlayingQueue(false);
          }
        }
        if (changed > 0) { SyncPlayingQueue(); Emit('extras-updated', { counts: true }); }
      },
      Pushed: async () => playCounts.SyncPushed(),
      favorites: {
        Read: async () => favorites.SyncRead(playCounts.ledger.deviceId),
        Apply: async ({ rows, cursor }) => {
          const favChanged = favorites.SyncApply({ rows, cursor }) > 0;
          const aliasChanged = store?.data.videoAliases?.length ? favorites.MigrateAliases(store.data.videoAliases) : false;
          if (favChanged || aliasChanged) { SyncPlayingQueue(); Emit('favorites', FavoriteIds()); }
        },
        Pushed: async () => favorites.SyncPushed()
      },
      history: {
        Read: async () => historyStore.SyncRead(playCounts.ledger.deviceId),
        Apply: async value => {
          const histChanged = historyStore.SyncApply(value) > 0;
          const aliasChanged = store?.data.videoAliases?.length ? historyStore.MigrateAliases(store.data.videoAliases) : false;
          if (histChanged || aliasChanged) { SyncPlayingQueue(); Emit('extras-updated', { history: true }); }
        },
        Pushed: async () => historyStore.SyncPushed()
      },
      titleWords: {
        Read: async () => ({ words: store.data.settings.titleCleanupWords || [], at: store.data.settings.titleCleanupWordsUpdatedAt || 0 }),
        Apply: async ({ words, at }) => {
          Emit('state', sync.SuppressChanged(() => store.Apply({ type: 'settings', settings: { titleCleanupWords: words, titleCleanupWordsUpdatedAt: at } })));
        }
      },
      // サムネイルに選んだ場面。画像の取り出しは同期の中では行わず、裏の選び直し（ThumbnailRefresh）に任せる
      thumbnails: {
        Read: async () => sharedCovers.SyncRead(playCounts.ledger.deviceId),
        Apply: async value => { if (sharedCovers.SyncApply(value) && !isSmoke) thumbnailRefresh?.Start(); },
        Rows: async () => sharedCovers.SyncRows()
      }
    }),
    onResetExtras: () => { playCounts?.ResetSync(); favorites?.ResetSync(); historyStore?.ResetSync(); sharedCovers?.ResetSync(); },
    onStatus: status => Emit('sync', status), onApplied: () => {
      const { histChanged } = MigrateAliases();
      if (current?.playlistId) SyncPlayingQueue(false);
      Emit('state', store.Snapshot());
      if (favorites) Emit('favorites', FavoriteIds());
      if (histChanged) Emit('extras-updated', { history: true });
      Emit('extras-updated', { counts: true });
      ScheduleAutoDownload('sync');
    }
  });

  const appAssetNames = new Set(['keybindings.js', 'library-tree.js', 'home-view.js', 'library-search.js', 'tree-view.js', 'parent-picker.js', 'index.html', 'entry-view.js', 'app/01-core.js', 'app/01-popup.js', 'app/02-add.js', 'app/03-downloads.js', 'app/04-settings.js', 'app/05-transfer.js', 'app/05-bulk.js', 'app/05-insights.js', 'app/06-navigation-menus.js', 'app/07-list-view.js', 'app.js', 'style.css', 'local.html', 'local.js', 'preview.js', 'transport-model.js', 'playlist-reader.js', 'queue-follow.js', 'queue-drag.js', 'list-artwork.js', 'browse.html', 'browse.js', 'browse.css', 'mini.html', 'mini.js', 'mini.css', 'icons.svg', 'icon.png', 'music.png']);
  protocol.handle('favecus', async request => {
    const url = new URL(request.url);
    // Web Audio で読み取れるよう再生画面と同一オリジンでも同じ検証を通す。
    if (url.host === 'app' && /^\/(offline|media)\//.test(url.pathname)) {
      const [, host, ...rest] = url.pathname.split('/');
      url.host = host;
      url.pathname = '/' + rest.join('/');
    }
    if (url.host === 'offline') {
      const token = url.pathname.slice(1), saved = playbackRoutes.get(url.searchParams.get('playback'))?.record;
      return saved?.token === token ? MediaResponse(request, saved.path, offline.Pin(saved)) : new Response(null, { status: 403 });
    }
    if (url.host === 'media') {
      const name = url.pathname.slice(1);
      if (!MEDIA_NAME.test(name) || !store.data.playlists.some(p => p.entries.some(e => e.type === 'local' && e.fileName === name))) return new Response(null, { status: 403 });
      return MediaResponse(request, path.join(store.media, name));
    }
    const name = url.pathname.slice(1);
    if (url.host !== 'app' || !appAssetNames.has(name)) return new Response(null, { status: 404 });
    return net.fetch(pathToFileURL(['icon.png', 'music.png'].includes(name) ? path.join(__dirname, '../build', name) : path.join(__dirname, 'ui', name)).href);
  });
  SecureSession('persist:favecus-bilibili');
  const biliSession = session.fromPartition('persist:favecus-bilibili');
  for (const url of ['https://player.bilibili.com', 'https://api.bilibili.com']) {
    try { biliSession.preconnect({ url, numSockets: 1 }); } catch {}
  }
  biliAccount = new BilibiliAccount((...args) => biliSession.fetch(...args));
  // 動画・音声の配信からの取得は、部分取得（1枚絵の判別・サムネイルの場面）も含めて、すべてこれを使う。
  // net.fetch は、別のサイトのページを Referer に付けた要求を、送る前に断る（ERR_BLOCKED_BY_CLIENT）ため使えない。
  const mediaFetch = DownloadFetch(biliSession);
  const PartFailed = phase => error => DownloadDiagnosticLog({ at: new Date().toISOString(), ...DownloadDiagnostic(error, phase) });
  stillImageCache = new StillImageCache(path.join(app.getPath('userData'), 'still-image-cache.json'));
  thumbnailPicker = new ThumbnailPicker({ ffmpeg });
  sharedCovers = new SharedCoverStore(path.join(app.getPath('userData'), 'shared-covers.json'), { records: () => offline?.records.values() || [], songs: () => store.data.playlists.flatMap(list => list.entries), aliases: () => store.data.videoAliases });
  coverBatch = new CoverBatch(() => sync?.ScheduleExtras());
  let lastDownloadStatus = null;
  offline = new OfflineLibrary({ directory: path.join(process.env.FAVECUS_INSTALL_ROOT || (app.isPackaged ? path.dirname(app.getPath('exe')) : app.getAppPath()), 'downloads'), previousDirectories: process.env.FAVECUS_INSTALL_ROOT ? PreviousInstallRoots(process.env.FAVECUS_INSTALL_ROOT).map(p => path.join(p, 'downloads')) : [], settingsFile: path.join(app.getPath('userData'), 'download-settings.json'), fetch: mediaFetch, ffmpeg, libraryData: () => store.data, referenceData: () => WithTrashedEntries(store.SavedData()), listedData: () => store.SavedData(), identify: RememberVideo, diagnostic: DownloadDiagnosticLog, stillImageCache, detectStillImage: ({ plan, signal }) => DetectStillImageVideo({ fetch: mediaFetch, report: PartFailed('probe'), ffmpeg, stream: plan.probeVideo, duration: plan.duration || 0, referer: plan.url, signal }), prepareAudio: file => { savedAudioPaths.add(path.resolve(file)); return loudness.GainFor(file); }, improveCover: ({ plan, record, file, coverData, signal }) => { coverBatch.Add(); return ImproveDownloadedThumbnail({ fetch: mediaFetch, shared: sharedCovers.For(record), report: PartFailed('scene'), ffmpeg, pick: request => thumbnailPicker.Pick(request), same: (...args) => thumbnailPicker.Same(...args), image: coverData, official: IsOfficialCover(record), file, kind: plan.kind, height: plan.height || record.height || 0, duration: record.duration || plan.duration || 0, thumbnailVideo: plan.thumbnailVideo || null, probeVideo: plan.probeVideo || null, refused: plan.scenesOff === true, referer: plan.url, signal }); }, changed: value => {
    if (value.available && !offline.controller) { void PrepareSavedAudio().catch(() => {}); if (!isSmoke) thumbnailRefresh?.Start(5000); }
    Emit('downloads', value);
    const status = value?.job?.status || null;
    if (status !== lastDownloadStatus) {
      lastDownloadStatus = status;
      if (status === 'cancelled') autoDownloadPaused = true;
      else if (status === 'completed' || status === 'partial') ScheduleAutoDownload('next-batch', 2000);
    }
  } });
  autoDownloads = new AutoDownloadStore(path.join(app.getPath('userData'), 'auto-downloads.json'));
  await offline.Organize(); void PrepareSavedAudio().catch(() => {}); archive = new LibraryArchive(store, offline);
  // 再生回数：台帳は play-ledger.json。以前の play-counts.json は、変更せずに1回だけ引き継ぐ（同期は、台帳の行だけを送る）
  playCounts = new PlayCounts(path.join(app.getPath('userData'), 'play-ledger.json'), Notify, { legacyFile: path.join(app.getPath('userData'), 'play-counts.json'), aliases: () => store?.data.videoAliases || [] });
  favorites.onChange = info => { if (info?.syncable) sync?.ScheduleExtras(); };
  playCounts.onChange = info => {
    if (info?.rows?.length || info?.epoch !== undefined) sync?.ScheduleExtras();
    Emit('extras-updated', { counts: true });
  };
  additionReview = new AdditionReview(store, { resolveTitle: async entry => {
    const data = await biliAccount.Details(entry.videoId);
    RememberVideo(entry, data);
    const page = data?.pages?.find(p => p.page === entry.part) || data?.pages?.[entry.part - 1];
    return data?.pages?.length > 1 ? page?.part || data?.title : data?.title;
  } });
  songCovers = new SongCovers(path.join(app.getPath('userData'), 'song-covers'));
  thumbnails = new Thumbnails(biliAccount, (...args) => net.fetch(...args), ffmpeg, store.media, { resize: data => SmallImage(data, nativeImage), own: songCovers, picker: thumbnailPicker, picks: new ScenePicks(path.join(app.getPath('userData'), 'scene-picks.json')) });
  const sceneSource = new BilibiliDownloadSource(mediaFetch);
  thumbnailRefresh = new ThumbnailRefresh({
    library: offline, pick: request => thumbnailPicker.Pick(request), extract: (file, seconds, crop) => SceneImage(ffmpeg, file, seconds, { crop }),
    details: id => biliAccount.Details(id), loadImage: url => RemoteImage((...args) => net.fetch(...args), url),
    sharp: async ({ record, details, seconds, crop, reference, signal }) => {
      const stream = await sceneSource.SceneStream(record.url, signal, details);
      if (!stream || stream.height <= (Number(record.height) || 0)) return null;
      return SharpScene({ fetch: mediaFetch, ffmpeg, same: (...args) => thumbnailPicker.Same(...args), stream, seconds, crop, reference, referer: record.url, signal });
    }, report: PartFailed('scene'), changed: ThumbnailReplaced,
    shared: record => sharedCovers.For(record), decided: end => { if (end) coverBatch.Flush(); else coverBatch.Add(); }, ready: () => sync.Idle()
  });
  session.defaultSession.setPermissionRequestHandler((_c, permission, callback) => callback(permission === 'fullscreen'));
  session.defaultSession.setPermissionCheckHandler((_c, permission, origin) => permission === 'fullscreen' || (permission === 'media' && origin === 'favecus://app')); // 出力デバイスの名前の確認だけ（自分のページのみ。マイク・カメラの要求は、許可しない）
  Menu.setApplicationMenu(null);
  if (process.platform === 'win32') app.setAppUserModelId(APP_ID);
  win = new BrowserWindow({ width: 1440, height: 900, minWidth: 1060, minHeight: 680, backgroundColor: '#11131b', title: 'Favecus Player', icon: path.join(__dirname, '../build/icon.png'),
    titleBarStyle: 'hidden', ...(process.platform !== 'darwin' ? { titleBarOverlay: { color: '#171923', symbolColor: '#edf0f8', height: 36 } } : {}),
    webPreferences: { preload: path.join(__dirname, 'preloads/ui.cjs'), nodeIntegration: false, contextIsolation: true, sandbox: true, webSecurity: true, backgroundThrottling: false } });
  let taskbarWarning = '';
  try { ConfigureTaskbar(win, app, shell, process.env.FAVECUS_INSTALL_ROOT); }
  catch (error) { taskbarWarning = `ピン留め用の設定を更新できませんでした: ${error.message}`; }
  win.webContents.on('will-navigate', event => event.preventDefault());
  win.webContents.setWindowOpenHandler(() => ({ action: 'deny' }));
  win.on('resize', ViewBounds);
  recovery = new PlayerRecovery(async (token, reason) => {
    if (token !== generation || !current || current.source !== 'bilibili' || current.pageMode) return;
    const { playlistId, entryId } = current, attempt = (current.recoveryAttempt || 0) + 1;
    PlayerDiagnostic('recovery', { trigger: reason, nextAttempt: attempt });
    const resume = playback ? { position: playback.position, paused: playback.paused } : { position: 0, paused: false };
    if (attempt > 2) { PlayerDiagnostic('recovery-exhausted', { trigger: reason }); current.resumeAfterFailure = resume; CloseView(); playback = null; Emit('playback', null); UpdatePresence(); Notify('[FP-PLAYER-RECOVERY-EXHAUSTED] 再生を再開できなかったため、停止したプレイヤーを閉じました。再生・次の曲・再読み込みは引き続き操作できます。'); return; }
    Notify(attempt === 1 ? '再生が進まないため、アプリ内の公式プレイヤーに切り替えています。' : '公式プレイヤーを再作成して、停止した位置から再開します。');
    await LoadEntry(playlistId, entryId, false, { forceNew: true, officialPlayer: true, recoveryAttempt: attempt, resume, preserveCount: true, useSaved: false });
  }, { delay: 12000, stallDelay: 15000, onError: error => Notify(error.message) });

  backgroundMode = new BackgroundMode(() => store.data.settings, () => !!current && !store.data.settings.thumbnailMode, () => {
    const state = store.Apply({ type: 'settings', settings: { thumbnailMode: true } });
    ViewBounds(); Emit('state', state); void LoadThumbnail();
    Notify('一定時間アプリが前面から外れていたため、曲モードへ切り替えました。「動画」で元の画面へ戻れます。');
  }, { onError: error => Notify(`自動表示切り替えを保存できません: ${error.message}`) });
  for (const event of ['blur', 'hide', 'minimize']) win.on(event, () => UpdateForeground(false));
  win.on('focus', () => { UpdateForeground(); RefreshVideo(); void Accounts(false); });
  win.webContents.on('focus', () => UpdateForeground());
  for (const event of ['show', 'restore']) win.on(event, () => { UpdateForeground(); thumbar?.Reset(); UpdateThumbar(); RefreshVideo(); });
  thumbar = new ThumbarController(nativeImage, command => Command(command));
  trackNotice = new TrackNotice(Notification, { onClick: () => { if (!win || win.isDestroyed()) return; if (win.isMinimized()) win.restore(); win.show(); win.focus(); } });
  win.webContents.once('did-finish-load', () => UpdateThumbar());
  // ×ボタンは通知領域（トレイ）へ格納する。通知は出さない。終了はトレイの「終了」から行う。
  // 終了中・OSのシャットダウン/ログオフ/更新ツールの終了要求・トレイのアイコンが無いとき（再表示できなくなるため）は、通常どおり閉じる。
  // 拡大中にウィンドウが隠れる・全画面が解除される・メイン画面側でEscが押されたときも解除する。
  for (const event of ['hide', 'minimize', 'leave-full-screen']) win.on(event, () => {
    // leave-full-screen は非同期に届く。すぐ再度拡大した後に遅れて届いた古い通知では解除しない（まだ全画面なら無視）。
    if (event === 'leave-full-screen') { if (win?.isFullScreen()) return; fullscreenByApp = false; fullscreenHtml = null; }
    ExitVideoFullscreen();
  });
  win.webContents.on('before-input-event', (event, input) => { if (videoFullscreen && input.type === 'keyDown' && input.key === 'Escape') { event.preventDefault(); ExitVideoFullscreen(); } });
  win.on('close', event => {
    if (quitting || sessionEnding || !mini?.CanHideToTray?.()) return;
    event.preventDefault(); win.hide();
  });
  win.on('query-session-end', () => { sessionEnding = true; clearTimeout(sessionTimer); sessionTimer = setTimeout(() => { sessionEnding = false; }, 30000); sessionTimer.unref?.(); });
  win.on('session-end', () => {
    clearTimeout(sessionTimer); sessionEnding = true;
    resumeStore?.Flush(); playTimeStore?.Flush();
    if (volumeSaveTimer) { clearTimeout(volumeSaveTimer); volumeSaveTimer = null; try { store?.PersistVolume(); } catch {} }
  });
  win.on('closed', () => { DisposeActiveServices(); StopPlayer(); win = null; app.quit(); });
  presence = new DiscordPresence((code, text) => Status('discord', code, text));
  mini = new MiniPlayer(win, MiniState, Command, ChangeVolume, Notify, { settings: () => store.data.settings, status: (code, text) => Status('taskbar', code, text) });
  biliBrowser = new BilibiliBrowser({ BrowserWindow, WebContentsView, ipcMain }, {
    profile: async () => (await Accounts()).bilibili, details: id => biliAccount.Details(id), volume: () => store.data.settings.volume,
    refresh: () => { void Accounts(); },
    add: entry => {
      if (visibleBounds.modalOpen) throw new Error('開いている追加・設定画面を閉じてから、もう一度追加ボタンを押してください。');
      biliBrowser.Hide(); mini.Restore(); Emit('add-url', entry);
    }
  });
  resumeStore = new ResumeStore(path.join(app.getPath('userData'), 'playback-resume.json'));
  sleepTimer = new SleepTimer({
    onFade: factor => SetVolume(factor),
    onExpire: () => SendToPlayer('media:command', { type: 'pause' }),
    onChange: state => Emit('sleep', state)
  });
  historyStore = new HistoryStore(path.join(app.getPath('userData'), 'play-history.json'));
  playTimeStore = new PlayTimeStore(path.join(app.getPath('userData'), 'play-time.json'));
  autoListSettings = new AutoListSettingsStore(path.join(app.getPath('userData'), 'auto-list-settings.json'));
  playCounts.onCounted = (key, at) => historyStore.Add(key, at); // 回数を数えたとき（実再生の3秒など）に、再生履歴へ足す
  historyStore.onChange = info => {
    if (info?.syncable || info?.cleared) sync?.ScheduleExtras();
    if (info?.cleared) Emit('extras-updated', { history: true });
  };
  listViews = new ListViewStore(path.join(app.getPath('userData'), 'list-views.json'));
  MigrateAliases();
  outputStore = new OutputDeviceStore(path.join(app.getPath('userData'), 'output-device.json'));
  speedStore = new PlaybackSpeed.SpeedStore(path.join(app.getPath('userData'), 'playback-speed.json'));
  // キーボードのメディアキー（再生/一時停止・次・前・停止）。アプリが前面でなくても効く（Chromium 側の標準の処理は、二重に反応するため切ってある）。
  SyncMediaKeys();

  // 同じWi-FiのiPhoneへ、動画・音声と、設定したサムネイルを渡す（既定はオフ。利用者がオンにしている間だけ待ち受ける）。送っている間は、PCを自動でスリープさせない。
  let awake = null;
  lan = new LanShare({
    directory: app.getPath('userData'), safe: safeStorage, store, offline, songCovers, onChange: () => Emit('lan', lan.Status()),
    onActive: active => { if (active) awake ??= powerSaveBlocker.start('prevent-app-suspension'); else if (awake !== null) { powerSaveBlocker.stop(awake); awake = null; } }
  });

  const ctx = MakeContext();
  ctx.ffmpeg = ffmpeg; // Start() の中の局所変数（ローカル曲の長さの取得に使う）
  require('./main/ipc-downloads.cjs')(ctx);
  require('./main/ipc-library.cjs')(ctx);
  require('./main/ipc-lists.cjs')(ctx);
  require('./main/ipc-queue.cjs')(ctx);
  require('./main/ipc-account.cjs')(ctx);
  require('./main/ipc-player.cjs')(ctx);
  require('./main/ipc-system.cjs')(ctx);
  await win.loadURL('favecus://app/index.html'); await Configure();
  sync.Start();
  if (!isSmoke) { void lan.Start().catch(error => PlayerDiagnostic('lan-start', { message: String(error.message).slice(0, 240) })); ScheduleAutoDownload('startup', 3000); thumbnailRefresh.Start(45000); }
  if (store.warning) Notify(store.warning);
  if (taskbarWarning) Notify(taskbarWarning);
  presenceTimer = setInterval(() => { if (store?.data.settings.discordEnabled && playback) UpdatePresence(); }, 5000); presenceTimer.unref();
  if (isSmoke) setTimeout(() => { process.stdout.write('FAVECUS_SMOKE_READY\n'); app.quit(); }, 1500);
}
if (!app.requestSingleInstanceLock()) app.quit();
else {
  let dataDirectoryError = null;
  try {
    const dataDirectory = isSmoke && process.env.FAVECUS_TEST_DIRECTORY ? process.env.FAVECUS_TEST_DIRECTORY : require('./core/storage/data-migration.cjs').PrepareDataDirectory(app.getPath('appData'));
    app.setPath('userData', dataDirectory);
    app.setPath('sessionData', dataDirectory);
  } catch (error) {
    dataDirectoryError = error;
  }
  if (dataDirectoryError) {
    app.whenReady().then(() => { dialog.showErrorBox('Favecus Playerを起動できません', `[FP-PLAYER-APP-START] ${dataDirectoryError.message}`); app.quit(); });
  } else {
    nativeDiagnostics = StartCrashDiagnostics({ app, crashReporter, installRoot: process.env.FAVECUS_INSTALL_ROOT, runId: process.env.FAVECUS_RUN_ID });
    PlayerDiagnostic('diagnostics-start', { started: nativeDiagnostics.started, error: nativeDiagnostics.error, electron: process.versions.electron, chromium: process.versions.chrome, platform: process.platform, arch: process.arch });
    app.on('second-instance', () => mini?.Restore());
    app.commandLine.appendSwitch('disable-features', 'HardwareMediaKeyHandling'); // メディアキーは、アプリ（core/desktop/media-keys.cjs）で1回だけ受ける
    app.whenReady().then(Start).catch(error => { PlayerDiagnostic('app-start', { message: String(error.message).slice(0, 240) }); dialog.showErrorBox('Favecus Playerを起動できません', `[FP-PLAYER-APP-START] ${error.message}`); app.quit(); });
  }
}
app.on('child-process-gone', (_event, details = {}) => PlayerDiagnostic('child-process-exited', { processType: details.type, exitReason: details.reason, exitCode: details.exitCode }));
process.on?.('uncaughtExceptionMonitor', (error, origin) => PlayerDiagnostic('uncaught-exception', { origin, name: error.name, code: error.code, message: String(error.message).slice(0, 240), stack: String(error.stack || '').split('\n').slice(0, 8).join('\n').slice(0, 3000) }));
function DisposeActiveServices() {
  sleepTimer?.Reset(); CloseChildWindows();
  offline?.Cancel();
  biliBrowser?.Destroy(); backgroundMode?.Dispose(); mini?.Destroy(); mini = null; presence?.Stop();
}
app.on('before-quit', () => {
  if (quitting) return;
  quitting = true;
  DisposeActiveServices();
  if (presenceTimer) { if (typeof clearInterval === 'function') clearInterval(presenceTimer); presenceTimer = null; }
  if (autoDownloadTimer) { clearTimeout(autoDownloadTimer); autoDownloadTimer = null; }
  mediaKeys?.Dispose(); mediaKeys = null;
  loudness?.Dispose(); coverBatch?.Dispose(); thumbnailRefresh?.Close(); thumbnailPicker?.Close();
  resumeStore?.Flush(); playTimeStore?.Flush(); loadRequest++; sync?.Dispose(); lan?.Dispose(); offline?.CancelEstimate();
  if (volumeSaveTimer) { clearTimeout(volumeSaveTimer); volumeSaveTimer = null; try { store?.PersistVolume(); } catch {} }
  CloseView(); for (const view of retiredPlayers.keys()) DisposePlayer(view); offline?.cleanup.Dispose();
});
