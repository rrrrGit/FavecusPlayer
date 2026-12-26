import AVFoundation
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

    /// PC版と同じ共通テストデータ（shared/fixtures/cases.json の Thumbnail〜）で、同じ結果になること。
    func testThumbnailRuleMatchesSharedCases() throws {
        let url = try XCTUnwrap(Bundle(for: ArtworkTests.self).url(forResource: "cases", withExtension: "json"))
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }
        func look(_ value: Any?) -> ThumbnailRule.Look? {
            guard let row = value as? [String: Any] else { return nil }
            let score = ThumbnailRule.Score(title: number(row["title"]), person: number(row["person"]), total: number(row["total"]))
            return ThumbnailRule.Look(score: score, flat: row["flat"] as? Bool == true, quality: number(row["quality"]), real: (row["real"] as? NSNumber)?.doubleValue, same: row["same"] as? Bool == true, official: row["official"] as? Bool == true)
        }
        func pixels(_ value: Any?) -> [Double] {
            let text = Array(value as? String ?? "")
            var out: [Double] = []
            for index in stride(from: 0, to: text.count - 1, by: 2) { out.append(Double(Int(String(text[index...(index + 1)]), radix: 16) ?? 0)) }
            return out
        }
        var checked: [String: Int] = [:]
        for item in cases {
            guard let call = item["call"] as? String, call.hasPrefix("Thumbnail"), let name = item["name"] as? String, let args = item["args"] as? [Any] else { continue }
            let expect = item["expect"]
            switch call {
            case "ThumbnailPick":
                let pick = ThumbnailRule.pick(cover: look(args[0]), scenes: (args[1] as? [Any] ?? []).compactMap { look($0) })
                let wanted = try XCTUnwrap(expect as? [String: Any], name)
                let use: (String, Int)
                switch pick.use {
                case .cover: use = ("cover", -1)
                case .scene(let index): use = ("scene", index)
                case .none: use = ("none", -1)
                }
                XCTAssertEqual(use.0, wanted["use"] as? String, name)
                XCTAssertEqual(use.1, wanted["index"] as? Int, name)
                XCTAssertEqual(pick.found?.rawValue, wanted["found"] as? String, name)
            case "ThumbnailShortlist":
                let glances = (args[0] as? [[String: Any]] ?? []).map { ThumbnailRule.Glance(title: number($0["title"]), brand: number($0["brand"]), person: number($0["person"]), held: number($0["held"]), lyric: number($0["lyric"])) }
                XCTAssertEqual(ThumbnailRule.shortlist(glances), (expect as? [Any] ?? []).map { Int(number($0)) }, name)
            case "ThumbnailScore":
                let row = try XCTUnwrap(args[0] as? [String: Any], name), wanted = try XCTUnwrap(expect as? [Any], name)
                let score = ThumbnailRule.score(title: number(row["title"]), brand: number(row["brand"]), person: number(row["person"]), held: number(row["held"]), sharp: number(row["sharp"]), lyric: number(row["lyric"]), face: number(row["face"]))
                for (value, want) in zip([score.title, score.person, score.total], wanted) { XCTAssertEqual(value, number(want), accuracy: 0.000_001, name) }
                XCTAssertEqual(ThumbnailRule.isLogoOnly(score), wanted.last as? Bool, name)
            case "ThumbnailTimes":
                let times = ThumbnailRule.probeTimes(duration: number(args[0]))
                let wanted = (expect as? [Any] ?? []).map { number($0) }
                XCTAssertEqual(times.count, wanted.count, name)
                for (time, want) in zip(times, wanted) { XCTAssertEqual(time, want, accuracy: 0.0001, name) }
            case "ThumbnailRealFace":
                XCTAssertEqual(ThumbnailRule.realFaceBonus(width: number(args[0]), centerX: number(args[1])), number(expect), accuracy: 0.001, name)
            case "ThumbnailSamePrint":
                XCTAssertEqual(ThumbnailRule.samePrint(pixels(args[0]), pixels(args[1])), expect as? Bool, name)
            default: XCTFail("確かめていない例：\(name)")
            }
            checked[call, default: 0] += 1
        }
        XCTAssertEqual(checked.count, 6)
        XCTAssertGreaterThanOrEqual(checked["ThumbnailPick"] ?? 0, 15)
    }

    /// 端末間で共有するサムネイルの決定も、PC版と同じ例（SharedCover〜）で同じ結果になること。
    func testSharedCoverMatchesSharedCases() throws {
        let url = try XCTUnwrap(Bundle(for: ArtworkTests.self).url(forResource: "cases", withExtension: "json"))
        let cases = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [[String: Any]])
        func whole(_ value: Any?) -> Int? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue == number.doubleValue.rounded() else { return nil }
            return number.intValue
        }
        /// 整数でない値が入っていたら nil（iPhone版では、JSONを読み取るときに断る）。
        func view(_ value: Any?) -> SharedCover.View? {
            guard let row = value as? [String: Any] else { return nil }
            let at = whole(row["at"]), crop = (row["crop"] as? [Any])?.compactMap { whole($0) }
            if at == nil, let raw = row["at"], !(raw is NSNull) { return nil }
            if let raw = row["crop"], !(raw is NSNull), crop?.count != (raw as? [Any])?.count || crop == nil { return nil }
            return SharedCover.View(at: at, crop: crop)
        }
        func decision(_ value: Any?, view: SharedCover.View?) -> SharedCover.Decision? {
            guard let row = value as? [String: Any], let rule = whole(row["rule"]), let grade = whole(row["grade"]), let view else { return nil }
            return SharedCover.Decision(rule: rule, grade: grade, view: view)
        }
        func shared(_ value: Any?) -> SharedCover.Decision? { decision(value, view: view((value as? [String: Any])?["view"])) }
        var checked: [String: Int] = [:]
        for item in cases {
            guard let call = item["call"] as? String, call.hasPrefix("SharedCover"), let name = item["name"] as? String, let args = item["args"] as? [Any] else { continue }
            switch call {
            case "SharedCoverClean":
                let clean = decision(args[0], view: view(args[0])).flatMap { $0.isValid ? $0 : nil }
                XCTAssertEqual(clean, shared(item["expect"]), name)
            case "SharedCoverView":
                let wanted = try XCTUnwrap(item["expect"] as? [String: Any], name), seconds = try XCTUnwrap(args[0] as? NSNumber, name)
                let made = SharedCover.View(seconds: seconds.doubleValue, crop: (args[1] as? [NSNumber])?.map(\.doubleValue))
                XCTAssertEqual(made, view(wanted["view"]), name)
                let scene = try XCTUnwrap(made.scene, name), back = try XCTUnwrap(wanted["scene"] as? [String: Any], name)
                XCTAssertEqual(scene.seconds, (back["seconds"] as? NSNumber)?.doubleValue ?? -1, accuracy: 0.000_001, name)
                XCTAssertEqual(scene.crop?.count, (back["crop"] as? [NSNumber])?.count, name)
                for (value, want) in zip(scene.crop ?? [], back["crop"] as? [NSNumber] ?? []) { XCTAssertEqual(value, want.doubleValue, accuracy: 0.000_001, name) }
            case "SharedCoverUse":
                let device = try XCTUnwrap(args[2] as? [String: Any], name), rule = try XCTUnwrap(whole(device["rule"]), name), hasVideo = device["hasVideo"] as? Bool == true
                let row = args[1] as? [String: Any]
                let own = try row.map { SharedCover.Own(rule: try XCTUnwrap(whole($0["rule"]), name), grade: try XCTUnwrap(whole($0["grade"]), name), view: view($0["view"]), wait: $0["wait"] as? Bool == true, declined: view($0["declined"])) }
                let result = shared(args[0]).map { [SharedCover.stronger($0, than: own), SharedCover.adopts($0, own: own, rule: rule, hasVideo: hasVideo), SharedCover.pending($0, own: own, rule: rule, hasVideo: hasVideo)] }
                XCTAssertEqual(result ?? [false, false, false], item["expect"] as? [Bool], name)
            default: XCTFail("確かめていない例：\(name)")
            }
            checked[call, default: 0] += 1
        }
        XCTAssertEqual(checked.count, 3)
        XCTAssertGreaterThanOrEqual(checked["SharedCoverUse"] ?? 0, 15)
    }

    func testPicturePrintMatchesACroppedCover() {
        // 上下を切り落とした表紙と、元の動画の場面を、同じ絵とみなす
        func color(_ x: Int, _ y: Int) -> UInt8 { ((x / 20) * 7 + (y / 20) * 5) % 4 < 2 ? 220 : 30 }
        func rgba(_ width: Int, _ height: Int, top: Int = 0) -> [UInt8] {
            (0..<(width * height)).flatMap { index -> [UInt8] in let v = color(index % width, index / width + top); return [v, v, v, 255] }
        }
        let scene = rgba(320, 240), cover = rgba(320, 180, top: 30)
        let a = ThumbnailRule.picturePrint(rgba: scene, width: 320, height: 240, aspect: 320.0 / 180)
        XCTAssertEqual(a.count, 256)
        XCTAssertTrue(ThumbnailRule.samePrint(a, ThumbnailRule.picturePrint(rgba: cover, width: 320, height: 180)))
        XCTAssertFalse(ThumbnailRule.samePrint(ThumbnailRule.picturePrint(rgba: scene, width: 320, height: 240), ThumbnailRule.picturePrint(rgba: cover, width: 320, height: 180)))
    }

    /// 市松模様の画像（不良と判定されない）。
    private func pattern(_ width: Int, _ height: Int, _ first: (UInt8, UInt8, UInt8) = (230, 120, 60), _ second: (UInt8, UInt8, UInt8) = (40, 90, 200)) -> UIImage {
        makeImage(width: width, height: height) { x, y in (x * 16 / width + y * 9 / height).isMultiple(of: 2) ? first : second }
    }

    /// どの場面かの印を除いた結果（場面の時刻は、動画の読み取り方で決まる）。場面を選んだことは、印があることで確かめる。
    private func scene(_ pick: ArtworkStore.Pick?, _ message: String = "", line: UInt = #line) -> ArtworkStore.Pick? {
        XCTAssertNotNil(pick?.view?.at, message, line: line)
        var plain = pick
        plain?.view = nil
        return plain
    }

    /// 前半は真っ黒、後半は市松模様の動画（10コマ/秒）。swapped：市松模様の2色を入れ替える。
    private func makeVideo(seconds: Double, darkUntil: Double, swapped: Bool = false) async throws -> URL {
        let url = directory.appendingPathComponent("video-\(UUID().uuidString).mp4")
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 320, AVVideoHeightKey: 180])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA, kCVPixelBufferWidthKey as String: 320, kCVPixelBufferHeightKey as String: 180])
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<Int(seconds * 10) {
            while !input.isReadyForMoreMediaData { try await Task.sleep(nanoseconds: 5_000_000) }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 180, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixel = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixel, [])
            if let base = CVPixelBufferGetBaseAddress(pixel)?.assumingMemoryBound(to: UInt8.self) {
                let row = CVPixelBufferGetBytesPerRow(pixel), dark = Double(index) / 10 < darkUntil
                for y in 0..<180 {
                    for x in 0..<320 {
                        let o = y * row + x * 4, first = (x / 20 + y / 20).isMultiple(of: 2) != swapped
                        base[o] = dark ? 0 : (first ? 60 : 200); base[o + 1] = dark ? 0 : (first ? 120 : 90); base[o + 2] = dark ? 0 : (first ? 230 : 40); base[o + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(pixel, [])
            XCTAssertTrue(adaptor.append(pixel, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed, "\(String(describing: writer.error))")
        return url
    }

    /// 画像が不良の曲は、動画の中の場面に替わる。使える画像・読めない動画・中止のときは、今の画像を残す。
    func testVideoScenesReplaceOnlyBadPicturesAndFailuresKeepTheOldOne() async throws {
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let video = try await makeVideo(seconds: 3, darkUntil: 1.5), broken = directory.appendingPathComponent("broken.mp4")
        try Data("broken".utf8).write(to: broken)
        let black = try XCTUnwrap(makeImage(width: 320, height: 180) { _, _ in (0, 0, 0) }.jpegData(compressionQuality: 0.9))
        let good = try XCTUnwrap(pattern(640, 360, (240, 60, 60), (20, 60, 120)).jpegData(compressionQuality: 0.9))
        let store = ArtworkStore(directory: covers)
        let bad = "bili:BV1bad:p1", kept = "bili:BV1kept:p1", unreadable = "bili:BV1broken:p1", empty = "local:new.mp4"
        try black.write(to: store.coverFile(bad)); try good.write(to: store.coverFile(kept)); try black.write(to: store.coverFile(unreadable))

        await store.prepareForDownloadedVideo(file: video, key: bad, duration: 3, videoHeight: 180)
        XCTAssertNotEqual(try Data(contentsOf: store.coverFile(bad)), black)
        let replaced = try XCTUnwrap(store.image(for: bad)?.cgImage), chosen = await SceneScan.choose(image: replaced, official: false)
        XCTAssertEqual(chosen?.flat, false, "真っ黒な前半ではなく、後半の場面を選ぶ")
        XCTAssertEqual(scene(store.pick(for: bad)), ArtworkStore.Pick(scanned: true, wait: true), "公開されているサムネイルを確かめずに決めたことを残す")
        XCTAssertFalse(store.hasCheckedCover(bad))
        XCTAssertTrue(store.isJudged(bad, hasVideo: true))

        await store.prepareForDownloadedVideo(file: video, key: kept, duration: 3, videoHeight: 180)
        XCTAssertEqual(try Data(contentsOf: store.coverFile(kept)), good, "題名や人物の分かる場面がなければ、使える画像は替えない")
        XCTAssertTrue(store.isJudged(kept, hasVideo: true))

        await store.prepareForDownloadedVideo(file: broken, key: unreadable, duration: 3, videoHeight: 180)
        XCTAssertEqual(try Data(contentsOf: store.coverFile(unreadable)), black)
        XCTAssertFalse(store.isJudged(unreadable, hasVideo: true), "読めなかった動画は、調べ終えたことにしない")

        let made = await store.makeFrame(fromFile: video, key: empty)
        XCTAssertTrue(made)
        XCTAssertTrue(store.isJudged(empty, hasVideo: true))

        // 結果は、起動し直しても残る。0.8.1までの記録（version 1）は読まず、画像を残して選び直す
        let state = directory.appendingPathComponent("artwork-state.json")
        let end = Date().addingTimeInterval(5)
        while ArtworkStore(directory: covers).pick(for: empty) == nil, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        let again = ArtworkStore(directory: covers)
        XCTAssertTrue(again.isJudged(bad, hasVideo: true) && again.isJudged(empty, hasVideo: true))
        try Data(#"{"version":1,"improvedKeys":["bili:BV1kept:p1"]}"#.utf8).write(to: state)
        let old = ArtworkStore(directory: covers)
        XCTAssertFalse(old.isJudged(kept, hasVideo: false))
        XCTAssertNotNil(old.image(for: kept))
    }

    /// 64×36 の1点ずつを 5×5 に広げた、調べる大きさ（320×180）のコマ。
    private func frame(_ pixel: (Int, Int) -> (UInt8, UInt8, UInt8)) -> [UInt8] {
        (0..<(320 * 180)).flatMap { index -> [UInt8] in let (r, g, b) = pixel(index % 320 / 5, index / 320 / 5); return [r, g, b, 255] }
    }

    func testFrameQualityRejectsFlatAndDarkImagesAndScoresRichImages() {
        let dark = frame { _, _ in (6, 6, 6) }, white = frame { _, _ in (252, 252, 252) }
        let centerWhitePillar = frame { x, _ in (x >= 8 && x < 56) ? (248, 248, 248) : (0, 0, 0) }
        let blurGradient = frame { x, y in
            let v = UInt8(25 + (x * 55) / 63 + (y * 20) / 35)
            return (v, v, v)
        }
        let rich = frame { x, y in (UInt8((x * 19) % 256), UInt8((y * 23) % 256), UInt8(((x + y) * 31) % 256)) }
        XCTAssertTrue(ArtworkStore.frameQuality(frame: dark).flat)
        XCTAssertTrue(ArtworkStore.frameQuality(frame: white).flat)
        XCTAssertTrue(ArtworkStore.frameQuality(frame: centerWhitePillar).flat, "左右黒帯＋中央白無地を不良表紙と判定")
        XCTAssertTrue(ArtworkStore.frameQuality(frame: blurGradient).flat, "ぼかしグラデーション表紙を不良表紙と判定")
        let quality = ArtworkStore.frameQuality(frame: rich)
        XCTAssertFalse(quality.flat)
        XCTAssertGreaterThan(quality.score, 0)
    }

    func testLargeCentralFaceScoresHigh() {
        let bonus = AnimeFaceDetector.faceBonus(for: [
            AnimeFaceDetector.Face(x: 0.35, y: 0.2, width: 0.25, height: 0.4, cx: 0.475, cy: 0.4, neighbors: 30, areaRatio: 0.1, faceStd: 50, faceEdge: 28, clarity: 1.0)
        ])
        XCTAssertGreaterThanOrEqual(bonus, 54.0)
    }

    func testCentralFaceBeatsAFaceAtTheEdgeAndCreditsScoreLow() {
        // 中央1:1枠に収まる顔は端で見切れる顔より高評価
        let centered = AnimeFaceDetector.faceBonus(for: [
            AnimeFaceDetector.Face(x: 0.39, y: 0.2, width: 0.22, height: 0.35, cx: 0.50, cy: 0.37, neighbors: 12, areaRatio: 0.08, faceStd: 45, faceEdge: 26, clarity: 1.0)
        ])
        let edgeFace = AnimeFaceDetector.faceBonus(for: [
            AnimeFaceDetector.Face(x: 0.79, y: 0.2, width: 0.22, height: 0.35, cx: 0.90, cy: 0.37, neighbors: 12, areaRatio: 0.08, faceStd: 45, faceEdge: 26, clarity: 1.0)
        ])
        XCTAssertGreaterThan(centered, edgeFace * 1.4)

        // 黒背景＋白文字クレジット画面はカラー本編より大幅に減点される
        let credit = frame { x, y in
            let isText = y >= 10 && y <= 26 && x >= 14 && x <= 50 && (y % 4 == 0) && ((x + y) % 2 == 0)
            let v: UInt8 = isText ? 245 : 8
            return (v, v, v)
        }
        let scene = frame { x, y in
            (UInt8(((x + y) * 19) % 210 + 35), UInt8((y * 17 + x * 3) % 200 + 30), UInt8((x * 13 + y * 5) % 220 + 20))
        }
        XCTAssertGreaterThan(ArtworkStore.frameQuality(frame: scene).score, ArtworkStore.frameQuality(frame: credit).score * 2.0)
    }

    func testCoverTakesPriorityOverLegacyVideoshotFrame() throws {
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

    func testAllowedURLsAnd1920Cap() throws {
        XCTAssertEqual(ArtworkStore.maxSavedSide, 1920)

        XCTAssertTrue(DashFrameFetcher.isAllowedMediaURL(URL(string: "https://upos-sz-mirrorcos.bilivideo.com/a.m4s")!))
        XCTAssertTrue(DashFrameFetcher.isAllowedMediaURL(URL(string: "https://upos-sz-mirrorakam.akamaized.net/a.m4s")!))
        XCTAssertFalse(DashFrameFetcher.isAllowedMediaURL(URL(string: "http://upos.bilivideo.com/a.m4s")!))
        XCTAssertFalse(DashFrameFetcher.isAllowedMediaURL(URL(string: "https://evil.example/a.m4s")!))

        // 旧バージョンの DownloadJob JSON（thumbnailVideo なし）もそのまま読めること
        let legacyJSON = #"{"id":"j1","key":"bili:BV1xx411c7mD:p1","kind":"video","title":"t","quality":360,"duration":120,"layout":"dash","streams":[],"createdAt":1}"#
        let decoded = try JSONDecoder().decode(DownloadJob.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(decoded.thumbnailVideo)
        XCTAssertNil(decoded.probeVideo)
        XCTAssertNil(decoded.referer)
    }

    func testLegacyConsolidationKeepsSingleImagePerTrackAndPreservesOtherFiles() async throws {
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

        // 旧版の重複キャッシュを1曲1枚へ安全に統合する
        await store.consolidateLegacyCaches()
        let consolidated = await store.cacheSummaryAsync()
        XCTAssertEqual(consolidated.files, 1, "統合後は covers/ の採用画像1枚のみになる")
        XCTAssertFalse(FileManager.default.fileExists(atPath: videoFramesDir.appendingPathComponent(safe + ".jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: framesDir.appendingPathComponent(safe + ".jpg").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: focusDir.appendingPathComponent(safe + ".json").path))
        let mergedImage = try XCTUnwrap(store.image(for: key))
        XCTAssertEqual(Int(mergedImage.size.width), 64, "優先されていた video-frames 側が正本へ引き継がれる")

        XCTAssertTrue(FileManager.default.fileExists(atPath: unmanaged.path), "管理外の拡張子ファイルは消さない")
        XCTAssertTrue(FileManager.default.fileExists(atPath: mediaFile.path), "保存済みメディアファイルは消さない")
    }

    func testReselectingAllArtworkReplacesOldImagesAndKeepsThemWhenRefused() async throws {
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

        let hiResData = pattern(1280, 720).jpegData(compressionQuality: 0.85)!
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
        service.artworkRefreshInterval = 0
        await service.start()

        // 複数プレイリストに同じ動画が重複登録されている想定
        let entries = [
            EntryItem(id: "e1", title: "曲A", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1aaaaaaaaa/"),
            EntryItem(id: "e2", title: "曲A（別リスト）", type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/BV1aaaaaaaaa/")
        ]
        service.rebuildAllArtwork(entries: entries, mediaDirectory: directory.appendingPathComponent("media"), reselect: true)

        let deadline = Date().addingTimeInterval(Self.limit)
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

        // 制限の応答があれば止まり、今の画像は残る。決め終えた印は外れているので、あとで選び直される
        let bytes = try Data(contentsOf: legacyCover)
        XCTAssertTrue(artwork.isJudged(key, hasVideo: false))
        StubProtocol.install { _ in (412, Data()) }
        service.rebuildAllArtwork(entries: entries, mediaDirectory: directory.appendingPathComponent("media"), reselect: true)
        let end = Date().addingTimeInterval(Self.limit)
        while Date() < end, service.artworkRefresh?.isRunning == true { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(service.artworkRefresh?.statusMessage?.contains("制限の応答"), true)
        XCTAssertEqual(StubProtocol.requests.count, 1)
        XCTAssertEqual(try Data(contentsOf: legacyCover), bytes)
        XCTAssertFalse(artwork.isJudged(key, hasVideo: false))
    }

    private func makeService(artwork: ArtworkStore, mediaDirectory: URL) async throws -> DownloadService {
        let core = try SharedCore(bundle: Bundle(for: SharedCore.self))
        let biliCore = try BiliCore(bundle: Bundle(for: SharedCore.self), host: BilibiliHost(cookies: BilibiliCookieVault(vault: MemoryVault()), session: StubProtocol.session()))
        let service = DownloadService(
            catalog: DownloadCatalog(url: directory.appendingPathComponent("downloads.json"), mediaDirectory: mediaDirectory),
            bilibili: BilibiliService(core: biliCore),
            downloader: MediaDownloader(configuration: StubProtocol.session().configuration),
            transfers: BackgroundTransfers(configuration: StubProtocol.session().configuration, identifier: "test-bg-\(UUID().uuidString)", jobsDirectory: directory.appendingPathComponent("jobs"), stagingRoot: mediaDirectory),
            core: core,
            directory: mediaDirectory,
            cacheDirectory: directory.appendingPathComponent("cache")
        )
        service.artwork = artwork
        service.artworkRefreshInterval = 0
        service.thumbnailStartDelay = 0
        service.thumbnailIntervalNanoseconds = 0
        service.thumbnailCoverInterval = 0
        service.thumbnailRefreshReady = { true }
        service.thumbnailNetworkReady = { true }
        await service.start()
        return service
    }

    /// 待つ上限（秒）。シミュレーターでは、実写の顔の確認（Vision）に1枚あたり数秒かかる。
    private static let limit = 180.0

    private func wait(until done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(Self.limit)
        while !done(), Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(done())
    }

    /// 裏の選び直しが待っている間（低電力モードなど）も、取り込んだ直後の動画ファイルのサムネイルは作る。
    func testNewLocalVideoGetsAPictureWhileReselectionIsPaused() async throws {
        let covers = directory.appendingPathComponent("thumbnails", isDirectory: true), mediaDir = directory.appendingPathComponent("downloads", isDirectory: true), files = directory.appendingPathComponent("media", isDirectory: true)
        for folder in [covers, mediaDir, files] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let video = try await makeVideo(seconds: 3, darkUntil: 1.5)
        for name in ["old.mp4", "new.mp4"] { try FileManager.default.copyItem(at: video, to: files.appendingPathComponent(name)) }
        StubProtocol.install { _ in (404, Data()) }
        let artwork = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration)
        let service = try await makeService(artwork: artwork, mediaDirectory: mediaDir)
        service.thumbnailRefreshReady = { false }
        try XCTUnwrap(pattern(320, 180).jpegData(compressionQuality: 0.85)).write(to: artwork.coverFile("local:old.mp4"))
        var entries = [EntryItem(id: "old", title: "old", type: "local", fileName: "old.mp4", url: nil)]
        _ = await service.refreshKeys(entries: entries)
        service.refreshThumbnails(entries: entries, mediaDirectory: files)
        try await Task.sleep(nanoseconds: 200_000_000)
        entries.append(EntryItem(id: "new", title: "new", type: "local", fileName: "new.mp4", url: nil))
        _ = await service.refreshKeys(entries: entries)
        service.refreshThumbnails(entries: entries, mediaDirectory: files)
        try await wait { artwork.isJudged("local:new.mp4", hasVideo: true) }
        XCTAssertFalse(artwork.isJudged("local:old.mp4", hasVideo: true), "画像がある曲は、待つ")
        service.thumbnailRefreshReady = { true }
        try await wait { service.thumbnailRefresh.task == nil }
        XCTAssertTrue(artwork.isJudged("local:old.mp4", hasVideo: true))
    }

    /// 一括更新：並列でも、間隔をあけて1件ずつ問い合わせる。取得に失敗した曲は、更新した数に入れない。
    /// 3曲の顔の確認が同時に始まるので、Vision が並行処理の共有スレッドをふさいで進まなくなる不具合も、ここで見つかる。
    func testBulkReselectionSpacesRequestsAndCountsFailures() async throws {
        let covers = directory.appendingPathComponent("thumbnails", isDirectory: true), mediaDir = directory.appendingPathComponent("downloads", isDirectory: true)
        for folder in [covers, mediaDir] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        StubProtocol.install { request in
            request.url?.query?.contains("BV1ddddddddd") == true ? (503, Data()) : (200, Data(#"{"code":-404,"message":"gone"}"#.utf8))
        }
        let artwork = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration)
        let service = try await makeService(artwork: artwork, mediaDirectory: mediaDir)
        service.artworkRefreshInterval = 0.4
        let entries = ["BV1aaaaaaaaa", "BV1ccccccccc", "BV1ddddddddd"].map { EntryItem(id: $0, title: $0, type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/\($0)/") }
        let keys = await service.refreshKeys(entries: entries)
        let old = try XCTUnwrap(pattern(320, 180).jpegData(compressionQuality: 0.85))
        for key in keys.values { try old.write(to: artwork.coverFile(key)) }
        let start = Date()
        service.rebuildAllArtwork(entries: entries, mediaDirectory: mediaDir, reselect: true)
        try await wait { service.artworkRefresh?.isRunning == false }
        XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.75)
        XCTAssertEqual(StubProtocol.requests.count, 3)
        XCTAssertEqual(service.artworkRefresh?.updated, 2)
        XCTAssertEqual(service.artworkRefresh?.failed, 1)
        for key in keys.values { XCTAssertEqual(try Data(contentsOf: artwork.coverFile(key)), old) }
    }

    /// 音声だけの保存：配信先から制限の応答があれば、その曲でも次の曲でも、場面を取得しない。
    func testRefusedAnswersStopSceneRequests() async throws {
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let picture = try XCTUnwrap(pattern(640, 360).jpegData(compressionQuality: 0.85))
        let stream = ThumbnailVideoStream(urls: ["https://a.bilivideo.com/v.m4s", "https://b.bilivideo.com/v.m4s"], height: 360, initStart: 0, initEnd: 99, indexStart: 100, indexEnd: 199)
        func requests(to host: String) -> Int { StubProtocol.requests.filter { $0.url?.host?.hasSuffix(host) == true }.count }

        // 表紙の取得で制限の応答：場面も取得しない
        StubProtocol.install { _ in (412, Data()) }
        var store = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration)
        await store.prepareForDownloadedAudio(key: "bili:BV1one:p1", coverURL: "https://i0.hdslb.com/a.jpg", duration: 200, probeVideo: stream, thumbnailVideo: stream)
        XCTAssertEqual(StubProtocol.requests.count, 1)
        XCTAssertTrue(store.scenesOff)

        // 場面の取得で制限の応答：別の配信先へ要求し直さず、次の曲では表紙だけを取得する
        StubProtocol.install { request in request.url?.host == "i0.hdslb.com" ? (200, picture) : (429, Data()) }
        store = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration)
        await store.prepareForDownloadedAudio(key: "bili:BV1two:p1", coverURL: "https://i0.hdslb.com/b.jpg", duration: 200, probeVideo: stream, thumbnailVideo: stream)
        XCTAssertEqual(requests(to: "bilivideo.com"), 1)
        XCTAssertTrue(store.isJudged("bili:BV1two:p1", hasVideo: false), "題名も人物も分からない表紙でも、使える画像なので採用する")
        await store.prepareForDownloadedAudio(key: "bili:BV1three:p1", coverURL: "https://i0.hdslb.com/c.jpg", duration: 200, probeVideo: stream, thumbnailVideo: stream)
        XCTAssertEqual(requests(to: "bilivideo.com"), 1)
        XCTAssertEqual(requests(to: "hdslb.com"), 2)
        XCTAssertTrue(store.hasCover(for: "bili:BV1three:p1"))
    }

    /// 高画質の配信（合成の分割動画：640×360、先頭0〜779が初期化、780〜843が目次）。映っているのは、pattern・makeVideo と2色が逆の市松模様。
    private let sceneDash = ThumbnailVideoStream(urls: ["https://a.bilivideo.com/scene.m4s"], height: 1080, initStart: 0, initEnd: 779, indexStart: 780, indexEnd: 843)

    nonisolated private static func part(of data: Data, for request: URLRequest) -> (status: Int, body: Data) {
        let bounds = (request.value(forHTTPHeaderField: "Range") ?? "").dropFirst("bytes=".count).split(separator: "-").compactMap { Int($0) }
        guard bounds.count == 2, bounds[0] <= bounds[1], bounds[1] < data.count else { return (416, Data()) }
        return (206, data.subdata(in: bounds[0]..<(bounds[1] + 1)))
    }

    /// 保存した動画から選んだ場面は、高画質の配信から取り出す。取得できなければ手元の画質で作って印（rough）を残し、あとで画像だけを取り直す。
    func testChosenSceneComesFromTheHighQualityStreamOrIsMarkedForLater() async throws {
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let video = try await makeVideo(seconds: 3, darkUntil: 1.5, swapped: true), different = try await makeVideo(seconds: 3, darkUntil: 1.5)
        let dash = try Data(contentsOf: XCTUnwrap(Bundle(for: ArtworkTests.self).url(forResource: "scene-dash", withExtension: "mp4")))
        let black = try XCTUnwrap(makeImage(width: 320, height: 180) { _, _ in (0, 0, 0) }.jpegData(compressionQuality: 0.9))
        let store = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration), stream = sceneDash
        func width(_ key: String) -> Int { Int(store.image(for: key)?.size.width ?? 0) }

        StubProtocol.install { Self.part(of: dash, for: $0) }
        let sharp = "bili:BV1sharp:p1", enough = "bili:BV1enough:p1", none = "bili:BV1none:p1", later = "bili:BV1later:p1", other = "bili:BV1other:p1"
        for key in [sharp, enough, none, later, other] { try black.write(to: store.coverFile(key)) }
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 360, sceneStream: { .stream(stream) }), for: sharp)
        XCTAssertEqual(width(sharp), 640)
        XCTAssertEqual(scene(store.pick(for: sharp)), ArtworkStore.Pick(scanned: true))
        XCTAssertEqual(StubProtocol.requests.count, 2, "初期化と目次、1場面だけを取得する")

        // 配信の同じ時刻に、選んだ場面とは別の絵が映っている：手元の画質のままで決め終える
        await store.choose(ArtworkStore.ThumbnailRequest(file: different, height: 360, sceneStream: { .stream(stream) }), for: other)
        XCTAssertEqual(StubProtocol.requests.count, 4)

        // 1080pで保存した動画は問い合わせない。高画質の配信がない動画は、手元の画質のままで決め終える
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 1080, sceneStream: { XCTFail("問い合わせない"); return .later }), for: enough)
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 360, sceneStream: { .unavailable }), for: none)
        for key in [other, enough, none] {
            XCTAssertEqual(width(key), 320)
            XCTAssertEqual(scene(store.pick(for: key), key), ArtworkStore.Pick(scanned: true))
        }

        // 取得できない：手元の画質で作り、あとで画像だけを取り直す
        StubProtocol.install { _ in (503, Data()) }
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 360, sceneStream: { .stream(stream) }), for: later)
        let rough = try XCTUnwrap(store.pick(for: later))
        XCTAssertEqual(width(later), 320)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(rough.rough), 1.5)
        await store.choose(ArtworkStore.ThumbnailRequest(thumbnailVideo: stream, sharpens: rough), for: later)
        XCTAssertEqual(store.pick(for: later), rough, "まだ取得できなければ、印を残す")
        StubProtocol.install { Self.part(of: dash, for: $0) }
        await store.choose(ArtworkStore.ThumbnailRequest(thumbnailVideo: stream, sharpens: rough), for: later)
        XCTAssertEqual(width(later), 640)
        XCTAssertEqual(store.pick(for: later)?.view, rough.view, "どの場面かの印は残す")
        XCTAssertEqual(scene(store.pick(for: later)), ArtworkStore.Pick(scanned: true))

        // 音声のみの保存で、低い画質の配信と高画質の配信が同じ画質（360pのみなど）のときは、同じ区間を二度取得しない
        let sameHeight = ThumbnailVideoStream(urls: stream.urls, height: 360, initStart: stream.initStart, initEnd: stream.initEnd, indexStart: stream.indexStart, indexEnd: stream.indexEnd)
        let audioOnly = "bili:BV1sameheight:p1"
        try black.write(to: store.coverFile(audioOnly))
        StubProtocol.install { Self.part(of: dash, for: $0) }
        await store.choose(ArtworkStore.ThumbnailRequest(duration: 3, probeVideo: sameHeight, thumbnailVideo: sameHeight), for: audioOnly)
        XCTAssertEqual(StubProtocol.requests.count, 2, "probeで取得済みの画質と同じなら再取得しない")
    }

    /// 同期で届いた決定を、保存先へ入れる。
    private func receive(_ store: SharedCoverStore, _ key: String, _ view: SharedCover.View, grade: Int = 1, rule: Int = ThumbnailRule.version, cursor: Int = 1) throws {
        struct Payload: Encodable { var rows: [SharedCover.Row], cursor: Int }
        let payload = Payload(rows: [SharedCover.Row(key: key, rule: rule, grade: grade, view: view)], cursor: cursor)
        store.syncApply(String(decoding: try JSONEncoder().encode(payload), as: UTF8.self))
    }

    /// ほかの端末が選んだ場面：調べ直さずに、同じ時刻の場面を自分の動画から取り出す。使えないときだけ、自分で選ぶ。
    func testSharedSceneIsTakenFromTheSavedVideo() async throws {
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let video = try await makeVideo(seconds: 3, darkUntil: 1.5), broken = directory.appendingPathComponent("broken.mp4")
        try Data("broken".utf8).write(to: broken)
        let old = try XCTUnwrap(pattern(640, 360, (240, 60, 60), (20, 60, 120)).jpegData(compressionQuality: 0.9))
        let store = ArtworkStore(directory: covers), shared = SharedCoverStore(directory: directory)
        store.sharedCovers = shared
        var decided = 0
        store.onDecided = { decided += 1 }
        func dark(_ key: String) async throws -> Bool? { await SceneScan.choose(image: try XCTUnwrap(store.image(for: key)?.cgImage), official: false)?.flat }

        // 自分では選ばない、真っ黒な場面でも、同じ場面にする（自分の判断を入れると、端末ごとに違う画像になる）
        let same = "bili:BV1aaaaaaaaa:p1", early = SharedCover.View(at: 500)
        try old.write(to: store.coverFile(same))
        store.remember(ArtworkStore.Pick(scanned: true, view: SharedCover.View(at: 2000)), for: same)
        try receive(shared, same, early)
        XCTAssertNotNil(store.pendingShared(same, hasVideo: true))
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 1080), for: same)
        XCTAssertEqual(store.pick(for: same), ArtworkStore.Pick(scanned: true, view: early))
        let isDark = try await dark(same)
        XCTAssertEqual(isDark, true)
        XCTAssertNil(store.pendingShared(same, hasVideo: true))
        XCTAssertEqual(decided, 0, "ほかの端末に合わせた結果は、送り返さない")
        // 裏の選び直しの順番を待つ間に合わせ終えた曲：順番が来ても、自分の選択に戻さない
        let adopted = try Data(contentsOf: store.coverFile(same))
        let kept = await store.choose(ArtworkStore.ThumbnailRequest(official: pattern(1280, 720), file: video, height: 1080), for: same)
        XCTAssertTrue(kept)
        XCTAssertEqual(store.pick(for: same), ArtworkStore.Pick(scanned: true, view: early))
        XCTAssertEqual(try Data(contentsOf: store.coverFile(same)), adopted)
        // 表紙を確かめていない曲も、同じ場面の決定で決め終える（画像は変えない）
        store.remember(ArtworkStore.Pick(scanned: true, wait: true, view: early), for: same)
        XCTAssertNotNil(store.pendingShared(same, hasVideo: true))
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 1080, wait: true), for: same)
        XCTAssertEqual(store.pick(for: same), ArtworkStore.Pick(scanned: true, view: early))
        XCTAssertEqual(try Data(contentsOf: store.coverFile(same)), adopted)
        XCTAssertTrue(store.sharedRows(songs: [same], multiPart: []).isEmpty)

        // 選び直しを求められても、同じ場面を作り直す
        try old.write(to: store.coverFile(same))
        store.forgetPicks(for: [same])
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 1080), for: same)
        XCTAssertNotEqual(try Data(contentsOf: store.coverFile(same)), old)
        XCTAssertEqual(store.pick(for: same)?.view, early)

        // 長さの違う動画：この端末では使えないので、自分で選び、同じ決定は二度と試さない
        let long = "bili:BV1bbbbbbbbb:p1", late = SharedCover.View(at: 60_000)
        try receive(shared, long, late, cursor: 2)
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 1080), for: long)
        XCTAssertEqual(store.pick(for: long)?.declined, late)
        XCTAssertLessThan(try XCTUnwrap(store.pick(for: long)?.view?.at), 3000)
        XCTAssertNil(store.pendingShared(long, hasVideo: true))
        XCTAssertEqual(decided, 1)

        // 決め終えていた曲：自分の結果をそのまま残す
        let settled = "bili:BV1ccccccccc:p1", mine = ArtworkStore.Pick(found: .title, scanned: true, view: SharedCover.View(at: 2000))
        try old.write(to: store.coverFile(settled))
        store.remember(mine, for: settled)
        try receive(shared, settled, late, cursor: 3)
        await store.choose(ArtworkStore.ThumbnailRequest(file: video, height: 1080), for: settled)
        XCTAssertEqual(store.pick(for: settled), ArtworkStore.Pick(found: .title, scanned: true, view: SharedCover.View(at: 2000), declined: late))
        XCTAssertEqual(try Data(contentsOf: store.coverFile(settled)), old)

        // 読めない動画：1回目は何も変えない（一時的な失敗のこともある）
        let unreadable = "bili:BV1ddddddddd:p1"
        try old.write(to: store.coverFile(unreadable))
        try receive(shared, unreadable, early, cursor: 4)
        let done = await store.choose(ArtworkStore.ThumbnailRequest(file: broken, height: 1080), for: unreadable)
        XCTAssertFalse(done)
        XCTAssertNil(store.pick(for: unreadable))
        XCTAssertEqual(try Data(contentsOf: store.coverFile(unreadable)), old)

        // 音声だけで決めた決定は、動画を保存した曲には使わない
        try receive(shared, "bili:BV1eeeeeeeee:p1", early, grade: 0, cursor: 5)
        XCTAssertNil(store.pendingShared("bili:BV1eeeeeeeee:p1", hasVideo: true))
        XCTAssertNotNil(store.pendingShared("bili:BV1eeeeeeeee:p1", hasVideo: false))
    }

    /// ほかの端末が選んだものが、公開されているサムネイルのとき・動画を保存していない曲のとき。今は取得できなければ、画像を変えずにあとへ回す。
    func testSharedCoverAndSharedSceneWithoutASavedVideo() async throws {
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let dash = try Data(contentsOf: XCTUnwrap(Bundle(for: ArtworkTests.self).url(forResource: "scene-dash", withExtension: "mp4")))
        let old = try XCTUnwrap(pattern(320, 180).jpegData(compressionQuality: 0.85)), published = pattern(1280, 720)
        let store = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration), shared = SharedCoverStore(directory: directory), stream = sceneDash
        store.sharedCovers = shared
        func width(_ key: String) -> Int { Int(store.image(for: key)?.size.width ?? 0) }

        // 公開されているサムネイル
        let cover = "bili:BV1aaaaaaaaa:p1", mine = ArtworkStore.Pick(scanned: true, view: SharedCover.View(at: 1000))
        try old.write(to: store.coverFile(cover))
        store.remember(mine, for: cover)
        try receive(shared, cover, .cover)
        let postponed = await store.choose(ArtworkStore.ThumbnailRequest(wait: true), for: cover)
        XCTAssertTrue(postponed)
        XCTAssertEqual(store.pick(for: cover), mine, "取得できないときは、何も変えない")
        await store.choose(ArtworkStore.ThumbnailRequest(official: published), for: cover)
        XCTAssertEqual(store.pick(for: cover), ArtworkStore.Pick(scanned: true, published: true, view: .cover))
        XCTAssertEqual(width(cover), 1280)

        // 削除された動画など、待っても取得できないとき
        let gone = "bili:BV1bbbbbbbbb:p1"
        try old.write(to: store.coverFile(gone))
        store.remember(mine, for: gone)
        try receive(shared, gone, .cover, cursor: 2)
        await store.choose(ArtworkStore.ThumbnailRequest(coverGone: true), for: gone)
        XCTAssertEqual(store.pick(for: gone)?.declined, .cover)
        XCTAssertEqual(store.pick(for: gone)?.view, mine.view)

        // 動画を保存していない曲：その1場面だけを配信から取り出す
        let scene = "bili:BV1ccccccccc:p1", view = SharedCover.View(at: 1000)
        try old.write(to: store.coverFile(scene))
        try receive(shared, scene, view, cursor: 3)
        await store.choose(ArtworkStore.ThumbnailRequest(sceneStream: { .later }), for: scene)
        XCTAssertNil(store.pick(for: scene))
        StubProtocol.install { _ in (503, Data()) }
        await store.choose(ArtworkStore.ThumbnailRequest(sceneStream: { .stream(stream) }), for: scene)
        XCTAssertNil(store.pick(for: scene), "通信の失敗は、あとでもう一度試す")
        XCTAssertEqual(try Data(contentsOf: store.coverFile(scene)), old)
        StubProtocol.install { Self.part(of: dash, for: $0) }
        await store.choose(ArtworkStore.ThumbnailRequest(sceneStream: { .stream(stream) }), for: scene)
        XCTAssertEqual(store.pick(for: scene), ArtworkStore.Pick(scanned: true, view: view))
        XCTAssertEqual(width(scene), 640)

        // 画像がまだない曲：今は取得できなければ、自分で決めておき、あとで同じ場面にする
        let new = "bili:BV1ddddddddd:p1"
        try receive(shared, new, view, cursor: 4)
        await store.choose(ArtworkStore.ThumbnailRequest(official: published), for: new)
        XCTAssertEqual(store.pick(for: new)?.view, .cover)
        XCTAssertNil(store.pick(for: new)?.declined)
        XCTAssertNotNil(store.pendingShared(new, hasVideo: false))
    }

    /// 送る行と保存：決め終えた曲だけを、数字だけで送る。起動し直しても、受け取った決定と続きの位置が残る。
    func testSharedRowsAndTheirStorage() throws {
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let picture = try XCTUnwrap(pattern(320, 180).jpegData(compressionQuality: 0.85))
        let store = ArtworkStore(directory: covers), aliases = [["aid": "123", "bvid": "BV1ggggggggg"]]
        let shared = SharedCoverStore(directory: directory) { aliases }
        store.sharedCovers = shared
        let picks: [String: ArtworkStore.Pick] = [
            "bili:BV1aaaaaaaaa:p1": ArtworkStore.Pick(scanned: true, view: SharedCover.View(at: 1500, crop: [100, 0, 800, 1000])),
            "bili:BV1bbbbbbbbb:p1": ArtworkStore.Pick(found: .title, published: true),                              // どの場面かを残していなかった版の記録
            "bili:BV1ccccccccc:p1": ArtworkStore.Pick(scanned: true, wait: true, view: SharedCover.View(at: 1)),   // 公開されているサムネイルを、まだ確かめていない
            "bili:BV1ddddddddd:p1": ArtworkStore.Pick(scanned: true),                                               // どの場面か分からない
            "bili:BV1eeeeeeeee:p2": ArtworkStore.Pick(published: true, view: .cover),                               // 複数パートの表紙は、曲を見分けられない
            "bili:BV1fffffffff:p1": ArtworkStore.Pick(rule: 2, scanned: true, view: SharedCover.View(at: 1)),      // 前の規則
            "bili:BV1jjjjjjjjj:p1": ArtworkStore.Pick(published: true, view: .cover),                               // 何も分からない表紙で、動画の中も調べていない
            "local:a.mp4": ArtworkStore.Pick(scanned: true, view: SharedCover.View(at: 1)),
            "bili:BV1ggggggggg:p1": ArtworkStore.Pick(scanned: true, view: SharedCover.View(at: 7000))
        ]
        for (key, pick) in picks { try picture.write(to: store.coverFile(key)); store.remember(pick, for: key) }
        shared.rows = { store.sharedRows(songs: Set(picks.keys), multiPart: ["bili:BV1eeeeeeeee:p2"]) }
        XCTAssertEqual(shared.rows().map(\.key), ["bili:BV1aaaaaaaaa:p1", "bili:BV1bbbbbbbbb:p1", "bili:BV1ggggggggg:p1"])
        let sent = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(shared.syncRows()).utf8)) as? [[String: Any]])
        XCTAssertEqual(Set(sent[0].keys), ["key", "rule", "grade", "view"])
        for row in sent { XCTAssertEqual(Set((row["view"] as? [String: Any] ?? [:]).keys), ["at", "crop"], "値がなくても null として送る") }

        // 相手の端末が BV を知らず、av の形で届いた決定も、同じ曲として扱う
        var arrived: Set<String> = []
        shared.onArrived = { arrived = $0 }
        try receive(shared, "bili-av:123:p1", SharedCover.View(at: 9000), cursor: 41)
        XCTAssertEqual(arrived, ["bili-av:123:p1", "bili:BV1ggggggggg:p1"])
        XCTAssertEqual(store.pendingShared("bili:BV1ggggggggg:p1", hasVideo: true)?.view, SharedCover.View(at: 9000))
        XCTAssertEqual(shared.rows().map(\.key), ["bili:BV1aaaaaaaaa:p1", "bili:BV1bbbbbbbbb:p1"], "先に届いたほうを残すので、送らない")

        // 読めない・正しくない行は使わない
        try receive(shared, "local:a.mp4", SharedCover.View(at: 1), cursor: 42)
        try receive(shared, "bili:BV1hhhhhhhhh:p1", SharedCover.View(at: 1, crop: [0, 0, 0, 0]), cursor: 43)
        shared.syncApply("{")
        XCTAssertNil(shared.decision(for: "local:a.mp4"))
        XCTAssertNil(shared.decision(for: "bili:BV1hhhhhhhhh:p1"))

        let again = SharedCoverStore(directory: directory) { aliases }
        XCTAssertEqual(again.decision(for: "bili:BV1ggggggggg:p1")?.view, SharedCover.View(at: 9000))
        let state = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(XCTUnwrap(again.syncRead(deviceId: "ios-test")).utf8)) as? [String: Any])
        XCTAssertEqual(state["cursor"] as? Int, 43)
        XCTAssertEqual(state["deviceId"] as? String, "ios-test")
        again.resetSync()
        XCTAssertNil(SharedCoverStore(directory: directory).decision(for: "bili-av:123:p1"))
    }

    /// 決め終えた曲は、まとめて1回で送る。
    func testDecidedSongsAreSentTogether() async throws {
        var sent = 0
        let batch = CoverBatch(limit: 3, seconds: 0.05) { sent += 1 }
        batch.flush()
        XCTAssertEqual(sent, 0)
        for _ in 0..<3 { batch.add() }
        XCTAssertEqual(sent, 1)
        batch.add()
        XCTAssertEqual(sent, 1)
        batch.flush()
        XCTAssertEqual(sent, 2)
        batch.add()
        let end = Date().addingTimeInterval(5)
        while sent < 3, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(sent, 3)
    }

    /// 裏の選び直し：最初の同期が終わるのを待ってから始め、決め終えた曲に決定が届いたら、その曲だけをもう一度行う。
    func testBackgroundReselectionFollowsDecisionsThatArrive() async throws {
        let covers = directory.appendingPathComponent("thumbnails", isDirectory: true), mediaDir = directory.appendingPathComponent("downloads", isDirectory: true)
        for folder in [covers, mediaDir] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let published = try XCTUnwrap(pattern(1280, 720).jpegData(compressionQuality: 0.85)), old = try XCTUnwrap(pattern(320, 180).jpegData(compressionQuality: 0.85))
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"):
                let id = request.url?.query?.contains("BV1aaaaaaaaa") == true ? "BV1aaaaaaaaa" : "BV1bbbbbbbbb"
                return (200, try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["bvid": id, "aid": 1, "title": "t", "duration": 4, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 4]]]]))
            case ("i0.hdslb.com", "/pic.jpg"): return (200, published)
            default: return (404, Data())
            }
        }
        let artwork = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration), shared = SharedCoverStore(directory: directory)
        artwork.sharedCovers = shared
        let service = try await makeService(artwork: artwork, mediaDirectory: mediaDir)
        shared.onArrived = { service.sharedCoversArrived($0) }
        let entries = ["BV1aaaaaaaaa", "BV1bbbbbbbbb"].map { EntryItem(id: $0, title: $0, type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/\($0)/") }
        let keys = await service.refreshKeys(entries: entries), a = try XCTUnwrap(keys["BV1aaaaaaaaa"]), b = try XCTUnwrap(keys["BV1bbbbbbbbb"])
        for key in [a, b] { try old.write(to: artwork.coverFile(key)) }
        artwork.remember(ArtworkStore.Pick(view: SharedCover.View(at: 1000)), for: b) // 決め終えている
        var waited = 0, finished = 0
        service.thumbnailsSynced = { waited += 1; try? self.receive(shared, a, .cover) }
        service.thumbnailsDecided = { finished += 1 }
        service.refreshThumbnails(entries: entries, mediaDirectory: directory.appendingPathComponent("media"))
        try await wait { service.thumbnailRefresh.task == nil }
        XCTAssertEqual(waited, 1)
        XCTAssertGreaterThanOrEqual(finished, 1)
        XCTAssertEqual(artwork.pick(for: a), ArtworkStore.Pick(scanned: true, published: true, view: .cover))
        XCTAssertEqual(try Data(contentsOf: artwork.coverFile(b)), old)

        try receive(shared, b, .cover, cursor: 2)
        try await wait { service.thumbnailRefresh.task == nil }
        XCTAssertEqual(artwork.pick(for: b), ArtworkStore.Pick(scanned: true, published: true, view: .cover))
        XCTAssertEqual(Int(artwork.image(for: b)?.size.width ?? 0), 1280)
        XCTAssertEqual(waited, 1, "待つのは、最初の1回だけ")
    }

    /// 高画質の場面の取得だけが残っている曲：次の起動で配信を問い合わせて、画像だけを替える。失敗した曲は印を残し、同じ起動の間は二度問い合わせない。
    func testBackgroundReselectionSharpensRoughScenesOnce() async throws {
        let covers = directory.appendingPathComponent("thumbnails", isDirectory: true), mediaDir = directory.appendingPathComponent("downloads", isDirectory: true)
        for folder in [covers, mediaDir] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let dash = try Data(contentsOf: XCTUnwrap(Bundle(for: ArtworkTests.self).url(forResource: "scene-dash", withExtension: "mp4")))
        let old = try XCTUnwrap(pattern(320, 180, (40, 90, 200), (230, 120, 60)).jpegData(compressionQuality: 0.85)) // 配信と同じ並び
        let audio: [String: Any] = ["id": 30280, "bandwidth": 192000, "codecs": "mp4a.40.2", "baseUrl": "https://a.bilivideo.com/audio.m4s"]
        let picture: [String: Any] = ["id": 80, "height": 1080, "bandwidth": 1000, "codecs": "avc1.640028", "baseUrl": "https://a.bilivideo.com/scene.m4s", "segment_base": ["initialization": "0-779", "index_range": "780-843"]]
        StubProtocol.install { request in
            let query = request.url?.query ?? ""
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"):
                let id = ["BV1aaaaaaaaa", "BV1bbbbbbbbb", "BV1ccccccccc"].first { query.contains($0) } ?? ""
                return (200, try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["bvid": id, "aid": 1, "title": "t", "duration": 4, "pages": [["page": 1, "cid": 7, "duration": 4]]]]))
            case ("api.bilibili.com", "/x/player/playurl"):
                if query.contains("BV1bbbbbbbbb") { return (503, Data()) }
                let videos = query.contains("BV1ccccccccc") ? [] : [picture]
                return (200, try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["timelength": 4000, "dash": ["audio": [audio], "video": videos]]]))
            case ("a.bilivideo.com", "/scene.m4s"): return Self.part(of: dash, for: request)
            default: return (404, Data())
            }
        }
        let artwork = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration)
        let service = try await makeService(artwork: artwork, mediaDirectory: mediaDir)
        // a：取り直せる　b：一時的な失敗　c：高画質の配信がない
        let entries = ["BV1aaaaaaaaa", "BV1bbbbbbbbb", "BV1ccccccccc"].map { EntryItem(id: $0, title: $0, type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/\($0)/") }
        let keys = await service.refreshKeys(entries: entries)
        for key in keys.values {
            try old.write(to: artwork.coverFile(key))
            artwork.remember(ArtworkStore.Pick(scanned: true, rough: 2), for: key)
        }
        service.refreshThumbnails(entries: entries, mediaDirectory: directory.appendingPathComponent("media"))
        try await wait { service.thumbnailRefresh.task == nil }
        let a = try XCTUnwrap(keys["BV1aaaaaaaaa"]), b = try XCTUnwrap(keys["BV1bbbbbbbbb"]), c = try XCTUnwrap(keys["BV1ccccccccc"])
        XCTAssertEqual(Int(artwork.image(for: a)?.size.width ?? 0), 640)
        for key in [b, c] { XCTAssertEqual(try Data(contentsOf: artwork.coverFile(key)), old) }
        XCTAssertEqual([a, b, c].map { artwork.pick(for: $0)?.rough }, [nil, 2, nil])
        let count = StubProtocol.requests.count
        service.refreshThumbnails(entries: entries, mediaDirectory: directory.appendingPathComponent("media"))
        try await wait { service.thumbnailRefresh.task == nil }
        XCTAssertEqual(StubProtocol.requests.count, count)
    }

    /// 高画質の配信が制限の応答を返したら、その起動中は、ほかの曲の問い合わせも始めない。待っている間に選び直した曲・画像を整理した曲は、古い結果で上書きしない。
    func testRefusedSceneStopsRequestsAndStaleSceneIsNotWritten() async throws {
        let covers = directory.appendingPathComponent("thumbnails", isDirectory: true), mediaDir = directory.appendingPathComponent("downloads", isDirectory: true)
        for folder in [covers, mediaDir] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let dash = try Data(contentsOf: XCTUnwrap(Bundle(for: ArtworkTests.self).url(forResource: "scene-dash", withExtension: "mp4")))
        let old = try XCTUnwrap(pattern(320, 180).jpegData(compressionQuality: 0.85))
        let audio: [String: Any] = ["id": 30280, "bandwidth": 192000, "codecs": "mp4a.40.2", "baseUrl": "https://a.bilivideo.com/audio.m4s"]
        let picture: [String: Any] = ["id": 80, "height": 1080, "bandwidth": 1000, "codecs": "avc1.640028", "baseUrl": "https://a.bilivideo.com/scene.m4s", "segment_base": ["initialization": "0-779", "index_range": "780-843"]]
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"):
                return (200, try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["bvid": "BV1aaaaaaaaa", "aid": 1, "title": "t", "duration": 4, "pages": [["page": 1, "cid": 7, "duration": 4]]]]))
            case ("api.bilibili.com", "/x/player/playurl"):
                return (200, try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["timelength": 4000, "dash": ["audio": [audio], "video": [picture]]]]))
            default: return (412, Data())
            }
        }
        let artwork = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration)
        let service = try await makeService(artwork: artwork, mediaDirectory: mediaDir)
        let entries = ["BV1aaaaaaaaa", "BV1bbbbbbbbb"].map { EntryItem(id: $0, title: $0, type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/\($0)/") }
        let keys = await service.refreshKeys(entries: entries), rough = ArtworkStore.Pick(scanned: true, rough: 2)
        for key in keys.values { try old.write(to: artwork.coverFile(key)); artwork.remember(rough, for: key) }
        service.refreshThumbnails(entries: entries, mediaDirectory: directory.appendingPathComponent("media"))
        try await wait { service.thumbnailRefresh.task == nil }
        XCTAssertTrue(service.thumbnailRefresh.networkOff)
        XCTAssertEqual(StubProtocol.requests.filter { $0.url?.path == "/x/player/playurl" }.count, 1)
        for key in keys.values {
            XCTAssertEqual(artwork.pick(for: key), rough)
            XCTAssertEqual(try Data(contentsOf: artwork.coverFile(key)), old)
        }

        // 選び直した曲・画像を整理した曲
        StubProtocol.install { Self.part(of: dash, for: $0) }
        artwork.scenesOff = false
        let changed = try XCTUnwrap(keys["BV1aaaaaaaaa"]), removed = "bili:BV1removed:p1", new = ArtworkStore.Pick(found: .person, scanned: true)
        artwork.remember(new, for: changed)
        artwork.remember(rough, for: removed)
        for key in [changed, removed] { await artwork.choose(ArtworkStore.ThumbnailRequest(thumbnailVideo: sceneDash, sharpens: rough), for: key) }
        XCTAssertEqual(artwork.pick(for: changed), new)
        XCTAssertEqual(try Data(contentsOf: artwork.coverFile(changed)), old)
        XCTAssertFalse(artwork.hasImage(for: removed))
        // 選び直しの対象にしても、画像を替えるまで、取得待ちの印は残る
        artwork.forgetPicks(for: Array(keys.values))
        XCTAssertEqual(artwork.pick(for: try XCTUnwrap(keys["BV1bbbbbbbbb"]))?.rough, 2)
        XCTAssertNil(artwork.pick(for: changed))
    }

    /// 起動後の選び直し：画像がある曲だけを1度ずつ確かめ、失敗しても画像を残す。複数パートの曲は、表紙を取り直さない。
    func testBackgroundReselectionChecksEachPublishedCoverOnce() async throws {
        let covers = directory.appendingPathComponent("thumbnails", isDirectory: true), mediaDir = directory.appendingPathComponent("downloads", isDirectory: true)
        for folder in [covers, mediaDir] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let published = try XCTUnwrap(pattern(1280, 720).jpegData(compressionQuality: 0.85))
        let old = try XCTUnwrap(pattern(320, 180, (240, 60, 60), (20, 60, 120)).jpegData(compressionQuality: 0.85))
        StubProtocol.install { request in
            let query = request.url?.query ?? ""
            switch (request.url?.host, request.url?.path ?? "") {
            case ("api.bilibili.com", "/x/web-interface/view"):
                if query.contains("BV1ccccccccc") { return (200, Data(#"{"code":-404,"message":"gone"}"#.utf8)) }
                if query.contains("BV1ddddddddd") { return (503, Data()) }
                let id = query.contains("BV1aaaaaaaaa") ? "BV1aaaaaaaaa" : "BV1bbbbbbbbb"
                return (200, try! JSONSerialization.data(withJSONObject: ["code": 0, "data": ["bvid": id, "aid": 1, "title": "t", "duration": 120, "pic": "https://i0.hdslb.com/pic.jpg", "pages": [["page": 1, "cid": 7, "duration": 120]]]]))
            case ("i0.hdslb.com", "/pic.jpg"): return (200, published)
            default: return (404, Data())
            }
        }
        let artwork = ArtworkStore(directory: covers, configuration: StubProtocol.session().configuration)
        let service = try await makeService(artwork: artwork, mediaDirectory: mediaDir)
        // a：取り直せる　b：画像がない（対象外）　c：削除済み　d：一時的な失敗　e：複数パート
        let urls = ["a": "BV1aaaaaaaaa/", "b": "BV1bbbbbbbbb/", "c": "BV1ccccccccc/", "d": "BV1ddddddddd/", "e1": "BV1eeeeeeeee/", "e2": "BV1eeeeeeeee/?p=2"]
        let entries = urls.sorted { $0.key < $1.key }.map { EntryItem(id: $0.key, title: $0.key, type: "bilibili", fileName: nil, url: "https://www.bilibili.com/video/" + $0.value) }
        let keys = await service.refreshKeys(entries: entries)
        XCTAssertEqual(keys.count, 6)
        for id in ["a", "c", "d", "e1", "e2"] { try old.write(to: artwork.coverFile(try XCTUnwrap(keys[id]))) }

        func settle() async throws {
            service.refreshThumbnails(entries: entries, mediaDirectory: directory.appendingPathComponent("media"))
            let end = Date().addingTimeInterval(Self.limit)
            while service.thumbnailRefresh.task != nil, Date() < end { try await Task.sleep(nanoseconds: 20_000_000) }
            XCTAssertNil(service.thumbnailRefresh.task)
        }
        try await settle()
        func views() -> Int { StubProtocol.requests.filter { $0.url?.path == "/x/web-interface/view" }.count }
        XCTAssertEqual(views(), 3, "画像のない曲・複数パートの曲は問い合わせない")
        XCTAssertEqual(Int(artwork.image(for: keys["a"])?.size.width ?? 0), 1280)
        XCTAssertFalse(artwork.hasKnownImage(for: keys["b"]))
        for id in ["c", "d", "e1", "e2"] {
            let key = try XCTUnwrap(keys[id])
            XCTAssertEqual(try Data(contentsOf: artwork.coverFile(key)), old, id)
            XCTAssertTrue(artwork.isJudged(key, hasVideo: false), id)
            XCTAssertEqual(artwork.pick(for: key)?.wait, id == "d" ? true : nil, "一時的な失敗だけを、次の起動で確かめ直す")
        }
        try await settle()
        XCTAssertEqual(views(), 3, "同じ起動の間は、二度問い合わせない")
        service.thumbnailRefresh.handled.removeAll()
        try await settle()
        XCTAssertEqual(views(), 4, "次の起動では、確かめられなかった曲だけを問い合わせる")
    }

    func testPlaylistCoverKeepsItsFrameWithAnyImage() {
        for (width, height) in [(1920, 1080), (640, 640), (640, 480), (180, 320), (1920, 800)] {
            let image = makeImage(width: width, height: height) { _, _ in (120, 80, 180) }
            func fitted(_ view: PlaylistCover) -> CGSize {
                UIHostingController(rootView: view.frame(width: 160)).sizeThatFits(in: CGSize(width: 160, height: 300))
            }
            let card = fitted(PlaylistCover(image: image, aspectRatio: 16 / 10, alwaysFills: true)), row = fitted(PlaylistCover(image: image))
            XCTAssertEqual(card.width, 160, accuracy: 1.0)
            XCTAssertEqual(card.height, 100, accuracy: 1.0, "ホームのカードは16:10の枠内に収まり、横へ膨張しないこと")
            XCTAssertEqual(row.width, 160, accuracy: 1.0)
            XCTAssertEqual(row.height, 90, accuracy: 1.0, "一覧の枠は16:9")
        }
    }

    /// 正方形や4:3の画像は、16:9の枠で切らずに収める（PC版 list-artwork.test.cjs と同じ例）。
    func testPlaylistCoverShowsTheWholeImageWhenTheFrameWouldCutItOff() {
        for (width, height) in [(1920, 1080), (320, 200), (1146, 717), (300, 200), (1000, 480)] {
            XCTAssertFalse(PlaylistCover.showsWhole(CGSize(width: width, height: height)), "\(width)x\(height)")
        }
        for (width, height) in [(256, 256), (320, 240), (180, 320), (1920, 800)] {
            XCTAssertTrue(PlaylistCover.showsWhole(CGSize(width: width, height: height)), "\(width)x\(height)")
        }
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

        XCTAssertEqual(artwork.removeImages(named: [ArtworkStore.name(key)]).count, 1)
        XCTAssertFalse(artwork.hasKnownImage(for: key))
        XCTAssertNil(artwork.thumbnailImage(for: key))
    }

    /// PCで設定したサムネイルは、自動の画像より優先して使い、外すと元に戻る。違う内容・画像でないものは受け取らない。
    func testAThumbnailSetOnThePCComesFirstAndCanBeRemoved() async throws {
        let covers = directory.appendingPathComponent("covers", isDirectory: true)
        try FileManager.default.createDirectory(at: covers, withIntermediateDirectories: true)
        let artwork = ArtworkStore(directory: covers), key = "local:song.mp3", other = "local:copy.mp3"
        let jpeg = { (width: Int) in try XCTUnwrap(self.makeImage(width: width, height: 180) { _, _ in (90, 120, 200) }.jpegData(compressionQuality: 0.8)) }
        try jpeg(160).write(to: artwork.coverFile(key))
        XCTAssertEqual(Int(artwork.image(for: key)?.size.width ?? 0), 160)
        XCTAssertFalse(artwork.hasKnownImage(for: other))
        let picked = try jpeg(320), file = directory.appendingPathComponent("picked"), hash = LanClient.fingerprint(of: picked), revision = artwork.revision
        try picked.write(to: file)
        var stored = try await artwork.setOwnCover(from: file, hash: LanClient.fingerprint(of: Data([1])), for: [key])
        XCTAssertFalse(stored, "受け取った中身が、PCの一覧と違う")
        try Data("文章".utf8).write(to: file)
        stored = try await artwork.setOwnCover(from: file, hash: LanClient.fingerprint(of: Data("文章".utf8)), for: [key])
        XCTAssertFalse(stored, "画像ではない")
        XCTAssertEqual(artwork.revision, revision)
        XCTAssertFalse(artwork.hasOwnCover(key))
        try picked.write(to: file)
        var changed: [[String]] = []
        artwork.onOwnCoversChanged = { changed.append($0) }
        stored = try await artwork.setOwnCover(from: file, hash: hash, for: [key, other])
        XCTAssertTrue(stored)
        XCTAssertEqual(changed, [[key, other]])
        XCTAssertGreaterThan(artwork.revision, revision)
        for key in [key, other] {
            XCTAssertTrue(artwork.hasKnownImage(for: key))
            XCTAssertEqual(Int(artwork.image(for: key)?.size.width ?? 0), 320)
        }
        var here = await artwork.hasOwnCover(key, bytes: Int64(picked.count), hash: hash)
        XCTAssertTrue(here)
        here = await artwork.hasOwnCover(key, bytes: Int64(picked.count), hash: LanClient.fingerprint(of: Data([1])))
        XCTAssertFalse(here)
        // 2曲目で書けなくなっても、書けた曲は新しい画像で表示する
        let next = try jpeg(200), long = "local:" + String(repeating: "a", count: 300) + ".mp3"
        try next.write(to: file)
        do {
            _ = try await artwork.setOwnCover(from: file, hash: LanClient.fingerprint(of: next), for: [key, long])
            XCTFail("長すぎる名前には書けない")
        } catch {}
        XCTAssertEqual(Int(artwork.image(for: key)?.size.width ?? 0), 200)
        // 使っていない画像の整理では、ほかの画像と同じく数え、選んだものだけを消す
        let images = await artwork.storedImages()
        XCTAssertEqual(Set(images.keys), [ArtworkStore.name(key), ArtworkStore.name(other)])
        XCTAssertEqual(artwork.removeImages(named: [ArtworkStore.name(other)]).count, 1)
        XCTAssertFalse(artwork.hasKnownImage(for: other))
        artwork.removeOwnCover(key)
        XCTAssertEqual(Int(artwork.image(for: key)?.size.width ?? 0), 160, "元の画像に戻る")
        XCTAssertEqual(changed.last, [key])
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

        // 整理のあとに、古い画像を出さない
        _ = artwork.removeImages(named: [ArtworkStore.name(keys[0])])
        XCTAssertNil(artwork.rows.cached(keys[0]))
        _ = artwork.removeImages(named: [ArtworkStore.name(late)])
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
        let audioCover = pattern(640, 360)
        let coverData = try XCTUnwrap(audioCover.jpegData(compressionQuality: 0.9))
        let coverFile = coversDir.appendingPathComponent("bili_BV1samecover_p1.jpg")
        try coverData.write(to: coverFile)

        let store = ArtworkStore(directory: coversDir)
        // 1) 音声のみ保存時に正常表紙を確定
        await store.prepareForDownloadedAudio(key: key, duration: 120)
        XCTAssertTrue(store.isJudged(key, hasVideo: false))
        XCTAssertFalse(store.isJudged(key, hasVideo: true), "動画を保存したときは、動画の中を調べる")
        let bytesAfterAudio = try Data(contentsOf: coverFile)

        // 2) 後から保存した動画から場面を選べなければ（ここでは読めない動画）、画像はそのままで、ファイルも増えない
        let dummyVideo = directory.appendingPathComponent("dummy.mp4")
        try Data("not-needed".utf8).write(to: dummyVideo)
        await store.prepareForDownloadedVideo(file: dummyVideo, key: key, duration: 120, videoHeight: 720)

        let bytesAfterVideo = try Data(contentsOf: coverFile)
        XCTAssertEqual(bytesAfterVideo, bytesAfterAudio, "動画追加DL後も音声時の表紙バイトが1バイトも変わらない")
        let summary = await store.cacheSummaryAsync()
        XCTAssertEqual(summary.files, 1, "キャッシュ画像は1曲1枚のまま膨れない")
    }

    func testAudioSaveProbesStreamAfterPrefetchedCoverLacksTitleOrPersonAndGuardsOverflow() async throws {
        let coversDir = directory.appendingPathComponent("covers", isDirectory: true)
        let folder = directory.appendingPathComponent("probe-tmp", isDirectory: true)
        for dir in [coversDir, folder] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
        let dash = try Data(contentsOf: XCTUnwrap(Bundle(for: ArtworkTests.self).url(forResource: "scene-dash", withExtension: "mp4")))
        let plainCover = try XCTUnwrap(pattern(320, 180).jpegData(compressionQuality: 0.85))
        StubProtocol.install { request in
            switch (request.url?.host, request.url?.path ?? "") {
            case ("i0.hdslb.com", "/plain.jpg"): return (200, plainCover)
            case ("a.bilivideo.com", "/scene.m4s"): return Self.part(of: dash, for: request)
            default: return (404, Data())
            }
        }
        let store = ArtworkStore(directory: coversDir, configuration: StubProtocol.session().configuration)
        let key = "bili:BV1probeaftr:p1"
        await store.fetch(key: key, urlString: "https://i0.hdslb.com/plain.jpg")
        XCTAssertTrue(store.hasCheckedCover(key))
        XCTAssertNil(store.pick(for: key)?.found)

        await store.prepareForDownloadedAudio(key: key, coverURL: "https://i0.hdslb.com/plain.jpg", duration: 4, probeVideo: sceneDash, thumbnailVideo: sceneDash)
        let probeRequests = StubProtocol.requests.filter { $0.url?.host == "a.bilivideo.com" }.count
        XCTAssertGreaterThan(probeRequests, 0, "表紙を事前取得済みでも題名・人物がなければ音声保存完了時に配信を部分取得して調べる")
        XCTAssertEqual(store.pick(for: key)?.probed, true)
        XCTAssertEqual(StubProtocol.requests.filter { $0.url?.host == "i0.hdslb.com" }.count, 1, "確認済みの表紙自体は再取得しない")

        await store.prepareForDownloadedAudio(key: key, coverURL: "https://i0.hdslb.com/plain.jpg", duration: 4, probeVideo: sceneDash, thumbnailVideo: sceneDash)
        XCTAssertEqual(StubProtocol.requests.filter { $0.url?.host == "a.bilivideo.com" }.count, probeRequests, "調べ終えた曲は繰り返さない")

        // 非有限値や Int.max 境界でもトラップしない
        let nanView = SharedCover.View(seconds: .nan, crop: [.infinity, -1, 2, .nan])
        XCTAssertEqual(nanView.at, 0)
        XCTAssertNil(nanView.crop)
        let hugeStream = ThumbnailVideoStream(urls: ["https://a.bilivideo.com/scene.m4s"], height: 1080, initStart: 0, initEnd: Int.max, indexStart: 0, indexEnd: 10)
        let hugeClips = await DashFrameFetcher.fetchClips(stream: hugeStream, referer: nil, times: [1.0], folder: folder, configuration: StubProtocol.session().configuration)
        XCTAssertTrue(hugeClips.items.isEmpty)
    }
}
