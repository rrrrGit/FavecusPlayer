'use strict';
// 画面（app.js）を、読み込み順に分けたもの：再生キュー・曲の一覧・ホーム・全体の描画。全体は、classic script として順に読み込む（index.html）。
function PlayingRow() {
  if (!current) return null;
  const own = entryRows.get(current.entryId); if (own) return own;
  const playlist = playlistRows.get(current.playlistId); if (playlist) return playlist;
  for (const [id, row] of [...playlistRows].reverse()) if (tree.RawWalk(state, [id]).some(p => p.id === current.playlistId)) return row;
  return null;
}
function UpdateCurrentRows() {
  highlightedRow?.classList.remove('current'); highlightedRow = PlayingRow(); highlightedRow?.classList.add('current');
}
const queueFollower = window.FavecusQueueFollow ? new window.FavecusQueueFollow.QueueFollower({
  now: () => Date.now(), schedule: callback => requestAnimationFrame(callback), foreground: () => foreground,
  allowed: () => !allListsView && !!PlayingRow() && !$('modal').open && !dragged && !playlistDrag.value,
  align: () => {
    const list = $('entries'), row = PlayingRow();
    if (!row) return;
    UpdateQueueTail(); list.scrollTo({ top: list.scrollTop + row.getBoundingClientRect().top - list.getBoundingClientRect().top, behavior: 'instant' });
  }
}) : null;
const queueDrag = window.FavecusQueueDrag ? new window.FavecusQueueDrag({
  list: () => $('entries'), hit: (x, y) => document.elementFromPoint(x, y)?.closest('.entry, .playlist-entry'), schedule: fn => requestAnimationFrame(fn), clear: ClearDropMarks,
  start: item => { dragged = item; queueFollower?.Hold(true); }, end: () => { dragged = null; queueFollower?.Hold(false); }, interact: () => queueFollower?.Interact(),
  drop: (item, target) => target.playlistId ? DropTrackIntoPlaylist(item, target.playlistId, target) : Run(() => Action({ type: 'reorder', playlistId: item.playlistId, entryId: item.entryId, ...target }))
}) : null;
function UpdateQueueTail() {
  const list = $('entries'), tail = list.querySelector('.queue-tail');
  if (tail) tail.style.height = `${Math.max(0, list.clientHeight - (list.children[list.children.length - 2]?.offsetHeight || 0))}px`;
}
function RenderNext() {
  const box = $('up-next'), next = queueInfo?.next, rest = queueInfo?.timeline?.upcoming?.length || 0;
  box.classList.toggle('hidden', !current || !queueInfo); box.classList.toggle('expanded', timelineOpen); $('up-next-toggle').setAttribute('aria-expanded', String(timelineOpen)); $('queue-timeline').classList.toggle('hidden', !timelineOpen);
  $('up-next-title').textContent = queueInfo?.repeat === 'one' ? 'この曲を繰り返します' : next ? next.title : 'この曲で終わります';
  SetTitle(box, next ? tree.Path(state, next.playlistId, queueInfo.playlistId).map(p => p.name).join(' › ') : ''); $('up-next-toggle').disabled = !rest && !queueInfo?.timeline?.history?.length;
  if (timelineOpen) RenderTimeline(!timelineManual); else timelineArtwork?.Reset();
}
function FormatRemainingDuration(seconds) {
  const total = Math.max(0, Math.round(seconds || 0));
  const h = Math.floor(total / 3600), m = Math.floor((total % 3600) / 60), s = total % 60;
  return h > 0 ? `${h}時間${m}分` : m > 0 ? `${m}分${String(s).padStart(2, '0')}秒` : `${s}秒`;
}
const timelineArtwork = window.FavecusListArtwork && api?.entryThumbnail && typeof IntersectionObserver !== 'undefined' ? new window.FavecusListArtwork.ListArtwork({
  root: $('queue-timeline'), load: (playlistId, entryId) => api.entryThumbnail(playlistId, entryId, '*'),
  observe: (callback, options) => new IntersectionObserver(callback, options)
}) : null;
let timelineDragIndex = -1;
function RenderTimeline(focusNext = false) {
  const list = $('queue-timeline'), previousTop = list.scrollTop; list.replaceChildren(); timelineArtwork?.Reset();
  const data = queueInfo?.timeline; if (!data) return; timelineArtwork?.SetEnabled(timelineOpen && foreground && !$('modal').open);
  const liveById = new Map(); for (const p of state?.playlists || []) for (const e of p.entries) liveById.set(e.id, { playlistId: p.id, duration: Number(e.duration) || 0 });
  const row = (track, className, label = '') => {
    const line = Element('div', `timeline-row ${className}`), thumb = Element('img', 'timeline-thumb'), copy = Element('div', 'timeline-copy'), owner = track.playlistId || liveById.get(track.id)?.playlistId; thumb.src = 'music.png'; thumb.alt = ''; thumb.draggable = false;
    if (track.id && owner) timelineArtwork?.Add(thumb, owner, track.id); if (label) copy.append(Element('small', '', label)); copy.append(Element('strong', '', track.title)); line.append(thumb, copy); list.append(line); return line;
  };
  for (const track of data.history) row(track, 'timeline-history'); if (data.current) row(data.current, 'timeline-current', '再生中');
  const editable = Number.isInteger(queueInfo.editableUpcoming) ? queueInfo.editableUpcoming : data.upcoming.length, slice = data.upcoming.slice(0, editable);
  if (queueInfo.repeat !== 'one' && slice.some(track => track.id)) {
    let seconds = 0, unknown = false; for (const track of slice) { const s = Number(track.duration) || liveById.get(track.id)?.duration || 0; if (s) seconds += s; else unknown = true; }
    const bar = Element('div', 'timeline-toolbar'), clear = Button('すべて外す', 'timeline-action timeline-clear', () => { queueFollower?.Interact(); return api.queueClear(); }, 'これからの曲をすべて外す'); bar.append(Element('span', '', `あと${editable}曲${seconds ? `、${unknown ? '約' : ''}${FormatRemainingDuration(seconds)}` : ''}`), clear); list.append(bar);
  }
  let first;
  for (const [index, track] of data.upcoming.entries()) {
    const line = row(track, 'timeline-future'); if (!first) first = line;
    if (queueInfo.repeat === 'one' || !track.id || index >= editable) continue;
    line.dataset.queueIndex = String(index); line.draggable = true; line.title = 'ドラッグで順番を変える';
    line.addEventListener('dragstart', event => { timelineDragIndex = index; line.classList.add('dragging'); event.dataTransfer?.setData?.('text/plain', String(index)); });
    line.addEventListener('dragover', event => { if (timelineDragIndex < 0 || timelineDragIndex === index) return; event.preventDefault(); line.classList.toggle('drop-before', timelineDragIndex > index); line.classList.toggle('drop-after', timelineDragIndex < index); });
    line.addEventListener('dragleave', () => line.classList.remove('drop-before', 'drop-after'));
    line.addEventListener('drop', event => { event.preventDefault(); line.classList.remove('drop-before', 'drop-after'); const from = timelineDragIndex; timelineDragIndex = -1; if (from >= 0 && from !== index) { queueFollower?.Interact(); void Run(() => api.queueReorder(from, index)); } });
    line.addEventListener('dragend', () => { timelineDragIndex = -1; line.classList.remove('dragging', 'drop-before', 'drop-after'); });
    const actions = Element('span', 'timeline-actions'), make = (icon, label, run) => { const button = Button('', 'timeline-action', () => { queueFollower?.Interact(); return run(); }, `${track.title}：${label}`); button.title = label; button.append(Icon(icon)); return button; };
    actions.append(make('play', 'この曲から再生', () => PlaybackAction(() => api.queueJump(track.id))));
    if (index) actions.append(make('play-next', '次に再生', () => api.queueReorder(index, 0)));
    actions.append(make('close', '外す', () => api.queueRemove(index))); line.append(actions);
  }
  if (focusNext && first) list.scrollTop += first.getBoundingClientRect().top - list.getBoundingClientRect().top; else list.scrollTop = previousTop;
}
function ClearDropMarks() { for (const e of document.querySelectorAll('.drop-before, .drop-after, .playlist-entry.drop-child')) e.classList.remove('drop-before', 'drop-after', 'drop-child'); }
// 曲の並べ替え・絞り込み（リストごと。規則は ui/entry-view.js。材料は main の list:stats）。選んでいる間は、手動の並べ替え（ドラッグ）は使えない。
const listViewStats = new Map();
let listViewStatsGen = 0;
function ClearListViewStats() { listViewStatsGen++; listViewStats.clear(); }
const ListView = playlistId => (window.FavecusEntryView && listViews[playlistId]) || null;
function ViewStatsFor(playlistId) {
  if (listViewStats.has(playlistId)) return listViewStats.get(playlistId);
  const gen = listViewStatsGen;
  listViewStats.set(playlistId, null); // 取得中
  api.listStats?.(playlistId).then(value => {
    if (gen !== listViewStatsGen) return;
    listViewStats.set(playlistId, value || {}); RenderEntries();
  }).catch(() => {
    if (gen !== listViewStatsGen) return;
    listViewStats.set(playlistId, {}); RenderEntries();
  });
  return null;
}
function ArrangeRows(playlist, rows) {
  const view = ListView(playlist.id);
  if (!view || allListsView) return rows;
  const stats = ViewStatsFor(playlist.id);
  if (!stats) return rows; // 材料が届くまでは、保存した順（届いたら、描き直す）
  const ctx = { count: entry => stats[entry.id]?.count || 0, favorite: entry => stats[entry.id]?.favorite === true || IsFavorite(entry.id), savedKind: entry => stats[entry.id]?.savedKind, saved: entry => stats[entry.id]?.saved === true };
  return window.FavecusEntryView.Apply(rows, view, ctx, row => row.entry);
}
function DisplayRows(filter) {
  return tree.Rows(state, ViewScope(), expandedEntryLists, filter, ArrangeRows);
}
function RenderViewButton() {
  const button = $('view-open'); if (!button) return; const on = !!ListView(ViewScope()) && !allListsView;
  button.classList.toggle('enabled', on); SetTitle(button, on ? '並べ替えか絞り込みを使っています' : '曲の並べ替えと絞り込み'); button.setAttribute('aria-pressed', String(on)); button.classList.toggle('hidden', allListsView);
}
// 並べ替えと絞り込み：ボタンのすぐ下で選び、すぐに反映する。
function ViewSettings() {
  const playlistId = ViewScope(), EV = window.FavecusEntryView; if (!EV || allListsView) return;
  const apply = async change => {
    const saved = await api.listViewSet(playlistId, { ...EV.Normalize(listViews[playlistId]), ...change }); listViews = { ...listViews }; if (saved) listViews[playlistId] = saved; else delete listViews[playlistId];
    ClearListViewStats(); RenderViewButton(); RenderEntries(); popup?.repaint();
  };
  OpenPopup($('view-open'), '並べ替えと絞り込み', box => {
    const now = EV.Normalize(listViews[playlistId]);
    for (const [key, label, values] of [['sort', '並べ替え', EV.SORTS], ['favorite', 'お気に入り', EV.FILTERS.favorite], ['saved', '保存', EV.FILTERS.saved], ['source', '種類', EV.FILTERS.source], ['played', '再生', EV.FILTERS.played]])
      PopupField(box, label, Chips(label, values.map(value => [value, VIEW_LABELS[key]?.[value] || EV.Labels[key][value]]), now[key], value => apply({ [key]: value })));
    if (EV.IsActive(now)) PopupItems(box, [null, ['元に戻す', () => apply(EV.DEFAULT), { icon: 'restore', keep: true }]]);
  }, { className: 'popup-view' });
}
const VIEW_LABELS = {
  sort: { manual: '手動', title: '曲名', 'count-desc': '多く聴いた順', 'count-asc': '聴いていない順', 'added-desc': '追加が新しい順', 'added-asc': '追加が古い順', 'duration-desc': '長い順', 'duration-asc': '短い順', 'favorite-first': 'お気に入りを先に' },
  favorite: { any: 'すべて', on: 'お気に入りだけ', off: 'それ以外' }, saved: { any: 'すべて', saved: '保存済み', unsaved: '未保存', audio: '音声', video: '動画' }, source: { any: 'すべて', bilibili: 'bilibili', local: 'ローカル' }, played: { any: 'すべて', played: '聴いた曲', unplayed: 'まだの曲' }
};
function PlayEntry(entry) {
  const selected = allListsView ? PlaybackEntries().find(e => e.id === entry.id || (entry.type === 'local' ? e.fileName === entry.fileName : e.url === entry.url)) : entry;
  return PlaybackAction(() => api.play(allListsView && !selected ? entry.playlistId : ViewScope(), selected?.id || entry.id));
}
function MakeLockBadge(label = '削除ロック中') {
  const badge = Element('span', 'playlist-lock-badge');
  badge.innerHTML = '<svg aria-hidden="true"><use href="icons.svg#lock"/></svg>';
  badge.title = label;
  badge.setAttribute('aria-label', label);
  return badge;
}
function MakePlaylistRow(item, inherited) {
  const child = item.playlist, row = Element('div', 'playlist-entry'); row.dataset.playlistId = child.id; row.style.marginLeft = `${Math.min(item.depth * 18, 90)}px`;
  const open = Button('', 'playlist-entry-open', () => { allListsView = false; $('filter').value = ''; tree.ExpandTo(state, child.id, expandedLists); return Action({ type: 'select', playlistId: child.id }); }, `${child.name}を開く`);
  const locked = !!child.locked || inherited.has(child.id);
  const thumb = CreateCoverVisual(child.id, 'playlist-entry-cover', listArtwork);
  open.append(Element('span', 'playlist-entry-icon', '≡'), thumb, Element('strong', '', child.name));
  if (locked) open.append(MakeLockBadge(PlaylistLockStatus(child, inherited.has(child.id))));
  open.append(Element('small', '', `${tree.Entries(state, child.id).length}曲`));
  const expand = Button('', 'icon-button playlist-entry-expand', () => {
    queueFollower?.Interact(); item.expanded ? expandedEntryLists.delete(item.path) : expandedEntryLists.add(item.path);
    RenderEntries(); playlistExpandButtons.get(item.path)?.focus({ preventScroll: true });
  }, `${child.name}を${item.expanded ? '折りたたむ' : '展開する'}`);
  expand.innerHTML = '<svg aria-hidden="true"><use href="icons.svg#down"/></svg>'; expand.setAttribute('aria-expanded', String(item.expanded));
  expand.disabled = !!$('filter').value.trim();
  row.append(open, expand); if (!playlistRows.has(child.id)) playlistRows.set(child.id, row); playlistExpandButtons.set(item.path, expand);
  return row;
}
// 一覧の行の遅延作成：近くに来た行から、中身を作る（EAGER_ROWS 行は、最初から作る）。
const EAGER_ROWS = 80, pendingRows = new Map();
let fillObserver = null;
function EnsureRowBuilt(row) {
  const build = pendingRows.get(row);
  if (build) { fillObserver?.unobserve(row); pendingRows.delete(row); build(); row.classList.remove('pending'); }
  return row;
}
if (typeof IntersectionObserver !== 'undefined') {
  fillObserver = new IntersectionObserver(changes => {
    for (const change of changes) {
      if (!change.isIntersecting) continue;
      EnsureRowBuilt(change.target);
    }
  }, { root: $('entries'), rootMargin: '900px 0px' });
}
let entriesScope = null; // いま曲の一覧に出しているリスト
function RenderEntries() {
  queueDrag?.Cancel(); fillObserver?.disconnect(); pendingRows.clear();
  const filter = $('filter').value.toLowerCase().trim(), items = allListsView ? [] : DisplayRows(filter);
  listArtwork?.Reset(); listArtwork?.SetEnabled(foreground); durationObserver?.disconnect(); durationQueue.clear();
  // 別のリストを開いたときは先頭から。同じリストの描き直しでは、見ていた位置のまま。
  const list = $('entries'), scope = allListsView ? null : ViewScope(), scrollTop = scope === entriesScope ? list.scrollTop : 0; entriesScope = scope;
  list.replaceChildren(); entryRows.clear(); playlistRows.clear(); playlistExpandButtons.clear(); highlightedRow = null;
  if (allListsView) return;
  if (!items.length) {
    const empty = Element('div', 'empty-list'); empty.append(Element('span', '', filter ? '見つかりませんでした。' : '曲がありません。')); if (!filter) empty.append(Button('URLから追加', 'button secondary', () => AddURL())); list.append(empty);
  }
  const inherited = tree.InheritedLocks(state);
  const liveEntries = new Map();
  for (const p of state.playlists) for (const e of p.entries) liveEntries.set(e.id, e);
  const nodes = [];
  let lazyCount = 0;
  for (const item of items) {
    if (item.playlist) { nodes.push(MakePlaylistRow(item, inherited)); continue; }
    const { entry, index } = item, ownerId = entry.playlistId;
    const row = Element('div', `entry ${entry.type}${entry.missing ? ' missing' : ''}`);
    if (selectionMode) row.classList.add('selecting');
    row.dataset.entryId = entry.id; row.dataset.ownerId = ownerId; row.style.marginLeft = `${Math.min(item.depth * 18, 90)}px`; if (!entryRows.has(entry.id)) entryRows.set(entry.id, row);
    // 行の中身は、画面の近くに来てから作る（先頭の80行は、すぐ）。多い曲数でも、最初の描画が重くならない。
    const build = () => {
      const canReorder = !allListsView && !ListView(ownerId) && !selectionMode && !filter;
      const handle = Button(String(index + 1), 'entry-number', () => {}, canReorder ? 'ドラッグで並べ替え（Alt＋↑/↓でも移動）' : '並び順');
      handle.disabled = !canReorder;
      if (canReorder) {
        handle.addEventListener('keydown', event => {
          if (event.altKey && ['ArrowUp', 'ArrowDown'].includes(event.key)) {
            event.preventDefault();
            Run(async () => {
              await Action({ type: 'move', playlistId: ownerId, entryId: entry.id, direction: event.key === 'ArrowUp' ? -1 : 1 });
              EnsureRowBuilt(entryRows.get(entry.id))?.querySelector('.entry-number')?.focus?.({ preventScroll: true });
            });
          }
        });
        queueDrag?.Bind(handle, row, { playlistId: ownerId, entryId: entry.id }, true); // 並べ替え・絞り込みの間は、ドラッグでの手動の並べ替えは使わない
      }
      row.append(handle);
      const cover = Element('img', 'entry-cover'); cover.alt = ''; cover.draggable = false; cover.width = 56; cover.height = 34; cover.src = 'music.png';
      row.append(cover); listArtwork?.Add(cover, ownerId, entry.id);
      const play = Button('', 'icon-button', () => PlayEntry(entry), `${EntryTitle(entry)}を再生する`);
      play.innerHTML = '<svg aria-hidden="true"><use href="icons.svg#play"/></svg>'; row.append(play);
      const info = Button('', 'entry-info', () => PlayEntry(entry), `${EntryTitle(entry)}を再生`);
      const latest = liveEntries.get(entry.id) || entry;
      info.append(Element('strong', '', EntryTitle(entry)), Element('small', '', EntryDuration(latest)));
      info.dataset.durationEntry = entry.id;
      const badge = Element('span', 'entry-type'); PaintSavedBadge(badge, entry);
      const more = Button('', 'icon-button entry-more', () => EntryMenu(entry, more), `${EntryTitle(entry)}の操作`); more.append(Icon('more')); more.setAttribute('aria-haspopup', 'menu');
      row.append(info, badge, more);
      row.addEventListener('contextmenu', event => {
        if (selectionMode) return;
        event.preventDefault();
        EntryMenu(entry, row.querySelector('.entry-info'), { x: event.clientX, y: event.clientY });
      });
      if (selectionMode) BindSelection(row, entry); // 選んでいる間は、チェックと、行を押して選ぶ動きを付ける
    };
    if (!entry.duration) { row.durationEntry = entry; durationObserver?.observe(row); }
    if (fillObserver && lazyCount++ >= EAGER_ROWS) { row.classList.add('pending'); pendingRows.set(row, build); fillObserver.observe(row); } else build();
    nodes.push(row);
  }
  if (items.length) { const tail = Element('div', 'queue-tail'); tail.setAttribute('aria-hidden', 'true'); nodes.push(tail); }
  if (nodes.length) list.append(...nodes);
  if (items.length) UpdateQueueTail();
  list.scrollTop = scrollTop;
  UpdateCurrentRows(); RenderViewButton();
  $('play-all').disabled = PlaybackEntries().length === 0;
  RevealPlace();
}
async function OpenPlaylist(id) {
  const result = await api.action({ type: 'select', playlistId: id });
  state = result; allListsView = false; $('filter').value = ''; ExpandToOpened(id); Render();
}
function RenderHome() {
  searchArtwork?.Reset(); searchArtwork?.SetEnabled(false); homeArtwork?.Reset(); homeArtwork?.SetEnabled(false); homeSearchBadges.clear();
  if (!allListsView) return;
  const searching = !!$('home-query').value.trim();
  if (searching && !homeSearchActive) homeScrollTop = $('home').scrollTop;
  const restore = homeSearchActive && !searching; homeSearchActive = searching;
  if (searching) { RenderHomeSearch(); return; }
  const view = window.FavecusHome.Render($('home'), state, {
    path: homePath, page: homePage,
    onNavigate: (path, page) => { homePath = path; homePage = page; RenderHome(); $('home').scrollTop = 0; $('home').querySelector('h1')?.focus(); },
    artwork: homeArtwork,
    onOpen: id => Run(() => OpenPlaylist(id)), onPlay: id => PlaybackAction(() => api.play(id)),
    onMenu: HomeCardMenu, onSort: SortLists, onCreate: NewList
  });
  homePath = view.path.map(p => p.id); homePage = view.page;
  if (!homePath.length) { const auto = MakeAutoLists(); if (auto) $('home').append(auto); } // 自分のプレイリストの下に、自動リスト
  homeArtwork?.SetEnabled(foreground && !$('modal').open);
  if (restore) $('home').scrollTop = homeScrollTop;
}
// ホームのカードの「⋮」
function HomeCardMenu(card, anchor, showChildren) {
  OpenMenu(anchor, `${card.name}の操作`, [
    ['再生', () => PlaybackAction(() => api.play(card.id)), { icon: 'play', disabled: !card.count }],
    ['シャッフル再生', () => PlaybackAction(() => api.shufflePlay(card.id)), { icon: 'shuffle', disabled: !card.count }],
    ...(card.childCount ? [['中のリストを見る', showChildren, { icon: 'folder' }]] : []), null,
    ['編集', () => ListMenu(card.id, anchor), { icon: 'edit' }]
  ]);
}
function RenderHomeSearch() {
  if (homeSearchState !== state) { homeSearchIndex = window.FavecusSearch.Index(state); homeSearchState = state; }
  const query = $('home-query').value, view = window.FavecusSearch.Page(homeSearchIndex, query, homeSearchPage);
  homeSearchPage = view.page;
  const box = $('home'), scrollTop = box.scrollTop; box.replaceChildren();
  box.append(Element('h1', 'home-search-title', '検索結果'));
  const summary = Element('p', 'home-search-summary', `${view.total}件`); summary.setAttribute('role', 'status'); box.append(summary);
  const results = Element('div', 'home-results'); results.setAttribute('aria-label', '検索結果');
  for (const item of view.items) {
    const { entry, playlistId } = item, row = Element('article', 'home-result'); row.dataset.ownerId = playlistId; row.dataset.entryId = entry.id;
    const image = Element('img', 'home-result-cover'); image.alt = ''; image.width = 100; image.height = 56; image.src = 'music.png'; image.draggable = false;
    searchArtwork?.Add(image, playlistId, entry.id);
    const play = () => PlaybackAction(() => api.play(playlistId, entry.id));
    const info = Button('', 'home-result-info', play, `${EntryTitle(entry)}を${item.playlistName}から再生`);
    const path = Element('small', 'home-result-path', item.pathText); path.title = item.pathText;
    info.append(Element('strong', '', EntryTitle(entry)), path);
    const badge = Element('span', 'entry-type home-result-saved'); PaintSavedBadge(badge, entry); homeSearchBadges.set(badge, entry);
    row.append(image, info, badge, Button('▶ 再生', 'button play-button', play, `${EntryTitle(entry)}を再生`), Button('リストを開く', 'button secondary home-result-open', () => OpenPlaylist(playlistId), `${item.pathText}を開く`));
    results.append(row);
  }
  if (!view.total) results.append(Element('p', 'home-empty', '見つかりませんでした。'));
  const pager = Element('div', 'home-pager'); pager.setAttribute('aria-label', '検索結果のページ');
  const turn = page => { homeSearchPage = page; RenderHome(); box.scrollTop = 0; box.querySelector('h1')?.focus(); };
  const previous = Button('← 前へ', 'button secondary', () => turn(view.page - 1)); previous.disabled = !view.page;
  const next = Button('次へ →', 'button secondary', () => turn(view.page + 1)); next.disabled = view.page + 1 >= view.pages;
  pager.append(previous, Element('span', 'home-page-status', `${view.page + 1} / ${view.pages}ページ`), next); pager.classList.toggle('hidden', view.pages < 2);
  box.append(results, pager); box.querySelector('h1').tabIndex = -1; box.scrollTop = scrollTop;
  searchArtwork?.SetEnabled(foreground && !$('modal').open);
}
// 開いたリストが左の一覧で見えていなければ、一番上に出す。見えているときと、左の一覧から選んだときは、動かさない。
// 動かすのはリストを開いたときの1回だけ。親が閉じていて行がないときも済みにする（あとの描き直しで、不意に動かさない）。
let revealedList = null, pickedInTree = 0; // pickedInTree：左の一覧から選んで、切り替わるのを待っている数
function RevealActiveList() {
  const id = allListsView ? null : state.activePlaylistId, box = $('playlists');
  if (id === revealedList) return;
  revealedList = id; if (!id || pickedInTree) return;
  const rows = [...box.querySelectorAll('.tree-row.selected')]; if (!rows.length) return;
  const view = box.getBoundingClientRect(), place = row => row.getBoundingClientRect();
  if (!rows.some(row => place(row).top >= view.top - 1 && place(row).bottom <= view.bottom + 1)) box.scrollTop += place(rows[0]).top - view.top;
}
// 開いたリストの親を左の一覧で開き、次の描画で見える位置に出す。
function ExpandToOpened(id) { tree.ExpandTo(state, id, expandedLists); if (revealedList === id) revealedList = null; }
async function PickInTree(id) {
  allListsView = false; $('filter').value = ''; pickedInTree++;
  try { await Action({ type: 'select', playlistId: id }); } finally { pickedInTree--; }
}
function Render() {
  if (!state) return;
  document.body.style.setProperty('--sidebar-width', `${state.settings.sidebarWidth || 218}px`);
  window.FavecusTreeView($('playlists'), state, { expanded: expandedLists, activeId: allListsView ? null : state.activePlaylistId, drag: playlistDrag, onSelect: id => Run(() => PickInTree(id)), onDrop: !state.settings.playlistSort || state.settings.playlistSort === 'manual' ? DropPlaylist : null });
  RevealActiveList();
  const totalEntries = state.playlists.reduce((n, p) => n + p.entries.length, 0);
  $('all-count').textContent = `${totalEntries}曲`;
  $('all-count').title = `${state.playlists.length}リスト`;
  $('all-lists').setAttribute('aria-pressed', String(allListsView));
  $('home').classList.toggle('hidden', !allListsView);
  $('home-search').classList.toggle('hidden', !allListsView);
  $('home-notice').classList.toggle('hidden', !allListsView);
  (allListsView ? $('home-notice') : $('player-area')).append($('toast'));
  $('workspace').classList.toggle('hidden', allListsView); $('bili-heading').classList.toggle('hidden', allListsView);
  const p = List(), count = p ? PlaybackEntries().length : 0;
  const parentId = allListsView || !p ? null : tree.Parent(state, p.id);
  $('playlist-up').classList.toggle('hidden', !parentId);
  $('playlist-up').title = parentId ? `「${state.playlists.find(list => list.id === parentId)?.name || ''}」へ戻る` : '上のリストへ戻る';
  $('shuffle-play').disabled = !count; $('play-all').disabled = !count; $('list-title').textContent = allListsView ? 'ホーム' : (p?.name || ''); $('list-menu').classList.toggle('hidden', allListsView || !p); $('entry-count').textContent = allListsView ? '' : `${count}曲`;
  const playParent = allListsView || !p ? null : PlayableParent(p.id);
  $('parent-play').classList.toggle('hidden', !playParent); $('parent-play-name').textContent = playParent?.name || ''; $('parent-play-name').title = playParent?.name || '';
  $('parent-play-all').disabled = !count;
  $('new-child-list').classList.toggle('hidden', allListsView);
  const lock = $('list-lock');
  lock.classList.toggle('hidden', allListsView || !p);
  if (!allListsView && p) {
    const inherited = tree.InheritedLocks(state).has(p.id);
    lock.classList.toggle('enabled', !!p.locked || inherited);
    lock.title = `削除ロック（${PlaylistLockStatus(p, inherited)}）`;
    lock.setAttribute('aria-label', lock.title);
  }
  const hasAnyPlayable = allListsView && p ? count > 0 : tree.Walk(state, tree.Roots(state), true).some(list => list.entries.length > 0);
  $('all-normal').disabled = $('all-shuffle').disabled = !hasAnyPlayable;
  $('shuffle').setAttribute('aria-pressed', String(state.settings.shuffle));
  const repeatLabel = `リピート ${ { off: 'オフ', all: '全体', one: '1曲' }[state.settings.repeat] }`;
  $('repeat').textContent = state.settings.repeat === 'one' ? '↻¹' : '↻';
  $('repeat').title = repeatLabel; $('repeat').setAttribute('aria-label', repeatLabel); $('repeat').setAttribute('aria-pressed', String(state.settings.repeat !== 'off'));
  $('empty-add').textContent = count ? '最初の曲から再生' : '最初の曲を追加';
  $('repeat').classList.toggle('enabled', state.settings.repeat !== 'off');
  RenderBreadcrumb(p);
  SyncVolume(state.settings.volume);
  SyncSelectionScope();
  RenderEntries(); RenderHome(); RenderPlayer(); RenderNext(); UpdateStatus(); UpdateAccounts(); BackgroundInteractive(foreground);
}
