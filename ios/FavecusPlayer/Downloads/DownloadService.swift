import Foundation
#if canImport(UIKit)
import UIKit
#endif

/// Bilibiliの曲の保存（ダウンロード）とオンライン再生用の取得。
/// 配信先の決定は共通JS、取得は BackgroundTransfers（背面・画面ロック中も続く。api.bilibili.com 以外にCookieを付けない）、仕上げ・検証は MediaProcessor。
/// 保存の状態は DeviceMedia（同期しない・パスは同期データに含めない）。取得中のジョブはファイルとして残し、再起動後は、実際のファイルと通信中のタスクから状態を決める。
@MainActor
final class DownloadService: ObservableObject, MediaProvider {
    @Published private(set) var records: [String: DeviceMediaRecord] = [:]
    @Published private(set) var progress: [String: Double] = [:]
    @Published var message: String?
    /// 曲ID → 同期用メディアキー（Bilibiliの曲）。一覧の表示（保存の状態・サムネイル）で使う。
    @Published private(set) var entryKeys: [String: String] = [:]
    /// サムネイルの取得（配信先を取得できたときに1回だけ）。
    var artwork: ArtworkStore?
    /// 再生中など現在使用しているファイル名（旧音声の自動整理から保護する）。
    var inUseFileNames: (() -> Set<String>)?
    private var deferredRetireKeys: Set<String> = []
    private var retireDeferredTask: Task<Void, Never>?

    private let catalog: DownloadCatalog
    private let bilibili: BilibiliService
    private let downloader: MediaDownloader
    private let transfers: BackgroundTransfers
    private let core: SharedCore
    private let aliasesProvider: (() -> [[String: String]])?
    let directory: URL      // 保存したメディア（バックアップ対象外・初回ロック解除までの保護）
    let cacheDirectory: URL // オンライン再生用の一時ファイル（容量を超えたら古いものから消す）
    private var chain: Task<Void, Never>?
    private var running: [String: Task<Void, Never>] = [:]
    private var finishing: Set<String> = []       // 仕上げ中のジョブID（重ねて仕上げない）
    private var cancelRequested: Set<String> = [] // 仕上げ中に取り消された記録ID
    private var reconciling = false
    private var removingAll = false
    private var started = false                  // 記録を読み込み終えるまで、取得の結果を処理しない（読み込み前に仕上げて、記録を失わないため）
    var isStarted: Bool { started }
    private var artworkPostChain: Task<Void, Never>?
    private var jobRecords: [String: String] = [:] // ジョブID → 記録ID（進み具合の表示用）
    private var fetching: [String: Task<URL, Error>] = [:]
    private var batchTask: Task<Void, Never>?
    private var localFrameTask: Task<Void, Never>?
    private var framesTask: Task<Void, Never>?
    private var frameFailures: [String: Date] = [:]
    private var batchID = 0
    private var refreshKeysGeneration = 0
    private var batchTargets: [EntryItem] = []
    private var batchKind = "audio"
    private var batchStopped = false
    /// サムネイル一括更新の進捗状態（画面を閉じても継続し、再表示で進捗・中止操作を引き継ぐ）。
    struct ArtworkRefreshState: Equatable {
        var isRunning: Bool
        var done: Int
        var total: Int
        var updated: Int
        var failed: Int
        var currentTitle: String
        var statusMessage: String?
    }

    @Published private(set) var artworkRefresh: ArtworkRefreshState?
    private var artworkRefreshTask: Task<Void, Never>?
    var artworkRefreshIntervalNanoseconds: UInt64 = 800_000_000
    /// プレイリスト単位の保存の進み具合（保存を始めた曲数／全体）。実行していなければnil。
    @Published private(set) var batch: (done: Int, total: Int)?
    /// プレイリスト単位の自動オフライン保存（端末内専用）。
    var autoDownloads: AutoDownloadStore?
    private var autoDownloadAttempted: Set<String> = []
    private var autoDownloadPaused = false
    private var autoDownloadTask: Task<Void, Never>?
    private var autoDownloadDocumentProvider: (() -> LibraryDocument?)?
    private let wifiMonitor = WiFiStatusMonitor()
    private var served: [URL] = []                // 直近に再生へ渡した一時ファイル（容量の整理で消さない）
    private static let cacheLimit: Int64 = 500 * 1024 * 1024
    static let defaultMaxRetries = 4
    static let defaultRetryDelayNanoseconds: UInt64 = 5_000_000_000
    private let maxRetries: Int
    private let retryDelayNanoseconds: UInt64

    init(catalog: DownloadCatalog, bilibili: BilibiliService, downloader: MediaDownloader, transfers: BackgroundTransfers, core: SharedCore, directory: URL, cacheDirectory: URL, aliasesProvider: (() -> [[String: String]])? = nil, maxRetries: Int = DownloadService.defaultMaxRetries, retryDelayNanoseconds: UInt64 = DownloadService.defaultRetryDelayNanoseconds) {
        self.catalog = catalog
        self.bilibili = bilibili
        self.downloader = downloader
        self.transfers = transfers
        self.core = core
        self.directory = directory
        self.cacheDirectory = cacheDirectory
        self.aliasesProvider = aliasesProvider
        self.maxRetries = max(0, maxRetries)
        self.retryDelayNanoseconds = retryDelayNanoseconds
        transfers.onChange = { [weak self] id in Task { @MainActor in await self?.evaluate(id) } }
        transfers.onProgress = { [weak self] id, value in Task { @MainActor in self?.setProgress(jobId: id, value) } }
    }

    // MARK: 開始

