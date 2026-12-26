'use strict';
// 開発用HTTPプレビューでのみ、同じ保存処理をローカルサーバーへ接続する。
if (!window.favecusApp && location.hostname === '127.0.0.1' && location.search === '?preview=1') {
  const note = document.createElement('div'); note.className = 'preview-note'; note.textContent = '開発用プレビュー：動画再生・Discord接続はデスクトップ版で使用'; document.body.append(note);
  const listeners = new Set(), previewViews = {};
  // 模擬のサムネイル（実機と同じ、長辺320px）。実際の動画画像は取得しない。
  const Thumbnail = id => { let h = 0; for (const c of String(id)) h = (h * 31 + c.charCodeAt(0)) >>> 0; const canvas = document.createElement('canvas'); canvas.width = 320; canvas.height = 180; const g = canvas.getContext('2d'), hue = h % 360;
    const gradient = g.createLinearGradient(0, 0, canvas.width, canvas.height); gradient.addColorStop(0, `hsl(${hue} 70% 55%)`); gradient.addColorStop(1, `hsl(${(hue + 60) % 360} 70% 35%)`); g.fillStyle = gradient; g.fillRect(0, 0, canvas.width, canvas.height);
    g.fillStyle = '#ffffff55'; g.font = 'bold 52px sans-serif'; g.fillText('PREVIEW', 38, 108); return canvas.toDataURL('image/jpeg', 0.85); };
  const send = async (name, ...args) => {
    const response = await fetch('/api', { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ name, args }) });
    const result = await response.json(); if (!result.ok) throw new Error(result.error); return result.value;
  };
  // デスクトップ版は前面表示の状態を通知する。プレビューでは表示中を前面として通知し、サムネイルの取得を有効にする。
  const announce = () => listeners.forEach(cb => cb({ type: 'foreground', value: document.visibilityState === 'visible' }));
  setTimeout(announce, 300); document.addEventListener('visibilitychange', announce);
  // 同期設定の模擬（通信しない。画面の操作と状態表示の確認用）。
  const demoSync = { url: '', enabled: false, configured: false, signedIn: false, email: '', encryption: true, state: 'off', error: '', lastSyncAt: 0, pending: 0, conflicts: 0 };
  const syncApi = async command => {
    if (command.action === 'configure') { if (!/^https:\/\/[a-z0-9-]+\.supabase\.co\/?$/.test(command.url || '')) throw new Error('SupabaseのURLが正しくありません。'); Object.assign(demoSync, { url: command.url, configured: true }); }
    else if (command.action === 'send-code') { if (!demoSync.configured) throw new Error('先に接続先を保存してください。'); demoSync.email = command.email; }
    else if (command.action === 'verify') { if (command.code !== '123456') throw new Error('コードが正しくないか、期限が切れています。（模擬：123456）'); demoSync.signedIn = true; }
    else if (command.action === 'sign-out') demoSync.signedIn = false;
    else if (command.action === 'enable') Object.assign(demoSync, { enabled: true, state: 'idle', lastSyncAt: Date.now() });
    else if (command.action === 'unblock') Object.assign(demoSync, { state: 'idle', canUnblock: false })
    else if (command.action === 'reset') Object.assign(demoSync, { enabled: false, state: 'off', signedIn: false });
    else if (command.action === 'disable') Object.assign(demoSync, { enabled: false, state: 'off' });
    else if (command.action === 'now') demoSync.lastSyncAt = Date.now();
    return { ...demoSync };
  };
  let previewSaved = [];
  const previewAutoRules = {}, previewCovers = new Map();
  // 保存の印の見本：1曲目は動画、2曲目は音声を保存済みにする（実際のファイルはない）。
  setTimeout(async () => { const [video, audio] = (await send('state')).state.playlists[0].entries.filter(e => e.url); previewSaved = [video && { url: video.url, kind: 'video' }, video && { url: video.url, kind: 'audio' }, audio && { url: audio.url, kind: 'audio' }].filter(Boolean); ShowSaved(); }, 300);
  const ShowSaved = () => listeners.forEach(cb => cb({ type: 'downloads', value: { available: previewSaved } }));
  const SavedIn = async target => { const list = target.all ? null : (await send('state')).state.playlists.find(p => p.id === target.playlistId); return previewSaved.filter(s => (target.all || (target.entryURL ? s.url === target.entryURL : list.entries.some(e => e.url === s.url))) && (!target.kinds || target.kinds.includes(s.kind))); };
  let previewOutput = '';
  let previewAutoListSettings = { limits: { frequent: 50, recent: 50, unplayed: 50, favorites: 50, history: 50 }, frequentMin: 1, recentDays: 0 };
  window.favecusApp = {
    sync: syncApi, state: () => send('state'), action: action => send('action', action),
    entryThumbnail: async (_playlistId, entryId) => previewCovers.get(entryId) || Thumbnail(entryId),
    songCover: async (playlistId, entryId, data) => {
      const before = previewCovers.get(entryId) || null; if (data) previewCovers.set(entryId, data); else previewCovers.delete(entryId);
      listeners.forEach(cb => cb({ type: 'thumbnails', value: [entryId] }));
      const entries = (await send('state')).state.playlists.flatMap(p => p.entries); return { covers: entries.filter(e => previewCovers.has(e.id)).map(e => e.fileName), before };
    },
    accounts: async () => ({}),
    listViewSet: async (id, view) => { const EV = window.FavecusEntryView, v = EV.Normalize(view); if (!EV.IsActive(v)) delete previewViews[id]; else previewViews[id] = v; return previewViews[id] || null; },
    listStats: async id => { const result = {}; const data = (await send('state')).state; const list = data.playlists.find(p => p.id === id); (list ? list.entries : []).forEach((entry, i) => { result[entry.id] = { count: (i * 7) % 5, favorite: i % 4 === 0, saved: i % 3 === 0 }; }); return result; },
    favorite: async (playlistId, entryId, value) => (value ? [entryId] : []),
    favoriteMany: async (refs, value) => (value ? refs.map(r => r.entryId) : []),
    autoList: async kind => (kind ? [] : { frequent: 0, recent: 0, unplayed: 0, favorites: 0, history: 0 }),
    autoListSettings: async next => { if (next) previewAutoListSettings = { ...previewAutoListSettings, ...next }; return previewAutoListSettings; },
    clearHistory: async () => true,
    stats: async () => ({ total: 0, totalSeconds: 0, months: [], thisMonthTop: [], top: [] }),
    audit: async () => ({ checked: 0, duplicates: [], missing: [] }),
    outputGet: async () => previewOutput,
    outputSet: async name => { previewOutput = name || ''; return previewOutput; },
    trashList: async () => [],
    trashRestore: async () => [],
    trashDelete: async () => [],
    trashClear: async () => [],
    autoDownloadsGet: async () => ({ ...previewAutoRules }),
    autoDownloadsSet: async (playlistId, rule) => { if (rule) previewAutoRules[playlistId] = rule; else delete previewAutoRules[playlistId]; return { ...previewAutoRules }; },
    duplicateAudioSummary: async () => ({ count: 0, bytes: 0 }),
    organizeAudio: async () => '重複音声の候補はありません。',
    unusedDownloadsSummary: async () => ({ count: 3, bytes: 52428800, held: 0 }),
    organizeUnusedDownloads: async () => '3件（約50.0 MB）を整理しました。',
    savedSummary: async target => { const found = await SavedIn(target), kinds = { video: 0, audio: 0 }; for (const s of found) kinds[s.kind] += s.kind === 'video' ? 41943040 : 6291456; return { count: found.length, bytes: kinds.video + kinds.audio, kinds, shared: 0, auto: false }; },
    removeSaved: async target => { const found = await SavedIn(target); previewSaved = previewSaved.filter(s => !found.includes(s)); ShowSaved(); return { removed: found.length, freed: 0, kept: 0 }; },
    saveSelected: async () => ({}),
    moveTracks: async () => ({ state: (await send('state')).state, mappings: [] }),
    speed: async value => { listeners.forEach(cb => cb({ type: 'speed', value })); return value; },
    sleepTimer: async () => null,
    entryDuration: async () => 0,
    bounds: () => {},
    onEvent: cb => { listeners.add(cb); return () => listeners.delete(cb); }
  };
  for (const name of [
    'videoFullscreen', 'resetPlayCounts', 'openRelease', 'shortcut',
    'downloads', 'estimateDownload', 'cancelDownloadEstimate', 'downloadPlaylist', 'cancelDownload', 'downloadDirectory', 'openDownloads', 'revealSavedFile', 'preferSaved',
    'prepareAdd', 'prepareFiles', 'prepareFolder', 'commitAdd', 'cancelAdd',
    'importLibrary', 'commitImport', 'cancelImport', 'exportLibrary', 'transferEntry', 'replaceEntryURL', 'resolveURL',
    'play', 'playInParent', 'shufflePlay', 'playEverything', 'autoPlay', 'resumeLast',
    'queueReorder', 'queueRemove', 'queueClear', 'queueJump', 'queueInsert',
    'browseBilibili', 'command', 'openOfficial', 'help', 'discordPortal', 'discordGuide', 'discordImage', 'taskbarLog', 'taskbarGuide',
    'login', 'favoriteFolders', 'favoriteVideos', 'playlistSources', 'playlistVideos', 'playlistParts', 'volume', 'mini'
  ]) window.favecusApp[name] = () => { throw new Error('この操作はデスクトップ版で使用できます。'); };
}
