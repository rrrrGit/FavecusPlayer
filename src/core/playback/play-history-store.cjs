'use strict';
// 再生履歴のファイル保存（PC版。規則は play-history.cjs＝共通JS）。原子的に書く。ローカル曲は端末内のみ、Bilibili曲・削除時刻は同期する（v0.7.5）。
const { ReadJsonProtected, WriteJsonAtomic } = require('../storage/json-file.cjs');
const { CanonicalMediaKey } = require('../library/library-identity.cjs');
const History = require('./play-history.cjs');

const ValidHistoryDoc = raw => !!raw && typeof raw === 'object' && !Array.isArray(raw) && (raw.version === 1 || Array.isArray(raw.items));

class HistoryStore {
  constructor(file, options = {}) {
    this.file = file;
    this.now = options.now || (() => Date.now());
    this.onChange = null;
    this.dirty = new Set(); this.dirtyCleared = false;
    this.inFlight = new Set(); this.inFlightCleared = false;
    this.touched = new Set(); this.touchedCleared = false;
    this.pushedOnce = false;
    this.state = History.OpenState(ReadJsonProtected(file, ValidHistoryDoc));
  }
  Save() { return WriteJsonAtomic(this.file, this.state, { backup: true }); }
  get items() { return this.state.items; }
  Add(key, atMs, skipped = false) {
    const prev = this.state, res = History.AddState(this.state, key, atMs, skipped);
    this.state = res.state;
    if (!this.Save()) { this.state = prev; throw new Error('再生履歴を保存できませんでした。'); }
    if (res.syncable) { this.dirty.add(key); if (this.inFlight.has(key)) this.touched.add(key); }
    this.onChange?.({ key, syncable: res.syncable });
  }
  Keys(limit) { return History.RecentKeys(this.state.items, limit); }
  Clear() {
    const prev = this.state;
    this.state = History.ClearState(this.state, this.now());
    if (!this.Save()) { this.state = prev; throw new Error('再生履歴を保存できませんでした。'); }
    this.dirty.clear(); this.touched.clear();
    this.dirtyCleared = true; if (this.inFlightCleared) this.touchedCleared = true;
    this.onChange?.({ cleared: true });
  }
  SyncRead(deviceId) {
    const rows = History.SyncRows(this.state, this.pushedOnce ? this.dirty : null);
    const skipRows = History.SyncRows(this.state, this.pushedOnce && !this.retrySkips ? this.dirty : null, true);
    this.inFlight = new Set(rows.concat(skipRows).map(row => row.key)); this.touched = new Set();
    this.inFlightCleared = this.dirtyCleared; this.touchedCleared = false;
    return { deviceId, skipRows, skipCursor: this.state.skipCursor, cursor: this.state.syncCursor || 0, clearedAt: this.state.clearedAt || 0, rows };
  }
  SyncApply(value = {}) {
    this.retrySkips = value.retrySkips === true;
    const prev = this.state, res = History.MergeState(this.state, value, this.now());
    if (res.changed || res.moved) {
      this.state = res.state;
      if (!this.Save()) { this.state = prev; throw new Error('再生履歴を保存できませんでした。'); }
    }
    return res.changed ? 1 : 0;
  }
  MigrateAliases(aliases) {
    const prev = this.state, res = History.MigrateAliases(this.state, CanonicalMediaKey(aliases));
    if (!res.changed) return false;
    this.state = res.state;
    if (!this.Save()) { this.state = prev; return false; }
    let syncable = false;
    for (const key of res.migratedKeys) {
      if (!History.IsSyncKey(key)) continue;
      syncable = true;
      this.dirty.add(key);
      if (this.inFlight.has(key)) this.touched.add(key);
    }
    if (res.migratedKeys.length) this.onChange?.({ key: res.migratedKeys[0], syncable });
    return true;
  }
  SyncPushed() {
    for (const key of this.inFlight) if (!this.touched.has(key)) this.dirty.delete(key);
    if (this.inFlightCleared && !this.touchedCleared) this.dirtyCleared = false;
    this.inFlight = new Set(); this.touched = new Set();
    this.inFlightCleared = false; this.touchedCleared = false; this.pushedOnce = true;
  }
  ResetSync() {
    const prev = this.state;
    this.state = { ...this.state, syncCursor: 0, skipCursor: 0 };
    if (!this.Save()) { this.state = prev; throw new Error('再生履歴の同期状態を初期化できませんでした。'); }
    this.dirty.clear(); this.dirtyCleared = false;
    this.inFlight.clear(); this.inFlightCleared = false;
    this.touched.clear(); this.touchedCleared = false;
    this.pushedOnce = false; this.retrySkips = false;
  }
}

module.exports = { HistoryStore };
