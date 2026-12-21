import AVFoundation
import Foundation
import ImageIO
import UIKit
import Vision

// 動画フレーム2段階探索・画像品質/LBP顔/注目点スマートクロップ解析・表紙取得。
// 本体（ArtworkStore.swift）から分けたもの（動作は同じ）。
extension ArtworkStore {
    /// 2段階探索の候補秒数（PC版 CandidateStages と同じ規則：基本6候補→顔0件時のみ追加6候補・最大12候補）。
    nonisolated static func candidateStages(duration: Double) -> (stage1: [Double], stage2: [Double]) {
        guard duration.isFinite, duration > 0 else {
            return ([10, 25, 45, 70, 100, 140], [18, 35, 58, 85, 120, 165])
        }
        if duration < 2 { return ([0], []) }
        let maxSecond = max(1, floor(duration) - 1)
        var seen: Set<Double> = []
        func pick(_ ratios: [Double]) -> [Double] {
            var out: [Double] = []
            for ratio in ratios {
                let value = max(1, min(maxSecond, floor(duration * ratio)))
                if seen.insert(value).inserted { out.append(value) }
            }
            return out
        }
        return (pick([0.15, 0.28, 0.41, 0.54, 0.67, 0.80]), pick([0.21, 0.34, 0.47, 0.60, 0.73, 0.86]))
    }

    /// 複数時点の候補秒数（後方互換：第1段階の6候補を返す）。
    nonisolated static func candidateSeconds(duration: Double) -> [Double] {
        candidateStages(duration: duration).stage1
    }

    /// 目標の場面（後方互換ヘルパー）。
    nonisolated static func targetSeconds(duration: Double) -> Double { duration > 0 ? min(60, max(1, duration * 0.3)) : 60 }

    /// 動画ファイルから2段階探索（基本6候補→顔0件時のみ追加6候補）で最も見栄えの良い高画質 1 コマと解析結果・秒数を返す。
    nonisolated static func bestFrame(from file: URL, duration: Double) async -> (image: UIImage, analysis: ImageAnalysis, seconds: Double)? {
        let asset = AVURLAsset(url: file)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return nil }
        let measured = (try? await asset.load(.duration).seconds) ?? 0
        let length = duration > 0 ? duration : (measured.isFinite ? measured : 0)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

        let stages = candidateStages(duration: length)
        var best: (image: UIImage, analysis: ImageAnalysis, seconds: Double)?
        var foundStrongFace = false

        func evaluate(_ list: [Double]) async {
            for seconds in list {
                if length > 0, seconds >= length { continue }
                guard let result = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else { continue }
                let image = UIImage(cgImage: result.image)
                let analysis = analyzeImage(image)
                guard !analysis.flat else { continue }
                if analysis.strongFace { foundStrongFace = true }
                if best == nil || analysis.totalScore > best!.analysis.totalScore {
                    best = (image, analysis, seconds)
                }
            }
        }

