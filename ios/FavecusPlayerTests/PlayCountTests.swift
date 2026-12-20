import XCTest
@testable import FavecusPlayer

/// 再生回数の台帳（PlayCountStore）。数え方・合計・世代・重みの規則は共通JS（Nodeの共通テストで確認済み）。ここでは、Swiftの保存・同期の受け渡しを確認する。
/// 「実再生3秒で1回」の判定は、経過時間と位置の増分を照合するため、実時間が必要で、ここでは扱わない（Nodeのテスト）。
@MainActor
final class PlayCountTests: XCTestCase {
    private var directory: URL!
    private var defaults: UserDefaults!
    private let song = "bili:BV1aaaaaaaaa:p1", other = "bili:BV1bbbbbbbbb:p1", local = "local:0a0b0c0d-0000-4000-8000-000000000001.mp3"

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-count-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defaults = UserDefaults(suiteName: "favecus-count-test-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore() throws -> PlayCountStore {
        PlayCountStore(core: try SharedCore(bundle: Bundle(for: SharedCore.self)), directory: directory, defaults: defaults)
    }

    private func readState(_ store: PlayCountStore) async throws -> [String: Any] {
        let text = await store.syncRead()
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(text).utf8)) as? [String: Any])
    }

    func testCountsAndMedianWeightsSurviveARestart() async throws {
        let store = try makeStore()
        var weights = await store.weights(for: [song, other])
        let base = try XCTUnwrap(weights[song])
        await store.increment(key: song)
        await store.increment(key: song)
        await store.increment(key: other)
        weights = await store.weights(for: [song, other])
        XCTAssertEqual(weights[song] ?? 0, base * exp(-0.15), accuracy: 0.0001)
        XCTAssertEqual(weights[other] ?? 0, base * exp(0.15), accuracy: 0.0001)
        let count = await store.count(for: song)
        XCTAssertEqual(count, 2)
        let reopened = try makeStore()
        let again = await reopened.weights(for: [song, other])
        XCTAssertEqual(again[song], weights[song])
    }

    func testResetStartsANewEpochAndClearsTheCount() async throws {
        let store = try makeStore()
        await store.increment(key: song)
        await store.reset()
        let resetCount = await store.count(for: song)
        XCTAssertEqual(resetCount, 0)
        await store.increment(key: song)
        let count = await store.count(for: song)
        XCTAssertEqual(count, 1, "リセット後の再生は、また数える")
    }

    func testOnlyBilibiliRowsAreSyncedAndOnlyChangedRowsAfterTheFirstSync() async throws {
        let store = try makeStore()
        await store.increment(key: song)
        await store.increment(key: local) // ローカルの曲は、同期へ送らない
        var state = try await readState(store)
        var rows = try XCTUnwrap(state["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?["key"] as? String, song)
        XCTAssertEqual((state["prefs"] as? [String: Any])?["weighted"] as? Bool, true)
        await store.syncPushed()
        state = try await readState(store)
        rows = try XCTUnwrap(state["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.count, 0, "送ったあとは、変わった行だけ")
        await store.increment(key: song)
        state = try await readState(store)
        XCTAssertEqual((state["rows"] as? [[String: Any]])?.count, 1)
    }

    func testRemoteRowsEpochAndPreferenceAreApplied() async throws {
        let store = try makeStore()
        await store.increment(key: song)
        let remote: [String: Any] = ["rows": [["device": "pc1", "epoch": 0, "month": "2027-01", "key": song, "n": 4]], "cursor": 7, "epoch": 0,
                                     "prefs": ["weighted": false, "at": 1234.0]]
        await store.syncApply(String(decoding: try JSONSerialization.data(withJSONObject: remote), as: UTF8.self))
        let count = await store.count(for: song)
        XCTAssertEqual(count, 5, "他の端末の回数が加わる")
        XCTAssertFalse(store.weighted)
        XCTAssertEqual(store.weightedAt, 1234)
        let state = try await readState(store)
        XCTAssertEqual(state["cursor"] as? Int, 7)
        // 世代が進んだ通知は、前の世代の回数を合計から外す
        let reset: [String: Any] = ["rows": [], "cursor": 8, "epoch": 1, "prefs": NSNull()]
        await store.syncApply(String(decoding: try JSONSerialization.data(withJSONObject: reset), as: UTF8.self))
        let afterReset = await store.count(for: song)
        XCTAssertEqual(afterReset, 0)
    }

    func testAChangedPreferenceIsStampedWithATime() throws {
        let store = try makeStore()
        XCTAssertTrue(store.weighted, "既定はオン")
        let before = Date().timeIntervalSince1970 * 1000
        store.setWeighted(false)
        XCTAssertFalse(store.weighted)
        XCTAssertGreaterThanOrEqual(store.weightedAt, before - 1)
    }

    func testADamagedLedgerIsKeptAsideAndCountingStartsOver() async throws {
        try Data("{ broken".utf8).write(to: directory.appendingPathComponent("play-ledger.json"))
        let store = try makeStore()
        XCTAssertNotNil(store.notice)
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("play-ledger.damaged-") }, "元の記録は残す")
        await store.increment(key: song)
        let count = await store.count(for: song)
        XCTAssertEqual(count, 1)
    }

    func testPlayHistorySyncsAndRemoteClearKeepsLocalSongs() async throws {
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let hist = PlayHistoryStore(core: core, directory: directory)
        await hist.add(key: song)
        await hist.add(key: local)
        let readText = await hist.syncRead(deviceId: "ios-hist")
        let readObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(readText).utf8)) as? [String: Any])
        let rows = try XCTUnwrap(readObj["rows"] as? [[String: Any]])
        XCTAssertEqual(rows.map { $0["key"] as? String }, [song], "ローカル曲は送らない")
        await hist.syncPushed()
        // リモートの履歴と新しいクリア時刻を取り込む：クリア前の Bilibili 曲は消えるが、ローカル曲は残る
        let futureAt = Int64((Date().timeIntervalSince1970 * 1000).rounded()) + 10_000
        let incoming: [String: Any] = [
            "cursor": 12,
            "clearedAt": futureAt,
            "rows": [
                ["key": other, "at": futureAt + 5000]
            ]
        ]
        await hist.syncApply(String(decoding: try JSONSerialization.data(withJSONObject: incoming), as: UTF8.self))
        let keys = await hist.keys(limit: 10)
        XCTAssertEqual(keys, [other, local], "クリア以前だった song は消え、クリア後の other と端末内 local が残る")
        await hist.clearAndWait()
        let empty = await hist.keys(limit: 10)
        XCTAssertEqual(empty, [], "自分のクリア操作はすべて消す")
        hist.resetSync()
        let resetText = await hist.syncRead(deviceId: "ios-hist")
        let resetObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(try XCTUnwrap(resetText).utf8)) as? [String: Any])
        XCTAssertEqual(resetObj["cursor"] as? Int, 0)
    }

    func testABrokenPlayHistoryFileIsKeptAsideAndStartsEmpty() async throws {
        let historyURL = directory.appendingPathComponent("play-history.json")
        try Data([0xFF, 0xFE, 0x00, 0x80]).write(to: historyURL)
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let hist = PlayHistoryStore(core: core, directory: directory)
        let initial = await hist.keys(limit: 10)
        XCTAssertEqual(initial, [])
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("play-history.broken-") }, "壊れた履歴ファイルは別名へ退避する")
        await hist.add(key: song)
        let after = await hist.keys(limit: 10)
        XCTAssertEqual(after, [song])
    }

    func testObserveSupportsPlaybackRateAndDoesNotDropEndedWhenConcurrent() async throws {
        let store = try makeStore()
        await store.begin(key: song)
        await store.observe(position: 0, duration: 1.4, paused: false, playbackRate: 2)
        try await Task.sleep(nanoseconds: 1_300_000_000)
        async let periodic: Void = store.observe(position: 2.5, duration: 1.4, paused: false, ended: false, playbackRate: 2)
        async let ended: Void = store.observe(position: 2.5, duration: 1.4, paused: false, ended: true, playbackRate: 2)
        await periodic
        await ended
        let count = await store.count(for: song)
        XCTAssertEqual(count, 1, "2倍速での再生時間と同時終了呼び出しの両方で1回カウントされる")
    }

    func testAliasesAggregateCountsAndMigratePlayHistory() async throws {
        let aliases = [["aid": "123", "bvid": "BV1aaaaaaaaa"]]
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let store = PlayCountStore(core: core, directory: directory, defaults: defaults, aliasesProvider: { aliases })
        await store.increment(key: "bili-av:123:p1")
        await store.increment(key: song)
        let count = await store.count(for: song)
        XCTAssertEqual(count, 2, "av と BV の再生回数を合算する")
        let counts = await store.counts(for: [song])
        XCTAssertEqual(counts[song], 2)

        let hist = PlayHistoryStore(core: core, directory: directory, aliasesProvider: { aliases })
        await hist.add(key: "bili-av:123:p1")
        await hist.migrateAliases()
        let keys = await hist.keys(limit: 10)
        XCTAssertEqual(keys, [song], "履歴の av キーも正規化される")
    }

    func testTransferKeyPreservesCountsAndHistoryTimestamp() async throws {
        let store = try makeStore()
        let newSong = "bili:BV1bbbbbbbbb:p1"
        await store.increment(key: song)
        await store.increment(key: song)
        let moved = await store.transferKey(from: song, to: newSong)
        XCTAssertEqual(moved, 2, "URL差し替えで旧キーの現在世代再生回数が新キーへ引き継がれる")
        let countNew = await store.count(for: newSong)
        XCTAssertEqual(countNew, 2)

        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let hist = PlayHistoryStore(core: core, directory: directory)
        await hist.add(key: song)
        try await Task.sleep(nanoseconds: 20_000_000)
        let newerSong = "bili:BV1ccccccccc:p1"
        await hist.add(key: newerSong)
        let transferred = await hist.transferKey(from: song, to: newSong)
        XCTAssertTrue(transferred)
        let order = await hist.keys(limit: 10)
        XCTAssertEqual(order.first, newerSong, "URL差し替えの履歴引き継ぎは現在時刻で上書きせず元の再生時刻順を保つ")
        XCTAssertTrue(order.contains(newSong))
    }

    func testShufflePreferencePersistsAndSyncsBidirectionally() async throws {
        let store = try makeStore()
        var syncedValues: [Bool] = []
        store.onShuffleSynced = { syncedValues.append($0) }

        store.setShuffleEnabled(true)
        XCTAssertTrue(store.shuffleEnabled)
        XCTAssertGreaterThan(store.shuffleAt, 0)

        let rawReadText = await store.syncRead()
        let readText = try XCTUnwrap(rawReadText)
        let readObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(readText.utf8)) as? [String: Any])
        let prefs = try XCTUnwrap(readObj["prefs"] as? [String: Any])
        XCTAssertEqual(prefs["shuffle"] as? Bool, true)
        XCTAssertEqual(prefs["shuffleAt"] as? Double, store.shuffleAt)

        // 他端末の新しいシャッフル OFF を受信するとローカル設定へ反映しコールバックが発火する
        let newerAt = store.shuffleAt + 5000
        let incoming: [String: Any] = [
            "rows": [],
            "cursor": 0,
            "prefs": ["weighted": true, "at": 0, "shuffle": false, "shuffleAt": newerAt]
        ]
        let incomingData = try JSONSerialization.data(withJSONObject: incoming)
        await store.syncApply(String(decoding: incomingData, as: UTF8.self))
        XCTAssertFalse(store.shuffleEnabled)
        XCTAssertEqual(syncedValues, [false])
    }
}
