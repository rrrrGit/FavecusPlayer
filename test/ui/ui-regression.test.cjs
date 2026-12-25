'use strict';
// PC UI 回帰テスト（通知レイアウト・3点メニュー・複数選択・モーダルガード・CSP/CSS不変条件）。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { readMain, readApp } = require('../support/source.cjs');
const { Harness } = require('../support/ui-harness.cjs');

const root = path.join(__dirname, '../..');
const read = file => fs.readFileSync(path.join(root, file), 'utf8');
// 2曲のリストと、空の「移動先」で始める。
async function TwoLists(t, options = {}) {
  let second;
  const h = await Harness(t, { ...options, seed(store, id) {
    store.Apply({ type: 'add', playlistId: id, urls: 'av100\nav101' }); store.Apply({ type: 'create', name: '移動先' }); second = store.data.activePlaylistId; store.Apply({ type: 'select', playlistId: id });
  } });
  return Object.assign(h, { second });
}

test('PC UI/main static invariants: CSP no inline style, Settings back wiring, CSS layout, and filtered resume/favorites emits', () => {
  for (const file of fs.readdirSync(path.join(root, 'src/ui/app'))) assert.doesNotMatch(read(`src/ui/app/${file}`), /<[^>]*\bstyle\s*=/i, `${file}：CSPで効かない書き方`);
  assert.match(read('src/ui/app/04-settings.js'), /function SettingsPage\([\s\S]*?OpenModal\(title, box, null, '', Settings\)/, '設定の各ページから、設定へ戻れる');

  const css = read('src/ui/style.css');
  assert.match(css, /grid-template-columns:[\s\S]*?236px;/);
  assert.match(css, /\.transport-volume input\s*\{\s*width:\s*150px;/);
  assert.match(css, /\.popup\s*\{[^}]*position:\s*fixed/);
  for (const cssFile of ['src/ui/style.css', 'src/ui/browse.css', 'src/ui/mini.css']) {
    assert.doesNotMatch(read(cssFile), /:favecus-visible/);
  }

  const main = readMain();
  assert.match(main, /function ResumeOffer\(\)[\s\S]*?ArrangedEntries\(saved\.scope\)/);
  assert.match(main, /function MiniState\(\)[\s\S]*?ArrangedEntries\(list\.id\)\.length/);
  assert.match(main, /if \(command === 'toggle' && !current\)[\s\S]*?ArrangedEntries\(list\.id\)\.length/);
  assert.match(main, /function SyncPlayingQueue\(notify = true\)[\s\S]*?Emit\('queue', QueueState\(\)\)/);
  assert.match(main, /onApplied:[\s\S]*?Emit\('favorites', FavoriteIds\(\)\)/);
  assert.match(main, /function RememberVideo[\s\S]*?Emit\('favorites', FavoriteIds\(\)\)/);
  assert.match(main, /Handle\('library:favorite-many',[\s\S]*?S\.favorites\.SetMany\(/);
  assert.match(main, /Handle\('trash:restore',[\s\S]*?Emit\('favorites', FavoriteIds\(\)\)/);
});

test('PC UI bulk selection resets on navigation, the play record draws its graph, and modal guards prevent stale renders', async t => {
  let finishStatus; const status = new Promise(resolve => { finishStatus = resolve; });
  const h = await TwoLists(t, { api: {
    stats: async () => ({ total: 3, totalSeconds: 90, months: [{ month: '2026-10', plays: 1, seconds: 45 }, { month: '2026-11', plays: 2, seconds: 60 }, { month: '2026-12', plays: 0, seconds: 0 }], thisMonthTop: [], top: [{ title: '<b>曲</b>', count: 2 }] }),
    sync: async command => command.action === 'status' ? status : {},
    resolveURL: async () => ({ kind: 'playlist', sources: [{ kind: 'parts', url: 'https://www.bilibili.com/video/BV1x/', title: 'テスト' }] }),
  } });
  h.run('SetSelectionMode(true); BulkSelectAll();'); assert.equal(h.run('selectedEntries.size'), 2);
  await h.run(`Action({ type: 'select', playlistId: '${h.second}' })`);
  assert.equal(h.run('selectionMode'), false); assert.equal(h.run('selectedEntries.size'), 0); assert.equal(h.node('bulk-bar').classList.contains('hidden'), true);
  h.run('SetSelectionMode(true); BulkSelectAll(); allListsView = true; Render();'); assert.equal(h.run('selectionMode'), false); assert.equal(h.run('selectedEntries.size'), 0);

  h.run('StatsSettings()'); await new Promise(setImmediate); const bars = () => h.node('modal-body').querySelectorAll('.stat-month i').map(n => n.style.height), chip = text => h.node('modal-body').querySelectorAll('.chip').find(n => n.textContent === text);
  assert.deepEqual(bars(), ['50px', '100px', '0px']); await chip('時間').click(); assert.deepEqual(bars(), ['75px', '100px', '0px']);
  assert.match(h.node('modal-body').textContent, /まだ記録がありません/); await chip('すべて').click(); assert.equal(h.node('modal-body').querySelector('.stat-title').textContent, '<b>曲</b>'); assert.equal(h.node('modal-back').classList.contains('hidden'), false);

  h.run('SyncSettings()'); h.run("OpenModal('別の設定', '<p>other</p>')");
  finishStatus({ enabled: false, configured: false, signedIn: false, email: 'a@b.c', url: 'https://x.supabase.co' }); await new Promise(setImmediate);
  assert.equal(h.node('modal-title').textContent, '別の設定'); assert.equal(h.node('toast').classList.contains('hidden'), true); assert.equal(h.errors.length, 0);

  // 追加先を選んでいなくても、再生リストのURLなら、曲を選ぶ画面へ進む。
  h.run('AddURL()'); const check = h.node('modal-body').querySelector('.destination-choices input'); check.checked = false; check.onchange();
  h.node('url-input').value = 'https://www.bilibili.com/video/BV1x/?p=1'; h.node('url-input').oninput(); h.tick(600); await new Promise(setImmediate);
  assert.equal(h.node('modal-title').textContent, '再生リストURLから追加');
});

test('PC UI transport menu, modalEpoch, reorder handles in a sorted list, and a cancelled bulk copy', async t => {
  const commands = [], speeds = [], sleeps = []; let entry;
  const h = await TwoLists(t, { started: { speed: 1.5, sleep: { mode: 'song' } }, api: {
    command: async value => commands.push(value), speed: async value => { speeds.push(value); return value; },
    sleepTimer: async value => { sleeps.push(value); return value.minutes ? { mode: 'minutes', minutes: value.minutes, deadline: value.minutes * 60000 } : { mode: 'off' }; },
  } });
  entry = h.store.Playlist(h.id).entries[0]; const more = h.node('transport-more');
  assert.match(more.title, /この曲の終わり.*1\.5倍/); assert.equal(more.classList.contains('enabled'), true);
  more.onclick(); assert.equal(h.item('再生を停止').disabled, true, '再生していない間は、止められない'); h.run('ClosePopup()');
  h.emit('current', { source: 'bilibili', entryId: entry.id, playlistId: h.id, entry }); more.onclick();
  assert.equal(more.getAttribute('aria-expanded'), 'true'); assert.equal(h.chip('この曲の終わり').getAttribute('aria-pressed'), 'true'); assert.equal(h.chip('1.5倍').getAttribute('aria-pressed'), 'true');
  h.document.events.pointerdown({ target: h.chip('2倍') }); await h.chip('2倍').click(); assert.deepEqual(speeds, [2]); assert.ok(h.popup(), '続けて選べるように、開いたままにする'); assert.match(more.title, /2倍/);
  await h.chip('30分').click(); await new Promise(setImmediate); assert.equal(JSON.stringify(sleeps), '[{"minutes":30}]'); assert.equal(h.chip('30分').getAttribute('aria-pressed'), 'true'); assert.match(h.popup().textContent, /残り30分/);
  h.document.events.pointerdown({ target: h.document.body }); assert.equal(h.popup(), null); assert.equal(more.getAttribute('aria-expanded'), 'false');
  more.onclick(); await h.item('再生を停止').click(); assert.equal(h.popup(), null); assert.deepEqual(commands, ['stop']);

  h.run("OpenModal('テスト', '<p>hi</p>')"); const epoch = h.run('modalEpoch'); h.run('CloseModal()'); assert.equal(h.run('modalEpoch'), epoch + 1);

  h.api.listStats = async () => ({}); h.run(`listViews = { '${h.id}': { sort: 'count-desc', favorite: 'any', played: 'any' } }; Render()`); await new Promise(setImmediate);
  const handles = h.node('entries').querySelectorAll('.entry-number'); assert.ok(handles.length > 0); assert.ok(handles.every(node => node.disabled), '並べ替えている間は、手で動かせない');

  h.run(`SetSelectionMode(true); selectedEntries.set('${entry.id}', { playlistId: '${h.id}', entryId: '${entry.id}' }); UpdateBulkBar(); AddSelected = async () => false;`); await h.node('bulk-move').click();
  const target = h.node('modal-body').querySelectorAll('input').find(n => n.value === h.second); target.checked = true; target.onchange?.(); await h.submit(); assert.equal(h.run('selectedEntries.size'), 1);
});

test('notice appearance and dismissal update video bounds, stack up to 3 lines, and replace the timeout', () => {
  const renderer = readApp();
  const fnSource = name => {
    const start = renderer.indexOf(`function ${name}(`);
    assert.ok(start >= 0);
    return renderer.slice(start, renderer.indexOf('\n}', start) + 2);
  };
  const hidden = new Set(['hidden']), sent = [], timers = new Map();
  let nextTimer = 0;
  const elements = {
    modal: { open: false },
    toast: { textContent: '', classList: { add: x => hidden.add(x), remove: x => hidden.delete(x) } },
    'player-slot': { getBoundingClientRect: () => ({ x: 100, y: 120, width: 500, height: hidden.has('hidden') ? 400 : 320 }) },
  };
  const context = {
    Date, $: id => elements[id], api: { bounds: b => sent.push(b) },
    HasView: () => true, PopupCovers: slot => { assert.equal(slot.x, 100); return context.covered; }, covered: false, allListsView: false, state: { settings: { thumbnailMode: false } },
    clearTimeout: id => timers.delete(id),
    setTimeout: (callback, delay) => { assert.equal(delay, 7000); const id = ++nextTimer; timers.set(id, callback); return id; },
  };
  vm.createContext(context);
  vm.runInContext(`let toastTimer; const toastLog = []; ${fnSource('SendBounds')} ${fnSource('Toast')}`, context);
  vm.runInContext('SendBounds()', context);
  assert.equal(sent.at(-1).height, 400);
  context.message = '外部ページは上部の「ブラウザーで開く」から開けます。';
  vm.runInContext('Toast(message)', context);
  assert.equal(sent.at(-1).height, 320);
  assert.equal(sent.at(-1).visible, true);
  assert.equal(elements.toast.textContent, context.message);
  const first = context.message;
  context.message = '新しい案内 中文 <img src=x>';
  vm.runInContext('Toast(message)', context);
  assert.equal(timers.size, 1);
  assert.equal(elements.toast.textContent, `${first}\n${context.message}`);
  vm.runInContext('Toast(message)', context);
  assert.equal(elements.toast.textContent, `${first}\n${context.message}`);
  for (const extra of ['3件目', '4件目']) { context.message = extra; vm.runInContext('Toast(message)', context); }
  assert.equal(elements.toast.textContent.split('\n').length, 3);
  assert.ok(elements.toast.textContent.endsWith('4件目'));
  [...timers.values()][0]();
  assert.equal(sent.at(-1).height, 400);
  assert.ok(hidden.has('hidden'));
  context.state.settings.thumbnailMode = true; vm.runInContext('Toast(message)', context); assert.equal(sent.at(-1).visible, false);
  context.state.settings.thumbnailMode = false; context.allListsView = true; vm.runInContext('Toast(message)', context); assert.equal(sent.at(-1).visible, false);
  context.allListsView = false; context.covered = true; vm.runInContext('Toast(message)', context); assert.equal(sent.at(-1).visible, false);
  context.covered = false; context.api = undefined; vm.runInContext('Toast(message)', context);
});

test('icons are SVG, native confirm() is not used, recent destinations are not duplicated, and keys stay inside the list switcher', async t => {
  const html = read('src/ui/index.html');
  assert.doesNotMatch(html, /[⚙🔒⏭]/u); for (const name of ['settings', 'sort', 'unlock', 'lock']) assert.match(html + read('src/ui/app/06-navigation-menus.js') + readApp(), new RegExp(`icons\\.svg#${name}|'${name}'`), name);
  // 画面で使うアイコンは、すべて icons.svg にある。
  const symbols = new Set([...read('src/ui/icons.svg').matchAll(/<symbol id="([^"]+)"/g)].map(m => m[1])), app = readApp();
  for (const [, name] of [...html.matchAll(/icons\.svg#([\w-]+)/g), ...app.matchAll(/icons\.svg#([\w-]+)/g), ...app.matchAll(/\bIcon\('([\w-]+)'\)/g), ...app.matchAll(/\bicon: '([\w-]+)'/g)]) assert.ok(symbols.has(name), `icons.svg に ${name} がありません`);
  for (const file of fs.readdirSync(path.join(root, 'src/ui/app'))) assert.doesNotMatch(read(`src/ui/app/${file}`), /\bconfirm\s*\(/, `${file} should not call native confirm()`);

  // 最近使った追加先を押しても、選択肢の中のチェックボックスは増えない
  const h = await TwoLists(t); h.run(`RecordRecentDestinations(['${h.second}']); AddURL();`);
  const choices = h.node('modal-body').querySelector('.destination-choices'), before = choices.querySelectorAll('input').length;
  await h.node('modal-body').querySelector('.recent-dest-chip').click();
  assert.equal(choices.querySelectorAll('input').length, before); assert.equal(choices.querySelectorAll('input').find(i => i.value === h.second).checked, true); h.run('CloseModal()');

  // 階層の切り替えの検索欄で押した上下キーは、外の処理へ渡さない
  let stopped = false;
  h.run(`OpenCrumbPopup($('list-menu'), ['${h.id}', '${h.second}'], '${h.id}')`);
  h.document.querySelector('.crumb-jump-search').events.keydown({ key: 'ArrowDown', isComposing: false, preventDefault() {}, stopPropagation() { stopped = true; } });
  assert.equal(stopped, true); h.windowEvent('resize'); assert.equal(h.document.querySelector('.crumb-jump-menu'), null);
});
