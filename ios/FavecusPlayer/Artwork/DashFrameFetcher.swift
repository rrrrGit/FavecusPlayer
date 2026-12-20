import AVFoundation
import Foundation
import UIKit

/// Bilibili DASH 動画の高画質サムネイル取得用ストリーム情報（共通JS BiliResolve から受け取る）。
/// 署名つき URL を含むため、ダウンロードの作業情報（非バックアップ）以外へは保存しない。
struct ThumbnailVideoStream: Codable, Equatable, Sendable {
    var urls: [String]
    var height: Int
    var initStart: Int
    var initEnd: Int
    var indexStart: Int
    var indexEnd: Int
}

/// ISO BMFF (fMP4) の sidx ボックス解析と HTTP Range による 1080p 1コマ切り出し（動画全体は取得しない）。
enum DashFrameFetcher {
    struct SidxSegment: Equatable, Sendable {
        var startTime: Double
        var endTime: Double
        var startByte: Int
        var endByte: Int
    }

    struct SidxIndex: Equatable, Sendable {
        var timescale: UInt32
        var segments: [SidxSegment]
    }

    static let maxHeaderBytes = 256 * 1024
    static let maxSegmentBytes = 8 * 1024 * 1024
    private static let maxReferences = 4096

    /// 動画配信先として許可するホスト（共通JS MediaURL と同一規則・Cookie 非送信）。
    nonisolated static func isAllowedMediaURL(_ url: URL) -> Bool {
        guard url.scheme == "https", url.user == nil, url.password == nil, url.port == nil,
              let host = url.host?.lowercased() else { return false }
        return ["bilivideo.com", "bilivideo.cn", "bilivideo.net", "hdslb.com", "akamaized.net"]
            .contains { host == $0 || host.hasSuffix("." + $0) }
    }

    /// sidx ボックスを解析して各セグメントの時刻・バイト範囲を返す（PC版 mp4-sidx.cjs と同一規則）。
    nonisolated static func parseSidx(_ data: Data, indexEnd: Int) -> SidxIndex? {
        guard indexEnd >= 0, data.count >= 32 else { return nil }
        let bytes = [UInt8](data)

        func readU32(_ offset: Int) -> UInt32 {
            (UInt32(bytes[offset]) << 24)
                | (UInt32(bytes[offset + 1]) << 16)
                | (UInt32(bytes[offset + 2]) << 8)
                | UInt32(bytes[offset + 3])
        }

        func readU64(_ offset: Int) -> UInt64 {
            (UInt64(readU32(offset)) << 32) | UInt64(readU32(offset + 4))
        }

        var pos = 0
        var boxEnd = 0
        while pos + 8 <= bytes.count {
            var size = UInt64(readU32(pos))
            var header = 8
            if size == 1 {
                guard pos + 16 <= bytes.count else { return nil }
                size = readU64(pos + 8)
                header = 16
            } else if size == 0 {
                size = UInt64(bytes.count - pos)
            }
            guard size >= UInt64(header), size <= UInt64(bytes.count - pos) else { return nil }
            let isSidx = bytes[pos + 4] == 0x73 && bytes[pos + 5] == 0x69 && bytes[pos + 6] == 0x64 && bytes[pos + 7] == 0x78
            if isSidx {
                boxEnd = pos + Int(size)
                pos += header
                break
            }
            pos += Int(size)
        }
        guard boxEnd > 0, pos + 16 <= boxEnd else { return nil }

        let version = bytes[pos]
        guard version == 0 || version == 1 else { return nil }
        let timescale = readU32(pos + 8)
        guard timescale > 0 else { return nil }

        var cursor = pos + 12
        let earliest: UInt64
        let firstOffset: UInt64
        if version == 0 {
            guard cursor + 12 <= boxEnd else { return nil }
            earliest = UInt64(readU32(cursor))
            firstOffset = UInt64(readU32(cursor + 4))
            cursor += 8
        } else {
            guard cursor + 20 <= boxEnd else { return nil }
            earliest = readU64(cursor)
            firstOffset = readU64(cursor + 8)
            cursor += 16
        }
        guard firstOffset <= UInt64(Int.max / 2), indexEnd <= Int.max - 1 - Int(firstOffset) else { return nil }

        let refCount = Int((UInt16(bytes[cursor + 2]) << 8) | UInt16(bytes[cursor + 3]))
        cursor += 4
        guard refCount > 0, refCount <= maxReferences, cursor + refCount * 12 <= boxEnd else { return nil }

        var segments: [SidxSegment] = []
        segments.reserveCapacity(refCount)
        var byteOffset = indexEnd + 1 + Int(firstOffset)
        var timeTicks = earliest
        for _ in 0..<refCount {
            let w0 = readU32(cursor)
            let refType = (w0 >> 31) & 1
            let refSize = Int(w0 & 0x7fff_ffff)
            let duration = UInt64(readU32(cursor + 4))
            cursor += 12
            guard refSize > 0, byteOffset <= Int.max - refSize, timeTicks <= UInt64.max - duration else { return nil }
            let startByte = byteOffset
            let endByte = byteOffset + refSize - 1
            let startTime = Double(timeTicks) / Double(timescale)
            let endTime = Double(timeTicks + duration) / Double(timescale)
            if refType == 0 {
                segments.append(SidxSegment(startTime: startTime, endTime: endTime, startByte: startByte, endByte: endByte))
            }
            byteOffset = endByte + 1
            timeTicks += duration
        }
        return segments.isEmpty ? nil : SidxIndex(timescale: timescale, segments: segments)
    }

