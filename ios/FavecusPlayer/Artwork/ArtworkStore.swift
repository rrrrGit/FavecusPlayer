import AVFoundation
import Foundation
import UIKit
import Vision

/// 正方形カード・ヒーロー枠で中心に据える注目焦点（左上原点・0.0〜1.0）。
struct ArtworkFocus: Codable, Equatable, Sendable {
    var x: Double
    var y: Double

    static let center = ArtworkFocus(x: 0.5, y: 0.5)
}

/// 曲のサムネイル（表紙優先・PC版と統一）。
/// ・通常／未ダウンロード／音声のみ保存：高解像度の表紙（covers/）を使用（低解像度 videoshot 通信は行わない）。
/// ・ダウンロード済み動画／ローカル動画（条件A）：表紙が未取得・単色・暗転のときだけ動画の複数時点から最良の高画質 1 コマ（video-frames/）を採用し、
///   正方形・ヒーロー枠向けの顔／注目点フォーカス（focus/）を Vision＋軽量スマートクロップで算出して保存する。
/// ・旧版で保存した frames/ は削除せず、表紙がないときのフォールバックとして残す。
@MainActor
final class ArtworkStore: ObservableObject {
    /// 画像・焦点が増えたときに増える（画面の再描画用）。
    @Published private(set) var revision = 0
    private let covers: URL      // 高画質の表紙画像（基本）
    private let videoFrames: URL // ダウンロード済み動画・ローカル動画から条件Aで採用した高画質フレーム
    private let frames: URL      // 旧版（videoshot 等）の保存先（フォールバック読取のみ維持）
    private let focuses: URL     // ダウンロード済み動画・ローカル動画のスマートクロップ焦点（JSON）
    private let configuration: URLSessionConfiguration
    private var inFlight: Set<String> = []
    private let cache = NSCache<NSString, UIImage>()
    private var focusCache: [String: ArtworkFocus?] = [:]
    nonisolated private static let limit = 2 * 1024 * 1024

    /// directory：表紙の保存先（従来の場所）。派生キャッシュはその隣に保存する。
    init(directory: URL, configuration: URLSessionConfiguration = .ephemeral) {
        covers = directory
        let base = directory.deletingLastPathComponent()
        videoFrames = base.appendingPathComponent("video-frames", isDirectory: true)
        frames = base.appendingPathComponent("frames", isDirectory: true)
        focuses = base.appendingPathComponent("focus", isDirectory: true)
        let copy = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        copy.httpCookieStorage = nil
        copy.httpShouldSetCookies = false
        copy.urlCache = nil
        copy.timeoutIntervalForRequest = 15
        self.configuration = copy
        cache.countLimit = 120
    }

