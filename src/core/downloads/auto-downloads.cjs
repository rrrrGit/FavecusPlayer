'use strict';
// プレイリスト単位の自動オフライン保存設定（端末内専用・同期しない）と未保存曲の抽出。
// 保存先：userData/auto-downloads.json（原子的置換＋.bak。破損時は .broken-* へ退避し、既存メディアは一切消さない）。

const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');

const ALLOWED_KINDS = new Set(['audio', 'video']);
const ALLOWED_HEIGHTS = new Set([360, 480, 720, 1080]);
const ID_RE = /^[a-f0-9-]{36}$/;

function NormalizeRule(input) {
  if (!input || typeof input !== 'object' || input.kind === 'off' || !ALLOWED_KINDS.has(input.kind)) return null;
  const kind = input.kind;
  const rawHeight = Number(input.height);
  const height = ALLOWED_HEIGHTS.has(rawHeight) ? rawHeight : 720;
  return { kind, height, includeChildren: input.includeChildren === true, ...(kind === 'video' && input.audioForStillVideo === true ? { audioForStillVideo: true } : {}) };
}

class AutoDownloadStore {
  constructor(file) {
    this.file = file;
    this.rules = this.Read();
  }

  Read() {
    for (const candidate of [this.file, `${this.file}.bak`]) {
      if (!fs.existsSync(candidate)) continue;
      try {
        const parsed = JSON.parse(fs.readFileSync(candidate, 'utf8'));
        if (!parsed || parsed.version !== 1 || !parsed.rules || typeof parsed.rules !== 'object' || Array.isArray(parsed.rules)) {
          throw new Error('format');
        }
        const rules = Object.create(null);
        for (const [id, raw] of Object.entries(parsed.rules)) {
          if (!ID_RE.test(id)) continue;
          const clean = NormalizeRule(raw);
          if (clean) rules[id] = clean;
        }
        return rules;
      } catch {
        if (candidate === this.file) {
          const broken = `${this.file}.broken-${Date.now()}-${randomUUID().slice(0, 8)}`;
          try { fs.renameSync(this.file, broken); } catch {}
        }
      }
    }
    return Object.create(null);
  }

  Save() {
    const dir = path.dirname(this.file);
    fs.mkdirSync(dir, { recursive: true });
    const plain = {};
    for (const [id, rule] of Object.entries(this.rules)) plain[id] = { ...rule };
    const text = JSON.stringify({ version: 1, rules: plain }, null, 2);
    const id = randomUUID().slice(0, 8);
    const temp = `${this.file}.${id}.tmp`, bakTemp = `${this.file}.bak.${id}.tmp`;
    fs.writeFileSync(temp, text, { encoding: 'utf8', mode: 0o600, flag: 'wx' });
    try {
      if (fs.existsSync(this.file)) {
        try {
          fs.copyFileSync(this.file, bakTemp);
          fs.renameSync(bakTemp, `${this.file}.bak`);
        } catch {
          try { fs.rmSync(bakTemp, { force: true }); } catch {}
        }
      }
      fs.renameSync(temp, this.file);
    } catch (error) {
      try { fs.rmSync(temp, { force: true }); } catch {}
      try { fs.rmSync(bakTemp, { force: true }); } catch {}
      throw error;
    }
  }

  All() {
    const out = {};
    for (const [id, rule] of Object.entries(this.rules)) out[id] = { ...rule };
    return out;
  }

  Get(playlistId) {
    const id = String(playlistId || '');
    return Object.hasOwn(this.rules, id) ? { ...this.rules[id] } : null;
  }

  Set(playlistId, input) {
    const id = String(playlistId || '');
    if (!ID_RE.test(id)) throw new Error('プレイリストIDが正しくありません。');
    const rule = NormalizeRule(input);
    const prev = Object.hasOwn(this.rules, id) ? this.rules[id] : null;
    if (rule) this.rules[id] = rule;
    else delete this.rules[id];
    try {
      this.Save();
    } catch (error) {
      if (prev) this.rules[id] = prev;
      else delete this.rules[id];
      throw error;
    }
    return rule ? { ...rule } : null;
  }

  Prune(validIds) {
    const valid = new Set(validIds);
    let changed = false;
    for (const id of Object.keys(this.rules)) {
      if (!valid.has(id)) {
        delete this.rules[id];
        changed = true;
      }
    }
    if (changed) {
      try { this.Save(); } catch {}
    }
    return changed;
  }

  // 未保存の Bilibili 曲を (kind, height, audioForStillVideo) ごとにまとめて最初の 1 バッチだけ返す。
  NextPendingBatch(store, offline, attempted = new Set(), stillCache = null) {
    const playlists = store?.data?.playlists || [];
    if (!playlists.length) return null;
    const byId = new Map(playlists.map(p => [p.id, p]));
    const groups = new Map();
    const seenPerGroup = new Map();

    for (const [playlistId, rule] of Object.entries(this.rules)) {
      const playlist = byId.get(playlistId);
      if (!playlist) continue;
      const entries = rule.includeChildren
        ? store.Entries(playlistId)
        : playlist.entries.map(e => ({ ...e, playlistId }));
      const audioForStill = rule.kind === 'video' && rule.audioForStillVideo === true;
      const groupKey = `${rule.kind}|${rule.kind === 'video' ? rule.height : 0}|${audioForStill ? 1 : 0}`;
      if (!seenPerGroup.has(groupKey)) seenPerGroup.set(groupKey, new Set());
      const seen = seenPerGroup.get(groupKey);
      for (const entry of entries) {
        if (entry.type !== 'bilibili' || !entry.url) continue;
        const attemptKey = `${entry.url}|${rule.kind}|${rule.kind === 'video' ? rule.height : 0}|${audioForStill ? 1 : 0}`;
        if (seen.has(attemptKey) || attempted.has(attemptKey)) continue;
        // すでに保存済み（動画の場合は指定画質以上、または1枚絵判定済みで音声保存済み）ならスキップ
        const cached = offline.Find(entry, rule.kind, rule.kind !== 'audio');
        if (cached && (rule.kind === 'audio' || (cached.requestedHeight || cached.height || 0) >= rule.height || cached.height >= rule.height)) {
          continue;
        }
        if (audioForStill && stillCache) {
          const mediaKey = typeof offline.StillCacheKey === 'function' ? offline.StillCacheKey(entry) : entry.url;
          if (stillCache.Get(mediaKey) === true && offline.Find(entry, 'audio', false)) {
            continue;
          }
        }
        seen.add(attemptKey);
        if (!groups.has(groupKey)) {
          groups.set(groupKey, { kind: rule.kind, height: rule.height, audioForStillVideo: audioForStill, playlistId, playlistName: playlist.name, entries: [], attemptKeys: [] });
        }
        const g = groups.get(groupKey);
        g.entries.push(entry);
        g.attemptKeys.push(attemptKey);
      }
    }

    for (const batch of groups.values()) {
      if (batch.entries.length > 0) return batch;
    }
    return null;
  }
}

module.exports = { AutoDownloadStore, NormalizeRule };