    /// 目標秒数を含むセグメントを選ぶ（範囲外は先頭／末尾にクランプ）。
    nonisolated static func pickSegment(in index: SidxIndex, at targetSeconds: Double) -> SidxSegment? {
        guard let last = index.segments.last else { return nil }
        let target = targetSeconds.isFinite && targetSeconds > 0 ? targetSeconds : 0
        for seg in index.segments where target < seg.endTime {
            return seg
        }
        return last
    }

    /// 音声のみ保存で表紙が未取得・不良のときに試す代表 3 時点（PC版 mp4-sidx.cjs と同一規則）。
    nonisolated static func representativeSeconds(duration: Double) -> [Double] {
        guard duration.isFinite, duration > 0 else { return [25, 60, 100] }
        if duration < 2 { return [0] }
        let maxSecond = max(1, floor(duration) - 1)
        var seen: Set<Double> = []
        var out: [Double] = []
        for ratio in [0.28, 0.54, 0.75] {
            let sec = max(1, min(maxSecond, floor(duration * ratio)))
            if seen.insert(sec).inserted { out.append(sec) }
        }
        return out
    }

    /// 複数時点の高画質フレームを 1080p DASH ストリームから Range 取得する（init + sidx は 1 回だけ取得）。
    nonisolated static func fetchFrames(
        stream: ThumbnailVideoStream,
        referer: String?,
        secondsList: [Double],
        maxSide: CGFloat = 1920,
        configuration: URLSessionConfiguration = .ephemeral
    ) async -> [(seconds: Double, image: UIImage)] {
        guard !secondsList.isEmpty, !stream.urls.isEmpty else { return [] }
        guard stream.initStart >= 0, stream.initEnd >= stream.initStart,
              stream.indexStart >= 0, stream.indexEnd >= stream.indexStart else { return [] }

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
        if maxEnd - minStart + 1 <= maxHeaderBytes {
            guard let merged = await fetchRange(session: session, urls: stream.urls, start: minStart, end: maxEnd, referer: referer, maxBytes: maxHeaderBytes) else { return [] }
            let iStart = stream.initStart - minStart, iEnd = stream.initEnd - minStart + 1
            let xStart = stream.indexStart - minStart, xEnd = stream.indexEnd - minStart + 1
            guard iStart >= 0, iEnd <= merged.count, xStart >= 0, xEnd <= merged.count else { return [] }
            initData = merged.subdata(in: iStart..<iEnd)
            indexData = merged.subdata(in: xStart..<xEnd)
        } else {
            guard let iData = await fetchRange(session: session, urls: stream.urls, start: stream.initStart, end: stream.initEnd, referer: referer, maxBytes: maxHeaderBytes),
                  let xData = await fetchRange(session: session, urls: stream.urls, start: stream.indexStart, end: stream.indexEnd, referer: referer, maxBytes: maxHeaderBytes) else { return [] }
            initData = iData
            indexData = xData
        }
        guard !initData.isEmpty, let sidx = parseSidx(indexData, indexEnd: stream.indexEnd) else { return [] }

        var results: [(seconds: Double, image: UIImage)] = []
        var fetchedSegments: Set<Int> = []
        for seconds in secondsList {
            if Task.isCancelled { break }
            guard let seg = pickSegment(in: sidx, at: seconds),
                  seg.endByte - seg.startByte + 1 <= maxSegmentBytes else { continue }
            if !fetchedSegments.insert(seg.startByte).inserted { continue }
            guard let segData = await fetchRange(session: session, urls: stream.urls, start: seg.startByte, end: seg.endByte, referer: referer, maxBytes: maxSegmentBytes) else { continue }
            if let image = await decodeFrame(initData: initData, segmentData: segData, targetSeconds: seconds, segmentStart: seg.startTime, maxSide: maxSide) {
                results.append((seconds, image))
            }
        }
        return results
    }

