'use strict';
// QRコード（モデル2・誤り訂正M・8ビットバイト）を作る。端末どうしの受け渡しで、接続先をiPhoneのカメラに読ませるために使う。
// 外部のパッケージは使わない。規格（ISO/IEC 18004）の計算だけを行い、描画は画面側（05-transfer.js）で行う。
const MAX_VERSION = 15; // 412バイトまで（接続先の情報は200バイト前後）
const ECC_PER_BLOCK = [0, 10, 16, 26, 18, 24, 16, 18, 22, 22, 26, 30, 22, 22, 24, 24], BLOCKS = [0, 1, 1, 1, 2, 2, 4, 4, 4, 5, 5, 5, 8, 9, 9, 10];
const Size = version => version * 4 + 17;
function AlignmentPositions(version) {
  if (version === 1) return [];
  const count = Math.floor(version / 7) + 2, step = Math.ceil((Size(version) - 13) / (count * 2 - 2)) * 2, out = [6];
  for (let at = Size(version) - 7; out.length < count; at -= step) out.splice(1, 0, at);
  return out;
}
// 機能パターンを除いた、データに使えるモジュール数
function RawModules(version) {
  let result = (16 * version + 128) * version + 64;
  if (version >= 2) { const n = Math.floor(version / 7) + 2; result -= (25 * n - 10) * n - 55; if (version >= 7) result -= 36; }
  return result;
}
const DataCodewords = version => Math.floor(RawModules(version) / 8) - ECC_PER_BLOCK[version] * BLOCKS[version];
function Multiply(x, y) { let z = 0; for (let i = 7; i >= 0; i--) { z = (z << 1) ^ ((z >>> 7) * 0x11D); z ^= ((y >>> i) & 1) * x; } return z; }
function Divisor(degree) {
  const result = new Array(degree - 1).fill(0).concat(1); let root = 1;
  for (let i = 0; i < degree; i++) { for (let j = 0; j < degree; j++) { result[j] = Multiply(result[j], root); if (j + 1 < degree) result[j] ^= result[j + 1]; } root = Multiply(root, 2); }
  return result;
}
function Remainder(data, divisor) {
  const result = divisor.map(() => 0);
  for (const byte of data) { const factor = byte ^ result.shift(); result.push(0); divisor.forEach((value, i) => { result[i] ^= Multiply(value, factor); }); }
  return result;
}
// 文字列 → 誤り訂正を加えて並べ替えたコード語
function Codewords(bytes, version) {
  const bits = [], push = (value, length) => { for (let i = length - 1; i >= 0; i--) bits.push((value >>> i) & 1); }, capacity = DataCodewords(version) * 8;
  push(4, 4); push(bytes.length, version < 10 ? 8 : 16); for (const byte of bytes) push(byte, 8);
  push(0, Math.min(4, capacity - bits.length)); push(0, (8 - bits.length % 8) % 8);
  for (let pad = 0xEC; bits.length < capacity; pad ^= 0xEC ^ 0x11) push(pad, 8);
  const data = Array.from({ length: bits.length / 8 }, (_, i) => bits.slice(i * 8, i * 8 + 8).reduce((n, bit) => n << 1 | bit, 0));
  const blocks = BLOCKS[version], ecc = ECC_PER_BLOCK[version], raw = Math.floor(RawModules(version) / 8), short = blocks - raw % blocks, shortLength = Math.floor(raw / blocks), divisor = Divisor(ecc), parts = [];
  for (let i = 0, at = 0; i < blocks; i++) { const part = data.slice(at, at += shortLength - ecc + (i < short ? 0 : 1)); parts.push({ data: part, ecc: Remainder(part, divisor) }); }
  const out = [];
  for (let i = 0; i <= shortLength - ecc; i++) for (const part of parts) if (i < part.data.length) out.push(part.data[i]);
  for (let i = 0; i < ecc; i++) for (const part of parts) out.push(part.ecc[i]);
  return out;
}
const MASKS = [(x, y) => (x + y) % 2, (x, y) => y % 2, x => x % 3, (x, y) => (x + y) % 3, (x, y) => (Math.floor(x / 3) + Math.floor(y / 2)) % 2,
  (x, y) => x * y % 2 + x * y % 3, (x, y) => (x * y % 2 + x * y % 3) % 2, (x, y) => ((x + y) % 2 + x * y % 3) % 2];
