import CoreImage
import UIKit
import XCTest
@testable import FavecusPlayer

/// 同じWi-FiのPCから受け取る：Windows版の実際の待ち受け（CIが scripts/lan-test-server.cjs で立てる。環境変数 FAVECUS_LAN_DIR）につないで確かめる。
/// 環境変数やファイルがない場合は、スキップではなく失敗にする（何も確認していないのに成功扱いになるのを防ぐ）。
@MainActor
final class LanTests: XCTestCase {
    private struct Server: Decodable {
        let link: String
        /// QRコードの白黒（余白なし）。
        let code: [[Bool]]
    }

    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-lan-test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func shared() throws -> URL {
        URL(fileURLWithPath: try XCTUnwrap(ProcessInfo.processInfo.environment["FAVECUS_LAN_DIR"], "FAVECUS_LAN_DIR が渡されていません（CIの設定を確認）"))
    }

    /// 待ち受けが始まるのを待つ。最初の1回は、PCに保存済みの動画・音声を作って渡す。
    private func startServer() async throws -> Server {
        let folder = try shared(), ready = folder.appendingPathComponent("ready"), file = folder.appendingPathComponent("server.json")
        if !FileManager.default.fileExists(atPath: ready.path) {
            let audio = folder.appendingPathComponent("audio.m4a"), picture = directory.appendingPathComponent("picture.mp4")
            try TestMedia.audio(seconds: 2, in: directory).write(to: audio)
            try await TestMedia.video(seconds: 2, in: directory).write(to: picture)
            let picked = UIGraphicsImageRenderer(size: CGSize(width: 320, height: 180), format: { let format = UIGraphicsImageRendererFormat(); format.scale = 1; return format }()).image { context in
                UIColor.systemTeal.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 320, height: 180))
            }
            try XCTUnwrap(picked.jpegData(compressionQuality: 0.9)).write(to: folder.appendingPathComponent("cover.jpg"))
            _ = try await MediaProcessor.mergeVideo(video: picture, audio: audio, output: folder.appendingPathComponent("video.mp4"), expectedDuration: 2)
            try Data().write(to: ready)
        }
        for _ in 0..<150 where !FileManager.default.fileExists(atPath: file.path) { try await Task.sleep(nanoseconds: 200_000_000) }
        return try JSONDecoder().decode(Server.self, from: Data(contentsOf: file))
    }

    private func url(_ server: Server, _ change: (String) -> String = { $0 }) throws -> URL { try XCTUnwrap(URL(string: change(server.link))) }

    private struct Phone {
        let receiver: LanReceiver
        let store: LibraryStore
        let downloads: DownloadService
        let vault: MemoryVault
    }

    /// PCと同じ曲が同期済みで、動画・音声はまだ1つもないiPhone。
    private func makePhone(patience: Double = 20) async throws -> Phone {
        let raw = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: try shared().appendingPathComponent("server.json"))) as? [String: Any])
        try JSONSerialization.data(withJSONObject: try XCTUnwrap(raw["library"])).write(to: directory.appendingPathComponent("library.json"))
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self)), store = LibraryStore(core: core, directory: directory)
        await store.load()
        XCTAssertTrue(store.isReady)
        let media = directory.appendingPathComponent("downloads", isDirectory: true)
        let bilibili = BilibiliService(core: try BiliCore(bundle: Bundle(for: SharedCore.self), host: BilibiliHost(cookies: BilibiliCookieVault(vault: MemoryVault()), session: StubProtocol.session())))
        let downloads = DownloadService(
            catalog: DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: media),
            bilibili: bilibili,
            downloader: MediaDownloader(configuration: .ephemeral),
            transfers: BackgroundTransfers(configuration: .ephemeral, identifier: "test-\(UUID().uuidString)", jobsDirectory: directory.appendingPathComponent("download-jobs"), stagingRoot: media),
            core: core,
            directory: media,
            cacheDirectory: directory.appendingPathComponent("cache"),
            aliasesProvider: { [] }
        )
        await downloads.start()
        let vault = MemoryVault(), receiver = LanReceiver(vault: vault, store: store, core: core, downloads: downloads, patience: patience)
        receiver.isPresented = true
        return Phone(receiver: receiver, store: store, downloads: downloads, vault: vault)
    }

    private func wait(_ receiver: LanReceiver, until done: (LanReceiver.Phase) -> Bool) async throws {
        for _ in 0..<1200 {
            if done(receiver.phase) { return }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("状態が変わりませんでした: \(receiver.phase)")
    }

    private func planned(_ receiver: LanReceiver) async throws -> LanReceiver.Plan {
        try await wait(receiver) { if case .checking = $0 { return false } else { return true } }
        guard case .choosing(let plan) = receiver.phase else {
            XCTFail("PCを調べられませんでした: \(receiver.phase)")
            throw TransferError.message("plan")
        }
        return plan
    }

    private func finished(_ receiver: LanReceiver) async throws -> LanReceiver.Outcome {
        try await wait(receiver) { if case .receiving = $0 { return false } else { return true } }
        guard case .done(let outcome) = receiver.phase else {
            XCTFail("受け取れませんでした: \(receiver.phase)")
            throw TransferError.message("receive")
        }
        return outcome
    }

    private func failure(_ receiver: LanReceiver) async throws -> String {
        try await wait(receiver) { if case .checking = $0 { return false } else { return true } }
        guard case .failed(let message) = receiver.phase else {
            XCTFail("失敗になりませんでした: \(receiver.phase)")
            return ""
        }
        return message
    }

    private func counts(_ items: [LanReceiver.Item]) -> [LanReceiver.Kind: Int] { Dictionary(grouping: items, by: \.kind).mapValues(\.count) }

    /// 一時フォルダーの残り。
    private func leftovers(_ phone: Phone) -> [String] {
        [phone.store.mediaDirectory, phone.downloads.directory].flatMap { (try? FileManager.default.contentsOfDirectory(atPath: $0.path)) ?? [] }.filter { $0.hasPrefix(".") }
    }

    // MARK: QRコード

    func testOnlyACompleteCodeForAPrivateAddressIsAccepted() throws {
        let secret = String(repeating: "a", count: 43), good = "favecus://pair?v=1&n=%E6%9B%B8%E6%96%8E&p=38917&a=192.168.1.10,10.0.0.2&c=\(secret)&t=\(secret)"
        let link = try XCTUnwrap(LanLink.parse(try XCTUnwrap(URL(string: good))))
        XCTAssertEqual(link, LanLink(name: "書斎", port: 38917, hosts: ["192.168.1.10", "10.0.0.2"], fingerprint: secret, token: secret))
        XCTAssertEqual(link.candidates, ["192.168.1.10", "10.0.0.2"], "名前で探すのは、ネットワークで使える名前のときだけ")
        for (from, to) in [("v=1", "v=2"), ("p=38917", "p=0"), ("192.168.1.10,10.0.0.2", "203.0.113.5,example.com"), ("c=a", "c="), ("&t=\(secret)", ""), ("pair?", "add?")] {
            XCTAssertNil(LanLink.parse(try XCTUnwrap(URL(string: good.replacingOccurrences(of: from, with: to)))), "\(from) → \(to)")
        }
        XCTAssertEqual(LanLink.parse(try XCTUnwrap(URL(string: good.replacingOccurrences(of: "192.168.1.10", with: "8.8.8.8"))))?.hosts, ["10.0.0.2"], "外のアドレスは使わない")
        for address in ["172.16.0.1", "172.31.255.1", "169.254.1.1"] { XCTAssertTrue(LanLink.isPrivate(address), address) }
        for address in ["172.32.0.1", "1.2.3.4", "192.168.1", "192.168.1.256", "+10.0.0.1", "10.0.0.1\n", "10.0.0.1.example.com", ""] { XCTAssertFalse(LanLink.isPrivate(address), address) }
    }

    /// PCの画面に出すQRコードを、読み取りの部品で読んで、同じ文字列になる。
    func testTheCodeOnTheScreenCanBeRead() async throws {
        let server = try await startServer(), scale = 8, margin = 4, side = (server.code.count + margin * 2) * scale
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue))
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.setFillColor(gray: 0, alpha: 1)
        for (y, row) in server.code.enumerated() {
            for (x, dark) in row.enumerated() where dark { context.fill(CGRect(x: (x + margin) * scale, y: side - (y + margin + 1) * scale, width: scale, height: scale)) }
        }
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        let found = detector.features(in: CIImage(cgImage: try XCTUnwrap(context.makeImage()))).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
        XCTAssertEqual(found, [server.link])
        XCTAssertNotNil(LanLink.parse(try url(server)))
    }

    // MARK: つなぐ

    func testAnotherCertificateOrPasswordIsRefusedAndNothingIsSent() async throws {
        let server = try await startServer(), phone = try await makePhone(), other = String(repeating: "A", count: 43)
        // 証明書が違う（ほかの機器が、同じアドレスで待っていた）
        phone.receiver.open(try url(server) { $0.replacingOccurrences(of: "&c=[^&]+", with: "&c=\(other)", options: .regularExpression) })
        guard case .confirming(let link) = phone.receiver.phase else { return XCTFail("確かめる前に進みました: \(phone.receiver.phase)") }
        XCTAssertEqual(link.name, "テスト用のPC")
        XCTAssertNil(phone.vault.get(), "確かめるまでは覚えない")
        phone.receiver.confirm()
        var message = try await failure(phone.receiver)
        XCTAssertEqual(message, LanError.refused.description)
        // 合言葉が違う（PCでQRコードを作り直した）
        phone.receiver.open(try url(server) { $0.replacingOccurrences(of: "&t=.+", with: "&t=\(other)", options: .regularExpression) })
        phone.receiver.confirm()
        message = try await failure(phone.receiver)
        XCTAssertEqual(message, LanError.refused.description)
        // 解除すると、覚えた合言葉も消える
        XCTAssertEqual(phone.receiver.paired, "テスト用のPC")
        phone.receiver.forget()
        XCTAssertNil(phone.receiver.paired)
        XCTAssertNil(phone.vault.get())
    }

    func testAPCThatDoesNotAnswerIsReported() async throws {
        let server = try await startServer(), phone = try await makePhone(patience: 1)
        phone.receiver.open(try url(server) { $0.replacingOccurrences(of: "&p=[0-9]+", with: "&p=9", options: .regularExpression) })
        phone.receiver.confirm()
        var message = try await failure(phone.receiver)
        XCTAssertTrue(message.hasPrefix("PCが見つかりません"), message)
        phone.receiver.open(try XCTUnwrap(URL(string: "favecus://pair?v=2")))
        message = try await failure(phone.receiver)
        XCTAssertTrue(message.hasPrefix("このQRコードは使えません"), message)
    }

    /// つながらない相手を探している間に、新しいQRコードを読み取ったら、そちらへ切り替える。閉じたら、探すのをやめる。
    func testANewCodeReplacesASearchThatIsStillRunning() async throws {
        let server = try await startServer(), phone = try await makePhone()
        phone.receiver.open(try url(server) { $0.replacingOccurrences(of: "&p=[0-9]+", with: "&p=9", options: .regularExpression) })
        phone.receiver.confirm()
        try await Task.sleep(nanoseconds: 500_000_000)
        guard case .checking = phone.receiver.phase else { return XCTFail("探し続けていません: \(phone.receiver.phase)") }
        phone.receiver.open(try url(server)) // 同じPCなので、確かめずに進む
        let plan = try await planned(phone.receiver)
        XCTAssertEqual(plan.items.count, 5)
        phone.receiver.check()
        phone.receiver.dismissed()
        try await Task.sleep(nanoseconds: 1_000_000_000)
        guard case .idle = phone.receiver.phase else { return XCTFail("閉じたあとに変わりました: \(phone.receiver.phase)") }
    }

    // MARK: 受け取る

    func testOnlyMissingFilesOfTheChosenListArePlanned() async throws {
        let server = try await startServer(), phone = try await makePhone(), all = Set(LanReceiver.Kind.allCases)
        phone.receiver.open(try url(server))
        phone.receiver.confirm()
        var plan = try await planned(phone.receiver)
        XCTAssertEqual(counts(plan.items), [.local: 2, .video: 1, .audio: 2])
        XCTAssertEqual(counts(plan.chosen(all)), [.local: 2, .video: 1, .audio: 1], "動画も受け取る曲の音声は、重ねて受け取らない")
        XCTAssertEqual(counts(plan.chosen([.audio])), [.audio: 2])
        XCTAssertEqual(plan.items.first { $0.kind == .local }?.targets, ["00000002-0000-4000-8000-000000000001.wav"], "この端末での名前で置く")
        // 中のリストの曲も含む。ほかのリストの曲は含まない
        phone.receiver.choose(scope: "00000001-0000-4000-8000-000000000001")
        phone.receiver.receive(all)
        XCTAssertFalse(phone.receiver.isReceiving, "選び直している間に、前の範囲で受け取り始めない")
        try await wait(phone.receiver) { if case .choosing(let next) = $0 { return next.items.count == 4 } else { return false } }
        phone.receiver.choose(scope: "00000001-0000-4000-8000-000000000003")
        try await wait(phone.receiver) { if case .choosing(let next) = $0 { return next.items.count == 1 } else { return false } }
        // すでにあるファイルは、もう一度受け取らない（中身も変えない）
        try phone.store.prepareMediaDirectory()
        let mine = phone.store.mediaDirectory.appendingPathComponent("00000002-0000-4000-8000-000000000005.wav")
        try Data("mine".utf8).write(to: mine)
        phone.store.refreshMedia()
        phone.receiver.check()
        plan = try await planned(phone.receiver)
        XCTAssertTrue(plan.items.isEmpty)
        XCTAssertEqual(try Data(contentsOf: mine), Data("mine".utf8))
    }

    /// 途中で通信が切れても、つなぎ直して残りを受け取る（待ち受けの側が、1回だけ途中で切り、しばらくつながらなくする）。
    func testEverythingArrivesEvenIfTheConnectionIsCut() async throws {
        let server = try await startServer(), phone = try await makePhone(), library = try Data(contentsOf: phone.store.fileURL)
        phone.receiver.open(try url(server))
        phone.receiver.confirm()
        _ = try await planned(phone.receiver)
        phone.receiver.receive(Set(LanReceiver.Kind.allCases))
        XCTAssertTrue(phone.receiver.isReceiving)
        let result = try await finished(phone.receiver)
        XCTAssertEqual(result, LanReceiver.Outcome(received: 4), result.text)
        XCTAssertTrue(FileManager.default.fileExists(atPath: try shared().appendingPathComponent("cut").path), "途中で切れた場合を確かめていない")
        // 手持ちの曲：この端末の名前で置かれ、再生できる曲として扱われる
        XCTAssertEqual(try String(contentsOf: phone.store.mediaDirectory.appendingPathComponent("00000002-0000-4000-8000-000000000001.wav"), encoding: .utf8), "a file from the PC")
        XCTAssertEqual(try Data(contentsOf: phone.store.mediaDirectory.appendingPathComponent("00000002-0000-4000-8000-000000000005.wav")), Data(repeating: 5, count: 3_000_000))
        XCTAssertEqual(phone.store.mediaFiles.count, 2)
        // 保存済みの曲：音声だけの曲は音声、動画のある曲は動画だけ
        XCTAssertNotNil(phone.downloads.savedFile(key: "bili:BV1aaaaaaaaa:p1"))
        XCTAssertEqual(phone.downloads.record(key: "bili:BV1bbbbbbbbb:p1", kind: "video")?.state, .completed)
        XCTAssertNil(phone.downloads.record(key: "bili:BV1bbbbbbbbb:p1", kind: "audio"))
        XCTAssertTrue(leftovers(phone).isEmpty, "一時ファイルを残さない: \(leftovers(phone))")
        XCTAssertEqual(try Data(contentsOf: phone.store.fileURL), library, "曲・リストは変えない")
        // 覚えた接続で、もう一度調べると、受け取るものはない（QRコードは要らない）
        let again = LanReceiver(vault: phone.vault, store: phone.store, core: try SharedCore(bundle: Bundle(for: SharedCore.self)), downloads: phone.downloads)
        XCTAssertEqual(again.paired, "テスト用のPC")
        again.check()
        let rest = try await planned(again)
        XCTAssertTrue(rest.items.isEmpty)
    }

    /// PCで設定したサムネイル：曲のファイルをもう受け取った曲にも、画像だけが届く。
    func testAThumbnailSetOnThePCArrivesEvenForASongThatIsAlreadyHere() async throws {
        let server = try await startServer(), phone = try await makePhone(), name = "00000002-0000-4000-8000-000000000001.wav", key = "local:" + name
        let artwork = ArtworkStore(directory: directory.appendingPathComponent("art/thumbnails", isDirectory: true))
        phone.downloads.artwork = artwork
        try phone.store.prepareMediaDirectory()
        for file in [name, "00000002-0000-4000-8000-000000000005.wav"] { try Data("mine".utf8).write(to: phone.store.mediaDirectory.appendingPathComponent(file)) }
        phone.store.refreshMedia()
        phone.receiver.open(try url(server))
        phone.receiver.confirm()
        var plan = try await planned(phone.receiver)
        XCTAssertEqual(counts(plan.items), [.cover: 1, .video: 1, .audio: 2])
        XCTAssertEqual(plan.items.first { $0.kind == .cover }?.targets, [name], "この端末での名前で置く")
        phone.receiver.receive([.cover])
        let result = try await finished(phone.receiver)
        XCTAssertEqual(result, LanReceiver.Outcome(covers: 1), result.text)
        XCTAssertEqual(result.text, "サムネイル1件を受け取りました。")
        XCTAssertEqual(artwork.image(for: key)?.size, CGSize(width: 320, height: 180))
        XCTAssertEqual(try Data(contentsOf: artwork.ownCoverFile(key)), try Data(contentsOf: try shared().appendingPathComponent("cover.jpg")))
        XCTAssertEqual(try String(contentsOf: phone.store.mediaDirectory.appendingPathComponent(name), encoding: .utf8), "mine", "曲のファイルは変えない")
        // 同じ画像は、もう一度受け取らない
        phone.receiver.check()
        plan = try await planned(phone.receiver)
        XCTAssertNil(counts(plan.items)[.cover])
        // その曲がないリストを選んだときは、含めない。PCの画像と違うもの・外したものは、また届く
        artwork.removeOwnCover(key)
        XCTAssertNil(artwork.image(for: key))
        phone.receiver.choose(scope: "00000001-0000-4000-8000-000000000003")
        try await wait(phone.receiver) { if case .choosing(let next) = $0 { return next.items.isEmpty && !phone.receiver.isPlanning } else { return false } }
        phone.receiver.choose(scope: "00000001-0000-4000-8000-000000000001")
        try await wait(phone.receiver) { if case .choosing(let next) = $0 { return self.counts(next.items)[.cover] == 1 } else { return false } }
    }

    /// v0.8.4 までのPCの一覧（サムネイルの項目がない）も読める。形の違う名前・値・大きすぎる画像は使わない。
    func testTheListAcceptsAnOlderPCAndDropsStrangeThumbnails() throws {
        let name = "00000002-0000-4000-8000-000000000001", hash = String(repeating: "a", count: 43)
        let list = { (covers: String) in try LanList(data: Data("{\"version\":1,\"hosts\":[],\"locals\":[],\"downloads\":[]\(covers)}".utf8)) }
        XCTAssertEqual(try list("").covers, [])
        let row = { (file: String, bytes: Int, hash: String) in "{\"fileName\":\"\(file)\",\"bytes\":\(bytes),\"hash\":\"\(hash)\"}" }
        let rows = [row(name + ".wav", 10, hash), row(name + ".flac", 10, hash), row(name + ".mp4", 10, hash), row("../" + name + ".mp3", 10, hash), row(name + ".mp3", 0, hash), row(name + ".mp3", 5_000_000, hash), row(name + ".mp3", 10, "x")]
        XCTAssertEqual(try list(",\"covers\":[\(rows.joined(separator: ","))]").covers, [".wav", ".flac"].map { LanList.Cover(fileName: name + $0, bytes: 10, hash: hash) })
    }

    func testStoppingLeavesTheRestForNextTime() async throws {
        let server = try await startServer(), phone = try await makePhone()
        phone.receiver.open(try url(server))
        phone.receiver.confirm()
        _ = try await planned(phone.receiver)
        phone.receiver.receive([.audio])
        phone.receiver.stop()
        let result = try await finished(phone.receiver)
        XCTAssertEqual(result.received + result.left, 2)
        XCTAssertEqual(result.failed, 0)
        XCTAssertNil(result.reason)
        XCTAssertTrue(leftovers(phone).isEmpty)
        // 続きから受け取れる
        phone.receiver.check()
        let rest = try await planned(phone.receiver)
        XCTAssertEqual(rest.chosen([.audio]).count, result.left)
    }
}
