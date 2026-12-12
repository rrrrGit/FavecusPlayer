'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { ThumbarController, CreateBitmap } = require('../../src/core/desktop/thumbar.cjs');
const { TrackNotice } = require('../../src/core/desktop/track-notice.cjs');
const { Store } = require('../../src/core/library/store.cjs');
const os = require('node:os');

test('ThumbarController builds 20x20 icons, deduplicates updates, and invokes playback commands on win32', () => {
  const created = [];
  const fakeNativeImage = { createFromBitmap: (buf, size) => { const item = { bytes: buf.length, size }; created.push(item); return item; } };
  const commands = [];
  const ctrl = new ThumbarController(fakeNativeImage, cmd => commands.push(cmd), { platform: 'win32' });
  assert.equal(created.length, 4);
  assert.equal(CreateBitmap(({ rect }) => rect(0, 0, 2, 2)).length, 20 * 20 * 4);

  const calls = [];
  const fakeWin = { isDestroyed: () => false, setThumbarButtons: btns => { calls.push(btns); return true; } };

  assert.equal(ctrl.Update(fakeWin, { hasTrack: false, playing: false, canPlay: true }), true);
  assert.equal(ctrl.Update(fakeWin, { hasTrack: false, playing: false, canPlay: true }), false, '同状態なら再適用しない');
  assert.deepEqual(calls[0].map(b => b.tooltip), ['前の曲', '再生', '次の曲']);
  assert.deepEqual(calls[0][0].flags, ['disabled']);
  assert.deepEqual(calls[0][1].flags, []);

  assert.equal(ctrl.Update(fakeWin, { hasTrack: true, playing: true, canPlay: true }), true);
  assert.deepEqual(calls[1].map(b => b.tooltip), ['前の曲', '一時停止', '次の曲']);
  assert.deepEqual(calls[1][0].flags, []);
  calls[1][0].click();
  calls[1][1].click();
  calls[1][2].click();
  assert.deepEqual(commands, ['previous', 'toggle', 'next']);

  const nonWin = new ThumbarController(fakeNativeImage, () => {}, { platform: 'darwin' });
  assert.equal(nonWin.Update(fakeWin, { hasTrack: true, playing: true, canPlay: true }), false);
});

test('TrackNotice notifies silently only on background track changes when enabled and prevents duplicates', () => {
  const shown = [];
  let closed = 0;
  class FakeNotification {
    static isSupported() { return true; }
    constructor(opts) { this.opts = opts; this.handlers = {}; }
    on(event, fn) { this.handlers[event] = fn; }
    show() { shown.push(this); }
    close() { closed++; }
  }
  let clicked = 0;
  const notice = new TrackNotice(FakeNotification, { onClick: () => { clicked++; } });

  // 既定 OFF では通知しない（曲は記憶される）
  assert.equal(notice.Observe({ entryId: 'e1', title: '曲1', playlistName: 'PL', foreground: false, enabled: false, paused: false }), false);
  assert.equal(shown.length, 0);

  // 前面表示中は通知せず記憶する。その後バックグラウンドになっても同曲では通知しない
  assert.equal(notice.Observe({ entryId: 'e2', title: '曲2', playlistName: 'PL', foreground: true, enabled: true, paused: false }), false);
  assert.equal(notice.Observe({ entryId: 'e2', title: '曲2', playlistName: 'PL', foreground: false, enabled: true, paused: false }), false);
  assert.equal(shown.length, 0);

  // バックグラウンド中に次曲へ切り替わると音なしで 1 回通知
  assert.equal(notice.Observe({ entryId: 'e3', title: '曲3', playlistName: 'お気に入り', foreground: false, enabled: true, paused: false }), true);
  assert.equal(shown.length, 1);
  assert.equal(shown[0].opts.title, '曲3');
  assert.equal(shown[0].opts.body, 'お気に入り');
  assert.equal(shown[0].opts.silent, true);
  shown[0].handlers.click();
  assert.equal(clicked, 1);

  // さらに次曲へ変わると前の通知を閉じて新しく出す
  assert.equal(notice.Observe({ entryId: 'e4', title: '曲4', playlistName: '', foreground: false, enabled: true, paused: false }), true);
  assert.equal(closed, 1);
  assert.equal(shown.length, 2);
});

test('trackChangeNotice defaults to false and persists in Store settings', () => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-notice-'));
  try {
    const s = new Store(dir);
    assert.equal(s.data.settings.trackChangeNotice, false);
    s.Apply({ type: 'settings', settings: { trackChangeNotice: true } });
    assert.equal(new Store(dir).data.settings.trackChangeNotice, true);
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
});
