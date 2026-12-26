'use strict';
const { test } = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs'), os = require('node:os'), path = require('node:path');
const { EventEmitter } = require('node:events');
const { PassThrough } = require('node:stream');
const { spawnSync } = require('node:child_process');
const { Needs, Skip } = require('../support/env.cjs');
const { FRAME_W, FRAME_H, FRAME_BYTES, SceneShots, SceneDetail, LogoCrop } = require('../../src/core/media/scene-shots.cjs');
const { SceneNet, ShrinkForNet, LoadSceneNet } = require('../../src/core/media/scene-net.cjs');
const { ReadFrames, ReadOne, Parts, ScanParts, Pad, ChooseThumbnail, SameImage } = require('../../src/core/media/scene-scan.cjs');
const { SceneImage } = require('../../src/core/media/thumbnail.cjs');
const { ScenePicks } = require('../../src/core/media/scene-picks.cjs');
const { WindowsFaces } = require('../../src/core/media/windows-face.cjs');
const { ThumbnailPicker } = require('../../src/core/media/thumbnail-picker.cjs');
const { DrawFrame, ObserveScenes } = require('../support/scenes.cjs');

// 絵柄のある鮮明な画像（顔はない）。seed で絵が変わる。左上の色は、判別器の代わり（FakeNet）が読む点。
const Picture = (seed, { title = 0, brand = 0, person = 0 } = {}) => {
  const a = [40 + seed * 53 % 170, 40 + seed * 97 % 170, 40 + seed * 31 % 170], b = a.map((value, i) => (value + 90 + seed * (i + 3) * 17 % 60) % 256);
  return Buffer.from(DrawFrame({ base: a, shapes: [[(seed * 37) % 160, 0, 160, 180, ...b, 12 + seed % 5 * 4], [0, 0, 12, 12, title * 250, brand * 250, person * 250, 0]] }));
};
const Black = () => Buffer.alloc(FRAME_BYTES);
const FakeNet = { Glance: rgb => { const at = (96 + 1) * 3; return { title: rgb[at] / 250, brand: rgb[at + 1] / 250, person: rgb[at + 2] / 250 }; }, Score(rgb) { return this.Glance(rgb); } };
const Ppm = (rgb, w = FRAME_W, h = FRAME_H) => Buffer.concat([Buffer.from(`P6\n${w} ${h}\n255\n`), rgb]);
// FFmpegの代わり。cover：今の画像（画像ごとに変えるときは関数）。videos：{ ファイル名: [[絵, 秒数], …] }。1コマだけの読み出しには、その時刻の絵を返す。
const Reader = (cover, videos = {}, calls = [], size = [FRAME_W, FRAME_H]) => async ({ input, args, onFrame }) => {
  if (input) { calls.push('image'); const rgb = typeof cover === 'function' ? cover(input) : cover; if (!rgb) throw new Error('broken image'); onFrame(rgb, FRAME_W, FRAME_H); return ''; }
  const name = path.basename(args[args.indexOf('-i') + 1]), frames = (videos[name] || []).flatMap(([rgb, seconds]) => Array(seconds * 2).fill(rgb));
  if (!args.includes('-vf')) { calls.push('info'); throw Object.assign(new Error('no output'), { log: `Duration: 00:00:${(frames.length / 2).toFixed(2)}, start: 0` }); }
  if (!frames.length) throw new Error('broken video');
  const from = Math.round(((args.includes('-ss') ? Number(args[args.indexOf('-ss') + 1]) : 0) + Number(/gte\(t,([\d.]+)\)/.exec(args.at(args.indexOf('-vf') + 1))?.[1] || 0)) * 100) / 100;
  if (args.includes('-frames:v')) { calls.push(`frame ${name} ${from}`); onFrame(frames[Math.floor(from * 2)], FRAME_W, FRAME_H); return ''; }
  calls.push(`video ${name}`); for (const rgb of frames) onFrame(rgb.subarray(0, size[0] * size[1] * 3), ...size); return '';
};
const Faces = answers => ({ asked: 0, async Detect() { const answer = answers[Math.min(this.asked, answers.length - 1)]; this.asked++; return answer; } });
const face = [{ x: 0.4, y: 0.2, w: 0.2, h: 0.35 }];
const Choose = (cover, scenes, extra = {}) => ChooseThumbnail({ ffmpeg: 'ffmpeg', image: cover ? Buffer.from('cover') : null, file: 'song.mp4', duration: 100, faces: Faces([[]]), net: FakeNet, read: Reader(cover, { 'song.mp4': scenes }), ...extra });

