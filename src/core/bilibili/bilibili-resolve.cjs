'use strict';
// Bilibiliの動画情報から、保存・再生に使う配信先（ストリーム）を決める規則（端末APIなし。Windows版・iPhone版で共通）。
// 通信は注入された request(endpoint, query) → JSON（api.bilibili.com 宛て。Cookieの扱いは端末側）で行う。
// 方針：試聴用・保護（DRM）された動画は扱わない。認証・レート制限・リスク制御の応答では、方法を変えて再試行しない（停止して知らせる）。
const { ParseBilibili } = require('./urls.cjs');
const { VideoIdentity } = require('../media/media-identity.cjs');
const { ParseByteRange } = require('../media/mp4-sidx.cjs');

// ---- MD5（WBI署名用。端末の暗号APIに依存しないよう自前。UTF-8の文字列を扱う）
const MD5_K = Int32Array.from({ length: 64 }, (_, i) => Math.floor(Math.abs(Math.sin(i + 1)) * 4294967296) | 0);
const MD5_S = Uint8Array.from([7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21]);
const MD5_M = new Int32Array(16);
function Md5(text) {
  const bytes = [];
  for (const ch of String(text)) {
    let cp = ch.codePointAt(0);
    if (cp < 0x80) bytes.push(cp);
    else if (cp < 0x800) bytes.push(0xc0 | (cp >> 6), 0x80 | (cp & 63));
    else if (cp < 0x10000) bytes.push(0xe0 | (cp >> 12), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
    else bytes.push(0xf0 | (cp >> 18), 0x80 | ((cp >> 12) & 63), 0x80 | ((cp >> 6) & 63), 0x80 | (cp & 63));
  }
  const length = bytes.length;
  bytes.push(0x80);
  while (bytes.length % 64 !== 56) bytes.push(0);
  const bits = length * 8;
  for (let i = 0; i < 8; i++) bytes.push(i < 4 ? (bits >>> (8 * i)) & 255 : Math.floor(length / 536870912) >>> (8 * (i - 4)) & 255);
  let a0 = 0x67452301 | 0, b0 = 0xefcdab89 | 0, c0 = 0x98badcfe | 0, d0 = 0x10325476 | 0;
  for (let offset = 0; offset < bytes.length; offset += 64) {
    for (let i = 0; i < 16; i++) MD5_M[i] = bytes[offset + i * 4] | (bytes[offset + i * 4 + 1] << 8) | (bytes[offset + i * 4 + 2] << 16) | (bytes[offset + i * 4 + 3] << 24);
    let A = a0, B = b0, C = c0, D = d0;
    for (let i = 0; i < 64; i++) {
      let F, g;
      if (i < 16) { F = (B & C) | (~B & D); g = i; }
      else if (i < 32) { F = (D & B) | (~D & C); g = (5 * i + 1) % 16; }
      else if (i < 48) { F = B ^ C ^ D; g = (3 * i + 5) % 16; }
      else { F = C ^ (B | ~D); g = (7 * i) % 16; }
      F = (F + A + MD5_K[i] + MD5_M[g]) | 0; A = D; D = C; C = B;
      B = (B + ((F << MD5_S[i]) | (F >>> (32 - MD5_S[i])))) | 0;
    }
    a0 = (a0 + A) | 0; b0 = (b0 + B) | 0; c0 = (c0 + C) | 0; d0 = (d0 + D) | 0;
  }
  return [a0, b0, c0, d0].map(word => { let out = ''; for (let i = 0; i < 4; i++) out += ((word >>> (8 * i)) & 255).toString(16).padStart(2, '0'); return out; }).join('');
}

function ImageURL(raw) {
  const url = new URL(String(raw).replace(/^http:/, 'https:').replace(/^\/\//, 'https://'));
  if (url.protocol !== 'https:' || url.username || url.password || url.port || !['hdslb.com', 'bilibili.com'].some(host => url.hostname === host || url.hostname.endsWith(`.${host}`))) throw new Error('未対応のサムネイル配信先です。');
  return url.href;
}
const MIXIN_ORDER = [46, 47, 18, 2, 53, 8, 23, 32, 15, 50, 10, 31, 58, 3, 45, 35, 27, 43, 5, 49, 33, 9, 42, 19, 29, 28, 14, 39, 12, 38, 41, 13, 37, 48, 7, 16, 24, 55, 40, 61, 26, 17, 0, 1, 60, 51, 30, 4, 22, 25, 54, 21, 56, 59, 6, 63, 57, 62, 11, 36, 20, 34, 44, 52];
function SignQuery(query, images, now = Date.now()) {
  let key = '';
  try { key = ['img_url', 'sub_url'].map(k => new URL(images?.[k]).pathname.split('/').at(-1).split('.')[0]).join(''); } catch {}
  if (!/^[a-f0-9]{64}$/i.test(key)) throw new Error('Bilibiliの署名情報を取得できません。');
  const salt = MIXIN_ORDER.map(i => key[i]).join('').slice(0, 32), params = { ...query, wts: Math.floor(now / 1000) };
  const encoded = Object.keys(params).sort().map(k => `${encodeURIComponent(k)}=${encodeURIComponent(String(params[k]).replace(/[!'()*]/g, ''))}`).join('&');
  return `${encoded}&w_rid=${Md5(encoded + salt)}`;
}
function MediaURL(raw) {
  const text = String(raw), u = new URL(/^http:/i.test(text) ? 'https:' + text.slice(5) : text); // httpはhttpsへ（URLのprotocolは、iOSの実行環境では書き換えられないため、文字列で）
  // akamaized.net は Bilibili の海外向け配信 CDN（upos-sz-mirrorakam 等）互換のため許可している（メディア取得時は Cookie 非送信）。
  if (u.protocol !== 'https:' || u.username || u.password || u.port || !['bilivideo.com', 'bilivideo.cn', 'bilivideo.net', 'hdslb.com', 'akamaized.net'].some(h => u.hostname === h || u.hostname.endsWith(`.${h}`))) throw new Error('未対応の動画配信先です。');
  return u.href;
}
// この動画では、待っても取得できないもの（配信の形式が合わない・試聴用など）。通信の失敗と見分けるための印を付ける。
const Unsupported = message => Object.assign(new Error(message), { unsupported: true });
function Stream(item) {
  const urls = [];
  for (const raw of [item.baseUrl || item.base_url || item.url, ...(item.backupUrl || item.backup_url || [])]) { try { urls.push(MediaURL(raw)); } catch { /* 許可外の配信先は使わない */ } }
  if (!urls.length) throw Unsupported('保存可能な動画配信先が見つかりません。');
  return { urls: [...new Set(urls)], bandwidth: Number.isSafeInteger(item.bandwidth) && item.bandwidth > 0 ? item.bandwidth : 0, size: Number.isSafeInteger(item.size) && item.size > 0 ? item.size : 0 };
}
// 配信の画質番号から決まる画質（縦長・横長の動画でも同じ呼び名になる）。
const QUALITY_HEIGHT = { 6: 240, 16: 360, 32: 480, 64: 720, 74: 720, 80: 1080 };
// byQuality：画素数ではなく画質番号で比べる（保存する映像の画質と同じ単位にそろえる）。
function SelectThumbnailVideo(info, byQuality = false) {
  const size = v => (byQuality && QUALITY_HEIGHT[v.id]) || Number(v.height) || ({ 16: 360, 32: 480, 64: 720, 80: 1080 }[v.id]) || 0;
  const candidates = [];
  for (const v of info?.dash?.video || []) {
    if (!/^avc1/i.test(v?.codecs || '') || v.drm) continue;
    const base = v.segment_base || v.SegmentBase;
    const initRange = ParseByteRange(base?.initialization ?? base?.Initialization, 64 * 1024);
    const indexRange = ParseByteRange(base?.index_range ?? base?.indexRange, 256 * 1024);
    if (!initRange || !indexRange) continue;
    candidates.push({
      raw: v,
      height: size(v),
      bandwidth: Number.isSafeInteger(v.bandwidth) && v.bandwidth > 0 ? v.bandwidth : 0,
      initStart: initRange.start,
      initEnd: initRange.end,
      indexStart: indexRange.start,
      indexEnd: indexRange.end
    });
  }
  if (!candidates.length) return null;
  // 1080p 以下の最高画質を優先し、同一画質なら通信量を抑えるため低ビットレート側を優先する。
  candidates.sort((a, b) =>
    (a.height > 1080) - (b.height > 1080) ||
    (a.height > 1080 ? a.height - b.height : b.height - a.height) ||
    a.bandwidth - b.bandwidth
  );
  for (const cand of candidates) {
    let stream;
    try { stream = Stream(cand.raw); } catch { continue; }
    return { urls: stream.urls, height: cand.height, initStart: cand.initStart, initEnd: cand.initEnd, indexStart: cand.indexStart, indexEnd: cand.indexEnd };
  }
  return null;
}
function SelectProbeVideo(info) {
  const size = v => Number(v.height) || ({ 16: 360, 32: 480, 64: 720, 80: 1080 }[v.id]) || 9999;
  const candidates = [];
  for (const v of info?.dash?.video || []) {
    if (!/^avc1/i.test(v?.codecs || '') || v.drm) continue;
    const base = v.segment_base || v.SegmentBase;
    const initRange = ParseByteRange(base?.initialization ?? base?.Initialization, 64 * 1024);
    const indexRange = ParseByteRange(base?.index_range ?? base?.indexRange, 256 * 1024);
    if (!initRange || !indexRange) continue;
    candidates.push({
      raw: v,
      height: size(v),
      bandwidth: Number.isSafeInteger(v.bandwidth) && v.bandwidth > 0 ? v.bandwidth : 0,
      initStart: initRange.start,
      initEnd: initRange.end,
      indexStart: indexRange.start,
      indexEnd: indexRange.end
    });
  }
  if (!candidates.length) return null;
  // 静止画判定の通信量を最小化するため、最低解像度（360p等）・最小ビットレートを優先する。
  candidates.sort((a, b) => a.height - b.height || a.bandwidth - b.bandwidth);
  for (const cand of candidates) {
    let stream;
    try { stream = Stream(cand.raw); } catch { continue; }
    return { urls: stream.urls, height: cand.height, initStart: cand.initStart, initEnd: cand.initEnd, indexStart: cand.indexStart, indexEnd: cand.indexEnd };
  }
  return null;
}
function SelectStreams(info, kind, height = 720, options = {}) {
  if (!['video', 'audio'].includes(kind)) throw new Error('保存形式が正しくありません。');
  if (!info || Number(info.is_preview) > 0 || Number(info.is_drm) > 0 || Number(info.drm_tech_type) > 0) throw Unsupported('試聴用・保護された動画は保存できません。');
  const preferHevc = options?.preferHevc === true;
  const audios = (info.dash?.audio || []).filter(a => /^mp4a/i.test(a.codecs || '') && !a.drm).sort((a, b) => (Number(b.bandwidth) || 0) - (Number(a.bandwidth) || 0));
  const size = v => Number(v.height) || ({ 16: 360, 32: 480, 64: 720, 80: 1080 }[v.id]) || 9999;
  const isAvc = v => /^avc1/i.test(v?.codecs || '') && !v.drm;
  const isHevc = v => /^(?:hev1|hvc1)/i.test(v?.codecs || '') && !v.drm;
  // iPhone版のHEVC優先時は同一解像度内で hvc1 > hev1 > avc1 の順に選ぶ（PC版は互換性維持のため常に avc1 のみ）。
  const codecRank = v => /^hvc1/i.test(v?.codecs || '') ? 0 : /^hev1/i.test(v?.codecs || '') ? 1 : 2;
  // HEVC優先のとき（結合に失敗してH.264で取り直すときを含む）は、縦長・横長の動画でも同じ画質になるよう、画素数ではなく配信の画質番号で比べる。
  const hevcMode = preferHevc || options?.hevcFailed === true;
  const quality = v => (hevcMode && QUALITY_HEIGHT[v.id]) || size(v);
  const order = wanted => (a, b) =>
    (quality(a) > wanted) - (quality(b) > wanted) ||
    (quality(a) > wanted ? quality(a) - quality(b) : quality(b) - quality(a)) ||
    (preferHevc ? codecRank(a) - codecRank(b) : 0) ||
    (a.bandwidth || 0) - (b.bandwidth || 0);
  const videos = (info.dash?.video || [])
    .filter(v => isAvc(v) || (preferHevc && isHevc(v)))
    .sort(order(height));
  // HEVCで保存できず480pを超えるときは、容量を抑えるため480p（なければ、それ以下で最高・さらになければ最も近い画質）にする。
  if (hevcMode && videos.length && !isHevc(videos[0]) && quality(videos[0]) > 480) videos.sort(order(480));
  if (audios.length && (kind === 'audio' || videos.length)) {
    const thumbnailVideo = SelectThumbnailVideo(info, hevcMode || options?.scene === true); // scene：サムネイルの1場面だけが目的（縦長の動画でも1080pを選べるよう、画質番号で比べる）
    const probeVideo = SelectProbeVideo(info); // 静止画の判定（動画）と、サムネイルの場面探し（音声だけの保存）に使う
    const chosenCodec = kind === 'video' && preferHevc && isHevc(videos[0]) ? 'hevc' : null;
    return {
      layout: 'dash',
      streams: (kind === 'audio' ? [audios[0]] : [videos[0], audios[0]]).map(Stream),
      height: kind === 'video' ? quality(videos[0]) : null,
      ...(chosenCodec ? { codec: chosenCodec } : {}),
      ...(thumbnailVideo ? { thumbnailVideo } : {}),
      ...(probeVideo ? { probeVideo } : {})
    };
  }
  if (Array.isArray(info.durl) && info.durl.length && info.durl.length <= 100) {
    const durlHeight = Number(info.quality) === 16 ? 360 : Number(info.quality) === 32 ? 480 : null;
    return { layout: info.durl.length === 1 ? 'muxed' : 'segments', streams: info.durl.map(Stream), height: durlHeight };
  }
  throw Unsupported('対応するH.264動画・AAC音声を取得できません。ログイン状態と動画の公開範囲を確認してください。');
}

// APIの応答（{code, data}）からデータを取り出す。ログイン要・リスク制御などは、方法を変えて再試行せず、停止して知らせる（stopBatch）。
function ApiData(result) {
  if (result && result.code === 0 && result.data) return result.data;
  const rawCode = result && result.code;
  const parsed = rawCode !== null && rawCode !== undefined && rawCode !== '' ? Number(rawCode) : NaN;
  const code = Number.isInteger(parsed) ? parsed : null;
  throw Object.assign(new Error(code === -101 ? 'Bilibiliへのログインが必要です。設定からログインしてください。' : `動画を取得できません（コード ${code ?? '不明'}）。公開範囲・利用制限を確認してください。`), { ...(code !== null ? { apiCode: code } : {}), stopBatch: [-101, -352, -412, -509].includes(code) });
}
const IdOf = video => video.videoId.startsWith('BV') ? { bvid: video.videoId } : { avid: video.videoId.slice(2) };
const ViewQuery = video => video.videoId.startsWith('BV') ? { bvid: video.videoId } : { aid: video.videoId.slice(2) };
// 曲の表紙：1本だけの動画は、公開されている動画のサムネイル（pic）。複数パートの動画は、pic が全パート共通で曲を見分けられないため、パートごとの先頭コマ。
// 先頭コマは真っ暗・真っ白のことが多いため、サムネイルに使えるかは、保存時に thumbnail-rule.cjs の規則で確かめる。
function CoverURL(details, page) {
  const candidates = (details?.pages?.length || 0) > 1 ? [page?.first_frame, details?.pic] : [details?.pic, page?.first_frame];
  for (const raw of candidates) { if (!raw) continue; try { return ImageURL(raw); } catch { /* サムネイルは任意。許可外の配信先は使わない */ } }
  return null;
}
const QUALITY = { 360: 16, 480: 32, 720: 64, 1080: 80 };
function PlayQuery(video, page, height) {
  if (!page || !/^[1-9]\d{0,19}$/.test(String(page.cid))) throw Unsupported('指定したパートの動画を取得できません。');
  return { ...IdOf(video), cid: String(page.cid), qn: String(QUALITY[height] || 64), fnval: '16', fnver: '0', fourk: '0' };
}
// 通信の流れ（view → playurl →（未対応のときだけ）署名つきplayurl）。request(endpoint, query) → 応答のJSON。
// 戻り値：{ resolved, details, verified }。verified：動画IDの別表記（av/BV）が確認できたか（呼び出し側が記録に使う）。
// 通信の順番を決めるジェネレーター：{ endpoint, query } を yield し、応答のJSONを受け取る（通信の方法は呼び出し側。共通テストデータでは、決まった応答を順に渡して確かめる）。
function* ResolveSteps(video, kind, height = 720, now = Date.now(), options = {}) {
  const details = ApiData(yield { endpoint: '/x/web-interface/view', query: ViewQuery(video) });
  const page = details.pages?.find(p => p.page === video.part), query = PlayQuery(video, page, height);
  let response = yield { endpoint: '/x/player/playurl', query };
  // 未対応エンドポイントだけを切り替え、認証・レート制限では再試行しない。
  if (response && [-400, -404].includes(response.code)) {
    const nav = yield { endpoint: '/x/web-interface/nav', query: {} };
    if (!nav?.data?.wbi_img) ApiData(nav);
    response = yield { endpoint: '/x/player/wbi/playurl', query: SignQuery(query, nav?.data?.wbi_img || {}, now) };
  }
  const info = ApiData(response);
  const identity = VideoIdentity(video, details);
  const resolved = { ...SelectStreams(info, kind, height, options), kind, url: video.url, aliases: identity.aliases, thumbnailURL: CoverURL(details, page), duration: Number(page.duration || details.duration || info.timelength / 1000) || 0 };
  return { resolved, details, verified: identity.verified };
}
async function ResolveWith(request, video, kind, height = 720, now = Date.now(), options = {}) {
  const steps = ResolveSteps(video, kind, height, now, options);
  let step = steps.next();
  while (!step.done) step = steps.next(await request(step.value.endpoint, step.value.query));
  return step.value;
}
// 動画のURL（または BV/av）から、解決する。
const ResolveEntry = (request, url, kind, height, now) => ResolveWith(request, ParseBilibili(url), kind, height, now);
// サムネイルに使う動画の場面（PC版と同じ規則）：60秒付近。長さが分かる短い動画は、長さの30%（1秒以上）。
function FrameTarget(duration) { const length = Number(duration); return length > 0 ? Math.min(60, Math.max(1, length * 0.3)) : 60; }
// 公式のプレビュー画像（videoshot：一定間隔の場面を並べた画像）から、目標の時刻に最も近い1コマを選ぶ。戻り値：{ sheet, x, y, width, height, time }（sheet はプレビュー画像のURL）。選べなければ null。
function ShotCell(shot, target, duration) {
  const times = Array.isArray(shot && shot.index) ? shot.index : [], images = Array.isArray(shot && shot.image) ? shot.image : [];
  const columns = Number(shot && shot.img_x_len), rows = Number(shot && shot.img_y_len), width = Number(shot && shot.img_x_size), height = Number(shot && shot.img_y_size);
  if (![columns, rows, width, height].every(n => Number.isInteger(n) && n > 0 && n < 4000) || !times.length || !images.length) return null;
  const wanted = Math.min(target, Number(duration) > 0 ? Number(duration) * 0.5 : target);
  let best = 0;
  for (let i = 0; i < times.length; i++) if (Math.abs(times[i] - wanted) < Math.abs(times[best] - wanted)) best = i;
  const perSheet = columns * rows, sheet = images[Math.floor(best / perSheet)];
  if (!sheet) return null;
  const position = best % perSheet;
  let url; try { url = ImageURL(sheet); } catch { return null; }
  return { sheet: url, x: (position % columns) * width, y: Math.floor(position / columns) * height, width, height, time: times[best] };
}
module.exports = { CoverURL, FrameTarget, ShotCell, Md5, ImageURL, SignQuery, MediaURL, Stream, SelectStreams, SelectThumbnailVideo, SelectProbeVideo, ApiData, ViewQuery, PlayQuery, ResolveSteps, ResolveWith, ResolveEntry };
