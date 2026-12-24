'use strict';
// v0.7.0 Step12：iPhone版（JavaScriptCore）のBilibili情報取得の入口を、偽のhostで確認する。応答はすべて合成データ（実在の動画・アカウントではない）。
const { test } = require('node:test');
const assert = require('node:assert/strict');
const Bili = require('../../src/core/bilibili/bilibili-runtime.cjs');

const audio = { id: 30280, bandwidth: 192000, codecs: 'mp4a.40.2', baseUrl: 'https://upos.bilivideo.com/a/30280.m4s', size: 1000 };
const view = { code: 0, data: { bvid: 'BV1aaaaaaaaa', aid: 1, duration: 100, pic: 'https://i0.hdslb.com/pic.jpg', pages: [{ page: 1, cid: 7, duration: 100 }] } };
function Host(handler) {
  const calls = [];
  globalThis.__favecusHost = { request: async (method, url, init) => { const { headers, body } = JSON.parse(init); calls.push({ method, url, headers, body }); return JSON.stringify(await handler(new URL(url), calls.length)); } };
  return calls;
}

test('resolve asks only api.bilibili.com with a Referer, sends no cookies from JS, and returns the chosen audio stream', async () => {
  const calls = Host(url => ({ status: 200, json: url.pathname === '/x/web-interface/view' ? view : { code: 0, data: { dash: { audio: [audio], video: [] }, timelength: 100000 } } }));
  const result = await Bili.Resolve({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/', kind: 'audio', height: 720 });
  assert.equal(result.error, undefined, JSON.stringify(result));
  assert.equal(result.resolved.streams[0].urls[0], audio.baseUrl); assert.equal(result.resolved.duration, 100);
  assert.deepEqual(calls.map(c => new URL(c.url).origin), ['https://api.bilibili.com', 'https://api.bilibili.com']);
  assert.ok(calls.every(c => c.headers.Referer === 'https://www.bilibili.com/' && !('Cookie' in c.headers)));
});

test('HTTP 412, 429 and 401 stop immediately without retrying in another way; HTTP 403 reports status without stopBatch', async () => {
  for (const status of [412, 429, 401]) {
    const calls = Host(() => ({ status, json: null }));
    const result = await Bili.Resolve({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/', kind: 'audio' });
    assert.equal(result.stopBatch, true, String(status)); assert.equal(result.httpStatus, status); assert.equal(calls.length, 1);
  }
  const calls403 = Host(() => ({ status: 403, json: null }));
  const result403 = await Bili.Resolve({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/', kind: 'audio' });
  assert.equal(result403.stopBatch, undefined); assert.equal(result403.httpStatus, 403); assert.equal(calls403.length, 1);
});

test('login-required and risk-control codes stop with a message; a protected stream is refused', async () => {
  Host(() => ({ status: 200, json: { code: -101 } }));
  let result = await Bili.Resolve({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/', kind: 'audio' });
  assert.match(result.error, /ログインが必要/); assert.equal(result.stopBatch, true);
  Host(url => ({ status: 200, json: url.pathname === '/x/web-interface/view' ? view : { code: -352 } }));
  result = await Bili.Resolve({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/', kind: 'audio' });
  assert.equal(result.stopBatch, true);
  Host(url => ({ status: 200, json: url.pathname === '/x/web-interface/view' ? view : { code: 0, data: { dash: { audio: [audio], video: [] }, is_drm: 1 } } }));
  result = await Bili.Resolve({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/', kind: 'audio' });
  assert.match(result.error, /保護された動画/);
});

test('an invalid video URL is refused before any request', async () => {
  const calls = Host(() => ({ status: 200, json: view }));
  const result = await Bili.Resolve({ url: 'https://evil.example.com/video/BV1aaaaaaaaa/', kind: 'audio' });
  assert.ok(result.error); assert.equal(calls.length, 0);
});

test('profile reports the login state without exposing anything else', async () => {
  Host(() => ({ status: 200, json: { code: 0, data: { isLogin: true, mid: 4242, uname: 'テスト', secret: 'x' } } }));
  assert.deepEqual(await Bili.Profile(), { loggedIn: true, uid: '4242', name: 'テスト' });
  Host(() => ({ status: 200, json: { code: -101 } }));
  assert.deepEqual(await Bili.Profile(), { loggedIn: false });
  // リスク制御・混雑では、ログアウト扱いにしない（Swift側は error のときログイン情報を消さない）
  for (const code of [-352, -412, -509]) {
    Host(() => ({ status: 200, json: { code } }));
    const result = await Bili.Profile();
    assert.equal(result.loggedIn, undefined); assert.ok(result.error); assert.equal(result.stopBatch, true);
  }
});

test('info returns the title and length from the view API only (part title for later parts)', async () => {
  const calls = Host(() => ({ status: 200, json: { code: 0, data: { bvid: 'BV1aaaaaaaaa', aid: 1, title: ' 曲名 ', duration: 300, pages: [{ page: 1, cid: 7, duration: 300, part: 'p1' }, { page: 2, cid: 8, duration: 120, part: '後編' }] } } }));
  assert.deepEqual(await Bili.Info({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/' }), { title: '曲名', duration: 300, thumbnailURL: null });
  assert.deepEqual(await Bili.Info({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/?p=2' }), { title: '曲名 P2 後編', duration: 120, thumbnailURL: null });
  assert.ok(calls.every(call => call.url.includes('/x/web-interface/view')), 'view以外は呼ばない');
  Host(() => ({ status: 412, json: {} }));
  const refused = await Bili.Info({ url: 'BV1aaaaaaaaa' });
  assert.ok(refused.error); assert.equal(refused.stopBatch, true);
  assert.ok((await Bili.Info({ url: 'https://example.com/x' })).error);
});

test('shots picks the preview cell near 60 seconds using only view and videoshot, and stops on a refusal', async () => {
  const shot = { index: [0, 10, 20, 30, 40, 50, 60, 70, 80, 90], image: ['//i0.hdslb.com/bfs/videoshot/a.jpg'], img_x_len: 5, img_y_len: 2, img_x_size: 160, img_y_size: 90 };
  const calls = Host(url => ({ status: 200, json: url.pathname === '/x/web-interface/view' ? { code: 0, data: { bvid: 'BV1aaaaaaaaa', aid: 1, duration: 400, pages: [{ page: 1, cid: 7, duration: 400 }] } } : { code: 0, data: shot } }));
  const result = await Bili.Shots({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/' });
  assert.deepEqual(result.cell, { sheet: 'https://i0.hdslb.com/bfs/videoshot/a.jpg', x: 160, y: 90, width: 160, height: 90, time: 60 });
  assert.deepEqual(calls.map(c => new URL(c.url).pathname), ['/x/web-interface/view', '/x/player/videoshot']);
  assert.ok(calls.every(c => new URL(c.url).host === 'api.bilibili.com'));
  Host(() => ({ status: 412, json: {} }));
  const refused = await Bili.Shots({ url: 'BV1aaaaaaaaa' });
  assert.ok(refused.error); assert.equal(refused.stopBatch, true);
  Host(url => ({ status: 200, json: url.pathname === '/x/web-interface/view' ? { code: 0, data: { bvid: 'BV1aaaaaaaaa', aid: 1, duration: 400, pages: [{ page: 1, cid: 7 }] } } : { code: 0, data: { index: [], image: [] } } }));
  assert.match((await Bili.Shots({ url: 'BV1aaaaaaaaa' })).error, /プレビュー画像がありません/);
});

test('the stream for one thumbnail scene reuses the details asked for just before, only once and only for the same video', async () => {
  const video = height => ({ id: { 640: 16, 1920: 80 }[height], height, codecs: 'avc1.64', bandwidth: 1000, baseUrl: `https://upos.bilivideo.com/${height}.m4s`, segment_base: { initialization: '0-99', index_range: '100-199' } });
  let dash = { audio: [audio], video: [video(640), video(1920)] };
  const calls = Host(url => ({ status: 200, json: url.pathname === '/x/web-interface/view' ? view : { code: 0, data: { dash, timelength: 100000 } } })), paths = () => calls.splice(0).map(c => new URL(c.url).pathname);
  const url = 'https://www.bilibili.com/video/BV1aaaaaaaaa/', scene = { url, kind: 'video', height: 1080, scene: true };
  await Bili.Info({ url }); const first = await Bili.Resolve(scene);
  assert.deepEqual(paths(), ['/x/web-interface/view', '/x/player/playurl']);
  assert.deepEqual([first.resolved.thumbnailVideo.height, first.resolved.thumbnailVideo.urls[0]], [1080, 'https://upos.bilivideo.com/1920.m4s'], '縦長の動画でも1080pを選ぶ');
  await Bili.Resolve(scene); assert.deepEqual(paths(), ['/x/web-interface/view', '/x/player/playurl']);
  await Bili.Info({ url }); await Bili.Resolve({ ...scene, scene: undefined }); assert.equal(paths().filter(path => path.endsWith('view')).length, 2, '保存では、いつも取得し直す');
  dash = { audio: [], video: [] }; const none = await Bili.Resolve(scene); assert.equal(none.unsupported, true); assert.equal(none.stopBatch, undefined);
});

// v0.7.1 Step1：複数パートの動画は、指定したパートのcidで配信先を求め、そのパートの長さを返す（全体やP1の長さと取り違えない）。
test('resolve for a later part asks playurl with that part cid and returns that part length, not the whole video length', async () => {
  const multi = { code: 0, data: { bvid: 'BV1aaaaaaaaa', aid: 1, duration: 600, pic: 'https://i0.hdslb.com/pic.jpg', pages: [{ page: 1, cid: 7, duration: 300 }, { page: 2, cid: 8, duration: 120 }, { page: 3, cid: 9, duration: 180 }] } };
  const calls = Host(url => ({ status: 200, json: url.pathname === '/x/web-interface/view' ? multi : { code: 0, data: { dash: { audio: [audio], video: [] }, timelength: 120000 } } }));
  const result = await Bili.Resolve({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/?p=2', kind: 'audio', height: 720 });
  assert.equal(result.error, undefined, JSON.stringify(result));
  assert.equal(result.resolved.duration, 120);
  const play = calls.find(c => new URL(c.url).pathname.endsWith('/playurl'));
  assert.equal(new URL(play.url).searchParams.get('cid'), '8');
});

test('resolve for a part that does not exist fails instead of falling back to another part', async () => {
  const multi = { code: 0, data: { bvid: 'BV1aaaaaaaaa', aid: 1, duration: 600, pic: 'https://i0.hdslb.com/pic.jpg', pages: [{ page: 1, cid: 7, duration: 300 }, { page: 2, cid: 8, duration: 120 }] } };
  const calls = Host(url => ({ status: 200, json: url.pathname === '/x/web-interface/view' ? multi : { code: 0, data: { dash: { audio: [audio], video: [] }, timelength: 1000 } } }));
  const result = await Bili.Resolve({ url: 'https://www.bilibili.com/video/BV1aaaaaaaaa/?p=5', kind: 'audio', height: 720 });
  assert.match(result.error, /パート/);
  assert.ok(!calls.some(c => new URL(c.url).pathname.endsWith('/playurl')));
});
