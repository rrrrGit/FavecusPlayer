'use strict';
// 動画の場面と今の画像を調べ、サムネイルにするものを決める（PC版）。計算が重いため、scene-worker.cjs（別スレッド）の中で動かす。
// 選び方の規則は thumbnail-rule.cjs。動画・画像のファイルは、FFmpegで読むだけで、書き換えない。
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { FrameQuality, FrameAt } = require('./thumbnail.cjs');
const { DetectAnimeFaces, FaceBonus } = require('./anime-face.cjs');
const { FRAME_W, FRAME_H, FRAME_BYTES, FRAMES_PER_SECOND, SceneShots, SceneDetail, LogoCrop, LyricAmount } = require('./scene-shots.cjs');
const { ShrinkForNet, LoadSceneNet } = require('./scene-net.cjs');
const { FOUND, PRINT_SIDE, REAL_FACE_SCENES, Shortlist, SceneScore, RealFaceBonus, SamePrint, PickThumbnail, LogoOnly } = require('./thumbnail-rule.cjs');

const REAL_FACE_SIDE = 640, FACE_NEIGHBORS = 5; // 実写の顔を探す画像の長辺・信用するアニメの顔の一致数
const WHOLE_SECONDS = 900, HEAD_SECONDS = 240, TAIL_SECONDS = 120, WINDOWS = 40, WINDOW_SECONDS = 4; // 長い動画は、最初・最後と、その間の一部だけを調べる
const COVER_HELD = 9;           // 今の画像は、長く出ていた場面と同じに扱う
const STALL_TIMEOUT_MS = 60000; // 出力が進まないまま、この時間がたったら止める
const MAX_FRAME_BYTES = 8 * 1024 * 1024, MAX_LOG = 256 * 1024;

// RGB（1画素3バイト）を、面積平均で縮小してBGRAにする。
function ShrinkToBGRA(rgb, width, height, outW, outH) {
  const out = Buffer.allocUnsafe(outW * outH * 4);
  for (let y = 0; y < outH; y++) {
    const y0 = Math.floor(y * height / outH), y1 = Math.max(y0 + 1, Math.floor((y + 1) * height / outH));
    for (let x = 0; x < outW; x++) {
      const x0 = Math.floor(x * width / outW), x1 = Math.max(x0 + 1, Math.floor((x + 1) * width / outW));
      let r = 0, g = 0, b = 0;
      for (let sy = y0; sy < y1; sy++) for (let o = (sy * width + x0) * 3, end = (sy * width + x1) * 3; o < end; o += 3) { r += rgb[o]; g += rgb[o + 1]; b += rgb[o + 2]; }
      const n = (y1 - y0) * (x1 - x0), o = (y * outW + x) * 4;
      out[o] = Math.round(b / n); out[o + 1] = Math.round(g / n); out[o + 2] = Math.round(r / n); out[o + 3] = 255;
    }
  }
  return out;
}
function Gray(rgb, width, height) {
  const out = Buffer.allocUnsafe(width * height);
  for (let i = 0, o = 0; i < out.length; i++, o += 3) out[i] = (rgb[o] * 77 + rgb[o + 1] * 150 + rgb[o + 2] * 29) >> 8;
  return out;
}
// 絵を見比べるための16×16の明るさ。aspect（幅÷高さ）を渡すと、その比率になるよう中央を切り抜いてから縮める（公開されているサムネイルは、動画の上下を切り落としたものが多い）。
function Print(rgb, width, height, aspect = width / height) {
  const w = Math.min(width, Math.round(height * aspect)), h = Math.min(height, Math.round(width / aspect)), left = (width - w) >> 1, top = (height - h) >> 1;
  const out = new Array(PRINT_SIDE * PRINT_SIDE);
  for (let y = 0; y < PRINT_SIDE; y++) for (let x = 0; x < PRINT_SIDE; x++) {
    const y0 = top + Math.floor(y * h / PRINT_SIDE), y1 = Math.max(y0 + 1, top + Math.floor((y + 1) * h / PRINT_SIDE));
    const x0 = left + Math.floor(x * w / PRINT_SIDE), x1 = Math.max(x0 + 1, left + Math.floor((x + 1) * w / PRINT_SIDE));
    let sum = 0;
    for (let sy = y0; sy < y1; sy++) for (let o = (sy * width + x0) * 3, end = (sy * width + x1) * 3; o < end; o += 3) sum += rgb[o] * .299 + rgb[o + 1] * .587 + rgb[o + 2] * .114;
    out[y * PRINT_SIDE + x] = sum / ((y1 - y0) * (x1 - x0));
  }
  return out;
}
// 320×180に収まる画像を、中央に置いて黒で埋める。
function Pad(rgb, width, height) {
  if (width === FRAME_W && height === FRAME_H) return rgb;
  const out = Buffer.alloc(FRAME_BYTES), left = (FRAME_W - width) >> 1, top = (FRAME_H - height) >> 1;
  for (let y = 0; y < height; y++) out.set(rgb.subarray(y * width * 3, (y + 1) * width * 3), ((top + y) * FRAME_W + left) * 3);
  return out;
}
// 詳しく調べて点を付ける。held：出ていた秒数。
function Judge(frame, held, net) {
  const { sharp, lyric } = SceneDetail(frame), faces = DetectAnimeFaces(ShrinkToBGRA(frame, FRAME_W, FRAME_H, FRAME_W, FRAME_H), FRAME_W, FRAME_H);
  return SceneScore({ ...net.Score(ShrinkForNet(frame)), held, sharp, lyric, face: FaceBonus(faces.filter(face => face.neighbors >= FACE_NEIGHBORS)) });
}
function Looks(frame) { const { flat, score } = FrameQuality(ShrinkToBGRA(frame, FRAME_W, FRAME_H, 64, 36), 64, 36); return { flat, quality: score }; }

