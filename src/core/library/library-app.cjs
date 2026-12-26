'use strict';
// iPhone版（JavaScriptCore）が使うライブラリの入口。保存ファイルの読み込み判定と編集操作を、Swiftへ規則を持たせずに共通JSで行う。
// 端末APIなし。ID・時刻は呼び出し側が渡す（ids：新しいIDの予備、now：ISO文字列）。入出力はJSON文字列で扱いやすいよう、結果は { text } または { error } にそろえる。
const Actions = require('./library-actions.cjs');
const Tree = require('../../ui/library-tree.js');
const { ValidateLibrary, CleanText } = require('./library-data.cjs');
const { TitleCleaner } = require('../media/title-cleanup.cjs');
const { ValidateIdentityVersion, LibraryMediaKey, LibrarySyncKey, CanonicalMediaKey, PlanMediaIds } = require('./library-identity.cjs');
const Transfer = require('../transfer/library-transfer.cjs');
const { ShuffleWeights } = require('../playback/shuffle-weight.cjs');
const { Queue } = require('../playback/queue.cjs');
const Ledger = require('../playback/play-ledger.cjs');
const AutoListsCore = require('./auto-lists.cjs');
const LibrarySearch = require('../../ui/library-search.js');
const EntryView = require('../../ui/entry-view.js');
const History = require('../playback/play-history.cjs');
const FavCore = require('./favorites-core.cjs');
const LibraryAudit = require('./library-audit.cjs');
const AutoListSettings = require('./auto-list-settings.cjs');
const Trash = require('./trash.cjs');

const ID = /^[a-f0-9-]{36}$/;
function Context(options, library = null) {
  const pool = Array.isArray(options?.ids) ? [...options.ids] : [];
  const words = library && library.settings && Array.isArray(library.settings.titleCleanupWords) ? library.settings.titleCleanupWords : [];
  return {
    createId: () => { const id = pool.shift(); if (!ID.test(id || '')) throw new Error('新しい識別番号を用意できません。'); return id; },
    now: () => (typeof options?.now === 'string' && Number.isFinite(Date.parse(options.now)) ? new Date(options.now).toISOString() : '1970-01-01T00:00:00.000Z'),
    cleanTitle: words.length ? TitleCleaner(words) : value => CleanText(value)
  };
}
function EmptyLibrary(ctx) {
  const first = Actions.NewPlaylist(ctx);
  return { version: 3, identityVersion: 2, videoAliases: [], activePlaylistId: first.id, rootPlaylistIds: [first.id], playlists: [first] };
}
const Pretty = value => JSON.stringify(value, null, 2);

