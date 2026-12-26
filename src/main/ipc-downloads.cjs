'use strict';
// IPC：保存（オフライン）
// main.cjs から分けたもの（動作は同じ）。状態（store・current など）は、ctx 経由で、その都度読む（S.store など）。
module.exports = function RegisterDownloads(ctx) {
  const S = ctx;
  const { Handle, ParseBilibili, ScheduleAutoDownload, SetDownloadDirectory, dialog, fs, path, shell } = ctx;
  let organizing = false;
  Handle('downloads:duplicate-summary', () => S.offline.DuplicateAudioSummary());
  Handle('downloads:organize-audio', async () => {
    if (organizing) throw new Error('重複音声を確認中です。');
    organizing = true;
    try {
      return await S.offline.OrganizeAudio(async (count, totalBytes = 0) => {
        const sizeText = totalBytes >= 1073741824 ? `${(totalBytes / 1073741824).toFixed(2)} GB` : `${(totalBytes / 1048576).toFixed(1)} MB`;
        const answer = await dialog.showMessageBox(S.win, {
          type: 'warning', buttons: ['キャンセル', '確認して整理'], defaultId: 0, cancelId: 0,
          message: `重複音声の候補が${count}件（約${sizeText}）あります。`,
          detail: '動画ファイルに破損のない映像・音声が含まれることをFFmpegで確認できた曲だけ、重複する単独の音声ファイルを削除して容量を軽くします。再生中・検証失敗のものは残します。元に戻せません。'
        });
        return answer.response === 1;
      });
    } finally { organizing = false; }
  });
  // どのリストの曲からも使われていない保存データ：件数・容量の確認と、確認のうえでの整理。
  const SizeText = bytes => bytes >= 1073741824 ? `${(bytes / 1073741824).toFixed(2)} GB` : `${(bytes / 1048576).toFixed(1)} MB`;
  Handle('downloads:unused-summary', () => S.offline.UnusedSummary());
  Handle('downloads:organize-unused', async () => {
    if (organizing) throw new Error('保存データを整理中です。');
    organizing = true;
    try {
      const result = await S.offline.OrganizeUnused(async ({ count, bytes }) => {
        const answer = await dialog.showMessageBox(S.win, {
          type: 'warning', buttons: ['キャンセル', '削除して整理'], defaultId: 0, cancelId: 0,
          message: `どのリストにもない保存データが${count}件（約${SizeText(bytes)}）あります。`,
          detail: 'リストから外した曲や削除したプレイリストの曲の、保存済みの動画・音声を削除します。再生中・内容を確認できないものは残します。「最近削除」から曲を戻したときは、保存し直しが必要です。元に戻せません。'
        });
        return answer.response === 1;
      });
      if (!result) return '';
      if (!result.removed && !result.count) return 'どのリストにもない保存データはありません。';
      return `${result.removed}件（約${SizeText(result.freed)}）を整理しました。${result.count ? `使用中・確認できない${result.count}件は残しました。` : ''}`;
    } finally { organizing = false; }
  });
  // 曲をリストに残したまま、保存した動画・音声を消す。対象：すべて（all）・リスト（playlistId）・1曲（playlistId と entryId）。
  const savedTarget = options => {
    const kinds = options?.kinds ?? ['video', 'audio'], { playlists } = S.store.data;
    if (!Array.isArray(kinds) || !kinds.length || kinds.some(kind => !['video', 'audio'].includes(kind))) throw new Error('消す形式を選んでください。');
    if (options?.all === true) return { kinds, lists: playlists.map(list => list.id) };
    const list = S.store.Playlist(String(options?.playlistId || ''));
    if (!Object.hasOwn(options, 'entryId')) return { ...S.offline.ListTarget(playlists, list.id), kinds, lists: [list.id] };
    const entry = S.store.Entry(list.id, String(options.entryId));
    if (entry.type !== 'bilibili' || entry.url !== options.entryURL) throw new Error('対象の曲が変わりました。もう一度お試しください。');
    const keys = S.offline.SongMarks(entry), same = other => other.type === 'bilibili' && [...S.offline.SongMarks(other)].some(mark => keys.has(mark));
    return { keys, kinds, lists: playlists.filter(p => p.entries.some(same)).map(p => p.id) };
  };
  // auto：自動で保存する設定のリスト（親からの設定を含む）の曲が入っているか。消しても、後でまた保存される。
  const autoSaved = lists => {
    const rules = S.autoDownloads?.All() || {}, targets = new Set(lists);
    return Object.entries(rules).some(([id, rule]) => S.store.data.playlists.some(p => p.id === id) && (targets.has(id) || rule.includeChildren && S.store.Entries(id).some(entry => targets.has(entry.playlistId))));
  };
  Handle('downloads:saved-summary', options => { const { lists, ...target } = savedTarget(options); return { ...S.offline.SavedSummary(target), auto: autoSaved(lists) }; });
  Handle('downloads:remove-saved', async options => {
    if (organizing) throw new Error('保存データを整理中です。');
    organizing = true;
    try { const { lists: _lists, ...target } = savedTarget(options); return await S.offline.RemoveSaved(target); } finally { organizing = false; }
  });
  Handle('downloads:state', () => S.offline.Snapshot());
  Handle('downloads:auto-get', () => S.autoDownloads ? S.autoDownloads.All() : {});
  Handle('downloads:auto-set', (playlistId, rule) => {
    const id = String(playlistId || '');
    S.store.Playlist(id);
    const saved = S.autoDownloads.Set(id, rule);
    if (saved) ScheduleAutoDownload('setting', 400, true);
    return { rule: saved, rules: S.autoDownloads.All() };
  });
  const downloadTarget = options => {
    if (!options || typeof options.includeChildren !== 'boolean') throw new Error('保存対象を指定してください。');
    const list = S.store.Playlist(options.playlistId), selected = { kind: options.kind, height: options.height, audioForStillVideo: options.audioForStillVideo === true, playlistId: list.id, playlistName: list.name, estimateId: options.estimateId };
    if (Object.hasOwn(options, 'entryId') || Object.hasOwn(options, 'entryURL')) {
      if (options.includeChildren || typeof options.entryId !== 'string' || typeof options.entryURL !== 'string') throw new Error('保存する1曲を指定してください。');
      const entry = S.store.Entry(list.id, options.entryId);
      if (entry.type !== 'bilibili' || ParseBilibili(options.entryURL).url !== entry.url) throw new Error('保存対象が変更されました。動画の編集を開き直してください。');
      return { entries: [{ ...entry, playlistId: list.id }], options: { ...selected, entryId: entry.id, entryURL: entry.url } };
    }
    return { entries: options.includeChildren ? S.store.Entries(list.id) : list.entries.map(e => ({ ...e, playlistId: list.id })), options: selected };
  };
  // 選んだ曲（Bilibili）を、まとめて保存する（音声。見積もりの確認は省く）。曲を持つリストは、まちまち。
  Handle('downloads:save-selected', options => {
    if (!options || !Array.isArray(options.entries) || !options.entries.length || options.entries.length > 10000) throw new Error('保存する曲を選んでください。');
    const entries = [];
    for (const ref of options.entries) { const entry = S.store.Entry(String(ref?.playlistId), String(ref?.entryId)); if (entry.type === 'bilibili') entries.push({ ...entry, playlistId: String(ref.playlistId) }); }
    if (!entries.length) throw new Error('保存できる曲がありません。');
    return S.offline.Start(entries, { kind: options.kind === 'video' ? 'video' : 'audio', height: Number(options.height) || 720, playlistId: entries[0].playlistId, playlistName: '選んだ曲' });
  });
  Handle('downloads:estimate', options => { const target = downloadTarget(options); return S.offline.Estimate(target.entries, target.options); });
  Handle('downloads:estimate-cancel', () => S.offline.CancelEstimate());
  Handle('downloads:start', options => { const target = downloadTarget(options); return S.offline.Start(target.entries, target.options); });
  Handle('downloads:cancel', () => S.offline.Cancel());
  Handle('downloads:prefer', value => S.offline.PreferSaved(value));
  Handle('downloads:directory', async () => { if (S.offline.controller) throw new Error('保存中は保存先を変更できません。'); const result = await dialog.showOpenDialog(S.win, { title: '動画・音声の保存先', defaultPath: S.offline.directory, properties: ['openDirectory', 'createDirectory'] }); return result.canceled || !result.filePaths?.[0] ? S.offline.Snapshot() : SetDownloadDirectory(result.filePaths[0]); });
  Handle('downloads:open', async () => { fs.mkdirSync(S.offline.directory, { recursive: true }); if (await shell.openPath(S.offline.directory)) throw new Error('保存先を開けませんでした。'); return true; });
  Handle('downloads:reveal', (playlistId, entryId, kind = null) => {
    const entry = S.store.Entry(String(playlistId), String(entryId));
    let target = null;
    if (entry.type === 'local') {
      const name = String(entry.fileName || '');
      if (!name || name.includes('/') || name.includes('\\') || name.includes('..')) throw new Error('保存されたファイルが見つかりません。');
      const candidate = path.join(S.store.media, name);
      if (fs.existsSync(candidate)) target = candidate;
    } else if (entry.type === 'bilibili') {
      const order = kind === 'audio' ? ['audio'] : kind === 'video' ? ['video'] : ['video', 'audio'];
      for (const k of order) {
        const record = S.offline.Find(entry, k, true);
        const file = record && S.offline.File(record.token);
        if (file?.path && fs.existsSync(file.path)) { target = file.path; break; }
      }
    }
    if (!target) throw new Error('保存されたファイルが見つかりません。');
    shell.showItemInFolder(target);
    return true;
  });
};