test('scenes, cropping and the scene classifier give the results shared with the iPhone app', () => {
  const shared = JSON.parse(fs.readFileSync(path.join(__dirname, '../../shared/fixtures/scenes.json'), 'utf8'));
  assert.deepEqual(JSON.parse(JSON.stringify(ObserveScenes(shared))), shared.expect, '計算や重みを変えたら、scripts/update-shared-fixtures.cjs --write で更新し、iPhone版も直す');
  assert.ok(shared.expect.frames.some(item => item.crop) && shared.expect.shots.some(list => list.length > 3));
});

test('a video is split where the picture changes, a subtitle does not split it, and the same picture is kept once', () => {
  const [one, two] = [Picture(1), Picture(2)], subtitled = Buffer.from(one); for (let y = 140; y < 160; y++) for (let x = 60; x < 260; x++) subtitled.fill((x >> 1) % 2 ? 255 : 0, (y * FRAME_W + x) * 3, (y * FRAME_W + x) * 3 + 3);
  const Run = list => { const shots = new SceneShots(); let at = 0; for (const [rgb, count] of list) for (let i = 0; i < count; i++) shots.Add(rgb, at++ / 2); return shots.Finish(); };
  assert.deepEqual(Run([[one, 10], [two, 6]]).map(({ seconds, held }) => [seconds, held]), [[4.5, 5], [7.5, 3]], '題名は少しずつ現れるため、場面の後ろのほうを代表にする');
  const [scene, ...rest] = Run([[subtitled, 8], [one, 4], [subtitled, 8]]); assert.equal(rest.length, 0, '字幕が替わっただけでは分けない'); assert.equal(scene.held, 10); assert.ok(scene.frame.equals(one), '字幕の少ないコマを代表にする');
  const again = Run([[one, 4], [two, 4], [one, 4]]); assert.deepEqual(again.map(item => item.held), [4, 2], '同じ絵は1つにまとめ、出ていた時間を足す');
  const many = Run(Array.from({ length: 300 }, (_, i) => [Picture(i), i === 5 ? 6 : 2])); assert.equal(many.length, 260, '場面が多すぎるときは減らす'); assert.equal(many.filter(item => item.held >= 3).length, 1, '長く出ていた場面は捨てない');
  // 背景の色が同じまま、無地（右上に透かしあり）から題名がゆっくり現れ、最後に字幕が出る動画でも、無地の瞬間ではなく絵の出たコマを代表にする
  const white = [240, 240, 240], watermark = [[240, 6, 70, 14, 20, 20, 20, 2]];
  const blank = Buffer.from(DrawFrame({ base: white, shapes: watermark }));
  const logo = Buffer.from(DrawFrame({ base: white, shapes: [...watermark, ...Array.from({ length: 6 }, (_, i) => [[100 + i * 18, 70, 4, 30, 30, 60, 160, 0], [100 + i * 18, 70, 12, 4, 30, 60, 160, 0]]).flat()] }));
  const Blend = alpha => { const out = Buffer.allocUnsafe(FRAME_BYTES); for (let i = 0; i < FRAME_BYTES; i++) out[i] = Math.round(blank[i] * (1 - alpha) + logo[i] * alpha); return out; };
  const logoWithSub = Buffer.from(logo); for (let y = 144; y < 160; y++) for (let x = 60; x < 260; x++) logoWithSub.fill((x >> 1) % 2 ? 255 : 0, (y * FRAME_W + x) * 3, (y * FRAME_W + x) * 3 + 3);
  const fade = Run([[blank, 8], [Blend(0.15), 2], [Blend(0.35), 2], [logoWithSub, 6]]);
  assert.equal(fade.length, 1, '背景色が同じなので1つの場面'); assert.ok(fade[0].frame.equals(logoWithSub), '無地や薄いフェード途中ではなく、絵が現れたコマを選ぶ');
});

