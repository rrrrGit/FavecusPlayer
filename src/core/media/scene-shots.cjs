'use strict';
// 動画を場面に分け、場面ごとに代表の1コマを選ぶ計算（端末の機能を使わない）。iPhone版の Artwork/SceneShots.swift と同じ計算をする。
// shared/fixtures/scenes.json で、両方の結果が同じことを確かめる。
//
// ・コマは 320×180（RGB、1画素3バイト）。動画全体を FRAMES_PER_SECOND の間隔で、最初から最後まで順に渡す。
//   題名の画面は最後の数秒に出ることが多く、2〜5秒しか続かないため、間引いたり、最初と最後を避けたりしない。
// ・似たコマが続く間を1つの場面とする。歌詞の字幕が替わっただけで場面が変わらないよう、画面の下のほうの違いは軽くみる。
// ・代表のコマは、動きが少なく、字幕の少ないもの。題名は少しずつ現れることが多いため、場面が始まって3秒ほどたったコマを優先する。
// ・同じ絵が何度も出てくるときは、1つにまとめる（出ていた時間は足す）。

const FRAME_W = 320, FRAME_H = 180, FRAME_BYTES = FRAME_W * FRAME_H * 3, FRAMES_PER_SECOND = 2;
const GRID_W = 24, GRID_H = 14, GRID_CELLS = GRID_W * GRID_H * 3;
const LYRIC_TOP = 0.62, LYRIC_BOTTOM = 0.97, LYRIC_WEIGHT = 0.15; // 歌詞の字幕が出る高さと、そこの違いの重み
const NEXT_CUT = 16, DRIFT_CUT = 26, SAME_SCENE = 7;             // 前のコマとの違い・場面の最初のコマとの違い・同じ絵とみなす違い（0〜255）
const LYRIC_EDGE = 210, PICTURE_EDGE = 36, PICTURE_CAP = 360, PICTURE_ENOUGH = 0.025, BLANK_PENALTY = 30;
const MAX_SCENES = 260;                                          // 手元に残す場面の数（メモリーを使いすぎないため。超えたら、出ていた時間の短いものから捨てる）

const Weights = Array.from({ length: GRID_H }, (_, y) => (y + 0.5) / GRID_H < LYRIC_TOP ? 1 : LYRIC_WEIGHT);
const WeightSum = Weights.reduce((sum, weight) => sum + weight, 0) * GRID_W * 3;

// 24×14に縮めた色。1画素おきに読む。
function SceneGrid(rgb) {
  const out = new Float64Array(GRID_CELLS);
  for (let y = 0; y < GRID_H; y++) for (let x = 0; x < GRID_W; x++) {
    const y0 = Math.floor(y * FRAME_H / GRID_H), y1 = Math.floor((y + 1) * FRAME_H / GRID_H), x0 = Math.floor(x * FRAME_W / GRID_W), x1 = Math.floor((x + 1) * FRAME_W / GRID_W);
    let r = 0, g = 0, b = 0, count = 0;
    for (let sy = y0; sy < y1; sy += 2) for (let sx = x0; sx < x1; sx += 2) { const at = (sy * FRAME_W + sx) * 3; r += rgb[at]; g += rgb[at + 1]; b += rgb[at + 2]; count++; }
    const to = (y * GRID_W + x) * 3; out[to] = r / count; out[to + 1] = g / count; out[to + 2] = b / count;
  }
  return out;
}
function GridDistance(a, b) {
  let sum = 0;
  for (let y = 0; y < GRID_H; y++) { let row = 0; for (let i = y * GRID_W * 3, end = i + GRID_W * 3; i < end; i++) row += Math.abs(a[i] - b[i]); sum += row * Weights[y]; }
  return sum / WeightSum;
}
// 字幕の出る高さにある、強い輪郭の割合。字幕が出ているコマほど大きい。
function LyricAmount(rgb) {
  const y0 = Math.floor(FRAME_H * LYRIC_TOP), y1 = Math.floor(FRAME_H * LYRIC_BOTTOM); let edges = 0;
  for (let y = y0; y < y1; y++) for (let x = 1, at = (y * FRAME_W + 1) * 3; x < FRAME_W; x++, at += 3) if (Math.abs(rgb[at] - rgb[at - 3]) + Math.abs(rgb[at + 1] - rgb[at - 2]) + Math.abs(rgb[at + 2] - rgb[at - 1]) > LYRIC_EDGE) edges++;
  return edges / ((y1 - y0) * FRAME_W);
}
// 字幕帯より上（左上・右上の透かしを除く、2行おき）の縦横の輪郭の強さ。背景色が同じまま絵や題名がゆっくり現れる動画で、無地の瞬間を避けるために使う。
function PictureAmount(rgb) {
  const yEnd = Math.floor(FRAME_H * LYRIC_TOP), topBand = FRAME_H * 0.14, leftSkip = FRAME_W * 0.36, rightSkip = FRAME_W * 0.7;
  let sum = 0, count = 0;
  for (let y = 2; y < yEnd; y += 2) {
    const corner = y < topBand;
    for (let x = 2, at = (y * FRAME_W + 2) * 3; x < FRAME_W - 2; x++, at += 3) {
      if (corner && (x < leftSkip || x > rightSkip)) continue;
      const up = at - FRAME_W * 3;
      const across = Math.abs(rgb[at] - rgb[at - 3]) + Math.abs(rgb[at + 1] - rgb[at - 2]) + Math.abs(rgb[at + 2] - rgb[at - 1]);
      const down = Math.abs(rgb[at] - rgb[up]) + Math.abs(rgb[at + 1] - rgb[up + 1]) + Math.abs(rgb[at + 2] - rgb[up + 2]);
      const diff = across + down;
      if (diff > PICTURE_EDGE) sum += Math.min(diff, PICTURE_CAP);
      count++;
    }
  }
  return sum / (count * PICTURE_CAP);
}

