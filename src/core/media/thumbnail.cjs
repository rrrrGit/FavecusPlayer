'use strict';
const path = require('node:path');
const { spawn } = require('node:child_process');
const LIMIT = 3 * 1024 * 1024;

const { ImageURL } = require('../bilibili/bilibili-resolve.cjs'); // サムネイルの配信先の検査は共通
const { DetectAnimeFaces, DetectCenterPillarbox, FaceBonus, DetectPortraitHint } = require('./anime-face.cjs');
const COVER_BONUS = 15; // 正常な既存表紙の高画質アドバンテージ（顔なし風景動画で360pコマへの不要な差し替えを防ぐ）
const STRONG_FACE_THRESHOLD = 42;
const LIST_PREVIEW_MAX_SIDE = 320;
function ImageData(bytes) {
  if (!bytes.length || bytes.length > LIMIT) throw new Error('サムネイルのサイズが正しくありません。');
  let type;
  if (bytes.subarray(0, 8).equals(Buffer.from([137, 80, 78, 71, 13, 10, 26, 10]))) type = 'png';
  else if (bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) type = 'jpeg';
  else if (bytes.toString('ascii', 0, 4) === 'RIFF' && bytes.toString('ascii', 8, 12) === 'WEBP') type = 'webp';
  else throw new Error('サムネイルの画像形式を確認できません。');
  return `data:image/${type};base64,${bytes.toString('base64')}`;
}
async function RemoteImage(fetch, url, signal) {
  const timeout = AbortSignal.timeout(10000);
  const response = await fetch(ImageURL(url), { credentials: 'omit', redirect: 'error', signal: signal ? AbortSignal.any([signal, timeout]) : timeout });
  if (!response.ok) {
    await response.body?.cancel().catch(() => {});
    throw Object.assign(new Error(`サムネイルを取得できません（HTTP ${response.status}）。`), { httpStatus: response.status, stopBatch: [401, 412, 429].includes(response.status) });
  }
  if (!response.body || Number(response.headers.get('content-length')) > LIMIT) { await response.body?.cancel().catch(() => {}); throw new Error('サムネイルを取得できません。'); }
  const reader = response.body.getReader(), chunks = []; let size = 0;
  try {
    for (;;) {
      const { done, value } = await reader.read(); if (done) break;
      if ((size += value.length) > LIMIT) throw new Error('サムネイルが大きすぎます。');
      chunks.push(Buffer.from(value));
    }
  } finally { await reader.cancel().catch(() => {}); }
  return ImageData(Buffer.concat(chunks));
}
function LocalImage(executable, file, seconds = 0, options = {}) {
  const maxSide = Number.isFinite(options?.maxSide) && options.maxSide > 0 ? Math.round(options.maxSide) : 1920;
  const format = options?.format === 'jpeg' ? 'jpeg' : 'png';
  const signal = options?.signal || null;
  const outputArgs = format === 'jpeg'
    ? ['-f', 'image2pipe', '-c:v', 'mjpeg', '-q:v', '2', 'pipe:1']
    : ['-f', 'image2pipe', '-c:v', 'png', 'pipe:1'];
  if (signal?.aborted) return Promise.reject(signal.reason || new Error('サムネイルの作成を中止しました。'));
  const seekSec = Number.isFinite(seconds) && seconds > 0 ? (Number.isInteger(seconds) ? String(seconds) : seconds.toFixed(3)) : '';
  return new Promise((resolve, reject) => {
    const child = spawn(executable, ['-nostdin', '-v', 'error', ...(seekSec ? ['-ss', seekSec] : []), '-protocol_whitelist', 'file,pipe', '-i', path.resolve(file), '-map', '0:v:0', '-frames:v', '1', '-vf', `scale=${maxSide}:${maxSide}:force_original_aspect_ratio=decrease`, ...outputArgs], { windowsHide: true, stdio: ['ignore', 'pipe', 'ignore'] });
    let size = 0, settled = false; const chunks = [];
    const onAbort = () => { try { child.kill(); } catch {} finish(signal.reason || new Error('サムネイルの作成を中止しました。')); };
    const finish = (error, data) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      signal?.removeEventListener?.('abort', onAbort);
      if (error) reject(error); else resolve(data);
    };
    signal?.addEventListener?.('abort', onAbort, { once: true });
    const timer = setTimeout(() => { try { child.kill(); } catch {} finish(new Error('サムネイルの作成が時間内に終わりませんでした。')); }, 12000);
    child.stdout.on('data', chunk => {
      if (settled) return;
      if ((size += chunk.length) > LIMIT) { try { child.kill(); } catch {} finish(new Error('サムネイルが大きすぎます。')); }
      else chunks.push(chunk);
    });
    child.once('error', error => finish(error));
    child.once('close', code => {
      try { if (code !== 0) throw new Error('このファイルには取得できるサムネイルがありません。'); finish(null, ImageData(Buffer.concat(chunks))); }
      catch (error) { finish(error); }
    });
    if (signal?.aborted) onAbort();
  });
}
// 一覧・カード共通の縮小プレビュー画像（元アスペクト比のまま長辺上限320px）。1曲1系統のみキャッシュし、1:1枠は表示側CSSで中央切り抜きする。
function SmallImage(data, nativeImage, options = {}) {
  const image = nativeImage.createFromDataURL(data);
  if (image.isEmpty()) return null;
  const { width, height } = image.getSize();
  const maxSide = Number.isFinite(options?.maxSide) && options.maxSide > 0 ? Math.round(options.maxSide) : LIST_PREVIEW_MAX_SIDE;
  const scale = Math.min(maxSide / Math.max(width, height, 1), 1);
  if (!Number.isFinite(scale) || scale <= 0 || width <= 0 || height <= 0) return null;
  const resized = image.resize({ width: Math.max(1, Math.round(width * scale)), height: Math.max(1, Math.round(height * scale)), quality: 'good' });
  const bytes = typeof resized.toJPEG === 'function' ? resized.toJPEG(84) : resized.toPNG();
  return ImageData(bytes);
}
// 1:1切り抜きが必要な互換呼び出し向け。常に中央の一定座標を切り抜く（スマートクロップは行わない）。
function CoverImage(data, nativeImage) {
  const image = nativeImage.createFromDataURL(data);
  if (image.isEmpty()) return null;
  const { width, height } = image.getSize(), side = Math.min(width, height);
  if (!Number.isFinite(side) || side <= 0) return null;
  const square = image.crop(CropRectForFocus(width, height, null)), out = Math.min(300, side);
  return ImageData(square.resize({ width: out, height: out, quality: 'good' }).toJPEG(82));
}
function CropRectForFocus(width, height) {
  const side = Math.min(width, height);
  return { x: Math.floor((width - side) / 2), y: Math.floor((height - side) / 2), width: side, height: side };
}
// 縮小BGRAビットマップから、実際の正方形クロップ枠全体の注目度（エッジ・彩度・肌色近似・四隅ロゴ減点・上部バイアス）を比較して焦点(fx, fy)を算出する。
// 中央にすでに主役がある構図を崩さないよう、中央スコアを有意（+12%超）に上回る偏りがあるときだけシフトする。
function SmartFocus(bitmap, width, height) {
  if (!bitmap || width < 4 || height < 4 || bitmap.length < width * height * 4) return { fx: 0.5, fy: 0.5 };
  const n = width * height, luma = new Float32Array(n), weight = new Float32Array(n);
  for (let i = 0; i < n; i++) {
    const o = i * 4;
    luma[i] = .114 * bitmap[o] + .587 * bitmap[o + 1] + .299 * bitmap[o + 2];
  }
  for (let y = 0; y < height; y++) {
    const ny = (y + 0.5) / height;
    const upperBias = 1 + 0.25 * Math.exp(-Math.pow((ny - 0.36) / 0.28, 2));
    for (let x = 0; x < width; x++) {
      const i = y * width + x, o = i * 4;
      const b = bitmap[o], g = bitmap[o + 1], r = bitmap[o + 2];
      const xl = x > 0 ? luma[i - 1] : luma[i], xr = x + 1 < width ? luma[i + 1] : luma[i];
      const yt = y > 0 ? luma[i - width] : luma[i], yb = y + 1 < height ? luma[i + width] : luma[i];
      const edge = (Math.abs(xr - xl) + Math.abs(yb - yt)) / 510;
      const sat = (Math.max(r, g, b) - Math.min(r, g, b)) / 255;
      const skin = r >= 125 && r > g && g > b && (r - b) >= 14 && (r - b) <= 130 && g >= r * 0.52 && g <= r * 0.94 && b >= r * 0.30 ? 0.45 : 0;
      const nx = (x + 0.5) / width;
      // Bilibili右上透かし・左上ロゴ・下部字幕・外周余白を減点して引きずられを防ぐ
      let mask = 1;
      if (ny < 0.16 && (nx < 0.28 || nx > 0.72)) mask = 0.15;
      else if (ny > 0.86 || ny < 0.05 || nx < 0.06 || nx > 0.94) mask = 0.30;
      weight[i] = (edge * 1.4 + sat * 0.7 + skin) * mask * upperBias;
    }
  }
  const side = Math.min(width, height);
  if (width > height) {
    const colSum = new Float64Array(width);
    for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) colSum[x] += weight[y * width + x];
    const centerX = Math.floor((width - side) / 2);
    let winSum = 0;
    for (let x = 0; x < side; x++) winSum += colSum[x];
    let bestX = 0, bestSum = winSum, centerSum = centerX === 0 ? winSum : 0;
    for (let x = 1; x <= width - side; x++) {
      winSum += colSum[x + side - 1] - colSum[x - 1];
      if (x === centerX) centerSum = winSum;
      if (winSum > bestSum) { bestSum = winSum; bestX = x; }
    }
    if (bestSum <= 1e-6) return { fx: 0.5, fy: 0.5 };
    const chosenX = bestSum > centerSum * 1.12 ? bestX : centerX;
    let yWeighted = 0, yTotal = 0;
    for (let y = 0; y < height; y++) {
      let rowSum = 0;
      for (let x = chosenX; x < chosenX + side; x++) rowSum += weight[y * width + x];
      yWeighted += ((y + 0.5) / height) * rowSum;
      yTotal += rowSum;
    }
    return {
      fx: chosenX === centerX ? 0.5 : Math.max(0.05, Math.min(0.95, (chosenX + side / 2) / width)),
      fy: yTotal > 1e-6 ? Math.max(0.32, Math.min(0.62, yWeighted / yTotal)) : 0.5
    };
  }
  if (height > width) {
    const rowSum = new Float64Array(height);
    for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) rowSum[y] += weight[y * width + x];
    const centerY = Math.floor((height - side) / 2);
    let winSum = 0;
    for (let y = 0; y < side; y++) winSum += rowSum[y];
    let bestY = 0, bestSum = winSum, centerSum = centerY === 0 ? winSum : 0;
    for (let y = 1; y <= height - side; y++) {
      winSum += rowSum[y + side - 1] - rowSum[y - 1];
      if (y === centerY) centerSum = winSum;
      if (winSum > bestSum) { bestSum = winSum; bestY = y; }
    }
    if (bestSum <= 1e-6) return { fx: 0.5, fy: 0.5 };
    const chosenY = bestSum > centerSum * 1.12 ? bestY : centerY;
    let xWeighted = 0, xTotal = 0;
    for (let x = 0; x < width; x++) {
      let cSum = 0;
      for (let y = chosenY; y < chosenY + side; y++) cSum += weight[y * width + x];
      xWeighted += ((x + 0.5) / width) * cSum;
      xTotal += cSum;
    }
    return {
      fx: xTotal > 1e-6 ? Math.max(0.32, Math.min(0.68, xWeighted / xTotal)) : 0.5,
      fy: chosenY === centerY ? 0.5 : Math.max(0.05, Math.min(0.95, (chosenY + side / 2) / height))
    };
  }
  return { fx: 0.5, fy: 0.5 };
}
// 一色に近い画像（真っ白・真っ黒・単色の背景など）の判定。何の動画か分からないサムネイルを、動画の別の場面へ置き換えるために使う。
// bitmap：小さく縮めた画像のBGRA（nativeImage.toBitmap）。輝度の標準偏差と最大・最小の差で判定する。
function FlatScore(bitmap) {
  let sum = 0, sum2 = 0, count = 0, min = 255, max = 0;
  for (let i = 0; i + 3 < bitmap.length; i += 4) {
    const luma = .114 * bitmap[i] + .587 * bitmap[i + 1] + .299 * bitmap[i + 2];
    sum += luma; sum2 += luma * luma; count++; if (luma < min) min = luma; if (luma > max) max = luma;
  }
  if (!count) return { std: 255, range: 255, mean: 128 };
  const mean = sum / count;
  return { std: Math.sqrt(Math.max(0, sum2 / count - mean * mean)), range: max - min, mean };
}
const IsFlatScore = ({ std, range }) => std < 6 && range < 48;
const IsPoorScore = ({ std, range, mean, interiorEdge, sharpRatio, centerStd, centerEdge }) =>
  IsFlatScore({ std, range })
  || (mean < 18 && std < 32)
  || (mean > 238 && std < 32)
  || (Number.isFinite(centerStd) && centerStd < 8.0)
  || (Number.isFinite(centerEdge) && centerEdge < 2.0)
  || (Number.isFinite(interiorEdge) && Number.isFinite(sharpRatio) && (
    (interiorEdge < 5.0 && sharpRatio < 0.03)
    || ((mean > 200 || mean < 50) && interiorEdge < 7.0 && sharpRatio < 0.09)
  ));
