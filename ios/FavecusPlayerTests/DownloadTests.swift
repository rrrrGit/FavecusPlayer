import AVFoundation
import Combine
import XCTest
@testable import FavecusPlayer

/// 保存（ダウンロード）とオンライン再生用の取得。応答はすべて合成データで、実際のBilibili・配信先には接続しない
/// （URLProtocolで、実際のホスト名への要求に、合成のJSONと、テストの中で作った音声・映像を返す。許可する配信先の検査は、そのまま確認する）。
@MainActor
final class DownloadTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-download-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: 合成メディア

    /// AAC（.m4a）。seconds秒の正弦波。
    private func makeAudio(seconds: Double, name: String = "tone") throws -> Data {
        let url = directory.appendingPathComponent("\(name)-\(UUID().uuidString).m4a")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 64000]
        do {
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let format = file.processingFormat
            let frames = AVAudioFrameCount(44100 * seconds)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            let samples = try XCTUnwrap(buffer.floatChannelData?[0])
            for index in 0..<Int(frames) { samples[index] = Float(sin(Double(index) / 20)) * 0.3 }
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }

    /// H.264のmp4（映像のみ）。seconds秒、単色。
    private func makeVideo(seconds: Double) async throws -> Data {
        let url = directory.appendingPathComponent("video-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 160, AVVideoHeightKey: 120])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 160, kCVPixelBufferHeightKey as String: 120])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        let frames = Int(seconds * 10)
        for index in 0..<frames {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 160, 120, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixel = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            if let base = CVPixelBufferGetBaseAddress(pixel) { memset(base, Int32(40 + index * 10), CVPixelBufferGetDataSize(pixel)) }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            XCTAssertTrue(adaptor.append(pixel, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return try Data(contentsOf: url)
    }

    // MARK: 環境

    private struct Fixture {
        var audio: Data
        var video: Data = Data()
        var audioSizeOverride: Int?
        var videoURL = "https://upos.bilivideo.com/v/64.m4s"
        var muxed: Data?
        var audioURL = "https://upos.bilivideo.com/a/30280.m4s"
        var audioBackups: [String] = []
        var duration = 3
    }

    private func environment(_ fixture: Fixture, loggedIn: Bool = true, mediaStatus: Int = 200, disallowed: Bool = false, root: URL? = nil, maxRetries: Int = 4, retryDelayNanoseconds: UInt64 = 10_000_000, aliases: [[String: String]] = []) throws -> (DownloadService, DownloadCatalog) {
        let root = root ?? directory!
        let cookies = BilibiliCookieVault(vault: MemoryVault())
        if loggedIn { try cookies.store(["SESSDATA": "test-session"]) }
        let bilibiliHost = BilibiliHost(cookies: cookies, session: StubProtocol.session())
        let biliCore = try BiliCore(bundle: Bundle(for: SharedCore.self), host: bilibiliHost)
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": fixture.duration, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": fixture.duration]]]]
        var audioItem: [String: Any] = ["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": disallowed ? "https://evil.example.com/a.m4s" : fixture.audioURL, "size": fixture.audioSizeOverride ?? fixture.audio.count]
        audioItem["backupUrl"] = fixture.audioBackups
        var dash: [String: Any] = ["audio": [audioItem], "video": [Any]()]
        if !fixture.video.isEmpty { dash["video"] = [["id": 64, "height": 720, "bandwidth": 500000, "codecs": "avc1.640028", "baseUrl": fixture.videoURL, "size": fixture.video.count] as [String: Any]] }
        let play: [String: Any]
        if let muxed = fixture.muxed {
            play = ["code": 0, "data": ["quality": 64, "durl": [["url": "https://upos.bilivideo.com/v/muxed.mp4", "size": muxed.count, "length": fixture.duration * 1000]], "timelength": fixture.duration * 1000]]
        } else {
            play = ["code": 0, "data": ["dash": dash, "timelength": fixture.duration * 1000]]
        }
        let audio = fixture.audio, video = fixture.muxed ?? fixture.video
        StubProtocol.install { request in
            let path = request.url?.path ?? ""
            switch (request.url?.host, path) {
            case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"): return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", "/a/broken.m4s"): return (567, Data())
            case ("upos.bilivideo.com", let media) where media.hasPrefix("/a/"): return (mediaStatus, audio)
            case ("upos.bilivideo.com", let media) where media.hasPrefix("/v/"): return (mediaStatus, video)
            default: return (404, Data())
            }
        }
        let media = root.appendingPathComponent("downloads", isDirectory: true)
        let catalog = DownloadCatalog(url: root.appendingPathComponent("downloads.json"), mediaDirectory: media)
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let service = DownloadService(catalog: catalog, bilibili: BilibiliService(core: biliCore), downloader: MediaDownloader(configuration: StubProtocol.session().configuration), transfers: BackgroundTransfers(configuration: StubProtocol.session().configuration, identifier: "test-\(UUID().uuidString)", jobsDirectory: root.appendingPathComponent("download-jobs", isDirectory: true), stagingRoot: media), core: core, directory: media, cacheDirectory: root.appendingPathComponent("cache", isDirectory: true), aliasesProvider: { aliases }, maxRetries: maxRetries, retryDelayNanoseconds: retryDelayNanoseconds)
        return (service, catalog)
    }

    private let entry = EntryItem(id: "e1", title: "合成の曲", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1aaaaaaaaa/")

    private func wait(_ service: DownloadService, key: String, kind: String = "audio", _ states: Set<DeviceMediaState>) async throws -> DeviceMediaRecord {
        let end = Date().addingTimeInterval(60)
        while Date() < end {
            if let record = service.record(key: key, kind: kind), states.contains(record.state) { return record }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("状態が変わりませんでした: \(String(describing: service.record(key: key, kind: kind)))")
        throw TransferError.message("timeout")
    }

    private func requireKey(_ service: DownloadService) async throws -> String {
        let key = await service.key(for: entry)
        return try XCTUnwrap(key)
    }

    private func leftovers(_ service: DownloadService) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: service.directory.path)) ?? []).filter { $0.hasPrefix(".dl-") }
    }

    // MARK: 音声の保存

    func testAnAudioSaveDownloadsValidatesAndRecordsTheFileWithoutSendingCookiesToTheMediaHost() async throws {
        let fixture = Fixture(audio: try makeAudio(seconds: 3))
        let (service, catalog) = try environment(fixture)
        await service.start()
        let key = try await requireKey(service)
        XCTAssertEqual(key, "bili:BV1aaaaaaaaa:p1")
        service.save(entry: entry)
        let record = try await wait(service, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
        let file = try XCTUnwrap(service.savedFile(key: key))
        XCTAssertEqual(file.pathExtension, "m4a")
        XCTAssertEqual(record.duration, 3, accuracy: 1)
        XCTAssertTrue(leftovers(service).isEmpty, "ステージングが残らない")
        for request in StubProtocol.requests where request.url?.host != "api.bilibili.com" { XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"), "配信先にはCookieを付けない") }
        XCTAssertTrue(StubProtocol.requests.contains { $0.url?.host == "api.bilibili.com" && $0.value(forHTTPHeaderField: "Cookie") != nil }, "APIにはログイン情報を付ける")
        // 再起動後も、実体を確認して完了のまま
        let again = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: service.directory)
        try await again.load()
        let reloaded = await again.record(key: key, kind: "audio")
        XCTAssertEqual(reloaded?.state, .completed)
        _ = catalog
    }

    func testASizeMismatchFailsCleanlyAndLeavesNoFile() async throws {
        let audio = try makeAudio(seconds: 2)
        var fixture = Fixture(audio: audio)
        fixture.audioSizeOverride = audio.count + 5
        let (service, _) = try environment(fixture)
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry)
        let record = try await wait(service, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .failed)
        XCTAssertNil(service.savedFile(key: key))
        XCTAssertTrue(leftovers(service).isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: service.directory.path).filter { !$0.hasPrefix(".") }.count, 0)
    }

    func testAServerErrorFromOneMediaUrlFallsBackToTheNextCandidateAndSendsABrowserUserAgentWithoutCookies() async throws {
        var fixture = Fixture(audio: try makeAudio(seconds: 2))
        fixture.audioURL = "https://upos.bilivideo.com/a/broken.m4s"
        fixture.audioBackups = ["https://upos.bilivideo.com/a/good.m4s"]
        let (service, _) = try environment(fixture)
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry)
        let record = try await wait(service, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
        let media = StubProtocol.requests.filter { $0.url?.host == "upos.bilivideo.com" }
        XCTAssertEqual(media.count, 2, "拒否ではない失敗（567）は、次の候補のURLで試す")
        XCTAssertTrue(media.allSatisfy { ($0.value(forHTTPHeaderField: "User-Agent") ?? "").hasPrefix("Mozilla/5.0") && $0.value(forHTTPHeaderField: "Cookie") == nil })
    }

    func testAnHttpRefusalFromTheMediaHostFailsImmediatelyAndIsNotRetriedElsewhere() async throws {
        var fixture = Fixture(audio: try makeAudio(seconds: 2))
        fixture.audioBackups = ["https://upos.bilivideo.com/a/backup.m4s"]
        let (service, _) = try environment(fixture, mediaStatus: 412)
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry)
        let record = try await wait(service, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .failed)
        XCTAssertTrue(record.message?.contains("412") ?? false, record.message ?? "")
        let media = StubProtocol.requests.filter { $0.url?.host == "upos.bilivideo.com" }
        XCTAssertEqual(media.count, 1, "412の拒否は別候補へ切り替えず再試行もしない")
    }

    func testHttp403FromFirstMediaUrlFallsBackToNextCandidate() async throws {
        let audio = try makeAudio(seconds: 2)
        var fixture = Fixture(audio: audio)
        fixture.audioURL = "https://upos.bilivideo.com/a/forbidden.m4s"
        fixture.audioBackups = ["https://upos.bilivideo.com/a/good.m4s"]
        let (service, _) = try environment(fixture)
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 2, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 2]]]]
        let play: [String: Any] = ["code": 0, "data": ["dash": ["audio": [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": fixture.audioURL, "backupUrl": fixture.audioBackups, "size": audio.count]], "video": [Any]()], "timelength": 2000]]
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"): return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", "/a/forbidden.m4s"): return (403, Data())
            case ("upos.bilivideo.com", "/a/good.m4s"): return (200, audio)
            default: return (404, Data())
            }
        }
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry)
        let record = try await wait(service, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
        let media = StubProtocol.requests.filter { $0.url?.host == "upos.bilivideo.com" }
        XCTAssertEqual(media.count, 2, "403のときは次の候補URLを試す")
    }

    func testHttp403RetriesFromResolveUpToFourTimesAndSucceedsOnFifthAttempt() async throws {
        XCTAssertEqual(DownloadService.defaultMaxRetries, 4)
        XCTAssertEqual(DownloadService.defaultRetryDelayNanoseconds, 5_000_000_000)
        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio), maxRetries: 4, retryDelayNanoseconds: 10_000_000)
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 2, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 2]]]]
        let play: [String: Any] = ["code": 0, "data": ["dash": ["audio": [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": "https://upos.bilivideo.com/a/30280.m4s", "size": audio.count]], "video": [Any]()], "timelength": 2000]]
        let lock = NSLock()
        nonisolated(unsafe) var mediaAttempts = 0
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"): return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", "/a/30280.m4s"):
                let count: Int = lock.withLock { mediaAttempts += 1; return mediaAttempts }
                return count <= 4 ? (403, Data()) : (200, audio)
            default: return (404, Data())
            }
        }
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry)
        let record = try await wait(service, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
        let playCalls = StubProtocol.requests.filter { $0.url?.path == "/x/player/playurl" }.count
        XCTAssertEqual(playCalls, 5, "初回＋再試行4回でresolveからやり直す")
        XCTAssertEqual(mediaAttempts, 5)
    }

    /// 失敗から再試行待ちへ移る途中（記録を書いている間）に取り消しても、待機後に保存を再開しない。
    func testCancellingWhileARetryIsBeingScheduledDoesNotResumeTheDownload() async throws {
        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio), mediaStatus: 503, maxRetries: 4, retryDelayNanoseconds: 10_000_000)
        await service.start()
        let key = try await requireKey(service)
        var cancelled = false
        let watch = service.$records.sink { records in
            guard !cancelled, records["\(key)|audio"]?.message?.hasPrefix("再試行待機中") == true else { return }
            cancelled = true
            service.cancel(key: key)
        }
        defer { watch.cancel() }
        service.save(entry: entry)
        _ = try await wait(service, key: key, [.cancelled, .completed, .failed])
        try await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertTrue(cancelled, "再試行待ちの記録が出たときに取り消している")
        XCTAssertEqual(service.record(key: key)?.state, .cancelled)
        XCTAssertEqual(StubProtocol.requests.filter { $0.url?.path.hasPrefix("/a/") == true }.count, 1, "取り消したあとに、もう一度取得しない")
        XCTAssertTrue(leftovers(service).isEmpty)
    }

    func testHttp403ExceedingMaxRetriesFailsOnlyThatSongAndContinuesBatch() async throws {
        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio), maxRetries: 4, retryDelayNanoseconds: 10_000_000)
        let entryFail = EntryItem(id: "e-fail", title: "403曲", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1aaaaaaaaa/")
        let entryOk = EntryItem(id: "e-ok", title: "正常曲", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1bbbbbbbbb/")
        StubProtocol.install { request in
            let query = request.url?.query ?? ""
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"):
                let isFail = query.contains("BV1aaaaaaaaa")
                let view: [String: Any] = ["code": 0, "data": ["bvid": isFail ? "BV1aaaaaaaaa" : "BV1bbbbbbbbb", "aid": isFail ? 1 : 2, "duration": 2, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": isFail ? 7 : 8, "duration": 2]]]]
                return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"):
                let isFail = query.contains("BV1aaaaaaaaa")
                let mediaUrl = isFail ? "https://upos.bilivideo.com/a/fail.m4s" : "https://upos.bilivideo.com/a/ok.m4s"
                let play: [String: Any] = ["code": 0, "data": ["dash": ["audio": [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": mediaUrl, "size": audio.count]], "video": [Any]()], "timelength": 2000]]
                return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", "/a/fail.m4s"): return (403, Data())
            case ("upos.bilivideo.com", "/a/ok.m4s"): return (200, audio)
            default: return (404, Data())
            }
        }
        await service.start()
        _ = await service.refreshKeys(entries: [entryFail, entryOk])
        service.saveAll(entries: [entryFail, entryOk], kind: "audio")
        let failed = try await wait(service, key: "bili:BV1aaaaaaaaa:p1", [.completed, .failed])
        let succeeded = try await wait(service, key: "bili:BV1bbbbbbbbb:p1", [.completed, .failed])
        XCTAssertEqual(failed.state, .failed)
        XCTAssertTrue(failed.message?.contains("403") ?? false, failed.message ?? "")
        XCTAssertEqual(succeeded.state, .completed, succeeded.message ?? "")
        let failMediaCalls = StubProtocol.requests.filter { $0.url?.path == "/a/fail.m4s" }.count
        XCTAssertEqual(failMediaCalls, 5, "初回＋4回再試行後に正式エラー")
    }

    func testADisallowedMediaHostIsNeverContacted() async throws {
        let (service, _) = try environment(Fixture(audio: try makeAudio(seconds: 2)), disallowed: true)
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry)
        let record = try await wait(service, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .failed)
        XCTAssertFalse(StubProtocol.requests.contains { $0.url?.host == "evil.example.com" })
    }

    func testAnInterruptedOrMissingFileIsNeverTreatedAsCompleted() async throws {
        let media = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let catalog = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: media)
        var downloading = DeviceMediaRecord(key: "bili:BV1xxxxxxxxx:p1", kind: "audio", state: .downloading)
        downloading.fileName = "partial.m4a"
        try await catalog.upsert(downloading)
        var missing = DeviceMediaRecord(key: "bili:BV1yyyyyyyyy:p1", kind: "audio", state: .completed)
        missing.fileName = "gone.m4a"
        try await catalog.upsert(missing)
        let reloaded = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: media)
        try await reloaded.load()
        let first = await reloaded.record(key: downloading.key, kind: "audio"), second = await reloaded.record(key: missing.key, kind: "audio")
        XCTAssertEqual(first?.state, .failed)
        XCTAssertEqual(second?.state, .failed)
        XCTAssertNil(second?.fileName)
    }

    func testFreeSpaceIsCheckedBeforeStarting() {
        XCTAssertThrowsError(try DownloadService.ensureSpace(for: Int64.max / 4, at: FileManager.default.temporaryDirectory))
        XCTAssertNoThrow(try DownloadService.ensureSpace(for: 1024, at: FileManager.default.temporaryDirectory))
    }

    // MARK: オンライン再生

    func testOnlinePlaybackFetchesOnceIntoTheCacheAndASavedFileTakesOver() async throws {
        let (service, _) = try environment(Fixture(audio: try makeAudio(seconds: 3)))
        await service.start()
        let first = try await service.playableFile(for: entry)
        XCTAssertTrue(first.path.contains("cache"))
        let mediaRequests = StubProtocol.requests.filter { $0.url?.host == "upos.bilivideo.com" }.count
        XCTAssertEqual(mediaRequests, 1)
        let second = try await service.playableFile(for: entry)
        XCTAssertEqual(second, first)
        XCTAssertEqual(StubProtocol.requests.filter { $0.url?.host == "upos.bilivideo.com" }.count, 1, "再取得しない")
        let key = try await requireKey(service)
        service.save(entry: entry)
        _ = try await wait(service, key: key, [.completed])
        let afterSave = try await service.playableFile(for: entry)
        XCTAssertEqual(afterSave, service.savedFile(key: key))
    }

    /// v0.7.2 C5：動画だけを保存した曲も、オフラインで（通信せずに）再生できる。
    func testASongWithOnlyASavedVideoPlaysOfflineFromTheSavedVideo() async throws {
        let (service, catalog) = try environment(Fixture(audio: try makeAudio(seconds: 3)))
        let key = try await requireKey(service)
        try FileManager.default.createDirectory(at: service.directory, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: service.directory.appendingPathComponent("only-video.mp4"))
        try await catalog.upsert(DeviceMediaRecord(key: key, kind: "video", state: .completed, fileName: "only-video.mp4", bytes: 3))
        await service.start()
        let file = try await service.playableFile(for: entry)
        XCTAssertEqual(file.lastPathComponent, "only-video.mp4")
        XCTAssertTrue(StubProtocol.requests.filter { $0.url?.host == "upos.bilivideo.com" || $0.url?.host == "api.bilibili.com" }.isEmpty, "通信しない")
    }

    // MARK: 再起動後の引き継ぎ（背面の取得の続き）

    private func plantJob(_ service: DownloadService, id: String, key: String, files: [String: Data], errors: [String: String] = [:]) async throws {
        let job = DownloadJob(id: id, key: key, kind: "audio", title: "曲", quality: 0, duration: 2, layout: "dash", streams: [JobStream(urls: ["https://upos.bilivideo.com/a/x"], size: 0, ext: "m4a")], createdAt: Date().timeIntervalSince1970)
        let jobs = directory.appendingPathComponent("download-jobs", isDirectory: true)
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        try JSONEncoder().encode(job).write(to: jobs.appendingPathComponent("\(id).json"))
        let staging = service.directory.appendingPathComponent(".dl-\(id)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        for (name, data) in files { try data.write(to: staging.appendingPathComponent(name)) }
        for (name, text) in errors { try text.write(to: staging.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        let catalog = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: service.directory)
        try await catalog.upsert(DeviceMediaRecord(key: key, kind: "audio", state: .downloading))
    }

    func testRelaunchFinishesAJobWhoseFilesWereFetchedInTheBackground() async throws {
        let audio = try makeAudio(seconds: 2)
        let key = "bili:BV1aaaaaaaaa:p1"
        let (service, _) = try environment(Fixture(audio: audio))
        try await plantJob(service, id: "job-done", key: key, files: ["stream-0.m4a": audio])
        // 再起動：同じ保存先を読む新しいサービス
        let (relaunched, _) = try environment(Fixture(audio: audio))
        await relaunched.start()
        let record = try await wait(relaunched, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
        XCTAssertNotNil(relaunched.savedFile(key: key))
        XCTAssertTrue(leftovers(relaunched).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("download-jobs/job-done.json").path))
    }

    func testRelaunchFailsAJobWithNoTaskAndNoFilesAndRemovesItsFolder() async throws {
        let key = "bili:BV1bbbbbbbbb:p1"
        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio))
        try await plantJob(service, id: "job-lost", key: key, files: [:])
        let (relaunched, _) = try environment(Fixture(audio: audio))
        await relaunched.start()
        let record = try await wait(relaunched, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .failed)
        XCTAssertTrue(record.message?.contains("中断") ?? false)
        XCTAssertTrue(leftovers(relaunched).isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.appendingPathComponent("download-jobs/job-lost.json").path))
    }

    func testRelaunchCleansOnlyFoldersThatHaveNoJob() async throws {
        let key = "bili:BV1ccccccccc:p1"
        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio))
        try await plantJob(service, id: "job-kept", key: key, files: ["stream-0.m4a": audio])
        let orphan = service.directory.appendingPathComponent(".dl-orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: orphan, withIntermediateDirectories: true)
        let (relaunched, _) = try environment(Fixture(audio: audio))
        await relaunched.start()
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path), "持ち主のいない作業フォルダは片付ける")
        let record = try await wait(relaunched, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .completed, "続いているジョブの取得済みファイルは消されない: \(record.message ?? "")")
    }

    func testAFailedTransferIsRecordedWithItsReasonWithoutAnotherRequest() async throws {
        let key = "bili:BV1ddddddddd:p1"
        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio))
        try await plantJob(service, id: "job-refused", key: key, files: [:], errors: ["stream-0.err": "refused:配信先から取得できません（HTTP 412）。"])
        let (relaunched, _) = try environment(Fixture(audio: audio))
        await relaunched.start()
        let record = try await wait(relaunched, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .failed)
        XCTAssertTrue(record.message?.contains("412") ?? false)
        XCTAssertFalse(StubProtocol.requests.contains { $0.url?.host == "upos.bilivideo.com" }, "拒否のあとに、別の要求を送らない")
    }

    func testNothingIsFinishedBeforeTheCatalogHasBeenLoaded() async throws {
        let audio = try makeAudio(seconds: 2)
        let key = "bili:BV1eeeeeeeee:p1"
        let (service, _) = try environment(Fixture(audio: audio))
        try await plantJob(service, id: "job-early", key: key, files: ["stream-0.m4a": audio])
        let (relaunched, _) = try environment(Fixture(audio: audio))
        await relaunched.resume() // start() より前に届いた通知：何も処理しない
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("download-jobs/job-early.json").path), "読み込み前に、ジョブを消さない")
        XCTAssertNil(relaunched.savedFile(key: key))
        await relaunched.start()
        let record = try await wait(relaunched, key: key, [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
    }

    // MARK: ZIPに同梱された保存済みメディアの取り込み

    private func makeDownloadsZip(audio: Data, declaredBytes: Int? = nil, media: String = "downloads/media/abc.m4a", url: String = "https://www.bilibili.com/video/BV1aaaaaaaaa/", aliases: [String] = []) throws -> URL {
        let dlUrl = directory.appendingPathComponent("downloads-\(UUID().uuidString).zip")
        let writer = try ZipWriter(url: dlUrl)
        var item: [String: Any] = ["url": url, "kind": "audio", "media": media, "bytes": declaredBytes ?? audio.count, "duration": 2, "height": 0]
        if !aliases.isEmpty { item["aliases"] = aliases }
        let catalog: [String: Any] = ["version": 1, "files": [item]]
        try writer.add(name: "downloads/catalog.json", data: try JSONSerialization.data(withJSONObject: catalog))
        try writer.add(name: media, data: audio)
        try writer.finish()
        return dlUrl
    }

    func testDownloadedMediaInTheZipIsImportedForSongsInTheLibraryAndNotForOthers() async throws {
        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio))
        await service.start()
        let url = try makeDownloadsZip(audio: audio)
        let zip = try ZipArchive(source: try FileSource(url: url))
        let records = try TransferService.readDownloads(zip)
        XCTAssertEqual(records.count, 1)
        // ライブラリにない曲の分は、取り込まない
        let none = await service.importDownloaded(from: url, records: records, entries: [])
        XCTAssertEqual(none.imported, 0)
        let result = await service.importDownloaded(from: url, records: records, entries: [entry])
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.failed, 0)
        let key = try await requireKey(service)
        XCTAssertNotNil(service.savedFile(key: key), "取り込んだメディアが、保存済みとして扱われる")
        // すでに保存済みなら、重ねて取り込まない
        let again = await service.importDownloaded(from: url, records: records, entries: [entry])
        XCTAssertEqual(again.imported, 0)
        XCTAssertTrue(leftovers(service).isEmpty)
    }

    func testImportedDownloadMatchesCatalogAliasesAndConcurrentRefreshKeys() async throws {
        let audio = try makeAudio(seconds: 2)
        let zipUrl = try makeDownloadsZip(audio: audio, url: "https://www.bilibili.com/video/av123/", aliases: ["https://www.bilibili.com/video/BV1aaaaaaaaa/"])
        let zip = try ZipArchive(source: try FileSource(url: zipUrl))
        let records = try TransferService.readDownloads(zip)
        XCTAssertEqual(records.first?.aliases, ["https://www.bilibili.com/video/BV1aaaaaaaaa/"])

        let (service, _) = try environment(Fixture(audio: audio))
        await service.start()
        // importDownloaded 中に別タスクで refreshKeys(entries: []) が競合しても、取り込み対象の照合を落とさない
        async let importedResult = service.importDownloaded(from: zipUrl, records: records, entries: [entry])
        async let competingRefresh: [String: String] = service.refreshKeys(entries: [])
        let (result, _) = await (importedResult, competingRefresh)
        XCTAssertEqual(result.imported, 1)
        XCTAssertEqual(result.failed, 0)
        let key = try await requireKey(service)
        XCTAssertNotNil(service.savedFile(key: key))
    }

    func testABrokenOrMismatchedDownloadsCatalogIsRefusedAndAnUnreadableMediaFileIsCountedAsFailed() async throws {
        let audio = try makeAudio(seconds: 2)
        let mismatch = try makeDownloadsZip(audio: audio, declaredBytes: audio.count + 1)
        XCTAssertThrowsError(try TransferService.readDownloads(try ZipArchive(source: try FileSource(url: mismatch))))
        let badName = try makeDownloadsZip(audio: audio, media: "downloads/media/evil.exe")
        XCTAssertThrowsError(try TransferService.readDownloads(try ZipArchive(source: try FileSource(url: badName))))
        // 再生できないデータ（音声ではない）は、取り込まずに失敗として数える
        let garbage = try makeDownloadsZip(audio: Data(repeating: 7, count: 4096))
        let (service, _) = try environment(Fixture(audio: audio))
        await service.start()
        let records = try TransferService.readDownloads(try ZipArchive(source: try FileSource(url: garbage)))
        let result = await service.importDownloaded(from: garbage, records: records, entries: [entry])
        XCTAssertEqual(result.imported, 0)
        XCTAssertEqual(result.failed, 1)
        let key = try await requireKey(service)
        XCTAssertNil(service.savedFile(key: key))
        XCTAssertTrue(leftovers(service).isEmpty)
    }

    func testTheCatalogKeepsAnInProgressRecordThatStillHasAJob() async throws {
        let media = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let catalog = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: media)
        try await catalog.upsert(DeviceMediaRecord(key: "k1", kind: "audio", state: .downloading))
        try await catalog.upsert(DeviceMediaRecord(key: "k2", kind: "audio", state: .downloading))
        let reloaded = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: media)
        try await reloaded.load(keeping: ["k1|audio"])
        let kept = await reloaded.record(key: "k1", kind: "audio"), dropped = await reloaded.record(key: "k2", kind: "audio")
        XCTAssertEqual(kept?.state, .downloading)
        XCTAssertEqual(dropped?.state, .failed)
    }

    // MARK: 動画の結合

    func testUpgradeAudioToVideoRetiresOnlyManagedAudio() async throws {
        var fixture = Fixture(audio: try makeAudio(seconds: 2))
        fixture.video = try await makeVideo(seconds: 2)
        fixture.duration = 2
        let (service, _) = try environment(fixture)
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry, kind: "audio")
        _ = try await wait(service, key: key, kind: "audio", [.completed, .failed])
        let old = try XCTUnwrap(service.savedFile(key: key))
        service.save(entry: entry, kind: "video")
        _ = try await wait(service, key: key, kind: "video", [.completed, .failed])
        XCTAssertNotNil(service.savedFile(key: key, kind: "video"))
        XCTAssertTrue(service.covered(key: key, kind: "audio"))
        XCTAssertNil(service.savedFile(key: key))
        XCTAssertFalse(FileManager.default.fileExists(atPath: old.path))
    }

    func testAVideoSaveMergesWithoutReencodingAndAFailedMergeKeepsTheAudio() async throws {
        let audio = try makeAudio(seconds: 2), video = try await makeVideo(seconds: 2)
        var fixture = Fixture(audio: audio)
        fixture.video = video
        fixture.duration = 2
        let (service, _) = try environment(fixture)
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry, kind: "video")
        let record = try await wait(service, key: key, kind: "video", [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
        let file = try XCTUnwrap(service.savedFile(key: key, kind: "video"))
        let asset = AVURLAsset(url: file)
        let tracks = try await asset.load(.tracks)
        XCTAssertTrue(tracks.contains { $0.mediaType == .video } && tracks.contains { $0.mediaType == .audio })
        // 映像が壊れている場合：結合は失敗し、音声だけの保存は残る
        var broken = fixture
        broken.video = Data(repeating: 1, count: 4096)
        let other = directory.appendingPathComponent("second", isDirectory: true)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let (service2, _) = try environment(broken, root: other)
        await service2.start()
        service2.save(entry: entry, kind: "video")
        let failed = try await wait(service2, key: key, kind: "video", [.completed, .failed])
        XCTAssertEqual(failed.state, .failed)
        XCTAssertNil(service2.savedFile(key: key, kind: "video"))
        XCTAssertNotNil(service2.savedFile(key: key, kind: "audio"), "音声の保存は残る")
    }

    // MARK: 保存タブの表示と更新（v0.7.1）

    func testMuxedVideoRequiresBothAudioAndVideoTracks() async throws {
        let audio = try makeAudio(seconds: 2)
        let video = try await makeVideo(seconds: 2)
        let audioFile = directory.appendingPathComponent("mux-audio.m4a")
        let videoFile = directory.appendingPathComponent("mux-video.mp4")
        let muxedFile = directory.appendingPathComponent("muxed.mp4")
        try audio.write(to: audioFile)
        try video.write(to: videoFile)
        _ = try await MediaProcessor.mergeVideo(video: videoFile, audio: audioFile, output: muxedFile, expectedDuration: 2)
        var fixture = Fixture(audio: audio)
        fixture.duration = 2
        fixture.muxed = try Data(contentsOf: muxedFile)
        let (service, _) = try environment(fixture)
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry, kind: "video")
        let saved = try await wait(service, key: key, kind: "video", [.completed, .failed])
        XCTAssertEqual(saved.state, .completed, saved.message ?? "")

        fixture.muxed = audio // 音声だけをmuxed動画と偽った応答
        let root = directory.appendingPathComponent("invalid-muxed")
        let (invalid, _) = try environment(fixture, root: root)
        await invalid.start()
        invalid.save(entry: entry, kind: "video")
        let rejected = try await wait(invalid, key: key, kind: "video", [.completed, .failed])
        XCTAssertEqual(rejected.state, .failed)
        XCTAssertNil(invalid.savedFile(key: key, kind: "video"))
        XCTAssertTrue(leftovers(invalid).isEmpty)
    }

    func testClearingProblemsRemovesOnlyFailedAndCancelledRecords() async throws {
        let media = directory.appendingPathComponent("downloads", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        try Data([1]).write(to: media.appendingPathComponent("done.m4a"))
        let catalog = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: media)
        try await catalog.upsert(DeviceMediaRecord(key: "k1", kind: "audio", state: .failed))
        try await catalog.upsert(DeviceMediaRecord(key: "k2", kind: "video", state: .cancelled))
        try await catalog.upsert(DeviceMediaRecord(key: "k3", kind: "audio", state: .downloading))
        var done = DeviceMediaRecord(key: "k4", kind: "audio", state: .completed)
        done.fileName = "done.m4a"
        try await catalog.upsert(done)
        let removed = try await catalog.removeProblems()
        XCTAssertEqual(removed, 2)
        let failed = await catalog.record(key: "k1", kind: "audio"), cancelled = await catalog.record(key: "k2", kind: "video")
        let running = await catalog.record(key: "k3", kind: "audio"), saved = await catalog.record(key: "k4", kind: "audio")
        XCTAssertNil(failed)
        XCTAssertNil(cancelled)
        XCTAssertEqual(running?.state, .downloading)
        XCTAssertEqual(saved?.state, .completed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: media.appendingPathComponent("done.m4a").path), "保存したファイルは消さない")
    }

    func testAFailureIsNotShownForASongWhoseOtherFormatIsSavedAndExpiresAfterAWhile() async throws {
        let audio = try makeAudio(seconds: 2)
        let (service, catalog) = try environment(Fixture(audio: audio))
        try FileManager.default.createDirectory(at: service.directory, withIntermediateDirectories: true)
        try Data([1]).write(to: service.directory.appendingPathComponent("a.m4a"))
        var failedVideo = DeviceMediaRecord(key: "only-failed", kind: "video", state: .failed)
        failedVideo.message = "結合に失敗しました"
        try await catalog.upsert(failedVideo)
        failedVideo.key = "audio-saved"
        try await catalog.upsert(failedVideo)
        var saved = DeviceMediaRecord(key: "audio-saved", kind: "audio", state: .completed)
        saved.fileName = "a.m4a"
        saved.bytes = 1
        try await catalog.upsert(saved)
        await service.start()
        XCTAssertEqual(service.problemStatus(key: "only-failed"), "保存に失敗")
        XCTAssertNil(service.problemStatus(key: "audio-saved"), "もう一方の形式が保存済みなら、失敗を出さない")
        let record = try XCTUnwrap(service.record(key: "only-failed", kind: "video"))
        XCTAssertTrue(service.isRecentProblem(record))
        XCTAssertFalse(service.isRecentProblem(record, now: Date().addingTimeInterval(DownloadService.problemLifetime + 60)), "一定時間を過ぎた失敗は出さない")
        XCTAssertEqual(service.savedBytes, 1)
    }

    func testReloadClearsFailuresButKeepsSavedMedia() async throws {
        let audio = try makeAudio(seconds: 2)
        let (service, catalog) = try environment(Fixture(audio: audio))
        try FileManager.default.createDirectory(at: service.directory, withIntermediateDirectories: true)
        try Data([1]).write(to: service.directory.appendingPathComponent("a.m4a"))
        try await catalog.upsert(DeviceMediaRecord(key: "k-failed", kind: "audio", state: .failed))
        var saved = DeviceMediaRecord(key: "k-saved", kind: "audio", state: .completed)
        saved.fileName = "a.m4a"
        try await catalog.upsert(saved)
        await service.start()
        XCTAssertNotNil(service.record(key: "k-failed", kind: "audio"))
        await service.reload()
        XCTAssertNil(service.record(key: "k-failed", kind: "audio"), "更新で、失敗の記録は消える")
        XCTAssertNotNil(service.savedFile(key: "k-saved"), "保存済みは消えない")
    }

    // MARK: 受信が止まった取得の検知（v0.7.1）

    private func stalledJob(urls: [String]) throws -> (BackgroundTransfers, DownloadJob) {
        let jobs = directory.appendingPathComponent("stall-jobs", isDirectory: true), staging = directory.appendingPathComponent("stall-staging", isDirectory: true)
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let job = DownloadJob(id: "job-stalled", key: "bili:BV1sssssssss:p1", kind: "audio", title: "曲", quality: 0, duration: 2, layout: "dash", streams: [JobStream(urls: urls, size: 0, ext: "m4a")], createdAt: Date().timeIntervalSince1970)
        try JSONEncoder().encode(job).write(to: jobs.appendingPathComponent("job-stalled.json"))
        StubProtocol.install { _ in (404, Data()) }
        let transfers = BackgroundTransfers(configuration: StubProtocol.session().configuration, jobsDirectory: jobs, stagingRoot: staging)
        return (transfers, job)
    }

    func testAStalledTransferMovesToTheNextCandidateUrl() async throws {
        let (transfers, job) = try stalledJob(urls: ["https://upos.bilivideo.com/a/first", "https://upos.bilivideo.com/a/second"])
        let handled = await transfers.restartStalled(job.id, idleFor: 0)
        XCTAssertEqual(handled, 1)
        XCTAssertEqual(transfers.job(job.id)?.streams.first?.urlIndex, 1, "次の候補のURLで取り直す")
    }

    func testAStalledTransferWithNoCandidateLeftFailsWithADiagnosticAndNoUrl() async throws {
        let (transfers, job) = try stalledJob(urls: ["https://upos.bilivideo.com/a/only"])
        let handled = await transfers.restartStalled(job.id, idleFor: 0)
        XCTAssertEqual(handled, 1)
        guard case .failed(let text, let refused, let retryable) = try XCTUnwrap(transfers.status(of: job).first) else { return XCTFail("失敗として残るはず") }
        XCTAssertFalse(refused)
        XCTAssertTrue(retryable)
        XCTAssertTrue(text.contains("取得が進みません") && text.contains("候補 1/1"), text)
        XCTAssertFalse(text.contains("http") || text.contains("/a/only"), "診断の文にURL（パス・検索条件）を含めない: \(text)")
        XCTAssertTrue(text.contains("配信先 upos.bilivideo.com"), "原因の切り分けのため、ホスト名だけは出す: \(text)")
    }

    func testATransferThatIsStillMovingIsNotRestarted() async throws {
        let (transfers, job) = try stalledJob(urls: ["https://upos.bilivideo.com/a/first", "https://upos.bilivideo.com/a/second"])
        let handled = await transfers.restartStalled(job.id, idleFor: 3600)
        XCTAssertEqual(handled, 0)
        XCTAssertEqual(transfers.job(job.id)?.streams.first?.urlIndex, 0)
    }

    // MARK: 画質の選択とオフライン用データの一括削除（v0.7.1）

    func testTheChosenHeightIsSentToThePlayUrlRequest() async throws {
        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio))
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry, kind: "video", height: 360) // 映像の配信がない合成データなので失敗するが、要求は送られる
        _ = try await wait(service, key: key, kind: "video", [.completed, .failed])
        let play = StubProtocol.requests.first { $0.url?.path.hasSuffix("/playurl") == true }
        let query = URLComponents(url: try XCTUnwrap(play?.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first { $0.name == "qn" }?.value, "16", "360p は qn=16")
        XCTAssertTrue(DownloadService.heightChoices.contains(DownloadService.preferredHeight))
    }

    /// 曲の追加：通信に失敗したあとは、次の確認で曲名を取り直す。拒否・制限されたあとは、もう要求を送らない。
    func testAddingSongsAsksForTitlesAgainAfterAFailureButNotAfterARefusal() async throws {
        let (service, _) = try environment(Fixture(audio: Data()))
        await service.start()
        let store = LibraryStore(core: try SharedCore(bundle: Bundle(for: SharedCore.self)), directory: directory)
        await store.load()
        let list = try XCTUnwrap(store.document?.playlists.first?.id)
        let info: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "title": "テスト曲", "duration": 4, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 4]]]]
        let body = try JSONSerialization.data(withJSONObject: info)
        func answer(_ status: Int) { StubProtocol.install { $0.url?.path == "/x/web-interface/view" ? (status, body) : (404, Data()) } }

        let model = AddSongModel(store: store, downloads: service, text: "BV1aaaaaaaaa")
        answer(500)
        await model.check(listId: list)
        XCTAssertEqual(model.items.first?.known, false)
        XCTAssertNotNil(model.problem, "取得できなかったことを知らせる")
        answer(200)
        await model.check(listId: list)
        XCTAssertEqual(model.items.first?.title, "テスト曲")
        XCTAssertNil(model.problem)

        let stopped = AddSongModel(store: store, downloads: service, text: "BV1aaaaaaaaa")
        answer(429)
        await stopped.check(listId: list)
        XCTAssertNotNil(stopped.problem)
        answer(200)
        await stopped.check(listId: list)
        XCTAssertTrue(StubProtocol.requests.isEmpty, "制限されたら、続けて要求を送らない")
        XCTAssertNotNil(stopped.problem)
    }

    func testRemovingAllOfflineDataDeletesOnlyTheRecordedFilesAndKeepsTheRest() async throws {
        let audio = try makeAudio(seconds: 2)
        let (service, catalog) = try environment(Fixture(audio: audio))
        try FileManager.default.createDirectory(at: service.directory, withIntermediateDirectories: true)
        try Data([1, 2, 3]).write(to: service.directory.appendingPathComponent("a.m4a"))
        try Data([4, 5]).write(to: service.directory.appendingPathComponent("b.mp4"))
        try Data([9]).write(to: service.directory.appendingPathComponent("not-managed.txt"))
        var first = DeviceMediaRecord(key: "k1", kind: "audio", state: .completed)
        first.fileName = "a.m4a"; first.bytes = 3
        var second = DeviceMediaRecord(key: "k1", kind: "video", state: .completed)
        second.fileName = "b.mp4"; second.bytes = 2
        try await catalog.upsert(first)
        try await catalog.upsert(second)
        try await catalog.upsert(DeviceMediaRecord(key: "k2", kind: "audio", state: .failed))
        await service.start()
        let result = await service.removeAllOffline()
        XCTAssertEqual(result?.count, 2)
        XCTAssertEqual(result?.bytes, 5)
        XCTAssertNil(service.savedFile(key: "k1", kind: "audio"))
        XCTAssertNil(service.savedFile(key: "k1", kind: "video"))
        XCTAssertNil(service.record(key: "k1", kind: "audio"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: service.directory.appendingPathComponent("a.m4a").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: service.directory.appendingPathComponent("b.mp4").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: service.directory.appendingPathComponent("not-managed.txt").path), "記録にないファイルは消さない")
        XCTAssertNotNil(service.record(key: "k2", kind: "audio"), "失敗の記録など、保存済み以外は触れない")
        XCTAssertEqual(service.savedBytes, 0)
    }

    func testStillImageVideoFallsBackToAudioAndCachesResultWhileSingleVideoSaveBypasses() async throws {
        let audio = try makeAudio(seconds: 4)
        let video = try await makeVideo(seconds: 4)
        let (service, _) = try environment(Fixture(audio: audio, video: video, duration: 4))
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 4, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 4]]]]
        let play: [String: Any] = [
            "code": 0,
            "data": [
                "dash": [
                    "audio": [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": "https://upos.bilivideo.com/a/30280.m4s", "size": audio.count]],
                    "video": [
                        ["id": 16, "height": 360, "bandwidth": 200000, "codecs": "avc1.64001e", "baseUrl": "https://upos.bilivideo.com/v/360.m4s", "size": video.count, "segment_base": ["initialization": "0-100", "index_range": "101-200"]],
                        ["id": 64, "height": 720, "bandwidth": 500000, "codecs": "avc1.640028", "baseUrl": "https://upos.bilivideo.com/v/64.m4s", "size": video.count, "segment_base": ["initialization": "0-100", "index_range": "101-200"]]
                    ]
                ],
                "timelength": 4000
            ]
        ]
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"): return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", let media) where media.hasPrefix("/a/"): return (200, audio)
            case ("upos.bilivideo.com", let media) where media.hasPrefix("/v/"): return (200, video)
            default: return (404, Data())
            }
        }

        let lock = NSLock()
        nonisolated(unsafe) var detectorCalls = 0
        nonisolated(unsafe) var observedHeight = 0
        service.stillImageDetector = { probe, _, _ in
            lock.withLock {
                detectorCalls += 1
                observedHeight = probe.height
            }
            return true
        }

        await service.start()
        let key = try await requireKey(service)
        // 1) 一括・自動保存相当（audioForStillVideo: true）→ 1枚絵判定で音声（M4A）にフォールバック
        service.saveAll(entries: [entry], kind: "video", height: 720, audioForStillVideo: true)
        let audioRec = try await wait(service, key: key, kind: "audio", [.completed, .failed])
        XCTAssertEqual(audioRec.state, .completed, audioRec.message ?? "")
        XCTAssertNil(service.savedFile(key: key, kind: "video"), "映像はダウンロードされない")
        XCTAssertNotNil(service.savedFile(key: key, kind: "audio"), "音声（M4A）で保存される")
        XCTAssertEqual(service.stillImageCache.value(for: key), true)
        XCTAssertEqual(lock.withLock { detectorCalls }, 1)
        XCTAssertEqual(lock.withLock { observedHeight }, 360, "最低画質（360p）の probeVideo を判定に使う")
        XCTAssertTrue(service.covered(key: key, kind: "video", audioForStillVideo: true), "キャッシュ済み1枚絵＋音声保存済みはカバー済み")
        XCTAssertFalse(service.covered(key: key, kind: "video", audioForStillVideo: false), "個別動画保存ではカバー済み扱いにしない")
        XCTAssertFalse(StubProtocol.requests.contains { ($0.url?.path ?? "").hasPrefix("/v/") }, "1枚絵判定時は映像本体を取得しない")

        // 2) 個別1曲の動画保存（audioForStillVideo: false）→ 1枚絵でも判定をバイパスして動画保存可能
        service.save(entry: entry, kind: "video", height: 720, audioForStillVideo: false)
        let videoRec = try await wait(service, key: key, kind: "video", [.completed, .failed])
        XCTAssertEqual(videoRec.state, .completed, videoRec.message ?? "")
        XCTAssertNotNil(service.savedFile(key: key, kind: "video"))
        XCTAssertEqual(lock.withLock { detectorCalls }, 1, "個別保存では1枚絵判定を呼ばない")
    }

    func testFiftyQueuedDownloadsRespectBoundedConcurrencyAndAcceptMidFlightAdditions() async throws {
        let audio = try makeAudio(seconds: 1)
        let (service, _) = try environment(Fixture(audio: audio, duration: 1))
        service.maxConcurrentDownloads = 4
        service.interStartDelayNanoseconds = 0
        service.stallWatchdogIntervalNanoseconds = 0

        let entries: [EntryItem] = (1...50).map { i in
            let bvid = String(format: "BV1q%08d", i)
            return EntryItem(id: "e-\(i)", title: "曲\(i)", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/\(bvid)/")
        }
        let lock = NSLock()
        nonisolated(unsafe) var currentMedia = 0
        nonisolated(unsafe) var peakMedia = 0

        StubProtocol.install { request in
            let path = request.url?.path ?? ""
            let query = request.url?.query ?? ""
            switch (request.url?.host, path) {
            case ("api.bilibili.com", "/x/web-interface/view"):
                let bvid = query.split(separator: "&").first(where: { $0.hasPrefix("bvid=") }).map { String($0.dropFirst(5)) } ?? "BV1q00000001"
                let view: [String: Any] = ["code": 0, "data": ["bvid": bvid, "aid": 1, "duration": 1, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 1]]]]
                return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"):
                let bvid = query.split(separator: "&").first(where: { $0.hasPrefix("bvid=") }).map { String($0.dropFirst(5)) } ?? "BV1q00000001"
                let play: [String: Any] = ["code": 0, "data": ["dash": ["audio": [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": "https://upos.bilivideo.com/a/\(bvid).m4s", "size": audio.count]], "video": [Any]()], "timelength": 1000]]
                return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", let media) where media.hasPrefix("/a/"):
                lock.withLock {
                    currentMedia += 1
                    if currentMedia > peakMedia { peakMedia = currentMedia }
                }
                Thread.sleep(forTimeInterval: 0.015)
                lock.withLock { currentMedia -= 1 }
                return (200, audio)
            default:
                return (404, Data())
            }
        }

        await service.start()
        _ = await service.refreshKeys(entries: entries)
        // 先に30曲を投入し、進行中に追加20曲がなだれ込んでくる状況を再現
        service.saveAll(entries: Array(entries.prefix(30)), kind: "audio")
        try await Task.sleep(nanoseconds: 20_000_000)
        service.saveAll(entries: Array(entries.dropFirst(30)), kind: "audio")

        let deadline = Date().addingTimeInterval(60)
        var maxObservedActive = 0
        while Date() < deadline {
            maxObservedActive = max(maxObservedActive, service.activeDownloadCount)
            let doneCount = entries.filter { service.savedFile(key: "bili:\(String(format: "BV1q%08d", Int($0.id.dropFirst(2)) ?? 0)):p1", kind: "audio") != nil }.count
            if doneCount == 50 && service.batch == nil && service.queuedDownloadCount == 0 { break }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        for i in 1...50 {
            let key = "bili:\(String(format: "BV1q%08d", i)):p1"
            XCTAssertNotNil(service.savedFile(key: key, kind: "audio"), "曲\(i) が取りこぼされず完了していること")
        }
        XCTAssertLessThanOrEqual(maxObservedActive, 4, "同時進行数は上限4曲を超えない")
        XCTAssertLessThanOrEqual(lock.withLock { peakMedia }, 4, "配信先への同時ストリームも上限内に収まる")
        XCTAssertNil(service.batch)
        XCTAssertEqual(service.queuedDownloadCount, 0)
    }

    func testARefusalWhileFetchingAThumbnailStopsTheWaitingSongsAndSaysWhy() async throws {
        let (service, _) = try environment(Fixture(audio: try makeAudio(seconds: 1)))
        await service.start()
        service.stopBatchAfterRefusal()
        XCTAssertNil(service.message, "待っている曲がなければ、知らせない")
        let entries = (1...6).map { EntryItem(id: "w\($0)", title: "曲\($0)", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/\(String(format: "BV1q%08d", $0))/") }
        service.saveAll(entries: entries, kind: "audio")
        service.stopBatchAfterRefusal()
        XCTAssertTrue(service.message?.contains("制限の応答") == true, service.message ?? "")
        let deadline = Date().addingTimeInterval(10)
        while service.batch != nil, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertNil(service.batch)
        XCTAssertEqual(service.queuedDownloadCount, 0)
        XCTAssertTrue(service.records.isEmpty, "止めたあとに、新しい保存を始めない")
    }

    func test480pQualityUsesQn32AndHevcMergeFailureFallsBackToH264() async throws {
        XCTAssertEqual(DownloadService.heightChoices, [360, 480, 720, 1080])
        let prevHevc = UserDefaults.standard.object(forKey: "downloadPreferHEVC")
        defer {
            if let prevHevc { UserDefaults.standard.set(prevHevc, forKey: "downloadPreferHEVC") }
            else { UserDefaults.standard.removeObject(forKey: "downloadPreferHEVC") }
        }
        UserDefaults.standard.removeObject(forKey: "downloadPreferHEVC")
        XCTAssertFalse(DownloadService.preferHEVCEnabled, "HEVC優先の初期値はオフ")
        UserDefaults.standard.set(true, forKey: "downloadPreferHEVC")
        XCTAssertTrue(DownloadService.preferHEVCEnabled)

        let audio = try makeAudio(seconds: 2)
        let video = try await makeVideo(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio, video: video, duration: 2))
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 2, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 2]]]]
        let play: [String: Any] = [
            "code": 0,
            "data": [
                "dash": [
                    "audio": [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": "https://upos.bilivideo.com/a/30280.m4s", "size": audio.count]],
                    "video": [
                        ["id": 32, "height": 480, "bandwidth": 250000, "codecs": "avc1.64001f", "baseUrl": "https://upos.bilivideo.com/v/480-avc.m4s", "size": video.count],
                        ["id": 32, "height": 480, "bandwidth": 140000, "codecs": "hev1.1.6.L93.90", "baseUrl": "https://upos.bilivideo.com/v/480-hevc.m4s", "size": 16]
                    ]
                ],
                "timelength": 2000
            ]
        ]
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"): return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", "/a/30280.m4s"): return (200, audio)
            case ("upos.bilivideo.com", "/v/480-hevc.m4s"): return (200, Data(repeating: 0, count: 16)) // 不正HEVC → H.264へ自動フォールバック
            case ("upos.bilivideo.com", "/v/480-avc.m4s"): return (200, video)
            default: return (404, Data())
            }
        }

        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry, kind: "video", height: 480)
        let record = try await wait(service, key: key, kind: "video", [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
        XCTAssertEqual(record.quality, 480)
        let playQueries = StubProtocol.requests.filter { $0.url?.path == "/x/player/playurl" }.compactMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false)?.queryItems }
        XCTAssertTrue(playQueries.contains { items in items.first { $0.name == "qn" }?.value == "32" }, "480p指定は qn=32 を送信する")
        XCTAssertTrue(StubProtocol.requests.contains { $0.url?.path == "/v/480-hevc.m4s" }, "HEVC優先オン時はまずHEVCストリームを選ぶ")
        XCTAssertTrue(StubProtocol.requests.contains { $0.url?.path == "/v/480-avc.m4s" }, "HEVC結合失敗時は自動でH.264へフォールバックして完了する")
        XCTAssertEqual(record.codec, "h264")
        XCTAssertTrue(record.codecNote?.contains("HEVCを結合できず") == true, record.codecNote ?? "理由なし")
    }

    /// 本物のHEVC（x265で作った合成映像。Bilibiliの配信と同じ分割mp4・hvc1）。
    private func hevcVideo() throws -> Data {
        try Data(contentsOf: XCTUnwrap(Bundle(for: DownloadTests.self).url(forResource: "hevc-dash", withExtension: "mp4")))
    }

    func testRealHevcStreamMergesWithoutReencodingForBothSampleEntryTags() async throws {
        let original = try hevcVideo(), audio = directory.appendingPathComponent("a.m4a")
        try makeAudio(seconds: 3).write(to: audio)
        let tag = try XCTUnwrap(original.range(of: Data("hvc1".utf8)))
        for name in ["hvc1", "hev1"] {
            var data = original
            data.replaceSubrange(tag, with: Data(name.utf8))
            let video = directory.appendingPathComponent("\(name).mp4"), output = directory.appendingPathComponent("\(name)-out.mp4")
            try data.write(to: video)
            let duration = try await MediaProcessor.mergeVideo(video: video, audio: audio, output: output, expectedDuration: 3)
            XCTAssertEqual(duration, 3, accuracy: 0.3, name)
            let codec = await MediaProcessor.videoCodec(of: output)
            XCTAssertEqual(codec, "hevc", name)
        }
    }

    func testPlayerShowsTheQualityReadFromTheVideoFile() async throws {
        let file = directory.appendingPathComponent("quality.mp4")
        try hevcVideo().write(to: file)
        let quality = await VideoQuality.load(file)
        XCTAssertEqual(quality?.text, "180p・HEVC")
        let missing = await VideoQuality.load(directory.appendingPathComponent("none.mp4"))
        XCTAssertNil(missing)
        let sizes: [(Double, Double, Int)] = [(1280, 720, 720), (720, 1280, 720), (1280, 536, 720), (960, 720, 720), (852, 480, 480), (640, 360, 360), (1920, 1080, 1080)]
        for (width, height, expected) in sizes {
            XCTAssertEqual(VideoQuality.nominalHeight(width: width, height: height), expected, "\(width)x\(height)")
        }
    }

    func testHevcIsKeptWhenOnlyTheSavedAudioCouldNotBeReused() async throws {
        let previous = UserDefaults.standard.object(forKey: "downloadPreferHEVC")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "downloadPreferHEVC") }
            else { UserDefaults.standard.removeObject(forKey: "downloadPreferHEVC") }
        }
        UserDefaults.standard.set(true, forKey: "downloadPreferHEVC")
        let audio = try makeAudio(seconds: 3), hevc = try hevcVideo()
        let (service, _) = try environment(Fixture(audio: audio, duration: 3))
        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry, kind: "audio")
        _ = try await wait(service, key: key, kind: "audio", [.completed])
        let savedAudio = try XCTUnwrap(service.savedFile(key: key))
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 3, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 3]]]]
        let videos: [[String: Any]] = [["id": 32, "height": 480, "bandwidth": 140000, "codecs": "hvc1.1.6.L120.90", "baseUrl": "https://upos.bilivideo.com/v/hevc.m4s", "size": hevc.count]]
        let audios: [[String: Any]] = [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": "https://upos.bilivideo.com/a/a.m4s", "size": audio.count]]
        let play: [String: Any] = ["code": 0, "data": ["dash": ["audio": audios, "video": videos], "timelength": 3000] as [String: Any]]
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"): return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", "/a/a.m4s"): return (200, audio)
            case ("upos.bilivideo.com", "/v/hevc.m4s"):
                try? FileManager.default.removeItem(at: savedAudio) // 映像の取得中に、使う予定の保存音声がなくなった
                return (200, hevc)
            default: return (404, Data())
            }
        }
        service.save(entry: entry, kind: "video", height: 480)
        let record = try await wait(service, key: key, kind: "video", [.completed, .failed])
        XCTAssertEqual(record.state, .completed, record.message ?? "")
        XCTAssertEqual(record.codec, "hevc", record.codecNote ?? "理由なし")
        XCTAssertNil(record.codecNote)
    }

    func testSavedVideoRecordsItsActualCodecAndWhyHevcWasNotUsed() async throws {
        let previous = UserDefaults.standard.object(forKey: "downloadPreferHEVC")
        defer {
            if let previous { UserDefaults.standard.set(previous, forKey: "downloadPreferHEVC") }
            else { UserDefaults.standard.removeObject(forKey: "downloadPreferHEVC") }
        }
        let audio = try makeAudio(seconds: 3), avc = try await makeVideo(seconds: 3), hevc = try hevcVideo()
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 3, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 3]]]]
        // （HEVC優先, HEVCの配信, 期待する形式, 期待する画質, 理由に含まれる文）。指定はどれも720p
        let cases: [(Bool, String, String, Int, String?)] = [
            (true, "ok", "hevc", 720, nil),
            (false, "ok", "h264", 720, nil),
            (true, "none", "h264", 480, "HEVCの配信がないため、480pのH.264"),
            (true, "broken", "h264", 480, "HEVCを結合できず、480pのH.264")
        ]
        for (index, item) in cases.enumerated() {
            let (prefer, offered, expected, quality, note) = item
            UserDefaults.standard.set(prefer, forKey: "downloadPreferHEVC")
            let (service, _) = try environment(Fixture(audio: audio), root: directory.appendingPathComponent("case-\(index)", isDirectory: true))
            let hevcBody = offered == "broken" ? Data(repeating: 0, count: 16) : hevc
            var videos: [[String: Any]] = [
                ["id": 32, "height": 480, "bandwidth": 250000, "codecs": "avc1.64001f", "baseUrl": "https://upos.bilivideo.com/v/avc.m4s", "size": avc.count],
                ["id": 64, "height": 720, "bandwidth": 500000, "codecs": "avc1.64001f", "baseUrl": "https://upos.bilivideo.com/v/avc.m4s", "size": avc.count]
            ]
            if offered != "none" { videos.append(["id": 64, "height": 720, "bandwidth": 300000, "codecs": "hvc1.1.6.L120.90", "baseUrl": "https://upos.bilivideo.com/v/hevc.m4s", "size": hevcBody.count]) }
            let audios: [[String: Any]] = [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": "https://upos.bilivideo.com/a/a.m4s", "size": audio.count]]
            let play: [String: Any] = ["code": 0, "data": ["dash": ["audio": audios, "video": videos], "timelength": 3000] as [String: Any]]
            StubProtocol.install { request in
                switch (request.url?.host, request.url?.path ?? "") {
                case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
                case ("api.bilibili.com", "/x/player/playurl"): return (200, try! JSONSerialization.data(withJSONObject: play))
                case ("upos.bilivideo.com", "/a/a.m4s"): return (200, audio)
                case ("upos.bilivideo.com", "/v/hevc.m4s"): return (200, hevcBody)
                case ("upos.bilivideo.com", "/v/avc.m4s"): return (200, avc)
                default: return (404, Data())
                }
            }
            await service.start()
            let key = try await requireKey(service)
            service.save(entry: entry, kind: "video", height: 720)
            let record = try await wait(service, key: key, kind: "video", [.completed, .failed])
            XCTAssertEqual(record.state, .completed, record.message ?? "")
            XCTAssertEqual(record.quality, quality, "\(index)")
            XCTAssertEqual(record.codec, expected, "\(index): \(record.codecNote ?? "理由なし")")
            if let note { XCTAssertTrue(record.codecNote?.contains(note) == true, "\(index): \(record.codecNote ?? "理由なし")") }
            else { XCTAssertNil(record.codecNote, "\(index)") }
        }
    }

    private func playlist(_ entries: [EntryItem]) throws -> LibraryDocument {
        let list = try JSONDecoder().decode(PlaylistItem.self, from: Data(#"{"id":"p","name":"リスト","childIds":[],"entries":[]}"#.utf8))
        var filled = list
        filled.entries = entries
        return LibraryDocument(rootPlaylistIds: ["p"], playlists: [filled], activePlaylistId: "p")
    }

    func testUnreferencedDownloadsAreFoundAndRemovedWithoutTouchingUsedPlayingOrUnknownFiles() async throws {
        let (service, catalog) = try environment(Fixture(audio: Data([1])))
        try FileManager.default.createDirectory(at: service.directory, withIntermediateDirectories: true)
        let used = try await requireKey(service)
        for (key, kind, name) in [(used, "audio", "used.m4a"), ("bili:BV1bbbbbbbbb:p1", "audio", "gone.m4a"), ("bili:BV1bbbbbbbbb:p1", "video", "gone.mp4"), ("bili:BV1ccccccccc:p2", "audio", "playing.m4a"), ("strange", "audio", "strange.m4a")] {
            try Data([1, 2, 3]).write(to: service.directory.appendingPathComponent(name))
            var record = DeviceMediaRecord(key: key, kind: kind, state: .completed)
            record.fileName = name; record.bytes = 3
            try await catalog.upsert(record)
        }
        try Data([9]).write(to: service.directory.appendingPathComponent("not-managed.txt"))
        service.inUseFileNames = { ["playing.m4a"] }
        await service.start()
        let document = try playlist([entry])

        let unknown = await service.unreferencedDownloads(in: nil)
        XCTAssertNil(unknown, "曲の一覧がなければ何も対象にしない")
        let broken = await service.unreferencedDownloads(in: try playlist([entry, EntryItem(id: "x", title: "x", type: "bilibili", fileName: nil, url: "https://example.com/")]))
        XCTAssertNil(broken, "キーを求められない曲があれば何も対象にしない")

        let first = await service.unreferencedDownloads(in: document)
        let found = try XCTUnwrap(first)
        XCTAssertEqual(found, DownloadService.Unreferenced(keys: ["bili:BV1bbbbbbbbb:p1"], count: 2, bytes: 6))
        let removed = await service.removeUnreferenced(found, document: { document })
        XCTAssertEqual(removed?.count, 2)
        XCTAssertEqual(removed?.bytes, 6)
        for name in ["gone.m4a", "gone.mp4"] { XCTAssertFalse(FileManager.default.fileExists(atPath: service.directory.appendingPathComponent(name).path)) }
        for name in ["used.m4a", "playing.m4a", "strange.m4a", "not-managed.txt"] { XCTAssertTrue(FileManager.default.fileExists(atPath: service.directory.appendingPathComponent(name).path), name) }
    }

    func testUnreferencedThumbnailsAreRemovedButUsedPlayingAndUnknownImagesAreKept() async throws {
        let (service, catalog) = try environment(Fixture(audio: Data([1])))
        let covers = directory.appendingPathComponent("art/thumbnails", isDirectory: true)
        let artwork = ArtworkStore(directory: covers)
        service.artwork = artwork
        try FileManager.default.createDirectory(at: service.directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let used = try await requireKey(service)
        let gone = "bili:BV1bbbbbbbbb:p1", playing = "bili:BV1ccccccccc:p2", oldAv = "bili-av:123:p1"
        for key in [used, gone, playing, oldAv, "local:keep.mp4", "local:gone.mp4"] { try Data([1, 2]).write(to: artwork.coverFile(key)) }
        let unknown = covers.appendingPathComponent("my-photo.jpg")
        try Data([9]).write(to: unknown)
        for (key, name) in [(gone, "gone.m4a"), (playing, "playing.m4a")] {
            try Data([1, 2, 3]).write(to: service.directory.appendingPathComponent(name))
            var record = DeviceMediaRecord(key: key, kind: "audio", state: .completed)
            record.fileName = name; record.bytes = 3
            try await catalog.upsert(record)
        }
        service.inUseFileNames = { ["playing.m4a"] }
        await service.start()
        artwork.remember(ArtworkStore.Pick(found: .person), for: gone)
        let document = try playlist([entry, EntryItem(id: "l", title: "l", type: "local", fileName: "keep.mp4", url: nil)])

        let first = await service.unreferencedDownloads(in: document)
        let found = try XCTUnwrap(first)
        XCTAssertEqual(found.keys, [gone])
        XCTAssertEqual(found.images, Set([gone, oldAv, "local:gone.mp4"].map { ArtworkStore.name($0) }))
        XCTAssertEqual(found.imageBytes, 6)
        let removed = await service.removeUnreferenced(found, document: { document })
        XCTAssertEqual(removed?.count, 1)
        XCTAssertEqual(removed?.images, 3)
        XCTAssertEqual(removed?.imageBytes, 6)
        for key in [gone, oldAv, "local:gone.mp4"] { XCTAssertFalse(artwork.hasCover(for: key), key) }
        for key in [used, playing, "local:keep.mp4"] { XCTAssertTrue(artwork.hasCover(for: key), key) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: unknown.path))
        try Data([1]).write(to: artwork.coverFile(gone))
        XCTAssertFalse(artwork.isJudged(gone, hasVideo: false), "取り直した画像を、評価済みとして扱わない")
    }

    func testThumbnailsOfDownloadsThatRemainAreKeptEvenWhenTheirKeyUsesAnOlderAlias() async throws {
        let (service, catalog) = try environment(Fixture(audio: Data([1])), aliases: [["aid": "123", "bvid": "BV1ddddddddd"]])
        let covers = directory.appendingPathComponent("art/thumbnails", isDirectory: true)
        let artwork = ArtworkStore(directory: covers)
        service.artwork = artwork
        try FileManager.default.createDirectory(at: service.directory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let recordKey = "bili-av:123:p1", imageKey = "bili:BV1ddddddddd:p1"
        try Data([1, 2]).write(to: artwork.coverFile(imageKey))
        try Data([1, 2, 3]).write(to: service.directory.appendingPathComponent("a.m4a"))
        var record = DeviceMediaRecord(key: recordKey, kind: "audio", state: .completed)
        record.fileName = "a.m4a"; record.bytes = 3
        try await catalog.upsert(record)
        await service.start()
        let document = try playlist([entry])

        let first = await service.unreferencedDownloads(in: document)
        XCTAssertEqual(first?.keys, [recordKey])
        XCTAssertEqual(first?.images, [ArtworkStore.name(imageKey)])
        let remaining = await service.unreferencedDownloads(in: document, keepingSavedImages: true)
        XCTAssertEqual(remaining?.images, [], "保存データが消えずに残ったら、画像も残す")
        service.inUseFileNames = { ["a.m4a"] }
        let playing = await service.unreferencedDownloads(in: document)
        XCTAssertEqual(playing, DownloadService.Unreferenced(), "再生中の曲は、キーの表記が違っても画像を残す")
    }

    func testSongAddedBackAfterConfirmationIsNotRemoved() async throws {
        let (service, catalog) = try environment(Fixture(audio: Data([1])))
        try FileManager.default.createDirectory(at: service.directory, withIntermediateDirectories: true)
        let key = try await requireKey(service)
        try Data([1]).write(to: service.directory.appendingPathComponent("a.m4a"))
        var record = DeviceMediaRecord(key: key, kind: "audio", state: .completed)
        record.fileName = "a.m4a"; record.bytes = 1
        try await catalog.upsert(record)
        await service.start()
        let empty = try playlist([]), restored = try playlist([entry])
        let first = await service.unreferencedDownloads(in: empty)
        let found = try XCTUnwrap(first)
        XCTAssertEqual(found.count, 1)
        let removed = await service.removeUnreferenced(found, document: { restored })
        XCTAssertEqual(removed?.count, 0)
        XCTAssertNotNil(service.savedFile(key: key))
    }

    func testSaveButtonsAlwaysReactAndWaitingSongsAreVisibleAndCancellable() async throws {
        let audio = try makeAudio(seconds: 1)
        let (service, _) = try environment(Fixture(audio: audio, duration: 1))
        service.maxConcurrentDownloads = 1
        service.interStartDelayNanoseconds = 0
        service.stallWatchdogIntervalNanoseconds = 0
        let gate = DispatchSemaphore(value: 0)
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 1, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 1]]]]
        // 1曲目を配信情報の確認で止めておき、後の曲を待たせる
        StubProtocol.install { request in
            if request.url?.path == "/x/web-interface/view" { _ = gate.wait(timeout: .now() + 20); return (200, try! JSONSerialization.data(withJSONObject: view)) }
            return (404, Data())
        }
        defer { for _ in 0..<10 { gate.signal() } }
        await service.start()
        func song(_ id: String) -> EntryItem { EntryItem(id: id, title: id, type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1\(String(repeating: id, count: 9))/") }
        func notice(containing text: String) async throws {
            let end = Date().addingTimeInterval(10)
            while Date() < end { if service.saveNotice?.text.contains(text) == true { return }; try await Task.sleep(nanoseconds: 20_000_000) }
            XCTFail("「\(text)」の知らせが出ない: \(service.saveNotice?.text ?? "なし")")
        }
        service.save(entry: song("a"), kind: "audio")
        try await notice(containing: "音声の保存を始めました")
        let end = Date().addingTimeInterval(10)
        while service.queuedDownloadCount > 0, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        service.save(entry: song("b"), kind: "video")
        try await notice(containing: "動画を保存待ちに追加しました（1番目）")
        service.save(entry: song("b"), kind: "video")
        try await notice(containing: "すでに保存待ち")
        service.save(entry: song("a"), kind: "audio")
        try await notice(containing: "すでに保存中")
        service.save(entry: song("c"), kind: "audio")
        try await notice(containing: "（2番目）")
        XCTAssertEqual(service.downloadQueue.map(\.entry.id), ["b", "c"])
        let first = try XCTUnwrap(service.downloadQueue.first)
        XCTAssertTrue(service.isWaiting(key: first.key, kind: "video"))
        service.cancel(key: first.key, kind: "video")
        XCTAssertEqual(service.downloadQueue.map(\.entry.id), ["c"])
        service.cancelWaiting()
        XCTAssertTrue(service.downloadQueue.isEmpty)
        XCTAssertEqual(service.activeDownloadCount, 1, "保存中のものは続ける")
        service.cancelAll()
    }

    func testHevcFallbackThatCannotStartStillKeepsAudio() async throws {
        let prevHevc = UserDefaults.standard.object(forKey: "downloadPreferHEVC")
        defer {
            if let prevHevc { UserDefaults.standard.set(prevHevc, forKey: "downloadPreferHEVC") }
            else { UserDefaults.standard.removeObject(forKey: "downloadPreferHEVC") }
        }
        UserDefaults.standard.set(true, forKey: "downloadPreferHEVC")

        let audio = try makeAudio(seconds: 2)
        let (service, _) = try environment(Fixture(audio: audio, duration: 2))
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 2, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 2]]]]
        let audios: [[String: Any]] = [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": "https://upos.bilivideo.com/a/30280.m4s", "size": audio.count]]
        let videos: [[String: Any]] = [["id": 64, "height": 720, "bandwidth": 140000, "codecs": "hvc1.1.6.L120.90", "baseUrl": "https://upos.bilivideo.com/v/720-hevc.m4s", "size": 16]]
        let play: [String: Any] = ["code": 0, "data": ["dash": ["audio": audios, "video": videos], "timelength": 2000]]
        let refused: [String: Any] = ["code": -403, "message": "denied"]
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"):
                // 1回目はHEVCの配信先を返し、H.264での取り直し（2回目以降）は失敗させる
                let count = StubProtocol.requests.filter { $0.url?.path == "/x/player/playurl" }.count
                return (200, try! JSONSerialization.data(withJSONObject: count <= 1 ? play : refused))
            case ("upos.bilivideo.com", "/a/30280.m4s"): return (200, audio)
            case ("upos.bilivideo.com", "/v/720-hevc.m4s"): return (200, Data(repeating: 0, count: 16))
            default: return (404, Data())
            }
        }

        await service.start()
        let key = try await requireKey(service)
        service.save(entry: entry, kind: "video", height: 720)
        let saved = try await wait(service, key: key, kind: "audio", [.completed])
        XCTAssertNotNil(saved.fileName)
        XCTAssertEqual(service.record(key: key, kind: "video")?.state, .failed)
    }

    func testNormalizeHevcBoxTagRewritesValidHev1ToHvc1AndIgnoresInvalidOrAvc() throws {
        func box(_ type: String, payload: Data) -> Data {
            var out = Data()
            var size = UInt32(8 + payload.count).bigEndian
            out.append(Data(bytes: &size, count: 4))
            out.append(type.data(using: .isoLatin1)!)
            out.append(payload)
            return out
        }
        func makeMp4(codec: String, hvcCNumArrays: UInt8?) -> Data {
            var samplePayload = Data(repeating: 0, count: 78)
            if let numArrays = hvcCNumArrays {
                var hvcCPayload = Data(repeating: 0, count: 23)
                hvcCPayload[22] = numArrays
                samplePayload.append(box("hvcC", payload: hvcCPayload))
            }
            var stsdPayload = Data(repeating: 0, count: 8)
            stsdPayload[7] = 1 // entry_count = 1
            stsdPayload.append(box(codec, payload: samplePayload))
            let stbl = box("stbl", payload: box("stsd", payload: stsdPayload))
            let minf = box("minf", payload: stbl)
            let mdia = box("mdia", payload: minf)
            let trak = box("trak", payload: mdia)
            let moov = box("moov", payload: trak)
            return box("ftyp", payload: Data("isom".utf8)) + moov
        }

        // 1) 有効な hvcC を持つ hev1 → hvc1 へ書き換わる
        let validHev1 = directory.appendingPathComponent("valid-hev1.mp4")
        try makeMp4(codec: "hev1", hvcCNumArrays: 3).write(to: validHev1)
        XCTAssertTrue(MediaProcessor.normalizeHevcBoxTagIfNeeded(at: validHev1))
        let patched = try Data(contentsOf: validHev1)
        XCTAssertNotNil(patched.range(of: Data("hvc1".utf8)))
        XCTAssertNil(patched.range(of: Data("hev1".utf8)))
        XCTAssertFalse(MediaProcessor.normalizeHevcBoxTagIfNeeded(at: validHev1), "すでに hvc1 なら再書き込みしない")

        // 2) numOfArrays == 0（hvcC にパラメータセットなし）の hev1 は書き換えない
        let emptyHvcC = directory.appendingPathComponent("empty-hvcc.mp4")
        let emptyBytes = makeMp4(codec: "hev1", hvcCNumArrays: 0)
        try emptyBytes.write(to: emptyHvcC)
        XCTAssertFalse(MediaProcessor.normalizeHevcBoxTagIfNeeded(at: emptyHvcC))
        XCTAssertEqual(try Data(contentsOf: emptyHvcC), emptyBytes)

        // 3) avc1 ファイルは変更しない
        let avcFile = directory.appendingPathComponent("avc1.mp4")
        let avcBytes = makeMp4(codec: "avc1", hvcCNumArrays: nil)
        try avcBytes.write(to: avcFile)
        XCTAssertFalse(MediaProcessor.normalizeHevcBoxTagIfNeeded(at: avcFile))
        XCTAssertEqual(try Data(contentsOf: avcFile), avcBytes)

        // 4) 箱の長さが極端に大きい壊れたファイルでも、落ちずに走査をやめる
        let brokenFile = directory.appendingPathComponent("broken-size.mp4")
        var broken = box("ftyp", payload: Data("isom".utf8))
        broken.append(contentsOf: [0, 0, 0, 1])
        broken.append(Data("free".utf8))
        broken.append(Data(repeating: 0xFF, count: 8))
        try broken.write(to: brokenFile)
        XCTAssertFalse(MediaProcessor.normalizeHevcBoxTagIfNeeded(at: brokenFile))
        XCTAssertEqual(try Data(contentsOf: brokenFile), broken)
    }

    func testStillImageFallbackToAudioSurvivesReconcileAndCancelsViaBatchCancelAll() async throws {
        let audio = try makeAudio(seconds: 4)
        let video = try await makeVideo(seconds: 4)
        let (service, _) = try environment(Fixture(audio: audio, video: video, duration: 4), retryDelayNanoseconds: 5_000_000_000) // 再試行を待つ間に取り消せるよう、アプリと同じ長さで待つ
        let view: [String: Any] = ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "duration": 4, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 4]]]]
        let play: [String: Any] = [
            "code": 0,
            "data": [
                "dash": [
                    "audio": [["id": 30280, "bandwidth": 64000, "codecs": "mp4a.40.2", "baseUrl": "https://upos.bilivideo.com/a/30280.m4s", "size": audio.count]],
                    "video": [
                        ["id": 16, "height": 360, "bandwidth": 200000, "codecs": "avc1.64001e", "baseUrl": "https://upos.bilivideo.com/v/360.m4s", "size": video.count, "segment_base": ["initialization": "0-100", "index_range": "101-200"]],
                        ["id": 64, "height": 720, "bandwidth": 500000, "codecs": "avc1.640028", "baseUrl": "https://upos.bilivideo.com/v/64.m4s", "size": video.count, "segment_base": ["initialization": "0-100", "index_range": "101-200"]]
                    ]
                ],
                "timelength": 4000
            ]
        ]
        let lock = NSLock()
        nonisolated(unsafe) var failAudioOnce = false
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"): return (200, try! JSONSerialization.data(withJSONObject: view))
            case ("api.bilibili.com", "/x/player/playurl"): return (200, try! JSONSerialization.data(withJSONObject: play))
            case ("upos.bilivideo.com", let media) where media.hasPrefix("/a/"):
                let fail = lock.withLock { failAudioOnce }
                return fail ? (503, Data()) : (200, audio)
            case ("upos.bilivideo.com", let media) where media.hasPrefix("/v/"): return (200, video)
            default: return (404, Data())
            }
        }
        service.stillImageDetector = { _, _, _ in
            try await Task.sleep(nanoseconds: 80_000_000)
            return true
        }
        await service.start()
        let key = try await requireKey(service)

        // 1) 1枚絵判定〜音声保存への切替途中に reconcile が走っても誤って失敗にならない
        service.saveAll(entries: [entry], kind: "video", height: 720, audioForStillVideo: true)
        try await Task.sleep(nanoseconds: 40_000_000)
        await service.reconcile(idleFor: 45)
        let saved = try await wait(service, key: key, kind: "audio", [.completed, .failed])
        XCTAssertEqual(saved.state, .completed, saved.message ?? "")
        await service.remove(key: key, kind: "audio")

        // 2) video バッチで audio に切り替わった進行中ジョブも cancelAll() で取り消せる
        lock.withLock { failAudioOnce = true }
        service.saveAll(entries: [entry], kind: "video", height: 720, audioForStillVideo: true)
        _ = try await wait(service, key: key, kind: "audio", [.preparing, .downloading])
        service.cancelAll()
        let cancelled = try await wait(service, key: key, kind: "audio", [.cancelled, .completed, .failed])
        XCTAssertEqual(cancelled.state, .cancelled)
    }
}

