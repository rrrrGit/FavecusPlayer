'use strict';
// 再生回数・設定・お気に入り・再生履歴の同期（Windows版・iPhone版で共通。端末APIなし）。
// ライブラリの同期（sync-session.cjs）の後に、別の処理として動かす。失敗・テーブル未作成でも、ライブラリの同期には影響しない。
// adapter（端末側）：
//   Read / Apply / Pushed（再生回数：既存形。counts.* がなくてもそのまま動作）
//   favorites?: { Read() → { deviceId, cursor, rows }, Apply({ rows, cursor }), Pushed() }
//   history?:   { Read() → { deviceId, cursor, clearedAt, rows }, Apply({ rows, clearedAt, cursor }), Pushed() }
//   thumbnails?: { Read() → { deviceId, cursor }, Apply({ rows, cursor }), Rows() → 送る行 }
// repository：sync-supabase.cjs の PushCounts / PullCounts / GetPrefs / PutPrefs / PushFavorites / PullFavorites / PushHistory / PullHistory / GetHistoryState / PutHistoryState。
const FavCore = require('../library/favorites-core.cjs');

const FATAL_CODES = new Set(['auth', 'paused', 'offline']);
const IsFatal = error => !!error && FATAL_CODES.has(error.code);

async function SyncCountsBlock(countsAdapter, repository, isAborted) {
  if (isAborted?.()) return null;
  const local = await countsAdapter.Read();
  if (!local || isAborted?.()) return null;
  const remote = await repository.GetPrefs();
  if (isAborted?.()) return null;
  const epoch = Math.max(local.epoch, remote ? remote.epoch : 0);
  // 設定は、新しい時刻の方が勝つ（同じなら、この端末のまま）
  const remoteWins = !!remote && remote.at > local.prefs.at;
  const localHasShuffle = typeof local.prefs?.shuffle === 'boolean';
  const localShuffleAt = Number.isFinite(local.prefs?.shuffleAt) && local.prefs.shuffleAt >= 0 ? Math.floor(local.prefs.shuffleAt) : 0;
  const remoteHasShuffle = !!remote && remote.hasShuffle !== false && typeof remote.shuffle === 'boolean';
  const remoteShuffleAt = remoteHasShuffle && Number.isFinite(remote.shuffleAt) && remote.shuffleAt >= 0 ? Math.floor(remote.shuffleAt) : 0;
  const remoteShuffleWins = remoteHasShuffle && remoteShuffleAt > localShuffleAt;
  const prefs = {
    weighted: remoteWins ? remote.weighted : local.prefs.weighted,
    at: remoteWins ? remote.at : local.prefs.at,
    ...(remoteHasShuffle || localHasShuffle ? {
      shuffle: remoteShuffleWins ? remote.shuffle : (localHasShuffle ? local.prefs.shuffle : remote.shuffle),
      shuffleAt: remoteShuffleWins ? remoteShuffleAt : (localHasShuffle ? localShuffleAt : remoteShuffleAt)
    } : {})
  };
  const applyPrefs = (remoteWins || remoteShuffleWins) ? {
    ...(remoteWins ? { weighted: remote.weighted, at: remote.at } : { weighted: local.prefs.weighted, at: local.prefs.at }),
    ...(remoteShuffleWins ? { shuffle: remote.shuffle, shuffleAt: remoteShuffleAt } : {})
  } : null;
  const pulled = await repository.PullCounts(local.cursor, local.deviceId);
  if (isAborted?.()) return null;
  await countsAdapter.Apply({ rows: pulled.rows, epoch, cursor: pulled.cursor, prefs: applyPrefs });
  if (isAborted?.()) return null;
  if (local.rows.length) await repository.PushCounts(local.deviceId, local.rows);
  if (isAborted?.()) return null;
  const needPushShuffle = localHasShuffle && (!remote || (remote.hasShuffle !== false && !remoteShuffleWins && localShuffleAt > remoteShuffleAt));
  if (!remote || local.epoch > remote.epoch || (!remoteWins && local.prefs.at > (remote ? remote.at : 0)) || needPushShuffle) {
    await repository.PutPrefs({ epoch, ...prefs });
  }
  if (isAborted?.()) return null;
  await countsAdapter.Pushed();
  return { pushed: local.rows.length, pulled: pulled.rows.length, epoch };
}