function Penalty(grid) {
  const size = grid.length; let score = 0, dark = 0;
  for (const read of [(a, b) => grid[a][b], (a, b) => grid[b][a]]) for (let a = 0; a < size; a++) {
    const line = Array.from({ length: size }, (_, b) => read(a, b) ? 1 : 0);
    for (let b = 0, run = 0; b < size; b++) { run = b && line[b] === line[b - 1] ? run + 1 : 1; if (run === 5) score += 3; else if (run > 5) score++; }
    const text = line.join(''); for (const pattern of ['10111010000', '00001011101']) for (let at = text.indexOf(pattern); at >= 0; at = text.indexOf(pattern, at + 1)) score += 40;
  }
  for (let y = 0; y < size; y++) for (let x = 0; x < size; x++) {
    if (grid[y][x]) dark++;
    if (x && y && grid[y][x] === grid[y - 1][x] && grid[y][x] === grid[y][x - 1] && grid[y][x] === grid[y - 1][x - 1]) score += 3;
  }
  return score + Math.floor(Math.abs(dark * 20 - size * size * 10) / (size * size)) * 10;
}
// 戻り値：行ごとの真偽値の配列（trueが黒）。余白（4マス以上）は描画する側で付ける。
function QrCode(text) {
  const bytes = Buffer.from(String(text), 'utf8'); let version = 1;
  while (version <= MAX_VERSION && 4 + (version < 10 ? 8 : 16) + bytes.length * 8 > DataCodewords(version) * 8) version++;
  if (version > MAX_VERSION) throw new Error('QRコードに入れる情報が長すぎます。');
  const size = Size(version), grid = Array.from({ length: size }, () => new Array(size).fill(false)), fixed = Array.from({ length: size }, () => new Array(size).fill(false));
  const set = (x, y, dark) => { grid[y][x] = !!dark; fixed[y][x] = true; };
  for (let i = 0; i < size; i++) { set(6, i, i % 2 === 0); set(i, 6, i % 2 === 0); }
  for (const [cx, cy] of [[3, 3], [size - 4, 3], [3, size - 4]]) for (let dy = -4; dy <= 4; dy++) for (let dx = -4; dx <= 4; dx++) {
    const x = cx + dx, y = cy + dy, far = Math.max(Math.abs(dx), Math.abs(dy)); if (x >= 0 && x < size && y >= 0 && y < size) set(x, y, far !== 2 && far !== 4);
  }
  const align = AlignmentPositions(version), last = align.length - 1;
  align.forEach((cx, i) => align.forEach((cy, j) => { if (i === 0 && j === 0 || i === 0 && j === last || i === last && j === 0) return; for (let dy = -2; dy <= 2; dy++) for (let dx = -2; dx <= 2; dx++) set(cx + dx, cy + dy, Math.max(Math.abs(dx), Math.abs(dy)) !== 1); }));
  const format = mask => {
    let rem = mask; for (let i = 0; i < 10; i++) rem = (rem << 1) ^ ((rem >>> 9) * 0x537); // 誤り訂正Mの指定は00
    const bits = (mask << 10 | rem) ^ 0x5412, bit = i => (bits >>> i) & 1;
    for (let i = 0; i <= 5; i++) set(8, i, bit(i)); set(8, 7, bit(6)); set(8, 8, bit(7)); set(7, 8, bit(8)); for (let i = 9; i < 15; i++) set(14 - i, 8, bit(i));
    for (let i = 0; i < 8; i++) set(size - 1 - i, 8, bit(i)); for (let i = 8; i < 15; i++) set(8, size - 15 + i, bit(i)); set(8, size - 8, 1);
  };
  format(0);
  if (version >= 7) { let rem = version; for (let i = 0; i < 12; i++) rem = (rem << 1) ^ ((rem >>> 11) * 0x1F25); const bits = version << 12 | rem; for (let i = 0; i < 18; i++) { const a = size - 11 + i % 3, b = Math.floor(i / 3); set(a, b, (bits >>> i) & 1); set(b, a, (bits >>> i) & 1); } }
  const codewords = Codewords(bytes, version); let at = 0;
  for (let right = size - 1; right >= 1; right -= 2) { if (right === 6) right = 5; for (let step = 0; step < size; step++) for (let j = 0; j < 2; j++) {
    const x = right - j, y = (right + 1) & 2 ? step : size - 1 - step; if (!fixed[y][x] && at < codewords.length * 8) { grid[y][x] = !!((codewords[at >>> 3] >>> (7 - (at & 7))) & 1); at++; }
  } }
  const flip = mask => { for (let y = 0; y < size; y++) for (let x = 0; x < size; x++) if (!fixed[y][x] && MASKS[mask](x, y) === 0) grid[y][x] = !grid[y][x]; };
  let best = 0, least = Infinity; for (let mask = 0; mask < 8; mask++) { flip(mask); format(mask); const score = Penalty(grid); if (score < least) { least = score; best = mask; } flip(mask); }
  flip(best); format(best); return grid;
}
module.exports = { QrCode };