// FFmpegを動かし、出てきた画像（PPM形式の連続）を1枚ずつ渡す。onLog：標準エラーの文字（途中で切れることがある）。戻り値：標準エラーの記録。
function ReadFrames({ ffmpeg, args, input = null, onFrame, onLog = () => {}, signal, stallTimeout = STALL_TIMEOUT_MS, spawnProcess = spawn }) {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) { reject(signal.reason); return; }
    const child = spawnProcess(ffmpeg, args, { windowsHide: true, stdio: [input ? 'pipe' : 'ignore', 'pipe', 'pipe'] });
    try { os.setPriority(child.pid, os.constants.priority.PRIORITY_BELOW_NORMAL); } catch { /* 優先度を下げられなくても続ける */ }
    let settled = false, pending = Buffer.alloc(0), chunks = [], held = 0, need = 0, log = '', timer = null;
    const finish = error => {
      if (settled) return; settled = true; clearTimeout(timer); signal?.removeEventListener('abort', abort);
      if (error) { try { child.kill(); } catch {} reject(error); } else resolve(log);
    };
    const abort = () => finish(signal.reason || new Error('中止しました。'));
    const watch = () => { clearTimeout(timer); timer = setTimeout(() => finish(new Error('動画の場面を読み出せませんでした（応答なし）。')), stallTimeout); };
    signal?.addEventListener('abort', abort, { once: true }); watch();
    child.once('error', finish); child.stdin?.on('error', () => {});
    child.stderr.setEncoding('utf8'); child.stderr.on('data', text => { onLog(text); if (log.length < MAX_LOG) log += text; });
    child.stdout.on('data', chunk => {
      if (settled) return; watch(); chunks.push(chunk); held += chunk.length;
      if (held < need) return;
      pending = Buffer.concat(chunks); chunks = []; need = 0;
      try {
        for (;;) {
          const head = /^P6\s(\d+)\s(\d+)\s255\s/.exec(pending.toString('latin1', 0, 32));
          if (!head) { if (pending.length >= 32) throw new Error('動画の場面を読み取れませんでした。'); break; }
          const width = Number(head[1]), height = Number(head[2]), size = head[0].length + width * height * 3;
          if (size > MAX_FRAME_BYTES || width < 1 || height < 1) throw new Error('動画の場面の大きさが正しくありません。');
          if (pending.length < size) { need = size; break; }
          onFrame(pending.subarray(head[0].length, size), width, height); pending = pending.subarray(size);
        }
        chunks = [pending]; held = pending.length;
      } catch (error) { finish(error); }
    });
    child.once('close', code => finish(code === 0 ? null : Object.assign(new Error('動画の場面を読み出せませんでした。'), { log })));
    if (input) child.stdin.end(input);
  });
}
const Fit = side => `scale=${side}:${side}:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=area`;
const FitFrame = `scale=${FRAME_W}:${FRAME_H}:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=area`;
const Output = ['-an', '-sn', '-dn', '-c:v', 'ppm', '-f', 'image2pipe', 'pipe:1'];
const Local = ['-nostdin', '-protocol_whitelist', 'file,pipe'];

