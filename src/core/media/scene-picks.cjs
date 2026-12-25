'use strict';
// ローカルの動画で選んだ場面の時刻の記録（端末内だけ・同期しない）。同じファイルを、起動のたびに調べ直さないために使う。
// なくなっても調べ直すだけなので、壊れていたら空から始める。ファイルの大きさ・更新日時・選び方の版が変わったら、調べ直す。
const fs = require('node:fs');
const { randomUUID } = require('node:crypto');
const { THUMBNAIL_RULE } = require('./thumbnail-rule.cjs');

const MAX_ITEMS = 5000;
const Valid = scene => Number.isFinite(scene?.seconds) && scene.seconds >= 0 && (scene.crop === null || Array.isArray(scene.crop) && scene.crop.length === 4 && scene.crop.every(value => Number.isFinite(value) && value >= 0 && value <= 1) && scene.crop[2] > 0 && scene.crop[3] > 0);
class ScenePicks {
  constructor(file) { this.file = file; this.items = null; }
  Load() {
    if (this.items) return this.items;
    this.items = new Map();
    try {
      const data = JSON.parse(fs.readFileSync(this.file, 'utf8'));
      if (data?.version === 1 && data.rule === THUMBNAIL_RULE && Array.isArray(data.items)) for (const [key, scene] of data.items.slice(-MAX_ITEMS)) if (typeof key === 'string' && (scene === null || Valid(scene))) this.items.set(key, scene);
    } catch { /* まだない・壊れている */ }
    return this.items;
  }
  Key(target) { try { const stat = fs.statSync(target); return `${target}|${stat.size}|${Math.round(stat.mtimeMs)}`; } catch { return null; } }
  // 戻り値：{ seconds, crop }。調べたが使える場面がなかったときは null、記録がなければ undefined。
  Get(target) { const key = this.Key(target); return key ? this.Load().get(key) : undefined; }
  Set(target, scene) {
    const key = this.Key(target); if (!key) return;
    const items = this.Load(); for (const known of items.keys()) if (known.startsWith(`${target}|`)) items.delete(known);
    items.set(key, scene); while (items.size > MAX_ITEMS) items.delete(items.keys().next().value);
    const temporary = `${this.file}.${randomUUID().slice(0, 8)}.tmp`;
    try { fs.writeFileSync(temporary, JSON.stringify({ version: 1, rule: THUMBNAIL_RULE, items: [...items] }), { flag: 'wx' }); fs.renameSync(temporary, this.file); }
    catch { try { fs.rmSync(temporary, { force: true }); } catch {} }
  }
}
module.exports = { ScenePicks };
