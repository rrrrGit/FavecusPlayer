import AVFoundation
import UIKit
import XCTest
@testable import FavecusPlayer

/// 動画の場面分け・場面の判別・取り出し（SceneShots・SceneNet・SceneScan）。
/// 照合に使う絵と、PC版で計算した期待値は shared/fixtures/scenes.json（実在の作品の画像は使わない）。
@MainActor
final class SceneTests: XCTestCase {
    private struct Spec: Decodable {
        struct Cells: Decodable { var at: [Int], size: Int, rows: [String] }
        var base: [Int], slope: [Int]?, shapes: [[Int]]?, cells: Cells?
    }
    private struct Expected: Decodable {
        var sharp: Double, lyric: Double, subtitle: Double, crop: [Double]?, glance: [Double], score: [Double], faces: [[Double]], bonus: Double
    }
    private struct Shared: Decodable {
        struct Results: Decodable { var frames: [Expected], shots: [[[Double]]] }
        var frames: [Spec], shots: [[[Int]?]], expect: Results
    }

    private func loadShared() throws -> Shared {
        let url = try XCTUnwrap(Bundle(for: SceneTests.self).url(forResource: "scenes", withExtension: "json"))
        return try JSONDecoder().decode(Shared.self, from: Data(contentsOf: url))
    }

    /// PC版の test/support/scenes.cjs の DrawFrame と同じ描き方（整数だけの計算）。320×180のRGBA。
    private func draw(_ spec: Spec) -> [UInt8] {
        let width = SceneShots.width, height = SceneShots.height, slope = spec.slope ?? [0, 0]
        var out = [UInt8](repeating: 255, count: width * height * 4)
        func paint(_ x: Int, _ y: Int, _ color: [Int]) {
            let at = (y * width + x) * 4
            for channel in 0..<3 { out[at + channel] = UInt8(min(255, max(0, color[channel]))) }
        }
        for y in 0..<height {
            for x in 0..<width {
                let shade = (x * slope[0] + y * slope[1]) >> 3
                paint(x, y, spec.base.map { $0 + shade })
            }
        }
        for shape in spec.shapes ?? [] {
            let period = shape[7], color = Array(shape[4..<7])
            for dy in 0..<shape[3] {
                for dx in 0..<shape[2] where period == 0 || (dx / period + dy / period) % 2 == 0 { paint(shape[0] + dx, shape[1] + dy, color) }
            }
        }
        if let cells = spec.cells {
            for (j, row) in cells.rows.enumerated() {
                for (i, level) in row.enumerated() {
                    let gray = (level.hexDigitValue ?? 0) * 17
                    for dy in 0..<cells.size { for dx in 0..<cells.size { paint(cells.at[0] + i * cells.size + dx, cells.at[1] + j * cells.size + dy, [gray, gray, gray]) } }
                }
            }
        }
        return out
    }