function Luma(rgb) {
  const luma = new Uint8Array(FRAME_W * FRAME_H);
  for (let i = 0, at = 0; i < luma.length; i++, at += 3) luma[i] = (rgb[at] * 77 + rgb[at + 1] * 150 + rgb[at + 2] * 29) >> 8;
  return luma;
}
// 詳しく調べるときの測定。sharp：歌詞の帯より上の、最も強い輪郭4%の平均（ぼけた画像ほど小さい）。lyric：歌詞の帯にある、強い輪郭の割合。
const SHARP_RATIO = 0.04, DETAIL_EDGE = 150;
function SceneDetail(rgb) {
  const luma = Luma(rgb), counts = new Uint32Array(511), split = FRAME_H * LYRIC_TOP; let total = 0, strong = 0, below = 0;
  for (let y = 2; y < FRAME_H - 2; y++) for (let x = 2, i = y * FRAME_W + 2; x < FRAME_W - 2; x++, i++) {
    const edge = Math.abs(luma[i + 1] - luma[i - 1]) + Math.abs(luma[i + FRAME_W] - luma[i - FRAME_W]);
    if (y < split) { counts[edge]++; total++; } else { below++; if (edge > DETAIL_EDGE) strong++; }
  }
  const wanted = Math.floor(total * SHARP_RATIO); let left = wanted, sum = 0;
  for (let edge = counts.length - 1; edge > 0 && left > 0; edge--) { const count = Math.min(left, counts[edge]); sum += count * edge; left -= count; }
  return { sharp: sum / wanted, lyric: strong / below };
}

