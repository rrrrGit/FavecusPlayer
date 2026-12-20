'use strict';
(function (root) {
  const tree = typeof module !== 'undefined' && module.exports ? require('./library-tree.js') : root.FavecusTree;
  const PAGE_SIZE = 24;
  function CoverKey(entry) {
    if (!entry) return '';
    if (entry.type === 'local') return `local:${entry.fileName || entry.id}`;
    return `video:${entry.videoId || entry.url || entry.id}`;
  }
  function CollectCovers(data, rootId, map, max = 4) {
    const out = [], seenKeys = new Set();
    const push = (playlistId, entry) => {
      if (!entry || out.length >= max) return;
      const key = CoverKey(entry);
      if (seenKeys.has(key)) return;
      seenKeys.add(key);
      out.push({ playlistId, entryId: entry.id });
    };
    const rootList = map.get(rootId);
    if (!rootList) return out;
    // 1) リスト自身の曲から優先して集める
    for (const entry of rootList.entries) {
      push(rootList.id, entry);
      if (out.length >= max) return out;
    }
    // 2) 直下の子リストが複数ある親は、各子リストの先頭代表曲を1枚ずつ拾ってバランスよく4分割する
    const directChildren = tree.Ordered(data, (rootList.childIds || []).filter(cid => cid !== rootId && map.has(cid)));
    for (const cid of directChildren) {
      for (const sub of tree.Walk(data, [cid])) {
        if (sub.entries.length) { push(sub.id, sub.entries[0]); break; }
      }
      if (out.length >= max) return out;
    }
    // 3) 4枚未満なら子孫の全曲から残りを補完する
    for (const list of tree.Walk(data, [rootId])) {
      for (const entry of list.entries) {
        push(list.id, entry);
        if (out.length >= max) return out;
      }
    }
    return out;
  }
  function Page(data, { path = [], page = 0 } = {}) {
    const map = new Map(data.playlists.map(p => [p.id, p])), trail = [], seen = new Set();
    let ids = tree.Roots(data);
    for (const id of path) {
      if (!ids.includes(id) || !map.has(id) || seen.has(id)) break;
      const p = map.get(id); trail.push(p); seen.add(id); ids = p.childIds || [];
    }
    ids = tree.Ordered(data, [...new Set(ids)].filter(id => map.has(id) && !seen.has(id)));
    const pages = Math.max(1, Math.ceil(ids.length / PAGE_SIZE));
    page = Math.max(0, Math.min(pages - 1, Number.isFinite(page) ? Math.trunc(page) : 0));
    const cards = ids.slice(page * PAGE_SIZE, (page + 1) * PAGE_SIZE).map(id => {
      const p = map.get(id), lists = tree.Walk(data, [id]);
      let first = null, count = 0;
      for (const list of lists) {
        count += list.entries.length;
        if (!first && list.entries.length) first = { playlistId: list.id, entryId: list.entries[0].id };
      }
      const covers = CollectCovers(data, id, map, 4);
      return { id, name: p.name, cover: first, covers, ownCount: p.entries.length,
        count,
        childCount: new Set((p.childIds || []).filter(child => map.has(child) && child !== id && !seen.has(child))).size,
        includeInAll: p.includeInAll !== false };
    });
    return { path: trail.map(p => ({ id: p.id, name: p.name })), page, pages, total: ids.length, cards };
  }
  function Cleanup(box) {
    if (!box) return;
    const doc = box.ownerDocument || document;
    if (box.__homeMenuClose) { doc.removeEventListener?.('pointerdown', box.__homeMenuClose, true); box.__homeMenuClose = null; }
    if (box.__homeMenuKey) { doc.removeEventListener?.('keydown', box.__homeMenuKey, true); box.__homeMenuKey = null; }
    box.__homeCloseNow = null;
  }
  function CloseMenu(box) {
    if (box?.__homeCloseNow) box.__homeCloseNow(false);
  }
  function Render(box, data, options) {
    const view = Page(data, options), path = view.path.map(p => p.id), doc = box.ownerDocument || document;
    const el = (tag, cls, text) => { const n = doc.createElement(tag); if (cls) n.className = cls; if (text !== undefined) n.textContent = text; return n; };
    const button = (label, cls, action, aria = label) => {
      const n = el('button', cls, label); n.type = 'button'; n.setAttribute('aria-label', aria); n.title = aria;
      n.addEventListener('click', action); return n;
    };
    box.replaceChildren();
    const nav = el('nav', 'home-path'); nav.setAttribute('aria-label', 'ホームの階層');
    nav.append(button('ホーム', '', () => options.onNavigate([], 0)));
    const start = Math.max(0, view.path.length - 3);
    if (start) { const omitted = el('span', '', '› …'); omitted.title = view.path.slice(0, start).map(p => p.name).join(' ＞ '); nav.append(omitted); }
    for (let index = start; index < view.path.length; index++) {
      const item = view.path[index];
      nav.append(el('span', '', '›'), button(item.name, '', () => options.onNavigate(path.slice(0, index + 1), 0)));
    }
    nav.children[nav.children.length - 1].setAttribute('aria-current', 'page');
    nav.hidden = !view.path.length;
    nav.classList.toggle('hidden', !view.path.length);
    const header = el('div', 'home-heading'), copy = el('div');
    const title = el('h1', '', view.path.at(-1)?.name || 'マイプレイリスト'); title.tabIndex = -1;
    const registered = data.playlists.reduce((n, p) => n + p.entries.length, 0);
    copy.append(title, el('p', '', `${data.playlists.length} リスト · ${registered} 曲の登録 · ${view.total} ${path.length ? '子リスト' : '最上位リスト'}`));
    const tools = el('div', 'home-tools');
    if (path.length) tools.append(button('このリストを開く', 'button secondary', () => options.onOpen(path.at(-1))));
    tools.append(button('並べ替え', 'button secondary', options.onSort), button('＋ プレイリストを作成', 'button primary', () => options.onCreate(path.at(-1) || null)));
    header.append(copy, tools); box.append(nav, header);
    const grid = el('div', 'home-grid'); grid.setAttribute('aria-label', 'プレイリストのカード');
    // 三点メニューは同時に1つだけ。外側のクリックとEscで閉じる（再描画のたびに登録し直す）。
    Cleanup(box);
    let openMenu = null;
    const closeMenu = (restoreFocus = false) => {
      if (!openMenu) return;
      const { menu, trigger } = openMenu; openMenu = null; menu.hidden = true; trigger.setAttribute('aria-expanded', 'false'); trigger.closest('.home-card')?.classList.remove('menu-open');
      if (restoreFocus) trigger.focus?.();
    };
    box.__homeCloseNow = closeMenu;
    box.__homeMenuClose = event => { if (openMenu && !openMenu.menu.contains(event.target) && event.target !== openMenu.trigger) closeMenu(); };
    box.__homeMenuKey = event => {
      if (!openMenu || doc.getElementById?.('modal')?.open) return;
      if (event.key === 'Escape') { event.preventDefault?.(); closeMenu(true); }
      else if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
        const items = [...openMenu.menu.children].filter(n => !n.disabled);
        if (!items.length) return;
        event.preventDefault?.();
        const at = items.indexOf(doc.activeElement);
        items[(at + (event.key === 'ArrowDown' ? 1 : items.length - 1)) % items.length]?.focus?.();
      }
    };
    doc.addEventListener?.('pointerdown', box.__homeMenuClose, true); doc.addEventListener?.('keydown', box.__homeMenuKey, true);
    for (const card of view.cards) {
      const article = el('article', 'home-card'); article.dataset.playlistId = card.id;
      const media = el('div', 'home-card-media');
      // 異なる4曲以上あるリストは自動で2x2の4分割コラージュ、4曲未満は先頭1曲のサムネイルを表示する。
      const open = button('', 'home-card-open', () => options.onOpen(card.id), `${card.name}を開く`);
      if (card.covers?.length >= 4) {
        const collage = el('span', 'home-cover home-cover-collage');
        for (const ref of card.covers.slice(0, 4)) {
          const tile = el('img', 'home-cover-tile'); tile.src = 'music.png'; tile.alt = ''; tile.draggable = false;
          if (options.artwork) options.artwork.Add(tile, ref.playlistId, ref.entryId);
          collage.append(tile);
        }
        open.append(collage);
      } else {
        const image = el('img', 'home-cover'); image.src = 'music.png'; image.alt = ''; image.draggable = false;
        if (card.cover && options.artwork) options.artwork.Add(image, card.cover.playlistId, card.cover.entryId);
        open.append(image);
      }
      // 左上：全体再生に含める（外している間は「全体オフ」表示で状態が一目で分かるようにする）
      const property = el('label', 'home-card-check' + (card.includeInAll ? '' : ' is-excluded')), check = el('input'); check.type = 'checkbox'; check.checked = card.includeInAll;
      check.setAttribute('aria-label', `${card.name}を全体再生に含める`); property.title = card.includeInAll ? '全体再生に含める（クリックで除外）' : '全体再生から除外中（クリックで含める）';
      const mark = el('span', 'home-card-check-mark', card.includeInAll ? '✓' : '全体オフ');
      check.onchange = () => {
        property.classList.toggle('is-excluded', !check.checked);
        mark.textContent = check.checked ? '✓' : '全体オフ';
        property.title = check.checked ? '全体再生に含める（クリックで除外）' : '全体再生から除外中（クリックで含める）';
        return options.onInclude(card.id, check.checked);
      };
      property.append(check, mark);
      // 右下：再生
      const play = button('▶', 'home-card-play', () => options.onPlay(card.id), `${card.name}を再生`); play.disabled = !card.count; play.hidden = !card.count;
      // 右上：三点メニュー（再生・シャッフル再生・子リストを見る）
      const trigger = button('⋮', 'home-card-more', () => {
        if (openMenu?.trigger === trigger) { closeMenu(); return; }
        closeMenu(); menu.hidden = false; trigger.setAttribute('aria-expanded', 'true'); article.classList.add('menu-open'); openMenu = { menu, trigger };
        [...menu.children].find(n => !n.disabled)?.focus?.();
      }, `${card.name}のその他の操作`);
      trigger.setAttribute('aria-haspopup', 'menu'); trigger.setAttribute('aria-expanded', 'false');
      const menu = el('div', 'home-card-menu'); menu.setAttribute('role', 'menu'); menu.hidden = true;
      const item = (label, action, disabled) => { const n = button(label, 'popup-item', () => { closeMenu(); action(); }, `${card.name}：${label}`); n.setAttribute('role', 'menuitem'); n.disabled = !!disabled; return n; };
      menu.append(item('再生', () => options.onPlay(card.id), !card.count), item('シャッフル再生', () => options.onShuffle?.(card.id), !card.count || !options.onShuffle),
        item('子リストを見る', () => options.onNavigate([...path, card.id], 0), !card.childCount));
      media.append(open, property, play, trigger, menu);
      const title = button(card.name, 'home-card-title', () => options.onOpen(card.id), `${card.name}を開く`);
      const count = el('p', 'home-card-count', `${card.count} 曲${card.childCount ? '（子孫を含む）' : ''}`);
      count.title = `このリスト自身は${card.ownCount}曲。共有する子リストは一度だけ数えます。`;
      article.append(media, title, count);
      if (card.childCount) article.append(button(`子リスト ${card.childCount} ›`, 'home-children', () => options.onNavigate([...path, card.id], 0), `${card.name}の子リストを表示`));
      grid.append(article);
    }
    if (!view.total) grid.append(el('p', 'home-empty', path.length ? '子プレイリストはありません。上のボタンからこのリストを開けます。' : 'プレイリストを作成すると、ここに表示されます。'));
    const pager = el('div', 'home-pager'); pager.setAttribute('aria-label', 'プレイリストのページ');
    const previous = button('← 前へ', 'button secondary', () => options.onNavigate(path, view.page - 1)); previous.disabled = view.page === 0;
    const next = button('次へ →', 'button secondary', () => options.onNavigate(path, view.page + 1)); next.disabled = view.page + 1 >= view.pages;
    const status = el('span', 'home-page-status', `${view.total ? view.page * PAGE_SIZE + 1 : 0}–${Math.min(view.total, (view.page + 1) * PAGE_SIZE)} / ${view.total} リスト · ${view.page + 1} / ${view.pages} ページ`);
    status.setAttribute('role', 'status'); pager.append(previous, status, next); box.append(grid, pager);
    return view;
  }
  const api = { PAGE_SIZE, Page, Render, Cleanup, CloseMenu, CollectCovers };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.FavecusHome = api;
})(globalThis);