test('a calm picture with only a title is cropped around the title, and other pictures are left alone', () => {
  const letters = (x, y) => Array.from({ length: 6 }, (_, i) => [[x + i * 18, y, 4, 30, 30, 60, 160, 0], [x + i * 18, y, 12, 4, 30, 60, 160, 0]]).flat(), white = [240, 240, 240];
  const [left, top, width, height] = LogoCrop(DrawFrame({ base: white, shapes: letters(100, 70) })); assert.equal(width, height); assert.ok(width >= 0.55 && width < 0.86);
  assert.ok(left * FRAME_W < 95 && (left + width) * FRAME_W > 210 && top * FRAME_H < 65 && (top + height) * FRAME_H > 105, '題名の全体が入る');
  const corner = LogoCrop(DrawFrame({ base: white, shapes: [...letters(100, 70), [4, 4, 70, 12, 0, 0, 0, 2]] })); assert.deepEqual(corner, [left, top, width, height], '隅の透かしの文字には引きずられない');
  const edge = LogoCrop(DrawFrame({ base: white, shapes: letters(210, 70) })); assert.ok(edge[0] + edge[2] <= 1.0001, '画面の外へは出ない');
  assert.equal(LogoCrop(DrawFrame({ base: white, shapes: [...letters(100, 70), [40, 140, 240, 20, 0, 0, 0, 2]] })), null, '字幕があれば切り抜かない');
  assert.equal(LogoCrop(Picture(3)), null); assert.equal(LogoCrop(Black()), null);
});

test('the classifier data is checked, and black or plain pictures are not taken for a title or a person', () => {
  const model = JSON.parse(fs.readFileSync(path.join(__dirname, '../../src/core/media/scene-net.json'), 'utf8'));
  assert.throws(() => new SceneNet({ ...model, version: 2 }), /形式/); assert.throws(() => new SceneNet({ ...model, nets: [] }), /形式/);
  const broken = structuredClone(model); broken.nets[0].layers[0].bias.pop(); assert.throws(() => new SceneNet(broken), /壊れて/);
  for (const base of [[0, 0, 0], [255, 255, 255], [40, 90, 200]]) { const { title, person } = LoadSceneNet().Score(ShrinkForNet(DrawFrame({ base }))); assert.ok(title < 0.4 && person < 0.4, `${base} ${title} ${person}`); }
});

test('an ordinary video is read from start to end, and a very long one in its opening, ending and samples between', () => {
  assert.deepEqual(Parts('a', 300), [{ file: 'a', start: 0, length: null, offset: 0 }]); assert.deepEqual(Parts('a', 0), [{ file: 'a', start: 0, length: null, offset: 0 }]);
  const long = Parts('a', 7200); assert.deepEqual(long[0], { file: 'a', start: 0, length: 240, offset: 0 }); assert.deepEqual(long.at(-1), { file: 'a', start: 7080, length: null, offset: 7080 });
  assert.equal(long.length, 42); assert.ok(long.every((part, i) => !i || part.start > long[i - 1].start)); assert.ok(long.reduce((sum, part) => sum + (part.length || 120), 0) < 600);
});

