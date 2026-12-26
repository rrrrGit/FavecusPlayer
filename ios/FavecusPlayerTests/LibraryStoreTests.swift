import XCTest
@testable import FavecusPlayer

/// iPhone版のローカル保存（LibraryStore）と、onMoveの変換（MoveMapper）。編集の規則そのものは共通JS側（共通テストデータ）で確認する。
@MainActor
final class LibraryStoreTests: XCTestCase {
    func testBranchCountsSharedChildrenOnceAndPreservesOrder() {
        let entry = EntryItem(id: "e", title: "track", type: "local")
        let root = PlaylistItem(id: "r", name: "root", childIds: ["b", "a"], entries: [])
        let a = PlaylistItem(id: "a", name: "A", childIds: ["c"], entries: [])
        let b = PlaylistItem(id: "b", name: "B", childIds: ["c"], entries: [entry])
        let c = PlaylistItem(id: "c", name: "C", childIds: [], entries: [entry])
        let doc = LibraryDocument(rootPlaylistIds: ["r"], playlists: [root, a, b, c])
        XCTAssertEqual(doc.descendantCount("r"), 2)
        XCTAssertEqual(doc.totalSongCount("r"), 2)
        XCTAssertEqual(doc.totalSongCount("b"), 2)
        XCTAssertEqual(doc.path(to: "c"), ["r", "b", "c"])
        XCTAssertEqual(doc.branch("r", order: "count-asc").map(\.id), ["r", "a", "c", "b"])
        XCTAssertEqual(doc.branch("r").map(\.id), ["r", "b", "c", "a"])
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeStore() throws -> LibraryStore {
        LibraryStore(core: try SharedCore(bundle: Bundle(for: SharedCore.self)), directory: directory)
    }

    private func read(_ name: String) throws -> String {
        try String(contentsOf: directory.appendingPathComponent(name), encoding: .utf8)
    }

    func testDeletionLockScopeSurvivesReloadAndClearsChildrenTogether() async throws {
        let store = try makeStore()
        await store.load()
        let root = try XCTUnwrap(store.document?.playlists.first?.id)
        store.perform(["type": "create", "parentId": root, "name": "子"])
        store.perform(["type": "playlist-lock", "playlistId": root, "locked": true, "includeChildren": false])
        await store.waitUntilIdle()
        let saved = try makeStore()
        await saved.load()
        let child = try XCTUnwrap(saved.document?.playlist(root)?.childIds.first)
        XCTAssertEqual(saved.document?.playlist(root)?.lockSelfOnly, true)
        XCTAssertEqual(saved.document?.inheritedLocks.contains(child), false)
        saved.perform(["type": "playlist-lock", "playlistId": root, "locked": true, "includeChildren": true])
        await saved.waitUntilIdle()
        XCTAssertEqual(saved.document?.inheritedLocks.contains(child), true)
        saved.perform(["type": "playlist-lock", "playlistId": child, "locked": true, "includeChildren": false])
        saved.perform(["type": "playlist-lock", "playlistId": root, "locked": false, "includeChildren": true])
        await saved.waitUntilIdle()
        XCTAssertEqual(saved.document?.inheritedLocks.contains(child), false)
        XCTAssertNil(saved.document?.playlist(child)?.locked)
    }

    func testNewLibraryIsCreatedWithALowercaseIdAndSaved() async throws {
        let store = try makeStore()
        await store.load()
        XCTAssertEqual(store.state, .ready)
        let lists = try XCTUnwrap(store.document?.playlists)
        XCTAssertEqual(lists.count, 1)
        XCTAssertEqual(lists[0].id, lists[0].id.lowercased())
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path))
    }

    func testEditsPersistAcrossReloadAndKeepABackup() async throws {
        let store = try makeStore()
        await store.load()
        store.perform(["type": "create", "name": "親", "select": false])
        store.perform(["type": "create", "name": "二つ目", "select": false])
        await store.waitUntilIdle()
        let first = try XCTUnwrap(store.document?.playlists.first { $0.name == "親" })
        store.perform(["type": "rename", "playlistId": first.id, "name": "改名"])
        await store.waitUntilIdle()
        XCTAssertNil(store.notice)

        let reloaded = try makeStore()
        await reloaded.load()
        XCTAssertEqual(reloaded.state, .ready)
        XCTAssertEqual(Set(reloaded.document?.playlists.map(\.name) ?? []), Set(["お気に入り", "改名", "二つ目"]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.backupURL.path))
    }

    func testReorderMovesListsAmongSiblings() async throws {
        let store = try makeStore()
        await store.load()
        store.perform(["type": "create", "name": "B", "select": false])
        store.perform(["type": "create", "name": "C", "select": false])
        await store.waitUntilIdle()
        let ids = try XCTUnwrap(store.document).rootPlaylistIds
        XCTAssertEqual(ids.count, 3)
        let move = try XCTUnwrap(MoveMapper.map(ids: ids, from: IndexSet(integer: 2), to: 0))
        store.perform(["type": "playlist-reorder", "playlistId": move.id, "targetId": move.targetId, "after": move.after])
        await store.waitUntilIdle()
        XCTAssertEqual(try XCTUnwrap(store.document).rootPlaylistIds, [ids[2], ids[0], ids[1]])
    }

    func testAFailedEditIsReportedAndNothingIsSaved() async throws {
        let store = try makeStore()
        await store.load()
        let before = try read("library.json")
        store.perform(["type": "delete", "playlistId": try XCTUnwrap(store.document?.playlists.first).id])
        await store.waitUntilIdle()
        XCTAssertNotNil(store.notice)
        XCTAssertEqual(try read("library.json"), before)
        XCTAssertEqual(store.document?.playlists.count, 1)
    }

    func testDamagedFileFallsBackToTheBackupAndKeepsTheDamagedFile() async throws {
        let store = try makeStore()
        await store.load()
        store.perform(["type": "create", "name": "残る", "select": false])
        await store.waitUntilIdle()
        store.perform(["type": "create", "name": "最後", "select": false])
        await store.waitUntilIdle()
        try "{broken".write(to: store.fileURL, atomically: true, encoding: .utf8)

        let reloaded = try makeStore()
        await reloaded.load()
        XCTAssertEqual(reloaded.state, .ready)
        XCTAssertNotNil(reloaded.notice)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("library.json.damaged-") })
    }

    func testDamagedFileWithoutABackupBlocksAndIsNotOverwritten() async throws {
        let file = directory.appendingPathComponent("library.json")
        try "{broken".write(to: file, atomically: true, encoding: .utf8)
        let store = try makeStore()
        await store.load()
        guard case .blocked = store.state else { return XCTFail("blocked になるはず: \(store.state)") }
        store.perform(["type": "create", "name": "x"])
        await store.waitUntilIdle()
        XCTAssertEqual(try read("library.json"), "{broken")
    }

    func testAnUnsupportedIdentityVersionBlocksAndIsNotOverwritten() async throws {
        let text = "{\"version\":3,\"identityVersion\":3,\"rootPlaylistIds\":[],\"playlists\":[]}"
        try text.write(to: directory.appendingPathComponent("library.json"), atomically: true, encoding: .utf8)
        let store = try makeStore()
        await store.load()
        guard case .blocked = store.state else { return XCTFail("blocked になるはず: \(store.state)") }
        XCTAssertEqual(try read("library.json"), text)
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.backupURL.path))
    }

    /// 2回編集して、.bak に実データがある状態にする（本体は「最後」まで、.bak は「残る」まで）。
    private func storeWithABackup() async throws -> LibraryStore {
        let store = try makeStore()
        await store.load()
        store.perform(["type": "create", "name": "残る", "select": false])
        await store.waitUntilIdle()
        store.perform(["type": "create", "name": "最後", "select": false])
        await store.waitUntilIdle()
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.backupURL.path))
        return store
    }

    func testAnEmptyFileRestoresFromTheBackupAndKeepsTheBackupIntact() async throws {
        let store = try await storeWithABackup()
        try "".write(to: store.fileURL, atomically: true, encoding: .utf8)
        let reloaded = try makeStore()
        await reloaded.load()
        XCTAssertEqual(reloaded.state, .ready)
        let names = Set(reloaded.document?.playlists.map(\.name) ?? [])
        XCTAssertTrue(names.contains("残る"))
        XCTAssertFalse(names.contains("最後"))
        XCTAssertTrue(try read("library.json.bak").contains("残る"))
    }

    func testAMissingFileRestoresFromTheBackup() async throws {
        let store = try await storeWithABackup()
        try FileManager.default.removeItem(at: store.fileURL)
        let reloaded = try makeStore()
        await reloaded.load()
        XCTAssertEqual(reloaded.state, .ready)
        XCTAssertTrue(reloaded.document?.playlists.contains { $0.name == "残る" } ?? false)
        XCTAssertNotNil(reloaded.notice)
    }

    func testAnIdentityErrorBlocksInsteadOfFallingBackToAnOlderBackup() async throws {
        let store = try await storeWithABackup()
        let broken = "{\"version\":3,\"identityVersion\":2,\"videoAliases\":[{\"aid\":\"x\"}],\"rootPlaylistIds\":[\"00000001-0000-4000-8000-000000000001\"],\"playlists\":[{\"id\":\"00000001-0000-4000-8000-000000000001\",\"name\":\"L\",\"childIds\":[],\"entries\":[]}]}"
        try broken.write(to: store.fileURL, atomically: true, encoding: .utf8)
        let reloaded = try makeStore()
        await reloaded.load()
        guard case .blocked = reloaded.state else { return XCTFail("blocked になるはず: \(reloaded.state)") }
        XCTAssertEqual(try read("library.json"), broken)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("library.json.damaged-") })
    }

    func testTheRestoredContentIsTheBackupAndTheDamagedFileIsKept() async throws {
        let store = try await storeWithABackup()
        try "{broken".write(to: store.fileURL, atomically: true, encoding: .utf8)
        let reloaded = try makeStore()
        await reloaded.load()
        let names = Set(reloaded.document?.playlists.map(\.name) ?? [])
        XCTAssertTrue(names.contains("残る"))
        XCTAssertFalse(names.contains("最後"))
        let damaged = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: directory.path).first { $0.hasPrefix("library.json.damaged-") })
        XCTAssertEqual(try read(damaged), "{broken")
    }

    func testInvalidUTF8FileFallsBackToTheBackupAndKeepsTheDamagedFile() async throws {
        let store = try await storeWithABackup()
        try Data([0xFF, 0xFE, 0x80]).write(to: store.fileURL)
        let reloaded = try makeStore()
        await reloaded.load()
        XCTAssertEqual(reloaded.state, .ready)
        let names = Set(reloaded.document?.playlists.map(\.name) ?? [])
        XCTAssertTrue(names.contains("残る"))
        XCTAssertFalse(names.contains("最後"))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix("library.json.damaged-") })
    }

    func testMoveMapperTranslatesOnMoveIntoBeforeAndAfter() {
        let ids = ["a", "b", "c", "d"]
        XCTAssertEqual(MoveMapper.map(ids: ids, from: IndexSet(integer: 0), to: 3), MoveMapper.Result(id: "a", targetId: "c", after: true))
        XCTAssertEqual(MoveMapper.map(ids: ids, from: IndexSet(integer: 3), to: 0), MoveMapper.Result(id: "d", targetId: "a", after: false))
        XCTAssertEqual(MoveMapper.map(ids: ids, from: IndexSet(integer: 1), to: 4), MoveMapper.Result(id: "b", targetId: "d", after: true))
        XCTAssertNil(MoveMapper.map(ids: ids, from: IndexSet(integer: 1), to: 1))
        XCTAssertNil(MoveMapper.map(ids: ids, from: IndexSet(integer: 1), to: 2))
        XCTAssertNil(MoveMapper.map(ids: ids, from: IndexSet([0, 1]), to: 3))
    }

    func testReplaceLibraryReportsBySyncFlagAccurately() async throws {
        let store = try makeStore()
        await store.load()
        let base = store.currentText
        var flags: [Bool] = []
        store.onChange = { bySync in flags.append(bySync) }

        try await store.replaceLibrary(expecting: base, with: base, bySync: true)
        try await store.replaceLibrary(expecting: base, with: base)
        XCTAssertEqual(flags, [true, false])
    }

    func testSongPlacesListsEveryPlaylistThatHasTheSameSong() async throws {
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let library = #"{"version":3,"rootPlaylistIds":["p1"],"playlists":[{"id":"p1","name":"親","childIds":["p2"],"entries":[{"id":"a","type":"bilibili","title":"a","url":"https://www.bilibili.com/video/av5/"}]},{"id":"p2","name":"子","childIds":[],"entries":[{"id":"b","type":"bilibili","title":"b","url":"https://www.bilibili.com/video/av5/"}]}],"settings":{}}"#
        let request = String(decoding: try JSONSerialization.data(withJSONObject: ["text": library, "playlistId": "p1"]), as: UTF8.self)
        let reply = try await core.callAsync("SongPlaces", request)
        let places = try JSONDecoder().decode(SongPlacesReply.self, from: Data(reply.utf8)).entries["a"]
        XCTAssertEqual(places?.map(\.playlistId), ["p1", "p2"])
        XCTAssertEqual(places?.last?.chain, ["p1", "p2"])
        XCTAssertEqual(shortPlacePath(places?.last?.path ?? ""), "親 ＞ 子")
    }

    func testListSearchFindsSongsInCollapsedChildrenAndHidesOtherLists() async throws {
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let library = #"{"version":3,"rootPlaylistIds":["p1"],"playlists":[{"id":"p1","name":"親","childIds":["p2","p3","p4"],"entries":[{"id":"a","type":"bilibili","title":"ホシゾラ","url":"https://www.bilibili.com/video/av5/"},{"id":"x","type":"bilibili","title":"別の曲","url":"https://www.bilibili.com/video/av6/"}]},{"id":"p2","name":"子","childIds":["p5"],"entries":[]},{"id":"p3","name":"別の子","childIds":["p5"],"entries":[]},{"id":"p4","name":"対象外","childIds":[],"entries":[]},{"id":"p5","name":"孫","childIds":[],"entries":[{"id":"y","type":"bilibili","title":"朝","url":"https://www.bilibili.com/video/av7/"},{"id":"b","type":"bilibili","title":"ほしぞらの歌","url":"https://www.bilibili.com/video/av8/"}]}],"settings":{}}"#
        let request = String(decoding: try JSONSerialization.data(withJSONObject: ["text": library, "playlistId": "p1", "query": "ほしぞら", "children": ["p1": ["p3", "p2", "p4"]]] as [String: Any]), as: UTF8.self)
        let reply = try await core.callAsync("ListSearch", request)
        let rows = try JSONDecoder().decode(ListSearchReply.self, from: Data(reply.utf8)).rows
        // 画面の子リストの順に、一致した所までの階層と曲だけが出る。最後に、このリスト自身の曲
        XCTAssertEqual(rows.map { $0.list ?? $0.entry }, ["p3", "p5", "b", "p2", "p5", "b", "a"])
        XCTAssertEqual(rows[1].chain, ["p1", "p3", "p5"])
        XCTAssertEqual(rows[2], ListSearchRow(key: "b", depth: 2, entry: "b", owner: "p5", number: 2))

        let document = try JSONDecoder().decode(LibraryDocument.self, from: Data(library.utf8))
        let items = ListSearchItem.resolve(rows, in: document)
        XCTAssertEqual(items.count, rows.count)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count, "共有の子リストが2回出ても、行の印は重ならない")
        XCTAssertEqual(ListSearchItem.songs(items).map(\.id), ["b", "a"], "再生に使う曲は、重複しない")
        // 検索のあとで曲が消えていたら、その行は出さない
        var changed = document
        changed.playlists = document.playlists.map { list in
            var next = list
            next.entries.removeAll { $0.id == "b" }
            return next
        }
        XCTAssertEqual(ListSearchItem.songs(ListSearchItem.resolve(rows, in: changed)).map(\.id), ["a"])
    }

    func testReplaceURLReturnsCanonicalSyncKeysAndPreservesMetadata() async throws {
        let store = try makeStore()
        await store.load()
        let p1 = try XCTUnwrap(store.document?.playlists.first?.id)
        store.perform(["type": "create", "name": "別リスト"])
        await store.waitUntilIdle()
        let p2 = try XCTUnwrap(store.document?.playlists.first { $0.name == "別リスト" }?.id)
        store.perform(["type": "add-video", "playlistId": p1, "url": "https://www.bilibili.com/video/BV1xx411c7mD/", "title": "保持する曲名", "duration": 120.0])
        store.perform(["type": "add-video", "playlistId": p2, "url": "https://www.bilibili.com/video/BV1xx411c7mD/", "title": "他リストの同一曲"])
        await store.waitUntilIdle()
        let entryId = try XCTUnwrap(store.document?.playlist(p1)?.entries.first?.id)

        let single = await store.replaceURL(
            playlistId: p1,
            entryId: entryId,
            url: "https://www.bilibili.com/video/BV1zz411c7mD/?p=2",
            applyAll: false,
            duration: 245.0
        )
        XCTAssertEqual(single, LibraryStore.ReplaceURLResult(
            oldKey: "bili:BV1xx411c7mD:p1",
            newKey: "bili:BV1zz411c7mD:p2",
            oldStillUsed: true
        ))
        let updated = try XCTUnwrap(store.document?.playlist(p1)?.entries.first)
        XCTAssertEqual(updated.id, entryId)
        XCTAssertEqual(updated.title, "保持する曲名")
        XCTAssertEqual(updated.duration, 245.0)
        XCTAssertEqual(updated.part, 2)
    }

    func testAddSongLinksNormalizeBareIdsInTextAndIdsNeededCountsRestoreItems() async throws {
        let parsed = AddSongModel.links(in: """
        【曲名】 BV1xx411c7mD
        メモ AV12345
        grav12 av0123 navigation
        https://www.bilibili.com/video/BV1yy411c7mE/?p=2
        BV1zz411c7mF?spm_id_from=333&p=3
        """)
        XCTAssertEqual(parsed.map(\.url), [
            "https://www.bilibili.com/video/BV1xx411c7mD/",
            "https://www.bilibili.com/video/av12345/",
            "https://www.bilibili.com/video/BV1yy411c7mE/?p=2",
            "https://www.bilibili.com/video/BV1zz411c7mF/?p=3"
        ])
        let store = try makeStore()
        await store.load()
        let listId = try XCTUnwrap(store.document?.playlists.first?.id)
        for item in parsed {
            let ok = await store.performAsync(["type": "add-video", "playlistId": listId, "url": item.url, "title": ""])
            XCTAssertTrue(ok, store.notice ?? "")
        }
        XCTAssertEqual(store.document?.playlist(listId)?.entries.map(\.part), [1, 1, 2, 3])

        let subtreeAction: [String: Any] = [
            "type": "restore",
            "item": ["subtree": [
                ["entries": [1, 2, 3]],
                ["entries": [4, 5]]
            ]]
        ]
        XCTAssertEqual(LibraryStore.idsNeeded(for: subtreeAction), 2 + 5 + 16)
        let batchAction: [String: Any] = [
            "type": "restore",
            "items": Array(repeating: ["kind": "entry"], count: 40)
        ]
        XCTAssertEqual(LibraryStore.idsNeeded(for: batchAction), 40 + 16)
    }

    func testTheSavedMarkTellsVideoAudioAndLocalFilesApartWithoutGuessing() {
        let online = EntryItem(id: "e1", title: "曲", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1aaaaaaaaa/")
        let local = EntryItem(id: "e2", title: "曲", type: "local", fileName: "a.mp3", url: nil)
        XCTAssertEqual(SavedMark.Kind.of(online, key: "k", savedKind: "video"), .video)
        XCTAssertEqual(SavedMark.Kind.of(online, key: "k", savedKind: "audio"), .audio)
        XCTAssertEqual(SavedMark.Kind.of(online, key: "k", savedKind: nil), .unsaved)
        XCTAssertNil(SavedMark.Kind.of(online, key: nil, savedKind: nil), "記録と照らし合わせる前は、未保存と決めつけない")
        XCTAssertEqual(SavedMark.Kind.of(local, key: nil, savedKind: nil), .local)
        let kinds: [SavedMark.Kind] = [.video, .audio, .local]
        XCTAssertEqual(Set(kinds.compactMap(\.icon)).count, 3)
        XCTAssertEqual(Set(kinds.map(\.color)).count, 3)
        XCTAssertEqual(Set(kinds.map(\.spoken)).count, 3)
    }
}
