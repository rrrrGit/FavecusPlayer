'use strict';
const path = require('node:path');
const { spawn } = require('node:child_process');
const LIMIT = 3 * 1024 * 1024;

const { ImageURL } = require('./bilibili-resolve.cjs'); // サムネイルの配信先の検査は共通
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
  if (!response.ok || !response.body || Number(response.headers.get('content-length')) > LIMIT) { await response.body?.cancel(); throw new Error('サムネイルを取得できません。'); }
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
function LocalImage(executable, file, seconds = 0) {
  return new Promise((resolve, reject) => {
    const child = spawn(executable, ['-nostdin', '-v', 'error', ...(seconds > 0 ? ['-ss', String(Math.floor(seconds))] : []), '-protocol_whitelist', 'file,pipe', '-i', path.resolve(file), '-map', '0:v:0', '-frames:v', '1', '-vf', 'scale=720:720:force_original_aspect_ratio=decrease', '-f', 'image2pipe', '-c:v', 'png', 'pipe:1'], { windowsHide: true, stdio: ['ignore', 'pipe', 'ignore'] });
    let size = 0, settled = false; const chunks = [];
    const finish = (error, data) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (error) reject(error); else resolve(data);
    };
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
  });
}
function SmallImage(data, nativeImage) {
  const image = nativeImage.createFromDataURL(data);
  if (image.isEmpty()) return null;
  const { width, height } = image.getSize(), scale = Math.min(128 / width, 72 / height, 1);
  if (!Number.isFinite(scale) || scale <= 0) return null;
  return ImageData(image.resize({ width: Math.max(1, Math.round(width * scale)), height: Math.max(1, Math.round(height * scale)), quality: 'good' }).toPNG());
}
// 正方形カード用。通常は中央切り抜き、options.smart=true（ダウンロード済み／ローカル動画）のときは顔・注目点を中心に切り抜く（最大300px JPEG）。
function CoverImage(data, nativeImage, options = {}) {
  const image = nativeImage.createFromDataURL(data);
  if (image.isEmpty()) return null;
  const { width, height } = image.getSize(), side = Math.min(width, height);
  if (!Number.isFinite(side) || side <= 0) return null;
  let focus = null;
  if (options.smart === true && width !== height && typeof image.resize === 'function') {
    const scale = Math.min(64 / Math.max(width, height), 1);
    const sw = Math.max(4, Math.round(width * scale)), sh = Math.max(4, Math.round(height * scale));
    const tiny = image.resize({ width: sw, height: sh, quality: 'good' });
    if (tiny && typeof tiny.toBitmap === 'function') focus = SmartFocus(tiny.toBitmap(), sw, sh);
  }
  const square = image.crop(CropRectForFocus(width, height, focus)), out = Math.min(300, side);
  return ImageData(square.resize({ width: out, height: out, quality: 'good' }).toJPEG(82));
}
function CropRectForFocus(width, height, focus = null) {
  const side = Math.min(width, height);
  if (!focus || !Number.isFinite(focus.fx) || !Number.isFinite(focus.fy)) {
    return { x: Math.floor((width - side) / 2), y: Math.floor((height - side) / 2), width: side, height: side };
  }
  const cx = Math.round(Math.max(0, Math.min(1, focus.fx)) * width);
  const cy = Math.round(Math.max(0, Math.min(1, focus.fy)) * height);
  return {
    x: Math.max(0, Math.min(width - side, cx - Math.floor(side / 2))),
    y: Math.max(0, Math.min(height - side, cy - Math.floor(side / 2))),
    width: side,
    height: side
  };
}
// 縮小BGRAビットマップから、エッジ・彩度・肌色近似・上部バイアスで注目焦点(fx, fy)を算出する（外部依存なし・アニメ絵と風景の両対応）。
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
    const yEdge = ny < 0.06 || ny > 0.90;
    for (let x = 0; x < width; x++) {
      const i = y * width + x, o = i * 4;
      const b = bitmap[o], g = bitmap[o + 1], r = bitmap[o + 2];
      const xl = x > 0 ? luma[i - 1] : luma[i], xr = x + 1 < width ? luma[i + 1] : luma[i];
      const yt = y > 0 ? luma[i - width] : luma[i], yb = y + 1 < height ? luma[i + width] : luma[i];
      const edge = (Math.abs(xr - xl) + Math.abs(yb - yt)) / 510;
      const sat = (Math.max(r, g, b) - Math.min(r, g, b)) / 255;
      const skin = r >= 125 && r > g && g > b && (r - b) >= 14 && (r - b) <= 130 && g >= r * 0.52 && g <= r * 0.94 && b >= r * 0.30 ? 0.45 : 0;
      const nx = (x + 0.5) / width;
      const border = yEdge || nx < 0.08 || nx > 0.92 ? 0.35 : 1;
      weight[i] = (edge * 1.4 + sat * 0.7 + skin) * border * upperBias;
    }
  }
  const winW = Math.max(2, Math.round(Math.min(width, height) * 0.5));
  const winH = winW;
  let bestScore = 0, bestX = (width - winW) / 2, bestY = (height - winH) / 2;
  for (let y = 0; y <= height - winH; y++) {
    for (let x = 0; x <= width - winW; x++) {
      let sum = 0;
      for (let dy = 0; dy < winH; dy++) {
        const row = (y + dy) * width + x;
        for (let dx = 0; dx < winW; dx++) sum += weight[row + dx];
      }
      const cx = (x + winW / 2) / width, cy = (y + winH / 2) / height;
      const tieBreak = 1 - 0.06 * (Math.hypot(cx - 0.5, cy - 0.42));
      const score = sum * tieBreak;
      if (score > bestScore) { bestScore = score; bestX = x; bestY = y; }
    }
  }
  if (bestScore <= 1e-6) return { fx: 0.5, fy: 0.5 };
  return {
    fx: Math.max(0.05, Math.min(0.95, (bestX + winW / 2) / width)),
    fy: Math.max(0.05, Math.min(0.95, (bestY + winH / 2) / height))
  };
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
const IsPoorScore = ({ std, range, mean }) => IsFlatScore({ std, range }) || (mean < 18 && std < 14) || (mean > 240 && std < 14);
function FrameQuality(bitmap, width = 32, height = 18) {
  const base = FlatScore(bitmap);
  if (IsPoorScore(base) || !bitmap || bitmap.length < width * height * 4) return { ...base, flat: IsPoorScore(base), score: 0 };
  const n = width * height, luma = new Float32Array(n);
  let satSum = 0, edgeSum = 0;
  for (let i = 0; i < n; i++) {
    const o = i * 4, b = bitmap[o], g = bitmap[o + 1], r = bitmap[o + 2];
    luma[i] = .114 * b + .587 * g + .299 * r;
    satSum += (Math.max(r, g, b) - Math.min(r, g, b)) / 255;
  }
  for (let y = 0; y < height; y++) for (let x = 0; x < width; x++) {
    const i = y * width + x;
    const dx = x + 1 < width ? Math.abs(luma[i + 1] - luma[i]) : 0;
    const dy = y + 1 < height ? Math.abs(luma[i + width] - luma[i]) : 0;
    edgeSum += (dx + dy) / 510;
  }
  const bright = base.mean < 45 ? Math.max(0.2, base.mean / 45) : base.mean > 210 ? Math.max(0.2, (255 - base.mean) / 45) : 1;
  const score = ((edgeSum / n) * 140 + (satSum / n) * 45 + Math.min(base.std, 65) * 0.8) * bright;
  return { ...base, flat: false, score };
}
function CandidateSeconds(duration) {
  if (!Number.isFinite(duration) || duration <= 0) return [15, 30, 60];
  if (duration < 2) return [0];
  const maxSecond = Math.max(1, Math.floor(duration) - 1);
  const points = [0.2, 0.35, 0.5, 0.65].map(ratio => Math.max(1, Math.min(maxSecond, Math.floor(duration * ratio))));
  return [...new Set(points)];
}
function FlatImage(data, nativeImage) {
  const image = nativeImage.createFromDataURL(data);
  if (image.isEmpty()) return false;
  return IsPoorScore(FlatScore(image.resize({ width: 32, height: 18, quality: 'good' }).toBitmap()));
}
function ScoreImage(data, nativeImage) {
  const image = nativeImage.createFromDataURL(data);
  if (image.isEmpty()) return 0;
  return FrameQuality(image.resize({ width: 32, height: 18, quality: 'good' }).toBitmap(), 32, 18).score;
}
const ImageKey = entry => entry.type === 'local' ? `file:${entry.fileName}` : `bili:${entry.videoId}`;
class Thumbnails {
  constructor(account, fetch, executable, media, options = {}) {
    this.account = account; this.fetch = fetch; this.executable = executable; this.media = media;
    this.cache = new Map(); this.pending = new Map(); this.previews = new Map(); this.resize = options.resize; this.resizeCover = options.resizeCover; this.flat = options.flat; this.score = options.score; this.extract = options.extract; this.crop = options.crop; this.improved = new Map(); this.now = options.now || Date.now;
  }
  async GetPreview(entry, isActive = () => true, variant = 'small') {
    const resize = variant === 'cover' ? this.resizeCover : this.resize;
    if (!isActive() || !resize) return null;
    const key = variant === 'cover' ? `${ImageKey(entry)}|cover` : ImageKey(entry), cached = this.previews.get(key);
    if (cached && cached.expires > this.now()) {
      this.previews.delete(key); this.previews.set(key, cached); return cached.image;
    }
    let image = null;
    try { const original = await this.Get(entry, isActive); if (original) image = variant === 'cover' ? resize(original, { smart: entry.type === 'local' }) : resize(original); } catch {}
    if (!isActive()) return null;
    this.previews.delete(key); this.previews.set(key, { image, expires: image ? Infinity : this.now() + 60000 });
    while (this.previews.size > 96) this.previews.delete(this.previews.keys().next().value);
    return image;
  }
  // ダウンロード済み動画またはローカル動画の複数時点から、暗転・単色を避けて最も見栄えの良い1コマを選ぶ（オンライン時は呼ばない）。
  async Frame(entry, file = '') {
    const source = file || (entry.type === 'local' && entry.fileName ? path.join(this.media, entry.fileName) : '');
    if (!source) return null;
    const extract = this.extract || ((targetFile, seconds) => LocalImage(this.executable, targetFile, seconds));
    let best = null, bestScore = -1;
    for (const seconds of CandidateSeconds(Number(entry.duration))) {
      let image = null;
      try { image = await extract(source, seconds); } catch { continue; }
      if (!image || this.flat?.(image)) continue;
      if (!this.score) return image;
      const value = Number(this.score(image)) || 0;
      if (value > bestScore) { bestScore = value; best = image; }
    }
    return best;
  }
  // 条件A：表紙優先。ダウンロード済み動画（またはローカル動画）があり、表紙が未取得・単色・暗転のときだけ動画のベストコマへ差し替える。
  async Improve(entry, image, file = '') {
    const source = file || (entry.type === 'local' && entry.fileName ? path.join(this.media, entry.fileName) : '');
    if (!source) return image || null;
    if (image && !this.flat) return image;
    const key = `${ImageKey(entry)}|file:${source}`, known = this.improved.get(key);
    if (known && known.until > this.now() && known.source === (image || '')) return known.value;
    let value = image || null, keep = Infinity;
    try {
      if (!image || this.flat(image)) {
        const alternative = await this.Frame(entry, source);
        if (alternative && !this.flat?.(alternative)) value = alternative; else keep = this.now() + 60000;
      }
    } catch { keep = this.now() + 60000; }
    this.improved.delete(key); this.improved.set(key, { value, source: image || '', until: keep });
    while (this.improved.size > 48) this.improved.delete(this.improved.keys().next().value);
    return value;
  }
  async Get(entry, isActive = () => true) {
    const key = ImageKey(entry);
    for (;;) {
      if (!isActive()) return null;
      if (this.cache.has(key)) return this.cache.get(key);
      if (this.pending.has(key)) return this.pending.get(key);
      if (this.pending.size < 2) break;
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
module.exports = { Thumbnails, ImageURL, ImageData, RemoteImage, LocalImage, SmallImage, CoverImage, CropRectForFocus, SmartFocus, FlatScore, IsFlatScore, IsPoorScore, FrameQuality, CandidateSeconds, FlatImage, ScoreImage };
