import CoreGraphics
import Foundation

/// PC版（src/core/media/anime-face.cjs）と同一の lbpcascade_animeface.json（MIT）および同一アルゴリズムで
/// アニメ顔検出・中央1:1ジャケット保護・顔スコア／焦点計算を行う純Swift実装。
enum AnimeFaceDetector {
    struct Face: Equatable, Sendable {
        var x: Double
        var y: Double
        var width: Double
        var height: Double
        var cx: Double
        var cy: Double
        var neighbors: Int
        var areaRatio: Double
        var faceStd: Double
        var faceEdge: Double
        var clarity: Double
    }

    private struct Stage: Sendable {
        let threshold: Float
        let count: Int
        let fIdx: [Int]
        let l0: [Float]
        let l1: [Float]
        let subs: [Int32]
    }

    private struct Cascade: Sendable {
        let width: Int
        let height: Int
        let fx: [Int]
        let fy: [Int]
        let fw: [Int]
        let fh: [Int]
        let stages: [Stage]
    }

    private struct RawCascadeJSON: Decodable {
        let w: Int
        let h: Int
        let f: [Int]
        let s: [RawStageJSON]
    }

    private struct RawStageJSON: Decodable {
        let threshold: Float
        let values: [Double]

        init(from decoder: Decoder) throws {
            var container = try decoder.unkeyedContainer()
            threshold = try container.decode(Float.self)
            values = try container.decode([Double].self)
        }
    }

    private static let cachedCascade: Cascade? = loadCascade()

    static var isAvailable: Bool { cachedCascade != nil }

    private static func loadCascade() -> Cascade? {
        let bundles = [Bundle.main] + Bundle.allBundles
        let url = bundles.compactMap { $0.url(forResource: "lbpcascade_animeface", withExtension: "json") }.first
        guard let url, let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode(RawCascadeJSON.self, from: data) else {
            return nil
        }
        let featCount = raw.f.count / 4
        guard raw.w > 0, raw.h > 0, featCount > 0, !raw.s.isEmpty else { return nil }
        var fx = [Int](repeating: 0, count: featCount)
        var fy = [Int](repeating: 0, count: featCount)
        var fw = [Int](repeating: 0, count: featCount)
        var fh = [Int](repeating: 0, count: featCount)
        for i in 0..<featCount {
            fx[i] = raw.f[i * 4]
            fy[i] = raw.f[i * 4 + 1]
            fw[i] = raw.f[i * 4 + 2]
            fh[i] = raw.f[i * 4 + 3]
        }
        let stages: [Stage] = raw.s.map { rs in
            let count = rs.values.count / 11
            var fIdx = [Int](repeating: 0, count: count)
            var l0 = [Float](repeating: 0, count: count)
            var l1 = [Float](repeating: 0, count: count)
            var subs = [Int32](repeating: 0, count: count * 8)
            for i in 0..<count {
                let b = i * 11
                fIdx[i] = Int(rs.values[b])
                l0[i] = Float(rs.values[b + 1])
                l1[i] = Float(rs.values[b + 2])
                for k in 0..<8 {
                    subs[i * 8 + k] = Int32(truncatingIfNeeded: Int64(rs.values[b + 3 + k]))
                }
            }
            return Stage(threshold: rs.threshold, count: count, fIdx: fIdx, l0: l0, l1: l1, subs: subs)
        }
        return Cascade(width: raw.w, height: raw.h, fx: fx, fy: fy, fw: fw, fh: fh, stages: stages)
    }

    /// CGImage を長辺 maxSide 以下に縮小し RGBA 配列を返す（R, G, B, A の順）。
    static func renderRGBA(cgImage: CGImage, maxSide: Int = 320) -> (rgba: [UInt8], width: Int, height: Int)? {
        let longest = max(cgImage.width, cgImage.height)
        guard longest > 0 else { return nil }
        let scale = min(Double(maxSide) / Double(longest), 1.0)
        let width = max(4, Int((Double(cgImage.width) * scale).rounded()))
        let height = max(4, Int((Double(cgImage.height) * scale).rounded()))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let ok = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? (rgba, width, height) : nil
    }

