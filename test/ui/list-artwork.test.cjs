'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { ListArtwork, ShowsWhole } = require('../../src/ui/list-artwork.js');
const { Thumbnails, SmallImage, FlatScore, IsFlatScore, IsPoorScore, FrameQuality } = require('../../src/core/media/thumbnail.cjs');
const { ScenePicks } = require('../../src/core/media/scene-picks.cjs');
const { LoadCascade, DetectAnimeFaces, FaceBonus } = require('../../src/core/media/anime-face.cjs');
const flush = () => new Promise(setImmediate);
const png = fs.readFileSync(path.join(__dirname, '../../build/music.png'));
const art = 'data:image/png;base64,aWNvbg==';
function ArtworkHarness() {
  let callback; const pending = [], requested = [];
  const list = new ListArtwork({ root: {}, load: (_playlist, id) => { requested.push(id); return new Promise(resolve => pending.push(resolve)); }, observe: fn => { callback = fn; return { observe() {}, disconnect() {} }; } });
  const images = Array.from({ length: 8 }, (_, id) => { const image = {}; list.Add(image, 'p', String(id)); return image; });
  return { list, images, requested, pending, visible: (indexes, value = true) => callback(indexes.map(index => ({ target: images[index], isIntersecting: value }))) };
}
test('list artwork loads up to six visible rows in parallel and releases offscreen image data', async () => {
  const h = ArtworkHarness(); h.visible([0, 1, 2, 3, 4, 5, 6, 7]); await flush(); assert.equal(h.requested.length, 0);
  h.list.SetEnabled(true); await flush(); assert.deepEqual(h.requested, ['0', '1', '2', '3', '4', '5']);
  h.visible([6], false); h.pending.shift()(art); await flush(); assert.deepEqual(h.requested, ['0', '1', '2', '3', '4', '5', '7']); assert.equal(h.images[0].src, art);
  h.visible([0], false); assert.equal(h.images[0].src, 'music.png');
  while (h.pending.length) h.pending.shift()(null); await flush(); assert.equal(h.images[1].src, 'music.png'); assert.equal(h.requested.includes('6'), false);
});
test('reset and background changes discard stale artwork and resume only current visible rows', async () => {
  const h = ArtworkHarness(); h.list.SetEnabled(true); h.visible([0]); await flush(); h.list.Reset();
  const image = {}; h.list.Add(image, 'p2', 'new'); h.pending.shift()(art); await flush(); assert.equal(image.src, 'music.png'); assert.equal(h.images[0].src, 'music.png');
  h.list.Reset(); h.list.Add(h.images[0], 'p2', 'new'); h.visible([0]); h.list.SetEnabled(false); await flush(); assert.equal(h.requested.length, 1);
  h.list.SetEnabled(true); await flush(); assert.equal(h.requested.at(-1), 'new');
  h.pending.shift()('https://untrusted.test/image.png'); await flush(); assert.equal(h.images[0].src, 'music.png');
});
test('the 16:9 frame is filled only while most of the image stays visible', () => {
  for (const [width, height] of [[1920, 1080], [320, 200], [1146, 717], [300, 200], [1000, 480]]) assert.equal(ShowsWhole(width, height), false, `${width}x${height}`);
  for (const [width, height] of [[256, 256], [320, 240], [180, 320], [1920, 800], [0, 0], [0, 100], [100, 0]]) assert.equal(ShowsWhole(width, height), true, `${width}x${height}`);
  const h = ArtworkHarness(), image = h.images[0], marks = [];
  image.classList = { toggle: (name, value) => marks.push([name, value]) };
  image.naturalWidth = 256; image.naturalHeight = 256; image.onload();
  image.naturalWidth = 320; image.naturalHeight = 180; image.onload();
  assert.deepEqual(marks, [['whole', true], ['whole', false]], '画像が替わるたびに決め直す');
});
test('the shared music icon is never cropped by the 16:9 frames of the lists', () => {
  const css = fs.readFileSync(path.join(__dirname, '../../src/ui/style.css'), 'utf8').replace(/\r\n/g, '\n');
  const whole = css.match(/:is\(([^)]*)\):is\(\.whole,\[src="music\.png"\]\) \{\n  object-fit: contain;/);
  const frames = [...css.matchAll(/^(\.[\w-]+) \{\n([^}]*)\}/gm)].filter(([, name, rules]) => /-(?:cover|thumb)$/.test(name) && /object-fit: cover;/.test(rules));
  assert.deepEqual(frames.map(([, name]) => name).sort(), whole[1].split(',').sort());
  for (const [, name, rules] of frames) {
    const [, width, height] = rules.match(/width: (\d+)px;\n  height: (\d+)px;/) || rules.match(/aspect-ratio: (\d+)\/(\d+);/);
    assert.ok(Math.abs(width / height / (16 / 9) - 1) < 0.02, `${name} は 16:9`);
  }
});
test('small artwork keeps image proportions within 320px and handles an undecodable image', () => {
  let resized;
  const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
  const native = { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 1600, height: 900 }), resize: options => { resized = options; return { toJPEG: () => jpeg, toPNG: () => png }; } }) };
  assert.ok(SmallImage(art, native).startsWith('data:image/jpeg;base64,')); assert.equal(resized.width, 320); assert.equal(resized.height, 180);
  assert.equal(SmallImage(art, { createFromDataURL: () => ({ isEmpty: () => true }) }), null);
});
test('Thumbnails caches a single preview per track', async () => {
  let resizedCount = 0;
  const thumbs = new Thumbnails({ Details: async () => ({ pic: 'https://i0.hdslb.com/a.png' }) }, async () => new Response(png), '', '', { resize: () => { resizedCount++; return 'preview-single'; } });
  const entry = { type: 'bilibili', videoId: 'BV1xx411c7mD' };
  assert.equal(await thumbs.GetPreview(entry), 'preview-single');
  assert.equal(await thumbs.GetPreview(entry, () => true), 'preview-single');
  assert.equal(await thumbs.GetPreview(entry), 'preview-single');
  assert.equal(resizedCount, 1, '1曲につき1系統のプレビューだけを生成・キャッシュする');
  assert.equal(thumbs.previews.size, 1);
  assert.equal(thumbs.PreviewFromData('saved:k1', 'raw'), 'preview-single');
  assert.equal(thumbs.PreviewFromData('saved:k1', 'raw'), 'preview-single');
  assert.equal(resizedCount, 2, '保存済み曲のプレビューもキャッシュされる');
  assert.equal(await new Thumbnails({}, async () => new Response(png), '', '', {}).GetPreview(entry, () => true), null, '変換が無ければ取得しない');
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
test('frame scoring penalizes credit screens and letterbox, and faces in the middle count more', () => {
  // 黒背景＋白文字のスタッフロール様フレームは鮮明な通常フレームより大幅減点される
  const credit = Buffer.alloc(64 * 36 * 4);
  const scene = Buffer.alloc(64 * 36 * 4);
  for (let y = 0; y < 36; y++) for (let x = 0; x < 64; x++) {
    const o = (y * 64 + x) * 4;
    const isText = y >= 10 && y <= 26 && x >= 14 && x <= 50 && (y % 4 === 0) && ((x + y) % 2 === 0);
    const v = isText ? 245 : 8;
    credit[o] = v; credit[o + 1] = v; credit[o + 2] = v; credit[o + 3] = 255;
    scene[o] = (x * 13 + y * 5) % 220 + 20;
    scene[o + 1] = (y * 17 + x * 3) % 200 + 30;
    scene[o + 2] = ((x + y) * 19) % 210 + 35;
    scene[o + 3] = 255;
  }
  const qCredit = FrameQuality(credit, 64, 36);
  const qScene = FrameQuality(scene, 64, 36);
  assert.equal(qCredit.creditLike, true);
  assert.ok(qScene.score > qCredit.score * 2, 'カラー本編フレームがクレジット画面を大きく上回る');

  // 上下黒帯レターボックスは同絵柄フルフレームより減点される
  const letterbox = Buffer.from(scene);
  for (let y = 0; y < 6; y++) for (let x = 0; x < 64; x++) {
    for (const ry of [y, 35 - y]) {
      const o = (ry * 64 + x) * 4;
      letterbox[o] = 4; letterbox[o + 1] = 4; letterbox[o + 2] = 4;
    }
  }
  const qBox = FrameQuality(letterbox, 64, 36);
  assert.equal(qBox.letterbox, true);
  assert.ok(qScene.score > qBox.score, 'フルフレームがレターボックス付きより高評価');

  // 中央1:1枠に収まる顔は端で見切れる顔より高評価
  const centered = FaceBonus([{ w: 0.22, cx: 0.50, neighbors: 12, clarity: 1.0 }]);
  const edgeFace = FaceBonus([{ w: 0.22, cx: 0.90, neighbors: 12, clarity: 1.0 }]);
  assert.ok(centered > edgeFace * 1.4, '中央の顔が端で見切れる顔より大きく優遇される');
});
test('poor pictures are recognised, and the face detector is ready', () => {
  assert.equal(IsPoorScore(FlatScore(Bitmap(() => [5, 5, 5]))), true, '暗転を不良表紙と判定');
  // 左右黒帯＋中央白無地（4:3本編無地）も不良表紙と判定
  const centerWhitePillar = Buffer.alloc(64 * 36 * 4);
  for (let y = 0; y < 36; y++) for (let x = 0; x < 64; x++) {
    const o = (y * 64 + x) * 4, v = (x >= 8 && x < 56) ? 248 : 0;
    centerWhitePillar[o] = v; centerWhitePillar[o + 1] = v; centerWhitePillar[o + 2] = v; centerWhitePillar[o + 3] = 255;
  }
  assert.equal(FrameQuality(centerWhitePillar, 64, 36).flat, true, '左右黒帯＋中央白無地を不良表紙と判定');
  // ぼかしグラデーション（輝度差は広いが中央の輪郭が極端に乏しい）も不良表紙と判定
  const blurGrad = Buffer.alloc(64 * 36 * 4);
  for (let y = 0; y < 36; y++) for (let x = 0; x < 64; x++) {
    const o = (y * 64 + x) * 4, v = Math.round(25 + (x / 63) * 55 + (y / 35) * 20);
    blurGrad[o] = v; blurGrad[o + 1] = v; blurGrad[o + 2] = v; blurGrad[o + 3] = 255;
  }
  assert.equal(FrameQuality(blurGrad, 64, 36).flat, true, 'ぼかしグラデーションを不良表紙と判定');
  assert.equal(FrameQuality(Bitmap(i => [i * 7 % 256, i * 13 % 256, i * 29 % 256]), 32, 18).score > 0, true);
  // LBPカスケードの読込とスコア
  const cascade = LoadCascade();
  assert.ok(cascade && cascade.stages.length === 20 && cascade.fx.length === 642, 'lbpcascade_animeface.json を正常読込');
  assert.deepEqual(DetectAnimeFaces(Buffer.alloc(64 * 36 * 4), 64, 36), [], '単色画像では誤検出0');
  assert.ok(FaceBonus([{ w: 0.25, neighbors: 30, clarity: 1.0 }]) >= 54, '高信頼顔のスコア保証');
});
test('a local video asks for its best scene once and remembers it across restarts until the file changes', async t => {
  const media = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-scene-picks-')); t.after(() => fs.rmSync(media, { recursive: true, force: true }));
  const file = path.join(media, 'a.mp4'), asked = [], extracted = []; fs.writeFileSync(file, 'video');
  const crop = [0.2, 0.2, 0.6, 0.6]; let answer = { use: 'scene', seconds: 42.5, crop, found: 'title', flat: true };
  const make = () => new Thumbnails({ Details: async () => { throw new Error('online'); } }, async () => { throw new Error('online'); }, '', media, {
    picker: { Pick: async request => { asked.push(request); if (answer instanceof Error) throw answer; return answer; } }, picks: new ScenePicks(path.join(media, 'scene-picks.json')), extract: async (target, seconds, area) => { extracted.push([target, seconds, area]); return `frame-${seconds}`; }
  });
  const entry = { type: 'local', fileName: 'a.mp4', duration: 100 };
  assert.equal(await make().Frame(entry), 'frame-42.5'); assert.equal(await make().Frame(entry), 'frame-42.5');
  assert.deepEqual(asked, [{ file, duration: 100 }]); assert.deepEqual(extracted, [[file, 42.5, crop], [file, 42.5, crop]]);
  // 使える場面がないことも覚える
  fs.writeFileSync(file, 'changed video'); answer = { use: 'none', seconds: null, crop: null, found: null, flat: true };
  assert.equal(await make().Frame(entry), null); assert.equal(await make().Frame(entry), null); assert.equal(asked.length, 2);
  // 失敗は覚えず、次に見たときにやり直す
  fs.writeFileSync(file, 'changed again!'); answer = new Error('ffmpeg');
  await assert.rejects(make().Frame(entry), /ffmpeg/); answer = { use: 'scene', seconds: 3, crop: null, found: null, flat: true };
  assert.equal(await make().Frame(entry), 'frame-3');
  // 壊れた記録は、空から始める
  fs.writeFileSync(path.join(media, 'scene-picks.json'), '{broken'); assert.equal(await make().Frame(entry), 'frame-3'); assert.equal(asked.length, 5);
  assert.deepEqual(fs.readdirSync(media).sort(), ['a.mp4', 'scene-picks.json']);
});
test('replaced thumbnails are read again only for the changed songs, and an older reply does not win', async () => {
  const h = ArtworkHarness(), other = 'data:image/png;base64,b3RoZXI='; h.list.SetEnabled(true); h.visible([0, 1, 2]); await flush();
  while (h.pending.length) h.pending.shift()(art); await flush();
  h.list.Refresh(['1', '5']); await flush(); assert.deepEqual(h.requested.slice(3), ['1'], '見えている曲だけ、すぐ読み直す');
  assert.equal(h.images[1].src, art, '新しい画像が届くまでは、今の画像のまま');
  h.list.Refresh(['1']); h.pending.shift()(art); await flush(); assert.deepEqual(h.requested.slice(3), ['1', '1'], '取得中に差し替わったら、もう一度読む');
  h.pending.shift()(other); await flush(); assert.equal(h.images[1].src, other); assert.equal(h.images[0].src, art);
  h.visible([5]); await flush(); assert.equal(h.requested.at(-1), '5');
});
test('shared thumbnail jobs keep the five-request cap and recheck duplicates after a slot opens', async () => {
  const releases = new Map(), calls = []; let active = 0, maximum = 0, cancelled = false;
  const thumbs = new Thumbnails({ Details: id => { calls.push(id); active++; maximum = Math.max(maximum, active); return new Promise(resolve => releases.set(id, () => { active--; resolve({ pic: 'https://i0.hdslb.com/a.png' }); })); } }, async () => new Response(png), '', '');
  const entry = id => ({ type: 'bilibili', videoId: id });
  const requests = [
    thumbs.Get(entry('a')), thumbs.Get(entry('b')), thumbs.Get(entry('c')), thumbs.Get(entry('d')), thumbs.Get(entry('e')),
    thumbs.Get(entry('f')), thumbs.Get(entry('f')), thumbs.Get(entry('g'), () => !cancelled)
  ];
  await flush(); assert.deepEqual(calls, ['a', 'b', 'c', 'd', 'e']);
  cancelled = true; releases.get('a')(); await flush(); assert.deepEqual(calls, ['a', 'b', 'c', 'd', 'e', 'f']);
  for (const id of ['b', 'c', 'd', 'e', 'f']) releases.get(id)();
  const results = await Promise.all(requests);
  assert.equal(maximum, 5); assert.equal(results[5], results[6]); assert.equal(results[7], null); assert.equal(thumbs.pending.size, 0);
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
