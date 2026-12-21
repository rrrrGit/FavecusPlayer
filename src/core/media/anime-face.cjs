'use strict';
const fs = require('node:fs');
const path = require('node:path');

// PC・iPhone 共通の lbpcascade_animeface.json（MIT、出典・ハッシュは docs/ANIMEFACE-LICENSE.txt）を使う純JS LBPアニメ顔検出器。
const CASCADE_PATH = path.join(__dirname, 'lbpcascade_animeface.json');
let cachedCascade = undefined;

function LoadCascade(jsonPath = CASCADE_PATH) {
  if (jsonPath === CASCADE_PATH && cachedCascade !== undefined) return cachedCascade;
  let loaded = null;
  try {
    const raw = JSON.parse(fs.readFileSync(jsonPath, 'utf8'));
    const featCount = Math.floor((raw.f?.length || 0) / 4);
    if (raw.w > 0 && raw.h > 0 && featCount > 0 && Array.isArray(raw.s) && raw.s.length > 0) {
      const fx = new Int32Array(featCount);
      const fy = new Int32Array(featCount);
      const fw = new Int32Array(featCount);
      const fh = new Int32Array(featCount);
      for (let i = 0; i < featCount; i++) {
        fx[i] = raw.f[i * 4];
        fy[i] = raw.f[i * 4 + 1];
        fw[i] = raw.f[i * 4 + 2];
        fh[i] = raw.f[i * 4 + 3];
      }
      const stages = raw.s.map(([threshold, flat]) => {
        const count = Math.floor(flat.length / 11);
        const fIdx = new Int32Array(count);
        const l0 = new Float32Array(count);
        const l1 = new Float32Array(count);
        const subs = new Int32Array(count * 8);
        for (let i = 0; i < count; i++) {
          const b = i * 11;
          fIdx[i] = flat[b];
          l0[i] = flat[b + 1];
          l1[i] = flat[b + 2];
          for (let k = 0; k < 8; k++) subs[i * 8 + k] = flat[b + 3 + k] | 0;
        }
        return { threshold, count, fIdx, l0, l1, subs };
      });
      loaded = { w: raw.w, h: raw.h, fx, fy, fw, fh, stages };
    }
  } catch {
    loaded = null;
  }
  if (jsonPath === CASCADE_PATH) cachedCascade = loaded;
  return loaded;
}

function bgraToGray(buf, w, h) {
  const n = w * h;
  const gray = new Uint8Array(n);
  for (let i = 0, p = 0; i < n; i++, p += 4) {
    gray[i] = (buf[p] * 29 + buf[p + 1] * 150 + buf[p + 2] * 77 + 128) >> 8;
  }
  return gray;
}

function equalizeHist(gray) {
  const n = gray.length;
  if (!n) return gray;
  const hist = new Int32Array(256);
  for (let i = 0; i < n; i++) hist[gray[i]]++;
  let first = 0;
  while (first < 256 && hist[first] === 0) first++;
  const total = n - hist[first];
  if (total <= 0) return gray;
  const lut = new Uint8Array(256);
  const scale = 255 / total;
  let sum = 0;
  for (let i = first + 1; i < 256; i++) {
    sum += hist[i];
    lut[i] = Math.min(255, Math.round(sum * scale));
  }
  const out = new Uint8Array(n);
  for (let i = 0; i < n; i++) out[i] = lut[gray[i]];
  return out;
}

