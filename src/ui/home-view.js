'use strict';
(function (root) {
  const tree = typeof module !== 'undefined' && module.exports ? require('./library-tree.js') : root.FavecusTree;
  const PAGE_SIZE = 24;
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
      return { id, name: p.name, cover: first, ownCount: p.entries.length,
        count,
        childCount: new Set((p.childIds || []).filter(child => map.has(child) && child !== id && !seen.has(child))).size,
        includeInAll: p.includeInAll !== false };
    });
    return { path: trail.map(p => ({ id: p.id, name: p.name })), page, pages, total: ids.length, cards };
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
    copy.append(title);
    const tools = el('div', 'home-tools'), sort = button('並べ替え', 'button secondary', () => options.onSort(sort)), create = button('＋ プレイリストを作成', 'button primary', () => options.onCreate(path.at(-1) || null, create));
    if (path.length) tools.append(button('このリストを開く', 'button secondary', () => options.onOpen(path.at(-1))));
    tools.append(sort, create);
    header.append(copy, tools); box.append(nav, header);
    const grid = el('div', 'home-grid'); grid.setAttribute('aria-label', 'プレイリストのカード');
    for (const card of view.cards) {
      const article = el('article', 'home-card'); article.dataset.playlistId = card.id;
      const media = el('div', 'home-card-media');
      // プレイリスト代表画像は常に先頭1曲のサムネイルを表示する。
      const open = button('', 'home-card-open', () => options.onOpen(card.id), `${card.name}を開く`);
      const image = el('img', 'home-cover'); image.src = 'music.png'; image.alt = ''; image.draggable = false;
      if (card.cover && options.artwork) options.artwork.Add(image, card.cover.playlistId, card.cover.entryId);
      open.append(image);
      // 左上：全体再生から外しているときだけ、印を出す（切り替えは「⋮」の「編集」から）
      const excluded = card.includeInAll ? null : el('span', 'home-card-excluded', '全体再生に含めない');
      // 右下：再生
      const play = button('▶', 'home-card-play', () => options.onPlay(card.id), `${card.name}を再生`); play.disabled = !card.count; play.hidden = !card.count;
      // 右上：「⋮」のメニュー
      const children = () => options.onNavigate([...path, card.id], 0);
      const more = button('⋮', 'home-card-more', () => options.onMenu(card, more, children), `${card.name}の操作`); more.setAttribute('aria-haspopup', 'menu'); more.setAttribute('aria-expanded', 'false');
      media.append(open, ...(excluded ? [excluded] : []), play, more);
      const title = button(card.name, 'home-card-title', () => options.onOpen(card.id), `${card.name}を開く`);
      const line = el('div', 'home-card-line'); line.append(el('span', 'home-card-count', `${card.count}曲`));
      if (card.childCount) line.append(button(`${card.childCount}リスト ›`, 'home-children', children, `${card.name}の中のリストを見る`));
      article.append(media, title, line);
      grid.append(article);
    }
    if (!view.total) grid.append(el('p', 'home-empty', path.length ? '中にリストはありません。' : 'プレイリストがありません。'));
    const pager = el('div', 'home-pager'); pager.setAttribute('aria-label', 'プレイリストのページ');
    const previous = button('← 前へ', 'button secondary', () => options.onNavigate(path, view.page - 1)); previous.disabled = view.page === 0;
    const next = button('次へ →', 'button secondary', () => options.onNavigate(path, view.page + 1)); next.disabled = view.page + 1 >= view.pages;
    const status = el('span', 'home-page-status', `${view.page + 1} / ${view.pages}ページ`);
    status.setAttribute('role', 'status'); pager.append(previous, status, next); box.append(grid); if (view.pages > 1) box.append(pager);
    return view;
  }
  const api = { PAGE_SIZE, Page, Render };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.FavecusHome = api;
})(globalThis);
