import AVFoundation
import Foundation
import ImageIO
import UIKit
import Vision

// サムネイルにする画像の決定（表紙・動画の場面を調べる）、画像品質の判定、表紙の取得。
// 本体（ArtworkStore.swift）から分けたもの。
extension ArtworkStore {
    // MARK: サムネイルの決定（規則は ThumbnailRule）

    /// 今の規則で決めた結果（artwork-state.json に、曲ごとに残す）。scanned：動画の中まで調べた。wait：公開されているサムネイルを、まだ確かめられていない。
    /// rough：高画質の配信を取得できず、手元の画質で作った場面の時刻（秒）。あとで裏で取り直す。
    struct Pick: Codable, Equatable, Sendable {
        var rule = ThumbnailRule.version
        var face: ThumbnailRule.FaceKind?
        var scanned = false
        var wait: Bool?
        var rough: Double?
    }

    /// 選んだ1場面だけを取り出す高画質の配信の、問い合わせの結果。later：今は取得できない。
    enum SceneStream: Sendable {
        case stream(ThumbnailVideoStream)
        case unavailable
        case later
    }

    /// サムネイルを決める材料。
    struct ThumbnailRequest: Sendable {
        var coverURL: String?                    // 公開されている動画のサムネイル（これから取得する）
        var official: UIImage?                   // 同じもの（取得済み）
        var file: URL?                           // 保存した動画
        var duration = 0.0
        var height = 0                           // 保存した動画の画質
        var probeVideo: ThumbnailVideoStream?    // 音声だけの保存で、場面を調べる最も低い画質の配信
        var thumbnailVideo: ThumbnailVideoStream? // 選んだ1場面だけを取り出す高画質の配信
        var referer: String?
        var wait = false
        var sceneStream: (@Sendable () async -> SceneStream)? // thumbnailVideo がまだ分からないとき、場面を選んだあとで問い合わせる
        var sceneFetched: (@Sendable (_ failed: Bool, _ refused: Bool) async -> Void)? // 高画質の配信から取得した結果の知らせ
        var scenesOff = false                    // 制限の応答があったため、高画質の配信から取得しない
        var sharpens: Pick?                      // 決め終えた場面（rough）の、高画質の画像だけを取り直す（thumbnailVideo がなければ、保存した動画から）
    }

    /// これ以上の画質で保存した動画は、保存したファイルから取り出す。
    nonisolated static let sharpHeight = 1080

    /// 決めた結果。image が nil なら、今の画像のまま。refused：配信先から制限の応答があった（この一括保存の残りでは、場面を取得しない）。
    struct Decision: Sendable {
        var image: UIImage?
        var pick: Pick
        var refused = false
    }

    private struct CoverLook: Sendable {
        var look: ThumbnailRule.Look
        var aspect: Double
        var print: [Double]
    }

    private struct Scene: Sendable {
        var time: CMTime
        var look: ThumbnailRule.Look
        var image: UIImage?
    }

    /// 場面を1つずつ調べて集める。実写の顔は、アニメ・イラストの顔がどの場面にもはっきり見つからなかったときだけ探す。
    private struct SceneCollector {
        let cover: CoverLook?
        private(set) var scenes: [Scene] = []
        private var unclear: [(index: Int, image: CGImage)] = []
        private var foundClear = false

        init(cover: CoverLook?) { self.cover = cover }

        mutating func add(_ image: CGImage, at time: CMTime, keeping kept: UIImage? = nil) {
            let found = ArtworkStore.lookAt(image, aspect: cover?.aspect)
            var look = found.look
            look.same = cover.map { ThumbnailRule.samePrint($0.print, found.print) } ?? false
            scenes.append(Scene(time: time, look: look, image: kept))
            if look.clear { foundClear = true; unclear.removeAll() }
            if !foundClear, !look.flat { unclear.append((scenes.count - 1, image)) }
        }

        mutating func finish() async -> [Scene] {
            for item in unclear {
                if Task.isCancelled { break }
                let bonus = await ArtworkStore.realFaceBonus(in: item.image)
                scenes[item.index].look.realBonus = bonus
            }
            unclear.removeAll()
            return scenes
        }
    }

