'use strict';
const fs = require('node:fs');
const path = require('node:path');
const { createHash, randomUUID } = require('node:crypto');
const { setTimeout: delay } = require('node:timers/promises');
const { ParseBilibili } = require('../bilibili/urls.cjs');
const { DownloadIdentity, VideoIdentity } = require('../media/media-identity.cjs');
const { LibraryMediaKey } = require('../library/library-identity.cjs');
const { DeviceMediaList } = require('../media/device-media.cjs');
const { BilibiliDownloadSource } = require('../bilibili/bilibili-download.cjs');
const { DownloadStream, Assemble } = require('./download-transfer.cjs');
const { RemoteImage, ImageData, ImageURL } = require('../media/thumbnail.cjs');
const { THUMBNAIL_RULE } = require('../media/thumbnail-rule.cjs');
const { IsEnlargedFrame } = require('../media/dash-frame.cjs');
const { DownloadSelection, EstimateKey, EstimateDownloads, LiveEstimate, PlanBytes, AvailableBytes, JobTiming } = require('./download-estimate.cjs');
const { SafeName, SharedFolder, TrackFile } = require('./offline-layout.cjs');
const { DownloadDiagnostic, IsStopBatchError } = require('./download-errors.cjs');
const { MigrateShared } = require('./offline-migration.cjs');
const { OrganizeAudio, DuplicateAudioSummary } = require('./duplicate-audio.cjs');
const { OfflineCleanup, ValidateCleanup } = require('./offline-cleanup.cjs');
const { Marks, ListTarget, SavedSummary, RemoveSaved } = require('./saved-removal.cjs');
const Token = /^[a-f0-9]{64}\.(mp4|m4a)$/;
const DEFAULT_MAX_RETRIES = 4;
const DEFAULT_RETRY_DELAY_MS = 5000;
const Key = (url, kind) => createHash('sha256').update(DownloadIdentity(url, kind).key).digest('hex');
// HTTP 403・5xx・一時通信障害のみ通常手順のまま待機再試行する。認証切れ・レート制限・空き容量/権限エラー・保護動画は再試行しない。
function ShouldRetryDownload(error, stage = '') {
  if (!error || IsStopBatchError(error, stage)) return false;
  if (['ENAMETOOLONG', 'EINVAL', 'ENOENT'].includes(error.code)) return false;
  if (stage === 'write' || stage === 'format') return false;
  const details = DownloadDiagnostic(error, stage);
  if (details.httpStatus === 403 || (Number.isInteger(details.httpStatus) && details.httpStatus >= 500)) return true;
  return ['FP-DOWNLOAD-CONNECTION', 'FP-DOWNLOAD-TIMEOUT', 'FP-DOWNLOAD-INCOMPLETE'].includes(details.code);
}
function AtomicJSON(file, value) { const encoded = JSON.stringify(value, null, 2), tmp = `${file}.${randomUUID()}.tmp`; try { fs.writeFileSync(tmp, encoded, { flag: 'wx' }); fs.renameSync(tmp, file); return encoded; } finally { try { fs.rmSync(tmp, { force: true }); } catch {} } }
function ReadJSON(file, fallback) { try { return JSON.parse(fs.readFileSync(file, 'utf8')); } catch (e) { if (e.code === 'ENOENT') return fallback; throw e; } }
// 画像を同じ曲の別の記録と共有するとき、一緒に引き継ぐ印。
const CoverMarks = record => ({ ...(record.thumbnailImproved ? { thumbnailImproved: true } : {}), ...(record.thumbnailPick ? { thumbnailPick: record.thumbnailPick } : {}) });
class OfflineLibrary {
  constructor({ directory, previousDirectories = [], settingsFile, fetch, ffmpeg, changed = () => {}, diagnostic = () => {}, libraryData = () => null, identify = () => {}, referenceData, listedData, resolve, cover, thumbnail = RemoteImage, improveCover = null, prepareAudio = null, detectStillImage = null, stillImageCache = null, assemble = Assemble, transfer = DownloadStream, maxRetries = DEFAULT_MAX_RETRIES, retryDelayMs = DEFAULT_RETRY_DELAY_MS, concurrency = 5, interTrackDelayMs = 120 }) {
    Object.assign(this, { settingsFile, fetch, ffmpeg, changed, diagnostic, libraryData, assemble, transfer, thumbnail, improveCover, prepareAudio, detectStillImage, stillImageCache, maxRetries: Math.max(0, Number(maxRetries) || 0), retryDelayMs: Math.max(0, Number(retryDelayMs) || 0), concurrency: Math.max(1, Math.min(8, Number(concurrency) || 5)), interTrackDelayMs: Math.max(0, Number(interTrackDelayMs) || 0) }); this.active = new Map();
    this.cover = cover || ((...args) => new BilibiliDownloadSource(fetch, identify).Cover(...args));
    this.resolve = resolve || ((...args) => new BilibiliDownloadSource(fetch, identify).Resolve(...args)); this.job = null; this.controller = null; this.done = Promise.resolve();
    let settings = {}; try { settings = ReadJSON(settingsFile, {}); } catch { this.warning = '保存先の設定を読み込めません。標準の保存先を使用します。'; }
    this.directory = path.resolve(typeof settings.directory === 'string' && path.isAbsolute(settings.directory) ? settings.directory : directory);
    this.preferSaved = settings.preferSaved !== false;
    if (!fs.existsSync(this.directory) && previousDirectories.some(p => path.resolve(p) === this.directory)) { this.directory = path.resolve(directory); this.SaveSettings(); }
    this.realDir = null; this.cachedAliases = null; this.cachedKeyOf = null; this.recordIndex = null;
    this.ReadIndex(); this.cleanup = new OfflineCleanup(this, referenceData, listedData);
  }
  KeyOf() {
    const aliases = this.libraryData()?.videoAliases;
    if (!this.cachedKeyOf || this.cachedAliases !== aliases) {
      this.cachedAliases = aliases;
      this.cachedKeyOf = LibraryMediaKey(aliases);
      this.recordIndex = null;
    }
    return this.cachedKeyOf;
  }
  RecordIndex(keyOf = this.KeyOf()) {
    if (this.recordIndex && this.recordIndex.records === this.records && this.recordIndex.keyOf === keyOf) return this.recordIndex;
    const byUrl = new Map(), byKey = new Map();
    const push = (map, k, record) => {
      if (!k) return;
      let list = map.get(k);
      if (!list) { list = []; map.set(k, list); }
      list.push(record);
    };
    for (const record of this.records.values()) {
      push(byUrl, record.url, record);
      if (Array.isArray(record.aliases)) for (const a of record.aliases) if (a !== record.url) push(byUrl, a, record);
      try { push(byKey, keyOf({ type: 'bilibili', url: record.url }), record); } catch {}
    }
    this.recordIndex = { records: this.records, keyOf, byUrl, byKey };
    return this.recordIndex;
  }
  ReadIndex() {
    this.realDir = null; this.recordIndex = null;
    this.records = new Map(); this.cleanupRecords = []; this.indexBytes = null; this.indexError = '';
    try {
      const indexFile = path.join(this.directory, 'index.json');
      let raw = null, data = { version: 1, files: [] };
      try { raw = fs.readFileSync(indexFile, 'utf8'); data = JSON.parse(raw); }
      catch (e) { if (e.code !== 'ENOENT') throw e; }
      if (data.version !== 1 || !Array.isArray(data.files) || data.files.length > 20000) throw new Error('invalid index');
      if (Object.hasOwn(data, 'cleanupVersion') && data.cleanupVersion !== 1 || Object.hasOwn(data, 'cleanup') && data.cleanupVersion !== 1) throw new Error('invalid cleanup version');
      for (const r of data.files) { this.ValidateRecord(r); this.records.set(r.token, r); }
      this.cleanupRecords = ValidateCleanup(this, Object.hasOwn(data, 'cleanup') ? data.cleanup : []);
      this.indexBytes = raw;
    } catch { this.records.clear(); this.indexError = '保存一覧を読み込めません。index.jsonを保持したまま、別の保存先を選択してください。'; }
  }
  ValidateRecord(r) {
    if (!r || !['video', 'audio'].includes(r.kind) || !Token.test(r.token) || r.token !== `${Key(r.url, r.kind)}.${r.kind === 'video' ? 'mp4' : 'm4a'}` || typeof r.file !== 'string' || !Number.isSafeInteger(r.bytes) || r.bytes <= 0) throw new Error('invalid record');
    this.ResolvePath(r.file); r.aliases = (Array.isArray(r.aliases) ? r.aliases : []).slice(0, 2).filter(url => { try { return ParseBilibili(url).part === ParseBilibili(r.url).part; } catch { return false; } });
  }
  // 文字列だけの範囲確認。リンクの先までは見ないので、読み書き・削除・再生には必ず ResolvePath を使う。
  LexicalPath(relative) {
    if (typeof relative !== 'string' || path.isAbsolute(relative) || relative.includes('\\') || relative.split('/').some(p => !p || p === '.' || p === '..')) throw new Error('保存先の相対パスが正しくありません。');
    const full = path.resolve(this.directory, relative), rel = path.relative(this.directory, full);
    if (rel.startsWith('..') || path.isAbsolute(rel)) throw new Error('保存先の範囲外です。');
    return full;
  }
  ResolvePath(relative) {
    const full = this.LexicalPath(relative);
    if (fs.existsSync(this.directory)) {
      let existing = full; while (!fs.existsSync(existing) && existing !== this.directory) existing = path.dirname(existing);
      const baseReal = this.realDir || (this.realDir = fs.realpathSync(this.directory));
      const real = path.relative(baseReal, fs.realpathSync(existing));
      if (real.startsWith('..') || path.isAbsolute(real)) throw new Error('保存先の範囲外を参照しています。');
    }
    return full;
  }
  File(token) { const r = this.records.get(token); if (!r || !Token.test(token)) return null; try { const file = this.ResolvePath(r.file), stat = fs.statSync(file); return stat.isFile() && stat.size === r.bytes ? { ...r, path: file } : null; } catch { return null; } }
  // 一覧の表示用に、File() で使えるレコードだけをまとめて返す。結果は File() を1件ずつ呼んだ場合と同じで、パスは返さない。
  // 保存先の下にリンクがなければ範囲外は参照できないため、フォルダーとファイルの lstat だけで判定する。
  // リンクを通るレコードと、保存先そのものを確認できないときは、File() の確認に任せる。フォルダーの確認結果は、この1回の計算の中だけで使い回す。
  AvailableRecords() {
    const records = [...this.records.values()], checked = record => !!this.File(record.token);
    try {
      const real = fs.realpathSync(this.directory); this.realDir ||= real;
      if (this.realDir !== real) return records.filter(checked);
    } catch { return records.filter(checked); }
    const folders = new Map([['.', false]]);
    const linked = folder => {
      if (!folders.has(folder)) folders.set(folder, linked(path.posix.dirname(folder)) || fs.lstatSync(path.resolve(this.directory, folder)).isSymbolicLink());
      return folders.get(folder);
    };
    return records.filter(record => {
      if (!Token.test(record.token)) return false;
      try {
        const file = this.LexicalPath(record.file); if (linked(path.posix.dirname(record.file))) return checked(record);
        const stat = fs.lstatSync(file); if (stat.isSymbolicLink()) return checked(record);
        return stat.isFile() && stat.size === record.bytes;
      } catch { return false; }
    });
  }
  Find(entry, preferred = 'video', exact = false) {
    if (entry?.type !== 'bilibili') return null;
    const url = ParseBilibili(entry.url).url, keyOf = this.KeyOf(), key = keyOf(entry), index = this.RecordIndex(keyOf);
    const urlHits = index.byUrl.get(url) || [], keyHits = index.byKey.get(key) || [];
    for (const kind of exact ? [preferred] : [preferred, preferred === 'video' ? 'audio' : 'video']) {
      const r = this.File(`${Key(url, kind)}.${kind === 'video' ? 'mp4' : 'm4a'}`); if (r) return r;
      for (const list of [urlHits, keyHits]) for (const record of list) if (record.kind === kind) {
        const alias = this.File(record.token); if (alias) return alias;
      }
    }
    return null;
  }
  Cover(entryOrToken) {
    const record = typeof entryOrToken === 'string' ? this.File(entryOrToken) : this.Find(entryOrToken);
    const cover = record?.thumbnail;
    if (!cover || !Number.isSafeInteger(cover.bytes) || cover.bytes <= 0 || cover.bytes > 3 * 1024 * 1024) return null;
    try { const file = this.ResolvePath(cover.file), stat = fs.statSync(file); return stat.isFile() && stat.size === cover.bytes ? ImageData(fs.readFileSync(file)) : null; } catch { return null; }
  }
  async SaveCoverData(record, data, rawURL) {
    const bytes = Buffer.from(String(data || '').split(',')[1] || '', 'base64'), verified = ImageData(bytes), extension = verified.match(/^data:image\/(png|jpeg|webp);/)[1];
    const relative = `${record.file.slice(0, record.file.lastIndexOf('.'))}.thumbnail-${randomUUID().slice(0, 8)}.${extension}`, target = this.ResolvePath(relative);
    const handle = await fs.promises.open(target, 'wx');
    try { await handle.writeFile(bytes); } catch (error) { await handle.close(); await fs.promises.rm(target, { force: true }).catch(() => {}); throw error; }
    await handle.close();
    return { ...record, thumbnailURL: rawURL || record.thumbnailURL || null, thumbnail: { file: relative, bytes: bytes.length } };
  }
  // 配信元から制限の応答があった。scenesOff：この一括保存の残りでは、場面を取得しない。limited：この起動中は、裏での選び直しも問い合わせない。
  Limited() { this.scenesOff = true; this.limited = true; }
  // 0.8.1までの版が引き伸ばした画像か（画像を共有する動画の記録で見分ける）。表紙としては使わない。
  EnlargedCover(file) { for (const record of this.records.values()) if (file && record.thumbnail?.file === file && IsEnlargedFrame(record, this.Cover(record.token))) return true; return false; }
  async SaveCover(record, rawURL, signal) {
    signal.throwIfAborted(); let shared = null;
    // 同じ曲の既存レコード（先に音声のみ保存済み等）に有効なサムネイルがあれば、別画像を作らず必ず共有する。
    for (const kind of ['audio', 'video']) {
      const other = this.Find({ type: 'bilibili', url: record.url }, kind, true);
      if (other?.thumbnail?.file && this.Cover(other.token)) { shared = { ...record, thumbnailURL: other.thumbnailURL || rawURL, thumbnail: other.thumbnail, ...CoverMarks(other) }; break; }
    }
    // 前の規則で決めた画像で、公開されている表紙のURLが分かったときは、表紙を取り直してから選び直す（取れなければ、今の画像を使う）。
    if (shared && (shared.thumbnailPick?.rule === THUMBNAIL_RULE || !rawURL || shared.thumbnailURL === rawURL && !this.EnlargedCover(shared.thumbnail.file) || this.scenesOff)) return shared;
    if (!rawURL) return record;
    try {
      const url = ImageURL(rawURL), data = await this.thumbnail(this.fetch, url, signal); signal.throwIfAborted();
      const { thumbnailPick: _pick, thumbnailImproved: _improved, ...unmarked } = record; // 前の画像で決めた場面の記録は、新しい表紙には付けない（選び直しの対象にする）
      return await this.SaveCoverData(unmarked, data, url);
    } catch (error) { if (error?.stopBatch) this.Limited(); if (!shared || signal.aborted) throw error; return shared; }
  }
  // 保存済みの曲の画像を差し替える（裏での選び直し用）。新しい画像を作る → 記録を確定する → 元の画像を片付ける、の順に行い、途中で失敗したら元の画像と記録が残る。
  // seen：調べ始めたときの記録。その後に保存し直されていたら、何もしない（false）。
  async ReplaceCover(seen, image, { url = null, pick }) {
    const { directory } = this, fresh = () => { const record = this.records.get(seen.token); return record && this.directory === directory && record.file === seen.file && record.thumbnail?.file === seen.thumbnail?.file && !this.controller && !this.importing && !this.organizing && !this.indexError ? record : null; };
    if (!fresh()) return false;
    const made = await this.SaveCoverData(seen, image, url), discard = () => fs.promises.rm(path.join(directory, ...made.thumbnail.file.split('/')), { force: true }).catch(() => {});
    const previous = fresh();
    if (!previous) { await discard(); return false; }
    const next = { ...previous, thumbnail: made.thumbnail, thumbnailURL: made.thumbnailURL, thumbnailImproved: true, thumbnailPick: { rule: THUMBNAIL_RULE, ...pick } }; let retired;
    try { retired = this.CommitRecord(next) || []; } catch (error) { await discard(); throw error; }
    await this.CleanupRecord(previous, next);
    for (const file of retired) await this.CleanupRecord({ file }, next);
    return true;
  }
  // 画像を替えなかった曲に、調べ終えた印だけを付ける。items：[{ seen, pick }]
  MarkCovers(items) {
    if (this.controller || this.importing || this.organizing || this.indexError) return false;
    const next = new Map(this.records); let changed = 0;
    for (const { seen, pick } of items) {
      const record = next.get(seen.token);
      if (!record || record.file !== seen.file || record.thumbnail?.file !== seen.thumbnail?.file) continue;
      for (const [token, other] of next) if (token === seen.token || seen.thumbnail && other.thumbnail?.file === seen.thumbnail.file) { next.set(token, { ...other, thumbnailPick: { rule: THUMBNAIL_RULE, ...pick } }); changed++; }
    }
    if (changed) this.CommitRecords(next);
    return true;
  }
  Failure(entry, error, phase) {
    const details = DownloadDiagnostic(error, phase), recordId = randomUUID();
    try { this.diagnostic({ at: new Date().toISOString(), recordId, jobId: this.job?.id || null, videoId: entry?.videoId || null, part: entry?.part || null, kind: this.job?.kind || null, height: this.job?.height || null, ...details }); } catch {}
    return { title: entry?.title || entry?.videoId || '', recordId, ...details };
  }
  CoverWarning(entry, error) { this.job.thumbnailFailed++; const failure = this.Failure(entry, error, 'cover'); if (this.job.warnings.length < 200) this.job.warnings.push({ ...failure, message: `サムネイルを保存できませんでした。動画・音声は利用できます。${failure.message}` }); }
  CommitRecord(record, replacedAudio = null) {
    const { path: _localPath, ...saved } = record, next = new Map(this.records), previous = next.get(saved.token);
    const retiredCovers = [];
    let cleanup = this.cleanup?.enabled && previous && (previous.file !== saved.file || previous.thumbnail?.file !== saved.thumbnail?.file) ? this.cleanup.Retire(this.cleanupRecords, previous) : this.cleanupRecords;
    const keyOf = this.KeyOf(), savedKey = keyOf({ type: 'bilibili', url: saved.url });
    if (this.cleanup?.enabled && replacedAudio && saved.kind === 'video' && saved.duration > 0 &&
        next.get(replacedAudio.token)?.file === replacedAudio.file && this.File(replacedAudio.token) &&
        replacedAudio.kind === 'audio' && replacedAudio.layout === 4 && replacedAudio.file.endsWith('.m4a') &&
        keyOf({ type: 'bilibili', url: replacedAudio.url }) === savedKey) {
      const item = this.cleanup.BuildRetireItem(replacedAudio);
      if (item.files.every(f => !f.blocked)) {
        cleanup = this.cleanup.Retire(cleanup, replacedAudio);
        next.delete(replacedAudio.token);
      }
    }
    // 同じ曲の音声・動画レコードが両方残る場合でも、サムネイル参照を常に1枚へ統一して重複キャッシュを防ぐ（移行完了済みの layout 4 同士のみ）。
    if (saved.layout === 4 && saved.thumbnail?.file && savedKey) {
      for (const [otherToken, other] of next) {
        if (otherToken === saved.token || other.layout !== 4 || other.thumbnail?.file === saved.thumbnail.file) continue;
        if (keyOf({ type: 'bilibili', url: other.url }) !== savedKey) continue;
        if (other.thumbnail?.file) {
          if (this.cleanup?.enabled) cleanup = this.cleanup.Retire(cleanup, other);
          else retiredCovers.push(other.thumbnail.file);
        }
        next.set(otherToken, {
          ...other,
          thumbnailURL: saved.thumbnailURL || other.thumbnailURL || null,
          thumbnail: saved.thumbnail,
          thumbnailPick: undefined, ...CoverMarks(saved)
        });
      }
    }
    next.set(saved.token, saved); this.CommitRecords(next, { cleanup });
    return retiredCovers;
  }
  IndexValue(records = this.records, cleanup = this.cleanupRecords) { return { version: 1, files: [...records.values()], ...(cleanup.length ? { cleanupVersion: 1, cleanup } : {}) }; }
  CommitRecords(records, { cleanup = this.cleanupRecords } = {}) {
    ValidateCleanup(this, cleanup); fs.mkdirSync(this.directory, { recursive: true });
    const value = this.IndexValue(records, cleanup);
    const encoded = AtomicJSON(path.join(this.directory, 'index.json'), value); this.records = new Map(records); this.recordIndex = null; this.cleanupRecords = cleanup; this.indexBytes = encoded;
  }
  MergeAudioVideoEnabled() { return this.libraryData()?.settings?.mergeAudioVideo !== false; }
  StillCacheKey(entry) {
    try { return this.KeyOf()(entry) || ParseBilibili(entry.url).url; } catch { return String(entry?.url || ''); }
  }
  DuplicateAudioSummary() { return DuplicateAudioSummary(this); }
  UnusedSummary() { return this.cleanup.UnusedSummary(); }
  OrganizeUnused(confirm) { return this.cleanup.OrganizeUnused(confirm); }
  SongMarks(entry) { return Marks(this.KeyOf(), [entry]); }
  ListTarget(playlists, playlistId) { return ListTarget(this, playlists, playlistId); }
  SavedSummary(options) { return SavedSummary(this, options); }
  RemoveSaved(options) { return RemoveSaved(this, options); }
  OrganizeAudio(confirm) { return OrganizeAudio(this, confirm); }
  ScheduleCleanup() { this.cleanup.Request(); }
  FlushCleanup() { this.cleanup.Flush(); }
  Pin(record) { return this.cleanup.Pin(record); }
  // 端末ごとの保存状態（DeviceMedia）の読み取り専用の投影。保存形式は変更せず、パス・トークンを含まない。同期はしない。
  DeviceMedia() {
    return DeviceMediaList({ records: [...this.records.values()], videoAliases: this.libraryData()?.videoAliases || [], isAvailable: record => !!this.File(record.token) });
  }
  Snapshot() {
    const aliases = new Map();
    for (const pair of this.libraryData()?.videoAliases || []) { aliases.set(`av${pair.aid}`, pair); aliases.set(pair.bvid, pair); }
    const available = this.AvailableRecords().flatMap(r => {
      const video = VideoIdentity(r), alias = aliases.get(video.videoId), urls = alias ? VideoIdentity(r, alias).aliases : video.aliases;
      return [...new Set([r.url, ...(r.aliases || []), ...urls])].map(url => ({ url, kind: r.kind, height: r.height }));
    });
    return { directory: this.directory, preferSaved: this.preferSaved, warning: this.indexError || this.cleanup?.warning || this.warning || '', job: JobTiming(this.job), available };
  }
  Notify(catalog = false) {
    if (this.liveEstimate) this.job.estimate = this.liveEstimate.Snapshot();
    if (this.job) { this.job.active = [...this.active.values()].map(({ title, phase, bytes, totalBytes }) => ({ title, phase, bytes, totalBytes })); this.job.title = this.job.active[0]?.title || ''; this.job.phase = this.job.active[0]?.phase || ''; this.job.bytes = this.job.active.reduce((n, a) => n + a.bytes, 0); this.job.totalBytes = this.job.active.every(a => a.totalBytes) ? this.job.active.reduce((n, a) => n + a.totalBytes, 0) : 0; }
    this.changed(catalog ? this.Snapshot() : { job: JobTiming(this.job) });
  }
  SaveSettings(directory = this.directory, preferSaved = this.preferSaved) { fs.mkdirSync(path.dirname(this.settingsFile), { recursive: true }); AtomicJSON(this.settingsFile, { directory, preferSaved }); }
  SetDirectory(directory) { if (this.controller || this.importing || this.cleanup.running || this.cleanup.leases.size) throw new Error('保存・再生・出力・取り込み中は保存先を変更できません。'); if (typeof directory !== 'string' || !path.isAbsolute(directory)) throw new Error('保存先を選択してください。'); this.CancelEstimate(); this.SaveSettings(path.resolve(directory)); this.directory = path.resolve(directory); this.ReadIndex(); this.ScheduleCleanup(); this.Notify(true); return this.Snapshot(); }
  PreferSaved(value) { if (typeof value !== 'boolean') throw new Error('設定が正しくありません。'); this.SaveSettings(this.directory, value); this.preferSaved = value; this.Notify(true); return this.Snapshot(); }
  CancelEstimate() { this.estimateController?.abort(); this.estimateController = null; this.estimate = null; }
  async Estimate(entries, options) {
    if (this.controller || this.importing) throw new Error('保存・取り込みが終わってから見積もってください。');
    this.CancelEstimate(); const selected = DownloadSelection(entries, options), controller = new AbortController(); this.estimateController = controller;
    try {
      const value = await EstimateDownloads(selected, options, { directory: this.directory, resolve: this.resolve, cached: (...args) => this.Find(...args), cover: token => this.Cover(token), signal: controller.signal,
        changed: progress => this.changed({ estimateProgress: { ...progress, playlistId: options.playlistId, ...(options.entryId ? { entryId: options.entryId } : {}) } }) });
      controller.signal.throwIfAborted(); this.estimate = { ...value, id: randomUUID() }; return structuredClone(this.estimate);
    } finally { if (this.estimateController === controller) this.estimateController = null; }
  }
  TrackPath(entry, kind, height, playlistId, playlistName, data = this.libraryData() || this.layoutData) {
    const url = ParseBilibili(entry.url).url, keyOf = data === this.libraryData() ? this.KeyOf() : LibraryMediaKey(data?.videoAliases), key = keyOf(entry);
    const index = this.RecordIndex(keyOf);
    const candidates = [...(index.byUrl.get(url) || []), ...(index.byKey.get(key) || [])];
    const shared = candidates.find(r => r.layout === 4 && this.File(r.token));
    const folder = shared ? path.posix.dirname(shared.file) : SharedFolder(entry, data);
    return `${folder}/${TrackFile(kind, height)}`;
  }
  async CleanupRecord(previous, current) {
    if (!previous) return;
    if (this.cleanup.enabled && previous.token) { this.ScheduleCleanup(); return; }
    const used = new Set([...this.records.values()].flatMap(r => [r.file, r.thumbnail?.file]));
    for (const name of [previous.file, previous.thumbnail?.file].filter(Boolean)) if (name !== current?.file && name !== current?.thumbnail?.file && !used.has(name) && !this.cleanup.leases.has(this.ResolvePath(name))) {
      try { const file = this.ResolvePath(name); if (!fs.lstatSync(file).isSymbolicLink()) { await fs.promises.rm(file, { force: true }); let directory = path.dirname(file); while (directory !== this.directory) { try { await fs.promises.rmdir(directory); } catch { break; } directory = path.dirname(directory); } } } catch {}
    }
  }
  async Organize() {
    if (this.controller || this.importing || this.indexError) return;
    await this.ReconcileLayout(this.libraryData());
    await this.DeduplicateCovers();
    this.FlushCleanup();
  }
  async DeduplicateCovers() {
    if (this.controller || this.importing || this.indexError) return 0;
    const keyOf = this.KeyOf(), groups = new Map();
    for (const record of this.records.values()) {
      if (!record.url) continue;
      const key = keyOf({ type: 'bilibili', url: record.url });
      if (!key) continue;
      if (!groups.has(key)) groups.set(key, []);
      groups.get(key).push(record);
    }
    const next = new Map(this.records);
    let cleanup = this.cleanupRecords;
    const retiredCovers = [];
    let changed = 0;
    for (const records of groups.values()) {
      if (records.length < 2) continue;
      const valid = records.filter(r => r.thumbnail?.file && this.Cover(r.token));
      if (!valid.length) continue;
      const files = new Set(valid.map(r => r.thumbnail.file));
      if (files.size <= 1 && records.every(r => r.thumbnail?.file === valid[0].thumbnail.file)) continue;
      const canonical = valid.find(r => r.kind === 'video') || valid[0];
      for (const record of records) {
        if (record.token === canonical.token || record.thumbnail?.file === canonical.thumbnail.file) continue;
        if (record.thumbnail?.file) {
          if (this.cleanup?.enabled) cleanup = this.cleanup.Retire(cleanup, record);
          else retiredCovers.push(record.thumbnail.file);
        }
        next.set(record.token, {
          ...record,
          thumbnailURL: canonical.thumbnailURL || record.thumbnailURL || null,
          thumbnail: canonical.thumbnail,
          thumbnailPick: undefined, ...CoverMarks(canonical)
        });
        changed++;
      }
    }
    if (!changed) return 0;
    this.CommitRecords(next, { cleanup });
    for (const oldThumb of retiredCovers) await this.CleanupRecord({ file: oldThumb }, null);
    return changed;
  }
  async ReconcileLayout(data, signal) {
    if (this.migrationDone) return this.migrationDone;
    if (this.indexError || this.importing || (this.controller && signal !== this.controller.signal)) return;
    if (this.warning === this.migrationWarning) this.warning = '';
    this.CancelEstimate(); this.importing = true;
    this.migrationDone = MigrateShared(this, data, signal).catch(error => {
      if (signal?.aborted) throw error;
      const failure = this.Failure(null, error, 'layout'); this.warning = `[${failure.code}] ${failure.message} 記録ID: ${failure.recordId}`;
      this.migrationWarning = this.warning;
      if (this.job?.status === 'running' && this.job.warnings.length < 200) this.job.warnings.push(failure);
      if (this.controller) throw error;
    }).finally(() => { this.importing = false; this.migrationDone = null; this.ScheduleCleanup(); });
    return this.migrationDone;
  }
  Start(entries, { kind, height = 720, playlistId, playlistName, estimateId, entryId, entryURL, audioForStillVideo = false }) {
    if (this.controller || this.importing) throw new Error('別の保存・取り込み処理が進行中です。');
    if (this.removing) throw new Error('保存したデータを消しています。終わってから、もう一度お試しください。');
    const selected = DownloadSelection(entries, { kind, height });
    const estimate = this.estimate?.key === EstimateKey(selected, { kind, height }, this.directory) ? this.estimate : null;
    if (estimateId && (!estimate || estimate.id !== estimateId || Date.now() - estimate.createdAt > 600000)) throw new Error('保存対象が変わったか、見積もりが古くなりました。再計算してください。');
    if (this.indexError) throw new Error(this.indexError);
    if (!fs.existsSync(this.ffmpeg)) throw new Error('保存に必要なFFmpegがありません。セットアップの修復を実行してください。');
    try { fs.mkdirSync(this.directory, { recursive: true }); fs.accessSync(this.directory, fs.constants.W_OK); } catch { throw new Error('保存先に書き込めません。「保存先を変更」で別のフォルダーを選択してください。'); }
    const partial = this.ResolvePath('.partial');
    if (fs.existsSync(partial)) for (const name of fs.readdirSync(partial)) if (/^favecus-[a-f0-9-]{36}$/.test(name)) { const old = this.ResolvePath(`.partial/${name}`); if (!fs.lstatSync(old).isSymbolicLink()) fs.rmSync(old, { recursive: true, force: true }); }
    const data = this.libraryData(), layoutData = data ? structuredClone(data) : null;
    this.CancelEstimate(); this.controller = new AbortController(); this.cancelRequested = false; this.scenesOff = false; this.active.clear(); this.layoutData = layoutData;
    const stillFallback = kind === 'video' && !entryId && !!audioForStillVideo;
    this.job = { id: randomUUID(), playlistId, playlistName, ...(entryId ? { entryId, entryURL } : {}), kind, height, audioForStillVideo: stillFallback, stillAudioCount: 0, status: 'running', concurrency: this.concurrency, startedAt: Date.now(), downloadedBytes: 0, estimate, total: selected.length, completed: 0, skipped: 0, failed: 0, finished: 0, title: '', phase: '準備中', bytes: 0, totalBytes: 0, failures: [], warnings: [], thumbnailFailed: 0 };
    this.liveEstimate = estimate ? null : new LiveEstimate(selected, { kind, height }, this.directory);
    this.Notify(); this.done = this.Run(selected, this.controller.signal); return this.Snapshot();
  }
  Cancel() { if (this.controller && !this.controller.signal.aborted) { this.cancelRequested = true; this.job.status = 'cancelling'; this.controller.abort(new Error('保存を中止しました。')); this.Notify(); } return this.Snapshot(); }
  async Reuse(entry, cached, signal, task) {
    const hasCover = !!this.Cover(cached.token);
    this.liveEstimate?.Saved(entry, cached, hasCover);
    if (!hasCover) {
      task.phase = '保存済みのサムネイルを補完中'; task.stage = 'cover'; this.Notify();
      let updated;
      try {
        updated = await this.SaveCover(cached, cached.thumbnailURL || await this.cover(entry, signal), signal);
        signal.throwIfAborted(); this.CommitRecord(updated); await this.CleanupRecord(cached, updated);
      } catch (error) { if (updated?.thumbnail && updated.thumbnail !== cached.thumbnail) await this.CleanupRecord({ file: updated.thumbnail.file }, null); if (signal.aborted) throw error; this.CoverWarning(entry, error); if (IsStopBatchError(error, 'cover')) throw error; }
    }
    this.liveEstimate?.Finished(entry); this.job.skipped++;
  }
  async Run(entries, signal) {
    let next = 0, fatal = null, fatalDetails = null; const locks = new Map();
    const stop = (error, details) => { if (!signal.aborted) { fatal = error; fatalDetails = details; this.controller.abort(error); } };
    const eligible = (cached, kind = this.job.kind) => cached && (kind === 'audio' || cached.requestedHeight === this.job.height);
    const worker = async () => {
      while (!signal.aborted && next < entries.length) {
        const entry = entries[next++], task = { title: entry.title || entry.videoId, phase: '動画情報を取得中', stage: 'metadata', bytes: 0, totalBytes: 0 };
        this.active.set(entry.url, task); this.Notify();
        try {
          for (let attempt = 0; ; attempt++) {
            task.stage = 'metadata';
            task.phase = attempt === 0 ? '動画情報を取得中' : `動画情報を再取得中（${attempt}/${this.maxRetries}回目）`;
            task.bytes = 0; task.totalBytes = 0;
            this.Notify();
            try {
              const cached = this.Find(entry, this.job.kind, this.job.kind !== 'audio'); let plan = null;
              let effectiveKind = this.job.kind, usedStillFallback = false;
              const stillKey = this.job.audioForStillVideo ? this.StillCacheKey(entry) : '';
              let stillState = this.job.audioForStillVideo && stillKey ? this.stillImageCache?.Get(stillKey) ?? null : null;
              // すでに1枚絵判定済みかつ音声保存済みなら、API照会せずスキップする。
              let preReused = eligible(cached, this.job.kind) ? cached : null;
              if (!preReused && this.job.audioForStillVideo && stillState === true) {
                const savedAudio = this.Find(entry, 'audio', false);
                if (savedAudio) { preReused = savedAudio; effectiveKind = 'audio'; usedStillFallback = true; }
              }
              if (!preReused) {
                plan = await this.resolve(entry, this.job.kind, signal, { height: this.job.height }); signal.throwIfAborted();
                const part = ParseBilibili(entry.url).part;
                const aliases = [...new Set([entry.url, plan.url, ...(plan.aliases || [])].map(url => {
                  const video = ParseBilibili(url);
                  if (video.part !== part) throw new Error('保存対象とパート番号が一致しません。');
                  return video.url;
                }))];
                if (aliases.length > 2) throw new Error('動画の別表記情報が正しくありません。');
                plan = { ...plan, aliases };
                if (this.job.audioForStillVideo && plan.layout === 'dash' && plan.streams.length === 2) {
                  if (stillState === null && this.detectStillImage && plan.probeVideo) {
                    task.stage = 'probe';
                    task.phase = '1枚絵動画か判定中';
                    this.Notify();
                    const judged = await this.detectStillImage({ entry, plan, signal });
                    signal.throwIfAborted();
                    if (typeof judged === 'boolean') {
                      stillState = judged;
                      if (stillKey) this.stillImageCache?.Set(stillKey, judged);
                    }
                  }
                  if (stillState === true) {
                    effectiveKind = 'audio';
                    usedStillFallback = true;
                    plan = { ...plan, kind: 'audio', height: null, streams: [plan.streams[1]] };
                  }
                }
                this.liveEstimate?.Observe(entry, plan); this.Notify();
              }
              const urls = [...new Set([entry.url, preReused?.url, cached?.url, ...(cached?.aliases || []), ...(plan?.aliases || [])].filter(Boolean).map(url => ParseBilibili(url).url))];
              const keyOf = LibraryMediaKey(this.libraryData()?.videoAliases);
              const keys = [...new Set(urls.flatMap(url => [url, keyOf({ type: 'bilibili', url })]).map(key => `${key}\n${effectiveKind}`))];
              const previous = keys.map(key => locks.get(key)).filter(Boolean); let unlock;
              const lock = new Promise(resolve => { unlock = resolve; });
              for (const key of keys) locks.set(key, lock);
              try {
                await Promise.all(previous); signal.throwIfAborted();
                const reused = urls.map(url => this.Find({ type: 'bilibili', url }, effectiveKind, effectiveKind !== 'audio')).find(c => eligible(c, effectiveKind));
                if (reused) await this.Reuse(entry, reused, signal, task);
                else {
                  if (!plan) throw new Error('保存済みデータが変更されました。保存を再実行してください。');
                  const free = await AvailableBytes(this.directory), bytes = PlanBytes(plan);
                  if (this.liveEstimate) this.liveEstimate.freeBytes = free;
                  if (free !== null && bytes !== null && free < bytes * 3.03 + (plan.thumbnailURL ? 3 * 1024 * 1024 : 0)) throw Object.assign(new Error('空き容量が不足しています。'), { code: 'ENOSPC' });
                  await this.SaveEntry(entry, plan, signal, task); this.job.completed++;
                  if (usedStillFallback) this.job.stillAudioCount++;
                }
              } finally {
                unlock(); for (const key of keys) if (locks.get(key) === lock) locks.delete(key);
              }
              this.job.finished++;
              break;
            } catch (error) {
              if (signal.aborted) throw error;
              if (attempt < this.maxRetries && ShouldRetryDownload(error, task.stage)) {
                task.phase = `再試行待機中（${attempt + 1}/${this.maxRetries}回目）`;
                task.bytes = 0; task.totalBytes = 0;
                this.Notify();
                if (this.retryDelayMs > 0) await delay(this.retryDelayMs, null, { signal });
                continue;
              }
              throw error;
            }
          }
        } catch (error) {
          if (!signal.aborted) {
            this.liveEstimate?.Failed(entry);
            this.job.failed++; this.job.finished++;
            const failure = this.Failure(entry, error, task.stage); if (this.job.failures.length < 200) this.job.failures.push(failure);
            if (error?.stopBatch || ['FP-DOWNLOAD-LIMIT', 'FP-DOWNLOAD-AUTH'].includes(failure.code)) this.Limited();
            if (IsStopBatchError(error, task.stage)) stop(error, failure);
          }
        } finally { this.active.delete(entry.url); this.Notify(true); }
        if (!signal.aborted && next < entries.length && this.interTrackDelayMs > 0) await delay(this.interTrackDelayMs, null, { signal }).catch(() => {});
      }
    };
    try {
      await this.ReconcileLayout(this.layoutData, signal); signal.throwIfAborted();
      const results = await Promise.allSettled(Array.from({ length: Math.min(this.job.concurrency, entries.length) }, () => worker().catch(error => { stop(error); throw error; })));
      fatal ||= results.find(r => r.status === 'rejected')?.reason;
      if (fatal) throw fatal; signal.throwIfAborted();
      this.job.status = this.job.failed ? 'partial' : 'completed';
    } catch (error) {
      this.job.status = this.cancelRequested ? 'cancelled' : 'failed';
      const failure = this.cancelRequested ? null : fatalDetails || this.Failure(null, error, 'layout');
      this.job.message = failure ? `[${failure.code}] ${failure.message} 記録ID: ${failure.recordId}` : '保存を中止しました。完了したファイルは残っています。';
    } finally { this.controller = null; this.layoutData = null; this.active.clear(); this.job.endedAt = Date.now(); this.FlushCleanup(); this.Notify(true); this.liveEstimate = null; }
  }
  async SaveEntry(entry, plan, signal, task) {
    const staging = `.partial/favecus-${randomUUID()}`, directory = this.ResolvePath(staging); await fs.promises.mkdir(directory, { recursive: true }); this.ResolvePath(staging);
    let finalFile = null, coverFile = null, committed = false, releaseAudio = null;
    try {
      const files = new Array(plan.streams.length); task.phase = 'ダウンロード中'; task.stage = 'transfer'; let lastNotify = 0;
      const mergeEnabled = this.MergeAudioVideoEnabled();
      const audio = mergeEnabled && plan.kind === 'video' ? this.Find(entry, 'audio', true) : null;
      const reuseAudio = !!(audio && plan.layout === 'dash' && plan.streams.length === 2 &&
        audio.path.endsWith('.m4a') && plan.duration > 0 && audio.duration > 0 && audio.bytes > 0 &&
        Math.abs(audio.duration - plan.duration) <= Math.max(1, plan.duration * .005));
      // 合成入力に使う既存音声は、作業完了まで削除待ち整理から保護する。
      if (reuseAudio) releaseAudio = this.Pin(audio);
      const streamBytes = new Array(plan.streams.length).fill(0);
      const streamTotals = new Array(plan.streams.length).fill(0);
      const activeIndices = [];
      for (let i = 0; i < plan.streams.length; i++) {
        if (i === 1 && reuseAudio) files[i] = audio.path;
        else activeIndices.push(i);
      }
      const updateTaskProgress = (force = false) => {
        task.bytes = streamBytes.reduce((sum, n) => sum + n, 0);
        const allKnown = activeIndices.every(idx => streamTotals[idx] > 0);
        task.totalBytes = allKnown ? activeIndices.reduce((sum, idx) => sum + streamTotals[idx], 0) : 0;
        if (force || Date.now() - lastNotify > 250) { lastNotify = Date.now(); this.Notify(); }
      };
      const transfer = async (i, stream, streamSignal = signal) => {
        const file = path.join(directory, `stream-${i}.bin`); files[i] = file; let accounted = 0;
        const onProgress = (bytes, total) => {
          streamBytes[i] = Math.max(streamBytes[i], bytes);
          if (total > 0) streamTotals[i] = total;
          this.job.downloadedBytes += Math.max(0, bytes - accounted);
          accounted = Math.max(accounted, bytes);
          updateTaskProgress(false);
        };
        const received = this.transfer === DownloadStream
          ? await DownloadStream(this.fetch, stream, file, plan.url, streamSignal, onProgress, undefined, { maxAttempts: this.maxRetries > 0 ? 1 : 2 })
          : await this.transfer(this.fetch, stream, file, plan.url, streamSignal, onProgress);
        const delta = Math.max(0, received - accounted);
        this.job.downloadedBytes += delta;
        streamBytes[i] = Math.max(streamBytes[i], received);
        if (received > 0) streamTotals[i] = Math.max(streamTotals[i], received);
        updateTaskProgress(false);
      };
      // DASH の映像・音声2ストリームは1曲内でも並列転送してスループットを高める（片方失敗時はもう片方も即中断）。
      if (plan.layout === 'dash' && activeIndices.length === 2) {
        const pairAbort = new AbortController();
        const combinedSignal = AbortSignal.any([signal, pairAbort.signal]);
        let firstError = null;
        await Promise.all(activeIndices.map(i => transfer(i, plan.streams[i], combinedSignal).catch(error => {
          if (!firstError) { firstError = error; pairAbort.abort(error); }
        })));
        if (firstError) throw firstError;
      } else {
        for (const i of activeIndices) await transfer(i, plan.streams[i]);
      }
      signal.throwIfAborted(); task.phase = '形式を整えて確認中'; task.stage = 'format'; this.Notify();
      const extension = plan.kind === 'video' ? 'mp4' : 'm4a', output = path.join(directory, `output.${extension}`);
      let duration;
      try { duration = await this.assemble(this.ffmpeg, plan, files, output, signal); }
      catch (error) {
        signal.throwIfAborted();
        if (!reuseAudio || IsStopBatchError(error, 'format')) throw error;
        releaseAudio?.(); releaseAudio = null;
        await fs.promises.rm(output, { force: true });
        activeIndices.push(1);
        task.stage = 'transfer'; task.phase = '音声を再取得中';
        await transfer(1, plan.streams[1]);
        task.stage = 'format';
        duration = await this.assemble(this.ffmpeg, plan, files, output, signal);
      }
      signal.throwIfAborted();
      const ownerId = entry.playlistId || this.job.playlistId, ownerName = this.layoutData?.playlists.find(p => p.id === ownerId)?.name || this.job.playlistName;
      const previousMatch = this.Find(entry, plan.kind, true), recordURL = previousMatch?.url || ParseBilibili(entry.url).url;
      const token = previousMatch?.token || `${Key(recordURL, plan.kind)}.${extension}`, relative = this.TrackPath(entry, plan.kind, this.job.height, ownerId, ownerName); task.stage = 'write';
      const destination = this.ResolvePath(relative); await fs.promises.mkdir(path.dirname(destination), { recursive: true }); this.ResolvePath(relative);
      await fs.promises.copyFile(output, destination, fs.constants.COPYFILE_EXCL); finalFile = destination; signal.throwIfAborted(); const bytes = (await fs.promises.stat(finalFile)).size; if (!bytes) throw new Error('保存されたファイルが空です。');
      let record = { token, file: relative, layout: 4, playlistId: ownerId, url: recordURL, aliases: [...new Set([recordURL, ...(plan.aliases || [])])], thumbnailURL: plan.thumbnailURL || null, kind: plan.kind, bytes, duration, height: plan.height, requestedHeight: this.job.height, savedAt: new Date().toISOString() };
      let createdCoverFile = null;
      const hasExistingCover = !!(this.Find(entry, 'audio', true)?.thumbnail?.file || this.Find(entry, 'video', true)?.thumbnail?.file);
      if (plan.thumbnailURL || hasExistingCover) {
        task.phase = 'サムネイルを保存中'; task.stage = 'cover'; this.Notify();
        try {
          const beforeThumb = record.thumbnail?.file || null;
          record = await this.SaveCover(record, plan.thumbnailURL, signal);
          coverFile = record.thumbnail ? this.ResolvePath(record.thumbnail.file) : null;
          let shared = false;
          if (record.thumbnail?.file) {
            for (const r of this.records.values()) { if (r.thumbnail?.file === record.thumbnail.file) { shared = true; break; } }
          }
          if (coverFile && record.thumbnail?.file !== beforeThumb && !shared) createdCoverFile = coverFile;
        } catch (error) {
          if (signal.aborted) throw error;
          this.CoverWarning(entry, error);
          const prev = this.records.get(token);
          if (prev?.thumbnail && path.posix.dirname(prev.file) === path.posix.dirname(record.file) && this.Cover(prev.token)) {
            record = { ...record, thumbnailURL: prev.thumbnailURL || record.thumbnailURL, thumbnail: prev.thumbnail, ...CoverMarks(prev) };
          }
        }
      }
      // 今の規則で決まっていれば替えない。音声の側だけで決めた曲は、動画が保存されたら、中を最後まで調べて決め直す。
      const settled = record.thumbnailPick?.rule === THUMBNAIL_RULE && (record.thumbnailPick.scanned || plan.kind === 'audio');
      if (this.improveCover && !settled) {
        task.phase = '高画質サムネイルを確認中'; task.stage = 'cover'; this.Notify();
        try {
          let coverData = null;
          if (record.thumbnail?.file && !this.EnlargedCover(record.thumbnail.file)) {
            try { coverData = ImageData(await fs.promises.readFile(this.ResolvePath(record.thumbnail.file))); } catch {}
          }
          // 場面の部分取得が制限の応答を受けたら、この一括保存の残りでは取得せず、手元の表紙と動画だけで選ぶ。
          const improve = (off = this.scenesOff) => this.improveCover({ entry, plan: off ? { ...plan, thumbnailVideo: null, probeVideo: null, scenesOff: true } : plan, record, file: finalFile, coverData, signal });
          let upgraded; const wasScenesOff = this.scenesOff;
          try { upgraded = await improve(wasScenesOff); } catch (error) { if (signal.aborted || wasScenesOff || !error?.stopBatch) throw error; this.Limited(); upgraded = error.fallback || await improve(true); }
          signal.throwIfAborted();
          if (upgraded?.image && upgraded.image !== coverData) {
            const oldCreated = createdCoverFile;
            record = await this.SaveCoverData(record, upgraded.image, record.thumbnailURL);
            record.thumbnailImproved = true;
            coverFile = this.ResolvePath(record.thumbnail.file);
            createdCoverFile = coverFile;
            if (oldCreated && oldCreated !== coverFile) await fs.promises.rm(oldCreated, { force: true }).catch(() => {});
          } else if (upgraded?.improved) {
            record.thumbnailImproved = true;
          }
          if (upgraded?.pick) {
            // 画像が前のままなら（音声を先に保存した曲など）、場面の印と、高画質の画像の取得待ちの印も引き継ぐ
            const { scene, rough, crop, view } = coverData && upgraded.image === coverData && record.thumbnailPick || {};
            record.thumbnailPick = { rule: THUMBNAIL_RULE, ...(view ? { view } : {}), ...(scene ? { scene } : {}), ...(rough === undefined ? {} : { rough, ...(crop ? { crop } : {}) }), ...upgraded.pick };
          }
        } catch (error) {
          if (signal.aborted) throw error;
        }
      }
      if (this.prepareAudio) {
        task.phase = '音量を測定中'; this.Notify();
        try { await this.prepareAudio(finalFile); } catch { /* 測定失敗でも保存を続ける */ }
      }
      signal.throwIfAborted(); releaseAudio?.(); releaseAudio = null; const previous = this.records.get(token); const retiredCovers = this.CommitRecord(record, mergeEnabled ? audio : null) || []; committed = true; await this.CleanupRecord(previous, record);
      for (const oldThumb of retiredCovers) await this.CleanupRecord({ file: oldThumb }, record);
      this.liveEstimate?.Completed(entry, record.bytes, !!record.thumbnail);
    } finally {
      releaseAudio?.();
      if (!committed) {
        if (finalFile) {
          await fs.promises.rm(finalFile, { force: true }).catch(() => {});
          await fs.promises.rmdir(path.dirname(finalFile)).catch(() => {});
        }
        if (coverFile) await this.CleanupRecord({ file: path.relative(this.directory, coverFile).split(path.sep).join('/') }, null);
      }
      await fs.promises.rm(directory, { recursive: true, force: true }).catch(() => {});
    }
  }
}
module.exports = { OfflineLibrary, Key, SafeName, ShouldRetryDownload };