    /// RGBA バッファからアニメ顔を検出し、鮮明度計測＋誤検出フィルタ後の顔配列を返す。
    static func detectFaces(rgba: [UInt8], width: Int, height: Int, scaleFactor: Double = 1.1, minNeighbors: Int = 3, minSize: Int = 20) -> [Face] {
        guard let cascade = cachedCascade,
              width >= cascade.width, height >= cascade.height,
              rgba.count >= width * height * 4 else { return [] }

        let baseGray = equalizeHist(rgbaToGray(rgba, width: width, height: height))
        let winW = cascade.width
        let winH = cascade.height
        let featCount = cascade.fx.count
        var p = [Int](repeating: 0, count: featCount * 16)

        struct RawRect { var x: Double; var y: Double; var w: Double; var h: Double }
        var rawDetections: [RawRect] = []

        var scale = 1.0
        while true {
            let sw = Int((Double(width) / scale).rounded())
            let sh = Int((Double(height) / scale).rounded())
            if sw < winW || sh < winH { break }
            if Double(winW) * scale >= Double(minSize) {
                let gray = (sw == width && sh == height)
                    ? baseGray
                    : resizeGrayBilinear(baseGray, sw: width, sh: height, dw: sw, dh: sh)
                let sat = buildIntegral(gray, width: sw, height: sh)
                let stride = sw + 1

                for i in 0..<featCount {
                    let x = cascade.fx[i], y = cascade.fy[i], rw = cascade.fw[i], rh = cascade.fh[i]
                    let o = i * 16
                    let y0 = y * stride, y1 = (y + rh) * stride, y2 = (y + rh * 2) * stride, y3 = (y + rh * 3) * stride
                    let x0 = x, x1 = x + rw, x2 = x + rw * 2, x3 = x + rw * 3
                    p[o] = y0 + x0; p[o + 1] = y0 + x1; p[o + 2] = y0 + x2; p[o + 3] = y0 + x3
                    p[o + 4] = y1 + x0; p[o + 5] = y1 + x1; p[o + 6] = y1 + x2; p[o + 7] = y1 + x3
                    p[o + 8] = y2 + x0; p[o + 9] = y2 + x1; p[o + 10] = y2 + x2; p[o + 11] = y2 + x3
                    p[o + 12] = y3 + x0; p[o + 13] = y3 + x1; p[o + 14] = y3 + x2; p[o + 15] = y3 + x3
                }

                let maxX = sw - winW
                let maxY = sh - winH
                let step = scale > 2.0 ? 1 : 2
                let realScaleX = Double(width) / Double(sw)
                let realScaleY = Double(height) / Double(sh)

                sat.withUnsafeBufferPointer { satBuf in
                    p.withUnsafeBufferPointer { pBuf in
                        var y = 0
                        while y <= maxY {
                            let rowOfs = y * stride
                            var x = 0
                            while x <= maxX {
                                let ofs = rowOfs + x
                                var passed = true
                                for st in cascade.stages {
                                    var sum: Float = 0
                                    for j in 0..<st.count {
                                        let o = st.fIdx[j] * 16
                                        let s0 = satBuf[ofs + pBuf[o]], s1 = satBuf[ofs + pBuf[o + 1]], s2 = satBuf[ofs + pBuf[o + 2]], s3 = satBuf[ofs + pBuf[o + 3]]
                                        let s4 = satBuf[ofs + pBuf[o + 4]], s5 = satBuf[ofs + pBuf[o + 5]], s6 = satBuf[ofs + pBuf[o + 6]], s7 = satBuf[ofs + pBuf[o + 7]]
                                        let s8 = satBuf[ofs + pBuf[o + 8]], s9 = satBuf[ofs + pBuf[o + 9]], s10 = satBuf[ofs + pBuf[o + 10]], s11 = satBuf[ofs + pBuf[o + 11]]
                                        let s12 = satBuf[ofs + pBuf[o + 12]], s13 = satBuf[ofs + pBuf[o + 13]], s14 = satBuf[ofs + pBuf[o + 14]], s15 = satBuf[ofs + pBuf[o + 15]]
                                        let cval = s5 - s6 - s9 + s10
                                        let code =
                                            ((s0 - s1 - s4 + s5 >= cval) ? 128 : 0) |
                                            ((s1 - s2 - s5 + s6 >= cval) ? 64 : 0) |
                                            ((s2 - s3 - s6 + s7 >= cval) ? 32 : 0) |
                                            ((s6 - s7 - s10 + s11 >= cval) ? 16 : 0) |
                                            ((s10 - s11 - s14 + s15 >= cval) ? 8 : 0) |
                                            ((s9 - s10 - s13 + s14 >= cval) ? 4 : 0) |
                                            ((s8 - s9 - s12 + s13 >= cval) ? 2 : 0) |
                                            ((s4 - s5 - s8 + s9 >= cval) ? 1 : 0)
                                        let mask: Int32 = Int32(1) &<< (code & 31)
                                        sum += (st.subs[j * 8 + (code >> 5)] & mask) != 0 ? st.l0[j] : st.l1[j]
                                    }
                                    if sum < st.threshold {
                                        passed = false
                                        break
                                    }
                                }
                                if passed {
                                    rawDetections.append(RawRect(
                                        x: Double(x) * realScaleX,
                                        y: Double(y) * realScaleY,
                                        w: Double(winW) * realScaleX,
                                        h: Double(winH) * realScaleY
                                    ))
                                }
                                x += step
                            }
                            y += step
                        }
                    }
                }
            }
            scale *= scaleFactor
        }

        let grouped = groupRectangles(rawDetections.map { ($0.x, $0.y, $0.w, $0.h) }, minNeighbors: minNeighbors)
        let dw = Double(width), dh = Double(height)
        let areaDenom = dw * dh
        return filterAndEnrichFaces(
            grouped.map { r in
                (x: r.x / dw, y: r.y / dh, w: r.w / dw, h: r.h / dh,
                 cx: (r.x + r.w * 0.5) / dw, cy: (r.y + r.h * 0.5) / dh,
                 neighbors: r.neighbors, areaRatio: (r.w * r.h) / areaDenom)
            },
            rgba: rgba, width: width, height: height
        )
    }

