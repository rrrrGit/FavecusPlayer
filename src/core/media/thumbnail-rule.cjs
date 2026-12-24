'use strict';
// サムネイルにする画像の選び方（端末の機能を使わない計算だけ）。PC版とiPhone版で同じ規則にする。
// iPhone版は Artwork/ThumbnailRule.swift。shared/fixtures/cases.json の thumbnailPick・sceneTimes で、両方の結果が同じことを確かめる。
//
// 1) 今の画像（表紙）に、はっきりした顔があれば、そのまま使う。
//    1本だけの動画の表紙は、公開されている動画のサムネイル（bilibili-resolve.cjs の CoverURL）。
//    動画の中に表紙と同じ絵があり、そこに顔が見つかったときも、画質のよい表紙のほうを使う。
// 2) なければ動画の中を調べ、はっきりした顔のある場面のうち、最も見栄えのよい場面を使う。
// 3) どちらにも顔がなければ、今の画像を使う。画像がない・不良（暗転・白飛び・単色など）のときだけ、最も見栄えのよい場面を使う。
// 画質の点数がどれだけ高くても、顔のない場面が、顔のある場面より優先されることはない。

const THUMBNAIL_RULE = 2;        // 規則の版。上げると、保存済みの曲を裏で1回ずつ選び直す
const SCENE_LIMIT = 40;          // 1本の動画で調べる場面の上限
const CLEAR_NEIGHBORS = 6;       // アニメ・イラストの顔：検出の一致数。5以下は、文字や模様への誤検出が混ざる
const CLEAR_FACE_BONUS = 42;     // アニメ・イラストの顔：大きさ・位置・鮮明さの点数（FaceBonus）
const COVER_ANGLES = [0, -20, 20, -40, 40]; // 表紙を調べる傾き（度）。1枚だけなので、傾いた顔も探す
const COVER_FACE_WIDTH = 0.05;   // 表紙の顔の大きさの下限（幅に対する割合）
const REAL_FACE_RATIO = 0.1;     // 実写の顔：調べた場面のうち、この割合以上（かつ REAL_FACE_SCENES 以上）で見つかったときだけ信用する
const REAL_FACE_SCENES = 2;

// 調べる時刻（秒）。最初と最後の題字・暗転を避け、間を等分する。長さが不明なら、決まった間隔。
function SceneTimes(duration, limit = SCENE_LIMIT) {
  const length = Number(duration), count = Math.max(1, Math.floor(Number(limit)) || 1);
  if (!(length > 0) || !Number.isFinite(length)) return Array.from({ length: count }, (_, i) => 5 + i * 5);
  if (length < 2) return [0];
  const from = length * 0.04, step = length * 0.92 / count, times = [];
  for (let i = 0; i < count; i++) {
    const at = Math.round((from + step * (i + 0.5)) * 10) / 10;
    if (!times.length || at - times[times.length - 1] >= 0.5) times.push(at);
  }
  return times;
}

// アニメ・イラストの顔が、はっきりしているか。faces：DetectAnimeFaces の結果、bonusOf：FaceBonus。
const ClearFace = (faces, bonusOf) => (faces || []).some(face => face.neighbors >= CLEAR_NEIGHBORS && bonusOf([face]) >= CLEAR_FACE_BONUS);

// 表紙に顔があるか。faces：ある傾きで見つかった顔。ratio：傾けた画像の幅÷元の幅。
// 表紙は、動画を代表する画像として選ばれているため、確かに検出できていれば、位置や大きさの点数は問わない。
const CoverFace = (faces, ratio = 1) => (faces || []).some(face => face.neighbors >= CLEAR_NEIGHBORS && face.w * ratio >= COVER_FACE_WIDTH);

// 実写の顔の点数。width・centerX は、画像の幅に対する割合。小さすぎる顔は 0。
function RealFaceBonus(width, centerX) {
  if (!(width >= 0.05)) return 0;
  const size = width <= 0.34 ? Math.min(16, Math.max(0, (width - 0.04) * 54)) : Math.max(8, 16 - (width - 0.34) * 70);
  const dx = Math.abs(centerX - 0.5);
  return (34 + size) * (dx <= 0.24 ? 1.10 : dx <= 0.32 ? 1.0 : 0.70);
}

// 同じ絵かどうか。a・b は、16×16に縮めた明るさ（0〜255）。明るさの違い・歌詞の字幕程度の違いは、同じ絵とみなす。
const PRINT_SIDE = 16, SAME_PRINT = 0.93;
function SamePrint(a, b) {
  const n = PRINT_SIDE * PRINT_SIDE;
  if (a?.length !== n || b?.length !== n) return false;
  let sumA = 0, sumB = 0;
  for (let i = 0; i < n; i++) { sumA += a[i]; sumB += b[i]; }
  const meanA = sumA / n, meanB = sumB / n; let ab = 0, aa = 0, bb = 0;
  for (let i = 0; i < n; i++) { const x = a[i] - meanA, y = b[i] - meanB; ab += x * y; aa += x * x; bb += y * y; }
  return aa > n && bb > n && ab / Math.sqrt(aa * bb) >= SAME_PRINT;
}

// cover：{ flat, clear, realBonus } または null（画像なし）。scenes：[{ flat, score, faceBonus, clear, realBonus, same }]（調べた順。same は表紙と同じ絵）。
// 戻り値：{ use: 'cover' | 'scene' | 'none', index, face: 'anime' | 'real' | null }。index は scenes の番号（場面を使わないときは -1）。
function PickThumbnail(cover, scenes = []) {
  if (cover && !cover.flat) {
    if (cover.clear) return { use: 'cover', index: -1, face: 'anime' };
    if (cover.realBonus > 0) return { use: 'cover', index: -1, face: 'real' };
  }
  const usesCover = !!cover && !cover.flat;
  const best = (accept, value) => {
    let index = -1, top = -Infinity;
    scenes.forEach((scene, i) => { if (!scene.flat && accept(scene) && value(scene) > top) { top = value(scene); index = i; } });
    return index;
  };
  if (usesCover && scenes.some(scene => !scene.flat && scene.same && scene.clear)) return { use: 'cover', index: -1, face: 'anime' };
  const anime = best(scene => scene.clear, scene => scene.score + scene.faceBonus);
  if (anime >= 0) return { use: 'scene', index: anime, face: 'anime' };
  const usable = scenes.filter(scene => !scene.flat).length, found = scenes.filter(scene => !scene.flat && scene.realBonus > 0).length;
  if (found >= Math.max(REAL_FACE_SCENES, Math.ceil(usable * REAL_FACE_RATIO))) {
    if (usesCover && scenes.some(scene => !scene.flat && scene.same && scene.realBonus > 0)) return { use: 'cover', index: -1, face: 'real' };
    return { use: 'scene', index: best(scene => scene.realBonus > 0, scene => scene.score + scene.realBonus), face: 'real' };
  }
  if (usesCover) return { use: 'cover', index: -1, face: null };
  const plain = best(() => true, scene => scene.score + scene.faceBonus);
  return plain >= 0 ? { use: 'scene', index: plain, face: null } : { use: cover ? 'cover' : 'none', index: -1, face: null };
}

module.exports = { THUMBNAIL_RULE, SCENE_LIMIT, PRINT_SIDE, COVER_ANGLES, SceneTimes, ClearFace, CoverFace, RealFaceBonus, SamePrint, PickThumbnail };
