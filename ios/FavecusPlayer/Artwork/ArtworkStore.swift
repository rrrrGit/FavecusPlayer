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

/// 曲のサムネイル（表紙優先・1曲1枚キャッシュ統一・PC版と統一）。
/// ・採用したサムネイルは1曲につき covers/ の1枚（最大1920px JPEG）のみ保存し、1:1枠は表示時に中央の一定座標で切り抜く。
/// ・ダウンロード済み動画／ローカル動画（条件A）：表紙が未取得・単色・暗転・弱い構図のとき動画の複数時点から最良の1コマを採用し、covers/ の1枚へ上書き統合する。
/// ・旧版で残った video-frames/・frames/・focus/ は安全に整理・統合し、曲本体やメディアファイルには触れない。
@MainActor
final class ArtworkStore: ObservableObject {
    /// 画像が変わったときに増える（画面の再描画用）。
    @Published var revision = 0
    let covers: URL      // 採用済みサムネイル画像（1曲1枚の正本）
    private let videoFrames: URL // 旧版の動画フレーム保存先（移行・フォールバック読取と .none マーカー用）
    private let frames: URL      // 旧版（videoshot 等）の保存先（フォールバック読取・整理用）
    private let focuses: URL     // 旧版のスマートクロップ焦点保存先（整理・削除用）
    private let stateFile: URL   // 動画サムネイル評価済みキーを集約する単一メタデータ（曲別ファイルを作らない）
    private var improvedKeys: Set<String> = []
    private var legacyConsolidated = false
    let configuration: URLSessionConfiguration
    var inFlight: [String: Task<Void, Never>] = [:]
    private let cache = NSCache<NSString, UIImage>()
    private let thumbnailCache = NSCache<NSString, UIImage>()
    var existingImageKeys: Set<String> = []
    private var missingImageKeys: Set<String> = []
    private var thumbnailInFlight: Set<String> = []
    private var thumbnailReloadNeeded: Set<String> = []
    private var thumbnailPendingQueue: [String] = []
    private var thumbnailPendingSet: Set<String> = []
    private var thumbnailActiveCount = 0
    var cacheEpoch = 0
    private var keyEpochs: [String: Int] = [:]
    private let maxConcurrentThumbnailDecodes = 6
    private let maxPendingThumbnailDecodes = 120
    /// 一覧の行・再生キュー用の、小さいサムネイルの読み込み。
    private(set) lazy var rows: RowThumbnailLoader = RowThumbnailLoader { [weak self] key in
        guard let self else { return [] }
        return [self.videoFrameFile(key), self.coverFile(key), self.frameFile(key)]
    }
    nonisolated static let maxSavedSide: CGFloat = 1920
    nonisolated static let listThumbnailMaxPixel: CGFloat = 320
    nonisolated static let limit = 4 * 1024 * 1024
    nonisolated static let strongFaceThreshold: Double = 42.0

    /// directory：採用済みサムネイルの保存先。旧版フォルダのフォールバック参照・統合にも使う。
    init(directory: URL, configuration: URLSessionConfiguration = .ephemeral) {
        covers = directory
        let base = directory.deletingLastPathComponent()
        videoFrames = base.appendingPathComponent("video-frames", isDirectory: true)
        frames = base.appendingPathComponent("frames", isDirectory: true)
        focuses = base.appendingPathComponent("focus", isDirectory: true)
        stateFile = base.appendingPathComponent("artwork-state.json")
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
        improvedKeys = Self.loadImprovedKeys(from: stateFile)
    }

    private struct StateDocument: Codable {
        var version: Int
        var improvedKeys: [String]
    }

    private static func loadImprovedKeys(from url: URL) -> Set<String> {
        guard let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(StateDocument.self, from: data),
              doc.version == 1 else { return [] }
        return Set(doc.improvedKeys)
    }

