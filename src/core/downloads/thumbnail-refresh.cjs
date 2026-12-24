'use strict';
// 保存済みの曲のサムネイルを、今の規則（thumbnail-rule.cjs）で、裏で1曲ずつ選び直す（PC版）。
// ・画面と再生を止めない：計算は別スレッド。保存・取り込みの間は待つ。途中で終了しても、次の起動で続きから行う。
// ・先に新しい画像を用意してから差し替える。取得や選び直しに失敗した曲は、今の画像を残す。
// ・公開されている動画のサムネイルを表紙にしていない曲（先頭コマで保存されたもの）だけ、間隔をあけて1件ずつ取得する。
//   制限の応答・通信の失敗があれば、その起動中はもう問い合わせず、保存済みのファイルだけで選ぶ。取得できなかった曲（wait）は、次の起動でもう一度確かめる。
const { ParseBilibili } = require('../bilibili/urls.cjs');
const { CoverURL } = require('../bilibili/bilibili-resolve.cjs');
const { THUMBNAIL_RULE } = require('../media/thumbnail-rule.cjs');

const COVER_INTERVAL_MS = 4000, SONG_INTERVAL_MS = 500, RETRY_MS = 30000, MARK_BATCH = 20, MAX_FAILURES = 2;
const GONE = new Set([-400, -403, -404, 62002, 62004, 62012]); // 削除・非公開など、待っても表紙を取得できないもの

