'use strict';
// 端末固有の小さな設定・記録を JSON ファイルへ原子的に読み書きする共通ヘルパー（Node 専用）。
const crypto = require('node:crypto');
const fs = require('node:fs');
const path = require('node:path');

function ReadJson(file) {
  try {
    return JSON.parse(fs.readFileSync(file, 'utf8'));
  } catch {
    return null;
  }
}

const TRANSIENT_IO_CODES = new Set(['EBUSY', 'EACCES', 'EPERM', 'EMFILE', 'ENFILE', 'EAGAIN', 'ENOMEM']);
const DEFAULT_MAX_BYTES = 64 * 1024 * 1024;

function QuarantineDamaged(target) {
  const damaged = `${target}.damaged-${Date.now()}-${crypto.randomUUID().slice(0, 8)}`;
  try {
    fs.renameSync(target, damaged);
    return true;
  } catch {
    try {
      fs.copyFileSync(target, damaged, fs.constants.COPYFILE_EXCL);
      return true;
    } catch {
      return false;
    }
  }
}

// 破損ファイルを .damaged-* へ退避保護し、有効な .bak があれば復元する読み取りヘルパー。
// 一時的な I/O エラー（EBUSY/EACCES 等）や退避失敗時は、破損扱いによる原本上書きを行わない。
function ReadJsonProtected(file, validate = null, options = {}) {
  const maxBytes = Number.isFinite(options?.maxBytes) && options.maxBytes > 0 ? options.maxBytes : DEFAULT_MAX_BYTES;
  const onWarn = typeof options?.onWarn === 'function' ? options.onWarn : null;
  const backup = `${file}.bak`;
  let fileExists = false;
  let fileCorrupt = false;
  let canRestoreToMain = true;
  let warned = false;
  const warnOnce = msg => {
    if (warned || !onWarn) return;
    warned = true;
    onWarn(msg);
  };

  for (const candidate of [file, backup]) {
    let stat = null;
    try {
      stat = fs.statSync(candidate);
    } catch (error) {
      if (error && error.code === 'ENOENT') continue;
      if (error && TRANSIENT_IO_CODES.has(error.code)) {
        if (candidate === file) canRestoreToMain = false;
        warnOnce('保存ファイルを一時的に読み込めませんでした。元のファイルは保護しています。');
        continue;
      }
      continue;
    }
    if (!stat || !stat.isFile()) {
      if (candidate === file) canRestoreToMain = false;
      continue;
    }
    if (candidate === file) fileExists = true;
    if (stat.size > maxBytes) {
      if (candidate === file) {
        fileCorrupt = true;
        if (!QuarantineDamaged(file)) canRestoreToMain = false;
      } else {
        QuarantineDamaged(backup);
      }
      warnOnce('保存ファイルの容量が上限を超えているため読み込めませんでした。元のファイルを退避しています。');
      continue;
    }
    let rawText = '';
    try {
      rawText = fs.readFileSync(candidate, 'utf8');
    } catch (error) {
      if (error && TRANSIENT_IO_CODES.has(error.code)) {
        if (candidate === file) canRestoreToMain = false;
        warnOnce('保存ファイルを一時的に読み込めませんでした。元のファイルは保護しています。');
        continue;
      }
      if (candidate === file) {
        fileCorrupt = true;
        if (!QuarantineDamaged(file)) canRestoreToMain = false;
      }
      warnOnce('保存ファイルを読み込めませんでした。元のファイルを退避しています。');
      continue;
    }
    try {
      const parsed = JSON.parse(rawText);
      if (typeof validate === 'function' && !validate(parsed)) throw new Error('invalid');
      if (candidate === backup && canRestoreToMain) {
        WriteJsonAtomic(file, parsed);
      }
      if (candidate === backup && fileCorrupt) {
        warnOnce('保存データが破損していたため、バックアップから復元しました。破損前のファイルは退避しています。');
      }
      return parsed;
    } catch {
      if (candidate === file) {
        fileCorrupt = true;
        if (!QuarantineDamaged(file)) canRestoreToMain = false;
      } else {
        QuarantineDamaged(backup);
      }
    }
  }
  if (fileCorrupt || (fileExists && !canRestoreToMain)) {
    warnOnce('保存データを読み込めませんでした。元のファイルを保護したまま初期化します。');
  }
  return null;
}

function WriteJsonAtomic(file, value, options = {}) {
  const id = crypto.randomUUID();
  const temp = `${file}.${id}.tmp`;
  const bakTemp = `${file}.bak.${id}.tmp`;
  const mode = typeof options?.mode === 'number' ? options.mode : 0o600;
  try {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(temp, JSON.stringify(value), { mode, flag: 'wx' });
    if (options && options.backup === true) {
      let existing = null;
      try { existing = fs.statSync(file); } catch {}
      if (existing && existing.isFile()) {
        fs.copyFileSync(file, bakTemp);
        fs.renameSync(bakTemp, `${file}.bak`);
      }
    }
    fs.renameSync(temp, file);
    return true;
  } catch {
    try { fs.rmSync(temp, { force: true }); } catch {}
    try { fs.rmSync(bakTemp, { force: true }); } catch {}
    return false;
  }
}

function RemoveFile(file) {
  try {
    fs.rmSync(file, { force: true });
  } catch {}
}

module.exports = { ReadJson, ReadJsonProtected, WriteJsonAtomic, RemoveFile };
