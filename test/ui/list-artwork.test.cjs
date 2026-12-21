'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { ListArtwork } = require('../../src/ui/list-artwork.js');
const { Thumbnails, SmallImage, CoverImage, CropRectForFocus, SmartFocus, FlatScore, IsFlatScore, IsPoorScore, FrameQuality, CandidateStages, CandidateSeconds, COVER_BONUS } = require('../../src/core/media/thumbnail.cjs');
const { LoadCascade, DetectAnimeFaces, DetectCenterPillarbox, FaceBonus, FaceFocus, DetectPortraitHint } = require('../../src/core/media/anime-face.cjs');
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
test('small artwork keeps image proportions within 320px and handles an undecodable image', () => {
  let resized;
  const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
  const native = { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 1600, height: 900 }), resize: options => { resized = options; return { toJPEG: () => jpeg, toPNG: () => png }; } }) };
  assert.ok(SmallImage(art, native).startsWith('data:image/jpeg;base64,')); assert.equal(resized.width, 320); assert.equal(resized.height, 180);
  assert.equal(SmallImage(art, { createFromDataURL: () => ({ isEmpty: () => true }) }), null);
});
test('cover art always crops fixed center square and Thumbnails caches a single preview per track', async () => {
  const calls = [], jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
  const native = { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 1920, height: 1080 }),
    crop: rect => { calls.push(['crop', rect]); return { resize: options => { calls.push(['resize', options]); return { toJPEG: quality => { calls.push(['jpeg', quality]); return jpeg; } }; } }; } }) };
  assert.ok(CoverImage(art, native).startsWith('data:image/jpeg;base64,'));
  assert.deepEqual(calls[0], ['crop', { x: 420, y: 0, width: 1080, height: 1080 }]); assert.equal(calls[1][1].width, 300); assert.equal(calls[1][1].height, 300);
  assert.equal(CoverImage(art, { createFromDataURL: () => ({ isEmpty: () => true }) }), null);
  assert.equal(CoverImage(art, { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 0, height: 0 }) }) }), null);
  const small = { createFromDataURL: () => ({ isEmpty: () => false, getSize: () => ({ width: 100, height: 100 }), crop: () => ({ resize: o => { calls.push(['small', o]); return { toJPEG: () => jpeg }; } }) }) };
  CoverImage(art, small); assert.equal(calls.at(-1)[1].width, 100, '元より大きくしない');
  let resizedCount = 0;
  const thumbs = new Thumbnails({ Details: async () => ({ pic: 'https://i0.hdslb.com/a.png' }) }, async () => new Response(png), '', '', { resize: () => { resizedCount++; return 'preview-single'; } });
  const entry = { type: 'bilibili', videoId: 'BV1xx411c7mD' };
  assert.equal(await thumbs.GetPreview(entry), 'preview-single');
  assert.equal(await thumbs.GetPreview(entry, () => true, 'cover'), 'preview-single');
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
test('1:1 cover crop stays fixed at center even when off-center subject exists', () => {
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
  const rect = CropRectForFocus(1920, 1080);
  assert.deepEqual(rect, { x: 420, y: 0, width: 1080, height: 1080 });
  const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3]);
  const calls = [];
  const makeNative = bitmap => ({
    createFromDataURL: () => ({
      isEmpty: () => false,
      getSize: () => ({ width: 1920, height: 1080 }),
      resize: () => ({ toBitmap: () => bitmap }),
      crop: r => { calls.push(r); return { resize: () => ({ toJPEG: () => jpeg }) }; }
    })
  });
  CoverImage(art, makeNative(makePattern('right')), { smart: false });
  assert.equal(calls.at(-1).x, 420, '常に中央座標を切り抜く');
  CoverImage(art, makeNative(makePattern('right')), { smart: true });
  assert.equal(calls.at(-1).x, 420, 'smart 指定があっても中央の一定座標を切り抜く');
});

