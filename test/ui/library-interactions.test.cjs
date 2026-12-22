'use strict';
const { test } = require('node:test');
const { appScripts } = require('../support/source.cjs');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { Store } = require('../../src/core/library/store.cjs');
const { AdditionReview } = require('../../src/core/library/addition-review.cjs');
const { ListArtwork } = require('../../src/ui/list-artwork.js');
const { QueueFollower } = require('../../src/ui/queue-follow.js');
// 実rendererをDOMモデルへ接続する。寸法は固定値で、Windowsの描画確認ではない。
async function Harness(t) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-ui-046-')); t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const store = new Store(root), id = store.data.activePlaylistId;
  store.Apply({ type: 'add', playlistId: id, urls: Array.from({ length: 12 }, (_, n) => `av${100 + n}`).join('\n') });
  store.Playlist(id).entries.forEach((entry, index) => entry.title = `曲${index + 1}`); store.Save();
  const review = new AdditionReview(store), nodes = new Map(), frames = [], errors = [], scrolls = [], bounds = [], calls = [], windowEvents = {};
  let now = 0, emit, artworkObserver, homeObserver, searchObserver, timerId = 0; const timers = new Map();
  class Node {
    constructor(tag = 'div') { this.tagName = tag; this.children = []; this.events = {}; this.dataset = {}; this.style = { setProperty() {} }; this.scrollTop = 0; this.checked = false; this.disabled = false; this.open = false; this.clientHeight = 300; this.classes = new Set();
      this.classList = { add: (...values) => values.forEach(v => this.classes.add(v)), remove: (...values) => values.forEach(v => this.classes.delete(v)), contains: v => this.classes.has(v), toggle: (v, force) => { if (force ?? !this.classes.has(v)) this.classes.add(v); else this.classes.delete(v); } };
    }
    set className(value) { this.classes = new Set(value.split(/\s+/)); } get className() { return [...this.classes].join(' '); }
    append(...children) { for (const node of children) { if (node.parentElement) node.parentElement.children = node.parentElement.children.filter(n => n !== node); node.parentElement = this; this.children.push(node); } }
    prepend(...children) { this.append(...children); this.children.unshift(...this.children.splice(this.children.length - children.length)); }
    replaceChildren(...children) { this.children = []; this.text = ''; this.append(...children); }
    set textContent(value) { this.text = String(value); this.children = []; } get textContent() { return (this.text || '') + this.children.map(c => c.textContent).join(''); }
    set value(value) { this.val = String(value); } get value() { return this.val ?? this.children[0]?.value ?? ''; }
    setAttribute(k, v) { this[k] = v; } getAttribute(k) { return this[k] ?? null; } hasAttribute(k) { return this[k] !== undefined; } removeAttribute(k) { delete this[k]; }
    focus() { document.activeElement = this; }
    addEventListener(name, callback) { this.events[name] = callback; }
    querySelectorAll(selector) { const all = this.children.flatMap(c => [c, ...c.querySelectorAll('*')]); if (selector === '*') return all;
      return all.filter(n => selector === 'input:checked' ? n.tagName === 'input' && n.checked : selector.startsWith('.') ? n.classList.contains(selector.slice(1)) : n.tagName === selector); }
    closest(selector) { return selector.split(',').some(part => { const s = part.trim(); return s.startsWith('#') ? this.id === s.slice(1) : s.startsWith('.') ? this.classList.contains(s.slice(1)) : this.tagName === s; }) ? this : this.parentElement?.closest(selector); }
    querySelector(selector) { return selector === 'use' ? { setAttribute() {} } : this.querySelectorAll(selector)[0]; }
    set innerHTML(html) { for (const id of this.htmlIds || []) nodes.delete(id); this.htmlIds = []; this.children = [];
      for (const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g)) { const n = new Node(match[1]); n.id = match[2]; nodes.set(n.id, n); this.append(n); this.htmlIds.push(n.id);
        for (const attr of match[0].matchAll(/\b(type|value|class)="([^"]*)"/g)) n[attr[1] === 'class' ? 'className' : attr[1]] = attr[2]; }
    }
    get offsetHeight() { return this.classList.contains('entry') || this.classList.contains('playlist-entry') ? 60 : 0; }
    getBoundingClientRect() { const parentRow = this.classList.contains('parent-row'), height = parentRow ? 38 : 300; const top = parentRow || this.classList.contains('entry') || this.classList.contains('playlist-entry') ? 100 + this.parentElement.children.indexOf(this) * (parentRow ? 38 : 60) - this.parentElement.scrollTop : 100; return { top, y: top, x: 100, left: 100, right: 600, bottom: top + height, width: 500, height }; }
    scrollTo({ top }) { this.scrollTop = top; scrolls.push(top); }
    contains(node) { return node === this || this.children.some(child => child.contains(node)); }
    remove() { if (this.parentElement) this.parentElement.children = this.parentElement.children.filter(n => n !== this); }
    showModal() { this.open = true; } close() { this.open = false; } reportValidity() { return true; }
  }
  const html = fs.readFileSync(path.join(__dirname, '../../src/ui/index.html'), 'utf8');
  for (const match of html.matchAll(/<([a-z][a-z0-9]*)\b[^>]*\bid="([^"]+)"[^>]*>/g)) { const n = new Node(match[1]); n.id = match[2]; nodes.set(n.id, n); }
  const surfaces = ['sidebar', 'main', 'transport', 'titlebar'].map(name => new Node(name));
  const document = { body: new Node('body'), events: {}, getElementById: id => nodes.get(id), createElement: tag => new Node(tag), createDocumentFragment: () => new Node(), querySelectorAll: selector => {
    if (selector === '.sidebar, main, .transport, .titlebar') return surfaces;
    const all = [...nodes.values()].flatMap(n => [n, ...n.querySelectorAll('*')]);
    if (selector === '[data-saved-title]') return all.filter(n => Object.hasOwn(n.dataset, 'savedTitle'));
    if (selector === '.sidebar [title], main [title], .transport [title]') return all.filter(n => n.title);
    return [];
  }, addEventListener(name, fn) { this.events[name] = fn; } };
  const api = { resolveURL: async value => { const video = require('../../src/core/bilibili/urls.cjs').ParseBilibili(value); return { kind: 'video', video: { ...video, title: '' }, sources: [] }; }, state: async () => ({ state: store.Snapshot(), current: null, playback: null, statuses: {}, foreground: true, accounts: { bilibili: { loggedIn: true } }, version: '0.4.6', platform: 'win32' }),
    entryThumbnail: async () => null, preferSaved: async value => ({ preferSaved: value }), accounts: async () => ({ bilibili: { loggedIn: true } }), onEvent: cb => emit = cb, bounds: value => bounds.push(value), action: async value => store.Apply(value),
    prepareAdd: value => { calls.push(value); return review.Prepare(value); }, commitAdd: (id, selected) => review.Commit(id, selected), cancelAdd: async id => review.Cancel(id) };
  const context = { document, window: { addEventListener: (name, fn) => windowEvents[name] = fn, favecusApp: api, FavecusQueueFollow: { QueueFollower }, FavecusListArtwork: { ListArtwork }, FavecusTransport: require('../../src/ui/transport-model.js') },
    Date: class extends Date { static now() { return now; } }, requestAnimationFrame: fn => frames.push(fn), IntersectionObserver: class { constructor(callback, options) { this.callback = callback; this.options = options; this.items = new Set(); if (options.threshold === 0 && options.root === nodes.get('entries')) artworkObserver = this; if (options.threshold === 0 && options.root === nodes.get('home')) { if (homeObserver) searchObserver = this; else homeObserver = this; } } observe(item) { this.items.add(item); } unobserve(item) { this.items.delete(item); } disconnect() { this.items.clear(); } }, ResizeObserver: class { constructor() {} observe() {} }, setTimeout: (fn, ms) => { const id = ++timerId; timers.set(id, { fn, at: now + ms }); return id; }, clearTimeout: id => timers.delete(id), console: { error: e => errors.push(e) } };
  vm.createContext(context);
  for (const file of ['library-tree.js', 'home-view.js', 'library-search.js', 'tree-view.js', 'parent-picker.js', 'playlist-reader.js', 'keybindings.js', 'queue-drag.js']) vm.runInContext(fs.readFileSync(path.join(__dirname, '../../src/ui', file), 'utf8').replace('})(globalThis)', '})(window)'), context);
  for (const script of appScripts()) vm.runInContext(script, context); await new Promise(setImmediate);
  const flush = () => { while (frames.length) frames.shift()(); };
  flush(); assert.equal(errors.length, 0);
  return { store, id, api, artworkObserver, homeObserver, searchObserver, nodes, scrolls, bounds, calls, html, document, surfaces, windowEvent: name => windowEvents[name]?.(), flush, run: code => vm.runInContext(code, context), emit: (type, value) => emit({ type, value }), advance: ms => now += ms,
    play(index) { const entry = store.Playlist(id).entries[index]; emit({ type: 'current', value: { source: entry.type, playlistId: id, entryId: entry.id, entry } }); }, node: id => nodes.get(id), submit: () => vm.runInContext('PerformModal(submitModal, true)', context), tick(ms) { now += ms; for (const [id, timer] of [...timers]) if (timer.at <= now) { timers.delete(id); timer.fn(); } } };
}
function SingleDownloadAPI(h) {
  const started = [], estimates = [], value = { id: 'single-estimate', total: 1, skipped: 0, unknown: 0, fileBytes: 1048576, requiredBytes: 2097152, secondsMin: 1, secondsMax: 10 };
  h.api.downloads = async () => ({}); h.api.cancelDownloadEstimate = async () => {};
  h.api.estimateDownload = async input => { estimates.push({ ...input }); return value; };
  h.api.downloadPlaylist = async input => { started.push({ ...input }); return { job: { ...input, playlistName: '曲の保存先', status: 'running', total: 1, finished: 0, completed: 0, skipped: 0, failed: 0 } }; };
  return { started, estimates, value };
}
function SearchHomeFor(h, query) { h.node('home-query').value = query; h.node('home-query').events.input({ isComposing: false }); }
test('067 home search includes excluded descendants and plays the exact membership before opening its list', async t => {
  const h = await Harness(t), s = h.store, ids = ParentTree(h), original = s.Playlist(h.id).entries[0];
  s.Apply({ type: 'title', playlistId: h.id, entryId: original.id, title: '目標曲' });
  s.Apply({ type: 'add', playlistId: ids.b, urls: original.url, title: '目標曲' }); s.Apply({ type: 'playlist-properties', playlistId: ids.parent, includeInAll: false });
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot()); h.node('all-lists').onclick(); SearchHomeFor(h, '目標曲');
  const rows = h.node('home').querySelectorAll('.home-result'); assert.equal(rows.length, 2);
  assert.deepEqual(rows.map(n => n.dataset.ownerId), [h.id, ids.b]); assert.match(rows[1].querySelector('.home-result-path').textContent, /EroGameSongs ＞ ケロQ・枕 ＞ サクラノ刻$/);
  const before = s.Snapshot(), entry = s.Playlist(ids.b).entries[0]; let played;
  h.api.play = async (...args) => { played = args; TransportTrack(h, ids.b, entry.id); };
  await rows[1].querySelector('.play-button').events.click(); assert.deepEqual(played, [ids.b, entry.id]); assert.deepEqual(s.Snapshot(), before);
  assert.equal(h.run('allListsView'), true); assert.match(h.node('now-artist').textContent, /サクラノ刻/);
  await rows[1].querySelector('.home-result-open').events.click(); assert.equal(s.data.activePlaylistId, ids.b); assert.equal(h.run('allListsView'), false);
  assert.equal(h.node('home-search').classList.contains('hidden'), true); assert.deepEqual(played, [ids.b, entry.id]);
});
test('067 search results share live saved badges by exact part and preserve local file states', async t => {
  const h = await Harness(t), s = h.store, p = s.Playlist(h.id), first = p.entries[0]; first.title = '検索用';
  s.Apply({ type: 'add', playlistId: h.id, urls: first.url + '?p=2', title: '検索用' });
  const second = p.entries.at(-1); p.entries.push({ ...first, id: 'search-local', type: 'local', title: '検索用ローカル', fileName: 'missing.mp3', missing: true }); h.emit('state', s.Snapshot());
  h.node('all-lists').onclick(); SearchHomeFor(h, '検索用'); const rows = h.node('home').querySelectorAll('.home-result'); assert.equal(rows.length, 3);
  h.emit('downloads', { available: [{ url: first.url, kind: 'video' }, { url: second.url, kind: 'audio' }] });
  assert.deepEqual(rows.map(r => r.querySelector('.entry-type').textContent), ['DL済み', '音声DL済み', 'ファイルなし']);
  h.emit('downloads', { available: [{ url: first.url, kind: 'audio' }, { url: first.url, kind: 'video' }] });
  assert.equal(rows[0].querySelector('.entry-type').dataset.savedKind, 'both'); assert.equal(rows[1].querySelector('.entry-type').textContent, 'オンライン');
  assert.equal(h.node('home-query').value, '検索用'); assert.equal(h.node('home').querySelectorAll('.home-result')[0], rows[0]);
});
test('067 clearing search restores the home branch, page, scroll and existing tree expansion sets', async t => {
  const h = await Harness(t), s = h.store, template = s.Playlist(h.id);
  for (let n = 0; n < 26; n++) s.data.playlists.push({ ...template, id: `child-${n}`, name: `子${n}`, childIds: [], entries: [] });
  template.childIds = s.data.playlists.slice(1).map(p => p.id); s.data.rootPlaylistIds = [h.id]; h.emit('state', s.Snapshot()); h.node('all-lists').onclick();
  await h.node('home').querySelector('.home-children').events.click(); await h.node('home').querySelector('.home-pager').children.at(-1).events.click();
  h.run(`expandedLists.add('${h.id}'); expandedEntryLists.add('retained/path')`); const box = h.node('home'); box.scrollTop = 123;
  SearchHomeFor(h, '曲1'); assert.equal(box.querySelectorAll('.home-card').length, 0); assert.equal(box.scrollTop, 0);
  h.node('home-search-clear').onclick(); assert.equal(box.querySelectorAll('.home-card').length, 2); assert.equal(box.scrollTop, 123);
  assert.equal(h.run('homePage'), 1); assert.deepEqual(Array.from(h.run('homePath')), [h.id]); assert.deepEqual(Array.from(h.run('expandedEntryLists')), ['retained/path']); assert.equal(h.run('expandedLists.has(state.activePlaylistId)'), true);
  assert.equal(h.document.activeElement, h.node('home-query')); assert.equal(h.node('home-search-clear').disabled, true);
});
test('067 search pages are bounded and index refreshes after title changes and deletion without interpreting HTML', async t => {
  const h = await Harness(t), s = h.store, p = s.Playlist(h.id);
  p.entries = Array.from({ length: 105 }, (_, n) => ({ ...p.entries[0], id: `search-${n}`, title: '目標' + n })); h.emit('state', s.Snapshot()); h.node('all-lists').onclick(); SearchHomeFor(h, '目標');
  const box = h.node('home'); assert.equal(box.querySelectorAll('.home-result').length, 50); const index = h.run('homeSearchIndex');
  await box.querySelector('.home-pager').children.at(-1).events.click(); await box.querySelector('.home-pager').children.at(-1).events.click();
  assert.equal(box.querySelectorAll('.home-result').length, 5); assert.equal(h.run('homeSearchIndex'), index);
  p.entries[0].title = '<img src=x>目標'; p.entries = p.entries.slice(0, 1); h.emit('state', s.Snapshot());
  assert.equal(h.run('homeSearchPage'), 0); assert.equal(box.querySelectorAll('.home-result').length, 1); assert.notEqual(h.run('homeSearchIndex'), index);
  assert.equal(box.querySelector('.home-result-info').children[0].children.length, 0); assert.equal(box.querySelector('.home-result-info').children[0].textContent, '<img src=x>目標');
  SearchHomeFor(h, '見つからない'); assert.equal(box.querySelectorAll('.home-result').length, 0); assert.match(box.querySelector('.home-empty').textContent, /一致する登録曲がありません/);
});
test('067 search thumbnails request only visible rows and stop in the background, behind a modal and after clearing', async t => {
  const h = await Harness(t), requests = []; let resolve;
  h.api.entryThumbnail = (...args) => { requests.push(args); return new Promise(done => resolve = done); };
  h.node('all-lists').onclick(); SearchHomeFor(h, '曲1'); const row = h.node('home').querySelector('.home-result'), image = row.querySelector('img');
  assert.equal(requests.length, 0); h.emit('foreground', false); h.searchObserver.callback([{ target: image, isIntersecting: true }]); await new Promise(setImmediate); assert.equal(requests.length, 0);
  h.emit('foreground', true); await new Promise(setImmediate); assert.deepEqual(requests[0], [h.id, h.store.Playlist(h.id).entries[0].id, '*']);
  h.node('home-search-clear').onclick(); resolve('data:image/png;base64,aWNvbg=='); await new Promise(setImmediate); assert.equal(image.src, 'music.png');
  SearchHomeFor(h, '曲1'); const next = h.node('home').querySelector('.home-result').querySelector('img'); h.run('AddURL()');
  h.searchObserver.callback([{ target: next, isIntersecting: true }]); await new Promise(setImmediate); assert.equal(requests.length, 1);
  h.run('CloseModal()'); await new Promise(setImmediate); assert.equal(requests.length, 2);
});
test('067 home cards request the first track thumbnail of their list or its descendants only while visible; empty lists keep the music icon', async t => {
  const h = await Harness(t), s = h.store, ids = ParentTree(h), requests = [];
  s.Apply({ type: 'create', name: '子の曲だけ', parentId: ids.other }); const child = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: child, urls: 'https://www.bilibili.com/video/BV1xx411c7mD', title: '子の曲' }); const childEntry = s.Playlist(child).entries[0];
  s.Apply({ type: 'create', name: '空のリスト' }); const empty = s.data.activePlaylistId; s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  h.api.entryThumbnail = async (...args) => { requests.push(args); return 'data:image/png;base64,aWNvbg=='; };
  h.node('all-lists').onclick();
  const cardOf = id => h.node('home').querySelectorAll('.home-card').find(n => n.dataset.playlistId === id), imageOf = id => cardOf(id).querySelector('img');
  for (const id of [h.id, ids.other, empty]) assert.equal(imageOf(id).src, 'music.png');
  assert.equal(requests.length, 0, '見えるまで取得しない');
  h.homeObserver.callback([{ target: imageOf(h.id), isIntersecting: true }, { target: imageOf(ids.other), isIntersecting: true }, { target: imageOf(empty), isIntersecting: true }]);
  for (let i = 0; i < 4; i++) await new Promise(setImmediate);
  assert.deepEqual(requests.map(r => r.join('|')).sort(), [[h.id, s.Playlist(h.id).entries[0].id, '*', 'cover'], [child, childEntry.id, '*', 'cover']].map(r => r.join('|')).sort(), '所属リストのID・範囲*・大きい正方形(cover)で、先頭曲（自身の先頭、なければ子孫）だけを取得');
  assert.ok(imageOf(h.id).src.startsWith('data:image/png')); assert.equal(imageOf(empty).src, 'music.png', '曲のないリストは音楽アイコンのまま');
  assert.equal(cardOf(empty).querySelector('.home-card-play').hidden, true, '曲のないリストには再生ボタンを出さない');
});
test('067 search defers composition, reports playback failure and keeps the query and result visible', async t => {
  const h = await Harness(t); h.node('all-lists').onclick(); h.node('home-query').value = '曲1'; h.node('home-query').events.input({ isComposing: true });
  assert.equal(h.node('home').querySelectorAll('.home-result').length, 0); h.node('home-query').events.compositionend();
  assert.equal(h.node('home').querySelectorAll('.home-result').length, 4); h.api.play = async () => { throw Error('再生できません'); };
  await h.node('home').querySelector('.play-button').events.click(); assert.equal(h.run('allListsView'), true); assert.equal(h.node('home-query').value, '曲1'); assert.match(h.node('toast').textContent, /再生できません/);
});
function EditEntry(h, playlistId = h.id, index = 0) { h.run(`EntryMenu(${JSON.stringify({ ...h.store.Playlist(playlistId).entries[index], playlistId })})`); }
test('067 single download targets the edited child and part, preserves drafts on back and start, and saves a title only on submit', async t => {
  const h = await Harness(t), s = h.store, api = SingleDownloadAPI(h);
  s.Apply({ type: 'create', name: '子', parentId: h.id }); const child = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: child, urls: 'av999\nhttps://www.bilibili.com/video/av999/?p=2' });
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  const entry = s.Playlist(child).entries[1], before = s.Snapshot(); EditEntry(h, child, 1);
  h.node('entry-title-input').value = '編集中の名前'; h.node('entry-download-button').onclick(); await new Promise(setImmediate);
  assert.equal(h.node('modal-title').textContent, 'この動画のみをダウンロード'); assert.match(h.node('download-entry-meta').textContent, /av999 \/ パート 2/);
  assert.equal(h.node('download-list-picker'), undefined); assert.equal(h.node('download-children'), undefined);
  assert.equal(api.estimates[0].playlistId, child); assert.equal(api.estimates[0].entryId, entry.id); assert.equal(api.estimates[0].entryURL, entry.url); assert.equal(api.estimates[0].includeChildren, false);
  await h.node('modal-back').onclick(); assert.equal(h.node('entry-title-input').value, '編集中の名前'); assert.deepEqual(s.Snapshot(), before);
  h.node('entry-download-button').onclick(); await new Promise(setImmediate);
  h.node('download-kind').value = 'audio'; h.node('download-kind').onchange(); await new Promise(setImmediate); assert.equal(h.node('download-height').disabled, true);
  await h.node('download-start').onclick(); assert.equal(api.started.length, 1); assert.equal(api.started[0].entryId, entry.id); assert.equal(api.started[0].kind, 'audio');
  assert.equal(h.node('modal-title').textContent, '動画の編集'); assert.equal(h.node('entry-title-input').value, '編集中の名前'); assert.deepEqual(s.Snapshot(), before);
  assert.equal(h.node('download-mini').classList.contains('hidden'), false); await h.submit(); assert.equal(s.Entry(child, entry.id).title, '編集中の名前'); assert.equal(s.Playlist(child).entries[0].title, before.playlists.find(p => p.id === child).entries[0].title);
});
test('067 local editing has no download action and saved badges follow the exact part', async t => {
  const h = await Harness(t); SingleDownloadAPI(h); const entry = h.store.Playlist(h.id).entries[0];
  h.emit('downloads', { available: [{ url: entry.url + '?p=2', kind: 'video' }] }); EditEntry(h); assert.equal(h.node('entry-download-state').textContent, 'オンライン');
  h.emit('downloads', { available: [{ url: entry.url, kind: 'audio' }] }); assert.equal(h.node('entry-download-state').textContent, '音声DL済み');
  h.node('entry-download-button').onclick(); await new Promise(setImmediate); assert.equal(h.node('download-entry-saved').textContent, '音声DL済み');
  h.emit('downloads', { available: [{ url: entry.url, kind: 'video' }] }); assert.equal(h.node('download-entry-saved').textContent, 'DL済み');
  const local = { ...entry, type: 'local', fileName: 'music.mp3' }; h.store.Playlist(h.id).entries[0] = local; h.emit('state', h.store.Snapshot()); EditEntry(h);
  assert.equal(h.node('entry-download-button'), undefined); assert.equal(h.node('entry-download-state'), undefined);
});
test('067 stale single targets disable start and late estimates cannot reach another editor', async t => {
  const h = await Harness(t), api = SingleDownloadAPI(h), pending = []; let cancelled = 0;
  h.api.cancelDownloadEstimate = async () => cancelled++; h.api.estimateDownload = () => new Promise(resolve => pending.push(resolve));
  EditEntry(h); h.node('entry-download-button').onclick(); await new Promise(setImmediate); assert.equal(h.node('download-start').disabled, false);
  const entry = h.store.Playlist(h.id).entries[0]; h.store.Apply({ type: 'remove', playlistId: h.id, entryId: entry.id }); h.emit('state', h.store.Snapshot());
  assert.equal(h.node('download-start').disabled, true); assert.match(h.node('download-count').textContent, /移動・削除/);
  pending[0]({ ...api.value, id: 'removed' }); await new Promise(setImmediate); assert.equal(h.run('downloadEstimate'), null);
  await h.node('download-start').onclick(); assert.equal(api.started.length, 0); await h.node('modal-back').onclick(); assert.equal(h.node('modal').open, false);
  EditEntry(h); h.node('entry-download-button').onclick(); await new Promise(setImmediate); h.run('CloseModal()'); EditEntry(h);
  pending[1]({ ...api.value, id: 'closed' }); await new Promise(setImmediate); assert.equal(h.run('downloadEstimate'), null); assert.equal(h.node('modal-title').textContent, '動画の編集'); assert.equal(cancelled, 2);
});
test('067 a single start resists double clicks, reports rejection, and can retry without committing the draft', async t => {
  const h = await Harness(t); SingleDownloadAPI(h); let reject, starts = 0;
  h.api.downloadPlaylist = () => { starts++; return new Promise((_resolve, fail) => reject = fail); };
  EditEntry(h); h.node('entry-title-input').value = '未確定'; h.node('entry-download-button').onclick(); await new Promise(setImmediate);
  const start = h.node('download-start').onclick(); await h.node('download-start').onclick(); assert.equal(starts, 1); assert.equal(h.node('download-start').disabled, true);
  reject(new Error('保存先に書き込めません。')); await start; assert.equal(h.node('download-start').disabled, false); assert.match(h.node('toast').textContent, /保存先に書き込めません/);
  assert.notEqual(h.store.Playlist(h.id).entries[0].title, '未確定');
  h.api.downloadPlaylist = async input => { starts++; return { job: { ...input, playlistName: '再試行', status: 'running', total: 1, finished: 0 } }; };
  await h.node('download-start').onclick(); assert.equal(starts, 2); assert.equal(h.node('modal-title').textContent, '動画の編集'); assert.equal(h.node('entry-title-input').value, '未確定'); assert.notEqual(h.store.Playlist(h.id).entries[0].title, '未確定');
});
test('067 another running single job blocks start and does not supply an estimate for this part', async t => {
  const h = await Harness(t), api = SingleDownloadAPI(h), entry = h.store.Playlist(h.id).entries[1];
  h.emit('downloads', { job: { playlistId: h.id, entryId: entry.id, kind: 'video', height: 720, playlistName: '別の曲', status: 'running', total: 1, finished: 0, estimate: { ...api.value, fileBytes: 999999999 } } });
  EditEntry(h); h.node('entry-download-button').onclick(); await new Promise(setImmediate);
  assert.equal(h.node('download-start').disabled, true); assert.match(h.node('download-estimate').textContent, /別の保存処理/); assert.equal(api.estimates.length, 0);
  h.emit('downloads', { job: { status: 'completed', total: 1, finished: 1 } }); await new Promise(setImmediate); assert.equal(h.node('download-start').disabled, false); assert.equal(api.estimates.length, 1);
});
test('normal playback follows each new row to the top without reordering and does not follow in the background', async t => {
  const h = await Harness(t), order = h.store.Playlist(h.id).entries.map(e => e.id); h.play(1); h.flush(); assert.equal(h.node('entries').scrollTop, 60);
  h.play(11); h.flush(); assert.equal(h.node('entries').scrollTop, 660); assert.equal(h.node('entries').querySelector('.queue-tail').style.height, '240px');
  h.emit('foreground', false); h.play(3); h.flush(); assert.equal(h.node('entries').scrollTop, 660);
  h.emit('foreground', true); h.flush(); assert.equal(h.node('entries').scrollTop, 180); assert.deepEqual(h.store.Playlist(h.id).entries.map(e => e.id), order);
});
test('manual scrolling, dragging, modals and a late input cancel automatic movement without resetting the existing offset', async t => {
  const h = await Harness(t), list = h.node('entries'); h.play(2); h.flush(); list.scrollTop = 123;
  list.events.wheel(); h.play(5); h.flush(); assert.equal(list.scrollTop, 123);
  h.advance(1600); h.play(6); list.events.wheel(); h.flush(); assert.equal(list.scrollTop, 123);
  h.advance(1600); list.events.pointerdown({ clientX: 596, pointerType: 'mouse' }); h.advance(3000); h.play(7); h.flush(); assert.equal(list.scrollTop, 123);
  h.document.events.pointerup(); h.advance(1600); h.run('dragged = { playlistId: state.activePlaylistId };'); h.play(8); h.flush(); assert.equal(list.scrollTop, 123);
  h.run('dragged = null; AddURL();'); h.play(9); h.flush(); assert.equal(list.scrollTop, 123); h.run('CloseModal()');
  h.play(4); h.flush(); assert.equal(list.scrollTop, 240);
  list.scrollTop = 97; h.emit('state', h.store.Snapshot()); h.flush(); assert.equal(list.scrollTop, 97);
});
test('filtering retains the query, and the next-track overlay reflects the queue supplied by the main process', async t => {
  const h = await Harness(t); h.node('filter').value = '曲1'; h.node('filter').events.input(); h.advance(1600); h.play(4); h.flush(); assert.equal(h.scrolls.length, 0); assert.equal(h.node('filter').value, '曲1');
  h.emit('queue', { playlistId: h.id, name: 'お気に入り', shuffle: true, repeat: 'all', next: { id: 'x', index: 9, title: '次の曲名' } });
  assert.equal(h.node('up-next').classList.contains('hidden'), false); assert.equal(h.node('up-next-title').textContent, '09　次の曲名');
  h.emit('queue', { shuffle: true, repeat: 'off', next: null }); assert.match(h.node('up-next-title').textContent, /終了/);
  h.emit('queue', { shuffle: false }); assert.equal(h.node('up-next').classList.contains('hidden'), false);
});
test('browser additions prefill the existing URL dialog and preserve destination and duplicate review behavior', async t => {
  const h = await Harness(t); const draft = { url: 'https://www.bilibili.com/video/av100/?p=2', title: '<b>別パート</b>' };
  h.emit('add-url', draft); assert.equal(h.node('url-input').value, draft.url); assert.equal(h.node('url-title').value, draft.title);
  const selected = h.node('modal-body').children.at(-1).querySelectorAll('input:checked'); assert.equal(selected.length, 1); assert.equal(selected[0].value, h.id);
  await h.node('url-load').onclick(); await h.submit(); assert.equal(h.store.Playlist(h.id).entries.at(-1).part, 2); assert.equal(h.node('modal').open, false);
  h.emit('add-url', draft); await h.node('url-load').onclick(); await h.submit(); assert.equal(h.node('modal-title').textContent, '重複の可能性がある曲');
  assert.equal(h.node('duplicate-list').querySelectorAll('input:checked').length, 0); h.run('CloseModal()'); assert.equal(h.store.Playlist(h.id).entries.length, 13);
});
test('search requires login and the four integrated add buttons keep the requested left-to-right order', async t => {
  const h = await Harness(t); const actionRow = h.html.match(/<div class="heading-actions">(.*?)<\/div>/s)[1];
  assert.deepEqual([...actionRow.matchAll(/id="([^"]+)"/g)].map(x => x[1]), ['browse-bilibili', 'add-files', 'add-existing', 'add-url']);
  assert.equal(h.node('browse-bilibili').disabled, false); h.emit('accounts', { bilibili: { loggedIn: false } }); assert.equal(h.node('browse-bilibili').disabled, true);
  h.run('Settings()'); assert.ok(h.node('bili-favorites')); assert.equal(h.node('modal-title').textContent, '設定・連携');
});

test('visible row artwork appears after the number without a source badge and does not trigger playback', async t => {
  const h = await Harness(t), list = h.node('entries'); let requests = 0, plays = 0;
  h.api.entryThumbnail = async (playlistId, entryId) => { requests++; assert.equal(playlistId, h.id); assert.equal(entryId, h.store.Playlist(h.id).entries[0].id); return 'data:image/png;base64,aWNvbg=='; };
  h.api.play = async () => plays++;
  const row = list.children[0], cover = row.children[1];
  assert.equal(row.querySelector('.entry-thumb'), undefined); assert.equal(cover.tagName, 'img'); assert.equal(cover.className, 'entry-cover'); assert.equal(row.children[2].className, 'icon-button');
  assert.equal(requests, 0); assert.equal(cover.src, 'music.png'); assert.equal(h.artworkObserver.options.root, list);
  h.artworkObserver.callback([{ target: cover, isIntersecting: true }]); await new Promise(setImmediate);
  assert.equal(requests, 1); assert.equal(cover.src, 'data:image/png;base64,aWNvbg=='); assert.equal(plays, 0);
  await row.children[2].events.click(); assert.equal(plays, 1); assert.equal(list.children[0], row);
  h.artworkObserver.callback([{ target: cover, isIntersecting: false }]); assert.equal(cover.src, 'music.png');
});
test('track changes follow the next frame without rebuilding rows or awaiting a blocked thumbnail request', async t => {
  const h = await Harness(t), list = h.node('entries'), rows = [...list.children], cover = rows[0].children[1];
  h.api.entryThumbnail = () => new Promise(() => {});
  h.artworkObserver.callback([{ target: cover, isIntersecting: true }]); await new Promise(setImmediate);
  h.play(10); assert.equal(list.scrollTop, 0); h.flush(); assert.equal(list.scrollTop, 600);
  assert.deepEqual(list.children, rows); assert.ok(rows[10].classList.contains('current'));
  h.play(1); h.flush(); assert.equal(list.scrollTop, 60); assert.equal(rows[10].classList.contains('current'), false); assert.ok(rows[1].classList.contains('current'));
});
test('focus moving to the video keeps the list interactive and follows the next track without another click', async t => {
  const h = await Harness(t); h.play(1); h.flush();
  h.windowEvent('blur');
  assert.ok(h.surfaces.every(node => !node.inert));
  h.play(8); h.flush(); assert.equal(h.node('entries').scrollTop, 480);
  h.windowEvent('focus'); h.run('AddURL()');
  assert.ok(h.surfaces.every(node => node.inert));
  h.windowEvent('focus'); assert.ok(h.surfaces.every(node => node.inert));
  h.run('CloseModal()'); assert.ok(h.surfaces.every(node => !node.inert));
});
test('an explicit play click follows immediately after manual scrolling while automatic changes still respect manual input', async t => {
  const h = await Harness(t), list = h.node('entries');
  list.scrollTop = 123; list.events.wheel();
  h.play(4); h.flush(); assert.equal(list.scrollTop, 123);
  h.api.play = async (_scope, id) => h.play(h.store.Playlist(h.id).entries.findIndex(e => e.id === id));
  await list.children[7].children[2].events.click(); h.flush();
  assert.equal(list.scrollTop, 420);
  list.events.wheel(); h.play(9); h.flush(); assert.equal(list.scrollTop, 420);
});
test('child playlist arrows expand and collapse in place without playback, selection or queue changes', async t => {
  const h = await Harness(t), s = h.store;
  s.Apply({ type: 'create', name: '子リスト', parentId: h.id }); const child = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: child, urls: 'av501' });
  s.Apply({ type: 'create', name: '孫リスト', parentId: child }); const grandchild = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: grandchild, urls: 'av601' }); s.Apply({ type: 'select', playlistId: h.id });
  h.emit('state', s.Snapshot()); const list = h.node('entries'), card = list.children[0];
  assert.ok(card.classList.contains('playlist-entry')); assert.equal(card.dataset.playlistId, child); assert.equal(list.querySelectorAll('.entry').length, 12);
  assert.deepEqual(s.Entries(h.id).slice(-2).map(e => e.videoId), ['av501', 'av601']);
  const queue = s.Entries(h.id).map(e => e.id); let played = 0; h.api.play = async () => played++;
  assert.equal(card.children[1].getAttribute('aria-expanded'), 'false');
  await card.children[1].events.click();
  assert.equal(list.children[0].children[1].getAttribute('aria-expanded'), 'true'); assert.equal(h.document.activeElement, list.children[0].children[1]);
  assert.equal(list.children[1].dataset.playlistId, grandchild); assert.equal(list.querySelectorAll('.entry').length, 13);
  await list.children[1].children[1].events.click(); assert.equal(list.querySelectorAll('.entry').length, 14);
  const entry = s.Playlist(grandchild).entries[0]; h.advance(1600); h.emit('current', { source: entry.type, playlistId: grandchild, entryId: entry.id, entry }); h.flush();
  assert.equal(list.children[2].dataset.entryId, entry.id); assert.ok(list.children[2].classList.contains('current')); assert.equal(list.scrollTop, 120);
  await list.children[0].children[1].events.click(); assert.equal(list.querySelectorAll('.entry').length, 12); assert.ok(list.children[0].classList.contains('current'));
  assert.equal(played, 0); assert.equal(s.data.activePlaylistId, h.id); assert.equal(h.run('current.entryId'), entry.id); assert.deepEqual(s.Entries(h.id).map(e => e.id), queue);
  await list.children[0].children[0].events.click(); assert.equal(s.data.activePlaylistId, child); assert.equal(h.node('entries').children[0].dataset.playlistId, grandchild);
  assert.equal(h.node('entries').querySelectorAll('.entry').length, 1);
});
test('a lost pointer release during focus transfer does not permanently block automatic scrolling', async t => {
  const h = await Harness(t), list = h.node('entries');
  list.events.pointerdown({ clientX: 596, pointerType: 'mouse' }); h.windowEvent('blur'); h.advance(1600);
  h.play(7); h.flush(); assert.equal(list.scrollTop, 420);
  h.emit('foreground', false); h.play(4); h.flush(); assert.equal(list.scrollTop, 420);
  h.emit('foreground', true); h.flush(); assert.equal(list.scrollTop, 240);
});
test('expanded songs keep their real owner for edits, ordering and parent playback', async t => {
  const h = await Harness(t), s = h.store;
  s.Apply({ type: 'create', name: '子リスト', parentId: h.id }); const child = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: child, urls: 'av501\nav502' }); s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  const ownOrder = s.Playlist(h.id).entries.map(e => e.id), entry = s.Playlist(child).entries[0];
  const list = h.node('entries'); await list.children[0].children[1].events.click();
  let selected; h.api.play = async (...args) => selected = args;
  await list.children[1].children[2].events.click(); assert.deepEqual(selected, [h.id, entry.id]);
  await list.children[1].children.at(-1).events.click(); h.node('entry-title-input').value = '展開中に編集'; await h.submit();
  assert.equal(s.Entry(child, entry.id).title, '展開中に編集'); assert.deepEqual(s.Playlist(h.id).entries.map(e => e.id), ownOrder);
  list.children[1].children[0].events.keydown({ altKey: true, key: 'ArrowDown', preventDefault() {} }); await new Promise(setImmediate);
  assert.equal(s.Playlist(child).entries[1].id, entry.id); assert.deepEqual(s.Playlist(h.id).entries.map(e => e.id), ownOrder);
  h.node('filter').value = '展開中に編集'; h.node('filter').events.input();
  assert.equal(list.children[0].dataset.playlistId, child); assert.equal(list.querySelectorAll('.entry').length, 1);
});
test('all-playlist entry actions retain the existing deduplicated playback queue', async t => {
  const h = await Harness(t), s = h.store, original = s.Playlist(h.id).entries[0];
  s.Apply({ type: 'create', name: '同じ曲を持つリスト' }); const other = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: other, urls: original.url }); h.emit('state', s.Snapshot()); h.node('all-lists').onclick();
  let selected; h.api.play = async (...args) => selected = args;
  await h.run(`PlayEntry(${JSON.stringify({ ...s.Playlist(other).entries[0], playlistId: other })})`);
  assert.deepEqual(selected, ['*', original.id]);
});
test('067 home card opening and playback are separate and native video stays hidden on home', async t => {
  const h = await Harness(t), original = h.store.Snapshot(); let played;
  h.api.play = async id => { played = id; h.play(0); };
  h.node('all-lists').onclick();
  await h.node('home').querySelector('.home-card-play').events.click(); h.flush();
  assert.equal(played, h.id); assert.equal(h.run('allListsView'), true); assert.deepEqual(h.store.Snapshot(), original);
  assert.equal(h.node('workspace').classList.contains('hidden'), true); assert.equal(h.bounds.at(-1).visible, false);
  assert.equal(h.node('now-title').textContent, '曲1');
  await h.node('home').querySelector('.home-card-open').events.click(); h.flush();
  assert.equal(h.run('allListsView'), false); assert.equal(h.node('workspace').classList.contains('hidden'), false); assert.equal(h.bounds.at(-1).visible, true);
  assert.equal(played, h.id); assert.equal(h.node('entries').querySelectorAll('.entry').length, 12);
  h.node('all-lists').onclick(); h.flush(); assert.equal(h.bounds.at(-1).visible, false); assert.equal(h.node('now-title').textContent, '曲1');
});
test('067 the local player quality request opens the single-track save dialog for that entry, and the transport button asks main to enlarge the video', async t => {
  const h = await Harness(t), s = h.store, api = SingleDownloadAPI(h);
  s.Apply({ type: 'add', playlistId: h.id, urls: 'https://www.bilibili.com/video/av999/?p=2' }); h.emit('state', s.Snapshot());
  const entry = s.Playlist(h.id).entries.at(-1), before = s.Snapshot();
  h.emit('change-quality', { playlistId: h.id, entryId: entry.id }); await new Promise(setImmediate);
  assert.equal(h.node('modal-title').textContent, 'この動画のみをダウンロード'); assert.match(h.node('download-entry-meta').textContent, /av999 \/ パート 2/);
  assert.equal(api.estimates[0].entryId, entry.id); assert.deepEqual(s.Snapshot(), before, '要求だけでは保存データを変えない');
  h.emit('change-quality', { playlistId: h.id, entryId: entry.id }); assert.match(h.node('toast').textContent, /閉じると、続けて/, '画面が開いているときは、断らずに、続きを知らせる');
  h.run('CloseModal()'); await new Promise(r => setTimeout(r, 5)); assert.equal(h.node('modal-title').textContent, 'この動画のみをダウンロード', '閉じたあとに、覚えておいた画質の変更の画面が開く');
  h.run('CloseModal()'); await new Promise(r => setTimeout(r, 5)); assert.equal(h.node('modal').open, false, '覚えた操作は、1回だけ');
  h.emit('change-quality', { playlistId: 'unknown', entryId: 'unknown' }); await new Promise(setImmediate); assert.equal(h.node('modal').open, false, '存在しない曲では開かない');
  assert.equal(h.node('video-fullscreen'), undefined, 'v0.7.2：下の機能欄の最大化ボタンは削除した（音量バーを、v0.6.7の長さに戻すため）');
});
test('067 home card puts the check, play and a three-dot menu on the cover; excluded lists stay marked and shuffle starts that list', async t => {
  const h = await Harness(t), ids = ParentTree(h); let shuffled, played;
  h.api.shufflePlay = async id => { shuffled = id; }; h.api.play = async id => { played = id; };
  h.node('all-lists').onclick();
  const card = h.node('home').querySelector('.home-card'), media = card.querySelector('.home-card-media');
  for (const selector of ['.home-card-open', '.home-card-check', '.home-card-play', '.home-card-more', '.home-card-menu']) assert.ok(media.querySelector(selector), selector);
  assert.equal(card.dataset.playlistId, h.id); assert.equal(card.querySelector('.home-card-title').textContent, 'EroGameSongs');
  assert.ok(card.querySelector('.home-children'), '下の「子リスト N ›」は残す');
  assert.equal(media.querySelector('.home-card-check').classList.contains('is-excluded'), false);
  const menu = media.querySelector('.home-card-menu'), more = media.querySelector('.home-card-more');
  assert.equal(menu.hidden, true); more.events.click(); assert.equal(menu.hidden, false);
  assert.deepEqual(menu.children.map(n => n.textContent), ['再生', 'シャッフル再生', '子リストを見る']);
  more.events.click(); assert.equal(menu.hidden, true, '三点を押し直すと閉じる');
  more.events.click(); await menu.children[0].events.click(); assert.equal(played, h.id); assert.equal(menu.hidden, true);
  more.events.click(); await menu.children[1].events.click(); assert.equal(shuffled, h.id); assert.equal(menu.hidden, true);
  more.events.click(); menu.children[2].events.click(); assert.deepEqual([...h.run('homePath')], [h.id], '子リストを見る');
  h.node('home').querySelector('.home-path').children[0].events.click();
  const check = h.node('home').querySelector('.home-card-check').children[0]; check.checked = false; await check.onchange();
  assert.equal(h.store.Playlist(h.id).includeInAll, false); assert.equal(h.node('home').querySelector('.home-card-check').classList.contains('is-excluded'), true, '外した状態はhoverなしでも見える');
  // メニューはEscと、メニュー外のpointerdownで閉じる（実DOMでは document のリスナー。モデルには無いため登録済みのハンドラーを直接呼ぶ）
  const home = h.node('home'), box = home.querySelector('.home-card-media'), button = box.querySelector('.home-card-more'), popup = box.querySelector('.home-card-menu');
  button.events.click(); assert.equal(popup.hidden, false); home.__homeMenuKey({ key: 'Escape', preventDefault() {} }); assert.equal(popup.hidden, true, 'Escで閉じる');
  button.events.click(); home.__homeMenuClose({ target: popup.children[0] }); assert.equal(popup.hidden, false, 'メニュー内のクリックでは閉じない');
  home.__homeMenuClose({ target: {} }); assert.equal(popup.hidden, true, '外側のクリックで閉じる');
  const other = home.querySelectorAll('.home-card-more').find(n => n !== button); button.events.click(); other?.events.click(); assert.equal(popup.hidden, true, '同時に開くメニューは1つ');
});
test('067 home renders at most 24 cards, reaches all 999 roots and clamps a removed page', async t => {
  const h = await Harness(t), template = h.store.Playlist(h.id);
  h.store.data.playlists = Array.from({ length: 999 }, (_, n) => ({ ...template, id: `home-${n}`, name: `リスト${n}`, entries: [], childIds: [] }));
  h.store.data.rootPlaylistIds = h.store.data.playlists.map(p => p.id); h.store.data.activePlaylistId = 'home-0';
  h.emit('state', h.store.Snapshot()); h.node('all-lists').onclick();
  const box = h.node('home'), visited = [];
  for (let n = 0; n < 42; n++) {
    const cards = box.querySelectorAll('.home-card'); assert.ok(cards.length <= 24); assert.equal(box.querySelectorAll('img').length, cards.length);
    visited.push(...cards.map(p => p.dataset.playlistId));
    const next = box.querySelector('.home-pager').children.at(-1); assert.equal(next.disabled, n === 41);
    if (n < 41) await next.events.click();
  }
  assert.deepEqual(visited, h.store.data.rootPlaylistIds); assert.equal(h.node('entries').children.length, 0);
  h.store.data.playlists = h.store.data.playlists.slice(0, 2); h.store.data.rootPlaylistIds = ['home-0', 'home-1']; h.emit('state', h.store.Snapshot());
  assert.equal(h.run('homePage'), 0); assert.equal(box.querySelectorAll('.home-card').length, 2);
  h.store.data.playlists = Array.from({ length: 999 }, (_, n) => ({ ...template, id: `home-${n}`, name: `階層${n}`, entries: [], childIds: n < 998 ? [`home-${n + 1}`] : [] }));
  h.store.data.rootPlaylistIds = ['home-0']; h.emit('state', h.store.Snapshot());
  h.run('homePath = state.playlists.map(p => p.id); RenderHome()');
  assert.equal(box.querySelector('.home-path').querySelectorAll('button').length, 4); assert.equal(box.querySelectorAll('.home-card').length, 0);
});
test('067 home shared paths and breadcrumbs survive rename, restore after moving away and recover from a moved branch', async t => {
  const h = await Harness(t), s = h.store, ids = ParentTree(h);
  s.Apply({ type: 'playlist-attach', playlistId: ids.other, ids: [ids.parent], removeOriginal: false }); h.emit('state', s.Snapshot()); h.node('all-lists').onclick();
  const box = h.node('home'); await box.querySelectorAll('.home-children').at(-1).events.click();
  await box.querySelector('.home-children').events.click();
  assert.deepEqual(Array.from(h.run('homePath')), [ids.other, ids.parent]);
  s.Apply({ type: 'rename', playlistId: ids.parent, name: '<b>共有の親</b>' }); h.emit('state', s.Snapshot());
  assert.equal(box.querySelector('h1').textContent, '<b>共有の親</b>'); assert.equal(box.querySelector('h1').children.length, 0);
  await box.querySelector('.home-path').children[2].events.click(); assert.deepEqual(Array.from(h.run('homePath')), [ids.other]);
  s.Apply({ type: 'playlist-move', playlistId: ids.parent, parentId: h.id }); h.emit('state', s.Snapshot());
  assert.equal(box.querySelectorAll('.home-card').length, 0); assert.match(box.querySelector('.home-empty').textContent, /子プレイリストはありません/);
});
test('067 home failures retain the visible page and restore eligibility from confirmed state', async t => {
  const h = await Harness(t); h.node('all-lists').onclick(); const before = h.store.Snapshot();
  h.api.action = async () => { throw Error('保存できません'); };
  await h.node('home').querySelector('.home-card-open').events.click();
  assert.equal(h.run('allListsView'), true); assert.match(h.node('toast').textContent, /保存できません/); assert.equal(h.node('toast').parentElement.id, 'home-notice');
  const check = h.node('home').querySelector('input'); check.checked = false; await check.onchange();
  assert.equal(h.node('home').querySelector('input').checked, true); assert.deepEqual(h.store.Snapshot(), before);
});
test('067 transfer retains the disabled source and lets its children expand and be selected, while export actions use explicit modes without a password', async t => {
  const h = await Harness(t), s = h.store;
  s.Apply({ type: 'create', name: '移動先', parentId: h.id }); const child = s.data.activePlaylistId; s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  h.run('TransferEntry(List().id, List().entries[0])');
  const choices = h.node('modal-body').querySelector('.destination-choices'), row = choices.children[0];
  assert.equal(row.querySelector('input').value, h.id); assert.equal(row.querySelector('input').disabled, true); assert.equal(row.querySelector('.tree-name').disabled, true);
  assert.equal(row.querySelector('.tree-expand').disabled, false); row.querySelector('.tree-expand').onclick();
  const inputs = choices.querySelectorAll('input'); assert.deepEqual(inputs.map(n => n.value), [h.id, child]); assert.equal(inputs[1].disabled, false);
  inputs[1].checked = true; inputs[1].onchange(); assert.equal(choices.children[1].querySelector('input').checked, true);
  h.run('Transfer()'); assert.equal(h.node('archive-password'), undefined);
  let exportArgs, importArgs; h.api.exportLibrary = async (...args) => { exportArgs = args; return {}; }; h.api.importLibrary = async (...args) => { importArgs = args; return null; };
  await h.node('export-information').onclick(); assert.deepEqual(JSON.parse(JSON.stringify(exportArgs)), [{ mode: 'information' }]); await h.node('export-media').onclick(); assert.deepEqual(JSON.parse(JSON.stringify(exportArgs)), [{ mode: 'media' }]); await h.node('import-button').onclick(); assert.deepEqual(importArgs, []);
});

