'use strict';
// 曲全体のRMSを目標 −16 dBFSへ近づける。補正は上下約12 dBまで。
// ・測った結果は、曲のファイルごとに端末内へ覚える（ファイルが変わったら測り直す）。同期しない。
const fs = require('node:fs');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { ReadJson, WriteJsonAtomic } = require('../storage/json-file.cjs');

const TARGET_DB = -16;
const MIN_GAIN = 0.25;

// 平均音量（dBFS）から、再生音量の倍率（0.25〜4）。測れない・無音に近い曲は、1（変えない）。
function Gain(meanDb) {
  if (!Number.isFinite(meanDb) || meanDb <= -60) return 1;
  const gain = 10 ** ((TARGET_DB - meanDb) / 20);
  return Math.max(MIN_GAIN, Math.min(4, gain));
}

// ffmpeg の volumedetect の出力（stderr）から、mean_volume（dB）を取り出す。なければ null。
function ParseMeanVolume(text) {
  const match = /mean_volume:\s*(-?\d+(?:\.\d+)?)\s*dB/.exec(String(text));
  return match ? Number(match[1]) : null;
}

function Measure(executable, file, { timeoutMs = 120000, spawnFn = spawn, onSpawn = null, onExit = null } = {}) {
  return new Promise(resolve => {
    let output = '', done = false;
    let child;
    const finish = value => { if (!done) { done = true; clearTimeout(timer); if (child) onExit?.(child); resolve(value); } };
    try { child = spawnFn(executable, ['-nostdin', '-hide_banner', '-protocol_whitelist', 'file,pipe', '-i', path.resolve(file), '-vn', '-af', 'volumedetect', '-f', 'null', '-'], { windowsHide: true, stdio: ['ignore', 'ignore', 'pipe'] }); }
    catch { resolve(null); return; }
    onSpawn?.(child);
    const timer = setTimeout(() => { try { child.kill(); } catch {} finish(null); }, timeoutMs);
    child.stderr?.on('data', chunk => { output += chunk; if (output.length > 200000) output = output.slice(-100000); });
    child.once('error', () => finish(null));
    child.once('close', code => finish(code === 0 ? ParseMeanVolume(output) : null));
  });
}

class LoudnessStore {
  constructor(file, executable, options = {}) {
    this.file = file; this.executable = executable; this.options = options; this.pending = new Map(); this.records = Object.create(null); this.activeChildren = new Set(); this.disposed = false;
    const data = ReadJson(file);
    if (data?.version === 1 && data.records && typeof data.records === 'object' && !Array.isArray(data.records)) {
      for (const [key, value] of Object.entries(data.records)) {
        if (key !== '__proto__' && key !== 'constructor' && key !== 'prototype' && value && typeof value === 'object' && Number.isFinite(value.meanDb)) {
          this.records[key] = { meanDb: value.meanDb, at: Number.isFinite(value.at) ? value.at : 0 };
        }
      }
      if (!options.downloads) this.Prune();
    }
  }
  Save() { return WriteJsonAtomic(this.file, { version: 1, records: this.records }); }
  // ファイルの識別（パス・大きさ・更新時刻）。変わったら、測り直す。
  Identity(file) { try { const stat = fs.statSync(file); return `${path.resolve(file)}|${stat.size}|${Math.floor(stat.mtimeMs)}`; } catch { return null; } }
  Cached(file, identity = this.Identity(file)) {
    const record = identity && Object.hasOwn(this.records, identity) ? this.records[identity] : null;
    return record && Number.isFinite(record.meanDb) ? Gain(record.meanDb) : null;
  }
  // 倍率。測ったことがあれば、すぐ返す。なければ測る（同じファイルの同時の測定は、1回にまとめる）。測れなければ 1。
  async GainFor(file) {
    if (this.disposed) return 1;
    const identity = this.Identity(file);
    const cached = this.Cached(file, identity);
    if (cached !== null) return cached;
    if (!identity || !this.executable) return 1;
    if (!this.pending.has(identity)) {
      this.pending.set(identity, this.Limited(() => {
        if (this.disposed) return null;
        return Measure(this.executable, file, { ...this.options, onSpawn: child => this.activeChildren.add(child), onExit: child => this.activeChildren.delete(child) });
      }).then(meanDb => {
        if (meanDb !== null && !this.disposed) { this.records[identity] = { meanDb, at: Date.now() }; this.Prune(); this.Save(); }
        return meanDb;
      }).finally(() => this.pending.delete(identity)));
    }
    const meanDb = await this.pending.get(identity);
    return meanDb === null ? 1 : Gain(meanDb);
  }
  Dispose() {
    this.disposed = true;
    for (const child of this.activeChildren) { try { child.kill(); } catch {} }
    this.activeChildren.clear();
  }
  // 同時に動かす ffmpeg は2つまで（連続で曲送りしても、プロセスが増え続けない）。順番待ちは先着順。
  Limited(task) {
    const limit = this.options.maxConcurrent || 2;
    this.running = this.running || 0; this.waiting = this.waiting || [];
    const run = () => { this.running++; return Promise.resolve().then(task).finally(() => { this.running--; this.waiting.shift()?.(); }); };
    if (this.running < limit) return run();
    return new Promise(resolve => this.waiting.push(() => resolve(run())));
  }
  // 保存曲は再生時に測らないので、ほかの曲の上限には含めない。
  Prune() {
    const downloads = this.options.downloads;
    if (Object.keys(this.records).length <= 2000 + (downloads?.size || 0)) return;
    const keys = Object.keys(this.records).filter(key => !downloads?.has(key.split('|')[0]));
    if (keys.length <= 2000) return;
    for (const key of keys.sort((a, b) => (this.records[a]?.at || 0) - (this.records[b]?.at || 0)).slice(0, keys.length - 2000)) delete this.records[key];
  }
}

module.exports = { Gain, ParseMeanVolume, Measure, LoudnessStore, TARGET_DB, MIN_GAIN };