    private func image(_ rgba: [UInt8]) throws -> CGImage {
        let provider = try XCTUnwrap(CGDataProvider(data: Data(rgba) as CFData))
        return try XCTUnwrap(CGImage(width: SceneShots.width, height: SceneShots.height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: SceneShots.width * 4, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    }

    // MARK: PC版との照合

    func testFramesAreJudgedLikeTheWindowsVersion() throws {
        let shared = try loadShared(), net = try XCTUnwrap(SceneNet.shared, "判別器の重みを、アプリから読み込める")
        XCTAssertEqual(shared.frames.count, shared.expect.frames.count)
        for (index, spec) in shared.frames.enumerated() {
            let frame = draw(spec), want = shared.expect.frames[index], name = "絵 \(index)"
            let detail = SceneShots.detail(frame), small = SceneNet.shrink(frame), one = net.glance(small), all = net.score(small)
            XCTAssertEqual(detail.sharp, want.sharp, accuracy: 0.000_01, name)
            XCTAssertEqual(detail.lyric, want.lyric, accuracy: 0.000_01, name)
            XCTAssertEqual(SceneShots.lyricAmount(frame), want.subtitle, accuracy: 0.000_01, name)
            XCTAssertEqual(SceneShots.logoCrop(frame), want.crop, name)
            for (value, wanted) in zip([one.title, one.brand, one.person], want.glance) { XCTAssertEqual(value, wanted, accuracy: 0.002, name) }
            for (value, wanted) in zip([all.title, all.brand, all.person], want.score) { XCTAssertEqual(value, wanted, accuracy: 0.002, name) }
            let faces = AnimeFaceDetector.detectFaces(rgba: frame, width: SceneShots.width, height: SceneShots.height)
            XCTAssertEqual(faces.count, want.faces.count, name)
            for (face, wanted) in zip(faces, want.faces) {
                for (value, target) in zip([face.x, face.y, face.width, face.height, Double(face.neighbors), face.clarity], wanted) { XCTAssertEqual(value, target, accuracy: 0.002, name) }
            }
            XCTAssertEqual(AnimeFaceDetector.faceBonus(for: faces), want.bonus, accuracy: 0.2, name)
        }
        XCTAssertTrue(shared.expect.frames.contains { $0.crop != nil } && shared.expect.frames.contains { !$0.faces.isEmpty })
    }

    func testVideoIsSplitIntoScenesLikeTheWindowsVersion() throws {
        let shared = try loadShared(), frames = shared.frames.map(draw)
        for (list, want) in zip(shared.shots, shared.expect.shots) {
            var shots = SceneShots(), index = 0
            for item in list {
                guard let item else { shots.startPart(); index += 20; continue }
                for _ in 0..<item[1] { shots.add(frames[item[0]], at: Double(index) / Double(SceneShots.framesPerSecond)); index += 1 }
            }
            XCTAssertEqual(shots.finish().map { [$0.seconds, $0.held, Double($0.index)] }, want)
        }
    }

    func testBrokenClassifierDataIsRefused() throws {
        let url = try XCTUnwrap(Bundle(for: SceneNet.self).url(forResource: "scene-net", withExtension: "json"))
        var model = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        XCTAssertNotNil(SceneNet(data: try JSONSerialization.data(withJSONObject: model)))
        model["version"] = 2
        XCTAssertNil(SceneNet(data: try JSONSerialization.data(withJSONObject: model)))
        XCTAssertNil(SceneNet(data: Data("{}".utf8)))
    }

    // MARK: 動画からの選び方

    /// steps-dash.mp4：640×360、1秒に5コマ、4秒。0〜2秒は市松、2〜3秒はなだらかな色と箱、3〜4秒は題名に見える絵（scenes.json の10番）。
    private func steps() async throws -> SceneScan.Video {
        let url = try XCTUnwrap(Bundle(for: SceneTests.self).url(forResource: "steps-dash", withExtension: "mp4"))
        let video = await SceneScan.open(url)
        return try XCTUnwrap(video)
    }

    /// 最後の1秒だけに出る題名を選び、その時刻のちょうどそのコマを取り出す（1コマでもずれると、前の場面が写る）。
    func testTitleInTheLastSecondIsChosenAndItsExactFrameIsCut() async throws {
        let video = try await steps(), sources = SceneScan.parts(of: video)
        XCTAssertEqual(video.duration, 4, accuracy: 0.1)
        XCTAssertEqual(sources.count, 1)
        let found = await SceneScan.choose(image: nil, official: false, sources: sources), choice = try XCTUnwrap(found), scene = try XCTUnwrap(choice.scene)
        XCTAssertEqual(choice.found, .title)
        XCTAssertTrue(choice.scanned && choice.flat)
        XCTAssertTrue((2.99...3.81).contains(scene.seconds), "\(scene.seconds)")
        XCTAssertEqual((scene.seconds * 5).rounded(), scene.seconds * 5, accuracy: 0.01, "調べたコマそのものの時刻")
        XCTAssertEqual(try XCTUnwrap(scene.crop).count, 4, "題名へ寄せて切り抜く")

        let shared = try loadShared(), title = try image(draw(shared.frames[10]))
        for (seconds, wanted) in [(2.8, false), (3.0, true), (3.8, true), (3.95, true)] {
            let cut = await SceneScan.frame(in: sources, at: seconds, side: 1920)
            let picture = try XCTUnwrap(cut, "\(seconds)"), same = await SceneScan.isSameScene(picture, title)
            XCTAssertEqual([picture.width, picture.height], [640, 360])
            XCTAssertEqual(same, wanted, "\(seconds)")
        }
        // 配信から取得した一部分（始まりが、動画全体の 103秒）として読むとき
        let part = [SceneScan.Source(video: video, offset: 100)]
        let clip = await SceneScan.choose(image: nil, official: false, sources: part)
        XCTAssertEqual(try XCTUnwrap(clip?.scene).seconds, scene.seconds + 100, accuracy: 0.01)
        let cut = await SceneScan.frame(in: part, at: 103, side: 320), small = try XCTUnwrap(cut), same = await SceneScan.isSameScene(small, title)
        XCTAssertTrue(same)
        XCTAssertEqual(small.width, 320)
    }

    /// 公開されているサムネイルで題名が分かれば、動画の中にもっとよい場面がなければ、そのまま使う。分からなければ、題名の場面を使う。
    func testPublishedCoverIsKeptOnlyWhenItIsClear() async throws {
        let shared = try loadShared(), video = try await steps(), sources = SceneScan.parts(of: video)
        let title = try image(draw(shared.frames[10])), plain = try image(draw(shared.frames[5])), face = try image(draw(shared.frames[11]))
        let clear = await SceneScan.choose(image: title, official: true, sources: sources)
        XCTAssertEqual(clear?.found, .title)
        XCTAssertNil(clear?.scene)
        let unclear = await SceneScan.choose(image: plain, official: true, sources: sources)
        XCTAssertEqual(unclear?.found, .title)
        XCTAssertNotNil(unclear?.scene)
        let person = await SceneScan.choose(image: face, official: false)
        XCTAssertEqual(person?.found, .person)
        XCTAssertEqual(person?.scanned, false)
    }

    /// 保存から決定まで：公開されているサムネイルを採用したこと・切り抜いた場面を、曲ごとの記録に残す。
    func testChoiceIsSavedWithTheSong() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-scene-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = try XCTUnwrap(Bundle(for: SceneTests.self).url(forResource: "steps-dash", withExtension: "mp4"))
        let shared = try loadShared(), store = ArtworkStore(directory: folder.appendingPathComponent("covers", isDirectory: true)), key = "bili:BV1steps:p1"
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("covers"), withIntermediateDirectories: true)

        let plain = UIImage(cgImage: try image(draw(shared.frames[5]))), title = UIImage(cgImage: try image(draw(shared.frames[10])))
        await store.choose(ArtworkStore.ThumbnailRequest(official: plain, file: file, duration: 4, height: 1080), for: key)
        let time = try XCTUnwrap(store.pick(for: key)?.view?.at)
        XCTAssertNotNil(store.pick(for: key)?.view?.crop)
        XCTAssertEqual(store.pick(for: key), ArtworkStore.Pick(found: .title, scanned: true, view: store.pick(for: key)?.view))
        XCTAssertLessThanOrEqual(time, 4000, "どの場面かを、ミリ秒で残す")
        XCTAssertEqual(Double(store.image(for: key)?.size.width ?? 0), 640 * 0.797, accuracy: 12, "題名へ寄せた切り抜き")

        await store.choose(ArtworkStore.ThumbnailRequest(official: title, file: file, duration: 4, height: 1080), for: key)
        XCTAssertEqual(store.pick(for: key), ArtworkStore.Pick(found: .title, scanned: true, published: true, view: .cover))
        XCTAssertEqual(store.image(for: key)?.size.width, 320)
        store.forgetPicks(for: [key])
        XCTAssertEqual(store.pick(for: key), ArtworkStore.Pick(rule: 0, published: true, view: .cover), "公開されているサムネイルだという印は、画像を替えるまで残す")
        XCTAssertFalse(store.isJudged(key, hasVideo: false))
    }
}
