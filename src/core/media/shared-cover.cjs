'use strict';
// 端末間で共有する、サムネイルの決定（Windows版・iPhone版で共通。端末の機能を使わない計算だけ）。iPhone版は Artwork/SharedCover.swift。
// shared/fixtures/cases.json の SharedCover* で、両方の結果が同じことを確かめる。
//
// 同じ動画でも、読み取り方と保存した画質の違いで、選ぶ場面が端末によって変わる。そのため、先に決めた端末の結果を同期し、ほかの端末は同じ場面を自分の動画から取り出す。
// 送るのは数字だけ（画像・動画・曲名は送らない）。
//  決定：{ rule, grade, view }。rule：選び方の規則の版（THUMBNAIL_RULE）。grade：1＝動画を最後まで調べて決めた、0＝それ以外（音声だけを保存した曲）。
//  view：{ at, crop }。at：動画の何ミリ秒の場面か（null は、公開されている動画のサムネイル）。crop：切り抜く範囲 [左, 上, 幅, 高さ]（1000分の1単位。null は全体）。
//  どちらも整数にする（小数の丸めの違いで、同じ場面を別のものと数えないため）。
// どちらを採るか：規則が新しいほう → 動画を最後まで調べたほう → 先にサーバーへ届いたほう（supabase/schema.sql の sync_thumbnails と同じ）。

const MAX_RULE = 1000000, MAX_AT = 1000000000, UNIT = 1000;
const Whole = (value, low, high) => Number.isInteger(value) && value >= low && value <= high;

// 形が正しければ { rule, grade, view }、正しくなければ null。
function CleanDecision(raw) {
  const { rule, grade, at = null, crop = null } = raw || {};
  if (!Whole(rule, 1, MAX_RULE) || !Whole(grade, 0, 1) || at !== null && !Whole(at, 0, MAX_AT)) return null;
  if (crop !== null && (at === null || !Array.isArray(crop) || crop.length !== 4 || !crop.every(value => Whole(value, 0, UNIT)) || !crop[2] || !crop[3] || crop[0] + crop[2] > UNIT || crop[1] + crop[3] > UNIT)) return null;
  return { rule, grade, view: { at, crop: crop && [...crop] } };
}
// 場面（秒・割合）と、共有する形（整数）の変換。
function SceneView(seconds, crop = null) {
  const from = crop && crop.slice(0, 2).map(value => Math.min(UNIT - 1, Math.max(0, Math.round(value * UNIT))));
  return { at: Math.round(seconds * 1000), crop: crop && [...from, ...crop.slice(2).map((value, i) => Math.min(UNIT - from[i], Math.max(1, Math.round(value * UNIT))))] };
}
const COVER_VIEW = Object.freeze({ at: null, crop: null });
const ViewScene = view => ({ seconds: view.at / 1000, crop: view.crop && view.crop.map(value => value / UNIT) });
const SameView = (a, b) => !!a && !!b && (a.at ?? null) === (b.at ?? null) && String(a.crop || '') === String(b.crop || '');
// a が b より優先されるか。同じなら false（先に届いたほうを残す）。
const Stronger = (a, b) => !!a && (!b || a.rule > b.rule || a.rule === b.rule && a.grade > b.grade);

// 届いた決定を、この端末の曲に使うか。own：この端末で決めた結果 { rule, grade, view, wait, declined }（なければ null）。rule：この端末の規則の版。hasVideo：動画を保存しているか。
// wait：公開されているサムネイルを、まだ確かめられていない。declined：この端末では使えないと分かった決定の view（配信が終わった動画など）。
function Adopts(shared, own, { rule, hasVideo }) {
  return !!shared && shared.rule >= rule && (shared.grade === 1 || !hasVideo) && !Stronger(own, shared) && !SameView(shared.view, own?.declined);
}
// まだ反映していないか。場面が同じでも、この端末の結果が古い規則のもの・動画を調べていないもの・表紙を確かめていないものなら、調べ直さずに届いた決定で決め終える。
const Pending = (shared, own, device) => Adopts(shared, own, device) && (!SameView(shared.view, own?.view) || own.rule < device.rule || own.grade < shared.grade || own.wait === true);

module.exports = { MAX_RULE, MAX_AT, COVER_VIEW, CleanDecision, SceneView, ViewScene, SameView, Stronger, Adopts, Pending };
