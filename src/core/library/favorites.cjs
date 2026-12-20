'use strict';
// お気に入り（v0.7.4〜）：お気に入りの曲は、シャッフル再生で、少しだけ選ばれやすくする（共通の shuffle-weight.cjs）。
// ・単位＝曲のメディアのキー（再生回数と同じ。同じ動画・パートは、どのリストにあっても共通）。
// ・ローカルの曲（local:...）はこの端末内のみ、Bilibiliの曲（bili:... / bili-av:...）は同期する（v0.7.5）。規則は favorites-core.cjs（共通JS）。
const { ReadJsonProtected, WriteJsonAtomic } = require('../storage/json-file.cjs');
const { CanonicalMediaKey } = require('./library-identity.cjs');
const FavCore = require('./favorites-core.cjs');

const { ValidKey, MAX_KEYS } = FavCore;
const ValidFavoriteDoc = raw => !!raw && typeof raw === 'object' && !Array.isArray(raw) && raw.version === 1 && (Array.isArray(raw.keys) || (!!raw.states && typeof raw.states === 'object' && !Array.isArray(raw.states)));

class FavoriteStore {
  constructor(file, options = {}) {
    this.file = file;
    this.now = options.now || (() => Date.now());
    this.onChange = null;
    this.dirty = new Set(); this.inFlight = new Set(); this.touched = new Set(); this.pushedOnce = false;
    const { doc, migrated } = FavCore.Clean(ReadJsonProtected(file, ValidFavoriteDoc));
    this.doc = doc;
    this.keys = new Set(doc.keys);
    this.migrated = migrated;
  }
  Has(key) { return this.keys.has(key); }
  List() { return [...this.keys]; }
  Save() { return WriteJsonAtomic(this.file, this.doc, { backup: true }); }
  Set(key, value) {
    return this.SetMany([key], value).fav;
  }
  // keys の全要素を検証し、まとめて 1 回だけ原子保存する。途中で失敗した場合は直前の状態へ戻す。
  SetMany(keys, value) {
    if (!Array.isArray(keys)) throw new Error('曲を選んでください。');
    const fav = value === true;
    if (!keys.length) return { fav, changed: 0 };
    const prevStates = Object.assign(Object.create(null), this.doc.states), prevKeys = [...this.doc.keys];
    const protectedKeys = new Set([...this.dirty, ...this.inFlight, ...this.touched]);
    const now = this.now();
    let changed = [];
    try {
      const result = FavCore.SetMany(this.doc, keys, fav, now, protectedKeys);
      changed = result.items;
    } catch (error) {
      this.doc.states = prevStates; this.doc.keys = prevKeys; this.keys = new Set(prevKeys);
      throw error;
    }
    if (!changed.length) return { fav, changed: 0 };
    if (!this.Save()) {
      this.doc.states = prevStates; this.doc.keys = prevKeys; this.keys = new Set(prevKeys);
      throw new Error('お気に入りを保存できませんでした。');
    }
    this.keys = new Set(this.doc.keys);
    let syncable = false;
    for (const item of changed) {
      if (!item.syncable) continue;
      syncable = true;
      this.dirty.add(item.key);
      if (this.inFlight.has(item.key)) this.touched.add(item.key);
    }
    this.onChange?.({ key: changed[0].key, keys: changed.map(i => i.key), value: fav, syncable });
    return { fav, changed: changed.length };
  }
  SyncRead(deviceId) {
    const rows = FavCore.SyncRows(this.doc, this.pushedOnce ? this.dirty : null);
    this.inFlight = new Set(rows.map(row => row.key)); this.touched = new Set();
    return { deviceId, cursor: this.doc.syncCursor || 0, rows };
  }
  SyncApply({ rows = [], cursor = 0 } = {}) {
    const prevStates = Object.assign(Object.create(null), this.doc.states), prevKeys = [...this.doc.keys], prevCursor = this.doc.syncCursor || 0;
    const protectedKeys = new Set([...this.dirty, ...this.inFlight, ...this.touched]);
    const { changed, moved } = FavCore.Merge(this.doc, rows, cursor, this.now(), protectedKeys);
    if (changed || moved || this.migrated) {
      if (!this.Save()) {
        this.doc.states = prevStates; this.doc.keys = prevKeys; this.doc.syncCursor = prevCursor;
        this.keys = new Set(prevKeys);
        throw new Error('お気に入りを保存できませんでした。');
      }
      this.keys = new Set(this.doc.keys);
      this.migrated = false;
    }
    return changed;
  }
  MigrateAliases(aliases) {
    const prevStates = Object.assign(Object.create(null), this.doc.states), prevKeys = [...this.doc.keys];
    const protectedKeys = new Set([...this.dirty, ...this.inFlight, ...this.touched]);
    const res = FavCore.MigrateAliases(this.doc, CanonicalMediaKey(aliases), protectedKeys);
    if (!res.changed) return false;
    if (!this.Save()) {
      this.doc.states = prevStates; this.doc.keys = prevKeys; this.keys = new Set(prevKeys);
      return false;
    }
    this.keys = new Set(this.doc.keys);
    let syncable = false;
    for (const key of res.migratedKeys) {
      if (!FavCore.IsSyncKey(key)) continue;
      syncable = true;
      this.dirty.add(key);
      if (this.inFlight.has(key)) this.touched.add(key);
    }
    if (res.migratedKeys.length) this.onChange?.({ key: res.migratedKeys[0], keys: res.migratedKeys, syncable });
    return true;
  }
  SyncPushed() {
    for (const key of this.inFlight) if (!this.touched.has(key)) this.dirty.delete(key);
    this.inFlight = new Set(); this.touched = new Set(); this.pushedOnce = true;
    if (this.migrated && this.Save()) this.migrated = false;
  }
  ResetSync() {
    const prevCursor = this.doc.syncCursor, prevPushed = this.pushedOnce;
    const prevDirty = new Set(this.dirty), prevInFlight = new Set(this.inFlight), prevTouched = new Set(this.touched);
    this.doc.syncCursor = 0; this.pushedOnce = false;
    this.dirty.clear(); this.inFlight.clear(); this.touched.clear();
    if (!this.Save()) {
      this.doc.syncCursor = prevCursor; this.pushedOnce = prevPushed;
      this.dirty = prevDirty; this.inFlight = prevInFlight; this.touched = prevTouched;
      throw new Error('お気に入りの同期状態をリセットできませんでした。');
    }
  }
}

module.exports = { FavoriteStore, ValidKey, MAX_KEYS };