test('067 export buttons share a busy guard and report information, media, cancellation and retry results', async t => {
  const h = await Harness(t); let finish, calls = 0; h.api.exportLibrary = () => { calls++; return new Promise(resolve => finish = resolve); }; h.api.importLibrary = async () => assert.fail('import must wait for export'); h.run('Transfer()');
  const pending = h.node('export-information').onclick(); assert.equal(h.node('export-media').disabled, true); assert.equal(h.node('import-button').disabled, true);
  await h.node('export-media').onclick(); await h.node('import-button').onclick(); assert.equal(calls, 1);
  finish({ file: 'information.json', mode: 'information', omitted: 2 }); await pending; assert.match(h.node('share-status').textContent, /情報をJSON/); assert.match(h.node('share-status').textContent, /2件は含めていません/); assert.equal(h.node('export-media').disabled, false);
  h.api.exportLibrary = async () => null; await h.node('export-media').onclick(); assert.match(h.node('share-status').textContent, /キャンセル/);
  h.api.exportLibrary = async () => { throw new Error('書き込めません'); }; await h.node('export-media').onclick(); assert.match(h.node('share-status').textContent, /書き込めません/); assert.equal(h.node('export-information').disabled, false);
  h.api.exportLibrary = async () => ({ file: 'media.zip', downloaded: 3, missing: 1 }); await h.node('export-media').onclick(); assert.match(h.node('share-status').textContent, /動画・音声 3件/); assert.match(h.node('share-status').textContent, /ファイル：1件/);
});
test('067 late export responses cannot change another modal and closed import plans are cancelled', async t => {
  const h = await Harness(t); let finishExport, finishImport; const cancelled = []; h.api.exportLibrary = () => new Promise(resolve => finishExport = resolve); h.api.importLibrary = () => new Promise(resolve => finishImport = resolve); h.api.cancelImport = async id => cancelled.push(id);
  h.run('Transfer()'); const output = h.node('export-information').onclick(); h.run('Transfer()'); const status = h.node('share-status'); status.textContent = '新しい画面'; finishExport({ file: 'late.json' }); await output;
  assert.equal(h.node('share-status').textContent, '新しい画面'); assert.equal(h.node('export-media').disabled, false);
  const input = h.node('import-button').onclick(); h.run('NewList()'); finishImport({ id: 'closed' }); await input; assert.deepEqual(cancelled, ['closed']); assert.equal(h.node('modal-title').textContent, '新しいプレイリスト');
});
test('067 both sharing modes are described during import and information-only local tracks are explained after commit', async t => {
  const h = await Harness(t), plan = { id: 'p', mode: 'information', rootPlaylistIds: ['a'], playlists: [{ id: 'a', name: '親', count: 0, childIds: ['b'] }, { id: 'b', name: '子', count: 1, childIds: [] }] };
  h.api.cancelImport = async () => {}; h.api.commitImport = async () => ({ state: h.store.Snapshot(), imported: 2, ancestors: 1, omitted: 1 });
  h.run(`ImportSelection(${JSON.stringify(plan)})`); assert.match(h.node('archive-content-summary').textContent, /情報のみ/); assert.match(h.node('archive-content-summary').textContent, /登録情報のみ/);
  h.node('archive-search').value = '子'; h.node('archive-search').oninput(); const child = h.node('archive-lists').querySelectorAll('input').find(n => n.value === 'b'); child.checked = true; child.onchange(); await h.submit(); assert.match(h.node('toast').textContent, /ローカル曲 1件は登録情報のみ/);
  h.run(`ImportSelection(${JSON.stringify({ ...plan, mode: 'media' })})`); assert.match(h.node('archive-content-summary').textContent, /DLデータ付き/); assert.match(h.node('archive-content-summary').textContent, /復元/);
});
test('067 parent search reaches the last of 999 nested playlists and a rejected 1000th creation keeps the dialog and data', async t => {
  const h = await Harness(t), s = h.store, first = s.Playlist(h.id), ids = Array.from({ length: 998 }, () => require('node:crypto').randomUUID());
  first.childIds = [ids[0]]; s.data.playlists = [first, ...ids.map((id, index) => ({ ...first, id, name: index === 997 ? '最後の親' : `親${index + 2}`, entries: [], childIds: index < 997 ? [ids[index + 1]] : [] }))]; s.Save(); h.emit('state', s.Snapshot()); const before = s.Snapshot();
  h.run('NewList()'); const picker = h.node('new-parent'), search = picker.querySelector('.parent-search'); search.value = '最後の親'; search.oninput();
  const choices = picker.querySelector('.parent-choices'); assert.equal(choices.children.length, 999); choices.children.at(-1).querySelector('.parent-name').onclick(); assert.match(picker.querySelector('.parent-selection').textContent, /最後の親$/);
  h.node('name-input').value = '1000個目'; await h.submit(); assert.equal(h.node('modal').open, true); assert.match(h.node('toast').textContent, /999個/); assert.deepEqual(s.Snapshot(), before);
});
function TransportTrack(h, playlistId, entryId, { scope = playlistId, offline = null, paused = false } = {}) {
  const entry = h.store.Entry(playlistId, entryId), source = offline ? 'local' : entry.type;
  h.emit('current', { source, playlistId, entryId, entry, queuePlaylistId: scope, offline });
  h.emit('playback', { source, title: entry.title || entry.videoId, artist: 'アーティスト', position: 12, duration: 180, paused });
}
test('067 transport follows the playing owner through shared parents, browsing, renaming and moves without starting playback', async t => {
  const h = await Harness(t), ids = ParentTree(h), s = h.store;
  s.Apply({ type: 'add', playlistId: ids.b, urls: 'https://www.bilibili.com/video/av999/?p=2' }); s.Apply({ type: 'add', playlistId: ids.other, urls: 'https://www.bilibili.com/video/av999/?p=2' }); s.Apply({ type: 'playlist-attach', playlistId: ids.other, ids: [ids.parent], removeOriginal: false }); h.emit('state', s.Snapshot());
  const entry = s.Playlist(ids.b).entries[0]; h.api.play = () => assert.fail('display changes must not start playback');
  h.emit('downloads', { available: [{ url: entry.url, kind: 'video' }] }); TransportTrack(h, ids.b, entry.id, { scope: ids.other, offline: { kind: 'video', token: 'saved' } });
  assert.equal(h.node('now-artist').textContent, 'ホーム ＞ toneworks ＞ ケロQ・枕 ＞ サクラノ刻'); assert.equal(h.node('now-saved').textContent, 'DL済み'); assert.match(h.node('now-saved').title, /保存済みの動画から再生/);
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot()); h.run('allListsView = true; Render()'); assert.equal(h.node('now-artist').textContent, 'ホーム ＞ toneworks ＞ ケロQ・枕 ＞ サクラノ刻');
  s.Apply({ type: 'rename', playlistId: ids.other, name: '作業用' }); h.emit('state', s.Snapshot()); assert.equal(h.node('now-artist').textContent, 'ホーム ＞ 作業用 ＞ ケロQ・枕 ＞ サクラノ刻');
  s.Apply({ type: 'playlist-move', playlistId: ids.b, parentId: ids.other }); h.emit('state', s.Snapshot()); assert.equal(h.node('now-artist').textContent, 'ホーム ＞ 作業用 ＞ サクラノ刻');
  s.Apply({ type: 'rename', playlistId: ids.b, name: '<b>所属を改名</b>' }); h.emit('state', s.Snapshot()); assert.equal(h.node('now-artist').textContent, 'ホーム ＞ 作業用 ＞ <b>所属を改名</b>'); assert.equal(h.node('now-artist').children.length, 0); assert.match(h.node('now-artist').title, /アーティスト/);
  const result = s.Transfer({ playlistId: ids.b, entryId: entry.id, destinationIds: [ids.other], mode: 'move' }), target = result.destinations[0];
  h.emit('current-update', { ...h.run('current'), ...target, entry: s.Entry(target.playlistId, target.entryId) }); h.emit('state', s.Snapshot()); assert.equal(h.node('now-artist').textContent, 'ホーム ＞ 作業用'); assert.equal(h.node('position').textContent, '0:12');
});
test('067 only queue context matching the playing entry can change its shared-parent route', async t => {
  const h = await Harness(t), ids = ParentTree(h), s = h.store; s.Apply({ type: 'add', playlistId: ids.b, urls: 'av999' }); s.Apply({ type: 'playlist-attach', playlistId: ids.other, ids: [ids.parent], removeOriginal: false }); h.emit('state', s.Snapshot());
  const entry = s.Playlist(ids.b).entries[0]; TransportTrack(h, ids.b, entry.id, { scope: h.id });
  const queue = { playlistId: ids.other, shuffle: false, next: null, timeline: { history: [], current: { id: 'another-entry', playlistId: ids.b }, upcoming: [] } };
  h.emit('queue', queue); assert.equal(h.node('now-artist').textContent, 'ホーム ＞ EroGameSongs ＞ ケロQ・枕 ＞ サクラノ刻');
  h.emit('queue', { ...queue, timeline: { ...queue.timeline, current: { id: entry.id, playlistId: ids.b } } }); assert.equal(h.node('now-artist').textContent, 'ホーム ＞ toneworks ＞ ケロQ・枕 ＞ サクラノ刻');
  h.emit('current', { source: 'bilibili', playlistId: h.id, entryId: s.Playlist(h.id).entries[0].id, entry: s.Playlist(h.id).entries[0], queuePlaylistId: h.id }); assert.match(h.node('now-artist').textContent, /^ホーム ＞ EroGameSongs · 読み込み中$/);
});
test('067 list and transport share live exact-part video, audio and online badges independently of playback source', async t => {
  const h = await Harness(t), s = h.store, first = s.Playlist(h.id).entries[0]; s.Apply({ type: 'add', playlistId: h.id, urls: first.url + '?p=2' }); h.emit('state', s.Snapshot());
  const entry = s.Playlist(h.id).entries.at(-1), rowBadge = () => h.node('entries').querySelectorAll('.entry-type').find(b => b.dataset.mediaUrl === entry.url); TransportTrack(h, h.id, entry.id);
  const show = available => h.emit('downloads', { available }); show([{ url: first.url, kind: 'video' }]); assert.equal(h.node('now-saved').textContent, 'オンライン'); assert.equal(rowBadge().textContent, 'オンライン');
  show([{ url: entry.url, kind: 'audio' }]); assert.equal(h.node('now-saved').textContent, '音声DL済み'); assert.equal(rowBadge().textContent, '音声DL済み'); assert.match(h.node('now-saved').title, /音声のみ/); assert.match(h.node('now-saved').title, /オンラインで再生/); assert.equal(h.node('now-saved').dataset.savedKind, rowBadge().dataset.savedKind);
  show([{ url: entry.url, kind: 'video' }, { url: entry.url, kind: 'audio' }]); assert.equal(h.node('now-saved').textContent, 'DL済み'); assert.equal(rowBadge().textContent, 'DL済み'); assert.match(h.node('now-saved').getAttribute('aria-label'), /動画と音声/);
  show([{ url: entry.url, kind: 'video' }]); assert.equal(h.node('now-saved').textContent, 'DL済み'); assert.equal(h.node('now-saved').dataset.savedKind, 'video');
  show([{ url: entry.url, kind: 'audio' }]); TransportTrack(h, h.id, entry.id, { offline: { kind: 'audio', token: 'saved' } }); assert.equal(h.node('now-saved').textContent, '音声DL済み'); assert.match(h.node('now-saved').title, /保存済みの音声から再生/);
  show([]); assert.equal(h.node('now-saved').textContent, 'オンライン'); assert.equal(rowBadge().textContent, 'オンライン'); h.emit('current', null); assert.equal(h.node('now-saved').classList.contains('hidden'), true); assert.equal(h.node('now-saved').textContent, ''); assert.equal(h.node('now-saved').getAttribute('aria-label'), null);
});
test('067 local playback keeps its owner path and pause state and shows missing files without a DL label', async t => {
  const h = await Harness(t), s = h.store, file = path.join(s.directory, 'song.mp3'); fs.writeFileSync(file, 'local audio'); await s.AddFiles([h.id], [file]); h.emit('state', s.Snapshot());
  const entry = s.Playlist(h.id).entries.at(-1); TransportTrack(h, h.id, entry.id, { paused: true }); assert.match(h.node('now-artist').textContent, /^ホーム ＞ お気に入り · 一時停止$/); assert.equal(h.node('now-saved').textContent, 'オフライン'); assert.match(h.node('now-saved').title, /ローカルファイル/);
  fs.unlinkSync(path.join(s.media, entry.fileName)); h.emit('state', s.Snapshot()); assert.equal(h.node('now-saved').textContent, 'ファイルなし'); assert.equal(h.node('toggle').getAttribute('aria-label'), '再生'); assert.equal(h.node('position').textContent, '0:12');
});
function ParentTree(h) {
  const s = h.store; s.Apply({ type: 'rename', playlistId: h.id, name: 'EroGameSongs' });
  const create = (name, parentId = null) => { s.Apply({ type: 'create', name, parentId }); return s.data.activePlaylistId; };
  const parent = create('ケロQ・枕', h.id), a = create('サクラノ詩', parent), b = create('サクラノ刻', parent), other = create('toneworks');
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  return { parent, a, b, other };
}
test('parent search opens ancestors, highlights matches in the full tree and scrolls only the picker without selecting a parent', async t => {
  const h = await Harness(t), ids = ParentTree(h); h.node('entries').scrollTop = 123; h.node('new-list').onclick({ type: 'click' });
  const picker = h.node('new-parent'), choices = picker.querySelector('.parent-choices'), search = picker.querySelector('.parent-search'); choices.clientHeight = 80;
  assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.other]);
  assert.equal(picker.querySelector('.parent-root').getAttribute('aria-pressed'), 'true');
  search.focus(); search.value = 'サクラノ刻'; search.oninput();
  assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.parent, ids.a, ids.b, ids.other]);
  assert.deepEqual(choices.querySelectorAll('.search-match').map(r => r.dataset.playlistId), [ids.b]);
  assert.equal(choices.scrollTop, 93); assert.equal(h.node('entries').scrollTop, 123); assert.equal(h.document.activeElement, search);
  assert.equal(picker.querySelector('.parent-root').getAttribute('aria-pressed'), 'true');
  choices.children[3].querySelector('.parent-name').onclick();
  assert.equal(picker.querySelector('.parent-selection').textContent, '選択中：EroGameSongs/ケロQ・枕/サクラノ刻');
  h.node('name-input').value = '子として新規作成'; await h.submit();
  const created = h.store.data.activePlaylistId;
  assert.ok(h.store.Playlist(ids.b).childIds.includes(created)); assert.equal(h.node('modal').open, false);
});
test('parent search cycles multiple results, handles Japanese composition, and restores collapsed branches when cleared', async t => {
  const h = await Harness(t), ids = ParentTree(h); h.run('NewList()');
  const picker = h.node('new-parent'), choices = picker.querySelector('.parent-choices'), search = picker.querySelector('.parent-search');
  search.focus(); search.value = 'サクラ'; search.oninput();
  assert.deepEqual(choices.querySelectorAll('.search-match').map(r => r.dataset.playlistId), [ids.a, ids.b]);
  assert.match(picker.querySelector('.parent-search-status').textContent, /1 \/ 2件/);
  let prevented = false; search.onkeydown({ key: 'Enter', isComposing: true, preventDefault() { prevented = true; } }); assert.equal(prevented, false);
  search.onkeydown({ key: 'Enter', preventDefault() { prevented = true; } }); assert.equal(prevented, true);
  assert.deepEqual(choices.querySelectorAll('.search-current').map(r => r.dataset.playlistId), [ids.b]);
  assert.equal(h.document.activeElement, search); assert.equal(h.node('modal').open, true);
  picker.querySelector('.parent-search-tools').children[2].onclick();
  assert.deepEqual(choices.querySelectorAll('.search-current').map(r => r.dataset.playlistId), [ids.a]);
  search.value = '見つからない'; search.oninput(); assert.match(picker.querySelector('.parent-search-status').textContent, /ありません/);
  assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.other]);
  search.value = ''; search.oninput(); assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.other]);
  assert.equal(choices.querySelectorAll('.search-match').length, 0);
  choices.children[0].querySelector('.tree-expand').onclick();
  const focused = choices.children[0].querySelector('.tree-expand'); assert.equal(h.document.activeElement, focused); assert.equal(focused.getAttribute('aria-expanded'), 'true');
  search.value = 'ｅｒｏｇａｍｅｓｏｎｇｓ'; search.oninput(); assert.equal(choices.children[0].classList.contains('search-match'), true);
  search.value = ''; search.oninput(); assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.parent, ids.other]);
});
test('the header plus creates under the current nested playlist and the sidebar plus resets to no parent', async t => {
  const h = await Harness(t), ids = ParentTree(h); await h.run(`Action({ type: 'select', playlistId: '${ids.b}' })`);
  h.node('new-child-list').onclick();
  const picker = h.node('new-parent'); assert.equal(picker.querySelector('.parent-selection').textContent, '選択中：EroGameSongs/ケロQ・枕/サクラノ刻');
  assert.equal(picker.querySelector('.parent-choices').querySelector('.selected').dataset.playlistId, ids.b);
  h.node('name-input').value = '追加した子'; await h.submit(); assert.ok(h.store.Playlist(ids.b).childIds.includes(h.store.data.activePlaylistId));
  h.node('new-list').onclick({ type: 'click' }); assert.equal(h.node('new-parent').querySelector('.parent-root').getAttribute('aria-pressed'), 'true');
  assert.deepEqual(h.node('new-parent').querySelector('.parent-choices').children.map(r => r.dataset.playlistId), [h.id, ids.other]);
  h.run('CloseModal(); allListsView = true; Render()'); assert.equal(h.node('new-child-list').classList.contains('hidden'), true);
});
test('067 parent changes retain disabled self and descendants, searchable with their ancestors, and preserve the original dialog', async t => {
  const h = await Harness(t), ids = ParentTree(h); h.run(`MovePlaylist('${ids.parent}')`);
  const picker = h.node('move-parent'), search = picker.querySelector('.parent-search'); search.value = 'サクラ'; search.oninput();
  assert.match(picker.querySelector('.parent-search-status').textContent, /1 \/ 2件/);
  const rows = picker.querySelector('.parent-choices').children;
  assert.deepEqual(rows.map(r => r.dataset.playlistId), [h.id, ids.parent, ids.a, ids.b, ids.other]);
  for (const id of [ids.parent, ids.a, ids.b]) { const name = rows.find(r => r.dataset.playlistId === id).querySelector('.parent-name'); assert.equal(name.disabled, true); name.onclick(); }
  assert.equal(picker.querySelector('.parent-root').getAttribute('aria-pressed'), 'true');
  const arrow = rows.find(r => r.dataset.playlistId === ids.parent).querySelector('.tree-expand'); assert.equal(arrow.disabled, false); arrow.onclick();
  assert.deepEqual(picker.querySelector('.parent-choices').children.map(r => r.dataset.playlistId), [h.id, ids.parent, ids.other]);
  picker.querySelector('.parent-choices').children[0].querySelector('.tree-expand').onclick();
  assert.deepEqual(picker.querySelector('.parent-choices').children.map(r => r.dataset.playlistId), [h.id, ids.other]);
  h.node('move-new-parent').onclick(); const dialog = h.document.body.children.at(-1), form = dialog.children[0];
  const nestedSearch = form.querySelector('.parent-search'); nestedSearch.value = 'tone'; nestedSearch.oninput();
  form.querySelector('.parent-choices').children.find(r => r.dataset.playlistId === ids.other).querySelector('.parent-name').onclick();
  form.querySelector('input').value = '新しい親'; await form.onsubmit({ preventDefault() {} });
  const created = h.store.data.playlists.find(p => p.name === '新しい親');
  assert.ok(h.store.Playlist(ids.other).childIds.includes(created.id)); assert.ok(created.childIds.includes(ids.parent));
  assert.equal(h.store.Playlist(h.id).childIds.includes(ids.parent), false); assert.equal(h.node('modal').open, false); assert.equal(dialog.open, false);
});
test('067 existing-track sources show the hierarchy and retain song selections across source changes, with move beside add', async t => {
  const h = await Harness(t), ids = ParentTree(h), s = h.store;
  s.Apply({ type: 'add', playlistId: ids.a, urls: 'av777', title: '選択する曲' }); s.Apply({ type: 'add', playlistId: ids.b, urls: 'av888', title: '別の曲' }); h.emit('state', s.Snapshot()); h.run('ExistingTracks()');
  const source = h.node('existing-source'), names = () => source.querySelectorAll('.parent-name');
  assert.deepEqual(source.querySelector('.parent-choices').children.map(r => r.dataset.playlistId), [h.id, ids.parent, ids.a, ids.b, ids.other]);
  assert.equal(h.node('existing-tracks').querySelectorAll('input').length, 1);
  const song = h.node('existing-tracks').querySelector('input'); song.checked = true; song.onchange(); assert.match(h.node('existing-count').textContent, /1曲/);
  names().find(n => n.textContent === 'サクラノ刻').onclick(); assert.match(h.node('existing-tracks').textContent, /別の曲/); assert.match(h.node('existing-count').textContent, /1曲/);
  names().find(n => n.textContent === 'サクラノ詩').onclick(); assert.equal(h.node('existing-tracks').querySelector('input').checked, true);
  const choices = h.node('modal-body').querySelector('.destination-choices'), search = h.node('modal-body').querySelector('.destination-search');
  search.value = 'サクラ'; search.oninput(); const blocked = choices.querySelectorAll('input').filter(n => [ids.a].includes(n.value)); assert.equal(blocked.length, 1); assert.equal(blocked[0].disabled, true);
  assert.equal(choices.querySelectorAll('input').find(n => n.value === ids.b).disabled, false);
  source.querySelector('.parent-root').onclick(); assert.equal(h.node('existing-tracks').querySelectorAll('input').length, 14); assert.match(source.querySelector('.parent-selection').textContent, /ライブラリ全体/);
  assert.equal(h.node('modal-actions').children[0], h.node('existing-move')); assert.ok(h.html.indexOf('id="modal-actions"') < h.html.indexOf('id="modal-submit"'));
  let moved; h.api.moveTracks = async args => { moved = args; return { moved: 1, state: s.Snapshot() }; }; await h.node('existing-move').onclick();
  assert.deepEqual(Array.from(moved.destinationIds), [h.id]); assert.equal(moved.entries[0].playlistId, ids.a); assert.equal(moved.entries[0].entryId, s.Playlist(ids.a).entries[0].id);
  h.run('AddURL()'); assert.equal(h.node('modal-actions').children.length, 0); assert.equal(h.node('existing-move'), undefined);
});
test('067 choosing an existing song in the hierarchy uses the normal addition review and retains its source', async t => {
  const h = await Harness(t), ids = ParentTree(h), s = h.store;
  s.Apply({ type: 'add', playlistId: ids.a, urls: 'av777', title: '追加する曲' }); h.emit('state', s.Snapshot()); h.run('ExistingTracks()');
  const original = s.Playlist(ids.a).entries[0], input = h.node('existing-tracks').querySelector('input'); input.checked = true; input.onchange(); await h.submit();
  assert.equal(s.Playlist(h.id).entries.length, 13); assert.equal(s.Playlist(h.id).entries.at(-1).url, original.url); assert.equal(s.Playlist(ids.a).entries.length, 1); assert.equal(s.Playlist(ids.a).entries[0].id, original.id); assert.equal(h.node('modal').open, false);
});
test('067 playlist attachment keeps disabled ancestors and self in place while their children can open', async t => {
  const h = await Harness(t), ids = ParentTree(h); h.store.Apply({ type: 'select', playlistId: ids.parent }); h.emit('state', h.store.Snapshot()); h.run('AttachPlaylists()');
  const lists = h.node('attach-lists');
  const self = lists.children.find(r => r.dataset.playlistId === ids.parent); assert.equal(self.querySelector('input').disabled, true); assert.equal(self.querySelector('.tree-name').disabled, true);
  assert.equal(lists.children[0].querySelector('input').disabled, true); assert.equal(self.querySelector('.tree-expand').disabled, false); self.querySelector('.tree-expand').onclick();
  const child = lists.children.find(r => r.dataset.playlistId === ids.a).querySelector('input'); assert.equal(child.disabled, false); child.checked = true; child.onchange();
  lists.children.find(r => r.dataset.playlistId === ids.parent).querySelector('.tree-expand').onclick(); lists.children.find(r => r.dataset.playlistId === ids.parent).querySelector('.tree-expand').onclick();
  assert.equal(lists.children.find(r => r.dataset.playlistId === ids.a).querySelector('input').checked, true);
});
test('next-track hierarchy uses the track owner and playback scope while keeping the existing number and title', async t => {
  const h = await Harness(t), ids = ParentTree(h); h.play(0);
  const queue = { playlistId: h.id, name: 'EroGameSongs', shuffle: true, repeat: 'all', next: { id: 'next', playlistId: ids.b, index: 39, title: '次の曲' } };
  h.emit('queue', queue); assert.equal(h.node('up-next-path').textContent, 'EroGameSongs/ケロQ・枕/サクラノ刻'); assert.equal(h.node('up-next-title').textContent, '39　次の曲');
  h.store.Apply({ type: 'playlist-attach', playlistId: ids.other, ids: [ids.parent], removeOriginal: false });
  h.store.Apply({ type: 'select', playlistId: ids.other }); h.emit('state', h.store.Snapshot());
  assert.equal(h.node('up-next-path').textContent, 'EroGameSongs/ケロQ・枕/サクラノ刻');
  h.emit('queue', { ...queue, playlistId: ids.other }); assert.equal(h.node('up-next-path').textContent, 'toneworks/ケロQ・枕/サクラノ刻');
  h.store.Apply({ type: 'rename', playlistId: ids.b, name: '変更後' }); h.emit('state', h.store.Snapshot()); assert.equal(h.node('up-next-path').textContent, 'toneworks/ケロQ・枕/変更後');
  h.emit('queue', { ...queue, next: null }); assert.equal(h.node('up-next-path').textContent, ''); assert.match(h.node('up-next-title').textContent, /終了/);
  h.emit('queue', { ...queue, shuffle: false }); assert.equal(h.node('up-next').classList.contains('hidden'), false);
});

