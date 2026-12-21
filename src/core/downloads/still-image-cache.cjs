'use strict';
// 1枚絵（ほぼ静止画）動画の判定結果キャッシュ（端末内専用・同期しない）。
// 自動保存で同じ曲を繰り返し判定し直すのを防ぐ。原子的保存＋.bak 復旧・破損退避。
const fs = require('node:fs');
const path = require('node:path');
const { randomUUID } = require('node:crypto');

const MAX_ITEMS = 20000;

class StillImageCache {
  constructor(file) {
    this.file = file;
    this.items = this.Read();
  }

  Read() {
    for (const candidate of [this.file, `${this.file}.bak`]) {
      if (!fs.existsSync(candidate)) continue;
      try {
        const parsed = JSON.parse(fs.readFileSync(candidate, 'utf8'));
        if (!parsed || parsed.version !== 1 || !parsed.items || typeof parsed.items !== 'object' || Array.isArray(parsed.items)) {
          throw new Error('format');
        }
        const out = Object.create(null);
        let count = 0;
        for (const [key, entry] of Object.entries(parsed.items)) {
          if (!key || typeof key !== 'string' || !entry || typeof entry.still !== 'boolean') continue;
          const at = Number.isSafeInteger(entry.at) && entry.at >= 0 ? entry.at : 0;
          out[key] = { still: entry.still, at };
          if (++count >= MAX_ITEMS) break;
        }
        return out;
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
    const entries = Object.entries(this.items);
    if (entries.length > MAX_ITEMS) {
      entries.sort((a, b) => (b[1].at || 0) - (a[1].at || 0));
      entries.length = MAX_ITEMS;
      const trimmed = Object.create(null);
      for (const [k, v] of entries) trimmed[k] = v;
      this.items = trimmed;
    }
    const plain = {};
    for (const [k, v] of Object.entries(this.items)) plain[k] = { still: v.still, at: v.at };
    const text = JSON.stringify({ version: 1, items: plain }, null, 2);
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

  Get(key) {
    const k = String(key || '');
    return k && Object.hasOwn(this.items, k) ? this.items[k].still : null;
  }

  Set(key, still) {
    const k = String(key || '');
    if (!k || typeof still !== 'boolean') return;
    this.items[k] = { still, at: Date.now() };
    try { this.Save(); } catch {}
  }
}

module.exports = { StillImageCache };
