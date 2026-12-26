'use strict';
// 保存した動画・音声を、曲をリストに残したまま消す（PC版。曲ごと・リストごと・すべて）。
// 消すのは、保存の記録が指していて、大きさも記録どおりのファイルだけ。使用中のものと、確認できないものは、記録ごと残す。
const fs = require('node:fs');
const path = require('node:path');
const { ParseBilibili } = require('../bilibili/urls.cjs');
const { SafeFile, Stamp } = require('./offline-cleanup.cjs');
const BATCH = 100;
const FIELDS = ['bytes', 'dev', 'ino', 'modified', 'changed'];

// 曲と保存の記録の見分け方：共通キーとURLの両方。再生に使う Find と同じく、av/BV の対応をまだ覚えていない曲も、記録の別名で一致させる。
function Marks(keyOf, items) {
  const marks = new Set();
  for (const item of items) if (item.type === 'bilibili') { marks.add(keyOf(item)); try { marks.add(ParseBilibili(item.url).url); } catch { /* 共通キーだけで見分ける */ } }
  return marks;
}
const RecordMarks = (keyOf, record) => Marks(keyOf, [record.url, ...(record.aliases || [])].map(url => ({ type: 'bilibili', url })));
// リスト単位の対象：このリストの曲が使う保存のうち、ほかのリストの曲が使っていないもの（iPhone版の exclusiveKeys にあたる）。
function ListTarget(library, playlists, playlistId) {
  const keyOf = library.KeyOf(), entries = mine => playlists.filter(list => (list.id === playlistId) === mine).flatMap(list => list.entries);
  return { keys: Marks(keyOf, entries(true)), except: Marks(keyOf, entries(false)) };
}
// 使えるファイルがある保存の記録と、まだ消し終えていない「削除待ち」。keys が null のときは、すべて。except の曲も使う記録は外し、shared に入れる。
// 削除待ちを先にする。動画を先に消すと、途中の自動の整理が、削除待ちの音声を「使う音声」として記録へ戻すため。
function Targets(library, { keys = null, except = null, kinds = ['video', 'audio'] } = {}, shared = new Set()) {
  const keyOf = library.KeyOf(), result = [];
  const wanted = record => {
    if (!kinds.includes(record.kind)) return false; if (!keys) return true;
    const marks = [...RecordMarks(keyOf, record)]; if (!marks.some(mark => keys.has(mark))) return false;
    if (!except || !marks.some(mark => except.has(mark))) return true;
    if (usable(record)) shared.add(keyOf({ type: 'bilibili', url: record.url })); return false;
  };
  const usable = record => { try { const stat = Stamp(SafeFile(library, record.file)); return !stat.missing && !stat.blocked && stat.bytes === record.bytes ? stat : null; } catch { return null; } };
  const seen = new Set(), live = new Set([...library.records.values()].map(record => record.file));
  const add = (record, item) => { const stat = !seen.has(record.file) && wanted(record) && usable(record); if (stat) { seen.add(record.file); result.push({ record, item, stat }); } };
  for (const item of library.cleanupRecords) {
    const saved = item.files.find(value => value.file === item.record.file);
    if (saved && !saved.missing && !saved.blocked && !live.has(item.record.file)) add(item.record, item);
  }
  for (const record of library.records.values()) add(record, null);
  return result;
}
function Check(library) {
  if (library.indexError) throw new Error(library.indexError);
  if (!library.cleanup.enabled || library.cleanup.disposed) throw new Error('保存データの一覧を確認できないため、消せません。');
}
function SavedSummary(library, options) {
  Check(library);
  const result = { count: 0, bytes: 0, kinds: { video: 0, audio: 0 } }, shared = new Set();
  for (const { record } of Targets(library, options, shared)) { result.count++; result.bytes += record.bytes; result.kinds[record.kind] += record.bytes; }
  return { ...result, shared: shared.size };
}
const Busy = library => !!(library.controller || library.importing || library.migrationDone || library.cleanup.running);
function RemoveFile(library, name, expected) {
  const file = SafeFile(library, name), actual = Stamp(file);
  if (actual.missing) return true;
  if (actual.blocked || FIELDS.some(key => expected[key] !== undefined && actual[key] !== expected[key])) return false;
  try { fs.unlinkSync(file); } catch (error) { if (error.code !== 'ENOENT') throw error; }
  for (let folder = path.dirname(file); folder !== library.directory; folder = path.dirname(folder)) try { fs.rmdirSync(folder); } catch { break; }
  return true;
}
// 1回分：ファイルを先に消し、消せたものの記録だけを外す。途中で終了しても、残るのは「ファイルのない記録」で、未保存として扱われ、保存し直せる。
function RemoveBatch(library, batch, result) {
  const { cleanup } = library;
  if (fs.existsSync(library.ResolvePath('.layout-migration.json'))) throw new Error('保存先の移行が終わっていないため、消せません。');
  if (fs.readFileSync(library.ResolvePath('index.json'), 'utf8') !== library.indexBytes) throw new Error('保存一覧が変わりました。アプリを起動し直してから、もう一度お試しください。');
  const records = new Map(library.records); let pending = library.cleanupRecords; const covers = [], owners = new Map();
  for (const record of records.values()) owners.set(record.file, (owners.get(record.file) || 0) + 1);
  for (const { record, item, stat } of batch) {
    // 待っている間に、保存し直された・別の処理で片付いたものは対象から外す。
    if (item ? !pending.includes(item) : records.get(record.token)?.file !== record.file) continue;
    if (cleanup.leases.has(library.ResolvePath(record.file))) { result.kept++; continue; }
    // 動画の保存後に音声だけを片付ける途中など、別の記録が同じファイルを使っているときは残す。
    if ((owners.get(record.file) || 0) > (item ? 0 : 1)) { result.kept++; continue; }
    let gone = false; try { gone = RemoveFile(library, record.file, stat); } catch { /* 使用中・権限なし */ }
    if (!gone) { result.kept++; continue; }
    if (item) pending = pending.filter(value => value !== item); else records.delete(record.token);
    result.removed++; result.freed += record.bytes;
    if (record.thumbnail?.file) covers.push(record);
  }
  // 表紙は、残る記録（同じ曲の音声など）と「削除待ち」が使っていないものだけを消す。消せなければ「削除待ち」に入れ、後の整理に任せる。
  const used = new Set([...records.values(), ...pending.map(item => item.record)].map(record => record.thumbnail?.file)), done = new Set();
  for (const record of covers) {
    const { file, bytes } = record.thumbnail; if (used.has(file) || done.has(file)) continue;
    done.add(file); let gone = false;
    try { gone = !cleanup.leases.has(library.ResolvePath(file)) && RemoveFile(library, file, { bytes }); } catch { /* 下で「削除待ち」に入れる */ }
    if (!gone) try { pending = cleanup.Retire(pending, record); } catch { /* 確認できない表紙は、触れずに残す */ }
  }
  library.CommitRecords(records, { cleanup: pending });
}
// 戻り値：消した件数・容量と、使用中などで残した件数。
async function RemoveSaved(library, options) {
  Check(library);
  if (Busy(library) || library.organizing) throw new Error('保存や整理が終わってから、もう一度お試しください。');
  const { directory } = library, result = { removed: 0, freed: 0, kept: 0 }, targets = Targets(library, options);
  if (!targets.length) return result;
  library.CancelEstimate();
  library.organizing = library.removing = true; // 消している間は、サムネイルの選び直しと重複音声の整理を待たせ、保存は始めない
  try {
    for (let at = 0; at < targets.length; at += BATCH) {
      if (at) await new Promise(resolve => setImmediate(resolve)); // 件数が多くても画面の応答を止めない
      if (library.cleanup.disposed || library.directory !== directory || Busy(library)) throw new Error(`${result.removed}件を消したところで、ほかの処理が始まったため止めました。もう一度お試しください。`);
      RemoveBatch(library, targets.slice(at, at + BATCH), result);
    }
  } finally { library.organizing = library.removing = false; if (!library.cleanup.disposed) library.Notify(true); }
  return result;
}
module.exports = { Marks, ListTarget, SavedSummary, RemoveSaved };