function resizeGrayBilinear(src, sw, sh, dw, dh) {
  const dst = new Uint8Array(dw * dh);
  const xRatio = sw / dw;
  const yRatio = sh / dh;
  const x0s = new Int32Array(dw);
  const x1s = new Int32Array(dw);
  const fxs = new Float32Array(dw);
  const wx0s = new Float32Array(dw);
  for (let x = 0; x < dw; x++) {
    const sx = (x + 0.5) * xRatio - 0.5;
    const x0 = Math.max(0, Math.min(sw - 1, Math.floor(sx)));
    const fx = Math.max(0, sx - x0);
    x0s[x] = x0;
    x1s[x] = Math.min(sw - 1, x0 + 1);
    fxs[x] = fx;
    wx0s[x] = 1 - fx;
  }
  for (let y = 0; y < dh; y++) {
    const sy = (y + 0.5) * yRatio - 0.5;
    const y0 = Math.max(0, Math.min(sh - 1, Math.floor(sy)));
    const y1 = Math.min(sh - 1, y0 + 1);
    const fy = Math.max(0, sy - y0);
    const wy0 = 1 - fy;
    const row0 = y0 * sw;
    const row1 = y1 * sw;
    const dRow = y * dw;
    for (let x = 0; x < dw; x++) {
      const x0 = x0s[x], x1 = x1s[x], fx = fxs[x], wx0 = wx0s[x];
      const v0 = src[row0 + x0] * wx0 + src[row0 + x1] * fx;
      const v1 = src[row1 + x0] * wx0 + src[row1 + x1] * fx;
      dst[dRow + x] = Math.round(v0 * wy0 + v1 * fy);
    }
  }
  return dst;
}

function buildIntegral(gray, w, h) {
  const stride = w + 1;
  const sat = new Int32Array((w + 1) * (h + 1));
  for (let y = 0; y < h; y++) {
    let rowSum = 0;
    const gRow = y * w;
    const pRow = y * stride;
    const cRow = (y + 1) * stride;
    for (let x = 0; x < w; x++) {
      rowSum += gray[gRow + x];
      sat[cRow + x + 1] = sat[pRow + x + 1] + rowSum;
    }
  }
  return sat;
}

// OpenCV groupRectangles 相当の近接矩形統合と内包誤検出除去
function groupRectangles(rects, minNeighbors = 3, eps = 0.25) {
  if (!rects.length) return [];
  const n = rects.length;
  const parent = new Int32Array(n);
  for (let i = 0; i < n; i++) parent[i] = i;
  const find = a => {
    while (parent[a] !== a) { parent[a] = parent[parent[a]]; a = parent[a]; }
    return a;
  };
  for (let i = 0; i < n; i++) {
    const r1 = rects[i];
    for (let j = i + 1; j < n; j++) {
      const r2 = rects[j];
      const delta = eps * (Math.min(r1.w, r2.w) + Math.min(r1.h, r2.h)) * 0.5;
      if (
        Math.abs(r1.x - r2.x) <= delta &&
        Math.abs(r1.y - r2.y) <= delta &&
        Math.abs(r1.x + r1.w - (r2.x + r2.w)) <= delta &&
        Math.abs(r1.y + r1.h - (r2.y + r2.h)) <= delta
      ) {
        const ra = find(i), rb = find(j);
        if (ra !== rb) parent[rb] = ra;
      }
    }
  }
  const clusters = new Map();
  for (let i = 0; i < n; i++) {
    const root = find(i);
    let c = clusters.get(root);
    if (!c) { c = { x: 0, y: 0, w: 0, h: 0, count: 0 }; clusters.set(root, c); }
    c.x += rects[i].x; c.y += rects[i].y; c.w += rects[i].w; c.h += rects[i].h; c.count++;
  }
  const merged = [];
  for (const c of clusters.values()) {
    if (c.count < minNeighbors) continue;
    merged.push({ x: c.x / c.count, y: c.y / c.count, w: c.w / c.count, h: c.h / c.count, neighbors: c.count });
  }
  const kept = [];
  for (let i = 0; i < merged.length; i++) {
    const r1 = merged[i];
    let inside = false;
    for (let j = 0; j < merged.length; j++) {
      if (i === j) continue;
      const r2 = merged[j];
      const dx = r2.w * 0.15, dy = r2.h * 0.15;
      if (
        r1.x >= r2.x - dx && r1.y >= r2.y - dy &&
        r1.x + r1.w <= r2.x + r2.w + dx && r1.y + r1.h <= r2.y + r2.h + dy &&
        (r2.neighbors > Math.max(3, r1.neighbors) || r1.neighbors < 3)
      ) {
        inside = true;
        break;
      }
    }
    if (!inside) kept.push(r1);
  }
  return kept.sort((a, b) => (b.neighbors * Math.sqrt(b.w * b.h)) - (a.neighbors * Math.sqrt(a.w * a.h)));
}