test('060 collapsed descendants remain searchable and clearing a query restores their collapsed state', async t=>{
 const h=await Harness(t),s=h.store;s.Apply({type:'create',name:'子',parentId:h.id});const child=s.data.activePlaylistId;s.Apply({type:'create',name:'孫',parentId:child});const grand=s.data.activePlaylistId;s.Apply({type:'add',playlistId:grand,urls:'av555',title:'探している歌'});s.Apply({type:'select',playlistId:h.id});h.emit('state',s.Snapshot());
 assert.equal(h.node('entries').querySelectorAll('.entry').length,12);h.node('filter').value='探して';h.node('filter').events.input();assert.equal(h.node('entries').querySelectorAll('.entry').length,1);assert.equal(h.node('entries').querySelectorAll('.playlist-entry').length,2);
 h.node('filter').value='';h.node('filter').events.input();assert.equal(h.node('entries').querySelectorAll('.entry').length,12);
});
test('067 home starts with root cards, navigates children without playback and preserves all-play eligibility', async t => {
  const h = await Harness(t), s = h.store;
  s.Apply({ type: 'create', name: '子', parentId: h.id }); const child = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: child, urls: 'av777' }); s.Apply({ type: 'playlist-properties', playlistId: child, includeInAll: false });
  h.emit('state', s.Snapshot()); let plays = 0; h.api.play = () => plays++; h.node('all-lists').onclick();
  assert.equal(h.node('entries').children.length, 0); assert.deepEqual(h.node('home').querySelectorAll('.home-card').map(n => n.dataset.playlistId), [h.id]);
  assert.match(h.node('home').querySelector('.home-card-count').textContent, /13 曲/);
  await h.node('home').querySelector('.home-children').events.click();
  assert.deepEqual(h.node('home').querySelectorAll('.home-card').map(n => n.dataset.playlistId), [child]);
  assert.equal(plays, 0); assert.equal(s.data.activePlaylistId, child); assert.equal(h.node('all-count').textContent, '13曲'); assert.equal(s.Entries('*').length, 12);
  const check = h.node('home').querySelector('input'); assert.equal(check.checked, false); check.checked = true; await check.onchange(); assert.equal(s.Entries('*').length, 13);
  h.run('SortLists()'); h.node('playlist-sort').value = 'name'; await h.submit(); assert.equal(s.data.settings.playlistSort, 'name');
});
test('060 destination-name search preserves hidden checked lists and lets users inspect descendant songs',async t=>{
 const h=await Harness(t),s=h.store;s.Apply({type:'create',name:'親A'});const parent=s.data.activePlaylistId;s.Apply({type:'create',name:'目標リスト',parentId:parent});const child=s.data.activePlaylistId;s.Apply({type:'add',playlistId:child,urls:'av567',title:'目標の曲'});s.Apply({type:'select',playlistId:h.id});h.emit('state',s.Snapshot());h.run('AddURL()');
 const body=h.node('modal-body'),search=body.querySelector('.destination-search');search.value='目標リスト';search.oninput();
 const checks=body.querySelectorAll('input').filter(n=>n.type==='checkbox');assert.equal(checks.length,2);const chosen=checks.find(c=>c.value===child);chosen.checked=true;chosen.onchange();
 const trackSearch=body.querySelector('.destination-track-search');trackSearch.value='目標';trackSearch.oninput();assert.match(body.querySelector('.destination-results').textContent,/目標の曲/);
 search.value='お気に入り';search.oninput();const ids=h.run('document.getElementById("modal-body").querySelector(".destination-choices")');assert.ok(ids);h.node('url-input').value='av876';await h.node('url-load').onclick();await h.submit();assert.equal(s.Playlist(child).entries.at(-1).videoId,'av876');assert.equal(s.Playlist(h.id).entries.at(-1).videoId,'av876');
});
test('060 source-list name edits and filtering preserve checked hidden songs during import',async t=>{
 const h=await Harness(t);const videos=[{...require('../../src/core/bilibili/urls.cjs').ParseBilibili('av501'),title:'on vocal'},{...require('../../src/core/bilibili/urls.cjs').ParseBilibili('av502'),title:'off vocal'}];
 h.api.playlistSources=async()=>[{kind:'parts',id:'av501',title:'曲一覧'}];h.api.playlistVideos=async()=>({videos,hasMore:false});h.run('PlaylistURL()');h.node('playlist-source-url').value='av501';await h.node('playlist-fetch').onclick();
 let inputs=h.node('playlist-videos').querySelectorAll('input'),check=inputs.find(n=>n.type==='checkbox'),name=inputs.find(n=>n.type==='text');check.checked=true;check.onchange();name.value='指定した曲名';name.oninput();
 h.node('playlist-video-filter').value='off vocal';h.node('playlist-video-filter').oninput();h.node('playlist-select-all').onclick();await h.submit();const last=h.store.Playlist(h.id).entries.slice(-2);assert.deepEqual(last.map(e=>e.title),['指定した曲名','off vocal']);
});
test('060 timeline expands future and played names as read-only rows and manual scrolling prevents refocus',async t=>{
 const h=await Harness(t);let plays=0;h.api.play=()=>plays++;h.play(0);const timeline={history:[{title:'前に再生した曲'}],current:{title:'現在の曲'},upcoming:[{title:'次の1曲'},{title:'次の2曲'},{title:'次の3曲'},{title:'次の4曲'}]};h.emit('queue',{playlistId:h.id,next:{index:2,title:'次の1曲'},timeline});h.node('up-next-toggle').onclick();const box=h.node('queue-timeline');
 assert.equal(h.node('up-next-toggle').getAttribute('aria-expanded'),'true');assert.equal(box.querySelectorAll('.timeline-future').length,4);assert.equal(box.querySelectorAll('button').length,0);assert.match(box.textContent,/前に再生した曲/);assert.equal(plays,0);assert.match(fs.readFileSync(path.join(__dirname,'../../src/ui/style.css'),'utf8'),/\.queue-timeline\s*\{[^}]*\bheight:\s*156px\b/);
 box.scrollTop=52;box.events.wheel();h.emit('queue',{playlistId:h.id,timeline});assert.equal(box.scrollTop,52);h.node('up-next-toggle').onclick();assert.equal(box.classList.contains('hidden'),true);
});
test('060 dropping a song onto a playlist waits for copy or move confirmation and cancellation changes nothing',async t=>{
 const h=await Harness(t),s=h.store;s.Apply({type:'create',name:'移動先',parentId:h.id});const dest=s.data.activePlaylistId;s.Apply({type:'select',playlistId:h.id});h.emit('state',s.Snapshot());const entry=s.Playlist(h.id).entries[0];h.api.transferEntry=async args=>s.Transfer(args);
 h.run(`DropTrackIntoPlaylist({playlistId:${JSON.stringify(h.id)},entryId:${JSON.stringify(entry.id)}},${JSON.stringify(dest)})`);assert.equal(s.Playlist(dest).entries.length,0);assert.equal(h.node('modal-cancel').textContent,'キャンセル');h.run('CloseModal()');assert.equal(s.Playlist(h.id).entries.length,12);
 h.run(`DropTrackIntoPlaylist({playlistId:${JSON.stringify(h.id)},entryId:${JSON.stringify(entry.id)}},${JSON.stringify(dest)})`);await h.node('drop-track-actions').children[0].events.click();assert.equal(s.Playlist(dest).entries.length,1);assert.equal(s.Playlist(h.id).entries.length,12);
 const second=s.Playlist(h.id).entries[1];h.run(`DropTrackIntoPlaylist({playlistId:${JSON.stringify(h.id)},entryId:${JSON.stringify(second.id)}},${JSON.stringify(dest)})`);await h.node('drop-track-actions').children[1].events.click();assert.equal(s.Playlist(dest).entries.length,2);assert.equal(s.Playlist(h.id).entries.length,11);
});
test('060 key configuration saves changed keys and shortcut capture ignores modal, background, composition and held play toggles',async t=>{
 const h=await Harness(t);h.run('KeySettings()');const inputs=h.node('keybinding-fields').querySelectorAll('input');inputs[0].onkeydown({code:'KeyD',preventDefault(){},stopPropagation(){}});h.node('media-keys-enabled').checked=false;await h.submit();assert.equal(h.store.data.settings.keybindings.forward,'KeyD');assert.equal(h.store.data.settings.mediaKeysEnabled,false);h.run('CloseModal()');let calls=[];h.api.shortcut=async value=>calls.push(value);
 const press=extra=>{const e={code:'Space',isTrusted:true,preventDefault(){this.prevented=true},stopPropagation(){},...extra};h.document.events.keydown(e);return e;};
 press();await new Promise(setImmediate);assert.equal(calls.length,1);assert.equal(press({repeat:true}).prevented,true);assert.equal(calls.length,1);press({isComposing:true});assert.equal(calls.length,1);
 h.emit('foreground',false);press();assert.equal(calls.length,1);h.emit('foreground',true);h.run('Settings()');press();assert.equal(calls.length,1);
});

