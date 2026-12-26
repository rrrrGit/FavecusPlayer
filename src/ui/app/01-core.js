'use strict';
// 画面（app.js）を、読み込み順に分けたもの：状態・おやすみタイマー・お気に入り・自動リスト・モーダルの基本。全体は、classic script として順に読み込む（index.html）。
const $ = id => document.getElementById(id);
let state, current = null, playback = null, thumbnail = null, statuses = {}, queueInfo = null, foreground = false;
let submitModal = null, toastTimer, loaded = false, seeking = false, accounts = {}, dragged = null, lastVolume = 1, modalEpoch = 0, pendingModal = null, cancelModal = null, sleepRefresh = null;
const { HasPlayback, TransportState } = window.FavecusTransport;
const api = window.favecusApp;
let backgroundTitlesEnabled = true;
function SetTitle(node, text) {
  if (Object.hasOwn(node.dataset, 'savedTitle') || ((!backgroundTitlesEnabled || !foreground || $('modal').open) && node.closest?.('.sidebar, main, .transport, .titlebar'))) {
    if (node.dataset.savedTitle !== text) node.dataset.savedTitle = text;
    if (node.hasAttribute?.('title')) node.removeAttribute('title');
  } else if (node.title !== text) {
    node.title = text;
  }
}
// おやすみタイマー（規則は core/playback/sleep-timer.cjs。ここは表示と、押したときの次の指定だけ）。
let sleepState = { mode: 'off' };
// 再生速度（0.5〜2.0倍。ボタンを押すたびに、次の段階へ。段階と保存は main 側＝core/playback/playback-speed.cjs）
const SPEED_OPTIONS = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
let playbackSpeed = 1;
function UpdateTransportMoreIndicator() {
  const button = $('transport-more'); if (!button) return;
  const parts = [SleepDescription(sleepState), playbackSpeed !== 1 ? `再生速度 ${playbackSpeed}倍` : ''].filter(Boolean), label = parts.length ? parts.join('、') : 'おやすみタイマーと再生速度';
  button.classList.toggle('enabled', parts.length > 0); SetTitle(button, label); button.setAttribute('aria-label', label);
}
function RenderSpeed() { UpdateTransportMoreIndicator(); }
const SLEEP_MINUTES = [15, 30, 45, 60, 90];
const SleepLeft = value => Math.max(0, Math.ceil((value.deadline - Date.now()) / 60000));
function SleepDescription(value) { return value?.mode === 'minutes' ? `おやすみタイマー 残り${SleepLeft(value)}分` : value?.mode === 'song' ? 'おやすみタイマー この曲の終わり' : ''; }
// 下のバーの「…」：おやすみタイマーと再生速度を、直接えらぶ。
function TransportMenu() {
  OpenPopup($('transport-more'), 'その他の再生操作', box => {
    const now = sleepState?.mode === 'minutes' ? sleepState.minutes : sleepState?.mode === 'song' ? 'song' : 'off';
    PopupField(box, sleepState?.mode === 'minutes' ? `おやすみタイマー（残り${SleepLeft(sleepState)}分）` : 'おやすみタイマー', Chips('おやすみタイマー', [['off', 'オフ'], ...SLEEP_MINUTES.map(n => [n, `${n}分`]), ['song', 'この曲の終わり']], now, async value => {
      sleepState = await api.sleepTimer(value === 'off' ? { cancel: true } : value === 'song' ? { song: true } : { minutes: value }); RenderSleep(); popup?.repaint();
    }));
    PopupField(box, '再生速度', Chips('再生速度', SPEED_OPTIONS.map(n => [n, `${n}倍`]), playbackSpeed, async value => { playbackSpeed = await api.speed(value); RenderSpeed(); }));
    PopupItems(box, [null, ['再生を停止', () => Run(() => api.command('stop')), { icon: 'stop', disabled: !HasView() }]]);
  }, { className: 'popup-transport' });
}
function RenderSleep() {
  UpdateTransportMoreIndicator(); clearTimeout(sleepRefresh); sleepRefresh = null;
  if (sleepState?.mode === 'minutes' && foreground) { const rest = ((sleepState.deadline - Date.now()) % 60000 + 60000) % 60000; sleepRefresh = setTimeout(RenderSleep, Math.max(1000, Math.min(30000, rest || 30000))); }
}
// お気に入り：お気に入りの曲は、シャッフル再生で、少しだけ選ばれやすくなる。曲のメディア単位（同じ動画・パートは共通。ローカル曲はこの端末内のみ、Bilibili曲は同期）。
let favoriteIds = new Set();
let songCovers = new Set(); // 自分でサムネイルを選んだ曲のファイル名
let listViews = {}; // プレイリストごとの、曲の並べ替え・絞り込みの選択（main に保存）
const IsFavorite = entryId => favoriteIds.has(entryId);
async function SetFavorite(playlistId, entryId, value) {
  favoriteIds = new Set(await api.favorite(playlistId, entryId, value)); RenderFavorite();
}
function RenderFavorite() {
  const button = $('favorite'); if (!button) return;
  const entryId = current?.entryId, show = !!entryId && !!current?.playlistId;
  button.classList.toggle('hidden', !show);
  if (!show) return;
  const on = IsFavorite(entryId), label = on ? 'お気に入りから外す' : 'お気に入りにする';
  button.textContent = on ? '♥' : '♡'; SetTitle(button, label); button.setAttribute('aria-label', label); button.setAttribute('aria-pressed', String(on)); button.classList.toggle('enabled', on);
}
// 最近削除（設定の中）。削除したプレイリスト・曲を30日間保管し、元に戻せる。規則は共通（core/library/trash.cjs）、ここは表示と操作だけ。
function TrashSettings() {
  const epoch = modalEpoch + 1, page = Element('div', 'set-page'), footer = RowButton('すべて完全に削除', () => Confirm(footer, 'ここにある項目をすべて完全に削除します。元に戻せません。', 'すべて削除', async () => paint(await api.trashClear() || [])), 'danger');
  OpenModal('最近削除', page, null, '', Settings);
  const paint = items => {
    if (epoch !== modalEpoch || !$('modal').open) return;
    page.replaceChildren(); if (!items.length) { page.append(Element('p', 'set-note', '削除した項目はありません。')); return; }
    const rows = items.map(item => {
      const row = Element('div', 'set-row'), text = Element('div', 'trash-text'); text.append(Element('strong', '', item.label), Element('span', 'auto-note', `あと${item.daysLeft}日で完全に削除`));
      const more = Button('', 'icon-button', () => OpenMenu(more, item.label, [['完全に削除', async () => paint(await api.trashDelete(item.id) || []), { icon: 'trash', danger: true }]]), `${item.label}のその他の操作`); more.append(Icon('more'));
      const restore = RowButton('元に戻す', async () => { restore.disabled = true; try { await api.trashRestore(item.id); Toast('元に戻しました。'); paint(await api.trashList()); } finally { restore.disabled = false; } });
      row.append(text, restore, more); return row;
    });
    const end = Element('div', 'set-row end'); end.append(footer); page.append(SettingsGroup('', ...rows), end);
  };
  Run(async () => paint(await api.trashList()));
}
// 自動リスト（ホームの、自分のプレイリストの下）。曲の選び方は main 側（共通の規則）。ここは表示と、押したときの操作だけ。
const AUTO_LIST_KINDS = [
  { kind: 'frequent', title: 'よく聴く曲' },
  { kind: 'recent', title: '最近追加した曲' },
  { kind: 'unplayed', title: '未再生' },
  { kind: 'favorites', title: 'お気に入り' },
  { kind: 'history', title: '最近聴いた曲' }
];
let autoListCounts = null;
function RefreshAutoLists() {
  if (!api?.autoList || !autoListCounts || $('home')?.classList.contains('hidden')) return;
  const targets = autoListCounts;
  void api.autoList().then(result => { if (targets === autoListCounts) for (const meta of AUTO_LIST_KINDS) { const node = targets.get(meta.kind); if (node) node.textContent = `${result?.[meta.kind] ?? 0}曲`; } }).catch(() => {});
}
function MakeAutoLists() {
  if (!api?.autoList || !api?.autoPlay) return null;
  const section = Element('section', 'auto-lists'), cards = Element('div', 'auto-cards'), counts = new Map(); section.setAttribute('aria-label', '自動リスト');
  section.append(Element('h2', '', '自動リスト'), cards); autoListCounts = counts;
  for (const meta of AUTO_LIST_KINDS) {
    const card = Element('button', 'auto-card'), count = Element('span', 'auto-count', ''); card.type = 'button'; card.append(Element('strong', '', meta.title), count); counts.set(meta.kind, count);
    card.addEventListener('click', () => Run(() => OpenAutoList(meta))); cards.append(card);
  }
  RefreshAutoLists(); return section;
}
async function OpenAutoList(meta) {
  const epoch = modalEpoch, rows = await api.autoList(meta.kind); if (epoch !== modalEpoch) return;
  const box = Element('div'), actions = Element('div', 'auto-actions'), list = Element('ol', 'auto-rows');
  const play = (id, shuffle) => { CloseModal(); return PlaybackAction(() => api.autoPlay(meta.kind, id, shuffle)); };
  actions.append(Button('⤨ シャッフル', 'button shuffle-play-button', () => play(null, true)), Button('▶ 再生', 'button play-button', () => play(null, false)));
  for (const button of actions.children) button.disabled = !rows.length;
  if (!rows.length) list.append(Element('li', 'set-note', '曲はまだありません。'));
  rows.forEach((row, index) => {
    const item = Element('li', 'auto-row'), button = Button('', 'auto-row-button', () => play(row.id, false), `${row.title}を再生`);
    button.append(Element('span', 'auto-row-number', String(index + 1)), Element('span', 'auto-row-title', row.title));
    if (meta.kind === 'frequent') button.append(Element('span', 'auto-row-count', `${row.count}回`)); item.append(button); list.append(item);
  });
  box.append(actions, list); OpenModal(meta.title, box, null);
}
// 前回の続きから（保存した曲があり、再生中でないときだけ、再生バーに出す）
let resumeOffer = null;
function RenderResume() {
  const button = $('resume-last'); if (!button) return;
  const show = !!resumeOffer && !current; button.classList.toggle('hidden', !show); if (!show) return;
  const text = `続きから再生：${resumeOffer.title}`; button.textContent = text; SetTitle(button, `${resumeOffer.title}（${Time(resumeOffer.position)}から）`); button.setAttribute('aria-label', text);
}
// sleepRefresh は先頭で宣言済み
const tree = window.FavecusTree;
const expandedLists = new Set(), expandedEntryLists = new Set(), playlistDrag = { value: null };
let allListsView = false, timelineManual = false, timelineOpen = false, playingLocation = null;
let homePath = [], homePage = 0;
let homeSearchState = null, homeSearchIndex = null, homeSearchPage = 0, homeSearchActive = false, homeScrollTop = 0;
const homeSearchBadges = new Map();
let downloadInfo = {}, savedKinds = new Map(), downloadEstimate = null, downloadPicker = null, refreshDownloadEstimate = null, downloadPanelTimer, downloadTargetCount = 0, downloadStarting = false;
const ViewScope = () => allListsView ? '*' : List().id;
// 上のリスト（このリスト以外の曲があるときだけ）。「〇〇全体」の再生に使う。
function PlayableParent(playlistId) {
  const parentId = tree.Parent(state, playlistId);
  return parentId && tree.Entries(state, parentId).length > tree.Entries(state, playlistId).length ? state.playlists.find(p => p.id === parentId) : null;
}
const PlaybackEntries = () => tree.Entries(state, ViewScope());
const entryRows = new Map(), playlistRows = new Map(), playlistExpandButtons = new Map();
let highlightedRow = null;
let durationObserver, durationPending = 0;
const durationQueue = new Map(), durationFailures = new Set();
const listArtwork = window.FavecusListArtwork && api?.entryThumbnail && typeof IntersectionObserver !== 'undefined' ? new window.FavecusListArtwork.ListArtwork({
  root: $('entries'), load: (playlistId, entryId) => api.entryThumbnail(playlistId, entryId, ViewScope()), observe: (callback, options) => new IntersectionObserver(callback, options)
}) : null;
const homeArtwork = window.FavecusListArtwork && api?.entryThumbnail && typeof IntersectionObserver !== 'undefined' ? new window.FavecusListArtwork.ListArtwork({
  root: $('home'), load: (playlistId, entryId) => api.entryThumbnail(playlistId, entryId, '*'), observe: (callback, options) => new IntersectionObserver(callback, options)
}) : null;
const searchArtwork = window.FavecusListArtwork && api?.entryThumbnail && typeof IntersectionObserver !== 'undefined' ? new window.FavecusListArtwork.ListArtwork({
  root: $('home'), load: (playlistId, entryId) => api.entryThumbnail(playlistId, entryId, '*'), observe: (callback, options) => new IntersectionObserver(callback, options)
}) : null;