function FrameQuality(bitmap, width = 64, height = 36) {
  if (!bitmap || width < 4 || height < 4 || bitmap.length < width * height * 4) {
    const base = FlatScore(bitmap);
    return { ...base, interiorEdge: 255, sharpRatio: 1, centerStd: 255, centerEdge: 255, flat: IsPoorScore(base), score: 0 };
  }
  const n = width * height, luma = new Float32Array(n), satArr = new Float32Array(n);
  let sum = 0, sum2 = 0, min = 255, max = 0, satSum = 0, edgeSum = 0, darkCount = 0, brightCount = 0;
  for (let i = 0; i < n; i++) {
    const o = i * 4, b = bitmap[o], g = bitmap[o + 1], r = bitmap[o + 2];
    const l = .114 * b + .587 * g + .299 * r;
    luma[i] = l;
    sum += l; sum2 += l * l;
    if (l < min) min = l;
    if (l > max) max = l;
    if (l < 30) darkCount++;
    if (l > 210) brightCount++;
    const sat = (Math.max(r, g, b) - Math.min(r, g, b)) / 255;
    satArr[i] = sat;
    satSum += sat;
  }
  const mean = sum / n, base = { std: Math.sqrt(Math.max(0, sum2 / n - mean * mean)), range: max - min, mean };
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
    const i = y * width + x;
    const dx = x + 1 < width ? Math.abs(luma[i + 1] - luma[i]) : 0;
    const dy = y + 1 < height ? Math.abs(luma[i + width] - luma[i]) : 0;
    edgeSum += (dx + dy) / 510;
  }
  // 隅のロゴ・透かしを除いた内側エリアの輪郭密度と、中央1:1本編エリアの無地・鮮明度・彩度を1パスで集計する
  const x0 = Math.max(1, Math.floor(width * 0.10)), x1 = Math.min(width - 1, Math.ceil(width * 0.90));
  const y0 = Math.max(1, Math.floor(height * 0.15)), y1 = Math.min(height - 1, Math.ceil(height * 0.88));
  const cx0 = Math.max(1, Math.floor(width * 0.18)), cx1 = Math.min(width - 1, Math.ceil(width * 0.82));
  const cy0 = Math.max(1, Math.floor(height * 0.15)), cy1 = Math.min(height - 1, Math.ceil(height * 0.85));
  const sq0 = Math.max(1, Math.floor(width * 0.22)), sq1 = Math.min(width - 1, Math.ceil(width * 0.78));
  let innerEdgeSum = 0, sharpCount = 0, innerCount = 0;
  let cSum = 0, cSum2 = 0, cEdge = 0, cCnt = 0;
  let sqSharp = 0, sqSat = 0, sqCnt = 0;
  for (let y = y0; y < y1; y++) {
    const inCy = y >= cy0 && y < cy1;
    for (let x = x0; x < x1; x++) {
      const i = y * width + x;
      const g = Math.abs(luma[i + 1] - luma[i - 1]) * 0.5 + Math.abs(luma[i + width] - luma[i - width]) * 0.5;
      innerEdgeSum += g;
      if (g >= 15) sharpCount++;
      innerCount++;
      if (inCy && x >= cx0 && x < cx1) {
        const l = luma[i];
        cSum += l; cSum2 += l * l; cEdge += g; cCnt++;
      }
      if (x >= sq0 && x < sq1) {
        if (g >= 15) sqSharp++;
        sqSat += satArr[i];
        sqCnt++;
      }
    }
  }
  const interiorEdge = innerCount ? innerEdgeSum / innerCount : 255;
  const sharpRatio = innerCount ? sharpCount / innerCount : 1;
  const cMean = cCnt ? cSum / cCnt : 128;
  const centerStd = cCnt ? Math.sqrt(Math.max(0, cSum2 / cCnt - cMean * cMean)) : 255;
  const centerEdge = cCnt ? cEdge / cCnt : 255;
  const centerSharpRatio = sqCnt ? sqSharp / sqCnt : sharpRatio;
  const centerSat = sqCnt ? sqSat / sqCnt : (satSum / n);

  // 上下レターボックス（黒帯）の検出
  const bandRows = Math.max(2, Math.floor(height * 0.14));
  let topSum = 0, topSum2 = 0, botSum = 0, botSum2 = 0, bandCnt = bandRows * width;
  for (let y = 0; y < bandRows; y++) {
    const tRow = y * width, bRow = (height - 1 - y) * width;
    for (let x = 0; x < width; x++) {
      const tl = luma[tRow + x], bl = luma[bRow + x];
      topSum += tl; topSum2 += tl * tl;
      botSum += bl; botSum2 += bl * bl;
    }
  }
  const topMean = topSum / bandCnt, botMean = botSum / bandCnt;
  const topStd = Math.sqrt(Math.max(0, topSum2 / bandCnt - topMean * topMean));
  const botStd = Math.sqrt(Math.max(0, botSum2 / bandCnt - botMean * botMean));
  const letterbox = topMean < 16 && botMean < 16 && topStd < 10 && botStd < 10;

  const avgSat = satSum / n, darkRatio = darkCount / n, brightRatio = brightCount / n;
  // 黒背景＋白文字のクレジット・歌詞画面はエッジが高く出やすいため大幅に減点する
  const creditLike = avgSat < 0.09 && darkRatio > 0.55 && brightRatio > 0.02 && brightRatio < 0.35;

  const metrics = { ...base, interiorEdge, sharpRatio, centerStd, centerEdge, letterbox, creditLike };
  if (IsPoorScore(metrics)) return { ...metrics, flat: true, score: 0 };
  const bright = base.mean < 45 ? Math.max(0.2, base.mean / 45) : base.mean > 210 ? Math.max(0.2, (255 - base.mean) / 45) : 1;
  const sharpFactor = Math.min(1, Math.max(0.55, sharpRatio / 0.12));
  const centerBonus = Math.min(14, centerSharpRatio * 24 + centerSat * 18);
  const penalty = (letterbox ? 0.78 : 1) * (creditLike ? 0.35 : 1);
  const score = (((edgeSum / n) * 140 + avgSat * 45 + Math.min(base.std, 65) * 0.8) * sharpFactor + centerBonus) * bright * penalty;
  if (score < 12) return { ...metrics, flat: true, score: 0 };
  return { ...metrics, flat: false, score };
}
// 2段階探索の候補秒数：基本6候補（15〜80%）→ アニメ顔0件時のみ追加6候補（21〜86%・最大12候補）。
function CandidateStages(duration) {
  if (!Number.isFinite(duration) || duration <= 0) {
    return { stage1: [10, 25, 45, 70, 100, 140], stage2: [18, 35, 58, 85, 120, 165] };
  }
  if (duration < 2) return { stage1: [0], stage2: [] };
  const maxSecond = Math.max(1, Math.floor(duration) - 1);
  const seen = new Set();
  const pick = ratios => {
    const out = [];
    for (const ratio of ratios) {
      const s = Math.max(1, Math.min(maxSecond, Math.floor(duration * ratio)));
      if (!seen.has(s)) { seen.add(s); out.push(s); }
    }
    return out;
  };
  return {
    stage1: pick([0.15, 0.28, 0.41, 0.54, 0.67, 0.80]),
    stage2: pick([0.21, 0.34, 0.47, 0.60, 0.73, 0.86])
  };
}
function CandidateSeconds(duration) {
  return CandidateStages(duration).stage1;
}
function AnalyzeImage(data, nativeImage) {
  const image = nativeImage.createFromDataURL(data);
  if (image.isEmpty()) return { flat: true, score: 0, baseScore: 0, faceBonus: 0, hasFace: false, strongFace: false, pillarbox: false, faces: [] };
  const quality = FrameQuality(image.resize({ width: 64, height: 36, quality: 'good' }).toBitmap(), 64, 36);
  if (quality.flat) return { flat: true, score: 0, baseScore: 0, faceBonus: 0, hasFace: false, strongFace: false, pillarbox: false, faces: [] };
  const { width, height } = image.getSize();
  const fScale = Math.min(320 / Math.max(width, height, 1), 1);
  const fw = Math.max(32, Math.round(width * fScale)), fh = Math.max(32, Math.round(height * fScale));
  const medBmp = image.resize({ width: fw, height: fh, quality: 'good' }).toBitmap();
  const pillarbox = DetectCenterPillarbox(medBmp, fw, fh);
  const faces = DetectAnimeFaces(medBmp, fw, fh);
  let faceBonus = FaceBonus(faces);
  const hasFace = faces.length > 0;
  if (!hasFace && !pillarbox && !quality.creditLike) {
    faceBonus = DetectPortraitHint(medBmp, fw, fh);
  }
  const strongFace = hasFace && faceBonus >= STRONG_FACE_THRESHOLD;
  return { flat: false, score: quality.score + faceBonus, baseScore: quality.score, faceBonus, hasFace, strongFace, pillarbox, faces };
}
function FlatImage(data, nativeImage) {
  const image = nativeImage.createFromDataURL(data);
  if (image.isEmpty()) return false;
  return FrameQuality(image.resize({ width: 64, height: 36, quality: 'good' }).toBitmap(), 64, 36).flat;
}
function ScoreImage(data, nativeImage) {
  return AnalyzeImage(data, nativeImage).score;
}
const ImageKey = entry => entry.type === 'local' ? `file:${entry.fileName}` : `bili:${entry.videoId}`;
class Thumbnails {
  constructor(account, fetch, executable, media, options = {}) {
    this.account = account; this.fetch = fetch; this.executable = executable; this.media = media;
    this.cache = new Map(); this.pending = new Map(); this.previews = new Map(); this.resize = options.resize; this.resizeCover = options.resizeCover; this.flat = options.flat; this.score = options.score; this.analyze = options.analyze; this.extract = options.extract; this.improved = new Map(); this.now = options.now || Date.now;
    this.concurrency = Math.max(1, Number(options.concurrency) || 5);
    this.frameConcurrency = Math.max(1, Number(options.frameConcurrency) || 3);
  }
  // 画像キャッシュは1曲1系統のみ保持する（1:1切り抜きは表示側CSSで中央固定にする）。
  PreviewFromData(cacheKey, data) {
    if (!cacheKey || !this.resize) return null;
    const cached = this.previews.get(cacheKey);
    if (cached && cached.expires > this.now()) {
      this.previews.delete(cacheKey); this.previews.set(cacheKey, cached); return cached.image;
    }
    let image = null;
    try { if (data) image = this.resize(data); } catch {}
    this.previews.delete(cacheKey); this.previews.set(cacheKey, { image, expires: image ? Infinity : this.now() + 60000 });
    while (this.previews.size > 96) this.previews.delete(this.previews.keys().next().value);
    return image;
  }
  async GetPreview(entry, isActive = () => true) {
    if (!isActive() || !this.resize) return null;
    const key = ImageKey(entry), cached = this.previews.get(key);
    if (cached && cached.expires > this.now()) {
      this.previews.delete(key); this.previews.set(key, cached); return cached.image;
    }
    let image = null;
    try { const original = await this.Get(entry, isActive); if (original) image = this.resize(original); } catch {}
    if (!isActive()) return null;
    this.previews.delete(key); this.previews.set(key, { image, expires: image ? Infinity : this.now() + 60000 });
    while (this.previews.size > 96) this.previews.delete(this.previews.keys().next().value);
    return image;
  }
  // ダウンロード済み動画またはローカル動画から2段階探索（基本6候補→顔0件時のみ追加6候補）で最良の1コマを選ぶ。
  async _pickBestFrame(entry, source) {
    const custom = !!this.extract;
    const extract = this.extract || ((targetFile, seconds) => LocalImage(this.executable, targetFile, seconds, { maxSide: 720, format: 'jpeg' }));
    const { stage1, stage2 } = CandidateStages(Number(entry.duration));
    let best = null, foundStrongFace = false;
    const evaluate = async list => {
      if (!this.analyze && !this.score) {
        for (const seconds of list) {
          let image = null;
          try { image = await extract(source, seconds); } catch { continue; }
          if (!image || this.flat?.(image)) continue;
          return { image, score: 0, hasFace: false, seconds };
        }
        return null;
      }
      // ローカル動画の候補フレーム抽出は最大3並列で高速化する。
      let cursor = 0;
      const runWorker = async () => {
        while (cursor < list.length) {
          const seconds = list[cursor++];
          let image = null;
          try { image = await extract(source, seconds); } catch { continue; }
          if (!image) continue;
          if (this.analyze) {
            const info = this.analyze(image);
            if (!info || info.flat) continue;
            if (info.strongFace ?? info.hasFace) foundStrongFace = true;
            if (!best || info.score > best.score) best = { image, score: info.score, hasFace: !!info.hasFace, seconds };
          } else {
            if (this.flat?.(image)) continue;
            const value = Number(this.score(image)) || 0;
            if (!best || value > best.score) best = { image, score: value, hasFace: false, seconds };
          }
        }
      };
      const workers = Math.min(this.frameConcurrency, list.length);
      await Promise.all(Array.from({ length: workers }, () => runWorker()));
      return null;
    };
    const early = await evaluate(stage1);
    const chosen = early || (this.analyze && !foundStrongFace && stage2.length ? (await evaluate(stage2), best) : best);
    if (!chosen) return null;
    if (!custom && this.executable && Number.isFinite(chosen.seconds)) {
      try {
        const hiRes = await LocalImage(this.executable, source, chosen.seconds, { maxSide: 1920, format: 'jpeg' });
        if (hiRes) return { ...chosen, image: hiRes };
      } catch {}
    }
    return chosen;
  }
  async Frame(entry, file = '') {
    const source = file || (entry.type === 'local' && entry.fileName ? path.join(this.media, entry.fileName) : '');
    if (!source) return null;
    return (await this._pickBestFrame(entry, source))?.image || null;
  }
  // ダウンロード済み動画（またはローカル動画）に対するサムネイル補完：
  // 1) 既存表紙が正常（!flat）なら高画質な公式表紙をそのまま維持する（音声のみ保存時と動画保存時でサムネイルを変えない）
  // 2) 表紙なし・不良表紙（暗転・白飛び・単色等）のときだけ動画内から2段階探索（6→12候補）して最良の1枚を採用する。
  async Improve(entry, image, file = '') {
    const source = file || (entry.type === 'local' && entry.fileName ? path.join(this.media, entry.fileName) : '');
    if (!source) return image || null;
    if (!this.analyze && image && !this.flat) return image;
    const key = `${ImageKey(entry)}|file:${source}`, known = this.improved.get(key);
    if (known && known.until > this.now() && known.source === (image || '')) return known.value;
    let value = image || null, keep = Infinity;
    try {
      if (this.analyze) {
        const existing = image ? this.analyze(image) : null;
        if (!existing || existing.flat) {
          const picked = await this._pickBestFrame(entry, source);
          if (picked) value = picked.image; else keep = this.now() + 60000;
        }
      } else if (!image || this.flat(image)) {
        const alternative = await this.Frame(entry, source);
        if (alternative && !this.flat?.(alternative)) value = alternative; else keep = this.now() + 60000;
      }
    } catch { keep = this.now() + 60000; }
    this.improved.delete(key); this.improved.set(key, { value, source: image || '', until: keep });
    while (this.improved.size > 256) this.improved.delete(this.improved.keys().next().value);
    return value;
  }
  HasCached(entry) {
    const key = ImageKey(entry);
    return !!key && this.cache.has(key);
  }
  async Get(entry, isActive = () => true) {
    const key = ImageKey(entry);
    for (;;) {
      if (!isActive()) return null;
      if (this.cache.has(key)) { const hit = this.cache.get(key); this.cache.delete(key); this.cache.set(key, hit); return hit; }
      if (this.pending.has(key)) return this.pending.get(key);
      if (this.pending.size < this.concurrency) break;
      await Promise.race(this.pending.values());
    }
    const task = Promise.resolve().then(async () => {
      try {
        let image;
        if (entry.type === 'local') {
          image = await this.Frame(entry);
          if (!image) image = await LocalImage(this.executable, path.join(this.media, entry.fileName));
        } else {
          // オンライン曲は高画質な表紙（pic）をそのまま採用し、videoshot 通信は行わない。
          image = await RemoteImage(this.fetch, (await this.account.Details(entry.videoId)).pic);
        }
        this.cache.set(key, image);
        while (this.cache.size > 8) this.cache.delete(this.cache.keys().next().value);
        return image;
      } catch { return null; }
    }).finally(() => { this.pending.delete(key); });
    this.pending.set(key, task); return task;
  }
}
module.exports = { Thumbnails, ImageURL, ImageData, RemoteImage, LocalImage, SmallImage, CoverImage, CropRectForFocus, SmartFocus, FlatScore, IsFlatScore, IsPoorScore, FrameQuality, CandidateStages, CandidateSeconds, AnalyzeImage, FlatImage, ScoreImage, COVER_BONUS, STRONG_FACE_THRESHOLD, LIST_PREVIEW_MAX_SIDE };