    static func detectFaces(in cgImage: CGImage) -> [Face] {
        guard let rendered = renderRGBA(cgImage: cgImage, maxSide: 320) else { return [] }
        return detectFaces(rgba: rendered.rgba, width: rendered.width, height: rendered.height)
    }

    /// 16:9 横長画像の中央 1:1 ジャケット＋左右ぼかし／単色帯（ピラーボックス）構図を判定する。
    static func detectCenterPillarbox(rgba: [UInt8], width: Int, height: Int) -> Bool {
        guard Double(width) > Double(height) * 1.15, height >= 24, rgba.count >= width * height * 4 else { return false }
        let count = width * height
        var luma = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let o = i * 4
            luma[i] = 0.299 * Double(rgba[o]) + 0.587 * Double(rgba[o + 1]) + 0.114 * Double(rgba[o + 2])
        }
        let side = height
        let xL = Int((Double(width - side) / 2.0).rounded())
        let xR = xL + side
        let y0 = Int(floor(Double(height) * 0.12))
        let y1 = Int(floor(Double(height) * 0.88))
        func colGrad(_ x: Int) -> Double {
            var s = 0.0, c = 0
            for y in y0..<y1 {
                s += abs(luma[y * width + x] - luma[y * width + x - 1])
                c += 1
            }
            return c > 0 ? s / Double(c) : 0
        }
        let tol = max(2, Int((Double(width) * 0.015).rounded()))
        var bestL = 0.0, bestR = 0.0
        for d in -tol...tol {
            if xL + d >= 2 && xL + d < width - 2 { bestL = max(bestL, colGrad(xL + d)) }
            if xR + d >= 2 && xR + d < width - 2 { bestR = max(bestR, colGrad(xR + d)) }
        }
        var bgGrad = 0.0, bgCnt = 0
        if width > 4 {
            for x in 2..<(width - 2) {
                if abs(x - xL) <= tol + 1 || abs(x - xR) <= tol + 1 { continue }
                bgGrad += colGrad(x)
                bgCnt += 1
            }
        }
        let avgColGrad = bgCnt > 0 ? bgGrad / Double(bgCnt) : 1.0
        let seamRatioL = bestL / max(1.0, avgColGrad)
        let seamRatioR = bestR / max(1.0, avgColGrad)