async function SyncFavoritesBlock(favAdapter, repository, isAborted) {
  if (isAborted?.()) return null;
  const local = await favAdapter.Read();
  if (!local || isAborted?.()) return null;
  const pulled = await repository.PullFavorites(local.cursor);
  if (isAborted?.()) return null;
  await favAdapter.Apply({ rows: pulled.rows, cursor: pulled.cursor });
  if (isAborted?.()) return null;
  const pulledMap = new Map();
  for (const row of pulled.rows) pulledMap.set(row.key, row);
  const toPush = (local.rows || []).filter(row => {
    const remote = pulledMap.get(row.key);
    return !remote || FavCore.Newer(row, remote);
  });
  if (toPush.length) await repository.PushFavorites(local.deviceId, toPush);
  if (isAborted?.()) return null;
  await favAdapter.Pushed();
  return { pushed: toPush.length, pulled: pulled.rows.length };
}

async function SyncHistoryBlock(histAdapter, repository, isAborted) {
  if (isAborted?.()) return null;
  const local = await histAdapter.Read();
  if (!local || isAborted?.()) return null;
  const remoteState = await repository.GetHistoryState();
  if (isAborted?.()) return null;
  let remoteCleared = remoteState ? remoteState.clearedAt : 0;
  const pulled = await repository.PullHistory(local.cursor);
  if (isAborted?.()) return null;
  let skips = null;
  if (Number.isSafeInteger(local.skipCursor)) {
    try { skips = await repository.PullHistory(local.skipCursor, true); }
    catch (error) {
      // 旧スキーマでは表示履歴だけ同期し、次回もスキップ時刻を全件照合する。
      if (error.code !== 'missing') throw error;
    }
    if (isAborted?.()) return null;
  }
  const afterState = await repository.GetHistoryState();
  if (isAborted?.()) return null;
  if (afterState && afterState.clearedAt > remoteCleared) remoteCleared = afterState.clearedAt;
  const clearedAt = Math.max(local.clearedAt || 0, remoteCleared);
  await histAdapter.Apply({ rows: pulled.rows, clearedAt, cursor: pulled.cursor,
    ...(skips ? { skipRows: skips.rows, skipCursor: skips.cursor } : { retrySkips: true }) });
  if (isAborted?.()) return null;
  function newer(rows, remote) {
    const latest = new Map();
    for (const row of remote) latest.set(row.key, Math.max(row.at, latest.get(row.key) || 0));
    return (rows || []).filter(row => row.at > clearedAt && row.at > (latest.get(row.key) || 0));
  }
  const toPush = newer(local.rows, pulled.rows);
  const skipPush = skips ? newer(local.skipRows, skips.rows) : [];
  if ((local.clearedAt || 0) > remoteCleared) await repository.PutHistoryState({ clearedAt: local.clearedAt });
  if (isAborted?.()) return null;
  if (toPush.length) await repository.PushHistory(local.deviceId, toPush);
  if (isAborted?.()) return null;
  if (skipPush.length) await repository.PushHistory(local.deviceId, skipPush, true);
  if (isAborted?.()) return null;
  await histAdapter.Pushed();
  return { pushed: toPush.length, pulled: pulled.rows.length, clearedAt };
}

