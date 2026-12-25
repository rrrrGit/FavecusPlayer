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
  press('ArrowUp'); assert.equal(focused(), '二つめ'); press('ArrowDown'); press('ArrowDown'); assert.equal(focused(), '一つめ'); press('ArrowUp'); assert.equal(focused(), '三つめ');
});
