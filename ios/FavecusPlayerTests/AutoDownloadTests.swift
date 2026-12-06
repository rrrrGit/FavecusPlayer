import Foundation
import XCTest
@testable import FavecusPlayer

@MainActor
final class AutoDownloadTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-autodl-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testAutoDownloadStorePersistsPrunesAndRecoversFromCorruptFile() throws {
        let store = AutoDownloadStore(directory: directory)
        store.setRule(AutoDownloadRule(kind: "audio", includeChildren: false), for: "p1")
        store.setRule(AutoDownloadRule(kind: "video", includeChildren: true), for: "p2")
        XCTAssertEqual(store.rule(for: "p1"), AutoDownloadRule(kind: "audio", includeChildren: false))
        XCTAssertEqual(store.rule(for: "p2"), AutoDownloadRule(kind: "video", includeChildren: true))

        // 再読み込みで復元される
        let reloaded = AutoDownloadStore(directory: directory)
        XCTAssertEqual(reloaded.rule(for: "p2"), AutoDownloadRule(kind: "video", includeChildren: true))

        // 削除されたリストは prune で掃除される
        XCTAssertTrue(reloaded.prune(validPlaylistIds: ["p1"]))
        XCTAssertNil(reloaded.rule(for: "p2"))
        XCTAssertNotNil(reloaded.rule(for: "p1"))

        // 破損ファイルは退避されクラッシュせず起動する
        let file = directory.appendingPathComponent("auto-downloads.json")
        try Data("{corrupt".utf8).write(to: file)
        let recovered = AutoDownloadStore(directory: directory)
        XCTAssertTrue(recovered.rules.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(files.contains { $0.hasPrefix("auto-downloads.json.broken-") })
    }

    func testCollectPendingFiltersSavedAttemptedLocalAndRespectsIncludeChildren() {
        let eSaved = EntryItem(id: "e1", title: "保存済", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1xx411c7mD/", videoId: "BV1xx411c7mD", part: 1, duration: 100, addedAt: nil)
        let eNew = EntryItem(id: "e2", title: "未保存", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1yy411c7mD/", videoId: "BV1yy411c7mD", part: 1, duration: 100, addedAt: nil)
        let eLocal = EntryItem(id: "e3", title: "ローカル", type: "local", fileName: "a.m4a", url: nil, videoId: nil, part: nil, duration: 100, addedAt: nil)
        let eChild = EntryItem(id: "e4", title: "子リスト曲", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1zz411c7mD/", videoId: "BV1zz411c7mD", part: 1, duration: 100, addedAt: nil)

        let root = PlaylistItem(id: "p-root", name: "親", childIds: ["p-child"], entries: [eSaved, eNew, eLocal], includeInAll: true, icon: nil)
        let child = PlaylistItem(id: "p-child", name: "子", childIds: ["p-root"], entries: [eChild], includeInAll: true, icon: nil)
        let doc = LibraryDocument(rootPlaylistIds: ["p-root"], playlists: [root, child], activePlaylistId: "p-root")

        let store = AutoDownloadStore(directory: directory)
        store.setRule(AutoDownloadRule(kind: "audio", includeChildren: false), for: "p-root")

        let pending1 = store.collectPending(document: doc, isSaved: { entry, kind in entry.id == "e1" && kind == "audio" }, attempted: [])
        XCTAssertEqual(pending1.count, 1)
        XCTAssertEqual(pending1[0].kind, "audio")
        XCTAssertEqual(pending1[0].entries.map(\.id), ["e2"])

        // 子リストあり（循環参照があっても安全に1回だけ走査）
        store.setRule(AutoDownloadRule(kind: "video", includeChildren: true), for: "p-root")
        let pending2 = store.collectPending(document: doc, isSaved: { _, _ in false }, attempted: [])
        XCTAssertEqual(pending2.count, 1)
        XCTAssertEqual(pending2[0].kind, "video")
        XCTAssertEqual(pending2[0].entries.map(\.id), ["e1", "e2", "e4"])

        // 試行済みキーはスキップされる
        let attempted = Set(pending2[0].attemptKeys)
        let pending3 = store.collectPending(document: doc, isSaved: { _, _ in false }, attempted: attempted)
        XCTAssertTrue(pending3.isEmpty)
    }
}
