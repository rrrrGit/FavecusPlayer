'use strict';
// iPhone版（JavaScriptCore）のBilibili情報取得の入口。通信はSwiftが用意した host（globalThis.__favecusHost）の request(method, url, JSON文字列{headers, body}) を通す
// （Cookieの付与・接続先の制限・通信そのものはSwift側。api.bilibili.com 宛てだけにCookieを付ける）。
// 規則は、Windows版と共通の bilibili-resolve.cjs。ここは、ステータスの扱いと、結果の整形だけ。
// 方針：ログイン要・リスク制御（412・-352など）では、方法を変えて再試行せず、停止して知らせる。保護された動画・試聴用は扱わない。
const { ResolveWith, ApiData, ViewQuery, CoverURL, FrameTarget, ShotCell } = require('./bilibili-resolve.cjs');
const { ParseBilibili } = require('./urls.cjs');

const Host = () => { const host = globalThis.__favecusHost; if (!host) throw new Error('通信の接続先（host）が用意されていません。'); return host; };
const Fail = error => ({
  error: String(error && error.message || error),
  ...(error && error.stopBatch ? { stopBatch: true } : {}),
  ...(error && error.httpStatus ? { httpStatus: error.httpStatus } : {}),
  ...(error && Number.isInteger(error.apiCode) ? { apiCode: error.apiCode } : {}),
  ...(error && error.retryable ? { retryable: true } : {}),
  ...(error && error.unsupported ? { unsupported: true } : {}),
});
const Encode = query => typeof query === 'string' ? query : Object.keys(query).map(key => `${encodeURIComponent(key)}=${encodeURIComponent(String(query[key]))}`).join('&');

// api.bilibili.com への要求。応答のJSONを返す。HTTPの失敗は、停止して知らせる（401・412・429は、続けて試さない）。
function Requester() {
  const host = Host();
  return async (endpoint, query) => {
    let raw;
    try {
      raw = await host.request('GET', `https://api.bilibili.com${endpoint}?${Encode(query)}`, JSON.stringify({ headers: { Referer: 'https://www.bilibili.com/' }, body: null }));
    } catch (error) {
      const msg = String(error && error.message || error);
      const retryable = !!(error && error.retryable) || /^RETRYABLE:/i.test(msg);
      throw Object.assign(new Error(msg.replace(/^RETRYABLE:\s*/i, '')), { retryable });
    }
    const response = JSON.parse(raw);
    if (response.networkError) {
      throw Object.assign(new Error(String(response.error || '通信に失敗しました。')), { retryable: response.retryable !== false });
    }
    if (response.status < 200 || response.status >= 300) {
      throw Object.assign(new Error(`Bilibiliから情報を取得できません（HTTP ${response.status}）。ログイン状態を確認し、時間を置いて再実行してください。`), { httpStatus: response.status, stopBatch: [401, 412, 429].includes(response.status), retryable: response.status === 403 || response.status >= 500 });
    }
    return response.json;
  };
}

// 直前に取得した動画の情報。表紙の確認に続けて、同じ動画の場面の配信を調べるとき（scene）だけ使い、もう一度は問い合わせない。
const VIEW_LIFE_MS = 60000, MAX_VIEWS = 8, views = new Map();
function RememberView(id, details) { views.delete(id); views.set(id, { at: Date.now(), details }); while (views.size > MAX_VIEWS) views.delete(views.keys().next().value); }
function SceneRequester(video) {
  const request = Requester(), known = views.get(video.videoId); views.delete(video.videoId);
  if (!known || Date.now() - known.at >= VIEW_LIFE_MS) return request;
  return async (endpoint, query) => endpoint === '/x/web-interface/view' ? { code: 0, data: known.details } : request(endpoint, query);
}
// 配信先を決める。options：{ url, kind: 'audio'|'video', height, preferHevc?, hevcFailed?, scene? }。scene：サムネイルの1場面だけが目的。戻り値：{ resolved, verified } または { error, stopBatch?, httpStatus?, apiCode?, unsupported? }
async function Resolve(options) {
  try {
    const video = ParseBilibili(options.url), scene = options.scene === true;
    const result = await ResolveWith(scene ? SceneRequester(video) : Requester(), video, options.kind, options.height || 720, Date.now(), { preferHevc: options.preferHevc === true, hevcFailed: options.hevcFailed === true, scene });
    return { resolved: result.resolved, verified: result.verified };
  } catch (error) { return Fail(error); }
}
// ログイン状態（/x/web-interface/nav）。戻り値：{ loggedIn, uid?, name? }
async function Profile() {
  try {
    const result = await Requester()('/x/web-interface/nav', {});
    const data = result && result.data;
    if (result && result.code === 0 && data && data.isLogin && Number.isSafeInteger(data.mid)) return { loggedIn: true, uid: String(data.mid), name: String(data.uname || '').slice(0, 60) };
    // ログアウト扱い（保存したログイン情報を消す）のは、未ログインを示す -101 のときだけ。リスク制御・混雑などは、消さずに停止して知らせる。
    if (result && (result.code === -101 || (result.code === 0 && data && data.isLogin === false))) return { loggedIn: false };
    return { error: `Bilibiliから情報を取得できません（コード ${result && result.code}）。時間を置いて再実行してください。`, stopBatch: true };
  } catch (error) { return Fail(error); }
}
// 動画の情報（曲を追加するときの曲名・長さ）。viewだけを呼ぶ。options：{ url }。戻り値：{ title, duration } または { error }
async function Info(options) {
  try {
    const video = ParseBilibili(options.url);
    const details = ApiData(await Requester()('/x/web-interface/view', ViewQuery(video))); RememberView(video.videoId, details);
    const page = (details.pages || []).find(p => p.page === video.part) || {};
    const base = String(details.title || '').trim();
    const title = (video.part > 1 && page.part ? `${base} P${video.part} ${page.part}` : base).slice(0, 200);
    return { title, duration: Number(page.duration || details.duration) || 0, thumbnailURL: CoverURL(details, page) };
  } catch (error) { return Fail(error); }
}
// 動画の特定の場面（60秒付近）の1コマの場所（公式のプレビュー画像 videoshot の中）。view と videoshot だけを呼ぶ。options：{ url }。
// 戻り値：{ cell: { sheet, x, y, width, height, time } } または { error }（プレビュー画像のない動画は error）
async function Shots(options) {
  try {
    const video = ParseBilibili(options.url), request = Requester();
    const details = ApiData(await request('/x/web-interface/view', ViewQuery(video)));
    const page = (details.pages || []).find(p => p.page === video.part);
    if (!page || !page.cid || !details.bvid) throw new Error('動画の情報を確認できません。');
    const duration = Number(page.duration || details.duration) || 0;
    const shot = ApiData(await request('/x/player/videoshot', { bvid: details.bvid, cid: page.cid, index: 1 }));
    const cell = ShotCell(shot, FrameTarget(duration), duration);
    if (!cell) throw new Error('この動画には、場面のプレビュー画像がありません。');
    return { cell };
  } catch (error) { return Fail(error); }
}
module.exports = { Resolve, Profile, Info, Shots };
