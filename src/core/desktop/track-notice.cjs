'use strict';
// バックグラウンド再生中に曲が切り替わったとき、音なしの控えめなデスクトップ通知を出す（設定で既定 OFF）。

class TrackNotice {
  constructor(NotificationClass, { onClick } = {}) {
    this.NotificationClass = NotificationClass;
    this.onClick = onClick;
    this.lastEntryId = null;
    this.active = null;
  }

  Observe({ entryId, title, playlistName, foreground, enabled, paused }) {
    if (!entryId) {
      this.lastEntryId = null;
      return false;
    }
    if (paused) return false;
    // すでにこの曲を確認済み（前面で聴いていた・通知済み）なら重複通知しない
    if (entryId === this.lastEntryId) return false;
    this.lastEntryId = entryId;
    if (!enabled || foreground) return false;
    if (!this.NotificationClass || (typeof this.NotificationClass.isSupported === 'function' && !this.NotificationClass.isSupported())) return false;
    const safeTitle = String(title || '').trim() || '再生中';
    const safeBody = String(playlistName || '').trim();
    try {
      this.active?.close?.();
      const notice = new this.NotificationClass({
        title: safeTitle,
        body: safeBody || 'Favecus Player',
        silent: true,
      });
      if (typeof this.onClick === 'function' && typeof notice.on === 'function') {
        notice.on('click', () => { try { this.onClick(); } catch {} });
      }
      notice.show();
      this.active = notice;
      return true;
    } catch {
      return false;
    }
  }

  Reset() {
    this.lastEntryId = null;
    try { this.active?.close?.(); } catch {}
    this.active = null;
  }
}

module.exports = { TrackNotice };
