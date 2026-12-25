'use strict';
// 画面（app.js）を、読み込み順に分けたもの：曲の複数選択と一括操作（移動・追加・お気に入り・保存・外す）。全体は、classic script として順に読み込む（index.html）。
// 選択は、曲のIDの集まりとして持つ（行は、画面の近くに来てから作るため、行の部品には持たない）。

let selectionMode = false, selectionPlaylistId = null;
const selectedEntries = new Map(); // 曲のID → { playlistId（その曲を持つリスト）, entryId }

const EntryRefOf = entry => ({ playlistId: entry.playlistId, entryId: entry.id });
const SelectedRefs = () => [...selectedEntries.values()];
// 画面に出ている曲（絞り込み・並べ替えのあと）
function DisplayedEntries() { return DisplayRows($('filter').value.toLowerCase().trim()).filter(row => row.entry).map(row => row.entry); }

function SyncSelectionModeUI() {
  const button = $('select-mode'); if (button) { button.classList.toggle('enabled', selectionMode); button.textContent = selectionMode ? '選択を終わる' : '選択'; button.setAttribute('aria-pressed', String(selectionMode)); }
  UpdateBulkBar();
}
function SyncSelectionScope() {
  if (!selectionMode) return;
  if (allListsView || (selectionPlaylistId && state?.activePlaylistId !== selectionPlaylistId)) {
    selectionMode = false; selectionPlaylistId = null; selectedEntries.clear();
    SyncSelectionModeUI();
  } else {
    UpdateBulkBar();
  }
}
function SetSelectionMode(on) {
  selectionMode = !!on && !allListsView;
  selectionPlaylistId = selectionMode ? state?.activePlaylistId || null : null;
  if (!selectionMode) selectedEntries.clear();
  SyncSelectionModeUI(); RenderEntries();
}
// 行の中身を作るとき（selectionMode のとき）：チェックと、行を押して選ぶ動き。
function BindSelection(row, entry) {
  const box = document.createElement('input'); box.type = 'checkbox'; box.className = 'entry-check'; box.checked = selectedEntries.has(entry.id); box.setAttribute('aria-label', `${EntryTitle(entry)}を選ぶ`);
  row.prepend(box);
  const toggle = () => {
    if (selectedEntries.has(entry.id)) selectedEntries.delete(entry.id); else selectedEntries.set(entry.id, EntryRefOf(entry));
    box.checked = selectedEntries.has(entry.id); row.classList.toggle('selected', box.checked); UpdateBulkBar(false);
  };
  box.addEventListener('click', event => { event.stopPropagation(); toggle(); });
  // 選んでいる間は、行のどこを押しても、再生せず、選ぶ・外すだけ（中の再生・メニューのボタンより先に受ける）
  row.addEventListener('click', event => { if (event.target === box) return; event.preventDefault(); event.stopPropagation(); toggle(); }, true);
  row.classList.toggle('selected', box.checked);
}

