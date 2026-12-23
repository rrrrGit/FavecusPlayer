import Combine
import SwiftUI
import UIKit
import XCTest
@testable import FavecusPlayer

@MainActor
final class ArtworkTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-artwork-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func makeImage(width: Int, height: Int, pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) -> UIImage {
        var data = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let o = (y * width + x) * 4
                let (r, g, b) = pixel(x, y)
                data[o] = r; data[o + 1] = g; data[o + 2] = b; data[o + 3] = 255
            }
        }
        let provider = CGDataProvider(data: Data(data) as CFData)!
        let cg = CGImage(
            width: width,
            height: height,
            bitsPerComponent: 8,
            bitsPerPixel: 32,
            bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider,
            decode: nil,
            shouldInterpolate: false,
            intent: .defaultIntent
        )!
        return UIImage(cgImage: cg)
    }

    func testCandidateSecondsMatchesSharedRule() {
        let stages = ArtworkStore.candidateStages(duration: 200)
        XCTAssertEqual(stages.stage1, [30, 56, 82, 108, 134, 160])
        XCTAssertEqual(stages.stage2, [42, 68, 94, 120, 146, 172])
        XCTAssertEqual(ArtworkStore.candidateSeconds(duration: 200), stages.stage1)
        XCTAssertEqual(ArtworkStore.candidateSeconds(duration: 1.5), [0])
        XCTAssertEqual(ArtworkStore.candidateSeconds(duration: 0), [10, 25, 45, 70, 100, 140])
    }

    func testFrameQualityRejectsFlatAndDarkImagesAndScoresRichImages() {
        let dark = makeImage(width: 64, height: 36) { _, _ in (6, 6, 6) }
        let white = makeImage(width: 64, height: 36) { _, _ in (252, 252, 252) }
        let centerWhitePillar = makeImage(width: 64, height: 36) { x, _ in
            (x >= 8 && x < 56) ? (248, 248, 248) : (0, 0, 0)
        }
        let blurGradient = makeImage(width: 64, height: 36) { x, y in
            let v = UInt8(25 + (x * 55) / 63 + (y * 20) / 35)
            return (v, v, v)
        }
        let rich = makeImage(width: 64, height: 36) { x, y in
            (UInt8((x * 19) % 256), UInt8((y * 23) % 256), UInt8(((x + y) * 31) % 256))
        }
        XCTAssertTrue(ArtworkStore.isFlat(dark))
        XCTAssertTrue(ArtworkStore.isFlat(white))
        XCTAssertTrue(ArtworkStore.isFlat(centerWhitePillar), "左右黒帯＋中央白無地を不良表紙と判定")
        XCTAssertTrue(ArtworkStore.isFlat(blurGradient), "ぼかしグラデーション表紙を不良表紙と判定")
        let quality = ArtworkStore.frameQuality(rich)
        XCTAssertFalse(quality.flat)
        XCTAssertGreaterThan(quality.score, 0)
    }

    func testAnimeFaceDetectorLoadsCascadeAndProtectsCenterPillarbox() {
        XCTAssertTrue(AnimeFaceDetector.isAvailable, "共通 lbpcascade_animeface.json をバンドルから読み込める")
        let jacket = makeImage(width: 160, height: 90) { x, y in
            if x >= 35 && x < 125 {
                let s = (x + y).isMultiple(of: 2)
                return s ? (230, 200, 180) : (120, 80, 60)
            }
            return (140, 150, 160)
        }
        let rendered = AnimeFaceDetector.renderRGBA(cgImage: jacket.cgImage!, maxSide: 256)!
        XCTAssertTrue(AnimeFaceDetector.detectCenterPillarbox(rgba: rendered.rgba, width: rendered.width, height: rendered.height))
        XCTAssertEqual(ArtworkStore.detectFocus(for: jacket.cgImage!), .center)

        let bonus = AnimeFaceDetector.faceBonus(for: [
            AnimeFaceDetector.Face(x: 0.35, y: 0.2, width: 0.25, height: 0.4, cx: 0.475, cy: 0.4, neighbors: 30, areaRatio: 0.1, faceStd: 50, faceEdge: 28, clarity: 1.0)
        ])
        XCTAssertGreaterThanOrEqual(bonus, 54.0)
    }

    func testHeuristicFocusTracksOffCenterSubjectAndFallsBackToCenterForFlat() {
        let left = makeImage(width: 64, height: 36) { x, y in
            if x >= 4 && x < 20 && y >= 4 && y < 20 {
                return (x + y).isMultiple(of: 2) ? (235, 190, 150) : (140, 80, 60)
            }
            return (28, 28, 32)
        }
        let right = makeImage(width: 64, height: 36) { x, y in
            if x >= 44 && x < 60 && y >= 4 && y < 20 {
                return (x + y).isMultiple(of: 2) ? (235, 190, 150) : (140, 80, 60)
            }
            return (28, 28, 32)
        }
        let flat = makeImage(width: 64, height: 36) { _, _ in (40, 40, 40) }

        let leftFocus = ArtworkStore.heuristicFocus(for: left.cgImage!)
        let rightFocus = ArtworkStore.heuristicFocus(for: right.cgImage!)
        let flatFocus = ArtworkStore.heuristicFocus(for: flat.cgImage!)

        XCTAssertLessThan(leftFocus.x, 0.35)
        XCTAssertGreaterThan(rightFocus.x, 0.65)
        XCTAssertEqual(flatFocus, .center)

        let detected = ArtworkStore.detectFocus(for: right.cgImage!)
        XCTAssertEqual(detected, .center, "1:1切り抜きは常に中央の一定座標に固定する")

        // 中央1:1枠に収まる顔は端で見切れる顔より高評価
        let centered = AnimeFaceDetector.faceBonus(for: [
            AnimeFaceDetector.Face(x: 0.39, y: 0.2, width: 0.22, height: 0.35, cx: 0.50, cy: 0.37, neighbors: 12, areaRatio: 0.08, faceStd: 45, faceEdge: 26, clarity: 1.0)
        ])
        let edgeFace = AnimeFaceDetector.faceBonus(for: [
            AnimeFaceDetector.Face(x: 0.79, y: 0.2, width: 0.22, height: 0.35, cx: 0.90, cy: 0.37, neighbors: 12, areaRatio: 0.08, faceStd: 45, faceEdge: 26, clarity: 1.0)
        ])
        XCTAssertGreaterThan(centered, edgeFace * 1.4)

        // 黒背景＋白文字クレジット画面はカラー本編より大幅に減点される
        let credit = makeImage(width: 64, height: 36) { x, y in
            let isText = y >= 10 && y <= 26 && x >= 14 && x <= 50 && (y % 4 == 0) && ((x + y) % 2 == 0)
            let v: UInt8 = isText ? 245 : 8
            return (v, v, v)
        }
        let scene = makeImage(width: 64, height: 36) { x, y in
            (UInt8(((x + y) * 19) % 210 + 35), UInt8((y * 17 + x * 3) % 200 + 30), UInt8((x * 13 + y * 5) % 220 + 20))
        }
        XCTAssertGreaterThan(ArtworkStore.frameQuality(scene).score, ArtworkStore.frameQuality(credit).score * 2.0)
    }

    func testCoverTakesPriorityOverLegacyVideoshotFrameAndFocusIsNilForUncalculated() throws {
        let coversDir = directory.appendingPathComponent("covers", isDirectory: true)
        let framesDir = directory.appendingPathComponent("frames", isDirectory: true)
        try FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: framesDir, withIntermediateDirectories: true)

        let legacy = makeImage(width: 16, height: 9) { _, _ in (10, 10, 200) }
        let cover = makeImage(width: 64, height: 36) { _, _ in (200, 10, 10) }
        try legacy.jpegData(compressionQuality: 0.9)!.write(to: framesDir.appendingPathComponent("bili_BV1xx411c7mD_p1.jpg"))
        try cover.jpegData(compressionQuality: 0.9)!.write(to: coversDir.appendingPathComponent("bili_BV1xx411c7mD_p1.jpg"))

        let store = ArtworkStore(directory: coversDir)
        let loaded = try XCTUnwrap(store.image(for: "bili:BV1xx411c7mD:p1"))
        XCTAssertEqual(Int(loaded.size.width), 64, "旧版 videoshot(frames) より高画質表紙(covers)を優先する")
        XCTAssertNil(store.focus(for: "bili:BV1xx411c7mD:p1"), "未ダウンロード曲（focus未計算）は nil（中央クロップ）")
    }

    func testDashSidxParsingAndSegmentSelection() throws {
        func appendU32(_ data: inout Data, _ v: UInt32) {
            var be = v.bigEndian
            data.append(Data(bytes: &be, count: 4))
        }
        func appendU16(_ data: inout Data, _ v: UInt16) {
            var be = v.bigEndian
            data.append(Data(bytes: &be, count: 2))
        }
        func buildSidx(entries: [(size: UInt32, duration: UInt32)], timescale: UInt32 = 1000) -> Data {
            var box = Data()
            let total = UInt32(32 + entries.count * 12)
            appendU32(&box, total)
            box.append(contentsOf: [0x73, 0x69, 0x64, 0x78]) // "sidx"
            appendU32(&box, 0) // version 0 + flags
            appendU32(&box, 1) // reference_ID
            appendU32(&box, timescale)
            appendU32(&box, 0) // earliest
            appendU32(&box, 0) // first_offset
            appendU16(&box, 0) // reserved
            appendU16(&box, UInt16(entries.count))
            for e in entries {
                appendU32(&box, e.size & 0x7fff_ffff)
                appendU32(&box, e.duration)
                appendU32(&box, 0x9000_0000)
            }
            return box
        }

        let sidxData = buildSidx(entries: [(5000, 4000), (7000, 5000), (6000, 4000)])
        let parsed = try XCTUnwrap(DashFrameFetcher.parseSidx(sidxData, indexEnd: 1999))
        XCTAssertEqual(parsed.segments.count, 3)
        XCTAssertEqual(parsed.segments[0].startByte, 2000)
        XCTAssertEqual(parsed.segments[0].endByte, 6999)
        XCTAssertEqual(parsed.segments[1].startByte, 7000)
        XCTAssertEqual(parsed.segments[1].endByte, 13999)

        let picked = try XCTUnwrap(DashFrameFetcher.pickSegment(in: parsed, at: 6.5))
        XCTAssertEqual(picked.startByte, 7000)
        XCTAssertEqual(picked.endByte, 13999)
        XCTAssertEqual(DashFrameFetcher.pickSegment(in: parsed, at: 999)?.startByte, 14000)
        XCTAssertNil(DashFrameFetcher.parseSidx(Data([0, 1, 2, 3]), indexEnd: 100))
    }

    func testRepresentativeSecondsAllowedURLsAnd1920Cap() throws {
        XCTAssertEqual(DashFrameFetcher.representativeSeconds(duration: 200), [56, 108, 150])
        XCTAssertEqual(DashFrameFetcher.representativeSeconds(duration: 0), [25, 60, 100])
        XCTAssertEqual(DashFrameFetcher.representativeSeconds(duration: 1.5), [0])
        XCTAssertEqual(ArtworkStore.maxSavedSide, 1920)

        XCTAssertTrue(DashFrameFetcher.isAllowedMediaURL(URL(string: "https://upos-sz-mirrorcos.bilivideo.com/a.m4s")!))
        XCTAssertTrue(DashFrameFetcher.isAllowedMediaURL(URL(string: "https://upos-sz-mirrorakam.akamaized.net/a.m4s")!))
        XCTAssertFalse(DashFrameFetcher.isAllowedMediaURL(URL(string: "http://upos.bilivideo.com/a.m4s")!))
        XCTAssertFalse(DashFrameFetcher.isAllowedMediaURL(URL(string: "https://evil.example/a.m4s")!))

        // 旧バージョンの DownloadJob JSON（thumbnailVideo なし）もそのまま読めること
        let legacyJSON = #"{"id":"j1","key":"bili:BV1xx411c7mD:p1","kind":"video","title":"t","quality":360,"duration":120,"layout":"dash","streams":[],"createdAt":1}"#
        let decoded = try JSONDecoder().decode(DownloadJob.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.thumbnailVideo)
        XCTAssertNil(decoded.referer)
    }

    func testClearAllAndLegacyConsolidationKeepSingleImagePerTrackAndPreserveOtherFiles() async throws {
        let coversDir = directory.appendingPathComponent("thumbnails", isDirectory: true)
        let videoFramesDir = directory.appendingPathComponent("video-frames", isDirectory: true)
        let framesDir = directory.appendingPathComponent("frames", isDirectory: true)
        let focusDir = directory.appendingPathComponent("focus", isDirectory: true)
        let downloadsDir = directory.appendingPathComponent("downloads", isDirectory: true)
        for dir in [coversDir, videoFramesDir, framesDir, focusDir, downloadsDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let coverJpg = makeImage(width: 32, height: 18) { _, _ in (120, 140, 200) }.jpegData(compressionQuality: 0.8)!
        let frameJpg = makeImage(width: 64, height: 36) { _, _ in (220, 120, 80) }.jpegData(compressionQuality: 0.85)!
        let key = "bili:BV1xx411c7mD:p1"
        let safe = "bili_BV1xx411c7mD_p1"
        try coverJpg.write(to: coversDir.appendingPathComponent(safe + ".jpg"))
        try frameJpg.write(to: videoFramesDir.appendingPathComponent(safe + ".jpg"))
        try Data().write(to: videoFramesDir.appendingPathComponent("local_a_mp3.none"))
        try coverJpg.write(to: framesDir.appendingPathComponent(safe + ".jpg"))
        try Data(#"{"x":0.4,"y":0.5}"#.utf8).write(to: focusDir.appendingPathComponent(safe + ".json"))
        // 非管理ファイル・保存済みメディアは削除対象外
        let unmanaged = coversDir.appendingPathComponent("keep.txt")
        let mediaFile = downloadsDir.appendingPathComponent("song.mp4")
        try Data("keep".utf8).write(to: unmanaged)
        try Data("video".utf8).write(to: mediaFile)

        let store = ArtworkStore(directory: coversDir)
        XCTAssertNotNil(store.image(for: key))
        XCTAssertNil(store.focus(for: key), "1:1切り抜きは常に中央固定のため focus は常に nil")
        let before = store.cacheSummary()
        XCTAssertEqual(before.files, 3, "統合前は重複 jpg 3枚が数えられる（focus/.none は含めない）")

        // 旧版の重複キャッシュを1曲1枚へ安全に統合する
        await store.consolidateLegacyCaches()
        let consolidated = store.cacheSummary()
        XCTAssertEqual(consolidated.files, 1, "統合後は covers/ の採用画像1枚のみになる")
        XCTAssertFalse(FileManager.default.fileExists(atPath: videoFramesDir.appendingPathComponent(safe + ".jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: framesDir.appendingPathComponent(safe + ".jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: focusDir.appendingPathComponent(safe + ".json").path))
        let mergedImage = try XCTUnwrap(store.image(for: key))
        XCTAssertEqual(Int(mergedImage.size.width), 64, "優先されていた video-frames 側が正本へ引き継がれる")

        let revBefore = store.revision
        let cleared = store.clearAll()
        XCTAssertEqual(cleared.files, 2, "採用画像1枚と .none マーカーを削除")
        XCTAssertEqual(store.cacheSummary().files, 0)
        XCTAssertGreaterThan(store.revision, revBefore)
        XCTAssertNil(store.image(for: key))
        XCTAssertFalse(store.hasImage(for: key))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unmanaged.path), "管理外の拡張子ファイルは消さない")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mediaFile.path), "保存済みメディアファイルは消さない")
    }

    func testRebuildAllArtworkClearsLegacyImagesAndFetchesHighResCovers() async throws {
        let coversDir = directory.appendingPathComponent("thumbnails", isDirectory: true)
        let framesDir = directory.appendingPathComponent("frames", isDirectory: true)
        let mediaDir = directory.appendingPathComponent("downloads", isDirectory: true)
        for dir in [coversDir, framesDir, mediaDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        // 旧版の低画質画像をあらかじめ配置しておく
        let key = "bili:BV1aaaaaaaaa:p1"
        let safe = "bili_BV1aaaaaaaaa_p1"
        let legacyFrame = framesDir.appendingPathComponent(safe + ".jpg")
        let legacyCover = coversDir.appendingPathComponent(safe + ".jpg")
        try makeImage(width: 16, height: 9) { _, _ in (20, 20, 200) }.jpegData(compressionQuality: 0.8)!.write(to: legacyFrame)
        try makeImage(width: 64, height: 36) { _, _ in (200, 20, 20) }.jpegData(compressionQuality: 0.8)!.write(to: legacyCover)

        let hiResData = makeImage(width: 1280, height: 720) { x, y in
            (UInt8((x * 255) / 1280), UInt8((y * 255) / 720), 180)
        }.jpegData(compressionQuality: 0.85)!
        let view: [String: Any] = [
            "code": 0,
            "data": [
                "bvid": "BV1aaaaaaaaa",
                "aid": 1,
                "title": "高画質テスト",
                "duration": 120,
                "pic": "https://i0.hdslb.com/hires.jpg",
                "pages": [["page": 1, "cid": 7, "duration": 120]]
            ]
        ]
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"):
                return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("i0.hdslb.com", "/hires.jpg"):
                return (200, hiResData)
            default:
                return (404, Data())
            }
        }

        let cookies = BilibiliCookieVault(vault: MemoryVault())
        let biliHost = BilibiliHost(cookies: cookies, session: StubProtocol.session())
        let biliCore = try BiliCore(bundle: Bundle(for: SharedCore.self), host: biliHost)
        let catalog = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: mediaDir)
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let artwork = ArtworkStore(directory: coversDir, configuration: StubProtocol.session().configuration)
        let service = DownloadService(
            catalog: catalog,
            bilibili: BilibiliService(core: biliCore),
            downloader: MediaDownloader(configuration: StubProtocol.session().configuration),
            transfers: BackgroundTransfers(configuration: StubProtocol.session().configuration, identifier: "test-art-\(UUID().uuidString)", jobsDirectory: directory.appendingPathComponent("jobs"), stagingRoot: mediaDir),
            core: core,
            directory: mediaDir,
            cacheDirectory: directory.appendingPathComponent("cache")
        )
        service.artwork = artwork
        service.artworkRefreshIntervalNanoseconds = 0
        await service.start()

        // 複数プレイリストに同じ動画が重複登録されている想定
        let entries = [
            EntryItem(id: "e1", title: "曲A", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1aaaaaaaaa/"),
            EntryItem(id: "e2", title: "曲A（別リスト）", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1aaaaaaaaa/")
        ]
        service.rebuildAllArtwork(entries: entries, mediaDirectory: directory.appendingPathComponent("media"), clearExisting: true)

        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let state = service.artworkRefresh, !state.isRunning { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        let finalState = try XCTUnwrap(service.artworkRefresh)
        XCTAssertFalse(finalState.isRunning)
        XCTAssertEqual(finalState.total, 1, "同一動画は重複排除して1回だけ更新する")
        XCTAssertEqual(finalState.updated, 1)
        XCTAssertEqual(finalState.failed, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacyFrame.path), "旧 frames/ の画像は削除されている")
        let updatedImage = try XCTUnwrap(artwork.image(for: key))
        XCTAssertEqual(Int(updatedImage.size.width * updatedImage.scale), 1280, "1280px の最新表紙へ置き換わっている")
        let viewCalls = StubProtocol.requests.filter { $0.url?.path == "/x/web-interface/view" }.count
        XCTAssertEqual(viewCalls, 1)
    }

    func testSquareCover16x10KeepsBoundsWithWide16x9Image() {
        let wide = makeImage(width: 1920, height: 1080) { _, _ in (120, 80, 180) }
        let view = SquareCover(image: wide, focus: ArtworkFocus(x: 0.7, y: 0.4), aspectRatio: 16 / 10)
            .frame(width: 160)
        let host = UIHostingController(rootView: view)
        let size = host.sizeThatFits(in: CGSize(width: 160, height: 300))
        XCTAssertEqual(size.width, 160, accuracy: 1.0)
        XCTAssertEqual(size.height, 100, accuracy: 1.0, "16:10比率で枠内に収まり横へ膨張しないこと")
    }

    func testThumbnailImageDecodesDownsampledAsynchronouslyAndRespectsClear() async throws {
        let coversDir = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        let artwork = ArtworkStore(directory: coversDir)
        let key = "bili:BV1thumbtest:p1"
        let big = makeImage(width: 1280, height: 720) { x, y in
            (UInt8((x * 3) % 256), UInt8((y * 5) % 256), 140)
        }
        let file = coversDir.appendingPathComponent("bili_BV1thumbtest_p1.jpg")
        try XCTUnwrap(big.jpegData(compressionQuality: 0.85)).write(to: file)

        XCTAssertTrue(artwork.hasKnownImage(for: key))
        XCTAssertNil(artwork.thumbnailImage(for: key), "初回はメインスレッドをブロックせず非同期読み込みを予約する")

        let deadline = Date().addingTimeInterval(5)
        var loaded: UIImage?
        while Date() < deadline {
            if let img = artwork.thumbnailImage(for: key) {
                loaded = img
                break
            }
            try await Task.sleep(nanoseconds: 25_000_000)
        }
        let thumb = try XCTUnwrap(loaded)
        let longest = max(thumb.size.width * thumb.scale, thumb.size.height * thumb.scale)
        XCTAssertLessThanOrEqual(longest, ArtworkStore.listThumbnailMaxPixel + 1, "一覧用縮小サイズ上限へ収まる")
        XCTAssertGreaterThan(longest, 100)

        await artwork.clearArtwork(for: key)
        XCTAssertFalse(artwork.hasKnownImage(for: key))
        XCTAssertNil(artwork.thumbnailImage(for: key))
    }

    func testRowThumbnailsReachOnlyTheirRowsWithoutRedrawingEverything() async throws {
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let artwork = ArtworkStore(directory: covers)
        let data = try XCTUnwrap(makeImage(width: 1920, height: 1080) { x, y in (UInt8((x * 3) % 256), UInt8((y * 5) % 256), 140) }.jpegData(compressionQuality: 0.85))
        let keys = (0..<120).map { "bili:BV1row\($0):p1" }
        for key in keys { try data.write(to: artwork.coverFile(key)) }
        var loaded: [String: Int] = [:], missing: [String] = [], changed = 0
        let watch = artwork.rows.events.sink { event in
            switch event {
            case .loaded(let key, let image): if image == nil { missing.append(key) } else { loaded[key, default: 0] += 1 }
            case .changed: changed += 1
            }
        }
        defer { watch.cancel() }
        func waitUntil(_ condition: () -> Bool) async throws {
            let end = Date().addingTimeInterval(20)
            while !condition(), Date() < end { try await Task.sleep(nanoseconds: 5_000_000) }
            XCTAssertTrue(condition())
        }

        // 一気にスクロールしたときのように、続けて頼む
        let revision = artwork.revision, began = Date()
        for key in keys { artwork.rows.request(key); artwork.rows.request(key) }
        try await waitUntil { loaded.count == keys.count }
        print("ROW-THUMBNAILS \(keys.count) images: \(Int(Date().timeIntervalSince(began) * 1000)) ms")
        XCTAssertTrue(loaded.values.allSatisfy { $0 == 1 }, "同じ画像を二重に読まない")
        XCTAssertEqual(artwork.revision, revision, "画面全体の描き直しを起こさない")
        let image = try XCTUnwrap(artwork.rows.cached(keys[0]))
        XCTAssertLessThanOrEqual(max(image.size.width * image.scale, image.size.height * image.scale), RowThumbnailLoader.maxPixel + 1)

        // 画像がない曲は「なし」と知らせ、あとから画像ができたら読み直せる
        let late = "bili:BV1late:p1"
        artwork.rows.request(late)
        try await waitUntil { missing == [late] }
        try data.write(to: artwork.coverFile(late))
        artwork.invalidateMemoryCache(for: late)
        XCTAssertEqual(changed, 1)
        artwork.rows.prefetch([late])
        try await waitUntil { artwork.rows.cached(late) != nil }

        // 整理・全削除のあとに、古い画像を出さない
        _ = artwork.removeImages(named: [ArtworkStore.name(keys[0])])
        XCTAssertNil(artwork.rows.cached(keys[0]))
        _ = artwork.clearAll()
        XCTAssertNil(artwork.rows.cached(late))
    }

    func testStillImageDetectorStagesComparisonAndCachePersistence() throws {
        let shortStages = StillImageDetector.probeStages(duration: 3.5)
        XCTAssertTrue(shortStages.stage1.isEmpty)
        XCTAssertTrue(shortStages.stage2.isEmpty)

        let normalStages = StillImageDetector.probeStages(duration: 200)
        XCTAssertEqual(normalStages.stage1, [50, 140])
        XCTAssertEqual(normalStages.stage2, [20, 100, 180])

        let w = 160, h = 90
        var base = [UInt8](repeating: 0, count: w * h * 4)
        for y in 0..<h {
            for x in 0..<w {
                let o = (y * w + x) * 4
                base[o] = UInt8((x * 255) / w)
                base[o + 1] = UInt8((y * 255) / h)
                base[o + 2] = 128
                base[o + 3] = 255
            }
        }
        // 完全一致および微小な圧縮ノイズのみ → 静止画一致
        var noisy = base
        for i in stride(from: 0, to: noisy.count, by: 4) {
            noisy[i] = UInt8(min(255, Int(noisy[i]) + 2))
        }
        XCTAssertTrue(StillImageDetector.compareFrames(rgbaA: base, rgbaB: base, width: w, height: h).same)
        XCTAssertTrue(StillImageDetector.compareFrames(rgbaA: base, rgbaB: noisy, width: w, height: h).same)

        // 下部の字幕領域のみ大きく変化 → 局所ブロック平均差分で不一致
        var subtitle = base
        for y in 76..<88 {
            for x in 20..<140 {
                let o = (y * w + x) * 4
                subtitle[o] = 255
                subtitle[o + 1] = 255
                subtitle[o + 2] = 255
            }
        }
        let subCmp = StillImageDetector.compareFrames(rgbaA: base, rgbaB: subtitle, width: w, height: h)
        XCTAssertFalse(subCmp.same)
        XCTAssertGreaterThan(subCmp.maxBlockMad, StillImageDetector.maxBlockMadThreshold)

        // StillImageCache 永続化・再読込・破損退避
        let cache = StillImageCache(directory: directory)
        XCTAssertNil(cache.value(for: "bili:BV1stilltest:p1"))
        cache.set(true, for: "bili:BV1stilltest:p1")
        cache.set(false, for: "bili:BV1motion:p1")

        let reloaded = StillImageCache(directory: directory)
        XCTAssertEqual(reloaded.value(for: "bili:BV1stilltest:p1"), true)
        XCTAssertEqual(reloaded.value(for: "bili:BV1motion:p1"), false)

        let cacheFile = directory.appendingPathComponent("still-image-cache.json")
        let bakFile = directory.appendingPathComponent("still-image-cache.json.bak")
        try? FileManager.default.removeItem(at: bakFile)
        try Data("{broken".utf8).write(to: cacheFile)
        let recovered = StillImageCache(directory: directory)
        XCTAssertNil(recovered.value(for: "bili:BV1stilltest:p1"))
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("still-image-cache.json.broken-") })
    }

    func testAudioCoverIsPreservedWhenVideoIsAddedLaterWithoutDuplicateFiles() async throws {
        let coversDir = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: coversDir, withIntermediateDirectories: true)
        let key = "bili:BV1samecover:p1"
        let audioCover = makeImage(width: 640, height: 360) { x, y in
            (UInt8((x * 255) / 640), UInt8((y * 255) / 360), 160)
        }
        let coverData = try XCTUnwrap(audioCover.jpegData(compressionQuality: 0.9))
        let coverFile = coversDir.appendingPathComponent("bili_BV1samecover_p1.jpg")
        try coverData.write(to: coverFile)

        let store = ArtworkStore(directory: coversDir)
        // 1) 音声のみ保存時に正常表紙を確定
        await store.prepareForDownloadedAudio(key: key, duration: 120)
        XCTAssertTrue(store.isVideoArtworkReady(for: key))
        let bytesAfterAudio = try Data(contentsOf: coverFile)

        // 2) 後から動画を追加保存しても、音声時に確定したサムネイルがそのまま維持され画像ファイルも増えない
        let dummyVideo = directory.appendingPathComponent("dummy.mp4")
        try Data("not-needed".utf8).write(to: dummyVideo)
        await store.prepareForDownloadedVideo(file: dummyVideo, key: key, duration: 120, videoHeight: 720)

        let bytesAfterVideo = try Data(contentsOf: coverFile)
        XCTAssertEqual(bytesAfterVideo, bytesAfterAudio, "動画追加DL後も音声時の表紙バイトが1バイトも変わらない")
        XCTAssertEqual(store.cacheSummary().files, 1, "キャッシュ画像は1曲1枚のまま膨れない")
    }
}
