import AVFoundation
import Combine
import Foundation
import UIKit

/// 再生に使う音声ファイルを用意する（Bilibiliの曲：保存済みならそのファイル、なければ一時ファイルへ取得）。失敗は理由つきで投げる（回避しない）。
@MainActor
final class PlaybackProgress: ObservableObject {
    @Published var position: Double = 0
    @Published var duration: Double = 0
}

@MainActor
protocol MediaProvider: AnyObject {
    func playableFile(for entry: EntryItem) async throws -> URL
    /// 保存済みの動画ファイル（なければnil）。再生画面の「動画」表示に使う。
    func savedVideoFile(for entry: EntryItem) async -> URL?
    /// 曲の同期用メディアキー（Bilibiliの曲。再生回数の台帳のキー）。求められない曲はnil。
    func syncKeys(for entries: [EntryItem]) async -> [String?]
    /// 計算済みの同期用メディアキー（同期的に取得できる場合のみ）。
    func cachedSyncKey(for entry: EntryItem) -> String?
    /// この端末に保存済みか（Bilibiliの曲の音声・動画）。並べ替え・絞り込みの「保存」に使う。
    func savedKind(_ entry: EntryItem) -> String?
    func isSaved(_ entry: EntryItem) -> Bool
}

extension MediaProvider {
    func savedVideoFile(for entry: EntryItem) async -> URL? { nil }
    func syncKeys(for entries: [EntryItem]) async -> [String?] { entries.map { _ in nil } }
    func cachedSyncKey(for entry: EntryItem) -> String? { nil }
    func savedKind(_ entry: EntryItem) -> String? { nil }
    func isSaved(_ entry: EntryItem) -> Bool { false }
}

/// iPhone版のローカル再生（音声）。次に何を再生するかは共通JS（FavecusCore.QueueStart / QueueMove。Windows版と同じQueue）が決め、
/// ここは「再生できる曲を集める」「選ばれた曲を道具（PlayerBackend）で鳴らす」「OSへ状態を伝える」だけ。
/// 再生できる曲＝この端末にメディアの実体があるローカル曲。それ以外（Bilibiliのオンライン・実体のない曲）は順番に入れず、選ぶとお知らせを出す。
@MainActor
final class PlaybackEngine: ObservableObject, PlaybackControls {
    enum RepeatMode: String, CaseIterable {
        case off
        case all
        case one
    }

    struct NowPlaying: Equatable {
        let entryId: String
        let playlistId: String
        let title: String
    }

    let progress = PlaybackProgress()
    @Published var current: NowPlaying?
    @Published var isPlaying = false
    var position: Double {
        get { progress.position }
        set { progress.position = newValue }
    }
    var duration: Double {
        get { progress.duration }
        set { progress.duration = newValue }
    }
    /// Bilibiliの曲のファイルを用意している間（取得中）。
    @Published private(set) var isPreparing = false
    /// 再生中の曲に、動画として映せるファイルがある（保存済みのBilibili動画、映像のあるローカルファイル）。
    @Published var videoAvailable = false
    /// 再生画面で、サムネイルではなく動画を映している。
    @Published var videoMode = false
    /// 利用者が動画を選んでいる（次の曲に動画があれば、続けて動画で映す）。サムネイルを選ぶ・動画の再生に失敗すると解除する。
    @Published var prefersVideo = false
    @Published var shuffle = false
    /// 再生速度（利用者の設定。この端末内だけ。次の曲にも引き継ぐ）。
    @Published var speed = PlaybackSpeed.stored()
    /// 再生キュー：再生済みの履歴と、いまの周でこれから再生する曲（共通JSのQueueList）。
    @Published var queueHistory: [EntryItem] = []
    @Published var upcoming: [EntryItem] = []
    @Published var repeatMode: RepeatMode = .off {
        didSet {
            if repeatMode != oldValue {
                playbackDefaults?.set(repeatMode.rawValue, forKey: Self.repeatDefaultsKey)
            }
        }
    }
    @Published var message: String?

    static let shuffleDefaultsKey = PlayCountStore.shuffleKey
    static let repeatDefaultsKey = "playbackRepeat"
    let playbackDefaults: UserDefaults?