test('067 home follows parent order, opens an excluded child and retains list filtering', async t => {
  const h = await Harness(t), s = h.store;
  s.Apply({ type: 'create', name: '子' }); const child = s.data.activePlaylistId;
  s.Apply({ type: 'create', name: '親' }); const parent = s.data.activePlaylistId;
  s.Playlist(parent).childIds = [child]; s.data.rootPlaylistIds = [h.id, parent]; s.Playlist(child).includeInAll = false;
  s.Apply({ type: 'add', playlistId: child, urls: 'av888', title: '目標曲' });
  h.emit('state', s.Snapshot()); h.node('all-lists').onclick();
  assert.deepEqual(h.node('home').querySelectorAll('.home-card').map(n => n.dataset.playlistId), [h.id, parent]);
  await h.node('home').querySelector('.home-children').events.click();
  const card = h.node('home').querySelector('.home-card'); assert.equal(card.dataset.playlistId, child);
  await card.querySelector('.home-card-open').events.click();
  assert.equal(s.data.activePlaylistId, child); assert.equal(h.node('home').classList.contains('hidden'), true);
  h.node('filter').value = '目標曲'; h.node('filter').events.input(); assert.equal(h.node('entries').querySelectorAll('.entry').length, 1);
});

test('062 download target search, estimates and child options drive the actual saved selection', async t => {
  const h = await Harness(t), initial = h.store.data.activePlaylistId; h.store.Apply({ type: 'create', name: '保存先の親' }); const parent = h.store.data.activePlaylistId; h.store.Apply({ type: 'add', playlistId: parent, urls: 'av998' }); h.store.Apply({ type: 'create', name: '保存対象の子', parentId: parent }); const child = h.store.data.activePlaylistId; h.store.Apply({ type: 'add', playlistId: child, urls: 'av999' });
  h.emit('state', h.store.Snapshot()); const estimates = [], started = [];
  h.api.downloads = async () => ({ directory: 'D:/FavecusPlayer/downloads', preferSaved: true }); h.api.cancelDownloadEstimate = async () => {};
  h.api.estimateDownload = async options => { estimates.push({ ...options }); return { id: `estimate-${estimates.length}`, total: 1, skipped: 0, unknown: 0, fileBytes: 10485760, requiredBytes: 31457280, freeBytes: 1073741824, downloadBytes: 10000000, secondsMin: 5, secondsMax: 60 }; };
  h.api.downloadPlaylist = async options => { started.push({ ...options }); return { job: { playlistId: options.playlistId, playlistName: '選択リスト', status: 'running', finished: 0, total: 1, completed: 0, skipped: 0, failed: 0 } }; };
  h.run('DownloadsDialog()'); await new Promise(setImmediate); assert.equal(h.node('download-start').disabled, false); assert.match(h.node('download-estimate').textContent, /10.0 MB/); assert.match(h.node('download-estimate').textContent, /30.0 MB/); assert.match(h.node('download-estimate').textContent, /10〜100 Mbps/);
  const search = h.node('download-list-picker').querySelector('.parent-search'); search.value = '保存対象の子'; search.oninput(); assert.equal(estimates.at(-1).playlistId, child);
  const name = h.node('download-list-picker').querySelectorAll('.parent-name').find(n => n.textContent === '保存先の親'); name.onclick(); await new Promise(setImmediate); assert.equal(estimates.at(-1).playlistId, parent);
  h.node('download-children').checked = false; h.node('download-children').onchange(); await new Promise(setImmediate); assert.equal(estimates.at(-1).includeChildren, false);
  await h.node('download-start').onclick(); assert.equal(started[0].playlistId, parent); assert.ok(started[0].estimateId); assert.equal(h.node('modal').open, false); assert.equal(h.node('download-mini').classList.contains('hidden'), false); assert.notEqual(started[0].playlistId, initial);
});
test('062 slow estimate responses and closed dialogs cannot enable saving a stale selection', async t => {
  const h = await Harness(t), pending = []; let cancelled = 0;
  h.api.downloads = async () => ({}); h.api.cancelDownloadEstimate = async () => { cancelled++; }; h.api.estimateDownload = options => new Promise(resolve => pending.push({ options, resolve }));
  h.run('DownloadsDialog()'); await new Promise(setImmediate); assert.equal(h.node('download-start').disabled, false);
  h.node('download-kind').value = 'audio'; h.node('download-kind').onchange(); await new Promise(setImmediate); assert.equal(pending.length, 2);
  const value = { total: 1, skipped: 0, unknown: 0, fileBytes: 1048576, requiredBytes: 2097152, freeBytes: 10000000, secondsMin: 1, secondsMax: 10 };
  pending[1].resolve({ ...value, id: 'new' }); await new Promise(setImmediate); pending[0].resolve({ ...value, id: 'old' }); await new Promise(setImmediate); assert.equal(h.run('downloadEstimate.id'), 'new');
  h.node('download-recalculate').onclick(); h.run('CloseModal()'); pending[2].resolve({ ...value, id: 'closed' }); await new Promise(setImmediate); assert.equal(h.run('downloadEstimate'), null); assert.equal(cancelled, 1);
});
test('065 parent navigation returns one level, clears filtering and preserves the currently playing track', async t => {
  const h = await Harness(t), s = h.store; h.play(3); const playing = h.run('current.entryId');
  s.Apply({ type: 'create', name: '子', parentId: h.id }); const child = s.data.activePlaylistId; s.Apply({ type: 'create', name: '孫', parentId: child }); h.emit('state', s.Snapshot());
  h.api.play = () => assert.fail('navigation must not start playback'); h.node('filter').value = 'search'; await h.node('playlist-up').onclick();
  assert.equal(s.data.activePlaylistId, child); assert.equal(h.node('filter').value, ''); assert.equal(h.run('current.entryId'), playing); assert.equal(h.node('playlist-up').classList.contains('hidden'), false);
  await h.node('playlist-up').onclick(); assert.equal(s.data.activePlaylistId, h.id); assert.equal(h.node('playlist-up').classList.contains('hidden'), true);
});
test('a child list offers playback of the whole parent only when siblings add songs', async t => {
  const h = await Harness(t), s = h.store, calls = [];
  h.api.playInParent = async (...args) => { calls.push(['parent', ...args]); }; h.api.shufflePlay = async id => { calls.push(['shuffle', id]); }; h.api.play = async id => { calls.push(['play', id]); };
  const Hidden = () => h.node('parent-play').classList.contains('hidden');
  assert.equal(Hidden(), true);
  s.Apply({ type: 'create', name: '親' }); const parent = s.data.activePlaylistId;
  s.Apply({ type: 'create', name: '子1', parentId: parent }); const child = s.data.activePlaylistId; s.Apply({ type: 'add', playlistId: child, urls: 'av901' }); h.emit('state', s.Snapshot());
  assert.equal(Hidden(), true, '同じ親にほかの曲がなければ出さない');
  s.Apply({ type: 'create', name: '子2', parentId: parent }); const sibling = s.data.activePlaylistId; s.Apply({ type: 'add', playlistId: sibling, urls: 'av902' }); s.Apply({ type: 'select', playlistId: child }); h.emit('state', s.Snapshot());
  assert.equal(Hidden(), false); assert.equal(h.node('parent-play-name').textContent, '親');
  await h.node('shuffle-play').onclick(); await h.node('parent-shuffle').onclick(); await h.node('play-all').onclick(); await h.node('parent-play-all').onclick();
  assert.deepEqual(calls, [['shuffle', child], ['shuffle', parent], ['play', child], ['parent', child]]);
  const entry = s.Playlist(child).entries[0]; h.run(`OpenEntryContextMenu({ ...List().entries[0], playlistId: ${JSON.stringify(child)} }, 10, 10)`);
  await h.document.body.querySelector('.entry-context-menu').querySelectorAll('.entry-context-item').find(b => b.textContent.includes('親リスト「親」')).events.click();
  assert.deepEqual(calls.at(-1), ['parent', child, entry.id]);
});
test('065 compact download progress remains after closing a dialog, supports cancel, and hides five seconds after completion', async t => {
  const h = await Harness(t); let cancelled = 0; const job = { id: 'job', status: 'running', total: 4, finished: 1, completed: 1, skipped: 0, failed: 0, active: [{ title: '曲', phase: 'ダウンロード中', bytes: 50, totalBytes: 100 }] };
  h.api.cancelDownload = async () => { cancelled++; return { job: { ...job, status: 'cancelling' } }; };
  h.run('OpenModal("test", "", null)'); h.emit('downloads', { job }); h.run('CloseModal()');
  assert.equal(h.node('download-mini').classList.contains('hidden'), false); assert.equal(Number(h.node('download-mini-gauge').value), 37.5); assert.equal(h.node('modal').open, false); assert.equal(cancelled, 0);
  await h.node('download-mini-cancel').onclick(); assert.equal(cancelled, 1); assert.equal(h.node('download-mini-cancel').disabled, true);
  h.tick(200); h.emit('downloads', { job: { ...job, status: 'completed', finished: 4, completed: 4, active: [], endedAt: 200 } });
  assert.equal(h.node('download-mini-label').textContent, '保存が終了しました。'); assert.equal(Number(h.node('download-mini-gauge').value), 100); assert.equal(h.node('download-mini-cancel').classList.contains('hidden'), true);
  h.tick(4999); assert.equal(h.node('download-mini').classList.contains('hidden'), false); h.tick(1); assert.equal(h.node('download-mini').classList.contains('hidden'), true);
});
test('065 saved-versus-online preference is changed in playback settings and not offered in the download dialog', async t => {
  const h = await Harness(t); let chosen; h.api.preferSaved = async value => { chosen = value; return { preferSaved: value }; };
  h.emit('downloads', { preferSaved: false }); h.run('PlaybackSettings()'); assert.equal(h.node('playback-source').value, 'online'); h.node('playback-source').value = 'saved'; await h.submit(); assert.equal(chosen, true); assert.equal(h.node('modal-title').textContent, '設定・連携');
  h.api.downloads = async () => ({}); h.api.cancelDownloadEstimate = async () => {}; h.api.estimateDownload = async () => ({ id: 'estimate', total: 1, skipped: 0, fileBytes: 1, requiredBytes: 2, secondsMin: 1, secondsMax: 2 }); h.run('DownloadsDialog()'); await new Promise(setImmediate); assert.equal(h.node('download-prefer'), undefined);
});
test('062 Discord settings save supported image size and image-only link toggle', async t => {
  const h = await Harness(t); h.run('DiscordSettings()'); h.node('discord-size').value = 'large'; h.node('discord-video-link').checked = false; await h.run('submitModal()'); assert.equal(h.store.data.settings.discordThumbnailSize, 'large'); assert.equal(h.store.data.settings.discordVideoLink, false);
  h.run('DiscordSettings()'); assert.equal(h.node('discord-size').value, 'large'); h.node('discord-thumbnail').checked = false; h.node('discord-thumbnail').onchange(); assert.equal(h.node('discord-size').disabled, true);
});