test('frame scoring penalizes credit screens and letterbox, prefers centered faces and detects portrait hint', () => {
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

  // 実写人物ヒント：中央の肌色＋輪郭には反応し、単色画像には0を返す
  const portrait = Buffer.alloc(160 * 90 * 4);
  for (let y = 0; y < 90; y++) for (let x = 0; x < 160; x++) {
    const o = (y * 160 + x) * 4;
    if (x >= 60 && x < 100 && y >= 18 && y < 58) {
      const shade = ((x + y) % 2 === 0) ? 0 : -38;
      portrait[o] = 135 + shade; portrait[o + 1] = 175 + shade; portrait[o + 2] = 225 + shade; portrait[o + 3] = 255;
    } else {
      portrait[o] = 35; portrait[o + 1] = 40; portrait[o + 2] = 55; portrait[o + 3] = 255;
    }
  }
  assert.ok(DetectPortraitHint(portrait, 160, 90) > 5);
  assert.equal(DetectPortraitHint(Buffer.alloc(160 * 90 * 4, 180), 160, 90), 0);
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
  // 後方互換（analyze 未指定）：ダウンロード済み動画でも正常な表紙なら動画抽出しない
  assert.equal(await make(new Set(['flat'])).Improve(entry, 'real', '/dl/video.mp4'), 'real');
  assert.equal(extracted.length, 0);
  // 後方互換（analyze 未指定）：表紙が単色・暗転・未取得のとき、第1段階6候補から最高スコアの非フラットフレームを採用する
  const best = await make(new Set(['flat', 'f-30']), { 'f-56': 25, 'f-82': 80, 'f-108': 40, 'f-134': 55, 'f-160': 35 }).Improve(entry, 'flat', '/dl/video.mp4');
  assert.equal(best, 'f-82');
  assert.deepEqual(extracted, [30, 56, 82, 108, 134, 160]);
  extracted.length = 0;
  const fromMissing = await make(new Set(['f-30']), { 'f-56': 10, 'f-82': 55, 'f-108': 90, 'f-134': 30, 'f-160': 20 }).Improve(entry, null, '/dl/video.mp4');
  assert.equal(fromMissing, 'f-108');
  // 全候補が一色なら元の画像を維持
  assert.equal(await make(new Set(['flat', 'f-30', 'f-56', 'f-82', 'f-108', 'f-134', 'f-160'])).Improve(entry, 'flat', '/dl/video.mp4'), 'flat');

  // 案A（analyze 指定）：顔あり表紙・中央ジャケット表紙は動画抽出しない
  extracted.length = 0;
  const makeAnalyze = table => make(new Set(), {}, {
    analyze: data => table[data] || { flat: true, score: 0, hasFace: false, pillarbox: false }
  });
  assert.equal(await makeAnalyze({ coverFace: { flat: false, score: 110, hasFace: true, pillarbox: false } }).Improve(entry, 'coverFace', '/dl/v1.mp4'), 'coverFace');
  assert.equal(extracted.length, 0, '顔あり表紙は動画抽出しない');
  assert.equal(await makeAnalyze({ coverPillar: { flat: false, score: 50, hasFace: false, pillarbox: true } }).Improve(entry, 'coverPillar', '/dl/v2.mp4'), 'coverPillar');
  assert.equal(extracted.length, 0, '中央1:1ジャケット表紙は動画抽出しない');
  // 音声・動画共通方針：顔のない正常表紙でもそのまま公式表紙を維持し、音声のみ時とサムネイルが変わらないようにする
  extracted.length = 0;
  assert.equal(await makeAnalyze({
    scenicCover: { flat: false, score: 55, hasFace: false, pillarbox: false },
    'f-56': { flat: false, score: 118, hasFace: true, pillarbox: false }
  }).Improve(entry, 'scenicCover', '/dl/v3.mp4'), 'scenicCover');
  assert.equal(extracted.length, 0, '正常な公式表紙は動画コマへ勝手に上書きしない');
  // 不良表紙（flat）のとき：第1段階で強い顔が見つかれば6候補で終了して動画コマ採用
  extracted.length = 0;
  assert.equal(await makeAnalyze({
    badCover1: { flat: true, score: 0, hasFace: false, pillarbox: false },
    'f-30': { flat: false, score: 40, hasFace: false, pillarbox: false },
    'f-56': { flat: false, score: 118, hasFace: true, strongFace: true, pillarbox: false },
    'f-82': { flat: false, score: 50, hasFace: false, pillarbox: false },
    'f-108': { flat: false, score: 45, hasFace: false, pillarbox: false },
    'f-134': { flat: false, score: 48, hasFace: false, pillarbox: false },
    'f-160': { flat: false, score: 44, hasFace: false, pillarbox: false }
  }).Improve(entry, 'badCover1', '/dl/v4.mp4'), 'f-56');
  assert.equal(extracted.length, 6, '第1段階で強い顔検出成功のため6候補で終了');
  assert.equal(COVER_BONUS, 15);
  // 不良表紙（flat）で第1段階に強い顔がない場合：第2段階（計12候補）まで探索して最良コマを採用
  extracted.length = 0;
  assert.equal(await makeAnalyze({
    poorCover: { flat: true, score: 0, hasFace: false, pillarbox: false },
    'f-30': { flat: false, score: 55, hasFace: false, pillarbox: false },
    'f-68': { flat: false, score: 112, hasFace: true, strongFace: true, pillarbox: false }
  }).Improve(entry, 'poorCover', '/dl/v5.mp4'), 'f-68');
  assert.equal(extracted.length, 12);

  // CandidateStages / CandidateSeconds と FrameQuality の境界確認
  const stages = CandidateStages(200);
  assert.deepEqual(stages.stage1, [30, 56, 82, 108, 134, 160]);
  assert.deepEqual(stages.stage2, [42, 68, 94, 120, 146, 172]);
  assert.deepEqual(CandidateSeconds(200), stages.stage1);
  assert.deepEqual(CandidateSeconds(1.2), [0]);
  assert.deepEqual(CandidateSeconds(0), [10, 25, 45, 70, 100, 140]);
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
  // 中央に正方形ジャケット＋左右がぼかし背景の画像はピラーボックス検出・中央維持
  const centerJacket = Buffer.alloc(160 * 90 * 4);
  for (let y = 0; y < 90; y++) for (let x = 0; x < 160; x++) {
    const o = (y * 160 + x) * 4;
    if (x >= 35 && x < 125) {
      const s = (x + y) % 2 === 0;
      centerJacket[o] = s ? 180 : 60; centerJacket[o + 1] = s ? 200 : 80; centerJacket[o + 2] = s ? 230 : 120; centerJacket[o + 3] = 255;
    } else {
      centerJacket[o] = 160; centerJacket[o + 1] = 150; centerJacket[o + 2] = 140; centerJacket[o + 3] = 255;
    }
  }
  assert.equal(DetectCenterPillarbox(centerJacket, 160, 90), true, '中央1:1ジャケット＋左右ぼかし帯を検出');
  assert.equal(SmartFocus(centerJacket, 160, 90).fx, 0.5, '中央ジャケットは中央を維持');
  assert.equal(FrameQuality(Bitmap(i => [i * 7 % 256, i * 13 % 256, i * 29 % 256]), 32, 18).score > 0, true);
  // LBPカスケード読込・スコア／焦点ヘルパーの基本動作
  const cascade = LoadCascade();
  assert.ok(cascade && cascade.stages.length === 20 && cascade.fx.length === 642, 'lbpcascade_animeface.json を正常読込');
  assert.deepEqual(DetectAnimeFaces(Buffer.alloc(64 * 36 * 4), 64, 36), [], '単色画像では誤検出0');
  assert.ok(FaceBonus([{ w: 0.25, neighbors: 30, clarity: 1.0 }]) >= 54, '高信頼顔のスコア保証');
  assert.equal(FaceFocus([{ x: 0.41, y: 0.2, w: 0.18, h: 0.32, cx: 0.50, cy: 0.36, neighbors: 10, areaRatio: 0.06, clarity: 1 }], 1280, 720).fx, 0.5);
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
