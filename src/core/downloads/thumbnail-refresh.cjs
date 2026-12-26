'use strict';
// 保存済みの曲のサムネイルを、今の規則（thumbnail-rule.cjs）で、裏で1曲ずつ選び直す（PC版）。
// ・画面と再生を止めない：計算は別スレッド。保存・取り込みの間は待つ。途中で終了しても、次の起動で続きから行う。
// ・先に新しい画像を用意してから差し替える。取得や選び直しに失敗した曲は、今の画像を残す。
// ・公開されている動画のサムネイルを表紙にしていない曲（先頭コマで保存されたもの）だけ、間隔をあけて1件ずつ取得する。
//   制限の応答があればすぐに（曲の保存中に受けたものも含む）、通信の失敗は表紙・場面のどちらかで続けて3回で、その起動中の問い合わせをやめ、保存済みのファイルだけで選ぶ。
//   取得できなかった曲（wait）は、次の起動でもう一度確かめる。同じ動画を、1回の起動で2度は問い合わせない。
// ・動画の中の場面を選んだ曲は、その1場面だけを、保存した画質より高画質な配信（1080pまで）から取り出す。
//   今は取得できないときは、保存したファイルから取り出しておき（rough＝場面の時刻、crop＝切り抜く範囲）、次の起動で高画質の画像に替える。
const { ParseBilibili } = require('../bilibili/urls.cjs');
const { CoverURL } = require('../bilibili/bilibili-resolve.cjs');
const { THUMBNAIL_RULE } = require('../media/thumbnail-rule.cjs');
const { SHARP_HEIGHT, IsEnlargedFrame, IsOfficialCover, IsPublishedImage } = require('../media/dash-frame.cjs');
const { COVER_VIEW, SceneView, ViewScene, SameView } = require('../media/shared-cover.cjs');

const COVER_INTERVAL_MS = 4000, SONG_INTERVAL_MS = 500, RETRY_MS = 30000, MARK_BATCH = 20, MAX_FAILURES = 2, MAX_NETWORK_FAILURES = 3;
const GONE = new Set([-400, -403, -404, 62002, 62004, 62012]); // 削除・非公開など、待っても表紙を取得できないもの
const NO_IMAGE = new Set([400, 403, 404, 410]);