    /// 材料から、サムネイルにする画像を決める。取得や読み取りに失敗したとき・中止されたときは nil（今の画像を変えない）。
    nonisolated static func decide(_ request: ThumbnailRequest, current files: [URL], configuration: URLSessionConfiguration) async -> Decision? {
        if let pick = request.sharpens { return await sharpen(pick, request: request, configuration: configuration) }
        let current = files.lazy.compactMap { UIImage(contentsOfFile: $0.path) }.first
        var official = request.official, wait = request.wait, refused = false
        if official == nil, let raw = request.coverURL {
            switch await downloadCover(raw, configuration: configuration) {
            case .image(let image): official = image
            case .unusable: break
            case .failed(let stop): wait = true; refused = stop
            }
        }
        let cover = await lookAtCover(official ?? current)
        var pick = ThumbnailRule.pick(cover: cover?.look)
        var scenes: [Scene] = [], scanned = false
        if pick.face == nil {
            if let file = request.file {
                if let found = await scanVideo(file, duration: request.duration, cover: cover) { scenes = found; scanned = true }
            } else if !refused, let stream = request.probeVideo ?? request.thumbnailVideo {
                (scenes, refused) = await scanStream(stream, request: request, cover: cover, configuration: configuration)
            }
            pick = ThumbnailRule.pick(cover: cover?.look, scenes: scenes.map(\.look))
        }
        if Task.isCancelled { return nil }
        var result = Pick(face: pick.face, scanned: scanned, wait: wait ? true : nil)

        if case .scene(let index) = pick.use {
            let scene = scenes[index]
            var image: UIImage?
            // 保存した画質より高画質な配信があれば、選んだ1場面だけをそこから取り出す。取得できなければ、手元の画質で作っておく（rough）
            var stream = request.thumbnailVideo, later = request.scenesOff || (refused && stream != nil)
            let improvable = request.file == nil || request.height < sharpHeight
            if improvable, !later, stream == nil, request.file != nil, let ask = request.sceneStream {
                switch await ask() {
                case .stream(let found): stream = found
                case .unavailable: break
                case .later: later = true
                }
            }
            if improvable, !later, let stream, request.file == nil ? request.probeVideo != nil : stream.height > request.height {
                let found = await highQualityFrame(stream, seconds: scene.time.seconds, face: pick.face, referer: request.referer, configuration: configuration)
                image = found.image; refused = found.refused; later = found.failed
                await request.sceneFetched?(found.failed, found.refused)
            }
            if image == nil {
                if improvable, later { result.rough = scene.time.seconds }
                if let file = request.file { image = await exactFrame(from: file, at: scene.time) } else { image = scene.image }
            }
            guard let chosen = image, !Task.isCancelled else { return nil }
            return Decision(image: chosen, pick: result, refused: refused)
        }
        guard let published = official else { return Decision(image: nil, pick: result, refused: refused) }
        // 取り直した表紙にも動画の中にも顔がないとき：表紙が不良か、今の画像に顔があれば、今の画像を残す
        if pick.face == nil, let current {
            if cover?.look.flat ?? true { return Decision(image: nil, pick: result, refused: refused) }
            let kept = await lookAtCover(current)
            if let face = ThumbnailRule.pick(cover: kept?.look).face {
                result.face = face
                return Decision(image: nil, pick: result, refused: refused)
            }
        }
        return Decision(image: published, pick: result, refused: refused)
    }

