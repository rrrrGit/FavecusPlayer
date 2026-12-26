import AVFoundation
import XCTest
@testable import FavecusPlayer

/// 偽の再生の道具。曲の終わり・失敗を、テストから起こせる。
@MainActor
final class FakeBackend: PlayerBackend {
    var onEnded: (() -> Void)?
    var onFailed: ((String) -> Void)?
    var onTick: (() -> Void)?
    var position: Double = 0
    var duration: Double = 10
    var isPlaying = false
    var speed: Float = 1
    private(set) var loaded: [URL] = []
    private(set) var stopped = false

    func load(url: URL) { loaded.append(url); position = 0 }
    func play() { isPlaying = true }
    func pause() { isPlaying = false }
    func seek(to seconds: Double) { position = seconds }
    func stop() { isPlaying = false; stopped = true }
    func simulateEnd() { isPlaying = false; onEnded?() }
    func simulateFailure() { onFailed?("テスト用の失敗") }
}

/// 偽のメディア供給（Bilibiliの曲のファイルを用意する）。
@MainActor
final class FakeProvider: MediaProvider {
    var file: URL?
    var error: Error?
    private(set) var requested: [String] = []
    var delayed: Set<String> = []
    /// 保存済みの動画（曲名 → ファイル）。ない曲は nil。
    var videos: [String: URL] = [:]
    var syncKeyByEntryId: [String: String] = [:]

    func playableFile(for entry: EntryItem) async throws -> URL {
        requested.append(entry.title)
        if delayed.contains(entry.title) { try await Task.sleep(nanoseconds: 400_000_000) }
        if let error { throw error }
        return try XCTUnwrap(file)
    }

    func savedVideoFile(for entry: EntryItem) async -> URL? { videos[entry.title] }
    func syncKeys(for entries: [EntryItem]) async -> [String?] { entries.map { syncKeyByEntryId[$0.id] } }
}

