'use strict';
// ポップアップと設定の、その場で保存する編集：失敗したときの戻り、続けて押したとき、作り直された一覧の上での位置。
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
const { Harness } = require('../support/ui-harness.cjs');
const { AutoListSettingsStore } = require('../../src/core/library/auto-list-settings-store.cjs');
const Defaults = require('../../src/core/library/auto-list-settings.cjs').DEFAULT;

const Wait = async () => { for (let i = 0; i < 20; i++) await new Promise(setImmediate); };
const Pressed = h => h.popup().querySelectorAll('.chip').filter(chip => chip.getAttribute('aria-pressed') === 'true').map(chip => chip.textContent);

test('changing one auto-list setting keeps the others, and the reset restores the shared defaults', async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-autolist-')); t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const store = new AutoListSettingsStore(path.join(dir, 'settings.json'));
  const h = await Harness(t, { api: { autoListSettings: async value => value == null ? store.Get() : store.Set(value), autoList: async () => ({}) } });
  const limits = { frequent: 500, recent: 500, unplayed: 500, favorites: 500, history: 500 };
  store.Set({ limits, frequentMin: 5, recentDays: 30 });
  h.run('AutoListSettings()'); await Wait();
  await h.setting('よく聴く曲', '10'); await Wait();
  assert.deepEqual(store.Get(), { limits: { ...limits, frequent: 10 }, frequentMin: 5, recentDays: 30 });
  await h.setting('「よく聴く曲」に入る回数', '3'); await Wait();
  assert.deepEqual(store.Get(), { limits: { ...limits, frequent: 10 }, frequentMin: 3, recentDays: 30 });
  h.row('最初の設定').querySelector('button').click(); await Wait();
  assert.deepEqual(store.Get(), { limits: { ...Defaults.limits }, frequentMin: Defaults.frequentMin, recentDays: Defaults.recentDays });
});

test('a setting that could not be saved goes back to the saved value', async t => {
  const h = await Harness(t);
  h.run('DiscordSettings()'); await h.setting('再生中の曲をDiscordに表示する', true); await Wait();
  assert.equal(h.store.data.settings.discordEnabled, false, 'Application IDがないので保存できない');
  assert.equal(h.row('再生中の曲をDiscordに表示する').querySelector('input').checked, false);
  h.run(`const failing = SettingsPick('試し', [['a', 'A'], ['b', 'B']], 'a', async () => { throw new Error('保存できません'); }); SettingsPage('試し', failing)`);
  await h.setting('試し', 'b'); await Wait();
  assert.equal(h.row('試し').querySelector('select').value, 'a');
});

test('automatic saving starts without the nested lists, and returns to the previous choice on failure', async t => {
  const rules = {}; let fail = false;
  const h = await Harness(t, { api: { autoDownloadsGet: async () => ({ ...rules }), autoDownloadsSet: async (id, rule) => { if (fail) throw new Error('保存できません'); rules[id] = rule; } } });
  h.store.Apply({ type: 'create', name: '中のリスト', parentId: h.id, select: false }); h.run(`state = ${JSON.stringify(h.store.data)}`);
  h.run(`ListMenu('${h.id}')`); await Wait();
  h.chip('音声').click(); await Wait();
  assert.equal(rules[h.id].includeChildren, false); assert.deepEqual(Pressed(h), ['音声']);
  fail = true; h.chip('1080p').click(); await Wait();
  assert.deepEqual(Pressed(h), ['音声']); assert.equal(rules[h.id].kind, 'audio');
  h.run('popup.repaint()'); assert.deepEqual(Pressed(h), ['音声']);
});

test('pressing Enter twice creates one playlist', async t => {
  let h; h = await Harness(t, { api: { action: async value => { await Wait(); return h.store.Apply(value); } } });
  const before = h.store.data.playlists.length; h.run('NewList()');
  const input = h.popup().querySelector('input'); input.value = '新しいリスト';
  input.onkeydown({ key: 'Enter', preventDefault() {} }); input.onkeydown({ key: 'Enter', preventDefault() {} }); await Wait(); await Wait(); await Wait();
  assert.equal(h.store.data.playlists.length, before + 1);
});

test('a new name survives another change made before the reply arrives', async t => {
  let h; h = await Harness(t, { api: { action: async value => { await Wait(); return h.store.Apply(value); } } });
  h.run('ListMenu()'); const input = h.popup().querySelector('input'); input.value = '新しい名前'; input.onchange();
  void h.setting('全体再生に含める', false); await Wait(); await Wait(); await Wait();
  assert.equal(h.store.Playlist(h.id).name, '新しい名前'); assert.equal(h.store.Playlist(h.id).includeInAll, false);
});

test('a popup opened from a button that was redrawn stays where the previous one was', async t => {
  const h = await Harness(t);
  h.run('allListsView = true; Render()'); await Wait();
  h.node('home').querySelector('.home-card-more').click(); await Wait(); h.item('編集').click(); await Wait();
  void h.setting('全体再生に含める', false); await Wait();
  assert.equal(h.run('popup.anchor.isConnected'), false); const rect = h.run('popup.rect');
  h.item('削除ロック').click(); await Wait();
  assert.equal(h.run('popup.rect'), rect);
});

