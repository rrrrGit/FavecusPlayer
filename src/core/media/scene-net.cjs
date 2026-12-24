'use strict';
// 1コマに「作品の題名ロゴ」「会社などのロゴ」「はっきり分かる人物」が写っているかを見分ける、小さな畳み込みの判別器（計算だけ。学習はしない）。
// iPhone版の Artwork/SceneNet.swift と同じ計算をする。重み（scene-net.json）は、このアプリのために自作・学習したもので、PC版とiPhone版で共用する。
// 学習の方法と、もとにした画像の扱いは docs/DESIGN.md。shared/fixtures/cases.json の sceneNet で、両方の結果が同じことを確かめる。
const fs = require('node:fs');
const path = require('node:path');
const { FRAME_W, FRAME_H } = require('./scene-shots.cjs');

const NET_W = 96, NET_H = 54, LEAK = 0.1, BANDS = 3;

// 320×180 のコマを、面積平均で 96×54 に縮める（端数は切り捨て）。
function ShrinkForNet(rgb) {
  const out = new Uint8Array(NET_W * NET_H * 3);
  for (let y = 0; y < NET_H; y++) for (let x = 0; x < NET_W; x++) {
    const y0 = Math.floor(y * FRAME_H / NET_H), y1 = Math.max(y0 + 1, Math.floor((y + 1) * FRAME_H / NET_H)), x0 = Math.floor(x * FRAME_W / NET_W), x1 = Math.max(x0 + 1, Math.floor((x + 1) * FRAME_W / NET_W));
    let r = 0, g = 0, b = 0;
    for (let sy = y0; sy < y1; sy++) for (let at = (sy * FRAME_W + x0) * 3, end = (sy * FRAME_W + x1) * 3; at < end; at += 3) { r += rgb[at]; g += rgb[at + 1]; b += rgb[at + 2]; }
    const count = (y1 - y0) * (x1 - x0), to = (y * NET_W + x) * 3;
    out[to] = Math.floor(r / count); out[to + 1] = Math.floor(g / count); out[to + 2] = Math.floor(b / count);
  }
  return out;
}

