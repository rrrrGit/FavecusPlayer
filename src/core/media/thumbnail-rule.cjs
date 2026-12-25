'use strict';
// サムネイルにする画像の選び方（端末の機能を使わない計算だけ）。PC版とiPhone版で同じ規則にする。
// iPhone版は Artwork/ThumbnailRule.swift。shared/fixtures/cases.json の thumbnail* で、両方の結果が同じことを確かめる。
//
// 目的：どの作品の、どの動画かが、小さな画像でも分かること。
// 1) 動画全体を場面に分け（scene-shots.cjs）、場面ごとに「題名ロゴ」「会社などのロゴ」「はっきり分かる人物」の点を付ける（scene-net.cjs）。
// 2) 点の高い場面だけを詳しく調べ（鮮明さ・歌詞の字幕・アニメの顔）、点を直す。
//    題名ロゴか人物のどちらかがはっきり分かれば合格。両方が写っている場面は、さらに高くする。
// 3) 公開されている動画のサムネイルも、同じ基準で点を付ける。合格していれば、場面のほうが明らかによいときを除いて、そのまま使う。
// 4) 合格がなければ、実写の人物の顔を探す。それもなければ、点の高いもの・見栄えのよいものを使う。

const THUMBNAIL_RULE = 4;        // 規則の版。上げると、保存済みの曲を裏で1回ずつ選び直す
const FOUND = 0.5;               // この点以上なら、題名か人物がはっきり分かる（合格）
const WEAK = 0.25;               // 合格がないときに、この点以上なら、見栄えの点数より優先する
const COVER_MARGIN = 0.25;       // 公開されているサムネイルに足す点（投稿した人が選んだ画像で、画質がよく、字幕もないことが多い）
const TITLE_CANDIDATES = 6, PERSON_CANDIDATES = 14; // 詳しく調べる場面の数
const REAL_FACE_SCENES = 24;     // 実写の顔を探す場面の上限
const REAL_FACE_RATIO = 0.1, REAL_FACE_MIN = 2; // 調べた場面のうち、この割合以上（かつこの数以上）で見つかったときだけ信用する

const Clamp = (value, low = 0, high = 1) => Math.min(high, Math.max(low, value));

// 詳しく調べる場面の番号。scenes：[{ title, brand, person（0〜1）, held（出ていた秒数）, lyric（字幕の量） }]
function Shortlist(scenes) {
  const best = (value, count) => scenes.map((scene, index) => ({ index, value: value(scene) })).sort((a, b) => b.value - a.value || a.index - b.index).slice(0, count);
  const title = best(scene => scene.title * (1 - 0.8 * scene.brand) * Math.min(1, 0.5 + scene.held / 4), TITLE_CANDIDATES);
  const person = best(scene => scene.person - scene.lyric * 1.5 + Math.min(scene.held, 3) * 0.02, PERSON_CANDIDATES);
  return [...new Set([...title, ...person].map(item => item.index))].sort((a, b) => a - b);
}

// 1つの場面の点。sharp：鮮明さ、lyric：字幕の量（どちらも scene-shots.cjs の SceneDetail）、face：アニメの顔の点数（anime-face.cjs の FaceBonus）。
// 戻り値：{ title, person, total }。total は 0〜約1.4。
function SceneScore({ title, brand, person, held, sharp, lyric, face }) {
  const steady = Clamp(held / 2, 0.5), covered = 1 - 0.18 * Clamp(lyric / 0.1), clear = Clamp((sharp - 60) / 90);
  const logo = Clamp(title * (1 - 0.8 * brand)) * (0.8 + 0.2 * steady) * (0.75 + 0.25 * clear) * covered;
  const people = person * (0.45 + 0.55 * Clamp((face - 30) / 32)) * (0.7 + 0.3 * clear) * (0.9 + 0.1 * steady) * covered;
  const sure = logo * Clamp((logo - 0.3) / 0.4); // 題名の弱い点（0.7未満）は、模様や風景の取り違えが多いので割り引く。人物の弱い点は、それより当てになる
  return { title: sure, person: people, total: Math.max(sure, people * 0.92) + 0.45 * Math.min(logo, people) };
}