test('each part of a long video is read from its own place, a jump is not counted as time on screen, and a file without pictures is given up at once', async () => {
  const starts = [], read = async ({ args, onFrame }) => { starts.push(args.includes('-ss') ? Number(args[args.indexOf('-ss') + 1]) : 0); for (let i = 0; i < 4; i++) onFrame(Picture(1), FRAME_W, FRAME_H); };
  const { shots } = await ScanParts({ ffmpeg: 'x', parts: Parts('a.mp4', 7200), read }); assert.deepEqual(starts, Parts('a.mp4', 7200).map(part => part.start)); assert.deepEqual(shots.map(shot => shot.held), [starts.length * 2], '間の、読んでいない時間は数えない');
  let asked = 0; await assert.rejects(ScanParts({ ffmpeg: 'x', parts: Parts('a.mp3', 7200), read: async () => { asked++; throw new Error('no picture'); } }), /no picture/); assert.equal(asked, 1);
  const kept = await ScanParts({ ffmpeg: 'x', parts: Parts('a.mp4', 7200), read: async options => { if (++asked === 4) throw new Error('broken part'); return read(options); } }); assert.equal(kept.shots[0].held, (starts.length / 2 - .5) * 2, '途中の一部だけが読めなくても、残りを読む');
});

test('a 4:3 cover is recognised as the same picture as the scene with black bars at its sides', async () => {
  const wide = Buffer.from(DrawFrame({ base: [60, 90, 120], shapes: [[50, 0, 25, 180, 250, 240, 230, 0], [110, 0, 20, 180, 10, 20, 30, 0], [170, 0, 25, 180, 250, 240, 230, 0], [240, 0, 25, 180, 10, 20, 30, 0]] })), scene = Buffer.from(wide), inner = Buffer.alloc(240 * FRAME_H * 3);
  for (let y = 0; y < FRAME_H; y++) { const at = y * FRAME_W * 3; scene.fill(0, at, at + 120); scene.fill(0, at + 840, at + 960); wide.copy(inner, y * 720, at + 120, at + 840); }
  // 今の画像は最初に調べる。場面のほうが点は高いが、同じ絵なら今の画像を残す
  const Net = () => { let asked = 0; return { Glance: () => ({ title: .9, brand: 0, person: 0 }), Score: () => ({ title: asked++ ? .95 : .4, brand: 0, person: 0 }) }; }, scenes = Reader(null, { 'song.mp4': [[scene, 6]] });
  const read = async options => { if (!options.input) return scenes(options); options.onFrame(inner, 240, FRAME_H); return ''; };
  assert.equal((await Choose(Picture(1), null, { net: Net(), read })).use, 'cover'); assert.equal((await Choose(Picture(1), null, { net: Net(), read: async options => options.input ? options.onFrame(Picture(7), FRAME_W, FRAME_H) : scenes(options) })).use, 'scene');
});

test('a scene whose title can be read replaces an unclear cover, and a clear published cover stays', async () => {
  const scenes = [[Picture(1), 10], [Picture(2, { title: 1 }), 4], [Picture(3), 10]];
  assert.deepEqual(await Choose(Picture(4), scenes), { use: 'scene', seconds: 13.5, crop: null, found: 'title', flat: false });
  assert.deepEqual(await Choose(null, scenes), { use: 'scene', seconds: 13.5, crop: null, found: 'title', flat: true });
  const kept = { use: 'cover', seconds: null, crop: null, found: 'title', flat: false };
  assert.deepEqual(await Choose(Picture(5, { title: .8 }), scenes, { official: true }), kept, '公開されているサムネイルを優先する'); assert.equal((await Choose(Picture(5, { title: .8 }), scenes)).use, 'scene', '公開されているものでなければ、よいほうを使う');
  assert.deepEqual(await Choose(Picture(2, { title: .4 }), scenes), kept, '場面と同じ絵なら、画質のよい今の画像を残す');
  assert.equal((await Choose(Picture(4), [[Picture(2, { title: 1, brand: 1 }), 4], [Picture(3), 10]])).found, null, '会社のロゴは題名とみなさない');
});

test('a scene that only might be a title does not win over a person, but a readable title does', async () => {
  const scenes = title => [[Picture(1), 6], [Picture(2, { title }), 6], [Picture(3, { person: .9 }), 6]], Seconds = async title => (await Choose(null, scenes(title))).seconds;
  const person = await Seconds(0); assert.ok(person > 12, String(person)); assert.equal(await Seconds(.5), person, '題名の弱い点は割り引く（模様や風景の取り違えが多い）'); assert.ok(await Seconds(.95) < 12);
});