// 重みは8ビット整数。畳み込みは出力の種類ごと、全結合は層ごとの倍率（scale）を掛けて戻す。
function Weights(tensor) {
  const raw = Buffer.from(tensor.data, 'base64'), out = new Float32Array(raw.length), { scale } = tensor;
  for (let i = 0; i < raw.length; i++) out[i] = raw.readInt8(i) * scale[i % scale.length];
  return out;
}
class Net {
  constructor(model) {
    let w = NET_W, h = NET_H, from = 3;
    this.layers = model.layers.map(({ channels, kernel, stride, weight, bias }) => {
      const layer = { from, channels, kernel, stride, w, h, outW: Math.ceil(w / stride), outH: Math.ceil(h / stride), weight: Weights(weight), bias: Float32Array.from(bias) };
      if (layer.weight.length !== from * channels * kernel * kernel || layer.bias.length !== channels) throw new Error('場面を見分けるデータが壊れています。');
      layer.out = new Float32Array(layer.outW * layer.outH * channels); w = layer.outW; h = layer.outH; from = channels; return layer;
    });
    const Dense = ({ weight, bias }, inputs) => { const layer = { weight: Weights(weight), bias: Float32Array.from(bias) }; if (layer.weight.length !== inputs * layer.bias.length) throw new Error('場面を見分けるデータが壊れています。'); return layer; };
    this.hidden = Dense(model.hidden, from * (BANDS + 1)); this.output = Dense(model.output, this.hidden.bias.length);
    if (this.output.bias.length !== 3) throw new Error('場面を見分けるデータが壊れています。');
    this.input = new Float32Array(NET_W * NET_H * 3);
  }
  // 戻り値：[題名, 会社, 人物]（それぞれ 0〜1）
  Score(rgb) {
    let input = this.input;
    for (let i = 0; i < input.length; i++) input[i] = (rgb[i] - 127.5) / 64;
    for (const { from, channels, kernel, stride, w, h, outW, outH, weight, bias, out } of this.layers) {
      const reach = kernel >> 1, sum = new Float32Array(channels);
      for (let y = 0; y < outH; y++) for (let x = 0; x < outW; x++) {
        sum.set(bias);
        for (let dy = 0; dy < kernel; dy++) {
          const sy = y * stride + dy - reach; if (sy < 0 || sy >= h) continue;
          // 画面の外は数えない。横に続く入力（from × 画素の数）を、4つずつまとめて足す。
          const x0 = x * stride - reach, first = Math.max(0, -x0), last = Math.min(kernel, w - x0), count = (last - first) * from;
          let at = (sy * w + x0 + first) * from, q = (dy * kernel + first) * from * channels, i = 0;
          for (; i + 3 < count; i += 4, at += 4, q += channels * 4) {
            const a = input[at], b = input[at + 1], c = input[at + 2], d = input[at + 3], qb = q + channels, qc = qb + channels, qd = qc + channels;
            for (let j = 0; j < channels; j++) sum[j] += a * weight[q + j] + b * weight[qb + j] + c * weight[qc + j] + d * weight[qd + j];
          }
          for (; i < count; i++, at++, q += channels) { const a = input[at]; for (let j = 0; j < channels; j++) sum[j] += a * weight[q + j]; }
        }
        const to = (y * outW + x) * channels;
        for (let j = 0; j < channels; j++) out[to + j] = sum[j] < 0 ? sum[j] * LEAK : sum[j];
      }
      input = out;
    }
    // 画面を上・中・下に分けた平均と、全体の最大
    const { outW, outH, channels } = this.layers[this.layers.length - 1], pooled = new Float32Array(channels * (BANDS + 1)), counts = new Array(BANDS).fill(0), top = channels * BANDS;
    pooled.fill(-Infinity, top);
    for (let y = 0; y < outH; y++) {
      const band = Math.floor(y * BANDS / outH); counts[band] += outW;
      for (let x = 0; x < outW; x++) for (let j = 0; j < channels; j++) { const value = input[(y * outW + x) * channels + j]; pooled[band * channels + j] += value; if (value > pooled[top + j]) pooled[top + j] = value; }
    }
    for (let band = 0; band < BANDS; band++) for (let j = 0; j < channels; j++) pooled[band * channels + j] /= counts[band];
    const Apply = (values, { weight, bias }) => { const out = Float32Array.from(bias), size = out.length; for (let i = 0; i < values.length; i++) for (let j = 0; j < size; j++) out[j] += values[i] * weight[i * size + j]; return out; };
    const hidden = Apply(pooled, this.hidden).map(value => value < 0 ? value * LEAK : value);
    return [...Apply(hidden, this.output)].map(value => 1 / (1 + Math.exp(-value)));
  }
}
// 別々に学習した判別器の集まり。Glance は1つ目だけで手早く見る（全場面用）。Score は全部の平均（候補の場面用。1つだけより間違いが少ない）。
// rgb：ShrinkForNet の結果。戻り値：それぞれ 0〜1。
class SceneNet {
  constructor(model) {
    if (model?.version !== 1 || model.width !== NET_W || model.height !== NET_H || !model.nets?.length) throw new Error('場面を見分けるデータの形式が違います。');
    this.nets = model.nets.map(net => new Net(net));
  }
  Glance(rgb) { const [title, brand, person] = this.nets[0].Score(rgb); return { title, brand, person }; }
  Score(rgb) {
    const sum = [0, 0, 0];
    for (const net of this.nets) net.Score(rgb).forEach((value, i) => { sum[i] += value; });
    const [title, brand, person] = sum.map(value => value / this.nets.length); return { title, brand, person };
  }
}
let shared = null;
const LoadSceneNet = () => shared ||= new SceneNet(JSON.parse(fs.readFileSync(path.join(__dirname, 'scene-net.json'), 'utf8')));
module.exports = { NET_W, NET_H, ShrinkForNet, SceneNet, LoadSceneNet };
