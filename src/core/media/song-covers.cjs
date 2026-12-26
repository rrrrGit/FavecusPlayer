'use strict';
// 自分で選んだ曲のサムネイル。対象は、PCに追加した音声ファイルの曲だけ（動画は、場面から自動で選ぶ）。wma は、追加するときに flac になる。
// 曲のファイル名ごとに1枚を、この端末のデータの中（song-covers）に置く。曲のファイルは書き換えない。同期・書き出しには含めない。同じWi-FiのiPhoneへは、受け渡し（lan-share.cjs）で送れる。
const fs = require('node:fs'), path = require('node:path');
const { createHash, randomUUID } = require('node:crypto');
const { ImageData } = require('./thumbnail.cjs');

const PREFIX = 'data:image/jpeg;base64,';
const SONG = /^[a-f0-9-]{36}\.(?:wav|mp3|flac|m4a|ogg)$/, FILE = /^([a-f0-9-]{36}\.(?:wav|mp3|flac|m4a|ogg))\.jpg$/;
class SongCovers {
  constructor(directory) {
    this.directory = directory; this.stamps = new Map(); this.serial = 0; this.infos = new Map();
    try { for (const name of fs.readdirSync(directory)) { const song = FILE.exec(name)?.[1]; if (song) this.stamps.set(song, ++this.serial); } } catch { /* まだ1枚もない */ }
  }
  static Allows(entry) { return entry?.type === 'local' && SONG.test(entry.fileName || ''); }
  Path(entry) { return path.join(this.directory, `${entry.fileName}.jpg`); }
  Names() { return [...this.stamps.keys()]; }
  // 画像を替えるたびに変わる番号（縮小した画像の使い回しの区別に使う）。画像がなければ undefined。
  Stamp(entry) { return SongCovers.Allows(entry) ? this.stamps.get(entry.fileName) : undefined; }
  Read(entry) { if (this.Stamp(entry) === undefined) return null; try { return ImageData(fs.readFileSync(this.Path(entry))); } catch { return null; } }
  // iPhoneへ渡す画像。設定していない・読めないときは null。Windowsでは、開いているファイルを替えられないため、途中で止まらずに一度に読む（3MBまで）。
  Bytes(entry) { if (this.Stamp(entry) === undefined) return null; try { const bytes = fs.readFileSync(this.Path(entry)); ImageData(bytes); return bytes; } catch { return null; } }
  // 渡す画像の大きさと、中身のSHA-256（同じ画像をもう持っているかを、iPhoneが確かめるため）。画像を替えるまで、計算し直さない。
  Info(entry) {
    const stamp = this.Stamp(entry), known = this.infos.get(entry.fileName); if (stamp !== undefined && known?.stamp === stamp) return known.info;
    const bytes = this.Bytes(entry); if (!bytes) return null;
    const info = { bytes: bytes.length, hash: createHash('sha256').update(bytes).digest('base64url') }; this.infos.set(entry.fileName, { stamp, info }); return info;
  }
  // data：JPEGのデータURL。null なら外す。戻り値：替える前の画像（なければ null）。
  Set(entry, data) {
    if (!SongCovers.Allows(entry)) throw new Error('サムネイルを設定できるのは、PCに追加した音声ファイルの曲だけです。');
    const before = this.Read(entry), target = this.Path(entry);
    if (data === null) {
      try { fs.rmSync(target, { force: true }); } catch { throw new Error('サムネイルを外せませんでした。もう一度お試しください。'); }
      this.stamps.delete(entry.fileName); return before;
    }
    const bytes = Buffer.from(typeof data === 'string' && data.startsWith(PREFIX) ? data.slice(PREFIX.length) : '', 'base64');
    if (!ImageData(bytes).startsWith(PREFIX)) throw new Error('サムネイルの画像形式を確認できません。');
    const temporary = path.join(this.directory, `.${randomUUID()}.tmp`);
    try { fs.mkdirSync(this.directory, { recursive: true }); fs.writeFileSync(temporary, bytes, { flag: 'wx' }); fs.renameSync(temporary, target); }
    catch { try { fs.rmSync(temporary, { force: true }); } catch {} throw new Error('サムネイルを保存できませんでした。空き容量を確認して、もう一度お試しください。'); }
    this.stamps.set(entry.fileName, ++this.serial); return before;
  }
}
module.exports = { SongCovers };