    /// 記録を読み込み、前回から続いている取得を引き継ぐ（取得できたファイルが揃っていれば仕上げ、通信中ならそのまま待つ、どちらでもなければ失敗にする）。
    func start() async {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var url = directory
            var values = URLResourceValues()
            values.isExcludedFromBackup = true // 再取得できるため、バックアップ（iCloud）から外す
            try url.setResourceValues(values)
            let jobs = transfers.jobs()
            let live = await transfers.liveJobIds()
            let owned = Set(jobs.map { ".dl-\($0.id)" })
            // 持ち主のいない作業フォルダだけを片付ける（続いているジョブのフォルダは残す）
            for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] where name.hasPrefix(".dl-") && !owned.contains(name) {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
            // 起動直後に始まったオンライン再生の作業フォルダを消さないよう、古いものだけを片付ける
            for name in (try? FileManager.default.contentsOfDirectory(atPath: cacheDirectory.path)) ?? [] where name.hasPrefix(".dl-") {
                let target = cacheDirectory.appendingPathComponent(name)
                let modified = (try? FileManager.default.attributesOfItem(atPath: target.path)[.modificationDate] as? Date) ?? .distantPast
                if Date().timeIntervalSince(modified) > 3600 { try? FileManager.default.removeItem(at: target) }
            }
            try await catalog.load(keeping: Set(jobs.map { $0.recordId }))
            await publish()
            for job in jobs { jobRecords[job.id] = job.recordId }
            started = true
            for job in jobs { await evaluate(job.id, live: live) }
            let existing = records.values.filter { $0.state == .completed }.compactMap { savedFile(key: $0.key, kind: $0.kind) }
            Task(priority: .utility) {
                for file in existing {
                    guard !Task.isCancelled else { return }
                    await LoudnessCache.shared.prepare(file)
                    await Task.yield()
                }
            }
        } catch {
            message = "保存の記録を読み込めません：\(ErrorText.safe(error))"
        }
    }

    /// 前面へ戻ったとき：取得が終わっているジョブ、仕上げが途中で止まったジョブを続ける。
    func resume() async {
        guard started else { return }
        transfers.markForeground()
        for job in transfers.jobs() { await evaluate(job.id) }
        for job in transfers.jobs() { await transfers.restartStalled(job.id, idleFor: 180) }
    }

    // MARK: 画質・オフライン用データの削除

    /// 動画の画質（高さ）の選択肢と、既定の選択（設定・保存の画面で選ぶ。選んだ画質がない動画は、共通処理が近い画質を選ぶ）。
    nonisolated static let heightChoices = [360, 720, 1080]
    nonisolated static var preferredHeight: Int {
        let value = UserDefaults.standard.integer(forKey: "downloadVideoHeight")
        return heightChoices.contains(value) ? value : 720
    }

    /// 保存したオフライン用データ（音声・動画のファイル）をすべて削除する。曲・プレイリスト・同一性は消さない。
    /// 保存中のものがあるときは何もしない（nil）。削除するのは、保存の記録が指すファイルだけ（アプリが管理していないファイルには触れない）。
    /// ファイルを先に消し、消せなかったものの記録は残す。戻り値：削除した件数と容量。
    func removeAllOffline() async -> (count: Int, bytes: Int64)? {
        guard started, !removingAll, batch == nil, !records.values.contains(where: { $0.state.inProgress }) else { return nil }
        removingAll = true // 削除の間に、同じ曲の保存を始めない
        defer { removingAll = false }
        var removedIds: [String] = []
        var bytes: Int64 = 0
        for record in records.values where record.state == .completed {
            guard let name = record.fileName, !name.isEmpty, name == (name as NSString).lastPathComponent, !name.hasPrefix(".") else { continue }
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                guard (try? FileManager.default.removeItem(at: url)) != nil else { continue }
                bytes += record.bytes
            }
            removedIds.append(record.id)
        }
        do { try await catalog.removeRecords(ids: removedIds) } catch { message = "保存の記録を整理できません：\(ErrorText.safe(error))" }
        await publish()
        return (removedIds.count, bytes)
    }

    /// プレイリスト単位の削除の対象：このリストの曲のうち、保存済みで、ほかのリストの曲が使っていないもの（記録のキー）。
    /// 同じ動画をほかのリストにも登録しているときは、そのリストの曲の保存を消さないため、対象に含めない。
    nonisolated static func exclusiveKeys(target: [EntryItem], all: [EntryItem], keyOf: (EntryItem) -> String?) -> (keys: [String], shared: Int) {
        let targetIds = Set(target.map(\.id))
        let others = Set(all.filter { !targetIds.contains($0.id) }.compactMap(keyOf))
        var seen = Set<String>(), exclusive: [String] = [], shared = 0
        for entry in target where entry.type == "bilibili" {
            guard let key = keyOf(entry), seen.insert(key).inserted else { continue }
            if others.contains(key) { shared += 1 } else { exclusive.append(key) }
        }
        return (exclusive, shared)
    }

    /// 指定した動画（キー）の保存済みの音声・動画を削除する。保存中のものは削除しない。曲・プレイリストは消さない。戻り値：削除した件数と容量。
    func removeOffline(keys: [String]) async -> (count: Int, bytes: Int64) {
        guard started, !removingAll else { return (0, 0) }
        removingAll = true
        defer { removingAll = false }
        var count = 0
        var bytes: Int64 = 0
        for key in keys {
            for kind in ["audio", "video"] {
                guard let record = record(key: key, kind: kind), record.state == .completed else { continue }
                bytes += record.bytes
                await remove(key: key, kind: kind)
                count += 1
            }
        }
        return (count, bytes)
    }

    /// このキーの保存済みの件数と容量（削除の確認の表示用）。
    func savedSummary(keys: [String]) -> (count: Int, bytes: Int64) {
        var count = 0
        var bytes: Int64 = 0
        for key in keys {
            for kind in ["audio", "video"] {
                if let record = record(key: key, kind: kind), record.state == .completed { count += 1; bytes += record.bytes }
            }
        }
        return (count, bytes)
    }

    // MARK: 更新・一覧の表示

    /// 失敗・取り消しの記録を一覧に出しておく時間（秒）。過ぎたものは表示しない（記録は残る）。
    static let problemLifetime: TimeInterval = 3600

    /// 保存済み（完了）の合計容量。曲の一覧に関係なく、すべての記録から求める。
    var savedBytes: Int64 { records.values.filter { $0.state == .completed }.reduce(0) { $0 + $1.bytes } }

    /// 端末の空き容量（取得できないときはnil）。
    func freeBytes() -> Int64? {
        try? directory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
    }

    /// 表示してよい失敗・取り消し（一定時間を過ぎたものは出さない）。
    func isRecentProblem(_ record: DeviceMediaRecord, now: Date = Date()) -> Bool {
        (record.state == .failed || record.state == .cancelled) && now.timeIntervalSince1970 - record.updatedAt < Self.problemLifetime
    }

    /// 曲の行に出す失敗の文言。どちらかの形式が保存済みなら出さない（音声だけ保存できた動画の失敗が残り続けないように）。
    func problemStatus(key: String) -> String? {
        let audio = record(key: key, kind: "audio"), video = record(key: key, kind: "video")
        if audio?.state == .completed || video?.state == .completed { return nil }
        return [audio, video].contains { $0.map { $0.state == .failed && isRecentProblem($0) } ?? false } ? "保存に失敗" : nil
    }

    /// 更新：古い失敗の表示を消してから、保存中の処理を実際の状態と照らし合わせ直す。
    func reload() async {
        guard started else { return }
        do { try await catalog.removeProblems() } catch { message = "保存の記録を整理できません：\(ErrorText.safe(error))" }
        await publish()
        await reconcile(idleFor: 45)
    }

    /// 保存中の処理の再確認：取得が終わっていれば仕上げ、失敗していれば止め、通信もジョブもないのに途中のまま残った記録は失敗にする。
    /// idleFor：受信がこの秒数まったく進んでいない取得は、次の候補で取り直す（なければ失敗にする）。
    func reconcile(idleFor: TimeInterval = 180) async {
        guard started, !reconciling else { return } // 重ねて実行しない（同じ取得を二重に取り直さない）
        reconciling = true
        defer { reconciling = false }
        let jobs = transfers.jobs()
        let live = await transfers.liveJobIds()
        let now = Date().timeIntervalSince1970
        for job in jobs {
            // 始めたばかりのジョブは、通信の引き継ぎの途中の可能性があるため、通信の有無では判断しない
            await evaluate(job.id, live: now - job.createdAt > 20 ? live : nil)
        }
        for job in transfers.jobs() { await transfers.restartStalled(job.id, idleFor: idleFor) }
        let remaining = Set(transfers.jobs().map(\.recordId))
        // 失敗・取り消しの処理の最中（記録の更新前）は、該当ジョブの途中の記録だけ触らない
        let finishingRecords = Set(finishing.compactMap { jobRecords[$0] })
        for record in records.values where !finishingRecords.contains(record.id) && record.state.inProgress && !remaining.contains(record.id) && running[record.id] == nil {
            var next = record
            next.state = .failed
            next.message = "中断されました。もう一度保存してください。"
            next.fileName = nil
            progress[record.id] = nil
            await update(next)
        }
    }

    private func publish() async {
        records = Dictionary(uniqueKeysWithValues: await catalog.all().map { ($0.id, $0) })
        LoudnessCache.shared.keepDownloads(Set(records.values.compactMap { $0.fileName }))
    }

    private func setProgress(jobId: String, _ value: Double) {
        guard let id = jobRecords[jobId] else { return }
        progress[id] = value
    }

    // MARK: 参照

    private func currentAliases() -> [[String: String]] { aliasesProvider?() ?? [] }

    /// 曲の同期用メディアキー（共通JS）。取得できない曲はnil。
    func key(for entry: EntryItem) async -> String? {
        guard entry.type == "bilibili", let url = entry.url else { return nil }
        do {
            let request = String(decoding: try JSONSerialization.data(withJSONObject: ["entries": [["url": url]], "aliases": currentAliases()]), as: UTF8.self)
            let response = try JSONSerialization.jsonObject(with: Data(try await core.callAsync("MediaKeys", request).utf8)) as? [String: Any]
            return (response?["keys"] as? [Any])?.first as? String
        } catch { return nil }
    }

    private func cachedOrResolvedKey(for entry: EntryItem) async -> String? {
        if let cached = entryKeys[entry.id] { return cached }
        return await key(for: entry)
    }

    /// 曲を追加するときの動画情報（曲名・長さ）。
    func videoInfo(url: String) async throws -> VideoInfo { try await bilibili.info(url: url) }

    /// 追加した動画のサムネイル（動画の特定の場面）を用意する。失敗しても曲の追加には影響しない。
    func fetchThumbnail(forVideoURL url: String, thumbnailURL: String?) async {
        guard let key = await key(for: EntryItem(id: "", title: "", type: "bilibili", fileName: nil, url: url)) else { return }
        await ensureFrame(key: key, url: url, coverURL: thumbnailURL)
    }

    /// 曲のサムネイルを用意する（表紙優先・PC版と統一）。
    /// ・未ダウンロード／音声のみ保存：高画質の表紙（pic）を取得（低解像度 videoshot 通信は行わない）。
    /// ・ダウンロード済み動画あり（条件A）：表紙が単色・暗転・未取得のときだけ動画ファイルから最良フレームを採用し、スマートクロップ焦点を算出。
    /// 戻り値：制限（ログイン要・混雑など）が出て、続けて要求してはいけないとき true。
    @discardableResult
    func ensureFrame(key: String, url: String, coverURL: String?) async -> Bool {
        guard let artwork else { return false }
        let savedVideo = savedFile(key: key, kind: "video")
        if savedVideo == nil, artwork.hasCover(for: key) { return false }
        if savedVideo != nil, (artwork.hasCover(for: key) || artwork.hasVideoFrame(for: key)), artwork.hasFocus(for: key) { return false }
        // 取得に失敗した動画は、60秒のあいだ同じ要求を繰り返さない
        if let failedAt = frameFailures[key], Date().timeIntervalSince(failedAt) < 60 { return false }
        var resolvedCover = coverURL
        if !artwork.hasCover(for: key), resolvedCover == nil {
            do {
                resolvedCover = try await bilibili.info(url: url).thumbnailURL
            } catch {
                if (error as? BilibiliError)?.stopBatch == true { return true }
            }
        }
        if let file = savedVideo {
            await artwork.prepareForDownloadedVideo(file: file, key: key, coverURL: resolvedCover)
        } else {
            await artwork.fetch(key: key, urlString: resolvedCover)
        }
        if !artwork.hasImage(for: key) { frameFailures[key] = Date() }
        return false
    }

    /// このリストの曲のサムネイルを、順に取得する（1秒ずつ間隔をあけ、制限が出たら止める。利用者が押したときだけ）。
    func ensureFrames(entries: [EntryItem]) async {
        guard let artwork, framesTask == nil, artworkRefreshTask == nil else { return } // 実行中は、重ねて始めない
        framesTask = Task {}
        defer { framesTask = nil }
        for entry in entries where entry.type == "bilibili" {
            guard let url = entry.url, let key = entryKeys[entry.id] else { continue }
            let savedVideo = savedFile(key: key, kind: "video")
            if savedVideo == nil, artwork.hasCover(for: key) { continue }
            if savedVideo != nil, (artwork.hasCover(for: key) || artwork.hasVideoFrame(for: key)), artwork.hasFocus(for: key) { continue }
            if await ensureFrame(key: key, url: url, coverURL: nil) {
                message = "サムネイルの取得を止めました：Bilibiliから制限の応答がありました。時間を置いてください。"
                return
            }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
    }

    /// ライブラリ全曲のサムネイルを更新する。
    /// clearExisting == true のときは、旧低画質画像（frames/ を含む）と既存キャッシュをすべて削除してから全曲を最新画質（最大1920px）で再取得・再生成する。
    /// clearExisting == false のときは、既存の新規サムネイルを保ったまま未取得分だけを補完する。
    func rebuildAllArtwork(entries: [EntryItem], mediaDirectory: URL, clearExisting: Bool, scope: Set<String>? = nil) {
        guard let artwork, artworkRefreshTask == nil, framesTask == nil else { return }
        localFrameTask?.cancel()
        localFrameTask = nil
        artworkRefresh = ArtworkRefreshState(
            isRunning: true,
            done: 0,
            total: 0,
            updated: 0,
            failed: 0,
            currentTitle: clearExisting ? "古いサムネイルを削除しています…" : "対象を確認しています…",
            statusMessage: nil
        )
        artworkRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.artworkRefreshTask = nil }
            if clearExisting && scope == nil {
                self.artworkPostChain?.cancel()
                await self.artworkPostChain?.value
                _ = artwork.clearAll()
            }
            self.frameFailures.removeAll()
            let computedKeys = await self.refreshKeys(entries: entries)
            guard !Task.isCancelled else {
                self.artworkRefresh = ArtworkRefreshState(
                    isRunning: false,
                    done: 0,
                    total: 0,
                    updated: 0,
                    failed: 0,
                    currentTitle: "",
                    statusMessage: "サムネイルの更新を中止しました。"
                )
                return
            }

            // 同一動画・同一ローカルファイルは重複処理しない
            var seenKeys = Set<String>()
            var targets: [(key: String, entry: EntryItem)] = []
            for entry in entries {
                if let scope, !scope.contains(entry.id) { continue }
                if entry.type == "bilibili", entry.url != nil, let key = computedKeys[entry.id], seenKeys.insert(key).inserted {
                    if !clearExisting {
                        let savedVideo = self.savedFile(key: key, kind: "video")
                        if savedVideo == nil, artwork.hasCover(for: key) { continue }
                        if savedVideo != nil, (artwork.hasCover(for: key) || artwork.hasVideoFrame(for: key)), artwork.hasFocus(for: key) { continue }
                    }
                    targets.append((key, entry))
                } else if entry.type == "local", let name = entry.fileName {
                    let key = "local:" + name
                    guard seenKeys.insert(key).inserted else { continue }
                    let file = mediaDirectory.appendingPathComponent(name)
                    guard FileManager.default.fileExists(atPath: file.path) else { continue }
                    if !clearExisting, (artwork.hasVideoFrame(for: key) && artwork.hasFocus(for: key)) || artwork.knownWithoutFrame(key) { continue }
                    targets.append((key, entry))
                }
            }

            guard !targets.isEmpty else {
                self.artworkRefresh = ArtworkRefreshState(
                    isRunning: false,
                    done: 0,
                    total: 0,
                    updated: 0,
                    failed: 0,
                    currentTitle: "",
                    statusMessage: clearExisting
                        ? "古いサムネイルを削除しました。更新対象の曲はありません。"
                        : "すべての曲のサムネイルが取得済みです。"
                )
                return
            }

            var done = 0
            var updated = 0
            var failed = 0
            var stoppedByLimit = false
            let total = targets.count
            self.artworkRefresh = ArtworkRefreshState(isRunning: true, done: 0, total: total, updated: 0, failed: 0, currentTitle: "", statusMessage: nil)

            for item in targets {
                if Task.isCancelled { break }
                if clearExisting && scope != nil { await artwork.clearArtwork(for: item.key) }
                if Task.isCancelled { break }
                let title = item.entry.title.isEmpty ? "（無題）" : item.entry.title
                self.artworkRefresh = ArtworkRefreshState(isRunning: true, done: done, total: total, updated: updated, failed: failed, currentTitle: title, statusMessage: nil)

                if item.entry.type == "local", let name = item.entry.fileName {
                    let file = mediaDirectory.appendingPathComponent(name)
                    if await artwork.makeFrame(fromFile: file, key: item.key, force: clearExisting) {
                        updated += 1
                    } else if !artwork.knownWithoutFrame(item.key) {
                        failed += 1
                    }
                    done += 1
                    if done < total, !Task.isCancelled {
                        try? await Task.sleep(nanoseconds: 50_000_000)
                    }
                } else if let url = item.entry.url {
                    let savedVideo = self.savedFile(key: item.key, kind: "video")
                    var resolvedCover: String?
                    var requestedAPI = false
                    if !artwork.hasCover(for: item.key) {
                        requestedAPI = true
                        do {
                            resolvedCover = try await self.bilibili.info(url: url).thumbnailURL
                        } catch {
                            if (error as? BilibiliError)?.stopBatch == true {
                                stoppedByLimit = true
                                break
                            }
                        }
                    }
                    if Task.isCancelled { break }
                    if let file = savedVideo {
                        await artwork.prepareForDownloadedVideo(file: file, key: item.key, coverURL: resolvedCover)
                    } else {
                        await artwork.fetch(key: item.key, urlString: resolvedCover)
                    }
                    if artwork.hasCover(for: item.key) || artwork.hasVideoFrame(for: item.key) {
                        updated += 1
                    } else {
                        failed += 1
                    }
                    done += 1
                    if requestedAPI, done < total, !Task.isCancelled, self.artworkRefreshIntervalNanoseconds > 0 {
                        try? await Task.sleep(nanoseconds: self.artworkRefreshIntervalNanoseconds)
                    }
                }
            }

            let status: String
            if Task.isCancelled {
                status = "サムネイルの更新を中止しました（\(updated)件更新済み）。「未取得のサムネイルのみ取得」から続きを再開できます。"
            } else if stoppedByLimit {
                status = "Bilibiliから制限の応答があったため停止しました（\(updated)件更新済み）。時間を置いて「未取得のサムネイルのみ取得」から続きを再開してください。"
            } else if failed > 0 {
                status = "サムネイルの更新が完了しました（\(updated)件更新・\(failed)件未取得）。"
            } else {
                status = "サムネイルの更新が完了しました（\(updated)件更新）。"
            }
            self.artworkRefresh = ArtworkRefreshState(
                isRunning: false,
                done: done,
                total: total,
                updated: updated,
                failed: failed,
                currentTitle: "",
                statusMessage: status
            )
        }
    }

    /// 実行中の全曲サムネイル更新を中止する（それまでに更新された画像は残る）。
    func cancelArtworkRefresh() {
        artworkRefreshTask?.cancel()
    }

    /// ローカルの動画ファイルのサムネイル（目標の場面）を、順に作る。映像のないファイル（音声だけ）は、調べ直さない。
    func ensureLocalFrames(entries: [EntryItem], mediaDirectory: URL) {
        guard let artwork else { return }
        localFrameTask?.cancel()
        let targets = entries.filter { $0.type == "local" && $0.fileName != nil }
        guard !targets.isEmpty else { return }
        localFrameTask = Task {
            for entry in targets {
                if Task.isCancelled { break }
                guard let name = entry.fileName else { continue }
                let key = "local:" + name
                let file = mediaDirectory.appendingPathComponent(name)
                if (artwork.hasVideoFrame(for: key) && artwork.hasFocus(for: key)) || artwork.knownWithoutFrame(key) || !FileManager.default.fileExists(atPath: file.path) { continue }
                _ = await artwork.makeFrame(fromFile: file, key: key)
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
        }
    }

    /// 保存済みの動画ファイル（再生画面の「動画」表示）。
    func savedVideoFile(for entry: EntryItem) async -> URL? {
        guard let key = await key(for: entry) else { return nil }
        return savedFile(key: key, kind: "video")
    }

    func cachedSyncKey(for entry: EntryItem) -> String? {
        entry.type == "bilibili" ? entryKeys[entry.id] : nil
    }

    /// 曲の同期用メディアキー（再生回数の台帳のキー）。MediaProvider。
    func syncKeys(for entries: [EntryItem]) async -> [String?] {
        let keys = await mediaKeys(forURLs: entries.map { $0.url ?? "" })
        return zip(entries, keys).map { entry, key in entry.type == "bilibili" && entry.url != nil ? key : nil }
    }

    /// 動画のURLの一覧に対する同期用メディアキー（共通JS）。求められないURLはnil。
    func mediaKeys(forURLs urls: [String]) async -> [String?] {
        guard !urls.isEmpty else { return [] }
        do {
            let request = String(decoding: try JSONSerialization.data(withJSONObject: ["entries": urls.map { ["url": $0] }, "aliases": currentAliases()]), as: UTF8.self)
            guard let response = try JSONSerialization.jsonObject(with: Data(try await core.callAsync("MediaKeys", request).utf8)) as? [String: Any], let keys = response["keys"] as? [Any], keys.count == urls.count else { return urls.map { _ in nil } }
            return keys.map { $0 as? String }
        } catch { return urls.map { _ in nil } }
    }

    /// ZIPに同梱された保存済みの動画・音声を取り込む：ライブラリにある曲（取り込んだ曲・すでにあって保存のない曲）の分だけ。
    /// 端末内へ取り出して再生できるか確かめ、保存先へ移してから、記録（完了）を保存する。読み取れないものは取り込まず、数えて知らせる。
    func importDownloaded(from zipURL: URL, records: [ImportDownload], entries: [EntryItem]) async -> (imported: Int, failed: Int) {
        guard started else { return (0, records.count) }
        // 取り込み中に .onChange(of: store.document) の別 refreshKeys が世代を進めても、ここで計算したキー自体を直接照合に使う。
        let computed = await refreshKeys(entries: entries)
        let wanted = Set(computed.values)
        var allURLs: [String] = []
        var candidateIndices: [[Int]] = []
        for record in records {
            var indices: [Int] = []
            var seenURL = Set<String>()
            for candidate in [record.url] + record.aliases where !candidate.isEmpty && seenURL.insert(candidate).inserted {
                indices.append(allURLs.count)
                allURLs.append(candidate)
            }
            candidateIndices.append(indices)
        }
        let resolvedKeys = await mediaKeys(forURLs: allURLs)
        var imported = 0, failed = 0
        let archive: ZipArchive
        do {
            archive = try await Task.detached { try ZipArchive(source: try FileSource(url: zipURL)) }.value
        } catch {
            return (0, records.count)
        }
        nonisolated(unsafe) let sharedArchive = archive
        for (record, indices) in zip(records, candidateIndices) {
            guard let key = indices.compactMap({ resolvedKeys[$0] }).first(where: { wanted.contains($0) }) else { continue }
            if covered(key: key, kind: record.kind) { continue }
            let staging = directory.appendingPathComponent(".dl-import-" + UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            do {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try Self.ensureSpace(for: record.bytes, at: directory)
                let name = UUID().uuidString.lowercased() + (record.kind == "video" ? ".mp4" : ".m4a")
                let staged = staging.appendingPathComponent(name)
                let media = record.media
                try await Task.detached {
                    try sharedArchive.extract(media, to: staged)
                }.value
                let duration = try await MediaProcessor.validate(file: staged, needsVideo: record.kind == "video", expectedDuration: record.duration)
                let meanDb = await VolumeLeveling.meanDb(of: staged)
                // 取り出している間に、同じ曲の保存が始まった・終わった場合は、重ねて記録しない
                if covered(key: key, kind: record.kind) { continue }
                let destination = directory.appendingPathComponent(name)
                try FileManager.default.moveItem(at: staged, to: destination)
                if let meanDb { LoudnessCache.shared.store(destination, meanDb: meanDb) }
                var saved = DeviceMediaRecord(key: key, kind: record.kind, state: .completed)
                saved.fileName = name
                saved.quality = record.height
                saved.duration = duration
                saved.bytes = record.bytes
                if record.kind == "video", let artwork {
                    let length = record.duration
                    enqueueArtworkPost { await artwork.prepareForDownloadedVideo(file: destination, key: key, duration: length) }
                }
                if await save(saved) { imported += 1 } else { try? FileManager.default.removeItem(at: destination); failed += 1 }
            } catch { failed += 1 }
        }
        return (imported, failed)
    }

    /// 一覧の曲のキーを、共通JSで1回にまとめて求める。
    @discardableResult
    func refreshKeys(entries: [EntryItem]) async -> [String: String] {
        refreshKeysGeneration += 1
        let mine = refreshKeysGeneration
        // ローカルのファイルの曲：サムネイル用のキー（ファイル名）。Bilibiliの曲は、共通JSのメディアキー
        var locals: [String: String] = [:]
        for entry in entries where entry.type == "local" { if let name = entry.fileName { locals[entry.id] = "local:" + name } }
        let targets = entries.filter { $0.type == "bilibili" && $0.url != nil }
        guard !targets.isEmpty else { if entryKeys != locals { entryKeys = locals }; return locals }
        do {
            let request = String(decoding: try JSONSerialization.data(withJSONObject: ["entries": targets.map { ["url": $0.url ?? ""] }, "aliases": currentAliases()]), as: UTF8.self)
            guard let response = try JSONSerialization.jsonObject(with: Data(try await core.callAsync("MediaKeys", request).utf8)) as? [String: Any], let keys = response["keys"] as? [Any], keys.count == targets.count else { return entryKeys }
            var result = locals
            for (entry, key) in zip(targets, keys) { if let key = key as? String { result[entry.id] = key } }
            if mine == refreshKeysGeneration, result != entryKeys { entryKeys = result }
            return result
        } catch { return entryKeys }
    }

    func record(key: String, kind: String = "audio") -> DeviceMediaRecord? { records["\(key)|\(kind)"] }

    func savedKind(_ entry: EntryItem) -> String? {
        guard entry.type == "bilibili", let key = entryKeys[entry.id] else { return nil }
        if savedFile(key: key, kind: "video") != nil { return "video" }
        return savedFile(key: key) != nil ? "audio" : nil
    }

    func isSaved(_ entry: EntryItem) -> Bool {
        guard entry.type == "bilibili", let key = entryKeys[entry.id] else { return false }
        return savedFile(key: key) != nil || savedFile(key: key, kind: "video") != nil
    }

    /// 保存済み（完了）の音声ファイル。実体を確認してから返す。
    func savedFile(key: String, kind: String = "audio") -> URL? {
        guard let record = record(key: key, kind: kind), record.state == .completed, let name = record.fileName else { return nil }
        let url = directory.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // MARK: 保存

    /// kind：audio（既定）または video。同じキー・形式が進行中なら、重ねて始めない。
    func save(entry: EntryItem, kind: String = "audio", height: Int = DownloadService.preferredHeight) {
        guard entry.type == "bilibili", let url = entry.url, !removingAll else { return }
        let height = kind == "video" ? height : 720 // 音声には画質を使わない
        let previous = chain
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !self.removingAll, !Task.isCancelled, let key = await self.cachedOrResolvedKey(for: entry) else { return }
            guard !self.removingAll else { return }
            if self.covered(key: key, kind: kind) { return }
            let task = Task { await self.begin(key: key, kind: kind, url: url, title: entry.title, height: height) }
            self.running["\(key)|\(kind)"] = task
            await task.value
            self.running["\(key)|\(kind)"] = nil
        }
        chain = task
    }

    /// プレイリスト単位の保存：曲を1つずつ、間隔をあけて始める（続けて大量の要求を送らない）。すでに保存済み・保存中の曲は飛ばす。
    /// 拒否・制限（ログイン要・混雑・配信先の拒否）が出たら、そこで止めて知らせる（回避しない）。
    func saveAll(entries: [EntryItem], kind: String, height: Int = DownloadService.preferredHeight) {
        batchTask?.cancel()
        let targets = entries.filter { $0.type == "bilibili" && $0.url != nil }
        guard !targets.isEmpty else { return }
        batchStopped = false
        batchID += 1
        let mine = batchID
        batchTargets = targets
        batchKind = kind
        batch = (0, targets.count)
        batchTask = Task { [weak self] in
            guard let self else { return }
            for (index, entry) in targets.enumerated() {
                if Task.isCancelled || self.batchStopped { break }
                self.batch = (index, targets.count)
                guard let key = await self.cachedOrResolvedKey(for: entry) else { continue }
                if Task.isCancelled || self.batchStopped || self.batchID != mine { break }
                if self.covered(key: key, kind: kind) { continue }
                self.save(entry: entry, kind: kind, height: height)
                await self.chain?.value
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if self.batchID == mine {
                self.batch = nil
                self.batchTargets = []
                if !Task.isCancelled && !self.batchStopped {
                    self.scheduleAutoDownload(delayNanoseconds: 2_000_000_000)
                }
            } // 新しいまとめての保存が始まっていたら、その表示を消さない
        }
    }

    /// 自動オフライン保存ストアとライブラリ参照を接続し、Wi-Fi 復帰時の自動トリガーを有効化する。
    func bindAutoDownloads(_ store: AutoDownloadStore, documentProvider: @escaping () -> LibraryDocument?) {
        autoDownloads = store
        autoDownloadDocumentProvider = documentProvider
        wifiMonitor.onWiFiConnected = { [weak self] in
            self?.scheduleAutoDownload(delayNanoseconds: 1_500_000_000)
        }
    }

    /// 起動時・曲追加時・同期反映時・設定変更時に、未保存の自動保存対象曲だけを静かにキューへ投入する。
    func scheduleAutoDownload(resetPause: Bool = false, clearAttempted: Bool = false, delayNanoseconds: UInt64 = 1_500_000_000) {
        if resetPause { autoDownloadPaused = false }
        if clearAttempted { autoDownloadAttempted.removeAll() }
        guard !autoDownloadPaused, autoDownloads != nil else { return }
        autoDownloadTask?.cancel()
        autoDownloadTask = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard let self, !Task.isCancelled, !self.autoDownloadPaused else { return }
            guard self.batch == nil, self.running.isEmpty, self.transfers.jobs().isEmpty else { return }
            if UserDefaults.standard.bool(forKey: "downloadWiFiOnly"), self.wifiMonitor.hasKnownStatus, !self.wifiMonitor.isOnWiFi {
                return
            }
            guard let store = self.autoDownloads, let doc = self.autoDownloadDocumentProvider?() else { return }
            store.prune(validPlaylistIds: Set(doc.playlists.map(\.id)))
            let pending = store.collectPending(
                document: doc,
                isSaved: { [weak self] entry, kind in
                    guard let self, let key = self.entryKeys[entry.id] else { return false }
                return self.covered(key: key, kind: kind)
                },
                attempted: self.autoDownloadAttempted
            )
            guard let first = pending.first, !first.entries.isEmpty else { return }
            self.autoDownloadAttempted.formUnion(first.attemptKeys)
            self.saveAll(entries: first.entries, kind: first.kind)
        }
    }

    /// まとめての保存を止め、取得中のものも取り消す（entries：対象の曲）。
    func cancelAll() {
        autoDownloadPaused = true
        autoDownloadTask?.cancel()
        batchTask?.cancel()
        batch = nil
        let targets = batchTargets
        batchTargets = []
        // 始めたときの対象・形式で取り消す（entryKeys 未計算だった曲は進行中の全同形式レコードも確認）
        for entry in targets where entry.type == "bilibili" {
            if let key = entryKeys[entry.id] {
                if record(key: key, kind: batchKind)?.state.inProgress == true || running["\(key)|\(batchKind)"] != nil {
                    cancel(key: key, kind: batchKind)
                }
            }
        }
        for (id, task) in running where id.hasSuffix("|\(batchKind)") {
            task.cancel()
        }
        for job in transfers.jobs() where job.kind == batchKind {
            cancel(key: job.key, kind: job.kind)
        }
    }

    /// 取り消す。準備中は処理を止め、取得中は通信を止めて作業を消し、仕上げ中は、区切りで止める。
    func cancel(key: String, kind: String = "audio") {
        let id = "\(key)|\(kind)"
        running[id]?.cancel()
        guard let job = transfers.jobs().first(where: { $0.key == key && $0.kind == kind }) else {
            // 通信もジョブもないのに「保存中」のまま残った記録は、取り消しで解消できる
            if running[id] == nil, let record = record(key: key, kind: kind), record.state.inProgress {
                var next = record
                next.state = .cancelled
                next.message = "取り消しました。"
                Task { await self.update(next) }
            }
            return
        }
        if finishing.contains(job.id) { cancelRequested.insert(id); return }
        Task { await self.abort(job, message: "取り消しました。", state: .cancelled) }
    }

    /// 保存を削除する（この記録が持つファイルだけ。他の記録が参照するファイルは消さない）。曲そのものは消えない。
    func remove(key: String, kind: String = "audio") async {
        guard let record = record(key: key, kind: kind), !record.state.inProgress else { return }
        if let name = record.fileName, !(await catalog.isReferenced(fileName: name, except: record.id)) { try? FileManager.default.removeItem(at: directory.appendingPathComponent(name)) }
        try? await catalog.remove(key: key, kind: kind)
        await publish()
    }

    private func update(_ record: DeviceMediaRecord) async {
        _ = await save(record)
    }

    struct Duplicate: Identifiable {
        let video: DeviceMediaRecord
        let audio: DeviceMediaRecord
        var id: String { video.key }
    }

    var duplicates: [Duplicate] {
        records.values.compactMap { video in
            guard video.kind == "video", video.state == .completed, video.duration > 0,
                  let audio = record(key: video.key, kind: "audio"), audio.state == .completed,
                  audio.duration > 0, abs(audio.duration - video.duration) <= max(1, video.duration * 0.005)
            else { return nil }
            return Duplicate(video: video, audio: audio)
        }
    }

    @Published private(set) var organizing = false

    func organize(_ candidates: [Duplicate]) async {
        guard started, !organizing, !removingAll else { return }
        organizing = true
        defer { organizing = false }
        var removed = 0
        for pair in candidates {
            guard !Task.isCancelled, !removingAll else { break }
            guard let file = savedFile(key: pair.id, kind: "video"),
                  let audioFile = savedFile(key: pair.id),
                  let duration = try? await MediaProcessor.validate(file: file, needsVideo: true, expectedDuration: pair.audio.duration),
                  abs(duration - pair.audio.duration) <= max(1, pair.audio.duration * 0.005),
                  await MediaProcessor.comparableAudio(video: file, audio: audioFile),
                  !Task.isCancelled, !transfers.jobs().contains(where: { $0.key == pair.id })
            else { continue }
            do {
                let done = try await catalog.retireAudio(after: pair.video, excludingInUse: inUseFileNames?() ?? [], expectedAudio: pair.audio)
                if done, await catalog.record(key: pair.id, kind: "audio") == nil { removed += 1 }
            } catch { continue }
        }
        await publish()
        message = "重複音声を\(removed)件整理しました。見送り \(candidates.count - removed)件（使用中・音質差・検証失敗など）。"
    }

    private func attemptRetireAudio(after video: DeviceMediaRecord) async {
        let inUse = inUseFileNames?() ?? []
        do {
            let done = try await catalog.retireAudio(after: video, excludingInUse: inUse)
            if done { deferredRetireKeys.remove(video.key) }
            else { deferredRetireKeys.insert(video.key) }
        } catch {
            deferredRetireKeys.insert(video.key)
        }
    }

    /// 再生終了・曲切替のタイミングで、使用中だったため延期した旧音声を安全に整理する。
    func retireDeferredAudio() {
        guard started, !deferredRetireKeys.isEmpty else { return }
        retireDeferredTask?.cancel()
        retireDeferredTask = Task { [weak self] in
            await self?.retireDeferredAudioNow()
        }
    }

    func retireDeferredAudioNow() async {
        guard started, !deferredRetireKeys.isEmpty else { return }
        let keys = Array(deferredRetireKeys)
        var retired = false
        for key in keys {
            guard !Task.isCancelled else { return }
            guard let video = await catalog.record(key: key, kind: "video"), video.state == .completed else {
                deferredRetireKeys.remove(key)
                continue
            }
            let before = await catalog.record(key: key, kind: "audio")
            await attemptRetireAudio(after: video)
            if before != nil, await catalog.record(key: key, kind: "audio") == nil { retired = true }
        }
        if retired { await publish() }
    }

    private func save(_ record: DeviceMediaRecord) async -> Bool {
        var saved = true
        do {
            try await catalog.upsert(record)
            if record.state == .completed {
                if record.kind == "video" {
                    await attemptRetireAudio(after: record)
                } else if let video = await catalog.record(key: record.key, kind: "video"), video.state == .completed,
                          let file = savedFile(key: record.key, kind: "video"),
                          (try? await MediaProcessor.validate(file: file, needsVideo: true, expectedDuration: video.duration)) != nil {
                    await attemptRetireAudio(after: video)
                }
            }
        } catch { saved = false; message = "保存の記録を書き込めません：\(ErrorText.safe(error))" }
        await publish()
        return saved
    }

    /// 配信先解決（API）の失敗が待機再試行の対象かどうか。認証切れ・レート制限・リスク制御・保護動画・キャンセルは再試行しない。
    private static func shouldRetryResolve(_ error: Error) -> Bool {
        if error is CancellationError || (error as? DownloadError)?.isCancelled == true { return false }
        if let bili = error as? BilibiliError {
            if bili.stopBatch { return false }
            if let status = bili.httpStatus { return status == 403 || status >= 500 }
            return false
        }
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        return false
    }

    /// 準備：配信先を決め、空き容量を確認し、取得（背面でも続く）を始める。HTTP 403・5xx・一時通信障害は待機して上限回数まで再試行する。
    func covered(key: String, kind: String) -> Bool {
        if kind == "audio", savedFile(key: key, kind: "video") != nil || record(key: key, kind: "video")?.state.inProgress == true { return true }
        return record(key: key, kind: kind)?.state.inProgress == true || savedFile(key: key, kind: kind) != nil
    }

    private func begin(key: String, kind: String, url: String, title: String, height: Int = 720, attempt: Int = 0, reuseAudio: Bool = true) async {
        let id = "\(key)|\(kind)"
        var record = DeviceMediaRecord(key: key, kind: kind, state: .preparing)
        record.message = attempt > 0 ? "再試行中（\(attempt)/\(maxRetries)回目）" : nil
        await update(record)
        #if canImport(UIKit)
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "favecus-download-prepare") { UIApplication.shared.endBackgroundTask(background); background = .invalid }
        defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        #endif
        var job: DownloadJob?
        var currentAttempt = attempt
        do {
            let media: ResolvedMedia
            while true {
                do {
                    media = try await bilibili.resolve(url: url, kind: kind, height: height)
                    break
                } catch {
                    if currentAttempt < maxRetries && Self.shouldRetryResolve(error) {
                        currentAttempt += 1
                        record.state = .preparing
                        record.message = "再試行待機中（\(currentAttempt)/\(maxRetries)回目）"
                        await update(record)
                        if retryDelayNanoseconds > 0 { try await Task.sleep(nanoseconds: retryDelayNanoseconds) }
                        try Task.checkCancellation()
                        record.message = "再試行中（\(currentAttempt)/\(maxRetries)回目）"
                        await update(record)
                        continue
                    }
                    throw error
                }
            }
            try Task.checkCancellation()
            Task { if await self.ensureFrame(key: key, url: url, coverURL: media.thumbnailURL) { self.batchStopped = true } }
            guard media.layout == "dash" || media.layout == "muxed" else { throw DownloadError.message("この形式（分割された配信）は、保存に対応していません。") }
            var useLocalAudio = false
            if reuseAudio, kind == "video", media.layout == "dash", media.streams.count == 2, media.duration > 0,
               let audio = savedFile(key: key), audio.pathExtension == "m4a",
               let length = try? await MediaProcessor.validate(file: audio, needsVideo: false, expectedDuration: media.duration),
               let bytes = self.record(key: key, kind: "audio")?.bytes, length > 0,
               Double(bytes) * 8 / length >= Double(media.streams[1].bandwidth) {
                useLocalAudio = abs(length - media.duration) <= max(1, media.duration * 0.005)
            }
            let wanted = useLocalAudio ? Array(media.streams.prefix(1)) : media.streams
            let expected = wanted.reduce(0) { $0 + $1.size }
            try Self.ensureSpace(for: Int64(expected), at: directory)
            record.state = .downloading
            record.quality = media.height ?? 0
            record.message = nil
            await update(record)
            let streams = wanted.enumerated().map { index, stream in
                JobStream(urls: stream.urls, size: stream.size, ext: media.layout == "dash" && media.streams.count == 2 && index == 1 ? "m4a" : "mp4")
            }
            try Task.checkCancellation() // ここから先は、ジョブを作って取得を始める
            let made = DownloadJob(id: UUID().uuidString.lowercased(), key: key, kind: kind, title: title, quality: media.height ?? 0, duration: media.duration, layout: useLocalAudio ? "dash-local" : media.layout, streams: streams, createdAt: Date().timeIntervalSince1970, referer: url, thumbnailURL: media.thumbnailURL, thumbnailVideo: media.thumbnailVideo, retryCount: currentAttempt, requestedHeight: height)
            job = made
            jobRecords[made.id] = made.recordId
            try transfers.start(made)
        } catch {
            if let job { await transfers.cancel(job.id); transfers.remove(job.id) }
            progress[id] = nil
            // ログインが必要・リスク制御・混雑・配信先の拒否は、続けて次の曲を要求せず、まとめての保存を止める
            if (error as? BilibiliError)?.stopBatch == true || (error as? DownloadError)?.isRefusal == true {
                batchStopped = true
                message = "まとめての保存を止めました：\(Self.describe(error))"
            }
            if error is CancellationError || (error as? DownloadError)?.isCancelled == true {
                record.state = .cancelled
                record.message = "取り消しました。"
            } else {
                record.state = .failed
                record.message = Self.describe(error)
            }
            record.fileName = nil
            await update(record)
        }
    }

    /// 取得の状態を見て、失敗なら再試行または停止し、揃っていれば仕上げる。通信中なら何もしない（live が分かるとき＝起動直後は、通信も作業もないジョブを失敗にする）。
    private func evaluate(_ id: String, live: Set<String>? = nil) async {
        guard started, !finishing.contains(id), let job = transfers.job(id) else { return }
        let statuses = transfers.status(of: job)
        if let failed = statuses.compactMap({ status -> (String, Bool, Bool)? in if case .failed(let text, let refused, let retryable) = status { return (text, refused, retryable) } else { return nil } }).first {
            // HTTP 403・5xx・一時通信障害は5秒待機後に配信URLの解決から再試行する（上限回数まで）
            if !failed.1, failed.2, job.retryCount < maxRetries, let sourceURL = job.referer {
                await scheduleRetry(job, sourceURL: sourceURL, nextAttempt: job.retryCount + 1)
                return
            }
            // 配信先の拒否（401・412・429）は、まとめての保存を止める（続けて次の曲を要求しない）
            if failed.1 { batchStopped = true; message = "まとめての保存を止めました：" + failed.0 }
            await abort(job, message: failed.0, state: .failed)
            return
        }
        if statuses.allSatisfy({ if case .done = $0 { return true } else { return false } }) {
            finishing.insert(id)
            await finish(job, files: statuses.compactMap { if case .done(let url) = $0 { return url } else { return nil } })
            finishing.remove(id)
            return
        }
        if let live, !live.contains(id) {
            await abort(job, message: "中断されました。もう一度保存してください。", state: .failed)
        }
    }

    /// 失敗したジョブを片付け、一定時間待機したあとに配信 URL の再解決からダウンロードをやり直す。
    private func scheduleRetry(_ job: DownloadJob, sourceURL: String, nextAttempt: Int) async {
        guard !finishing.contains(job.id) else { return }
        finishing.insert(job.id)
        await transfers.cancel(job.id)
        transfers.remove(job.id)
        jobRecords.removeValue(forKey: job.id)
        progress[job.recordId] = nil
        if cancelRequested.remove(job.recordId) != nil {
            var cancelled = DeviceMediaRecord(key: job.key, kind: job.kind, state: .cancelled)
            cancelled.quality = job.quality
            cancelled.message = "取り消しました。"
            await update(cancelled)
            finishing.remove(job.id)
            return
        }
        var waiting = DeviceMediaRecord(key: job.key, kind: job.kind, state: .preparing)
        waiting.quality = job.quality
        waiting.message = "再試行待機中（\(nextAttempt)/\(maxRetries)回目）"
        await update(waiting)
        finishing.remove(job.id)

        let recordId = job.recordId
        let delay = retryDelayNanoseconds
        let task = Task { [weak self] in
            guard let self else { return }
            do {
                if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                try Task.checkCancellation()
            } catch {
                var cancelled = DeviceMediaRecord(key: job.key, kind: job.kind, state: .cancelled)
                cancelled.quality = job.quality
                cancelled.message = "取り消しました。"
                await self.update(cancelled)
                self.running[recordId] = nil
                return
            }
            guard !self.removingAll else {
                self.running[recordId] = nil
                return
            }
            await self.begin(key: job.key, kind: job.kind, url: sourceURL, title: job.title, height: job.requestedHeight, attempt: nextAttempt, reuseAudio: job.layout == "dash-local")
            self.running[recordId] = nil
        }
        running[recordId] = task
    }

    /// 失敗・取り消し：通信を止め、作業を消し、記録を更新する。
    private func abort(_ job: DownloadJob, message: String, state: DeviceMediaState) async {
        guard !finishing.contains(job.id) else { return }
        finishing.insert(job.id)
        cancelRequested.remove(job.recordId)
        await transfers.cancel(job.id)
        transfers.remove(job.id)
        var record = DeviceMediaRecord(key: job.key, kind: job.kind, state: state)
        record.quality = job.quality
        record.message = message
        progress[job.recordId] = nil
        await update(record)
        finishing.remove(job.id)
    }

    /// 仕上げ：（映像は音声と）結合・検証して、保存先へ移す。アプリが背面でも、与えられた時間の範囲で進める
    /// （時間切れで中断されても、取得したファイルとジョブが残るので、次に前面へ戻ったとき・再起動後に続きから仕上げる）。
    private func finish(_ job: DownloadJob, files: [URL]) async {
        let id = job.recordId
        #if canImport(UIKit)
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "favecus-download-finish") { UIApplication.shared.endBackgroundTask(background); background = .invalid }
        defer { if background != .invalid { UIApplication.shared.endBackgroundTask(background) } }
        #endif
        var record = DeviceMediaRecord(key: job.key, kind: job.kind, state: .processing)
        record.quality = job.quality
        await update(record)
        let staging = transfers.staging(job.id)
        // 前回の仕上げの途中のファイルを消す（取得したファイルだけを残す）
        for name in (try? FileManager.default.contentsOfDirectory(atPath: staging.path)) ?? [] where !name.hasPrefix("stream-") {
            try? FileManager.default.removeItem(at: staging.appendingPathComponent(name))
        }
        do {
            let name = "\(UUID().uuidString.lowercased()).\(job.kind == "video" ? "mp4" : "m4a")"
            let output = staging.appendingPathComponent(name)
            record.state = .validating
            await update(record)
            let duration: Double
            if job.kind == "video", job.layout == "dash-local", files.count == 1 {
                do {
                    guard let audio = savedFile(key: job.key) else { throw DownloadError.message("保存音声が見つかりません。") }
                    duration = try await MediaProcessor.mergeVideo(video: files[0], audio: audio, output: output, expectedDuration: job.duration)
                } catch {
                    guard !cancelRequested.contains(id), !Task.isCancelled, !removingAll, let url = job.referer else { throw error }
                    transfers.remove(job.id)
                    jobRecords.removeValue(forKey: job.id)
                    progress[id] = nil
                    await begin(key: job.key, kind: "video", url: url, title: job.title, height: job.requestedHeight, attempt: job.retryCount, reuseAudio: false)
                    return
                }
            } else if job.kind == "video", job.layout == "dash", files.count == 2 {
                do { duration = try await MediaProcessor.mergeVideo(video: files[0], audio: files[1], output: output, expectedDuration: job.duration) }
                catch {
                    // 結合に失敗：音声だけの保存は残せるよう、音声の取得済みファイルを使う（映像の保存は失敗として記録する）
                    let audio = self.record(key: job.key, kind: "audio")?.state
                    let audioJob = transfers.jobs().contains { $0.key == job.key && $0.kind == "audio" }
                    if !audioJob, audio == nil || audio == .failed || audio == .cancelled || audio == .notDownloaded { await saveAudioFallback(key: job.key, audioFile: files[1], duration: job.duration, staging: staging) }
                    throw error
                }
            } else if job.kind == "video", job.layout == "muxed" {
                try FileManager.default.copyItem(at: files[0], to: output)
                duration = try await MediaProcessor.validate(file: output, needsVideo: true, expectedDuration: job.duration)
            } else {
                duration = try await MediaProcessor.finalizeAudio(input: files[0], output: output, expectedDuration: job.duration)
            }
            let meanDb = await VolumeLeveling.meanDb(of: output)
            if cancelRequested.contains(id) { throw DownloadError.cancelled } // 仕上げの間に取り消されたら、完了にしない
            let destination = directory.appendingPathComponent(name)
            try FileManager.default.moveItem(at: output, to: destination)
            if let meanDb { LoudnessCache.shared.store(destination, meanDb: meanDb) }
            record.state = .completed
            record.fileName = name
            record.duration = duration
            record.bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            record.message = nil
            // 案A／案2：動画保存はローカル2段階探索→勝った1箇所を1080p Range取得（360p/720p保存時）、音声保存は表紙不良時のみ代表3時点を1080p Range取得する
            if let artwork {
                let key = job.key, length = job.duration, thumbURL = job.thumbnailURL, thumbVideo = job.thumbnailVideo, referer = job.referer, quality = job.quality
                if job.kind == "video" {
                    enqueueArtworkPost { await artwork.prepareForDownloadedVideo(file: destination, key: key, coverURL: thumbURL, duration: length, videoHeight: quality, thumbnailVideo: thumbVideo, referer: referer) }
                } else {
                    enqueueArtworkPost { await artwork.prepareForDownloadedAudio(key: key, coverURL: thumbURL, duration: length, thumbnailVideo: thumbVideo, referer: referer) }
                }
            }
        } catch {
            if (error as? DownloadError)?.isCancelled == true || error is CancellationError {
                record.state = .cancelled
                record.message = "取り消しました。"
            } else {
                record.state = .failed
                record.message = Self.describe(error)
            }
            record.fileName = nil
        }
        cancelRequested.remove(id)
        progress[id] = nil
        // 記録を保存できたときだけ、ジョブを消す（保存できなければ、取得したファイルとジョブを残し、次に続きから仕上げる）
        if await save(record) {
            transfers.remove(job.id)
        } else if record.state == .completed, let name = record.fileName {
            try? FileManager.default.moveItem(at: directory.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
    }

    private func saveAudioFallback(key: String, audioFile: URL, duration: Double, staging: URL) async {
        let name = "\(UUID().uuidString.lowercased()).m4a"
        let output = staging.appendingPathComponent(name)
        guard let measured = try? await MediaProcessor.finalizeAudio(input: audioFile, output: output, expectedDuration: duration) else { return }
        let destination = directory.appendingPathComponent(name)
        guard (try? FileManager.default.moveItem(at: output, to: destination)) != nil else { return }
        await LoudnessCache.shared.prepare(destination)
        var record = DeviceMediaRecord(key: key, kind: "audio", state: .completed)
        record.fileName = name
        record.duration = measured
        record.bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
        if !(await save(record)) {
            try? FileManager.default.removeItem(at: destination)
        }
    }

    /// 記録（downloads.json）には、署名つきの配信URLを含みうる通信エラーの詳細を残さない。
    private static func describe(_ error: Error) -> String {
        ErrorText.safe(error)
    }

    static func ensureSpace(for bytes: Int64, at url: URL) throws {
        guard bytes > 0 else { return }
        let available = (try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? Int64.max
        if available < bytes + bytes / 5 + 100 * 1024 * 1024 { throw DownloadError.message("空き容量が足りません。不要なデータを消してから、もう一度お試しください。") }
    }

    // MARK: オンライン再生

    /// 再生に使う音声ファイル。保存済みならそれ、なければ一時ファイルへ取得する（オンライン再生）。同じ曲の取得が重なったら、1つにまとめる。取得できなければ、理由つきで失敗する（再試行や回避はしない）。
    /// 音声を保存していなくても、動画を保存済みなら、その音声を使う（動画だけを保存した曲が、オフラインで再生できないのを防ぐ）。
    func playableFile(for entry: EntryItem) async throws -> URL {
        guard let key = await key(for: entry), let url = entry.url else { throw DownloadError.message("この曲の情報を確認できません。") }
        if let saved = savedFile(key: key) ?? savedFile(key: key, kind: "video") { return saved }
        if let existing = fetching[key] { return try await existing.value }
        let task = Task { try await self.fetchOnline(key: key, url: url) }
        fetching[key] = task
        defer { fetching[key] = nil }
        let file = try await task.value
        served = Array((served.filter { $0 != file } + [file]).suffix(3))
        return file
    }

    private func fetchOnline(key: String, url: String) async throws -> URL {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let name = key.replacingOccurrences(of: ":", with: "_") + ".m4a"
        let cached = cacheDirectory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: cached.path), (try? await MediaProcessor.validate(file: cached, needsVideo: false, expectedDuration: 0)) != nil {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cached.path)
            return cached
        }
        let staging = cacheDirectory.appendingPathComponent(".dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let media = try await bilibili.resolve(url: url, kind: "audio")
        Task { if await self.ensureFrame(key: key, url: url, coverURL: media.thumbnailURL) { self.batchStopped = true } }
        try Self.ensureSpace(for: Int64(media.streams.reduce(0) { $0 + $1.size }), at: cacheDirectory)
        let files = try await downloader.download(streams: media.streams, into: staging) { _ in }
        guard let first = files.first else { throw DownloadError.message("配信先から取得できません。") }
        let output = staging.appendingPathComponent(name)
        _ = try await MediaProcessor.finalizeAudio(input: first, output: output, expectedDuration: media.duration)
        // 再生中のファイルを置き換えない：再生に渡している最中の名前とぶつかる場合は別名へ移して壊れたキャッシュを返さない
        var destination = cached
        if FileManager.default.fileExists(atPath: cached.path) {
            if served.contains(cached) {
                destination = cacheDirectory.appendingPathComponent(key.replacingOccurrences(of: ":", with: "_") + "-\(UUID().uuidString.prefix(8)).m4a")
            } else {
                try? FileManager.default.removeItem(at: cached)
            }
        }
        try FileManager.default.moveItem(at: output, to: destination)
        trimCache(keeping: [destination] + served)
        return destination
    }

    /// 大量ダウンロード完了時に 1920px サムネイル抽出タスクが並列爆発しないよう直列化する。
    private func enqueueArtworkPost(_ work: @escaping @MainActor () async -> Void) {
        let previous = artworkPostChain
        artworkPostChain = Task {
            await previous?.value
            await work()
        }
    }

    /// 一時ファイルが上限を超えたら、古いものから消す（いま取得したもの・直近に再生へ渡したものは消さない。自分のキャッシュだけ）。
    private func trimCache(keeping: [URL]) {
        let cacheDir = cacheDirectory
        let keep = Set(keeping)
        let limit = Self.cacheLimit
        Task.detached(priority: .utility) {
            let manager = FileManager.default
            guard let names = try? manager.contentsOfDirectory(atPath: cacheDir.path) else { return }
            var items: [(url: URL, date: Date, size: Int64)] = names.filter { !$0.hasPrefix(".") }.compactMap { name in
                let url = cacheDir.appendingPathComponent(name)
                guard let attributes = try? manager.attributesOfItem(atPath: url.path) else { return nil }
                return (url, (attributes[.modificationDate] as? Date) ?? .distantPast, (attributes[.size] as? NSNumber)?.int64Value ?? 0)
            }
            items.sort { $0.date < $1.date }
            var total = items.reduce(0) { $0 + $1.size }
            for item in items where total > limit && !keep.contains(item.url) {
                try? manager.removeItem(at: item.url)
                total -= item.size
            }
        }
    }
}