test('arrow keys move through the items even when none has the focus yet', async t => {
  const h = await Harness(t), press = key => h.document.dispatchEvent(new (h.run('Event'))('keydown', { key }));
  h.run(`OpenMenu($('list-menu'), '試し', [['一つめ', () => {}], ['二つめ', () => {}], ['三つめ', () => {}]])`);
  const focused = () => h.document.activeElement?.textContent;
  h.document.activeElement?.blur?.(); press('ArrowUp'); assert.equal(focused(), '三つめ');
  press('ArrowUp'); assert.equal(focused(), '二つめ'); press('ArrowDown'); press('ArrowDown'); assert.equal(focused(), '一つめ'); press('ArrowUp'); press('ArrowUp'); press('ArrowDown'); assert.equal(focused(), '三つめ');
});

test('late autoDownloadsGet reply keeps typed list name and does not repaint a follow-up delete popup', async t => {
  let resolveRule;
  const h = await Harness(t, { api: { autoDownloadsGet: () => new Promise(resolve => { resolveRule = resolve; }) } });
  h.store.Apply({ type: 'create', name: '子リスト', parentId: h.id, select: false }); h.run(`state = ${JSON.stringify(h.store.data)}`);
  h.run(`ListMenu('${h.id}')`);
  const input = h.popup().querySelector('input');
  input.value = '入力途中の名前'; input.oninput();
  resolveRule({ [h.id]: { kind: 'audio', height: 720 } }); await Wait();
  assert.equal(h.popup().querySelector('input').value, '入力途中の名前', '自動保存設定が届いても入力途中の名前を消さない');

  // 応答前に削除確認へ移った場合は、削除確認のスイッチ状態を後からリセットしない
  const h2 = await Harness(t, { api: { autoDownloadsGet: () => new Promise(resolve => { resolveRule = resolve; }) } });
  h2.store.Apply({ type: 'create', name: '子リスト', parentId: h2.id, select: false }); h2.run(`state = ${JSON.stringify(h2.store.data)}`);
  h2.run(`ListMenu('${h2.id}')`);
  h2.item('プレイリストを削除').click(); await Wait();
  await h2.setting('中のリストも削除する', true);
  resolveRule({}); await Wait();
  assert.equal(h2.popup().querySelector('input.switch').checked, true);
});

test('closing a modal dismisses any popup inside it, and ViewSettings / PlaybackSettings / DisplaySettings roll back on save failure', async t => {
  let closedCount = 0;
  const h = await Harness(t, {
    api: {
      listViewSet: async () => { throw new Error('並べ替え保存失敗'); },
      outputGet: async () => 'USB DAC',
      outputSet: async () => { throw new Error('出力先変更失敗'); }
    }
  });
  h.run('Settings(); OpenPopup($("settings-sections").querySelector("button"), "内ポップアップ", () => {}, { onClose: () => { window.__closed = true; } })');
  assert.ok(h.popup());
  h.run('CloseModal()');
  assert.equal(h.popup(), null, 'モーダル閉鎖で内部ポップアップも閉じる');
  assert.equal(h.run('window.__closed'), true);

  // ViewSettings の失敗時ロールバック
  h.run('allListsView = false; Render(); ViewSettings()');
  h.chip('曲名').click(); await Wait();
  assert.ok(Pressed(h).includes('手動'), 'listViewSet 失敗時は元のチップ選択へ戻る');

  // PlaybackSettings の非同期初期値へのロールバック
  h.run('PlaybackSettings()'); await Wait();
  assert.equal(h.row('音の出力先').querySelector('select').value, 'USB DAC');
  await h.setting('音の出力先', ''); await Wait();
  assert.equal(h.row('音の出力先').querySelector('select').value, 'USB DAC');

  // DisplaySettings の失敗時ロールバック
  h.api.action = async () => { throw new Error('設定保存失敗'); };
  h.run('DisplaySettings()');
  await h.setting('使っていない間はサムネイル表示にする', !h.store.data.settings.autoThumbnailEnabled); await Wait();
  assert.equal(h.row('切り替えるまでの時間').querySelector('select').disabled, !h.store.data.settings.autoThumbnailEnabled);
  void closedCount;
});

