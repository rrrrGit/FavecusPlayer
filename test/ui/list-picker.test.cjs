'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const { Harness, EnterURL } = require('../support/ui-harness.cjs');
const { ParseBilibili } = require('../../src/core/bilibili/urls.cjs');
// 追加元・追加先の選択と、設定の保存の試験。3つのリスト（曲A・曲B／曲C／空）で始める。レイアウトやWindowsの実描画は検証しない。
async function Lists(t) {
  let source, a, target;
  const h = await Harness(t, { seed(store, id) {
    source = id; store.Apply({ type: 'add', playlistId: source, urls: 'av123\nav456' });
    store.Apply({ type: 'title', playlistId: source, entryId: store.Playlist(source).entries[0].id, title: 'TEST 曲A' });
    store.Apply({ type: 'title', playlistId: source, entryId: store.Playlist(source).entries[1].id, title: '曲B' });
    store.Apply({ type: 'create', name: 'A' }); a = store.data.activePlaylistId; store.Apply({ type: 'add', playlistId: a, urls: 'av789', title: '曲C' });
    store.Apply({ type: 'create', name: '新しいリスト' }); target = store.data.activePlaylistId;
  } });
  h.api.action = async action => { h.calls.push(structuredClone(action)); return h.store.Apply(action); };
  return Object.assign(h, { source, a, target, title: () => h.node('modal-title').textContent, destinations: () => h.node('modal-body').querySelector('.destination-choices').querySelectorAll('input') });
}
const check = (input, value) => { input.checked = value; input.onchange(); };

