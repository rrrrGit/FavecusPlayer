'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
const { EventEmitter } = require('node:events');
const { PassThrough } = require('node:stream');
const { spawnSync } = require('node:child_process');
const { Needs, Skip } = require('../support/env.cjs');
const { ReadFrames, RotateBGRA, ScanVideo, ChooseThumbnail } = require('../../src/core/media/scene-scan.cjs');
const { WindowsFaces } = require('../../src/core/media/windows-face.cjs');
const { ThumbnailPicker } = require('../../src/core/media/thumbnail-picker.cjs');

const W = 160, H = 90;
// 絵柄のある画像（顔はない）。seed で絵が変わる。
const Picture = seed => { const rgb = Buffer.alloc(W * H * 3); for (let y = 0; y < H; y++) for (let x = 0; x < W; x++) { const o = (y * W + x) * 3, block = ((x >> 3) * 31 + (y >> 3) * 17 + seed * 53) % 200; rgb[o] = block + 40; rgb[o + 1] = (block * 3 + seed * 20) % 220 + 20; rgb[o + 2] = 240 - block; } return rgb; };
const Black = () => Buffer.alloc(W * H * 3);
const Ppm = (rgb, w = W, h = H) => Buffer.concat([Buffer.from(`P6\n${w} ${h}\n255\n`), rgb]);
// FFmpegの代わり。cover：表紙の絵、scenes：[[時刻, 絵]]。
const Reader = (cover, scenes = [], calls = []) => async ({ input, args, onFrame }) => {
  calls.push(input ? 'image' : args.includes('-vf') ? 'video' : 'info');
  if (input) { const rgb = typeof cover === 'function' ? cover(input) : cover; if (!rgb) throw new Error('broken image'); onFrame(rgb, W, H); return ''; }
  if (!args.includes('-vf')) throw Object.assign(new Error('no output'), { log: 'Duration: 00:01:40.50, start: 0' });
  for (const [, rgb] of scenes) onFrame(rgb, W, H);
  return scenes.map(([at], i) => `[Parsed_showinfo_1 @ 0] n:${i} pts:${i} pts_time:${at} duration:1\n`).join('');
};
const Faces = answers => ({ asked: 0, async Detect() { return answers[this.asked++]; } });
const face = [{ x: 0.4, y: 0.2, w: 0.2, h: 0.35 }];

test('a cover without a face gives way to a scene with real faces, but never to one that only looks better', async () => {
  const choose = (cover, scenes, faces, extra = {}) => ChooseThumbnail({ ffmpeg: 'ffmpeg', image: cover ? Buffer.from('cover') : null, file: 'song.mp4', duration: 100, faces, read: Reader(cover, scenes), ...extra });
  const scenes = [[10, Picture(3)], [30.25, Picture(5)], [50, Picture(7)], [70, Black()]];
  // 1枚目は表紙。2・3枚目の場面に顔
  const chosen = await choose(Picture(1), scenes, Faces([[], [], face, face]));
  assert.equal(chosen.use, 'scene'); assert.equal(chosen.face, 'real'); assert.ok([30.25, 50].includes(chosen.seconds)); assert.equal(chosen.flat, false);
  assert.deepEqual(await choose(Picture(1), scenes, Faces([[], [], face, []])), { use: 'cover', seconds: null, face: null, flat: false }, '1場面だけの反応は信用しない');
  assert.deepEqual(await choose(Picture(1), scenes, Faces([null])), { use: 'cover', seconds: null, face: null, flat: false }, '顔検出が使えなければ表紙のまま');
  const calls = [];
  assert.deepEqual(await choose(Picture(1), scenes, Faces([face]), { read: Reader(Picture(1), scenes, calls) }), { use: 'cover', seconds: null, face: 'real', flat: false });
  assert.deepEqual(calls, ['image'], '表紙に顔があれば、動画は読まない');
  assert.deepEqual(await choose(Picture(5), scenes, Faces([[], [], face, face])), { use: 'cover', seconds: null, face: 'real', flat: false }, '表紙と同じ絵に顔があれば、表紙のまま');
});

test('a missing, black or unreadable cover is replaced by the best scene, and stays when nothing is usable', async () => {
  const run = (image, cover, scenes) => ChooseThumbnail({ ffmpeg: 'ffmpeg', image, file: 'song.mp4', duration: 100, faces: Faces(Array(9).fill([])), read: Reader(cover, scenes) });
  for (const [image, cover] of [[null, null], [Buffer.from('x'), Black()], [Buffer.from('x'), null]]) {
    const chosen = await run(image, cover, [[10, Black()], [40, Picture(2)]]);
    assert.deepEqual(chosen, { use: 'scene', seconds: 40, face: null, flat: true });
  }
  assert.equal((await run(null, null, [[10, Black()]])).use, 'none');
  assert.equal((await run(Buffer.from('x'), null, [[10, Black()]])).use, 'cover', '読み取れなくても、代わりがなければ今の画像を残す');
});