test('a title on a calm background is cropped only when the video itself is 16:9', async () => {
  const title = Buffer.from(DrawFrame({ base: [240, 240, 240], shapes: [...Array.from({ length: 6 }, (_, i) => [[100 + i * 18, 70, 4, 30, 30, 60, 160, 0], [100 + i * 18, 70, 12, 4, 30, 60, 160, 0]]).flat(), [0, 0, 12, 12, 250, 0, 0, 0]] })), scenes = [[title, 6]];
  const wide = await Choose(null, scenes); assert.equal(wide.crop?.length, 4);
  const tall = await Choose(null, scenes, { read: Reader(null, { 'song.mp4': scenes }, [], [FRAME_W, 120]) }); assert.equal(tall.use, 'scene'); assert.equal(tall.crop, null);
  const weakTitle = Buffer.from(DrawFrame({ base: [240, 240, 240], shapes: [...Array.from({ length: 6 }, (_, i) => [[100 + i * 18, 70, 4, 30, 30, 60, 160, 0], [100 + i * 18, 70, 12, 4, 30, 60, 160, 0]]).flat(), [0, 0, 12, 12, 0.58 * 250, 0, 0.55 * 250, 0]] }));
  assert.equal((await Choose(null, [[weakTitle, 6]])).crop, null, '割引後に単独合格しない弱い題名は切り抜かない');
  assert.equal(Pad(Buffer.alloc(FRAME_W * 120 * 3, 9), FRAME_W, 120).length, FRAME_BYTES);
});

test('without a title or a clear person, real faces are looked for, then the best looking picture is used', async () => {
  const scenes = [[Picture(1), 6], [Picture(2), 6], [Picture(3), 6], [Black(), 4]], calls = [];
  const chosen = await Choose(Picture(4), scenes, { faces: Faces([[], face, [], face]), read: Reader(Picture(4), { 'song.mp4': scenes }, calls) });
  assert.equal(chosen.use, 'scene'); assert.equal(chosen.found, 'real'); assert.ok([2.5, 5.5, 14.5, 17.5].includes(chosen.seconds), String(chosen.seconds)); assert.equal(calls.filter(call => call.startsWith('frame')).length, 3, '暗転の場面では探さない');
  const none = { use: 'cover', seconds: null, crop: null, found: null, flat: false };
  assert.deepEqual(await Choose(Picture(4), scenes, { faces: Faces([[], face, [], []]) }), none, '1場面だけの反応は信用しない'); assert.deepEqual(await Choose(Picture(4), scenes, { faces: Faces([null]) }), none, 'この環境で顔を探せなければ、今の画像のまま');
  assert.deepEqual(await Choose(Picture(4), scenes, { faces: Faces([face]) }), { ...none, found: 'real' });
  for (const cover of [null, Black()]) { const plain = await Choose(cover, scenes); assert.equal(plain.use, 'scene'); assert.notEqual(plain.seconds, null); assert.equal(plain.flat, true); }
  assert.equal((await Choose(null, [[Black(), 6]])).use, 'none');
  assert.equal((await Choose(null, [[Black(), 6]], { image: Buffer.from('x') })).use, 'cover', '読み取れなくても、代わりがなければ今の画像を残す');
});

test('clips fetched for an audio download are judged together, with times in the whole video, skipping broken ones', async () => {
  const calls = [], videos = { 'a.mp4': [[Picture(1), 4]], 'c.mp4': [[Picture(2), 3], [Picture(3, { title: 1 }), 3]] }, clips = [['a.mp4', 0], ['b.mp4', 40], ['c.mp4', 93.4]].map(([file, offset]) => ({ file, offset }));
  assert.deepEqual(await Choose(Picture(4), null, { file: null, clips, read: Reader(Picture(4), videos, calls) }), { use: 'scene', seconds: 98.9, crop: null, found: 'title', flat: false }); assert.deepEqual(calls, ['image', 'video a.mp4', 'video c.mp4']);
  await assert.rejects(Choose(Picture(4), null, { file: null, clips: [clips[1]], read: Reader(Picture(4), videos) }), /broken/, '1つも読めなければ失敗として扱う');
  // 実写の顔は、その区間のファイルの中の時刻で読む
  const real = []; await Choose(Picture(4), null, { file: null, clips: [clips[2]], faces: Faces([[], [], []]), read: Reader(Picture(4), { 'c.mp4': [[Picture(2), 3], [Picture(5), 3]] }, real) }); assert.deepEqual(real.slice(2), ['image', 'frame c.mp4 2.5', 'frame c.mp4 5.5']);
});

