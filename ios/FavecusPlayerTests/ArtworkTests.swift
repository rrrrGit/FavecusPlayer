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
        XCTAssertGreaterThanOrEqual(detected.x, 0.05)
        XCTAssertLessThanOrEqual(detected.x, 0.95)
        XCTAssertGreaterThanOrEqual(detected.y, 0.05)
        XCTAssertLessThanOrEqual(detected.y, 0.95)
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
}
