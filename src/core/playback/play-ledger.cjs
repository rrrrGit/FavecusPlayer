'use strict';
// 再生回数の台帳（Windows版・iPhone版で共通。端末APIなし）。
// 回数は「端末 × 世代 × 月 × 曲のキー」ごとの加算カウンタ（行）で持つ。1つの行を書くのは、その端末だけ（単独の書き手）なので、
// 端末間のマージは「行ごとに大きい方を残す」だけで、二重に数えず、順序・重複に依存せず収束する（G-Counter）。曲の回数は、現在の世代の行の合計。
// 月ごとに分けるのは、のちの「月間の再生回数ランキング」などにも使えるようにするため（今回の範囲では使わない）。
// リセット：世代を1つ上げる（大きい世代が勝つ）。古い世代の行は消さない（履歴を残す）。同時に複数の端末がリセットしても、同じ世代へ収束する。
// 曲のキー：Bilibiliは同期用メディアキー（bili:<BV>:p<パート>、共通の LibrarySyncKey）。ローカルの曲は「local:<ファイル名>」でこの端末だけ（同期しない）。
const TZ_OFFSET_MS = 9 * 3600 * 1000; // 月の区切りは日本標準時（端末の設定に依存させない）
const LEGACY = 'legacy';              // 旧形式（play-counts.json）から引き継いだ回数の月（月間の集計には含めない）
const MAX_ROWS = 200000, MAX_COUNT = Number.MAX_SAFE_INTEGER;
const DEVICE = /^[A-Za-z0-9_-]{1,64}$/;
const MONTH = /^(?:\d{4}-(?:0[1-9]|1[0-2])|legacy)$/;
const KEY = /^(?:bili:BV[A-Za-z0-9]{10}:p[1-9]\d{0,5}|bili-av:[1-9]\d{0,17}:p[1-9]\d{0,5}|local:[A-Za-z0-9._-]{1,200})$/;
const IsSyncKey = key => typeof key === 'string' && key.startsWith('bili');