test('066 Drive settings save the URL before opening and reject another host', async t => {
  const h = await Harness(t), seen = []; h.api.openRelease = async () => seen.push(h.store.data.settings.releaseDriveURL);
  h.run('ReleaseSettings()'); h.node('release-drive-url').value = 'https://drive.google.com/drive/folders/test'; await h.node('release-open').onclick(); assert.deepEqual(seen, ['https://drive.google.com/drive/folders/test']);
  h.node('release-drive-url').value = 'https://github.com/owner/player'; await h.node('release-open').onclick(); assert.equal(seen.length, 1);
});

test('066 saving begins during pending estimation and ignores late responses after the dialog closes', async t => {
  const h = await Harness(t); let resolve, options, cancelled = 0;
  h.api.downloads = async () => ({}); h.api.cancelDownloadEstimate = async () => cancelled++; h.api.estimateDownload = () => new Promise(r => resolve = r);
  h.api.downloadPlaylist = async input => { options = input; return { job: { playlistId: h.id, status: 'running', total: 12, finished: 0, completed: 0, skipped: 0, failed: 0, active: [], estimate: { checked: 1, total: 12, projected: true, fileBytes: 12000000, downloadBytes: 12000000, requiredBytes: 30000000, skipped: 0, unknown: 11, secondsMin: 4, secondsMax: 30 } } }; };
  h.run('DownloadsDialog()'); await new Promise(setImmediate); assert.equal(h.node('download-start').disabled, false); await h.node('download-start').onclick(); assert.equal(options.estimateId, undefined); assert.equal(h.node('modal').open, false); assert.equal(cancelled, 1); assert.match(h.node('download-mini-detail').textContent, /全体の推計/);
  resolve({ id: 'late', total: 12, fileBytes: 1, requiredBytes: 1 }); await new Promise(setImmediate); assert.equal(h.run('downloadEstimate'), null); assert.equal(h.node('modal').open, false);
});
test('066 import all keeps the selected parent and includes branches hidden by search', async t => {
  const h = await Harness(t); h.store.Apply({ type: 'create', name: '取り込み先D' }); const destination = h.store.data.activePlaylistId; h.emit('state', h.store.Snapshot()); let received;
  const plan = { id: 'plan', rootPlaylistIds: ['a'], playlists: [{ id: 'a', name: 'A', count: 1, childIds: ['b','s'] }, { id: 'b', name: 'B', count: 1, childIds: [] }, { id: 's', name: 'S', count: 1, childIds: [] }] };
  h.api.commitImport = async (id, ids, options) => { received = { id, ids: Array.from(ids), parentId: options.parentId }; return { state: h.store.Snapshot(), imported: 3, ancestors: 0 }; }; h.api.cancelImport = async () => {};
  h.run(`ImportSelection(${JSON.stringify(plan)})`); h.node('archive-parent').querySelectorAll('.parent-name').find(n => n.textContent === '取り込み先D').onclick(); h.node('archive-search').value = 'B'; h.node('archive-search').oninput();
  await h.node('archive-import-all').onclick(); assert.deepEqual(received, { id: 'plan', ids: ['a','b','s'], parentId: destination }); assert.equal(h.node('modal').open, false);
});
test('066 unchecking a child cancels parent-wide import while retaining the sibling and empty ancestor summary', async t => {
  const h = await Harness(t); let ids;
  const plan = { id: 'plan', rootPlaylistIds: ['a'], playlists: [{ id: 'a', name: 'A', count: 1, childIds: ['b','s'] }, { id: 'b', name: 'B', count: 1, childIds: [] }, { id: 's', name: 'S', count: 1, childIds: [] }] };
  h.api.commitImport = async (_id, selected) => { ids = Array.from(selected); return { state: h.store.Snapshot(), imported: 2, ancestors: 1 }; }; h.api.cancelImport = async () => {};
  h.run(`ImportSelection(${JSON.stringify(plan)})`); const input = h.node('archive-lists').querySelector('input'); input.checked = true; input.onchange(); h.node('archive-search').value = 'B'; h.node('archive-search').oninput();
  const child = h.node('archive-lists').querySelectorAll('input').find(n => n.value === 'b'); child.checked = false; child.onchange(); assert.match(h.node('archive-selection-summary').textContent, /構造のみ 1/); await h.submit(); assert.deepEqual(ids, ['s']);
});
test('066 positional drop confirms before changing data, supports cancellation, and inserts at the chosen child position', async t => {
  const h = await Harness(t), s = h.store; s.Apply({ type: 'create', name: '子リスト', parentId: h.id }); const child = s.data.activePlaylistId; s.Apply({ type: 'add', playlistId: child, urls: 'av999' }); h.emit('state', s.Snapshot());
  const anchor = s.Playlist(child).entries[0], item = { playlistId: h.id, entryId: s.Playlist(h.id).entries[0].id }, before = s.Snapshot(); h.api.transferEntry = async args => s.Transfer(args);
  const drop = `DropTrackIntoPlaylist(${JSON.stringify(item)},${JSON.stringify(child)},${JSON.stringify({targetId:anchor.id,after:false})})`;
  h.run(drop); assert.match(h.node('drop-track-note').textContent, /前/); assert.deepEqual(s.Snapshot(), before); h.run('CloseModal()'); assert.deepEqual(s.Snapshot(), before);
  h.run(drop); await h.node('drop-track-actions').children[0].events.click(); assert.equal(s.Playlist(child).entries.length, 2); assert.equal(s.Playlist(child).entries[1].id, anchor.id); assert.equal(s.Playlist(h.id).entries.length, 12); assert.equal(h.node('modal').open, false);
});


