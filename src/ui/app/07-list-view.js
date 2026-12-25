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
  const box = $('up-next');
  box.classList.toggle('hidden', !current || !queueInfo);
  box.classList.toggle('expanded', timelineOpen); $('up-next-toggle').setAttribute('aria-expanded', String(timelineOpen));
  $('queue-timeline').classList.toggle('hidden', !timelineOpen);
  $('up-next-label').textContent = queueInfo?.repeat === 'one' ? '次に再生 · 1曲リピート' : '次に再生';
  const next = queueInfo?.next;
  const path = next ? tree.Path(state, next.playlistId, queueInfo.playlistId).map(p => p.name).join('/') : '';
  $('up-next-path').textContent = path; SetTitle($('up-next-path'), path);
  $('up-next-title').textContent = next ? `${String(next.index).padStart(2, '0')}　${next.title}` : 'この曲で再生リストが終了します';
  SetTitle(box, next ? `${path || queueInfo.name} / ${next.index}. ${next.title}` : '');
  if (timelineOpen) RenderTimeline(!timelineManual);
  else timelineArtwork?.Reset();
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
  const list = $('queue-timeline'), previousTop = list.scrollTop; list.replaceChildren();
  timelineArtwork?.Reset();
  const data = queueInfo?.timeline; if (!data) return;
  timelineArtwork?.SetEnabled(timelineOpen && foreground && !$('modal').open);
  const liveById = new Map();
  if (state?.playlists) for (const p of state.playlists) for (const e of p.entries) liveById.set(e.id, { playlistId: p.id, duration: Number(e.duration) || 0 });
  const row = (track, label, className) => {
    const line = Element('div', `timeline-row ${className}`);
    const thumb = Element('img', 'timeline-thumb'); thumb.src = 'music.png'; thumb.alt = ''; thumb.draggable = false;
    const ownerId = track.playlistId || liveById.get(track.id)?.playlistId;
    if (track.id && ownerId) timelineArtwork?.Add(thumb, ownerId, track.id);
    const copy = Element('div', 'timeline-copy');
    copy.append(Element('small', '', label), Element('strong', '', track.title));
    line.append(thumb, copy);
    list.append(line);
    return line;
  };
  for (const track of data.history) row(track, '再生済み', 'timeline-history');
  if (data.current) row(data.current, '現在の曲', 'timeline-current');
  const editable = Number.isInteger(queueInfo.editableUpcoming) ? queueInfo.editableUpcoming : data.upcoming.length;
  const upcomingSlice = data.upcoming.slice(0, editable);
  const hasEditableTracks = upcomingSlice.some(track => !!track.id);
  if (queueInfo.repeat !== 'one' && editable > 0 && hasEditableTracks) {
    let knownSeconds = 0, unknownCount = 0;
    for (const track of upcomingSlice) {
      const sec = Number(track.duration) > 0 ? Number(track.duration) : (liveById.get(track.id)?.duration || 0);
      if (sec > 0) knownSeconds += sec; else unknownCount++;
    }
    const timeText = knownSeconds > 0 ? ` · 残り${unknownCount > 0 ? '約' : ''}${FormatRemainingDuration(knownSeconds)}` : '';
    const bar = Element('div', 'timeline-toolbar');
    bar.append(Element('span', '', `これからの予定 ${editable}曲${timeText}`), Button('キューをクリア', 'timeline-action timeline-clear', () => { queueFollower?.Interact(); return api.queueClear(); }, 'これからの再生予定をすべて外す'));
    list.append(bar);
  }
  let first;
  for (const [index, track] of data.upcoming.entries()) {
    const line = row(track, `次の${index + 1}曲目`, 'timeline-future'); if (!first) first = line;
    // 並べ替え・削除・この曲へ移る（1曲リピート中や次周プレビュー行は編集不可）
    if (queueInfo.repeat !== 'one' && track.id && index < editable) {
      line.dataset.queueIndex = String(index);
      line.draggable = true;
      line.addEventListener('dragstart', event => {
        timelineDragIndex = index;
        line.classList.add('dragging');
        event.dataTransfer?.setData?.('text/plain', String(index));
      });
      line.addEventListener('dragover', event => {
        if (timelineDragIndex < 0 || timelineDragIndex === index) return;
        event.preventDefault();
        line.classList.toggle('drop-before', timelineDragIndex > index);
        line.classList.toggle('drop-after', timelineDragIndex < index);
      });
      line.addEventListener('dragleave', () => line.classList.remove('drop-before', 'drop-after'));
      line.addEventListener('drop', event => {
        event.preventDefault();
        line.classList.remove('drop-before', 'drop-after');
        const from = timelineDragIndex;
        timelineDragIndex = -1;
        if (from >= 0 && from !== index) { queueFollower?.Interact(); void Run(() => api.queueReorder(from, index)); }
      });
      line.addEventListener('dragend', () => { timelineDragIndex = -1; line.classList.remove('dragging', 'drop-before', 'drop-after'); });
      const actions = Element('span', 'timeline-actions');
      const make = (text, label, run, disabled) => { const b = Button(text, 'timeline-action', () => { queueFollower?.Interact(); return run(); }, label); b.disabled = !!disabled; return b; };
      actions.append(make('▲', '1つ前へ', () => api.queueReorder(index, index - 1), index === 0), make('▼', '1つ後ろへ', () => api.queueReorder(index, index + 1), index >= editable - 1), make('▶', 'この曲へ移る', () => PlaybackAction(() => api.queueJump(track.id))), make('×', 'キューから外す', () => api.queueRemove(index)));
      line.append(actions);
    }
  }
  if (!data.upcoming.length) list.append(Element('p', 'form-note', 'この曲で再生リストが終了します。'));
  if (focusNext && first) list.scrollTop += first.getBoundingClientRect().top - list.getBoundingClientRect().top;
  else list.scrollTop = previousTop;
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
  const button = $('view-open'); if (!button) return;
  const on = !!ListView(ViewScope()) && !allListsView;
  button.classList.toggle('enabled', on); button.textContent = on ? '曲の表示 ●' : '曲の表示';
  SetTitle(button, on ? '曲の並べ替え・絞り込みを選んでいます（押すと変更）' : '曲の並べ替え・絞り込み');
  button.classList.toggle('hidden', allListsView);
}
function ViewSettings() {
  const playlistId = ViewScope(), EV = window.FavecusEntryView; if (!EV || allListsView) return;
  const current = EV.Normalize(listViews[playlistId]);
  const groups = [['sort', '並べ替え', EV.SORTS], ['favorite', 'お気に入り', EV.FILTERS.favorite], ['saved', '保存', EV.FILTERS.saved], ['source', '種類', EV.FILTERS.source], ['played', '再生', EV.FILTERS.played]];
  const html = '<p class="form-note">この再生リストの曲の、並べ替えと絞り込みです。選んだ順で、このリストを再生します（保存した順は変わりません）。</p>' + groups.map(([key, label]) => `<label class="field">${label}<select data-view="${key}">${(key === 'sort' ? EV.SORTS : EV.FILTERS[key]).map(value => `<option value="${value}"${current[key] === value ? ' selected' : ''}>${EV.Labels[key][value]}</option>`).join('')}</select></label>`).join('');
  OpenModal('曲の並べ替え・絞り込み', html, async () => {
    const view = {}; for (const select of $('modal-body').querySelectorAll('select[data-view]')) view[select.dataset.view] = select.value;
    listViews = { ...listViews }; const saved = await api.listViewSet(playlistId, view);
    if (saved) listViews[playlistId] = saved; else delete listViews[playlistId];
    ClearListViewStats(); RenderViewButton(); RenderEntries();
  }, '決定');
  const reset = Button('元に戻す', 'button secondary', () => { for (const select of $('modal-body').querySelectorAll('select[data-view]')) select.value = EV.DEFAULT[select.dataset.view]; }); $('modal-body').append(reset);
}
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
  if (allListsView) {
    const label = Element('label', 'all-play-property'), check = Element('input'); check.type = 'checkbox'; check.checked = child.includeInAll !== false; check.setAttribute('aria-label', `${child.name}を全体再生に含める`);
    check.onchange = () => Run(() => Action({ type: 'playlist-properties', playlistId: child.id, includeInAll: check.checked })); label.append(check, Element('span', '', '全体再生')); row.append(label);
  }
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
function RenderEntries() {
  queueDrag?.Cancel(); fillObserver?.disconnect(); pendingRows.clear();
  const filter = $('filter').value.toLowerCase().trim(), items = allListsView ? [] : DisplayRows(filter);
  listArtwork?.Reset(); listArtwork?.SetEnabled(foreground); durationObserver?.disconnect(); durationQueue.clear();
  const list = $('entries'), scrollTop = list.scrollTop; list.replaceChildren(); entryRows.clear(); playlistRows.clear(); playlistExpandButtons.clear(); highlightedRow = null;
  if (allListsView) return;
  if (!items.length) {
    const empty = Element('div', 'empty-list'); empty.append(Element('strong', '', '＋'), Element('span', '', filter ? '一致する動画がありません。' : '動画を追加すると、ここに再生リストが表示されます。')); list.append(empty);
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
      const handle = Button(String(index + 1).padStart(2, '0'), 'entry-number', () => {}, canReorder ? 'ドラッグで並べ替え（Alt＋↑/↓でも移動）' : '並び順');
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
      info.append(Element('strong', '', EntryTitle(entry)), Element('small', '', entry.type !== 'local' ? `${EntryDuration(latest)} · ${entry.videoId} · P${entry.part || 1}` : `${EntryDuration(latest)} · このPCに保存したファイル`));
      info.dataset.durationEntry = entry.id;
      const badge = Element('span', 'entry-type'); PaintSavedBadge(badge, entry);
      const tags = Element('span', 'entry-tags'), found = PlacesOf(entry);
      if (found) tags.append(Button(`${found.length}リスト`, 'entry-places', () => ShowPlaces(entry, found), `${EntryTitle(entry)}があるリスト（${found.length}件）を表示`));
      tags.append(badge); row.append(info, tags);
      row.append(Button('•••', 'icon-button', () => EntryMenu(entry), `${EntryTitle(entry)}を編集`));
      row.addEventListener('contextmenu', event => {
        if (selectionMode) return;
        event.preventDefault();
        OpenEntryContextMenu(entry, event.clientX, event.clientY, row.querySelector('.entry-info'));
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
  state = result; allListsView = false; $('filter').value = ''; tree.ExpandTo(state, id, expandedLists); Render();
}
function RenderHome() {
  searchArtwork?.Reset(); searchArtwork?.SetEnabled(false); homeArtwork?.Reset(); homeArtwork?.SetEnabled(false); homeSearchBadges.clear();
  if (!allListsView) { window.FavecusHome?.Cleanup?.($('home')); return; }
  const hasQuery = !!$('home-query').value;
  const searching = !!$('home-query').value.trim();
  $('home-search-clear').disabled = !hasQuery;
  $('home-search-clear').classList.toggle('hidden', !hasQuery);
  if (searching && !homeSearchActive) homeScrollTop = $('home').scrollTop;
  const restore = homeSearchActive && !searching; homeSearchActive = searching;
  if (searching) { window.FavecusHome?.Cleanup?.($('home')); RenderHomeSearch(); return; }
  const view = window.FavecusHome.Render($('home'), state, {
    path: homePath, page: homePage,
    onNavigate: (path, page) => { homePath = path; homePage = page; RenderHome(); $('home').scrollTop = 0; $('home').querySelector('h1')?.focus(); },
    artwork: homeArtwork,
    onOpen: id => Run(() => OpenPlaylist(id)), onPlay: id => PlaybackAction(() => api.play(id)),
    // シャッフル再生：既存のシャッフルと同じく、全体のシャッフル設定をオンにして、このリストをシャッフルで再生する
    onShuffle: id => PlaybackAction(() => api.shufflePlay(id)),
    onSort: SortLists, onCreate: NewList,
    onInclude: (id, value) => Run(async () => { try { await Action({ type: 'playlist-properties', playlistId: id, includeInAll: value }); } finally { RenderHome(); } })
  });
  homePath = view.path.map(p => p.id); homePage = view.page;
  if (!homePath.length) { const auto = MakeAutoLists(); if (auto) $('home').append(auto); } // 自分のプレイリストの下に、自動リスト
  homeArtwork?.SetEnabled(foreground && !$('modal').open);
  if (restore) $('home').scrollTop = homeScrollTop;
}
function RenderHomeSearch() {
  if (homeSearchState !== state) { homeSearchIndex = window.FavecusSearch.Index(state); homeSearchState = state; }
  const query = $('home-query').value, view = window.FavecusSearch.Page(homeSearchIndex, query, homeSearchPage);
  homeSearchPage = view.page;
  const box = $('home'), scrollTop = box.scrollTop; box.replaceChildren();
  box.append(Element('h1', 'home-search-title', '検索結果'));
  const summary = Element('p', 'home-search-summary', `「${query}」 · ${view.total}件の登録（同じ動画も所属リストごとに表示）`); summary.setAttribute('role', 'status'); box.append(summary);
  const results = Element('div', 'home-results'); results.setAttribute('aria-label', '全登録曲の検索結果');
  for (const item of view.items) {
    const { entry, playlistId } = item, row = Element('article', 'home-result'); row.dataset.ownerId = playlistId; row.dataset.entryId = entry.id;
    const image = Element('img', 'home-result-cover'); image.alt = ''; image.width = 100; image.height = 56; image.src = 'music.png'; image.draggable = false;
    searchArtwork?.Add(image, playlistId, entry.id);
    const play = () => PlaybackAction(() => api.play(playlistId, entry.id));
    const info = Button('', 'home-result-info', play, `${EntryTitle(entry)}を${item.playlistName}から再生`);
    const path = Element('small', 'home-result-path', item.pathText); path.title = item.pathText;
    info.append(Element('strong', '', EntryTitle(entry)), path, Element('small', 'home-result-source', entry.type === 'local' ? 'ローカルファイル' : `${entry.videoId} · P${entry.part || 1}`));
    const badge = Element('span', 'entry-type home-result-saved'); PaintSavedBadge(badge, entry); homeSearchBadges.set(badge, entry);
    row.append(image, info, badge, Button('▶ 再生', 'button play-button', play, `${EntryTitle(entry)}を再生`), Button('所属リストを開く', 'button secondary home-result-open', () => OpenPlaylist(playlistId), `${item.pathText}を開く`));
    results.append(row);
  }
  if (!view.total) results.append(Element('p', 'home-empty', '一致する登録曲がありません。曲名・リスト名・動画ID・URLを変えて検索してください。'));
  const pager = Element('div', 'home-pager'); pager.setAttribute('aria-label', '検索結果のページ');
  const turn = page => { homeSearchPage = page; RenderHome(); box.scrollTop = 0; box.querySelector('h1')?.focus(); };
  const previous = Button('← 前へ', 'button secondary', () => turn(view.page - 1)); previous.disabled = !view.page;
  const next = Button('次へ →', 'button secondary', () => turn(view.page + 1)); next.disabled = view.page + 1 >= view.pages;
  pager.append(previous, Element('span', 'home-page-status', `${view.total ? view.page * window.FavecusSearch.PAGE_SIZE + 1 : 0}–${Math.min(view.total, (view.page + 1) * window.FavecusSearch.PAGE_SIZE)} / ${view.total} 件 · ${view.page + 1} / ${view.pages} ページ`), next);
  box.append(results, pager); box.querySelector('h1').tabIndex = -1; box.scrollTop = scrollTop;
  searchArtwork?.SetEnabled(foreground && !$('modal').open);
}
function Render() {
  if (!state) return;
  document.body.style.setProperty('--sidebar-width', `${state.settings.sidebarWidth || 218}px`);
  window.FavecusTreeView($('playlists'), state, { expanded: expandedLists, activeId: allListsView ? null : state.activePlaylistId, drag: playlistDrag, onSelect: id => { allListsView = false; $('filter').value = ''; return Run(() => Action({ type: 'select', playlistId: id })); }, onDrop: !state.settings.playlistSort || state.settings.playlistSort === 'manual' ? DropPlaylist : null });
  const totalEntries = state.playlists.reduce((n, p) => n + p.entries.length, 0);
  $('all-count').textContent = `${totalEntries}曲`;
  $('all-count').title = `${state.playlists.length}リストの登録曲数（重複登録を含む）`;
  $('all-lists').setAttribute('aria-pressed', String(allListsView));
  $('home').classList.toggle('hidden', !allListsView);
  $('home-search').classList.toggle('hidden', !allListsView);
  $('home-notice').classList.toggle('hidden', !allListsView);
  (allListsView ? $('home-notice') : $('player-area')).append($('toast'));
  $('workspace').classList.toggle('hidden', allListsView); $('bili-heading').classList.toggle('hidden', allListsView);
  const p = List(), count = p ? PlaybackEntries().length : 0;
  const parentId = allListsView || !p ? null : tree.Parent(state, p.id);
  $('playlist-up').classList.toggle('hidden', !parentId);
  $('playlist-up').title = parentId ? `親「${state.playlists.find(list => list.id === parentId)?.name || ''}」へ戻る` : '親プレイリストへ戻る';
  $('shuffle-play').disabled = !count; $('play-all').disabled = !count; $('list-title').textContent = allListsView ? 'ホーム' : (p?.name || ''); $('list-menu').classList.toggle('hidden', allListsView || !p); $('entry-count').textContent = allListsView ? `${state.playlists.length} リスト · ${totalEntries} 曲（再生対象 ${count} 曲）` : `${count} 曲`; $('queue-count').textContent = count;
  const playParent = allListsView || !p ? null : PlayableParent(p.id);
  $('parent-play').classList.toggle('hidden', !playParent); $('parent-play-name').textContent = playParent?.name || ''; $('parent-play-name').title = playParent?.name || '';
  $('parent-play-all').disabled = !count;
  $('new-child-list').classList.toggle('hidden', allListsView);
  const lock = $('list-lock');
  lock.classList.toggle('hidden', allListsView || !p);
  if (!allListsView && p) {
    const inherited = tree.InheritedLocks(state).has(p.id);
    lock.classList.toggle('enabled', !!p.locked || inherited);
    lock.title = '削除ロックを設定 ・ ' + PlaylistLockStatus(p, inherited);
    lock.setAttribute('aria-label', lock.title);
  }
  const hasAnyPlayable = allListsView && p ? count > 0 : tree.Walk(state, tree.Roots(state), true).some(list => list.entries.length > 0);
  $('all-normal').disabled = $('all-shuffle').disabled = !hasAnyPlayable;
  $('shuffle').setAttribute('aria-pressed', String(state.settings.shuffle));
  const repeatLabel = `リピート ${ { off: 'オフ', all: '全体', one: '1曲' }[state.settings.repeat] }`;
  $('repeat').textContent = state.settings.repeat === 'one' ? '↻¹' : '↻';
  $('repeat').title = repeatLabel; $('repeat').setAttribute('aria-label', repeatLabel); $('repeat').setAttribute('aria-pressed', String(state.settings.repeat !== 'off'));
  $('empty-add').textContent = count ? '最初の動画から再生' : '最初の動画を追加';
  $('empty-title').textContent = count ? '再生リストの準備ができました。' : '好きな動画から、はじめよう。';
  $('empty-description').textContent = count ? `${count}本の動画を、選んだ順番で再生できます。` : 'Bilibiliの動画URLや音楽ファイルを追加して、あなただけの再生リストをつくれます。';
  $('repeat').classList.toggle('enabled', state.settings.repeat !== 'off');
  RenderBreadcrumb(p);
  SyncVolume(state.settings.volume);
  if (typeof SyncSelectionScope === 'function') SyncSelectionScope();
  RenderEntries(); RenderHome(); RenderPlayer(); RenderNext(); UpdateStatus(); UpdateAccounts(); BackgroundInteractive(foreground);
}