function UpdateBulkBar(prune = true) {
  let bar = $('bulk-bar');
  if (!bar) {
    bar = Element('div', 'bulk-bar hidden'); bar.id = 'bulk-bar'; bar.setAttribute('role', 'toolbar'); bar.setAttribute('aria-label', '選んだ曲の操作');
    const count = Element('span', 'bulk-count', ''); count.setAttribute('aria-live', 'polite'); bar.append(count);
    const all = Button('すべて選ぶ', 'button secondary', () => { if (selectedEntries.size && selectedEntries.size === DisplayedEntries().length) { selectedEntries.clear(); UpdateBulkBar(false); RenderEntries(); } else BulkSelectAll(); }); all.id = 'bulk-all';
    const favorite = Button('お気に入り', 'button secondary', () => OpenMenu(favorite, 'お気に入り', [['お気に入りに追加', () => Run(() => BulkFavorite(true)), { icon: 'heart' }], ['お気に入りから外す', () => Run(() => BulkFavorite(false)), { icon: 'heart-fill' }]])); favorite.id = 'bulk-like';
    const actions = [['bulk-move', '追加・移動', () => TransferTracks(SelectedRefs(), `${selectedEntries.size}曲を追加・移動`, () => { selectedEntries.clear(); UpdateBulkBar(); RenderEntries(); })], ['bulk-save', '音声を保存', BulkSave], ['bulk-remove', 'リストから外す', BulkRemove]];
    bar.append(all, favorite); for (const [id, label, run] of actions) { const button = Button(label, `button secondary${id === 'bulk-remove' ? ' danger' : ''}`, () => Run(run)); button.id = id; bar.append(button); }
    $('entries').before?.(bar);
  }
  // 無くなった曲・表示外になった曲は、選びから外す（単一チェック切替時は全件走査を省く）
  const shown = DisplayedEntries();
  if (prune && selectedEntries.size) { const visibleIds = new Set(shown.map(e => e.id)); for (const id of [...selectedEntries.keys()]) if (!visibleIds.has(id)) selectedEntries.delete(id); }
  const count = selectedEntries.size; bar.classList.toggle('hidden', !selectionMode); bar.querySelector('.bulk-count').textContent = `${count}曲を選択`; $('bulk-all').textContent = count && count === shown.length ? '選択を外す' : 'すべて選ぶ';
  for (const id of ['bulk-move', 'bulk-like', 'bulk-save', 'bulk-remove']) $(id).disabled = count === 0;
}
function BulkSelectAll() {
  for (const entry of DisplayedEntries()) selectedEntries.set(entry.id, EntryRefOf(entry));
  UpdateBulkBar(); RenderEntries();
}


async function BulkFavorite(value) {
  const refs = SelectedRefs(); if (!refs.length) return;
  favoriteIds = new Set(await api.favoriteMany(refs, value)); RenderFavorite();
  ClearListViewStats();
  RenderEntries();
  Toast(value ? `${refs.length}曲をお気に入りにしました。` : `${refs.length}曲をお気に入りから外しました。`);
}

// 保存：選んだ曲のうち、Bilibiliの曲を、音声で保存する（画質・動画の保存は、1曲ごとの画面から）。
async function BulkSave() {
  const targets = SelectedRefs().filter(ref => state.playlists.find(p => p.id === ref.playlistId)?.entries.find(e => e.id === ref.entryId)?.type === 'bilibili');
  if (!targets.length) { Toast('保存できる曲がありません。'); return; }
  await api.saveSelected({ entries: targets, kind: 'audio' }); Toast(`${targets.length}曲の音声を保存しています。`);
}

// リストから外す：曲ごとに、最近削除へ保管する（30日間、元に戻せる）。曲を持つリストごとに、まとめて外す。
async function BulkRemove() {
  const refs = SelectedRefs(); if (!refs.length) return; const byList = new Map();
  for (const ref of refs) byList.set(ref.playlistId, [...(byList.get(ref.playlistId) || []), ref.entryId]);
  const beforeTrash = api?.trashList ? new Set((await api.trashList().catch(() => [])).map(item => item.id)) : null; let removed = 0;
  try {
    for (const [playlistId, entryIds] of byList) { state = await api.action({ type: 'remove-many', playlistId, entryIds }); removed += entryIds.length; }
    selectedEntries.clear(); let undo = null;
    if (beforeTrash && api?.trashRestore) { const created = (await api.trashList().catch(() => [])).filter(item => !beforeTrash.has(item.id)).map(item => item.id); if (created.length) undo = { run: async () => { if (await RestoreTrashed(created) === created.length) Toast(`${created.length}曲を元に戻しました。`); } }; }
    Toast(`${refs.length}曲をリストから外しました。`, undo ? { undo } : undefined);
  } catch (error) { if (removed > 0) throw new Error(`${removed}曲だけ外しました。残りは外せませんでした。${error.message}`); throw error; } finally { Render(); UpdateBulkBar(); }
}