test('existing-list picker preserves multi-song selection across lists and defaults only the current destination', async t => {
  const h = await Lists(t), songs = () => h.node('existing-tracks').querySelectorAll('input'); h.run('ExistingTracks()');
  assert.deepEqual(h.destinations().filter(x => x.checked).map(x => x.value), [h.target]);
  assert.equal(songs().length, 2); check(songs()[0], true);
  const chooseSource = id => h.node('existing-source').querySelectorAll('.parent-row').find(n => n.dataset.playlistId === id).querySelector('.parent-name').click();
  chooseSource(h.a); check(songs()[0], true); assert.match(h.node('existing-count').textContent, /2曲/);
  chooseSource(h.source); assert.equal(songs()[0].checked, true);
  assert.deepEqual(h.destinations().filter(x => !x.disabled).map(x => x.value), [h.target], '曲の元のリストは、追加先に選べない');
  await h.submit();
  assert.equal(h.calls.at(-1).type, 'add-existing'); assert.deepEqual(h.calls.at(-1).destinationIds, [h.target]);
  assert.deepEqual(h.store.Playlist(h.target).entries.map(e => e.title), ['TEST 曲A', '曲C']); assert.equal(h.store.Playlist(h.a).entries.length, 1); assert.equal(h.node('modal').open, false);
});
test('URL additions use checkboxes and keep the modal open if no destination is selected', async t => {
  const h = await Lists(t); h.run('AddURL()'); await EnterURL(h, 'av999'); h.node('url-title').value = '[ニコカラ] 新曲';
  for (const x of h.destinations()) if (x.checked) check(x, false);
  await h.submit(); assert.equal(h.node('modal').open, true); assert.equal(h.calls.length, 0); assert.match(h.node('modal-notice').textContent, /追加先/);
  for (const id of [h.a, h.target]) check(h.destinations().find(x => x.value === id), true);
  await h.submit(); assert.equal(h.store.Playlist(h.a).entries.at(-1).title, '新曲'); assert.equal(h.store.Playlist(h.target).entries[0].title, '新曲');
});
test('settings show the same groups as the iPhone app, and each change is saved at once without touching other settings', async t => {
  const h = await Lists(t), open = id => h.document.querySelector(`[data-setting=${id}]`).click(), settings = () => h.store.data.settings; h.run('Settings()');
  const groups = h.node('settings-sections').children;
  assert.deepEqual(groups.map(g => [g.querySelector('h3').textContent, ...g.querySelectorAll('button').map(b => b.dataset.setting)]), [
    ['アカウントと連携', 'bilibili', 'sync', 'discord'], ['再生と表示', 'playback', 'downloads', 'display', 'keys'],
    ['ライブラリ', 'stats', 'autolist', 'title-words', 'audit', 'transfer', 'trash'], ['アプリ', 'release', 'help'],
  ]);
  assert.equal(h.node('modal-submit').classList.contains('hidden'), true, 'まとめて保存するボタンは置かない'); const before = structuredClone(settings());
  await open('discord'); assert.equal(h.title(), 'Discord'); assert.equal(h.node('modal-back').classList.contains('hidden'), false); assert.equal(h.calls.length, 0, '開いただけでは保存しない');
  await h.setting('Application ID', '123456789012345678'); await h.setting('再生中の曲をDiscordに表示する', true);
  assert.deepEqual(h.calls.map(c => c.settings), [{ discordClientId: '123456789012345678' }, { discordEnabled: true }], '変えた項目だけを送る');
  await h.node('modal-back').click(); assert.equal(h.title(), '設定');
  await open('display'); await h.setting('幅', '460'); await h.setting('切り替えるまでの時間', '15'); await h.setting('使っていない間はサムネイル表示にする', false);
  assert.equal(h.row('切り替えるまでの時間').querySelector('select').disabled, true);
  assert.deepEqual(settings(), { ...before, discordClientId: '123456789012345678', discordEnabled: true, taskbarWidth: 460, autoThumbnailMinutes: 15, autoThumbnailEnabled: false });
  await h.node('modal-back').click(); assert.equal(h.title(), '設定'); h.run('CloseModal()'); assert.equal(h.node('modal').open, false);
});
test('an invalid value is reported and not saved; adding a phrase applies immediately and can be undone', async t => {
  const h = await Lists(t); h.run('DiscordSettings()'); await h.setting('Application ID', 'invalid'); await new Promise(setImmediate);
  assert.equal(h.title(), 'Discord'); assert.equal(h.store.data.settings.discordClientId, ''); assert.equal(h.row('Application ID').querySelector('input').value, 'invalid', '直せるように、入力は残す'); assert.match(h.node('modal-notice').textContent, /Application ID/);
  h.run('TitleWordsSettings()'); const input = h.node('modal-body').querySelector('input'), add = h.node('modal-body').querySelectorAll('button').find(b => b.textContent === '追加');
  input.value = 'TEST'; input.oninput(); assert.match(h.node('modal-body').textContent, /1曲の名前が変わります/, '追加する前に、変わる曲の数を知らせる');
  await add.click(); await new Promise(setImmediate); assert.equal(h.store.Playlist(h.source).entries[0].title, '曲A'); assert.ok(h.store.data.settings.titleCleanupWords.includes('TEST')); assert.match(h.node('modal-notice').textContent, /1曲の名前を変えました/);
  await h.node('modal-notice').querySelector('button').click(); await new Promise(setImmediate); assert.equal(h.store.Playlist(h.source).entries[0].title, 'TEST 曲A'); assert.ok(!h.store.data.settings.titleCleanupWords.includes('TEST'));
  await h.node('modal-back').click(); assert.equal(h.title(), '設定');
});
test('closing while a settings save is pending does not reopen it on completion; cancelled file selection can retry', async t => {
  const h = await Lists(t); let finish, asked = 0;
  h.api.action = action => new Promise(resolve => { finish = () => resolve(h.store.Apply(action)); });
  h.run('DisplaySettings()'); void h.setting('幅', '470'); h.run('CloseModal()'); finish(); await new Promise(setImmediate); assert.equal(h.node('modal').open, false); assert.equal(h.store.data.settings.taskbarWidth, 470);
  h.api.prepareFiles = async () => { asked++; return null; }; h.run('AddLocalFiles()'); await h.submit(); assert.equal(asked, 1); assert.equal(h.node('modal').open, true); assert.equal(h.node('modal-submit').disabled, false); await h.submit(); assert.equal(asked, 2);
});
test('duplicate checkboxes start unchecked, selected duplicates can be added, and cancel abandons normal rows too', async t => {
  const h = await Lists(t), checks = () => h.node('duplicate-list').querySelectorAll('input'); h.run('ExistingTracks()');
  await h.run(`AddSelected({ type: 'add', urls: 'av123\\nav456\\nav999' }, ['${h.source}'])`);
  assert.equal(h.title(), '重複している曲'); assert.equal(checks().length, 2); assert.ok(checks().every(c => !c.checked));
  assert.equal(h.store.Playlist(h.source).entries.length, 2); h.run('CloseModal()'); await new Promise(setImmediate); assert.equal(h.review.plans.size, 0);
  h.run('ExistingTracks()'); await h.run(`AddSelected({ type: 'add', urls: 'av123\\nav456' }, ['${h.source}'])`); assert.equal(h.node('modal-submit').disabled, true, '追加する曲が無い間は、押せない');
  await h.node('duplicate-all').click(); assert.ok(checks().every(c => c.checked)); await h.node('duplicate-none').click(); check(checks()[1], true);
  await h.submit(); assert.equal(h.node('modal').open, false); assert.equal(h.store.Playlist(h.source).entries.length, 3);
  assert.equal(h.store.Playlist(h.source).entries.at(-1).videoId, 'av456'); assert.equal(h.review.plans.size, 0);
});
test('a late duplicate check after closing never adds rows or reopens the dialog', async t => {
  const h = await Lists(t); let finish;
  h.api.prepareAdd = action => new Promise(resolve => { finish = async () => resolve(await h.review.Prepare(action)); });
  h.run('AddURL()'); await EnterURL(h, 'av999'); const pending = h.submit();
  h.run('CloseModal()'); await finish(); await pending;
  assert.equal(h.node('modal').open, false); assert.equal(h.store.Playlist(h.target).entries.length, 0); assert.equal(h.review.plans.size, 0);
});
test('URL classification is explicit and a stale network response cannot reopen a closed dialog', async t => {
  const h = await Lists(t); let finish;
  h.api.resolveURL = value => new Promise(resolve => { finish = () => resolve({ kind: 'video', video: { ...ParseBilibili(value), title: '取得名', duration: 233 }, sources: [] }); });
  h.run('AddURL()'); await EnterURL(h, 'av999'); assert.equal(h.node('modal-submit').disabled, true, '確認が終わるまで、追加できない');
  h.run('CloseModal()'); finish(); await new Promise(setImmediate);
  assert.equal(h.node('modal').open, false); assert.equal(h.store.Playlist(h.target).entries.length, 0);
});