/// v0.7.2 A3：プレイリスト単位の削除の対象。ほかのリストの曲が同じ動画を使っているときは、対象に含めない。
final class PlaylistOfflineTargetTests: XCTestCase {
    private func song(_ id: String) -> EntryItem { EntryItem(id: id, title: id, type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1aaaaaaaaa/") }
    private func local(_ id: String) -> EntryItem { EntryItem(id: id, title: id, type: "local", fileName: "\(id).mp3", url: nil) }

    func testOnlyKeysNotUsedByOtherPlaylistsAreTargeted() {
        let a = song("a"), b = song("b"), c = song("c"), same = song("same-as-b"), file = local("l")
        let keys = ["a": "k1", "b": "k2", "c": "k3", "same-as-b": "k2"]
        let result = DownloadService.exclusiveKeys(target: [a, b, file], all: [a, b, file, c, same]) { keys[$0.id] }
        XCTAssertEqual(result.keys, ["k1"], "k2は、ほかのリストの曲も使うので対象外。ローカル曲は対象外")
        XCTAssertEqual(result.shared, 1)
    }

    func testTheSameKeyInsideTheTargetListIsCountedOnce() {
        let a = song("a"), b = song("b")
        let result = DownloadService.exclusiveKeys(target: [a, b], all: [a, b]) { _ in "k1" }
        XCTAssertEqual(result.keys, ["k1"])
        XCTAssertEqual(result.shared, 0)
    }
}

/// v0.7.5 不具合修正の回帰確認：キャンセル＋削除後の .err 非復活・videoAliases 解決。
@MainActor
final class DownloadRegressionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-dl-reg-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testCancelledCallbackAfterJobRemovalDoesNotRecreateErrorOrStaging() throws {
        let media = directory.appendingPathComponent("downloads", isDirectory: true)
        let jobs = directory.appendingPathComponent("download-jobs", isDirectory: true)
        let transfers = BackgroundTransfers(configuration: .ephemeral, identifier: "test-\(UUID().uuidString)", jobsDirectory: jobs, stagingRoot: media)
        let dummySession = URLSession(configuration: .ephemeral)
        defer { dummySession.invalidateAndCancel() }

        let task = dummySession.downloadTask(with: URL(string: "https://upos.bilivideo.com/a/x")!)
        task.taskDescription = "removed-job#0"
        transfers.remove("removed-job")
        transfers.urlSession(dummySession, task: task, didCompleteWithError: URLError(.cancelled))

        XCTAssertFalse(FileManager.default.fileExists(atPath: transfers.staging("removed-job").path), "削除済みジョブの作業フォルダや .err を再作成しない")
    }

    func testFinishedDownloadRacingWithRemovalDoesNotLeaveStagedMedia() throws {
        let media = directory.appendingPathComponent("downloads")
        let jobs = directory.appendingPathComponent("download-jobs")
        try FileManager.default.createDirectory(at: jobs, withIntermediateDirectories: true)
        let transfers = BackgroundTransfers(configuration: .ephemeral, identifier: "test-\(UUID().uuidString)", jobsDirectory: jobs, stagingRoot: media)
        let response = HTTPURLResponse(url: URL(string: "https://upos.bilivideo.com/a/x")!, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)
        for index in 0..<50 {
            let id = "finish-race-\(index)"
            let job = DownloadJob(id: id, key: "key", kind: "audio", title: "test", quality: 0, duration: 1, layout: "dash", streams: [JobStream(urls: [], size: 4, ext: "m4a")], createdAt: 0)
            try JSONEncoder().encode(job).write(to: jobs.appendingPathComponent("\(id).json"))
            let source = directory.appendingPathComponent("received-\(index)")
            try Data([1, 2, 3, 4]).write(to: source)
            let description = "\(id)#0"
            let group = DispatchGroup()
            group.enter()
            DispatchQueue.global().async {
                transfers.handleFinishedDownload(taskDescription: description, response: response, originalURL: nil, location: source)
                group.leave()
            }
            transfers.remove(id)
            group.wait()
            XCTAssertFalse(FileManager.default.fileExists(atPath: transfers.staging(id).path), "削除と移動が競合しても残留しない")
            // 削除済みの通知も、作業フォルダを再作成しない。
            transfers.handleFinishedDownload(taskDescription: description, response: response, originalURL: nil, location: source)
            XCTAssertFalse(FileManager.default.fileExists(atPath: transfers.staging(id).path))
        }
    }

    func testDownloadServiceResolvesAvUrlsUsingProvidedVideoAliases() async throws {
        let media = directory.appendingPathComponent("downloads", isDirectory: true)
        let catalog = DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: media)
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let cookies = BilibiliCookieVault(vault: MemoryVault())
        let biliHost = BilibiliHost(cookies: cookies, session: StubProtocol.session())
        let biliCore = try BiliCore(bundle: Bundle(for: SharedCore.self), host: biliHost)
        let service = DownloadService(
            catalog: catalog,
            bilibili: BilibiliService(core: biliCore),
            downloader: MediaDownloader(configuration: .ephemeral),
            transfers: BackgroundTransfers(configuration: .ephemeral, identifier: "test-\(UUID().uuidString)", jobsDirectory: directory.appendingPathComponent("download-jobs"), stagingRoot: media),
            core: core,
            directory: media,
            cacheDirectory: directory.appendingPathComponent("cache"),
            aliasesProvider: { [["aid": "123", "bvid": "BV1aaaaaaaaa"]] }
        )
        let avEntry = EntryItem(id: "e-av", title: "av曲", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/av123/")
        let resolvedKey = await service.key(for: avEntry)
        let resolvedList = await service.mediaKeys(forURLs: ["https://www.bilibili.com/video/av123/"])
        await service.refreshKeys(entries: [avEntry])

        XCTAssertEqual(resolvedKey, "bili:BV1aaaaaaaaa:p1")
        XCTAssertEqual(resolvedList, ["bili:BV1aaaaaaaaa:p1"])
        XCTAssertEqual(service.entryKeys["e-av"], "bili:BV1aaaaaaaaa:p1")
    }

    func testMediaHeadersFullContentRangeAndDownloadHeaders() async throws {
        XCTAssertEqual(MediaHeaders.fullContentRangeTotal("bytes 0-3/4"), 4)
        XCTAssertNil(MediaHeaders.fullContentRangeTotal(nil))
        XCTAssertNil(MediaHeaders.fullContentRangeTotal("bytes 1-3/4"))
        XCTAssertNil(MediaHeaders.fullContentRangeTotal("bytes 0-1/4"))
        XCTAssertNil(MediaHeaders.fullContentRangeTotal("bytes 0-0/0"))

        StubProtocol.install { _ in (200, Data("good".utf8)) }
        let downloader = MediaDownloader(configuration: StubProtocol.session().configuration)
        let files = try await downloader.download(
            streams: [ResolvedStream(urls: ["https://upos.bilivideo.com/a/test.m4s"], bandwidth: 64000, size: 4)],
            into: directory,
            progress: { _ in }
        )
        XCTAssertEqual(files.count, 1)
        let capturedHeaders = StubProtocol.requests.last?.allHTTPHeaderFields
        XCTAssertEqual(capturedHeaders?["Origin"], MediaHeaders.origin)
        XCTAssertEqual(capturedHeaders?["Range"], MediaHeaders.range)
        XCTAssertEqual(capturedHeaders?["Referer"], MediaHeaders.referer)
    }

    func testLegacyDownloadJobJsonDecodesWithDefaultRetryFields() throws {
        let legacy = """
        {"id":"j1","key":"bili:BV1aaaaaaaaa:p1","kind":"video","title":"曲","quality":1080,"duration":10,"layout":"dash","streams":[],"createdAt":100}
        """
        let decoded = try JSONDecoder().decode(DownloadJob.self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.retryCount, 0)
        XCTAssertEqual(decoded.requestedHeight, 1080)
    }

    func testRetireAudioDefersWhileFileIsInUseAndRemovesOnceReleased() async throws {
        let media = directory.appendingPathComponent("retire-in-use", isDirectory: true)
        try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
        let catalog = DownloadCatalog(url: directory.appendingPathComponent("retire-downloads.json"), mediaDirectory: media)
        try await catalog.load()

        let audioName = "\(UUID().uuidString.lowercased()).m4a"
        let videoName = "\(UUID().uuidString.lowercased()).mp4"
        let audioData = Data("audio-bytes".utf8)
        let videoData = Data("video-bytes-larger".utf8)
        let audioURL = media.appendingPathComponent(audioName)
        let videoURL = media.appendingPathComponent(videoName)
        try audioData.write(to: audioURL)
        try videoData.write(to: videoURL)

        var audio = DeviceMediaRecord(key: "bili:BV1aaaaaaaaa:p1", kind: "audio", state: .completed)
        audio.fileName = audioName
        audio.duration = 12
        audio.bytes = Int64(audioData.count)
        try await catalog.upsert(audio)

        var video = DeviceMediaRecord(key: "bili:BV1aaaaaaaaa:p1", kind: "video", state: .completed)
        video.fileName = videoName
        video.duration = 12
        video.bytes = Int64(videoData.count)
        try await catalog.upsert(video)

        var stale = audio
        stale.fileName = "old.m4a"
        let replaced = try await catalog.retireAudio(after: video, expectedAudio: stale)
        XCTAssertFalse(replaced)
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        let retiredWhileInUse = try await catalog.retireAudio(after: video, excludingInUse: [audioName])
        XCTAssertFalse(retiredWhileInUse, "使用中の旧音声は削除を延期する")
        XCTAssertTrue(FileManager.default.fileExists(atPath: audioURL.path))
        let keptRecord = await catalog.record(key: video.key, kind: "audio")
        XCTAssertNotNil(keptRecord)

        let retiredAfterRelease = try await catalog.retireAudio(after: video, excludingInUse: [])
        XCTAssertTrue(retiredAfterRelease, "使用解除後は安全に整理する")
        XCTAssertFalse(FileManager.default.fileExists(atPath: audioURL.path))
        let removedRecord = await catalog.record(key: video.key, kind: "audio")
        XCTAssertNil(removedRecord)
        XCTAssertTrue(FileManager.default.fileExists(atPath: videoURL.path))
    }

    func testContentRangeAllowsNonZeroOffsetOnlyForResumedTransfers() {
        XCTAssertEqual(MediaHeaders.fullContentRangeTotal("bytes 0-99/100"), 100)
        XCTAssertNil(MediaHeaders.fullContentRangeTotal("bytes 50-99/100"), "通常取得は offset 0 開始を必須とする")
        XCTAssertEqual(MediaHeaders.contentRangeTotal("bytes 50-99/100", allowNonZeroStart: true), 100, "途中再開は 0 < start <= end == total - 1 を許可する")
        XCTAssertNil(MediaHeaders.contentRangeTotal("bytes 50-98/100", allowNonZeroStart: true), "末尾不足は拒否する")
        XCTAssertNil(MediaHeaders.contentRangeTotal("bytes 100-99/100", allowNonZeroStart: true))
    }
}