test('context-menu popup closes on entry-info pointerdown, AddURL resets note when cleared, and BulkRemove undo shows a single toast', async t => {
  const h = await Harness(t, {
    seed(store, id) { store.Apply({ type: 'add', playlistId: id, urls: 'av111\nav222' }); },
    api: { resolveURL: async () => { throw new Error('URLエラー'); } }
  });
  h.run('allListsView = false; Render()');
  const row = h.node('entries').querySelector('.entry'), info = row.querySelector('.entry-info');
  h.run(`EntryMenu(state.playlists[0].entries[0], document.querySelector('.entry-info'), { x: 40, y: 40 })`);
  assert.ok(h.popup());
  const down = new (h.run('Event'))('pointerdown', { bubbles: true });
  info.dispatchEvent(down);
  assert.equal(h.popup(), null, '右クリック起動時は entry-info 上の pointerdown でも閉じる');

  // AddURL で入力を空に戻したらエラー文を消して初期案内に戻す
  h.run('AddURL({ url: "bad" })'); await Wait();
  assert.match(h.node('url-analysis').textContent, /URLエラー/);
  h.node('url-input').value = ''; h.node('url-input').oninput();
  assert.match(h.node('url-analysis').textContent, /動画と再生リストのURLを使えます/);
  h.run('CloseModal()');

  // BulkRemove の Undo トーストが重複しない
  const trashed = [];
  h.api.trashList = async () => [...trashed];
  h.api.action = async action => {
    if (action.type === 'remove-many') for (const id of action.entryIds) trashed.push({ id: 't-' + id });
    return h.store.Apply(action);
  };
  h.api.trashRestore = async () => { trashed.length = 0; return []; };
  h.run('SetSelectionMode(true); BulkSelectAll()');
  await h.run('BulkRemove()'); await Wait();
  await h.node('toast').querySelector('.toast-undo').click(); await Wait();
  assert.equal(h.node('toast').textContent, '2曲を元に戻しました。');
});

test('URL追加は、確認に失敗しても同じURLのまま確認し直せる', async t => {
  let calls = 0;
  const h = await Harness(t, { api: { resolveURL: async () => { if (++calls === 1) throw new Error('通信できません'); return { kind: 'video', video: { title: '取得名' }, sources: [] }; } } });
  h.run('AddURL({ url: "https://www.bilibili.com/video/BV1xx411c7mD" })'); await Wait();
  const retry = h.node('url-related').querySelector('button');
  assert.equal(retry.textContent, 'もう一度確認');
  assert.equal(h.node('url-related').classList.contains('hidden'), false);
  assert.equal(h.node('modal-submit').disabled, true);
  retry.click(); await Wait();
  assert.equal(calls, 2);
  assert.equal(h.node('url-title').value, '取得名');
  assert.equal(h.node('modal-submit').disabled, false);
  assert.equal(h.node('url-related').classList.contains('hidden'), true, '確認できたら、やり直すボタンは残さない');
});

test('保存データの整理を確認の画面で取り消したら、知らせを出さない', async t => {
  let answer = '';
  const h = await Harness(t, { api: { organizeAudio: async () => answer, duplicateAudioSummary: async () => ({ count: 1, bytes: 1000 }), unusedDownloadsSummary: async () => ({ count: 0, bytes: 0 }), downloads: async () => ({}) } });
  const clean = async () => { h.row('動画と重複する音声').querySelector('button').click(); await Wait(); h.document.querySelectorAll('.popup button').find(b => b.textContent === '音声を削除').click(); await Wait(); };
  h.run('DownloadSettings()'); await Wait(); await clean();
  assert.equal(h.node('modal-notice').classList.contains('hidden'), true);
  answer = '1件を削除しました。'; await clean();
  assert.equal(h.node('modal-notice').textContent, '1件を削除しました。');
});

test('保存したデータを消す画面は、形式を選べ、残した件数を知らせ、取り消すと何も消さない', async t => {
  const calls = []; let kept = 0, kinds = { video: 2097152, audio: 1048576 };
  const h = await Harness(t, { api: { savedSummary: async () => ({ count: 2, bytes: 3145728, kinds, shared: 0, auto: true }), removeSaved: async target => { calls.push(target); return { removed: 1, freed: 1, kept }; } } });
  const press = async text => { h.document.querySelectorAll('.popup button').find(b => b.textContent === text).click(); await Wait(); };
  const open = async () => { h.run('RemoveSavedPopup({ playlistId: "p", entryId: "e", entryURL: "u" }, document.getElementById("transport-more"))'); await Wait(); };
  await open(); assert.match(h.document.querySelector('.popup-text').textContent, /動画と音声（3\.0 MB）.*\n自動で保存/);
  await press('キャンセル'); assert.equal(calls.length, 0);
  await open(); await press('音声だけ'); assert.match(h.document.querySelector('.popup-text').textContent, /音声（1\.0 MB）/); await press('消す');
  assert.deepEqual([...calls[0].kinds], ['audio']); assert.equal(h.node('toast').textContent, '保存したデータを消しました。');
  kept = 1; await open(); await press('消す'); assert.match(h.node('toast').textContent, /1件を消しました。再生中か使用中の1件は残しました。/);
  kinds = { video: 2097152, audio: 0 }; await open(); assert.match(h.document.querySelector('.popup-text').textContent, /保存した動画（2\.0 MB）/); await press('消す'); assert.deepEqual([...calls.at(-1).kinds], ['video'], '画面に出した形式だけを消す');
});
