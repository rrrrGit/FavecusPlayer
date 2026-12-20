import Foundation
import XCTest
@testable import FavecusPlayer

final class MediaShareTests: XCTestCase {
    func testShareChoicesUseExistingAudioOrExtractOnlyForVideo() {
        let video = URL(fileURLWithPath: "/v.mp4"), audio = URL(fileURLWithPath: "/a.m4a")
        XCTAssertTrue(ShareChoice.choices(video: nil, audio: nil).isEmpty)
        XCTAssertEqual(ShareChoice.choices(video: nil, audio: audio).map(\.source), [audio])
        XCTAssertEqual(ShareChoice.choices(video: video, audio: nil).map(\.extractAudio), [false, true])
        XCTAssertEqual(ShareChoice.choices(video: video, audio: audio).map(\.source), [video, audio])
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-share-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testSanitizedFileNameHandlesJapaneseForbiddenCharsAndLength() {
        XCTAssertEqual(
            MediaShareFile.sanitizedFileName(title: "君色シグナル", fallbackName: "BV1RK4y1a7Po-p1.mp4", pathExtension: "mp4"),
            "君色シグナル.mp4"
        )
        XCTAssertEqual(
            MediaShareFile.sanitizedFileName(title: "A/B:C*D?\"<E>|F\nG", fallbackName: "raw.mp4", pathExtension: "MP4"),
            "A_B_C_D_E_F_G.mp4"
        )
        XCTAssertEqual(
            MediaShareFile.sanitizedFileName(title: "song.mp4", fallbackName: "raw.mp4", pathExtension: "mp4"),
            "song.mp4",
            "元タイトルに同じ拡張子が含まれていても二重に付かない"
        )
        XCTAssertEqual(
            MediaShareFile.sanitizedFileName(title: "   ///   ", fallbackName: "BV1abc.m4a", pathExtension: "m4a"),
            "BV1abc.m4a",
            "空・記号のみのタイトルは元ファイル名へフォールバックする"
        )
        let longTitle = String(repeating: "あ", count: 140)
        let longName = MediaShareFile.sanitizedFileName(title: longTitle, fallbackName: "raw.mp4", pathExtension: "mp4")
        XCTAssertTrue(longName.hasSuffix(".mp4"))
        XCTAssertLessThanOrEqual(longName.utf8.count, 255, "UTF-8ファイル名上限255バイトに収まる")
    }

    func testPrepareCopiesIndependentlyAndCleanupRemovesOnlyTempFiles() throws {
        let source = directory.appendingPathComponent("BV1RK4y1a7Po-p1-v720.mp4")
        let payload = Data("fake-mp4-bytes".utf8)
        try payload.write(to: source)

        let tempBase = directory.appendingPathComponent("tmp", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)

        let prepared = try MediaShareFile.prepare(source: source, title: "君色シグナル", baseTempDirectory: tempBase)
        XCTAssertEqual(prepared.fileURL.lastPathComponent, "君色シグナル.mp4")
        XCTAssertEqual(try Data(contentsOf: prepared.fileURL), payload)
        XCTAssertNotEqual(prepared.fileURL.standardizedFileURL, source.standardizedFileURL)

        MediaShareFile.cleanup(prepared.cleanupDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.fileURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path), "一時削除しても元の保存済みファイルは残る")
    }

    func testCleanupStaleRemovesOnlyExpiredDirectories() throws {
        let tempBase = directory.appendingPathComponent("tmp-stale", isDirectory: true)
        let root = tempBase.appendingPathComponent(MediaShareFile.tempFolderName, isDirectory: true)
        let oldDir = root.appendingPathComponent("old-item", isDirectory: true)
        let freshDir = root.appendingPathComponent("fresh-item", isDirectory: true)
        try FileManager.default.createDirectory(at: oldDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)

        let now = Date()
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-7200)], ofItemAtPath: oldDir.path)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: freshDir.path)

        MediaShareFile.cleanupStale(in: tempBase, olderThan: 3600, now: now)
        XCTAssertFalse(FileManager.default.fileExists(atPath: oldDir.path), "期限超過の残留フォルダは削除される")
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshDir.path), "新しい共有フォルダは残される")
    }

    func testShareChoicePrepareRunsOffMainThreadAndHonorsCancellation() async throws {
        let source = directory.appendingPathComponent("demo.mp4")
        try Data("sample-video".utf8).write(to: source)
        let tempBase = directory.appendingPathComponent("tmp-async", isDirectory: true)
        try FileManager.default.createDirectory(at: tempBase, withIntermediateDirectories: true)

        let choice = ShareChoice(label: "動画", source: source)
        let prepared = try await choice.prepare(title: "テスト曲", baseTempDirectory: tempBase)
        XCTAssertEqual(prepared.fileURL.lastPathComponent, "テスト曲.mp4")
        MediaShareFile.cleanup(prepared.cleanupDirectory)
        XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.cleanupDirectory.path))

        let cancelledTask = Task {
            try await ShareChoice(label: "音声", source: source, extractAudio: true).prepare(title: "中断", baseTempDirectory: tempBase)
        }
        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("キャンセルされた共有準備は失敗すべき")
        } catch is CancellationError {
            // 期待どおり
        }
    }
}
