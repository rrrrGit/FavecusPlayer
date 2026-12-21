'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const vm = require('node:vm');
const fs = require('node:fs');
const { Gain } = require('../../src/core/playback/loudness.cjs');
const source = fs.readFileSync(require.resolve('../../src/ui/app/04-settings.js'), 'utf8');
function load(AudioContext) {
  const scope = { AudioContext };
  vm.runInNewContext(source, scope);
  return scope;
}

test('同じメロディーを16 dB差で再生し、補正後は両方とも同じ音量になる', () => {
  const { LevelSample } = load();
  const before = LevelSample(24000, false), after = LevelSample(24000, true);
  const n = 57600;
  assert.equal(before.length, 2 * n);
  for (let i = 0; i < n; i++) {
    assert.ok(Math.abs(before[i + n] - before[i] * 10 ** .8) < 1e-6);
    assert.ok(Math.abs(after[i] - before[i] * Gain(-26)) < 1e-6);
    assert.equal(after[i], after[i + n]);
    assert.ok(Math.abs(before[i + n]) < 1);
  }
});

test('試聴の切替・停止・画面終了・ミュートで二重再生や遅れての再開を防ぐ', async () => {
  const buttons = {}, contexts = [];
  let volume = .7, pauses = 0;
  class Context {
    constructor() { contexts.push(this); }
    async resume() {}
    async close() { this.closed = true; }
    createBuffer() { return { copyToChannel() {} }; }
    createGain() { return { gain: {} }; }
    createBufferSource() {
      this.source = { connect: () => ({ connect() {} }), start: () => { this.started = true; } };
      return this.source;
    }
  }
  const finish = load(Context).SetupLevelSample(id => buttons[id] = {}, () => volume, () => pauses++);
  const before = buttons['level-before'], after = buttons['level-after'], stop = buttons['level-stop'];
  await before.onclick();
  assert.ok(contexts[0].started);
  await after.onclick();
  contexts[0].source.onended();
  assert.ok(contexts[0].closed && contexts[1].started && !stop.disabled);
  stop.onclick();
  assert.ok(contexts[1].closed && stop.disabled);
  const pending = before.onclick();
  finish();
  await pending;
  assert.ok(!contexts[2].started && contexts[2].closed);
  volume = 0;
  await after.onclick();
  assert.equal(pauses, 3);
  assert.equal(contexts.length, 3);
});