// 落ち着いた背景に題名ロゴだけがある場面で、ロゴへ寄せる切り抜き（16:9）。小さい画像でも読めるようにするため。
// 戻り値：[左, 上, 幅, 高さ]（画面に対する割合）。寄せる必要がない・字幕がある・ロゴのほかにも絵があるときは null。
const LOGO_MARGIN = 1.22, LOGO_MIN = 0.55, LOGO_MAX = 0.86, LOGO_LYRIC = 0.02, LOGO_REST = 0.006;
function LogoCrop(rgb) {
  const { sharp, lyric } = SceneDetail(rgb); if (lyric > LOGO_LYRIC) return null;
  const luma = Luma(rgb), least = Math.max(40, sharp * 0.33), columns = new Uint32Array(FRAME_W), rows = new Uint32Array(FRAME_H); let count = 0;
  for (let y = 2; y < FRAME_H - 2; y++) for (let x = 2; x < FRAME_W - 2; x++) {
    if (y < FRAME_H * 0.14 && (x < FRAME_W * 0.36 || x > FRAME_W * 0.7)) continue; // 左上・右上の透かしの文字は数えない
    const i = y * FRAME_W + x;
    if (Math.abs(luma[i + 1] - luma[i - 1]) + Math.abs(luma[i + FRAME_W] - luma[i - FRAME_W]) > least) { columns[x]++; rows[y]++; count++; }
  }
  if (!count) return null;
  const Span = counts => { // 両端の、ごくわずかな輪郭（飛び散った飾りなど）を除いた範囲
    let low = 0, high = counts.length - 1, sum = 0;
    while (low < high && (sum += counts[low]) < count * LOGO_REST) low++;
    sum = 0; while (high > low && (sum += counts[high]) < count * LOGO_REST) high--;
    return [low, high];
  };
  const [x0, x1] = Span(columns), [y0, y1] = Span(rows), width = Math.max((x1 - x0) * LOGO_MARGIN, (y1 - y0) * LOGO_MARGIN * FRAME_W / FRAME_H, FRAME_W * LOGO_MIN) / FRAME_W;
  if (width > LOGO_MAX) return null;
  const Place = center => Math.min(1 - width, Math.max(0, center - width / 2)), Round = value => Math.round(value * 1000) / 1000;
  return [Round(Place((x0 + x1) / 2 / FRAME_W)), Round(Place((y0 + y1) / 2 / FRAME_H)), Round(width), Round(width)];
}

class SceneShots {
  constructor() { this.scenes = []; this.current = null; this.previous = null; this.count = 0; }
  // 続いていないコマ（別の時刻から読み直した部分）を渡す前に呼ぶ。
  Break() { this.Close(); this.previous = null; }
  // rgb：1コマ（FRAME_BYTES バイト。呼び出しのあとで書き換わってもよい）。seconds：そのコマの時刻。
  Add(rgb, seconds) {
    const index = this.count++;
    const grid = SceneGrid(rgb), move = this.previous ? GridDistance(grid, this.previous) : 50; this.previous = grid;
    let scene = this.current;
    if (!scene || GridDistance(grid, scene.last) > NEXT_CUT || GridDistance(grid, scene.first) > DRIFT_CUT) { this.Close(); scene = this.current = { from: seconds, first: grid, cost: Infinity, frame: Buffer.allocUnsafe(FRAME_BYTES) }; }
    scene.last = grid; scene.to = seconds;
    const blank = Math.max(0, 1 - PictureAmount(rgb) / PICTURE_ENOUGH) * BLANK_PENALTY;
    const cost = Math.min(move, 12) * 0.6 + LyricAmount(rgb) * 160 + blank - Math.min(3, seconds - scene.from) * 0.8;
    if (cost <= scene.cost) { scene.cost = cost; scene.seconds = seconds; scene.index = index; scene.grid = grid; scene.frame.set(rgb.subarray(0, FRAME_BYTES)); }
  }
  Close() {
    const scene = this.current; if (!scene) return; this.current = null;
    const held = scene.to - scene.from + 1 / FRAMES_PER_SECOND, item = { seconds: scene.seconds, index: scene.index, held, cost: scene.cost, grid: scene.grid, frame: scene.frame };
    const same = this.scenes.find(known => GridDistance(known.grid, item.grid) < SAME_SCENE);
    if (!same) {
      this.scenes.push(item);
      if (this.scenes.length > MAX_SCENES) { let least = 0; this.scenes.forEach((known, i) => { if (known.held < this.scenes[least].held) least = i; }); this.scenes.splice(least, 1); }
      return;
    }
    same.held += held;
    if (item.cost < same.cost) Object.assign(same, { seconds: item.seconds, index: item.index, cost: item.cost, grid: item.grid, frame: item.frame });
  }
  // 戻り値：[{ seconds, index（Add で何番目に渡したコマか）, held（出ていた秒数の合計）, frame }]（見つけた順）
  Finish() { this.Close(); return this.scenes.map(({ seconds, index, held, frame }) => ({ seconds, index, held, frame })); }
}
module.exports = { FRAME_W, FRAME_H, FRAME_BYTES, FRAMES_PER_SECOND, LyricAmount, SceneDetail, LogoCrop, SceneShots };
