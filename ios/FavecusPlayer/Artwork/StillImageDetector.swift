import AVFoundation
import CoreGraphics
import Foundation
import UIKit

/// 完全な1枚絵（ほぼ静止画）動画の自動判別（PC版 still-image.cjs / mp4-sidx.cjs と同一規則）。
/// 動画全体をダウンロードせず、最低画質（360p等）の DASH ストリームから2段階で部分 Range 取得して比較する。
enum StillImageDetector {
    struct Comparison: Equatable, Sendable {
        var same: Bool
        var mad: Double
        var changedRatio: Double
        var maxBlockMad: Double
    }

    static let probeWidth = 160
    static let probeHeight = 90
    static let maxMad = 2.5
    static let maxChangedRatio = 0.015
    static let pixelDiffThreshold = 16
    static let maxBlockMadThreshold = 10.0
    static let gridCols = 8
    static let gridRows = 6

    /// 2段階サンプリング時点（PC版 mp4-sidx.cjs の StillImageProbeStages と同一規則）。
    nonisolated static func probeStages(duration: Double) -> (stage1: [Double], stage2: [Double]) {
        guard duration.isFinite, duration >= 4 else { return ([], []) }
        let minSecond = min(2.0, max(1.0, floor(duration * 0.05)))
        let maxSecond = max(minSecond, floor(duration) - 2.0)
        var seen: Set<Double> = []
        func pick(_ ratios: [Double]) -> [Double] {
            var out: [Double] = []
            for ratio in ratios {
                let sec = max(minSecond, min(maxSecond, floor(duration * ratio)))
                if seen.insert(sec).inserted { out.append(sec) }
            }
            return out
        }
        return (pick([0.25, 0.70]), pick([0.10, 0.50, 0.90]))
    }

    /// 縮小 RGBA ビットマップ同士の差分を比較し、完全な1枚絵（圧縮ノイズのみ）か判定する（PC版 CompareFrameBitmaps と同一閾値）。
    nonisolated static func compareFrames(rgbaA: [UInt8], rgbaB: [UInt8], width: Int, height: Int, channels: Int = 4) -> Comparison {
        let count = width * height
        guard width >= gridCols, height >= gridRows, channels >= 3,
              rgbaA.count >= count * channels, rgbaB.count >= count * channels else {
            return Comparison(same: false, mad: 255, changedRatio: 1, maxBlockMad: 255)
        }
        var blockSum = [Double](repeating: 0, count: gridCols * gridRows)
        var blockCnt = [Int](repeating: 0, count: gridCols * gridRows)
        var totalDiff = 0.0
        var changed = 0
        for y in 0..<height {
            let by = min(gridRows - 1, (y * gridRows) / height)
            let rowOff = y * width
            for x in 0..<width {
                let bx = min(gridCols - 1, (x * gridCols) / width)
                let o = (rowOff + x) * channels
                let d0 = abs(Int(rgbaA[o]) - Int(rgbaB[o]))
                let d1 = abs(Int(rgbaA[o + 1]) - Int(rgbaB[o + 1]))
                let d2 = abs(Int(rgbaA[o + 2]) - Int(rgbaB[o + 2]))
                let d = max(d0, max(d1, d2))
                totalDiff += Double(d)
                if d >= pixelDiffThreshold { changed += 1 }
                let bi = by * gridCols + bx
                blockSum[bi] += Double(d)
                blockCnt[bi] += 1
            }
        }
        let mad = totalDiff / Double(count)
        let changedRatio = Double(changed) / Double(count)
        var maxBlockMad = 0.0
        for i in 0..<blockSum.count where blockCnt[i] > 0 {
            let bm = blockSum[i] / Double(blockCnt[i])
            if bm > maxBlockMad { maxBlockMad = bm }
        }
        let same = mad <= maxMad && changedRatio <= maxChangedRatio && maxBlockMad <= maxBlockMadThreshold
        return Comparison(same: same, mad: mad, changedRatio: changedRatio, maxBlockMad: maxBlockMad)
    }

