'use strict';
// Windows タスクバーのサムネイルホバー時に表示する再生操作ボタン（前の曲・再生/一時停止・次の曲）。
// 外部画像ファイルに依存せず、20×20 BGRA ビットマップから鮮明な白アイコンを生成してキャッシュする。

const SIZE = 20;

function CreateBitmap(draw) {
  const buf = Buffer.alloc(SIZE * SIZE * 4);
  const put = (x, y, alpha = 255) => {
    if (x < 0 || y < 0 || x >= SIZE || y >= SIZE) return;
    const i = (y * SIZE + x) * 4;
    buf[i] = 248;     // B
    buf[i + 1] = 240; // G
    buf[i + 2] = 237; // R (#EDF0F8)
    buf[i + 3] = alpha;
  };
  const rect = (x0, y0, w, h) => {
    for (let y = y0; y < y0 + h; y++) for (let x = x0; x < x0 + w; x++) put(x, y);
  };
  const triRight = (x0, y0, w, h) => {
    const mid = y0 + (h - 1) / 2;
    for (let x = 0; x < w; x++) {
      const span = ((w - 1 - x) / Math.max(1, w - 1)) * (h / 2);
      const lo = Math.round(mid - span), hi = Math.round(mid + span);
      for (let y = lo; y <= hi; y++) put(x0 + x, y);
    }
  };
  const triLeft = (x0, y0, w, h) => {
    const mid = y0 + (h - 1) / 2;
    for (let x = 0; x < w; x++) {
      const span = (x / Math.max(1, w - 1)) * (h / 2);
      const lo = Math.round(mid - span), hi = Math.round(mid + span);
      for (let y = lo; y <= hi; y++) put(x0 + x, y);
    }
  };
  draw({ rect, triRight, triLeft });
  return buf;
}

function BuildIcons(nativeImage) {
  if (!nativeImage || typeof nativeImage.createFromBitmap !== 'function') return null;
  const make = draw => nativeImage.createFromBitmap(CreateBitmap(draw), { width: SIZE, height: SIZE });
  return {
    previous: make(({ rect, triLeft }) => { rect(3, 4, 2, 12); triLeft(6, 4, 10, 12); }),
    play: make(({ triRight }) => { triRight(5, 3, 11, 14); }),
    pause: make(({ rect }) => { rect(4, 3, 4, 14); rect(12, 3, 4, 14); }),
    next: make(({ rect, triRight }) => { triRight(4, 4, 10, 12); rect(15, 4, 2, 12); }),
  };
}

class ThumbarController {
  constructor(nativeImage, run, { platform = process.platform } = {}) {
    this.platform = platform;
    this.run = run;
    this.icons = platform === 'win32' ? BuildIcons(nativeImage) : null;
    this.lastKey = null;
  }

  Update(win, state = {}) {
    if (this.platform !== 'win32' || !this.icons || !win || win.isDestroyed?.() || typeof win.setThumbarButtons !== 'function') return false;
    const hasTrack = !!state.hasTrack;
    const playing = !!state.playing;
    const canPlay = hasTrack || !!state.canPlay;
    const key = `${hasTrack ? 1 : 0}|${playing ? 1 : 0}|${canPlay ? 1 : 0}`;
    if (key === this.lastKey) return false;
    const invoke = command => () => {
      try { const res = this.run(command); if (res && typeof res.catch === 'function') res.catch(() => {}); } catch {}
    };
    const ok = win.setThumbarButtons([
      { tooltip: '前の曲', icon: this.icons.previous, flags: hasTrack ? [] : ['disabled'], click: invoke('previous') },
      { tooltip: playing ? '一時停止' : '再生', icon: playing ? this.icons.pause : this.icons.play, flags: canPlay ? [] : ['disabled'], click: invoke('toggle') },
      { tooltip: '次の曲', icon: this.icons.next, flags: hasTrack ? [] : ['disabled'], click: invoke('next') },
    ]);
    if (ok !== false) this.lastKey = key;
    return ok !== false;
  }

  Reset() {
    this.lastKey = null;
  }
}

module.exports = { ThumbarController, CreateBitmap, BuildIcons };
