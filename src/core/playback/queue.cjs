'use strict';

const { ShuffleWeights } = require('./shuffle-weight.cjs');

class Queue {
  constructor(random = null, weight = null, randomIndex = null, shuffleStats = null) { this.shuffleStats = shuffleStats; this.random = random; this.randomIndex = randomIndex; this.weight = weight; this.Clear(); }
  get ids() { return this.cycles[this.cycleIndex]?.ids || []; }
  Clone() {
    const copy = new Queue(this.random);
    Object.assign(copy, this, { available: [...this.available], history: [...this.history], catalog: new Map(this.catalog), extra: new Set(this.extra), dismissed: new Set(this.dismissed), cycles: this.cycles.map(c => ({ ...c, ids: [...c.ids], seen: new Set(c.seen) })) });
    return copy;
  }
  Index(max) { return this.random ? Math.floor(this.random() * max) : this.randomIndex ? this.randomIndex(max) : Math.floor(Math.random() * max); }
  Shuffled(ids, pool = this.available) {
    if (!ids.length) return [];
    // 固定した先頭や追加前の曲も含む再生範囲で順位・中央値を決め、未確定の曲だけを抽選する。
    const stats = this.shuffleStats?.(pool.map(id => this.catalog.get(id)));
    let weight = this.weight;
    if (stats) {
      const values = ShuffleWeights(stats, max => this.Index(max));
      const byId = new Map(pool.map((id, i) => [id, values[i]]));
      weight = entry => byId.get(entry.id);
    }
    if (weight) return ids.map(id => {
      const u = (this.Index(2147483646) + 1) / 2147483647;
      return { id, rank: -Math.log(u) / Math.max(1e-12, Number(weight(this.catalog.get(id))) || 1) };
    }).sort((a, b) => a.rank - b.rank).map(x => x.id);
    const result = [...ids];
    for (let i = result.length - 1; i > 0; i--) {
      const j = this.Index(i + 1);
      [result[i], result[j]] = [result[j], result[i]];
    }
    return result;
  }
  Start(playlistId, entries, id, shuffle) {
    this.Clear(); this.playlistId = playlistId; this.shuffle = !!shuffle;
    this.catalog = new Map(entries.map(e => [e.id, { ...e }]));
    this.available = [...new Set(entries.map(e => e.id))];
    if (!this.available.includes(id)) return null;
    const ids = shuffle ? [id, ...this.Shuffled(this.available.filter(x => x !== id))] : [...this.available];
    this.cycles = [{ ids, seen: new Set([id]) }]; this.cycleIndex = 0; this.index = ids.indexOf(id);
    return id;
  }
  ShuffleStart(playlistId, entries) {
    this.Clear(); this.playlistId = playlistId; this.shuffle = true;
    this.catalog = new Map(entries.map(e => [e.id, { ...e }]));
    this.available = [...new Set(entries.map(e => e.id))];
    if (!this.available.length) return null;
    const ids = this.Shuffled(this.available);
    this.cycles = [{ ids, seen: new Set([ids[0]]) }]; this.index = 0;
    return ids[0];
  }
  Sync(playlistId, entries, id, shuffle) {
    if (playlistId !== this.playlistId || !this.ids.includes(id)) return this.Start(playlistId, entries, id, shuffle);
    for (const e of entries) this.catalog.set(e.id, { ...e });
    const available = this.cleared ? [] : [...new Set(entries.map(e => e.id))].filter(x => !this.dismissed.has(x)), valid = new Set(available), cycle = this.cycles[this.cycleIndex];
    // 「次に再生」「最後に追加」で足した曲や、キュー全クリア後も再生中の曲は残す
    const extras = [...this.extra].filter(x => this.catalog.has(x));
    for (const x of extras) valid.add(x);
    if (this.cleared && this.catalog.has(id)) valid.add(id);
    if (entries.some(e => e.id === id)) valid.add(id); // 外した曲でも、戻って再生している間は残す
    if (!valid.has(id)) { this.Clear(); return null; }
    if (!!shuffle !== this.shuffle) {
      const seen = new Set([...cycle.seen].filter(x => valid.has(x))); seen.add(id);
      const prefix = cycle.ids.filter(x => seen.has(x) && x !== id);
      const ids = shuffle ? [...prefix, id, ...this.Shuffled(available.filter(x => !seen.has(x)), available)] : [...available];
      this.cycles = [{ ids, seen }]; this.cycleIndex = 0;
    } else if (!shuffle) {
      // 利用者が並べ替えた順（custom）は保つ。ライブラリで増えた曲は、最後へ足す。
      if (cycle.custom) { const known = new Set(cycle.ids); cycle.ids = [...cycle.ids.filter(x => valid.has(x)), ...available.filter(x => !known.has(x))]; }
      else cycle.ids = [...available];
      this.cycles = [cycle]; this.cycleIndex = 0;
    } else {
      for (const [i, c] of this.cycles.entries()) {
        c.ids = c.ids.filter(x => valid.has(x));
        if (i < this.cycleIndex) continue;
        const known = new Set(c.ids);
        this.Mix(c, this.Shuffled(available.filter(x => !known.has(x) && !c.seen.has(x)), available));
      }
      this.cycles = this.cycles.filter(c => c === cycle || c.ids.length);
      this.cycleIndex = this.cycles.indexOf(cycle);
    }
    for (const x of extras) {
      const ids = this.cycles[this.cycleIndex].ids;
      if (ids.includes(x)) continue;
      if (x === id) ids.unshift(x); else ids.push(x);
    }
    const activeIds = this.cycles[this.cycleIndex].ids;
    if (!activeIds.includes(id)) activeIds.unshift(id);
    this.extra = new Set(extras);
    this.available = available; this.shuffle = !!shuffle; this.index = this.ids.indexOf(id);
    this.DropStaleFuture();
    return id;
  }
  // 「次に再生」などで足した、範囲の外の曲を、いまのライブラリに合わせる（Sync の前に呼ぶ）。find(id) は、所属リスト付きの曲か null。
  RefreshExtras(find) { for (const id of this.extra) { const entry = find(id); if (entry) this.catalog.set(id, entry); else this.catalog.delete(id); } }
  // 再生済みの区間を動かさず、足す曲だけを未再生区間へ混ぜる。
  Mix(cycle, added) {
    const boundary = cycle.ids.reduce((last, x, at) => cycle.seen.has(x) ? at + 1 : last, 0);
    for (const next of added) cycle.ids.splice(boundary + this.Index(cycle.ids.length - boundary + 1), 0, next);
  }
  // 先に決めた周のうち、前の周の最後の曲と合わなくなったところから後を捨てる（要るときに引き直す）。
  // 一度進んでから戻った周は、たどった順を保ち、同じ曲が続くときだけ引き直す。
  DropStaleFuture() {
    for (let at = this.cycleIndex; at + 1 < this.cycles.length; at++) {
      const last = this.cycles[at].ids.at(-1), { ids, seen, anchor } = this.cycles[at + 1];
      if (ids[0] !== last && ids.length && (seen.size > 1 || (anchor === last && !ids.includes(last)))) continue;
      this.cycles.splice(at + 1); return;
    }
  }
  PrepareNextCycle(at = this.cycleIndex) {
    if (at < this.cycles.length - 1) return;
    const last = this.cycles[at].ids.at(-1);
    const kept = this.available.filter(x => !this.dismissed.has(x)); // 外した曲は、次の周でも流さない
    const pool = kept.length ? kept : [...this.extra].filter(x => this.catalog.has(x));
    if (!pool.length && this.available.length) pool.push(last);
    const ids = this.Shuffled(pool.length > 1 ? pool.filter(id => id !== last) : pool, pool);
    this.cycles.push({ ids, seen: new Set([last]), anchor: last });
  }
  Peek(repeat, automatic = true) {
    if (this.index < 0 || !this.ids.length) return null;
    if (automatic && repeat === 'one') return this.ids[this.index];
    if (this.index + 1 < this.ids.length) return this.ids[this.index + 1];
    if (repeat !== 'all') return null;
    if (!this.shuffle) return this.ids[0];
    // 次の周をここで確定し、表示と実際の曲送りで同じ抽選結果を使う。
    this.PrepareNextCycle();
    return this.cycles[this.cycleIndex + 1]?.ids[0] ?? null;
  }
  Move(direction, repeat, automatic = false) {
    if (this.index < 0 || !this.ids.length) return null;
    const previous = this.ids[this.index];
    if (automatic && repeat === 'one') { this.Remember(previous); return previous; }
    let next = this.index + direction;
    if (next < 0 || next >= this.ids.length) {
      if (repeat !== 'all') return null;
      if (this.shuffle && next >= this.ids.length) {
        this.PrepareNextCycle();
        if (!this.cycles[this.cycleIndex + 1]?.ids.length) return null;
        this.cycleIndex++; next = 0;
        if (this.cycleIndex > 2) { this.cycles.shift(); this.cycleIndex--; }
      } else if (this.shuffle && next < 0 && this.cycles.slice(0, this.cycleIndex).some(c => c.ids.some(x => x !== previous))) {
        // 間の曲が消えて同じ曲が並んだときは、その前の曲まで戻る
        do { this.cycleIndex--; next = this.ids.length - 1; if (this.ids[next] === previous) next--; } while (next < 0);
        this.DropStaleFuture(); // 先の周にいる間の編集で、つなぎ目が変わっていることがある
      } else next = (next + this.ids.length) % this.ids.length;
    }
    this.index = next; this.cycles[this.cycleIndex].seen.add(this.ids[next]);
    this.Remember(previous);
    return this.ids[next];
  }
  // いま再生中の周の、これから再生する曲（再生中の曲は含まない）。
  Upcoming() { return this.index < 0 ? [] : this.ids.slice(this.index + 1); }
  // これから再生する曲の中で、from番目の曲をto番目へ動かす（0始まり）。再生中の曲・再生済みの曲は動かさない。
  Reorder(from, to) {
    const rest = this.Upcoming();
    if (this.index < 0 || !Number.isInteger(from) || !Number.isInteger(to) || from < 0 || from >= rest.length || to < 0 || to >= rest.length) return false;
    const [moved] = rest.splice(from, 1); rest.splice(to, 0, moved);
    const cycle = this.cycles[this.cycleIndex];
    cycle.ids = [...cycle.ids.slice(0, this.index + 1), ...rest]; cycle.custom = true;
    this.DropStaleFuture();
    return true;
  }
  // これから再生する曲のうち、idの曲へ移る（その手前の曲は、再生済みの扱いにしない）。なければ null。
  JumpTo(id) {
    if (this.index < 0) return null;
    const at = this.ids.indexOf(id, this.index + 1);
    if (at < 0) return null;
    const previous = this.ids[this.index];
    this.index = at; this.cycles[this.cycleIndex].seen.add(id);
    this.Remember(previous);
    return id;
  }
  // 再生済みの曲（現在の周の現在位置より前、または前の周・履歴内）へさかのぼって移る。なければ null。
  JumpToHistory(id) {
    if (this.index < 0 || typeof id !== 'string' || !id) return null;
    const previous = this.ids[this.index];
    for (let at = this.index - 1; at >= 0; at--) {
      if (this.ids[at] === id) {
        this.index = at;
        this.cycles[this.cycleIndex].seen.add(id);
        this.Remember(previous);
        return id;
      }
    }
    for (let c = this.cycleIndex - 1; c >= 0; c--) {
      const at = this.cycles[c].ids.lastIndexOf(id);
      if (at >= 0) {
        this.cycleIndex = c;
        this.index = at;
        this.cycles[c].seen.add(id);
        this.DropStaleFuture();
        this.Remember(previous);
        return id;
      }
    }
    if (this.history.includes(id)) {
      const at = this.ids.indexOf(id);
      if (at >= 0) {
        this.index = at;
        this.cycles[this.cycleIndex].seen.add(id);
        this.Remember(previous);
        return id;
      }
    }
    return null;
  }
  // 「次に再生」：この曲を、いま再生中の曲の次へ入れる（すでにキューにあれば、動かす）。再生中の曲は、そのまま。
  PlayNext(entry) { return this.Insert(entry, 'next'); }
  // 「キューの最後に追加」：この周の最後へ入れる（すでにキューにあれば、動かす）。
  AddToEnd(entry) { return this.Insert(entry, 'end'); }
  Insert(entry, where) {
    const id = entry?.id;
    if (this.index < 0 || typeof id !== 'string' || !id || id === this.ids[this.index]) return false;
    const cycle = this.cycles[this.cycleIndex], at = cycle.ids.indexOf(id);
    if (at >= 0) { cycle.ids.splice(at, 1); if (at < this.index) this.index--; }
    else { this.catalog.set(id, { ...entry }); if (!this.available.includes(id)) this.extra.add(id); }
    // 外した曲を戻したときは、先に決めた周にも戻す
    if (this.dismissed.delete(id) && this.shuffle && this.available.includes(id)) for (const later of this.cycles.slice(this.cycleIndex + 1)) if (!later.ids.includes(id) && !later.seen.has(id)) this.Mix(later, [id]);
    if (where === 'next') cycle.ids.splice(this.index + 1, 0, id); else cycle.ids.push(id);
    cycle.custom = true;
    this.DropStaleFuture();
    return true;
  }
  // これから再生する曲から、at番目（0始まり）の1曲を外す（再生中の曲・再生済みの曲は外さない）。
  RemoveUpcoming(at) {
    const rest = this.Upcoming();
    if (this.index < 0 || !Number.isInteger(at) || at < 0 || at >= rest.length) return false;
    const cycle = this.cycles[this.cycleIndex];
    const [removed] = cycle.ids.splice(this.index + 1 + at, 1);
    cycle.custom = true;
    this.dismissed.add(removed);
    if (!cycle.ids.includes(removed)) this.extra.delete(removed);
    for (const later of this.cycles.slice(this.cycleIndex + 1)) later.ids = later.ids.filter(x => x !== removed);
    this.DropStaleFuture();
    return true;
  }
  // 再生中の曲はそのままに、これから再生する予定の曲をすべて空にする。
  ClearUpcoming() {
    if (this.index < 0) return false;
    const cycle = this.cycles[this.cycleIndex];
    const current = cycle.ids[this.index];
    const hadFuture = this.index + 1 < cycle.ids.length || this.cycles.length > this.cycleIndex + 1 || this.available.length > 0;
    if (!hadFuture) return false;
    const removed = cycle.ids.splice(this.index + 1);
    for (const id of removed) {
      this.dismissed.add(id);
      if (id !== current && !cycle.ids.includes(id)) this.extra.delete(id);
    }
    this.cycles.splice(this.cycleIndex + 1);
    this.available = [];
    this.cleared = true;
    if (current) this.extra.add(current);
    cycle.custom = true;
    return true;
  }
  // 移動先に同じ動画があり、曲のIDが変わったとき：キューの中の位置を保ったまま、新しいIDへ置き換える。
  Replace(id, entry) {
    const next = entry?.id;
    if (this.index < 0 || !next || id === next || !this.ids.includes(id)) return false;
    const playing = this.ids[this.index];
    const Swap = list => (list.includes(id) ? list.filter(x => x !== next).map(x => (x === id ? next : x)) : list);
    for (const cycle of this.cycles) {
      cycle.ids = Swap(cycle.ids);
      if (cycle.seen.delete(id)) cycle.seen.add(next);
      if (cycle.anchor === id) cycle.anchor = next;
    }
    this.available = Swap(this.available); this.history = this.history.map(x => (x === id ? next : x));
    if (this.extra.delete(id) && !this.available.includes(next)) this.extra.add(next);
    this.dismissed.delete(next); this.catalog.delete(id); this.catalog.set(next, { ...entry });
    this.index = this.ids.indexOf(playing === id ? next : playing);
    this.DropStaleFuture(); // 統合先の曲が次の周の先頭にあると、同じ曲が続けて流れるため
    return true;
  }
  Remember(id) { this.history.push(id); if (this.history.length > 1000) this.history.shift(); }
  Timeline(repeat) {
    if (this.index < 0) return { history: [], current: null, upcoming: [] };
    const current = this.ids[this.index], upcoming = repeat === 'one' ? [current, current, current] : this.ids.slice(this.index + 1);
    if (repeat === 'all') {
      let cycle = this.cycleIndex;
      while (upcoming.length < 3 && this.available.length) {
        if (this.shuffle) {
          this.PrepareNextCycle(cycle);
          const nextIds = this.cycles[++cycle]?.ids || [];
          if (!nextIds.length) break;
          upcoming.push(...nextIds);
        } else upcoming.push(...this.ids);
      }
    }
    return { history: [...this.history], current, upcoming };
  }
  Clear() { this.cycles = []; this.cycleIndex = 0; this.index = -1; this.playlistId = null; this.available = []; this.shuffle = false; this.history = []; this.catalog = new Map(); this.extra = new Set(); this.dismissed = new Set(); this.cleared = false; }
}

module.exports = { Queue };