test('the scene time is that of the frame that was looked at, not of the regular interval', async () => {
  // 10コマ/秒の動画。題名は 4.7〜5.0秒の3コマだけ。最後の 6秒は、1コマが出たまま（可変フレームレート）
  const pts = [...Array.from({ length: 50 }, (_, i) => i * 100), 5000], line = (at, n) => `[Parsed_showinfo_0 @ 0000] n: ${n} pts: ${at} pts_time:${at / 1000} duration: 1 fmt:yuv420p\r\n`;
  const log = `[Parsed_showinfo_0 @ 0000] config in time_base: 1/1000, frame_rate: 10/1\n${pts.map(line).join('')}`, ticks = [...Array(9).fill(Picture(1)), Picture(1), ...Array(13).fill(Picture(2, { title: 1 }))];
  const read = shift => async ({ args, onFrame, onLog }) => { assert.ok(args.at(args.indexOf('-vf') + 1).startsWith('showinfo')); const text = log.replaceAll(/pts: (\d+)/g, (_, at) => `pts: ${Number(at) + shift}`); for (let i = 0; i < text.length; i += 700) onLog(text.slice(i, i + 700)); for (const rgb of ticks) onFrame(rgb, FRAME_W, FRAME_H); };
  assert.equal((await Choose(null, null, { read: read(0) })).seconds, 5, '同じコマが出たままなら、そのコマの時刻');
  assert.equal((await Choose(null, null, { read: read(200) })).seconds, 5.2, '映像が少し遅れて始まる動画でも、ずれない');
  assert.equal((await Choose(null, null, { file: null, clips: [{ file: 'c.mp4', offset: 93.4 }], read: read(0) })).seconds, 98.4);
});

test('the length is measured when unknown, a stop is passed on, and two pictures can be compared', async () => {
  const calls = [], scenes = [[Picture(1), 6]]; await Choose(null, scenes, { duration: 0, read: Reader(null, { 'song.mp4': scenes }, calls) }); assert.deepEqual(calls.slice(0, 2), ['info', 'video song.mp4']);
  const controller = new AbortController(), reason = new Error('stop'); controller.abort(reason); await assert.rejects(Choose(null, scenes, { signal: controller.signal, read: async () => { throw reason; } }), /stop/);
  const pictures = { a: Picture(1), b: Picture(1), c: Picture(2) }, same = (a, b) => SameImage({ ffmpeg: 'x', a: Buffer.from(a), b: Buffer.from(b), read: Reader(input => pictures[input.toString()]) });
  assert.equal(await same('a', 'b'), true); assert.equal(await same('a', 'c'), false);
  assert.ok(SceneDetail(Picture(1)).sharp > SceneDetail(Black()).sharp);
});

