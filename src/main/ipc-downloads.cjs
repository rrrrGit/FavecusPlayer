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
    if (!entries.length) throw new Error('保存できるBilibiliの曲がありません。');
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