test('076 list scrolling keys bypass shortcut capture while body shortcuts and modified list keys still work', async t => {
  const h = await Harness(t), calls = []; h.api.shortcut = async value => calls.push(value);
  const press = (target, code, extra = {}) => {
    const e = { target, code, key: code === 'Space' ? ' ' : code, isTrusted: true, preventDefault() { this.prevented = true; }, stopPropagation() { this.stopped = true; }, ...extra };
    h.document.events.keydown(e); return e;
  };
  h.play(0); h.flush();
  for (const id of ['entries', 'queue-timeline']) for (const code of ['ArrowUp', 'ArrowDown', 'Space']) {
    const e = press(h.node(id), code); assert.equal(e.prevented, undefined); assert.equal(e.stopped, undefined);
    h.node(id).events.keydown(e);
  }
  const child = h.node('entries').querySelector('.entry-info'); assert.equal(press(child, 'ArrowDown').prevented, undefined);
  assert.equal(h.run('timelineManual'), true); assert.equal(calls.length, 0);
  assert.equal(press(h.document.body, 'Space').prevented, true);
  h.run("state.settings.keybindings.next = 'Alt+ArrowDown'");
  assert.equal(press(h.node('entries'), 'ArrowDown', { altKey: true }).prevented, true);
  await new Promise(setImmediate); assert.equal(calls.length, 2);
});

test('076 seek release without change resumes progress and pointerup followed by change keeps the chosen seek value', async t => {
  const h = await Harness(t), seeks = []; h.api.command = async (...args) => seeks.push(args);
  h.play(0); h.emit('playback', { position: 12, duration: 180, paused: false });
  const progress = h.node('progress');
  for (const release of ['pointerup', 'blur', 'window-blur']) {
    progress.value = 20; progress.oninput(); progress.value = 12; progress.oninput();
    if (release === 'window-blur') h.windowEvent('blur'); else progress.events[release]();
    h.tick(0); assert.equal(h.run('seeking'), false);
    h.emit('playback', { position: 15, duration: 180, paused: false }); assert.equal(progress.value, '15');
    h.windowEvent('focus');
  }
  progress.value = 65; progress.oninput(); progress.events.pointerup(); progress.onchange(); h.tick(0);
  assert.deepEqual(seeks, [['seek', 65]]); assert.equal(h.run('seeking'), false);
});

