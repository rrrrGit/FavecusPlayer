'use strict';
// 実写の人物の顔を、Windowsに入っている顔検出（Windows.Media.FaceAnalysis）で探す。追加のファイルや通信は使わない。
// PowerShellの補助プロセスを1つだけ起動し、画像を順に渡す。使えない環境（Windows以外・制限された環境・異常終了・応答なし）では null を返し、呼び出し側は顔なしとして続ける。
const path = require('node:path');
const { spawn } = require('node:child_process');

const START_TIMEOUT_MS = 20000, DETECT_TIMEOUT_MS = 10000, MAX_LINE = 64 * 1024;

class WindowsFaces {
  constructor({ platform = process.platform, spawnProcess = spawn, startTimeout = START_TIMEOUT_MS, detectTimeout = DETECT_TIMEOUT_MS } = {}) {
    Object.assign(this, { platform, spawnProcess, startTimeout, detectTimeout });
    this.unavailable = platform !== 'win32'; this.child = null; this.waiting = null; this.tail = Promise.resolve();
  }
  Start() {
    if (this.child) return this.ready;
    const program = path.join(process.env.SystemRoot || 'C:\\Windows', 'System32', 'WindowsPowerShell', 'v1.0', 'powershell.exe');
    let child;
    try { child = this.spawnProcess(program, ['-NoLogo', '-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', path.join(__dirname, 'windows-face.ps1')], { windowsHide: true, stdio: ['pipe', 'pipe', 'ignore'] }); }
    catch { this.unavailable = true; return Promise.resolve(false); }
    this.child = child; let text = '';
    const lost = () => { if (this.child !== child) return; this.child = null; this.unavailable = true; this.Settle(null); };
    child.once('error', lost); child.once('close', lost); child.stdin.on('error', () => {});
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', chunk => {
      if (this.child !== child) return;
      text += chunk;
      if (text.length > MAX_LINE) { this.Fail(); return; }
      for (let end = text.indexOf('\n'); end >= 0; end = text.indexOf('\n')) { const line = text.slice(0, end).trim(); text = text.slice(end + 1); this.Settle(line); }
    });
    this.ready = this.Wait(this.startTimeout).then(line => line === 'ready' || (this.Fail(), false));
    return this.ready;
  }
  Wait(limit) {
    return new Promise(resolve => { this.waiting = { resolve, timer: setTimeout(() => this.Fail(), limit) }; });
  }
  Settle(value) { const waiting = this.waiting; if (!waiting) return; this.waiting = null; clearTimeout(waiting.timer); waiting.resolve(value); }
  // 応答がない・応答が正しくないときは、この起動中はもう使わない。
  Fail() { const child = this.child; this.child = null; this.unavailable = true; try { child?.kill(); } catch {} this.Settle(null); }
  // gray：幅×高さの明るさ（1画素1バイト）。戻り値：[{ x, y, w, h }]（画像に対する割合）。使えなければ null。
  Detect(gray, width, height) {
    const run = this.tail.then(async () => {
      if (this.unavailable || !await this.Start() || !this.child) return null;
      const header = Buffer.alloc(8); header.writeInt32LE(width, 0); header.writeInt32LE(height, 4);
      const answer = this.Wait(this.detectTimeout);
      this.child.stdin.write(header); this.child.stdin.write(gray);
      const line = await answer;
      if (line === null) return null;
      const boxes = line === 'faces' ? [] : line.startsWith('faces ') ? line.slice(6).split(' ').map(box => box.split(',').map(Number)) : null;
      if (!boxes || boxes.some(box => box.length !== 4 || !box.every(Number.isFinite))) { this.Fail(); return null; }
      return boxes.map(([x, y, w, h]) => ({ x: x / width, y: y / height, w: w / width, h: h / height }));
    });
    this.tail = run.catch(() => null);
    return run;
  }
  Close() { const child = this.child; this.child = null; this.unavailable = true; this.Settle(null); if (child) { try { child.stdin.end(); } catch {} try { child.kill(); } catch {} } }
}
module.exports = { WindowsFaces };