test('the scene chosen for a local video is remembered until the file or the rule changes', t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-picks-')); t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const store = path.join(dir, 'picks.json'), video = path.join(dir, 'a.mp4'), other = path.join(dir, 'b.mp4'); fs.writeFileSync(video, 'one'); fs.writeFileSync(other, 'two');
  const picks = new ScenePicks(store); assert.equal(picks.Get(video), undefined); picks.Set(video, { seconds: 4.5, crop: [0.2, 0.2, 0.6, 0.6] }); picks.Set(other, null);
  assert.deepEqual(new ScenePicks(store).Get(video), { seconds: 4.5, crop: [0.2, 0.2, 0.6, 0.6] }); assert.equal(new ScenePicks(store).Get(other), null);
  const saved = JSON.parse(fs.readFileSync(store, 'utf8')); fs.writeFileSync(store, JSON.stringify({ ...saved, items: [[saved.items[0][0], 12], [saved.items[1][0], { seconds: 3, crop: [2, 0, 1, 1] }]] })); assert.equal(new ScenePicks(store).Get(video), undefined, '前の版の形・壊れた記録は使わない'); assert.equal(new ScenePicks(store).Get(other), undefined);
  fs.writeFileSync(store, JSON.stringify({ ...saved, items: [[saved.items[0][0], { seconds: 3, crop: [0.1, 0.1, 0, 0.5] }]] })); assert.equal(new ScenePicks(store).Get(video), undefined, '幅や高さが0の切り抜きは使わない');
  fs.writeFileSync(store, JSON.stringify({ ...saved, rule: saved.rule - 1 })); assert.equal(new ScenePicks(store).Get(video), undefined); fs.writeFileSync(video, 'changed'); assert.equal(picks.Get(video), undefined);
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
    assert.deepEqual(h.frames.map(([, w, height]) => [w, height]), [[2, 1], [2, 1], [FRAME_W, FRAME_H]]); assert.deepEqual(h.frames[1][0], small[1]); assert.ok(h.frames[2][0].equals(Picture(1)));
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
  const closed = start(), last = closed.faces.Detect(gray, 200, 100), queued = closed.faces.Detect(gray, 200, 100); await new Promise(setImmediate); closed.faces.Close();
  assert.equal(await last, null); assert.equal(await queued, null); assert.equal(await closed.faces.Detect(gray, 200, 100), null);
  assert.equal(closed.children.length, 1, 'Close 後に補助プロセスを再起動しない'); assert.equal(closed.children[0].killed, 1);
});

class FakeWorker extends EventEmitter { constructor() { super(); this.sent = []; this.kept = 0; } postMessage(message) { this.sent.push(message); } ref() { this.kept++; } unref() { this.kept--; } }
test('the picker shares one background worker, reports a lost worker, and stops it when idle or closed', async () => {
  const workers = [], picker = new ThumbnailPicker({ ffmpeg: 'x', idle: 20, createWorker: () => { const worker = new FakeWorker(); workers.push(worker); return worker; } });
  const image = `data:image/png;base64,${Buffer.from('abc').toString('base64')}`, one = picker.Pick({ image, file: 'a.mp4', duration: 5 }), two = picker.Pick({ official: true, clips: [{ file: 'b.mp4', offset: 4 }] }), three = picker.Same(image, image);
  assert.equal(workers.length, 1); const [first, second, third] = workers[0].sent;
  assert.equal(Buffer.from(first.request.image).toString(), 'abc'); assert.equal(first.request.file, 'a.mp4'); assert.equal(second.request.image, null); assert.deepEqual([second.request.official, second.request.clips], [true, [{ file: 'b.mp4', offset: 4 }]]); assert.deepEqual([first.op, third.op, Buffer.from(third.request.b).toString()], ['pick', 'same', 'abc']);
  workers[0].emit('message', { id: third.id, value: true }); assert.equal(await three, true); workers[0].emit('message', { id: second.id, value: 'two' }); workers[0].emit('message', { id: first.id, error: 'bad' }); assert.equal(await two, 'two'); await assert.rejects(one, /bad/);
  await new Promise(resolve => setTimeout(resolve, 60)); assert.equal(workers[0].sent.at(-1).op, 'close', '使い終わったら止める');
  const controller = new AbortController(), stopped = picker.Pick({ file: 'b.mp4', signal: controller.signal }); controller.abort(new Error('stop')); await assert.rejects(stopped, /stop/); assert.equal(workers[1].sent.at(-1).op, 'abort');
  const lost = picker.Pick({ file: 'c.mp4' }); workers[1].emit('exit', 1); await assert.rejects(lost, /終了/);
  const waiting = picker.Pick({ file: 'd.mp4' }); assert.equal(workers.length, 3); picker.Close(); await assert.rejects(waiting, /終了/); await assert.rejects(picker.Pick({ file: 'e.mp4' }), /終了/); assert.equal(workers[2].sent.at(-1).op, 'close');
});