test('076 tooltip suppression keeps new sleep, speed, playback and directly changed titles across modal and focus restoration', async t => {
  const h = await Harness(t); h.play(0);
  h.node('new-list').title = 'old'; h.run('AddURL()');
  h.node('new-list').title = 'new';
  h.emit('sleep', { mode: 'song' }); h.emit('speed', 1.5);
  h.emit('playback', { position: 12, duration: 180, title: 'updated title' });
  for (const id of ['transport-more', 'sleep', 'speed', 'now-title']) assert.equal(h.node(id).hasAttribute('title'), false, id);
  h.run('CloseModal()'); assert.equal(h.node('new-list').title, 'new');
  assert.match(h.node('transport-more').title, /この曲の終わりまで.*1.5x/); assert.equal(h.node('now-title').title, 'updated title');
  h.windowEvent('blur'); h.emit('speed', 2); h.emit('sleep', { mode: 'off' });
  assert.equal(h.node('transport-more').hasAttribute('title'), false); h.windowEvent('focus');
  assert.match(h.node('transport-more').title, /2x/); assert.doesNotMatch(h.node('transport-more').title, /この曲の終わりまで/);
  assert.equal(Object.hasOwn(h.node('speed').dataset, 'savedTitle'), false);
});

test('076 lazy rows use updated duration and restore the reorder handle after moving beyond row 80', async t => {
  const h = await Harness(t), p = h.store.Playlist(h.id);
  p.entries = Array.from({ length: 100 }, (_, n) => ({ ...p.entries[0], id: 'lazy-' + n, duration: 0 }));
  h.emit('state', h.store.Snapshot()); const id = p.entries[80].id;
  assert.equal(h.run('pendingRows.size'), 20); h.run("UpdateDuration('lazy-80', 145)");
  h.run("EnsureRowBuilt(entryRows.get('lazy-80'))");
  let row = h.run("entryRows.get('lazy-80')"); assert.match(row.querySelector('.entry-info').textContent, /02:25/);
  p.entries[80].duration = 145; // 実IPCと同様に、次のactionが返す保存状態にも取得済みの長さを含める。
  await row.querySelector('.entry-number').events.keydown({ key: 'ArrowDown', altKey: true, preventDefault() {} }); await new Promise(setImmediate);
  row = h.run("entryRows.get('lazy-80')"); assert.equal(row.classList.contains('pending'), false);
  assert.equal(h.document.activeElement, row.querySelector('.entry-number')); assert.match(row.querySelector('.entry-info').textContent, /02:25/);
  assert.equal(h.store.Playlist(h.id).entries[81].id, id);
});

test('076 tree reorder restores the handle in the redrawn tree and preserves scroll position', async t => {
  const h = await Harness(t); h.store.Apply({ type: 'create', name: 'next' }); h.emit('state', h.store.Snapshot());
  const box = h.node('playlists'); box.scrollTop = 42;
  const row = box.querySelectorAll('.tree-row').find(r => r.dataset.playlistId === h.id), old = row.querySelector('.tree-handle');
  await old.events.keydown({ key: 'ArrowDown', altKey: true, preventDefault() {} });
  const restored = box.querySelectorAll('.tree-row').find(r => r.dataset.playlistId === h.id).querySelector('.tree-handle');
  assert.notEqual(restored, old); assert.equal(h.document.activeElement, restored); assert.equal(box.scrollTop, 42);
});

test('076 existing-add popup closes on window blur and resize', async t => {
  const h = await Harness(t);
  h.node('player-area').append(h.node('add-existing'));
  for (const event of ['blur', 'resize']) { h.run('ExistingMenu()'); assert.ok(h.run('existingPopup')); h.windowEvent(event); assert.equal(h.run('existingPopup'), null); }
});

test('076 favorites page errors preserve the current page and allow retry in either direction', async t => {
  const h = await Harness(t), requested = []; let fail = 0;
  h.api.favoriteFolders = async () => [{ id: 'folder', title: 'folder', count: 60 }];
  h.api.favoriteVideos = async (id, page) => { requested.push(page); if (page === fail) throw Error('network failed'); return { videos: [{ url: 'av' + page, title: 'page ' + page, artist: '' }], hasMore: page < 3 }; };
  h.run('Favorites()'); await new Promise(setImmediate);
  fail = 2; await h.node('favorite-next').onclick(); assert.equal(h.node('favorite-page').textContent, '1');
  assert.equal(h.node('favorite-prev').disabled, true); assert.equal(h.node('favorite-next').disabled, false); assert.match(h.node('favorite-list').textContent, /page 1/);
  fail = 0; await h.node('favorite-next').onclick(); assert.equal(h.node('favorite-page').textContent, '2');
  fail = 1; await h.node('favorite-prev').onclick(); assert.equal(h.node('favorite-page').textContent, '2');
  assert.equal(h.node('favorite-prev').disabled, false); assert.equal(h.node('favorite-next').disabled, false);
  fail = 0; await h.node('favorite-prev').onclick(); assert.equal(h.node('favorite-page').textContent, '1');
  assert.deepEqual(requested, [1, 2, 2, 1, 1]);
});

test('076 Favorites and PlaylistURL keep duplicate review open by returning AddSelected false', async t => {
  const h = await Harness(t); h.run('AddSelected = async () => false');
  h.api.favoriteFolders = async () => [{ id: 'f', title: 'f', count: 1 }];
  h.api.favoriteVideos = async () => ({ videos: [{ url: 'av100', title: 'track' }], hasMore: false });
  h.run('Favorites()'); await new Promise(setImmediate);
  const box = h.node('favorite-list').querySelector('input'); box.checked = true; box.onchange();
  await h.submit(); assert.equal(h.node('modal').open, true);
  h.api.playlistSources = async () => [{ kind: 'parts', title: 'source' }];
  h.api.playlistVideos = async () => ({ videos: [{ url: 'av100', title: 'track' }], hasMore: false });
  h.run('PlaylistURL()');
  h.node('playlist-source-url').value = 'av100'; await h.node('playlist-fetch').onclick();
  h.node('playlist-select-all').onclick(); await h.submit(); assert.equal(h.node('modal').open, true);
});

test('076 bulk copy clears selection after duplicate approval but keeps it on cancellation', async t => {
  const h = await Harness(t), p = h.store.Playlist(h.id), first = p.entries[0];
  h.store.Apply({ type: 'create', name: 'destination' }); const dest = h.store.data.activePlaylistId;
  h.store.Apply({ type: 'add', playlistId: dest, urls: first.url }); h.store.Apply({ type: 'select', playlistId: h.id }); h.emit('state', h.store.Snapshot());
  // Bulk bar creation needs the same ID registration a real DOM provides.
  h.node('entries').before = bar => { h.nodes.set(bar.id, bar); for (const n of bar.querySelectorAll('*')) if (n.id) h.nodes.set(n.id, n); };
  const open = () => {
    h.run('SetSelectionMode(true); selectedEntries.set(state.playlists[0].entries[0].id, { playlistId: state.activePlaylistId, entryId: state.playlists[0].entries[0].id }); BulkTransfer("copy")');
    const target = h.node('modal-body').querySelectorAll('input').find(n => n.value === dest); target.checked = true; target.onchange();
  };
  open(); await h.submit(); assert.equal(h.node('modal-title').textContent, '重複の可能性がある曲'); assert.equal(h.run('selectedEntries.size'), 1);
  h.run('CloseModal()'); assert.equal(h.run('selectedEntries.size'), 1);
  open(); await h.submit(); h.node('duplicate-list').querySelector('input').checked = true; await h.submit();
  assert.equal(h.run('selectedEntries.size'), 0); assert.match(h.node('bulk-bar').querySelector('.bulk-count').textContent, /0曲/); assert.equal(h.store.Playlist(dest).entries.length, 2);
});

test('076 non-root parent picker replaces deleted targets with a valid list and explains an empty choice', async t => {
  const h = await Harness(t); h.run("var fallbackPicker = window.FavecusParentPicker($('modal-body'), state, { selected: 'deleted', allowRoot: false })");
  assert.equal(h.run('fallbackPicker.get()'), h.id); assert.equal(h.node('modal-body').querySelector('.parent-selection').textContent, '選択中：' + h.store.Playlist(h.id).name);
  h.run("window.FavecusParentPicker($('modal-body'), { playlists: [], rootPlaylistIds: [] }, { selected: 'deleted', allowRoot: false })");
  assert.match(h.node('modal-body').querySelector('.parent-selection').textContent, /選択中：なし/); assert.doesNotMatch(h.node('modal-body').textContent, /選択中：最上位/);
});
test('079 breadcrumb shows the current path as plain text and songs in several lists open their locations', async t => {
  const h = await Harness(t), s = h.store, first = s.Playlist(h.id);
  const make = (name, parentId) => { s.Apply({ type: 'create', name, parentId }); return s.data.activePlaylistId; };
  const child = make('<img src=x>子', h.id), grand = make('孫', child);
  s.Apply({ type: 'add', playlistId: grand, urls: first.entries[0].url });
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  const rows = h.node('entries').querySelectorAll('.entry'), badge = rows[0].querySelector('.entry-places');
  assert.equal(badge.textContent, '2リスト'); assert.equal(rows[1].querySelector('.entry-places'), undefined);
  await badge.events.click(); const places = h.node('modal-body').querySelectorAll('.place-row');
  assert.equal(h.node('modal').open, true); assert.equal(places.length, 2); assert.match(places[0].textContent, /この行のリスト/);
  await places[1].events.click(); await new Promise(setImmediate);
  assert.equal(h.node('modal').open, false); assert.equal(s.data.activePlaylistId, grand);
  const crumbs = h.node('breadcrumb');
  assert.equal(crumbs.textContent, `ホーム›${first.name}›<img src=x>子›孫`); assert.equal(crumbs.querySelectorAll('img').length, 0);
  assert.equal(crumbs.querySelector('.crumb-current').textContent, '孫');
  await crumbs.querySelectorAll('.crumb')[2].events.click(); await new Promise(setImmediate);
  assert.equal(s.data.activePlaylistId, child);
  await h.node('breadcrumb').querySelectorAll('.crumb')[0].events.click(); await new Promise(setImmediate);
  assert.equal(h.run('allListsView'), true); assert.equal(h.node('breadcrumb').textContent, 'ホーム');
});

test('079 moving to a song waits for the target list sort and returns to the pressed duplicate row', async t => {
  const h = await Harness(t), s = h.store, first = s.Playlist(h.id);
  s.Apply({ type: 'create', name: '移動先' }); const other = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: other, urls: first.entries[0].url });
  first.entries.splice(2, 0, { ...first.entries[0], id: 'duplicate-row' });
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  let release; h.api.listStats = () => new Promise(resolve => release = resolve);
  h.run(`window.FavecusEntryView = { Apply: rows => rows }; listViews = { '${other}': { sort: 'title' } };`);
  h.run('globalThis.revealed = []; { const build = EnsureRowBuilt; EnsureRowBuilt = row => { const built = build(row); built.scrollIntoView = () => revealed.push(row.dataset.entryId); return built; }; }');
  const open = async (rowIndex, placeIndex) => {
    const badge = h.node('entries').querySelectorAll('.entry')[rowIndex].querySelector('.entry-places');
    await badge.events.click(); await h.node('modal-body').querySelectorAll('.place-row')[placeIndex].events.click(); await new Promise(setImmediate);
  };
  await open(2, 0); assert.deepEqual(Array.from(h.run('revealed')), ['duplicate-row']);
  await open(2, 1); assert.equal(s.data.activePlaylistId, other); assert.equal(h.run('revealed.length'), 1);
  release({}); await new Promise(setImmediate);
  assert.deepEqual(Array.from(h.run('revealed')), ['duplicate-row', s.Playlist(other).entries[0].id]);
});

test('見出しの鍵を再度押して単独・子孫込みを解除する', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  const select = id => h.run("Action({type:'select',playlistId:'" + id + "'})");
  const lock = h.node('list-lock');
  const choices = () => { lock.onclick(); return h.node('lock-choices').children; };
  await select(ids.parent);
  assert.equal(lock.classList.contains('enabled'), false);
  assert.deepEqual(choices().map(b => b.textContent), ['このプレイリストだけ', '子リストもすべて含める']);
  await h.node('lock-choices').children[0].events.click();
  assert.equal(lock.classList.contains('enabled'), true);
  await select(ids.a);
  assert.equal(lock.classList.contains('enabled'), false);
  await select(ids.parent);
  await choices()[1].events.click();
  await select(ids.a);
  assert.match(lock.title, /親リスト/);
  await choices()[0].events.click();
  await select(ids.parent);
  const checked = choices();
  assert.equal(checked.length, 2);
  assert.equal(checked[1].getAttribute('aria-pressed'), 'true');
  assert.ok(!checked[1].disabled);
  await checked[1].events.click();
  assert.equal(lock.classList.contains('enabled'), false);
  await select(ids.a);
  assert.equal(lock.classList.contains('enabled'), false);
  await choices()[0].events.click();
  assert.match(lock.title, /このリストだけ/);
  await choices()[0].events.click();
  assert.equal(lock.classList.contains('enabled'), false);
  await select(ids.b);
  assert.equal(lock.classList.contains('enabled'), false);
  h.run('allListsView = true; Render()');
  assert.ok(lock.classList.contains('hidden'));
});

test('子リスト行のロック表示に絵文字を使わずSVGバッジを使う', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  const select = id => h.run("Action({type:'select',playlistId:'" + id + "'})");
  await select(ids.a);
  await h.run(`Action({type:'playlist-lock',playlistId:'${ids.a}',locked:true,includeChildren:false})`);
  await select(ids.parent);
  const childRows = h.node('entries').querySelectorAll('.playlist-entry');
  const rowA = childRows.find(r => r.dataset.playlistId === ids.a);
  const rowB = childRows.find(r => r.dataset.playlistId === ids.b);
  assert.ok(rowA);
  assert.equal(rowA.textContent.includes('🔒'), false);
  assert.ok(rowA.querySelector('.playlist-lock-badge'));
  assert.ok(rowA.querySelector('.playlist-entry-cover'));
  assert.equal(rowB.querySelector('.playlist-lock-badge'), undefined);
});

test('同じ階層への遷移ポップオーバーがサムネイルとSVG鍵付きで開き、動画退避・遷移・自動クローズを行う', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  const sharedUrl = h.store.Playlist(h.id).entries[0].url;
  h.store.Apply({ type: 'add', playlistId: ids.a, urls: sharedUrl, title: '共有曲' });
  h.store.Apply({ type: 'add', playlistId: ids.b, urls: sharedUrl, title: '共有曲' });
  h.emit('state', h.store.Snapshot());
  const select = id => h.run("Action({type:'select',playlistId:'" + id + "'})");
  await select(ids.b);
  await h.run(`Action({type:'playlist-lock',playlistId:'${ids.b}',locked:true,includeChildren:false})`);
  await select(ids.a);
  h.play(0);

  const jump = h.node('breadcrumb').querySelector('.crumb-jump');
  assert.ok(jump);
  assert.equal(jump.tagName, 'button');
  assert.equal(jump.getAttribute('aria-expanded'), 'false');

  await jump.events.click();
  const menu = h.document.body.querySelector('.crumb-jump-menu');
  assert.ok(menu);
  assert.equal(jump.getAttribute('aria-expanded'), 'true');
  assert.equal(h.bounds.at(-1).visible, false, 'ポップオーバー表示中はネイティブ動画領域を退避する');

  const items = menu.querySelectorAll('.crumb-jump-item');
  assert.equal(items.length, 2);
  assert.ok(items.every(item => item.querySelector('.crumb-jump-thumb')?.tagName === 'img'));
  const itemA = items.find(i => i.dataset.playlistId === ids.a);
  const itemB = items.find(i => i.dataset.playlistId === ids.b);
  assert.equal(itemA.classList.contains('current'), true);
  assert.ok(itemB.querySelector('.playlist-lock-badge'));
  assert.equal(itemB.textContent.includes('🔒'), false);

  // window blur で自動クローズする
  h.windowEvent('blur');
  assert.equal(h.document.body.querySelector('.crumb-jump-menu'), undefined);

  // 再び開いて別リストへ遷移する
  await h.node('breadcrumb').querySelector('.crumb-jump').events.click();
  const reopened = h.document.body.querySelector('.crumb-jump-menu');
  const target = reopened.querySelectorAll('.crumb-jump-item').find(i => i.dataset.playlistId === ids.b);
  await target.events.click();
  await new Promise(setImmediate);
  assert.equal(h.store.data.activePlaylistId, ids.b);
  assert.equal(h.document.body.querySelector('.crumb-jump-menu'), undefined);

  // 「この曲があるリスト」モーダルにもサムネイルとSVG鍵バッジが付く
  const placeBadge = h.node('entries').querySelectorAll('.entry').map(r => r.querySelector('.entry-places')).find(Boolean);
  assert.ok(placeBadge);
  await placeBadge.events.click();
  const placeRows = h.node('modal-body').querySelectorAll('.place-row');
  assert.ok(placeRows.length >= 2);
  assert.ok(placeRows.every(r => {
    const thumb = r.querySelector('.place-thumb');
    return thumb?.tagName === 'img';
  }));
  assert.ok(placeRows.some(r => r.querySelector('.playlist-lock-badge')));
});

