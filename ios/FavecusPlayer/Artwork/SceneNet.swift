import Accelerate
import Foundation

/// 1コマに「作品の題名ロゴ」「会社などのロゴ」「はっきり分かる人物」が写っているかを見分ける、小さな畳み込みの判別器（計算だけ。学習はしない）。
/// PC版 src/core/media/scene-net.cjs と同じ計算をする。重み（scene-net.json）は、このアプリのために自作・学習したもので、PC版と共用する。
/// 学習の方法と、もとにした画像の扱いは docs/DESIGN.md。shared/fixtures/scenes.json で、両方の結果が同じことを確かめる（SceneTests）。
/// 同時に使わない（SceneScan の専用の列の中だけで使う）。
final class SceneNet {
    static let width = 96, height = 54
    private static let leak: Float = 0.1, bands = 3
    /// 読み込めないとき（ファイルがない・壊れている）は nil。
    static let shared: SceneNet? = {
        guard let url = Bundle(for: SceneNet.self).url(forResource: "scene-net", withExtension: "json"), let data = try? Data(contentsOf: url) else { return nil }
        return SceneNet(data: data)
    }()

    struct Result: Equatable { var title: Double, brand: Double, person: Double }

    private struct Tensor: Decodable { var data: String, scale: [Float] }
    private struct RawConv: Decodable { var channels: Int, kernel: Int, stride: Int, weight: Tensor, bias: [Float] }
    private struct RawDense: Decodable { var weight: Tensor, bias: [Float] }
    private struct RawNet: Decodable { var layers: [RawConv], hidden: RawDense, output: RawDense }
    private struct RawModel: Decodable { var version: Int, width: Int, height: Int, nets: [RawNet] }

    private struct Conv { var from: Int, channels: Int, kernel: Int, stride: Int, w: Int, h: Int, outW: Int, outH: Int, weight: [Float], bias: [Float] }
    private struct Dense { var weight: [Float], bias: [Float] }
    private struct Net { var layers: [Conv], hidden: Dense, output: Dense }

    private let nets: [Net]

    init?(data: Data) {
        guard let model = try? JSONDecoder().decode(RawModel.self, from: data), model.version == 1, model.width == Self.width, model.height == Self.height, !model.nets.isEmpty else { return nil }
        let nets = model.nets.compactMap(Self.net)
        guard nets.count == model.nets.count else { return nil }
        self.nets = nets
    }

    /// 重みは8ビット整数。畳み込みは出力の種類ごと、全結合は層ごとの倍率（scale）を掛けて戻す。
    private static func weights(_ tensor: Tensor, count: Int) -> [Float]? {
        guard let raw = Data(base64Encoded: tensor.data), raw.count == count, !tensor.scale.isEmpty else { return nil }
        return raw.enumerated().map { Float(Int8(bitPattern: $0.element)) * tensor.scale[$0.offset % tensor.scale.count] }
    }

    private static func net(_ raw: RawNet) -> Net? {
        var w = width, h = height, from = 3, layers: [Conv] = []
        for layer in raw.layers {
            guard layer.stride > 0, layer.kernel > 0, layer.channels > 0, layer.bias.count == layer.channels,
                  let weight = weights(layer.weight, count: from * layer.channels * layer.kernel * layer.kernel) else { return nil }
            let outW = (w + layer.stride - 1) / layer.stride, outH = (h + layer.stride - 1) / layer.stride
            layers.append(Conv(from: from, channels: layer.channels, kernel: layer.kernel, stride: layer.stride, w: w, h: h, outW: outW, outH: outH, weight: weight, bias: layer.bias))
            w = outW; h = outH; from = layer.channels
        }
        func dense(_ raw: RawDense, inputs: Int) -> Dense? { weights(raw.weight, count: inputs * raw.bias.count).map { Dense(weight: $0, bias: raw.bias) } }
        guard let hidden = dense(raw.hidden, inputs: from * (bands + 1)), let output = dense(raw.output, inputs: hidden.bias.count), output.bias.count == 3 else { return nil }
        return Net(layers: layers, hidden: hidden, output: output)
    }

    /// 320×180 のコマ（RGBA）を、面積平均で 96×54 に縮める（端数は切り捨て。戻り値は RGB）。
    static func shrink(_ rgba: [UInt8]) -> [UInt8] {
        let frameW = SceneShots.width, frameH = SceneShots.height
        var out = [UInt8](repeating: 0, count: width * height * 3)
        rgba.withUnsafeBufferPointer { pixels in
            for y in 0..<height {
                let y0 = y * frameH / height, y1 = max(y0 + 1, (y + 1) * frameH / height)
                for x in 0..<width {
                    let x0 = x * frameW / width, x1 = max(x0 + 1, (x + 1) * frameW / width)
                    var r = 0, g = 0, b = 0
                    for sy in y0..<y1 {
                        for sx in x0..<x1 { let at = (sy * frameW + sx) * 4; r += Int(pixels[at]); g += Int(pixels[at + 1]); b += Int(pixels[at + 2]) }
                    }
                    let count = (y1 - y0) * (x1 - x0), to = (y * width + x) * 3
                    out[to] = UInt8(r / count); out[to + 1] = UInt8(g / count); out[to + 2] = UInt8(b / count)
                }
            }
        }
        return out
    }