// 顔領域のエッジ・コントラストから、ぼかし帯や下端服への低信頼誤検出を除外し、半透明フェード顔との鮮明度差を算出する。
function filterAndEnrichFaces(faces, bgra, width, height) {
  if (!faces.length) return [];
  const kept = [];
  for (const f of faces) {
    const x0 = Math.max(1, Math.floor(f.x * width));
    const x1 = Math.min(width - 2, Math.ceil((f.x + f.w) * width));
    const y0 = Math.max(1, Math.floor(f.y * height));
    const y1 = Math.min(height - 2, Math.ceil((f.y + f.h) * height));
    if (x1 < x0 || y1 < y0) continue;
    const pw = x1 - x0 + 3, ph = y1 - y0 + 3;
    const patch = new Float32Array(pw * ph);
    for (let py = 0; py < ph; py++) {
      const srcRow = (y0 - 1 + py) * width + (x0 - 1);
      const dstRow = py * pw;
      for (let px = 0; px < pw; px++) {
        const o = (srcRow + px) * 4;
        patch[dstRow + px] = 0.114 * bgra[o] + 0.587 * bgra[o + 1] + 0.299 * bgra[o + 2];
      }
    }
    let sum = 0, sum2 = 0, edge = 0, count = 0;
    for (let py = 1; py < ph - 1; py++) {
      const r = py * pw;
      for (let px = 1; px < pw - 1; px++) {
        const i = r + px;
        const l = patch[i];
        sum += l; sum2 += l * l;
        edge += (Math.abs(patch[i + 1] - patch[i - 1]) + Math.abs(patch[i + pw] - patch[i - pw])) * 0.5;
        count++;
      }
    }
    const mean = sum / Math.max(1, count);
    const faceStd = Math.sqrt(Math.max(0, sum2 / Math.max(1, count) - mean * mean));
    const faceEdge = edge / Math.max(1, count);
    if (f.w < 0.09 && f.neighbors < 4) continue;
    if (f.neighbors <= 5 && faceEdge < 19.5) continue;
    if (f.neighbors <= 4 && (f.y + f.h) > 0.91) continue;
    if (faceEdge < 12 || faceStd < 16) continue;
    const edgeScore = Math.min(1.15, faceEdge / 26);
    const stdScore = Math.min(1.10, faceStd / 48);
    let clarity = Math.max(0.35, edgeScore * 0.65 + stdScore * 0.35);
    // 高信頼顔（n>=15）は白髪やソフトライティングでも過度に減衰させない
    if (f.neighbors >= 15) clarity = Math.max(0.92, clarity);
    kept.push({ ...f, faceStd, faceEdge, clarity });
  }
  return kept;
}