test('frames fetched for an audio download are judged by the same rule, skipping broken ones', async () => {
  const pictures = { cover: Picture(1), a: Picture(3), b: null, c: Picture(7) };
  const frames = ['a', 'b', 'c'].map((name, i) => ({ seconds: i * 20 + 5, image: Buffer.from(name) }));
  const chosen = await ChooseThumbnail({ ffmpeg: 'ffmpeg', image: Buffer.from('cover'), frames, faces: Faces([[], face, face]), read: Reader(input => pictures[input.toString()]) });
  assert.equal(chosen.use, 'scene'); assert.equal(chosen.face, 'real'); assert.ok([5, 45].includes(chosen.seconds));
});

test('a video whose length is unknown is measured first, and mismatched times are refused', async () => {
  const calls = [], scenes = [[3, Picture(2)], [9, Picture(4)]];
  assert.deepEqual((await ScanVideo({ ffmpeg: 'ffmpeg', file: 'a.mp4', read: Reader(null, scenes, calls) })).map(scene => scene.seconds), [3, 9]); assert.deepEqual(calls, ['info', 'video']);
  await assert.rejects(ScanVideo({ ffmpeg: 'ffmpeg', file: 'a.mp4', duration: 10, read: async ({ onFrame }) => { onFrame(Picture(1), W, H); return ''; } }), /時刻/);
});

test('a tilted picture keeps its centre, size and colours', () => {
  const source = Buffer.alloc(8 * 4 * 4, 255); source[(1 * 8 + 6) * 4] = 7; // 右上寄りの1画素
  const half = RotateBGRA(source, 8, 4, 180); assert.deepEqual([half.width, half.height], [8, 4]); assert.equal(half.image[(2 * 8 + 1) * 4], 7);
  const quarter = RotateBGRA(source, 8, 4, 90); assert.deepEqual([quarter.width, quarter.height], [4, 8]); assert.equal(quarter.image[(6 * 4 + 2) * 4], 7);
  const tilted = RotateBGRA(source, 8, 4, 20); assert.ok(tilted.width > 8 && tilted.height > 4); assert.deepEqual([...tilted.image.subarray(0, 4)], [128, 128, 128, 255], '外側は灰色');
});

function Child() {
  const child = new EventEmitter(); child.pid = 0; child.stdin = new PassThrough(); child.stdout = new PassThrough(); child.stderr = new PassThrough(); child.killed = 0; child.kill = () => { child.killed++; };
  return child;
}
test('frames split at any byte are read in order; broken output, a stall and a stop end the process', async () => {
  const run = (options = {}) => { const child = Child(), frames = [], done = ReadFrames({ ffmpeg: 'x', args: [], spawnProcess: () => child, onFrame: (rgb, w, h) => frames.push([Buffer.from(rgb), w, h]), ...options }); done.catch(() => {}); return { child, frames, done }; };
  const small = [Buffer.from([1, 2, 3, 4, 5, 6]), Buffer.from([9, 8, 7, 6, 5, 4])], bytes = Buffer.concat(small.map(rgb => Ppm(rgb, 2, 1)).concat(Ppm(Picture(1))));
  for (const size of [1, 7, 40000, bytes.length]) {
    const h = run(); for (let i = 0; i < bytes.length; i += size) h.child.stdout.write(bytes.subarray(i, i + size));
    await new Promise(setImmediate); h.child.stderr.write('log'); await new Promise(setImmediate); h.child.emit('close', 0); assert.equal(await h.done, 'log');
    assert.deepEqual(h.frames.map(([, w, height]) => [w, height]), [[2, 1], [2, 1], [W, H]]); assert.deepEqual(h.frames[1][0], small[1]); assert.ok(h.frames[2][0].equals(Picture(1)));
  }
  const broken = run(); broken.child.stdout.write(Buffer.alloc(64, 65)); await assert.rejects(broken.done, /読み取れません/); assert.equal(broken.child.killed, 1);
  const huge = run(); huge.child.stdout.write('P6\n9999 9999\n255\n'); await assert.rejects(huge.done, /大きさ/);
  const stalled = run({ stallTimeout: 20 }); await assert.rejects(stalled.done, /応答なし/); assert.equal(stalled.child.killed, 1);
  const controller = new AbortController(), stopped = run({ signal: controller.signal }); controller.abort(new Error('stop')); await assert.rejects(stopped.done, /stop/); assert.equal(stopped.child.killed, 1);
  const failed = run(); failed.child.emit('close', 1); await assert.rejects(failed.done, /読み出せません/);
});

