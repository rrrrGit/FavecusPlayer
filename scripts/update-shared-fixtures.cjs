'use strict';
// shared/fixtures/cases.json の expect / expectError を、NodeのWeb API（本物のURL等）で実行した結果から更新する。
// shared/fixtures/scenes.json（場面分け・切り抜き・場面の判別の照合）の expect も、同じく更新する。
// 期待値の正本はWindows版（Node）の挙動。生成後の差分は必ず目視で確認してからコミットする。
// 使い方: node scripts/update-shared-fixtures.cjs [--write]
const fs = require('node:fs'), path = require('node:path'), vm = require('node:vm');
const { Build } = require('./build-shared-bundle.cjs');
const { ObserveScenes } = require('../test/support/scenes.cjs');
const file = path.resolve(__dirname, '../shared/fixtures/cases.json');
const cases = JSON.parse(fs.readFileSync(file, 'utf8'));
const context = vm.createContext({ URL, atob, structuredClone });
vm.runInContext(Build({ native: true }), context, { filename: 'favecus-core.native.js' });
context.cases = JSON.stringify(cases);
const observed = JSON.parse(vm.runInContext('FavecusCore.Observe(cases)', context));
let changed = 0;
const next = cases.map((testCase, i) => {
  const { name, call, args, divergence } = testCase, seen = observed[i], out = { name, call, args };
  if (divergence) out.divergence = divergence;
  if ('error' in seen) out.expectError = seen.error; else out.expect = seen.ok;
  if (JSON.stringify(out) !== JSON.stringify(testCase)) changed++;
  return out;
});
const sceneFile = path.resolve(__dirname, '../shared/fixtures/scenes.json'), scenes = JSON.parse(fs.readFileSync(sceneFile, 'utf8')), expect = ObserveScenes(scenes), Row = list => `[\n  ${list.map(item => JSON.stringify(item)).join(',\n  ')}\n ]`;
const sceneText = `{\n "frames": ${Row(scenes.frames)},\n "shots": ${Row(scenes.shots)},\n "expect": { "frames": ${Row(expect.frames)}, "shots": ${Row(expect.shots)} }\n}\n`, sceneChanged = JSON.stringify(JSON.parse(sceneText)) !== JSON.stringify(scenes);
if (process.argv.includes('--write')) { fs.writeFileSync(file, JSON.stringify(next, null, 1) + '\n'); fs.writeFileSync(sceneFile, sceneText); console.log(`updated ${changed} of ${cases.length} cases, scenes ${sceneChanged ? 'changed' : 'same'}`); }
else console.log(`${changed} of ${cases.length} cases would change, scenes ${sceneChanged ? 'would change' : 'same'} (use --write)`);