class ThumbnailRefresh {
  // pick：ThumbnailPicker の Pick。extract(file, seconds)：動画から1場面。details(videoId)：動画の情報。loadImage(url)：画像（data URL）。changed(record)：画像が替わった通知。
  constructor({ library, pick, extract, details, loadImage, changed = () => {}, coverInterval = COVER_INTERVAL_MS, songInterval = SONG_INTERVAL_MS, retry = RETRY_MS }) {
    Object.assign(this, { library, pick, extract, details, loadImage, changed, coverInterval, songInterval, retry });
    this.first = new Set(); this.failures = new Map(); this.marks = []; this.asked = new Set(); this.networkOff = false; this.nextRequest = 0; this.controller = new AbortController(); this.running = null; this.timer = null;
  }
  get closed() { return this.controller.signal.aborted; }
  Busy() { const { library } = this; return !!(library.controller || library.importing || library.migrationDone || library.indexError); }
  Start(delay = 0) {
    if (this.closed || this.running || this.timer) return;
    this.timer = setTimeout(() => { this.timer = null; void this.Run(); }, delay); this.timer.unref?.();
  }
  // 画面に出ている曲を先に行う。
  Prefer(record) { if (record && !this.Settled(record)) { this.first.delete(record.token); this.first.add(record.token); while (this.first.size > 60) this.first.delete(this.first.values().next().value); } }
  // 今の規則で決め終えているか。音声と画像を共有していて、音声の側だけで決めた動画は、まだ中を調べていない。
  Judged(record) { const pick = record.thumbnailPick; return pick?.rule === THUMBNAIL_RULE && !!(record.kind !== 'video' || pick.face || pick.scanned); }
  Settled(record) { return this.Judged(record) && !(record.thumbnailPick.wait && !this.networkOff && !this.asked.has(record.token)); }
  Next() {
    const waiting = new Set(this.marks.map(item => item.seen.token));
    const open = record => record && !waiting.has(record.token) && !this.Settled(record) && (this.failures.get(record.token) || 0) < MAX_FAILURES;
    for (const token of [...this.first].reverse()) { this.first.delete(token); const record = this.library.records.get(token); if (open(record)) return record; }
    const records = [...this.library.records.values()];
    return records.find(record => record.kind === 'video' && open(record)) || records.find(open) || null; // 動画の結果は、画像を共有する音声にも反映される
  }
  Run() {
    if (this.closed || this.running) return this.running;
    this.running = (async () => {
      await null; // this.running に入ってから始める（すぐ終わっても、終わりの印が上書きされないように）
      let again = false;
      try {
        while (!this.closed) {
          if (this.Busy()) { again = true; break; }
          const record = this.Next(); if (!record) break;
          try { await this.Refresh(record); }
          catch { if (this.closed) break; if (this.Busy()) continue; /* 保存・取り込みが始まっただけなので、終わってからやり直す */ this.failures.set(record.token, (this.failures.get(record.token) || 0) + 1); }
          if (this.marks.length >= MARK_BATCH) this.Flush();
          await this.Wait(this.songInterval);
        }
      } finally { this.Flush(); this.running = null; }
      if (again) this.Start(this.retry);
    })();
    return this.running;
  }
  Wait(ms) {
    return new Promise(resolve => {
      const { signal } = this.controller, end = () => { clearTimeout(timer); signal.removeEventListener('abort', end); resolve(); }, timer = setTimeout(end, ms);
      if (signal.aborted) end(); else signal.addEventListener('abort', end, { once: true });
    });
  }
  Flush() {
    if (!this.marks.length || this.Busy()) return;
    const items = this.marks; this.marks = [];
    try { this.library.MarkCovers(items); } catch { /* 印を付けられなければ、次の起動でもう一度調べる */ }
  }
  // 公開されている動画のサムネイルを、表紙として取り直す必要があるか。複数パートの動画は、全パート共通の画像になるため取り直さない。
  NeedsCover(record) {
    if (/\/bfs\/archive\//.test(record.thumbnailURL || '')) return false;
    const video = ParseBilibili(record.url); if (video.part > 1) return false;
    for (const other of this.library.records.values()) if (other.url !== record.url) { try { const saved = ParseBilibili(other.url); if (saved.videoId === video.videoId && saved.part !== video.part) return false; } catch {} }
    return true;
  }
  // 戻り値：{ url, image }（取り直した表紙）・{ wait: true }（今は確かめられない）・null（今の画像が表紙）。
  async Cover(record) {
    if (!this.NeedsCover(record)) return null;
    if (this.networkOff) return { wait: true };
    this.asked.add(record.token);
    await this.Wait(Math.max(0, this.nextRequest - Date.now())); this.controller.signal.throwIfAborted();
    this.nextRequest = Date.now() + this.coverInterval;
    const video = ParseBilibili(record.url); let url;
    try { const details = await this.details(video.videoId); url = CoverURL(details, details.pages.find(page => page.page === video.part)); }
    catch (error) { if (GONE.has(error?.apiCode)) return null; this.networkOff = true; return { wait: true }; }
    if (!url || url === record.thumbnailURL) return null;
    try { return { url, image: await this.loadImage(url) }; }
    catch (error) {
      if (error?.stopBatch) this.networkOff = true;
      const unusable = !error?.stopBatch && (error?.httpStatus || /^サムネイル/.test(error?.message || '')); // 画像がない・形式や大きさが合わない
      return unusable ? null : { wait: true };
    }
  }
  async Refresh(record) {
    const { library, controller: { signal } } = this, saved = library.File(record.token);
    if (!saved) throw new Error('保存済みのファイルがありません。');
    const current = library.Cover(record.token), official = await this.Cover(record);
    if (this.Judged(record) && !official?.image) { // 表紙の確認だけが残っていた曲：表紙が今も取得できなければ、前回の結果のまま
      if (!official?.wait) { const { rule, wait, ...pick } = record.thumbnailPick; this.marks.push({ seen: record, pick }); }
      return;
    }
    const cover = official?.image || current, file = record.kind === 'video' ? saved.path : null;
    const chosen = await this.pick({ image: cover, file, duration: record.duration || 0, signal });
    const pick = { face: chosen.face, scanned: !!file, ...(official?.wait ? { wait: true } : {}) };
    // 音声だけの曲は動画を調べられない。取り直した表紙に顔がなく、今の画像が使えるなら、今の画像を残す。
    const image = chosen.use === 'scene' ? await this.extract(file, chosen.seconds) : official?.image && (chosen.face || file && !chosen.flat || !current) ? official.image : null;
    signal.throwIfAborted();
    if (!image) { this.marks.push({ seen: record, pick }); return; }
    if (!await library.ReplaceCover(record, image, { url: official?.url || null, pick })) throw new Error('保存データが更新されたため、あとでもう一度選び直します。');
    this.changed(library.records.get(record.token) || record);
  }
  Close() { this.controller.abort(new Error('終了します。')); clearTimeout(this.timer); this.Flush(); }
}
module.exports = { ThumbnailRefresh, COVER_INTERVAL_MS };
