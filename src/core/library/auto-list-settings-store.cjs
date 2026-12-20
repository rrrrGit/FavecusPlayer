'use strict';
// 自動リストの設定のファイル保存（PC版。規則は auto-list-settings.cjs＝共通JS）。この端末内だけ。原子的に書く。
const { ReadJsonProtected, WriteJsonAtomic } = require('../storage/json-file.cjs');
const Settings = require('./auto-list-settings.cjs');

const ValidAutoListSettingsDoc = raw => !!raw && typeof raw === 'object' && !Array.isArray(raw) && raw.version === 1 && !!raw.settings && typeof raw.settings === 'object' && !Array.isArray(raw.settings);

class AutoListSettingsStore {
  constructor(file) {
    this.file = file; this.value = Settings.Normalize({});
    const data = ReadJsonProtected(file, ValidAutoListSettingsDoc);
    if (data?.version === 1) this.value = Settings.Normalize(data.settings);
  }
  Get() { return Settings.Normalize(this.value); }
  Set(settings) {
    const prev = this.value;
    this.value = Settings.Normalize(settings);
    if (!WriteJsonAtomic(this.file, { version: 1, settings: this.value }, { backup: true })) {
      this.value = prev;
      throw new Error('自動リストの設定を保存できませんでした。');
    }
    return this.Get();
  }
}

module.exports = { AutoListSettingsStore };