const MonthOf = ms => new Date(Math.floor(Number.isFinite(ms) ? ms : Date.now()) + TZ_OFFSET_MS).toISOString().slice(0, 7);
const RowId = (device, epoch, month, key) => `${device}|${epoch}|${month}|${key}`;
function ParseRowId(id) {
  const parts = String(id).split('|');
  if (parts.length !== 4) return null;
  const [device, epochText, month, key] = parts, epoch = Number(epochText);
  if (!DEVICE.test(device) || !Number.isSafeInteger(epoch) || epoch < 0 || String(epoch) !== epochText || !MONTH.test(month) || !KEY.test(key)) return null;
  return { device, epoch, month, key };
}
const NewLedger = deviceId => {
  if (!DEVICE.test(String(deviceId))) throw new Error('端末の識別子が正しくありません。');
  return { version: 1, deviceId, epoch: 0, legacyImported: false, syncCursor: 0, rows: {} };
};
// 保存ファイル・外部から読んだ台帳の検証（不正な行は捨てる。捨てた件数は dropped）。
function Clean(raw) {
  if (!raw || typeof raw !== 'object' || raw.version !== 1 || !DEVICE.test(String(raw.deviceId)) || !Number.isSafeInteger(raw.epoch) || raw.epoch < 0 || !raw.rows || typeof raw.rows !== 'object' || Array.isArray(raw.rows)) throw new Error('再生回数の形式が正しくありません。');
  const ledger = { version: 1, deviceId: raw.deviceId, epoch: raw.epoch, legacyImported: raw.legacyImported === true, syncCursor: Number.isSafeInteger(raw.syncCursor) && raw.syncCursor >= 0 ? raw.syncCursor : 0, rows: {} };
  let dropped = 0, rowCount = 0;
  for (const [id, n] of Object.entries(raw.rows)) {
    const parsed = ParseRowId(id);
    if (!parsed || !Number.isSafeInteger(n) || n < 1 || rowCount >= MAX_ROWS) { dropped++; continue; }
    ledger.rows[id] = n;
    rowCount++;
  }
  return { ledger, dropped };
}
// 曲の合計（現在の世代の行だけ）。Map<key, count>。canonical があれば別名キー（av→BV）を合算する。
function Totals(ledger, canonical = null) {
  const totals = new Map();
  for (const [id, n] of Object.entries(ledger.rows)) {
    const row = ParseRowId(id);
    if (row && row.epoch === ledger.epoch) {
      const key = typeof canonical === 'function' ? canonical(row.key) : row.key;
      totals.set(key, Math.min(MAX_COUNT, (totals.get(key) || 0) + n));
    }
  }
  return totals;
}
const Count = (ledger, key, canonical = null) => Totals(ledger, canonical).get(typeof canonical === 'function' ? canonical(key) : key) || 0;
// 再生の統計（v0.7.4）。現在の世代の行だけを使い、すべての端末ぶん（同期で受け取った行を含む）を合計する。
// 返すもの：{ total＝合計回数, months＝最近 months か月の、月ごとの回数（古い順。0の月も含む）, top＝回数の多い曲（全期間）, thisMonthTop＝今月に聴いた回数の多い曲 }。
function Stats(ledger, { topLimit = 20, months = 12, nowMs = Date.now(), canonical = null } = {}) {
  const perMonth = new Map(), perKey = new Map(), thisMonth = new Map(), current = MonthOf(nowMs);
  let total = 0;
  for (const [id, n] of Object.entries(ledger.rows)) {
    const row = ParseRowId(id);
    if (!row || row.epoch !== ledger.epoch || !(n > 0)) continue;
    const key = typeof canonical === 'function' ? canonical(row.key) : row.key;
    total += n; perKey.set(key, (perKey.get(key) || 0) + n);
    if (row.month !== LEGACY) perMonth.set(row.month, (perMonth.get(row.month) || 0) + n);
    if (row.month === current) thisMonth.set(key, (thisMonth.get(key) || 0) + n);
  }
  const span = Math.max(1, Math.min(60, Math.floor(months) || 12)), series = [];
  const [year, month] = current.split('-').map(Number);
  for (let back = span - 1; back >= 0; back--) {
    const index = year * 12 + (month - 1) - back, label = `${Math.floor(index / 12)}-${String(((index % 12) + 12) % 12 + 1).padStart(2, '0')}`;
    series.push({ month: label, plays: perMonth.get(label) || 0 });
  }
  const rank = map => [...map.entries()].sort((a, b) => b[1] - a[1] || (a[0] < b[0] ? -1 : 1)).slice(0, Math.max(0, topLimit)).map(([key, count]) => ({ key, count }));
  return { total, months: series, top: rank(perKey), thisMonthTop: rank(thisMonth) };
}
function Increment(ledger, key, nowMs, month = null) {
  if (!KEY.test(key)) throw new Error('曲のキーが正しくありません。');
  const resolvedMonth = month || MonthOf(nowMs);
  const id = RowId(ledger.deviceId, ledger.epoch, resolvedMonth, key);
  ledger.rows[id] = Math.min(MAX_COUNT, (ledger.rows[id] || 0) + 1);
  return { id, device: ledger.deviceId, epoch: ledger.epoch, month: resolvedMonth, key, n: ledger.rows[id] };
}
// リンク切れURL差し替え時：旧キーの現在世代合計再生回数を、G-Counterの単調増加を保ったまま新キーの当月行へ引き継ぐ。
function TransferKey(ledger, fromKey, toKey, nowMs, canonical = null) {
  if (!KEY.test(fromKey) || !KEY.test(toKey) || fromKey === toKey) return null;
  const normFrom = typeof canonical === 'function' ? canonical(fromKey) : fromKey;
  const normTo = typeof canonical === 'function' ? canonical(toKey) : toKey;
  if (normFrom === normTo) return null;
  const fromCount = Count(ledger, fromKey, canonical);
  if (!(fromCount > 0)) return null;
  const resolvedMonth = MonthOf(nowMs);
  const id = RowId(ledger.deviceId, ledger.epoch, resolvedMonth, toKey);
  ledger.rows[id] = Math.min(MAX_COUNT, (ledger.rows[id] || 0) + fromCount);
  return { id, device: ledger.deviceId, epoch: ledger.epoch, month: resolvedMonth, key: toKey, n: ledger.rows[id], transferred: fromCount };
}
// 他の端末から受け取った行を取り込む（行ごとに大きい方）。不正な行は無視する。戻り値：変わった行の数。
function MergeRows(ledger, rows) {
  let changed = 0, rowCount = Object.keys(ledger.rows).length;
  for (const row of rows || []) {
    if (!row || !Number.isSafeInteger(row.n) || row.n < 1) continue;
    if (typeof row.device !== 'string' || !DEVICE.test(row.device) || !Number.isSafeInteger(row.epoch) || row.epoch < 0 || typeof row.month !== 'string' || !MONTH.test(row.month) || typeof row.key !== 'string' || !KEY.test(row.key)) continue;
    const id = RowId(row.device, row.epoch, row.month, row.key);
    const exists = Object.hasOwn(ledger.rows, id);
    if (!exists && rowCount >= MAX_ROWS) continue;
    if ((ledger.rows[id] || 0) < row.n) {
      if (!exists) rowCount++;
      ledger.rows[id] = row.n;
      changed++;
    }
  }
  return changed;
}
// 世代：大きい方が勝つ。受け取った世代が大きければ、この端末もそこへ移る（古い世代の行は、そのまま残す）。
function MergeEpoch(ledger, epoch) {
  if (!Number.isSafeInteger(epoch) || epoch <= ledger.epoch) return false;
  ledger.epoch = epoch;
  return true;
}
// リセット：世代を1つ上げる。戻り値：新しい世代（同期へ送る）。
function Reset(ledger) { ledger.epoch += 1; return ledger.epoch; }
// 旧形式（曲のキー → 回数）の合計を、この端末の「legacy」の月へ1回だけ引き継ぐ。keyOf：旧形式のキー → 新しいキー（変換できなければnull＝引き継がない）。
function ImportLegacy(ledger, counts, keyOf) {
  if (ledger.legacyImported) return { imported: 0, skipped: 0 };
  let imported = 0, skipped = 0;
  for (const [oldKey, n] of Object.entries(counts || {})) {
    const key = keyOf(oldKey);
    if (!key || !KEY.test(key) || !Number.isSafeInteger(n) || n < 1) { skipped++; continue; }
    const id = RowId(ledger.deviceId, ledger.epoch, LEGACY, key);
    ledger.rows[id] = Math.min(MAX_COUNT, (ledger.rows[id] || 0) + n);
    imported++;
  }
  ledger.legacyImported = true;
  return { imported, skipped };
}
// 同期へ送る行（自端末の Bilibili 曲の行だけ。他端末行の再送信やローカル曲の送信はしない）。
function SyncRows(ledger) {
  const out = [], prefix = `${ledger.deviceId}|`;
  for (const [id, n] of Object.entries(ledger.rows)) {
    if (!id.startsWith(prefix)) continue;
    const row = ParseRowId(id);
    if (row && row.device === ledger.deviceId && IsSyncKey(row.key)) out.push({ ...row, n });
  }
  return out;
}