// 1枚の画像を読む。image：画像のバイト列、または file・seconds：動画の1コマ。戻り値：{ rgb, width, height }
async function ReadOne({ ffmpeg, image = null, file = null, seconds = 0, fit, signal, read = ReadFrames }) {
  let found = null; const { seek, select } = FrameAt(image ? 0 : seconds), source = image ? ['-i', 'pipe:0'] : [...Local, ...seek, '-i', path.resolve(file)];
  await read({ ffmpeg, signal, input: image, args: ['-v', 'error', ...source, '-map', '0:v:0', '-frames:v', '1', '-vf', select + fit, ...Output], onFrame: (rgb, width, height) => { found ||= { rgb: Buffer.from(rgb), width, height }; } });
  if (!found) throw new Error('画像を読み取れませんでした。');
  return found;
}
async function MediaDuration({ ffmpeg, file, signal, read = ReadFrames }) {
  let log = '';
  try { log = await read({ ffmpeg, signal, args: ['-hide_banner', ...Local, '-i', file], onFrame() {} }); }
  catch (error) { if (signal?.aborted) throw error; log = error.log || ''; } // 出力先を指定しないため、必ず失敗で終わる
  const match = /Duration: (\d+):(\d+):(\d+(?:\.\d+)?)/.exec(log);
  return match ? Number(match[1]) * 3600 + Number(match[2]) * 60 + Number(match[3]) : 0;
}
// 動画のうち、調べる部分。ふつうの長さなら全部。
function Parts(file, duration) {
  if (!(duration > WHOLE_SECONDS)) return [{ file, start: 0, length: null, offset: 0 }];
  const from = HEAD_SECONDS, step = (duration - HEAD_SECONDS - TAIL_SECONDS) / WINDOWS, part = (start, length) => ({ file, start, length, offset: start });
  return [part(0, HEAD_SECONDS), ...Array.from({ length: WINDOWS }, (_, i) => part(Math.round((from + step * (i + 0.5)) * 10) / 10, WINDOW_SECONDS)), part(duration - TAIL_SECONDS, null)];
}
// FFmpegの showinfo の記録から、復号したコマの時刻（秒）を集める。
class FrameTimes {
  constructor() { this.rest = ''; this.unit = 0; this.times = []; }
  Read(text) {
    const lines = (this.rest + text).split(/\r?\n/); this.rest = lines.pop();
    for (const line of lines) {
      const base = /config in time_base: (\d+)\/(\d+)/.exec(line); if (base) { this.unit = Number(base[1]) / Number(base[2]); continue; }
      const at = /\] n: *\d+ pts: *(-?\d+) /.exec(line); if (at) this.times.push(Math.round(Number(at[1]) * this.unit * 1e6) / 1e6);
    }
  }
  // 1/FRAMES_PER_SECOND 秒ごとに count 枚を渡したとき、それぞれの元のコマの時刻（fps フィルターの round=up と同じ数え方：その時刻以前の最後のコマ）。
  Shown(count) {
    const times = this.times.sort((a, b) => a - b), first = Math.ceil((times[0] || 0) * FRAMES_PER_SECOND - 1e-6), out = []; let at = 0;
    for (let i = 0; i < count; i++) { const tick = (first + i) / FRAMES_PER_SECOND; while (at + 1 < times.length && times[at + 1] <= tick + 1e-6) at++; out.push(times[at] ?? tick); }
    return out;
  }
}
// 動画を最初から最後まで読み、場面に分ける。parts：[{ file, start（読み始める秒）, length, offset（動画全体の中での位置） }]。戻り値：{ shots: [{ seconds, held, frame }], wide（黒い余白を足していない、16:9の動画） }。
// seconds は、調べたコマそのものの時刻。1コマでもずれると、切り替わったあとの別の場面を画像にしてしまうため、割り算で求めず、FFmpegの記録から読む。
async function ScanParts({ ffmpeg, parts, signal, read = ReadFrames }) {
  const shots = new SceneShots(), times = []; let failure = null, wide = true, unreadable = null;
  for (const { file, start = 0, length = null, offset = 0 } of parts) {
    if (file === unreadable) continue; // 最初の部分から1コマも読めないファイル（映像のない長い音声など）は、残りの部分も読まない
    let index = 0; const shown = new FrameTimes(); shots.Break();
    const args = ['-hide_banner', '-nostats', '-v', 'info', ...Local, '-threads', '2', '-skip_frame', 'noref', ...(start > 0 ? ['-ss', start.toFixed(3)] : []), ...(length ? ['-t', length.toFixed(3)] : []), '-i', path.resolve(file), '-map', '0:v:0', '-vf', `showinfo=checksum=0,fps=${FRAMES_PER_SECOND}:round=up,${FitFrame}`, '-fps_mode', 'passthrough', ...Output];
    try { await read({ ffmpeg, signal, args, onLog: text => shown.Read(text), onFrame: (rgb, width, height) => { shots.Add(Pad(rgb, width, height), offset + index++ / FRAMES_PER_SECOND); wide &&= width === FRAME_W && height === FRAME_H; } }); }
    catch (error) { if (signal?.aborted) throw error; failure = error; if (!index && !times.length) unreadable = file; }
    for (const time of shown.Shown(index)) times.push(offset + time);
  }
  if (!times.length && failure) throw failure; // 一部だけ読めなかったときは、読めた場面から選ぶ
  return { shots: shots.Finish().map(({ index, held, frame }) => ({ seconds: times[index], held, frame })), wide };
}
const Breathe = signal => new Promise(resolve => setImmediate(resolve)).then(() => signal?.throwIfAborted());