    nonisolated static func renderProbeRGBA(_ cgImage: CGImage) -> [UInt8]? {
        var rgba = [UInt8](repeating: 0, count: probeWidth * probeHeight * 4)
        let ok = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(
                data: buffer.baseAddress,
                width: probeWidth,
                height: probeHeight,
                bitsPerComponent: 8,
                bytesPerRow: probeWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: probeWidth, height: probeHeight))
            return true
        }
        return ok ? rgba : nil
    }

    /// 戻り値：true = 完全な1枚絵（ほぼ静止画）、false = 動きあり、nil = 判定不能（安全側で動画保存）。
    /// HTTP 401/412/429 は stopBatch 付きの BilibiliError を throw して即時停止させる。
    nonisolated static func detect(
        stream: ThumbnailVideoStream,
        duration: Double,
        referer: String?,
        configuration: URLSessionConfiguration = .ephemeral
    ) async throws -> Bool? {
        let stages = probeStages(duration: duration)
        guard !stages.stage1.isEmpty, !stream.urls.isEmpty else { return nil }
        guard stream.initStart >= 0, stream.initEnd >= stream.initStart,
              stream.indexStart >= 0, stream.indexEnd >= stream.indexStart else { return nil }

        let copy = configuration.copy() as? URLSessionConfiguration ?? .ephemeral
        copy.httpCookieStorage = nil
        copy.httpShouldSetCookies = false
        copy.urlCache = nil
        copy.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: copy, delegate: RedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let minStart = min(stream.initStart, stream.indexStart)
        let maxEnd = max(stream.initEnd, stream.indexEnd)
        let initData: Data
        let indexData: Data
        if maxEnd - minStart < DashFrameFetcher.maxHeaderBytes {
            guard let merged = try await fetchRange(session: session, urls: stream.urls, start: minStart, end: maxEnd, referer: referer, maxBytes: DashFrameFetcher.maxHeaderBytes) else { return nil }
            let iStart = stream.initStart - minStart, iEnd = stream.initEnd - minStart + 1
            let xStart = stream.indexStart - minStart, xEnd = stream.indexEnd - minStart + 1
            guard iStart >= 0, iEnd <= merged.count, xStart >= 0, xEnd <= merged.count else { return nil }
            initData = merged.subdata(in: iStart..<iEnd)
            indexData = merged.subdata(in: xStart..<xEnd)
        } else {
            guard let iData = try await fetchRange(session: session, urls: stream.urls, start: stream.initStart, end: stream.initEnd, referer: referer, maxBytes: DashFrameFetcher.maxHeaderBytes),
                  let xData = try await fetchRange(session: session, urls: stream.urls, start: stream.indexStart, end: stream.indexEnd, referer: referer, maxBytes: DashFrameFetcher.maxHeaderBytes) else { return nil }
            initData = iData
            indexData = xData
        }
        guard !initData.isEmpty, let sidx = DashFrameFetcher.parseSidx(indexData, indexEnd: stream.indexEnd) else { return nil }

        var seenSegments: Set<Int> = []
        var reference: [UInt8]?
        var sampledPoints = 0

        func inspect(_ list: [Double]) async throws -> Bool? {
            for sec in list {
                try Task.checkCancellation()
                guard let seg = DashFrameFetcher.pickSegment(in: sidx, at: sec),
                      seg.startByte >= 0, seg.endByte >= seg.startByte, seg.endByte - seg.startByte < DashFrameFetcher.maxSegmentBytes else { return nil }
                if !seenSegments.insert(seg.startByte).inserted { continue }
                guard let segData = try await fetchRange(session: session, urls: stream.urls, start: seg.startByte, end: seg.endByte, referer: referer, maxBytes: DashFrameFetcher.maxSegmentBytes) else { return nil }
                let frames = await decodeSegmentFrames(initData: initData, segmentData: segData, segmentStart: seg.startTime, segmentEnd: seg.endTime)
                guard !frames.isEmpty else { return nil }
                sampledPoints += 1
                for frame in frames {
                    if let ref = reference {
                        if !compareFrames(rgbaA: ref, rgbaB: frame, width: probeWidth, height: probeHeight).same {
                            return false
                        }
                    } else {
                        reference = frame
                    }
                }
            }
            return true
        }

        let s1 = try await inspect(stages.stage1)
        if s1 == false { return false }
        if s1 == nil { return nil }

        let s2 = try await inspect(stages.stage2)
        if s2 == false { return false }
        if s2 == nil { return nil }

        return sampledPoints >= 3 ? true : nil
    }

    nonisolated private static func decodeSegmentFrames(initData: Data, segmentData: Data, segmentStart: Double, segmentEnd: Double) async -> [[UInt8]] {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-still-\(UUID().uuidString.lowercased()).mp4")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tmp)
            defer { try? handle.close() }
            try handle.write(contentsOf: initData)
            try handle.write(contentsOf: segmentData)
        } catch { return [] }

        let asset = AVURLAsset(url: tmp)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: probeWidth, height: probeHeight)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 0.4, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.4, preferredTimescale: 600)

        var frames: [[UInt8]] = []
        let headCandidates = [CMTime(seconds: max(0, segmentStart), preferredTimescale: 600), .zero]
        for time in headCandidates {
            if let result = try? await generator.image(at: time), let rgba = renderProbeRGBA(result.image) {
                frames.append(rgba)
                break
            }
        }
        // セグメント長が2秒以上なら追加通信ゼロで同一セグメント末尾側も確認し、細かい波形や字幕切替を検出する。
        let segDuration = max(0, segmentEnd - segmentStart)
        if !frames.isEmpty, segDuration >= 2.0 {
            let tailTime = CMTime(seconds: max(0, segmentEnd - 0.35), preferredTimescale: 600)
            if let result = try? await generator.image(at: tailTime), let rgba = renderProbeRGBA(result.image) {
                frames.append(rgba)
            }
        }
        return frames
    }

    nonisolated private static func fetchRange(
        session: URLSession,
        urls: [String],
        start: Int,
        end: Int,
        referer: String?,
        maxBytes: Int
    ) async throws -> Data? {
        guard start >= 0, end >= start, end - start < maxBytes else { return nil }
        for raw in urls.prefix(2) {
            try Task.checkCancellation()
            guard let url = URL(string: raw), DashFrameFetcher.isAllowedMediaURL(url) else { continue }
            var request = URLRequest(url: url)
            request.httpShouldHandleCookies = false
            request.setValue(referer ?? "https://www.bilibili.com/", forHTTPHeaderField: "Referer")
            request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            request.setValue(MediaHeaders.userAgent, forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { continue }
                if [401, 412, 429].contains(http.statusCode) {
                    throw BilibiliError.failed("配信先から制限の応答がありました（HTTP \(http.statusCode)）。", stopBatch: true, httpStatus: http.statusCode, retryable: false)
                }
                guard http.statusCode == 206 || http.statusCode == 200 else { continue }
                if http.statusCode == 200 {
                    guard data.count > start else { continue }
                    let sliceEnd = end < Int.max ? min(data.count, end + 1) : data.count
                    let slice = data.subdata(in: start..<sliceEnd)
                    if !slice.isEmpty && slice.count <= maxBytes { return slice }
                    continue
                }
                if !data.isEmpty && data.count <= maxBytes { return data }
            } catch let error as BilibiliError {
                throw error
            } catch {
                if Task.isCancelled { throw error }
                continue
            }
        }
        return nil
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            if let url = request.url, DashFrameFetcher.isAllowedMediaURL(url) {
                var clean = request
                clean.httpShouldHandleCookies = false
                completionHandler(clean)
            } else {
                completionHandler(nil)
            }
        }
    }
}