/// 再生順は共通JS（Windows版と同じQueue）、再生の道具は偽物で確認する。実機のロック画面・割り込み・イヤホンの動作は、実機での確認項目。
@MainActor
final class PlaybackTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-playback-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func fixture(_ name: String) throws -> URL {
        let folder = try XCTUnwrap(ProcessInfo.processInfo.environment["FAVECUS_TRANSFER_DIR"], "FAVECUS_TRANSFER_DIR が渡されていません（CIの設定を確認）")
        let url = URL(fileURLWithPath: folder).appendingPathComponent(name)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), "\(name) がありません")
        return url
    }

    /// Windows版のZIP（ローカル曲2つ・Bilibili曲2つ）を取り込んだライブラリと、偽の再生の道具つきのエンジン。
    private func prepare() async throws -> (LibraryStore, PlaybackEngine, FakeBackend) {
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let store = LibraryStore(core: core, directory: directory)
        await store.load()
        let importer = ImportCoordinator(service: TransferService(core: core), store: store)
        importer.begin(url: try fixture("windows-media.zip"))
        try await waitFor { if case .choosing = importer.phase { return true }; return false }
        guard case .choosing(let plan) = importer.phase else { throw TransferError.message("取り込み候補を読めません") }
        await importer.commit(ids: plan.lists.map(\.id))
        guard case .done = importer.phase else { throw TransferError.message("取り込めません: \(importer.phase)") }
        let backend = FakeBackend()
        return (store, PlaybackEngine(core: core, store: store, backend: backend), backend)
    }

    private func waitFor(_ condition: () -> Bool) async throws {
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            if condition() { return }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTFail("条件が満たされませんでした")
    }

    private func entry(_ store: LibraryStore, _ title: String) throws -> EntryItem {
        try XCTUnwrap(store.document?.playlists.flatMap(\.entries).first { $0.title == title }, title)
    }

    private func parentId(_ store: LibraryStore) throws -> String {
        try XCTUnwrap(store.document?.playlists.first { $0.name == "親" }?.id)
    }

    func testStartingFilteredParentUsesFirstMatchingChild() async throws {
        let (store, engine, _) = try await prepare()
        let parent = try parentId(store)
        let child = try entry(store, "ローカルB")
        let key = try XCTUnwrap(child.fileName)
        let old = engine.isFavorite(key: "local:" + key)
        let oldView = engine.listViews.view(for: parent)
        _ = engine.favorites.set("local:" + key, true)
        var view = EntryViewSetting()
        view.favorite = "on"
        engine.listViews.set(view, for: parent)
        defer {
            engine.listViews.set(oldView ?? EntryViewSetting(), for: parent)
            _ = engine.favorites.set("local:" + key, old)
        }
        await engine.play(entryId: nil, scope: parent, fromStart: true)
        XCTAssertEqual(engine.current?.entryId, child.id)
        let filtered = await engine.scopeArrangedIds(parent)
        XCTAssertEqual(filtered, [child.id])
    }

    func testPlayingALocalEntryLoadsItsFile() async throws {
        let (store, engine, backend) = try await prepare()
        let a = try entry(store, "ローカルA")
        XCTAssertTrue(engine.canPlay(a))
        await engine.play(entryId: a.id, scope: try parentId(store))
        XCTAssertEqual(engine.current?.title, "ローカルA")
        XCTAssertEqual(backend.loaded.last?.lastPathComponent, a.fileName)
        XCTAssertTrue(backend.isPlaying)
        XCTAssertTrue(engine.isPlaying)
    }

    func testAnEntryWithoutMediaCannotBePlayedAndExplainsWhy() async throws {
        let (store, engine, backend) = try await prepare()
        let online = try entry(store, "曲1")
        XCTAssertFalse(engine.canPlay(online))
        await engine.play(entryId: online.id, scope: try parentId(store))
        XCTAssertNotNil(engine.message)
        XCTAssertTrue(backend.loaded.isEmpty)
        XCTAssertNil(engine.current)
    }

    func testManualSkipOnlyUpdatesShuffleTimeAfterPlaybackStarts() async throws {
        let (store, engine, backend) = try await prepare()
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let history = PlayHistoryStore(core: core, directory: directory)
        let counts = PlayCountStore(core: core, directory: directory)
        engine.history = history
        engine.counts = counts
        let a = try entry(store, "ローカルA")
        let key = "local:" + (try XCTUnwrap(a.fileName))
        await engine.play(entryId: a.id, scope: try parentId(store))
        backend.position = 1
        await engine.goNext()
        XCTAssertEqual(engine.current?.title, "ローカルB")
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(history.shuffleHistory.utf8)) as? [String: Any])
        let skips = try XCTUnwrap(state["skippedAt"] as? [String: Double])
        XCTAssertGreaterThan(skips[key] ?? 0, 0)
        let visible = await history.keys(limit: 10)
        let count = await counts.count(for: key)
        XCTAssertTrue(visible.isEmpty)
        XCTAssertEqual(count, 0)
        let saved = history.shuffleHistory
        await engine.goPrevious() // 位置0、まだ再生が進んでいない
        XCTAssertEqual(history.shuffleHistory, saved)
    }

    func testNextSkipsEntriesThatCannotBePlayedAndTheEndStops() async throws {
        let (store, engine, backend) = try await prepare()
        let scope = try parentId(store)
        await engine.play(entryId: try entry(store, "ローカルA").id, scope: scope)
        await engine.goNext() // 親の次は子のローカルB（Bilibiliの曲は飛ばす）
        XCTAssertEqual(engine.current?.title, "ローカルB")
        backend.simulateEnd() // 最後まで来た（リピートなし）→ 止まる
        try await waitFor { !engine.isPlaying }
        XCTAssertEqual(engine.current?.title, "ローカルB")
        XCTAssertEqual(backend.loaded.count, 2)
    }

    func testRepeatAllWrapsAndRepeatOneReplaysTheSameEntry() async throws {
        let (store, engine, backend) = try await prepare()
        let scope = try parentId(store)
        engine.repeatMode = .all
        await engine.play(entryId: try entry(store, "ローカルB").id, scope: scope)
        backend.simulateEnd()
        try await waitFor { engine.current?.title == "ローカルA" }
        engine.repeatMode = .one
        let count = backend.loaded.count
        backend.simulateEnd()
        try await waitFor { backend.loaded.count == count + 1 }
        XCTAssertEqual(engine.current?.title, "ローカルA")
    }

    func testAFailingEntryIsSkippedAndEndlessFailureStops() async throws {
        let (store, engine, backend) = try await prepare()
        engine.repeatMode = .all
        await engine.play(entryId: try entry(store, "ローカルA").id, scope: try parentId(store))
        backend.simulateFailure()
        try await waitFor { engine.current?.title == "ローカルB" }
        XCTAssertNotNil(engine.message)
        for _ in 0..<10 { backend.simulateFailure() } // 全部失敗しても、無限に回らず止まる
        try await waitFor { backend.stopped }
        XCTAssertTrue(engine.message?.contains("再生できる曲がありません") ?? false, engine.message ?? "")
    }

    func testDeletingTheCurrentEntryStopsPlayback() async throws {
        let (store, engine, backend) = try await prepare()
        let scope = try parentId(store)
        let a = try entry(store, "ローカルA")
        await engine.play(entryId: a.id, scope: scope)
        store.perform(["type": "remove", "playlistId": scope, "entryId": a.id])
        await store.waitUntilIdle()
        try await waitFor { engine.current == nil }
        XCTAssertTrue(backend.stopped)
    }

    func testAFailedStartKeepsTheCurrentPlayback() async throws {
        let (store, engine, backend) = try await prepare()
        let scope = try parentId(store)
        await engine.play(entryId: try entry(store, "ローカルA").id, scope: scope)
        await engine.play(entryId: try entry(store, "曲1").id, scope: scope) // Bilibiliの曲：再生できない
        XCTAssertNotNil(engine.message)
        XCTAssertEqual(engine.current?.title, "ローカルA")
        await engine.goNext()
        XCTAssertEqual(engine.current?.title, "ローカルB", "再生範囲・再生順は変わらない")
        XCTAssertEqual(backend.loaded.count, 2)
    }

    func testPreviousGoesBackToTheStartOfTheCurrentEntryAfterAFewSeconds() async throws {
        let (store, engine, backend) = try await prepare()
        let scope = try parentId(store)
        await engine.play(entryId: try entry(store, "ローカルA").id, scope: scope)
        await engine.goNext()
        backend.position = 5
        engine.seek(to: 5)
        await engine.goPrevious()
        XCTAssertEqual(engine.current?.title, "ローカルB")
        XCTAssertEqual(backend.position, 0)
        await engine.goPrevious()
        XCTAssertEqual(engine.current?.title, "ローカルA")
    }

    func testShufflePlaysEveryPlayableEntryOncePerCycle() async throws {
        let (store, engine, backend) = try await prepare()
        engine.shuffle = true
        engine.repeatMode = .off
        await engine.play(entryId: try entry(store, "ローカルA").id, scope: try parentId(store))
        backend.simulateEnd()
        try await waitFor { engine.current?.title == "ローカルB" }
        let count = backend.loaded.count
        backend.simulateEnd()
        try await waitFor { !engine.isPlaying }
        XCTAssertEqual(backend.loaded.count, count, "1周したら止まる")
    }

    private func prepareWithProvider(_ provider: FakeProvider) async throws -> (LibraryStore, PlaybackEngine, FakeBackend) {
        let (store, _, backend) = try await prepare()
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let local = try XCTUnwrap(try entry(store, "ローカルA").fileName)
        provider.file = store.mediaDirectory.appendingPathComponent(local)
        return (store, PlaybackEngine(core: core, store: store, backend: backend, provider: provider), backend)
    }

    func testAnOnlineEntryIsFetchedThroughTheProviderAndPlayed() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        let online = try entry(store, "曲1")
        XCTAssertTrue(engine.canPlay(online))
        await engine.play(entryId: online.id, scope: try parentId(store))
        XCTAssertEqual(provider.requested, ["曲1"])
        XCTAssertEqual(engine.current?.title, "曲1")
        XCTAssertFalse(engine.isPreparing)
        XCTAssertEqual(backend.loaded.last, provider.file)
        XCTAssertTrue(backend.isPlaying)
    }

    /// 動画で見ていると、次の曲も（動画があれば）動画で映す。動画のない曲では、サムネイルのままで、選択は覚えておく。
    func testTheVideoChoiceCarriesOverToTheNextSongsThatHaveAVideo() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        engine.isActive = { true }
        let withVideo = try entry(store, "曲1"), withoutVideo = try entry(store, "曲4")
        provider.videos["曲1"] = try XCTUnwrap(provider.file)
        let scope = try parentId(store)
        await engine.play(entryId: withVideo.id, scope: scope)
        try await waitFor { engine.videoAvailable }
        engine.setVideoMode(true)
        XCTAssertTrue(engine.videoMode)
        XCTAssertTrue(engine.prefersVideo)
        // 動画のない曲：サムネイルのまま。選択は残る
        await engine.play(entryId: withoutVideo.id, scope: scope)
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertFalse(engine.videoMode)
        XCTAssertFalse(engine.videoAvailable)
        XCTAssertTrue(engine.prefersVideo)
        // 動画のある曲へ戻ると、続けて動画で映す
        await engine.play(entryId: withVideo.id, scope: scope)
        try await waitFor { engine.videoMode }
        XCTAssertTrue(backend.isPlaying)
        // サムネイルを選ぶと、選択は解除される
        engine.setVideoMode(false)
        XCTAssertFalse(engine.prefersVideo)
        await engine.play(entryId: withoutVideo.id, scope: scope)
        await engine.play(entryId: withVideo.id, scope: scope)
        try await waitFor { engine.videoAvailable }
        XCTAssertFalse(engine.videoMode, "サムネイルを選んだあとは、動画へ切り替えない")
    }

    /// 曲の所在は、ホームの最上位のリストから、再生中の曲があるリストまで（共通JSの規則）。
    func testTheLocationRunsFromATopLevelListToTheListOfTheCurrentSong() async throws {
        let provider = FakeProvider()
        let (store, engine, _) = try await prepareWithProvider(provider)
        let online = try entry(store, "曲1")
        await engine.play(entryId: online.id, scope: try parentId(store))
        let path = await engine.location()
        let first = try XCTUnwrap(path.first), last = try XCTUnwrap(path.last)
        XCTAssertTrue(store.document?.rootPlaylistIds.contains(first.id) == true, "最初は最上位のリスト")
        XCTAssertEqual(last.id, engine.current?.playlistId, "最後は、再生中の曲があるリスト")
        XCTAssertTrue(path.allSatisfy { !$0.name.isEmpty })
    }

    /// 背面では動画へ切り替えず、前面へ戻ったときに切り替える。
    func testTheVideoChoiceIsAppliedOnlyWhileTheAppIsActive() async throws {
        let provider = FakeProvider()
        let (store, engine, _) = try await prepareWithProvider(provider)
        var active = true
        engine.isActive = { active }
        let withVideo = try entry(store, "曲1")
        provider.videos["曲1"] = try XCTUnwrap(provider.file)
        let scope = try parentId(store)
        await engine.play(entryId: withVideo.id, scope: scope)
        try await waitFor { engine.videoAvailable }
        engine.setVideoMode(true)
        active = false
        await engine.play(entryId: withVideo.id, scope: scope)
        try await waitFor { engine.videoAvailable }
        XCTAssertFalse(engine.videoMode, "背面では動画へ切り替えない")
        active = true
        engine.applyPreferredVideo()
        XCTAssertTrue(engine.videoMode, "前面へ戻ったら切り替える")
    }

    func testAnOnlineFailureSkipsToTheNextEntryButARateLimitStopsEverything() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        let scope = try parentId(store)
        provider.error = DownloadError.message("配信先の応答を確認できません。")
        await engine.play(entryId: try entry(store, "曲1").id, scope: scope)
        try await waitFor { engine.current?.title == "ローカルA" } // 取得できない曲は飛ばして、次（保存済みのローカル曲）へ
        XCTAssertNotNil(engine.message)
        XCTAssertTrue(backend.isPlaying)
        // 続けても同じ結果になる失敗（混雑・リスク制御・ログイン要）は、次へ進まず止めて知らせる
        provider.error = BilibiliError.failed("Bilibiliから情報を取得できません（HTTP 412）。", stopBatch: true)
        engine.message = nil
        await engine.play(entryId: try entry(store, "曲4").id, scope: scope)
        try await waitFor { engine.current == nil }
        XCTAssertTrue(engine.message?.contains("412") ?? false, engine.message ?? "")
        XCTAssertTrue(backend.stopped)
    }

    func testARefusedOrOfflineFetchStopsInsteadOfTryingTheNextEntries() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        let scope = try parentId(store)
        provider.error = DownloadError.refused("配信先から取得できません（HTTP 403）。")
        await engine.play(entryId: try entry(store, "曲1").id, scope: scope)
        try await waitFor { engine.current == nil }
        XCTAssertEqual(provider.requested, ["曲1"], "次の曲を続けて要求しない")
        XCTAssertTrue(backend.stopped)
        provider.error = URLError(.notConnectedToInternet)
        engine.message = nil
        await engine.play(entryId: try entry(store, "曲4").id, scope: scope)
        try await waitFor { engine.current == nil }
        XCTAssertEqual(provider.requested, ["曲1", "曲4"])
        XCTAssertNotNil(engine.message)
    }

    func testChoosingAnotherEntryWhileOneIsBeingFetchedDropsTheOldResult() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        let scope = try parentId(store)
        provider.delayed = ["曲1"]
        let slow = Task { await engine.play(entryId: try! entry(store, "曲1").id, scope: scope) }
        try await waitFor { provider.requested.contains("曲1") }
        await engine.play(entryId: try entry(store, "ローカルB").id, scope: scope)
        await slow.value
        XCTAssertEqual(engine.current?.title, "ローカルB", "あとから選んだ曲が優先される")
        XCTAssertTrue(backend.isPlaying)
    }

    func testAMoveWithNowhereToGoKeepsLoadingTheSongBeingFetched() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        let song = try entry(store, "曲1"), scope = try parentId(store)
        provider.delayed = ["曲1"]
        for direction in ["次へ", "前へ", "キューにない曲"] {
            let slow = Task { await engine.play(entryId: song.id, scope: scope, entryIds: [song.id]) }
            try await waitFor { engine.isPreparing }
            switch direction {
            case "次へ": await engine.goNext()
            case "前へ": await engine.goPrevious()
            default: await engine.playQueued(try entry(store, "ローカルB").id)
            }
            await slow.value
            XCTAssertFalse(engine.isPreparing, direction)
            XCTAssertFalse(engine.endedAtTail, direction)
            XCTAssertEqual(engine.current?.entryId, song.id, direction)
            XCTAssertTrue(backend.isPlaying, "\(direction)：移る先がなくても、取得中だった曲の再生は始まる")
            engine.stop()
        }
    }

    /// 本物のAVPlayerで、実際のファイルを読み込めること（CIのシミュレーターには音声の出力装置がないため、時間の進み方は確認しない）。
    func testTheRealPlayerLoadsALocalAudioFile() async throws {
        let (store, _, _) = try await prepare()
        let a = try entry(store, "ローカルA")
        let url = store.mediaDirectory.appendingPathComponent(try XCTUnwrap(a.fileName))
        let backend = AVPlayerBackend()
        backend.load(url: url)
        try await waitFor { backend.duration > 0.5 }
        XCTAssertEqual(backend.duration, 1.0, accuracy: 0.2)
        backend.stop()
    }
    // MARK: 前回の続きから再生（v0.7.3 F2）

    private func resumeStore() -> ResumeStore {
        ResumeStore(defaults: UserDefaults(suiteName: "favecus-resume-test-\(UUID().uuidString)")!)
    }

    func testPlayingSavesWhereYouLeftOffAndARestartShowsItPausedWithoutPlaying() async throws {
        let (store, engine, backend) = try await prepare()
        let saved = resumeStore()
        engine.resumeStore = saved
        let a = try entry(store, "ローカルA")
        let scope = try parentId(store)
        await engine.play(entryId: a.id, scope: scope)
        backend.duration = 200 // 終わりの5秒以内では、頭から再生するため、長い曲にする
        backend.position = 7
        backend.onTick?()
        engine.pause()
        XCTAssertEqual(saved.get()?.entryId, a.id)
        XCTAssertEqual(saved.get()?.position, 7)
        // 再起動：新しいエンジンで、前回の曲を表示するだけ（鳴らさない・読み込まない）
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let backend2 = FakeBackend()
        let restarted = PlaybackEngine(core: core, store: store, backend: backend2)
        restarted.resumeStore = saved
        restarted.restoreLast()
        XCTAssertEqual(restarted.current?.title, "ローカルA")
        XCTAssertFalse(restarted.isPlaying)
        XCTAssertTrue(restarted.restoredPending)
        XCTAssertEqual(restarted.position, 7)
        XCTAssertTrue(backend2.loaded.isEmpty)
        XCTAssertFalse(backend2.isPlaying)
    }

    func testPressingPlayAfterARestoreStartsFromTheSavedPosition() async throws {
        let (store, engine, backend) = try await prepare()
        let saved = resumeStore()
        let a = try entry(store, "ローカルA")
        saved.observe(ResumeRecord(entryId: a.id, playlistId: try parentId(store), scope: try parentId(store), position: 42, duration: 200), paused: true)
        saved.flush()
        engine.resumeStore = saved
        engine.restoreLast()
        XCTAssertTrue(engine.restoredPending)
        engine.resume()
        try await waitFor { backend.isPlaying }
        XCTAssertEqual(backend.loaded.last?.lastPathComponent, a.fileName)
        XCTAssertEqual(backend.position, 42)
        XCTAssertFalse(engine.restoredPending)
    }

    func testNextAfterARestorePlaysTheFollowingSongNotTheRestoredOne() async throws {
        let (store, engine, backend) = try await prepare()
        let saved = resumeStore()
        let a = try entry(store, "ローカルA")
        saved.observe(ResumeRecord(entryId: a.id, playlistId: try parentId(store), scope: try parentId(store), position: 30, duration: 200), paused: true)
        saved.flush()
        engine.resumeStore = saved
        engine.restoreLast()
        await engine.goNext()
        XCTAssertNotNil(engine.current)
        XCTAssertNotEqual(engine.current?.entryId, a.id)
        XCTAssertFalse(engine.restoredPending)
        XCTAssertTrue(backend.isPlaying)
    }

    func testNextAfterARestoreWithNothingAheadKeepsTheSongReadyToPlay() async throws {
        let (store, engine, backend) = try await prepare()
        let saved = resumeStore()
        let a = try entry(store, "ローカルA"), scope = try parentId(store)
        saved.observe(ResumeRecord(entryId: a.id, playlistId: scope, scope: scope, position: 42, duration: 200), paused: true)
        saved.flush()
        engine.resumeStore = saved
        engine.restoreLast()
        await engine.prepareRestoredQueue()
        await engine.clearQueue()
        await engine.goNext()
        XCTAssertEqual(engine.current?.entryId, a.id)
        XCTAssertTrue(engine.restoredPending, "次の曲がなければ、表示だけの状態のまま")
        XCTAssertEqual(engine.position, 42)
        engine.resume()
        try await waitFor { backend.isPlaying }
        XCTAssertEqual(backend.loaded.last?.lastPathComponent, a.fileName)
        XCTAssertEqual(backend.position, 42)
    }

    func testAFailedChoiceWhileTheRestoredSongIsFetchedKeepsItsPosition() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        let saved = resumeStore()
        let song = try entry(store, "曲1"), scope = try parentId(store)
        saved.observe(ResumeRecord(entryId: song.id, playlistId: scope, scope: scope, position: 42, duration: 200), paused: true)
        saved.flush()
        engine.resumeStore = saved
        engine.restoreLast()
        provider.delayed = ["曲1"]
        engine.resume()
        try await waitFor { engine.isPreparing }
        await engine.play(entryId: nil, scope: scope, entryIds: [], fromStart: true) // 条件に合う曲がない
        try await waitFor { backend.isPlaying }
        XCTAssertEqual(engine.current?.entryId, song.id)
        XCTAssertFalse(engine.isPreparing)
        XCTAssertEqual(backend.position, 42, "取得中だった曲は、続きの位置から始まる")
    }

    func testASongAddedFromOutsideThePlayingRangeIsPlayedNext() async throws {
        let (store, engine, backend) = try await prepare()
        let a = try entry(store, "ローカルA"), b = try entry(store, "ローカルB"), scope = try parentId(store)
        await engine.play(entryId: a.id, scope: scope, entryIds: [a.id])
        let added = await engine.enqueue(b, listId: scope, where: "next")
        XCTAssertTrue(added)
        await engine.goNext()
        XCTAssertEqual(engine.current?.entryId, b.id)
        XCTAssertTrue(backend.isPlaying)
        XCTAssertFalse(engine.endedAtTail, "範囲の外の曲でも、最後まで再生した扱いにしない")
    }

    func testNothingIsRestoredWhenTheSavedSongIsGone() async throws {
        let (store, engine, _) = try await prepare()
        let saved = resumeStore()
        saved.observe(ResumeRecord(entryId: "no-such-entry", playlistId: try parentId(store), scope: "*", position: 30, duration: 200), paused: true)
        saved.flush()
        engine.resumeStore = saved
        engine.restoreLast()
        XCTAssertNil(engine.current)
        XCTAssertFalse(engine.restoredPending)
    }
    // MARK: 自動リスト（v0.7.3 F3）

    func testAutoListsAreChosenByTheSharedRule() async throws {
        let (store, engine, _) = try await prepare()
        let picked = await engine.autoLists()
        let lists = try XCTUnwrap(picked)
        let total = Set((store.document?.playlists ?? []).flatMap { $0.entries }.map { $0.id }).count
        XCTAssertTrue(lists.frequent.isEmpty, "再生回数が0なら、よく聴く曲は空")
        XCTAssertEqual(lists.unplayed.count, min(total, 200))
        XCTAssertEqual(lists.recent.count, min(total, 50))
    }

    func testPlayingAnAutoListFollowsTheListOrderAndKeepsItWhileMoving() async throws {
        let (store, engine, backend) = try await prepare()
        let a = try entry(store, "ローカルA"), b = try entry(store, "ローカルB")
        await engine.play(entryId: b.id, scope: "auto:recent", entryIds: [b.id, a.id])
        XCTAssertEqual(engine.current?.title, "ローカルB")
        XCTAssertTrue(backend.isPlaying)
        await engine.goNext()
        XCTAssertEqual(engine.current?.title, "ローカルA", "一覧の順（B→A）に進む")
    }

    // MARK: v0.7.6 回帰確認（復元中の操作・末尾停止の再開・resync・重み付きシャッフル）

    func testRestoredPendingAllowsPauseSeekAndEnqueueWithoutLosingPositionOrQueue() async throws {
        let (store, engine, backend) = try await prepare()
        let saved = resumeStore()
        let a = try entry(store, "ローカルA"), b = try entry(store, "ローカルB")
        let scope = try parentId(store)
        saved.observe(ResumeRecord(entryId: a.id, playlistId: scope, scope: scope, position: 30, duration: 200), paused: true)
        saved.flush()
        engine.resumeStore = saved
        engine.restoreLast()

        engine.pause()
        XCTAssertEqual(engine.position, 30)
        XCTAssertEqual(engine.duration, 200)
        engine.seek(to: 55)
        XCTAssertEqual(engine.position, 55, "復元中もシーク位置を保持する")
        XCTAssertEqual(engine.duration, 200)
        XCTAssertTrue(engine.restoredPending)

        let added = await engine.enqueue(b, listId: scope, where: "next")
        XCTAssertTrue(added, "復元中も次に再生へ追加できる")
        XCTAssertEqual(engine.upcoming.map(\.id), [b.id])

        engine.resume()
        try await waitFor { backend.isPlaying }
        XCTAssertEqual(backend.position, 55)
        XCTAssertEqual(engine.upcoming.map(\.id), [b.id], "追加したキューが再生開始後も維持される")
    }

    func testResumingAfterEndedAtTailSeeksToStartAndResyncUpdatesUpcoming() async throws {
        let (store, engine, backend) = try await prepare()
        let scope = try parentId(store)
        let a = try entry(store, "ローカルA"), b = try entry(store, "ローカルB")
        await engine.play(entryId: a.id, scope: scope)
        try await waitFor { engine.upcoming.map(\.id) == [b.id] }

        // リピートなしで最後まで再生停止 → 再開時は先頭へ戻る
        await engine.goNext()
        XCTAssertEqual(engine.current?.entryId, b.id)
        backend.position = 10
        backend.simulateEnd()
        try await waitFor { !engine.isPlaying }
        engine.resume()
        XCTAssertTrue(backend.isPlaying)
        XCTAssertEqual(backend.position, 0)
        XCTAssertEqual(engine.position, 0)

        // 再生中のライブラリ変更（b を削除）で resync が走り upcoming が追従する
        await engine.play(entryId: a.id, scope: scope)
        try await waitFor { !engine.upcoming.isEmpty }
        let childId = try XCTUnwrap(store.document?.children(of: scope).first?.id)
        store.perform(["type": "remove", "playlistId": childId, "entryId": b.id])
        await store.waitUntilIdle()
        try await waitFor { engine.upcoming.isEmpty }
    }

    func testEnablingShuffleAppliesPlayCountAndFavoriteWeights() async throws {
        let provider = FakeProvider()
        let (store, engine, _) = try await prepareWithProvider(provider)
        let scope = try parentId(store)
        let a = try entry(store, "ローカルA"), b = try entry(store, "ローカルB"), q1 = try entry(store, "曲1"), q4 = try entry(store, "曲4")
        let countDir = directory.appendingPathComponent("counts-test", isDirectory: true)
        let counts = PlayCountStore(core: try SharedCore(bundle: Bundle(for: SharedCore.self)), directory: countDir, defaults: UserDefaults(suiteName: "favecus-counts-\(UUID().uuidString)")!)
        engine.counts = counts
        // 高回数でも候補から外れない。抽選結果の固定はせず、渡した記録と候補を検証する。
        let aKey = "local:" + (a.fileName ?? "")
        let q4SyncKey = "bili:BV1q4test000:p1"
        provider.syncKeyByEntryId[q4.id] = q4SyncKey
        let syncRows: [[String: Any]] = [
            ["device": "test-dev", "epoch": 0, "month": "2026-11", "key": aKey, "n": 10000],
            ["device": "test-dev", "epoch": 0, "month": "2026-11", "key": q4SyncKey, "n": 10000]
        ]
        let syncJSON = String(decoding: try JSONSerialization.data(withJSONObject: ["rows": syncRows, "cursor": 0]), as: UTF8.self)
        await counts.syncApply(syncJSON)
        let aCount = await counts.count(for: aKey)
        let q4Count = await counts.count(for: q4SyncKey)
        XCTAssertEqual(aCount, 10000)
        XCTAssertEqual(q4Count, 10000)
        XCTAssertTrue(engine.favorites.set("local:" + (b.fileName ?? ""), true))

        await engine.play(entryId: q1.id, scope: scope)
        XCTAssertFalse(engine.shuffle)
        try await waitFor { engine.upcoming.count == 3 }
        XCTAssertEqual(engine.upcoming.first?.id, a.id, "シャッフル前は再生順どおり ローカルA が次")
        engine.setShuffle(true)
        let request = try XCTUnwrap(engine.syncRequest())
        let data = try XCTUnwrap(request["shuffleData"] as? [String: Any])
        XCTAssertEqual(data["ledger"] as? String, counts.shuffleLedger)
        XCTAssertTrue((data["favorites"] as? [String])?.contains("local:" + (b.fileName ?? "")) == true)
        await engine.resync()
        XCTAssertEqual(Set(engine.upcoming.map(\.id)), Set([a.id, b.id, q4.id]))
        XCTAssertNil(engine.syncRequest(omitUnchangedShuffle: true)?["shuffleData"], "未変更の同期・移動では shuffleData を再送しない")
        XCTAssertTrue(engine.favorites.set("local:" + (a.fileName ?? ""), true))
        XCTAssertNotNil(engine.syncRequest(omitUnchangedShuffle: true)?["shuffleData"] as? [String: Any], "お気に入り変更後は再送する")
        counts.setWeighted(false)
        XCTAssertTrue(engine.syncRequest()?["shuffleData"] is NSNull)
        XCTAssertTrue(engine.syncRequest(omitUnchangedShuffle: true)?["shuffleData"] is NSNull)
    }

    func testLockScreenPublishesPlaylistSubtitleAndTogglesFavorite() async throws {
        @MainActor
        final class FakeSystemAudio: SystemAudioHooks {
            var lastTitle: String?
            var lastSubtitle: String?
            var lastFavorite: Bool?
            func activate() {}
            func update(title: String?, subtitle: String?, position: Double, duration: Double, playing: Bool, artwork: UIImage?, rate: Double, favorite: Bool?) {
                lastTitle = title
                lastSubtitle = subtitle
                lastFavorite = favorite
            }
            func clear() { lastTitle = nil; lastSubtitle = nil; lastFavorite = nil }
        }

        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let (storeReady, _, _) = try await prepare()
        let system = FakeSystemAudio()
        let backend = FakeBackend()
        let favorites = FavoritesStore(directory: directory.appendingPathComponent("fav-lock-test", isDirectory: true), core: core)
        let engine = PlaybackEngine(core: core, store: storeReady, backend: backend, favorites: favorites, makeSystem: { _ in system })
        let scope = try parentId(storeReady)
        let a = try entry(storeReady, "ローカルA")
        let expectedPlaylist = try XCTUnwrap(storeReady.document?.playlists.first { $0.entries.contains(where: { $0.id == a.id }) }?.name)

        await engine.play(entryId: a.id, scope: scope)
        try await waitFor { system.lastTitle == "ローカルA" && system.lastFavorite == false }
        XCTAssertEqual(system.lastSubtitle, expectedPlaylist, "ロック画面2行目にプレイリスト名が出る")

        engine.toggleFavorite()
        try await waitFor { system.lastFavorite == true }
        XCTAssertTrue(engine.isFavorite(key: "local:" + (a.fileName ?? "")))

        engine.toggleFavorite()
        try await waitFor { system.lastFavorite == false }
        XCTAssertFalse(engine.isFavorite(key: "local:" + (a.fileName ?? "")))
    }

    /// 再生中の曲のサムネイルをPCから受け取る・外すと、曲が変わるのを待たずに、ロック画面の画像も替わる。
    func testLockScreenFollowsAThumbnailThatChangesWhilePlaying() async throws {
        @MainActor
        final class FakeSystemAudio: SystemAudioHooks {
            var artwork: UIImage?
            func activate() {}
            func update(title: String?, subtitle: String?, position: Double, duration: Double, playing: Bool, artwork: UIImage?, rate: Double, favorite: Bool?) { self.artwork = artwork }
            func clear() { artwork = nil }
        }
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let (storeReady, _, _) = try await prepare()
        let system = FakeSystemAudio()
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 2, height: 2))
        let first = renderer.image { _ in }, second = renderer.image { _ in }
        let favorites = FavoritesStore(directory: directory.appendingPathComponent("fav-artwork-test", isDirectory: true), core: core)
        let engine = PlaybackEngine(core: core, store: storeReady, backend: FakeBackend(), favorites: favorites, makeSystem: { _ in system })
        var image: UIImage? = first
        engine.artworkProvider = { _ in image }
        let a = try entry(storeReady, "ローカルA"), key = "local:" + (a.fileName ?? "")
        await engine.play(entryId: a.id, scope: try parentId(storeReady))
        try await waitFor { system.artwork === first }
        image = second
        engine.artworkChanged(["local:another.mp3"])
        engine.refresh()
        XCTAssertTrue(system.artwork === first, "ほかの曲の画像が変わっても、探し直さない")
        engine.artworkChanged(["local:another.mp3", key])
        XCTAssertTrue(system.artwork === second)
        image = nil
        engine.artworkChanged([key])
        XCTAssertNil(system.artwork, "外して画像がなくなったら、消す")
    }

    func testRemoveQueuedAndClearQueueUpdateUpcomingWithoutStoppingPlayback() async throws {
        let (store, engine, backend) = try await prepare()
        let scope = try parentId(store)
        let a = try entry(store, "ローカルA")
        await engine.play(entryId: a.id, scope: scope)
        await engine.refreshQueue()
        let before = engine.upcoming.map(\.id)
        XCTAssertGreaterThanOrEqual(before.count, 1, "後続曲がキューに入っている")

        await engine.removeQueued(at: 0)
        XCTAssertEqual(engine.upcoming.map(\.id), Array(before.dropFirst()), "指定した1曲だけキューから外れる")
        XCTAssertEqual(engine.current?.entryId, a.id, "再生中の曲は維持される")
        XCTAssertTrue(backend.isPlaying)

        await engine.clearQueue()
        XCTAssertTrue(engine.upcoming.isEmpty, "キュー全クリアで予定が空になる")
        XCTAssertEqual(engine.current?.entryId, a.id, "全クリアでも再生中の曲は止まらない")
    }

    func testQueueHistoryTracksPlayedSongsAndPlayQueuedHistoryJumpsBack() async throws {
        let (store, engine, _) = try await prepare()
        let scope = try parentId(store)
        let a = try entry(store, "ローカルA")
        await engine.play(entryId: a.id, scope: scope)
        await engine.refreshQueue()
        XCTAssertTrue(engine.queueHistory.isEmpty, "再生開始直後は再生済み履歴が空")
        let nextId = try XCTUnwrap(engine.upcoming.first?.id)

        await engine.goNext()
        await engine.refreshQueue()
        XCTAssertEqual(engine.current?.entryId, nextId)
        XCTAssertEqual(engine.queueHistory.map(\.id), [a.id], "次の曲へ進むと直前の曲が再生済み履歴へ入る")

        await engine.playQueuedHistory(a.id)
        await engine.refreshQueue()
        XCTAssertEqual(engine.current?.entryId, a.id, "再生済み履歴の曲を選ぶとその曲へさかのぼって再生できる")
        XCTAssertEqual(engine.upcoming.first?.id, nextId, "さかのぼったあとの後続キューも復元される")
    }

    func testPlaylistEntryFilterMatchesKanaFullwidthAndMultipleTokens() {
        let items = [
            EntryItem(id: "1", title: "君色シグナル", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1RK4y1a7Po/", videoId: "BV1RK4y1a7Po", part: 1, duration: 286, addedAt: nil),
            EntryItem(id: "2", title: "Ｆｕｔｕｒｅ　Ｓｏｎｇ", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1xx411c7mD/?p=2", videoId: "BV1xx411c7mD", part: 2, duration: 200, addedAt: nil),
            EntryItem(id: "3", title: "ローカル曲", type: "local", fileName: "demo-track.m4a", url: nil, videoId: nil, part: nil, duration: 120, addedAt: nil)
        ]
        XCTAssertEqual(PlaylistEntryFilter.filter(items, query: "  ").count, 3)
        XCTAssertEqual(PlaylistEntryFilter.filter(items, query: "しぐなる").map(\.id), ["1"], "ひらがな・カタカナ同一視")
        XCTAssertEqual(PlaylistEntryFilter.filter(items, query: "future p2").map(\.id), ["2"], "全角半角・大小・パート番号のAND検索")
        XCTAssertEqual(PlaylistEntryFilter.filter(items, query: "BV1RK4y1a7Po").map(\.id), ["1"], "動画ID一致")
        XCTAssertEqual(PlaylistEntryFilter.filter(items, query: "demo-track").map(\.id), ["3"], "ローカルファイル名一致")
    }

    func testPlaybackShortcutLogicResolvesPlaylistsAndNestedFirstPlayableEntry() {
        let e1 = EntryItem(id: "e1", title: "再生不可", type: "local", fileName: "missing.m4a", url: nil, videoId: nil, part: nil, duration: nil, addedAt: nil)
        let e2 = EntryItem(id: "e2", title: "子リストの曲", type: "local", fileName: "ok.m4a", url: nil, videoId: nil, part: nil, duration: nil, addedAt: nil)
        let parent = PlaylistItem(id: "p-root", name: "アニソン", childIds: ["p-child"], entries: [e1], includeInAll: true)
        let child = PlaylistItem(id: "p-child", name: "OP集", childIds: ["p-root"], entries: [e2], includeInAll: true)
        let doc = LibraryDocument(rootPlaylistIds: ["p-root"], playlists: [parent, child], activePlaylistId: "p-root")

        let entities = PlaybackShortcutLogic.playlists(from: doc)
        XCTAssertEqual(entities.map(\.name), ["アニソン", "OP集"])
        let found = PlaybackShortcutLogic.firstPlayableEntryId(in: "p-root", document: doc) { $0.fileName == "ok.m4a" }
        XCTAssertEqual(found, "e2", "親に再生可能曲がなくても子リストから安全に見つける（循環でも無限再帰しない）")
        let none = PlaybackShortcutLogic.firstPlayableEntryId(in: "p-root", document: doc) { _ in false }
        XCTAssertNil(none)
    }

    func testShuffleAndRepeatPersistAcrossEngineRestartsAndSyncCallbackUpdatesEngine() async throws {
        let suiteName = "favecus-shuffle-persist-\(UUID().uuidString)"
        let customDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { customDefaults.removePersistentDomain(forName: suiteName) }

        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let (store, _, _) = try await prepare()
        let counts = PlayCountStore(core: core, directory: directory.appendingPathComponent("counts-shuffle", isDirectory: true), defaults: customDefaults)
        let engine1 = PlaybackEngine(core: core, store: store, backend: FakeBackend(), defaults: customDefaults)
        engine1.counts = counts
        counts.onShuffleSynced = { [weak engine1] on in engine1?.applySyncedShuffle(on) }

        engine1.setShuffle(true)
        engine1.repeatMode = .all
        XCTAssertTrue(counts.shuffleEnabled)

        // 再起動相当の新しいエンジンがシャッフルとリピート状態を復元する
        let engine2 = PlaybackEngine(core: core, store: store, backend: FakeBackend(), defaults: customDefaults)
        XCTAssertTrue(engine2.shuffle, "再起動後もシャッフル状態が復元される")
        XCTAssertEqual(engine2.repeatMode, .all, "再起動後もリピート状態が復元される")

        // 他端末から同期受信した OFF がエンジンへ反映される
        engine2.applySyncedShuffle(false)
        XCTAssertFalse(engine2.shuffle)
        XCTAssertFalse(customDefaults.bool(forKey: PlaybackEngine.shuffleDefaultsKey))
    }

    func testSleepTimerResetsFadeVolumeWhenRestartedMidFade() {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var lastFade: Double = 1.0
        let timer = SleepTimer(now: { now })
        timer.onFade = { lastFade = $0 }
        XCTAssertTrue(timer.start(minutes: 15))
        now = now.addingTimeInterval(15 * 60 - 4) // 残り4秒（フェード中）
        timer.tick()
        XCTAssertLessThan(lastFade, 0.7)
        // フェード中に別の時間へ再設定すると音量が 1.0 へ戻る（P1-17）
        XCTAssertTrue(timer.start(minutes: 30))
        XCTAssertEqual(lastFade, 1.0, accuracy: 0.001)
        timer.cancel()
    }

    // MARK: PiP 終了時の継続再生・曲切替時の停止防止

    func testClosingPiPContinuesPlaybackAndRecoversFromDelayedSystemPause() async throws {
        @MainActor
        final class CountingSystemAudio: SystemAudioHooks {
            var activateCount = 0
            func activate() { activateCount += 1 }
            func update(title: String?, subtitle: String?, position: Double, duration: Double, playing: Bool, artwork: UIImage?, rate: Double, favorite: Bool?) {}
            func clear() {}
        }

        let (store, _, _) = try await prepare()
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let backend = FakeBackend()
        let system = CountingSystemAudio()
        let engine = PlaybackEngine(core: core, store: store, backend: backend, makeSystem: { _ in system })
        engine.pipContinueDelaysNanoseconds = [20_000_000, 40_000_000]
        let scope = try parentId(store)
        let a = try entry(store, "ローカルA")

        await engine.play(entryId: a.id, scope: scope)
        XCTAssertTrue(backend.isPlaying)
        let activatesBefore = system.activateCount

        // PiP の × を押したときに iOS が AVPlayer を pause しても、継続再生してセッションを再有効化する
        backend.pause()
        engine.continuePlaybackAfterPiPStop()
        XCTAssertTrue(backend.isPlaying, "PiP 終了直後に再生を継続する")
        XCTAssertTrue(engine.isPlaying)
        XCTAssertGreaterThan(system.activateCount, activatesBefore)

        // AVKit から遅延して再度 pause が届いても、保護タスクが復帰させる
        backend.pause()
        try await waitFor { backend.isPlaying }
        XCTAssertTrue(engine.isPlaying)

        // 利用者の明示的な一時停止は絶対に上書きしない
        engine.pause()
        XCTAssertFalse(engine.canContinueAfterPiPStop)
        engine.continuePlaybackAfterPiPStop()
        try await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertFalse(backend.isPlaying, "明示的な一時停止中は PiP 終了でも勝手に再開しない")

        // アプリ側で止めたあと、PiP の ▶ で再開してから閉じた場合は、再生を続ける
        engine.isPictureInPictureActive = true
        backend.play()
        engine.refresh()
        XCTAssertTrue(engine.canContinueAfterPiPStop)
        backend.pause()
        engine.continuePlaybackAfterPiPStop()
        XCTAssertTrue(backend.isPlaying)
    }

    func testVideoLayerPiPStopDetachesLayerInBackgroundAndRespectsPriorPause() async throws {
        let (store, _, _) = try await prepare()
        let a = try entry(store, "ローカルA")
        let url = store.mediaDirectory.appendingPathComponent(try XCTUnwrap(a.fileName))
        let player = AVPlayer(url: url)
        let view = VideoSurface.LayerView()
        var currentNow = Date(timeIntervalSince1970: 1_700_000_000)
        view.now = { currentNow }
        view.isInBackground = true
        var allowContinue = true
        var continuationCount = 0
        view.onShouldContinueAfterPiP = { allowContinue }
        view.onPiPStopContinuation = { continuationCount += 1 }
        view.updatePlayer(player)

        // 再生中に PiP を閉じる（willStop → AVKit による pause → didStop）
        player.play()
        view.handleWillStopPictureInPicture()
        player.pause()
        view.handleDidStopPictureInPicture()
        XCTAssertNil(view.playerLayer.player, "背面で PiP を閉じたときは映像レイヤーを外してから継続する")
        XCTAssertEqual(continuationCount, 1, "再生中に PiP を閉じたら継続再生コールバックを呼ぶ")

        // PiP 内で事前に一時停止してから 2 秒後に閉じた場合は再開しない
        try await Task.sleep(nanoseconds: 50_000_000)
        currentNow = currentNow.addingTimeInterval(2.0)
        view.handleWillStopPictureInPicture()
        view.handleDidStopPictureInPicture()
        XCTAssertEqual(continuationCount, 1, "事前に一時停止していた PiP を閉じても再開しない")

        // アプリ側で明示的に一時停止中の場合は直後でも再開しない
        allowContinue = false
        player.play()
        view.handleWillStopPictureInPicture()
        player.pause()
        view.handleDidStopPictureInPicture()
        XCTAssertEqual(continuationCount, 1, "明示的な一時停止中は再開しない")

        // 長く再生したあと、willStop より先に AVKit の pause が届いても、再生中だったと判定する
        allowContinue = true
        player.play()
        try await Task.sleep(nanoseconds: 50_000_000)
        currentNow = currentNow.addingTimeInterval(60)
        player.pause()
        try await Task.sleep(nanoseconds: 50_000_000)
        view.handleWillStopPictureInPicture()
        view.handleDidStopPictureInPicture()
        XCTAssertEqual(continuationCount, 2, "pause が willStop より先でも継続再生する")

        player.replaceCurrentItem(with: nil)
    }

    func testPlayInParentStartsFromTheChildAndCoversTheWholeParent() async throws {
        let (store, engine, _) = try await prepare()
        let parent = try parentId(store)
        let song = try entry(store, "ローカルB")
        let child = try XCTUnwrap(store.document?.playlists.first { $0.id != parent && $0.entries.contains { $0.id == song.id } }?.id)
        XCTAssertGreaterThan(engine.entriesInScope(parent).count, engine.entriesInScope(child).count)

        await engine.playInParent(parent, from: child)
        let first = engine.entriesInScope(child).first { engine.canPlay($0) }
        XCTAssertEqual(engine.current?.entryId, first?.id, "子のリストの最初の曲から始める")
        XCTAssertEqual(engine.scope, parent, "再生範囲は親のリスト全体")

        let sibling = try entry(store, "ローカルA")
        await engine.playInParent(parent, from: child, entryId: sibling.id)
        XCTAssertEqual(engine.current?.entryId, sibling.id, "選んだ曲から始める")
        XCTAssertEqual(engine.scope, parent)

        // 親の絞り込みから外れる曲だけの子から始めると、親の絞り込みに合う曲を再生する
        let key = try "local:" + XCTUnwrap(sibling.fileName)
        let old = engine.isFavorite(key: key), oldView = engine.listViews.view(for: parent)
        let songKey = try "local:" + XCTUnwrap(song.fileName), oldSong = engine.isFavorite(key: songKey)
        _ = engine.favorites.set(key, true)
        _ = engine.favorites.set(songKey, false)
        var view = EntryViewSetting()
        view.favorite = "on"
        engine.listViews.set(view, for: parent)
        defer {
            engine.listViews.set(oldView ?? EntryViewSetting(), for: parent)
            _ = engine.favorites.set(key, old)
            _ = engine.favorites.set(songKey, oldSong)
        }
        await engine.playInParent(parent, from: child)
        XCTAssertEqual(engine.current?.entryId, sibling.id, "絞り込みの対象外の曲からは始めない")
        engine.listViews.set(EntryViewSetting(), for: parent)

        await engine.playInParent(parent, from: child, shuffled: true)
        XCTAssertEqual(engine.scope, parent)
        XCTAssertNotNil(engine.current)
    }

    func testVideoModeTrackSwitchLoadsVideoDirectlyWithoutDoubleLoadOrStop() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        engine.isActive = { true }
        engine.pipContinueDelaysNanoseconds = [15_000_000, 30_000_000]
        let audioURL = try XCTUnwrap(provider.file)
        let videoURL = directory.appendingPathComponent("saved-video-distinct.mp4")
        try FileManager.default.copyItem(at: audioURL, to: videoURL)

        let q1 = try entry(store, "曲1"), q4 = try entry(store, "曲4"), localA = try entry(store, "ローカルA")
        provider.videos["曲1"] = videoURL
        provider.videos["曲4"] = videoURL
        let scope = try parentId(store)

        await engine.play(entryId: q1.id, scope: scope)
        XCTAssertTrue(engine.videoAvailable)
        engine.setVideoMode(true)
        XCTAssertTrue(engine.videoMode)
        XCTAssertTrue(engine.prefersVideo)

        // 動画モードのまま別の動画あり曲へ切り替える：音声→動画の二重ロードをせず 1 回で動画を読む
        let loadsBefore = backend.loaded.count
        await engine.play(entryId: q4.id, scope: scope)
        XCTAssertEqual(backend.loaded.count, loadsBefore + 1, "音声から動画への二重ロードを起こさない")
        XCTAssertEqual(backend.loaded.last, videoURL)
        XCTAssertTrue(engine.videoMode)
        XCTAssertTrue(engine.videoAvailable)
        XCTAssertTrue(backend.isPlaying)

        // 動画あり曲から動画なし曲へ切り替えた直後に遅延 pause が届いても継続再生を守る
        await engine.play(entryId: localA.id, scope: scope)
        XCTAssertFalse(engine.videoMode)
        XCTAssertTrue(backend.isPlaying)
        backend.pause()
        try await waitFor { backend.isPlaying }
        XCTAssertEqual(engine.current?.entryId, localA.id)
    }

    func testSwitchingTrackMidPlaylistWithResyncAndShuffleChangeDoesNotAbortPlayback() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        let scope = try parentId(store)
        let localA = try entry(store, "ローカルA"), q1 = try entry(store, "曲1")

        engine.setShuffle(true)
        await engine.play(entryId: localA.id, scope: scope)
        XCTAssertTrue(engine.shuffle)
        XCTAssertTrue(backend.isPlaying)

        // 曲1 の取得中に旧曲（ローカルA）削除による resync が割り込んでも、新曲の再生開始を止めない
        provider.delayed = ["曲1"]
        let switching = Task { await engine.play(entryId: q1.id, scope: scope, setShuffle: false) }
        try await waitFor { provider.requested.contains("曲1") }
        store.perform(["type": "remove", "playlistId": scope, "entryId": localA.id])
        await store.waitUntilIdle()
        await engine.resync()
        await switching.value

        XCTAssertEqual(engine.current?.entryId, q1.id)
        XCTAssertFalse(engine.shuffle, "setShuffle: false が競合せず反映される")
        XCTAssertTrue(backend.isPlaying, "曲切替中の resync で新曲の再生が止まらない")
        XCTAssertTrue(engine.isPlaying)
    }

    func testTappingSongInFilteredPlaylistAfterFilterShiftStillStartsPlayback() async throws {
        let (store, engine, backend) = try await prepare()
        let scope = try parentId(store)
        let b = try entry(store, "ローカルB")
        let key = "local:" + (try XCTUnwrap(b.fileName))
        let oldFav = engine.isFavorite(key: key)
        let oldView = engine.listViews.view(for: scope)
        _ = engine.favorites.set(key, false)
        var view = EntryViewSetting()
        view.favorite = "on"
        engine.listViews.set(view, for: scope)
        defer {
            engine.listViews.set(oldView ?? EntryViewSetting(), for: scope)
            _ = engine.favorites.set(key, oldFav)
        }

        // お気に入り絞り込み中で、直前にお気に入りが外れた曲をタップしてもキュー投入に失敗しない
        await engine.play(entryId: b.id, scope: scope)
        XCTAssertNil(engine.message)
        XCTAssertEqual(engine.current?.entryId, b.id)
        XCTAssertTrue(backend.isPlaying)
    }

    func testRealAVPlayerBackendDefersSeekUntilReadyAndSetsBackgroundPolicy() async throws {
        let (store, _, _) = try await prepare()
        let a = try entry(store, "ローカルA")
        let url = store.mediaDirectory.appendingPathComponent(try XCTUnwrap(a.fileName))
        let backend = AVPlayerBackend()
        XCTAssertEqual(backend.videoPlayer?.audiovisualBackgroundPlaybackPolicy, .continuesIfPossible)
        backend.load(url: url)
        backend.seek(to: 0.4)
        backend.play()
        XCTAssertTrue(backend.isPlaying, "readyToPlay 待ちの保留シーク中も再生意図を保持する")
        XCTAssertEqual(backend.position, 0.4, accuracy: 0.05)
        try await waitFor { backend.duration > 0.5 }
        backend.stop()
        XCTAssertFalse(backend.isPlaying)
    }

    func testPlayQueuedStartsCleanlyFromRestoredPendingState() async throws {
        let (store, engine, backend) = try await prepare()
        let saved = resumeStore()
        let scope = try parentId(store)
        let a = try entry(store, "ローカルA"), b = try entry(store, "ローカルB")
        saved.observe(ResumeRecord(entryId: a.id, playlistId: scope, scope: scope, position: 25, duration: 200), paused: true)
        saved.flush()
        engine.resumeStore = saved
        engine.restoreLast()
        XCTAssertTrue(engine.restoredPending)

        let added = await engine.enqueue(b, listId: scope, where: "next")
        XCTAssertTrue(added)
        await engine.playQueued(b.id)
        XCTAssertEqual(engine.current?.entryId, b.id)
        XCTAssertFalse(engine.restoredPending)
        XCTAssertTrue(backend.isPlaying)
    }

    func testFailedOnlineLoadDuringPiPDoesNotResumeUnloadedSession() async throws {
        let provider = FakeProvider()
        let (store, engine, backend) = try await prepareWithProvider(provider)
        let scope = try parentId(store)
        let localA = try entry(store, "ローカルA")
        await engine.play(entryId: localA.id, scope: scope)
        XCTAssertTrue(engine.canContinueAfterPiPStop)

        // 次のオンライン曲が曲単位エラーで読み込み前に失敗した直後（次曲 advance の Task 開始前）、前曲の backend を誤再開しない
        provider.error = DownloadError.message("配信先の応答を確認できません。")
        engine.isPictureInPictureActive = true
        await engine.play(entryId: try entry(store, "曲1").id, scope: scope)
        XCTAssertNotNil(engine.current)
        XCTAssertFalse(engine.canContinueAfterPiPStop)
        engine.continuePlaybackAfterPiPStop()
        XCTAssertFalse(backend.isPlaying)
        engine.stop()
    }
}
