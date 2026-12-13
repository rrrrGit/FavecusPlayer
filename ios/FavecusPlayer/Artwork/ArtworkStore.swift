import AVFoundation
import Foundation
import ImageIO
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
    private var inFlight: [String: Task<Void, Never>] = [:]
    private let cache = NSCache<NSString, UIImage>()
    private let thumbnailCache = NSCache<NSString, UIImage>()
    private var existingImageKeys: Set<String> = []
    private var missingImageKeys: Set<String> = []
    private var focusCache: [String: ArtworkFocus?] = [:]
    private var thumbnailInFlight: Set<String> = []
    private var thumbnailPendingQueue: [String] = []
    private var thumbnailPendingSet: Set<String> = []
    private var thumbnailActiveCount = 0
    private var cacheEpoch = 0
    private var keyEpochs: [String: Int] = [:]
    private let maxConcurrentThumbnailDecodes = 3
    private let maxPendingThumbnailDecodes = 80
    nonisolated static let maxSavedSide: CGFloat = 1920
    nonisolated static let listThumbnailMaxPixel: CGFloat = 320
    nonisolated private static let limit = 4 * 1024 * 1024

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
        cache.totalCostLimit = 64 * 1024 * 1024 // 1920px デコード画像のメモリ上限（64 MB）
        thumbnailCache.countLimit = 400
        thumbnailCache.totalCostLimit = 24 * 1024 * 1024 // 一覧用の縮小サムネイル上限（24 MB）
    }

    /// 配信先（サムネイル）として許可するURL。
    nonisolated static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil, let host = url.host?.lowercased() else { return false }
        return host == "hdslb.com" || host.hasSuffix(".hdslb.com")
    }

    private static func name(_ key: String) -> String {
        var out = ""
        out.reserveCapacity(key.count)
        for ch in key { out.append(ch.isLetter || ch.isNumber ? ch : "_") }
        return out
    }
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

    /// アプリ管理下のサムネイルキャッシュ（covers / video-frames / 旧 frames / focus）の件数と合計容量を返す。
    func cacheSummary() -> (files: Int, bytes: Int64) {
        let allowedExtensions: Set<String> = ["jpg", "json", "none"]
        let manager = FileManager.default
        var files = 0
        var bytes: Int64 = 0
        for dir in [covers, videoFrames, frames, focuses] {
            guard let items = try? manager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: []
            ) else { continue }
            for url in items {
                guard allowedExtensions.contains(url.pathExtension.lowercased()),
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true else { continue }
                files += 1
                bytes += Int64(values.fileSize ?? 0)
            }
        }
        return (files, bytes)
    }

    /// リスト単位で更新するときは、対象曲のキーから求めた画像だけを削除する。
    func clearArtwork(for key: String) async {
        inFlight[key]?.cancel()
        await inFlight[key]?.value
        guard !Task.isCancelled else { return }
        for file in [coverFile(key), videoFrameFile(key), frameFile(key), focusFile(key),
                     noFrameMarker(key), frameFile(key).deletingPathExtension().appendingPathExtension("none")] {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            try? FileManager.default.removeItem(at: file)
        }
        invalidateMemoryCache(for: key)
        focusCache.removeValue(forKey: key)
        revision += 1
    }

    private func invalidateMemoryCache(for key: String) {
        keyEpochs[key, default: 0] += 1
        cache.removeObject(forKey: key as NSString)
        thumbnailCache.removeObject(forKey: key as NSString)
        existingImageKeys.remove(key)
        missingImageKeys.remove(key)
        thumbnailPendingSet.remove(key)
    }

    /// 古い低画質画像（旧 frames/ を含む）とキャッシュ済みサムネイル・焦点をすべて安全に削除する。
    /// アプリ管理下の拡張子（.jpg / .json / .none）の通常ファイルのみを削除し、曲本体やメディアファイルには触れない。
    @discardableResult
    func clearAll() -> (files: Int, bytes: Int64) {
        for task in inFlight.values { task.cancel() }
        inFlight.removeAll()
        let allowedExtensions: Set<String> = ["jpg", "json", "none"]
        let manager = FileManager.default
        var removedFiles = 0
        var removedBytes: Int64 = 0
        for dir in [covers, videoFrames, frames, focuses] {
            guard let items = try? manager.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey],
                options: []
            ) else { continue }
            for url in items {
                guard allowedExtensions.contains(url.pathExtension.lowercased()),
                      let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      values.isRegularFile == true,
                      values.isSymbolicLink != true else { continue }
                let size = Int64(values.fileSize ?? 0)
                if (try? manager.removeItem(at: url)) != nil {
                    removedFiles += 1
                    removedBytes += size
                }
            }
        }
        cacheEpoch += 1
        keyEpochs.removeAll()
        cache.removeAllObjects()
        thumbnailCache.removeAllObjects()
        existingImageKeys.removeAll()
        missingImageKeys.removeAll()
        focusCache.removeAll()
        thumbnailPendingQueue.removeAll()
        thumbnailPendingSet.removeAll()
        revision += 1
        return (removedFiles, removedBytes)
    }

    private static func imageCost(_ image: UIImage) -> Int {
        let w = Int(image.size.width * image.scale)
        let h = Int(image.size.height * image.scale)
        return max(1, w * h * 4)
    }

    func image(for key: String?) -> UIImage? {
        guard let key else { return nil }
        if let cached = cache.object(forKey: key as NSString) { return cached }
        if missingImageKeys.contains(key) { return nil }
        guard let image = UIImage(contentsOfFile: videoFrameFile(key).path)
            ?? UIImage(contentsOfFile: coverFile(key).path)
            ?? UIImage(contentsOfFile: frameFile(key).path) else {
            missingImageKeys.insert(key)
            existingImageKeys.remove(key)
            return nil
        }
        existingImageKeys.insert(key)
        cache.setObject(image, forKey: key as NSString, cost: Self.imageCost(image))
        return image
    }

    /// メモリキャッシュまたはディスク上にサムネイル画像があるかを軽量に判定する（ファイル有無の結果をメモリ保持）。
    func hasKnownImage(for key: String?) -> Bool {
        guard let key else { return false }
        if thumbnailCache.object(forKey: key as NSString) != nil || cache.object(forKey: key as NSString) != nil {
            return true
        }
        if missingImageKeys.contains(key) { return false }
        if existingImageKeys.contains(key) { return true }
        if hasImage(for: key) {
            existingImageKeys.insert(key)
            return true
        }
        missingImageKeys.insert(key)
        return false
    }

    /// 一覧表示用の縮小サムネイルを返す。未キャッシュ時はメインスレッドでフル画像を展開せず、非同期デコードを予約して nil を返す。
    func thumbnailImage(for key: String?) -> UIImage? {
        guard let key else { return nil }
        if let cached = thumbnailCache.object(forKey: key as NSString) { return cached }
        if let full = cache.object(forKey: key as NSString) { return full }
        if missingImageKeys.contains(key) { return nil }
        enqueueThumbnailDecode(key: key)
        return nil
    }

    private func enqueueThumbnailDecode(key: String) {
        if thumbnailInFlight.contains(key) || thumbnailPendingSet.contains(key) { return }
        if thumbnailPendingQueue.count >= maxPendingThumbnailDecodes, let dropped = thumbnailPendingQueue.first {
            thumbnailPendingQueue.removeFirst()
            thumbnailPendingSet.remove(dropped)
        }
        thumbnailPendingQueue.append(key)
        thumbnailPendingSet.insert(key)
        pumpThumbnailDecodes()
    }

    private func pumpThumbnailDecodes() {
        while thumbnailActiveCount < maxConcurrentThumbnailDecodes, !thumbnailPendingQueue.isEmpty {
            // 高速スクロール時は直近に表示領域へ入った末尾の項目を優先する
            let key = thumbnailPendingQueue.removeLast()
            guard thumbnailPendingSet.remove(key) != nil else { continue }
            if thumbnailCache.object(forKey: key as NSString) != nil || missingImageKeys.contains(key) || thumbnailInFlight.contains(key) {
                continue
            }
            let candidates = [videoFrameFile(key), coverFile(key), frameFile(key)]
            let globalEpoch = cacheEpoch
            let itemEpoch = keyEpochs[key, default: 0]
            thumbnailInFlight.insert(key)
            thumbnailActiveCount += 1
            Task { @MainActor [weak self] in
                let decoded = await Task.detached(priority: .utility) {
                    Self.decodeDownsampled(urls: candidates, maxPixel: Self.listThumbnailMaxPixel)
                }.value
                guard let self else { return }
                self.thumbnailInFlight.remove(key)
                self.thumbnailActiveCount = max(0, self.thumbnailActiveCount - 1)
                if self.cacheEpoch == globalEpoch, self.keyEpochs[key, default: 0] == itemEpoch {
                    if let decoded {
                        self.existingImageKeys.insert(key)
                        self.missingImageKeys.remove(key)
                        self.thumbnailCache.setObject(decoded, forKey: key as NSString, cost: Self.imageCost(decoded))
                        self.revision += 1
                    } else {
                        self.existingImageKeys.remove(key)
                        self.missingImageKeys.insert(key)
                    }
                }
                self.pumpThumbnailDecodes()
            }
        }
    }

    nonisolated static func decodeDownsampled(urls: [URL], maxPixel: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, Int(maxPixel.rounded()))
        ]
        for url in urls {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                continue
            }
            return UIImage(cgImage: cgImage)
        }
        return nil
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

    /// 正常な既存表紙の高画質アドバンテージ（PC版 COVER_BONUS と同値）。
    nonisolated static let coverBonus: Double = 15.0

    struct ImageAnalysis: Sendable {
        var flat: Bool
        var baseScore: Double
        var faceBonus: Double
        var totalScore: Double
        var hasFace: Bool
        var isPillarbox: Bool
        var focus: ArtworkFocus
    }

    // MARK: ダウンロード済み動画・ローカル動画の判定（案A：表紙評価＋2段階探索＋スマートクロップ焦点）

    /// 案A（ダウンロード済み動画・PC版と同一方針）：
    /// 1) 表紙が未取得なら coverURL から高画質表紙（1920px上限）を取得
    /// 2) 既存表紙を評価し、正常かつ「アニメ顔あり」または「中央1:1ジャケット」なら動画探索せず既存表紙と焦点を維持
    /// 3) 表紙なし・不良・または「顔なし＆非ジャケット表紙」なら動画の2段階探索（6→12候補）で最良の秒数 t を決定し、
    ///    既存表紙（正常時は高画質ボーナス+15）と点数勝負する。
    /// 4) 動画のコマが勝った場合、保存画質より高画質な DASH ストリーム（最大1080p）があれば
    ///    その t 秒の 1 セグメントだけを Range 取得して 1920px 上限で保存する（不可時はローカル動画フレームへフォールバック）。
    func prepareForDownloadedVideo(
        file: URL,
        key: String,
        coverURL: String? = nil,
        duration: Double = 0,
        videoHeight: Int = 0,
        thumbnailVideo: ThumbnailVideoStream? = nil,
        referer: String? = nil
    ) async {
        if !hasCover(for: key), let coverURL {
            await fetch(key: key, urlString: coverURL)
        }
        let coverPath = coverFile(key).path
        let coverAnalysis: ImageAnalysis? = await Task.detached(priority: .utility) {
            guard let existingCover = UIImage(contentsOfFile: coverPath) else { return nil }
            return Self.analyzeImage(existingCover)
        }.value
        if let coverAnalysis, !coverAnalysis.flat, (coverAnalysis.hasFace || coverAnalysis.isPillarbox) {
            await saveFocus(coverAnalysis.focus, key: key)
            return
        }

        let picked = await Self.bestFrame(from: file, duration: duration)
        let winsCover: Bool
        if let coverAnalysis, !coverAnalysis.flat {
            winsCover = picked.map { $0.analysis.totalScore > coverAnalysis.totalScore + Self.coverBonus } ?? false
            if !winsCover {
                await saveFocus(coverAnalysis.focus, key: key)
                return
            }
        } else {
            winsCover = picked != nil
        }

        guard winsCover, let picked else {
            if let coverAnalysis { await saveFocus(coverAnalysis.focus, key: key) }
            return
        }

        var chosenImage = picked.image
        var chosenFocus = picked.analysis.focus
        if let tv = thumbnailVideo, tv.height > videoHeight {
            let config = configuration
            let targetSec = picked.seconds
            let upgraded = await Task.detached(priority: .utility) { () -> (UIImage, ArtworkFocus)? in
                guard let hiRes = await DashFrameFetcher.fetchFrame(stream: tv, referer: referer, seconds: targetSec, maxSide: Self.maxSavedSide, configuration: config) else { return nil }
                let info = Self.analyzeImage(hiRes)
                return info.flat ? nil : (hiRes, info.focus)
            }.value
            if let upgraded {
                chosenImage = upgraded.0
                chosenFocus = upgraded.1
            }
        }
        if await storeVideoFrame(chosenImage, key: key) {
            await saveFocus(chosenFocus, key: key)
        }
    }

    /// 案2（音声のみ保存・PC版と同一方針）：
    /// 1) 表紙が未取得なら coverURL から高画質表紙（1920px上限）を取得
    /// 2) 既存表紙が正常（!flat）なら追加通信ゼロで表紙と焦点を維持
    /// 3) 表紙が未取得・不良（単色・暗転・白飛び等）のときだけ、代表 3 時点を 1080p DASH から Range 取得して最良 1 コマを保存する。
    func prepareForDownloadedAudio(
        key: String,
        coverURL: String? = nil,
        duration: Double = 0,
        thumbnailVideo: ThumbnailVideoStream? = nil,
        referer: String? = nil
    ) async {
        if !hasCover(for: key), let coverURL {
            await fetch(key: key, urlString: coverURL)
        }
        let coverPath = coverFile(key).path
        let coverAnalysis: ImageAnalysis? = await Task.detached(priority: .utility) {
            guard let existingCover = UIImage(contentsOfFile: coverPath) else { return nil }
            return Self.analyzeImage(existingCover)
        }.value
        if let coverAnalysis, !coverAnalysis.flat {
            await saveFocus(coverAnalysis.focus, key: key)
            return
        }
        guard let tv = thumbnailVideo else { return }
        let config = configuration
        let picked = await Task.detached(priority: .utility) { () -> (UIImage, ArtworkFocus)? in
            let times = DashFrameFetcher.representativeSeconds(duration: duration)
            let frames = await DashFrameFetcher.fetchFrames(stream: tv, referer: referer, secondsList: times, maxSide: Self.maxSavedSide, configuration: config)
            var best: (image: UIImage, analysis: ImageAnalysis)?
            for item in frames {
                let info = Self.analyzeImage(item.image)
                guard !info.flat else { continue }
                if best == nil || info.totalScore > best!.analysis.totalScore {
                    best = (item.image, info)
                }
            }
            return best.map { ($0.image, $0.analysis.focus) }
        }.value
        if let picked, await storeVideoFrame(picked.0, key: key) {
            await saveFocus(picked.1, key: key)
        }
    }

    /// ローカル動画ファイルから、2段階探索の最良 1 コマを作って残し、スマートクロップ焦点も保存する。
    @discardableResult
    func makeFrame(fromFile file: URL, key: String, duration: Double = 0, force: Bool = false) async -> Bool {
        if !force, hasVideoFrame(for: key) {
            if !hasFocus(for: key) {
                let framePath = videoFrameFile(key).path
                let computed = await Task.detached(priority: .utility) { () -> ArtworkFocus? in
                    guard let cg = UIImage(contentsOfFile: framePath)?.cgImage else { return nil }
                    return Self.detectFocus(for: cg)
                }.value
                if let computed { await saveFocus(computed, key: key) }
            }
            return true
        }
        if !force, knownWithoutFrame(key) { return false }
        guard let picked = await Self.bestFrame(from: file, duration: duration) else {
            if let tracks = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video), tracks.isEmpty { markNoFrame(key) }
            return false
        }
        let ok = await storeVideoFrame(picked.image, key: key)
        if ok { await saveFocus(picked.analysis.focus, key: key) }
        return ok
    }

    private func saveFocus(_ focus: ArtworkFocus, key: String) async {
        let target = focusFile(key)
        let folder = focuses
        let ok = await Task.detached(priority: .utility) { () -> Bool in
            guard let data = try? JSONEncoder().encode(focus) else { return false }
            do {
                try Self.ensureDirectory(folder)
                try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                return true
            } catch { return false }
        }.value
        if ok {
            focusCache[key] = focus
            revision += 1
        }
    }

    private func markNoFrame(_ key: String) {
        try? Self.ensureDirectory(videoFrames)
        FileManager.default.createFile(atPath: noFrameMarker(key).path, contents: Data())
    }

    private func storeVideoFrame(_ image: UIImage, key: String) async -> Bool {
        let target = videoFrameFile(key)
        let folder = videoFrames
        let ok = await Task.detached(priority: .utility) {
            Self.writeJPEG(image, side: Self.maxSavedSide, to: target, directory: folder)
        }.value
        guard ok else { return false }
        invalidateMemoryCache(for: key)
        existingImageKeys.insert(key)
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
        var foundFace = false

        func evaluate(_ list: [Double]) async {
            for seconds in list {
                if length > 0, seconds >= length { continue }
                guard let result = try? await generator.image(at: CMTime(seconds: seconds, preferredTimescale: 600)) else { continue }
                let image = UIImage(cgImage: result.image)
                let analysis = analyzeImage(image)
                guard !analysis.flat else { continue }
                if analysis.hasFace { foundFace = true }
                if best == nil || analysis.totalScore > best!.analysis.totalScore {
                    best = (image, analysis, seconds)
                }
            }
        }

        await evaluate(stages.stage1)
        if !foundFace, !stages.stage2.isEmpty {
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

    /// 1枚の画像を PC 版 AnalyzeImage と同一基準で解析する（基本品質・中央ジャケット保護・LBPアニメ顔・焦点）。
    nonisolated static func analyzeImage(_ image: UIImage) -> ImageAnalysis {
        let quality = frameQuality(image)
        guard !quality.flat, let cg = image.cgImage else {
            return ImageAnalysis(flat: true, baseScore: 0, faceBonus: 0, totalScore: 0, hasFace: false, isPillarbox: false, focus: .center)
        }
        guard let rendered = AnimeFaceDetector.renderRGBA(cgImage: cg, maxSide: 256) else {
            let fallbackFocus = detectFocus(for: cg)
            return ImageAnalysis(flat: false, baseScore: quality.score, faceBonus: 0, totalScore: quality.score, hasFace: false, isPillarbox: false, focus: fallbackFocus)
        }
        let isPillarbox = AnimeFaceDetector.detectCenterPillarbox(rgba: rendered.rgba, width: rendered.width, height: rendered.height)
        let faces = AnimeFaceDetector.detectFaces(rgba: rendered.rgba, width: rendered.width, height: rendered.height)
        let faceBonus = AnimeFaceDetector.faceBonus(for: faces)
        let focus: ArtworkFocus
        if isPillarbox {
            focus = .center
        } else if let ff = AnimeFaceDetector.faceFocus(for: faces, imgWidth: cg.width, imgHeight: cg.height) {
            focus = ff
        } else if let vf = visionFaceFocus(for: cg) {
            focus = vf
        } else {
            focus = heuristicFocus(for: cg)
        }
        return ImageAnalysis(
            flat: false,
            baseScore: quality.score,
            faceBonus: faceBonus,
            totalScore: quality.score + faceBonus,
            hasFace: !faces.isEmpty,
            isPillarbox: isPillarbox,
            focus: focus
        )
    }

    /// 一色・極端な暗転・白飛び・ぼかしグラデーション・中央本編無地か判定し、見栄えのスコアも返す（PC版 FrameQuality と同じ規則）。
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
        // 隅のロゴ・透かしを除いた内側エリアの輪郭密度（ぼかし・白フェード表紙の検出用）
        let x0 = max(1, Int(floor(Double(width) * 0.10)))
        let x1 = min(width - 1, Int(ceil(Double(width) * 0.90)))
        let y0 = max(1, Int(floor(Double(height) * 0.15)))
        let y1 = min(height - 1, Int(ceil(Double(height) * 0.88)))
        var innerEdgeSum = 0.0, sharpCount = 0, innerCount = 0
        for y in y0..<y1 {
            for x in x0..<x1 {
                let i = y * width + x
                let g = abs(luma[i + 1] - luma[i - 1]) * 0.5 + abs(luma[i + width] - luma[i - width]) * 0.5
                innerEdgeSum += g
                if g >= 15.0 { sharpCount += 1 }
                innerCount += 1
            }
        }
        let interiorEdge = innerCount > 0 ? innerEdgeSum / Double(innerCount) : 255.0
        let sharpRatio = innerCount > 0 ? Double(sharpCount) / Double(innerCount) : 1.0
        // 左右4:3黒帯・装飾帯を除いた中央本編エリア（x:18%..82%, y:15%..85%）の無地判定
        let cx0 = max(1, Int(floor(Double(width) * 0.18)))
        let cx1 = min(width - 1, Int(ceil(Double(width) * 0.82)))
        let cy0 = max(1, Int(floor(Double(height) * 0.15)))
        let cy1 = min(height - 1, Int(ceil(Double(height) * 0.85)))
        var cSum = 0.0, cSum2 = 0.0, cEdge = 0.0, cCnt = 0
        for y in cy0..<cy1 {
            for x in cx0..<cx1 {
                let i = y * width + x
                let l = luma[i]
                cSum += l; cSum2 += l * l
                cEdge += abs(luma[i + 1] - luma[i - 1]) * 0.5 + abs(luma[i + width] - luma[i - width]) * 0.5
                cCnt += 1
            }
        }
        let cMean = cCnt > 0 ? cSum / Double(cCnt) : 128.0
        let centerStd = cCnt > 0 ? max(0.0, cSum2 / Double(cCnt) - cMean * cMean).squareRoot() : 255.0
        let centerEdge = cCnt > 0 ? cEdge / Double(cCnt) : 255.0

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
        let score = ((edgeSum / Double(count)) * 140.0 + (satSum / Double(count)) * 45.0 + min(std, 65.0) * 0.8) * bright
        if score < 12.0 { return (true, 0) }
        return (false, score)
    }

    /// 一色・暗転・白飛びの画像か（何の動画か分からない場面を避ける）。
    nonisolated static func isFlat(_ image: UIImage) -> Bool {
        frameQuality(image).flat
    }

    // MARK: 顔・注目点スマートクロップ（PC版と共通のLBPアニメ顔検出＋中央ジャケット保護＋フォールバック）

    /// 優先順（PC版と統一）：
    /// 1) 中央1:1ジャケット＋左右ぼかし帯なら中央維持
    /// 2) 共通 lbpcascade_animeface.json によるLBPアニメ顔検出
    /// 3) アニメ顔0件時のみ Vision 実写顔検出 → PC版と同一の正方形窓ヒューリスティック
    nonisolated static func detectFocus(for cgImage: CGImage) -> ArtworkFocus {
        if let rendered = AnimeFaceDetector.renderRGBA(cgImage: cgImage, maxSide: 256) {
            if AnimeFaceDetector.detectCenterPillarbox(rgba: rendered.rgba, width: rendered.width, height: rendered.height) {
                return .center
            }
            let faces = AnimeFaceDetector.detectFaces(rgba: rendered.rgba, width: rendered.width, height: rendered.height)
            if let focus = AnimeFaceDetector.faceFocus(for: faces, imgWidth: cgImage.width, imgHeight: cgImage.height) {
                return focus
            }
        }
        if let visionFace = visionFaceFocus(for: cgImage) { return visionFace }
        return heuristicFocus(for: cgImage)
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
        let task = Task { @MainActor [weak self] in
            let saved = await Task.detached(priority: .utility) { () -> Bool in
                guard let data = await Self.download(request, configuration: config, limit: Self.limit),
                      let image = UIImage(data: data) else { return false }
                return Self.writeJPEG(image, side: Self.maxSavedSide, to: target, directory: folder)
            }.value
            guard let self else { return }
            if saved {
                self.invalidateMemoryCache(for: key)
                self.existingImageKeys.insert(key)
                self.revision += 1
            }
            self.inFlight.removeValue(forKey: key)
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
