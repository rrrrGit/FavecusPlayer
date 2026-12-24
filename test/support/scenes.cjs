'use strict';
// 場面分け・切り抜き・場面の判別（scene-shots.cjs・scene-net.cjs）を、PC版とiPhone版で照合するための絵。実在の作品の画像は使わない。
// 描き方は ios/FavecusPlayerTests/SceneTests.swift の draw と同じ（整数だけの計算）。
const { FRAME_W, FRAME_H, FRAME_BYTES } = require('../../src/core/media/scene-shots.cjs');

// spec：{ base: [r,g,b], slope: [横, 縦], shapes: [[x, y, 幅, 高さ, r, g, b, 市松の細かさ（0なら塗りつぶし）]], cells: { at: [x, y], size: 1ますの大きさ, rows: [16段階の濃淡（16進の1文字が1ます）] } }
function DrawFrame({ base, slope = [0, 0], shapes = [], cells = null }) {
  const out = new Uint8Array(FRAME_BYTES);
  for (let y = 0; y < FRAME_H; y++) for (let x = 0; x < FRAME_W; x++) {
    const shade = Math.floor((x * slope[0] + y * slope[1]) / 8), at = (y * FRAME_W + x) * 3;
    for (let c = 0; c < 3; c++) out[at + c] = Math.min(255, Math.max(0, base[c] + shade));
  }
  for (const [left, top, width, height, r, g, b, period] of shapes) for (let y = top; y < top + height; y++) for (let x = left; x < left + width; x++) {
    if (period && (Math.floor((x - left) / period) + Math.floor((y - top) / period)) % 2) continue;
    const at = (y * FRAME_W + x) * 3; out[at] = r; out[at + 1] = g; out[at + 2] = b;
  }
  cells?.rows.forEach((row, j) => [...row].forEach((level, i) => {
    for (let y = 0; y < cells.size; y++) for (let x = 0; x < cells.size; x++) out.fill(parseInt(level, 16) * 17, ((cells.at[1] + j * cells.size + y) * FRAME_W + cells.at[0] + i * cells.size + x) * 3, ((cells.at[1] + j * cells.size + y) * FRAME_W + cells.at[0] + i * cells.size + x) * 3 + 3);
  }));
  return out;
}
const Round = (value, digits = 6) => Math.round(value * 10 ** digits) / 10 ** digits;
// shared/fixtures/scenes.json の expect を作る。frames：絵の一覧。shots：[[絵の番号, 枚数], …]（null は Break）。
function ObserveScenes({ frames, shots }) {
  const { SceneDetail, LogoCrop, LyricAmount, SceneShots, FRAMES_PER_SECOND } = require('../../src/core/media/scene-shots.cjs'), { ShrinkForNet, LoadSceneNet } = require('../../src/core/media/scene-net.cjs');
  const { ShrinkToBGRA } = require('../../src/core/media/scene-scan.cjs'), { DetectAnimeFaces, FaceBonus } = require('../../src/core/media/anime-face.cjs');
  const drawn = frames.map(DrawFrame), net = LoadSceneNet();
  return {
    frames: drawn.map(rgb => {
      const { sharp, lyric } = SceneDetail(rgb), small = ShrinkForNet(rgb), one = net.Glance(small), all = net.Score(small);
      const faces = DetectAnimeFaces(ShrinkToBGRA(rgb, FRAME_W, FRAME_H, FRAME_W, FRAME_H), FRAME_W, FRAME_H);
      return { sharp: Round(sharp), lyric: Round(lyric), subtitle: Round(LyricAmount(rgb)), crop: LogoCrop(rgb), glance: [one.title, one.brand, one.person].map(value => Round(value, 4)), score: [all.title, all.brand, all.person].map(value => Round(value, 4)), faces: faces.map(({ x, y, w, h, neighbors, clarity }) => [x, y, w, h, neighbors, clarity].map(value => Round(value, 4))), bonus: Round(FaceBonus(faces), 3) };
    }),
    shots: shots.map(list => {
      const scenes = new SceneShots(); let index = 0;
      for (const item of list) { if (!item) { scenes.Break(); index += 20; continue; } for (let i = 0; i < item[1]; i++) scenes.Add(drawn[item[0]], index++ / FRAMES_PER_SECOND); }
      return scenes.Finish().map(({ seconds, held, index: shown }) => [seconds, held, shown]);
    })
  };
}
module.exports = { DrawFrame, ObserveScenes };