class ThumbnailRefresh {
  // pick：ThumbnailPicker の Pick。extract(file, seconds, crop)：保存した動画から1場面。details(videoId)：動画の情報。loadImage(url)：画像（data URL）。sharp({ record, details, seconds, crop, reference, signal })：高画質の配信からの1場面（なければ null）。report(error)：高画質の配信から取得できなかった理由。changed(record)：画像が替わった通知。
  // shared(record)：ほかの端末が選んだ、まだこの曲に反映していない決定（shared-cover-store.cjs の For。なければ null）。decided(end)：この端末で1曲を決め終えた通知（end：続けて行う分が終わった）。ready()：始める前に待つもの（先に、ほかの端末の決定を受け取る）。
  constructor({ library, pick, extract, details, loadImage, sharp = null, report = () => {}, changed = () => {}, shared = () => null, decided = () => {}, ready = async () => {}, coverInterval = COVER_INTERVAL_MS, songInterval = SONG_INTERVAL_MS, retry = RETRY_MS }) {
    Object.assign(this, { library, pick, extract, details, loadImage, sharp, report, changed, shared, decided, ready, coverInterval, songInterval, retry });
    this.first = new Set(); this.failures = new Map(); this.marks = []; this.asked = new Set(); this.askedScene = new Set(); this.later = new Map(); this.networkOff = false; this.networkFailures = { cover: 0, scene: 0 }; this.halted = false; this.nextRequest = 0; this.known = null; this.controller = new AbortController(); this.running = null; this.timer = null;
  }
  get closed() { return this.controller.signal.aborted; }
  Busy() { const { library } = this; return !!(library.controller || library.importing || library.organizing || library.migrationDone || library.indexError); }
  Start(delay = 0) {
    if (this.closed || this.halted || this.running || this.timer) return;
    this.timer = setTimeout(() => { this.timer = null; void this.Run(); }, delay); this.timer.unref?.();
  }
  // 画面に出ている曲を先に行う。
  Prefer(record) { if (record && !this.Settled(record)) { this.first.delete(record.token); this.first.add(record.token); while (this.first.size > 60) this.first.delete(this.first.values().next().value); } }
  // 今の規則で決め終えているか。音声と画像を共有していて、音声の側だけで決めた動画は、まだ中を調べていない。
  Judged(record) { const pick = record.thumbnailPick; return pick?.rule === THUMBNAIL_RULE && (record.kind !== 'video' || pick.scanned === true); }
  Settled(record) {
    const shared = this.shared(record); if (shared) return SameView(this.later.get(record.token), shared.view); // ほかの端末と同じ画像にする作業が残っている
    if (!this.Judged(record)) return false;
    const { wait, rough } = record.thumbnailPick;
    return this.networkOff || !(wait && !this.asked.has(record.url) || rough !== undefined && this.sharp && !this.askedScene.has(record.url));
  }
  Next() {
    const waiting = new Set(this.marks.flatMap(({ seen }) => [seen.token, seen.thumbnail?.file || seen.token])); // 画像を共有する音声にも、同じ印が付く
    const open = record => record && !waiting.has(record.token) && !waiting.has(record.thumbnail?.file) && !this.Settled(record) && (this.failures.get(record.token) || 0) < MAX_FAILURES;
    for (const token of [...this.first].reverse()) { this.first.delete(token); const record = this.library.records.get(token); if (open(record)) return record; }
    const records = [...this.library.records.values()];
    return records.find(record => record.kind === 'video' && open(record)) || records.find(open) || null; // 動画の結果は、画像を共有する音声にも反映される
  }
  Run() {
    if (this.closed || this.running) return this.running;
    this.running = (async () => {
      await this.ready(); // this.running に入ってから始める（すぐ終わっても、終わりの印が上書きされないように）
      let again = false;
      try {
        while (!this.closed && !this.halted) {
          if (this.Busy()) { again = true; break; }
          if (this.library.limited) this.networkOff = true; // 曲の保存中に、制限の応答があった
          const record = this.Next(); if (!record) break;
          try { await this.Refresh(record); }
          catch { if (this.closed) break; if (this.Busy()) continue; /* 保存・取り込みが始まっただけなので、終わってからやり直す */ this.failures.set(record.token, (this.failures.get(record.token) || 0) + 1); }
          if (this.marks.length >= MARK_BATCH) this.Flush();
          await this.Wait(this.songInterval);
        }
      } finally { this.Flush(); this.running = null; this.decided(true); }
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
    try { this.library.MarkCovers(items); } catch { this.halted = true; /* 保存一覧に書き込めない。続けても同じ曲を調べ直すだけなので、次の起動まで止める */ }
  }
  // 公開されている動画のサムネイルを、表紙として取り直す必要があるか。複数パートの動画は、全パート共通の画像になるため取り直さない。
  // again：記録のURLが公開されているサムネイルでも、今の画像はそれではない（引き伸ばした画像・まだ確かめられていない曲）。
  NeedsCover(record, again = false) {
    if (!again && /\/bfs\/archive\//.test(record.thumbnailURL || '')) return false;
    const video = ParseBilibili(record.url); if (video.part > 1) return false;
    for (const other of this.library.records.values()) if (other.url !== record.url) { try { const saved = ParseBilibili(other.url); if (saved.videoId === video.videoId && saved.part !== video.part) return false; } catch {} }
    return true;
  }
  // 前の問い合わせから間隔をあける。
  async Turn() {
    await this.Wait(Math.max(0, this.nextRequest - Date.now())); this.controller.signal.throwIfAborted();
    this.nextRequest = Date.now() + this.coverInterval;
  }
  // 戻り値：{ url, image }（取り直した表紙）・{ wait: true }（今は確かめられない）・null（今の画像が表紙）。
  async Cover(record, enlarged = false) {
    const again = enlarged || record.thumbnailPick?.wait === true;
    if (!this.NeedsCover(record, again)) return null;
    if (this.networkOff || this.asked.has(record.url)) return { wait: true };
    this.asked.add(record.url); this.known = { url: record.url, details: null, gone: false };
    await this.Turn();
    const video = ParseBilibili(record.url); let url;
    try { const details = await this.details(video.videoId); this.known.details = details; url = CoverURL(details, details.pages.find(page => page.page === video.part)); }
    catch (error) { this.known.gone = GONE.has(error?.apiCode); return this.known.gone ? null : this.NetworkFailed(error, 'cover', error?.apiCode !== undefined); }
    if (!url || url === record.thumbnailURL && !again) { this.networkFailures.cover = 0; return null; }
    try { const image = await this.loadImage(url); this.networkFailures.cover = 0; return { url, image }; }
    catch (error) {
      const unusable = error?.httpStatus ? NO_IMAGE.has(error.httpStatus) : /^サムネイル/.test(error?.message || ''); // 画像がない・形式や大きさが合わない
      return unusable ? null : this.NetworkFailed(error, 'cover');
    }
  }
  // 選んだ場面を、保存した画質より高画質な配信から取り出す。reference：今ある画質での、同じ場面の画像。戻り値：{ image }・{ wait: true }（今は取得できない）・null（高画質の配信がない）。
  async Sharpen(record, { seconds, crop = null }, reference) {
    if (!this.sharp || Number(record.height) >= SHARP_HEIGHT) return null;
    if (this.networkOff || this.askedScene.has(record.url)) return { wait: true };
    this.askedScene.add(record.url);
    const { signal } = this.controller, known = this.known?.url === record.url ? this.known : null;
    if (known && !known.details) return known.gone ? null : { wait: true }; // 表紙の確認で、動画の情報を取得できなかった曲
    let details = known?.details;
    try {
      if (!details) { await this.Turn(); details = await this.details(ParseBilibili(record.url).videoId); }
      await this.Turn();
      const image = await this.sharp({ record, details, seconds, crop, reference, signal }); this.networkFailures.scene = 0;
      return image ? { image } : null;
    } catch (error) {
      signal.throwIfAborted(); this.report(error);
      // 動画の情報は取得できて、配信だけがエラーコード付きで断られたときは、その動画だけの事情（会員限定など）もあるため、続けて失敗したときに止める。
      return GONE.has(error?.apiCode) ? null : this.NetworkFailed(error, 'scene', !details && error?.apiCode !== undefined);
    }
  }
  // stop：動画の情報の取得が、エラーコード付きで断られたとき（制限の可能性がある）。
  NetworkFailed(error, kind, stop = false) {
    if (stop || error?.stopBatch || ++this.networkFailures[kind] >= MAX_NETWORK_FAILURES) this.networkOff = true;
    return { wait: true };
  }
  async Refresh(record) {
    const { library, controller: { signal } } = this, saved = library.File(record.token);
    if (!saved) throw new Error('保存済みのファイルがありません。');
    const file = record.kind === 'video' ? saved.path : null, current = library.Cover(record.token), judged = this.Judged(record), old = record.thumbnailPick && record.thumbnailPick.rule !== THUMBNAIL_RULE;
    const enlarged = IsEnlargedFrame(record, current), shared = this.shared(record), kept = record.thumbnailPick?.declined ? { declined: record.thumbnailPick.declined } : {};
    if (shared) {
      const result = await this.Adopt(record, shared, { file, current: enlarged ? null : current });
      if (result === 'later') this.later.set(record.token, shared.view);
      if (result === 'done' || result === 'later' && current) return; // 画像がまだない曲は、今は自分で選んでおく
      if (result === 'unusable') kept.declined = shared.view; // 印は、下で自分の決定といっしょに残す
    }
    const official = judged && !record.thumbnailPick.wait ? null : await this.Cover(record, enlarged || old); // 前の規則で選んだ画像は、動画の場面のこともある
    if (judged && !official?.image) { // 表紙の確認か、高画質の場面の取得だけが残っていた曲：今も取得できなければ、前回の結果のまま
      const { rule, wait, rough, crop, ...pick } = record.thumbnailPick, local = rough === undefined ? null : file ? await this.extract(file, rough, crop) : current;
      const better = local ? await this.Sharpen(record, { seconds: rough, crop }, local) : null;
      if (official?.wait) pick.wait = true;
      if (better?.wait) Object.assign(pick, { rough }, crop && { crop });
      // 高画質の配信がない：あとから動画を保存した曲は、保存したファイルのほうが高画質なこともあるため、同じ場面を作り直す。
      const image = better ? better.image : file ? local : null;
      if (image) await this.Replace(record, image, { pick: { ...pick, ...kept } });
      else if (pick.wait !== wait || pick.rough !== rough || shared) this.marks.push({ seen: record, pick: { ...pick, ...kept } });
      if (!official?.wait) this.decided();
      return;
    }
    const cover = official?.image || (enlarged ? null : current);
    const chosen = await this.pick({ image: cover, official: !!official?.image || IsOfficialCover(record), file, duration: record.duration || 0, signal });
    const pick = { found: chosen.found, scanned: !!file, ...(official?.wait ? { wait: true } : {}), ...kept };
    let image = official?.image || null; if (image) pick.view = COVER_VIEW;
    if (chosen.use === 'scene') {
      const local = await this.extract(file, chosen.seconds, chosen.crop), better = await this.Sharpen(record, chosen, local);
      if (better?.wait) Object.assign(pick, { rough: chosen.seconds }, chosen.crop && { crop: chosen.crop });
      image = better?.image || local; pick.scene = true; pick.view = SceneView(chosen.seconds, chosen.crop);
    }
    // 取り直した表紙にも動画の中にも、題名も人物も見つからないとき：表紙が不良か、今の画像で分かるなら、今の画像を残す。
    if (image && chosen.use !== 'scene' && !chosen.found && current) {
      const now = chosen.flat ? null : await this.pick({ image: current, signal });
      if (!now || now.found) { image = null; pick.found = now?.found || null; delete pick.view; }
    }
    signal.throwIfAborted(); if (!pick.wait) this.decided();
    if (!image) { // 画像が前のままなら、場面の印と取得待ちの印も残す
      const { rough, crop, scene, view = !official?.image && this.Published(record, enlarged ? null : current) ? COVER_VIEW : undefined } = record.thumbnailPick || {}; if (view) pick.view = view;
      this.marks.push({ seen: record, pick: { ...pick, ...(rough === undefined ? {} : { rough, ...(crop ? { crop } : {}) }), ...(scene || enlarged ? { scene: true } : {}) } }); return;
    }
    await this.Replace(record, image, { url: official?.url || null, pick });
  }
  // 今の画像が、公開されているサムネイルだと確かめられるか。
  Published(record, current) { return !!current && IsOfficialCover(record) && (SameView(record.thumbnailPick?.view, COVER_VIEW) || IsPublishedImage(current)); }
  // ほかの端末が選んだ決定（shared）と同じ画像にする。動画の中は調べない。
  // 戻り値：'done'・'later'（今は取得できない。画像はそのままにして、次の起動でもう一度試す）・'unusable'（この端末では同じ画像を作れない。自分で選ぶ）。
  async Adopt(record, { grade, view }, { file, current }) {
    const pick = { found: null, scanned: grade === 1, view }, own = record.thumbnailPick;
    if (current && own?.rule === THUMBNAIL_RULE && SameView(own.view, view)) { const { wait, ...rest } = own; this.marks.push({ seen: record, pick: { ...rest, scanned: pick.scanned } }); return 'done'; } // すでに同じ場面
    if (view.at === null) {
      if (this.Published(record, current)) { this.marks.push({ seen: record, pick }); return 'done'; }
      const official = await this.Cover(record, true);
      if (!official?.image) return official ? 'later' : 'unusable';
      await this.Replace(record, official.image, { url: official.url, pick }); return 'done';
    }
    const { seconds, crop } = ViewScene(view);
    if (file && Number(record.duration) > 0 && seconds > Number(record.duration) + 1) return 'unusable'; // 長さの違う動画
    let local = null;
    if (file) {
      try { local = await this.extract(file, seconds, crop); }
      catch (error) { if (this.closed || this.Busy() || !this.failures.get(record.token)) throw error; return 'unusable'; } // 1回目は、あとでもう一度試す
    }
    const better = await this.Sharpen(record, { seconds, crop }, local);
    if (!local && !better?.image) return better ? 'later' : 'unusable';
    await this.Replace(record, better?.image || local, { pick: { ...pick, scene: true, ...(better?.wait ? { rough: seconds, ...(crop ? { crop } : {}) } : {}) } });
    return 'done';
  }
  async Replace(record, image, options) {
    this.controller.signal.throwIfAborted();
    if (!await this.library.ReplaceCover(record, image, options)) throw new Error('保存データが更新されたため、あとでもう一度選び直します。');
    this.changed(this.library.records.get(record.token) || record);
  }
  Close() { this.controller.abort(new Error('終了します。')); clearTimeout(this.timer); this.Flush(); }
}
module.exports = { ThumbnailRefresh, COVER_INTERVAL_MS };