// 再生を数える規則（実再生3秒で1回。シークで飛ばした時間・停止・読み込み失敗は含めない。短い曲は80%以上を実再生して終わったとき）。
// 位置の増分を時計の経過と照合する。端末APIなし：現在時刻は呼び出し側が渡す（ミリ秒）。
class PlayTracker {
  constructor() { this.active = null; }
  Begin(key, nowMs) { this.active = { key: key || '', played: 0, position: null, at: nowMs, counted: false, playing: false }; }
  Stop() { if (this.active) this.active.counted = true; }
  // media：{ position, duration, paused, ended, playbackRate }。数え終えた（1回数える）とき、曲のキーを返す。まだなら null。
  Observe(media, nowMs) {
    const a = this.active;
    if (!a || a.counted || !a.key || !media || !Number.isFinite(media.position) || media.position < 0) return null;
    const elapsed = Math.max(0, (nowMs - a.at) / 1000), delta = media.position - (a.position ?? media.position);
    if ((!media.paused || media.ended) && a.playing && delta > 0 && delta <= elapsed * Math.max(1, media.playbackRate || 1) + 0.75) a.played += Math.min(delta, elapsed);
    a.position = media.position; a.at = nowMs; a.playing = !media.paused;
    if (a.played >= 3 || (media.ended && media.duration > 0 && a.played > 0 && a.played >= Math.min(3, media.duration * 0.8))) { a.counted = true; return a.key; }
    return null;
  }
}
module.exports = { TZ_OFFSET_MS, LEGACY, DEVICE, KEY, IsSyncKey, MonthOf, RowId, ParseRowId, NewLedger, Clean, Totals, Count, Stats, Increment, TransferKey, MergeRows, MergeEpoch, Reset, ImportLegacy, SyncRows, PlayTracker };