// 音声だけを保存した曲で、部分的に取得して調べる時刻（秒）。題名ロゴの出やすい、最初の約45秒と最後の数秒を中心にする。
function ProbeTimes(duration) {
  const length = Number(duration);
  if (!(length > 0) || !Number.isFinite(length)) return [2, 12, 17, 22, 32, 42, 72];
  const times = [];
  for (const at of [2, 12, 17, 22, 32, 42, 72, length * 0.45, length - 37, length - 7]) {
    const time = Math.round(Clamp(at, 0, Math.max(0, length - 1)) * 10) / 10;
    if (times.every(known => Math.abs(known - time) >= 4)) times.push(time);
  }
  return times.sort((a, b) => a - b);
}

// 実写の顔の点数。width・centerX は、画像の幅に対する割合。小さすぎる顔は 0。
function RealFaceBonus(width, centerX) {
  if (!(width >= 0.05)) return 0;
  const size = width <= 0.34 ? Clamp((width - 0.04) * 54, 0, 16) : Math.max(8, 16 - (width - 0.34) * 70), dx = Math.abs(centerX - 0.5);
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

// cover：{ title, person, total, flat（暗転・白飛び・単色）, real, official（公開されているサムネイル） } または null。
// scenes：[{ title, person, total, flat, quality（見栄えの点数）, real, same（cover と同じ絵） }]。詳しく調べていない場面は total 0。
// 戻り値：{ use: 'cover' | 'scene' | 'none', index, found: 'title' | 'person' | 'real' | null }。index は scenes の番号（場面を使わないときは -1）。
function PickThumbnail(cover, scenes = []) {
  const best = (accept, value) => { let index = -1, top = -Infinity; scenes.forEach((scene, i) => { if (accept(scene) && value(scene) > top) { top = value(scene); index = i; } }); return index; };
  const Kind = item => item.title >= item.person ? 'title' : 'person', Cover = found => ({ use: 'cover', index: -1, found });
  const top = best(scene => scene.total > 0, scene => scene.total), scene = scenes[top], value = scene?.total || 0, coverValue = cover ? cover.total + (cover.official ? COVER_MARGIN : 0) : 0;
  if (cover?.total >= FOUND && coverValue >= value) return Cover(Kind(cover));
  if (value >= FOUND) return cover && !cover.flat && scene.same ? Cover(Kind(scene)) : { use: 'scene', index: top, found: Kind(scene) };
  if (cover && !cover.flat && cover.real > 0) return Cover('real');
  const checked = scenes.filter(item => item.real !== undefined), found = checked.filter(item => item.real > 0).length;
  if (found >= Math.max(REAL_FACE_MIN, Math.ceil(checked.length * REAL_FACE_RATIO))) {
    const real = best(item => item.real > 0 && !item.flat, item => item.real + item.quality);
    if (real >= 0) return { use: 'scene', index: real, found: 'real' };
  }
  const usable = cover && (!cover.flat || cover.total >= WEAK);
  if (value >= WEAK && !(usable && coverValue >= value)) return { use: 'scene', index: top, found: null };
  if (usable) return Cover(null);
  const plain = best(item => !item.flat, item => item.quality);
  return plain >= 0 ? { use: 'scene', index: plain, found: null } : cover ? Cover(null) : { use: 'none', index: -1, found: null };
}

// 題名ロゴだけの場面か（人物も写っていれば、切り抜かずに両方を見せる）。
const LogoOnly = scene => scene.title >= FOUND && scene.person < 0.3;

module.exports = { THUMBNAIL_RULE, FOUND, PRINT_SIDE, REAL_FACE_SCENES, Shortlist, SceneScore, ProbeTimes, RealFaceBonus, SamePrint, PickThumbnail, LogoOnly };