    /// おやすみタイマー（終わりに、音量を下げて一時停止する）。端末内の一時的な状態。
    let sleepTimer = SleepTimer()
    /// お気に入り（シャッフルで、少しだけ選ばれやすくする）。Bilibili曲は同期対象（v0.7.5）。変わったら、一覧の表示を更新する。
    let favorites: FavoritesStore
    @Published var favoriteRevision = 0
    @Published private(set) var extrasRevision = 0
    /// 音量の自動調整（曲ごとの平均音量の記録）。設定「曲ごとの音量差を自動で揃える」がオンのときだけ使う。
    let loudness = LoudnessCache.shared
    /// 前回の続きから再生：最後の曲・位置の保存（端末内。同期しない）。なければ、保存も復元もしない。
    var resumeStore: ResumeStore?
    /// 起動後に、前回の曲を「一時停止の状態」で表示しているだけ（まだ読み込んでいない）。再生を押すと、保存した位置から始める。
    @Published var restoredPending = false
    var restoredQueuePrepared = false
    var restoredQueueTask: Task<Void, Never>?
    private var restoringPlayTask: Task<Void, Never>?
    var endedAtTail = false
    var videoFallbackPosition: Double?
    var levelingGeneration = 0
    var levelingTask: Task<Void, Never>?
    var countsBeginTask: Task<Void, Never>?
    var queueSyncSerial = 0
    var resumeSeek: (id: String, position: Double, token: UUID)?
    /// 再生回数の台帳（数える・抽選の重み）。なければ、数えず、均等に抽選する。
    var counts: PlayCountStore?
    /// 曲の並べ替え・絞り込みの選択（リストごと。この端末内だけ）。再生順にも使う。
    let listViews = ListViewStore()
    /// 再生履歴（最近聴いた曲。Bilibili曲と削除時刻は同期、ローカル曲はこの端末内だけ）と、自動リストの設定（端末内だけ）。
    var history: PlayHistoryStore?
    /// 月ごとの再生時間（バックグラウンド再生を含む）。この端末内だけ。
    let playTime = PlayTimeStore()
    let autoSettings = AutoListSettingsStore()
    /// アプリを開いている（前面にある）か。背面では、映像の層が外れるため、動画へ切り替えない（前面へ戻ったとき、切り替える）。テストでは差し替える。
    var isActive: () -> Bool = { UIApplication.shared.applicationState == .active }
    /// 再生の範囲（"*" はすべて、または、リストのID）。曲の所在の表示に使う。
    var playScope: String? { scope }
    /// 再生中ファイルの参照を外した通知（延期していた旧音声整理の再開に使う）。
    var onMediaReleased: (() -> Void)?
    /// 再生中・切替候補として参照しているファイル名（旧音声の自動整理から保護する）。
    var activeDownloadFileNames: Set<String> {
        Set([loadedFile, audioFile, videoFile].compactMap { $0?.lastPathComponent })
    }
    let core: SharedCore
    let store: LibraryStore
    let backend: PlayerBackend
    var system: SystemAudioHooks?
    var scope: String?
    /// 自動リストの再生：再生範囲の曲のID（開いた時点の並び。scope は auto:…）。ふつうのリストでは nil。
    var scopeEntryIds: [String]?
    var failureStreak = 0
    /// 曲の切り替え・停止のたびに増やす。待っている間に状態が変わった古い処理の結果を捨てるため。
    var generation = 0
    var playSession = 0
    var loadedSession = 0
    var playedBeforeMove = false
    /// PiP 表示中か（VideoSurface の AVPictureInPictureController 状態に追従する）。
    var isPictureInPictureActive = false
    /// 利用者・割り込み・おやすみタイマー等による明示的な一時停止中（PiP 終了時の自動継続を抑止する）。
    private(set) var explicitlyPaused = false
    /// 曲切替（play / advance / playQueued / load）の進行中カウンタ。0 より大きい間は resync を延期して競合を防ぐ。
    var transitionDepth = 0
    var pendingResync = false
    private nonisolated(unsafe) var pipContinueTask: Task<Void, Never>?
    private var pendingPiPContinuationAfterLoad = false
    /// PiP 終了直後に AVKit から遅延 pause が届く揺れに対する継続保護の待機間隔（テストで短縮可）。
    var pipContinueDelaysNanoseconds: [UInt64] = [120_000_000, 280_000_000, 600_000_000]
    struct ShuffleSignature: Equatable {
        let active: Bool
        let ledger: String
        let history: String
        let favorites: Set<String>
        let aliases: [[String: String]]
    }
    private var sentShuffleSignature: ShuffleSignature?
    private var shuffleSyncInFlight = 0
    private var libraryObserver: AnyCancellable?
    private var entryIndex: [String: EntryItem] = [:]
    private var extrasObservers = Set<AnyCancellable>()
    private var foregroundObserver: NSObjectProtocol?
    let provider: MediaProvider?
    /// ロック画面に出す、曲のサムネイル（アプリが設定する）。
    var artworkProvider: ((EntryItem) -> UIImage?)?
    var favoriteKeyCache: (entryId: String, key: String)?
    var favoriteKeyLookupId: String?
    var favoriteKeyLookupTask: Task<Void, Never>?
    var artworkCache: (id: String, image: UIImage)?
    var lastArtworkLookup = Date.distantPast
    var lastArtworkEntry: String?
    var audioFile: URL?
    var videoFile: URL?
    var loadedFile: URL?
    /// 動画を映すプレイヤー（画面の映像用）。
    var videoPlayer: AVPlayer? { backend.videoPlayer }

