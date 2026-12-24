'use strict';
// 動画の場面と表紙の画像を調べ、サムネイルにするものを決める（PC版）。計算が重いため、scene-worker.cjs（別スレッド）の中で動かす。
// 場面は、FFmpegでキーフレームだけを等間隔に読み出す。動画・画像のファイルは読むだけで、書き換えない。
const os = require('node:os');
const path = require('node:path');
const { spawn } = require('node:child_process');
const { FrameQuality } = require('./thumbnail.cjs');
const { DetectAnimeFaces, DetectCenterPillarbox, DetectPortraitHint, FaceBonus } = require('./anime-face.cjs');
const { SCENE_LIMIT, PRINT_SIDE, COVER_ANGLES, ClearFace, CoverFace, RealFaceBonus, SamePrint, PickThumbnail } = require('./thumbnail-rule.cjs');

const SCAN_SIDE = 640, FACE_SIDE = 320, QUALITY_W = 64, QUALITY_H = 36;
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
// 絵を見比べるための16×16の明るさ。aspect（幅÷高さ）を渡すと、その比率になるよう中央を切り抜いてから縮める（表紙は、動画の上下を切り落としたものが多い）。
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
// 画像（BGRA）を中心のまわりに傾ける。外側は灰色で埋める。
function RotateBGRA(source, width, height, degrees) {
  const angle = degrees * Math.PI / 180, cos = Math.cos(angle), sin = Math.sin(angle);
  const Size = (a, b) => Math.ceil(Math.abs(a) + Math.abs(b) - 1e-6), w = Size(width * cos, height * sin), h = Size(width * sin, height * cos), out = Buffer.alloc(w * h * 4, 128);
  for (let y = 0; y < h; y++) for (let x = 0; x < w; x++) {
    const dx = x + 0.5 - w / 2, dy = y + 0.5 - h / 2, sx = Math.floor(dx * cos + dy * sin + width / 2), sy = Math.floor(dy * cos - dx * sin + height / 2), o = (y * w + x) * 4;
    if (sx >= 0 && sy >= 0 && sx < width && sy < height) { const from = (sy * width + sx) * 4; out[o] = source[from]; out[o + 1] = source[from + 1]; out[o + 2] = source[from + 2]; }
    out[o + 3] = 255;
  }
  return { image: out, width: w, height: h };
}
// 表紙に顔があるか、傾きを変えながら探す。faces：傾けない画像で見つかった顔。
function FindCoverFace(image, width, height, faces) {
  if (CoverFace(faces)) return true;
  return COVER_ANGLES.some(angle => { if (!angle) return false; const turned = RotateBGRA(image, width, height, angle); return CoverFace(DetectAnimeFaces(turned.image, turned.width, turned.height), turned.width / width); });
}
// 1枚の画像を調べる。isCover は、表紙のとき true。aspect は、見比べる相手（表紙）の比率。gray は、アニメ・イラストの顔がはっきりしないときだけ付ける（あとで実写の顔を探すため）。
function AnalyzeScene(rgb, width, height, aspect, isCover = false) {
  const quality = FrameQuality(ShrinkToBGRA(rgb, width, height, QUALITY_W, QUALITY_H), QUALITY_W, QUALITY_H);
  if (quality.flat) return { flat: true, score: 0, faceBonus: 0, clear: false, realBonus: 0 };
  const scale = Math.min(FACE_SIDE / Math.max(width, height), 1), w = Math.max(32, Math.round(width * scale)), h = Math.max(32, Math.round(height * scale));
  const image = ShrinkToBGRA(rgb, width, height, w, h), faces = DetectAnimeFaces(image, w, h), clear = ClearFace(faces, FaceBonus) || isCover && FindCoverFace(image, w, h, faces);
  let faceBonus = FaceBonus(faces);
  if (!faces.length && !quality.creditLike && !DetectCenterPillarbox(image, w, h)) faceBonus = DetectPortraitHint(image, w, h);
  return { flat: false, score: quality.score, faceBonus, clear, realBonus: 0, aspect: width / height, print: Print(rgb, width, height, aspect), ...(clear ? {} : { gray: Gray(rgb, width, height), width, height }) };
}
// FFmpegを動かし、出てきた画像（PPM形式の連続）を1枚ずつ渡す。戻り値：標準エラーの記録。
function ReadFrames({ ffmpeg, args, input = null, onFrame, signal, stallTimeout = STALL_TIMEOUT_MS, spawnProcess = spawn }) {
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
    child.stderr.setEncoding('utf8'); child.stderr.on('data', text => { if (log.length < MAX_LOG) log += text; });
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
const Fit = `scale=${SCAN_SIDE}:${SCAN_SIDE}:force_original_aspect_ratio=decrease:force_divisible_by=2:flags=area`;
const Output = ['-an', '-sn', '-dn', '-c:v', 'ppm', '-f', 'image2pipe', 'pipe:1'];

async function ScanImage({ ffmpeg, image, aspect, isCover, signal, read = ReadFrames }) {
  let found = null;
  await read({ ffmpeg, signal, input: image, args: ['-v', 'error', '-i', 'pipe:0', '-map', '0:v:0', '-frames:v', '1', '-vf', Fit, ...Output], onFrame: (rgb, width, height) => { found ||= AnalyzeScene(rgb, width, height, aspect, isCover); } });
  if (!found) throw new Error('画像を読み取れませんでした。');
  return found;
}
async function MediaDuration({ ffmpeg, file, signal, read = ReadFrames }) {
  let log = '';
  try { log = await read({ ffmpeg, signal, args: ['-nostdin', '-hide_banner', '-protocol_whitelist', 'file,pipe', '-i', file], onFrame() {} }); }
  catch (error) { if (signal?.aborted) throw error; log = error.log || ''; } // 出力先を指定しないため、必ず失敗で終わる
  const match = /Duration: (\d+):(\d+):(\d+(?:\.\d+)?)/.exec(log);
  return match ? Number(match[1]) * 3600 + Number(match[2]) * 60 + Number(match[3]) : 0;
}
// 動画を等間隔に最大 SCENE_LIMIT 場面まで調べる。戻り値：[{ seconds, flat, score, faceBonus, clear, realBonus, … }]
async function ScanVideo({ ffmpeg, file, duration = 0, cover = null, signal, limit = SCENE_LIMIT, read = ReadFrames }) {
  const target = path.resolve(file), length = Number(duration) > 0 ? Number(duration) : await MediaDuration({ ffmpeg, file: target, signal, read });
  const from = length * 0.03, step = length > 0 ? length * 0.94 / limit : 5, scenes = [];
  // 題字・暗転の多い最初と最後を避ける。時刻は showinfo の記録から読む。コマの間引き・複製をさせない（passthrough）ため、記録と画像は同じ順・同じ数になる。
  const pick = `select='gte(t\\,${from.toFixed(3)})*lte(t\\,${length > 0 ? (length * 0.97).toFixed(3) : 'inf'})*(isnan(prev_selected_t)+gte(t-prev_selected_t\\,${step.toFixed(3)}))'`;
  const log = await read({
    ffmpeg, signal,
    args: ['-nostdin', '-hide_banner', '-v', 'info', '-nostats', '-skip_frame', 'nokey', '-threads', '2', '-protocol_whitelist', 'file,pipe', '-i', target, '-map', '0:v:0', '-vf', `${pick},showinfo,${Fit}`, '-fps_mode', 'passthrough', '-frames:v', String(limit), ...Output],
    onFrame: (rgb, width, height) => { const scene = AnalyzeScene(rgb, width, height, cover?.aspect); scene.same = SamePrint(cover?.print, scene.print); scenes.push(scene); }
  });
  const times = [...log.matchAll(/ pts_time:\s*(-?\d+(?:\.\d+)?)/g)].map(match => Math.max(0, Number(match[1])));
  if (times.length !== scenes.length) throw new Error('動画の場面の時刻を確認できませんでした。');
  return scenes.map((scene, i) => ({ seconds: times[i], ...scene }));
}
// 実写の顔を探し、点数を付ける。faces：WindowsFaces。使えないときは、そのまま。
async function MarkRealFaces(faces, scenes) {
  for (const scene of scenes) {
    if (!scene?.gray) continue;
    const boxes = await faces?.Detect(scene.gray, scene.width, scene.height);
    if (!boxes) return false;
    scene.realBonus = Math.max(0, ...boxes.map(box => RealFaceBonus(box.w, box.x + box.w / 2)));
  }
  return true;
}
// 表紙と動画から、サムネイルにするものを決める。image：表紙のバイト列（なければ null）。file：動画のファイル（なければ null）。
// frames：動画のファイルがないとき（音声だけの保存）に、代わりに調べる場面の画像 [{ seconds, image }]。
// 戻り値：{ use, seconds, face, flat }。flat は、今の画像がない・不良のとき true。seconds は、場面を使うときだけ数値。
async function ChooseThumbnail({ ffmpeg, image = null, file = null, duration = 0, frames = null, faces = null, signal, read = ReadFrames }) {
  let cover = null;
  if (image) {
    try { cover = await ScanImage({ ffmpeg, image, isCover: true, signal, read }); } catch (error) { if (signal?.aborted) throw error; }
    if (cover && !cover.flat && !cover.clear) await MarkRealFaces(faces, [cover]);
  }
  let scenes = [], pick = PickThumbnail(cover, scenes);
  if (!pick.face && (file || frames?.length)) {
    if (file) scenes = await ScanVideo({ ffmpeg, file, duration, cover, signal, read });
    else for (const frame of frames) {
      try { const scene = await ScanImage({ ffmpeg, image: frame.image, aspect: cover?.aspect, signal, read }); scene.same = SamePrint(cover?.print, scene.print); scenes.push({ seconds: frame.seconds, ...scene }); }
      catch (error) { if (signal?.aborted) throw error; }
    }
    if (!scenes.some(scene => scene.clear)) await MarkRealFaces(faces, scenes);
    pick = PickThumbnail(cover, scenes);
  }
  // 画像はあるが読み取れなかったとき（cover が null）も、場面が見つからなければ今の画像を残す。
  const use = pick.use === 'none' && image ? 'cover' : pick.use;
  return { use, seconds: use === 'scene' ? scenes[pick.index].seconds : null, face: pick.face, flat: !cover || cover.flat };
}
module.exports = { ShrinkToBGRA, RotateBGRA, AnalyzeScene, ReadFrames, ScanImage, ScanVideo, MarkRealFaces, ChooseThumbnail };
