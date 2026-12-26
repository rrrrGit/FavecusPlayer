import AVFoundation
import Foundation
import ImageIO
import UIKit

/// 曲のサムネイル（1曲1枚）。どの画像を使うかは ThumbnailRule（PC版と同じ規則）：公開されているサムネイルと、保存した動画の中の場面のうち、作品の題名ロゴか人物がはっきり分かるもの。
/// ・採用したサムネイルは1曲につき covers/ の1枚（最大1920px JPEG）のみ保存し、枠への収め方は表示する側で決める。
/// ・新しい画像を用意できてから差し替える。取得や選び直しに失敗した曲は、今の画像を残す。
/// ・PCで設定したサムネイル（同じWi-Fiで受け取る。PCに追加した wav・mp3 の曲だけ）は、song-covers/ に別に置き、いつも優先して使う。自動の選び直しでは変えない。
/// ・旧版で残った video-frames/・frames/・focus/ は安全に整理・統合し、曲本体やメディアファイルには触れない。
@MainActor
final class ArtworkStore: ObservableObject {
    /// 画像が変わったときに増える（画面の再描画用）。
    @Published var revision = 0
    let covers: URL      // 採用済みサムネイル画像（1曲1枚の正本）
    private let videoFrames: URL // 旧版の動画フレーム保存先（移行・フォールバック読取と .none マーカー用）
    private let frames: URL      // 旧版（videoshot 等）の保存先（フォールバック読取・整理用）
    private let focuses: URL     // 旧版のスマートクロップ焦点保存先（整理・削除用）
    private let ownCovers: URL   // PCで設定したサムネイル（受け取ったままの内容）
    private let stateFile: URL   // 決めた結果（picks）を集約する単一メタデータ（曲別ファイルを作らない）
    private var picks: [String: Pick] = [:]
    private static let stateQueue = DispatchQueue(label: "dev.favecus.player.artwork-state", qos: .utility) // 書き込みの順番を守る
    private var legacyConsolidated = false
    /// PCで設定したサムネイルが届いた・外れた（曲のキー）。ロック画面の画像を替えるために使う。
    var onOwnCoversChanged: (([String]) -> Void)?
    let configuration: URLSessionConfiguration
    private var inFlight: [String: Task<Bool, Never>] = [:]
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
        return self.imageFiles(key)
    }
    nonisolated static let maxSavedSide: CGFloat = 1920
    nonisolated static let listThumbnailMaxPixel: CGFloat = 320
    nonisolated static let limit = 4 * 1024 * 1024

    /// directory：採用済みサムネイルの保存先。旧版フォルダのフォールバック参照・統合にも使う。
    init(directory: URL, configuration: URLSessionConfiguration = .ephemeral) {
        covers = directory
        let base = directory.deletingLastPathComponent()
        videoFrames = base.appendingPathComponent("video-frames", isDirectory: true)
        frames = base.appendingPathComponent("frames", isDirectory: true)
        focuses = base.appendingPathComponent("focus", isDirectory: true)
        ownCovers = base.appendingPathComponent("song-covers", isDirectory: true)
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
        picks = Self.loadPicks(from: stateFile)
    }

    /// version 1（0.8.1まで）は、規則が違うため読まない。画像は残したまま、裏で1回ずつ選び直す。
    private struct StateDocument: Codable {
        var version: Int
        var picks: [String: Pick]
    }

    private static func loadPicks(from url: URL) -> [String: Pick] {
        guard let data = try? Data(contentsOf: url),
              let doc = try? JSONDecoder().decode(StateDocument.self, from: data),
              doc.version == 2 else { return [:] }
        return doc.picks
    }

    private func savePicks() {
        let document = StateDocument(version: 2, picks: picks), url = stateFile
        Self.stateQueue.async {
            guard let data = try? JSONEncoder().encode(document) else { return }
            try? Self.ensureDirectory(url.deletingLastPathComponent())
            try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    func pick(for key: String) -> Pick? { picks[key] }

    // MARK: ほかの端末が選んだ場面（SharedCover）

    /// 受け取った決定。なければ（同期を使わなければ）、この端末だけで選ぶ。
    var sharedCovers: SharedCoverStore?
    /// この端末で1曲を決め終えた知らせ（まとめて送る合図）。
    var onDecided: (() -> Void)?

    /// ほかの端末が選んだ、まだこの曲に反映していない決定（なければ nil）。hasVideo：動画を保存しているか。
    func pendingShared(_ key: String, hasVideo: Bool) -> SharedCover.Decision? {
        guard let shared = sharedCovers?.decision(for: key) else { return nil }
        return SharedCover.pending(shared, own: ownDecision(key), rule: ThumbnailRule.version, hasVideo: hasVideo) ? shared : nil
    }

    private func ownDecision(_ key: String) -> SharedCover.Own? {
        picks[key].map { SharedCover.Own(rule: $0.rule, grade: $0.scanned ? 1 : 0, view: $0.currentView, wait: $0.wait == true, declined: $0.declined) }
    }

    /// 届いた決定と同じ画像で、決め終えているか。
    private func followsShared(_ key: String, hasVideo: Bool) -> Bool {
        guard isJudged(key, hasVideo: hasVideo), let own = ownDecision(key), let shared = sharedCovers?.decision(for: key) else { return false }
        return own.view == shared.view && SharedCover.adopts(shared, own: own, rule: ThumbnailRule.version, hasVideo: hasVideo)
    }

    /// 送る行：この端末で決め終えていて、受け取った決定より優先されるもの。
    /// 公開されているサムネイルをまだ確かめられていない曲（wait）と、今の画像がどの場面か分からない曲は送らない。multiPart：公開されているサムネイルでは見分けられない曲。
    /// 題名も人物も見つからず、動画の中も調べ終えていない表紙も送らない（ほかの端末が、配信を調べて選んだ場面を置き換えてしまうため）。
    func sharedRows(songs: Set<String>, multiPart: Set<String>) -> [SharedCover.Row] {
        songs.sorted().compactMap { key in
            guard FavoritesStore.isSyncKey(key), let pick = picks[key], hasCheckedCover(key), let view = pick.currentView,
                  view != .cover || (!multiPart.contains(key) && (pick.scanned || pick.found != nil)) else { return nil }
            let row = SharedCover.Row(key: key, rule: pick.rule, grade: pick.scanned ? 1 : 0, view: view), known = sharedCovers?.decision(for: key)
            guard row.decision.isValid, SharedCover.stronger(row, than: known) else { return nil }
            return row
        }
    }

    func remember(_ pick: Pick, for key: String) {
        guard picks[key] != pick else { return }
        picks[key] = pick
        savePicks()
    }

    /// 決めた結果を忘れ、次の機会に選び直す（画像は残す）。
    func forgetPicks(for keys: [String]) {
        let before = picks
        // 高画質の場面の取得待ち（rough・crop）と、どの場面か（published・view）は、今の画像の印なので、画像を替えるまで残す
        for key in keys {
            guard let old = picks[key] else { continue }
            picks[key] = old.rough == nil && old.published == nil && old.view == nil ? nil : Pick(rule: 0, published: old.published, rough: old.rough, crop: old.crop, view: old.view)
        }
        if picks != before { savePicks() }
    }

    /// 今の規則で決め終えているか。hasVideo：動画を保存している曲・動画ファイルの曲は、動画の中まで調べ終えていること。
    func isJudged(_ key: String?, hasVideo: Bool) -> Bool {
        guard let key, let pick = picks[key], pick.rule == ThumbnailRule.version, hasKnownImage(for: key) else { return false }
        return !hasVideo || pick.scanned
    }

    /// 今の画像が、公開されているサムネイルを確かめたうえで決めたものか。
    func hasCheckedCover(_ key: String) -> Bool { isJudged(key, hasVideo: false) && picks[key]?.wait != true }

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
    func ownCoverFile(_ key: String) -> URL { ownCovers.appendingPathComponent(Self.name(key) + ".jpg") }
    /// 表示に使う画像の候補（先にあるものを使う）。
    private func imageFiles(_ key: String) -> [URL] {
        (key.hasPrefix("local:") ? [ownCoverFile(key)] : []) + [videoFrameFile(key), coverFile(key), frameFile(key)]
    }
    private func loadImage(_ key: String) -> UIImage? {
        for file in imageFiles(key) { if let image = UIImage(contentsOfFile: file.path) { return image } }
        return nil
    }

    // MARK: PCで設定したサムネイル

    func hasOwnCover(_ key: String) -> Bool { key.hasPrefix("local:") && FileManager.default.fileExists(atPath: ownCoverFile(key).path) }

    /// PCにある画像（大きさと、中身のSHA-256）を、もう受け取っているか。
    func hasOwnCover(_ key: String, bytes: Int64, hash: String) async -> Bool {
        guard hasOwnCover(key) else { return false }
        let file = ownCoverFile(key)
        return await Task.detached(priority: .userInitiated) { () -> Bool in
            guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == bytes, let data = try? Data(contentsOf: file) else { return false }
            return LanClient.fingerprint(of: data) == hash
        }.value
    }

    private func ownCoversChanged(_ keys: [String]) {
        for key in keys { invalidateMemoryCache(for: key) }
        revision += 1
        onOwnCoversChanged?(keys)
    }

    /// 受け取った画像を、keys の曲のサムネイルにする。中身が hash と違う・画像として読めないときは、何も変えずに false を返す。
    /// 途中で書けなくなったとき（空き容量の不足など）も、書けた曲の表示は新しい画像にしてから、エラーを返す。
    func setOwnCover(from file: URL, hash: String, for keys: [String]) async throws -> Bool {
        let targets = keys.map { ownCoverFile($0) }, folder = ownCovers
        let work = Task.detached(priority: .userInitiated) { () throws -> Bool in
            let data = try Data(contentsOf: file)
            guard LanClient.fingerprint(of: data) == hash, Self.decodeDownsampled(urls: [file], maxPixel: 64) != nil else { return false }
            try Self.ensureDirectory(folder)
            for target in targets { try data.write(to: target, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
            return true
        }
        do {
            guard try await work.value else { return false }
        } catch {
            ownCoversChanged(keys)
            throw error
        }
        ownCoversChanged(keys)
        return true
    }

    /// 受け取ったサムネイルを外し、元の表示へ戻す。
    func removeOwnCover(_ key: String) {
        guard hasOwnCover(key) else { return }
        try? FileManager.default.removeItem(at: ownCoverFile(key))
        ownCoversChanged([key])
    }

    func hasCover(for key: String?) -> Bool {
        guard let key else { return false }
        return FileManager.default.fileExists(atPath: coverFile(key).path)
    }

    func hasVideoFrame(for key: String?) -> Bool {
        guard let key else { return false }
        return FileManager.default.fileExists(atPath: videoFrameFile(key).path)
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
        return hasOwnCover(key) || hasVideoFrame(for: key) || hasCover(for: key) || FileManager.default.fileExists(atPath: frameFile(key).path)
    }

    /// アプリ管理下のサムネイル画像の件数と合計容量（重複なしの採用画像）。メインスレッドを塞がず、バックグラウンドで集計する（P1-27）。
    func cacheSummaryAsync() async -> (files: Int, bytes: Int64) {
        await consolidateLegacyCaches()
        let dirs = [ownCovers, covers, videoFrames, frames]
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
        let folders = [ownCovers, covers, videoFrames, frames]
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
            for (folder, ext) in [(ownCovers, "jpg"), (covers, "jpg"), (videoFrames, "jpg"), (videoFrames, "none"), (frames, "jpg"), (frames, "none"), (focuses, "json")] {
                let file = folder.appendingPathComponent(name + "." + ext)
                guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                      values.isRegularFile == true, values.isSymbolicLink != true,
                      (try? manager.removeItem(at: file)) != nil, ext == "jpg" else { continue }
                removed.insert(name)
                bytes += Int64(values.fileSize ?? 0)
            }
        }
        for key in existingImageKeys.union(picks.keys) where removed.contains(Self.name(key)) { invalidateMemoryCache(for: key) }
        forgetPicks(for: picks.keys.filter { removed.contains(Self.name($0)) })
        if !removed.isEmpty { rows.invalidateAll(); revision += 1 }
        return (removed.count, bytes)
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
        guard let image = loadImage(key) else {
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
            let candidates = imageFiles(key)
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

    // MARK: サムネイルの決定と差し替え

    /// 配信先から制限の応答があった。この一括保存の残りでは、配信から場面を取得しない（表紙と、保存した動画だけで選ぶ）。
    var scenesOff = false

    /// 材料から規則どおりに決め、新しい画像を用意できたら差し替える。同じ曲の処理が動いていれば、終わってから始める。
    /// 戻り値：決め終えて、画像があるとき true。失敗・中止のときは、今の画像も、決めた結果も変えない。
    @discardableResult
    func choose(_ request: ThumbnailRequest, for key: String) async -> Bool {
        await waitForWork(on: key)
        guard !Task.isCancelled, canSharpen(request.sharpens, key: key) else { return false }
        let files = [videoFrameFile(key), coverFile(key), frameFile(key)], config = configuration
        var request = request
        request.old = picks[key]
        if request.sharpens == nil {
            request.shared = pendingShared(key, hasVideo: request.file != nil)
            // 順番を待つ間に、届いた決定に合わせ終えていた曲は、選び直さない
            if request.shared == nil, followsShared(key, hasVideo: request.file != nil) { return true }
        }
        if scenesOff {
            request.scenesOff = request.thumbnailVideo != nil || request.sceneStream != nil
            request.probeVideo = nil; request.thumbnailVideo = nil; request.sceneStream = nil
        }
        let material = request
        let worker = Task.detached(priority: .utility) { await Self.decide(material, current: files, configuration: config) }
        let task = Task { @MainActor [weak self] () -> Bool in
            let decided = await worker.value
            guard let self else { return false }
            defer { self.inFlight[key] = nil }
            if decided?.refused == true { self.scenesOff = true }
            guard let decision = decided, !Task.isCancelled, self.canSharpen(material.sharpens, key: key) else { return false }
            var pick = decision.pick
            if let image = decision.image {
                guard await self.storeCanonicalImage(image, key: key) else { return false }
            }
            guard self.hasImage(for: key) else { return false }
            if decision.postponed { return true }
            if decision.image == nil, material.sharpens == nil, let old = self.pick(for: key) { pick.published = old.published; pick.rough = old.rough; pick.crop = old.crop; pick.view = old.currentView } // 今の画像のまま
            self.remember(pick, for: key)
            if !decision.adopted, material.sharpens == nil, pick.wait != true { self.onDecided?() }
            return true
        }
        inFlight[key] = task
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            worker.cancel()
            task.cancel()
        }
    }

    /// 画像だけの取り直し（sharpens）は、待っている間に選び直された曲・画像を整理した曲には行わない。
    private func canSharpen(_ sharpens: Pick?, key: String) -> Bool {
        sharpens == nil || (picks[key] == sharpens && hasImage(for: key))
    }

    private func waitForWork(on key: String) async {
        while let running = inFlight[key] { _ = await running.value }
    }

    /// 表紙を取得して保存する（すでに画像があれば何もしない）。失敗しても、曲の保存・再生には影響しない。
    func fetch(key: String, urlString: String?) async {
        await waitForWork(on: key)
        guard let urlString, !hasCover(for: key) else { return }
        await choose(ThumbnailRequest(coverURL: urlString), for: key)
    }

    /// 動画を保存したとき。すでに動画の中まで調べて決めていれば、そのまま使う。
    func prepareForDownloadedVideo(
        file: URL,
        key: String,
        coverURL: String? = nil,
        duration: Double = 0,
        videoHeight: Int = 0,
        thumbnailVideo: ThumbnailVideoStream? = nil,
        referer: String? = nil
    ) async {
        await waitForWork(on: key)
        if isJudged(key, hasVideo: true) { return }
        let checked = hasCheckedCover(key) && pendingShared(key, hasVideo: true)?.view != .cover
        await choose(ThumbnailRequest(coverURL: checked ? nil : coverURL, file: file, duration: duration, height: videoHeight, thumbnailVideo: thumbnailVideo, referer: referer, wait: !checked && coverURL == nil), for: key)
    }

    /// 音声だけを保存したとき。表紙で題名も人物も分からなければ、配信から数か所だけを部分取得して調べる。
    func prepareForDownloadedAudio(
        key: String,
        coverURL: String? = nil,
        duration: Double = 0,
        probeVideo: ThumbnailVideoStream? = nil,
        thumbnailVideo: ThumbnailVideoStream? = nil,
        referer: String? = nil
    ) async {
        await waitForWork(on: key)
        let pending = pendingShared(key, hasVideo: false)
        let checked = hasCheckedCover(key) && pending?.view != .cover
        if checked {
            let pick = picks[key]
            let canProbe = !scenesOff && (probeVideo != nil || thumbnailVideo != nil)
            let needsProbe = canProbe && pick?.found == nil && pick?.scanned != true && pick?.probed != true && (pick?.currentView == nil || pick?.currentView == .cover)
            if !needsProbe, pending == nil { return }
        }
        await choose(ThumbnailRequest(coverURL: checked ? nil : coverURL, duration: duration, probeVideo: probeVideo, thumbnailVideo: thumbnailVideo, referer: referer, wait: !checked && coverURL == nil), for: key)
    }

    /// 動画ファイルの曲（ローカル）のサムネイル。戻り値：画像があるとき true。force：決め終えていても、選び直す。
    @discardableResult
    func makeFrame(fromFile file: URL, key: String, duration: Double = 0, force: Bool = false) async -> Bool {
        if !force, isJudged(key, hasVideo: true) { return true }
        if !force, knownWithoutFrame(key) { return hasImage(for: key) }
        if await choose(ThumbnailRequest(file: file, duration: duration), for: key) { return true }
        if !hasImage(for: key), let tracks = try? await AVURLAsset(url: file).loadTracks(withMediaType: .video), tracks.isEmpty { markNoFrame(key) }
        return hasImage(for: key)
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
