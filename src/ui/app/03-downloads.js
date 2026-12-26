'use strict';
// 画面（app.js）を、読み込み順に分けたもの：保存（オフライン）の表示と操作、曲のメニュー、移動。全体は、classic script として順に読み込む（index.html）。
function UpdateDownloads(value = {}) {
  const wasBusy = ['running', 'cancelling'].includes(downloadInfo.job?.status);
  downloadInfo = { ...downloadInfo, ...value }; const job = downloadInfo.job, busy = ['running', 'cancelling'].includes(job?.status);
  if (value.available) {
    savedKinds = new Map(); for (const item of value.available) { const kinds = savedKinds.get(item.url) || new Set(); kinds.add(item.kind); savedKinds.set(item.url, kinds); }
    ClearListViewStats();
    for (const badge of $('entries').querySelectorAll('.entry-type')) if (badge.dataset.mediaUrl) PaintSavedBadge(badge, { type: 'bilibili', url: badge.dataset.mediaUrl });
    for (const [badge, entry] of homeSearchBadges) PaintSavedBadge(badge, entry);
    if (state && !allListsView) {
      const view = ListView(ViewScope());
      if (view && view.saved !== 'any') RenderEntries();
    }
    if (state) UpdateTransport();
  }
  $('downloads-status').textContent = busy ? '保存の状況' : '動画・音声の保存';
  clearTimeout(downloadPanelTimer);
  const remaining = !busy && typeof job?.endedAt === 'number' ? Math.max(0, job.endedAt + 5000 - Date.now()) : 0;
  $('download-mini').classList.toggle('hidden', !busy && !remaining);
  $('download-mini-cancel').classList.toggle('hidden', !busy); $('download-mini-cancel').disabled = job?.status === 'cancelling';
  if (job) {
    const active = job.active || [], fraction = active.reduce((n, a) => n + Math.min(.95, a.totalBytes > 0 ? a.bytes / a.totalBytes : /形式|サムネイル/.test(a.phase) ? .95 : 0), 0);
    $('download-mini-gauge').value = job.status === 'completed' || job.status === 'partial' ? 100 : Math.min(busy ? 99 : 100, 100 * (job.finished + fraction) / Math.max(1, job.total));
    $('download-mini-label').textContent = busy ? `${job.status === 'cancelling' ? '中止しています' : '保存中'} ${job.finished} / ${job.total}件` : job.status === 'completed' ? '保存が終了しました。' : job.status === 'partial' ? `保存が終了しました。失敗 ${job.failed}件` : job.status === 'cancelled' ? '保存を中止しました。' : '保存を中断しました。';
    $('download-mini-detail').textContent = busy ? (job.remainingSeconds == null ? '' : `残り約${DownloadTime(job.remainingSeconds)}`) : job.failed || job.thumbnailFailed ? '「動画・音声の保存」で、保存できなかった曲を確かめられます。' : '';
    if (remaining) downloadPanelTimer = setTimeout(() => $('download-mini').classList.add('hidden'), remaining);
  }
  if (wasBusy && !busy) void refreshDownloadEstimate?.();
  if (!$('download-start')) return;
  $('download-path').textContent = downloadInfo.directory || '標準の保存先';
  for (const id of ['download-kind', 'download-children', 'download-directory', 'download-list-picker']) if ($(id)) $(id).disabled = busy || downloadStarting;
  $('download-start').disabled = busy || downloadStarting || !downloadTargetCount;
  $('download-height').disabled = busy || downloadStarting || $('download-kind').value === 'audio'; $('download-stop').disabled = job?.status === 'cancelling'; $('download-stop').classList.toggle('hidden', !busy); $('download-start').classList.toggle('hidden', busy); $('modal-cancel').textContent = busy ? '閉じる' : 'キャンセル';
  if ($('download-audio-for-still')) $('download-audio-for-still').disabled = busy || downloadStarting || $('download-kind').value === 'audio';
  const states = { running: '保存しています', cancelling: '中止しています', cancelled: '保存を中止しました', completed: '保存が終わりました', partial: '一部の曲を保存できませんでした', failed: '保存が途中で止まりました' };
  $('download-progress').textContent = !job ? '' : [`${job.playlistName}　${states[job.status]}（${job.finished} / ${job.total}曲${job.failed ? `、失敗${job.failed}曲` : ''}）`, busy ? (job.active || []).map(a => a.title).join('\n') : '', busy && job.remainingSeconds != null ? `残り約${DownloadTime(job.remainingSeconds)}` : ''].filter(Boolean).join('\n');
  if (!downloadEstimate && value?.estimateProgress && value.estimateProgress.playlistId === downloadPicker?.get() && !value.estimateProgress.entryId) $('download-estimate').textContent = `容量を確認中 ${value.estimateProgress.checked} / ${value.estimateProgress.total}件…`;
  $('download-errors').replaceChildren(); for (const failure of job?.failures?.slice(-20) || []) $('download-errors').append(Element('p', '', `${failure.title}：[${failure.code || 'FP-DOWNLOAD-UNKNOWN'}] ${failure.message}${failure.recordId ? ` 記録ID: ${failure.recordId}` : ''}`));
  for (const warning of job?.warnings?.slice(-20) || []) $('download-errors').append(Element('p', 'form-note', `${warning.title}：[${warning.code || 'FP-DOWNLOAD-COVER'}] ${warning.message}${warning.recordId ? ` 記録ID: ${warning.recordId}` : ''}`));
}
// 「…」の左隣に出す印。動画を保存・音声を保存・ローカルファイルは、絵と色だけで分ける（iPhone版の SavedMark と同じ）。両方保存した曲は動画。
const SAVED_ICONS = { video: 'film', both: 'film', audio: 'note', local: 'file', missing: 'file' };
function SavedState(entry) {
  if (entry.type === 'local') return entry.missing ? { label: 'ファイルなし', detail: 'ファイルが見つかりません。', kind: 'missing' } : { label: '', detail: 'PCから追加したローカルファイルです。', kind: 'local' };
  const kinds = savedKinds.get(entry.url), video = kinds?.has('video'), audio = kinds?.has('audio');
  return video ? { label: '', detail: audio ? '動画と音声を保存しています。' : '動画を保存しています。', kind: audio ? 'both' : 'video' } : audio ? { label: '', detail: '音声だけを保存しています。', kind: 'audio' } : { label: '未保存', detail: 'まだ保存していません。オンラインで再生します。', kind: 'none' };
}
function PaintSavedBadge(badge, entry, playbackDetail = '') {
  const value = SavedState(entry), detail = value.detail + (playbackDetail ? ` ${playbackDetail}` : '');
  SetTitle(badge, detail); badge.setAttribute('aria-label', detail);
  if (badge.dataset.savedKind !== value.kind) { badge.dataset.savedKind = value.kind; badge.replaceChildren(...(SAVED_ICONS[value.kind] ? [Icon(SAVED_ICONS[value.kind])] : []), ...(value.label ? [Element('span', '', value.label)] : [])); }
  if (entry.type === 'bilibili') { if (badge.dataset.mediaUrl !== entry.url) badge.dataset.mediaUrl = entry.url; } else delete badge.dataset.mediaUrl;
}
function DownloadBytes(bytes) { return bytes >= 1073741824 ? `${(bytes / 1073741824).toFixed(2)} GB` : `${(bytes / 1048576).toFixed(1)} MB`; }
function DownloadTime(seconds) { if (seconds < 60) return `${Math.ceil(seconds)}秒`; const minutes = Math.ceil(seconds / 60); return minutes < 60 ? `${minutes}分` : `${Math.floor(minutes / 60)}時間${minutes % 60}分`; }
function DownloadEstimateText(e) {
  const n = e.total - e.skipped; if (!n) return `${e.total}曲すべて保存済みです。`;
  return `${n}曲を保存します。${e.unknown && !e.projected ? '少なくとも' : '約'}${DownloadBytes(e.fileBytes)}${e.secondsMin == null ? '' : `、${DownloadTime(e.secondsMin)}〜${DownloadTime(e.secondsMax)}`}`
    + (e.freeBytes == null ? '' : `\n空き容量 ${DownloadBytes(e.freeBytes)}`) + (e.freeBytes != null && e.requiredBytes > e.freeBytes ? '\n空き容量が足りません。保存先を変えてください。' : '')
    + (e.failures?.length ? `\n${e.failures.map(f => `${f.title}：${f.message}`).join('\n')}` : '');
}
const VIDEO_HEIGHTS = [['360', '360p'], ['480', '480p'], ['720', '720p'], ['1080', '1080p']];
// 1曲の保存：押したボタンのすぐ下で、形式を選んで保存する。
function SaveEntryPopup(target, anchor, at = null) {
  const entry = DownloadEntry(target); if (!entry) { Toast('この曲は移動か削除されています。'); return; }
  let kind = 'video', height = 720, revision = 0, estimate = null;
  // 閉じると見積もりを取り消すため、保存が始まってから閉じる。断られたときは、開いたままにして選び直せるようにする。
  const status = Element('p', 'popup-text'), start = Button('保存', 'button primary', async () => {
    start.disabled = true; const token = ++revision;
    try { UpdateDownloads(await api.downloadPlaylist({ ...options(), ...(estimate ? { estimateId: estimate.id } : {}) })); if (popup?.box === box) ClosePopup(); }
    catch (error) { estimate = null; if (token === revision) { status.textContent = error.message; start.disabled = false; } else Toast(error.message, { error: true }); }
  });
  const options = () => ({ ...target, kind, height, includeChildren: false });
  const measure = async () => {
    const token = ++revision; estimate = null; start.disabled = false; status.textContent = '容量を確認しています…';
    if (['running', 'cancelling'].includes(downloadInfo.job?.status)) { status.textContent = 'ほかの曲を保存しています。終わってから保存できます。'; start.disabled = true; return; }
    try { const result = await api.estimateDownload(options()); if (token !== revision) return; estimate = result; start.disabled = !!result.skipped; status.textContent = result.skipped ? '保存済みです。' : `約${DownloadBytes(result.fileBytes)}`; } catch (error) { if (token === revision) status.textContent = error.message; }
  };
  const box = OpenPopup(anchor, 'この曲を保存', box => {
    const quality = Chips('画質', VIDEO_HEIGHTS, String(height), value => { height = Number(value); void measure(); }), disable = () => { for (const chip of quality.children) chip.disabled = kind === 'audio'; };
    box.append(Element('p', 'popup-title', EntryTitle(entry))); PopupField(box, '形式', Chips('形式', [['video', '動画'], ['audio', '音声だけ']], kind, value => { kind = value; disable(); void measure(); })); PopupField(box, '画質', quality);
    const actions = Element('div', 'popup-actions between'); actions.append(status, start); box.append(actions); disable();
  }, { className: 'popup-edit', at, onClose: () => { revision++; refreshDownloadEstimate = null; void api.cancelDownloadEstimate(); } });
  if (box) { refreshDownloadEstimate = measure; void measure(); }
}
function DownloadEntry(target) { return state.playlists.find(p => p.id === target.playlistId)?.entries.find(e => e.id === target.entryId && e.type === 'bilibili' && e.url === target.entryURL); }
function DownloadsDialog(target = null, listId = List()?.id) {
  if (target?.entryId) return SaveEntryPopup(target, $('transport-more'));
  const list = state.playlists.find(p => p.id === listId); if (!list) return;
  downloadEstimate = null; downloadTargetCount = 0;
  const box = Element('div', 'set-page'), picker = Element('fieldset', 'download-picker'), chosen = Element('span', 'set-value'), fold = Element('details', 'set-details'), summary = Element('summary', 'set-row'), card = Element('div', 'set-card'); picker.id = 'download-list-picker';
  summary.append(Element('span', 'set-label', '保存するリスト'), chosen, Icon('down')); fold.append(summary, picker); card.append(fold);
  const kind = SettingsPick('形式', [['video', '動画'], ['audio', '音声だけ']], 'video', () => {}), height = SettingsPick('画質', VIDEO_HEIGHTS, '720', () => {}, '配信されていない画質を選んだときは、いちばん近い画質で保存します。');
  const kindSelect = kind.querySelector('select'), heightSelect = height.querySelector('select'); kindSelect.id = 'download-kind'; heightSelect.id = 'download-height';
  const children = Switch('中のリストの曲も保存する', true, () => {}), still = Switch('静止画だけの動画は音声で保存する', state.settings.audioForStillVideo !== false, () => {}); children.querySelector('input').id = 'download-children'; still.querySelector('input').id = 'download-audio-for-still';
  const path = Element('span', 'set-value path'); path.id = 'download-path'; const change = RowButton('変更', () => Run(async () => { const result = await api.downloadDirectory(); if (valid()) { UpdateDownloads(result); await recalculate(); } })); change.id = 'download-directory';
  const text = (id, className) => { const node = Element('p', className); node.id = id; node.setAttribute('role', 'status'); return node; };
  const errors = Element('div', 'download-errors'); errors.id = 'download-errors';
  box.append(card, SettingsGroup('', kind, height, still, children, SettingsRow('保存先', '', path, change, RowButton('開く', () => Run(() => api.openDownloads())))), text('download-estimate', 'set-note download-estimate'), text('download-progress', 'set-note download-progress'), errors);
  OpenModal('動画・音声の保存', box, null);
  const stop = Button('保存を中止', 'button secondary', async () => UpdateDownloads(await api.cancelDownload())), start = Button('保存', 'button primary', async () => {
    if (!downloadTargetCount || downloadStarting || ['running', 'cancelling'].includes(downloadInfo.job?.status)) return;
    const input = { ...options(), ...(downloadEstimate ? { estimateId: downloadEstimate.id } : {}) }; revision++; downloadEstimate = null; downloadStarting = true; UpdateDownloads();
    try { const result = await api.downloadPlaylist(input); UpdateDownloads(result); if (valid()) CloseModal(); } finally { downloadStarting = false; if (valid()) UpdateDownloads(); }
  }); start.id = 'download-start'; stop.id = 'download-stop'; $('modal-actions').append(stop, start);
  const epoch = modalEpoch; let revision = 0; const valid = () => modalEpoch === epoch && $('modal').open;
  const options = () => ({ playlistId: downloadPicker.get(), kind: kindSelect.value, height: Number(heightSelect.value), includeChildren: $('download-children').checked, audioForStillVideo: kindSelect.value === 'video' && $('download-audio-for-still').checked });
  const recalculate = async () => {
    const nonce = ++revision; downloadEstimate = null; if (!valid()) return;
    const input = options(), selected = state.playlists.find(p => p.id === input.playlistId), entries = selected ? (input.includeChildren ? tree.Entries(state, selected.id) : selected.entries) : [];
    children.classList.toggle('hidden', !selected?.childIds?.length); still.classList.toggle('hidden', input.kind === 'audio'); height.classList.toggle('hidden', input.kind === 'audio');
    chosen.textContent = selected?.name || '';
    downloadTargetCount = new Set(entries.filter(e => e.type === 'bilibili').map(e => e.url)).size; UpdateDownloads();
    if (['running', 'cancelling'].includes(downloadInfo.job?.status)) { $('download-estimate').textContent = ''; return; }
    if (!downloadTargetCount) { $('download-estimate').textContent = 'このリストに、保存できる曲はありません。'; return; }
    $('download-estimate').textContent = '容量を確認しています…';
    try { const result = await api.estimateDownload(input); if (!valid() || nonce !== revision) return; downloadEstimate = result; $('download-estimate').textContent = DownloadEstimateText(result); }
    catch (error) { if (valid() && nonce === revision) $('download-estimate').textContent = `容量を確認できませんでした。${error.message}`; }
    finally { if (valid() && nonce === revision) UpdateDownloads(); }
  };
  downloadPicker = window.FavecusParentPicker(picker, state, { selected: downloadInfo.job?.status === 'running' ? downloadInfo.job.playlistId : list.id, allowRoot: false, label: 'リスト名で検索', ...PickerThumbOptions(picker), onChange: () => { fold.open = false; void recalculate(); } });
  refreshDownloadEstimate = recalculate; cancelModal = () => { revision++; downloadEstimate = null; downloadPicker = null; refreshDownloadEstimate = null; return api.cancelDownloadEstimate(); };
  for (const id of ['download-children', 'download-kind', 'download-height']) $(id).onchange = () => { void recalculate(); };
  UpdateDownloads(); void recalculate(); void Run(async () => { const value = await api.downloads(); if (valid() && !downloadStarting) UpdateDownloads(value); });
}

