'use strict';
// 端末間で共有するサムネイルの決定の、Windows版での保存（userData/shared-covers.json）と、送る行の組み立て。規則は shared-cover.cjs。
// ・ファイルに残すのは、受け取った決定と、どこまで受け取ったか（cursor）だけ。この端末の決定は、保存一覧の thumbnailPick にある。
// ・ファイルが壊れた・消えたときは、最初から受け取り直す（画像と保存一覧には影響しない）。
const { ReadJsonProtected, WriteJsonAtomic } = require('../storage/json-file.cjs');
const { LibrarySyncKeyForms } = require('../library/library-identity.cjs');
const { IsSyncKey } = require('../library/favorites-core.cjs');
const { THUMBNAIL_RULE } = require('./thumbnail-rule.cjs');
const { CleanDecision, Stronger, Pending } = require('./shared-cover.cjs');

const NO_ALIASES = [];
const Valid = raw => raw?.version === 1 && Number.isSafeInteger(raw.cursor) && raw.cursor >= 0 && !!raw.items && typeof raw.items === 'object' && !Array.isArray(raw.items);
// 保存一覧の記録から、この端末の決定を読む（まだ決めていなければ null）。
const OwnDecision = ({ thumbnailPick: pick }) => pick ? { rule: pick.rule, grade: pick.scanned ? 1 : 0, view: pick.view, wait: pick.wait === true, declined: pick.declined } : null;

class SharedCoverStore {
  // records()：保存一覧の記録。songs()：ライブラリの曲（{ url }）。aliases()：確認済みのav/BVの対応。
  constructor(file, { records = () => [], songs = () => [], aliases = () => NO_ALIASES } = {}) {
    Object.assign(this, { file, records, songs, aliases }); this.known = null; this.forms = new Map();
    const raw = ReadJsonProtected(file, Valid);
    this.cursor = raw?.cursor || 0; this.items = new Map();
    for (const [key, value] of Object.entries(raw?.items || {})) { const clean = IsSyncKey(key) && CleanDecision({ ...value, ...value?.view }); if (clean) this.items.set(key, clean); }
  }
  Save() { if (!WriteJsonAtomic(this.file, { version: 1, cursor: this.cursor, items: Object.fromEntries(this.items) }, { backup: true })) throw new Error('サムネイルの同期の記録を保存できませんでした。'); }
  // 同じ動画を指すキー（先頭が正規の形）。
  Keys(url) {
    const aliases = this.aliases() || NO_ALIASES;
    if (this.known !== aliases) { this.known = aliases; this.forms.clear(); this.formsOf = LibrarySyncKeyForms(aliases); }
    if (!this.forms.has(url)) { let keys = []; try { keys = this.formsOf({ type: 'bilibili', url }); } catch { /* 解釈できないURLは共有しない */ } this.forms.set(url, keys); }
    return this.forms.get(url);
  }
  // 受け取った決定（なければ null）。
  Get(url) { let best = null; for (const key of this.Keys(url)) { const item = this.items.get(key); if (item && Stronger(item, best)) best = item; } return best; }
  // まだこの曲に反映していない決定（なければ null）。
  For(record) { const shared = this.Get(record.url); return Pending(shared, OwnDecision(record), { rule: THUMBNAIL_RULE, hasVideo: record.kind === 'video' }) ? shared : null; }
  SyncRead(deviceId) { return { deviceId, cursor: this.cursor }; }
  // 戻り値：受け取った決定の数。保存できなければ、受け取る前に戻す（次の同期でもう一度受け取る）。
  SyncApply({ rows = [], cursor = 0 }) {
    const before = { items: this.items, cursor: this.cursor }; this.items = new Map(before.items);
    for (const row of rows) { const clean = IsSyncKey(row?.key) && CleanDecision({ ...row, ...row.view }); if (clean) this.items.set(row.key, clean); }
    this.cursor = Math.max(this.cursor, cursor);
    try { this.Save(); } catch (error) { Object.assign(this, before); throw error; }
    return rows.length;
  }
  // 送る行：この端末で決め終えていて、サーバーの決定より優先されるもの。
  // 公開されているサムネイルをまだ確かめられていない曲（wait）と、今の画像がどの場面か分からない曲は送らない。
  // 題名も人物も見つからず、動画の中も調べ終えていない表紙も送らない（ほかの端末が、配信を調べて選んだ場面を置き換えてしまうため）。
  SyncRows() {
    const records = [...this.records()], parts = new Map(), best = new Map(), Split = key => key.split(/:(?=p\d+$)/);
    for (const { url } of [...records, ...this.songs()]) { // 保存していないパートも数える
      const [video, part] = Split(url && this.Keys(url)[0] || ''); if (part) parts.set(video, (parts.get(video) || new Set()).add(part));
    }
    for (const record of records) {
      const { thumbnailPick: pick } = record, [key] = this.Keys(record.url);
      if (!key || !pick?.view || pick.wait || pick.rule !== THUMBNAIL_RULE || pick.view.at === null && !pick.scanned && !pick.found) continue;
      const decision = CleanDecision({ ...OwnDecision(record), ...pick.view }), [video, part] = Split(key);
      if (!decision || decision.view.at === null && (part !== 'p1' || parts.get(video).size > 1)) continue; // 複数パートの動画の表紙は全パート共通で、曲を見分けられない
      if (Stronger(decision, this.Get(record.url)) && Stronger(decision, best.get(key))) best.set(key, decision);
    }
    return [...best].map(([key, decision]) => ({ key, ...decision }));
  }
  ResetSync() { this.items = new Map(); this.cursor = 0; this.Save(); }
}
// 決め終えた曲を、まとめて送る。1曲ごとに同期すると、通信と保存の回数が増えすぎるため。
class CoverBatch {
  constructor(send, { limit = 50, wait = 600000 } = {}) { Object.assign(this, { send, limit, wait }); this.count = 0; this.timer = null; }
  Add() {
    if (++this.count >= this.limit) { this.Flush(); return; }
    if (!this.timer) { this.timer = setTimeout(() => this.Flush(), this.wait); this.timer.unref?.(); }
  }
  Flush() { clearTimeout(this.timer); this.timer = null; if (this.count) { this.count = 0; this.send(); } }
  Dispose() { clearTimeout(this.timer); this.timer = null; this.count = 0; }
}
module.exports = { SharedCoverStore, CoverBatch, OwnDecision };
