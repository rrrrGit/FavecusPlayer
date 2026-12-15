'use strict';
const { execFile } = require('node:child_process');
const { promisify } = require('node:util');
const run = promisify(execFile);

// 圧縮音声の全パケットが同じ場合だけ整理。動画側は映像ストリームも必須。
async function AudioHash(executable, file, video) {
  const { stdout } = await run(executable, ['-nostdin', '-v', 'error', '-xerror',
    '-protocol_whitelist', 'file,pipe', '-i', file, '-map', '0:a:0',
    ...(video ? ['-map', '0:V:0'] : []), '-c', 'copy', '-f', 'streamhash', '-hash', 'sha256', '-'],
    { windowsHide: true });
  const hash = /^0,(?:a,SHA256=|[ \t]*[1-9]\d*,[ \t]*)([0-9a-f]{64})\s*$/m.exec(stdout)?.[1];
  const empty = 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855';
  if (!hash || stdout.includes(empty) || (video && !/^1,(?:v,SHA256=|[ \t]*[1-9]\d*,[ \t]*)[0-9a-f]{64}\s*$/m.test(stdout))) return null;
  return hash;
}

async function OrganizeAudio(library, confirm, hash = AudioHash) {
  const cleanup = library.cleanup, directory = library.directory;
  const busy = () => !cleanup.enabled || cleanup.disposed || library.controller || library.importing ||
    library.indexError || library.directory !== directory || library.migrationDone;
  if (busy()) throw new Error('保存先の確認が終わってから整理してください。');
  const candidates = [];
  for (const audio of library.records.values()) {
    if (audio.kind !== 'audio' || audio.layout !== 4 || !(audio.duration > 0)) continue;
    const video = library.Find({ type: 'bilibili', url: audio.url }, 'video', true);
    if (video?.duration > 0 && Math.abs(video.duration - audio.duration) <= Math.max(1, audio.duration * .005)) {
      candidates.push([audio, library.records.get(video.token)]);
    }
  }
  if (!candidates.length) return '重複音声の候補はありません。';
  if (!await confirm(candidates.length)) return '';
  let removed = 0;
  for (const pair of candidates) {
    const [audio, video] = pair;
    const current = () => !busy() && pair.every(r => library.records.get(r.token) === r && !cleanup.Held(r));
    if (!current()) continue;
    const stamps = () => pair.map(r => cleanup.BuildRetireItem(r).files[0]);
    const before = stamps();
    if (before.some(s => s.blocked || s.missing)) continue;
    try {
      const a = await hash(library.ffmpeg, library.ResolvePath(audio.file), false);
      if (!a || !current() || a !== await hash(library.ffmpeg, library.ResolvePath(video.file), true)) continue;
    } catch { continue; }
    if (!current() || JSON.stringify(before) !== JSON.stringify(stamps())) continue;
    const fs = require('node:fs');
    if (fs.readFileSync(library.ResolvePath('index.json'), 'utf8') !== library.indexBytes) {
      throw new Error('保存一覧が変わりました。再読み込みしてください。');
    }
    library.CommitRecord(video, audio);
    if (!library.records.has(audio.token)) removed++;
  }
  if (removed) { library.ScheduleCleanup(); library.Notify(true); }
  return '整理対象に登録 ' + removed + '件、見送り ' + (candidates.length - removed) + '件';
}
module.exports = { OrganizeAudio, AudioHash };