test('a real video is scanned in the worker and its scene time is returned', Skip(Needs.ffmpeg), async t => {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'favecus-scene-')); t.after(() => fs.rmSync(dir, { recursive: true, force: true }));
  const file = path.join(dir, 'a.mp4'), made = spawnSync('/usr/bin/ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'color=black:s=320x180:d=5:r=10', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:d=5:r=10', '-filter_complex', '[0][1]concat', '-g', '5', '-pix_fmt', 'yuv420p', file]);
  assert.equal(made.status, 0, String(made.stderr));
  // 1コマごとに絵が変わる動画でも、あとで取り出す画像は、調べたコマそのもの
  const moving = path.join(dir, 'b.mp4'), fit = 'scale=320:180:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=area'; assert.equal(spawnSync('/usr/bin/ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:d=4:r=24000/1001', '-vf', 'hue=h=t*90', '-pix_fmt', 'yuv420p', moving]).status, 0);
  const { shots } = await ScanParts({ ffmpeg: '/usr/bin/ffmpeg', parts: [{ file: moving }] }); assert.ok(shots.length > 1);
  for (const { seconds, frame } of shots) assert.ok((await ReadOne({ ffmpeg: '/usr/bin/ffmpeg', file: moving, seconds, fit })).rgb.equals(frame), String(seconds));
  // コマの間隔が一定でない動画（Bフレームあり）でも、次の場面を取り出さない
  const uneven = path.join(dir, 'c.mp4'); assert.equal(spawnSync('/usr/bin/ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'testsrc2=s=320x180:d=12:r=24', '-vf', "hue=h=t*300,setpts='(N/24+0.4*floor(N/7)+0.03*mod(N,3))/TB'", '-fps_mode', 'vfr', '-c:v', 'libx264', '-g', '48', '-bf', '3', '-pix_fmt', 'yuv420p', uneven]).status, 0);
  const jumps = await ScanParts({ ffmpeg: '/usr/bin/ffmpeg', parts: [{ file: uneven }] }); assert.ok(jumps.shots.length > 5);
  for (const { seconds, frame } of jumps.shots) assert.ok((await ReadOne({ ffmpeg: '/usr/bin/ffmpeg', file: uneven, seconds, fit })).rgb.equals(frame), `間隔が変わる動画 ${seconds}`);
  // 切り抜き：左下の4分の1だけが赤い動画から、その範囲を取り出す
  const corner = path.join(dir, 'd.mp4'); assert.equal(spawnSync('/usr/bin/ffmpeg', ['-v', 'error', '-f', 'lavfi', '-i', 'color=blue:s=320x180:d=3:r=10', '-vf', 'drawbox=x=0:y=90:w=160:h=90:color=red:t=fill', '-pix_fmt', 'yuv444p', corner]).status, 0);
  const cut = Buffer.from((await SceneImage('/usr/bin/ffmpeg', corner, 2.5, { crop: [0.05, 0.6, 0.4, 0.3] })).split(',')[1], 'base64'), part = await ReadOne({ ffmpeg: '/usr/bin/ffmpeg', image: cut, fit: 'scale=iw:ih' });
  assert.deepEqual([part.width, part.height], [128, 54]); for (let i = 0; i < part.rgb.length; i += 3) assert.ok(part.rgb[i] > 200 && part.rgb[i + 2] < 60, '切り抜く範囲がずれていない');
  const picker = new ThumbnailPicker({ ffmpeg: '/usr/bin/ffmpeg' }); t.after(() => picker.Close());
  const chosen = await picker.Pick({ file, duration: 10 });
  assert.equal(chosen.use, 'scene'); assert.ok(chosen.seconds >= 5, String(chosen.seconds)); assert.equal(chosen.flat, true);
});
