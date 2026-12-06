'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { ListArtwork } = require('../src/ui/list-artwork.js');
const { Thumbnails, SmallImage, CoverImage, CropRectForFocus, SmartFocus, FlatScore, IsFlatScore, IsPoorScore, FrameQuality, CandidateSeconds } = require('../src/core/thumbnail.cjs');
const flush = () => new Promise(setImmediate);
const png = fs.readFileSync(path.join(__dirname, '../build/music.png'));
const art = 'data:image/png;base64,aWNvbg==';
function ArtworkHarness() {
  let callback; const pending = [], requested = [];
  const list = new ListArtwork({ root: {}, load: (_playlist, id) => { requested.push(id); return new Promise(resolve => pending.push(resolve)); }, observe: fn => { callback = fn; return { observe() {}, disconnect() {} }; } });
  const images = Array.from({ length: 8 }, (_, id) => { const image = {}; list.Add(image, 'p', String(id)); return image; });
  return { list, images, requested, pending, visible: (indexes, value = true) => callback(indexes.map(index => ({ target: images[index], isIntersecting: value }))) };
}
test('list artwork loads at most two visible rows and releases offscreen image data', async () => {
  const h = ArtworkHarness(); h.visible([0, 1, 2, 3]); await flush(); assert.equal(h.requested.length, 0);
  h.list.SetEnabled(true); await flush(); assert.deepEqual(h.requested, ['0', '1']);
  h.visible([2], false); h.pending.shift()(art); await flush(); assert.deepEqual(h.requested, ['0', '1', '3']); assert.equal(h.images[0].src, art);
  h.visible([0], false); assert.equal(h.images[0].src, 'music.png');
  while (h.pending.length) h.pending.shift()(null); await flush(); assert.equal(h.images[1].src, 'music.png'); assert.equal(h.requested.includes('2'), false);
});
test('reset and background changes discard stale artwork and resume only current visible rows', async () => {
  const h = ArtworkHarness(); h.list.SetEnabled(true); h.visible([0]); await flush(); h.list.Reset();
  const image = {}; h.list.Add(image, 'p2', 'new'); h.pending.shift()(art); await flush(); assert.equal(image.src, 'music.png'); assert.equal(h.images[0].src, 'music.png');
  h.list.Reset(); h.list.Add(h.images[0], 'p2', 'new'); h.visible([0]); h.list.SetEnabled(false); await flush(); assert.equal(h.requested.length, 1);
  h.list.SetEnabled(true); await flush(); assert.equal(h.requested.at(-1), 'new');
  h.pending.shift()('https://untrusted.test/image.png'); await flush(); assert.equal(h.images[0].src, 'music.png');
});
test('small artwork keeps image proportions within 128 by 72 and handles an undecodable image', () => {
  let resized;
  const native = { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 1600, height: 900 }), resize: options => { resized = options; return { toPNG: () => png }; } }) };
  assert.ok(SmallImage(art, native).startsWith('data:image/png;base64,')); assert.equal(resized.width, 128); assert.equal(resized.height, 72);
  assert.equal(SmallImage(art, { createFromDataURL: () => ({ isEmpty: () => true }) }), null);
});
test('home cover art is a centered square JPEG of at most 300 pixels, cached separately from the small preview', async () => {
  const calls = [], jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
  const native = { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 1920, height: 1080 }),
    crop: rect => { calls.push(['crop', rect]); return { resize: options => { calls.push(['resize', options]); return { toJPEG: quality => { calls.push(['jpeg', quality]); return jpeg; } }; } }; } }) };
  assert.ok(CoverImage(art, native).startsWith('data:image/jpeg;base64,'));
  assert.deepEqual(calls[0], ['crop', { x: 420, y: 0, width: 1080, height: 1080 }]); assert.equal(calls[1][1].width, 300); assert.equal(calls[1][1].height, 300);
  assert.equal(CoverImage(art, { createFromDataURL: () => ({ isEmpty: () => true }) }), null);
  assert.equal(CoverImage(art, { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 0, height: 0 }) }) }), null);
  const small = { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 100, height: 100 }), crop: () => ({ resize: o => { calls.push(['small', o]); return { toJPEG: () => jpeg }; } }) }) };
  CoverImage(art, small); assert.equal(calls.at(-1)[1].width, 100, '元より大きくしない');
  let resizedSmall = 0, resizedCover = 0;
  const thumbs = new Thumbnails({ Details: async () => ({ pic: 'https://i0.hdslb.com/a.png' }) }, async () => new Response(png), '', '', { resize: () => { resizedSmall++; return 'small'; }, resizeCover: () => { resizedCover++; return 'cover'; } });
  const entry = { type: 'bilibili', videoId: 'BV1xx411c7mD' };
  assert.equal(await thumbs.GetPreview(entry), 'small'); assert.equal(await thumbs.GetPreview(entry, () => true, 'cover'), 'cover');
  assert.equal(await thumbs.GetPreview(entry), 'small'); assert.equal(await thumbs.GetPreview(entry, () => true, 'cover'), 'cover'); assert.deepEqual([resizedSmall, resizedCover], [1, 1], '種類ごとにキャッシュする');
  assert.equal(await new Thumbnails({}, async () => new Response(png), '', '', {}).GetPreview(entry, () => true, 'cover'), null, '変換が無ければ取得しない');
});
function Bitmap(pixel) { const b = Buffer.alloc(32 * 18 * 4); for (let i = 0; i < 32 * 18; i++) { const [blue, green, red] = pixel(i); b[i * 4] = blue; b[i * 4 + 1] = green; b[i * 4 + 2] = red; b[i * 4 + 3] = 255; } return b; }
test('flat (single-colour) images are detected, but real pictures and pictures with a small logo are not', () => {
  const flat = value => IsFlatScore(FlatScore(Bitmap(value)));
  assert.equal(flat(() => [255, 255, 255]), true, '真っ白'); assert.equal(flat(() => [0, 0, 0]), true, '真っ黒'); assert.equal(flat(() => [180, 120, 40]), true, '単色');
  assert.equal(flat(i => [250 + i % 5, 250 + i % 5, 250 + i % 5]), true, 'ほぼ白（わずかな階調）');
  assert.equal(flat(i => i % 10 === 0 ? [0, 0, 0] : [255, 255, 255]), false, '白地に黒い部分が1割ある画像は一色ではない');
  assert.equal(flat(i => [i * 7 % 256, i * 13 % 256, i * 29 % 256]), false, '絵柄のある画像');
  assert.equal(flat(i => i < 32 * 18 / 2 ? [200, 200, 200] : [40, 40, 40]), false, '明暗が2分された画像');
  assert.equal(IsFlatScore(FlatScore(Buffer.alloc(0))), false, '空の入力は一色とみなさない');
});
test('smart crop shifts square cover toward high-detail/skin region only when smart=true', () => {
  const w = 64, h = 36;
  const makePattern = side => {
    const b = Buffer.alloc(w * h * 4);
    for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
      const o = (y * w + x) * 4;
      const inLeft = side === 'left' && x >= 4 && x < 20 && y >= 4 && y < 20;
      const inRight = side === 'right' && x >= 44 && x < 60 && y >= 4 && y < 20;
      if (inLeft || inRight) {
        const stripe = (x + y) % 2 === 0;
        b[o] = stripe ? 150 : 60; b[o + 1] = stripe ? 190 : 80; b[o + 2] = stripe ? 235 : 140; b[o + 3] = 255;
      } else {
        b[o] = 28; b[o + 1] = 28; b[o + 2] = 32; b[o + 3] = 255;
      }
    }
    return b;
  };
  const leftFocus = SmartFocus(makePattern('left'), w, h);
  const rightFocus = SmartFocus(makePattern('right'), w, h);
  assert.ok(leftFocus.fx < 0.35, `左寄り注目点が検出される: ${leftFocus.fx}`);
  assert.ok(rightFocus.fx > 0.65, `右寄り注目点が検出される: ${rightFocus.fx}`);
  const leftRect = CropRectForFocus(1920, 1080, leftFocus);
  const rightRect = CropRectForFocus(1920, 1080, rightFocus);
  assert.ok(leftRect.x < 200 && leftRect.width === 1080 && leftRect.height === 1080);
  assert.ok(rightRect.x > 640 && rightRect.width === 1080 && rightRect.height === 1080);
  const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
  const calls = [];
  const makeNative = bitmap => ({
    createFromDataURL: () => ({
      isEmpty: () => false,
      getSize: () => ({ width: 1920, height: 1080 }),
      resize: () => ({ toBitmap: () => bitmap }),
      crop: rect => { calls.push(rect); return { resize: () => ({ toJPEG: () => jpeg }) }; }
    })
  });
  CoverImage(art, makeNative(makePattern('right')), { smart: false });
  assert.equal(calls.at(-1).x, 420, '未ダウンロード曲（smart=false）は中央クロップを維持');
  CoverImage(art, makeNative(makePattern('right')), { smart: true });
  assert.ok(calls.at(-1).x > 640, 'ダウンロード済み動画（smart=true）は注目点寄りへクロップ');
});
test('downloaded video improves only poor/missing covers by picking the highest-scoring frame, while online songs keep cover without videoshot', async () => {
  const extracted = [];
  const make = (flatSet, scores = {}, extra = {}) => new Thumbnails(
    { Details: async () => ({ bvid: 'BV1xx411c7mD', pic: 'https://i0.hdslb.com/pic.png' }), Request: async () => { throw new Error('online videoshot must not be called'); } },
    async () => new Response(png), '', '',
    {
      flat: data => flatSet.has(data),
      score: data => scores[data] ?? 0,
      extract: async (_file, seconds) => { extracted.push(seconds); return `f-${seconds}`; },
      ...extra
    }
  );
  const entry = { type: 'bilibili', videoId: 'BV1xx411c7mD', part: 1, duration: 200 };
  // オンライン曲（file なし）：videoshot を呼ばず表紙をそのまま返す
  assert.equal(await make(new Set(['flat'])).Improve(entry, 'flat'), 'flat');
  assert.equal(extracted.length, 0);
  // 条件A：ダウンロード済み動画でも正常な表紙なら動画抽出しない
  assert.equal(await make(new Set(['flat'])).Improve(entry, 'real', '/dl/video.mp4'), 'real');
  assert.equal(extracted.length, 0);
  // 条件A：表紙が単色・暗転・未取得のとき、複数時点から最高スコアの非フラットフレームを採用する
  const best = await make(new Set(['flat', 'f-40']), { 'f-70': 25, 'f-100': 80, 'f-130': 40 }).Improve(entry, 'flat', '/dl/video.mp4');
  assert.equal(best, 'f-100');
  assert.deepEqual(extracted, [40, 70, 100, 130]);
  extracted.length = 0;
  const fromMissing = await make(new Set(['f-40']), { 'f-70': 10, 'f-100': 55, 'f-130': 90 }).Improve(entry, null, '/dl/video.mp4');
  assert.equal(fromMissing, 'f-130');
  // 全候補が一色なら元の画像を維持
  assert.equal(await make(new Set(['flat', 'f-40', 'f-70', 'f-100', 'f-130'])).Improve(entry, 'flat', '/dl/video.mp4'), 'flat');
  // CandidateSeconds と FrameQuality の境界確認
  assert.deepEqual(CandidateSeconds(200), [40, 70, 100, 130]);
  assert.deepEqual(CandidateSeconds(1.2), [0]);
  assert.deepEqual(CandidateSeconds(0), [15, 30, 60]);
  assert.equal(IsPoorScore(FlatScore(Bitmap(() => [5, 5, 5]))), true, '暗転を不良表紙と判定');
  assert.equal(FrameQuality(Bitmap(i => [i * 7 % 256, i * 13 % 256, i * 29 % 256]), 32, 18).score > 0, true);
});
test('downloaded video frame improvement is cached per file and retries failures after a minute', async () => {
  let calls = 0, now = 0, fail = false;
  const thumbs = new Thumbnails({}, async () => new Response(png), '', '', {
    flat: data => data === 'flat',
    score: () => 50,
    extract: async () => { calls++; if (fail) throw new Error('ffmpeg failed'); return 'frame'; },
    now: () => now
  });
  const entry = { type: 'bilibili', videoId: 'BV1xx411c7mD', part: 1, duration: 100 };
  assert.equal(await thumbs.Improve(entry, 'flat', '/dl/a.mp4'), 'frame');
  const afterFirst = calls;
  assert.equal(await thumbs.Improve(entry, 'flat', '/dl/a.mp4'), 'frame');
  assert.equal(calls, afterFirst, '同じ動画・同じ画像では再抽出しない');
  assert.equal(await thumbs.Improve(entry, 'real', '/dl/a.mp4'), 'real', '元の画像が変わった（正常表紙）場合はそのまま返す');
  const other = { ...entry, videoId: 'BV1GJ411x7h7' };
  fail = true;
  assert.equal(await thumbs.Improve(other, 'flat', '/dl/b.mp4'), 'flat');
  const failedCalls = calls;
  assert.equal(await thumbs.Improve(other, 'flat', '/dl/b.mp4'), 'flat');
  assert.equal(calls, failedCalls, '失敗は覚え、すぐには再試行しない');
  now = 61000; fail = false;
  assert.equal(await thumbs.Improve(other, 'flat', '/dl/b.mp4'), 'frame', '60秒後に再試行する');
});
test('shared thumbnail jobs keep the two-request cap and recheck duplicates after a slot opens', async () => {
  const releases = new Map(), calls = []; let active = 0, maximum = 0, cancelled = false;
  const thumbs = new Thumbnails({ Details: id => { calls.push(id); active++; maximum = Math.max(maximum, active); return new Promise(resolve => releases.set(id, () => { active--; resolve({ pic: 'https://i0.hdslb.com/a.png' }); })); } }, async () => new Response(png), '', '');
  const entry = id => ({ type: 'bilibili', videoId: id });
  const requests = [thumbs.Get(entry('a')), thumbs.Get(entry('b')), thumbs.Get(entry('c')), thumbs.Get(entry('c')), thumbs.Get(entry('d'), () => !cancelled)];
  await flush(); assert.deepEqual(calls, ['a', 'b']); cancelled = true; releases.get('a')(); await flush(); assert.deepEqual(calls, ['a', 'b', 'c']);
  releases.get('b')(); releases.get('c')(); const results = await Promise.all(requests);
  assert.equal(maximum, 2); assert.equal(results[2], results[3]); assert.equal(results[4], null); assert.equal(thumbs.pending.size, 0);
});
test('small previews cache successful images and briefly cache failures without creating files', async () => {
  let requests = 0, now = 0, fail = true;
  const thumbs = new Thumbnails({ Details: async () => { requests++; if (fail) throw new Error('offline'); return { pic: 'https://i0.hdslb.com/a.png' }; } }, async () => new Response(png), '', '', { resize: () => art, now: () => now });
  const entry = { type: 'bilibili', videoId: 'av123' };
  assert.equal(await thumbs.GetPreview(entry), null); assert.equal(await thumbs.GetPreview(entry), null); assert.equal(requests, 1);
  now = 60001; fail = false; assert.equal(await thumbs.GetPreview(entry), art); assert.equal(await thumbs.GetPreview(entry), art); assert.equal(requests, 2);
  for (let n = 0; n < 100; n++) await thumbs.GetPreview({ ...entry, videoId: `av${n}` });
  assert.equal(thumbs.previews.size, 96); assert.ok(thumbs.cache.size <= 8);
});
