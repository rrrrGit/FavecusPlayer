'use strict';
const fs = require('node:fs');
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const run = promisify(execFile);

const EMPTY_SHA256 = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';

// 音声・映像ストリームの全パケットを検証しつつ SHA-256 を返す（破損・欠損があれば -xerror で失敗する）。
async function AudioHash(executable, file, video) {
  const { stdout } = await run(executable, ['-nostdin', '-v', 'error', '-xerror',
    '-protocol_whitelist', 'file,pipe', '-i', file, '-map', '0:a:0',
    ...(video ? ['-map', '0:V:0'] : []), '-c', 'copy', '-f', 'streamhash', '-hash', 'sha256', '-'],
    { windowsHide: true });
  const hash = /^0,(?:a,SHA256=|[ \t]*[1-9]\d*,[ \t]*)([0-9a-f]{64})\s*$/m.exec(stdout)?.[1];
  if (!hash || stdout.includes(EMPTY_SHA256) || (video && !/^1,(?:v,SHA256=|[ \t]*[1-9]\d*,[ \t]*)[0-9a-f]{64}\s*$/m.test(stdout))) return null;
  return hash;
}

// 動画ファイル全体を通して破損なく有効な映像・音声ストリームが含まれることを FFmpeg で検証する。
async function VerifyVideoMedia(executable, videoFile) {
  try {
    return !!(await AudioHash(executable, videoFile, true));
  } catch {
    return false;
  }
}

function DuplicateAudioCandidates(library) {
  const candidates = [];
  for (const audio of library.records.values()) {
    if (audio.kind !== 'audio' || audio.layout !== 4 || !(audio.duration > 0)) continue;
    if (!library.File(audio.token)) continue;
    const video = library.Find({ type: 'bilibili', url: audio.url }, 'video', true);
    if (video?.duration > 0 && Math.abs(video.duration - audio.duration) <= Math.max(1, audio.duration * .005)) {
      const videoRecord = library.records.get(video.token);
      if (videoRecord) candidates.push([audio, videoRecord]);
    }
  }
  return candidates;
}

function DuplicateAudioSummary(library) {
  const candidates = DuplicateAudioCandidates(library);
  const bytes = candidates.reduce((sum, [audio]) => sum + (Number(audio.bytes) || 0), 0);
  return { count: candidates.length, bytes };
}

function FormatBytes(bytes) {
  return bytes >= 1073741824 ? `${(bytes / 1073741824).toFixed(2)} GB` : `${(bytes / 1048576).toFixed(1)} MB`;
}

async function Organize(library, confirm, verify) {
  const cleanup = library.cleanup, directory = library.directory;
  const busy = () => !cleanup.enabled || cleanup.disposed || library.controller || library.importing ||
    library.indexError || library.directory !== directory || library.migrationDone;
  if (busy()) throw new Error('保存先の確認が終わってから整理してください。');
  const candidates = DuplicateAudioCandidates(library);
  if (!candidates.length) return '重複音声の候補はありません。';
  const totalBytes = candidates.reduce((sum, [audio]) => sum + (Number(audio.bytes) || 0), 0);
  if (!await confirm(candidates.length, totalBytes)) return '';
  let removed = 0, freedBytes = 0;
  for (const pair of candidates) {
    const [audio, video] = pair;
    const current = () => !busy() && pair.every(r => library.records.get(r.token) === r && !cleanup.Held(r));
    if (!current()) continue;
    const stamps = () => pair.map(r => cleanup.BuildRetireItem(r).files[0]);
    const before = stamps();
    if (before.some(s => s.blocked || s.missing)) continue;
    try {
      const ok = await verify(library.ffmpeg, library.ResolvePath(video.file), library.ResolvePath(audio.file));
      if (!ok || !current()) continue;
    } catch { continue; }
    if (!current() || JSON.stringify(before) !== JSON.stringify(stamps())) continue;
    if (fs.readFileSync(library.ResolvePath('index.json'), 'utf8') !== library.indexBytes) {
      throw new Error('保存一覧が変わりました。再読み込みしてください。');
    }
    library.CommitRecord(video, audio);
    if (!library.records.has(audio.token)) {
      removed++;
      freedBytes += Number(audio.bytes) || 0;
    }
  }
  if (removed) { library.ScheduleCleanup(); library.Notify(true); }
  return '整理対象に登録 ' + removed + '件（約' + FormatBytes(freedBytes) + '削減）、見送り ' + (candidates.length - removed) + '件';
}
// 整理の間は、サムネイルの選び直し（thumbnail-refresh.cjs）を待たせる。記録が途中で変わると、その曲の整理が見送りになるため。
async function OrganizeAudio(library, confirm, verify = VerifyVideoMedia) {
  if (library.organizing) throw new Error('重複音声を整理しています。');
  library.organizing = true;
  try { return await Organize(library, confirm, verify); } finally { library.organizing = false; }
}
module.exports = { OrganizeAudio, AudioHash, VerifyVideoMedia, DuplicateAudioCandidates, DuplicateAudioSummary };