        let sy0 = Int(floor(Double(height) * 0.10)), sy1 = Int(floor(Double(height) * 0.90))
        var lSharp = 0.0, cSharp = 0.0, rSharp = 0.0
        var lc = 0, cc = 0, rc = 0
        for y in sy0..<sy1 {
            for x in 2..<(width - 2) {
                let g = abs(luma[y * width + x + 1] - luma[y * width + x]) + abs(luma[(y + 1) * width + x] - luma[y * width + x])
                if x < xL - tol - 1 { lSharp += g; lc += 1 }
                else if x >= xL + tol + 2 && x < xR - tol - 2 { cSharp += g; cc += 1 }
                else if x >= xR + tol + 1 { rSharp += g; rc += 1 }
            }
        }
        let sideRatioL = (lc > 0 && cc > 0) ? (lSharp / Double(lc)) / max(0.5, cSharp / Double(cc)) : 1.0
        let sideRatioR = (rc > 0 && cc > 0) ? (rSharp / Double(rc)) / max(0.5, cSharp / Double(cc)) : 1.0
        let hasSeams = seamRatioL >= 1.8 && seamRatioR >= 1.8
        let blurredSides = sideRatioL < 0.62 && sideRatioR < 0.62
        return (hasSeams && sideRatioL < 0.85 && sideRatioR < 0.85) || blurredSides
    }

    static func faceBonus(for faces: [Face]) -> Double {
        guard !faces.isEmpty else { return 0 }
        var best = 0.0
        for f in faces {
            let sizeBonus: Double = f.width <= 0.34
                ? min(16.0, max(0.0, (f.width - 0.04) * 54.0))
                : max(9.0, 16.0 - (f.width - 0.34) * 80.0)
            let confBonus = min(15.0, log2(Double(max(1, f.neighbors))) * 2.5)
            // 1:1切り抜きは中央固定のため、中央枠（x:0.22〜0.78）に収まる顔を優遇し端で見切れる顔を減点する。
            let dx = abs(f.cx - 0.5)
            let centerWeight: Double = dx <= 0.24 ? 1.10 : (dx <= 0.32 ? 1.0 : 0.70)
            var total = (35.0 + sizeBonus + confBonus) * f.clarity * centerWeight
            if f.neighbors >= 20 && dx <= 0.30 { total = max(54.0, total) }
            if total > best { best = total }
        }
        return best
    }

    static func faceFocus(for faces: [Face], imgWidth: Int, imgHeight: Int) -> ArtworkFocus? {
        guard !faces.isEmpty, imgWidth > 0, imgHeight > 0 else { return nil }
        let side = Double(min(imgWidth, imgHeight))
        let cropRatioX = side / Double(imgWidth)
        let cropRatioY = side / Double(imgHeight)

        var minX = 1.0, maxX = 0.0, minY = 1.0, maxY = 0.0
        var sumW = 0.0, sumCx = 0.0, sumCy = 0.0
        var primary = faces[0], primaryScore = -1.0

        for f in faces {
            if f.x < minX { minX = f.x }
            if f.x + f.width > maxX { maxX = f.x + f.width }
            if f.y < minY { minY = f.y }
            if f.y + f.height > maxY { maxY = f.y + f.height }
            let weight = sqrt(max(0.001, f.areaRatio)) * (1.0 + min(4.0, log2(Double(f.neighbors + 1)))) * f.clarity
            let score = weight * (1.0 - abs(f.cx - 0.5) * 0.4)
            sumW += weight
            sumCx += f.cx * weight
            sumCy += min(0.85, f.cy + f.height * 0.15) * weight
            if score > primaryScore { primaryScore = score; primary = f }
        }

        var fx: Double
        var fy: Double
        if maxX - minX <= cropRatioX * 0.94 && maxY - minY <= cropRatioY * 0.94 && sumW > 0 {
            fx = sumCx / sumW
            fy = sumCy / sumW
        } else {
            fx = primary.cx
            fy = min(0.85, primary.cy + primary.height * 0.15)
        }
        if abs(fx - 0.5) < 0.05 { fx = 0.5 }
        if abs(fy - 0.5) < 0.05 { fy = 0.5 }
        return ArtworkFocus(x: min(0.95, max(0.05, fx)), y: min(0.95, max(0.05, fy)))
    }

    // MARK: 内部処理

    private static func rgbaToGray(_ rgba: [UInt8], width: Int, height: Int) -> [UInt8] {
        let n = width * height
        var gray = [UInt8](repeating: 0, count: n)
        for i in 0..<n {
            let o = i * 4
            let r = Int(rgba[o]), g = Int(rgba[o + 1]), b = Int(rgba[o + 2])
            gray[i] = UInt8((b * 29 + g * 150 + r * 77 + 128) >> 8)
        }
        return gray
    }

    private static func equalizeHist(_ gray: [UInt8]) -> [UInt8] {
        let n = gray.count
        guard n > 0 else { return gray }
        var hist = [Int](repeating: 0, count: 256)
        for v in gray { hist[Int(v)] += 1 }
        var first = 0
        while first < 256 && hist[first] == 0 { first += 1 }
        let total = n - (first < 256 ? hist[first] : 0)
        guard total > 0 else { return gray }
        var lut = [UInt8](repeating: 0, count: 256)
        let scale = 255.0 / Double(total)
        var sum = 0
        if first + 1 < 256 {
            for i in (first + 1)..<256 {
                sum += hist[i]
                lut[i] = UInt8(min(255, Int((Double(sum) * scale).rounded())))
            }
        }
        var out = [UInt8](repeating: 0, count: n)
        for i in 0..<n { out[i] = lut[Int(gray[i])] }
        return out
    }

    private static func resizeGrayBilinear(_ src: [UInt8], sw: Int, sh: Int, dw: Int, dh: Int) -> [UInt8] {
        var dst = [UInt8](repeating: 0, count: dw * dh)
        let xRatio = Double(sw) / Double(dw)
        let yRatio = Double(sh) / Double(dh)
        var x0s = [Int](repeating: 0, count: dw)
        var x1s = [Int](repeating: 0, count: dw)
        var fxs = [Double](repeating: 0, count: dw)
        var wx0s = [Double](repeating: 0, count: dw)
        for x in 0..<dw {
            let sx = (Double(x) + 0.5) * xRatio - 0.5
            let x0 = max(0, min(sw - 1, Int(floor(sx))))
            let fx = max(0.0, sx - Double(x0))
            x0s[x] = x0
            x1s[x] = min(sw - 1, x0 + 1)
            fxs[x] = fx
            wx0s[x] = 1.0 - fx
        }
        for y in 0..<dh {
            let sy = (Double(y) + 0.5) * yRatio - 0.5
            let y0 = max(0, min(sh - 1, Int(floor(sy))))
            let y1 = min(sh - 1, y0 + 1)
            let fy = max(0.0, sy - Double(y0))
            let wy0 = 1.0 - fy
            let row0 = y0 * sw, row1 = y1 * sw, dRow = y * dw
            for x in 0..<dw {
                let x0 = x0s[x], x1 = x1s[x], fx = fxs[x], wx0 = wx0s[x]
                let v0 = Double(src[row0 + x0]) * wx0 + Double(src[row0 + x1]) * fx
                let v1 = Double(src[row1 + x0]) * wx0 + Double(src[row1 + x1]) * fx
                dst[dRow + x] = UInt8(min(255, max(0, Int((v0 * wy0 + v1 * fy).rounded()))))
            }
        }
        return dst
    }

    private static func buildIntegral(_ gray: [UInt8], width: Int, height: Int) -> [Int32] {
        let stride = width + 1
        var sat = [Int32](repeating: 0, count: (width + 1) * (height + 1))
        for y in 0..<height {
            var rowSum: Int32 = 0
            let gRow = y * width
            let pRow = y * stride
            let cRow = (y + 1) * stride
            for x in 0..<width {
                rowSum += Int32(gray[gRow + x])
                sat[cRow + x + 1] = sat[pRow + x + 1] + rowSum
            }
        }
        return sat
    }

    private static func groupRectangles(_ rects: [(x: Double, y: Double, w: Double, h: Double)], minNeighbors: Int, eps: Double = 0.25) -> [(x: Double, y: Double, w: Double, h: Double, neighbors: Int)] {
        let n = rects.count
        guard n > 0 else { return [] }
        var parent = Array(0..<n)
        func find(_ a: Int) -> Int {
            var cur = a
            while parent[cur] != cur { parent[cur] = parent[parent[cur]]; cur = parent[cur] }
            return cur
        }
        for i in 0..<n {
            let r1 = rects[i]
            for j in (i + 1)..<n {
                let r2 = rects[j]
                let delta = eps * (min(r1.w, r2.w) + min(r1.h, r2.h)) * 0.5
                if abs(r1.x - r2.x) <= delta && abs(r1.y - r2.y) <= delta &&
                    abs(r1.x + r1.w - (r2.x + r2.w)) <= delta && abs(r1.y + r1.h - (r2.y + r2.h)) <= delta {
                    let ra = find(i), rb = find(j)
                    if ra != rb { parent[rb] = ra }
                }
            }
        }
        var clusters: [Int: (x: Double, y: Double, w: Double, h: Double, count: Int)] = [:]
        for i in 0..<n {
            let root = find(i)
            var c = clusters[root] ?? (0, 0, 0, 0, 0)
            c.x += rects[i].x; c.y += rects[i].y; c.w += rects[i].w; c.h += rects[i].h; c.count += 1
            clusters[root] = c
        }
        var merged: [(x: Double, y: Double, w: Double, h: Double, neighbors: Int)] = []
        for c in clusters.values where c.count >= minNeighbors {
            let d = Double(c.count)
            merged.append((c.x / d, c.y / d, c.w / d, c.h / d, c.count))
        }
        var kept: [(x: Double, y: Double, w: Double, h: Double, neighbors: Int)] = []
        for i in 0..<merged.count {
            let r1 = merged[i]
            var inside = false
            for j in 0..<merged.count where i != j {
                let r2 = merged[j]
                let dx = r2.w * 0.15, dy = r2.h * 0.15
                if r1.x >= r2.x - dx && r1.y >= r2.y - dy &&
                    r1.x + r1.w <= r2.x + r2.w + dx && r1.y + r1.h <= r2.y + r2.h + dy &&
                    (r2.neighbors > max(3, r1.neighbors) || r1.neighbors < 3) {
                    inside = true
                    break
                }
            }
            if !inside { kept.append(r1) }
        }
        return kept.sorted { Double($0.neighbors) * sqrt($0.w * $0.h) > Double($1.neighbors) * sqrt($1.w * $1.h) }
    }

    private static func filterAndEnrichFaces(
        _ faces: [(x: Double, y: Double, w: Double, h: Double, cx: Double, cy: Double, neighbors: Int, areaRatio: Double)],
        rgba: [UInt8], width: Int, height: Int
    ) -> [Face] {
        guard !faces.isEmpty else { return [] }
        var kept: [Face] = []
        for f in faces {
            let x0 = max(1, Int(floor(f.x * Double(width))))
            let x1 = min(width - 2, Int(ceil((f.x + f.w) * Double(width))))
            let y0 = max(1, Int(floor(f.y * Double(height))))
            let y1 = min(height - 2, Int(ceil((f.y + f.h) * Double(height))))
            guard x0 <= x1, y0 <= y1 else { continue }
            var sum = 0.0, sum2 = 0.0, edge = 0.0, count = 0
            for y in y0...y1 {
                for x in x0...x1 {
                    let o = (y * width + x) * 4
                    let l = 0.299 * Double(rgba[o]) + 0.587 * Double(rgba[o + 1]) + 0.114 * Double(rgba[o + 2])
                    let ol = o - 4, or_ = o + 4, ot = o - width * 4, ob = o + width * 4
                    let ll = 0.299 * Double(rgba[ol]) + 0.587 * Double(rgba[ol + 1]) + 0.114 * Double(rgba[ol + 2])
                    let lr = 0.299 * Double(rgba[or_]) + 0.587 * Double(rgba[or_ + 1]) + 0.114 * Double(rgba[or_ + 2])
                    let lt = 0.299 * Double(rgba[ot]) + 0.587 * Double(rgba[ot + 1]) + 0.114 * Double(rgba[ot + 2])
                    let lb = 0.299 * Double(rgba[ob]) + 0.587 * Double(rgba[ob + 1]) + 0.114 * Double(rgba[ob + 2])
                    sum += l; sum2 += l * l
                    edge += (abs(lr - ll) + abs(lb - lt)) * 0.5
                    count += 1
                }
            }
            let dCount = Double(max(1, count))
            let mean = sum / dCount
            let faceStd = max(0.0, sum2 / dCount - mean * mean).squareRoot()
            let faceEdge = edge / dCount
            if f.w < 0.09 && f.neighbors < 4 { continue }
            if f.neighbors <= 5 && faceEdge < 19.5 { continue }
            if f.neighbors <= 4 && (f.y + f.h) > 0.91 { continue }
            if faceEdge < 12.0 || faceStd < 16.0 { continue }
            let edgeScore = min(1.15, faceEdge / 26.0)
            let stdScore = min(1.10, faceStd / 48.0)
            var clarity = max(0.35, edgeScore * 0.65 + stdScore * 0.35)
            if f.neighbors >= 15 { clarity = max(0.92, clarity) }
            kept.append(Face(
                x: f.x, y: f.y, width: f.w, height: f.h,
                cx: f.cx, cy: f.cy, neighbors: f.neighbors, areaRatio: f.areaRatio,
                faceStd: faceStd, faceEdge: faceEdge, clarity: clarity
            ))
        }
        return kept
    }
}