// 保存ファイルの内容（なければnull）を読む。status：
//   'new'         ファイルがない（textがnull/未指定）→ 既定のライブラリ（まだ保存していない）。空文字は壊れた内容として 'invalid'
//   'ok'          読み込めた（全体を検証済み）
//   'unsupported' この版では扱えない形式・識別情報の不整合（上書きせず、バックアップへも戻さない。Windows版が読み込みを止める場合と同じ）
//   'invalid'     壊れている・検証に失敗（上書きしないこと）
function Open(options) {
  const ctx = Context(options), text = options?.text;
  if (text === null || text === undefined) return { status: 'new', text: Pretty(EmptyLibrary(ctx)) };
  let value;
  try { value = JSON.parse(String(text).replace(/^﻿/, '')); } catch { return { status: 'invalid', message: '保存データを読み取れません。' }; }
  if (!value || typeof value !== 'object' || value.version !== 3) return { status: 'unsupported', message: 'この版では扱えない形式の保存データです。保存データは変更していません。' };
  try { ValidateIdentityVersion(value); } catch (error) { return { status: 'unsupported', message: error.message }; }
  // identityVersionのない旧形式は、Windows版の移行（メディア識別番号の付与とバックアップ）を経ていない。曲があるときは扱わない。
  const hasEntries = Array.isArray(value.playlists) && value.playlists.some(p => Array.isArray(p?.entries) && p.entries.length > 0);
  if (!Object.hasOwn(value, 'identityVersion') && hasEntries) return { status: 'unsupported', message: 'メディア識別情報のない古い形式です。先にWindows版（v0.6.7以降）で開いて保存してください。保存データは変更していません。' };
  try {
    const playlists = ValidateLibrary(value, false, ctx.createId);
    const active = playlists.some(p => p.id === value.activePlaylistId) ? value.activePlaylistId : playlists[0].id; // Windows版のStoreと同じ
    return { status: 'ok', text: Pretty({ ...value, version: 3, identityVersion: 2, playlists, activePlaylistId: active }) };
  } catch (error) {
    // 識別・上限のエラーはWindows版も読み込みを止める（古いバックアップへ黙って戻さない）。
    if (error.identityDataInvalid || error.playlistLimitExceeded) return { status: 'unsupported', message: error.message };
    return { status: 'invalid', message: `保存データを検証できません：${error.message}` };
  }
}
// 編集操作を1つ適用する。失敗したときは { error } を返し、元のライブラリは変えない（呼び出し側は保存しない）。
function Apply(options) {
  try {
    const library = JSON.parse(options.text), ctx = Context(options, library);
    const needsTrash = options.keepTrash === true && ['remove', 'remove-many', 'delete'].includes(options.action?.type);
    const before = needsTrash ? structuredClone(library) : null;
    const isReplaceUrl = options.action?.type === 'replace-url';
    let oldKey = null;
    if (isReplaceUrl) {
      const beforeTarget = library.playlists.find(p => p.id === options.action.playlistId)?.entries.find(e => e.id === options.action.entryId);
      if (beforeTarget && beforeTarget.type === 'bilibili') oldKey = LibrarySyncKey(library.videoAliases || [])(beforeTarget);
    }
    if (!Actions.Apply(library, options.action, ctx)) throw new Error('対応していない操作です。');
    Tree.ValidateGraph(library.playlists, library.rootPlaylistIds);
    // 編集後も mediaId の一対一整合を検証し、矛盾したライブラリを保存させない。
    if (library.playlists.some(p => p.entries.some(e => Object.hasOwn(e, 'mediaId')))) {
      const assigned = PlanMediaIds(library.playlists, ctx.createId, LibraryMediaKey(library.videoAliases || []));
      for (const [entry, mediaId] of assigned) if (!Object.hasOwn(entry, 'mediaId')) entry.mediaId = mediaId;
    }
    if (!library.playlists.some(p => p.id === library.activePlaylistId)) library.activePlaylistId = library.rootPlaylistIds[0] || library.playlists[0].id;
    if (isReplaceUrl) {
      const syncKeyOf = LibrarySyncKey(library.videoAliases || []);
      const afterTarget = library.playlists.find(p => p.id === options.action.playlistId)?.entries.find(e => e.id === options.action.entryId);
      const newKey = afterTarget && afterTarget.type === 'bilibili' ? syncKeyOf(afterTarget) : null;
      const oldStillUsed = Boolean(oldKey && library.playlists.some(p => p.entries.some(e => e.type === 'bilibili' && syncKeyOf(e) === oldKey)));
      return { text: Pretty(library), replaced: { oldKey, newKey, oldStillUsed } };
    }
    // 削除（プレイリスト・曲）は、最近削除へ保管する内容を添える（保管は、保存に成功したあとに、呼び出し側が行う）。JSON文字列で返す。
    const trashItems = needsTrash ? Trash.CaptureMany(before, library, options.action, ctx.now()) : [], trash = trashItems[0] || null; // keepTrash を渡した呼び出し（iPhone版）だけ。共通テストデータの出力は変えない
    // trash：1件目（従来の形）。trashItems：すべて（複数の曲を外したときは、曲ごと）。
    return trash ? { text: Pretty(library), trash: JSON.stringify(trash), trashItems: trashItems.map(item => JSON.stringify(item)) } : { text: Pretty(library) };
  } catch (error) { return { error: error instanceof TypeError || error instanceof SyntaxError ? '編集を適用できません（保存データの形式が正しくありません）。' : String(error && error.message || error) }; }
}
// ---- ZIPの出力・取り込み（入れ物・暗号・ファイル操作はSwift、規則はlibrary-transfer.cjs）
const Text = value => String(value).replace(/^\uFEFF/, '');
// 取り込み候補の検証。options：{ identity（identity.jsonの文字列またはnull）, records（playlists/*.jsonの文字列）, outerNames, innerNames }
function TransferPrepare(options) {
  try {
    for (const name of [...options.innerNames, ...options.outerNames]) if (!Transfer.SafeName(name)) throw new Error('ZIP内のファイル名が正しくありません。');
    Transfer.CheckInnerNames(options.innerNames);
    const input = Transfer.BuildShareInput(options.identity === null || options.identity === undefined ? null : JSON.parse(Text(options.identity)), options.records.map(text => JSON.parse(Text(text))));
    const prepared = Transfer.Prepare(input);
    // 端末のライブラリ（options.text）を渡されたら、すでに同じ構成のリストのIDを添える（取り込みの画面で「すでにあります」と示す）
    // 判定に失敗しても（別表記の対応が食い違うなど）、取り込みの準備そのものは止めない
    if (typeof options.text === 'string') {
      const library = JSON.parse(options.text);
      try { prepared.identicalIds = Transfer.IdenticalIds(library, prepared.plan); } catch { prepared.identicalIds = []; }
      // この端末の「ファイルのない曲」に入れられる数（existing：端末にある実体のファイル名）
      if (options.existing) prepared.fillable = Transfer.PlanFill({ library, incoming: Transfer.IncomingLocals(prepared.plan), existing: options.existing }).length;
    }
    Transfer.CheckOuterNames(prepared.plan.share, options.outerNames);
    return prepared;
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 選んだリストを取り込む。options：{ text（現在のライブラリ）, plan, ids, parentId, available, existing, fillOnly, idsのプールはnewIds, now }
function TransferImport(options) {
  try {
    const library = JSON.parse(options.text), ctx = Context({ ids: options.newIds, now: options.now }, library);
    const result = Transfer.Import({ library, plan: options.plan, ids: options.ids, parentId: options.parentId, available: options.available, existing: options.existing, fillOnly: options.fillOnly === true, skipIdentical: options.skipIdentical === true, createId: ctx.createId, cleanTitle: ctx.cleanTitle, now: ctx.now() });
    return { text: options.fillOnly === true ? options.text : Pretty(result.library), imported: result.imported, skippedIdentical: result.skippedIdentical, missing: result.missing, omitted: result.omitted, files: result.files, fills: result.fills, skipped: result.skipped, activePlaylistId: result.library.activePlaylistId };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 同じWi-Fiで受け取るとき、この端末の「ファイルのない曲」へ入れるもの。options：{ text（現在のライブラリ）, locals（PCにあるローカル曲の { id, fileName }）, existing（この端末にある実体のファイル名） }
function TransferFills(options) {
  try { return { fills: Transfer.PlanFill({ library: JSON.parse(options.text), incoming: options.locals, existing: options.existing }) }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
// 出力の内容。options：{ text（現在のライブラリ）, mode, available }
function TransferExport(options) {
  try { return Transfer.Export({ library: JSON.parse(options.text), mode: options.mode, available: options.available }); }
  catch (error) { return { error: String(error && error.message || error) }; }
}
// ---- 再生順（Windows版と同じQueue。端末で再生できる曲だけを渡し、再生できない曲は順番に入れない）
// 再生の道具（AVPlayerなど）は端末側。ここは「次に何を再生するか」だけを決める（重み付けシャッフルも共通規則）。
function Rng(seed) { // テスト用の決定的な乱数（mulberry32）
  let state = seed >>> 0;
  return () => { state = (state + 0x6D2B79F5) >>> 0; let t = state; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
}
let queue = new Queue();
function PlayableEntries(options) {
  const library = JSON.parse(options.text), playable = new Set(options.playable || []);
  // entryIds：自動リスト（よく聴く曲など）の再生。リストの曲のID（順番どおり）を直接指定する。scope は、表示用の名前（auto:…）として使う。
  if (Array.isArray(options.entryIds)) {
    const owners = new Map();
    for (const list of library.playlists || []) for (const entry of list.entries || []) if (!owners.has(entry.id)) owners.set(entry.id, { ...entry, playlistId: list.id });
    return options.entryIds.map(id => owners.get(id)).filter(entry => entry && playable.has(entry.id));
  }
  return Tree.Entries(library, options.scope).filter(entry => playable.has(entry.id));
}
// 曲の並べ替え・絞り込み（規則は ui/entry-view.js。PC版と同じ）。options：{ items: [{ id, title, type, videoId, addedAt, duration, count, favorite, saved }], view }。返すのは、並べ替え・絞り込みしたあとの、曲のIDの並び。
function ArrangeEntries(options) {
  try {
    const items = Array.isArray(options.items) ? options.items : [];
    const ctx = { count: e => e.count, favorite: e => e.favorite === true, savedKind: e => e.savedKind, saved: e => e.saved === true };
    return { ids: EntryView.Apply(items, options.view, ctx).map(item => item.id) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 検索（PC版の一覧と同じ規則：全角半角・大小・ひらがな/カタカナを同一視、空白区切りのAND、所属リストの経路も対象、50件ごと）。
function Search(options) {
  try {
    const result = LibrarySearch.Page(LibrarySearch.Index(JSON.parse(options.text)), String(options.query || ''), options.page);
    return { total: result.total, page: result.page, pages: result.pages, items: result.items.map(item => ({ playlistId: item.playlistId, entryId: item.entry.id, path: item.pathText })) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// リスト内の検索（PC版の「リスト内を検索」と同じ library-tree.js の Rows：子・孫の曲とリスト名も対象。一致しない子リストは出さず、一致した所までの階層を残す）。
// 空白区切りのAND・パート番号・ファイル名での検索は、iPhone版だけの追加。
// options：{ text, playlistId, query, children（{ リストID: 子リストのIDを、画面に出す順に }。ないリストは保存した順）, ids（並べ替え・絞り込みを選んでいるときの、曲のIDの並び） }
// 返り値：{ rows: [{ key, depth, list, chain（playlistId から順のリストID） } | { key, depth, entry, owner, number }] }。key は行ごとに異なる（共有の子は、親ごとに出る）。
function ListSearch(options) {
  try {
    const library = JSON.parse(options.text), scope = options.playlistId, list = library.playlists.find(p => p.id === scope);
    const terms = Tree.Normalize(options.query).trim().split(/\s+/).filter(Boolean);
    if (!list || !terms.length) return { rows: [] };
    const children = new Map(Object.entries(options.children || {}));
    for (const p of library.playlists) if (Array.isArray(children.get(p.id))) { const own = new Set(p.childIds); p.childIds = children.get(p.id).filter(id => own.has(id)); }
    const rank = Array.isArray(options.ids) ? new Map(options.ids.map((id, index) => [id, index])) : null;
    const arrange = rank && ((p, rows) => rows.filter(row => rank.has(row.entry.id)).sort((a, b) => rank.get(a.entry.id) - rank.get(b.entry.id)));
    const matches = (text, query, entry) => {
      const value = Tree.Normalize(entry ? `${text}${entry.part ? ` P${entry.part}` : ''} ${entry.fileName || ''}` : text);
      return terms.every(term => value.includes(term));
    };
    const used = new Map(), key = id => { const n = used.get(id) || 0; used.set(id, n + 1); return n ? `${id}#${n}` : id; };
    // 子リストの順は、画面（children）と保存した順。PC版だけの設定（playlistSort）は使わない。
    const rows = Tree.Rows({ ...library, settings: { ...library.settings, playlistSort: 'manual' } }, scope, undefined, terms.join(' '), arrange, matches);
    return { rows: rows.map(row => row.playlist
      ? { key: row.path, depth: row.depth, list: row.playlist.id, chain: row.path.split('/') }
      : { key: key(row.entry.id), depth: row.depth, entry: row.entry.id, owner: row.entry.playlistId, number: row.index + 1 }) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 1つのリストの曲のうち、ほかのリストにもある曲の所在。options：{ text, playlistId, includeChildren（true なら子・孫の曲も） }。返り値：{ entries: { 登録曲id: [{ playlistId, entryId, path, chain }] } }
function SongPlaces(options) {
  try {
    const library = JSON.parse(options.text), places = LibrarySearch.Places(library), entries = {}, chains = new Map();
    const chain = id => { if (!chains.has(id)) chains.set(id, Tree.Path(library, id).map(list => list.id)); return chains.get(id); };
    const lists = options.includeChildren === true ? Tree.RawWalk(library, [options.playlistId]) : library.playlists.filter(p => p.id === options.playlistId);
    for (const entry of lists.flatMap(p => p.entries || [])) {
      const found = places.get(LibrarySearch.MediaOf(entry));
      if (found) entries[entry.id] = found.map(item => ({ playlistId: item.playlistId, entryId: item.entryId, path: item.pathText, chain: chain(item.playlistId) }));
    }
    return { entries };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 自動リストの選び方（共通：src/core/library/auto-lists.cjs）。options：{ text（ライブラリのJSON）, keys, counts, limits, favorites（お気に入りのメディアキー） }
function AutoLists(options) {
  try { return AutoListsCore.Select({ library: JSON.parse(options.text), keys: options.keys, counts: options.counts, limits: options.limits, favorites: options.favorites, history: options.history, frequentMin: options.frequentMin, recentDays: options.recentDays, nowMs: options.nowMs }); }
  catch (error) { return { error: String(error && error.message || error) }; }
}
const Found = (entries, id) => { const entry = entries.find(e => e.id === id); return { id: id || null, playlistId: entry ? entry.playlistId : null }; };
// iPhone からは記録を渡す。抽選が実際に走る時点で1回だけ解析し、未変更の同期・移動では再利用する。
function MakeShuffleStats(data) {
  if (!data) return null;
  let parsed = null;
  return entries => {
    if (!parsed) {
      const aliases = data.aliases || [];
      const canonical = CanonicalMediaKey(aliases);
      let totals = new Map();
      if (data.ledger) {
        try { totals = Ledger.Totals(JSON.parse(data.ledger), canonical); } catch { totals = new Map(); }
      }
      let history = {};
      if (data.history) {
        try { history = History.MigrateAliases(JSON.parse(data.history), canonical).state; } catch { history = {}; }
      }
      const favorites = new Set();
      for (const rawKey of data.favorites || []) {
        if (typeof rawKey !== 'string') continue;
        favorites.add(canonical(rawKey) || rawKey);
      }
      parsed = { keyOf: LibrarySyncKey(aliases), totals, history, favorites };
    }
    const { keyOf, totals, history, favorites } = parsed;
    return entries.map(entry => {
      let key = null;
      if (entry.type === 'local') {
        if (/^[A-Za-z0-9._-]{1,200}$/.test(entry.fileName || '')) key = 'local:' + entry.fileName;
      } else if (entry.type === 'bilibili') {
        try { key = keyOf(entry); } catch { /* 識別できない曲も候補には残す */ }
      }
      return { count: totals.get(key) || 0, favorite: favorites.has(key), playedAt: History.ShuffleTime(history, key) };
    });
  };
}
function QueueWeights(target, options) {
  if (options.shuffleData !== undefined) {
    target.weight = null;
    target.shuffleStats = MakeShuffleStats(options.shuffleData);
  } else if (options.weights !== undefined) {
    const weights = options.weights;
    target.shuffleStats = null;
    target.weight = weights ? entry => weights[entry && entry.id] ?? 1 : null;
  }
}
function QueueApply(target, options) {
  QueueWeights(target, options);
  const entries = PlayableEntries(options);
  // randomStart：シャッフル再生で、最初の曲もランダムに選ぶ（entryIdを指定しない。重みがあれば、重みに従う）
  const id = options.randomStart ? target.ShuffleStart(options.scope, entries) : target.Start(options.scope, entries, options.entryId, options.shuffle);
  return id === null ? { id: null, playlistId: null } : Found(entries, id);
}
// ライブラリの変更を再生順へ反映する（Windows版の SyncPlayingQueue と同じ規則）。
//   現在の曲が再生範囲に残っている → 通常の同期。範囲からは外れたが自分のリスト（ownScope）にはある → 自分のリストで組み直す（全体再生を除く）。
//   曲そのもの（またはメディア）がなくなった → 再生を止める（stopped）。
function QueueSyncState(target, sync) {
  QueueWeights(target, sync);
  let entries = PlayableEntries(sync);
  if (target.extra.size) {
    const lists = JSON.parse(sync.text).playlists || [];
    target.RefreshExtras(id => { for (const list of lists) { const hit = (list.entries || []).find(e => e.id === id); if (hit) return { ...hit, playlistId: list.id }; } return null; });
  }
  if (entries.some(e => e.id === sync.entryId)) { target.Sync(sync.scope, entries, sync.entryId, sync.shuffle); return { entries, stopped: false }; }
  // 「次に再生」「キューの最後に追加」で別リストから割り込んだ再生中の曲は、元のキューを壊さず同期を続ける。
  if (sync.entryId && target.extra.has(sync.entryId)) {
    const library = JSON.parse(sync.text), playable = new Set(sync.playable || []);
    if (playable.has(sync.entryId)) {
      let found = null;
      for (const list of library.playlists || []) {
        const hit = (list.entries || []).find(e => e.id === sync.entryId);
        if (hit) { found = { ...hit, playlistId: list.id }; break; }
      }
      if (found) {
        target.catalog.set(found.id, found);
        const synced = target.Sync(sync.scope, entries, sync.entryId, sync.shuffle);
        if (synced !== null) return { entries: [...entries, found], stopped: false };
      }
    }
  }
  if (sync.scope !== '*' && sync.ownScope) {
    const own = PlayableEntries({ ...sync, scope: sync.ownScope, entryIds: undefined });
    if (own.some(e => e.id === sync.entryId)) { target.Start(sync.ownScope, own, sync.entryId, sync.shuffle); return { entries: own, stopped: false }; }
  }
  target.Clear();
  return { entries: [], stopped: true };
}
// 再生を始める。entryIdが再生できる曲の中にないとき（メディアがない等）は { id: null }。
function QueueStart(options) {
  try {
    const next = new Queue(options.seed === undefined ? null : Rng(options.seed)), result = QueueApply(next, options);
    if (result.id !== null) queue = next; // 失敗したときは、再生中の順番を変えない
    return result;
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// ライブラリの変更の反映だけを行う。stopped:true なら、現在の曲はもう再生できない（止める）。
function QueueSync(options) {
  try { return { stopped: QueueSyncState(queue, options).stopped }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
// 前後へ。options.sync（Start と同じ形）があれば、移動の前にライブラリの変更を反映する。
function QueueMove(options) { return QueueStep(queue, options); }
function QueueStep(target, options) {
  try {
    let entries = null;
    if (options.sync) {
      const synced = QueueSyncState(target, options.sync);
      if (synced.stopped) return { id: null, playlistId: null, stopped: true };
      entries = synced.entries;
    }
    const id = target.Move(options.direction, options.repeat, options.automatic === true);
    if (id === null) return { id: null, playlistId: null };
    // 「次に再生」などで足した、範囲の外の曲は、カタログの所属リストを使う
    return { id, playlistId: (entries && Found(entries, id).playlistId) || (target.catalog.get(id) || {}).playlistId || null };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生キューの表示：再生済みの履歴・再生中の曲・これから再生する曲（いまの周の分）。
function QueueList() {
  try { return { current: queue.index < 0 ? null : queue.ids[queue.index], history: [...queue.history], upcoming: queue.Upcoming() }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生キューの並べ替え：これから再生する曲の from 番目を to 番目へ。
function QueueReorder(options) {
  try { return { ok: queue.Reorder(options.from, options.to), upcoming: queue.Upcoming() }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生キューの曲を選んだ：その曲へ移る。
function QueueJump(options) {
  try {
    const id = queue.JumpTo(options.id);
    return id === null ? { id: null, playlistId: null } : { id, playlistId: (queue.catalog.get(id) || {}).playlistId || null };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生キューの再生済み履歴から曲を選んだ：その曲へさかのぼって移る。
function QueueJumpHistory(options) {
  try {
    const id = queue.JumpToHistory(options.id);
    return id === null ? { id: null, playlistId: null } : { id, playlistId: (queue.catalog.get(id) || {}).playlistId || null };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生キューへの追加：「次に再生」（next）・「最後に追加」（end）。
function QueueInsert(options) {
  try {
    const entry = options.entry || {}, ok = options.where === 'end' ? queue.AddToEnd(entry) : queue.PlayNext(entry);
    return { ok, upcoming: queue.Upcoming() };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生キューから、これから再生する曲の index 番目（0始まり）を外す。
function QueueRemove(options) {
  try { return { ok: queue.RemoveUpcoming(options.index), upcoming: queue.Upcoming() }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生中の曲を残して、これから再生する曲をすべて空にする。
function QueueClear() {
  try { return { ok: queue.ClearUpcoming(), upcoming: queue.Upcoming() }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
function QueuePeek(options) {
  try {
    const id = queue.Peek(options.repeat, options.automatic !== false);
    return { id, upcoming: queue.Timeline(options.repeat).upcoming.slice(0, 20) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 共通テストデータ用：順番の決まった一連の操作を、専用のQueueで実行して、再生された曲のIDの並びを返す。
function QueueRun(spec) {
  const own = new Queue(Rng(spec.seed || 1)), played = [];
  const first = QueueApply(own, { ...spec });
  played.push(first.id);
  for (const step of spec.steps || []) {
    if (step.sync) { const synced = QueueSyncState(own, step.sync); played.push(synced.stopped ? 'stopped' : 'synced'); continue; }
    const result = QueueStep(own, step);
    if (result.error) return result;
    played.push(result.id);
  }
  return { played };
}
// ---- 再生回数の台帳（iPhone版）。状態（台帳のJSON文字列）はSwiftが保存し、毎回ここへ渡す。数え方・合計・世代の規則は、Windows版と共通の play-ledger.cjs。
function LedgerOpen(options) {
  try {
    if (options.text) { const { ledger, dropped } = Ledger.Clean(JSON.parse(options.text)); return { text: JSON.stringify(ledger), dropped }; }
    return { text: JSON.stringify(Ledger.NewLedger(options.deviceId)), dropped: 0 };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// keys：曲のキーの配列 → { counts: { キー: 回数 } }（現在の世代の合計）と、抽選の重み（weights）
function LedgerCounts(options) {
  try {
    const canonical = options.aliases ? CanonicalMediaKey(options.aliases) : null;
    const totals = Ledger.Totals(JSON.parse(options.text), canonical), counts = {};
    const keys = options.keys || [];
    for (const key of keys) counts[key] = totals.get(canonical ? canonical(key) : key) || 0;
    if (!Array.isArray(options.favorites)) return { counts };
    const favorites = new Set(options.favorites);
    const values = ShuffleWeights(keys.map(key => ({
      count: counts[key], favorite: favorites.has(key) || !!canonical && favorites.has(canonical(key)),
      playedAt: History.ShuffleTime(options.history, canonical ? canonical(key) : key)
    })));
    return { counts, weights: Object.fromEntries(keys.map((key, i) => [key, values[i]])) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生の統計（月ごとの回数・回数の多い曲。規則は play-ledger.cjs の Stats）。options：{ text（台帳）, topLimit?, months?, nowMs?, aliases? }
function LedgerStats(options) {
  try {
    const canonical = options.aliases ? CanonicalMediaKey(options.aliases) : null;
    return Ledger.Stats(JSON.parse(options.text), { topLimit: options.topLimit, months: options.months, nowMs: options.nowMs, canonical });
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// ライブラリの点検（重複・リンク切れの報告だけ。規則は library-audit.cjs）。options：{ text（ライブラリのJSON）, existingFiles（メディアの置き場のファイル名） }
function Audit(options) {
  try { return LibraryAudit.Audit(JSON.parse(options.text), options.existingFiles); } catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生履歴（規則は play-history.cjs）。items：[{ key, at }]（新しい順）。
function HistoryAdd(options) {
  try { return { items: History.Add(options.items, options.key, options.at) }; } catch (error) { return { error: String(error && error.message || error) }; }
}
function HistoryKeys(options) {
  try { return { keys: History.RecentKeys(History.Clean({ items: options.items }), options.limit) }; } catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生履歴の同期状態つき管理（v0.7.5）。
function HistoryOpen(options) {
  try {
    if (options && options.text !== undefined && options.text !== null) {
      const raw = JSON.parse(options.text);
      if (!raw || typeof raw !== 'object' || raw.version !== 1) throw new Error('再生履歴の形式が正しくありません。');
      return { text: JSON.stringify(History.OpenState(raw)) };
    }
    return { text: JSON.stringify(History.CleanState(null)) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function HistoryAddState(options) {
  try {
    const res = History.AddState(JSON.parse(options.text), options.key, options.at, options.skipped === true);
    return { text: JSON.stringify(res.state), syncable: res.syncable };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function HistoryClear(options) {
  try {
    const state = History.ClearState(JSON.parse(options.text), options.now);
    return { text: JSON.stringify(state) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function HistoryMerge(options) {
  try {
    const res = History.MergeState(JSON.parse(options.text), options, options.now || 0);
    return { text: JSON.stringify(res.state), changed: res.changed || res.moved, itemsChanged: res.changed };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function HistorySyncState(options) {
  try {
    const state = History.CleanState(JSON.parse(options.text));
    return { cursor: state.syncCursor || 0, clearedAt: state.clearedAt || 0, rows: History.SyncRows(state, options.keys || null),
      skipRows: History.SyncRows(state, options.retrySkips ? null : options.keys || null, true), skipCursor: state.skipCursor };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function HistoryMigrateAliases(options) {
  try {
    const res = History.MigrateAliases(JSON.parse(options.text), CanonicalMediaKey(options.aliases || []));
    return { text: JSON.stringify(res.state), changed: res.changed, migratedKeys: res.migratedKeys };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// お気に入りの状態と同期規則（v0.7.5。規則は favorites-core.cjs）。
function FavoritesOpen(options) {
  try {
    if (options && options.text !== undefined && options.text !== null) {
      const raw = JSON.parse(options.text);
      if (!raw || typeof raw !== 'object' || raw.version !== 1) throw new Error('お気に入りの形式が正しくありません。');
      const { doc, migrated } = FavCore.Clean(raw);
      return { text: JSON.stringify(doc), keys: doc.keys, migrated };
    }
    const { doc } = FavCore.Clean(null);
    return { text: JSON.stringify(doc), keys: doc.keys, migrated: false };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function FavoritesSet(options) {
  try {
    const { doc } = FavCore.Clean(JSON.parse(options.text));
    const res = FavCore.Set(doc, options.key, options.value, options.now, options.protectedKeys || null);
    return { text: JSON.stringify(doc), keys: doc.keys, changed: res.changed, syncable: res.syncable, fav: res.fav };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function FavoritesMerge(options) {
  try {
    const { doc } = FavCore.Clean(JSON.parse(options.text));
    const res = FavCore.Merge(doc, options.rows || [], options.cursor || 0, options.now || 0, options.protectedKeys || null);
    return { text: JSON.stringify(doc), keys: doc.keys, changed: res.changed > 0 || res.moved, mergedCount: res.changed };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function FavoritesSyncState(options) {
  try {
    const { doc } = FavCore.Clean(JSON.parse(options.text));
    return { cursor: doc.syncCursor || 0, rows: FavCore.SyncRows(doc, options.keys || null) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function FavoritesMigrateAliases(options) {
  try {
    const { doc } = FavCore.Clean(JSON.parse(options.text));
    const res = FavCore.MigrateAliases(doc, CanonicalMediaKey(options.aliases || []), options.protectedKeys || null);
    return { text: JSON.stringify(doc), keys: doc.keys, changed: res.changed > 0, migratedKeys: res.migratedKeys };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 自動リストの設定（件数・条件。規則は auto-list-settings.cjs）。知らない値は、既定・いちばん近い選択肢にする。
function AutoListSettingsNormalize(options) {
  try { return { settings: AutoListSettings.Normalize(options.settings), choices: { limits: AutoListSettings.LIMIT_CHOICES, frequentMin: AutoListSettings.FREQUENT_MIN_CHOICES, recentDays: AutoListSettings.RECENT_DAYS_CHOICES } }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
function LedgerIncrement(options) {
  try { const ledger = JSON.parse(options.text), row = Ledger.Increment(ledger, options.key, options.now); return { text: JSON.stringify(ledger), row }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
function LedgerTransferKey(options) {
  try {
    const ledger = JSON.parse(options.text);
    const canonical = options.aliases ? CanonicalMediaKey(options.aliases) : null;
    const row = Ledger.TransferKey(ledger, options.fromKey, options.toKey, options.now, canonical);
    return { text: JSON.stringify(ledger), row: row || null, transferred: row?.transferred || 0 };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
function LedgerReset(options) {
  try { const ledger = JSON.parse(options.text), epoch = Ledger.Reset(ledger); return { text: JSON.stringify(ledger), epoch }; }
  catch (error) { return { error: String(error && error.message || error) }; }
}
// 同期から受け取った行・世代・読み取り位置を取り込む。changed：台帳が変わったか
function LedgerMerge(options) {
  try {
    const ledger = JSON.parse(options.text);
    const changed = Ledger.MergeRows(ledger, options.rows || []) + (options.epoch !== undefined && Ledger.MergeEpoch(ledger, options.epoch) ? 1 : 0);
    let moved = false;
    if (Number.isSafeInteger(options.cursor) && options.cursor > (ledger.syncCursor || 0)) { ledger.syncCursor = options.cursor; moved = true; }
    return { text: JSON.stringify(ledger), changed: changed > 0 || moved };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 同期へ送る行（Bilibiliの曲だけ）と、世代・読み取り位置・端末の識別子。
function LedgerSyncState(options) {
  try {
    const ledger = JSON.parse(options.text);
    return { deviceId: ledger.deviceId, epoch: ledger.epoch, cursor: ledger.syncCursor || 0, rows: Ledger.SyncRows(ledger).map(row => ({ id: Ledger.RowId(row.device, row.epoch, row.month, row.key), epoch: row.epoch, month: row.month, key: row.key, n: row.n })) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 再生を数える（実再生3秒で1回など。規則は共通の PlayTracker）。状態はこのモジュールに持つ。
const tracker = new Ledger.PlayTracker();
function PlayBegin(options) { tracker.Begin(options.key || '', options.now); return { ok: true }; }
function PlayObserve(options) { try { return { key: tracker.Observe(options.media, options.now) }; } catch (error) { return { error: String(error && error.message || error) }; } }
function PlayStop() { tracker.Stop(); return { ok: true }; }
// 曲の所在（ホームから、そのリストまでの階層）。Windows版の「再生中」「次に再生」の経路と同じ規則（共通のTree.Path：再生範囲を通る経路を優先し、
// なければ表示順で最初の経路）。options：{ text（ライブラリのJSON）, playlistId, scope（再生範囲のリストID。"*" はすべて） }。戻り値：{ path: [{ id, name }] }（見つからなければ空）。
function PlaylistPath(options) {
  try {
    const library = JSON.parse(options.text);
    return { path: Tree.Path(library, options.playlistId, options.scope || '*').map(list => ({ id: list.id, name: list.name })) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
// 端末間で曲を同じと見なすキー（SyncMediaKey：bili:<BV>:p<パート>）。保存した動画の記録は、このキーで引く（ファイル名・パスは使わない）。
function MediaKeys(options) {
  try {
    const keyOf = LibrarySyncKey(options.aliases || []);
    return { keys: (options.entries || []).map(entry => { try { return keyOf({ type: 'bilibili', url: entry.url }); } catch { return null; } }) };
  } catch (error) { return { error: String(error && error.message || error) }; }
}
module.exports = { MediaKeys, Open, Apply, TransferPrepare, TransferImport, TransferFills, TransferExport, QueueStart, QueueMove, QueueSync, QueuePeek, QueueList, QueueReorder, QueueJump, QueueJumpHistory, QueueInsert, QueueRemove, QueueClear, QueueRun, ArrangeEntries, Search, ListSearch, SongPlaces, AutoLists, PlaylistPath, LedgerOpen, LedgerCounts, LedgerStats, Audit, HistoryAdd, HistoryKeys, HistoryOpen, HistoryAddState, HistoryClear, HistoryMerge, HistorySyncState, HistoryMigrateAliases, FavoritesOpen, FavoritesSet, FavoritesMerge, FavoritesSyncState, FavoritesMigrateAliases, AutoListSettingsNormalize, LedgerIncrement, LedgerTransferKey, LedgerReset, LedgerMerge, LedgerSyncState, PlayBegin, PlayObserve, PlayStop };
