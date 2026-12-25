'use strict';
const FRAME_RATIO = 16 / 9, LEAST_SHOWN = 0.8;
// 一覧の枠（16:9）いっぱいに広げると、2割より多く切れる画像か（正方形や4:3など）。iPhone版の PlaylistCover.showsWhole と同じ規則。
function ShowsWhole(width, height) { if (!(width > 0 && height > 0)) return true; const ratio = width / height / FRAME_RATIO; return Math.min(ratio, 1 / ratio) < LEAST_SHOWN; }
class ListArtwork {
  constructor({ root, load, observe, concurrency = 6 }) {
    this.load = load; this.records = new Map(); this.queue = new Set(); this.active = 0; this.enabled = false;
    this.concurrency = Math.max(1, Number(concurrency) || 6);
    this.observer = observe(changes => {
      for (const { target, isIntersecting } of changes) {
        const record = this.records.get(target); if (!record) continue;
        record.visible = isIntersecting;
        if (isIntersecting) { if (!record.loaded && !record.pending) this.queue.add(record); }
        else { this.queue.delete(record); record.loaded = false; target.src = 'music.png'; }
      }
      this.Pump();
    }, { root, rootMargin: '80px 0px', threshold: 0 });
  }
  Reset() { this.observer.disconnect(); this.records.clear(); this.queue.clear(); }
  Add(image, playlistId, entryId) {
    image.src = 'music.png';
    image.onerror = () => { image.onerror = null; image.src = 'music.png'; };
    image.onload = () => image.classList.toggle('whole', ShowsWhole(image.naturalWidth, image.naturalHeight));
    this.records.set(image, { image, playlistId, entryId, visible: false, loaded: false, pending: false });
    this.observer.observe(image);
  }
  // 画像が差し替わった曲だけ、読み直す（届くまでは、今の画像のまま）。
  Refresh(entryIds) {
    const ids = new Set(entryIds);
    for (const record of this.records.values()) if (ids.has(record.entryId)) { record.loaded = false; if (record.pending) record.stale = true; else if (record.visible) this.queue.add(record); }
    this.Pump();
  }
  SetEnabled(value) {
    this.enabled = value;
    if (value) for (const record of this.records.values()) if (record.visible && !record.loaded && !record.pending) this.queue.add(record);
    this.Pump();
  }
  Current(record) { return this.enabled && record.visible && this.records.get(record.image) === record; }
  Pump() {
    while (this.enabled && this.active < this.concurrency && this.queue.size) {
      const record = this.queue.values().next().value; this.queue.delete(record);
      if (!this.Current(record) || record.pending || record.loaded) continue;
      this.active++; record.pending = true; record.stale = false;
      Promise.resolve().then(() => this.Current(record) ? this.load(record.playlistId, record.entryId) : null).then(value => {
        if (!this.Current(record) || record.stale) return;
        const safe = typeof value === 'string' && value.length <= 131072 && /^data:image\/(?:png|jpeg|webp);base64,[A-Za-z0-9+/]+=*$/.test(value);
        record.image.src = safe ? value : 'music.png'; record.loaded = true;
      }).catch(() => { if (this.Current(record) && !record.stale) { record.image.src = 'music.png'; record.loaded = true; } }).finally(() => {
        record.pending = false; this.active--;
        if (this.Current(record) && !record.loaded) this.queue.add(record);
        this.Pump();
      });
    }
  }
}
if (typeof module !== 'undefined' && module.exports) module.exports = { ListArtwork, ShowsWhole };
else window.FavecusListArtwork = { ListArtwork };