// 曲をリストに残したまま、保存した動画・音声を消す。target：{ all } か { playlistId } か { playlistId, entryId, entryURL }。
async function RemoveSavedPopup(target, anchor, { at = null, after = null } = {}) {
  const info = await api.savedSummary(target);
  if (!info.count) { Toast(info.shared ? `ほかのリストにもある${info.shared}曲の分だけのため、消すものはありません。` : '消せる保存データはありません。'); return; }
  const song = !!target.entryId, choose = song && info.kinds.video > 0 && info.kinds.audio > 0; let kinds = ['video', 'audio'].filter(kind => info.kinds[kind] > 0); // 画面に出した形式だけを消す
  OpenPopup(anchor, '保存したデータを消す', box => {
    const size = kinds.reduce((sum, kind) => sum + info.kinds[kind], 0), what = kinds.length > 1 ? '動画と音声' : kinds[0] === 'video' ? '動画' : '音声';
    box.append(Element('p', 'popup-title', target.all ? '保存したデータをすべて消す' : '保存したデータを消す'));
    if (choose) PopupField(box, '消すもの', Chips('消すもの', [['both', '動画と音声'], ['video', '動画だけ'], ['audio', '音声だけ']], kinds.length > 1 ? 'both' : kinds[0], value => { kinds = value === 'both' ? ['video', 'audio'] : [value]; popup?.repaint(); }));
    box.append(Element('p', 'popup-text', [`このPCに保存した${what}（${DownloadBytes(size)}）を消します。曲はリストに残ります。元に戻せません。`,
      target.all ? '「最近削除」にある曲の分も消します。PCから追加したファイルは消しません。' : '',
      info.shared ? `ほかのリストにもある${info.shared}曲の分は残します。` : '',
      info.auto ? '自動で保存するリストの曲は、後でまた保存されます。' : ''].filter(Boolean).join('\n')));
    const actions = Element('div', 'popup-actions');
    actions.append(Button('キャンセル', 'button secondary', () => ClosePopup(true)), Button(target.all ? 'すべて消す' : '消す', 'button secondary danger', async () => {
      ClosePopup(true); let done; try { done = await api.removeSaved({ ...target, kinds }); } finally { await after?.(); }
      Toast(!done.kept ? '保存したデータを消しました。' : `${done.removed ? `${done.removed}件を消しました。` : ''}再生中か使用中の${done.kept}件は残しました。`);
    }));
    box.append(actions);
  }, { className: 'popup-confirm', at });
}
// 曲のメニュー：「•••」と右クリックで、同じ内容を開く。いちばん上で名前を変えられる。
function EntryMenu(entry, anchor = null, at = null) {
  const ownerId = entry.playlistId || List()?.id; if (!ownerId) return;
  const target = { playlistId: ownerId, entryId: entry.id, entryURL: entry.url }, node = anchor || EnsureRowBuilt(entryRows.get(entry.id))?.querySelector('.entry-more') || $('entries');
  const queue = where => async () => { const r = await api.queueInsert(ownerId, entry.id, where); Toast(r?.ok ? where === 'next' ? '次に再生します。' : '最後に再生します。' : '追加できませんでした。'); };
  OpenPopup(node, `${EntryTitle(entry)}の操作`, box => {
    const name = Element('input', 'set-input'); name.maxLength = 180; name.value = EntryTitle(entry); name.setAttribute('aria-label', '曲名');
    name.onchange = () => { if (name.value.trim() && name.value !== EntryTitle(entry)) return Run(() => Action({ type: 'title', playlistId: ownerId, entryId: entry.id, title: name.value })); }; name.onkeydown = event => { if (event.key === 'Enter' && !event.isComposing) { event.preventDefault(); name.blur(); ClosePopup(true); } };
    const favorite = IsFavorite(entry.id), found = PlacesOf(entry), saved = SavedState(entry).kind, parent = allListsView ? null : PlayableParent(ViewScope()), playing = HasView();
    const file = ['both', 'video'].includes(saved) ? 'video' : saved === 'audio' ? 'audio' : null;
    box.append(name);
    PopupItems(box, [
      ['再生', () => PlayEntry(entry), { icon: 'play' }],
      ...(playing ? [['次に再生', queue('next'), { icon: 'play-next' }], ['最後に再生', queue('end'), { icon: 'queue-end' }]] : []),
      ...(parent ? [[`ここから「${parent.name}」全体を再生`, () => PlaybackAction(() => api.playInParent(ViewScope(), entry.id)), { icon: 'list' }]] : []),
      null,
      [favorite ? 'お気に入りから外す' : 'お気に入りに追加', () => Run(() => SetFavorite(ownerId, entry.id, !favorite)), { icon: favorite ? 'heart-fill' : 'heart' }],
      ['別のリストへ追加・移動', () => TransferEntry(ownerId, entry), { icon: 'move' }],
      ...(found ? [[`この曲があるリスト（${found.length}）`, () => ShowPlaces(entry, found, node, at), { icon: 'folder' }]] : []),
      null,
      ...(entry.type === 'bilibili' ? [[saved === 'none' ? '保存' : '別の形式で保存', () => SaveEntryPopup(target, node, at), { icon: 'download' }]] : []),
      ...(file || saved === 'local' ? [['保存した場所を開く', () => Run(() => api.revealSavedFile(ownerId, entry.id, file)), { icon: 'file' }]] : []),
      ...(file && api.removeSaved ? [['保存したデータを消す', () => RemoveSavedPopup(target, node, { at }), { icon: 'trash' }]] : []),
      ...(CanSetCover(entry) ? [[songCovers.has(entry.fileName) ? 'サムネイルを変える' : 'サムネイルを設定', () => ChooseSongCover(ownerId, entry), { icon: 'image' }]] : []),
      ...(CanSetCover(entry) && songCovers.has(entry.fileName) ? [['サムネイルを外す', () => SetSongCover(ownerId, entry, null), { icon: 'close' }]] : []),
      ...(entry.type === 'bilibili' && api?.replaceEntryURL ? [['動画のURLを変える', () => ReplaceEntryURLDialog(ownerId, entry), { icon: 'link' }]] : []),
      null,
      ['リストから外す', () => Action({ type: 'remove', playlistId: ownerId, entryId: entry.id }), { icon: 'remove', danger: true }]
    ]);
  }, { className: 'popup-entry', at });
}
// サムネイルを自分で選べるのは、PCに追加した音声ファイルの曲だけ（main の song-covers.cjs と同じ条件）。
const CanSetCover = entry => entry.type === 'local' && /\.(?:wav|mp3|flac|m4a|ogg)$/.test(entry.fileName || '') && !!api?.songCover;
const COVER_SIDE = 1920, COVER_LENGTH = 4000000; // 長辺（px）と、main へ渡すデータURLの長さの上限（画像で約3MB）
let coverInput = null; // 選ぶ画面を閉じるまで、入力欄を残しておく
function ChooseSongCover(playlistId, entry) {
  coverInput = Element('input'); coverInput.type = 'file'; coverInput.accept = 'image/*';
  coverInput.onchange = () => { const file = coverInput.files?.[0]; if (file) return Run(async () => SetSongCover(playlistId, entry, await CoverFromFile(file))); };
  coverInput.click();
}
// 選んだ画像を、向きを直し、大きすぎるものは縮めて、JPEGにする。透明な部分は、画面と同じ暗い色で埋める。
async function CoverFromFile(file) {
  let image; try { image = await createImageBitmap(file); } catch { throw new Error('この画像は読み取れません。PNG・JPEG・WebPの画像を選んでください。'); }
  const scale = Math.min(1, COVER_SIDE / Math.max(image.width, image.height)), canvas = Element('canvas'), paint = canvas.getContext('2d');
  canvas.width = Math.max(1, Math.round(image.width * scale)); canvas.height = Math.max(1, Math.round(image.height * scale));
  paint.fillStyle = '#171821'; paint.fillRect(0, 0, canvas.width, canvas.height); paint.imageSmoothingQuality = 'high'; paint.drawImage(image, 0, 0, canvas.width, canvas.height); image.close();
  for (const quality of [.9, .8, .65, .5]) { const data = canvas.toDataURL('image/jpeg', quality); if (data.length <= COVER_LENGTH) return data; }
  throw new Error('画像が大きすぎます。小さい画像を選んでください。');
}
async function SetSongCover(playlistId, entry, data) {
  const { covers, before } = await api.songCover(playlistId, entry.id, data); songCovers = new Set(covers);
  Toast(data ? 'サムネイルを設定しました。' : 'サムネイルを外しました。', { undo: { run: async () => { songCovers = new Set((await api.songCover(playlistId, entry.id, before)).covers); } } });
}
function ReplaceEntryURLDialog(playlistId, entry) {
  if (!entry || entry.type !== 'bilibili') return;
  const places = PlacesOf(entry)?.length || 1, page = Element('div'), field = Element('label', 'field', '新しいURL、またはBV番号'), input = Element('input'), now = Element('p', 'set-note', `いまのURL：${entry.url || entry.videoId || ''}`); input.id = 'replace-url-input'; input.maxLength = 500; input.required = true; input.placeholder = 'https://www.bilibili.com/video/BV…'; field.append(input);
  const all = Switch(`同じ動画があるほかのリストも変える（${places}か所）`, true, () => {}); page.append(field, now);
  if (places > 1) { const card = Element('div', 'set-card'); card.append(all); page.append(card); }
  OpenModal('動画のURLを変える', page, async () => {
    if (!input.value.trim()) throw new Error('新しいURLを入力してください。');
    const result = await api.replaceEntryURL({ playlistId, entryId: entry.id, url: input.value.trim(), applyAll: places > 1 ? all.querySelector('input').checked : true });
    if (result?.state) { state = result.state; Render(); } Toast('動画のURLを変えました。曲名、順番、再生回数、お気に入りはそのままです。');
  }, '変える'); input.focus?.();
}
function DropTrackIntoPlaylist(item, targetId, placement = {}) {
  const entry = state.playlists.find(p => p.id === item.playlistId)?.entries.find(e => e.id === item.entryId), target = state.playlists.find(p => p.id === targetId), anchor = placement.targetId ? target?.entries.find(e => e.id === placement.targetId) : null;
  if (!entry || !target || item.playlistId === targetId || (placement.targetId && !anchor)) return;
  const perform = async mode => {
    if (mode === 'copy' && !anchor) return AddSelected({ type: 'add-existing', entries: [{ playlistId: item.playlistId, entryId: item.entryId }] }, [targetId]);
    const beforeDestIds = SnapshotPlaylistEntryIds([targetId]), origin = mode === 'move' ? EntryPlacement(item.playlistId, item.entryId) : {};
    const result = await api.transferEntry({ ...item, destinationIds: [targetId], mode, ...(anchor ? { targetId: anchor.id, after: !!placement.after } : {}) }); state = result.state; Render();
    const undo = mode === 'move' ? BuildMoveUndo(beforeDestIds, [{ playlistId: item.playlistId, entryId: item.entryId, destinations: result.destinations, ...origin }]) : null; Toast(mode === 'move' ? '移動しました。' : '追加しました。', undo ? { undo } : null);
  };
  OpenPopup((anchor && entryRows.get(anchor.id)) || PlaylistRowNode(targetId), '曲の追加と移動', box => {
    if (anchor) box.append(Element('p', 'popup-text', `「${EntryTitle(anchor)}」の${placement.after ? '後' : '前'}に入れます。`));
    PopupItems(box, [[`「${target.name}」へ移動`, () => Run(() => perform('move')), { icon: 'move' }], [`「${target.name}」にも追加`, () => Run(() => perform('copy')), { icon: 'queue-end' }], ['キャンセル', () => {}, { icon: 'close' }]]);
  }, { role: 'menu' });
}
function TransferEntry(playlistId, entry) { TransferTracks([{ playlistId, entryId: entry.id }], `「${EntryTitle(entry)}」を追加・移動`); }
// 曲を別のリストへ：1曲でも、まとめて選んだ曲でも、同じ画面を使う。
function TransferTracks(refs, title, done = () => {}) {
  let mode = 'copy'; const owners = [...new Set(refs.map(ref => ref.playlistId))], page = Element('div');
  page.append(Chips('操作', [['copy', '追加（元のリストにも残す）'], ['move', '移動']], mode, value => { mode = value; $('modal-submit').textContent = value === 'move' ? '移動' : '追加'; }));
  OpenModal(title, page, async () => {
    const destinationIds = choose(); if (mode === 'copy') return AddSelected({ type: 'add-existing', entries: refs }, destinationIds, done);
    const beforeDestIds = SnapshotPlaylistEntryIds(destinationIds), placements = new Map(refs.map(ref => [`${ref.playlistId}:${ref.entryId}`, EntryPlacement(ref.playlistId, ref.entryId)]));
    const result = await api.moveTracks({ entries: refs, destinationIds }); RecordRecentDestinations(destinationIds); state = result.state; Render(); done();
    Toast(`${refs.length}曲を移動しました。`, { undo: BuildMoveUndo(beforeDestIds, (result.mappings || []).map(m => ({ ...m, ...(placements.get(`${m.playlistId}:${m.entryId}`) || {}) }))) });
  }, '追加');
  const choose = AddDestinations({ exclude: owners.length === 1 ? owners : [] });
}