function DetectAnimeFaces(bgra, width, height, options = {}) {
  const cascade = LoadCascade();
  if (!cascade || !bgra || width < cascade.w || height < cascade.h || bgra.length < width * height * 4) return [];
  const scaleFactor = options.scaleFactor || 1.1;
  const minNeighbors = options.minNeighbors ?? 3;
  const minSize = options.minSize || 20;
  let baseGray = bgraToGray(bgra, width, height);
  if (options.equalize !== false) baseGray = equalizeHist(baseGray);

  const { w: winW, h: winH, fx, fy, fw, fh, stages } = cascade;
  const featCount = fx.length;
  const p = new Int32Array(featCount * 16);
  const rawDetections = [];

  for (let scale = 1.0; ; scale *= scaleFactor) {
    const sw = Math.round(width / scale);
    const sh = Math.round(height / scale);
    if (sw < winW || sh < winH) break;
    if (winW * scale < minSize) continue;

    const gray = (sw === width && sh === height) ? baseGray : resizeGrayBilinear(baseGray, width, height, sw, sh);
    const sat = buildIntegral(gray, sw, sh);
    const stride = sw + 1;

    for (let i = 0; i < featCount; i++) {
      const x = fx[i], y = fy[i], rw = fw[i], rh = fh[i], o = i * 16;
      const y0 = y * stride, y1 = (y + rh) * stride, y2 = (y + rh * 2) * stride, y3 = (y + rh * 3) * stride;
      const x0 = x, x1 = x + rw, x2 = x + rw * 2, x3 = x + rw * 3;
      p[o] = y0 + x0; p[o + 1] = y0 + x1; p[o + 2] = y0 + x2; p[o + 3] = y0 + x3;
      p[o + 4] = y1 + x0; p[o + 5] = y1 + x1; p[o + 6] = y1 + x2; p[o + 7] = y1 + x3;
      p[o + 8] = y2 + x0; p[o + 9] = y2 + x1; p[o + 10] = y2 + x2; p[o + 11] = y2 + x3;
      p[o + 12] = y3 + x0; p[o + 13] = y3 + x1; p[o + 14] = y3 + x2; p[o + 15] = y3 + x3;
    }

    const maxX = sw - winW, maxY = sh - winH;
    const step = scale > 2.0 ? 1 : 2;
    const realScaleX = width / sw, realScaleY = height / sh;

    for (let y = 0; y <= maxY; y += step) {
      const rowOfs = y * stride;
      for (let x = 0; x <= maxX; x += step) {
        const ofs = rowOfs + x;
        let passed = true;
        for (let s = 0; s < stages.length; s++) {
          const st = stages[s];
          let sum = 0;
          const { count, fIdx, l0, l1, subs } = st;
          for (let j = 0; j < count; j++) {
            const o = fIdx[j] * 16;
            const s0 = sat[ofs + p[o]], s1 = sat[ofs + p[o + 1]], s2 = sat[ofs + p[o + 2]], s3 = sat[ofs + p[o + 3]];
            const s4 = sat[ofs + p[o + 4]], s5 = sat[ofs + p[o + 5]], s6 = sat[ofs + p[o + 6]], s7 = sat[ofs + p[o + 7]];
            const s8 = sat[ofs + p[o + 8]], s9 = sat[ofs + p[o + 9]], s10 = sat[ofs + p[o + 10]], s11 = sat[ofs + p[o + 11]];
            const s12 = sat[ofs + p[o + 12]], s13 = sat[ofs + p[o + 13]], s14 = sat[ofs + p[o + 14]], s15 = sat[ofs + p[o + 15]];
            const cval = s5 - s6 - s9 + s10;
            const code =
              ((s0 - s1 - s4 + s5 >= cval) ? 128 : 0) |
              ((s1 - s2 - s5 + s6 >= cval) ? 64 : 0) |
              ((s2 - s3 - s6 + s7 >= cval) ? 32 : 0) |
              ((s6 - s7 - s10 + s11 >= cval) ? 16 : 0) |
              ((s10 - s11 - s14 + s15 >= cval) ? 8 : 0) |
              ((s9 - s10 - s13 + s14 >= cval) ? 4 : 0) |
              ((s8 - s9 - s12 + s13 >= cval) ? 2 : 0) |
              ((s4 - s5 - s8 + s9 >= cval) ? 1 : 0);
            sum += (subs[j * 8 + (code >> 5)] & (1 << (code & 31))) !== 0 ? l0[j] : l1[j];
          }
          if (sum < st.threshold) { passed = false; break; }
        }
        if (passed) {
          rawDetections.push({ x: x * realScaleX, y: y * realScaleY, w: winW * realScaleX, h: winH * realScaleY });
        }
      }
    }
  }

  const normalized = groupRectangles(rawDetections, minNeighbors).map(r => ({
    x: r.x / width,
    y: r.y / height,
    w: r.w / width,
    h: r.h / height,
    cx: (r.x + r.w * 0.5) / width,
    cy: (r.y + r.h * 0.5) / height,
    neighbors: r.neighbors,
    areaRatio: (r.w * r.h) / (width * height)
  }));
  return filterAndEnrichFaces(normalized, bgra, width, height);
}

