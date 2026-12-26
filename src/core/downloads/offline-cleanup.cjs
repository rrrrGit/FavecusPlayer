'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { LibraryMediaKey } = require('../library/library-identity.cjs');
function ReferenceKeys(data) {
  if (data?.version !== 3 || ![undefined, 1, 2].includes(data.identityVersion) || !Array.isArray(data.playlists) || !data.playlists.length) return null;
  const keyOf = LibraryMediaKey(data.videoAliases), keys = new Set();
  for (const p of data.playlists) {
    if (!Array.isArray(p.entries)) throw new Error('参照元の一覧が正しくありません。');
    for (const entry of p.entries) {
      if (!['bilibili', 'local'].includes(entry?.type)) throw new Error('参照元の種類が正しくありません。');
      if (entry.type === 'bilibili') keys.add(keyOf(entry));
    }
  }
  return { keyOf, keys };
}
function Referenced(record, references) {
  return references && [record.url, ...(record.aliases || [])].some(url => references.keys.has(references.keyOf({ type: 'bilibili', url })));
}
function SafeFile(library, name) {
  const file = library.ResolvePath(name); let current = library.directory;
  for (const part of name.split('/')) {
    current = path.join(current, part);
    try { if (fs.lstatSync(current).isSymbolicLink()) throw new Error('整理対象にシンボリックリンクがあります。'); }
    catch (error) { if (error.code !== 'ENOENT') throw error; }
  }
  return file;
}
function Stamp(file) {
  try {
    const stat = fs.lstatSync(file, { bigint: true });
    if (!stat.isFile() || stat.isSymbolicLink()) return { blocked: true };
    return { bytes: Number(stat.size), dev: String(stat.dev), ino: String(stat.ino), modified: String(stat.mtimeNs), changed: String(stat.ctimeNs) };
  } catch (error) { if (error.code === 'ENOENT') return { missing: true }; throw error; }
}
function ValidateCleanup(library, input) {
  if (!Array.isArray(input) || input.length > 40000) throw new Error('削除待ち一覧の形式が正しくありません。');
  for (const item of input) {
    if (!item || !['unused', 'replaced'].includes(item.reason) || !Array.isArray(item.files) || item.files.length < 1 || item.files.length > 2) throw new Error('削除待ち記録が正しくありません。');
    library.ValidateRecord(item.record);
    const names = new Set();
    for (const value of item.files) {
      if (!value || ![item.record.file, item.record.thumbnail?.file].includes(value.file) || names.has(value.file)) throw new Error('削除待ちの参照先が正しくありません。');
      names.add(value.file); library.ResolvePath(value.file);
      if (value.missing === true || value.blocked === true) continue;
      if (!Number.isSafeInteger(value.bytes) || value.bytes <= 0 || !['dev', 'ino', 'modified', 'changed'].every(key => typeof value[key] === 'string' && /^-?\d+$/.test(value[key]))) throw new Error('削除待ちファイルの識別情報が正しくありません。');
    }
  }
  return input;
}
class OfflineCleanup {
  constructor(library, referenceData, listedData = referenceData) { this.library = library; this.referenceData = referenceData; this.listedData = listedData; this.listedOnly = false; this.enabled = typeof referenceData === 'function'; this.leases = new Map(); this.waiting = new Set(); }
  RetireKey(record) { return `${record.token}\n${record.file}\n${record.thumbnail?.file || ''}`; }
  BuildRetireItem(record, reason = 'replaced') {
    const { path: _path, ...saved } = record, files = [];
    for (const [name, bytes] of [[saved.file, saved.bytes], [saved.thumbnail?.file, saved.thumbnail?.bytes]]) if (typeof name === 'string' && !files.some(f => f.file === name)) {
      try {
        const stamp = Stamp(SafeFile(this.library, name));
        files.push({ file: name, ...(!stamp.missing && (stamp.blocked || stamp.bytes !== bytes) ? { blocked: true } : stamp) });
      } catch { this.library.ResolvePath(name); files.push({ file: name, blocked: true }); }
    }
    return { reason, record: saved, files };
  }
  Retire(pending, record, reason = 'replaced') {
    if (pending.some(p => p.record.token === record.token && p.record.file === record.file && p.record.thumbnail?.file === record.thumbnail?.file)) return pending;
    const next = [...pending, this.BuildRetireItem(record, reason)]; ValidateCleanup(this.library, next); return next;
  }
  Pin(record) {
    const paths = [record.file, record.thumbnail?.file].filter(Boolean).map(name => this.library.ResolvePath(name));
    for (const file of paths) this.leases.set(file, (this.leases.get(file) || 0) + 1);
    let released = false;
    return () => { if (released) return; released = true; for (const file of paths) { const count = this.leases.get(file) - 1; if (count) this.leases.set(file, count); else this.leases.delete(file); } this.Request(); };
  }
  // 自動の整理は「最近削除」の曲も参照中として残す（referenceData）。手動の整理は、いまリストにある曲だけを参照中とする（listedData）。
  References(listed = this.listedOnly) {
    if (listed) {
      const data = this.listedData();
      if (data !== this.listedSnapshot) { this.listedSnapshot = data; this.listed = ReferenceKeys(data); }
      return this.listed || null;
    }
    const data = this.referenceData();
    if (data !== this.referenceSnapshot) { this.referenceSnapshot = data; this.references = ReferenceKeys(data); }
    return this.references || null;
  }
  // どのリストの曲からも使われていない保存データ（まだ整理されていない削除待ちを含む）の件数と、実在するファイルの合計容量。
  // 参照元や保存一覧を確認できないときは、理由を付けて投げる（0件と区別する）。
  UnusedSummary() {
    const library = this.library;
    if (!this.enabled || this.disposed || library.indexError) throw new Error('保存データの一覧を確認できないため、整理できません。');
    const references = this.References(true);
    if (!references) throw new Error('曲の一覧を確認できないため、整理できません。');
    const unused = [], used = new Set();
    for (const record of library.records.values()) {
      if (Referenced(record, references)) for (const name of [record.file, record.thumbnail?.file]) used.add(name);
      else unused.push(record);
    }
    const files = new Set(); let count = 0, bytes = 0, held = 0;
    const pending = library.cleanupRecords.filter(item => item.reason === 'replaced' || !Referenced(item.record, references)).map(item => item.record);
    for (const record of [...unused, ...pending]) {
      const names = [record.file, record.thumbnail?.file].filter(name => name && !used.has(name) && !files.has(name));
      let found = false;
      for (const name of names) {
        files.add(name);
        let stat; try { stat = Stamp(SafeFile(library, name)); } catch { continue; }
        if (stat.missing || stat.blocked) continue;
        found = true; bytes += stat.bytes;
      }
      if (found) { count++; if (this.Held(record)) held++; }
    }
    return { count, bytes, held };
  }
  // 自動の整理と同じ処理を、「最近削除」の曲の分も含めて、終わるまで続けて実行する。安全の確認も同じで、使用中・内容が変わったものは残る。
  async OrganizeUnused(confirm) {
    const library = this.library, directory = library.directory;
    const check = () => {
      if (library.controller || library.importing || library.migrationDone || this.running) throw new Error('保存・取り込みの処理が終わってから整理してください。');
      if (library.directory !== directory) throw new Error('保存先が変わりました。もう一度お試しください。');
    };
    check();
    const before = this.UnusedSummary();
    if (!before.count) return { ...before, removed: 0, freed: 0 };
    if (!await confirm(before)) return null;
    check();
    const mark = () => `${library.records.size}:${library.cleanupRecords.length}`;
    this.listedOnly = true; // 続きの処理（Request）も含め、終わるまで同じ基準で判定する
    try {
      for (let continuing = false, previous = ''; ; continuing = true) {
        previous = mark(); this.Flush(continuing);
        await new Promise(resolve => setImmediate(resolve)); // 件数が多くても画面の応答を止めない
        if (this.disposed || library.controller || library.importing || library.migrationDone || library.directory !== directory || mark() === previous) break;
      }
    } finally { this.listedOnly = false; }
    if (this.disposed || library.directory !== directory) throw new Error('整理の途中で保存先が変わりました。もう一度お試しください。');
    const after = this.UnusedSummary();
    return { ...after, removed: Math.max(0, before.count - after.count), freed: Math.max(0, before.bytes - after.bytes) };
  }
  Held(record) { return [record.file, record.thumbnail?.file].filter(Boolean).some(name => this.leases.has(this.library.ResolvePath(name))); }
  Request(continuing = false) {
    if (!this.enabled || this.disposed) return;
    if (!continuing) { this.waiting.clear(); this.retryNeeded = false; }
    if (this.scheduled) return;
    this.scheduled = setImmediate(() => { this.scheduled = null; this.Flush(true); });
  }
  Retry() { if (!this.retry && !this.disposed) { this.retry = setTimeout(() => { this.retry = null; this.Request(); }, 30000); this.retry.unref?.(); } }
  Flush(continuing = false) {
    if (!continuing) { this.waiting.clear(); this.retryNeeded = false; }
    if (this.scheduled) { clearImmediate(this.scheduled); this.scheduled = null; }
    const library = this.library;
    if (!this.enabled || this.disposed || this.running || library.indexError || library.controller || library.importing || library.migrationDone) return;
    const previousRecords = library.records, previousPending = library.cleanupRecords, previousWarning = this.warning;
    this.running = true; let more = false, retry = false;
    try {
      if (fs.existsSync(library.ResolvePath('.layout-migration.json'))) return;
      const references = this.References();
      if (!references) { this.warning = '保存確定済みの参照情報を確認できないため整理を保留しています。'; return; }
      const index = library.ResolvePath('index.json');
      if (library.indexBytes === null ? fs.existsSync(index) : !fs.existsSync(index) || fs.readFileSync(index, 'utf8') !== library.indexBytes) throw new Error('保存一覧の先行変更を検出しました。');
      this.warning = '';
      const records = new Map(library.records), pending = [...library.cleanupRecords], seenPending = new Set(pending.map(p => this.RetireKey(p.record))); let planned = 0;
      for (const record of records.values()) {
        if (pending.length >= 40000) break;
        if (Referenced(record, references) || this.Held(record)) continue;
        const key = this.RetireKey(record);
        if (!seenPending.has(key)) {
          const item = this.BuildRetireItem(record, 'unused');
          ValidateCleanup(this.library, [item]);
          pending.push(item); seenPending.add(key);
        }
        records.delete(record.token);
        if (++planned >= 100) { more = true; break; }
      }
      if (planned) library.CommitRecords(records, { cleanup: pending });
      let pathsFor, used, replacementRecords, replacementReferences, replacements; const completed = new Set();
      // 同じ曲・同じ形式の、使える保存データがほかにあるか。ファイルの確認は、該当する記録だけに行う（全記録を確かめると、曲数に応じて本体の処理が止まる）
      const replaced = (record, kind, keyOf) => (replacements?.get(`${keyOf({ type: 'bilibili', url: record.url })}\n${kind}`) || []).some(token => library.File(token));
      for (const item of library.cleanupRecords.filter(item => !this.waiting.has(item)).slice(0, 100)) {
        const currentReferences = this.References(); if (!currentReferences) break;
        if (this.Held(item.record)) { this.waiting.add(item); continue; }
        const referenced = Referenced(item.record, currentReferences);
        if (referenced && (replacementRecords !== library.records || replacementReferences !== currentReferences)) {
          replacementRecords = library.records; replacementReferences = currentReferences; replacements = new Map();
          for (const record of library.records.values()) for (const url of [record.url, ...(record.aliases || [])]) {
            const key = `${currentReferences.keyOf({ type: 'bilibili', url })}\n${record.kind}`;
            if (replacements.has(key)) replacements.get(key).push(record.token); else replacements.set(key, [record.token]);
          }
        }
        const videoReplacesAudio = item.reason === 'replaced' && item.record.kind === 'audio' && replaced(item.record, 'video', currentReferences.keyOf);
        // 削除待ちに入れた時点で動画・音声がもうなかった記録（消したあとに、表紙だけが残ったもの）は、戻すものがないので片付ける。
        const saved = item.files.find(value => value.file === item.record.file);
        if (referenced && !saved?.missing && !videoReplacesAudio && !replaced(item.record, item.record.kind, currentReferences.keyOf)) {
          const file = SafeFile(library, item.record.file), stat = Stamp(file);
          if (!stat.missing && !stat.blocked && saved && !saved.missing && !saved.blocked && ['bytes', 'dev', 'ino', 'modified', 'changed'].every(key => stat[key] === saved[key])) {
            const restored = new Map(library.records); restored.set(item.record.token, item.record);
            library.CommitRecords(restored, { cleanup: library.cleanupRecords.filter(p => p !== item && !completed.has(p)) }); completed.clear(); continue;
          }
          this.waiting.add(item); continue;
        }
        let complete = true;
        if (pathsFor !== library.records) { pathsFor = library.records; used = new Set([...library.records.values()].flatMap(r => [r.file, r.thumbnail?.file])); }
        for (const value of item.files) {
          if (used.has(value.file)) continue;
          try {
            const file = SafeFile(library, value.file), actual = Stamp(file);
            if (actual.missing) continue;
            if (value.missing || value.blocked || actual.blocked || ['bytes', 'dev', 'ino', 'modified', 'changed'].some(key => actual[key] !== value[key])) { complete = false; this.warning = '内容や所有状態が変わった整理対象は保持しています。'; continue; }
            fs.unlinkSync(file);
            let folder = path.dirname(file);
            while (folder !== library.directory) { try { fs.rmdirSync(folder); } catch { break; } folder = path.dirname(folder); }
          } catch (error) { complete = false; retry ||= ['EBUSY', 'EACCES', 'EPERM'].includes(error.code); this.warning = '使用中または確認できない保存データの整理を保留しています。'; }
        }
        if (complete) completed.add(item); else this.waiting.add(item);
      }
      if (completed.size) library.CommitRecords(library.records, { cleanup: library.cleanupRecords.filter(p => !completed.has(p)) });
      more ||= library.cleanupRecords.some(item => !this.waiting.has(item));
    } catch (error) { this.warning = '保存データの整理を完了できませんでした。元データと既存の削除待ち記録を保持しています。'; more = false; retry = true; }
    finally {
      this.running = false; this.retryNeeded ||= retry; if (more) this.Request(true); else if (this.retryNeeded) this.Retry();
      if (!this.disposed && (previousRecords !== library.records || previousPending !== library.cleanupRecords || previousWarning !== this.warning)) { try { library.Notify(true); } catch {} }
    }
  }
  Dispose() { this.disposed = true; clearImmediate(this.scheduled); clearTimeout(this.retry); }
}
module.exports = { SafeFile, Stamp, OfflineCleanup, ValidateCleanup, ReferenceKeys, Referenced };