    /// 1つ目の判別器だけで手早く見る（全場面用）。rgb：shrink の結果。
    func glance(_ rgb: [UInt8]) -> Result { let all = Self.run(nets[0], rgb); return Result(title: all[0], brand: all[1], person: all[2]) }

    /// 別々に学習した判別器すべての平均（候補の場面用。1つだけより間違いが少ない）。
    func score(_ rgb: [UInt8]) -> Result {
        var sum = [0.0, 0.0, 0.0]
        for net in nets { for (index, value) in Self.run(net, rgb).enumerated() { sum[index] += value } }
        let count = Double(nets.count)
        return Result(title: sum[0] / count, brand: sum[1] / count, person: sum[2] / count)
    }

    private static func run(_ net: Net, _ rgb: [UInt8]) -> [Double] {
        var input = rgb.map { (Float($0) - 127.5) / 64 }
        for layer in net.layers { input = convolve(input, layer) }
        // 画面を上・中・下に分けた平均と、全体の最大
        guard let last = net.layers.last else { return [0, 0, 0] }
        let channels = last.channels, top = channels * bands
        var pooled = [Float](repeating: 0, count: channels * (bands + 1)), counts = [Float](repeating: 0, count: bands)
        for j in 0..<channels { pooled[top + j] = -.infinity }
        for y in 0..<last.outH {
            let band = y * bands / last.outH
            counts[band] += Float(last.outW)
            for x in 0..<last.outW {
                for j in 0..<channels {
                    let value = input[(y * last.outW + x) * channels + j]
                    pooled[band * channels + j] += value
                    if value > pooled[top + j] { pooled[top + j] = value }
                }
            }
        }
        for band in 0..<bands where counts[band] > 0 {
            for j in 0..<channels { pooled[band * channels + j] /= counts[band] }
        }
        let hidden = apply(pooled, net.hidden).map { $0 < 0 ? $0 * leak : $0 }
        return apply(hidden, net.output).map { 1 / (1 + exp(-Double($0))) }
    }

    /// 出力の1行ずつ、入力の切れ端（kernel×kernel×from）を並べた行列に、重みの行列を掛ける。画面の外は 0。
    private static func convolve(_ input: [Float], _ layer: Conv) -> [Float] {
        let (from, channels, kernel) = (layer.from, layer.channels, layer.kernel), size = kernel * kernel * from, reach = kernel / 2
        var out = [Float](repeating: 0, count: layer.outW * layer.outH * channels), patches = [Float](repeating: 0, count: layer.outW * size)
        input.withUnsafeBufferPointer { source in
            patches.withUnsafeMutableBufferPointer { patch in
                out.withUnsafeMutableBufferPointer { target in
                    for y in 0..<layer.outH {
                        patch.update(repeating: 0)
                        for x in 0..<layer.outW {
                            let x0 = x * layer.stride - reach, first = max(0, -x0), end = min(kernel, layer.w - x0)
                            guard first < end else { continue }
                            for dy in 0..<kernel {
                                let sy = y * layer.stride + dy - reach
                                guard sy >= 0, sy < layer.h else { continue }
                                (patch.baseAddress! + x * size + (dy * kernel + first) * from).update(from: source.baseAddress! + (sy * layer.w + x0 + first) * from, count: (end - first) * from)
                            }
                        }
                        vDSP_mmul(patch.baseAddress!, 1, layer.weight, 1, target.baseAddress! + y * layer.outW * channels, 1, vDSP_Length(layer.outW), vDSP_Length(channels), vDSP_Length(size))
                    }
                    for pixel in 0..<(layer.outW * layer.outH) {
                        for j in 0..<channels {
                            let value = target[pixel * channels + j] + layer.bias[j]
                            target[pixel * channels + j] = value < 0 ? value * leak : value
                        }
                    }
                }
            }
        }
        return out
    }

    private static func apply(_ values: [Float], _ dense: Dense) -> [Float] {
        var out = [Float](repeating: 0, count: dense.bias.count)
        vDSP_mmul(values, 1, dense.weight, 1, &out, 1, 1, vDSP_Length(dense.bias.count), vDSP_Length(values.count))
        for index in out.indices { out[index] += dense.bias[index] }
        return out
    }
}
