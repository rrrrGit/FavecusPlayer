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
        XCTAssertEqual(ArtworkStore.candidateSeconds(duration: 200), [40, 70, 100, 130])
        XCTAssertEqual(ArtworkStore.candidateSeconds(duration: 1.5), [0])
        XCTAssertEqual(ArtworkStore.candidateSeconds(duration: 0), [15, 30, 60])
    }

    func testFrameQualityRejectsFlatAndDarkImagesAndScoresRichImages() {
        let dark = makeImage(width: 32, height: 18) { _, _ in (6, 6, 6) }
        let white = makeImage(width: 32, height: 18) { _, _ in (252, 252, 252) }
        let rich = makeImage(width: 32, height: 18) { x, y in
            (UInt8((x * 19) % 256), UInt8((y * 23) % 256), UInt8(((x + y) * 31) % 256))
        }
        XCTAssertTrue(ArtworkStore.isFlat(dark))
        XCTAssertTrue(ArtworkStore.isFlat(white))
        let quality = ArtworkStore.frameQuality(rich)
        XCTAssertFalse(quality.flat)
        XCTAssertGreaterThan(quality.score, 0)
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
