'use strict';
// 再生速度（v0.7.4）。0.5〜2.0倍の7段階。この端末内だけに保存し、同期しない。iPhone版（PlaybackSpeed.swift）と同じ段階。
const { ReadJsonProtected, WriteJsonAtomic } = require('../storage/json-file.cjs');

const OPTIONS = Object.freeze([0.5, 0.75, 1, 1.25, 1.5, 1.75, 2]);
const ValidSpeedDoc = raw => !!raw && typeof raw === 'object' && !Array.isArray(raw) && raw.version === 1 && typeof raw.speed === 'number' && Number.isFinite(raw.speed);

// 選べる値のうち、いちばん近いもの（数でない・範囲外は 1）。
function Nearest(value) {
  if (value === null || value === undefined || typeof value === 'boolean' || (typeof value === 'string' && !value.trim())) return 1;
  const number = Number(value);
  if (!Number.isFinite(number)) return 1;
  return OPTIONS.reduce((best, option) => (Math.abs(option - number) < Math.abs(best - number) ? option : best), OPTIONS[0]);
}
// いまの速度の、次の段階（いちばん速いときは、いちばん遅い段階へ戻る。押すたびに切り替える操作用）。
function Next(value) {
  const at = OPTIONS.indexOf(Nearest(value));
  return OPTIONS[(at + 1) % OPTIONS.length];
}
function Label(value) { return `${Nearest(value)}x`; }

class SpeedStore {
  constructor(file) {
    this.file = file; this.value = 1;
    const data = ReadJsonProtected(file, ValidSpeedDoc);
    if (data?.version === 1) this.value = Nearest(data.speed);
  }
  Get() { return this.value; }
  Set(value) {
    const prev = this.value;
    this.value = Nearest(value);
    if (!WriteJsonAtomic(this.file, { version: 1, speed: this.value }, { backup: true })) {
      this.value = prev;
      throw new Error('再生速度を保存できませんでした。');
    }
    return this.value;
  }
}

module.exports = { OPTIONS, Nearest, Next, Label, SpeedStore };
