'use strict';
// 同じWi-Fiの中で、このPCの動画・音声と、自分で設定したサムネイルをiPhoneへ渡す（送るだけ。受け取り・変更の口は持たない）。利用者が設定でオンにしている間、アプリの起動中だけ待ち受ける。
// ・通信はHTTPS。証明書はこのPCで作り、iPhoneはQRコードの指紋と一致するものだけを信用する。要求にはQRコードの合言葉が必要。
// ・ファイルの場所は受け取らない。いまのライブラリと保存一覧にある名前だけを受け付ける。
// ・応じるのは、同じネットワークの中（プライベートアドレス）からの要求だけ。
const fs = require('node:fs'), https = require('node:https'), os = require('node:os'), path = require('node:path');
const { createHash, randomBytes, timingSafeEqual } = require('node:crypto');
const { Readable } = require('node:stream'), { pipeline } = require('node:stream/promises');
const { AtomicWrite } = require('../sync/sync-storage.cjs');
const { MEDIA_NAME } = require('../library/library-data.cjs');
const { ExportDownloads } = require('./offline-archive.cjs');
const { SelfSigned } = require('./lan-certificate.cjs');
const { QrCode } = require('./qr-code.cjs');

const PORTS = Array.from({ length: 10 }, (_, i) => 38917 + i), MAX_HOSTS = 4, IDLE_MS = 60000;
const VIRTUAL = /vethernet|wsl|hyper-v|virtualbox|vmware|docker|tailscale|zerotier|vpn|tun|tap|loopback/i;
function IsPrivate(address) {
  const ip = String(address || '').replace(/^::ffff:/i, ''), [a, b] = ip.split('.').map(Number);
  return /^\d+(\.\d+){3}$/.test(ip) && (a === 10 || a === 127 || a === 192 && b === 168 || a === 172 && b >= 16 && b <= 31 || a === 169 && b === 254);
}
// 接続先の候補。仮想のアダプター（VPN・WSLなど）は、つながらないことが多いので後ろに置く。
function Hosts(interfaces) {
  return Object.entries(interfaces).flatMap(([name, list]) => (list || []).filter(i => (i.family === 'IPv4' || i.family === 4) && !i.internal && IsPrivate(i.address)).map(i => ({ address: i.address, late: VIRTUAL.test(name) || i.address.startsWith('169.254.') })))
    .sort((a, b) => a.late - b.late).map(i => i.address).slice(0, MAX_HOSTS);
}
const Digest = value => createHash('sha256').update(String(value)).digest();