    private func persistImprovedKeys() {
        let keys = Array(improvedKeys).sorted()
        let url = stateFile
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(StateDocument(version: 1, improvedKeys: keys)) else { return }
            try? Self.ensureDirectory(url.deletingLastPathComponent())
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func markVideoImproved(for key: String) {
        if improvedKeys.insert(key).inserted {
            persistImprovedKeys()
        }
    }

    /// ダウンロード済み動画またはローカル動画のサムネイル判別・保存が完了しているか。
    func isVideoArtworkReady(for key: String?) -> Bool {
        guard let key else { return false }
        if key.hasPrefix("local:") {
            return hasCover(for: key) || hasVideoFrame(for: key)
        }
        return (hasCover(for: key) || hasVideoFrame(for: key)) && improvedKeys.contains(key)
    }

    /// 配信先（サムネイル）として許可するURL（PC版 thumbnail.cjs と一致）。
    nonisolated static func isAllowed(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil, let host = url.host?.lowercased() else { return false }
        return host == "hdslb.com" || host.hasSuffix(".hdslb.com") || host == "bilibili.com" || host.hasSuffix(".bilibili.com")
    }

    /// キーから決まる画像のファイル名（拡張子なし）。
    nonisolated static func name(_ key: String) -> String {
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
        isVideoArtworkReady(for: key)
    }

    /// 旧版で別フォルダへ二重保存されていた video-frames/*.jpg・重複 frames/*.jpg・不要な focus/*.json を
    /// 安全に covers/ の1枚へ統合整理する（アプリ管理下の通常ファイルのみ対象。曲やメディアには一切触れない）。
    func consolidateLegacyCaches() async {
        guard !legacyConsolidated else { return }
        legacyConsolidated = true
        let coversDir = covers, videoDir = videoFrames, legacyDir = frames, focusDir = focuses
        let changed = await Task.detached(priority: .utility) { () -> Bool in
            let fm = FileManager.default
            var didChange = false
            // 1) video-frames/*.jpg は優先画像のため covers/ へ移動統合して重複を解消
            if let items = try? fm.contentsOfDirectory(at: videoDir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) {
                for url in items where url.pathExtension.lowercased() == "jpg" {
                    guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                          vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
                    let dest = coversDir.appendingPathComponent(url.lastPathComponent)
                    try? Self.ensureDirectory(coversDir)
                    if let data = try? Data(contentsOf: url), !data.isEmpty {
                        if (try? data.write(to: dest, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil {
                            try? fm.removeItem(at: url)
                            didChange = true
                        }
                    }
                }
            }
            // 2) すでに covers/ に正本があるキーの旧 frames/*.jpg は重複のため削除
            if let items = try? fm.contentsOfDirectory(at: legacyDir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) {
                for url in items where url.pathExtension.lowercased() == "jpg" {
                    guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                          vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
                    if fm.fileExists(atPath: coversDir.appendingPathComponent(url.lastPathComponent).path) {
                        if (try? fm.removeItem(at: url)) != nil { didChange = true }
                    }
                }
            }
            // 3) 1:1中央切り抜き固定化に伴い不要になった focus/*.json を削除
            if let items = try? fm.contentsOfDirectory(at: focusDir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: []) {
                for url in items where url.pathExtension.lowercased() == "json" {
                    guard let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                          vals.isRegularFile == true, vals.isSymbolicLink != true else { continue }
                    if (try? fm.removeItem(at: url)) != nil { didChange = true }
                }
            }
            return didChange
        }.value
        if changed {
            cacheEpoch += 1
            keyEpochs.removeAll()
            cache.removeAllObjects()
            thumbnailCache.removeAllObjects()
            existingImageKeys.removeAll()
            missingImageKeys.removeAll()
            rows.invalidateAll()
            revision += 1
        }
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

    /// アプリ管理下のサムネイル画像キャッシュ件数と合計容量を返す（重複なしの採用画像ベース）。
    func cacheSummary() -> (files: Int, bytes: Int64) {
        Self.computeCacheSummary(directories: [covers, videoFrames, frames])
    }

    /// メインスレッドを塞がずバックグラウンドでキャッシュ件数・容量を集計する（P1-27）。
    func cacheSummaryAsync() async -> (files: Int, bytes: Int64) {
        await consolidateLegacyCaches()
        let dirs = [covers, videoFrames, frames]
        return await Task.detached(priority: .utility) {
            Self.computeCacheSummary(directories: dirs)
        }.value
    }

    nonisolated private static func computeCacheSummary(directories: [URL]) -> (files: Int, bytes: Int64) {
        let allowedExtensions: Set<String> = ["jpg"]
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
        if improvedKeys.remove(key) != nil { persistImprovedKeys() }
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
        rows.invalidate(key)
    }

    /// 保存済みの画像のファイル名（拡張子なし）と容量。整理の候補を調べるために使う。
    func storedImages() async -> [String: Int64] {
        await consolidateLegacyCaches()
        let folders = [covers, videoFrames, frames]
        return await Task.detached(priority: .utility) { () -> [String: Int64] in
            var result: [String: Int64] = [:]
            for folder in folders {
                let items = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey], options: [])) ?? []
                for url in items where url.pathExtension.lowercased() == "jpg" {
                    guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                          values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                    result[url.deletingPathExtension().lastPathComponent, default: 0] += Int64(values.fileSize ?? 0)
                }
            }
            return result
        }.value
    }

    /// 指定したファイル名（拡張子なし）の画像と付属ファイルだけを削除する。取得中のものは残す。戻り値：削除した画像の数と容量。
    func removeImages(named names: Set<String>) -> (count: Int, bytes: Int64) {
        let removable = names.subtracting(inFlight.keys.map(Self.name))
        guard !removable.isEmpty else { return (0, 0) }
        let manager = FileManager.default
        var removed: Set<String> = []
        var bytes: Int64 = 0
        for name in removable {
            for (folder, ext) in [(covers, "jpg"), (videoFrames, "jpg"), (videoFrames, "none"), (frames, "jpg"), (frames, "none"), (focuses, "json")] {
                let file = folder.appendingPathComponent(name + "." + ext)
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      (try? manager.removeItem(at: file)) != nil, ext == "jpg" else { continue }
                removed.insert(name)
                bytes += Int64(values.fileSize ?? 0)
            }
        }
        for key in existingImageKeys.union(improvedKeys) where removed.contains(Self.name(key)) { invalidateMemoryCache(for: key) }
        let kept = improvedKeys.filter { !removed.contains(Self.name($0)) }
        if kept.count != improvedKeys.count { improvedKeys = kept; persistImprovedKeys() }
        if !removed.isEmpty { rows.invalidateAll(); revision += 1 }
        return (removed.count, bytes)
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
        if !improvedKeys.isEmpty {
            improvedKeys.removeAll()
            try? manager.removeItem(at: stateFile)
        }
        thumbnailPendingQueue.removeAll()
        thumbnailPendingSet.removeAll()
        thumbnailReloadNeeded.removeAll()
        rows.invalidateAll()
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

    /// 1:1切り抜きは中央の一定座標へ統一したため、常に nil（中央）を返す。
    func focus(for key: String?) -> ArtworkFocus? {
        nil
    }

    /// 正常な既存表紙の高画質アドバンテージ（PC版 COVER_BONUS と同値）。
    nonisolated static let coverBonus: Double = 15.0

    struct ImageAnalysis: Sendable {
        var flat: Bool
        var baseScore: Double
        var faceBonus: Double
        var totalScore: Double
        var hasFace: Bool
        var strongFace: Bool
        var isPillarbox: Bool
    }

    // MARK: ダウンロード済み動画・音声・ローカル動画の判定（音声・動画共通方針＋1枚キャッシュ統一）

    /// ダウンロード済み動画のサムネイル確定（音声のみ保存と同一基準・PC版と統一）：
    /// 1) すでに確定済み（音声保存時等）かつ covers/ に画像がある場合は再判定せずそのまま維持する
    /// 2) 表紙が未取得なら coverURL から高画質表紙（1920px上限）を covers/ へ取得
    /// 3) 既存表紙が正常（!flat）なら追加探索せず公式表紙を維持する（音声のみ保存時とサムネイルが変わらない）
    /// 4) 表紙が未取得・不良（暗転・白飛び・単色等）のときだけ動画の2段階探索（6→12候補）で最良の秒数 t を決定し、
    ///    保存画質より高画質な DASH ストリーム（最大1080p）があれば t 秒の 1 セグメントを Range 取得して covers/ の1枚へ保存する。
    func prepareForDownloadedVideo(
        file: URL,
        key: String,
        coverURL: String? = nil,
        duration: Double = 0,
        videoHeight: Int = 0,
        thumbnailVideo: ThumbnailVideoStream? = nil,
        referer: String? = nil
    ) async {
        if isVideoArtworkReady(for: key), hasCover(for: key) {
            return
        }
        if !hasCover(for: key), let coverURL {
            await fetch(key: key, urlString: coverURL)
        }
        let coverPath = coverFile(key).path
        let coverAnalysis: ImageAnalysis? = await Task.detached(priority: .utility) {
            guard let existingCover = UIImage(contentsOfFile: coverPath) else { return nil }
            return Self.analyzeImage(existingCover)
        }.value
        if let coverAnalysis, !coverAnalysis.flat {
            markVideoImproved(for: key)
            return
        }

        let picked = await Self.bestFrame(from: file, duration: duration)
        guard let picked else {
            if coverAnalysis != nil { markVideoImproved(for: key) }
            return
        }

        var chosenImage = picked.image
        if let tv = thumbnailVideo, tv.height > videoHeight {
            let config = configuration
            let targetSec = picked.seconds
            let upgraded = await Task.detached(priority: .utility) { () -> UIImage? in
                guard let hiRes = await DashFrameFetcher.fetchFrame(stream: tv, referer: referer, seconds: targetSec, maxSide: Self.maxSavedSide, configuration: config) else { return nil }
                let info = Self.analyzeImage(hiRes)
                guard !info.flat else { return nil }
                return hiRes
            }.value
            if let upgraded {
                chosenImage = upgraded
            }
        }
        if await storeCanonicalImage(chosenImage, key: key) {
            markVideoImproved(for: key)
        }
    }

    /// 音声のみ保存のサムネイル確定（動画保存と同一基準・PC版と統一）：
    /// 1) すでに確定済みかつ covers/ に画像がある場合は再処理せず維持
    /// 2) 表紙が未取得なら coverURL から高画質表紙（1920px上限）を取得
    /// 3) 既存表紙が正常（!flat）なら追加通信ゼロで表紙を維持
    /// 4) 表紙が未取得・不良（単色・暗転・白飛び等）のときだけ、代表 3 時点を 1080p DASH から Range 取得して最良 1 コマを covers/ へ上書き保存する。
    func prepareForDownloadedAudio(
        key: String,
        coverURL: String? = nil,
        duration: Double = 0,
        thumbnailVideo: ThumbnailVideoStream? = nil,
        referer: String? = nil
    ) async {
        if isVideoArtworkReady(for: key), hasCover(for: key) {
            return
        }
        if !hasCover(for: key), let coverURL {
            await fetch(key: key, urlString: coverURL)
        }
        let coverPath = coverFile(key).path
        let coverAnalysis: ImageAnalysis? = await Task.detached(priority: .utility) {
            guard let existingCover = UIImage(contentsOfFile: coverPath) else { return nil }
            return Self.analyzeImage(existingCover)
        }.value
        if let coverAnalysis, !coverAnalysis.flat {
            markVideoImproved(for: key)
            return
        }
        guard let tv = thumbnailVideo else { return }
        let config = configuration
        let picked = await Task.detached(priority: .utility) { () -> UIImage? in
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
            return best?.image
        }.value
        if let picked, await storeCanonicalImage(picked, key: key) {
            markVideoImproved(for: key)
        }
    }

    /// ローカル動画ファイルから、2段階探索の最良 1 コマを作って covers/ に 1 枚だけ保存する。
    @discardableResult
    func makeFrame(fromFile file: URL, key: String, duration: Double = 0, force: Bool = false) async -> Bool {
        if !force, hasCover(for: key) || hasVideoFrame(for: key) {
            return true
        }
        if !force, knownWithoutFrame(key) { return false }
        guard let picked = await Self.bestFrame(from: file, duration: duration) else {
            if let tracks = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video), tracks.isEmpty { markNoFrame(key) }
            return false
        }
        return await storeCanonicalImage(picked.image, key: key)
    }

    private func markNoFrame(_ key: String) {
        try? Self.ensureDirectory(videoFrames)
        FileManager.default.createFile(atPath: noFrameMarker(key).path, contents: Data())
    }

    /// 採用したサムネイル 1 枚だけを covers/ に保存し、重複する旧 video-frames / frames / focus ファイルを掃除する。
    private func storeCanonicalImage(_ image: UIImage, key: String) async -> Bool {
        let target = coverFile(key)
        let folder = covers
        let obsolete = [videoFrameFile(key), frameFile(key), focusFile(key)]
        let ok = await Task.detached(priority: .utility) { () -> Bool in
            guard Self.writeJPEG(image, side: Self.maxSavedSide, to: target, directory: folder) else { return false }
            let fm = FileManager.default
            for old in obsolete {
                guard let values = try? old.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true else { continue }
                try? fm.removeItem(at: old)
            }
            return true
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