// 16:9 横長画像の中央に 1:1 ジャケットがあり左右がぼかし・単色帯（ピラーボックス）になっている構図を判定する。
function DetectCenterPillarbox(bgra, width, height) {
  if (!bgra || width <= height * 1.15 || height < 24 || bgra.length < width * height * 4) return false;
  const luma = new Float32Array(width * height);
  for (let i = 0; i < width * height; i++) {
    const o = i * 4;
    luma[i] = 0.114 * bgra[o] + 0.587 * bgra[o + 1] + 0.299 * bgra[o + 2];
  }
  const side = height;
  const xL = Math.round((width - side) / 2);
  const xR = xL + side;
  const y0 = Math.floor(height * 0.12), y1 = Math.floor(height * 0.88);
  const colGrad = x => {
    let s = 0, c = 0;
    for (let y = y0; y < y1; y++) { s += Math.abs(luma[y * width + x] - luma[y * width + x - 1]); c++; }
    return c ? s / c : 0;
  };
  let bestL = 0, bestR = 0;
  const tol = Math.max(2, Math.round(width * 0.015));
  for (let d = -tol; d <= tol; d++) {
    if (xL + d >= 2 && xL + d < width - 2) bestL = Math.max(bestL, colGrad(xL + d));
    if (xR + d >= 2 && xR + d < width - 2) bestR = Math.max(bestR, colGrad(xR + d));
  }
  let bgGrad = 0, bgCnt = 0;
  for (let x = 2; x < width - 2; x++) {
    if (Math.abs(x - xL) <= tol + 1 || Math.abs(x - xR) <= tol + 1) continue;
    bgGrad += colGrad(x); bgCnt++;
  }
  const avgColGrad = bgCnt ? bgGrad / bgCnt : 1;
  const seamRatioL = bestL / Math.max(1, avgColGrad);
  const seamRatioR = bestR / Math.max(1, avgColGrad);

  let lSharp = 0, cSharp = 0, rSharp = 0, lc = 0, cc = 0, rc = 0;
  for (let y = Math.floor(height * 0.10); y < Math.floor(height * 0.90); y++) {
    for (let x = 2; x < width - 2; x++) {
      const g = Math.abs(luma[y * width + x + 1] - luma[y * width + x]) + Math.abs(luma[(y + 1) * width + x] - luma[y * width + x]);
      if (x < xL - tol - 1) { lSharp += g; lc++; }
      else if (x >= xL + tol + 2 && x < xR - tol - 2) { cSharp += g; cc++; }
      else if (x >= xR + tol + 1) { rSharp += g; rc++; }
    }
  }
  const sideRatioL = lc && cc ? (lSharp / lc) / Math.max(0.5, cSharp / cc) : 1;
  const sideRatioR = rc && cc ? (rSharp / rc) / Math.max(0.5, cSharp / cc) : 1;
  const hasSeams = seamRatioL >= 1.8 && seamRatioR >= 1.8;
  const blurredSides = sideRatioL < 0.62 && sideRatioR < 0.62;
  return (hasSeams && sideRatioL < 0.85 && sideRatioR < 0.85) || blurredSides;
}

function FaceBonus(faces) {
  if (!faces || !faces.length) return 0;
  let best = 0;
  for (const f of faces) {
    const sizeBonus = f.w <= 0.34
      ? Math.min(16, Math.max(0, (f.w - 0.04) * 54))
      : Math.max(9, 16 - (f.w - 0.34) * 80);
    const confBonus = Math.min(15, Math.log2(Math.max(1, f.neighbors)) * 2.5);
    // 1:1切り抜きは中央固定のため、中央枠（x:0.22〜0.78）へ収まる顔を優遇し端で見切れる顔を減点する。
    const dx = Math.abs((Number.isFinite(f.cx) ? f.cx : 0.5) - 0.5);
    const centerWeight = dx <= 0.24 ? 1.10 : dx <= 0.32 ? 1.0 : 0.70;
    let total = (35 + sizeBonus + confBonus) * (f.clarity ?? 1) * centerWeight;
    if (f.neighbors >= 20 && dx <= 0.30) total = Math.max(54, total);
    if (total > best) best = total;
  }
  return best;
}