// 今の画像と動画から、サムネイルにするものを決める。
// image：今の画像のバイト列（なければ null）。official：それが、公開されている動画のサムネイルのとき true。
// file：動画のファイル（なければ null）。clips：動画のファイルがないとき（音声だけの保存）に、代わりに調べる部分 [{ file, offset }]。
// 戻り値：{ use, seconds, crop, found, flat }。flat は、今の画像がない・不良のとき true。seconds は、場面を使うときだけ数値。crop は、題名ロゴへ寄せる切り抜き（しないときは null）。
async function ChooseThumbnail({ ffmpeg, image = null, official = false, file = null, duration = 0, clips = null, faces = null, signal, read = ReadFrames, net = LoadSceneNet() }) {
  let cover = null, picture = null;
  if (image) {
    try {
      picture = await ReadOne({ ffmpeg, image, fit: FitFrame, signal, read });
      const frame = Pad(picture.rgb, picture.width, picture.height); cover = { ...Judge(frame, COVER_HELD, net), ...Looks(frame), official };
    } catch (error) { if (signal?.aborted) throw error; }
  }
  const length = file && !(Number(duration) > 0) ? await MediaDuration({ ffmpeg, file: path.resolve(file), signal, read }) : Number(duration) || 0;
  const parts = file ? Parts(file, length) : (clips || []).map(clip => ({ file: clip.file, start: 0, length: null, offset: clip.offset })), { shots, wide } = parts.length ? await ScanParts({ ffmpeg, parts, signal, read }) : { shots: [], wide: false };
  const seen = [];
  for (const { frame, held } of shots) { seen.push({ ...net.Glance(ShrinkForNet(frame)), held, lyric: LyricAmount(frame) }); if (seen.length % 8 === 0) await Breathe(signal); }
  const scenes = shots.map(() => ({ title: 0, person: 0, total: 0, flat: false, quality: 0, same: false }));
  for (const index of Shortlist(seen)) {
    const { frame, held } = shots[index], aspect = picture && picture.width / picture.height;
    Object.assign(scenes[index], Judge(frame, held, net), { same: !!picture && SamePrint(Print(picture.rgb, picture.width, picture.height), Print(frame, FRAME_W, FRAME_H, aspect)) });
    await Breathe(signal);
  }
  // 題名も人物も見つからないときだけ、実写の顔と、見栄えの点数を調べる。
  if (Math.max(cover?.total || 0, ...scenes.map(scene => scene.total)) < FOUND) {
    scenes.forEach((scene, i) => Object.assign(scene, Looks(shots[i].frame)));
    const Real = async source => {
      const { rgb, width, height } = await ReadOne({ ffmpeg, fit: Fit(REAL_FACE_SIDE), signal, read, ...source }); signal?.throwIfAborted?.();
      const boxes = await faces.Detect(Gray(rgb, width, height), width, height);
      return boxes && Math.max(0, ...boxes.map(box => RealFaceBonus(box.w, box.x + box.w / 2)));
    };
    try {
      const usable = scenes.map((scene, index) => ({ scene, index })).filter(({ scene }) => !scene.flat), step = Math.max(1, usable.length / REAL_FACE_SCENES);
      let bonus = faces && cover && !cover.flat ? await Real({ image }) : 0; if (cover) cover.real = bonus || 0;
      for (let i = 0; faces && bonus === 0 && i < usable.length; i += step) {
        const { scene, index } = usable[Math.floor(i)], { seconds } = shots[index], part = parts.findLast(item => item.offset <= seconds) || parts[0];
        const value = await Real({ file: part.file, seconds: part.start + seconds - part.offset }); if (value === null) break; // この環境では、実写の顔を探せない
        scene.real = value;
      }
    } catch (error) { if (signal?.aborted) throw error; /* 実写の顔を調べられなくても、見栄えの点数で選ぶ */ }
  }
  const pick = PickThumbnail(cover, scenes), use = pick.use === 'none' && image ? 'cover' : pick.use; // 画像はあるが読み取れなかったときも、場面が見つからなければ今の画像を残す
  const crop = use === 'scene' && wide && LogoOnly(scenes[pick.index]) ? LogoCrop(shots[pick.index].frame) : null;
  return { use, seconds: use === 'scene' ? shots[pick.index].seconds : null, crop, found: pick.found, flat: !cover || cover.flat };
}
// 2枚の画像が、同じ場面のものか（高画質で取り直した画像の確認用）。a・b：画像のバイト列。
async function SameImage({ ffmpeg, a, b, signal, read = ReadFrames }) {
  const prints = [];
  for (const image of [a, b]) { const { rgb, width, height } = await ReadOne({ ffmpeg, image, fit: FitFrame, signal, read }); prints.push(Print(rgb, width, height)); }
  return SamePrint(...prints);
}
module.exports = { ShrinkToBGRA, Pad, ReadFrames, ReadOne, Parts, ScanParts, ChooseThumbnail, SameImage };
