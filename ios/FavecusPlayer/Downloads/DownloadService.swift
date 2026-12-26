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
    /// 保存を受け付けたことの短い知らせ（数秒で消える）。
    struct SaveNotice: Equatable { let id = UUID(); let text: String; let symbol: String }
    @Published private(set) var saveNotice: SaveNotice?
    private var saveNoticeTask: Task<Void, Never>?
    /// 曲ID → 同期用メディアキー（Bilibiliの曲）。一覧の表示（保存の状態・サムネイル）で使う。
    @Published var entryKeys: [String: String] = [:]
    /// サムネイルの取得（配信先を取得できたときに1回だけ）。
    var artwork: ArtworkStore?
    /// 再生中など現在使用しているファイル名（旧音声の自動整理から保護する）。
    var inUseFileNames: (() -> Set<String>)?
    private var deferredRetireKeys: Set<String> = []
    private var retireDeferredTask: Task<Void, Never>?

    private let catalog: DownloadCatalog
    let bilibili: BilibiliService
    let downloader: MediaDownloader
    private let transfers: BackgroundTransfers
    let core: SharedCore
    private let aliasesProvider: (() -> [[String: String]])?
    let directory: URL      // 保存したメディア（バックアップ対象外・初回ロック解除までの保護）
    let cacheDirectory: URL // オンライン再生用の一時ファイル（容量を超えたら古いものから消す）
    private var chain: Task<Void, Never>?
    private struct RunningEntry { let token: UUID; let task: Task<Void, Never> }
    /// 保存待ちの1件（同時に進める数を超えた分。保存タブの「保存待ち」に出す）。
    struct QueuedDownload: Identifiable {
        var id: String { "\(key)|\(kind)" }
        let entry: EntryItem
        let key: String
        let url: String
        let kind: String
        let height: Int
        let audioForStillVideo: Bool
    }
    private var running: [String: RunningEntry] = [:]
    private var finishing: Set<String> = []       // 仕上げ中のジョブID（重ねて仕上げない）
    private var cancelRequested: Set<String> = [] // 仕上げ中に取り消された記録ID
    private var reconciling = false
    private var removingAll = false
    var started = false                  // 記録を読み込み終えるまで、取得の結果を処理しない（読み込み前に仕上げて、記録を失わないため）
    var isStarted: Bool { started }
    /// ダウンロード完了後のサムネイル後処理（最大3並列の有界キュー）。
    var artworkPostQueue: [@MainActor () async -> Void] = []
    var artworkPostTasks: [UUID: Task<Void, Never>] = [:]
    let maxConcurrentArtworkPosts = 3
    /// 同時進行するダウンロード曲数の上限（50曲以上が一気に来ても待機キューに積み、上限内で少しずつ確実に進める）。
    var maxConcurrentDownloads = 4
    /// 連続開始時の API 解決間隔（250ms。テストでは 0 に短縮可能）。
    var interStartDelayNanoseconds: UInt64 = 250_000_000
    /// 進行中の停滞自動回復ウォッチドッグ間隔（既定 30 秒）。
    var stallWatchdogIntervalNanoseconds: UInt64 = 30_000_000_000
    @Published private(set) var downloadQueue: [QueuedDownload] = []
    private var queuedRecordIds: Set<String> = []
    private var queuePumpTask: Task<Void, Never>?
    private var stallWatchdogTask: Task<Void, Never>?
    private var batchDone = 0
    private var batchTotal = 0
    private var batchTrackIds: Set<String> = []
    private var batchEnqueueInFlight = 0
    private var jobRecords: [String: String] = [:] // ジョブID → 記録ID（進み具合の表示用）
    var fetching: [String: Task<URL, Error>] = [:]
    private var batchTask: Task<Void, Never>?
    /// 保存済みのサムネイルの選び直し（DownloadService+Thumbnails.swift）。間隔・条件は、テストで差し替える。
    let thumbnailRefresh = ThumbnailRefreshState()
    var thumbnailStartDelay: TimeInterval = 10
    var thumbnailIntervalNanoseconds: UInt64 = 300_000_000
    var thumbnailCoverInterval: TimeInterval = 4
    var thumbnailRefreshReady: (() -> Bool)?
    var thumbnailNetworkReady: (() -> Bool)?
    var thumbnailsSynced: (() async -> Void)? // 今の同期が終わるのを待つ（先に、ほかの端末が選んだ場面を受け取る）
    var thumbnailsDecided: (() -> Void)?      // 続けて行う分の選び直しが終わった
    var frameFailures: [String: Date] = [:]
    private var batchID = 0
    var refreshKeysGeneration = 0
    private var batchTargets: [EntryItem] = []
    private var batchKind = "audio"
    var batchStopped = false
    /// サムネイル一括更新の進捗状態（画面を閉じても継続し、再表示で進捗・中止操作を引き継ぐ）。
    struct ArtworkRefreshState: Equatable {
        var isRunning: Bool
        var done = 0
        var total = 0
        var updated = 0
        var failed = 0
        /// 終わったあとの結果。
        var statusMessage: String?
    }

    @Published var artworkRefresh: ArtworkRefreshState?
    var artworkRefreshTask: Task<Void, Never>?
    var artworkRefreshInterval: TimeInterval = 1 // 一括更新で、公開されているサムネイルを1件ずつ問い合わせる間隔
    /// プレイリスト単位の保存の進み具合（保存を始めた曲数／全体）。実行していなければnil。
    @Published private(set) var batch: (done: Int, total: Int)?
    /// プレイリスト単位の自動オフライン保存（端末内専用）。
    var autoDownloads: AutoDownloadStore?
    /// 1枚絵（ほぼ静止画）動画の判定結果キャッシュ（端末内専用）。
    let stillImageCache: StillImageCache
    /// 1枚絵判定コールバック（テスト差し替え用。既定は StillImageDetector.detect）。
    var stillImageDetector: (@Sendable (ThumbnailVideoStream, Double, String?) async throws -> Bool?)?
    private var autoDownloadAttempted: Set<String> = []
    private var autoDownloadPaused = false
    private var autoDownloadTask: Task<Void, Never>?
    private var autoDownloadDocumentProvider: (() -> LibraryDocument?)?
    let wifiMonitor = WiFiStatusMonitor()
    var served: [URL] = []                // 直近に再生へ渡した一時ファイル（容量の整理で消さない）
    static let cacheLimit: Int64 = 500 * 1024 * 1024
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
        self.stillImageCache = StillImageCache(directory: directory.deletingLastPathComponent())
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
            if activeDownloadCount > 0 || !downloadQueue.isEmpty {
                ensureStallWatchdog()
                scheduleQueuePump()
            }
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
    nonisolated static let heightChoices = [360, 480, 720, 1080]
    nonisolated static var preferredHeight: Int {
        let value = UserDefaults.standard.integer(forKey: "downloadVideoHeight")
        return heightChoices.contains(value) ? value : 720
    }

    /// 高効率形式（HEVC / H.265）を優先する設定（iPhone専用・既定オフ。HEVCのない動画は自動でH.264へフォールバック）。
    nonisolated static var preferHEVCEnabled: Bool {
        UserDefaults.standard.bool(forKey: "downloadPreferHEVC") // 未設定は false：ZIPで渡した先のPCで映像が出ないことがあるため
    }

    /// 音声と動画のデータ統合設定（既定オン：動画DL時に既存音声を再利用し、動画完了後は重複単独音声を自動整理する）。
    nonisolated static var mergeAudioVideoEnabled: Bool {
        if UserDefaults.standard.object(forKey: "mergeAudioVideo") == nil { return true }
        return UserDefaults.standard.bool(forKey: "mergeAudioVideo")
    }

    /// 動画保存時に完全な1枚絵のみの動画を音声のみで保存する既定設定（既定オン）。
    nonisolated static var defaultAudioForStillVideo: Bool {
        if UserDefaults.standard.object(forKey: "audioForStillVideo") == nil { return true }
        return UserDefaults.standard.bool(forKey: "audioForStillVideo")
    }

    /// 保存したオフライン用データ（音声・動画のファイル）をすべて削除する。曲・プレイリスト・同一性は消さない。
    /// 保存中のものがあるときは何もしない（nil）。削除するのは、保存の記録が指すファイルだけ（アプリが管理していないファイルには触れない）。
    /// ファイルを先に消し、消せなかったものの記録は残す。戻り値：削除した件数と容量、消せなかった件数。
    func removeAllOffline() async -> (count: Int, bytes: Int64, failed: Int)? {
        guard started, !removingAll, batch == nil, downloadQueue.isEmpty, !records.values.contains(where: { $0.state.inProgress }) else { return nil }
        removingAll = true // 削除の間に、同じ曲の保存を始めない
        defer { removingAll = false }
        var removedIds: [String] = []
        var bytes: Int64 = 0
        var failed = 0
        for record in records.values where record.state == .completed {
            guard let name = record.fileName, !name.isEmpty, name == (name as NSString).lastPathComponent, !name.hasPrefix(".") else { failed += 1; continue }
            let url = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: url.path) {
                guard (try? FileManager.default.removeItem(at: url)) != nil else { failed += 1; continue }
                bytes += record.bytes
            }
            removedIds.append(record.id)
        }
        do { try await catalog.removeRecords(ids: removedIds) } catch { message = "保存の記録を整理できません：\(ErrorText.safe(error))" }
        await publish()
        return (removedIds.count, bytes, failed)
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
    /// keepingInUse：1件ずつ削除の直前に確かめ、再生中のファイルを残す。
    func removeOffline(keys: [String], keepingInUse: Bool = false) async -> (count: Int, bytes: Int64) {
        guard started, !removingAll else { return (0, 0) }
        removingAll = true
        defer { removingAll = false }
        var count = 0
        var bytes: Int64 = 0
        for key in keys {
            for kind in ["audio", "video"] {
                guard let record = record(key: key, kind: kind), record.state == .completed else { continue }
                if keepingInUse, let name = record.fileName, inUseFileNames?().contains(name) == true { continue }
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
        onDownloadSlotFreed()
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

    func currentAliases() -> [[String: String]] { aliasesProvider?() ?? [] }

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

    // MARK: 保存（有界ダウンロードキュー制御）

    /// 現在 Resolve・通信・仕上げのいずれかが進行中のレコードID一覧。
    private var activeRecordIds: Set<String> {
        var ids = Set(running.keys)
        for job in transfers.jobs() {
            ids.insert(job.recordId)
        }
        for jobId in finishing {
            if let recId = jobRecords[jobId] { ids.insert(recId) }
        }
        return ids
    }

    var queuedDownloadCount: Int { downloadQueue.count }
    var activeDownloadCount: Int { activeRecordIds.count }
    func isWaiting(key: String, kind: String) -> Bool { queuedRecordIds.contains("\(key)|\(kind)") }

    /// 保存ボタンへの反応を、画面と振動で知らせる。
    private func announce(_ text: String, symbol: String = "arrow.down.circle.fill") {
        saveNotice = SaveNotice(text: text, symbol: symbol)
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        UIAccessibility.post(notification: .announcement, argument: text)
        #endif
        saveNoticeTask?.cancel()
        saveNoticeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_800_000_000)
            guard !Task.isCancelled else { return }
            self?.saveNotice = nil
        }
    }

    /// 「Wi-Fi接続時のみ保存」がオンで、いまWi-Fiにつながっていないときの補足（取得が始まらない理由を伝える）。
    private var wifiWaitNote: String {
        UserDefaults.standard.bool(forKey: "downloadWiFiOnly") && wifiMonitor.hasKnownStatus && !wifiMonitor.isOnWiFi ? "Wi-Fiにつながると始まります。" : ""
    }

    /// kind：audio（既定）または video。同じキー・形式が進行中または待機中なら、重ねて始めない。
    /// 同時進行上限に達している場合は待機キューへ積み、空きが出次第少しずつ着実に処理する。
    func save(entry: EntryItem, kind: String = "audio", height: Int = DownloadService.preferredHeight, audioForStillVideo: Bool = false) {
        guard entry.type == "bilibili", let url = entry.url else { return }
        guard !removingAll else { announce("保存したデータを消しています。終わってから、もう一度お試しください。", symbol: "exclamationmark.circle.fill"); return }
        let height = kind == "video" ? height : 720 // 音声には画質を使わない
        let label = kind == "video" ? "動画" : "音声"
        let stillFallback = kind == "video" && audioForStillVideo
        batchStopped = false
        if downloadQueue.isEmpty, activeDownloadCount == 0 { allowScenes() }
        let previous = chain
        let task = Task { [weak self] in
            await previous?.value
            guard let self, !self.removingAll, !Task.isCancelled else { return }
            guard let key = await self.cachedOrResolvedKey(for: entry) else {
                self.announce("\(label)の保存を始められませんでした。もう一度お試しください。", symbol: "exclamationmark.circle.fill")
                return
            }
            guard !self.removingAll else { return }
            // covered は保存中のものにも true を返すため、保存待ち・保存中を先に見分ける
            if self.isWaiting(key: key, kind: kind) { self.announce("\(label)はすでに保存待ちです。", symbol: "clock.fill"); return }
            if self.activeRecordIds.contains("\(key)|\(kind)") || self.record(key: key, kind: kind)?.state.inProgress == true { self.announce("\(label)はすでに保存中です。"); return }
            if self.covered(key: key, kind: kind, audioForStillVideo: stillFallback) {
                if kind == "audio", self.savedFile(key: key, kind: "audio") == nil, self.record(key: key, kind: "video")?.state.inProgress == true {
                    self.announce("動画を保存しています。音声も一緒に保存されます。")
                } else {
                    self.announce("\(label)は保存済みです。", symbol: "checkmark.circle.fill")
                }
                return
            }
            let startsNow = self.downloadQueue.isEmpty && self.activeDownloadCount < max(1, self.maxConcurrentDownloads)
            guard self.enqueueDownload(entry: entry, key: key, url: url, kind: kind, height: height, audioForStillVideo: stillFallback, trackInBatch: false) else {
                self.announce("\(label)の保存を始められませんでした。もう一度お試しください。", symbol: "exclamationmark.circle.fill")
                return
            }
            if startsNow { self.announce("\(label)の保存を始めました。\(self.wifiWaitNote)") }
            else { self.announce("\(label)を保存待ちに追加しました（\(self.downloadQueue.count)番目）。\(self.wifiWaitNote)", symbol: "clock.fill") }
        }
        chain = task
    }

    /// プレイリスト単位の保存：50曲以上が一気に投入されても待機キューへ積み、最大同時進行曲数（既定4曲）の範囲で少しずつ確実に完了させる。
    /// すでに保存が進行中のときに追加投入されても進行分や待機分を捨てずに後ろへ追記する。
    /// 拒否・制限（ログイン要・混雑・配信先の拒否）が出たら待機キューを即座に止め、回避・再試行しない。
    func saveAll(entries: [EntryItem], kind: String, height: Int = DownloadService.preferredHeight, audioForStillVideo: Bool = false, notify: Bool = true) {
        let targets = entries.filter { $0.type == "bilibili" && $0.url != nil }
        guard !targets.isEmpty, !removingAll else {
            if notify { announce(removingAll ? "保存したデータを消しています。終わってから、もう一度お試しください。" : "保存できる曲がありません。", symbol: "exclamationmark.circle.fill") }
            return
        }
        let height = kind == "video" ? height : 720
        let stillFallback = kind == "video" && audioForStillVideo
        batchStopped = false
        if downloadQueue.isEmpty, activeDownloadCount == 0 { allowScenes() }
        batchKind = kind
        let existingIds = Set(batchTargets.map(\.id))
        for entry in targets where !existingIds.contains(entry.id) {
            batchTargets.append(entry)
        }
        batchEnqueueInFlight += 1
        let previous = batchTask
        batchTask = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            defer {
                self.batchEnqueueInFlight = max(0, self.batchEnqueueInFlight - 1)
                self.finishBatchIfIdle()
            }
            guard !Task.isCancelled, !self.removingAll, !self.batchStopped else { return }
            let missing = targets.filter { self.entryKeys[$0.id] == nil }
            if !missing.isEmpty {
                _ = await self.refreshKeys(entries: Array(Set(self.batchTargets.map(\.id))).compactMap { id in
                    self.batchTargets.first { $0.id == id }
                })
            }
            guard !Task.isCancelled, !self.removingAll, !self.batchStopped else { return }
            var added = 0
            var unresolved = 0
            for entry in targets {
                if Task.isCancelled || self.removingAll || self.batchStopped { break }
                guard let url = entry.url, let key = await self.cachedOrResolvedKey(for: entry) else { unresolved += 1; continue }
                if self.enqueueDownload(entry: entry, key: key, url: url, kind: kind, height: height, audioForStillVideo: stillFallback, trackInBatch: true) {
                    added += 1
                }
            }
            if added > 0 {
                self.scheduleQueuePump()
                self.ensureStallWatchdog()
            }
            if notify, !Task.isCancelled, !self.removingAll, !self.batchStopped {
                if added > 0 { self.announce("\(added)曲の保存を始めます。" + (unresolved > 0 ? "\(unresolved)曲は始められませんでした。" : "") + self.wifiWaitNote) }
                else if unresolved > 0 { self.announce("\(unresolved)曲の保存を始められませんでした。もう一度お試しください。", symbol: "exclamationmark.circle.fill") }
                else { self.announce("新しく保存する曲はありません。", symbol: "checkmark.circle.fill") }
            }
        }
    }

    @discardableResult
    private func enqueueDownload(entry: EntryItem, key: String, url: String, kind: String, height: Int, audioForStillVideo: Bool, trackInBatch: Bool) -> Bool {
        guard !removingAll, !batchStopped else { return false }
        if covered(key: key, kind: kind, audioForStillVideo: audioForStillVideo) { return false }
        let recordId = "\(key)|\(kind)"
        if queuedRecordIds.contains(recordId) || activeRecordIds.contains(recordId) { return false }
        downloadQueue.append(QueuedDownload(entry: entry, key: key, url: url, kind: kind, height: height, audioForStillVideo: audioForStillVideo))
        queuedRecordIds.insert(recordId)
        if trackInBatch {
            batchTrackIds.insert(recordId)
            batchTotal += 1
            batch = (batchDone, batchTotal)
        }
        scheduleQueuePump()
        ensureStallWatchdog()
        return true
    }

    private func scheduleQueuePump() {
        guard !removingAll, !batchStopped, !downloadQueue.isEmpty else { return }
        guard queuePumpTask == nil else { return }
        queuePumpTask = Task { [weak self] in
            guard let self else { return }
            defer {
                self.queuePumpTask = nil
                if !self.downloadQueue.isEmpty && !self.removingAll && !self.batchStopped && self.activeDownloadCount < max(1, self.maxConcurrentDownloads) {
                    self.scheduleQueuePump()
                }
            }
            var needsInterval = false
            while !Task.isCancelled && !self.removingAll && !self.batchStopped {
                let limit = max(1, self.maxConcurrentDownloads)
                guard self.activeDownloadCount < limit else { break }
                guard !self.downloadQueue.isEmpty else { break }
                // 間隔をあける間も保存待ちに残しておく（表示から消えず、取り消しも効くように）
                if needsInterval, self.interStartDelayNanoseconds > 0 {
                    needsInterval = false
                    try? await Task.sleep(nanoseconds: self.interStartDelayNanoseconds)
                    continue
                }
                let item = self.downloadQueue.removeFirst()
                let recordId = "\(item.key)|\(item.kind)"
                self.queuedRecordIds.remove(recordId)
                if self.covered(key: item.key, kind: item.kind, audioForStillVideo: item.audioForStillVideo) {
                    self.markBatchItemCompleted(key: item.key, kind: item.kind)
                    continue
                }
                if self.activeRecordIds.contains(recordId) {
                    continue
                }
                needsInterval = true
                self.startQueuedDownload(item)
            }
            self.finishBatchIfIdle()
        }
    }

    private func startQueuedDownload(_ item: QueuedDownload) {
        let recordId = "\(item.key)|\(item.kind)"
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            await self.begin(key: item.key, kind: item.kind, url: item.url, title: item.entry.title, height: item.height, audioForStillVideo: item.audioForStillVideo, runningToken: token)
            for id in [recordId, "\(item.key)|audio"] where self.running[id]?.token == token {
                self.running[id] = nil
            }
            let stillInTransfers = self.transfers.jobs().contains { job in
                job.key == item.key && (job.kind == item.kind || (item.audioForStillVideo && job.kind == "audio"))
            }
            if !stillInTransfers {
                self.markBatchItemCompleted(key: item.key, kind: item.kind)
                self.onDownloadSlotFreed()
            }
        }
        running[recordId] = RunningEntry(token: token, task: task)
        ensureStallWatchdog()
    }

    private func markBatchItemCompleted(key: String, kind: String) {
        let exact = "\(key)|\(kind)"
        if batchTrackIds.remove(exact) != nil {
            batchDone += 1
        } else if kind == "audio", batchTrackIds.remove("\(key)|video") != nil {
            // 1枚絵判定で動画から音声（M4A）へ切り替わった曲もバッチ進捗へ反映する
            batchDone += 1
        } else {
            return
        }
        if batch != nil {
            batch = (min(batchDone, batchTotal), batchTotal)
        }
    }

    private func clearPendingQueueOnStop() {
        downloadQueue.removeAll()
        queuedRecordIds.removeAll()
        queuePumpTask?.cancel()
        queuePumpTask = nil
    }

    /// サムネイルの取得で制限の応答を受けたとき：待っている曲の保存を始めない。待っている曲があったときは、理由を知らせる。
    func stopBatchAfterRefusal() {
        let waiting = !downloadQueue.isEmpty || batchEnqueueInFlight > 0
        batchStopped = true
        clearPendingQueueOnStop()
        if waiting { message = "まとめての保存を止めました：bilibiliから制限の応答がありました。時間をおいて、もう一度保存してください。" }
        finishBatchIfIdle()
    }

    private func onDownloadSlotFreed() {
        if batchStopped {
            clearPendingQueueOnStop()
        } else if !downloadQueue.isEmpty && !removingAll {
            scheduleQueuePump()
        }
        finishBatchIfIdle()
    }

    private func finishBatchIfIdle() {
        guard downloadQueue.isEmpty, activeDownloadCount == 0, batchEnqueueInFlight == 0 else { return }
        let wasBatch = batch != nil
        batch = nil
        batchDone = 0
        batchTotal = 0
        batchTrackIds.removeAll()
        batchTargets = []
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        if wasBatch && !batchStopped && !removingAll {
            scheduleAutoDownload(delayNanoseconds: 2_000_000_000)
        }
    }

    /// ダウンロード進行中（保存タブ以外を開いている間も含む）に45秒無進捗の停滞ストリームを自動回復する。
    private func ensureStallWatchdog() {
        guard stallWatchdogTask == nil, stallWatchdogIntervalNanoseconds > 0 else { return }
        stallWatchdogTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                let interval = self.stallWatchdogIntervalNanoseconds
                guard interval > 0 else { break }
                try? await Task.sleep(nanoseconds: interval)
                guard !Task.isCancelled else { break }
                if self.activeDownloadCount == 0 && self.downloadQueue.isEmpty { break }
                await self.reconcile(idleFor: 45)
            }
            if let self { self.stallWatchdogTask = nil }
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
        guard started, !autoDownloadPaused, autoDownloads != nil else { return }
        autoDownloadTask?.cancel()
        autoDownloadTask = Task { [weak self] in
            if delayNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: delayNanoseconds)
            }
            guard let self, self.started, !Task.isCancelled, !self.autoDownloadPaused else { return }
            guard self.batch == nil, self.downloadQueue.isEmpty, self.running.isEmpty, self.transfers.jobs().isEmpty else { return }
            // Wi-Fi 専用設定時は、回線状態が未確定のうちはモバイル回線で誤開始せず確定を待つ（P1-22）。
            if UserDefaults.standard.bool(forKey: "downloadWiFiOnly"), (!self.wifiMonitor.hasKnownStatus || !self.wifiMonitor.isOnWiFi) {
                return
            }
            guard let store = self.autoDownloads, let doc = self.autoDownloadDocumentProvider?() else { return }
            store.prune(validPlaylistIds: Set(doc.playlists.map(\.id)))
            let pending = store.collectPending(
                document: doc,
                isSaved: { [weak self] entry, kind, audioForStill in
                    guard let self, let key = self.entryKeys[entry.id] else { return false }
                    return self.covered(key: key, kind: kind, audioForStillVideo: audioForStill)
                },
                attempted: self.autoDownloadAttempted
            )
            guard let first = pending.first, !first.entries.isEmpty else { return }
            self.autoDownloadAttempted.formUnion(first.attemptKeys)
            self.saveAll(entries: first.entries, kind: first.kind, audioForStillVideo: first.audioForStillVideo, notify: false)
        }
    }

    /// まとめての保存を止め、待機中・取得中のものもすべて取り消す。
    func cancelAll() {
        autoDownloadPaused = true
        autoDownloadTask?.cancel()
        batchTask?.cancel()
        queuePumpTask?.cancel()
        queuePumpTask = nil
        stallWatchdogTask?.cancel()
        stallWatchdogTask = nil
        downloadQueue.removeAll()
        queuedRecordIds.removeAll()
        batch = nil
        batchDone = 0
        batchTotal = 0
        batchTrackIds.removeAll()
        let targets = batchTargets
        batchTargets = []
        // 始めたときの対象・形式で取り消す（1枚絵判定で video → audio に切り替わった進行分も含める）
        let kindsToCancel: Set<String> = batchKind == "video" ? ["video", "audio"] : [batchKind]
        for entry in targets where entry.type == "bilibili" {
            if let key = entryKeys[entry.id] {
                for kind in kindsToCancel where record(key: key, kind: kind)?.state.inProgress == true || running["\(key)|\(kind)"] != nil {
                    cancel(key: key, kind: kind)
                }
            }
        }
        for (id, entry) in running where kindsToCancel.contains(where: { id.hasSuffix("|\($0)") }) {
            entry.task.cancel()
        }
        for job in transfers.jobs() where kindsToCancel.contains(job.kind) {
            cancel(key: job.key, kind: job.kind)
        }
    }

    /// 保存待ちをすべて取り消す（保存中のものは続ける）。自動保存も、次のきっかけまで始めない。
    func cancelWaiting() {
        autoDownloadPaused = true
        autoDownloadTask?.cancel()
        batchTask?.cancel()
        let items = downloadQueue
        downloadQueue.removeAll()
        queuedRecordIds.removeAll()
        for item in items { markBatchItemCompleted(key: item.key, kind: item.kind) }
        onDownloadSlotFreed()
    }

    /// 取り消す。待機中はキューから外し、準備中は処理を止め、取得中は通信を止めて作業を消し、仕上げ中は区切りで止める。
    func cancel(key: String, kind: String = "audio") {
        let id = "\(key)|\(kind)"
        if queuedRecordIds.remove(id) != nil {
            downloadQueue.removeAll { $0.key == key && $0.kind == kind }
            markBatchItemCompleted(key: key, kind: kind)
        }
        running[id]?.task.cancel()
        guard let job = transfers.jobs().first(where: { $0.key == key && $0.kind == kind }) else {
            // 通信もジョブもないのに「保存中」のまま残った記録は、取り消しで解消できる
            if running[id] == nil, let record = record(key: key, kind: kind), record.state.inProgress {
                var next = record
                next.state = .cancelled
                next.message = "取り消しました。"
                Task { await self.update(next) }
            }
            onDownloadSlotFreed()
            return
        }
        if finishing.contains(job.id) { cancelRequested.insert(id); return }
        Task { await self.abort(job, message: "取り消しました。", state: .cancelled) }
    }

    /// 保存を削除する（この記録が持つファイルだけ。他の記録が参照するファイルは消さない）。曲そのものは消えない。
    func remove(key: String, kind: String = "audio") async {
        guard let record = record(key: key, kind: kind), !record.state.inProgress else { return }
        if let name = record.fileName, !(await catalog.isReferenced(fileName: name, except: record.id)) {
            let file = directory.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: file.path) {
                do {
                    try FileManager.default.removeItem(at: file)
                } catch {
                    message = "保存ファイルを削除できませんでした：\(ErrorText.safe(error))"
                    return
                }
            }
        }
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

    var duplicateAudioBytes: Int64 {
        duplicates.reduce(0) { $0 + $1.audio.bytes }
    }

    @Published private(set) var organizing = false

    /// 戻り値：削除した件数・減った容量と、使用中や検証の失敗で残した件数。
    func organize(_ candidates: [Duplicate]) async -> (removed: Int, bytes: Int64, kept: Int)? {
        guard started, !organizing, !removingAll else { return nil }
        organizing = true
        defer { organizing = false }
        var removed = 0
        var freedBytes: Int64 = 0
        for pair in candidates {
            guard !Task.isCancelled, !removingAll else { break }
            guard let file = savedFile(key: pair.id, kind: "video"),
                  savedFile(key: pair.id) != nil,
                  let duration = try? await MediaProcessor.validate(file: file, needsVideo: true, expectedDuration: pair.audio.duration),
                  abs(duration - pair.audio.duration) <= max(1, pair.audio.duration * 0.005),
                  await MediaProcessor.verifyVideoAudioIntact(video: file),
                  !Task.isCancelled, !transfers.jobs().contains(where: { $0.key == pair.id })
            else { continue }
            do {
                let done = try await catalog.retireAudio(after: pair.video, excludingInUse: inUseFileNames?() ?? [], expectedAudio: pair.audio)
                if done, await catalog.record(key: pair.id, kind: "audio") == nil {
                    removed += 1
                    freedBytes += pair.audio.bytes
                }
            } catch { continue }
        }
        await publish()
        return (removed, freedBytes, candidates.count - removed)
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

    func save(_ record: DeviceMediaRecord) async -> Bool {
        var saved = true
        do {
            try await catalog.upsert(record)
            if record.state == .completed, Self.mergeAudioVideoEnabled {
                if record.kind == "video" {
                    await attemptRetireAudio(after: record)
                } else if let video = await catalog.record(key: record.key, kind: "video"), video.state == .completed,
                          let file = savedFile(key: record.key, kind: "video"),
                          (try? await MediaProcessor.validate(file: file, needsVideo: true, expectedDuration: video.duration)) != nil,
                          await MediaProcessor.verifyVideoAudioIntact(video: file) {
                    await attemptRetireAudio(after: video)
                }
            }
        } catch { saved = false; message = "保存の記録を書き込めません：\(ErrorText.safe(error))" }
        await publish()
        return saved
    }

    /// 容量不足や書込権限エラーなど、続けても全曲失敗する端末ストレージ障害かどうか（P1-21）。
    private static func isFatalStorageError(_ error: Error) -> Bool {
        if let dl = error as? DownloadError, case .message(let text) = dl, text.contains("空き容量") { return true }
        let ns = error as NSError
        if ns.domain == NSCocoaErrorDomain && (ns.code == NSFileWriteOutOfSpaceError || ns.code == NSFileWriteNoPermissionError) { return true }
        if ns.domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EACCES), Int(EPERM), Int(EROFS)].contains(ns.code) { return true }
        return false
    }

    /// 配信先解決（API）の失敗が待機再試行の対象かどうか。認証切れ・レート制限・リスク制御・保護動画・キャンセルは再試行しない。
    private static func shouldRetryResolve(_ error: Error) -> Bool {
        if error is CancellationError || (error as? DownloadError)?.isCancelled == true { return false }
        if isFatalStorageError(error) { return false }
        if let bili = error as? BilibiliError {
            if bili.stopBatch { return false }
            if bili.retryable { return true }
            if let status = bili.httpStatus { return status == 403 || status >= 500 }
            return false
        }
        if let urlError = error as? URLError { return urlError.code != .cancelled }
        return false
    }

    /// 準備：配信先を決め、空き容量を確認し、取得（背面でも続く）を始める。HTTP 403・5xx・一時通信障害は待機して上限回数まで再試行する。
    func covered(key: String, kind: String, audioForStillVideo: Bool = false) -> Bool {
        if kind == "audio", savedFile(key: key, kind: "video") != nil || record(key: key, kind: "video")?.state.inProgress == true { return true }
        if kind == "video", audioForStillVideo, stillImageCache.value(for: key) == true {
            if savedFile(key: key, kind: "audio") != nil || record(key: key, kind: "audio")?.state.inProgress == true { return true }
        }
        return record(key: key, kind: kind)?.state.inProgress == true || savedFile(key: key, kind: kind) != nil
    }

    private func begin(key: String, kind: String, url: String, title: String, height: Int = 720, attempt: Int = 0, reuseAudio: Bool = true, audioForStillVideo: Bool = false, preferHevc: Bool? = nil, hevcFailure: String? = nil, runningToken: UUID? = nil) async {
        let initialId = "\(key)|\(kind)"
        let useHevc = kind == "video" && (preferHevc ?? Self.preferHEVCEnabled)
        var effectiveKind = kind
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
                    media = try await bilibili.resolve(url: url, kind: kind, height: height, preferHevc: useHevc, hevcFailed: hevcFailure != nil)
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
            Task {
                if await self.ensureFrame(key: key, url: url, coverURL: media.thumbnailURL) { self.stopBatchAfterRefusal() }
            }
            guard media.layout == "dash" || media.layout == "muxed" else { throw DownloadError.message("この形式（分割された配信）は、保存に対応していません。") }

            // 1枚絵（ほぼ静止画）動画の自動判別：該当すれば映像を省き音声のみ（M4A）で保存する。
            var chosenStreams = media.streams
            var chosenHeight = media.height ?? 0
            if kind == "video", audioForStillVideo, media.layout == "dash", media.streams.count == 2 {
                var isStill = stillImageCache.value(for: key)
                if isStill == nil, let probe = media.probeVideo {
                    record.message = "1枚絵動画か判定中"
                    await update(record)
                    let detector = stillImageDetector
                    let duration = media.duration
                    let config = artwork?.configuration ?? .ephemeral
                    let judged: Bool?
                    if let detector {
                        judged = try await detector(probe, duration, url)
                    } else {
                        judged = try await Task.detached(priority: .utility) {
                            try await StillImageDetector.detect(stream: probe, duration: duration, referer: url, configuration: config)
                        }.value
                    }
                    try Task.checkCancellation()
                    if let judged {
                        isStill = judged
                        stillImageCache.set(judged, for: key)
                    }
                }
                if isStill == true {
                    try? await catalog.remove(key: key, kind: "video")
                    await publish()
                    if savedFile(key: key, kind: "audio") != nil || self.record(key: key, kind: "audio")?.state.inProgress == true || running["\(key)|audio"] != nil {
                        return
                    }
                    if let token = runningToken, let active = running["\(key)|video"], active.token == token {
                        running["\(key)|video"] = nil
                        running["\(key)|audio"] = active
                    }
                    effectiveKind = "audio"
                    chosenStreams = [media.streams[1]]
                    chosenHeight = 0
                    record = DeviceMediaRecord(key: key, kind: "audio", state: .preparing)
                    await update(record)
                }
            }

            var useLocalAudio = false
            if Self.mergeAudioVideoEnabled, reuseAudio, effectiveKind == "video", media.layout == "dash", chosenStreams.count == 2, media.duration > 0,
               let audio = savedFile(key: key), audio.pathExtension == "m4a",
               let length = try? await MediaProcessor.validate(file: audio, needsVideo: false, expectedDuration: media.duration),
               let bytes = self.record(key: key, kind: "audio")?.bytes, length > 0, bytes > 0 {
                useLocalAudio = abs(length - media.duration) <= max(1, media.duration * 0.005)
            }
            let wanted = useLocalAudio ? Array(chosenStreams.prefix(1)) : chosenStreams
            let expected = wanted.reduce(0) { $0 + $1.size }
            try Self.ensureSpace(for: Int64(expected), at: directory)
            record.state = .downloading
            record.quality = chosenHeight
            record.message = nil
            await update(record)
            let streams = wanted.enumerated().map { index, stream in
                JobStream(urls: stream.urls, size: stream.size, ext: effectiveKind == "audio" || (media.layout == "dash" && chosenStreams.count == 2 && index == 1) ? "m4a" : "mp4")
            }
            try Task.checkCancellation() // ここから先は、ジョブを作って取得を始める
            var made = DownloadJob(id: UUID().uuidString.lowercased(), key: key, kind: effectiveKind, title: title, quality: chosenHeight, duration: media.duration, layout: useLocalAudio ? "dash-local" : media.layout, streams: streams, createdAt: Date().timeIntervalSince1970, referer: url, thumbnailURL: media.thumbnailURL, thumbnailVideo: media.thumbnailVideo, probeVideo: effectiveKind == "audio" ? media.probeVideo : nil, retryCount: currentAttempt, requestedHeight: effectiveKind == "video" ? height : 720, codec: effectiveKind == "video" ? media.codec : nil, preferHevc: useHevc)
            if effectiveKind == "video" { made.hevcFailure = hevcFailure }
            job = made
            jobRecords[made.id] = made.recordId
            try transfers.start(made)
        } catch {
            if let job { await transfers.cancel(job.id); transfers.remove(job.id) }
            progress[initialId] = nil
            progress["\(key)|\(effectiveKind)"] = nil
            // ログインが必要・リスク制御・混雑・配信先の拒否・容量不足/権限エラーは、続けて次の曲を要求せず、まとめての保存を止める
            if (error as? BilibiliError)?.stopBatch == true || (error as? DownloadError)?.isRefusal == true || Self.isFatalStorageError(error) {
                batchStopped = true
                if (error as? BilibiliError)?.stopBatch == true || (error as? DownloadError)?.isRefusal == true { noteNetworkFailure(refused: true, scene: true) }
                message = "まとめての保存を止めました：\(Self.describe(error))"
                clearPendingQueueOnStop()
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
            if failed.1 {
                batchStopped = true
                noteNetworkFailure(refused: true, scene: true)
                message = "まとめての保存を止めました：" + failed.0
                clearPendingQueueOnStop()
            }
            await abort(job, message: failed.0, state: .failed)
            return
        }
        if statuses.allSatisfy({ if case .done = $0 { return true } else { return false } }) {
            finishing.insert(id)
            await finish(job, files: statuses.compactMap { if case .done(let url) = $0 { return url } else { return nil } })
            finishing.remove(id)
            onDownloadSlotFreed()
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
            markBatchItemCompleted(key: job.key, kind: job.kind)
            onDownloadSlotFreed()
            return
        }
        var waiting = DeviceMediaRecord(key: job.key, kind: job.kind, state: .preparing)
        waiting.quality = job.quality
        waiting.message = "再試行待機中（\(nextAttempt)/\(maxRetries)回目）"
        await update(waiting)

        let recordId = job.recordId
        if cancelRequested.remove(recordId) != nil {
            var cancelled = DeviceMediaRecord(key: job.key, kind: job.kind, state: .cancelled)
            cancelled.quality = job.quality
            cancelled.message = "取り消しました。"
            await update(cancelled)
            finishing.remove(job.id)
            markBatchItemCompleted(key: job.key, kind: job.kind)
            onDownloadSlotFreed()
            return
        }
        let delay = retryDelayNanoseconds
        let token = UUID()
        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.running[recordId]?.token == token { self.running[recordId] = nil }
                let stillInTransfers = self.transfers.jobs().contains { $0.key == job.key && $0.kind == job.kind }
                if !stillInTransfers {
                    self.markBatchItemCompleted(key: job.key, kind: job.kind)
                    self.onDownloadSlotFreed()
                }
            }
            do {
                if delay > 0 { try await Task.sleep(nanoseconds: delay) }
                try Task.checkCancellation()
            } catch {
                var cancelled = DeviceMediaRecord(key: job.key, kind: job.kind, state: .cancelled)
                cancelled.quality = job.quality
                cancelled.message = "取り消しました。"
                await self.update(cancelled)
                return
            }
            guard !self.removingAll else { return }
            await self.begin(key: job.key, kind: job.kind, url: sourceURL, title: job.title, height: job.requestedHeight, attempt: nextAttempt, reuseAudio: job.layout == "dash-local", preferHevc: job.preferHevc, hevcFailure: job.hevcFailure)
        }
        running[recordId] = RunningEntry(token: token, task: task)
        finishing.remove(job.id)
    }

    /// 失敗・取り消し：通信を止め、作業を消し、記録を更新する。
    private func abort(_ job: DownloadJob, message: String, state: DeviceMediaState) async {
        guard !finishing.contains(job.id) else { return }
        finishing.insert(job.id)
        cancelRequested.remove(job.recordId)
        await transfers.cancel(job.id)
        transfers.remove(job.id)
        jobRecords.removeValue(forKey: job.id)
        var record = DeviceMediaRecord(key: job.key, kind: job.kind, state: state)
        record.quality = job.quality
        record.message = message
        progress[job.recordId] = nil
        await update(record)
        finishing.remove(job.id)
        markBatchItemCompleted(key: job.key, kind: job.kind)
        onDownloadSlotFreed()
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
                    let token = UUID()
                    // 保存済みの音声が原因のことがあるため、音声も取得し、形式はそのままやり直す（HEVCが原因なら、次の結合の失敗でH.264へ切り替わる）
                    let fallback = Task { await self.begin(key: job.key, kind: "video", url: url, title: job.title, height: job.requestedHeight, attempt: job.retryCount, reuseAudio: false, preferHevc: job.preferHevc, hevcFailure: job.hevcFailure) }
                    running[id] = RunningEntry(token: token, task: fallback)
                    await fallback.value
                    if running[id]?.token == token { running[id] = nil }
                    if !transfers.jobs().contains(where: { $0.key == job.key && $0.kind == job.kind }) {
                        markBatchItemCompleted(key: job.key, kind: job.kind)
                    }
                    return
                }
            } else if job.kind == "video", job.layout == "dash", files.count == 2 {
                do { duration = try await MediaProcessor.mergeVideo(video: files[0], audio: files[1], output: output, expectedDuration: job.duration) }
                catch {
                    // HEVCストリームの結合・検証に失敗した場合は、標準のH.264（容量を抑えるため480p以下）へ自動フォールバックしてやり直す。
                    if job.codec == "hevc", !cancelRequested.contains(id), !Task.isCancelled, !removingAll, let url = job.referer {
                        // 取り直しも始められなかったときに音声だけは残せるよう、取得済みの音声を退避しておく
                        let rescue = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-hevc-\(UUID().uuidString)", isDirectory: true)
                        let rescuedAudio = rescue.appendingPathComponent("audio.m4a")
                        defer { try? FileManager.default.removeItem(at: rescue) }
                        try? FileManager.default.createDirectory(at: rescue, withIntermediateDirectories: true)
                        try? FileManager.default.moveItem(at: files[1], to: rescuedAudio)
                        transfers.remove(job.id)
                        jobRecords.removeValue(forKey: job.id)
                        progress[id] = nil
                        let token = UUID()
                        let hevcFailure = Self.describe(error)
                        let fallback = Task { await self.begin(key: job.key, kind: "video", url: url, title: job.title, height: job.requestedHeight, attempt: job.retryCount, reuseAudio: true, preferHevc: false, hevcFailure: hevcFailure) }
                        running[id] = RunningEntry(token: token, task: fallback)
                        await fallback.value
                        if self.record(key: job.key, kind: "video")?.state == .failed, needsAudioFallback(key: job.key) {
                            await saveAudioFallback(key: job.key, audioFile: rescuedAudio, duration: job.duration, staging: rescue)
                        }
                        if running[id]?.token == token { running[id] = nil }
                        if !transfers.jobs().contains(where: { $0.key == job.key && $0.kind == job.kind }) {
                            markBatchItemCompleted(key: job.key, kind: job.kind)
                        }
                        return
                    }
                    // 結合に失敗：音声だけの保存は残せるよう、音声の取得済みファイルを使う（映像の保存は失敗として記録する）
                    if needsAudioFallback(key: job.key) { await saveAudioFallback(key: job.key, audioFile: files[1], duration: job.duration, staging: staging) }
                    throw error
                }
            } else if job.kind == "video", job.layout == "muxed" {
                try FileManager.default.copyItem(at: files[0], to: output)
                duration = try await MediaProcessor.validate(file: output, needsVideo: true, expectedDuration: job.duration)
            } else {
                duration = try await MediaProcessor.finalizeAudio(input: files[0], output: output, expectedDuration: job.duration)
            }
            let meanDb = await VolumeLeveling.meanDb(of: output)
            let codec = job.kind == "video" ? await MediaProcessor.videoCodec(of: output) : nil
            if cancelRequested.contains(id) { throw DownloadError.cancelled } // 仕上げの間に取り消されたら、完了にしない
            let destination = directory.appendingPathComponent(name)
            try FileManager.default.moveItem(at: output, to: destination)
            if let meanDb { LoudnessCache.shared.store(destination, meanDb: meanDb) }
            record.state = .completed
            record.fileName = name
            record.duration = duration
            record.bytes = (try? FileManager.default.attributesOfItem(atPath: destination.path)[.size] as? NSNumber)?.int64Value ?? 0
            record.message = nil
            record.codec = codec
            if job.kind == "video", codec != "hevc" {
                let saved = job.quality > 0 ? "\(job.quality)pのH.264" : "H.264"
                if let failure = job.hevcFailure { record.codecNote = "HEVCを結合できず、\(saved)で保存しました：\(failure)" }
                else if job.preferHevc, job.codec == nil { record.codecNote = "HEVCの配信がないため、\(saved)で保存しました。" }
            }
            // サムネイル（規則は ThumbnailRule）：動画は保存したファイルの中を調べ、選んだ1場面だけを高画質の配信から取り出す。音声だけの保存は、表紙で題名も人物も分からないときだけ、低画質の数か所を部分取得して調べる
            if let artwork {
                let key = job.key, length = job.duration, thumbURL = job.thumbnailURL, thumbVideo = job.thumbnailVideo, probeVideo = job.probeVideo, referer = job.referer, quality = job.quality
                if job.kind == "video" {
                    enqueueArtworkPost { await artwork.prepareForDownloadedVideo(file: destination, key: key, coverURL: thumbURL, duration: length, videoHeight: quality, thumbnailVideo: thumbVideo, referer: referer) }
                } else {
                    enqueueArtworkPost { await artwork.prepareForDownloadedAudio(key: key, coverURL: thumbURL, duration: length, probeVideo: probeVideo, thumbnailVideo: thumbVideo, referer: referer) }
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
            jobRecords.removeValue(forKey: job.id)
        } else if record.state == .completed, let name = record.fileName {
            try? FileManager.default.moveItem(at: directory.appendingPathComponent(name), to: staging.appendingPathComponent(name))
        }
        markBatchItemCompleted(key: job.key, kind: job.kind)
    }

    /// 音声が未保存で、音声の取得中でもないか（映像の保存に失敗したとき、音声だけを残すかの判断）。
    private func needsAudioFallback(key: String) -> Bool {
        let audio = record(key: key, kind: "audio")?.state
        let audioJob = transfers.jobs().contains { $0.key == key && $0.kind == "audio" }
        return !audioJob && (audio == nil || audio == .failed || audio == .cancelled || audio == .notDownloaded)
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

}