test('Windows face boxes become ratios, and any trouble turns the detector off without failing the caller', async () => {
  const start = (options = {}) => { const children = []; const faces = new WindowsFaces({ platform: 'win32', spawnProcess: () => { const child = Child(); children.push(child); return child; }, ...options }); return { faces, children }; };
  const gray = Buffer.alloc(200 * 100, 9), h = start(), first = h.faces.Detect(gray, 200, 100), second = h.faces.Detect(gray, 200, 100);
  await new Promise(setImmediate); const child = h.children[0], sent = []; child.stdin.on('data', chunk => sent.push(chunk));
  child.stdout.write('ready\r\n'); await new Promise(setImmediate); child.stdout.write('faces 20,10,'); child.stdout.write('50,50 0,0,20,20\r\n');
  assert.deepEqual(await first, [{ x: 0.1, y: 0.1, w: 0.25, h: 0.5 }, { x: 0, y: 0, w: 0.1, h: 0.2 }]);
  await new Promise(setImmediate); child.stdout.write('faces \n'); assert.deepEqual(await second, []);
  await new Promise(setImmediate); assert.equal(Buffer.concat(sent).length, 2 * (8 + gray.length)); assert.equal(h.children.length, 1);
  child.emit('close', 1); assert.equal(await h.faces.Detect(gray, 200, 100), null); assert.equal(h.children.length, 1, '落ちたら、この起動中は使わない');

  assert.equal(await new WindowsFaces({ platform: 'linux', spawnProcess: () => assert.fail('起動しない') }).Detect(gray, 200, 100), null);
  assert.equal(await new WindowsFaces({ platform: 'win32', spawnProcess: () => { throw new Error('denied'); } }).Detect(gray, 200, 100), null);
  const slow = start({ startTimeout: 20 }); assert.equal(await slow.faces.Detect(gray, 200, 100), null); assert.equal(slow.children[0].killed, 1);
  const silent = start({ detectTimeout: 20 }), waiting = silent.faces.Detect(gray, 200, 100); await new Promise(setImmediate); silent.children[0].stdout.write('ready\n'); assert.equal(await waiting, null);
  const odd = start(), wrong = odd.faces.Detect(gray, 200, 100); await new Promise(setImmediate); odd.children[0].stdout.write('ready\n'); await new Promise(setImmediate); odd.children[0].stdout.write('faces a,b\n'); assert.equal(await wrong, null);
  const closed = start(), last = closed.faces.Detect(gray, 200, 100); await new Promise(setImmediate); closed.faces.Close(); assert.equal(await last, null); assert.equal(closed.children[0].killed, 1);
});

class FakeWorker extends EventEmitter { constructor() { super(); this.sent = []; this.kept = 0; } postMessage(message) { this.sent.push(message); } ref() { this.kept++; } unref() { this.kept--; } }
test('the picker shares one background worker, reports a lost worker, and stops it when idle or closed', async () => {
  const workers = [], picker = new ThumbnailPicker({ ffmpeg: 'x', idle: 20, createWorker: () => { const worker = new FakeWorker(); workers.push(worker); return worker; } });
  const image = `data:image/png;base64,${Buffer.from('abc').toString('base64')}`, one = picker.Pick({ image, file: 'a.mp4', duration: 5 }), two = picker.Pick({ frames: [{ seconds: 4, image }] });
  assert.equal(workers.length, 1); const [first, second] = workers[0].sent;
  assert.equal(Buffer.from(first.request.image).toString(), 'abc'); assert.equal(first.request.file, 'a.mp4'); assert.equal(second.request.image, null); assert.equal(Buffer.from(second.request.frames[0].image).toString(), 'abc');
  workers[0].emit('message', { id: second.id, value: 'two' }); workers[0].emit('message', { id: first.id, error: 'bad' }); assert.equal(await two, 'two'); await assert.rejects(one, /bad/);
  await new Promise(resolve => setTimeout(resolve, 60)); assert.equal(workers[0].sent.at(-1).op, 'close', '使い終わったら止める');
  const controller = new AbortController(), stopped = picker.Pick({ file: 'b.mp4', signal: controller.signal }); controller.abort(new Error('stop')); await assert.rejects(stopped, /stop/); assert.equal(workers[1].sent.at(-1).op, 'abort');
  const lost = picker.Pick({ file: 'c.mp4' }); workers[1].emit('exit', 1); await assert.rejects(lost, /終了/);
  const waiting = picker.Pick({ file: 'd.mp4' }); assert.equal(workers.length, 3); picker.Close(); await assert.rejects(waiting, /終了/); await assert.rejects(picker.Pick({ file: 'e.mp4' }), /終了/); assert.equal(workers[2].sent.at(-1).op, 'close');
});

test('a real video is scanned in the worker and its scene time is returned', Skip(Needs.ffmpeg), async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-scene-')); t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'a.mp4'), made = spawnSync('/usr/bin/ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'color=black:s=320x180:d=5:r=10', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:d=5:r=10', '-filter_complex', '[0][1]concat', '-g', '5', '-pix_fmt', 'yuv420p', file]);
  assert.equal(made.status, 0, String(made.stderr));
  const picker = new ThumbnailPicker({ ffmpeg: '/usr/bin/ffmpeg' }); t.after(() => picker.Close());
  const chosen = await picker.Pick({ file, duration: 10 });
  assert.equal(chosen.use, 'scene'); assert.ok(chosen.seconds >= 5, String(chosen.seconds)); assert.equal(chosen.flat, true);
});
