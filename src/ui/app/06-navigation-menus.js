'use strict';
// 画面（app.js）を、読み込み順に分けたもの：曲の所在・再生中ジャンプ・代表画像コラージュ・右クリックメニュー・パンくず遷移。
// 2つ以上のリストにある曲の所在（状態ごとに1回だけ作る。規則は ui/library-search.js）。
let placesState = null, places = new Map();
function PlacesOf(entry) {
  const search = window.FavecusSearch; if (!search?.Places) return null;
  if (placesState !== state) { places = search.Places(state); placesState = state; }
  return places.get(search.MediaOf(entry)) || null;
}
// 一覧から選んだ曲へ移る。並べ替え・絞り込みの材料を待つ間は保留し、描き直しのあとで動かす。
let placeTarget = null, flashRow = null, flashTimer = null;
function FlashEntryRow(row) {
  if (!row) return;
  clearTimeout(flashTimer);
  flashRow?.classList.remove('reveal-flash');
  flashRow = row;
  row.classList.add('reveal-flash');
  flashTimer = setTimeout(() => {
    flashRow?.classList.remove('reveal-flash');
    flashRow = null;
    flashTimer = null;
  }, 1800);
}
function RevealPlace() {
  if (!placeTarget) return;
  const { playlistId, entryId } = placeTarget;
  if (allListsView || state.activePlaylistId !== playlistId) { placeTarget = null; return; }
  if (ListView(playlistId) && !listViewStats.get(playlistId)) return;
  placeTarget = null;
  const row = entryRows.get(entryId);
  if (!row) { Toast('この曲は、いまの絞り込みでは表示されていません。「曲の表示」で確認してください。'); return; }
  queueFollower?.Interact();
  const built = EnsureRowBuilt(row);
  built.scrollIntoView?.({ block: 'center' });
  FlashEntryRow(built);
}
async function JumpToPlayingTrack() {
  if (!current?.playlistId || !current?.entryId || !state) return;
  const owner = state.playlists.find(p => p.id === current.playlistId);
  if (!owner?.entries.some(e => e.id === current.entryId)) {
    Toast('再生中の曲は現在のプレイリストに見つかりません。');
    return;
  }
  CloseCrumbPopup?.();
  queueFollower?.Interact();
  placeTarget = { playlistId: current.playlistId, entryId: current.entryId };
  if (!allListsView && state.activePlaylistId === current.playlistId) {
    if ($('filter').value.trim() && !entryRows.get(current.entryId)) {
      $('filter').value = '';
      RenderEntries();
      return;
    }
    RevealPlace();
    return;
  }
  await OpenPlaylist(current.playlistId);
}
function NormalizeFilterText(value) {
  return String(value || '').normalize('NFKC').toLowerCase().replace(/[\u30a1-\u30f6]/g, ch => String.fromCharCode(ch.charCodeAt(0) - 0x60));
}
function PlaylistCoverRef(playlistId) {
  for (const list of tree.Walk(state, [playlistId])) {
    if (list.entries.length) return { playlistId: list.id, entryId: list.entries[0].id };
  }
  return null;
}
function PlaylistCoverRefs(playlistId, max = 4) {
  if (window.FavecusHome?.CollectCovers) {
    const map = new Map(state.playlists.map(p => [p.id, p]));
    return window.FavecusHome.CollectCovers(state, playlistId, map, max);
  }
  const first = PlaylistCoverRef(playlistId);
  return first ? [first] : [];
}
function CreateCoverVisual(playlistId, className, artworkLoader) {
  const covers = PlaylistCoverRefs(playlistId, 4);
  if (covers.length >= 4) {
    const box = Element('span', `${className} cover-collage`);
    for (const ref of covers.slice(0, 4)) {
      const tile = Element('img', 'cover-collage-tile'); tile.src = 'music.png'; tile.alt = ''; tile.draggable = false;
      artworkLoader?.Add(tile, ref.playlistId, ref.entryId);
      box.append(tile);
    }
    return box;
  }
  const thumb = Element('img', className); thumb.src = 'music.png'; thumb.alt = ''; thumb.draggable = false;
  if (covers[0]) artworkLoader?.Add(thumb, covers[0].playlistId, covers[0].entryId);
  return thumb;
}
let placeArtwork = null;
function ResetPlaceArtwork() { placeArtwork?.Reset(); placeArtwork = null; }
function ShowPlaces(entry, found) {
  OpenModal('この曲があるリスト', '', null);
  ResetPlaceArtwork();
  const box = Element('div', 'place-list');
  box.append(Element('p', 'form-note', `「${EntryTitle(entry)}」が入っているリストです。選ぶと、そのリストを開きます。`));
  if (window.FavecusListArtwork && api?.entryThumbnail && typeof IntersectionObserver !== 'undefined') {
    placeArtwork = new window.FavecusListArtwork.ListArtwork({
      root: $('modal-body'), load: (playlistId, entryId) => api.entryThumbnail(playlistId, entryId, '*', 'cover'),
      observe: (callback, options) => new IntersectionObserver(callback, options)
    });
    placeArtwork.SetEnabled(true);
  }
  const inherited = tree.InheritedLocks(state);
  const byId = new Map(state.playlists.map(p => [p.id, p]));
  for (const item of found) {
    const target = byId.get(item.playlistId);
    const label = item.playlistId === entry.playlistId ? `${item.pathText}（この行のリスト）` : item.pathText;
    const row = Button('', 'button secondary place-row', async () => {
      CloseModal(); queueFollower?.Interact(); await OpenPlaylist(item.playlistId);
      // 同じリストに同じ曲が複数あるときは、押した行へ戻る
      placeTarget = { playlistId: item.playlistId, entryId: item.playlistId === entry.playlistId ? entry.id : item.entryId }; RevealPlace();
    }, label);
    const thumb = CreateCoverVisual(item.playlistId, 'place-thumb', placeArtwork);
    row.append(thumb, Element('span', 'place-row-text', label));
    if (target && (target.locked || inherited.has(target.id))) row.append(MakeLockBadge(PlaylistLockStatus(target, inherited.has(target.id))));
    box.append(row);
  }
  $('modal-body').append(box);
}
let entryContextMenu = null, entryContextAnchor = null;
function CloseEntryContextMenu(restoreFocus = false) {
  if (!entryContextMenu) return;
  entryContextMenu.remove();
  entryContextMenu = null;
  const anchor = entryContextAnchor;
  entryContextAnchor = null;
  if (typeof SendBounds === 'function') SendBounds();
  if (restoreFocus) anchor?.focus?.();
}
function OpenEntryContextMenu(entry, x, y, anchor = null) {
  CloseEntryContextMenu(); CloseCrumbPopup?.(); CloseExistingPopup?.(); CloseTransportMenu?.(); window.FavecusHome?.CloseMenu?.($('home'));
  const ownerId = entry.playlistId || List()?.id;
  if (!ownerId) return;
  const menu = Element('div', 'entry-context-menu');
  menu.setAttribute('role', 'menu');
  menu.setAttribute('aria-label', `${EntryTitle(entry)}の操作`);
  entryContextMenu = menu;
  entryContextAnchor = anchor;
  const addItem = (label, action, extraClass = '', iconId = '') => {
    const item = Button(iconId ? '' : label, 'entry-context-item' + (extraClass ? ' ' + extraClass : ''), async () => {
      CloseEntryContextMenu();
      await action();
    });
    if (iconId) {
      const icon = Element('span', 'entry-context-icon');
      icon.innerHTML = `<svg aria-hidden="true"><use href="icons.svg#${iconId}"/></svg>`;
      item.append(icon, Element('span', '', label));
    }
    item.setAttribute('role', 'menuitem');
    menu.append(item);
    return item;
  };
  const addSep = () => menu.append(Element('div', 'entry-context-sep'));
  addItem('今すぐ再生', () => PlayEntry(entry), '', 'play');
  addItem('次に再生', async () => {
    const r = await api.queueInsert(ownerId, entry.id, 'next');
    Toast(r?.ok ? '次に再生します。' : r?.idle ? '再生中のときに使えます。' : '追加できませんでした。');
  }, '', 'play-next');
  addItem('＋ キューの最後に追加', async () => {
    const r = await api.queueInsert(ownerId, entry.id, 'end');
    Toast(r?.ok ? 'キューの最後に追加しました。' : r?.idle ? '再生中のときに使えます。' : '追加できませんでした。');
  });
  addSep();
  const fav = IsFavorite(entry.id);
  addItem(fav ? '♥ お気に入りから外す' : '♡ お気に入りにする', async () => {
    await SetFavorite(ownerId, entry.id, !fav);
    Toast(fav ? 'お気に入りから外しました。' : 'お気に入りにしました。');
  });
  addItem('別のリストへ移動・追加', () => TransferEntry(ownerId, entry));
  const found = PlacesOf(entry);
  if (found) addItem(`この曲があるリスト（${found.length}件）`, () => ShowPlaces(entry, found));
  if (entry.type === 'bilibili') {
    addItem('この動画のみをダウンロード', () => DownloadsDialog({ playlistId: ownerId, entryId: entry.id, entryURL: entry.url }));
    if (api?.replaceEntryURL) addItem('リンク切れURLを差し替え', () => ReplaceEntryURLDialog(ownerId, entry));
  }
  addItem('動画の編集', () => EntryMenu(entry));
  addSep();
  addItem('このリストから外す', () => Action({ type: 'remove', playlistId: ownerId, entryId: entry.id }), 'danger');

  menu.addEventListener('keydown', event => {
    const items = [...menu.querySelectorAll('.entry-context-item')].filter(node => !node.disabled);
    if (!items.length) return;
    const at = items.indexOf(document.activeElement);
    if (event.key === 'ArrowDown') { event.preventDefault(); items[(at + 1) % items.length]?.focus?.({ preventScroll: true }); }
    else if (event.key === 'ArrowUp') { event.preventDefault(); items[(at - 1 + items.length) % items.length]?.focus?.({ preventScroll: true }); }
    else if (event.key === 'Home') { event.preventDefault(); items[0]?.focus?.({ preventScroll: true }); }
    else if (event.key === 'End') { event.preventDefault(); items[items.length - 1]?.focus?.({ preventScroll: true }); }
  });

  (document.body || $('entries')).append(menu);
  const vw = typeof window !== 'undefined' && Number.isFinite(window.innerWidth) ? window.innerWidth : 1200;
  const vh = typeof window !== 'undefined' && Number.isFinite(window.innerHeight) ? window.innerHeight : 800;
  const rect = menu.getBoundingClientRect?.();
  const mw = rect?.width > 0 ? rect.width : 236;
  const mh = rect?.height > 0 ? rect.height : 320;
  const left = Math.max(8, Math.min(Number(x) || 0, vw - mw - 8));
  const top = Math.max(8, Math.min(Number(y) || 0, vh - mh - 8));
  menu.style.left = `${left}px`;
  menu.style.top = `${top}px`;
  if (typeof SendBounds === 'function') SendBounds();
  menu.querySelector('.entry-context-item')?.focus?.({ preventScroll: true });
}
let crumbPopup = null, crumbTrigger = null, crumbArtwork = null;
function CloseCrumbPopup(restoreFocus = false) {
  if (!crumbPopup) return;
  crumbArtwork?.Reset(); crumbArtwork = null;
  crumbPopup.remove(); crumbPopup = null;
  const trigger = crumbTrigger; crumbTrigger = null;
  trigger?.setAttribute?.('aria-expanded', 'false');
  if (typeof SendBounds === 'function') SendBounds();
  if (restoreFocus) trigger?.focus?.();
}
function OpenCrumbPopup(trigger, ids, currentId) {
  if (crumbPopup && crumbTrigger === trigger) { CloseCrumbPopup(true); return; }
  CloseCrumbPopup(); CloseExistingPopup?.(); CloseTransportMenu?.(); window.FavecusHome?.CloseMenu?.($('home'));
  const menu = Element('div', 'crumb-jump-menu');
  menu.setAttribute('role', 'menu');
  menu.setAttribute('aria-label', '同じ階層のプレイリスト');
  crumbPopup = menu; crumbTrigger = trigger;
  trigger.setAttribute('aria-expanded', 'true');

  const searchWrap = Element('div', 'crumb-jump-search-wrap');
  const search = Element('input', 'crumb-jump-search');
  search.type = 'search';
  search.placeholder = '同じ階層のプレイリストを検索';
  search.setAttribute('aria-label', '同じ階層のプレイリストを検索');
  searchWrap.append(search);

  const listBox = Element('div', 'crumb-jump-list');
  if (window.FavecusListArtwork && api?.entryThumbnail && typeof IntersectionObserver !== 'undefined') {
    crumbArtwork = new window.FavecusListArtwork.ListArtwork({
      root: listBox, load: (playlistId, entryId) => api.entryThumbnail(playlistId, entryId, '*', 'cover'),
      observe: (callback, options) => new IntersectionObserver(callback, options)
    });
    crumbArtwork.SetEnabled(true);
  }

  const byId = new Map(state.playlists.map(p => [p.id, p]));
  const inherited = tree.InheritedLocks(state);
  const orderedIds = tree.Ordered(state, ids.filter(id => byId.has(id)));
  const entries = orderedIds.map(id => {
    const list = byId.get(id);
    return { id, list, normName: NormalizeFilterText(list.name), count: tree.Entries(state, id).length, cover: PlaylistCoverRef(id) };
  });

  let visibleItems = [], activeIndex = -1;
  const setActive = (index, scroll = true) => {
    if (!visibleItems.length) { activeIndex = -1; return; }
    const next = ((index % visibleItems.length) + visibleItems.length) % visibleItems.length;
    if (activeIndex >= 0 && visibleItems[activeIndex]) visibleItems[activeIndex].classList.remove('active');
    activeIndex = next;
    const node = visibleItems[activeIndex];
    node.classList.add('active');
    if (scroll) node.scrollIntoView?.({ block: 'nearest' });
  };
  const choose = entry => {
    CloseCrumbPopup();
    if (entry.id !== currentId) return OpenPlaylist(entry.id);
  };
  const renderItems = (query = '') => {
    crumbArtwork?.Reset();
    crumbArtwork?.SetEnabled(true);
    listBox.replaceChildren();
    visibleItems = [];
    activeIndex = -1;
    const tokens = NormalizeFilterText(query).trim().split(/\s+/).filter(Boolean);
    const matched = tokens.length ? entries.filter(e => tokens.every(t => e.normName.includes(t))) : entries;
    if (!matched.length) {
      listBox.append(Element('p', 'crumb-jump-empty', '一致するプレイリストがありません'));
      return;
    }
    let currentIdx = -1;
    for (const [idx, entry] of matched.entries()) {
      const { id, list, count, cover } = entry;
      const isCurrent = id === currentId;
      const item = Button('', 'crumb-jump-item' + (isCurrent ? ' current' : ''), () => choose(entry), isCurrent ? `${list.name}（表示中）` : `${list.name}を開く`);
      item.setAttribute('role', 'menuitem');
      item.dataset.playlistId = id;
      if (isCurrent) { item.setAttribute('aria-current', 'page'); currentIdx = idx; }
      const thumb = CreateCoverVisual(id, 'crumb-jump-thumb', crumbArtwork);
      const meta = Element('span', 'crumb-jump-meta');
      meta.append(Element('strong', 'crumb-jump-name', list.name), Element('small', 'crumb-jump-count', `${count}曲`));
      item.append(thumb, meta);
      if (list.locked || inherited.has(id)) item.append(MakeLockBadge(PlaylistLockStatus(list, inherited.has(id))));
      if (isCurrent) item.append(Element('span', 'crumb-jump-check', '✓'));
      item.addEventListener('pointerenter', () => setActive(idx, false));
      listBox.append(item);
      visibleItems.push(item);
    }
    setActive(tokens.length ? 0 : (currentIdx >= 0 ? currentIdx : 0), true);
  };

  search.addEventListener('input', event => { if (!event?.isComposing) renderItems(search.value); });
  search.addEventListener('compositionend', () => renderItems(search.value));
  const handleKeys = event => {
    if (event.isComposing) return;
    if (event.key === 'ArrowDown') { event.preventDefault(); event.stopPropagation?.(); setActive(activeIndex + 1, true); }
    else if (event.key === 'ArrowUp') { event.preventDefault(); event.stopPropagation?.(); setActive(activeIndex - 1, true); }
    else if (event.key === 'Enter' && visibleItems.length) {
      event.preventDefault(); event.stopPropagation?.();
      const targetItem = visibleItems[activeIndex >= 0 ? activeIndex : 0];
      const entry = entries.find(e => e.id === targetItem?.dataset.playlistId);
      if (entry) void Run(() => choose(entry));
    } else if (event.key === 'Escape') {
      event.preventDefault(); event.stopPropagation?.();
      CloseCrumbPopup(true);
    }
  };
  search.addEventListener('keydown', handleKeys);
  menu.addEventListener('keydown', handleKeys);

  menu.append(searchWrap, listBox);
  renderItems('');
  (document.body || trigger.parentElement).append(menu);
  const bounds = trigger.getBoundingClientRect();
  const maxLeft = (typeof window !== 'undefined' && Number.isFinite(window.innerWidth) ? window.innerWidth : 1200) - 332;
  menu.style.top = `${bounds.bottom + 6}px`;
  menu.style.left = `${Math.max(8, Math.min(bounds.left, maxLeft))}px`;
  // ElectronのWebContentsViewと重ならないよう表示境界を更新する。
  if (typeof SendBounds === 'function') SendBounds();
  search.focus?.({ preventScroll: true });
}
// 上部の現在地。親は「↑」ボタンと同じ経路（共有の子は最初の親）。長い経路は末尾の3段を出す。
function RenderBreadcrumb(playlist) {
  CloseCrumbPopup();
  const nav = $('breadcrumb'), path = allListsView || !playlist ? [] : tree.Path(state, playlist.id);
  nav.replaceChildren();
  SetTitle(nav, ['ホーム', ...path.map(p => p.name)].join(' ＞ '));
  const current = name => { const node = Element('span', 'crumb-current', name); node.setAttribute('aria-current', 'page'); return node; };
  if (!path.length) { nav.append(current('ホーム')); return; }
  const separator = () => Element('span', 'crumb-separator', '›');
  nav.append(Button('ホーム', 'crumb', () => $('all-lists').onclick(), 'ホームを開く'));
  const start = Math.max(0, path.length - 3);
  if (start) nav.append(separator(), Element('span', 'crumb-separator', '…'));
  for (const item of path.slice(start, -1)) nav.append(separator(), Button(item.name, 'crumb', () => OpenPlaylist(item.id), `${item.name}を開く`));
  nav.append(separator(), current(path[path.length - 1].name));
  const ids = path.length > 1 ? path.at(-2).childIds : tree.Roots(state);
  if (ids?.length > 1) {
    const picker = Button('', 'crumb-jump', () => OpenCrumbPopup(picker, ids, playlist.id), '同じ階層のプレイリストへ移動');
    picker.setAttribute('aria-haspopup', 'menu');
    picker.setAttribute('aria-expanded', 'false');
    const caret = Element('span', 'crumb-jump-caret');
    caret.innerHTML = '<svg aria-hidden="true"><use href="icons.svg#down"/></svg>';
    picker.append(Element('span', '', '同じ階層へ'), caret);
    nav.append(picker);
  }
}
