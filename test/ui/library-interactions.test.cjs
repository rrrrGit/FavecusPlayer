'use strict';
const { test } = require('node:test');
const { Harness, EnterURL } = require('../support/ui-harness.cjs');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
function SingleDownloadAPI(h) {
  const started = [], estimates = [], value = { id: 'single-estimate', total: 1, skipped: 0, unknown: 0, fileBytes: 1048576, requiredBytes: 2097152, secondsMin: 1, secondsMax: 10 };
  h.api.downloads = async () => ({}); h.api.cancelDownloadEstimate = async () => {};
  h.api.estimateDownload = async input => { estimates.push({ ...input }); return value; };
  h.api.downloadPlaylist = async input => { started.push({ ...input }); return { job: { ...input, playlistName: '曲の保存先', status: 'running', total: 1, finished: 0, completed: 0, skipped: 0, failed: 0 } }; };
  return { started, estimates, value };
}
const SaveButton = h => h.popup().querySelectorAll('button').find(button => button.textContent === '保存'), CreateButton = h => h.popup().querySelectorAll('button').find(button => button.textContent === '作成');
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
  h.node('all-lists').onclick(); SearchHomeFor(h, '検索用'); const rows = h.node('home').querySelectorAll('.home-result'), badge = n => rows[n].querySelector('.entry-type'); assert.equal(rows.length, 3);
  h.emit('downloads', { available: [{ url: first.url, kind: 'video' }, { url: second.url, kind: 'audio' }] });
  assert.deepEqual(rows.map((_, n) => badge(n).dataset.savedKind), ['video', 'audio', 'missing']);
  assert.deepEqual(rows.map((_, n) => badge(n).textContent), ['', '', 'ファイルなし'], '保存した曲は絵だけで、動画か音声かを分ける'); assert.deepEqual(rows.map((_, n) => badge(n).querySelector('use').getAttribute('href')), ['icons.svg#film', 'icons.svg#note', 'icons.svg#file']);
  h.emit('downloads', { available: [{ url: first.url, kind: 'audio' }, { url: first.url, kind: 'video' }] });
  assert.equal(badge(0).dataset.savedKind, 'both'); assert.equal(badge(1).textContent, '未保存'); assert.equal(badge(1).classList.contains('hidden'), false);
  assert.equal(h.node('home-query').value, '検索用'); assert.equal(h.node('home').querySelectorAll('.home-result')[0], rows[0]);
});
test('067 clearing search restores the home branch, page, scroll and existing tree expansion sets', async t => {
  const h = await Harness(t), s = h.store, template = s.Playlist(h.id);
  for (let n = 0; n < 26; n++) s.data.playlists.push({ ...template, id: `child-${n}`, name: `子${n}`, childIds: [], entries: [] });
  template.childIds = s.data.playlists.slice(1).map(p => p.id); s.data.rootPlaylistIds = [h.id]; h.emit('state', s.Snapshot()); h.node('all-lists').onclick();
  await h.node('home').querySelector('.home-children').events.click(); await h.node('home').querySelector('.home-pager').children.at(-1).events.click();
  h.run(`expandedLists.add('${h.id}'); expandedEntryLists.add('retained/path')`); const box = h.node('home'); box.scrollTop = 123;
  SearchHomeFor(h, '曲1'); assert.equal(box.querySelectorAll('.home-card').length, 0); assert.equal(box.scrollTop, 0);
  SearchHomeFor(h, ''); assert.equal(box.querySelectorAll('.home-card').length, 2); assert.equal(box.scrollTop, 123);
  assert.equal(h.run('homePage'), 1); assert.deepEqual(Array.from(h.run('homePath')), [h.id]); assert.deepEqual(Array.from(h.run('expandedEntryLists')), ['retained/path']); assert.equal(h.run('expandedLists.has(state.activePlaylistId)'), true);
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
  SearchHomeFor(h, '見つからない'); assert.equal(box.querySelectorAll('.home-result').length, 0); assert.match(box.querySelector('.home-empty').textContent, /見つかりませんでした/);
});
test('067 search thumbnails request only visible rows and stop in the background, behind a modal and after clearing', async t => {
  const h = await Harness(t), requests = []; let resolve;
  h.api.entryThumbnail = (...args) => { requests.push(args); return new Promise(done => resolve = done); };
  h.node('all-lists').onclick(); SearchHomeFor(h, '曲1'); const row = h.node('home').querySelector('.home-result'), image = row.querySelector('img');
  assert.equal(requests.length, 0); h.emit('foreground', false); h.searchObserver.callback([{ target: image, isIntersecting: true }]); await new Promise(setImmediate); assert.equal(requests.length, 0);
  h.emit('foreground', true); await new Promise(setImmediate); assert.deepEqual(requests[0], [h.id, h.store.Playlist(h.id).entries[0].id, '*']);
  SearchHomeFor(h, ''); resolve('data:image/png;base64,aWNvbg=='); await new Promise(setImmediate); assert.equal(image.src, 'music.png');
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
  assert.deepEqual(requests.map(r => r.join('|')).sort(), [[h.id, s.Playlist(h.id).entries[0].id, '*'], [child, childEntry.id, '*']].map(r => r.join('|')).sort(), '所属リストのID・範囲*で、先頭曲（自身の先頭、なければ子孫）だけを取得');
  assert.ok(imageOf(h.id).src.startsWith('data:image/png')); assert.equal(imageOf(empty).src, 'music.png', '曲のないリストは音楽アイコンのまま');
  assert.equal(cardOf(empty).querySelector('.home-card-play').hidden, true, '曲のないリストには再生ボタンを出さない');
});
test('067 search defers composition, reports playback failure and keeps the query and result visible', async t => {
  const h = await Harness(t); h.node('all-lists').onclick(); h.node('home-query').value = '曲1'; h.node('home-query').events.input({ isComposing: true });
  assert.equal(h.node('home').querySelectorAll('.home-result').length, 0); h.node('home-query').events.compositionend();
  assert.equal(h.node('home').querySelectorAll('.home-result').length, 4); h.api.play = async () => { throw Error('再生できません'); };
  await h.node('home').querySelector('.play-button').events.click(); assert.equal(h.run('allListsView'), true); assert.equal(h.node('home-query').value, '曲1'); assert.match(h.node('toast').textContent, /再生できません/);
});
function EditEntry(h, playlistId = h.id, index = 0) { h.run(`ClosePopup(); EntryMenu(${JSON.stringify({ ...h.store.Playlist(playlistId).entries[index], playlistId })})`); }
test('067 single download targets the chosen child and part, and starts before its estimate is discarded', async t => {
  const h = await Harness(t), s = h.store, api = SingleDownloadAPI(h);
  s.Apply({ type: 'create', name: '子', parentId: h.id }); const child = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: child, urls: 'av999\nhttps://www.bilibili.com/video/av999/?p=2' });
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  // 本体と同じく、見積もりを取り消したあとは、その番号では始められない。
  let live = null; const estimate = h.api.estimateDownload, start = h.api.downloadPlaylist;
  h.api.estimateDownload = async input => { live = 'single-estimate'; return estimate(input); }; h.api.cancelDownloadEstimate = async () => { live = null; };
  h.api.downloadPlaylist = async input => { if (input.estimateId !== live) throw new Error('見積もりが古くなりました。'); return start(input); };
  const entry = s.Playlist(child).entries[1], before = s.Snapshot(); EditEntry(h, child, 1);
  await h.item('保存').click(); await new Promise(setImmediate);
  assert.equal(h.popup().getAttribute('aria-label'), 'この曲を保存'); assert.equal(h.node('modal').open, false, '画面を開かず、その場で選ぶ');
  assert.equal(api.estimates[0].playlistId, child); assert.equal(api.estimates[0].entryId, entry.id); assert.equal(api.estimates[0].entryURL, entry.url); assert.equal(api.estimates[0].includeChildren, false);
  assert.match(h.popup().textContent, /約1\.0 MB/);
  h.api.estimateDownload = async () => ({ ...api.value, skipped: 1 }); await h.chip('1080p').click(); await new Promise(setImmediate); assert.match(h.popup().textContent, /保存済みです/); assert.equal(SaveButton(h).disabled, true, '保存済みの形式では、押せない');
  h.api.estimateDownload = async input => { live = 'single-estimate'; return estimate(input); };
  await h.chip('音声だけ').click(); await new Promise(setImmediate); assert.equal(h.chip('720p').disabled, true); assert.equal(api.estimates.at(-1).kind, 'audio');
  await SaveButton(h).click(); assert.equal(api.started.length, 1); assert.equal(api.started[0].entryId, entry.id); assert.equal(api.started[0].kind, 'audio');
  assert.equal(h.popup(), null); assert.equal(h.node('toast').classList.contains('hidden'), true); assert.deepEqual(s.Snapshot(), before); assert.equal(h.node('download-mini').classList.contains('hidden'), false);
});
test('the song menu saves a changed name when the field is left or the menu closes, and Escape discards it', async t => {
  const h = await Harness(t), s = h.store, title = n => s.Playlist(h.id).entries[n].title, name = () => h.popup().querySelector('.set-input'), before = title(1);
  const type = value => { name().focus(); name().value = value; };
  EditEntry(h); assert.equal(name().value, '曲1'); type('離れて保存'); name().blur(); await new Promise(setImmediate); assert.equal(title(0), '離れて保存');
  type('外側を押して保存'); h.document.events.pointerdown({ target: h.document.body }); await new Promise(setImmediate); assert.equal(h.popup(), null); assert.equal(title(0), '外側を押して保存');
  EditEntry(h); type('やめる'); h.document.events.keydown({ key: 'Escape', target: name(), preventDefault() {}, stopImmediatePropagation() { this.ended = true; } }); await new Promise(setImmediate);
  assert.equal(h.popup(), null); assert.equal(title(0), '外側を押して保存', 'Escでは変えない');
  EditEntry(h); type('   '); name().blur(); await new Promise(setImmediate); assert.equal(title(0), '外側を押して保存', '空の名前にはしない'); assert.equal(title(1), before);
});
test('067 local songs have no save action and the song menu follows what is saved for the exact part', async t => {
  const h = await Harness(t); SingleDownloadAPI(h); const entry = h.store.Playlist(h.id).entries[0], labels = () => h.popup().querySelectorAll('.popup-item').map(n => n.textContent);
  h.emit('downloads', { available: [{ url: entry.url + '?p=2', kind: 'video' }] }); EditEntry(h); assert.ok(labels().includes('保存')); assert.ok(!labels().includes('保存した場所を開く'));
  h.emit('downloads', { available: [{ url: entry.url, kind: 'audio' }] }); EditEntry(h); assert.ok(labels().includes('別の形式で保存')); assert.ok(!labels().includes('保存'));
  const opened = []; h.api.revealSavedFile = async (...args) => opened.push(args); await h.item('保存した場所を開く').click(); assert.deepEqual(opened, [[h.id, entry.id, 'audio']]);
  const local = { ...entry, type: 'local', fileName: 'music.mp3' }; h.store.Playlist(h.id).entries[0] = local; h.emit('state', h.store.Snapshot()); EditEntry(h);
  for (const label of ['保存', '別の形式で保存', '動画のURLを変える']) assert.ok(!labels().includes(label), label);
});
test('067 a removed song cannot be saved and late estimates cannot reach another popup', async t => {
  const h = await Harness(t), api = SingleDownloadAPI(h), pending = []; let cancelled = 0;
  h.api.cancelDownloadEstimate = async () => cancelled++; h.api.estimateDownload = () => new Promise(resolve => pending.push(resolve));
  const open = index => { const e = h.store.Playlist(h.id).entries[index]; h.run(`SaveEntryPopup(${JSON.stringify({ playlistId: h.id, entryId: e.id, entryURL: e.url })}, $('add-url'))`); return e; };
  open(0); open(0); assert.equal(h.popup(), null, '同じボタンを押し直すと閉じる'); assert.equal(pending.length, 1); assert.equal(cancelled, 1);
  const entry = open(1); h.run('ClosePopup()'); open(2); pending[1]({ ...api.value, fileBytes: 9 * 1048576 }); await new Promise(setImmediate); assert.doesNotMatch(h.popup().textContent, /9\.0 MB/);
  h.run('ClosePopup()'); h.store.Apply({ type: 'remove', playlistId: h.id, entryId: entry.id }); h.emit('state', h.store.Snapshot());
  h.run(`SaveEntryPopup(${JSON.stringify({ playlistId: h.id, entryId: entry.id, entryURL: entry.url })}, $('add-url'))`); assert.equal(h.popup(), null); assert.match(h.node('toast').textContent, /移動か削除/); assert.equal(api.started.length, 0);
});
test('067 a single start resists double clicks, reports rejection in place, and can retry', async t => {
  const h = await Harness(t); SingleDownloadAPI(h); let reject; const starts = [];
  h.api.downloadPlaylist = input => { starts.push(input); return new Promise((_resolve, fail) => reject = fail); };
  EditEntry(h); await h.item('保存').click(); await new Promise(setImmediate);
  const start = SaveButton(h).click(); SaveButton(h).click(); assert.equal(starts.length, 1); assert.equal(SaveButton(h).disabled, true);
  reject(new Error('保存先に書き込めません。')); await start; assert.equal(SaveButton(h).disabled, false); assert.match(h.popup().textContent, /保存先に書き込めません/);
  h.api.downloadPlaylist = async input => { starts.push(input); return { job: { ...input, playlistName: '再試行', status: 'running', total: 1, finished: 0 } }; };
  await SaveButton(h).click(); assert.equal(starts.length, 2); assert.equal(starts[1].estimateId, undefined, '断られた見積もりは使い直さない'); assert.equal(h.popup(), null);
});
test('067 another running job blocks a single start until it ends', async t => {
  const h = await Harness(t), api = SingleDownloadAPI(h), entry = h.store.Playlist(h.id).entries[1];
  h.emit('downloads', { job: { playlistId: h.id, entryId: entry.id, kind: 'video', height: 720, playlistName: '別の曲', status: 'running', total: 1, finished: 0, estimate: { ...api.value, fileBytes: 999999999 } } });
  EditEntry(h); await h.item('保存').click(); await new Promise(setImmediate);
  assert.equal(SaveButton(h).disabled, true); assert.match(h.popup().textContent, /ほかの曲を保存しています/); assert.equal(api.estimates.length, 0);
  h.emit('downloads', { job: { status: 'completed', total: 1, finished: 1 } }); await new Promise(setImmediate); assert.equal(SaveButton(h).disabled, false); assert.equal(api.estimates.length, 1);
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
test('別のリストを開くと曲の一覧は先頭から始まり、同じリストの描き直しでは位置を保つ', async t => {
  const h = await Harness(t), ids = ParentTree(h), list = h.node('entries'); list.scrollTop = 240;
  h.emit('state', h.store.Snapshot()); assert.equal(list.scrollTop, 240);
  await h.run(`OpenPlaylist('${ids.other}')`); assert.equal(list.scrollTop, 0);
  await h.run(`OpenPlaylist('${h.id}')`); assert.equal(list.scrollTop, 0); list.scrollTop = 180;
  h.node('all-lists').onclick(); await h.run(`OpenPlaylist('${h.id}')`); assert.equal(list.scrollTop, 0, 'ホームから開き直したときも先頭から');
});
test('左の一覧で見えていないリストを開くと一番上に出し、見えているときと左の一覧から選んだときは動かさない', async t => {
  const h = await Harness(t), s = h.store, make = (name, parentId = null) => { s.Apply({ type: 'create', name, parentId }); return s.data.activePlaylistId; };
  const lists = Array.from({ length: 20 }, (_, n) => make(`リスト${n + 1}`)), child = make('子のリスト', lists[17]); s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  const box = h.node('playlists'), rows = () => box.querySelectorAll('.tree-row'), top = id => rows().findIndex(row => row.dataset.playlistId === id) * 30; box.scrollTop = 0;
  await h.run(`OpenPlaylist('${lists[3]}')`); assert.equal(box.scrollTop, 0, '見えているリスト');
  await h.run(`OpenPlaylist('${lists[14]}')`); assert.equal(box.scrollTop, top(lists[14])); assert.ok(box.scrollTop > 0);
  box.scrollTop = 60; h.emit('state', s.Snapshot()); assert.equal(box.scrollTop, 60, '描き直しでは、動かした位置のまま');
  await h.run(`OpenPlaylist('${child}')`); assert.equal(box.scrollTop, top(child), '閉じている親の中のリストは、開いてから出す');
  box.scrollTop = 0; await h.run(`OpenPlaylist('${lists[1]}')`); box.scrollTop = 45; // 1行目が半分だけ見えている位置
  await rows()[1].querySelector('.tree-name').onclick(); assert.equal(s.data.activePlaylistId, lists[0]); assert.equal(box.scrollTop, 45, '左の一覧から選んだとき');
  h.node('all-lists').onclick(); box.scrollTop = 0; await h.run(`OpenPlaylist('${lists[14]}')`); assert.equal(box.scrollTop, top(lists[14]), 'ホームへ戻ってから、もう一度開いたとき');
});
test('左の一覧は、親を手で開いたあとの描き直しや、左の一覧から選んでいる途中の描き直しでは動かない', async t => {
  const h = await Harness(t), s = h.store, make = (name, parentId = null) => { s.Apply({ type: 'create', name, parentId }); return s.data.activePlaylistId; };
  const lists = Array.from({ length: 20 }, (_, n) => make(`リスト${n + 1}`)), child = make('子のリスト', lists[18]); h.emit('state', s.Snapshot());
  const box = h.node('playlists'), row = id => box.querySelectorAll('.tree-row').find(r => r.dataset.playlistId === id); box.scrollTop = 0;
  assert.equal(row(child), undefined); row(lists[18]).querySelector('.tree-expand').onclick(); assert.ok(row(child)); h.emit('state', s.Snapshot()); assert.equal(box.scrollTop, 0, '選択中のリストの親を、手で開いたとき');
  await h.run(`OpenPlaylist('${lists[1]}')`); box.scrollTop = 300; let go; const gate = new Promise(resolve => { go = resolve; }), action = h.api.action; h.api.action = async value => { await gate; return action(value); };
  const picking = row(lists[12]).querySelector('.tree-name').onclick(); h.emit('state', s.Snapshot()); assert.equal(box.scrollTop, 300); go(); await picking; assert.equal(s.data.activePlaylistId, lists[12]); assert.equal(box.scrollTop, 300);
  h.api.action = async () => { throw new Error('切り替えられない'); }; await row(lists[13]).querySelector('.tree-name').onclick(); h.api.action = action; box.scrollTop = 0; await h.run(`OpenPlaylist('${lists[13]}')`); assert.ok(box.scrollTop > 0, '選べなかったあとも、次に開いたリストは一番上に出す');
});
test('サムネイルの設定は、PCに追加した音声ファイルの曲だけに出て、設定・変更・取り外しと「元に戻す」ができる', async t => {
  const calls = [], seen = []; let cover = null;
  const h = await Harness(t, { api: { songCover: async (playlistId, entryId, data) => { const before = cover; cover = data; calls.push([entryId, data]); return { covers: data ? [mp3.fileName] : [], before }; } } }), s = h.store;
  for (const name of ['曲.mp3', '曲.wav', '曲.flac', '曲.m4a', '曲.ogg', '曲.mp4', '曲.m4v', '曲.webm']) { const file = path.join(s.directory, name); fs.writeFileSync(file, name); await s.AddFiles([h.id], [file]); } h.emit('state', s.Snapshot());
  const entries = s.Playlist(h.id).entries, [mp3, wav, flac, m4a, ogg, ...videos] = entries.slice(-8), items = entry => { h.run(`EntryMenu(state.playlists.find(p => p.id === '${h.id}').entries.find(e => e.id === '${entry.id}'))`); const found = h.document.querySelectorAll('.popup .popup-item').map(n => n.textContent).filter(text => text.includes('サムネイル')); h.run('ClosePopup()'); return found; };
  for (const entry of [mp3, wav, flac, m4a, ogg]) assert.equal(items(entry).length, 1, entry.fileName); assert.match(items(mp3)[0], /サムネイルを設定/);
  for (const entry of [...videos, entries[0]]) assert.deepEqual(items(entry), [], entry.fileName);
  h.run(`CoverFromFile = async file => 'data:' + file.name; var picked = state.playlists.find(p => p.id === '${h.id}').entries.find(e => e.id === '${mp3.id}'); ChooseSongCover('${h.id}', picked); coverInput.files = [{ name: '1枚目' }];`);
  await h.run('coverInput.onchange()'); assert.deepEqual(calls.at(-1), [mp3.id, 'data:1枚目']); assert.match(h.node('toast').textContent, /サムネイルを設定しました/);
  assert.deepEqual(items(mp3).map(text => /変える|外す/.exec(text)?.[0]), ['変える', '外す']); assert.match(items(wav)[0], /設定/);
  await h.run(`SetSongCover('${h.id}', picked, null)`); assert.equal(cover, null); assert.match(items(mp3)[0], /サムネイルを設定/);
  await h.node('toast').querySelector('button').events.click(); assert.equal(cover, 'data:1枚目'); assert.equal(items(mp3).length, 2);
});
test('filtering retains the query, and the next-track overlay reflects the queue supplied by the main process', async t => {
  const h = await Harness(t); h.node('filter').value = '曲1'; h.node('filter').events.input(); h.advance(1600); h.play(4); h.flush(); assert.equal(h.scrolls.length, 0); assert.equal(h.node('filter').value, '曲1');
  h.emit('queue', { playlistId: h.id, name: 'お気に入り', shuffle: true, repeat: 'all', next: { id: 'x', index: 9, title: '次の曲名' } });
  assert.equal(h.node('up-next').classList.contains('hidden'), false); assert.equal(h.node('up-next-title').textContent, '次の曲名');
  h.emit('queue', { shuffle: true, repeat: 'off', next: null }); assert.match(h.node('up-next-title').textContent, /終わります/);
  h.emit('queue', { shuffle: false }); assert.equal(h.node('up-next').classList.contains('hidden'), false);
});
test('browser additions prefill the existing URL dialog and preserve destination and duplicate review behavior', async t => {
  const h = await Harness(t); const draft = { url: 'https://www.bilibili.com/video/av100/?p=2', title: '<b>別パート</b>' };
  h.emit('add-url', draft); assert.equal(h.node('url-input').value, draft.url); assert.equal(h.node('url-title').value, draft.title);
  const selected = h.node('modal-body').children.at(-1).querySelectorAll('input:checked'); assert.equal(selected.length, 1); assert.equal(selected[0].value, h.id);
  await new Promise(setImmediate); await h.submit(); assert.equal(h.store.Playlist(h.id).entries.at(-1).part, 2); assert.equal(h.node('modal').open, false);
  h.emit('add-url', draft); await new Promise(setImmediate); await h.submit(); assert.equal(h.node('modal-title').textContent, '重複している曲');
  assert.equal(h.node('duplicate-list').querySelectorAll('input:checked').length, 0); h.run('CloseModal()'); assert.equal(h.store.Playlist(h.id).entries.length, 13);
});
test('the URL field is checked by itself after typing stops, and late or outdated answers are ignored', async t => {
  const h = await Harness(t), asked = [], answers = []; h.api.resolveURL = value => { asked.push(value); return new Promise(resolve => answers.push(resolve)); };
  const type = value => { h.node('url-input').value = value; h.node('url-input').oninput(); }, video = value => ({ kind: 'video', video: { ...require('../../src/core/bilibili/urls.cjs').ParseBilibili(value), title: '取得名' }, sources: [] });
  h.run('AddURL()'); assert.equal(h.node('modal-submit').disabled, true); type('av1'); h.tick(300); type('av100'); h.tick(599); assert.equal(asked.length, 0); h.tick(1); assert.deepEqual(asked, ['av100'], '入力が止まってから、1回だけ確かめる');
  type('av200'); answers[0](video('av100')); await new Promise(setImmediate); assert.equal(h.node('modal-submit').disabled, true, '前の入力の答えは使わない'); assert.equal(h.node('url-title').value, '');
  h.tick(600); answers[1](video('av200')); await new Promise(setImmediate); assert.equal(h.node('modal-submit').disabled, false); assert.equal(h.node('url-title').value, '取得名'); assert.equal(h.node('url-single').classList.contains('hidden'), false);
  type('av300'); h.run('CloseModal()'); h.tick(600); assert.equal(asked.length, 2, '閉じたあとは確かめない');
});
test('search requires login and the four integrated add buttons keep the requested left-to-right order', async t => {
  const h = await Harness(t); const actionRow = h.html.match(/<div class="heading-actions">(.*?)<\/div>/s)[1];
  assert.deepEqual([...actionRow.matchAll(/id="([^"]+)"/g)].map(x => x[1]), ['browse-bilibili', 'add-files', 'add-existing', 'add-url']);
  assert.equal(h.node('browse-bilibili').disabled, false); h.emit('accounts', { bilibili: { loggedIn: false } }); assert.equal(h.node('browse-bilibili').disabled, true);
  h.run('Settings()'); assert.equal(h.node('modal-title').textContent, '設定'); await h.document.querySelector('[data-setting=bilibili]').click(); assert.equal(h.node('modal-title').textContent, 'bilibili');
  h.api.favoriteFolders = async () => []; await h.row('保存リスト（收藏夹）').querySelector('button').click(); assert.equal(h.node('modal-title').textContent, 'bilibiliの保存リストから追加');
});

test('visible row artwork appears after the number without a source badge and does not trigger playback', async t => {
  const h = await Harness(t), list = h.node('entries'); let requests = 0, plays = 0;
  h.api.entryThumbnail = async (playlistId, entryId) => { requests++; assert.equal(playlistId, h.id); assert.equal(entryId, h.store.Playlist(h.id).entries[0].id); return 'data:image/png;base64,aWNvbg=='; };
  h.api.play = async () => plays++;
  const row = list.children[0], cover = row.children[1];
  assert.equal(row.querySelector('.entry-thumb'), null); assert.equal(cover.tagName, 'img'); assert.equal(cover.className, 'entry-cover'); assert.equal(row.children[2].className, 'icon-button');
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
  await list.children[1].children.at(-1).click(); const name = h.popup().querySelector('.set-input'); name.value = '展開中に編集'; await name.onchange(); h.run('ClosePopup()');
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
test('067 the local player quality request opens the single-song save popup for that song', async t => {
  const h = await Harness(t), s = h.store, api = SingleDownloadAPI(h);
  s.Apply({ type: 'add', playlistId: h.id, urls: 'https://www.bilibili.com/video/av999/?p=2' }); h.emit('state', s.Snapshot());
  const entry = s.Playlist(h.id).entries.at(-1), before = s.Snapshot();
  h.emit('change-quality', { playlistId: h.id, entryId: entry.id }); await new Promise(setImmediate);
  assert.equal(h.popup().getAttribute('aria-label'), 'この曲を保存'); assert.equal(api.estimates[0].entryId, entry.id); assert.equal(api.estimates[0].entryURL, entry.url); assert.deepEqual(s.Snapshot(), before, '要求だけでは保存データを変えない');
  h.run('AddURL()'); assert.equal(h.popup(), null, '画面を開くと、ポップアップは閉じる');
  h.emit('change-quality', { playlistId: h.id, entryId: entry.id }); assert.match(h.node('toast').textContent, /閉じると、続けて/, '画面が開いているときは、断らずに、続きを知らせる'); assert.equal(h.popup(), null);
  h.run('CloseModal()'); h.tick(0); assert.equal(h.popup().getAttribute('aria-label'), 'この曲を保存', '閉じたあとに、覚えておいた保存のポップアップが開く');
  h.run('ClosePopup(); AddURL(); CloseModal()'); h.tick(0); assert.equal(h.popup(), null, '覚えた操作は、1回だけ');
  h.emit('change-quality', { playlistId: 'unknown', entryId: 'unknown' }); await new Promise(setImmediate); assert.equal(h.popup(), null, '存在しない曲では開かない');
});
test('067 home card puts play and a three-dot menu on the cover; only excluded lists are marked', async t => {
  const h = await Harness(t), ids = ParentTree(h); let shuffled, played;
  h.api.shufflePlay = async id => { shuffled = id; }; h.api.play = async id => { played = id; };
  h.node('all-lists').onclick();
  const home = h.node('home'), card = () => home.querySelector('.home-card'), more = () => card().querySelector('.home-card-more');
  for (const selector of ['.home-card-open', '.home-card-play', '.home-card-more']) assert.ok(card().querySelector('.home-card-media').querySelector(selector), selector);
  assert.equal(card().dataset.playlistId, h.id); assert.equal(card().querySelector('.home-card-title').textContent, 'EroGameSongs'); assert.ok(card().querySelector('.home-children')); assert.equal(card().querySelector('.home-card-excluded'), null);
  more().click(); assert.deepEqual(h.popup().querySelectorAll('.popup-item').map(n => n.textContent), ['再生', 'シャッフル再生', '中のリストを見る', '編集']);
  more().click(); assert.equal(h.popup(), null, '三点を押し直すと閉じる');
  more().click(); await h.item('再生').click(); assert.equal(played, h.id); assert.equal(h.popup(), null);
  more().click(); await h.item('シャッフル再生').click(); assert.equal(shuffled, h.id);
  more().click(); await h.item('中のリストを見る').click(); assert.deepEqual([...h.run('homePath')], [h.id]); home.querySelector('.home-path').children[0].events.click();
  more().click(); await h.item('編集').click(); assert.equal(h.popup().getAttribute('aria-label'), 'プレイリストの編集'); await h.setting('全体再生に含める', false);
  assert.equal(h.store.Playlist(h.id).includeInAll, false); assert.ok(card().querySelector('.home-card-excluded'), '外した状態は、いつも見える'); assert.ok(h.popup(), 'カードが作り直されても、編集のポップアップは開いたまま');
  h.document.events.pointerdown({ target: h.popup().children[0] }); assert.ok(h.popup(), '中を押しても閉じない'); h.document.events.pointerdown({ target: h.document.body }); assert.equal(h.popup(), null, '外側を押すと閉じる');
  more().click(); home.querySelectorAll('.home-card-more')[1].click(); assert.equal(h.document.querySelectorAll('.popup').length, 1, '同時に開くメニューは1つ');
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
  assert.equal(box.querySelectorAll('.home-card').length, 0); assert.match(box.querySelector('.home-empty').textContent, /中にリストはありません/);
});
test('067 home failures retain the visible page and restore eligibility from confirmed state', async t => {
  const h = await Harness(t); h.node('all-lists').onclick(); const before = h.store.Snapshot();
  h.api.action = async () => { throw Error('保存できません'); };
  await h.node('home').querySelector('.home-card-open').events.click();
  assert.equal(h.run('allListsView'), true); assert.match(h.node('toast').textContent, /保存できません/); assert.equal(h.node('toast').parentElement.id, 'home-notice');
  h.run(`ListMenu('${h.id}', $('all-lists'))`); await h.setting('全体再生に含める', false); assert.equal(h.node('home').querySelector('.home-card-excluded'), null); h.run('ClosePopup()');
  h.run(`ListMenu('${h.id}', $('all-lists'))`); assert.equal(h.row('全体再生に含める').querySelector('input').checked, true); assert.deepEqual(h.store.Snapshot(), before);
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
  h.run('Transfer()'); assert.deepEqual(h.node('modal-body').querySelectorAll('input').map(input => input.type), ['checkbox'], 'パスワードなどの入力は求めない');
  let exportArgs, importArgs; h.api.exportLibrary = async (...args) => { exportArgs = args; return {}; }; h.api.importLibrary = async (...args) => { importArgs = args; return null; };
  const press = label => h.row(label).querySelector('.button').click(), plain = value => JSON.parse(JSON.stringify(value));
  await press('プレイリストだけ'); assert.deepEqual(plain(exportArgs), [{ mode: 'information' }]); await press('動画と音声も一緒に'); assert.deepEqual(plain(exportArgs), [{ mode: 'media' }]); await press('書き出したファイル（JSON・ZIP）'); assert.deepEqual(importArgs, []);
});

test('sending to an iPhone is off at first, shows the QR code once it is on, and asks before renewing it', async t => {
  const h = await Harness(t), off = { available: true, enabled: false, running: false, error: '', code: null, sending: false, sent: 0, lastAt: 0 }, code = [[true, false], [false, true]], calls = [];
  let status = off; h.api.lan = async command => { calls.push(command); if (command !== 'status') status = command === 'disable' ? off : { ...off, enabled: true, running: true, code }; return status; };
  const settle = () => new Promise(setImmediate), hidden = () => h.node('lan-pair').classList.contains('hidden'), state = () => h.node('lan-state').textContent;
  h.run('Transfer()'); await settle(); assert.equal(h.node('lan-on').checked, false); assert.equal(state(), 'オフ'); assert.equal(hidden(), true);
  const input = h.node('lan-on'); input.checked = true; input.onchange(); await settle(); assert.deepEqual(calls, ['status', 'enable']); assert.equal(hidden(), false); assert.equal(h.node('lan-pair').open, true); assert.equal(state(), '接続を待っています');
  const svg = decodeURIComponent(h.node('lan-code').src.split(',').slice(1).join(',')); assert.match(svg, /viewBox="0 0 10 10"/, 'まわりに4マスの余白'); assert.match(svg, /d="M4 4h1v1h-1zM5 5h1v1h-1z"/);
  h.emit('lan', { ...status, sending: true, sent: 2 }); assert.equal(state(), '送っています（3件目）'); h.emit('lan', { ...status, sent: 5 }); assert.equal(state(), '5件送りました');
  const renew = h.node('lan-pair').querySelectorAll('.button').at(-1); renew.click(); assert.equal(calls.includes('renew'), false, '確かめてから作り直す');
  h.popup().querySelectorAll('.button').at(-1).click(); await settle(); assert.equal(calls.at(-1), 'renew');
  h.emit('lan', { ...status, code: null, running: false, error: 'ほかのアプリが使っているため、接続を待ち受けられません。' }); assert.match(state(), /ほかのアプリ/); assert.equal(hidden(), true);
  input.checked = false; input.onchange(); await settle(); assert.equal(calls.at(-1), 'disable'); assert.equal(state(), 'オフ');
  h.run('CloseModal()'); h.emit('lan', status); assert.equal(h.errors.length, 0, '閉じたあとの通知は無視する');
});

test('067 export buttons share a busy guard and report information, media, cancellation and retry results', async t => {
  const h = await Harness(t); let finish, calls = 0; h.api.exportLibrary = () => { calls++; return new Promise(resolve => finish = resolve); }; h.api.importLibrary = async () => assert.fail('import must wait for export'); h.run('Transfer()');
  const [information, media, input] = ['プレイリストだけ', '動画と音声も一緒に', '書き出したファイル（JSON・ZIP）'].map(label => h.row(label).querySelector('.button')), status = () => h.node('share-status').textContent;
  const pending = information.click(); assert.equal(media.disabled, true); assert.equal(input.disabled, true);
  await media.events.click(); await input.events.click(); assert.equal(calls, 1, '押せない間に届いた操作も始めない');
  finish({ file: 'information.json', mode: 'information', omitted: 2 }); await pending; assert.match(status(), /書き出しました/); assert.match(status(), /2件は、曲の情報だけ/); assert.equal(media.disabled, false);
  h.api.exportLibrary = async () => null; await media.click(); assert.equal(status(), '', 'やめたときは、何も知らせない');
  h.api.exportLibrary = async () => { throw new Error('書き込めません'); }; await media.click(); assert.match(status(), /書き込めません/); assert.equal(information.disabled, false);
  h.api.exportLibrary = async () => ({ file: 'media.zip', downloaded: 3, missing: 1 }); await media.click(); assert.match(status(), /動画・音声3件/); assert.match(status(), /見つからないファイルが1件/);
});
test('067 late export responses cannot change another modal and closed import plans are cancelled', async t => {
  const h = await Harness(t); let finishExport, finishImport; const cancelled = []; h.api.exportLibrary = () => new Promise(resolve => finishExport = resolve); h.api.importLibrary = () => new Promise(resolve => finishImport = resolve); h.api.cancelImport = async id => cancelled.push(id);
  const button = label => h.row(label).querySelector('.button');
  h.run('Transfer()'); const output = button('プレイリストだけ').click(); h.run('Transfer()'); h.node('share-status').textContent = '新しい画面'; finishExport({ file: 'late.json' }); await output;
  assert.equal(h.node('share-status').textContent, '新しい画面'); assert.equal(button('動画と音声も一緒に').disabled, false);
  const input = button('書き出したファイル（JSON・ZIP）').click(); h.run('AddURL()'); finishImport({ id: 'closed' }); await input; assert.deepEqual(cancelled, ['closed']); assert.equal(h.node('modal-title').textContent, 'URLから追加');
});
test('067 both sharing modes are described during import and information-only local tracks are explained after commit', async t => {
  const h = await Harness(t), plan = { id: 'p', mode: 'information', rootPlaylistIds: ['a'], playlists: [{ id: 'a', name: '親', count: 0, childIds: ['b'] }, { id: 'b', name: '子', count: 1, childIds: [] }] };
  h.api.cancelImport = async () => {}; h.api.commitImport = async () => ({ state: h.store.Snapshot(), imported: 2, ancestors: 1, omitted: 1 });
  h.run(`ImportSelection(${JSON.stringify(plan)})`); assert.match(h.node('archive-content-summary').textContent, /動画・音声は入っていません/);
  h.node('archive-search').value = '子'; h.node('archive-search').oninput(); const child = h.node('archive-lists').querySelectorAll('input').find(n => n.value === 'b'); child.checked = true; child.onchange(); await h.submit(); assert.match(h.node('toast').textContent, /リストを2個取り込みました。PCのファイル1件は、曲の情報だけ/);
  h.run(`ImportSelection(${JSON.stringify({ ...plan, mode: 'media' })})`); assert.match(h.node('archive-content-summary').textContent, /動画・音声も一緒に/);
});
test('067 parent search reaches the last of 999 nested playlists and a rejected 1000th creation keeps the popup and data', async t => {
  const h = await Harness(t), s = h.store, first = s.Playlist(h.id), ids = Array.from({ length: 998 }, () => require('node:crypto').randomUUID());
  first.childIds = [ids[0]]; s.data.playlists = [first, ...ids.map((id, index) => ({ ...first, id, name: index === 997 ? '最後の親' : `親${index + 2}`, entries: [], childIds: index < 997 ? [ids[index + 1]] : [] }))]; s.Save(); h.emit('state', s.Snapshot()); const before = s.Snapshot();
  h.run(`MovePlaylist('${h.id}')`); const picker = h.node('move-parent'), search = picker.querySelector('.parent-search'); search.value = '最後の親'; search.oninput(); assert.equal(picker.querySelector('.parent-choices').children.length, 999); h.run('CloseModal()');
  h.run(`NewList('${ids[997]}', $('new-list'))`); assert.match(h.popup().textContent, /「最後の親」の中に作成/); h.popup().querySelector('input').value = '1000個目'; await CreateButton(h).click();
  assert.ok(h.popup()); assert.match(h.popup().textContent, /999個/); assert.equal(CreateButton(h).disabled, false); assert.deepEqual(s.Snapshot(), before);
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
  assert.equal(h.node('now-artist').textContent, 'ホーム ＞ toneworks ＞ ケロQ・枕 ＞ サクラノ刻'); assert.equal(h.node('now-saved').dataset.savedKind, 'video'); assert.match(h.node('now-saved').title, /保存済みの動画から再生/);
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
  h.emit('current', { source: 'bilibili', playlistId: h.id, entryId: s.Playlist(h.id).entries[0].id, entry: s.Playlist(h.id).entries[0], queuePlaylistId: h.id }); assert.equal(h.node('now-artist').textContent, '読み込んでいます…'); assert.match(h.node('now-artist').title, /^ホーム ＞ EroGameSongs$/);
});
test('067 list and transport share live exact-part video, audio and online badges independently of playback source', async t => {
  const h = await Harness(t), s = h.store, first = s.Playlist(h.id).entries[0]; s.Apply({ type: 'add', playlistId: h.id, urls: first.url + '?p=2' }); h.emit('state', s.Snapshot());
  const entry = s.Playlist(h.id).entries.at(-1), rowBadge = () => h.node('entries').querySelectorAll('.entry-type').find(b => b.dataset.mediaUrl === entry.url), now = h.node('now-saved'); TransportTrack(h, h.id, entry.id);
  const show = available => h.emit('downloads', { available }), both = (kind, label) => { for (const badge of [now, rowBadge()]) { assert.equal(badge.dataset.savedKind, kind); assert.equal(badge.textContent, label); assert.equal(badge.classList.contains('hidden'), false); } };
  show([{ url: first.url, kind: 'video' }]); both('none', '未保存');
  show([{ url: entry.url, kind: 'audio' }]); both('audio', ''); assert.match(now.title, /音声だけ/); assert.match(now.title, /オンラインで再生/);
  show([{ url: entry.url, kind: 'video' }, { url: entry.url, kind: 'audio' }]); both('both', ''); assert.match(now.title, /動画と音声/);
  show([{ url: entry.url, kind: 'video' }]); both('video', '');
  show([{ url: entry.url, kind: 'audio' }]); TransportTrack(h, h.id, entry.id, { offline: { kind: 'audio', token: 'saved' } }); assert.match(now.title, /保存済みの音声から再生/);
  show([]); both('none', '未保存'); h.emit('current', null); assert.equal(now.classList.contains('hidden'), true); assert.equal(now.textContent, ''); assert.equal(now.getAttribute('aria-label'), null);
});
test('067 local playback keeps its owner path while paused and marks only missing files', async t => {
  const h = await Harness(t), s = h.store, file = path.join(s.directory, 'song.mp3'); fs.writeFileSync(file, 'local audio'); await s.AddFiles([h.id], [file]); h.emit('state', s.Snapshot());
  const entry = s.Playlist(h.id).entries.at(-1); TransportTrack(h, h.id, entry.id, { paused: true }); assert.equal(h.node('now-artist').textContent, 'ホーム ＞ お気に入り'); assert.equal(h.node('now-saved').textContent, ''); assert.equal(h.node('now-saved').dataset.savedKind, 'local'); assert.equal(h.node('now-saved').querySelector('use').getAttribute('href'), 'icons.svg#file'); assert.match(h.node('now-saved').getAttribute('aria-label'), /ローカルファイル/); assert.match(h.node('now-saved').title, /ローカルファイル/);
  fs.unlinkSync(path.join(s.media, entry.fileName)); h.emit('state', s.Snapshot()); assert.equal(h.node('now-saved').textContent, 'ファイルなし'); assert.equal(h.node('now-saved').classList.contains('hidden'), false); assert.equal(h.node('toggle').getAttribute('aria-label'), '再生'); assert.equal(h.node('position').textContent, '0:12');
});
function ParentTree(h) {
  const s = h.store; s.Apply({ type: 'rename', playlistId: h.id, name: 'EroGameSongs' });
  const create = (name, parentId = null) => { s.Apply({ type: 'create', name, parentId }); return s.data.activePlaylistId; };
  const parent = create('ケロQ・枕', h.id), a = create('サクラノ詩', parent), b = create('サクラノ刻', parent), other = create('toneworks');
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  return { parent, a, b, other };
}
test('parent search opens ancestors, highlights matches in the full tree and scrolls only the picker without selecting a parent', async t => {
  const h = await Harness(t), ids = ParentTree(h); h.node('entries').scrollTop = 123; h.run(`MovePlaylist('${ids.other}')`);
  const picker = h.node('move-parent'), choices = picker.querySelector('.parent-choices'), search = picker.querySelector('.parent-search'); choices.clientHeight = 80;
  assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.other]);
  assert.equal(picker.querySelector('.parent-root').getAttribute('aria-pressed'), 'true');
  search.focus(); search.value = 'サクラノ刻'; search.oninput();
  assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.parent, ids.a, ids.b, ids.other]);
  assert.deepEqual(choices.querySelectorAll('.search-match').map(r => r.dataset.playlistId), [ids.b]);
  assert.equal(choices.scrollTop, 93); assert.equal(h.node('entries').scrollTop, 123); assert.equal(h.document.activeElement, search);
  assert.equal(picker.querySelector('.parent-root').getAttribute('aria-pressed'), 'true');
  choices.children[3].querySelector('.parent-name').onclick();
  assert.equal(picker.querySelector('.parent-selection').textContent, 'EroGameSongs › ケロQ・枕 › サクラノ刻');
  await h.submit(); assert.ok(h.store.Playlist(ids.b).childIds.includes(ids.other)); assert.equal(h.node('modal').open, false);
});
test('parent search cycles multiple results, handles Japanese composition, and restores collapsed branches when cleared', async t => {
  const h = await Harness(t), ids = ParentTree(h); h.run(`MovePlaylist('${ids.other}')`);
  const picker = h.node('move-parent'), choices = picker.querySelector('.parent-choices'), search = picker.querySelector('.parent-search');
  assert.equal(picker.querySelector('.parent-search-tools').hidden, true, '検索していない間は、前後のボタンを出さない');
  search.focus(); search.value = 'サクラ'; search.oninput();
  assert.deepEqual(choices.querySelectorAll('.search-match').map(r => r.dataset.playlistId), [ids.a, ids.b]);
  assert.match(picker.querySelector('.parent-search-status').textContent, /1 \/ 2件/); assert.equal(picker.querySelector('.parent-search-tools').hidden, false);
  let prevented = false; search.onkeydown({ key: 'Enter', isComposing: true, preventDefault() { prevented = true; } }); assert.equal(prevented, false);
  search.onkeydown({ key: 'Enter', preventDefault() { prevented = true; } }); assert.equal(prevented, true);
  assert.deepEqual(choices.querySelectorAll('.search-current').map(r => r.dataset.playlistId), [ids.b]);
  assert.equal(h.document.activeElement, search); assert.equal(h.node('modal').open, true);
  picker.querySelector('.parent-search-tools').children[2].onclick();
  assert.deepEqual(choices.querySelectorAll('.search-current').map(r => r.dataset.playlistId), [ids.a]);
  search.value = '見つからない'; search.oninput(); assert.match(picker.querySelector('.parent-search-status').textContent, /見つかりませんでした/);
  assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.other]);
  search.value = ''; search.oninput(); assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.other]);
  assert.equal(choices.querySelectorAll('.search-match').length, 0);
  choices.children[0].querySelector('.tree-expand').onclick();
  const focused = choices.children[0].querySelector('.tree-expand'); assert.equal(h.document.activeElement, focused); assert.equal(focused.getAttribute('aria-expanded'), 'true');
  search.value = 'ｅｒｏｇａｍｅｓｏｎｇｓ'; search.oninput(); assert.equal(choices.children[0].classList.contains('search-match'), true);
  search.value = ''; search.oninput(); assert.deepEqual(choices.children.map(r => r.dataset.playlistId), [h.id, ids.parent, ids.other]);
});
test('the header plus creates under the current nested playlist and the sidebar plus creates at the top level', async t => {
  const h = await Harness(t), ids = ParentTree(h); await h.run(`Action({ type: 'select', playlistId: '${ids.b}' })`);
  h.node('new-child-list').onclick(); assert.match(h.popup().textContent, /「サクラノ刻」の中に作成/); assert.equal(h.document.activeElement, h.popup().querySelector('input')); assert.equal(h.node('modal').open, false);
  const count = h.store.data.playlists.length; await CreateButton(h).click(); assert.equal(h.store.data.playlists.length, count, '名前が空なら作らない'); assert.ok(h.popup());
  h.popup().querySelector('input').value = '追加した子'; await CreateButton(h).click(); assert.equal(h.popup(), null); assert.ok(h.store.Playlist(ids.b).childIds.includes(h.store.data.activePlaylistId)); assert.equal(h.store.Playlist(h.store.data.activePlaylistId).name, '追加した子');
  h.node('new-list').onclick({ type: 'click' }); assert.doesNotMatch(h.popup().textContent, /の中に作成/); const input = h.popup().querySelector('input'); input.value = 'いちばん上';
  input.onkeydown({ key: 'Enter', isComposing: true, preventDefault() {} }); assert.equal(h.store.data.playlists.length, count + 1, '変換の確定では作らない');
  input.onkeydown({ key: 'Enter', preventDefault() {} }); await new Promise(setImmediate); assert.ok(h.store.data.rootPlaylistIds.includes(h.store.data.activePlaylistId));
  h.run('allListsView = true; Render()'); assert.equal(h.node('new-child-list').classList.contains('hidden'), true);
});
test('067 parent changes retain disabled self and descendants, searchable with their ancestors, and can create the destination', async t => {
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
  const active = h.store.data.activePlaylistId; await h.node('modal-body').children.at(-1).click(); assert.equal(h.popup().parentElement, h.node('modal'), '開いている画面の手前に出す');
  h.popup().querySelector('input').value = '新しい置き場所'; await CreateButton(h).click(); await new Promise(setImmediate);
  const created = h.store.data.playlists.find(p => p.name === '新しい置き場所');
  assert.ok(h.store.data.rootPlaylistIds.includes(created.id)); assert.ok(created.childIds.includes(ids.parent)); assert.equal(h.store.data.activePlaylistId, active, '開いているリストは変えない');
  assert.equal(h.store.Playlist(h.id).childIds.includes(ids.parent), false); assert.equal(h.node('modal').open, false); assert.equal(h.popup(), null);
});
test('067 existing-track sources show the hierarchy and retain song selections across source changes, with move beside add', async t => {
  const h = await Harness(t), ids = ParentTree(h), s = h.store;
  s.Apply({ type: 'add', playlistId: ids.a, urls: 'av777', title: '選択する曲' }); s.Apply({ type: 'add', playlistId: ids.b, urls: 'av888', title: '別の曲' }); h.emit('state', s.Snapshot()); h.run('ExistingTracks()');
  const source = h.node('existing-source'), names = () => source.querySelectorAll('.parent-name');
  assert.deepEqual(source.querySelector('.parent-choices').children.map(r => r.dataset.playlistId), [h.id, ids.parent, ids.a, ids.b, ids.other]);
  assert.equal(h.node('existing-tracks').querySelectorAll('input').length, 1);
  const song = h.node('existing-tracks').querySelector('input'); song.checked = true; song.onchange(); assert.match(h.node('existing-count').textContent, /1曲/);
  h.node('existing-from').open = true; names().find(n => n.textContent === 'サクラノ刻').onclick(); assert.equal(h.node('existing-from').open, false, '選ぶと、追加元の一覧をたたむ'); assert.equal(h.node('existing-name').textContent, 'サクラノ刻'); assert.match(h.node('existing-tracks').textContent, /別の曲/); assert.match(h.node('existing-count').textContent, /1曲/);
  names().find(n => n.textContent === 'サクラノ詩').onclick(); assert.equal(h.node('existing-tracks').querySelector('input').checked, true);
  const choices = h.node('modal-body').querySelector('.destination-choices'), search = h.node('modal-body').querySelector('.destination-search');
  search.value = 'サクラ'; search.oninput(); const blocked = choices.querySelectorAll('input').filter(n => [ids.a].includes(n.value)); assert.equal(blocked.length, 1); assert.equal(blocked[0].disabled, true);
  assert.equal(choices.querySelectorAll('input').find(n => n.value === ids.b).disabled, false);
  source.querySelector('.parent-root').onclick(); assert.equal(h.node('existing-tracks').querySelectorAll('input').length, 14); assert.equal(h.node('existing-name').textContent, 'すべてのリスト');
  const move = h.node('modal-actions').children[0]; assert.equal(move.textContent, '移動'); assert.equal(h.node('modal-actions').children.length, 1); assert.ok(h.html.indexOf('id="modal-actions"') < h.html.indexOf('id="modal-submit"'));
  let moved; h.api.moveTracks = async args => { moved = args; return { moved: 1, state: s.Snapshot() }; }; await move.click();
  assert.deepEqual(Array.from(moved.destinationIds), [h.id]); assert.equal(moved.entries[0].playlistId, ids.a); assert.equal(moved.entries[0].entryId, s.Playlist(ids.a).entries[0].id); assert.equal(h.node('modal').open, false);
  h.run('AddURL()'); assert.equal(h.node('modal-actions').children.length, 0);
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
test('next-track hierarchy uses the track owner and playback scope and appears only as a tooltip', async t => {
  const h = await Harness(t), ids = ParentTree(h), where = () => h.node('up-next').title; h.play(0);
  const queue = { playlistId: h.id, name: 'EroGameSongs', shuffle: true, repeat: 'all', next: { id: 'next', playlistId: ids.b, index: 39, title: '次の曲' } };
  h.emit('queue', queue); assert.equal(where(), 'EroGameSongs › ケロQ・枕 › サクラノ刻'); assert.equal(h.node('up-next-title').textContent, '次の曲');
  h.store.Apply({ type: 'playlist-attach', playlistId: ids.other, ids: [ids.parent], removeOriginal: false });
  h.store.Apply({ type: 'select', playlistId: ids.other }); h.emit('state', h.store.Snapshot());
  assert.equal(where(), 'EroGameSongs › ケロQ・枕 › サクラノ刻');
  h.emit('queue', { ...queue, playlistId: ids.other }); assert.equal(where(), 'toneworks › ケロQ・枕 › サクラノ刻');
  h.store.Apply({ type: 'rename', playlistId: ids.b, name: '変更後' }); h.emit('state', h.store.Snapshot()); assert.equal(where(), 'toneworks › ケロQ・枕 › 変更後');
  h.emit('queue', { ...queue, next: null }); assert.equal(where(), ''); assert.match(h.node('up-next-title').textContent, /終わります/);
  h.emit('queue', { ...queue, repeat: 'one' }); assert.match(h.node('up-next-title').textContent, /繰り返します/);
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
  assert.equal(h.node('home').querySelector('.home-card-count').textContent, '13曲');
  await h.node('home').querySelector('.home-children').events.click();
  assert.deepEqual(h.node('home').querySelectorAll('.home-card').map(n => n.dataset.playlistId), [child]);
  assert.equal(plays, 0); assert.equal(s.data.activePlaylistId, child); assert.equal(h.node('all-count').textContent, '13曲'); assert.equal(s.Entries('*').length, 12);
  assert.ok(h.node('home').querySelector('.home-card-excluded')); h.node('home').querySelector('.home-card-more').click(); await h.item('編集').click(); assert.equal(h.row('全体再生に含める').querySelector('input').checked, false);
  await h.row('全体再生に含める').querySelector('.set-label').click(); await new Promise(setImmediate); assert.equal(s.Entries('*').length, 13, '行の文字を押しても切り替わる'); assert.equal(h.popup().querySelector('.popup-note'), null); assert.equal(h.node('home').querySelector('.home-card-excluded'), null);
  h.node('sort-lists').onclick(); assert.equal(h.popup().querySelector('[aria-checked=true]').textContent, '手動'); await h.item('名前').click(); assert.equal(s.data.settings.playlistSort, 'name'); assert.equal(h.popup(), null);
});
test('060 destination-name search preserves hidden checked lists and lets users inspect descendant songs', async t => {
  const h = await Harness(t), s = h.store; s.Apply({ type: 'create', name: '親A' }); const parent = s.data.activePlaylistId; s.Apply({ type: 'create', name: '目標リスト', parentId: parent }); const child = s.data.activePlaylistId;
  s.Apply({ type: 'add', playlistId: child, urls: 'av567', title: '目標の曲' }); s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot()); h.run('AddURL()');
  const body = h.node('modal-body'), search = body.querySelector('.destination-search'); search.value = '目標リスト'; search.oninput();
  const checks = body.querySelectorAll('input').filter(n => n.type === 'checkbox'); assert.equal(checks.length, 2); const chosen = checks.find(c => c.value === child); chosen.checked = true; chosen.onchange();
  const trackSearch = body.querySelector('.destination-track-search'); trackSearch.value = '目標'; trackSearch.oninput(); assert.match(body.querySelector('.destination-results').textContent, /目標の曲/);
  search.value = 'お気に入り'; search.oninput(); await EnterURL(h, 'av876'); await h.submit(); assert.equal(s.Playlist(child).entries.at(-1).videoId, 'av876'); assert.equal(s.Playlist(h.id).entries.at(-1).videoId, 'av876');
});
test('a destination created from the add dialog is selected without closing the dialog or changing the open list', async t => {
  const h = await Harness(t), s = h.store; h.run('AddURL()'); await EnterURL(h, 'av876'); await h.node('modal-body').querySelector('.destination-create').click();
  h.popup().querySelector('input').value = '新しい追加先'; await CreateButton(h).click(); await new Promise(setImmediate); const created = s.data.playlists.find(p => p.name === '新しい追加先');
  assert.equal(h.popup(), null); assert.equal(h.node('modal').open, true); assert.equal(h.node('url-input').value, 'av876'); assert.equal(s.data.activePlaylistId, h.id); assert.ok(h.node('modal-body').querySelectorAll('input:checked').some(n => n.value === created.id));
  await h.submit(); assert.equal(s.Playlist(created.id).entries[0].videoId, 'av876'); assert.equal(s.Playlist(h.id).entries.length, 13);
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
test('060 dropping a song onto a playlist waits for copy or move confirmation and cancellation changes nothing', async t => {
  const h = await Harness(t), s = h.store; s.Apply({ type: 'create', name: '移動先', parentId: h.id }); const dest = s.data.activePlaylistId; s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot()); h.api.transferEntry = async args => s.Transfer(args);
  const drop = entry => h.run(`DropTrackIntoPlaylist({ playlistId: '${h.id}', entryId: '${entry.id}' }, '${dest}')`), [first, second] = s.Playlist(h.id).entries;
  drop(first); assert.deepEqual(h.popup().querySelectorAll('.popup-item').map(n => n.textContent), ['「移動先」へ移動', '「移動先」にも追加', 'キャンセル']); assert.equal(s.Playlist(dest).entries.length, 0);
  await h.item('キャンセル').click(); assert.equal(h.popup(), null); drop(first); h.windowEvent('blur'); assert.equal(h.popup(), null); assert.equal(s.Playlist(dest).entries.length, 0); assert.equal(s.Playlist(h.id).entries.length, 12);
  drop(first); await h.item('にも追加').click(); assert.equal(s.Playlist(dest).entries.length, 1); assert.equal(s.Playlist(h.id).entries.length, 12);
  drop(second); await h.item('へ移動').click(); assert.equal(s.Playlist(dest).entries.length, 2); assert.equal(s.Playlist(h.id).entries.length, 11);
});
test('060 key configuration saves changed keys and shortcut capture ignores modal, background, composition and held play toggles', async t => {
  const h = await Harness(t); h.run('KeySettings()'); const inputs = h.node('modal-body').querySelectorAll('input.key'); assert.ok(inputs.length > 5);
  const stroke = (input, code) => input.onkeydown({ code, preventDefault() {}, stopPropagation() {} }); stroke(inputs[0], 'KeyD'); await new Promise(setImmediate); assert.equal(h.store.data.settings.keybindings.forward, 'KeyD', '押したキーをすぐに保存する');
  const second = h.run("Object.keys(window.FavecusKeys.Labels)[1]"), before = h.store.data.settings.keybindings[second]; stroke(inputs[1], 'KeyD'); await new Promise(setImmediate); assert.equal(h.store.data.settings.keybindings[second], before, '重なるキーは保存しない'); assert.equal(h.node('modal-notice').classList.contains('hidden'), false);
  await h.setting('キーボードのメディアキーを使う', false); assert.equal(h.store.data.settings.mediaKeysEnabled, false); h.run('CloseModal()'); const calls = []; h.api.shortcut = async value => calls.push(value);
  const press = extra => { const e = { code: 'Space', isTrusted: true, preventDefault() { this.prevented = true; }, stopPropagation() {}, ...extra }; h.document.events.keydown(e); return e; };
  press(); await new Promise(setImmediate); assert.equal(calls.length, 1); assert.equal(press({ repeat: true }).prevented, true); assert.equal(calls.length, 1); press({ isComposing: true }); assert.equal(calls.length, 1);
  h.emit('foreground', false); press(); assert.equal(calls.length, 1); h.emit('foreground', true); h.run('Settings()'); press(); assert.equal(calls.length, 1);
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
  h.emit('state', h.store.Snapshot()); const estimates = [], started = []; let free = 1073741824;
  h.api.downloads = async () => ({ directory: 'D:/FavecusPlayer/downloads', preferSaved: true }); h.api.cancelDownloadEstimate = async () => {};
  h.api.estimateDownload = async options => { estimates.push({ ...options }); return { id: `estimate-${estimates.length}`, total: 1, skipped: 0, unknown: 0, fileBytes: 10485760, requiredBytes: 31457280, freeBytes: free, downloadBytes: 10000000, secondsMin: 5, secondsMax: 60 }; };
  h.api.downloadPlaylist = async options => { started.push({ ...options }); return { job: { playlistId: options.playlistId, playlistName: '選択リスト', status: 'running', finished: 0, total: 1, completed: 0, skipped: 0, failed: 0 } }; };
  const text = () => h.node('download-estimate').textContent;
  h.run('DownloadsDialog()'); await new Promise(setImmediate); assert.equal(h.node('download-start').disabled, false); assert.match(text(), /1曲を保存します。約10\.0 MB/); assert.match(text(), /空き容量 1\.00 GB/); assert.doesNotMatch(text(), /足りません/); assert.equal(h.node('download-path').textContent, 'D:/FavecusPlayer/downloads');
  const search = h.node('download-list-picker').querySelector('.parent-search'); search.value = '保存対象の子'; search.oninput(); assert.equal(estimates.at(-1).playlistId, child);
  const name = h.node('download-list-picker').querySelectorAll('.parent-name').find(n => n.textContent === '保存先の親'); free = 1; name.onclick(); await new Promise(setImmediate); assert.equal(estimates.at(-1).playlistId, parent); assert.match(text(), /空き容量が足りません/, '足りないときだけ知らせる');
  h.node('download-children').checked = false; h.node('download-children').onchange(); await new Promise(setImmediate); assert.equal(estimates.at(-1).includeChildren, false);
  await h.node('download-start').click(); assert.equal(started[0].playlistId, parent); assert.ok(started[0].estimateId); assert.equal(h.node('modal').open, false); assert.equal(h.node('download-mini').classList.contains('hidden'), false); assert.notEqual(started[0].playlistId, initial);
});
test('062 slow estimate responses and closed dialogs cannot enable saving a stale selection', async t => {
  const h = await Harness(t), pending = []; let cancelled = 0;
  h.api.downloads = async () => ({}); h.api.cancelDownloadEstimate = async () => { cancelled++; }; h.api.estimateDownload = options => new Promise(resolve => pending.push({ options, resolve }));
  h.run('DownloadsDialog()'); await new Promise(setImmediate); assert.equal(h.node('download-start').disabled, false);
  h.node('download-kind').value = 'audio'; h.node('download-kind').onchange(); await new Promise(setImmediate); assert.equal(pending.length, 2);
  const value = { total: 1, skipped: 0, unknown: 0, fileBytes: 1048576, requiredBytes: 2097152, freeBytes: 10000000, secondsMin: 1, secondsMax: 10 };
  pending[1].resolve({ ...value, id: 'new' }); await new Promise(setImmediate); pending[0].resolve({ ...value, id: 'old' }); await new Promise(setImmediate); assert.equal(h.run('downloadEstimate.id'), 'new');
  h.node('download-kind').onchange(); h.run('CloseModal()'); pending[2].resolve({ ...value, id: 'closed' }); await new Promise(setImmediate); assert.equal(h.run('downloadEstimate'), null); assert.equal(cancelled, 1);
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
  assert.equal(Hidden(), true); EditEntry(h); assert.equal(h.item('全体を再生'), undefined);
  s.Apply({ type: 'create', name: '親' }); const parent = s.data.activePlaylistId;
  s.Apply({ type: 'create', name: '子1', parentId: parent }); const child = s.data.activePlaylistId; s.Apply({ type: 'add', playlistId: child, urls: 'av901' }); h.emit('state', s.Snapshot());
  assert.equal(Hidden(), true, '同じ親にほかの曲がなければ出さない');
  s.Apply({ type: 'create', name: '子2', parentId: parent }); const sibling = s.data.activePlaylistId; s.Apply({ type: 'add', playlistId: sibling, urls: 'av902' }); s.Apply({ type: 'select', playlistId: child }); h.emit('state', s.Snapshot());
  assert.equal(Hidden(), false); assert.equal(h.node('parent-play-name').textContent, '親');
  await h.node('shuffle-play').onclick(); await h.node('parent-shuffle').onclick(); await h.node('play-all').onclick(); await h.node('parent-play-all').onclick();
  assert.deepEqual(calls, [['shuffle', child], ['shuffle', parent], ['play', child], ['parent', child]]);
  EditEntry(h, child); await h.item('ここから「親」全体を再生').click(); assert.deepEqual(calls.at(-1), ['parent', child, s.Playlist(child).entries[0].id]);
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
  h.emit('downloads', { preferSaved: false }); h.run('PlaybackSettings()'); assert.equal(h.row('再生するデータ').querySelector('select').value, 'online'); await h.setting('再生するデータ', 'saved'); assert.equal(chosen, true); assert.equal(h.node('modal-title').textContent, '再生', '変えるとすぐに保存し、同じ画面のままにする');
  h.api.downloads = async () => ({}); h.api.cancelDownloadEstimate = async () => {}; h.api.estimateDownload = async () => ({ id: 'estimate', total: 1, skipped: 0, fileBytes: 1, requiredBytes: 2, secondsMin: 1, secondsMax: 2 }); h.run('DownloadsDialog()'); await new Promise(setImmediate); assert.equal(h.row('再生するデータ'), undefined);
});
test('062 Discord settings save each change at once, including the image size and image-only link toggle', async t => {
  const h = await Harness(t), s = h.store.data.settings; h.run('DiscordSettings()'); await h.setting('曲の画像の大きさ', 'large'); assert.equal(h.store.data.settings.discordThumbnailSize, 'large');
  await h.setting('曲の画像を押すと動画を開く', false); assert.equal(h.store.data.settings.discordVideoLink, false); assert.equal(h.store.data.settings.discordEnabled, s.discordEnabled);
  h.run('DiscordSettings()'); assert.equal(h.row('曲の画像の大きさ').querySelector('select').value, 'large'); await h.setting('曲の画像を表示する', false); assert.equal(h.row('曲の画像の大きさ').querySelector('select').disabled, true); assert.equal(h.row('曲の画像を押すと動画を開く').querySelector('input').disabled, true);
});

test('066 Drive settings save the URL before opening and reject another host', async t => {
  const h = await Harness(t), seen = []; h.api.openRelease = async () => seen.push(h.store.data.settings.releaseDriveURL); const open = () => h.row('新しいバージョン').querySelector('.primary').click();
  h.run('ReleaseSettings()'); await h.setting('配布先のURL', 'https://drive.google.com/drive/folders/test'); await open(); assert.deepEqual(seen, ['https://drive.google.com/drive/folders/test']);
  await h.setting('配布先のURL', 'https://github.com/owner/player'); await new Promise(setImmediate); assert.equal(h.store.data.settings.releaseDriveURL, 'https://drive.google.com/drive/folders/test'); assert.equal(h.node('modal-notice').classList.contains('is-error'), true);
  await open(); assert.deepEqual(new Set(seen), new Set(['https://drive.google.com/drive/folders/test']), '保存できなかった場所は開かない');
});

test('066 saving begins during pending estimation and ignores late responses after the dialog closes', async t => {
  const h = await Harness(t); let resolve, options, cancelled = 0;
  h.api.downloads = async () => ({}); h.api.cancelDownloadEstimate = async () => cancelled++; h.api.estimateDownload = () => new Promise(r => resolve = r);
  h.api.downloadPlaylist = async input => { options = input; return { job: { playlistId: h.id, status: 'running', total: 12, finished: 0, completed: 0, skipped: 0, failed: 0, active: [], remainingSeconds: 90 } }; };
  h.run('DownloadsDialog()'); await new Promise(setImmediate); assert.equal(h.node('download-start').disabled, false); await h.node('download-start').click(); assert.equal(options.estimateId, undefined); assert.equal(h.node('modal').open, false); assert.equal(cancelled, 1); assert.equal(h.node('download-mini-detail').textContent, '残り約2分');
  resolve({ id: 'late', total: 12, fileBytes: 1, requiredBytes: 1 }); await new Promise(setImmediate); assert.equal(h.run('downloadEstimate'), null); assert.equal(h.node('modal').open, false);
});
test('066 import all keeps the selected parent and includes branches hidden by search', async t => {
  const h = await Harness(t); h.store.Apply({ type: 'create', name: '取り込み先D' }); const destination = h.store.data.activePlaylistId; h.emit('state', h.store.Snapshot()); let received;
  const plan = { id: 'plan', rootPlaylistIds: ['a'], playlists: [{ id: 'a', name: 'A', count: 1, childIds: ['b','s'] }, { id: 'b', name: 'B', count: 1, childIds: [] }, { id: 's', name: 'S', count: 1, childIds: [] }] };
  h.api.commitImport = async (id, ids, options) => { received = { id, ids: Array.from(ids), parentId: options.parentId }; return { state: h.store.Snapshot(), imported: 3, ancestors: 0 }; }; h.api.cancelImport = async () => {};
  h.run(`ImportSelection(${JSON.stringify(plan)})`); h.node('archive-parent').querySelectorAll('.parent-name').find(n => n.textContent === '取り込み先D').onclick(); h.node('archive-search').value = 'B'; h.node('archive-search').oninput();
  await h.node('archive-import-all').onclick(); assert.deepEqual(received, { id: 'plan', ids: ['a','b','s'], parentId: destination }); assert.equal(h.node('modal').open, false);
});
test('lists that already exist are left out of import all, and media alone can be imported into the existing songs', async t => {
  const h = await Harness(t), calls = []; h.api.cancelImport = async () => {};
  h.api.commitImport = async (id, ids, options) => { calls.push([Array.from(ids), options.fillOnly === true]); return { state: h.store.Snapshot(), imported: ids.length, downloaded: 1, filled: 2 }; };
  const plan = { id: 'plan', mode: 'media', fillable: 3, rootPlaylistIds: ['a', 'b'], playlists: [{ id: 'a', name: 'A', count: 1, childIds: [], identical: true, sameName: true }, { id: 'b', name: 'B', count: 1, childIds: [] }] };
  const open = value => h.run(`ImportSelection(${JSON.stringify(value)})`);
  open(plan); assert.match(h.node('archive-lists').textContent, /もうあります/); assert.doesNotMatch(h.node('archive-lists').textContent, /同じ名前あり/);
  assert.equal(h.node('archive-fill').hidden, false); assert.match(h.node('archive-fill').textContent, /まだない動画・音声3件/);
  await h.node('archive-import-all').onclick(); assert.deepEqual(calls.pop(), [['b'], false]); assert.match(h.node('toast').textContent, /リストを1個取り込みました。動画・音声3件も取り込みました。/);
  open(plan); await h.node('archive-fill').querySelector('button').onclick(); assert.deepEqual(calls.pop(), [[], true]); assert.match(h.node('toast').textContent, /(^|\n)動画・音声3件を取り込みました。$/); assert.equal(h.node('modal').open, false);
  const same = { ...plan, playlists: [plan.playlists[0]], rootPlaylistIds: ['a'] };
  open(same); await h.node('archive-import-all').onclick(); assert.deepEqual(calls.pop(), [[], true], '新しいリストがなければ、動画・音声だけを入れる');
  open({ ...same, fillable: 0 }); assert.equal(h.node('archive-fill').hidden, true);
  await h.node('archive-import-all').onclick(); assert.equal(calls.length, 0); assert.equal(h.node('modal').open, true);
});
test('066 unchecking a child cancels parent-wide import while retaining the sibling and empty ancestor summary', async t => {
  const h = await Harness(t); let ids;
  const plan = { id: 'plan', rootPlaylistIds: ['a'], playlists: [{ id: 'a', name: 'A', count: 1, childIds: ['b','s'] }, { id: 'b', name: 'B', count: 1, childIds: [] }, { id: 's', name: 'S', count: 1, childIds: [] }] };
  h.api.commitImport = async (_id, selected) => { ids = Array.from(selected); return { state: h.store.Snapshot(), imported: 2, ancestors: 1 }; }; h.api.cancelImport = async () => {};
  h.run(`ImportSelection(${JSON.stringify(plan)})`); const input = h.node('archive-lists').querySelector('input'); input.checked = true; input.onchange(); h.node('archive-search').value = 'B'; h.node('archive-search').oninput();
  const child = h.node('archive-lists').querySelectorAll('input').find(n => n.value === 'b'); child.checked = false; child.onchange(); assert.match(h.node('archive-selection-summary').textContent, /1個を選択中（ほかに1個は、名前だけ/); await h.submit(); assert.deepEqual(ids, ['s']);
});
test('066 positional drop confirms before changing data, supports cancellation, and inserts at the chosen child position', async t => {
  const h = await Harness(t), s = h.store; s.Apply({ type: 'create', name: '子リスト', parentId: h.id }); const child = s.data.activePlaylistId; s.Apply({ type: 'add', playlistId: child, urls: 'av999' }); h.emit('state', s.Snapshot());
  const anchor = s.Playlist(child).entries[0], item = { playlistId: h.id, entryId: s.Playlist(h.id).entries[0].id }, before = s.Snapshot(); h.api.transferEntry = async args => s.Transfer(args);
  const drop = `DropTrackIntoPlaylist(${JSON.stringify(item)},${JSON.stringify(child)},${JSON.stringify({ targetId: anchor.id, after: false })})`;
  h.run(drop); assert.ok(h.popup()); assert.deepEqual(s.Snapshot(), before); h.run('ClosePopup()'); assert.deepEqual(s.Snapshot(), before);
  h.run(drop); await h.item('にも追加').click(); assert.equal(s.Playlist(child).entries.length, 2); assert.equal(s.Playlist(child).entries[1].id, anchor.id); assert.equal(s.Playlist(h.id).entries.length, 12); assert.equal(h.popup(), null);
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
  for (const id of ['transport-more', 'now-title']) assert.equal(h.node(id).hasAttribute('title'), false, id);
  h.run('CloseModal()'); assert.equal(h.node('new-list').title, 'new');
  assert.match(h.node('transport-more').title, /この曲の終わり.*1\.5倍/); assert.equal(h.node('now-title').title, 'updated title');
  h.windowEvent('blur'); h.emit('speed', 2); h.emit('sleep', { mode: 'off' });
  assert.equal(h.node('transport-more').hasAttribute('title'), false); h.windowEvent('focus');
  assert.match(h.node('transport-more').title, /2倍/); assert.doesNotMatch(h.node('transport-more').title, /この曲の終わり/);
  assert.equal(Object.hasOwn(h.node('transport-more').dataset, 'savedTitle'), false);
});

test('076 lazy rows use updated duration and restore the reorder handle after moving beyond row 80', async t => {
  const h = await Harness(t), p = h.store.Playlist(h.id);
  p.entries = Array.from({ length: 100 }, (_, n) => ({ ...p.entries[0], id: 'lazy-' + n, duration: 0 }));
  h.emit('state', h.store.Snapshot()); const id = p.entries[80].id;
  assert.equal(h.run('pendingRows.size'), 20); h.run("UpdateDuration('lazy-80', 145)");
  h.run("EnsureRowBuilt(entryRows.get('lazy-80'))");
  let row = h.run("entryRows.get('lazy-80')"); assert.match(row.querySelector('.entry-info').textContent, /2:25/);
  p.entries[80].duration = 145; // 実IPCと同様に、次のactionが返す保存状態にも取得済みの長さを含める。
  await row.querySelector('.entry-number').events.keydown({ key: 'ArrowDown', altKey: true, preventDefault() {} }); await new Promise(setImmediate);
  row = h.run("entryRows.get('lazy-80')"); assert.equal(row.classList.contains('pending'), false);
  assert.equal(h.document.activeElement, row.querySelector('.entry-number')); assert.match(row.querySelector('.entry-info').textContent, /2:25/);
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

test('076 the popup closes on window blur, resize, Escape and an outside press, returns focus and never stacks', async t => {
  const h = await Harness(t), anchor = h.node('add-existing'), key = name => h.document.events.keydown({ key: name, target: h.document.activeElement, preventDefault() {}, stopImmediatePropagation() { this.ended = true; } });
  for (const close of [() => h.windowEvent('blur'), () => h.windowEvent('resize'), () => key('Escape'), () => h.document.events.pointerdown({ target: h.document.body }), () => anchor.click()]) { anchor.click(); assert.ok(h.popup()); assert.equal(anchor.getAttribute('aria-expanded'), 'true'); close(); assert.equal(h.popup(), null); assert.equal(anchor.getAttribute('aria-expanded'), 'false'); }
  anchor.click(); const items = h.popup().querySelectorAll('.popup-item'); assert.equal(h.document.activeElement, items[0]); key('ArrowDown'); assert.equal(h.document.activeElement, items[1]); key('ArrowDown'); assert.equal(h.document.activeElement, items[0], '最後の次は最初へ'); key('ArrowUp'); assert.equal(h.document.activeElement, items[1]);
  key('Escape'); assert.equal(h.document.activeElement, anchor); anchor.click(); h.node('new-list').click(); assert.equal(h.document.querySelectorAll('.popup').length, 1); h.run('AddURL()'); assert.equal(h.popup(), null);
});
test('a popup hides the video only while it covers the video, and stays in place when its list is redrawn', async t => {
  const h = await Harness(t); h.play(0); const visible = () => h.bounds.at(-1).visible, slot = { x: 100, y: 100, left: 100, top: 100, right: 600, bottom: 400, width: 500, height: 300 };
  h.node('add-existing').click(); const box = h.popup(); assert.equal(visible(), true, '離れた場所のポップアップでは、動画を隠さない'); box.getBoundingClientRect = () => slot; h.run('PlacePopup()'); assert.equal(visible(), false); h.run('ClosePopup()'); assert.equal(visible(), true);
  const more = h.node('entries').querySelector('.entry-more'); more.getBoundingClientRect = () => ({ ...slot, top: 200, bottom: 230 }); more.click(); const top = h.popup().style.top; h.emit('state', h.store.Snapshot()); assert.equal(more.isConnected, false); h.run('popup.repaint()'); assert.equal(h.popup().style.top, top);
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
  const open = async () => {
    h.run('SetSelectionMode(true); selectedEntries.set(state.playlists[0].entries[0].id, { playlistId: state.activePlaylistId, entryId: state.playlists[0].entries[0].id }); UpdateBulkBar()'); await h.node('bulk-move').click(); assert.equal(h.node('modal-title').textContent, '1曲を追加・移動');
    const target = h.node('modal-body').querySelectorAll('input').find(n => n.value === dest); target.checked = true; target.onchange();
  };
  await open(); await h.submit(); assert.equal(h.node('modal-title').textContent, '重複している曲'); assert.equal(h.run('selectedEntries.size'), 1);
  h.run('CloseModal()'); assert.equal(h.run('selectedEntries.size'), 1);
  await open(); await h.submit(); h.node('duplicate-list').querySelector('input').checked = true; await h.submit();
  assert.equal(h.run('selectedEntries.size'), 0); assert.match(h.node('bulk-bar').querySelector('.bulk-count').textContent, /0曲/); assert.equal(h.store.Playlist(dest).entries.length, 2);
});

test('076 non-root parent picker replaces deleted targets with a valid list and explains an empty choice', async t => {
  const h = await Harness(t); h.run("var fallbackPicker = window.FavecusParentPicker($('modal-body'), state, { selected: 'deleted', allowRoot: false })");
  assert.equal(h.run('fallbackPicker.get()'), h.id); assert.equal(h.node('modal-body').querySelector('.parent-selection').textContent, h.store.Playlist(h.id).name);
  h.run("window.FavecusParentPicker($('modal-body'), { playlists: [], rootPlaylistIds: [] }, { selected: 'deleted', allowRoot: false })");
  assert.match(h.node('modal-body').querySelector('.parent-selection').textContent, /選べるリストがありません/);
});
test('079 breadcrumb shows the current path as plain text and songs in several lists open their locations', async t => {
  const h = await Harness(t), s = h.store, first = s.Playlist(h.id);
  const make = (name, parentId) => { s.Apply({ type: 'create', name, parentId }); return s.data.activePlaylistId; };
  const child = make('<img src=x>子', h.id), grand = make('孫', child);
  s.Apply({ type: 'add', playlistId: grand, urls: first.entries[0].url });
  s.Apply({ type: 'select', playlistId: h.id }); h.emit('state', s.Snapshot());
  EditEntry(h, h.id, 1); assert.equal(h.item('この曲があるリスト'), undefined, '1つのリストだけにある曲では出さない');
  EditEntry(h); await h.item('この曲があるリスト（2）').click(); const places = h.document.querySelectorAll('.popup .place-row');
  assert.equal(h.node('modal').open, false); assert.equal(places.length, 2); assert.ok(places[0].querySelector('.icon'), 'いまのリストに印を出す'); assert.equal(places[1].querySelector('.icon'), null); assert.equal(places[1].querySelector('strong').textContent, '孫'); assert.match(places[1].querySelector('small').textContent, /<img src=x>子$/);
  await places[1].events.click(); await new Promise(setImmediate);
  assert.equal(h.popup(), null); assert.equal(s.data.activePlaylistId, grand);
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
    await h.node('entries').querySelectorAll('.entry')[rowIndex].querySelector('.entry-more').click(); await h.item('この曲があるリスト').click(); await h.document.querySelectorAll('.popup .place-row')[placeIndex].events.click(); await new Promise(setImmediate);
  };
  await open(2, 0); assert.deepEqual(Array.from(h.run('revealed')), ['duplicate-row']);
  await open(2, 1); assert.equal(s.data.activePlaylistId, other); assert.equal(h.run('revealed.length'), 1);
  release({}); await new Promise(setImmediate);
  assert.deepEqual(Array.from(h.run('revealed')), ['duplicate-row', s.Playlist(other).entries[0].id]);
});

test('見出しの鍵から、削除ロックの範囲を選び、解除できる', async t => {
  const h = await Harness(t), ids = ParentTree(h), lock = h.node('list-lock');
  const select = id => h.run("Action({type:'select',playlistId:'" + id + "'})"), on = () => lock.classList.contains('enabled');
  const now = () => { if (!h.popup()) lock.onclick(); return h.popup().querySelector('[aria-checked=true]').textContent; }, pick = async label => { if (!h.popup()) lock.onclick(); await h.item(label).click(); };
  await select(ids.parent); assert.equal(on(), false); assert.equal(now(), 'ロックしない');
  assert.deepEqual(h.popup().querySelectorAll('.popup-item').map(n => n.textContent), ['ロックしない', 'このリストだけ', '中のリストも含める']);
  await pick('このリストだけ'); assert.equal(on(), true); assert.equal(now(), 'このリストだけ'); h.run('ClosePopup()'); await select(ids.a); assert.equal(on(), false);
  await select(ids.parent); await pick('中のリストも含める'); await select(ids.a); assert.equal(on(), true); assert.match(lock.title, /上のリスト/); lock.onclick(); assert.match(h.popup().textContent, /上のリストのロックでも守られています/);
  await pick('このリストだけ'); await select(ids.parent); assert.equal(now(), '中のリストも含める'); await pick('ロックしない'); assert.equal(on(), false);
  await select(ids.a); assert.equal(on(), false, '上のリストの解除は、中のリストも解除する'); await pick('このリストだけ'); assert.match(lock.title, /このリスト/); await pick('ロックしない'); assert.equal(on(), false);
  await select(ids.b); assert.equal(on(), false); h.run('allListsView = true; Render()'); assert.ok(lock.classList.contains('hidden'));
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
  assert.equal(rowB.querySelector('.playlist-lock-badge'), null);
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
  menu.getBoundingClientRect = () => ({ left: 300, right: 600, top: 100, bottom: 400, width: 300, height: 300 }); h.run('SendBounds()'); assert.equal(h.bounds.at(-1).visible, false, '重なっている間は、動画を隠す');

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
  assert.equal(h.document.body.querySelector('.crumb-jump-menu'), null);

  // 再び開いて別リストへ遷移する
  await h.node('breadcrumb').querySelector('.crumb-jump').events.click();
  const reopened = h.document.body.querySelector('.crumb-jump-menu');
  const target = reopened.querySelectorAll('.crumb-jump-item').find(i => i.dataset.playlistId === ids.b);
  await target.events.click();
  await new Promise(setImmediate);
  assert.equal(h.store.data.activePlaylistId, ids.b);
  assert.equal(h.document.body.querySelector('.crumb-jump-menu'), null);

  // 「この曲があるリスト」のポップアップにも、サムネイルが付く
  EditEntry(h, ids.b); await h.item('この曲があるリスト').click();
  const placeRows = h.popup().querySelectorAll('.place-row');
  assert.equal(placeRows.length, 3);
  assert.ok(placeRows.every(r => r.querySelector('.place-thumb')?.tagName === 'img'));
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
  assert.equal(h.document.body.querySelector('.crumb-jump-menu'), null);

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

test('曲行の右クリックメニューから次に再生・最後に再生ができ、押した位置に開いて自動で閉じる', async t => {
  const h = await Harness(t), entry = h.store.Playlist(h.id).entries[2], inserted = [], row = () => h.node('entries').querySelectorAll('.entry').find(r => r.dataset.entryId === entry.id);
  h.api.queueInsert = async (playlistId, entryId, where) => { inserted.push({ playlistId, entryId, where }); return { ok: true }; };
  const press = () => row().events.contextmenu({ clientX: 200, clientY: 180, preventDefault() {} });
  press(); assert.equal(h.item('次に再生'), undefined, '再生していない間は出さない'); h.play(0);
  press(); assert.equal(h.popup().style.left, '200px'); assert.equal(h.popup().style.top, '180px'); await h.item('次に再生').click(); assert.deepEqual(inserted, [{ playlistId: h.id, entryId: entry.id, where: 'next' }]); assert.equal(h.popup(), null);
  press(); await h.item('最後に再生').click(); assert.deepEqual(inserted[1], { playlistId: h.id, entryId: entry.id, where: 'end' });
  press(); h.windowEvent('blur'); assert.equal(h.popup(), null);
  h.run('SetSelectionMode(true)'); press(); assert.equal(h.popup(), null, '選んでいる間は開かない');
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
  assert.match(box.querySelector('.timeline-toolbar').textContent, /^あと2曲、5分05秒/);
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
  h.run(`MovePlaylist('${ids.other}')`);
  const parentRows = h.node('move-parent').querySelectorAll('.parent-row');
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
  assert.equal(homeCard.querySelector('.home-cover-collage'), null, '4分割コラージュは表示しない');
  assert.equal(homeCard.querySelector('.home-cover')?.tagName, 'img');
  const otherCard = h.node('home').querySelectorAll('.home-card').find(n => n.dataset.playlistId === ids.other);
  assert.equal(otherCard.querySelector('.home-cover-collage'), null);

  const s = h.store;
  s.Apply({ type: 'add', playlistId: ids.a, urls: ['av201', 'av202', 'av203', 'av204'].join('\n') });
  h.emit('state', s.Snapshot());
  await h.run(`OpenPlaylist('${ids.a}')`);
  await h.node('breadcrumb').querySelector('.crumb-jump').events.click();
  const menu = h.document.body.querySelector('.crumb-jump-menu');
  const itemA = menu.querySelectorAll('.crumb-jump-item').find(i => i.dataset.playlistId === ids.a);
  const itemB = menu.querySelectorAll('.crumb-jump-item').find(i => i.dataset.playlistId === ids.b);
  assert.equal(itemA.querySelector('.cover-collage'), null);
  assert.equal(itemA.querySelector('.crumb-jump-thumb')?.tagName, 'img');
  assert.equal(itemB.querySelector('.cover-collage'), null);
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
  h.api.transferEntry = async action => s.Transfer(action); h.api.moveTracks = async action => s.TransferMany(action);
  h.run(`TransferEntry('${h.id}', ${JSON.stringify({ ...s.Entry(h.id, entry0.id), playlistId: h.id })})`);
  await h.node('modal-body').querySelectorAll('.chip').find(n => n.textContent === '移動').click(); assert.equal(h.node('modal-submit').textContent, '移動');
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

test('曲のメニューから動画のURLを変え、曲の情報とほかのリストの同じ曲を保てる', async t => {
  const h = await Harness(t), ids = ParentTree(h), s = h.store, entry = s.Playlist(h.id).entries[0], calls = [];
  s.Apply({ type: 'add', playlistId: ids.other, urls: entry.url }); h.emit('state', s.Snapshot());
  h.api.replaceEntryURL = async payload => { calls.push(payload); return { state: s.Apply({ type: 'replace-url', ...payload }), replacedCount: 2, transferredCounts: 5, transferredFavorite: true }; };
  EditEntry(h); await h.item('動画のURLを変える').click(); assert.equal(h.node('modal-title').textContent, '動画のURLを変える'); await h.submit(); assert.equal(calls.length, 0, '空のままでは変えない'); assert.equal(h.node('modal').open, true);
  assert.equal(h.row('同じ動画があるほかのリストも変える（2か所）').querySelector('input').checked, true); h.node('replace-url-input').value = 'https://www.bilibili.com/video/BV1zz411c7mD/'; await h.submit();
  assert.equal(calls.length, 1); assert.equal(calls[0].applyAll, true); assert.equal(s.Entry(h.id, entry.id).videoId, 'BV1zz411c7mD'); assert.equal(s.Playlist(ids.other).entries[0].videoId, 'BV1zz411c7mD'); assert.equal(s.Entry(h.id, entry.id).title, '曲1');
  assert.match(h.node('toast').textContent, /動画のURLを変えました/); EditEntry(h, h.id, 1); await h.item('動画のURLを変える').click(); assert.equal(h.document.querySelectorAll('#modal-body .set-row').length, 0, '1か所だけの曲では、範囲を聞かない');
});

test('一括で外した曲の「元に戻す」は画面の状態を壊さず、戻せなかった件数も知らせる', async t => {
  const h = await Harness(t), s = h.store, list = s.Playlist(h.id), original = list.entries.map(e => e.id), kept = [];
  s.options.trash = items => kept.push(...items);
  h.api.trashList = async () => kept.map(item => ({ id: item.id, label: item.label }));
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
    h.run(`SetSelectionMode(true); for (const e of state.playlists.find(p => p.id === '${h.id}').entries.slice(1, 4)) selectedEntries.set(e.id, { playlistId: '${h.id}', entryId: e.id }); UpdateBulkBar(false)`);
    await h.node('bulk-remove').click();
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