    /// 保存した動画を等間隔に最大40場面まで調べる。映像がない・読み取れない・中止されたときは nil。
    nonisolated private static func scanVideo(_ file: URL, duration: Double, cover: CoverLook?) async -> [Scene]? {
        let asset = AVURLAsset(url: file)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return nil }
        let measured = (try? await asset.load(.duration).seconds) ?? 0
        let times = ThumbnailRule.sceneTimes(duration: measured.isFinite && measured > 0 ? measured : duration)
        let generator = frameGenerator(for: asset, side: 640)
        // 間隔の半分までずれてよい（近くのキーフレームを使えるので速い）。実際に取り出した時刻は actualTime で分かる
        let slack = CMTime(seconds: times.count > 1 ? (times[1] - times[0]) * 0.49 : 1, preferredTimescale: 600)
        generator.requestedTimeToleranceBefore = slack
        generator.requestedTimeToleranceAfter = slack
        var collector = SceneCollector(cover: cover), seen: Set<Int64> = [], read = 0
        for seconds in times {
            if Task.isCancelled { return nil }
            guard let result = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else { continue }
            read += 1
            let actual = result.actualTime.isNumeric ? result.actualTime : CMTime(seconds: seconds, preferredTimescale: 600)
            guard seen.insert(Int64((actual.seconds * 1000).rounded())).inserted else { continue }
            collector.add(result.image, at: actual)
            await Task.yield()
        }
        // 画面を閉じた・ほかの処理に映像の読み取りを取られたなどで、半分も読めなければ、調べ終えたことにしない
        guard read * 2 >= times.count, !Task.isCancelled else { return nil }
        let scenes = await collector.finish()
        return Task.isCancelled ? nil : scenes
    }

    /// 音声だけの保存：配信から数場面だけを部分取得して調べる。
    nonisolated private static func scanStream(_ stream: ThumbnailVideoStream, request: ThumbnailRequest, cover: CoverLook?, configuration: URLSessionConfiguration) async -> (scenes: [Scene], refused: Bool) {
        let times = ThumbnailRule.sceneTimes(duration: request.duration, limit: ThumbnailRule.audioScenes)
        let frames = await DashFrameFetcher.fetchFrames(stream: stream, referer: request.referer, secondsList: times, maxSide: maxSavedSide, configuration: configuration)
        var collector = SceneCollector(cover: cover)
        for frame in frames.items {
            guard let image = frame.image.cgImage else { continue }
            collector.add(image, at: CMTime(seconds: frame.seconds, preferredTimescale: 600), keeping: frame.image)
        }
        let scenes = await collector.finish()
        return (scenes, frames.refused)
    }

    /// 決め終えた場面の画像だけを、高画質の配信から取り直す。取得できなければ、今の画像と印を残す。
    nonisolated private static func sharpen(_ pick: Pick, request: ThumbnailRequest, configuration: URLSessionConfiguration) async -> Decision? {
        guard let seconds = pick.rough else { return nil }
        var result = pick
        guard let stream = request.thumbnailVideo else {
            guard let file = request.file, let image = await exactFrame(from: file, at: CMTime(seconds: seconds, preferredTimescale: 600)), !Task.isCancelled else { return nil }
            result.rough = nil
            return Decision(image: image, pick: result)
        }
        let found = await highQualityFrame(stream, seconds: seconds, face: pick.face, referer: request.referer, configuration: configuration)
        await request.sceneFetched?(found.failed, found.refused)
        if Task.isCancelled { return nil }
        if !found.failed { result.rough = nil }
        return Decision(image: found.image, pick: result, refused: found.refused)
    }

    /// 高画質の配信から1場面を取り出す。選んだ場面と同じ条件（不良でない・顔がある）を満たすときだけ使う。failed：取得できなかった（あとで取り直せる）。
    nonisolated private static func highQualityFrame(_ stream: ThumbnailVideoStream, seconds: Double, face: ThumbnailRule.FaceKind?, referer: String?, configuration: URLSessionConfiguration) async -> (image: UIImage?, refused: Bool, failed: Bool) {
        let frames = await DashFrameFetcher.fetchFrames(stream: stream, referer: referer, secondsList: [seconds], maxSide: maxSavedSide, configuration: configuration)
        guard let image = frames.items.first?.image, let picture = image.cgImage else { return (nil, frames.refused, frames.failed) }
        let look = lookAt(picture).look
        var keepsFace = face == nil || look.clear
        if !keepsFace, face == .real { keepsFace = await realFaceBonus(in: picture) > 0 }
        return (look.flat || !keepsFace ? nil : image, frames.refused, false)
    }

    nonisolated private static func frameGenerator(for asset: AVURLAsset, side: CGFloat) -> AVAssetImageGenerator {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: side, height: side)
        return generator
    }

    /// 調べた場面と同じ1コマを、保存用の大きさ（最大1920px）で取り出す。
    nonisolated private static func exactFrame(from file: URL, at time: CMTime) async -> UIImage? {
        let generator = frameGenerator(for: AVURLAsset(url: file), side: maxSavedSide)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        guard let result = try? await generator.image(at: time) else { return nil }
        return UIImage(cgImage: result.image)
    }

    /// 表紙を調べる。アニメ・イラストの顔は傾きを変えて探し、なければ実写の顔を探す。
    nonisolated private static func lookAtCover(_ image: UIImage?) async -> CoverLook? {
        guard let picture = image?.cgImage, picture.height > 0 else { return nil }
        let found = lookAt(picture, isCover: true)
        var look = found.look
        if !look.flat, !look.clear { look.realBonus = await realFaceBonus(in: picture) }
        return CoverLook(look: look, aspect: Double(picture.width) / Double(picture.height), print: found.print)
    }

    /// 1枚の画像を調べる（見栄え・アニメ・イラストの顔・見比べるための明るさ）。aspect：見比べる相手（表紙）の比率。
    nonisolated static func lookAt(_ image: CGImage, aspect: Double? = nil, isCover: Bool = false) -> (look: ThumbnailRule.Look, print: [Double]) {
        let quality = frameQuality(UIImage(cgImage: image))
        guard !quality.flat else { return (ThumbnailRule.Look(flat: true), []) }
        guard let small = AnimeFaceDetector.renderRGBA(cgImage: image, maxSide: 320) else { return (ThumbnailRule.Look(score: quality.score), []) }
        let faces = AnimeFaceDetector.detectFaces(rgba: small.rgba, width: small.width, height: small.height)
        let clear = ThumbnailRule.clearFace(faces) || (isCover && hasCoverFace(small, faces: faces))
        let look = ThumbnailRule.Look(score: quality.score, faceBonus: AnimeFaceDetector.faceBonus(for: faces), clear: clear)
        return (look, ThumbnailRule.picturePrint(rgba: small.rgba, width: small.width, height: small.height, aspect: aspect))
    }

    nonisolated private static func hasCoverFace(_ image: (rgba: [UInt8], width: Int, height: Int), faces: [AnimeFaceDetector.Face]) -> Bool {
        if ThumbnailRule.coverFace(faces.map { ($0.neighbors, $0.width) }) { return true }
        return ThumbnailRule.coverAngles.contains { angle in
            let turned = ThumbnailRule.rotated(rgba: image.rgba, width: image.width, height: image.height, degrees: angle)
            let found = AnimeFaceDetector.detectFaces(rgba: turned.rgba, width: turned.width, height: turned.height)
            return ThumbnailRule.coverFace(found.map { ($0.neighbors, $0.width) }, ratio: Double(turned.width) / Double(image.width))
        }
    }

    /// Vision は、結果が出るまで呼び出したスレッドを止める。並行処理の共有スレッドで何枚も同時に呼ぶと、空きがなくなってアプリ全体の処理が進まなくなるため、専用の列で1枚ずつ呼ぶ。
    nonisolated private static let realFaceQueue = DispatchQueue(label: "dev.favecus.player.real-face", qos: .utility, autoreleaseFrequency: .workItem)

    /// 実写の顔（Vision）の点数。見つからない・使えないときは 0。
    nonisolated static func realFaceBonus(in image: CGImage) async -> Double {
        if Task.isCancelled { return 0 }
        return await withCheckedContinuation { (continuation: CheckedContinuation<Double, Never>) in
            realFaceQueue.async { continuation.resume(returning: detectRealFace(in: image)) }
        }
    }

    nonisolated private static func detectRealFace(in image: CGImage) -> Double {
        let request = VNDetectFaceRectanglesRequest()
        do { try VNImageRequestHandler(cgImage: image, options: [:]).perform([request]) } catch { return 0 }
        return (request.results ?? []).map { ThumbnailRule.realFaceBonus(width: Double($0.boundingBox.width), centerX: Double($0.boundingBox.midX)) }.max() ?? 0
    }

    /// 一色・極端な暗転・白飛び・ぼかし・クレジット画面・レターボックスを考慮した見栄えスコア（PC版 FrameQuality と同一規則）。
    nonisolated static func frameQuality(_ image: UIImage) -> (flat: Bool, score: Double) {
        guard let cg = image.cgImage else { return (true, 0) }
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
        guard drawn else { return (true, 0) }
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
        if poor { return (true, 0) }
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
        if score < 12.0 { return (true, 0) }
        return (false, score)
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

    // MARK: 表紙（公開されている動画のサムネイル）の取得

    enum CoverDownload: Sendable {
        case image(UIImage)
        case unusable               // 画像がない・形式や大きさが合わない（待っても使えない）
        case failed(refused: Bool)  // 通信の失敗。refused：制限の応答（続けて要求しない）
    }

    /// メインスレッドの外で読み込む。大きすぎるものはファイルサイズで弾いてメモリを圧迫しない。
    nonisolated static func downloadCover(_ raw: String, configuration: URLSessionConfiguration) async -> CoverDownload {
        guard let url = URL(string: raw), isAllowed(url) else { return .unusable }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let session = URLSession(configuration: configuration, delegate: RefuseOtherHosts(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        guard let (fileURL, response) = try? await session.download(for: request), let http = response as? HTTPURLResponse else { return .failed(refused: false) }
        defer { try? FileManager.default.removeItem(at: fileURL) }
        guard http.statusCode == 200 else {
            if [401, 412, 429].contains(http.statusCode) { return .failed(refused: true) }
            return [400, 403, 404, 410].contains(http.statusCode) ? .unusable : .failed(refused: false)
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? -1
        guard size > 0, size <= Int64(limit), let data = try? Data(contentsOf: fileURL), let image = UIImage(data: data) else { return .unusable }
        return .image(image)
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
