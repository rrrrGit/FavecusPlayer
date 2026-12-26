'use strict';
// 画面（src/ui）の操作の試験で共通に使う土台。
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const vm = require('node:vm');
const { appScripts } = require('./source.cjs');
const { CreateDom } = require('./dom.cjs');
const { Store } = require('../../src/core/library/store.cjs');
const { AdditionReview } = require('../../src/core/library/addition-review.cjs');
const { ListArtwork } = require('../../src/ui/list-artwork.js');
const { QueueFollower } = require('../../src/ui/queue-follow.js');
// 実際の画面のコードを簡易DOM（test/support/dom.cjs）につなぐ。寸法は決めた値で、Windowsの描画の確認ではない。
const UI_FILES = ['library-tree.js', 'home-view.js', 'library-search.js', 'tree-view.js', 'parent-picker.js', 'playlist-reader.js', 'keybindings.js', 'queue-drag.js', 'entry-view.js'];
function Seed(store, id) {
  store.Apply({ type: 'add', playlistId: id, urls: Array.from({ length: 12 }, (_, n) => `av${100 + n}`).join('\n') });
  store.Playlist(id).entries.forEach((entry, index) => entry.title = `曲${index + 1}`); store.Save();
}
// seed(store, id) で登録する内容を、api と started（起動時の状態）で main 側の返事を替えられる。
async function Harness(t, { seed = Seed, api: replies = {}, started = {} } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-ui-046-')); t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const store = new Store(root), id = store.data.activePlaylistId;
  seed(store, id);
  const review = new AdditionReview(store), frames = [], errors = [], scrolls = [], bounds = [], calls = [], windowEvents = {}, timers = new Map();
  let now = 0, emit, artworkObserver, homeObserver, searchObserver, timerId = 0;
  const html = fs.readFileSync(path.join(__dirname, '../../src/ui/index.html'), 'utf8'), isRow = node => node.matches('.entry, .playlist-entry');
  const { document, globals } = CreateDom({ html, layout: {
    height: node => isRow(node) ? 60 : 0, scrolled: (_node, top) => scrolls.push(top),
    // ポップアップは、動画の枠（左100〜右600）の外に開いたことにする
    rect: node => { if (node.matches('.popup')) return { top: 40, y: 40, left: 800, x: 800, right: 1000, bottom: 240, width: 200, height: 200 }; if (node.matches('.tree-row')) { const box = node.closest('#playlists'), top = 100 + (box ? box.querySelectorAll('.tree-row').indexOf(node) * 30 - box.scrollTop : 0); return { top, y: top, left: 0, x: 0, right: 218, bottom: top + 30, width: 218, height: 30 }; } const step = node.matches('.parent-row') ? 38 : isRow(node) ? 60 : 0, height = step === 38 ? 38 : 300, top = step ? 100 + node.parentElement.children.indexOf(node) * step - node.parentElement.scrollTop : 100; return { top, y: top, x: 100, left: 100, right: 600, bottom: top + height, width: 500, height }; }
  } });
  const node = name => document.getElementById(name) ?? undefined;
  const api = { resolveURL: async value => { const video = require('../../src/core/bilibili/urls.cjs').ParseBilibili(value); return { kind: 'video', video: { ...video, title: '' }, sources: [] }; }, state: async () => ({ state: store.Snapshot(), current: null, playback: null, statuses: {}, foreground: true, accounts: { bilibili: { loggedIn: true } }, version: '0.4.6', platform: 'win32', ...started }),
    entryThumbnail: async () => null, preferSaved: async value => ({ preferSaved: value }), accounts: async () => ({ bilibili: { loggedIn: true } }), lan: async () => ({ available: true, enabled: false, running: false, error: '', code: null, sending: false, sent: 0, lastAt: 0 }), onEvent: cb => emit = cb, bounds: value => bounds.push(value), action: async value => store.Apply(value),
    prepareAdd: value => { calls.push(structuredClone(value)); return review.Prepare(value); }, commitAdd: (id, selected) => review.Commit(id, selected), cancelAdd: async id => review.Cancel(id), outputGet: async () => '', cancelDownloadEstimate: async () => {}, ...replies };
  const context = { ...globals, window: { innerWidth: 1280, innerHeight: 800, addEventListener: (name, fn) => windowEvents[name] = fn, favecusApp: api, FavecusQueueFollow: { QueueFollower }, FavecusListArtwork: { ListArtwork }, FavecusTransport: require('../../src/ui/transport-model.js') },
    Date: class extends Date { static now() { return now; } }, requestAnimationFrame: fn => frames.push(fn),
    IntersectionObserver: class { constructor(callback, options) { this.callback = callback; this.options = options; this.items = new Set(); if (options.threshold === 0 && options.root === node('entries')) artworkObserver = this; if (options.threshold === 0 && options.root === node('home')) { if (homeObserver) searchObserver = this; else homeObserver = this; } } observe(item) { this.items.add(item); } unobserve(item) { this.items.delete(item); } disconnect() { this.items.clear(); } },
    ResizeObserver: class { observe() {} }, setTimeout: (fn, ms) => { const id = ++timerId; timers.set(id, { fn, at: now + ms }); return id; }, clearTimeout: id => timers.delete(id), console: { error: e => errors.push(e) } };
  vm.createContext(context);
  for (const file of UI_FILES) vm.runInContext(fs.readFileSync(path.join(__dirname, '../../src/ui', file), 'utf8').replace('})(globalThis)', '})(window)'), context);
  for (const script of appScripts()) vm.runInContext(script, context); await new Promise(setImmediate);
  const flush = () => { while (frames.length) frames.shift()(); };
  flush(); assert.equal(errors.length, 0);
  return { store, id, api, review, errors, artworkObserver, homeObserver, searchObserver, scrolls, bounds, calls, html, document, surfaces: document.querySelectorAll('.sidebar, main, .transport, .titlebar'), windowEvent: name => windowEvents[name]?.(), flush, run: code => vm.runInContext(code, context), emit: (type, value) => emit({ type, value }), advance: ms => now += ms,
    play(index) { const entry = store.Playlist(id).entries[index]; emit({ type: 'current', value: { source: entry.type, playlistId: id, entryId: entry.id, entry } }); }, node, submit: () => vm.runInContext('PerformModal(submitModal, true)', context), tick(ms) { now += ms; for (const [id, timer] of [...timers]) if (timer.at <= now) { timers.delete(id); timer.fn(); } },
    // いま開いている独自のポップアップと、その中の項目・選択肢・スイッチ
    popup: () => document.querySelector('.popup'), item: text => document.querySelectorAll('.popup .popup-item').find(button => button.textContent.includes(text)), chip: text => document.querySelectorAll('.popup .chip').find(button => button.textContent === text),
    row: text => document.querySelectorAll('.set-row').find(row => row.querySelector('.set-label')?.textContent === text), setting: (text, value) => { const input = document.querySelectorAll('.set-row').find(row => row.querySelector('.set-label')?.textContent === text).querySelector('input, select'); if (input.type === 'checkbox') input.checked = value; else input.value = value; return input.onchange(); } };
}
// URLを入れて、自動の確認（入力が止まって0.6秒後）が終わるまで待つ。
async function EnterURL(h, value) { h.node('url-input').value = value; h.node('url-input').oninput(); h.tick(600); await new Promise(setImmediate); }
module.exports = { Harness, EnterURL };