    /// 配信先（サムネイル）として許可するURL。
    nonisolated static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil, let host = url.host?.lowercased() else { return false }
        return host == "hdslb.com" || host.hasSuffix(".hdslb.com")
    }

    private static func name(_ key: String) -> String { key.map { $0.isLetter || $0.isNumber ? String($0) : "_" }.joined() }
    private func coverFile(_ key: String) -> URL { covers.appendingPathComponent(Self.name(key) + ".jpg") }
    private func videoFrameFile(_ key: String) -> URL { videoFrames.appendingPathComponent(Self.name(key) + ".jpg") }
    private func frameFile(_ key: String) -> URL { frames.appendingPathComponent(Self.name(key) + ".jpg") }
    private func focusFile(_ key: String) -> URL { focuses.appendingPathComponent(Self.name(key) + ".json") }
    private func noFrameMarker(_ key: String) -> URL { videoFrames.appendingPathComponent(Self.name(key) + ".none") }

    func hasCover(for key: String?) -> Bool {
        guard let key else { return false }
        return FileManager.default.fileExists(atPath: coverFile(key).path)
    }

    func hasVideoFrame(for key: String?) -> Bool {
        guard let key else { return false }
        return FileManager.default.fileExists(atPath: videoFrameFile(key).path)
    }

    func hasFrame(for key: String?) -> Bool {
        guard let key else { return false }
        return hasVideoFrame(for: key) || FileManager.default.fileExists(atPath: frameFile(key).path)
    }

    func hasFocus(for key: String?) -> Bool {
        guard let key else { return false }
        if let cached = focusCache[key] { return cached != nil }
        return FileManager.default.fileExists(atPath: focusFile(key).path)
    }

    /// 映像がないことが分かっているもの（音声だけのファイル）。何度も調べ直さない。
    func knownWithoutFrame(_ key: String) -> Bool {
        FileManager.default.fileExists(atPath: noFrameMarker(key).path)
            || FileManager.default.fileExists(atPath: frames.appendingPathComponent(Self.name(key) + ".none").path)
    }

    func hasImage(for key: String?) -> Bool {
        guard let key else { return false }
        return hasVideoFrame(for: key) || hasCover(for: key) || FileManager.default.fileExists(atPath: frameFile(key).path)
    }

    func image(for key: String?) -> UIImage? {
        guard let key else { return nil }
        if let cached = cache.object(forKey: key as NSString) { return cached }
        guard let image = UIImage(contentsOfFile: videoFrameFile(key).path)
            ?? UIImage(contentsOfFile: coverFile(key).path)
            ?? UIImage(contentsOfFile: frameFile(key).path) else { return nil }
        cache.setObject(image, forKey: key as NSString)
        return image
    }

    /// ダウンロード済み動画・ローカル動画について算出済みのスマートクロップ焦点（未対象・未計算なら nil＝中央）。
    func focus(for key: String?) -> ArtworkFocus? {
        guard let key else { return nil }
        if let cached = focusCache[key] { return cached }
        guard let data = try? Data(contentsOf: focusFile(key)),
              let decoded = try? JSONDecoder().decode(ArtworkFocus.self, from: data),
              decoded.x.isFinite, decoded.y.isFinite else {
            focusCache[key] = nil
            return nil
        }
        let clamped = ArtworkFocus(x: min(0.95, max(0.05, decoded.x)), y: min(0.95, max(0.05, decoded.y)))
        focusCache[key] = clamped
        return clamped
    }

    // MARK: ダウンロード済み動画・ローカル動画の判定（条件A＋スマートクロップ焦点）

    /// 条件A（ダウンロード済み動画）：
    /// 1) 表紙が未取得なら coverURL から高画質表紙を取得
    /// 2) 表紙があり単色・暗転でなければ表紙を維持し、表紙に対してスマートクロップ焦点を算出して保存
    /// 3) 表紙が未取得または単色・暗転なら、動画の複数時点から最良の高画質 1 コマを採用して焦点も保存
    func prepareForDownloadedVideo(file: URL, key: String, coverURL: String? = nil, duration: Double = 0) async {
        if !hasCover(for: key), let coverURL {
            await fetch(key: key, urlString: coverURL)
        }
        let coverPath = coverFile(key).path
        let existingCover = UIImage(contentsOfFile: coverPath)
        if let existingCover {
            let poor = await Task.detached(priority: .utility) { Self.isFlat(existingCover) }.value
            if !poor {
                await computeAndSaveFocus(for: existingCover, key: key)
                return
            }
        }
        guard let frame = await Self.frame(from: file, duration: duration) else {
            if let existingCover { await computeAndSaveFocus(for: existingCover, key: key) }
            return
        }
        if storeVideoFrame(frame, key: key) {
            await computeAndSaveFocus(for: frame, key: key)
        }
    }

    /// ローカル動画ファイルから、複数時点の最良 1 コマを作って残し、スマートクロップ焦点も保存する。
    @discardableResult
    func makeFrame(fromFile file: URL, key: String, duration: Double = 0, force: Bool = false) async -> Bool {
        if !force, hasVideoFrame(for: key) {
            if !hasFocus(for: key), let current = UIImage(contentsOfFile: videoFrameFile(key).path) {
                await computeAndSaveFocus(for: current, key: key)
            }
            return true
        }
        if !force, knownWithoutFrame(key) { return false }
        guard let image = await Self.frame(from: file, duration: duration) else {
            if let tracks = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video), tracks.isEmpty { markNoFrame(key) }
            return false
        }
        let ok = storeVideoFrame(image, key: key)
        if ok { await computeAndSaveFocus(for: image, key: key) }
        return ok
    }

    private func computeAndSaveFocus(for image: UIImage, key: String) async {
        guard let cg = image.cgImage else { return }
        let target = focusFile(key)
        let folder = focuses
        let computed = await Task.detached(priority: .utility) { () -> ArtworkFocus? in
            let focus = Self.detectFocus(for: cg)
            guard let data = try? JSONEncoder().encode(focus) else { return nil }
            do {
                try Self.ensureDirectory(folder)
                try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return focus
            } catch { return nil }
        }.value
        if let computed {
            focusCache[key] = computed
            revision += 1
        }
    }

    private func markNoFrame(_ key: String) {
        try? Self.ensureDirectory(videoFrames)
        FileManager.default.createFile(atPath: noFrameMarker(key).path, contents: Data())
    }

    private func storeVideoFrame(_ image: UIImage, key: String) -> Bool {
        guard Self.writeJPEG(image, side: 640, to: videoFrameFile(key), directory: videoFrames) else { return false }
        cache.removeObject(forKey: key as NSString)
        revision += 1
        return true
    }

    nonisolated private static func ensureDirectory(_ directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var folder = directory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
    }

    nonisolated private static func writeJPEG(_ image: UIImage, side: CGFloat, to file: URL, directory: URL) -> Bool {
        guard let jpeg = shrink(image, side: side).jpegData(compressionQuality: 0.84) else { return false }
        do {
            try ensureDirectory(directory)
            try jpeg.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { return false }
    }

    /// 複数時点の候補秒数（PC版 CandidateSeconds と同じ規則）。
    nonisolated static func candidateSeconds(duration: Double) -> [Double] {
        guard duration.isFinite, duration > 0 else { return [15, 30, 60] }
        if duration < 2 { return [0] }
        let maxSecond = max(1, floor(duration) - 1)
        var result: [Double] = []
        for ratio in [0.2, 0.35, 0.5, 0.65] {
            let value = max(1, min(maxSecond, floor(duration * ratio)))
            if !result.contains(value) { result.append(value) }
        }
        return result
    }

    /// 目標の場面（後方互換ヘルパー）。
    nonisolated static func targetSeconds(duration: Double) -> Double { duration > 0 ? min(60, max(1, duration * 0.3)) : 60 }

    /// 動画ファイルから複数時点を抽出し、単色・暗転を避けて最も見栄えの良い高画質 1 コマを選ぶ。
    nonisolated static func frame(from file: URL, duration: Double) async -> UIImage? {
        let asset = AVURLAsset(url: file)
        guard let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else { return nil }
        let measured = (try? await asset.load(.duration).seconds) ?? 0
        let length = duration > 0 ? duration : (measured.isFinite ? measured : 0)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 2, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)
        var bestImage: UIImage?
        var bestScore: Double = -1
        for seconds in candidateSeconds(duration: length) {
            if length > 0, seconds >= length { continue }
            guard let result = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else { continue }
            let image = UIImage(cgImage: result.image)
            let quality = frameQuality(image)
            guard !quality.flat else { continue }
            if quality.score > bestScore {
                bestScore = quality.score
                bestImage = image
            }
        }
        return bestImage
    }

    /// 一色・極端な暗転・白飛びか判定し、見栄えのスコアも返す（PC版 FrameQuality と同じ規則）。
    nonisolated static func frameQuality(_ image: UIImage) -> (flat: Bool, score: Double) {
        guard let cg = image.cgImage else { return (true, 0) }
        let width = 32, height = 18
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
        var sum = 0.0, sum2 = 0.0, minL = 255.0, maxL = 0.0, satSum = 0.0
        for i in 0..<count {
            let o = i * 4
            let r = Double(rgba[o]), g = Double(rgba[o + 1]), b = Double(rgba[o + 2])
            let l = 0.299 * r + 0.587 * g + 0.114 * b
            luma[i] = l
            sum += l; sum2 += l * l
            if l < minL { minL = l }
            if l > maxL { maxL = l }
            satSum += (max(r, max(g, b)) - min(r, min(g, b))) / 255.0
        }
        let mean = sum / Double(count)
        let std = max(0.0, sum2 / Double(count) - mean * mean).squareRoot()
        let range = maxL - minL
        let poor = (std < 6 && range < 48) || (mean < 18 && std < 14) || (mean > 240 && std < 14)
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
        let score = ((edgeSum / Double(count)) * 140.0 + (satSum / Double(count)) * 45.0 + min(std, 65.0) * 0.8) * bright
        return (false, score)
    }

    /// 一色・暗転・白飛びの画像か（何の動画か分からない場面を避ける）。
    nonisolated static func isFlat(_ image: UIImage) -> Bool {
        frameQuality(image).flat
    }

    // MARK: 顔・注目点スマートクロップ（iOS Vision 併用＋共通軽量アルゴリズム）

    /// Vision（実写顔 → AttentionBasedSaliency）を優先し、未検出・失敗時は PC 版と共通の軽量スマートクロップへフォールバックする。
    nonisolated static func detectFocus(for cgImage: CGImage) -> ArtworkFocus {
        if let vision = visionFocus(for: cgImage) { return vision }
        return heuristicFocus(for: cgImage)
    }

    nonisolated private static func visionFocus(for cgImage: CGImage) -> ArtworkFocus? {
        let faceRequest = VNDetectFaceRectanglesRequest()
        let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([faceRequest, saliencyRequest])
        } catch {
            return nil
        }
        if let faces = faceRequest.results, !faces.isEmpty {
            // 複数顔があるときは面積と上寄り中央への近さで主役顔を選ぶ
            let best = faces.max { a, b in
                let areaA = Double(a.boundingBox.width * a.boundingBox.height)
                let areaB = Double(b.boundingBox.width * b.boundingBox.height)
                return areaA < areaB
            }
            if let box = best?.boundingBox {
                return ArtworkFocus(
                    x: min(0.95, max(0.05, Double(box.midX))),
                    y: min(0.95, max(0.05, 1.0 - Double(box.midY)))
                )
            }
        }
        if let objects = saliencyRequest.results?.first?.salientObjects, !objects.isEmpty {
            let best = objects.max { a, b in
                Double(a.confidence) * Double(a.boundingBox.width * a.boundingBox.height)
                    < Double(b.confidence) * Double(b.boundingBox.width * b.boundingBox.height)
            }
            if let box = best?.boundingBox {
                return ArtworkFocus(
                    x: min(0.95, max(0.05, Double(box.midX))),
                    y: min(0.95, max(0.05, 1.0 - Double(box.midY)))
                )
            }
        }
        return nil
    }

    /// PC版 SmartFocus と同等の軽量ヒューリスティック（エッジ・彩度・肌色近似・上部バイアス）。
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
            let yEdge = ny < 0.06 || ny > 0.90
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
                let border = (yEdge || nx < 0.08 || nx > 0.92) ? 0.35 : 1.0
                weight[i] = (edge * 1.4 + sat * 0.7 + skin) * border * upperBias
            }
        }
        let win = max(2, Int((Double(min(width, height)) * 0.5).rounded()))
        var bestScore = 0.0
        var bestX = Double(width - win) / 2.0
        var bestY = Double(height - win) / 2.0
        for y in 0...(height - win) {
            for x in 0...(width - win) {
                var sum = 0.0
                for dy in 0..<win {
                    let row = (y + dy) * width + x
                    for dx in 0..<win { sum += weight[row + dx] }
                }
                let cx = (Double(x) + Double(win) / 2.0) / Double(width)
                let cy = (Double(y) + Double(win) / 2.0) / Double(height)
                let tieBreak = 1.0 - 0.06 * hypot(cx - 0.5, cy - 0.42)
                let score = sum * tieBreak
                if score > bestScore {
                    bestScore = score
                    bestX = Double(x)
                    bestY = Double(y)
                }
            }
        }
        guard bestScore > 1e-6 else { return .center }
        return ArtworkFocus(
            x: min(0.95, max(0.05, (bestX + Double(win) / 2.0) / Double(width))),
            y: min(0.95, max(0.05, (bestY + Double(win) / 2.0) / Double(height)))
        )
    }

    // MARK: 表紙（基本のサムネイル）

    /// 高画質の表紙を取得して保存する（すでにあれば何もしない）。失敗しても、曲の保存・再生には影響しない。
    func fetch(key: String, urlString: String?) async {
        guard let urlString, let url = URL(string: urlString), Self.isAllowed(url), !hasCover(for: key), !inFlight.contains(key) else { return }
        inFlight.insert(key)
        defer { inFlight.remove(key) }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        let config = configuration
        let target = coverFile(key)
        let folder = covers
        let saved = await Task.detached(priority: .utility) { () -> Bool in
            guard let data = await Self.download(request, configuration: config, limit: Self.limit),
                  let image = UIImage(data: data) else { return false }
            return Self.writeJPEG(image, side: 640, to: target, directory: folder)
        }.value
        if saved {
            cache.removeObject(forKey: key as NSString)
            revision += 1
        }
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

    nonisolated private static func shrink(_ image: UIImage, side: CGFloat) -> UIImage {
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