        await evaluate(stages.stage1)
        if !foundStrongFace, !stages.stage2.isEmpty {
            await evaluate(stages.stage2)
        }
        guard var chosen = best else { return nil }
        // 採用した 1 箇所だけ 1920px 上限で高画質切り出し（ローカル動画が 1080p のときに鮮明さを保つ）
        let hiGenerator = AVAssetImageGenerator(asset: asset)
        hiGenerator.appliesPreferredTrackTransform = true
        hiGenerator.maximumSize = CGSize(width: Self.maxSavedSide, height: Self.maxSavedSide)
        hiGenerator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        hiGenerator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        if let hi = try? await hiGenerator.image(at: CMTime(seconds: chosen.seconds, preferredTimescale: 600)) {
            chosen.image = UIImage(cgImage: hi.image)
        }
        return chosen
    }

    /// 動画ファイルから複数時点を抽出し、単色・暗転を避けて最も見栄えの良い高画質 1 コマを選ぶ。
    nonisolated static func frame(from file: URL, duration: Double) async -> UIImage? {
        await bestFrame(from: file, duration: duration)?.image
    }

    /// 1枚の画像を PC 版 AnalyzeImage と同一基準で解析する（基本品質・中央ジャケット保護・320px LBPアニメ顔・実写顔スコア）。
    nonisolated static func analyzeImage(_ image: UIImage) -> ImageAnalysis {
        let quality = frameQualityDetail(image)
        guard !quality.flat, let cg = image.cgImage else {
            return ImageAnalysis(flat: true, baseScore: 0, faceBonus: 0, totalScore: 0, hasFace: false, strongFace: false, isPillarbox: false)
        }
        guard let rendered = AnimeFaceDetector.renderRGBA(cgImage: cg, maxSide: 320) else {
            return ImageAnalysis(flat: false, baseScore: quality.score, faceBonus: 0, totalScore: quality.score, hasFace: false, strongFace: false, isPillarbox: false)
        }
        let isPillarbox = AnimeFaceDetector.detectCenterPillarbox(rgba: rendered.rgba, width: rendered.width, height: rendered.height)
        let faces = AnimeFaceDetector.detectFaces(rgba: rendered.rgba, width: rendered.width, height: rendered.height)
        var faceBonus = AnimeFaceDetector.faceBonus(for: faces)
        var hasFace = !faces.isEmpty
        if !hasFace && !isPillarbox && !quality.creditLike {
            let visionBonus = visionFaceBonus(for: cg)
            if visionBonus > 0 {
                faceBonus = visionBonus
                hasFace = true
            }
        }
        let strongFace = hasFace && faceBonus >= Self.strongFaceThreshold
        return ImageAnalysis(
            flat: false,
            baseScore: quality.score,
            faceBonus: faceBonus,
            totalScore: quality.score + faceBonus,
            hasFace: hasFace,
            strongFace: strongFace,
            isPillarbox: isPillarbox
        )
    }

    /// 実写MV・ライブ映像向け：アニメ顔未検出時に Vision 実写顔検出から中央1:1適合込みの顔ボーナスを算出する。
    nonisolated private static func visionFaceBonus(for cgImage: CGImage) -> Double {
        let faceRequest = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([faceRequest])
        } catch {
            return 0
        }
        guard let faces = faceRequest.results, !faces.isEmpty else { return 0 }
        var best = 0.0
        for face in faces {
            let box = face.boundingBox
            let w = Double(box.width)
            let cx = Double(box.midX)
            guard w >= 0.05 else { continue }
            let sizeBonus = w <= 0.34
                ? min(16.0, max(0.0, (w - 0.04) * 54.0))
                : max(8.0, 16.0 - (w - 0.34) * 70.0)
            let dx = abs(cx - 0.5)
            let centerWeight: Double = dx <= 0.24 ? 1.10 : (dx <= 0.32 ? 1.0 : 0.70)
            let total = (34.0 + sizeBonus) * centerWeight
            if total > best { best = total }
        }
        return best
    }

    /// 一色・極端な暗転・白飛び・ぼかし・クレジット画面・レターボックスを考慮した見栄えスコア（PC版 FrameQuality と同一規則）。
    nonisolated static func frameQuality(_ image: UIImage) -> (flat: Bool, score: Double) {
        let detail = frameQualityDetail(image)
        return (detail.flat, detail.score)
    }

    nonisolated private static func frameQualityDetail(_ image: UIImage) -> (flat: Bool, score: Double, creditLike: Bool) {
        guard let cg = image.cgImage else { return (true, 0, false) }
        let width = 64, height = 36
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(cg, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return (true, 0, false) }
        let count = width * height
        var luma = [Double](repeating: 0, count: count)
        var satArr = [Double](repeating: 0, count: count)
        var sum = 0.0, sum2 = 0.0, minL = 255.0, maxL = 0.0, satSum = 0.0
        var darkCount = 0, brightCount = 0
        for i in 0..<count {
            let o = i * 4
            let r = Double(rgba[o]), g = Double(rgba[o + 1]), b = Double(rgba[o + 2])
            let l = 0.299 * r + 0.587 * g + 0.114 * b
            luma[i] = l
            sum += l; sum2 += l * l
            if l < minL { minL = l }
            if l > maxL { maxL = l }
            if l < 30.0 { darkCount += 1 }
            if l > 210.0 { brightCount += 1 }
            let sat = (max(r, max(g, b)) - min(r, min(g, b))) / 255.0
            satArr[i] = sat
            satSum += sat
        }
        let mean = sum / Double(count)
        let std = max(0.0, sum2 / Double(count) - mean * mean).squareRoot()
        let range = maxL - minL
        // 隅のロゴ・透かしを除いた内側エリアの輪郭密度と中央1:1本編エリアの鮮明度・彩度を集計
        let x0 = max(1, Int(floor(Double(width) * 0.10)))
        let x1 = min(width - 1, Int(ceil(Double(width) * 0.90)))
        let y0 = max(1, Int(floor(Double(height) * 0.15)))
        let y1 = min(height - 1, Int(ceil(Double(height) * 0.88)))
        let cx0 = max(1, Int(floor(Double(width) * 0.18)))
        let cx1 = min(width - 1, Int(ceil(Double(width) * 0.82)))
        let cy0 = max(1, Int(floor(Double(height) * 0.15)))
        let cy1 = min(height - 1, Int(ceil(Double(height) * 0.85)))
        let sq0 = max(1, Int(floor(Double(width) * 0.22)))
        let sq1 = min(width - 1, Int(ceil(Double(width) * 0.78)))
        var innerEdgeSum = 0.0, sharpCount = 0, innerCount = 0
        var cSum = 0.0, cSum2 = 0.0, cEdge = 0.0, cCnt = 0
        var sqSharp = 0, sqSat = 0.0, sqCnt = 0
        for y in y0..<y1 {
            let inCy = y >= cy0 && y < cy1
            for x in x0..<x1 {
                let i = y * width + x
                let g = abs(luma[i + 1] - luma[i - 1]) * 0.5 + abs(luma[i + width] - luma[i - width]) * 0.5
                innerEdgeSum += g
                if g >= 15.0 { sharpCount += 1 }
                innerCount += 1
                if inCy && x >= cx0 && x < cx1 {
                    let l = luma[i]
                    cSum += l; cSum2 += l * l; cEdge += g; cCnt += 1
                }
                if x >= sq0 && x < sq1 {
                    if g >= 15.0 { sqSharp += 1 }
                    sqSat += satArr[i]
                    sqCnt += 1
                }
            }
        }
        let interiorEdge = innerCount > 0 ? innerEdgeSum / Double(innerCount) : 255.0
        let sharpRatio = innerCount > 0 ? Double(sharpCount) / Double(innerCount) : 1.0
        let cMean = cCnt > 0 ? cSum / Double(cCnt) : 128.0
        let centerStd = cCnt > 0 ? max(0.0, cSum2 / Double(cCnt) - cMean * cMean).squareRoot() : 255.0
        let centerEdge = cCnt > 0 ? cEdge / Double(cCnt) : 255.0
        let avgSat = satSum / Double(count)
        let centerSharpRatio = sqCnt > 0 ? Double(sqSharp) / Double(sqCnt) : sharpRatio
        let centerSat = sqCnt > 0 ? sqSat / Double(sqCnt) : avgSat

        // 上下レターボックス（黒帯）の検出
        let bandRows = max(2, Int(floor(Double(height) * 0.14)))
        var topSum = 0.0, topSum2 = 0.0, botSum = 0.0, botSum2 = 0.0
        let bandCnt = Double(bandRows * width)
        for y in 0..<bandRows {
            let tRow = y * width, bRow = (height - 1 - y) * width
            for x in 0..<width {
                let tl = luma[tRow + x], bl = luma[bRow + x]
                topSum += tl; topSum2 += tl * tl
                botSum += bl; botSum2 += bl * bl
            }
        }
        let topMean = topSum / bandCnt, botMean = botSum / bandCnt
        let topStd = max(0.0, topSum2 / bandCnt - topMean * topMean).squareRoot()
        let botStd = max(0.0, botSum2 / bandCnt - botMean * botMean).squareRoot()
        let letterbox = topMean < 16.0 && botMean < 16.0 && topStd < 10.0 && botStd < 10.0

        let darkRatio = Double(darkCount) / Double(count)
        let brightRatio = Double(brightCount) / Double(count)
        let creditLike = avgSat < 0.09 && darkRatio > 0.55 && brightRatio > 0.02 && brightRatio < 0.35

        let poor = (std < 6 && range < 48)
            || (mean < 18 && std < 32)
            || (mean > 238 && std < 32)
            || centerStd < 8.0
            || centerEdge < 2.0
            || (interiorEdge < 5.0 && sharpRatio < 0.03)
            || ((mean > 200 || mean < 50) && interiorEdge < 7.0 && sharpRatio < 0.09)
        if poor { return (true, 0, creditLike) }
        var edgeSum = 0.0
        for y in 0..<height {
            for x in 0..<width {
                let i = y * width + x
                let dx = x + 1 < width ? abs(luma[i + 1] - luma[i]) : 0
                let dy = y + 1 < height ? abs(luma[i + width] - luma[i]) : 0
                edgeSum += (dx + dy) / 510.0
            }
        }
        let bright = mean < 45 ? max(0.2, mean / 45.0) : (mean > 210 ? max(0.2, (255.0 - mean) / 45.0) : 1.0)
        let sharpFactor = min(1.0, max(0.55, sharpRatio / 0.12))
        let centerBonus = min(14.0, centerSharpRatio * 24.0 + centerSat * 18.0)
        let penalty = (letterbox ? 0.78 : 1.0) * (creditLike ? 0.35 : 1.0)
        let score = (((edgeSum / Double(count)) * 140.0 + avgSat * 45.0 + min(std, 65.0) * 0.8) * sharpFactor + centerBonus) * bright * penalty
        if score < 12.0 { return (true, 0, creditLike) }
        return (false, score, creditLike)
    }

    /// 一色・暗転・白飛びの画像か（何の動画か分からない場面を避ける）。
    nonisolated static func isFlat(_ image: UIImage) -> Bool {
        frameQuality(image).flat
    }

    // MARK: 顔・注目点スマートクロップ（PC版と共通のLBPアニメ顔検出＋中央ジャケット保護＋フォールバック）

    /// 1:1切り抜きは中央の一定座標へ統一したため、常に中央を返す。
    nonisolated static func detectFocus(for cgImage: CGImage) -> ArtworkFocus {
        .center
    }

    /// 実写写真向け補助フォールバック（アニメ顔が0件のときのみ使用）。
    nonisolated private static func visionFaceFocus(for cgImage: CGImage) -> ArtworkFocus? {
        let faceRequest = VNDetectFaceRectanglesRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([faceRequest])
        } catch {
            return nil
        }
        guard let faces = faceRequest.results, !faces.isEmpty else { return nil }
        let best = faces.max { a, b in
            Double(a.boundingBox.width * a.boundingBox.height) < Double(b.boundingBox.width * b.boundingBox.height)
        }
        guard let box = best?.boundingBox else { return nil }
        let fx = Double(box.midX)
        let fy = 1.0 - Double(box.midY)
        return ArtworkFocus(
            x: abs(fx - 0.5) < 0.05 ? 0.5 : min(0.95, max(0.05, fx)),
            y: abs(fy - 0.5) < 0.05 ? 0.5 : min(0.95, max(0.05, fy))
        )
    }

    /// PC版 SmartFocus と同等の軽量ヒューリスティック（実クロップ正方形サイズでの総和比較＋四隅ロゴ減点＋中央有意差ガード）。
    nonisolated static func heuristicFocus(for cgImage: CGImage) -> ArtworkFocus {
        let longest = max(cgImage.width, cgImage.height)
        guard longest > 0 else { return .center }
        let scale = min(64.0 / Double(longest), 1.0)
        let width = max(4, Int((Double(cgImage.width) * scale).rounded()))
        let height = max(4, Int((Double(cgImage.height) * scale).rounded()))
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            context.interpolationQuality = .low
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return .center }
        let count = width * height
        var luma = [Double](repeating: 0, count: count)
        var weight = [Double](repeating: 0, count: count)
        for i in 0..<count {
            let o = i * 4
            luma[i] = 0.299 * Double(rgba[o]) + 0.587 * Double(rgba[o + 1]) + 0.114 * Double(rgba[o + 2])
        }
        for y in 0..<height {
            let ny = (Double(y) + 0.5) / Double(height)
            let upperBias = 1.0 + 0.25 * exp(-pow((ny - 0.36) / 0.28, 2))
            for x in 0..<width {
                let i = y * width + x
                let o = i * 4
                let r = Double(rgba[o]), g = Double(rgba[o + 1]), b = Double(rgba[o + 2])
                let xl = x > 0 ? luma[i - 1] : luma[i], xr = x + 1 < width ? luma[i + 1] : luma[i]
                let yt = y > 0 ? luma[i - width] : luma[i], yb = y + 1 < height ? luma[i + width] : luma[i]
                let edge = (abs(xr - xl) + abs(yb - yt)) / 510.0
                let sat = (max(r, max(g, b)) - min(r, min(g, b))) / 255.0
                let skin = (r >= 125 && r > g && g > b && (r - b) >= 14 && (r - b) <= 130 && g >= r * 0.52 && g <= r * 0.94 && b >= r * 0.30) ? 0.45 : 0.0
                let nx = (Double(x) + 0.5) / Double(width)
                let mask: Double
                if ny < 0.16 && (nx < 0.28 || nx > 0.72) {
                    mask = 0.15
                } else if ny > 0.86 || ny < 0.05 || nx < 0.06 || nx > 0.94 {
                    mask = 0.30
                } else {
                    mask = 1.0
                }
                weight[i] = (edge * 1.4 + sat * 0.7 + skin) * mask * upperBias
            }
        }
        let side = min(width, height)
        if width > height {
            var colSum = [Double](repeating: 0, count: width)
            for y in 0..<height {
                for x in 0..<width { colSum[x] += weight[y * width + x] }
            }
            let centerX = (width - side) / 2
            var winSum = 0.0
            for x in 0..<side { winSum += colSum[x] }
            var bestX = 0, bestSum = winSum, centerSum = centerX == 0 ? winSum : 0.0
            if width > side {
                for x in 1...(width - side) {
                    winSum += colSum[x + side - 1] - colSum[x - 1]
                    if x == centerX { centerSum = winSum }
                    if winSum > bestSum { bestSum = winSum; bestX = x }
                }
            }
            guard bestSum > 1e-6 else { return .center }
            let chosenX = bestSum > centerSum * 1.12 ? bestX : centerX
            var yWeighted = 0.0, yTotal = 0.0
            for y in 0..<height {
                var rowSum = 0.0
                for x in chosenX..<(chosenX + side) { rowSum += weight[y * width + x] }
                yWeighted += ((Double(y) + 0.5) / Double(height)) * rowSum
                yTotal += rowSum
            }
            let fx = chosenX == centerX ? 0.5 : min(0.95, max(0.05, (Double(chosenX) + Double(side) / 2.0) / Double(width)))
            let fy = yTotal > 1e-6 ? min(0.62, max(0.32, yWeighted / yTotal)) : 0.5
            return ArtworkFocus(x: fx, y: fy)
        }
        if height > width {
            var rowSum = [Double](repeating: 0, count: height)
            for y in 0..<height {
                for x in 0..<width { rowSum[y] += weight[y * width + x] }
            }
            let centerY = (height - side) / 2
            var winSum = 0.0
            for y in 0..<side { winSum += rowSum[y] }
            var bestY = 0, bestSum = winSum, centerSum = centerY == 0 ? winSum : 0.0
            if height > side {
                for y in 1...(height - side) {
                    winSum += rowSum[y + side - 1] - rowSum[y - 1]
                    if y == centerY { centerSum = winSum }
                    if winSum > bestSum { bestSum = winSum; bestY = y }
                }
            }
            guard bestSum > 1e-6 else { return .center }
            let chosenY = bestSum > centerSum * 1.12 ? bestY : centerY
            var xWeighted = 0.0, xTotal = 0.0
            for x in 0..<width {
                var cSum = 0.0
                for y in chosenY..<(chosenY + side) { cSum += weight[y * width + x] }
                xWeighted += ((Double(x) + 0.5) / Double(width)) * cSum
                xTotal += cSum
            }
            let fx = xTotal > 1e-6 ? min(0.68, max(0.32, xWeighted / xTotal)) : 0.5
            let fy = chosenY == centerY ? 0.5 : min(0.95, max(0.05, (Double(chosenY) + Double(side) / 2.0) / Double(height)))
            return ArtworkFocus(x: fx, y: fy)
        }
        return .center
    }

    // MARK: 表紙（基本のサムネイル）

    /// 高画質の表紙を取得して保存する（すでにあれば何もしない）。同一キーが取得中なら完了を待つ。失敗しても、曲の保存・再生には影響しない。
    func fetch(key: String, urlString: String?) async {
        if let existing = inFlight[key] {
            await existing.value
            return
        }
        guard let urlString, let url = URL(string: urlString), Self.isAllowed(url), !hasCover(for: key) else { return }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let config = configuration
        let target = coverFile(key)
        let folder = covers
        let startEpoch = cacheEpoch
        let task = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .utility) { () -> UIImage? in
                guard let data = await Self.download(request, configuration: config, limit: Self.limit) else { return nil }
                return UIImage(data: data)
            }
            let image = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }
            guard let self else { return }
            defer { self.inFlight.removeValue(forKey: key) }
            // clearAll() や clearArtwork() が走った後に旧画像をディスクへ書き戻さない（P1-24）。
            guard !Task.isCancelled, self.cacheEpoch == startEpoch, let image else { return }
            let saved = await Task.detached(priority: .utility) {
                Self.writeJPEG(image, side: Self.maxSavedSide, to: target, directory: folder)
            }.value
            guard !Task.isCancelled, self.cacheEpoch == startEpoch else { return }
            if saved {
                self.invalidateMemoryCache(for: key)
                self.existingImageKeys.insert(key)
                self.revision += 1
            }
        }
        inFlight[key] = task
        await task.value
    }

    /// メインスレッドの外で読み込む。大きすぎるものはファイルサイズで弾いてメモリを圧迫しない。
    nonisolated private static func download(_ request: URLRequest, configuration: URLSessionConfiguration, limit: Int) async -> Data? {
        let session = URLSession(configuration: configuration, delegate: RefuseOtherHosts(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let (fileURL, response) = try? await session.download(for: request), let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        defer { try? FileManager.default.removeItem(at: fileURL) }
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard size > 0, size <= Int64(limit), let data = try? Data(contentsOf: fileURL), !data.isEmpty else { return nil }
        return data
    }

    nonisolated static func shrink(_ image: UIImage, side: CGFloat) -> UIImage {
        let longest = max(image.size.width, image.size.height)
        guard longest > side else { return image }
        let scale = side / longest
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
    }

    /// リダイレクト先も、許可したホスト（https）だけ。
    private final class RefuseOtherHosts: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            if let url = request.url, ArtworkStore.isAllowed(url) { completionHandler(request) } else { completionHandler(nil) }
        }
    }
}

/// 公式のプレビュー画像（videoshot）の中の、1コマの場所（共通JSの既存インターフェース互換）。
struct SheetCell: Decodable, Equatable {
    var sheet: String
    var x: Int
    var y: Int
    var width: Int
    var height: Int
}