// 通知は、7秒以内の新しいものを、最大3件まで重ねて出す（続けて起きたエラーで、前のものが消えない）。同じ内容は、1つにまとめる。
const toastLog = [];
function Toast(message, options = null) {
  const undo = options?.undo, isError = options?.error === true;
  if (undo) {
    toastLog.length = 0;
    const toast = $('toast'), buttons = []; let running = false;
    // 画面（モーダル）が開いている間は、下の通知を押せないため、画面の中の通知にも「元に戻す」を出す。
    const show = notice => {
      const button = Button(undo.label || '元に戻す', 'button secondary toast-undo', async () => {
        if (running) return;
        running = true; for (const b of buttons) b.disabled = true;
        clearTimeout(toastTimer);
        try {
          const customMessage = await undo.run();
          if (customMessage !== false) Toast(typeof customMessage === 'string' && customMessage ? customMessage : '元に戻しました。');
        } finally { running = false; }
      });
      buttons.push(button); notice.replaceChildren(Element('span', 'toast-text', message), button);
      notice.classList.add('has-undo'); notice.classList.remove('is-error', 'hidden');
    };
    show(toast); if ($('modal').open && $('modal-notice')) show($('modal-notice'));
    SendBounds();
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { for (const notice of [toast, $('modal-notice')]) { notice?.classList.add('hidden'); notice?.classList.remove('has-undo'); } SendBounds(); }, 8000);
    return;
  }
  const now = Date.now();
  while (toastLog.length && (now - toastLog[0].at > 7000 || toastLog.length >= 3)) toastLog.shift();
  const last = toastLog.at(-1);
  if (last && last.message === message) last.at = now; else toastLog.push({ message, at: now });
  const text = toastLog.map(item => item.message).join('\n');
  if ($('modal').open && $('modal-notice')) { $('modal-notice').textContent = text; $('modal-notice').classList.remove('hidden', 'has-undo'); $('modal-notice').classList.toggle('is-error', isError); }
  $('toast').classList.remove('has-undo'); $('toast').classList.toggle?.('is-error', isError);
  $('toast').textContent = text; $('toast').classList.remove('hidden');
  SendBounds();
  clearTimeout(toastTimer); toastTimer = setTimeout(() => { $('toast').classList.add('hidden'); $('toast').classList.remove?.('is-error'); if (!isError) $('modal-notice')?.classList.add('hidden'); SendBounds(); }, 7000);
}
async function Run(action) { try { return await action(); } catch (error) { Toast(error.message, { error: true }); return undefined; } }
function PlaybackAction(action) { queueFollower?.Resume(); return Run(action); }
const List = () => state?.playlists?.find(p => p.id === state.activePlaylistId) || state?.playlists?.[0];
const EntryTitle = entry => entry.title || entry.videoId || 'ローカルファイル';
function Element(tag, className, text) { const e = document.createElement(tag); if (className) e.className = className; if (text !== undefined) e.textContent = text; return e; }
function Button(label, className, handler, ariaLabel) {
  const b = Element('button', className, label); b.type = 'button';
  if (ariaLabel) { b.setAttribute('aria-label', ariaLabel); b.title = ariaLabel; }
  b.addEventListener('click', () => Run(handler)); return b;
}
function SnapshotPlaylistEntryIds(ids) {
  const map = new Map();
  if (!state?.playlists) return map;
  for (const id of ids || []) {
    const p = state.playlists.find(list => list.id === id);
    map.set(id, new Set((p?.entries || []).map(e => e.id)));
  }
  return map;
}
function BuildMoveUndo(beforeIdsByDest, moves) {
  if (!Array.isArray(moves) || !moves.length || !api?.transferEntry) return null;
  const plan = moves.map(item => {
    const created = (item.destinations || []).filter(d => !beforeIdsByDest.get(d.playlistId)?.has(d.entryId));
    return { originPlaylistId: item.playlistId, anchorId: item.anchorId, anchorAfter: item.anchorAfter, created, fallback: item.destinations?.[0] || null };
  }).filter(item => item.created.length || item.fallback);
  if (!plan.length) return null;
  return {
    run: async () => {
      for (const item of plan) {
        if (item.created.length) {
          const [primary, ...extras] = item.created;
          const origin = state?.playlists.find(p => p.id === item.originPlaylistId);
          const hasAnchor = item.anchorId && origin?.entries.some(e => e.id === item.anchorId);
          const result = await api.transferEntry({
            playlistId: primary.playlistId, entryId: primary.entryId,
            destinationIds: [item.originPlaylistId], mode: 'move',
            ...(hasAnchor ? { targetId: item.anchorId, after: !!item.anchorAfter } : {})
          });
          if (result?.state) state = result.state;
          for (const extra of extras) {
            state = await api.action({ type: 'remove', playlistId: extra.playlistId, entryId: extra.entryId });
          }
        } else if (item.fallback) {
          const result = await api.transferEntry({
            playlistId: item.fallback.playlistId, entryId: item.fallback.entryId,
            destinationIds: [item.originPlaylistId], mode: 'copy'
          });
          if (result?.state) state = result.state;
        }
      }
      Render();
    }
  };
}
function EntryPlacement(playlistId, entryId) {
  const p = state?.playlists?.find(list => list.id === playlistId);
  if (!p) return {};
  const idx = p.entries.findIndex(e => e.id === entryId);
  if (idx < 0) return {};
  if (idx > 0) return { anchorId: p.entries[idx - 1].id, anchorAfter: true };
  if (p.entries.length > 1) return { anchorId: p.entries[1].id, anchorAfter: false };
  return {};
}
function PrepareUndoForAction(action) {
  if (!state?.playlists || !action?.type) return null;
  const type = action.type;
  if (type === 'title') {
    const p = state.playlists.find(list => list.id === action.playlistId);
    const e = p?.entries.find(item => item.id === action.entryId);
    if (!e || e.title === action.title) return null;
    const prevTitle = e.title || '';
    return { message: '曲名を変更しました。', undo: { run: () => Action({ type: 'title', playlistId: action.playlistId, entryId: action.entryId, title: prevTitle }, { suppressUndo: true }) } };
  }
  if (type === 'rename' || type === 'playlist-properties') {
    const p = state.playlists.find(list => list.id === action.playlistId);
    if (!p) return null;
    const prevName = p.name, prevInclude = p.includeInAll !== false;
    const changedName = action.name !== undefined && String(action.name).trim() && String(action.name).trim() !== prevName;
    if (type === 'rename' && !changedName) return null;
    if (type === 'playlist-properties' && !changedName && action.includeInAll === prevInclude) return null;
    return {
      message: type === 'rename' || changedName ? `「${prevName}」の名前を変更しました。` : 'プレイリストの設定を変更しました。',
      undo: {
        run: () => Action(type === 'rename'
          ? { type: 'rename', playlistId: action.playlistId, name: prevName }
          : { type: 'playlist-properties', playlistId: action.playlistId, name: prevName, includeInAll: prevInclude }, { suppressUndo: true })
      }
    };
  }
  if (type === 'move') {
    const p = state.playlists.find(list => list.id === action.playlistId);
    const idx = p?.entries.findIndex(item => item.id === action.entryId) ?? -1;
    const dir = action.direction === -1 ? -1 : 1;
    if (idx < 0 || idx + dir < 0 || idx + dir >= p.entries.length) return null;
    return { message: '曲の並び順を変更しました。', undo: { run: () => Action({ type: 'move', playlistId: action.playlistId, entryId: action.entryId, direction: -dir }, { suppressUndo: true }) } };
  }
  if (type === 'reorder') {
    const place = EntryPlacement(action.playlistId, action.entryId);
    if (!place.anchorId) return null;
    return { message: '曲の並び順を変更しました。', undo: { run: () => Action({ type: 'reorder', playlistId: action.playlistId, entryId: action.entryId, targetId: place.anchorId, after: place.anchorAfter }, { suppressUndo: true }) } };
  }
  if (type === 'playlist-reorder') {
    const siblings = action.parentId ? state.playlists.find(list => list.id === action.parentId)?.childIds : state.rootPlaylistIds;
    const idx = siblings?.indexOf(action.playlistId) ?? -1;
    if (idx < 0 || siblings.length < 2) return null;
    const anchorId = idx > 0 ? siblings[idx - 1] : siblings[1];
    const after = idx > 0;
    return { message: 'プレイリストの並び順を変更しました。', undo: { run: () => Action({ type: 'playlist-reorder', playlistId: action.playlistId, parentId: action.parentId, targetId: anchorId, after }, { suppressUndo: true }) } };
  }
  if (type === 'playlist-move') {
    const parents = state.playlists.filter(list => (list.childIds || []).includes(action.playlistId)).map(list => list.id);
    if (parents.length > 1) return null; // 複数の親に共有されていた場合は単純移動では完全復元しない
    const prevParentId = parents[0] || null;
    if (prevParentId === (action.parentId || null)) return null;
    return { message: 'プレイリストの階層を変更しました。', undo: { run: () => Action({ type: 'playlist-move', playlistId: action.playlistId, parentId: prevParentId }, { suppressUndo: true }) } };
  }
  if (['remove', 'remove-many', 'delete'].includes(type) && api?.trashList && api?.trashRestore) {
    const count = type === 'remove-many' ? (action.entryIds?.length || 0) : 1;
    const message = type === 'delete' ? 'プレイリストを削除しました（取り込んだ動画ファイルはPCに残ります）。' : count > 1 ? `${count}曲をリストから外しました（最近削除に30日間保管）。` : '曲をリストから外しました（最近削除に30日間保管）。';
    return { message, trash: true };
  }
  return null;
}
// 最近削除から、まとめて元に戻す（trash:restore が返すのは、残っている保管の一覧。画面の状態は取り直す）。戻せた件数を返す。
async function RestoreTrashed(ids) {
  const left = new Set((await api.trashRestore(ids) || []).map(item => item.id));
  const refreshed = await api.state?.();
  if (refreshed?.state) { state = refreshed.state; Render(); }
  const restored = ids.filter(id => !left.has(id)).length;
  if (restored < ids.length) Toast(`${restored}件を元に戻しました。戻せなかった${ids.length - restored}件は「最近削除」に残っています。`);
  return restored;
}
async function Action(action, { suppressUndo = false } = {}) {
  const undoPlan = suppressUndo ? null : PrepareUndoForAction(action);
  let beforeTrashIds = null;
  if (undoPlan?.trash) {
    try { beforeTrashIds = new Set((await api.trashList() || []).map(item => item.id)); } catch { beforeTrashIds = null; }
  }
  const result = await api.action(action); state = result; Render();
  if (undoPlan) {
    let undo = undoPlan.undo || null;
    if (undoPlan.trash && beforeTrashIds) {
      try {
        const afterList = await api.trashList() || [];
        const addedIds = afterList.filter(item => !beforeTrashIds.has(item.id)).map(item => item.id);
        if (addedIds.length) {
          undo = {
            run: async () => (await RestoreTrashed(addedIds)) === addedIds.length ? undefined : false
          };
        }
      } catch { undo = null; }
    }
    if (undo) Toast(undoPlan.message, { undo });
  }
  return result;
}
const pickerArtworks = new Set();
function ResetPickerArtworks() {
  for (const loader of pickerArtworks) loader.Reset();
  pickerArtworks.clear();
}
function PickerThumbOptions(root) {
  let loader = null;
  if (window.FavecusListArtwork && api?.entryThumbnail && typeof IntersectionObserver !== 'undefined') {
    loader = new window.FavecusListArtwork.ListArtwork({
      root, load: (playlistId, entryId) => api.entryThumbnail(playlistId, entryId, '*'),
      observe: (callback, options) => new IntersectionObserver(callback, options)
    });
    loader.SetEnabled(true);
    pickerArtworks.add(loader);
  }
  return {
    onBeforeRender: () => { loader?.Reset(); loader?.SetEnabled(true); },
    decorateThumb: (img, playlistId) => {
      const cover = PlaylistCoverRef(playlistId);
      if (cover) loader?.Add(img, cover.playlistId, cover.entryId);
    }
  };
}
let modalClosed = true;
function FinishModalClose() {
  if (modalClosed || $('modal').open) return;
  modalClosed = true;
  CloseMenus(); ResetPlaceArtwork(); ResetPickerArtworks();
  CancelModalTask(); modalEpoch++; BackgroundInteractive(true); SendBounds(); RunAfterModal();
}
function OpenModal(title, content, submit, submitLabel = '保存', back = null) {
  queueDrag?.Cancel(); CloseMenus();
  ResetPlaceArtwork(); ResetPickerArtworks();
  CancelModalTask(); $('modal-actions').replaceChildren(); $('modal-cancel').textContent = 'キャンセル';
  modalEpoch++; modalClosed = false; $('modal-submit').disabled = false; $('modal-notice').classList.add('hidden'); $('modal-notice').classList.remove('is-error', 'has-undo');
  $('modal-title').textContent = title;
  if (typeof Node !== 'undefined' && content instanceof Node) $('modal-body').replaceChildren(content);
  else $('modal-body').innerHTML = content;
  $('modal-submit').textContent = submitLabel; $('modal-submit').classList.toggle('hidden', !submit);
  $('modal-back').classList.toggle('hidden', !back); $('modal-back').disabled = false; $('modal-back').onclick = back ? () => PerformModal(back, false) : null;
  submitModal = submit; if (!$('modal').open) $('modal').showModal(); $('modal').scrollTop = 0; $('modal-body').scrollTop = 0; BackgroundInteractive(false); SendBounds(); DressSelects($('modal-body'));
  if (!$('modal').contains(document.activeElement)) { $('modal-title').tabIndex = -1; $('modal-title').focus?.({ preventScroll: true }); }
}
function CancelModalTask() { const cancel = cancelModal; cancelModal = null; if (cancel) void cancel().catch(() => {}); }
function CloseModal() { $('modal').close(); FinishModalClose(); }
// 画面が開いているあいだに来た操作は、断らずに覚えておき、閉じたあとに続ける（最後の1件だけ）。
let afterModal = null;
function AfterModal(run) { afterModal = run; }
function RunAfterModal() { const next = afterModal; afterModal = null; if (next) setTimeout(() => { if ($('modal').open) afterModal ??= next; else next(); }, 0); }
function PerformModal(handler, close) {
  const epoch = modalEpoch;
  if (!handler || pendingModal === epoch) return;
  pendingModal = epoch; $('modal-submit').disabled = true; $('modal-back').disabled = true;
  return Run(async () => {
    try { const result = await handler(); if (close && result !== false && epoch === modalEpoch) CloseModal(); }
    finally {
      if (pendingModal === epoch) pendingModal = null;
      if (epoch === modalEpoch) { $('modal-submit').disabled = false; $('modal-back').disabled = false; }
    }
  });
}
