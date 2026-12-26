'use strict';
// 端末共通のJSを、requireのないJavaScriptCore（iOS）でも読める単一ファイルへまとめる。
// 許可リスト外・非相対のrequireは失敗させ、端末APIへの依存が混ざらないようにする。
// URL・atob・structuredCloneはshared/runtime/prelude.jsの実装を、各モジュールの引数として渡す。
const fs = require('node:fs'), path = require('node:path');
const ROOT = path.resolve(__dirname, '..');
// バンドル内の仮想パス → 実ファイル。ランナーが ../core/... で参照できるよう、srcと同じ階層に揃える。
const MODULES = {
  'core/library/library-data.cjs': 'src/core/library/library-data.cjs',
  'core/library/library-identity.cjs': 'src/core/library/library-identity.cjs',
  'core/media/device-media.cjs': 'src/core/media/device-media.cjs',
  'core/library/library-actions.cjs': 'src/core/library/library-actions.cjs',
  'core/library/library-app.cjs': 'src/core/library/library-app.cjs',
  'core/playback/shuffle-weight.cjs': 'src/core/playback/shuffle-weight.cjs',
  'core/playback/play-ledger.cjs': 'src/core/playback/play-ledger.cjs',
  'core/sync/sync-counts.cjs': 'src/core/sync/sync-counts.cjs',
  'core/transfer/library-transfer.cjs': 'src/core/transfer/library-transfer.cjs',
  'core/transfer/library-json.cjs': 'src/core/transfer/library-json.cjs',
  'core/sync/sync-clock.cjs': 'src/core/sync/sync-clock.cjs',
  'core/sync/sync-order.cjs': 'src/core/sync/sync-order.cjs',
  'core/sync/sync-state.cjs': 'src/core/sync/sync-state.cjs',
  'core/sync/sync-library.cjs': 'src/core/sync/sync-library.cjs',
  'core/sync/sync-engine.cjs': 'src/core/sync/sync-engine.cjs',
  'core/sync/sync-supabase.cjs': 'src/core/sync/sync-supabase.cjs',
  'core/sync/sync-statefile.cjs': 'src/core/sync/sync-statefile.cjs',
  'core/sync/sync-session.cjs': 'src/core/sync/sync-session.cjs',
  'core/sync/sync-merge.cjs': 'src/core/sync/sync-merge.cjs',
  'core/sync/sync-runtime.cjs': 'src/core/sync/sync-runtime.cjs',
  'core/media/media-identity.cjs': 'src/core/media/media-identity.cjs',
  'core/bilibili/urls.cjs': 'src/core/bilibili/urls.cjs',
  'core/media/mp4-sidx.cjs': 'src/core/media/mp4-sidx.cjs',
  'core/bilibili/bilibili-resolve.cjs': 'src/core/bilibili/bilibili-resolve.cjs',
  'core/bilibili/bilibili-runtime.cjs': 'src/core/bilibili/bilibili-runtime.cjs',
  'core/transfer/library-share.cjs': 'src/core/transfer/library-share.cjs',
  'core/transfer/import-identity.cjs': 'src/core/transfer/import-identity.cjs',
  'core/library/auto-lists.cjs': 'src/core/library/auto-lists.cjs',
  'core/library/favorites-core.cjs': 'src/core/library/favorites-core.cjs',
  'core/playback/play-history.cjs': 'src/core/playback/play-history.cjs',
  'core/library/library-audit.cjs': 'src/core/library/library-audit.cjs',
  'core/library/auto-list-settings.cjs': 'src/core/library/auto-list-settings.cjs',
  'core/library/trash.cjs': 'src/core/library/trash.cjs',
  'core/media/title-cleanup.cjs': 'src/core/media/title-cleanup.cjs',
  'core/media/thumbnail-rule.cjs': 'src/core/media/thumbnail-rule.cjs',
  'core/media/shared-cover.cjs': 'src/core/media/shared-cover.cjs',
  'core/playback/queue.cjs': 'src/core/playback/queue.cjs',
  'ui/library-tree.js': 'src/ui/library-tree.js',
  'ui/library-search.js': 'src/ui/library-search.js',
  'ui/entry-view.js': 'src/ui/entry-view.js',
  'runtime/prelude.js': 'shared/runtime/prelude.js',
  'runtime/fixture-runner.js': 'shared/runtime/fixture-runner.js'
};
function Resolve(from, name) {
  if (!name.startsWith('.')) throw new Error(`端末APIへの依存（非相対のrequire）: ${name} in ${from}`);
  const resolved = path.posix.normalize(path.posix.join(path.posix.dirname(from), name));
  if (!Object.prototype.hasOwnProperty.call(MODULES, resolved)) throw new Error(`許可リスト外のモジュール: ${resolved} (from ${from})`);
  return resolved;
}
function Build(options = {}) {
  const parts = [];
  for (const [virtual, file] of Object.entries(MODULES)) {
    const source = fs.readFileSync(path.join(ROOT, file), 'utf8').replace(/^﻿/, '');
    for (const match of source.matchAll(/\brequire\(\s*(['"])([^'"]+)\1\s*\)/g)) Resolve(virtual, match[2]);
    // 期待値生成用（native）：Node本来のWeb APIを使い、polyfillの代わりにする。
    const body = options.native && virtual === 'runtime/prelude.js'
      ? 'module.exports = { URL: globalThis.URL, atob: globalThis.atob, structuredClone: globalThis.structuredClone };'
      : source;
    parts.push(`${JSON.stringify(virtual)}: function (module, exports, require, URL, atob, structuredClone) {\n${body}\n}`);
  }
  return `'use strict';
// 生成物：scripts/build-shared-bundle.cjs。直接編集しない。
(function (global) {
  var defs = {
${parts.join(',\n')}
  };
  var cache = {};
  function normalize(from, name) {
    var out = from.split('/').slice(0, -1);
    name.split('/').forEach(function (part) { if (part === '..') out.pop(); else if (part !== '.' && part !== '') out.push(part); });
    return out.join('/');
  }
  function load(name) {
    if (cache[name]) return cache[name].exports;
    if (!Object.prototype.hasOwnProperty.call(defs, name)) throw new Error('unknown module: ' + name);
    var module = { exports: {} }; cache[name] = module;
    var prelude = name === 'runtime/prelude.js' ? null : load('runtime/prelude.js');
    var req = function (request) { return load(normalize(name, request)); };
    var args = prelude ? [prelude.URL, prelude.atob, prelude.structuredClone] : [undefined, undefined, undefined];
    defs[name].apply(module.exports, [module, module.exports, req].concat(args));
    return module.exports;
  }
  function runner() { return load('runtime/fixture-runner.js'); }
  global.FavecusCore = {
    load: load,
    RunCases: function (json) { return runner().RunCases(json); },
    Observe: function (json) { return runner().Observe(json); },
    Bench: function (json) { return runner().Bench(json); },
    MediaKeys: function (json) { return runner().MediaKeys(json); },
    LibraryOpen: function (json) { return runner().LibraryOpen(json); },
    LibraryApply: function (json) { return runner().LibraryApply(json); },
    QueueStart: function (json) { return runner().QueueStart(json); },
    QueueMove: function (json) { return runner().QueueMove(json); },
    QueueSync: function (json) { return runner().QueueSync(json); },
    QueuePeek: function (json) { return runner().QueuePeek(json); },
    QueueList: function (json) { return runner().QueueList(json); },
    ArrangeEntries: function (json) { return runner().ArrangeEntries(json); },
    Search: function (json) { return runner().Search(json); },
    ListSearch: function (json) { return runner().ListSearch(json); },
    SongPlaces: function (json) { return runner().SongPlaces(json); },
    AutoLists: function (json) { return runner().AutoLists(json); },
    QueueReorder: function (json) { return runner().QueueReorder(json); },
    QueueJump: function (json) { return runner().QueueJump(json); },
    QueueJumpHistory: function (json) { return runner().QueueJumpHistory(json); },
    QueueInsert: function (json) { return runner().QueueInsert(json); },
    QueueRemove: function (json) { return runner().QueueRemove(json); },
    QueueClear: function (json) { return runner().QueueClear(json); },
    PlaylistPath: function (json) { return runner().PlaylistPath(json); },
    LedgerOpen: function (json) { return runner().LedgerOpen(json); },
    Audit: function (json) { return runner().Audit(json); },
    HistoryAdd: function (json) { return runner().HistoryAdd(json); },
    HistoryKeys: function (json) { return runner().HistoryKeys(json); },
    HistoryOpen: function (json) { return runner().HistoryOpen(json); },
    HistoryAddState: function (json) { return runner().HistoryAddState(json); },
    HistoryClear: function (json) { return runner().HistoryClear(json); },
    HistoryMerge: function (json) { return runner().HistoryMerge(json); },
    HistorySyncState: function (json) { return runner().HistorySyncState(json); },
    HistoryMigrateAliases: function (json) { return runner().HistoryMigrateAliases(json); },
    FavoritesOpen: function (json) { return runner().FavoritesOpen(json); },
    FavoritesSet: function (json) { return runner().FavoritesSet(json); },
    FavoritesMerge: function (json) { return runner().FavoritesMerge(json); },
    FavoritesSyncState: function (json) { return runner().FavoritesSyncState(json); },
    FavoritesMigrateAliases: function (json) { return runner().FavoritesMigrateAliases(json); },
    AutoListSettingsNormalize: function (json) { return runner().AutoListSettingsNormalize(json); },
    LedgerStats: function (json) { return runner().LedgerStats(json); },
    LedgerCounts: function (json) { return runner().LedgerCounts(json); },
    LedgerIncrement: function (json) { return runner().LedgerIncrement(json); },
    LedgerTransferKey: function (json) { return runner().LedgerTransferKey(json); },
    LedgerReset: function (json) { return runner().LedgerReset(json); },
    LedgerMerge: function (json) { return runner().LedgerMerge(json); },
    LedgerSyncState: function (json) { return runner().LedgerSyncState(json); },
    PlayBegin: function (json) { return runner().PlayBegin(json); },
    PlayObserve: function (json) { return runner().PlayObserve(json); },
    PlayStop: function (json) { return runner().PlayStop(json); },
    BiliResolve: function (json) { return runner().BiliResolveAsync(json); },
    BiliProfile: function (json) { return runner().BiliProfile(json); },
    BiliInfo: function (json) { return runner().BiliInfoAsync(json); },
    SyncOpen: function (json) { return runner().SyncOpen(json); },
    SyncEnable: function (json) { return runner().SyncEnable(json); },
    SyncCycle: function (json) { return runner().SyncCycle(json); },
    SyncUnblock: function (json) { return runner().SyncUnblock(json); },
    SyncChanged: function (json) { return runner().SyncChanged(json); },
    SyncReset: function (json) { return runner().SyncReset(json); },
    SyncState: function (json) { return runner().SyncState(json); },
    SyncValidate: function (json) { return runner().SyncValidate(json); },
    SyncSendCode: function (json) { return runner().SyncSendCode(json); },
    SyncVerifyCode: function (json) { return runner().SyncVerifyCode(json); },
    TransferPrepare: function (json) { return runner().TransferPrepare(json); },
    TransferImport: function (json) { return runner().TransferImport(json); },
    TransferFills: function (json) { return runner().TransferFills(json); },
    TransferExport: function (json) { return runner().TransferExport(json); }
  };
})(globalThis);
`;
}
if (require.main === module) {
  const out = path.join(ROOT, 'shared', 'dist', 'favecus-core.js');
  fs.mkdirSync(path.dirname(out), { recursive: true });
  fs.writeFileSync(out, Build());
  console.log(`wrote ${path.relative(ROOT, out)}`);
}
module.exports = { Build, MODULES };