// アニメ顔が未検出の実写MV・ライブ映像向け：中央1:1エリア内の人物肌色クラスタ＋局所輪郭から穏やかな補助点を算出する。
function DetectPortraitHint(bgra, width, height) {
  if (!bgra || width < 32 || height < 24 || bgra.length < width * height * 4) return 0;
  const x0 = Math.max(1, Math.floor(width * 0.24)), x1 = Math.min(width - 2, Math.ceil(width * 0.76));
  const y0 = Math.max(1, Math.floor(height * 0.12)), y1 = Math.min(height - 2, Math.ceil(height * 0.74));
  let total = 0, skinCount = 0, edgeSum = 0, lumaSum = 0, lumaSum2 = 0;
  for (let y = y0; y < y1; y++) {
    for (let x = x0; x < x1; x++) {
      const o = (y * width + x) * 4;
      const b = bgra[o], g = bgra[o + 1], r = bgra[o + 2];
      total++;
      if (r >= 115 && r > g && g > b && (r - b) >= 16 && (r - b) <= 125 && g >= r * 0.50 && g <= r * 0.92 && b >= r * 0.28) {
        skinCount++;
        const l = 0.114 * b + 0.587 * g + 0.299 * r;
        const oR = o + 4, oD = o + width * 4;
        const lR = 0.114 * bgra[oR] + 0.587 * bgra[oR + 1] + 0.299 * bgra[oR + 2];
        const lD = 0.114 * bgra[oD] + 0.587 * bgra[oD + 1] + 0.299 * bgra[oD + 2];
        edgeSum += (Math.abs(lR - l) + Math.abs(lD - l)) * 0.5;
        lumaSum += l;
        lumaSum2 += l * l;
      }
    }
  }
  if (!total || skinCount < 16) return 0;
  const ratio = skinCount / total;
  if (ratio < 0.045 || ratio > 0.48) return 0;
  const avgEdge = edgeSum / skinCount;
  const mean = lumaSum / skinCount;
  const std = Math.sqrt(Math.max(0, lumaSum2 / skinCount - mean * mean));
  if (avgEdge < 9 || std < 12) return 0;
  const ratioFactor = ratio <= 0.24 ? Math.min(1, ratio / 0.14) : Math.max(0.35, 1 - (ratio - 0.24) * 2.5);
  const detailFactor = Math.min(1, avgEdge / 22);
  return Math.min(18, 18 * ratioFactor * detailFactor);
}

function FaceFocus(faces, imgW, imgH) {
  if (!faces || !faces.length || imgW <= 0 || imgH <= 0) return null;
  const side = Math.min(imgW, imgH);
  const cropRatioX = side / imgW;
  const cropRatioY = side / imgH;

  let minX = 1, maxX = 0, minY = 1, maxY = 0;
  let sumW = 0, sumCx = 0, sumCy = 0;
  let primary = faces[0], primaryScore = -1;

  for (const f of faces) {
    if (f.x < minX) minX = f.x;
    if (f.x + f.w > maxX) maxX = f.x + f.w;
    if (f.y < minY) minY = f.y;
    if (f.y + f.h > maxY) maxY = f.y + f.h;
    const weight = Math.sqrt(Math.max(0.001, f.areaRatio)) * (1 + Math.min(4, Math.log2(f.neighbors + 1))) * (f.clarity ?? 1);
    const score = weight * (1 - Math.abs(f.cx - 0.5) * 0.4);
    sumW += weight;
    sumCx += f.cx * weight;
    sumCy += Math.min(0.85, f.cy + f.h * 0.15) * weight;
    if (score > primaryScore) { primaryScore = score; primary = f; }
  }

  let fx, fy;
  if (maxX - minX <= cropRatioX * 0.94 && maxY - minY <= cropRatioY * 0.94 && sumW > 0) {
    fx = sumCx / sumW;
    fy = sumCy / sumW;
  } else {
    fx = primary.cx;
    fy = Math.min(0.85, primary.cy + primary.h * 0.15);
  }
  if (Math.abs(fx - 0.5) < 0.05) fx = 0.5;
  if (Math.abs(fy - 0.5) < 0.05) fy = 0.5;
  return { fx: Math.max(0.05, Math.min(0.95, fx)), fy: Math.max(0.05, Math.min(0.95, fy)) };
}

module.exports = { LoadCascade, DetectAnimeFaces, DetectCenterPillarbox, FaceBonus, FaceFocus, DetectPortraitHint };