    nonisolated static func fetchFrame(
        stream: ThumbnailVideoStream,
        referer: String?,
        seconds: Double,
        maxSide: CGFloat = 1920,
        configuration: URLSessionConfiguration = .ephemeral
    ) async -> UIImage? {
        await fetchFrames(stream: stream, referer: referer, secondsList: [seconds], maxSide: maxSide, configuration: configuration).first?.image
    }

    nonisolated static func decodeFrame(initData: Data, segmentData: Data, targetSeconds: Double, segmentStart: Double, maxSide: CGFloat = 1920) async -> UIImage? {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-dash-thumb-\(UUID().uuidString.lowercased()).mp4")
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            FileManager.default.createFile(atPath: tmp.path, contents: nil)
            let handle = try FileHandle(forWritingTo: tmp)
            defer { try? handle.close() }
            try handle.write(contentsOf: initData)
            try handle.write(contentsOf: segmentData)
        } catch { return nil }

        let asset = AVURLAsset(url: tmp)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxSide, height: maxSide)
        generator.requestedTimeToleranceBefore = CMTime(seconds: 8, preferredTimescale: 600)
        generator.requestedTimeToleranceAfter = CMTime(seconds: 8, preferredTimescale: 600)

        let candidates: [CMTime] = [
            CMTime(seconds: max(0, targetSeconds), preferredTimescale: 600),
            CMTime(seconds: max(0, segmentStart), preferredTimescale: 600),
            .zero
        ]
        for time in candidates {
            if let result = try? await generator.image(at: time) {
                return UIImage(cgImage: result.image)
            }
        }
        return nil
    }

    nonisolated private static func fetchRange(
        session: URLSession,
        urls: [String],
        start: Int,
        end: Int,
        referer: String?,
        maxBytes: Int
    ) async -> Data? {
        let wanted = end - start + 1
        guard start >= 0, end >= start, wanted <= maxBytes else { return nil }
        var seen: Set<String> = []
        var unique: [String] = []
        for raw in urls where seen.insert(raw).inserted {
            unique.append(raw)
            if unique.count == 2 { break }
        }
        for raw in unique {
            guard let url = URL(string: raw), isAllowedMediaURL(url) else { continue }
            var request = URLRequest(url: url)
            request.httpShouldHandleCookies = false
            request.setValue(referer ?? "https://www.bilibili.com/", forHTTPHeaderField: "Referer")
            request.setValue("https://www.bilibili.com", forHTTPHeaderField: "Origin")
            request.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
            do {
                // ファイル経由で受け取り、サイズ上限を検査してからメモリへ読み込む（200 全量返却時の OOM を防ぐ・P1-24）。
                let (fileURL, response) = try await session.download(for: request)
                defer { try? FileManager.default.removeItem(at: fileURL) }
                guard let http = response as? HTTPURLResponse else { continue }
                if [401, 412, 429].contains(http.statusCode) { return nil }
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.int64Value ?? -1
                guard fileSize > 0, fileSize <= Int64(maxBytes) else { continue }
                if http.statusCode == 206 {
                    guard let data = try? Data(contentsOf: fileURL), !data.isEmpty, data.count <= maxBytes else { continue }
                    return data
                }
                if http.statusCode == 200 {
                    guard fileSize > Int64(start), let data = try? Data(contentsOf: fileURL), data.count > start, data.count <= maxBytes else { continue }
                    let sliceEnd = min(data.count, end + 1)
                    return data.subdata(in: start..<sliceEnd)
                }
            } catch {
                continue
            }
        }
        return nil
    }

    private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(
            _ session: URLSession,
            task: URLSessionTask,
            willPerformHTTPRedirection response: HTTPURLResponse,
            newRequest request: URLRequest,
            completionHandler: @escaping (URLRequest?) -> Void
        ) {
            if let url = request.url, DashFrameFetcher.isAllowedMediaURL(url) {
                var next = request
                next.httpShouldHandleCookies = false
                completionHandler(next)
            } else {
                completionHandler(nil)
            }
        }
    }
}
