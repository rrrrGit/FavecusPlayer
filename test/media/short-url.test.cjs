'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { IsShortBilibiliURL, IsAllowedVideoTarget, ResolveShortBilibiliURL, ExpandShortBilibiliURLs } = require('../../src/core/bilibili/short-url.cjs');
const { ParseBilibili, ShareTitle } = require('../../src/core/bilibili/urls.cjs');

test('short-url validates hosts and resolves 1-hop Bilibili video redirects without cookies', async () => {
  assert.equal(IsShortBilibiliURL('https://b23.tv/abc123'), true);
  assert.equal(IsShortBilibiliURL('https://bili2233.cn/xyz'), true);
  assert.equal(IsShortBilibiliURL('https://example.com/abc'), false);
  assert.equal(IsAllowedVideoTarget('https://www.bilibili.com/video/BV1xx411c7mD/?p=2'), true);
  assert.equal(IsAllowedVideoTarget('https://evil.example.com/video/BV1xx411c7mD/'), false);

  const seen = [];
  const fakeFetch = async (url, options) => {
    seen.push({ url, options });
    if (url === 'https://b23.tv/good1') {
      return { status: 302, headers: new Headers({ location: 'https://www.bilibili.com/video/BV1xx411c7mD/?p=2&share_source=copy' }) };
    }
    if (url === 'https://b23.tv/evil') {
      return { status: 302, headers: new Headers({ location: 'https://evil.example.com/phish' }) };
    }
    return { status: 404, headers: new Headers() };
  };

  assert.equal(await ResolveShortBilibiliURL('http://b23.tv/good1', fakeFetch), 'https://www.bilibili.com/video/BV1xx411c7mD/?p=2&share_source=copy');
  assert.equal(seen[0].options.redirect, 'manual');
  assert.equal(seen[0].options.credentials, 'omit');
  assert.equal(await ResolveShortBilibiliURL('https://b23.tv/evil', fakeFetch), null, 'Bilibili 動画ページ以外の転送先は拒否');

  seen.length = 0;
  const input = '【君色シグナル】 https://b23.tv/good1\nhttps://b23.tv/good1\nhttps://b23.tv/evil';
  const expanded = await ExpandShortBilibiliURLs(input, fakeFetch);
  assert.equal(seen.length, 2, '同一の短縮 URL は 1 回だけ通信する');
  const lines = expanded.split('\n');
  assert.equal(ShareTitle(lines[0]), '君色シグナル');
  assert.equal(ParseBilibili(lines[0]).videoId, 'BV1xx411c7mD');
  assert.equal(ParseBilibili(lines[0]).part, 2);
  assert.equal(ParseBilibili(lines[1]).videoId, 'BV1xx411c7mD');
  assert.equal(lines[2], 'https://b23.tv/evil', '拒否された短縮 URL は置換しない');
});

test('PC preload, IPC, and entry menu wire b23.tv expansion and revealSavedFile', () => {
  const root = path.join(__dirname, '../..');
  const read = rel => fs.readFileSync(path.join(root, rel), 'utf8');
  assert.match(read('src/main/ipc-library.cjs'), /ExpandShortBilibiliURLs/);
  assert.match(read('src/main/ipc-downloads.cjs'), /Handle\('downloads:reveal'/);
  assert.match(read('src/main/ipc-downloads.cjs'), /shell\.showItemInFolder\(target\)/);
  assert.match(read('src/preloads/ui.cjs'), /revealSavedFile: invoke\('downloads:reveal'\)/);
  assert.match(read('src/ui/app/03-downloads.js'), /api\.revealSavedFile\(/);
});
