'use strict';
// Bilibili の短縮 URL（b23.tv / bili2233.cn）を 1 ホップのリダイレクトだけ確認して通常動画 URL へ展開する（PC版用）。
// Cookie は送らず、転送先が公式 Bilibili 動画ページ（https://(www.|m.)?bilibili.com/video/…）のときだけ採用する。

const SHORT_HOSTS = new Set(['b23.tv', 'bili2233.cn']);
const VIDEO_HOSTS = new Set(['www.bilibili.com', 'bilibili.com', 'm.bilibili.com']);
const SHORT_URL_RE = /https?:\/\/(?:b23\.tv|bili2233\.cn)\/[^\s<>"'【】\]）)】」]+/gi;
const TRAILING_PUNCT_RE = /[，。,;；）)\]]+$/;

function IsShortBilibiliURL(raw) {
  try {
    const u = new URL(String(raw || '').trim());
    return (u.protocol === 'https:' || u.protocol === 'http:') && !u.username && !u.password && !u.port && SHORT_HOSTS.has(u.hostname.toLowerCase());
  } catch {
    return false;
  }
}

function IsAllowedVideoTarget(raw) {
  try {
    const u = new URL(String(raw || ''));
    return u.protocol === 'https:' && !u.username && !u.password && !u.port && VIDEO_HOSTS.has(u.hostname.toLowerCase()) && u.pathname.startsWith('/video/');
  } catch {
    return false;
  }
}

async function ResolveShortBilibiliURL(raw, fetchImpl = globalThis.fetch) {
  const cleaned = String(raw || '').trim().replace(TRAILING_PUNCT_RE, '');
  if (!IsShortBilibiliURL(cleaned) || typeof fetchImpl !== 'function') return null;
  const target = cleaned.replace(/^http:/i, 'https:');
  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), 10000);
  try {
    const res = await fetchImpl(target, {
      method: 'GET',
      redirect: 'manual',
      credentials: 'omit',
      headers: { 'User-Agent': 'Mozilla/5.0' },
      signal: controller.signal,
    });
    const location = res?.headers?.get?.('location') || res?.headers?.location || '';
    await res?.body?.cancel?.().catch?.(() => {});
    if (!location) return null;
    const resolved = new URL(location, target).href.replace(/^http:/i, 'https:');
    return IsAllowedVideoTarget(resolved) ? resolved : null;
  } catch {
    return null;
  } finally {
    clearTimeout(timer);
  }
}

async function ExpandShortBilibiliURLs(text, fetchImpl = globalThis.fetch) {
  const source = String(text || '');
  const matches = source.match(SHORT_URL_RE);
  if (!matches || !matches.length) return source;
  const unique = [...new Set(matches.map(m => m.replace(TRAILING_PUNCT_RE, '')))].slice(0, 100);
  const resolvedMap = new Map();
  let cursor = 0;
  await Promise.all(Array.from({ length: Math.min(3, unique.length) }, async () => {
    while (cursor < unique.length) {
      const link = unique[cursor++];
      const expanded = await ResolveShortBilibiliURL(link, fetchImpl);
      if (expanded) resolvedMap.set(link, expanded);
    }
  }));
  if (!resolvedMap.size) return source;
  return source.replace(SHORT_URL_RE, raw => {
    const trimmed = raw.replace(TRAILING_PUNCT_RE, '');
    const suffix = raw.slice(trimmed.length);
    const expanded = resolvedMap.get(trimmed);
    return expanded ? expanded + suffix : raw;
  });
}

module.exports = { IsShortBilibiliURL, IsAllowedVideoTarget, ResolveShortBilibiliURL, ExpandShortBilibiliURLs };