class LanShare {
  constructor({ directory, safe, store, offline, songCovers = null, hostname = os.hostname(), interfaces = () => os.networkInterfaces(), ports = PORTS, address = '0.0.0.0', onChange = () => {}, onActive = () => {} }) {
    Object.assign(this, { store, offline, songCovers, safe, hostname, interfaces, ports, address, onChange, onActive });
    this.file = path.join(directory, 'lan-share.bin'); this.saved = null; this.server = null; this.port = 0; this.error = ''; this.work = Promise.resolve();
    this.active = 0; this.sent = 0; this.lastAt = 0; this.idle = null; this.qr = null; this.sockets = new Set(); this.listing = null;
  }
  // 鍵と合言葉は、OSの暗号化で保管する（使えないときは平文で保存せず、この機能を使えないものとして扱う）。
  Available() { try { return !!this.safe?.isEncryptionAvailable(); } catch { return false; } }
  Read() {
    if (this.saved) return this.saved;
    try {
      const value = JSON.parse(this.safe.decryptString(fs.readFileSync(this.file)));
      if (['key', 'cert', 'fingerprint', 'token'].every(name => typeof value[name] === 'string' && value[name])) this.saved = value;
    } catch { /* ないとき・読めないときは、オンにしたときに作り直す */ }
    return this.saved;
  }
  Write(value) {
    if (!this.Available()) throw new Error('この環境では接続の情報を安全に保存できないため、iPhoneへ送れません。');
    AtomicWrite(this.file, this.safe.encryptString(JSON.stringify(value))); this.saved = value;
  }
  Create(enabled) { const { key, cert, fingerprint } = SelfSigned(); return { enabled, port: this.saved?.port || 0, key, cert, fingerprint, token: randomBytes(24).toString('base64url') }; }
  // 操作は1つずつ、順に行う。
  Queue(task) { const run = this.work.then(task); this.work = run.catch(() => {}); return run; }
  Start() { return this.Queue(async () => { if (this.Available() && this.Read()?.enabled) await this.Listen(); }); }
  SetEnabled(enabled) {
    return this.Queue(async () => {
      if (enabled) { this.Write({ ...(this.Read() || this.Create(true)), enabled: true }); await this.Listen(); }
      else { if (this.Read()) this.Write({ ...this.saved, enabled: false }); await this.Close(); }
      return this.Status();
    });
  }
  // 証明書と合言葉を作り直す。いままでつないでいたiPhoneは、新しいQRコードを読み取るまで受け取れない。
  Renew() { return this.Queue(async () => { this.Read(); await this.Close(); this.Write(this.Create(true)); await this.Listen(); return this.Status(); }); }
  async Listen() {
    if (this.server) return;
    this.error = '';
    const { key, cert, port } = this.saved;
    for (const candidate of [...new Set([port, ...this.ports])].filter(Boolean)) {
      const server = https.createServer({ key, cert, minVersion: 'TLSv1.2' }, (request, response) => { void this.Handle(request, response); });
      server.on('connection', socket => { this.sockets.add(socket); socket.on('close', () => this.sockets.delete(socket)); });
      server.maxConnections = 16; server.setTimeout(IDLE_MS); server.on('tlsClientError', () => {}); server.on('clientError', (_error, socket) => socket.destroy());
      try {
        await new Promise((resolve, reject) => { server.once('error', reject); server.listen(candidate, this.address, () => { server.off('error', reject); resolve(); }); });
        server.on('error', error => { this.error = error.message; this.onChange(); });
        this.server = server; this.port = candidate; this.error = '';
        if (candidate !== port) try { this.Write({ ...this.saved, port: candidate }); } catch { /* 番号を覚えられなくても、いまの接続には使える */ }
        this.onChange(); return;
      } catch (error) { if (!['EADDRINUSE', 'EACCES'].includes(error.code)) { this.error = error.message; break; } this.error = 'ほかのアプリが使っているため、接続を待ち受けられません。'; }
    }
    this.onChange();
  }
  // server.closeAllConnections は、暗号化の準備が済んでいない接続を閉じない（残ると、server.close が約2分終わらない）。
  Drop(server) { server.closeAllConnections(); for (const socket of this.sockets) socket.destroy(); }
  async Close() {
    const server = this.server; this.server = null; this.port = 0; this.error = '';
    if (server) { const closed = new Promise(resolve => server.close(resolve)); this.Drop(server); await closed; }
    this.onChange();
  }
  Dispose() { clearTimeout(this.idle); const server = this.server; this.server = null; if (server) { server.close(); this.Drop(server); } }
  Status() {
    const saved = this.Read(), hosts = Hosts(this.interfaces()), running = !!this.server;
    const link = running && hosts.length ? `favecus://pair?v=1&n=${encodeURIComponent(this.hostname.slice(0, 40))}&p=${this.port}&a=${hosts.join(',')}&c=${saved.fingerprint}&t=${saved.token}` : '';
    if (link !== (this.qr?.link || '')) this.qr = link ? { link, code: QrCode(link) } : null;
    return { available: this.Available(), enabled: saved?.enabled === true, running, error: this.error || (running && !hosts.length ? 'ネットワークにつながっていません。' : ''), code: this.qr?.code || null, sending: this.active > 0, sent: this.sent, lastAt: this.lastAt };
  }
  Mark(change) {
    if (!this.active && change > 0) { if (Date.now() - this.lastAt > IDLE_MS) this.sent = 0; if (!this.idle) this.onActive(true); clearTimeout(this.idle); this.idle = null; }
    this.active += change;
    if (this.active === 1 && change > 0) this.onChange();
    if (!this.active) { this.lastAt = Date.now(); this.idle = setTimeout(() => { this.idle = null; this.onActive(false); this.onChange(); }, IDLE_MS); this.idle.unref?.(); }
  }
  async Handle(request, response) {
    const reply = (status, body) => { const bytes = Buffer.from(JSON.stringify(body)); response.writeHead(status, { 'Content-Type': 'application/json; charset=utf-8', 'Content-Length': bytes.length, 'Cache-Control': 'no-store' }).end(bytes); };
    try {
      if (!IsPrivate(request.socket.remoteAddress)) { request.socket.destroy(); return; }
      if (!timingSafeEqual(Digest(request.headers.authorization), Digest(`Bearer ${this.saved.token}`))) { reply(401, { error: 'QRコードをもう一度読み取ってください。' }); return; }
      if (request.method !== 'GET') { reply(405, { error: '対応していない操作です。' }); return; }
      const [, version, action, kind, name, extra] = request.url.split('/');
      if (version === 'v1' && action === 'ping' && kind === undefined) reply(200, { version: 1 });
      else if (version === 'v1' && action === 'list' && kind === undefined) reply(200, await (this.listing ||= this.List().finally(() => { this.listing = null; }))); // 同時に頼まれたら、1回だけ調べる
      else if (version === 'v1' && action === 'file' && ['local', 'saved', 'cover'].includes(kind) && name && extra === undefined) await this.Send(kind, name, response, reply);
      else reply(404, { error: '見つかりません。' });
    } catch { if (response.headersSent) response.destroy(); else reply(500, { error: 'ファイルを読み取れませんでした。' }); } // 元のエラー文は、PCのファイルの場所を含むことがあるので渡さない
  }
  // 渡せるものの一覧。どれが足りないかはiPhone側で決める（保存済みの動画・音声の項目は、ZIPの downloads/catalog.json と同じ形）。
  async List() {
    const playlists = this.store.data.playlists, sizes = new Map(), locals = [], covers = [];
    for (const entry of playlists.flatMap(p => p.entries)) if (entry.type === 'local') {
      if (!sizes.has(entry.fileName)) {
        const size = await this.LocalSize(entry.fileName), cover = size > 0 && await this.songCovers?.Info(entry); sizes.set(entry.fileName, size);
        if (cover) covers.push({ fileName: entry.fileName, ...cover });
      }
      const bytes = sizes.get(entry.fileName); if (bytes > 0) locals.push({ id: entry.id, fileName: entry.fileName, bytes });
    }
    // 1件ずつファイルを確かめるため、曲が多いと時間がかかる。100曲ごとに区切り、合間に再生の操作などを受け付ける。
    const videos = playlists.flatMap(p => p.entries).filter(entry => entry.type === 'bilibili'), downloads = new Map();
    for (let i = 0; i < videos.length; i += 100) {
      const { items } = await ExportDownloads(this.offline, [{ entries: videos.slice(i, i + 100) }], { covers: false }), catalog = items.find(item => item.name === 'downloads/catalog.json');
      for (const file of catalog ? JSON.parse(catalog.data).files : []) { const known = downloads.get(file.token); downloads.set(file.token, known ? { ...known, aliases: [...new Set([...known.aliases, ...file.aliases])].slice(0, 2) } : file); }
      await new Promise(setImmediate);
    }
    return { version: 1, name: this.hostname, hosts: Hosts(this.interfaces()), locals, covers, downloads: [...downloads.values()] };
  }
  async LocalSize(fileName) { const stat = await fs.promises.lstat(path.join(this.store.media, fileName)).catch(() => null); return stat?.isFile() ? stat.size : 0; }
  LocalEntry(name) { return this.store.data.playlists.flatMap(p => p.entries).find(e => e.type === 'local' && e.fileName === name); }
  // 画像は小さいので、読み終えてから送る（送っている間に、PCで画像を替えられるように）。
  async SendCover(name, response, reply) {
    const entry = this.LocalEntry(name), bytes = entry ? await this.songCovers?.Bytes(entry) : null;
    if (!bytes) { reply(404, { error: 'ファイルが見つかりません。' }); return; }
    this.Mark(1);
    try { response.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': bytes.length, 'Cache-Control': 'no-store' }); await pipeline(Readable.from([bytes]), response); this.sent++; }
    finally { this.Mark(-1); }
  }
  async Send(kind, name, response, reply) {
    if (kind === 'cover') { await this.SendCover(name, response, reply); return; }
    let file = null, release = () => {};
    if (kind === 'saved') { const record = this.offline?.File(name); if (record) { file = record.path; release = this.offline.Pin(record) || release; } }
    else if (MEDIA_NAME.test(name) && this.LocalEntry(name) && await this.LocalSize(name)) file = path.join(this.store.media, name);
    if (!file) { reply(404, { error: 'ファイルが見つかりません。' }); return; }
    this.Mark(1); let handle;
    try {
      handle = await fs.promises.open(file, 'r'); const { size } = await handle.stat();
      response.writeHead(200, { 'Content-Type': 'application/octet-stream', 'Content-Length': size, 'Cache-Control': 'no-store' });
      await pipeline(handle.createReadStream({ autoClose: false, end: size - 1 }), response); this.sent++;
    } finally { await handle?.close().catch(() => {}); release(); this.Mark(-1); }
  }
}
module.exports = { LanShare, Hosts, IsPrivate };
