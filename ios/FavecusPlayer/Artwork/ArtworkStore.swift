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
    @Published var revision = 0
    let covers: URL      // 高画質の表紙画像（基本）
    private let videoFrames: URL // ダウンロード済み動画・ローカル動画から条件Aで採用した高画質フレーム
    private let frames: URL      // 旧版（videoshot 等）の保存先（フォールバック読取のみ維持）
    private let focuses: URL     // ダウンロード済み動画・ローカル動画のスマートクロップ焦点（JSON）
    let configuration: URLSessionConfiguration
    var inFlight: [String: Task<Void, Never>] = [:]
    private let cache = NSCache<NSString, UIImage>()
    private let thumbnailCache = NSCache<NSString, UIImage>()
    var existingImageKeys: Set<String> = []
    private var missingImageKeys: Set<String> = []
    private var focusCache: [String: ArtworkFocus?] = [:]
    private var thumbnailInFlight: Set<String> = []
    private var thumbnailReloadNeeded: Set<String> = []
    private var thumbnailPendingQueue: [String] = []
    private var thumbnailPendingSet: Set<String> = []
    private var thumbnailActiveCount = 0
    var cacheEpoch = 0
    private var keyEpochs: [String: Int] = [:]
    private let maxConcurrentThumbnailDecodes = 3
    private let maxPendingThumbnailDecodes = 80
    nonisolated static let maxSavedSide: CGFloat = 1920
    nonisolated static let listThumbnailMaxPixel: CGFloat = 320
    nonisolated static let limit = 4 * 1024 * 1024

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

    /// 配信先（サムネイル）として許可するURL（PC版 thumbnail.cjs と一致）。
    nonisolated static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil, let host = url.host?.lowercased() else { return false }
        return host == "hdslb.com" || host.hasSuffix(".hdslb.com") || host == "bilibili.com" || host.hasSuffix(".bilibili.com")
    }

    private static func name(_ key: String) -> String {
        var out = ""
        out.reserveCapacity(key.count)
        for ch in key { out.append(ch.isLetter || ch.isNumber ? ch : "_") }
        return out
    }
    func coverFile(_ key: String) -> URL { covers.appendingPathComponent(Self.name(key) + ".jpg") }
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
        Self.computeCacheSummary(directories: [covers, videoFrames, frames, focuses])
    }

    /// メインスレッドを塞がずバックグラウンドでキャッシュ件数・容量を集計する（P1-27）。
    func cacheSummaryAsync() async -> (files: Int, bytes: Int64) {
        let dirs = [covers, videoFrames, frames, focuses]
        return await Task.detached(priority: .utility) {
            Self.computeCacheSummary(directories: dirs)
        }.value
    }

    nonisolated private static func computeCacheSummary(directories: [URL]) -> (files: Int, bytes: Int64) {
        let allowedExtensions: Set<String> = ["jpg", "json", "none"]
        let manager = FileManager.default
        var files = 0
        var bytes: Int64 = 0
        for dir in directories {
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

    func invalidateMemoryCache(for key: String) {
        keyEpochs[key, default: 0] += 1
        cache.removeObject(forKey: key as NSString)
        thumbnailCache.removeObject(forKey: key as NSString)
        existingImageKeys.remove(key)
        missingImageKeys.remove(key)
        thumbnailPendingSet.remove(key)
        if thumbnailInFlight.contains(key) {
            thumbnailReloadNeeded.insert(key)
        }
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
        thumbnailReloadNeeded.removeAll()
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
        if thumbnailInFlight.contains(key) {
            // 実行中のデコードが古いエポックだった場合は完了後に再デコードさせる（P1-24）。
            thumbnailReloadNeeded.insert(key)
            return
        }
        if thumbnailPendingSet.contains(key) { return }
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
                let needsReload = self.thumbnailReloadNeeded.remove(key) != nil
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
                } else if needsReload {
                    self.enqueueThumbnailDecode(key: key)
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
            // Optional 値辞書で subscript = nil はキー削除になるため updateValue(nil, forKey:) でネガティブキャッシュする（P1-24）。
            focusCache.updateValue(nil, forKey: key)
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

    nonisolated static func writeJPEG(_ image: UIImage, side: CGFloat, to file: URL, directory: URL) -> Bool {
        guard let jpeg = shrink(image, side: side).jpegData(compressionQuality: 0.84) else { return false }
        do {
            try ensureDirectory(directory)
            try jpeg.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { return false }
    }
}
