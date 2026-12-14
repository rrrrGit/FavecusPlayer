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

// 破損ファイルを .damaged-* へ退避保護し、有効な .bak があれば復元する読み取りヘルパー。
function ReadJsonProtected(file, validate = null) {
  const backup = `${file}.bak`;
  for (const candidate of [file, backup]) {
    let stat = null;
    try { stat = fs.statSync(candidate); } catch (error) {
      if (error && error.code === 'ENOENT') continue;
    }
    if (!stat || !stat.isFile()) continue;
    try {
      const parsed = JSON.parse(fs.readFileSync(candidate, 'utf8'));
      if (typeof validate === 'function' && !validate(parsed)) throw new Error('invalid');
      if (candidate === backup) WriteJsonAtomic(file, parsed);
      return parsed;
    } catch {
      if (candidate === file) {
        const damaged = `${file}.damaged-${Date.now()}-${crypto.randomUUID().slice(0, 8)}`;
        try { fs.renameSync(file, damaged); }
        catch { try { fs.copyFileSync(file, damaged, fs.constants.COPYFILE_EXCL); } catch {} }
      }
    }
  }
  return null;
}

function WriteJsonAtomic(file, value, options = {}) {
  const id = crypto.randomUUID();
  const temp = `${file}.${id}.tmp`;
  const bakTemp = `${file}.bak.${id}.tmp`;
  try {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(temp, JSON.stringify(value), { mode: 0o600, flag: 'wx' });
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