/// 1枚絵（ほぼ静止画）判定結果の端末内キャッシュ（同期しない・原子的保存＋.bak対応）。
@MainActor
final class StillImageCache {
    private struct Entry: Codable {
        var still: Bool
        var at: Int64
    }

    private struct Document: Codable {
        var version: Int
        var items: [String: Entry]
    }

    private let fileURL: URL
    private var items: [String: Entry] = [:]
    private static let maxItems = 20000

    init(directory: URL = AtomicJsonFile.defaultDirectory()) {
        fileURL = directory.appendingPathComponent("still-image-cache.json")
        load()
    }

    func value(for key: String) -> Bool? {
        items[key]?.still
    }

    func set(_ still: Bool, for key: String) {
        guard !key.isEmpty else { return }
        items[key] = Entry(still: still, at: Int64(Date().timeIntervalSince1970 * 1000))
        if items.count > Self.maxItems {
            let sorted = items.sorted { $0.value.at > $1.value.at }.prefix(Self.maxItems)
            items = Dictionary(uniqueKeysWithValues: sorted.map { ($0.key, $0.value) })
        }
        try? AtomicJsonFile.write(Document(version: 1, items: items), to: fileURL)
    }

    private func load() {
        let fm = FileManager.default
        guard fm.fileExists(atPath: fileURL.path) else { return }
        do {
            let doc = try AtomicJsonFile.read(Document.self, from: fileURL)
            guard doc.version == 1 else { throw CocoaError(.fileReadCorruptFile) }
            items = doc.items
        } catch {
            let broken = fileURL.deletingLastPathComponent().appendingPathComponent("still-image-cache.json.broken-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
            try? fm.moveItem(at: fileURL, to: broken)
            items = [:]
        }
    }
}
