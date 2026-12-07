'use strict';
// ISO BMFF (fMP4) の sidx ボックス解析と DASH セグメント位置計算（端末APIなし・PC/iOS共通規則）。
// 動画全体をダウンロードせず、指定時刻を含む 1 セグメントだけを HTTP Range 取得するために使う。

const MAX_RANGE_END = Number.MAX_SAFE_INTEGER;
const MAX_REFERENCES = 4096;

function ParseByteRange(value, maxSpan = 256 * 1024) {
  const match = /^\s*(\d+)\s*-\s*(\d+)\s*$/.exec(String(value ?? ''));
  if (!match) return null;
  const start = Number(match[1]), end = Number(match[2]);
  if (!Number.isSafeInteger(start) || !Number.isSafeInteger(end) || start < 0 || end < start || end > MAX_RANGE_END) return null;
  if (maxSpan > 0 && (end - start + 1) > maxSpan) return null;
  return { start, end };
}

function ReadU32(bytes, offset) {
  return ((bytes[offset] * 16777216) + ((bytes[offset + 1] << 16) | (bytes[offset + 2] << 8) | bytes[offset + 3]));
}

function ReadU64(bytes, offset) {
  const hi = ReadU32(bytes, offset), lo = ReadU32(bytes, offset + 4);
  if (hi > 0x1fffff) return NaN; // JS Safe Integer 上限超えを拒否
  return hi * 4294967296 + lo;
}

// sidx バイト列から各メディアセグメントの時刻・バイト範囲を取り出す。
// indexEnd：ファイル先頭からの sidx ボックス末尾バイト位置（inclusive）。
function ParseSidx(input, indexEnd) {
  if (!input || !Number.isSafeInteger(indexEnd) || indexEnd < 0) return null;
  const bytes = input instanceof Uint8Array ? input : new Uint8Array(input);
  if (bytes.length < 32) return null;

  // 入力内の sidx ボックス先頭を探す（ちょうど sidx から始まるのが通常だが、先頭に他ボックスが混ざっても安全に走査する）
  let pos = 0;
  let boxEnd = 0;
  while (pos + 8 <= bytes.length) {
    let size = ReadU32(bytes, pos);
    const type = String.fromCharCode(bytes[pos + 4], bytes[pos + 5], bytes[pos + 6], bytes[pos + 7]);
    let header = 8;
    if (size === 1) {
      if (pos + 16 > bytes.length) return null;
      size = ReadU64(bytes, pos + 8);
      header = 16;
    } else if (size === 0) {
      size = bytes.length - pos;
    }
    if (!Number.isFinite(size) || size < header || pos + size > bytes.length) return null;
    if (type === 'sidx') {
      pos += header;
      boxEnd = pos - header + size;
      break;
    }
    pos += size;
  }
  if (!boxEnd || pos + 16 > boxEnd) return null;

  const version = bytes[pos];
  if (version !== 0 && version !== 1) return null;
  const timescale = ReadU32(bytes, pos + 8);
  if (!timescale) return null;

  let cursor = pos + 12;
  let earliest = 0, firstOffset = 0;
  if (version === 0) {
    if (cursor + 12 > boxEnd) return null;
    earliest = ReadU32(bytes, cursor);
    firstOffset = ReadU32(bytes, cursor + 4);
    cursor += 8;
  } else {
    if (cursor + 20 > boxEnd) return null;
    earliest = ReadU64(bytes, cursor);
    firstOffset = ReadU64(bytes, cursor + 8);
    cursor += 16;
  }
  if (!Number.isSafeInteger(earliest) || !Number.isSafeInteger(firstOffset)) return null;

  const refCount = (bytes[cursor + 2] << 8) | bytes[cursor + 3];
  cursor += 4;
  if (!refCount || refCount > MAX_REFERENCES || cursor + refCount * 12 > boxEnd) return null;

  const segments = [];
  let byteOffset = indexEnd + 1 + firstOffset;
  let timeTicks = earliest;
  for (let i = 0; i < refCount; i++) {
    const w0 = ReadU32(bytes, cursor);
    const refType = (w0 >>> 31) & 1;
    const refSize = w0 & 0x7fffffff;
    const duration = ReadU32(bytes, cursor + 4);
    cursor += 12;
    if (!refSize) return null;
    const startByte = byteOffset;
    const endByte = byteOffset + refSize - 1;
    if (!Number.isSafeInteger(endByte)) return null;
    const startTime = timeTicks / timescale;
    const endTime = (timeTicks + duration) / timescale;
    if (refType === 0) {
      segments.push({ startTime, endTime, startByte, endByte });
    }
    byteOffset = endByte + 1;
    timeTicks += duration;
  }
  return segments.length ? { timescale, segments } : null;
}

// 目標秒数を含むセグメントを選ぶ（範囲外は先頭／末尾にクランプ）。
function PickSegment(sidx, targetSeconds) {
  if (!sidx || !Array.isArray(sidx.segments) || !sidx.segments.length) return null;
  const target = Number.isFinite(targetSeconds) && targetSeconds > 0 ? targetSeconds : 0;
  let chosen = sidx.segments[sidx.segments.length - 1];
  for (const seg of sidx.segments) {
    if (target < seg.endTime) { chosen = seg; break; }
  }
  return { ...chosen, offsetInSegment: Math.max(0, target - chosen.startTime) };
}

// 音声のみ保存で表紙が未取得・不良のときに試す代表 3 時点（PC版・iPhone版で共通規則）。
function RepresentativeSeconds(duration) {
  const length = Number(duration);
  if (!Number.isFinite(length) || length <= 0) return [25, 60, 100];
  if (length < 2) return [0];
  const maxSecond = Math.max(1, Math.floor(length) - 1);
  const out = [];
  const seen = new Set();
  for (const ratio of [0.28, 0.54, 0.75]) {
    const sec = Math.max(1, Math.min(maxSecond, Math.floor(length * ratio)));
    if (!seen.has(sec)) { seen.add(sec); out.push(sec); }
  }
  return out;
}

module.exports = { ParseByteRange, ParseSidx, PickSegment, RepresentativeSeconds };