async function SyncTitleWordsBlock(wordsAdapter, repository, isAborted) {
  if (isAborted?.()) return null;
  const local = await wordsAdapter.Read();
  if (!local || isAborted?.()) return null;
  const localWords = Array.isArray(local.words) ? local.words : [];
  const localAt = Number.isFinite(local.at) && local.at >= 0 ? Math.floor(local.at) : 0;
  const remote = await repository.GetTitleWords();
  if (isAborted?.()) return null;
  let result = { pushed: 0, pulled: 0, at: localAt };
  if (remote && remote.at > localAt) {
    await wordsAdapter.Apply({ words: remote.words, at: remote.at });
    if (isAborted?.()) return null;
    result = { pushed: 0, pulled: remote.words.length, at: remote.at };
  } else if ((!remote && (localAt > 0 || localWords.length > 0)) || (!!remote && localAt > remote.at)) {
    const sendAt = localAt > 0 ? localAt : 1;
    await repository.PutTitleWords({ words: localWords, at: sendAt });
    if (isAborted?.()) return null;
    if (sendAt !== localAt) await wordsAdapter.Apply({ words: localWords, at: sendAt });
    result = { pushed: localWords.length, pulled: 0, at: sendAt };
  }
  if (typeof wordsAdapter.Pushed === 'function') await wordsAdapter.Pushed();
  return result;
}

// サムネイルに選んだ場面。先に受け取ってから、サーバーにまだない（または、より優先される）この端末の決定だけを送る。
// 送る行は毎回、手元の決定と受け取り済みの決定の差から求める（送った印は持たない。送った行も次に受け取り、そこで差がなくなる）。
async function SyncThumbnailsBlock(adapter, repository, isAborted) {
  if (isAborted?.()) return null;
  const local = await adapter.Read();
  if (!local || isAborted?.()) return null;
  const pulled = await repository.PullThumbnails(local.cursor);
  if (isAborted?.()) return null;
  if (pulled.cursor !== local.cursor) await adapter.Apply({ rows: pulled.rows, cursor: pulled.cursor });
  if (isAborted?.()) return null;
  const rows = await adapter.Rows() || [];
  if (isAborted?.()) return null;
  if (rows.length) await repository.PushThumbnails(local.deviceId, rows);
  return { pushed: rows.length, pulled: pulled.rows.length };
}

async function SyncExtras(adapter, repository, options = {}) {
  const isAborted = typeof options.isAborted === 'function' ? options.isAborted : null;
  const summary = {};
  const errors = [];
  let missing = false;
  const run = async (name, fn) => {
    if (isAborted?.()) return null;
    try {
      const result = await fn();
      if (!result) return null;
      if (name === 'counts') Object.assign(summary, result);
      else summary[name] = result;
    } catch (error) {
      if (IsFatal(error)) return { fatal: error };
      if (error && error.code === 'missing') missing = true;
      errors.push(String(error && error.message || error));
    }
    return null;
  };
  if (adapter && typeof adapter.Read === 'function') {
    const failed = await run('counts', () => SyncCountsBlock(adapter, repository, isAborted));
    if (failed) return { ok: false, missing: false, error: String(failed.fatal && failed.fatal.message || failed.fatal) };
  }
  if (adapter && adapter.favorites) {
    const failed = await run('favorites', () => SyncFavoritesBlock(adapter.favorites, repository, isAborted));
    if (failed) return { ok: false, missing: false, ...summary, error: String(failed.fatal && failed.fatal.message || failed.fatal) };
  }
  if (adapter && adapter.history) {
    const failed = await run('history', () => SyncHistoryBlock(adapter.history, repository, isAborted));
    if (failed) return { ok: false, missing: false, ...summary, error: String(failed.fatal && failed.fatal.message || failed.fatal) };
  }
  if (adapter && adapter.titleWords) {
    const failed = await run('titleWords', () => SyncTitleWordsBlock(adapter.titleWords, repository, isAborted));
    if (failed) return { ok: false, missing: false, ...summary, error: String(failed.fatal && failed.fatal.message || failed.fatal) };
  }
  if (adapter && adapter.thumbnails) {
    const failed = await run('thumbnails', () => SyncThumbnailsBlock(adapter.thumbnails, repository, isAborted));
    if (failed) return { ok: false, missing: false, ...summary, error: String(failed.fatal && failed.fatal.message || failed.fatal) };
  }
  if (isAborted?.()) return { ok: false, aborted: true, missing, ...summary, error: '同期は中断されました。' };
  if (errors.length) return { ok: false, missing, ...summary, error: errors[0] };
  return { ok: true, ...summary };
}

module.exports = { SyncExtras };