test('同じ階層への遷移ポップオーバーでかな・カナ・大小文字区別なしの検索と上下キー・Enter移動ができる', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  const s = h.store;
  s.Apply({ type: 'create', name: 'Purple Software', parentId: ids.parent });
  const purple = s.data.activePlaylistId;
  s.Apply({ type: 'select', playlistId: ids.a });
  h.emit('state', s.Snapshot());

  await h.node('breadcrumb').querySelector('.crumb-jump').events.click();
  const menu = h.document.body.querySelector('.crumb-jump-menu');
  const search = menu.querySelector('.crumb-jump-search');
  assert.ok(search);
  assert.equal(h.document.activeElement, search);

  // ひらがな入力「さくらの刻」でカタカナ混在名「サクラノ刻」に一致する
  search.value = 'さくらの刻';
  search.events.input({ isComposing: false });
  assert.deepEqual(menu.querySelectorAll('.crumb-jump-item').map(i => i.dataset.playlistId), [ids.b]);

  // 英字小文字「purple」で「Purple Software」に一致し、Enterで移動できる
  search.value = 'purple';
  search.events.input({ isComposing: false });
  assert.deepEqual(menu.querySelectorAll('.crumb-jump-item').map(i => i.dataset.playlistId), [purple]);
  search.events.keydown({ key: 'Enter', isComposing: false, preventDefault() {} });
  await new Promise(setImmediate);
  assert.equal(s.data.activePlaylistId, purple);
  assert.equal(h.document.body.querySelector('.crumb-jump-menu'), undefined);

  // クリア後に ArrowDown + Enter で次のリストへ遷移できる
  await h.node('breadcrumb').querySelector('.crumb-jump').events.click();
  const menu2 = h.document.body.querySelector('.crumb-jump-menu');
  const search2 = menu2.querySelector('.crumb-jump-search');
  const ordered = menu2.querySelectorAll('.crumb-jump-item').map(i => i.dataset.playlistId);
  const expectedNext = ordered[(ordered.indexOf(purple) + 1) % ordered.length];
  search2.events.keydown({ key: 'ArrowDown', isComposing: false, preventDefault() {} });
  search2.events.keydown({ key: 'Enter', isComposing: false, preventDefault() {} });
  await new Promise(setImmediate);
  assert.equal(s.data.activePlaylistId, expectedNext);
});

test('再生バーの曲名・経路クリックで別リストやホームから再生中の曲へ移動し一時ハイライトする', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  const s = h.store;
  const entry = s.Playlist(h.id).entries[3];
  h.play(3);
  h.emit('playback', { title: entry.title, paused: false, position: 12, duration: 180 });
  assert.equal(h.node('now-title').classList.contains('jumpable'), true);

  // 別リスト閲覧中に再生バーをクリックすると再生中の曲のリストへ移動しハイライトされる
  await h.run(`Action({type:'select',playlistId:'${ids.b}'})`);
  assert.equal(s.data.activePlaylistId, ids.b);
  await h.node('now-title').onclick();
  assert.equal(s.data.activePlaylistId, h.id);
  assert.equal(h.run('allListsView'), false);
  const row = h.node('entries').querySelectorAll('.entry').find(r => r.dataset.entryId === entry.id);
  assert.ok(row);
  assert.equal(row.classList.contains('reveal-flash'), true);
  h.tick(1900);
  assert.equal(row.classList.contains('reveal-flash'), false);

  // ホーム表示中でも経路クリックで復帰する
  h.node('all-lists').onclick();
  assert.equal(h.run('allListsView'), true);
  await h.node('now-artist').onclick();
  assert.equal(h.run('allListsView'), false);
  assert.equal(s.data.activePlaylistId, h.id);
});

test('曲行の右クリックメニューから次に再生・キュー末尾追加ができ、動画退避と自動クローズが働く', async t => {
  const h = await Harness(t);
  const entry = h.store.Playlist(h.id).entries[2];
  const inserted = [];
  h.api.queueInsert = async (playlistId, entryId, where) => { inserted.push({ playlistId, entryId, where }); return { ok: true }; };
  h.play(0);

  const row = h.node('entries').querySelectorAll('.entry').find(r => r.dataset.entryId === entry.id);
  assert.ok(row);
  row.events.contextmenu({ clientX: 200, clientY: 180, preventDefault() {} });
  const menu = h.document.body.querySelector('.entry-context-menu');
  assert.ok(menu);
  assert.equal(h.bounds.at(-1).visible, false, '右クリックメニュー表示中はネイティブ動画領域を退避する');

  const nextBtn = menu.querySelectorAll('.entry-context-item').find(b => b.textContent.includes('次に再生'));
  assert.ok(nextBtn);
  await nextBtn.events.click();
  assert.deepEqual(inserted, [{ playlistId: h.id, entryId: entry.id, where: 'next' }]);
  assert.equal(h.document.body.querySelector('.entry-context-menu'), undefined);

  row.events.contextmenu({ clientX: 200, clientY: 180, preventDefault() {} });
  const endBtn = h.document.body.querySelector('.entry-context-menu').querySelectorAll('.entry-context-item').find(b => b.textContent.includes('キューの最後に追加'));
  await endBtn.events.click();
  assert.deepEqual(inserted[1], { playlistId: h.id, entryId: entry.id, where: 'end' });

  row.events.contextmenu({ clientX: 200, clientY: 180, preventDefault() {} });
  h.windowEvent('blur');
  assert.equal(h.document.body.querySelector('.entry-context-menu'), undefined);
});

test('再生キューにサムネイル・残り再生時間が表示され、ドラッグ並べ替えでqueueReorderを呼ぶ', async t => {
  const h = await Harness(t);
  const reorders = [];
  h.api.queueReorder = async (from, to) => { reorders.push([from, to]); };
  const entries = h.store.Playlist(h.id).entries;
  entries[1].duration = 125;
  entries[2].duration = 180;
  h.play(0);
  h.emit('queue', {
    playlistId: h.id,
    editableUpcoming: 2,
    repeat: 'off',
    next: { id: entries[1].id, playlistId: h.id, index: 2, title: entries[1].title },
    timeline: {
      history: [],
      current: { id: entries[0].id, playlistId: h.id, title: entries[0].title, duration: 200 },
      upcoming: [
        { id: entries[1].id, playlistId: h.id, title: entries[1].title, duration: 125 },
        { id: entries[2].id, playlistId: h.id, title: entries[2].title, duration: 180 }
      ]
    }
  });
  h.node('up-next-toggle').onclick();
  const box = h.node('queue-timeline');
  assert.match(box.querySelector('.timeline-toolbar').textContent, /これからの予定 2曲 · 残り5分05秒/);
  const futures = box.querySelectorAll('.timeline-future');
  assert.equal(futures.length, 2);
  assert.ok(futures.every(r => r.querySelector('.timeline-thumb')?.tagName === 'img'));
  assert.equal(futures[0].draggable, true);

  futures[0].events.dragstart({ dataTransfer: { setData() {} } });
  futures[1].events.dragover({ preventDefault() {} });
  futures[1].events.drop({ preventDefault() {} });
  await new Promise(setImmediate);
  assert.deepEqual(reorders, [[0, 1]]);
});

test('追加先・移動先・親選択ピッカーにサムネイルが付き、最近使った追加先から選択を切り替えられる', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  // 親選択ピッカーにサムネイルが付く
  h.node('new-list').onclick({ type: 'click' });
  const parentRows = h.node('new-parent').querySelectorAll('.parent-row');
  assert.ok(parentRows.length >= 2);
  assert.ok(parentRows.every(r => r.querySelector('.picker-thumb')?.tagName === 'img'));
  h.run('CloseModal()');

  // URL追加で追加先にサムネイルが付き、追加完了後に最近使った追加先へ記録される
  h.run(`RecordRecentDestinations(['${ids.b}', '${ids.other}'])`);
  h.node('add-url').onclick();
  const destRows = h.node('modal-body').querySelectorAll('.tree-row');
  assert.ok(destRows.length >= 2);
  assert.ok(destRows.every(r => r.querySelector('.picker-thumb')?.tagName === 'img'));
  const chips = h.node('modal-body').querySelectorAll('.recent-dest-chip');
  assert.deepEqual(chips.map(c => c.dataset.playlistId), [ids.b, ids.other]);
  assert.ok(chips.every(c => c.querySelector('.picker-thumb')?.tagName === 'img'));
  assert.equal(chips[0].getAttribute('aria-pressed'), 'false');

  // 最近使った追加先チップを押すとチェックボックスと連動して選択状態になる
  await chips[0].events.click();
  const updatedChip = h.node('modal-body').querySelectorAll('.recent-dest-chip').find(c => c.dataset.playlistId === ids.b);
  assert.equal(updatedChip.getAttribute('aria-pressed'), 'true');
  const checkedValues = h.node('modal-body').querySelectorAll('input:checked').map(i => i.value);
  assert.ok(checkedValues.includes(ids.b));
  h.run('CloseModal()');
});

test('4曲以上あるリストでもホームカードと同階層ポップオーバーは4分割せず単一サムネイル表示になる', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  h.node('all-lists').onclick();
  const homeCard = h.node('home').querySelectorAll('.home-card').find(n => n.dataset.playlistId === h.id);
  assert.equal(homeCard.querySelector('.home-cover-collage'), undefined, '4分割コラージュは表示しない');
  assert.equal(homeCard.querySelector('.home-cover')?.tagName, 'img');
  const otherCard = h.node('home').querySelectorAll('.home-card').find(n => n.dataset.playlistId === ids.other);
  assert.equal(otherCard.querySelector('.home-cover-collage'), undefined);

  const s = h.store;
  s.Apply({ type: 'add', playlistId: ids.a, urls: ['av201', 'av202', 'av203', 'av204'].join('\n') });
  h.emit('state', s.Snapshot());
  await h.run(`OpenPlaylist('${ids.a}')`);
  await h.node('breadcrumb').querySelector('.crumb-jump').events.click();
  const menu = h.document.body.querySelector('.crumb-jump-menu');
  const itemA = menu.querySelectorAll('.crumb-jump-item').find(i => i.dataset.playlistId === ids.a);
  const itemB = menu.querySelectorAll('.crumb-jump-item').find(i => i.dataset.playlistId === ids.b);
  assert.equal(itemA.querySelector('.cover-collage'), undefined);
  assert.equal(itemA.querySelector('.crumb-jump-thumb')?.tagName, 'img');
  assert.equal(itemB.querySelector('.cover-collage'), undefined);
});

test('名前変更・並び替え・階層変更・曲移動・削除の直後にトースト「元に戻す」が出て復元できる', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  const s = h.store;
  const entry0 = s.Playlist(h.id).entries[0];
  const entry1 = s.Playlist(h.id).entries[1];

  // 1) 曲名変更 → 元に戻す
  const origTitle = entry0.title;
  await h.run(`Action({type:'title',playlistId:'${h.id}',entryId:'${entry0.id}',title:'改名テスト'})`);
  assert.equal(s.Entry(h.id, entry0.id).title, '改名テスト');
  let undoBtn = h.node('toast').querySelector('.toast-undo');
  assert.ok(undoBtn);
  await undoBtn.events.click();
  assert.equal(s.Entry(h.id, entry0.id).title, origTitle);

  // 2) 曲の並び替え → 元に戻す
  await h.run(`Action({type:'move',playlistId:'${h.id}',entryId:'${entry0.id}',direction:1})`);
  assert.equal(s.Playlist(h.id).entries[1].id, entry0.id);
  await h.node('toast').querySelector('.toast-undo').events.click();
  assert.equal(s.Playlist(h.id).entries[0].id, entry0.id);
  assert.equal(s.Playlist(h.id).entries[1].id, entry1.id);

  // 3) プレイリストの階層変更 → 元に戻す
  await h.run(`Action({type:'playlist-move',playlistId:'${ids.a}',parentId:null})`);
  assert.equal(s.data.rootPlaylistIds.includes(ids.a), true);
  await h.node('toast').querySelector('.toast-undo').events.click();
  assert.equal(s.Playlist(ids.parent).childIds.includes(ids.a), true);

  // 4) 曲の移動（TransferEntry）→ 元に戻す
  h.api.transferEntry = async action => s.Transfer(action);
  h.run(`TransferEntry('${h.id}', ${JSON.stringify({ ...s.Entry(h.id, entry0.id), playlistId: h.id })})`);
  h.node('transfer-mode').value = 'move';
  const boxOther = h.node('modal-body').querySelectorAll('input').find(i => i.value === ids.other);
  boxOther.checked = true; boxOther.onchange();
  await h.submit();
  assert.equal(s.Playlist(h.id).entries.some(e => e.id === entry0.id), false);
  assert.equal(s.Playlist(ids.other).entries.length, 1);
  await h.node('toast').querySelector('.toast-undo').events.click();
  assert.equal(s.Playlist(h.id).entries[0].url, entry0.url);
  assert.equal(s.Playlist(ids.other).entries.length, 0);

  // 5) 曲の削除 → trashRestore 経由の「元に戻す」
  const trashItems = [];
  const origAction = h.api.action;
  h.api.trashList = async () => [...trashItems];
  h.api.trashRestore = async ids => {
    for (const id of [ids].flat()) {
      const idx = trashItems.findIndex(x => x.id === id);
      if (idx < 0) continue;
      const [restored] = trashItems.splice(idx, 1);
      s.Playlist(restored.playlistId).entries.unshift(restored.entry);
    }
    return [...trashItems];
  };
  h.api.action = async action => {
    if (action.type === 'remove') {
      const removed = structuredClone(s.Entry(action.playlistId, action.entryId));
      trashItems.push({ id: 'trash-1', playlistId: action.playlistId, entry: removed });
    }
    return origAction(action);
  };
  const target = s.Playlist(h.id).entries[0];
  await h.run(`Action({type:'remove',playlistId:'${h.id}',entryId:'${target.id}'})`);
  assert.equal(s.Playlist(h.id).entries.some(e => e.id === target.id), false);
  await h.node('toast').querySelector('.toast-undo').events.click();
  assert.equal(s.Playlist(h.id).entries.some(e => e.id === target.id), true);
});

test('右クリックメニューからリンク切れURL差し替えモーダルを開き、メタデータ維持で差し替えできる', async t => {
  const h = await Harness(t), ids = ParentTree(h);
  const s = h.store;
  const entry = s.Playlist(h.id).entries[0];
  s.Apply({ type: 'add', playlistId: ids.other, urls: entry.url });
  h.emit('state', s.Snapshot());

  const calls = [];
  h.api.replaceEntryURL = async payload => {
    calls.push(payload);
    const state = s.Apply({ type: 'replace-url', playlistId: payload.playlistId, entryId: payload.entryId, url: payload.url, applyAll: payload.applyAll });
    return { state, replacedCount: 2, transferredCounts: 5, transferredFavorite: true };
  };

  const row = h.node('entries').querySelectorAll('.entry').find(r => r.dataset.entryId === entry.id);
  row.events.contextmenu({ clientX: 180, clientY: 160, preventDefault() {} });
  const replaceItem = h.document.body.querySelector('.entry-context-menu').querySelectorAll('.entry-context-item').find(b => b.textContent.includes('URLを差し替え'));
  assert.ok(replaceItem);
  await replaceItem.events.click();
  assert.equal(h.node('modal-title').textContent, 'リンク切れURLを差し替え');
  assert.equal(h.node('replace-url-all').checked, true);
  h.node('replace-url-input').value = 'https://www.bilibili.com/video/BV1zz411c7mD/';
  await h.submit();
  assert.equal(calls.length, 1);
  assert.equal(calls[0].applyAll, true);
  assert.equal(s.Entry(h.id, entry.id).videoId, 'BV1zz411c7mD');
  assert.equal(s.Playlist(ids.other).entries[0].videoId, 'BV1zz411c7mD');
  assert.match(h.node('toast').textContent, /2箇所のURLを差し替えました/);
});

test('一括で外した曲の「元に戻す」は画面の状態を壊さず、戻せなかった件数も知らせる', async t => {
  const h = await Harness(t), s = h.store, list = s.Playlist(h.id), original = list.entries.map(e => e.id), kept = [];
  s.options.trash = items => kept.push(...items);
  h.api.trashList = async () => kept.map(item => ({ id: item.id, label: item.label }));
  h.node('entries').before = bar => { h.nodes.set(bar.id, bar); for (const n of bar.querySelectorAll('*')) if (n.id) h.nodes.set(n.id, n); };
  let refuse = 0;
  // 本体の trash:restore と同じく、残っている保管の一覧（配列）を返す
  h.api.trashRestore = async ids => {
    assert.ok(Array.isArray(ids), '1回の呼び出しでまとめて戻す');
    const items = kept.filter(item => ids.includes(item.id)).slice(refuse);
    s.Apply({ type: 'restore', items });
    for (const item of items) kept.splice(kept.indexOf(item), 1);
    return kept.map(item => ({ id: item.id }));
  };
  const removeThree = async () => {
    h.run(`SetSelectionMode(true); for (const e of state.playlists.find(p => p.id === '${h.id}').entries.slice(1, 4)) selectedEntries.set(e.id, { playlistId: '${h.id}', entryId: e.id }); BulkRemove()`);
    await h.submit();
    assert.equal(s.Playlist(h.id).entries.length, original.length - 3);
    await h.node('toast').querySelector('.toast-undo').events.click();
  };
  await removeThree();
  assert.deepEqual(s.Playlist(h.id).entries.map(e => e.id), original);
  assert.equal(h.run('Array.isArray(state)'), false);
  assert.equal(h.run(`state.playlists.find(p => p.id === '${h.id}').entries.length`), original.length);
  assert.match(h.node('toast').textContent, /3曲を元に戻しました/);
  refuse = 1;
  await removeThree();
  assert.match(h.node('toast').textContent, /2件を元に戻しました。戻せなかった1件/);
});