    init(core: SharedCore, store: LibraryStore, backend: PlayerBackend, provider: MediaProvider? = nil, favorites: FavoritesStore? = nil, defaults: UserDefaults? = nil, makeSystem: ((PlaybackControls) -> SystemAudioHooks)? = nil) {
        self.provider = provider
        self.core = core
        self.store = store
        self.backend = backend
        self.favorites = favorites ?? FavoritesStore(core: core)
        self.playbackDefaults = defaults
        if let defaults {
            self.shuffle = defaults.bool(forKey: Self.shuffleDefaultsKey)
            if let rawRepeat = defaults.string(forKey: Self.repeatDefaultsKey), let savedRepeat = RepeatMode(rawValue: rawRepeat) {
                self.repeatMode = savedRepeat
            }
        }
        backend.speed = Float(speed)
        system = makeSystem?(self)
        backend.onEnded = { [weak self] in
            guard let self, self.loadedSession == self.playSession, self.loadedSession != 0 else { return }
            self.ended()
        }
        backend.onFailed = { [weak self] reason in
            guard let self, self.loadedSession == self.playSession, self.loadedSession != 0 else { return }
            self.failed(reason)
        }
        backend.onTick = { [weak self] in self?.tick() }
        sleepTimer.onFade = { [weak self] factor in self?.backend.volume = Float(factor) }
        sleepTimer.onExpire = { [weak self] in self?.pause() }
        // ライブラリの編集・削除・同期の反映で、再生中の曲がなくなったら止める（Windows版と同じ規則を共通JSで判断）。
        rebuildEntryIndex(store.document)
        libraryObserver = store.$document.dropFirst().sink { [weak self] doc in
            guard let self else { return }
            let previousEntry = self.current.flatMap { self.entryIndex[$0.entryId] }
            self.rebuildEntryIndex(doc)
            self.refreshCurrentEntryMetadata(previous: previousEntry)
            Task { @MainActor in await self.resync() }
        }
        foregroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.applyPreferredVideo() }
        }
        bindExtras()
    }

    deinit {
        pipContinueTask?.cancel()
        if let foregroundObserver { NotificationCenter.default.removeObserver(foregroundObserver) }
    }

    func beginTransition() {
        transitionDepth += 1
    }

    func endTransition() {
        transitionDepth = max(0, transitionDepth - 1)
        if transitionDepth == 0, pendingResync {
            pendingResync = false
            if current != nil, scope != nil {
                Task { @MainActor [weak self] in await self?.resync() }
            }
        }
    }

    /// PiP 終了時に音声を継続してよいか（再生中の曲が読み込まれているか準備中であり、明示的な一時停止・末尾停止・起動直後復元待ちではない）。
    var canContinueAfterPiPStop: Bool {
        current != nil && !explicitlyPaused && !endedAtTail && !restoredPending && (isPreparing || (loadedSession == playSession && loadedSession != 0))
    }

    /// アプリ側で一時停止したあと、PiP の ▶ で再開したときは、明示的な一時停止を解除する（PiP はエンジンの resume を通らない）。
    func noteResumedFromPiP() {
        if explicitlyPaused, isPictureInPictureActive, isPlaying { explicitlyPaused = false }
    }

    func cancelPiPContinuation() {
        pipContinueTask?.cancel()
        pipContinueTask = nil
        pendingPiPContinuationAfterLoad = false
    }

    /// PiP を閉じた（×・画面閉じ・サムネイル切替等）とき、明示的な一時停止・停止中でなければ音声再生を継続する。
    func continuePlaybackAfterPiPStop() {
        guard canContinueAfterPiPStop else { return }
        if isPreparing {
            pendingPiPContinuationAfterLoad = true
            return
        }
        armPiPContinuationGuard(immediateResume: true)
    }

    private func armPiPContinuationGuard(immediateResume: Bool) {
        let session = playSession
        let gen = generation
        if immediateResume {
            system?.activate()
            if !backend.isPlaying {
                backend.play()
                refresh()
                playTime.observe(position: position, paused: false, rate: speed)
            }
        }
        pipContinueTask?.cancel()
        let delays = pipContinueDelaysNanoseconds
        pipContinueTask = Task { @MainActor [weak self] in
            for delay in delays {
                if delay > 0 { try? await Task.sleep(nanoseconds: delay) }
                guard let self, !Task.isCancelled,
                      self.playSession == session,
                      self.generation == gen,
                      self.canContinueAfterPiPStop,
                      !self.isPreparing else { return }
                if !self.backend.isPlaying {
                    self.system?.activate()
                    self.backend.play()
                    self.refresh()
                    self.playTime.observe(position: self.position, paused: false, rate: self.speed)
                }
            }
        }
    }

    /// 再生回数・お気に入り・再生履歴・自動リスト設定の変化を画面側へ知らせる（同期反映後も含む）。
    func bindExtras() {
        extrasObservers.removeAll()
        favorites.$revision.dropFirst().sink { [weak self] _ in
            self?.favoriteRevision += 1
            self?.extrasRevision += 1
            self?.refresh()
        }.store(in: &extrasObservers)
        counts?.$revision.dropFirst().sink { [weak self] _ in
            self?.extrasRevision += 1
        }.store(in: &extrasObservers)
        history?.$revision.dropFirst().sink { [weak self] _ in
            self?.extrasRevision += 1
        }.store(in: &extrasObservers)
        autoSettings.$settings.dropFirst().sink { [weak self] _ in
            self?.extrasRevision += 1
        }.store(in: &extrasObservers)
        if let downloads = provider as? DownloadService {
            downloads.$records.dropFirst().sink { [weak self] _ in
                self?.extrasRevision += 1
            }.store(in: &extrasObservers)
            downloads.$entryKeys.dropFirst().sink { [weak self] _ in
                self?.extrasRevision += 1
            }.store(in: &extrasObservers)
        }
    }

    func migrateAliases(_ aliases: [[String: String]]) async {
        guard !aliases.isEmpty else { return }
        await favorites.migrateAliases(aliases)
        await history?.migrateAliases(aliases)
        extrasRevision += 1
    }

    /// 動画を選んでいて、この曲に動画があり、まだ動画で映していなければ、動画へ切り替える（前面または PiP 中だけ）。
    func applyPreferredVideo() {
        guard prefersVideo, videoAvailable, !videoMode, current != nil, isActive() || isPictureInPictureActive else { return }
        switchVideo(true)
    }

    var isPlayingNow: Bool { isPlaying }

    // MARK: 再生できる曲

    /// 再生できる曲：実体のあるローカル曲、または、Bilibiliの曲（保存済み、またはオンラインで取得して再生。取得できないときは、理由を知らせて次へ進む）。
    func canPlay(_ entry: EntryItem) -> Bool {
        if entry.type == "local" { return entry.fileName.map { store.mediaFiles.contains($0) } == true }
        return entry.type == "bilibili" && entry.url != nil && provider != nil
    }

    /// 端末内に実在するローカル曲のファイルURL（共有・ファイルに保存用）。パス区切り等を含む不正名は拒否する。
    func localFile(for entry: EntryItem) -> URL? {
        guard entry.type == "local",
              let fileName = entry.fileName,
              !fileName.isEmpty,
              !fileName.contains("/"),
              !fileName.contains("\\"),
              !fileName.contains(".."),
              store.mediaFiles.contains(fileName) else { return nil }
        let url = store.mediaDirectory.appendingPathComponent(fileName)
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    func playableIds() -> [String] {
        (store.document?.playlists ?? []).flatMap(\.entries).filter(canPlay).map(\.id)
    }

    /// 再生中の曲（ライブラリの登録情報）。
    var currentEntry: EntryItem? { current.flatMap { entry($0.entryId) } }

    private func rebuildEntryIndex(_ document: LibraryDocument?) {
        var map: [String: EntryItem] = [:]
        for playlist in document?.playlists ?? [] {
            for entry in playlist.entries where map[entry.id] == nil {
                map[entry.id] = entry
            }
        }
        entryIndex = map
    }

    /// 再生中の曲の曲名やURLが編集・差し替えられたとき、表示とお気に入り・アートワークキャッシュを即時追従させる。
    private func refreshCurrentEntryMetadata(previous: EntryItem?) {
        guard let current, let latest = entryIndex[current.entryId] else { return }
        let latestTitle = latest.title.isEmpty ? "（無題）" : latest.title
        var changed = false
        if latestTitle != current.title {
            self.current = NowPlaying(entryId: current.entryId, playlistId: current.playlistId, title: latestTitle)
            changed = true
        }
        if previous?.url != latest.url || previous?.videoId != latest.videoId || previous?.part != latest.part {
            favoriteKeyCache = nil
            favoriteKeyLookupId = nil
            favoriteKeyLookupTask?.cancel()
            favoriteKeyLookupTask = nil
            artworkCache = nil
            lastArtworkEntry = nil
            changed = true
        }
        if changed { refresh() }
    }

    func entry(_ id: String) -> EntryItem? {
        entryIndex[id]
    }

    // MARK: 操作

    /// scope：再生範囲のリストID（そのリストと子のリスト）、または "*"（すべて）。
    /// fromStart は表示条件に合う先頭から通常再生する。それ以外で entryId が nil の場合はシャッフルで選ぶ。
    /// setShuffle を渡すと、再生キュー作成と同時にシャッフル状態を更新する（直前の setShuffle(false) と QueueStart の競合を防ぐ）。
    func play(entryId: String?, scope: String, entryIds: [String]? = nil, fromStart: Bool = false, setShuffle: Bool? = nil, keepResumeSeek: Bool = false) async {
        if !fromStart, let entryId {
            guard let target = entry(entryId), canPlay(target) else {
                message = "この曲はこの端末で再生できません（メディアがありません）。"
                return
            }
        }
        beginTransition()
        defer { endTransition() }
        let interruptedSeek = resumeSeek
        if !keepResumeSeek { resumeSeek = nil }
        failureStreak = 0
        generation += 1
        let mine = generation
        // そのリストに、並べ替え・絞り込みを選んでいるときは、その順で再生する（明示の曲の並びがあるときは、それを優先）
        var entryIds = entryIds
        if entryIds == nil, let ids = await scopeArrangedIds(scope) { entryIds = ids }
        guard mine == generation else { return }
        // 通常再生の先頭は、親・子の表示順と絞り込みを適用してから決める。
        var startId = entryId
        if fromStart {
            let ids = entryIds ?? entriesInScope(scope).map(\.id)
            guard let first = ids.first(where: { id in
                guard let item = entry(id) else { return false }
                return canPlay(item)
            }) else {
                message = "この条件で再生できる曲がありません。"
                await reloadInterruptedEntry(seek: interruptedSeek)
                return
            }
            startId = first
        } else if let startId, let ids = entryIds, !ids.contains(startId) {
            // 絞り込み条件が直前に変化した場合でも、利用者が明示的に選んだ曲はキューから落とさない。
            entryIds = [startId] + ids
        }
        guard let result = await startQueue(entryId: startId, scope: scope, entryIds: entryIds, setShuffle: setShuffle),
              let id = result.id, let playlistId = result.playlistId else {
            if mine == generation { // 失敗しても、再生中の曲・再生範囲は変えない
                message = "この曲を再生キューに入れられません。"
                await reloadInterruptedEntry(seek: interruptedSeek)
            }
            return
        }
        guard mine == generation else { return } // 待っている間に、別の曲を選ばれた・止められた
        self.scope = scope
        scopeEntryIds = entryIds
        await load(id: id, playlistId: playlistId)
    }

    /// 再生キューだけを作る（読み込み・再生はしない）。entryId が nil のときは、シャッフルで、最初の曲もランダムに選ぶ。
    func startQueue(entryId: String?, scope: String, entryIds: [String]? = nil, setShuffle: Bool? = nil) async -> QueueResult? {
        let prevShuffle = shuffle
        let prevRepeat = repeatMode
        let isRandomStart = entryId == nil
        let targetShuffle: Bool? = isRandomStart ? true : setShuffle
        if let targetShuffle {
            shuffle = targetShuffle
            // シャッフル再生開始時は PC 版と同様に1曲リピートを解除する。
            if isRandomStart, repeatMode == .one { repeatMode = .off }
        }
        var request: [String: Any] = ["text": store.currentText, "scope": scope, "entryId": entryId ?? "", "shuffle": shuffle || isRandomStart, "playable": playableIds()]
        if let entryIds { request["entryIds"] = entryIds }
        if isRandomStart { request["randomStart"] = true }
        let signature = attachShuffleData(to: &request, force: true)
        let result = await queue("QueueStart", request, shuffleSignature: signature)
        if result?.id == nil {
            if targetShuffle != nil {
                shuffle = prevShuffle
                repeatMode = prevRepeat
            }
            return result
        }
        if let targetShuffle {
            playbackDefaults?.set(targetShuffle, forKey: Self.shuffleDefaultsKey)
            if prevShuffle != targetShuffle {
                counts?.setShuffleEnabled(targetShuffle)
            }
        }
        return result
    }

    private func currentShuffleSignature() -> ShuffleSignature {
        guard shuffle, let counts, counts.weighted, !counts.shuffleLedger.isEmpty else {
            return ShuffleSignature(active: false, ledger: "", history: "", favorites: [], aliases: [])
        }
        return ShuffleSignature(
            active: true,
            ledger: counts.shuffleLedger,
            history: history?.shuffleHistory ?? "{}",
            favorites: favorites.keys,
            aliases: counts.shuffleAliases
        )
    }

    // 抽選の母集団は共通JSで決まる。未変更時は転送を省き、記録が変わったときだけ最新の記録を送る。
    @discardableResult
    func attachShuffleData(to request: inout [String: Any], force: Bool = false) -> ShuffleSignature? {
        let signature = currentShuffleSignature()
        if !force, shuffleSyncInFlight == 0, sentShuffleSignature == signature { return nil }
        if signature.active {
            request["shuffleData"] = [
                "ledger": signature.ledger,
                "history": signature.history,
                "favorites": Array(signature.favorites),
                "aliases": signature.aliases
            ] as [String: Any]
        } else {
            request["shuffleData"] = NSNull()
        }
        return signature
    }

    func isFavorite(key: String?) -> Bool { favorites.contains(key) }

    /// お気に入りにする／外す。キーがまだ分からない曲は、できない（理由を知らせる）。
    @discardableResult
    func setFavorite(key: String?, _ value: Bool) -> Bool {
        guard favorites.set(key, value) else {
            message = "この曲は、まだお気に入りに追加できません。少し待ってから、もう一度お試しください。"
            return false
        }
        return true
    }

    /// 再生中の曲のメディアキー（お気に入りの単位）。
    func currentFavoriteKey() async -> String? {
        guard let current, let target = entry(current.entryId) else { return nil }
        return await countKeys(for: [target]).first ?? nil
    }

    /// ロック画面のお気に入りボタンから、再生中の曲のお気に入りを切り替える。
    func toggleFavorite() {
        guard let entryId = current?.entryId else { return }
        if let cached = favoriteKeyCache, cached.entryId == entryId {
            _ = setFavorite(key: cached.key, !isFavorite(key: cached.key))
            refresh()
            return
        }
        Task { @MainActor [weak self] in
            guard let self, self.current?.entryId == entryId, let key = await self.currentFavoriteKey() else { return }
            self.favoriteKeyCache = (entryId, key)
            _ = self.setFavorite(key: key, !self.isFavorite(key: key))
            self.refresh()
        }
    }

    /// 曲の再生回数のキー：Bilibiliは同期用メディアキー、ローカルは「local:ファイル名」。計算済みキャッシュがある曲は JSC 呼び出しを省く。
    func countKeys(for entries: [EntryItem]) async -> [String?] {
        var byId: [String: String] = [:]
        var missing: [EntryItem] = []
        var missingSeen = Set<String>()
        for entry in entries where entry.type == "bilibili" {
            if let cached = provider?.cachedSyncKey(for: entry) {
                byId[entry.id] = cached
            } else if missingSeen.insert(entry.id).inserted {
                missing.append(entry)
            }
        }
        if !missing.isEmpty {
            let keys = await provider?.syncKeys(for: missing) ?? missing.map { _ in nil }
            for (entry, key) in zip(missing, keys) { if let key { byId[entry.id] = key } }
        }
        return entries.map { entry in
            guard entry.type == "local" else { return byId[entry.id] }
            guard let name = entry.fileName, name.range(of: "^[A-Za-z0-9._-]{1,200}$", options: .regularExpression) != nil else { return nil } // 共通の台帳のキーの形に合わない名前は、数えない
            return "local:" + name
        }
    }

    func next() { Task { await goNext() } }

    func previous() { Task { await goPrevious() } }

    func goNext() async {
        guard restoredPending else { await advance(direction: 1, automatic: false, manual: true); return }
        // 起動直後の表示だけの状態：先に、前回の曲を基準に再生キューを作る
        await prepareRestoredQueue()
        let shown = current, savedPosition = position, savedDuration = duration
        restoredPending = false
        await advance(direction: 1, automatic: false, manual: true)
        // 次の曲がなかったときは、まだ何も読み込んでいないので、表示だけの状態へ戻す（再生を押すと、保存した位置から始まる）
        guard let shown, current == shown, loadedSession == 0, !isPreparing else { return }
        restoredPending = true
        endedAtTail = false
        position = savedPosition
        duration = savedDuration
        pushSystem(position: savedPosition, playing: false)
    }

    /// 曲の移動・選曲の受付（generation の更新）は、取得中の曲の読み込みを打ち切る。移る先がなかったときは、その曲の読み込みをやり直す
    /// （しないと「準備中」のまま、再生が始まらない）。同じ曲の取得は、DownloadService が1本にまとめる。
    @discardableResult
    func reloadInterruptedEntry(seek interrupted: (id: String, position: Double, token: UUID)? = nil) async -> Bool {
        guard isPreparing, let current else { return false }
        if let seek = interrupted ?? resumeSeek { resumeSeek = (id: seek.id, position: seek.position, token: UUID()) } // 打ち切られた側の後片付けで、続きの位置が消えないように
        await load(id: current.entryId, playlistId: current.playlistId)
        return true
    }

    func goPrevious() async {
        if restoredPending { await playRestored(fromStart: true); return } // 読み込み前：この曲の頭から再生する
        // 再生位置が数秒進んでいれば、前の曲ではなく、この曲の頭へ戻る（一般的なプレイヤーの動作）。
        if position > 3 { seek(to: 0); return }
        await advance(direction: -1, automatic: false, manual: true)
    }

    func resume() {
        guard current != nil else { return }
        explicitlyPaused = false
        cancelPiPContinuation()
        if restoredPending {
            if restoringPlayTask == nil {
                restoringPlayTask = Task {
                    await playRestored(fromStart: false)
                    restoringPlayTask = nil
                }
            }
            return
        }
        system?.activate()
        let restarted = endedAtTail
        if endedAtTail {
            endedAtTail = false
            backend.seek(to: 0)
        }
        backend.play()
        refresh()
        if restarted {
            position = 0
            pushSystem(position: 0, playing: isPlaying)
        }
        playTime.observe(position: position, paused: false, rate: speed)
    }

    func pause() {
        explicitlyPaused = true
        cancelPiPContinuation()
        if restoredPending {
            isPlaying = false
            pushSystem(position: position, playing: false)
            return
        }
        backend.pause()
        refresh()
        playTime.observe(position: position, paused: true, rate: speed)
        saveResume()
        playTime.flush()
    }

    func toggle() {
        if isPlaying { pause() } else { resume() }
    }

    func seek(to seconds: Double) {
        endedAtTail = false
        videoFallbackPosition = nil
        if restoredPending {
            let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
            position = clamped
            pushSystem(position: clamped, playing: false)
            return
        }
        backend.seek(to: seconds)
        refresh()
        let clamped = duration > 0 ? min(max(0, seconds), duration) : max(0, seconds)
        position = clamped
        pushSystem(position: clamped, playing: isPlaying)
    }

    func stop() {
        generation += 1
        levelingGeneration += 1
        levelingTask?.cancel()
        levelingTask = nil
        countsBeginTask?.cancel()
        countsBeginTask = nil
        favoriteKeyLookupTask?.cancel()
        favoriteKeyLookupTask = nil
        favoriteKeyLookupId = nil
        favoriteKeyCache = nil
        restoringPlayTask?.cancel()
        restoringPlayTask = nil
        restoredQueueTask?.cancel()
        restoredQueueTask = nil
        cancelPiPContinuation()
        pendingResync = false
        explicitlyPaused = false
        playSession += 1
        sentShuffleSignature = nil
        loadedSession = 0
        restoredPending = false
        restoredQueuePrepared = false
        endedAtTail = false
        videoFallbackPosition = nil
        if let counts { Task { await counts.stop() } }
        playTime.stop()
        isPreparing = false
        videoMode = false
        videoAvailable = false
        backend.stop()
        audioFile = nil
        videoFile = nil
        loadedFile = nil
        onMediaReleased?()
        current = nil
        queueHistory = []
        upcoming = []
        scope = nil
        scopeEntryIds = nil
        refresh()
    }

    // MARK: 内部

    struct QueueResult: Decodable {
        var id: String?
        var playlistId: String?
        var error: String?
        var stopped: Bool?
    }

    func queue(_ function: String, _ request: [String: Any], shuffleSignature: ShuffleSignature? = nil) async -> QueueResult? {
        if shuffleSignature != nil { shuffleSyncInFlight += 1 }
        defer { if shuffleSignature != nil { shuffleSyncInFlight -= 1 } }
        do {
            let text = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
            let result = try JSONDecoder().decode(QueueResult.self, from: Data(try await core.callAsync(function, text).utf8))
            if let error = result.error {
                if shuffleSignature != nil { sentShuffleSignature = nil }
                message = error
                return nil
            }
            if let shuffleSignature {
                let applied = function != "QueueStart" || result.id != nil
                if applied {
                    sentShuffleSignature = shuffleSyncInFlight == 1 ? shuffleSignature : nil
                }
            }
            return result
        } catch {
            if shuffleSignature != nil { sentShuffleSignature = nil }
            message = "再生順を決められません：\(ErrorText.safe(error))"
            return nil
        }
    }

    /// 前後の曲へ。automatic：曲の終わりでの自動送り（1曲リピートではそのまま繰り返す）。
    func syncRequest(omitUnchangedShuffle: Bool = false) -> [String: Any]? {
        syncRequestWithShuffle(omitUnchangedShuffle: omitUnchangedShuffle)?.request
    }

    func syncRequestWithShuffle(omitUnchangedShuffle: Bool = true) -> (request: [String: Any], signature: ShuffleSignature?)? {
        guard let scope, let current else { return nil }
        var request: [String: Any] = ["text": store.currentText, "scope": scope, "entryId": current.entryId, "ownScope": current.playlistId, "shuffle": shuffle, "playable": playableIds()]
        if let scopeEntryIds { request["entryIds"] = scopeEntryIds }
        let signature = attachShuffleData(to: &request, force: !omitUnchangedShuffle)
        return (request, signature)
    }

    func advance(direction: Int, automatic: Bool, manual: Bool = false) async {
        guard let prepared = syncRequestWithShuffle() else { return }
        beginTransition()
        defer { endTransition() }
        generation += 1
        let mine = generation
        let request: [String: Any] = ["direction": direction, "repeat": repeatMode.rawValue, "automatic": automatic, "sync": prepared.request]
        let result = await queue("QueueMove", request, shuffleSignature: prepared.signature)
        guard mine == generation else { return } // 待っている間に、別の曲を選ばれた・止められた・次の曲へ進んだ
        if result?.stopped == true { stop(); return } // 現在の曲がライブラリからなくなった（Windows版と同じく止める）
        guard let result, let id = result.id, let playlistId = result.playlistId else {
            if await reloadInterruptedEntry() { return }
            // 最後まで再生した（リピートなし）／前がない：止める。曲の表示は残す。
            endedAtTail = direction > 0
            cancelPiPContinuation()
            backend.pause()
            refresh()
            playTime.observe(position: position, paused: true, rate: speed)
            playTime.flush()
            return
        }
        // スキップ時刻の保存で次曲の読み込み開始を待たせず、呼び出し終了前に完了だけ揃える。
        let skipTask: Task<Void, Never>?
        if manual, !automatic, loadedSession == playSession, loadedSession != 0,
           playedBeforeMove || (backend.isPlaying && backend.position > 0),
           let history, let previous = currentEntry, previous.id != id {
            skipTask = Task { @MainActor [weak self] in
                guard let self else { return }
                let key = await self.countKeys(for: [previous]).first ?? nil
                if let key { await history.add(key: key, skipped: true) }
            }
        } else {
            skipTask = nil
        }
        await load(id: id, playlistId: playlistId)
        await skipTask?.value
    }

    /// ライブラリが変わったとき、再生中の曲が再生範囲に残っているかを確かめる（なくなったら止める）。
    func resync() async {
        guard transitionDepth == 0 else {
            pendingResync = true
            return
        }
        guard let scope, let current else { return }
        let mine = generation
        queueSyncSerial += 1
        let serial = queueSyncSerial
        if !scope.hasPrefix("auto:"), scope != "*", listViews.view(for: scope) != nil {
            if let arranged = await scopeArrangedIds(scope) {
                guard transitionDepth == 0 else { pendingResync = true; return }
                guard mine == generation, serial == queueSyncSerial, self.scope == scope, self.current != nil else { return }
                // 並べ替え・絞り込み再計算中も再生中の曲を維持する（PC 版 KeepCurrent 相当）。
                scopeEntryIds = arranged.contains(current.entryId) ? arranged : [current.entryId] + arranged
            } else {
                guard transitionDepth == 0 else { pendingResync = true; return }
                guard mine == generation, serial == queueSyncSerial else { return }
                scopeEntryIds = nil
            }
        }
        guard let prepared = syncRequestWithShuffle() else { return }
        let result = await queue("QueueSync", prepared.request, shuffleSignature: prepared.signature)
        guard transitionDepth == 0 else { pendingResync = true; return }
        guard mine == generation, serial == queueSyncSerial else { return }
        if result?.stopped == true { stop(); return }
        await refreshQueue()
    }

    /// リストの並べ替え・絞り込み設定が変わったとき、そのリストを再生中ならキューを追従させる。
    func onListViewChanged(playlistId: String) async {
        guard transitionDepth == 0 else {
            pendingResync = true
            return
        }
        guard let current, scope == playlistId else { return }
        let mine = generation
        queueSyncSerial += 1
        let serial = queueSyncSerial
        let updated = await scopeArrangedIds(playlistId)
        guard transitionDepth == 0 else { pendingResync = true; return }
        guard mine == generation, serial == queueSyncSerial, let nowCurrent = self.current, scope == playlistId else { return }
        if let updated {
            // 新しい絞り込み条件から再生中の曲が外れても、その曲の再生を止めず維持する（PC 版 KeepCurrent 相当）。
            scopeEntryIds = updated.contains(nowCurrent.entryId) ? updated : [nowCurrent.entryId] + updated
        } else {
            scopeEntryIds = nil
        }
        await resync()
    }

    func load(id: String, playlistId: String) async {
        guard let target = entry(id) else { return }
        beginTransition()
        defer { endTransition() }
        generation += 1
        levelingGeneration += 1
        levelingTask?.cancel()
        levelingTask = nil
        countsBeginTask?.cancel()
        countsBeginTask = nil
        favoriteKeyLookupTask?.cancel()
        favoriteKeyLookupTask = nil
        favoriteKeyLookupId = nil
        favoriteKeyCache = nil
        pipContinueTask?.cancel()
        pipContinueTask = nil
        // load() は playRestored() の内部からも呼ばれるため、自身を実行中の restoringPlayTask を自爆キャンセルしない（P1-16）。
        restoringPlayTask = nil
        restoredQueueTask?.cancel()
        restoredQueueTask = nil
        playSession += 1
        explicitlyPaused = false
        endedAtTail = false
        videoFallbackPosition = nil
        let mine = generation
        playTime.stop()
        await counts?.stop()
        guard mine == generation else { return }
        system?.activate()
        restoredPending = false
        restoredQueuePrepared = false
        // 次の曲の準備中に、前の曲のファイルで動画に切り替えないよう、前の曲の動画の情報を消しておく。
        // prefersVideo かつ前面（または PiP 中）のときは、次曲にも動画があれば VideoSurface / PiP を壊さず引き継ぐため確定まで videoMode を落とさない。
        let wasVideoMode = videoMode
        let keepVideoPending = prefersVideo && (isActive() || isPictureInPictureActive)
        if !keepVideoPending { videoMode = false }
        videoAvailable = false
        audioFile = nil
        videoFile = nil
        loadedFile = nil
        current = NowPlaying(entryId: id, playlistId: playlistId, title: target.title.isEmpty ? "（無題）" : target.title)
        let file: URL
        var resolvedVideoFile: URL?
        var videoResolved = false
        if target.type == "local" {
            guard let fileName = target.fileName,
                  !fileName.isEmpty,
                  !fileName.contains("/"),
                  !fileName.contains("\\"),
                  !fileName.contains("..") else {
                cancelPiPContinuation()
                videoMode = false
                onMediaReleased?()
                return
            }
            isPreparing = false
            file = store.mediaDirectory.appendingPathComponent(fileName)
            if keepVideoPending {
                let tracks = (try? await AVURLAsset(url: file).loadTracks(withMediaType: .video)) ?? []
                guard mine == generation else { return }
                resolvedVideoFile = tracks.isEmpty ? nil : file
                videoResolved = true
            }
        } else {
            guard let provider else {
                cancelPiPContinuation()
                videoMode = false
                onMediaReleased?()
                return
            }
            backend.pause()
            isPreparing = true
            refresh()
            do { file = try await provider.playableFile(for: target) }
            catch {
                guard mine == generation else { return }
                isPreparing = false
                cancelPiPContinuation()
                videoMode = false
                onMediaReleased?()
                onlineFailed(error)
                return
            }
            guard mine == generation else { return } // 取得している間に、別の曲を選ばれた・止められた
            resolvedVideoFile = await provider.savedVideoFile(for: target)
            guard mine == generation else { return }
            videoResolved = true
            isPreparing = false
        }
        let startInVideo = prefersVideo && (isActive() || isPictureInPictureActive) && resolvedVideoFile != nil
        let initialFile = startInVideo ? (resolvedVideoFile ?? file) : file
        playedBeforeMove = false
        loadedSession = playSession
        audioFile = file
        videoFile = resolvedVideoFile
        loadedFile = initialFile
        videoAvailable = resolvedVideoFile != nil
        videoMode = startInVideo
        // 新曲の参照ファイルを確定させてから、延期していた旧音声の整理を走らせる。
        onMediaReleased?()
        system?.activate()
        backend.load(url: initialFile)
        applyLeveling(file: initialFile, generation: mine)
        if let seek = resumeSeek, seek.id == id { backend.seek(to: seek.position) } // 前回の続きから（位置は、再生を始める前に合わせる）
        resumeSeek = nil
        playTime.begin()
        backend.play()
        refresh()
        if pendingPiPContinuationAfterLoad || (wasVideoMode && !startInVideo) {
            pendingPiPContinuationAfterLoad = false
            armPiPContinuationGuard(immediateResume: false)
        }
        Task { await refreshQueue() }
        if !videoResolved {
            Task { await updateVideoAvailability(for: target, file: file, generation: mine) }
        }
        countsBeginTask = Task { // 再生回数：この曲の再生を数え始める（実再生3秒で1回。同期が無効でも数える）
            guard let counts else { return }
            let key: String?
            if target.type == "local" {
                if let name = target.fileName, name.range(of: "^[A-Za-z0-9._-]{1,200}$", options: .regularExpression) != nil { key = "local:" + name } else { key = nil }
            } else if let cached = provider?.cachedSyncKey(for: target) {
                key = cached
            } else {
                key = await countKeys(for: [target]).first ?? nil
            }
            guard mine == generation, !Task.isCancelled else { return }
            await counts.begin(key: key)
        }
    }

    private func updateVideoAvailability(for target: EntryItem, file: URL, generation mine: Int) async {
        var found: URL?
        if target.type == "local" {
            let tracks = (try? await AVURLAsset(url: file).loadTracks(withMediaType: .video)) ?? []
            if !tracks.isEmpty { found = file }
        } else {
            found = await provider?.savedVideoFile(for: target)
        }
        guard mine == generation else { return }
        videoFile = found
        videoAvailable = found != nil
        applyPreferredVideo() // 動画で見ていたなら、次の曲も動画で映す
    }

    /// サムネイルと動画を切り替える（利用者の操作。選んだ側を、次の曲でも続ける）。動画がないときは何もしない。
    func setVideoMode(_ on: Bool) {
        prefersVideo = on && (videoAvailable || videoMode)
        switchVideo(on)
    }

    private func switchVideo(_ on: Bool) {
        guard current != nil, on != videoMode else { return }
        guard let target = on ? videoFile : audioFile else { return }
        let savedPosition = backend.position > 0 ? backend.position : position
        let playing = backend.isPlaying || (isPlaying && !explicitlyPaused && !endedAtTail)
        videoMode = on
        videoFallbackPosition = on ? savedPosition : nil
        levelingGeneration += 1
        if loadedFile != target {
            backend.load(url: target)
            if savedPosition > 0 { backend.seek(to: savedPosition) }
            loadedFile = target
            applyLeveling(file: target, generation: generation) // 別のファイルなので、音量の倍率も測り直す（前のファイルの倍率を残さない）
        }
        if playing {
            system?.activate()
            backend.play()
        }
        refresh()
        if position == 0, savedPosition > 0 { position = savedPosition }
    }

}
