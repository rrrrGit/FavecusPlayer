'use strict';
// 最近削除の保管ファイル（PC版。端末内だけ・同期しない）。保管の中身・復元の規則は、共通の trash.cjs。
// 壊れた項目は、使わない（読めない項目だけ捨てる）。保存は、一時ファイルへ書いて置き換える。保存できなくても、編集・再生は妨げない。
const { ReadJsonProtected, WriteJsonAtomic } = require('../storage/json-file.cjs');
const Trash = require('./trash.cjs');

const ValidTrashDoc = raw => !!raw && typeof raw === 'object' && raw.version === 1 && Array.isArray(raw.items);

class TrashStore {
  constructor(file, now = () => new Date().toISOString()) {
    this.file = file; this.now = now; this.items = []; this.pruned = false;
    const data = ReadJsonProtected(file, ValidTrashDoc);
    if (data?.version === 1 && Array.isArray(data.items)) {
      this.items = Trash.Prune(data.items.filter(Trash.ValidItem), this.now());
      if (this.items.length < data.items.length) {
        this.pruned = true;
        this.Save();
      }
    }
  }
  Save() { return WriteJsonAtomic(this.file, { version: 1, items: this.items }, { backup: true }); }
  // 削除の保存に成功したあとに呼ぶ（1件または配列）。形が正しくないものは、入れない。まとめて外した曲も、保存は1回だけ。
  Add(input) {
    const added = [input].flat().filter(Trash.ValidItem);
    if (!added.length) return false;
    const prev = this.items, ids = new Set(added.map(item => item.id));
    this.items = Trash.Prune([...added, ...this.items.filter(x => !ids.has(x.id))], this.now());
    if (!this.Save()) { this.items = prev; return false; }
    return true;
  }
  // 期限切れで保管から外れたことがあるか（外れたら、保存済みメディアの整理を、呼び出し側が行う）。
  TakePruned() { const value = this.pruned; this.pruned = false; return value; }
  List() {
    const before = this.items.length;
    this.items = Trash.Prune(this.items, this.now());
    if (this.items.length < before) {
      this.pruned = true;
      this.Save();
    }
    return this.items.map(item => Trash.Summary(item, this.now()));
  }
  Get(id) { return this.items.find(item => item.id === id) || null; }
  Remove(input) {
    const ids = new Set([input].flat()), prev = this.items, next = prev.filter(item => !ids.has(item.id));
    if (next.length === prev.length) return true;
    this.items = next;
    if (!this.Save()) { this.items = prev; return false; }
    return true;
  }
  Clear() {
    const prev = this.items;
    this.items = [];
    if (!this.Save()) { this.items = prev; return false; }
    return true;
  }
  // 保管中の曲（保存済みメディアを、保管が終わるまで残すため、参照として数える）。
  Entries() { return this.items.flatMap(item => (item.kind === 'entry' ? [item.entry] : [item, ...(item.subtree || [])].flatMap(part => part.playlist.entries))); }
}

module.exports = { TrashStore };
