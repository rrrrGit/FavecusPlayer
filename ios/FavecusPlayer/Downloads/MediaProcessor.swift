import AVFoundation
import Foundation

/// AVAssetExportSession の開始前キャンセルと実行中キャンセルの競合を防ぐスレッドセーフなゲート。
final class ExportCancelGate: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var started = false

    func beginIfActive() -> Bool {
        lock.withLock {
            if cancelled || Task.isCancelled { return false }
            started = true
            return true
        }
    }

    func markCancelledAndShouldAbort() -> Bool {
        lock.withLock {
            cancelled = true
            return started
        }
    }
}

/// 取得したファイルの仕上げと検証。検証に通ったものだけを「完了」にする（ファイルがあるだけでは完了にしない）。
enum MediaProcessor {
    static func comparableAudio(video: URL, audio: URL) async -> Bool {
        do {
            guard let embedded = try await AVURLAsset(url: video).loadTracks(withMediaType: .audio).first,
                  let separate = try await AVURLAsset(url: audio).loadTracks(withMediaType: .audio).first else { return false }
            let a = try await embedded.load(.estimatedDataRate)
            let b = try await separate.load(.estimatedDataRate)
            return b > 0 && a >= b * 0.98
        } catch { return false }
    }

    /// 動画ファイルに破損のない映像・音声トラックが存在し、音声サンプルを実際に読み出せることを検証する。
    static func verifyVideoAudioIntact(video: URL) async -> Bool {
        do {
            let asset = AVURLAsset(url: video)
            guard try await asset.load(.isPlayable) else { return false }
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard !videoTracks.isEmpty, let audioTrack = audioTracks.first else { return false }
            let rate = (try? await audioTrack.load(.estimatedDataRate)) ?? 0
            guard rate > 0 else { return false }
            let reader = try AVAssetReader(asset: asset)
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: nil)
            output.alwaysCopiesSampleData = false
            guard reader.canAdd(output) else { return false }
            reader.add(output)
            guard reader.startReading() else { return false }
            defer { reader.cancelReading() }
            guard let sample = output.copyNextSampleBuffer() else { return false }
            return CMSampleBufferIsValid(sample) && CMSampleBufferGetNumSamples(sample) > 0
        } catch {
            return false
        }
    }
    /// 音声：配信の音声ファイルを .m4a として置き、読み込めること・音声トラックがあること・長さがAPIの値に近いことを確認する。戻り値：長さ（秒）。
    static func finalizeAudio(input: URL, output: URL, expectedDuration: Double) async throws -> Double {
        let manager = FileManager.default
        if manager.fileExists(atPath: output.path) { try manager.removeItem(at: output) }
        try manager.copyItem(at: input, to: output)
        do {
            return try await validate(file: output, needsVideo: false, expectedDuration: expectedDuration)
        } catch {
            try? manager.removeItem(at: output)
            throw error
        }
    }

    /// BilibiliのHEVC DASHストリーム（stsd内のhev1）はAVFoundationがそのまま拒否するため、
    /// 有効なhvcC（SPS/PPS/VPS設定）を持つhev1サンプルエントリのみ4バイトFourCCをhvc1へ正規化する（再エンコードなし）。
    @discardableResult
    static func normalizeHevcBoxTagIfNeeded(at url: URL) -> Bool {
        let maxMoovBytes: UInt64 = 16 * 1024 * 1024
        guard let handle = try? FileHandle(forUpdating: url) else { return false }
        defer { try? handle.close() }
        guard let fileSize = try? handle.seekToEnd(), fileSize >= 16 else { return false }

        func readU32BE(_ data: Data, at offset: Int) -> UInt32 {
            (UInt32(data[offset]) << 24) | (UInt32(data[offset + 1]) << 16) | (UInt32(data[offset + 2]) << 8) | UInt32(data[offset + 3])
        }
        func readU64BE(_ data: Data, at offset: Int) -> UInt64 {
            (UInt64(readU32BE(data, at: offset)) << 32) | UInt64(readU32BE(data, at: offset + 4))
        }
        func fourCC(_ data: Data, at offset: Int) -> String? {
            guard offset + 4 <= data.count else { return nil }
            return String(bytes: data[offset..<(offset + 4)], encoding: .isoLatin1)
        }

        // VisualSampleEntry内の子ボックスに有効なhvcC（numOfArrays > 0）が存在するか検証する。
        func hasValidHvcC(in data: Data, from start: Int, to end: Int) -> Bool {
            var pos = start
            var count = 0
            while pos + 8 <= end, count < 64 {
                count += 1
                let rawSize = readU32BE(data, at: pos)
                let type = fourCC(data, at: pos + 4)
                var header = 8
                let size: Int
                if rawSize == 0 {
                    size = end - pos
                } else if rawSize == 1 {
                    guard pos + 16 <= end else { break }
                    let wide = readU64BE(data, at: pos + 8)
                    guard wide >= 16, wide <= UInt64(end - pos) else { break }
                    size = Int(wide)
                    header = 16
                } else {
                    size = Int(rawSize)
                }
                guard size >= header, pos + size <= end else { break }
                if type == "hvcC" {
                    let payloadStart = pos + header
                    let payloadLen = size - header
                    // HEVCDecoderConfigurationRecord は固定23バイト＋配列群。22バイト目が numOfArrays。
                    if payloadLen >= 23, data[payloadStart + 22] > 0 {
                        return true
                    }
                }
                pos += size
            }
            return false
        }

        func collectHev1TypeOffsets(in data: Data, from start: Int, to end: Int, depth: Int, out: inout [Int]) {
            guard depth < 8 else { return }
            var pos = start
            var count = 0
            while pos + 8 <= end, count < 512 {
                count += 1
                let rawSize = readU32BE(data, at: pos)
                guard let type = fourCC(data, at: pos + 4) else { break }
                var header = 8
                let size: Int
                if rawSize == 0 {
                    size = end - pos
                } else if rawSize == 1 {
                    guard pos + 16 <= end else { break }
                    let wide = readU64BE(data, at: pos + 8)
                    guard wide >= 16, wide <= UInt64(end - pos) else { break }
                    size = Int(wide)
                    header = 16
                } else {
                    size = Int(rawSize)
                }
                guard size >= header, pos + size <= end else { break }
                let payloadStart = pos + header
                let boxEnd = pos + size

                if ["trak", "mdia", "minf", "stbl"].contains(type) {
                    collectHev1TypeOffsets(in: data, from: payloadStart, to: boxEnd, depth: depth + 1, out: &out)
                } else if type == "stsd", payloadStart + 8 <= boxEnd {
                    let entryCount = Int(min(readU32BE(data, at: payloadStart + 4), 32))
                    var entryPos = payloadStart + 8
                    for _ in 0..<entryCount {
                        guard entryPos + 8 <= boxEnd else { break }
                        let eSize = Int(readU32BE(data, at: entryPos))
                        guard eSize >= 8, entryPos + eSize <= boxEnd else { break }
                        if fourCC(data, at: entryPos + 4) == "hev1", eSize >= 86 {
                            // VisualSampleEntry の固定ヘッダ86バイト（8B box header + 78B fields）直後から子ボックスを探す
                            if hasValidHvcC(in: data, from: entryPos + 86, to: entryPos + eSize) {
                                out.append(entryPos + 4)
                            }
                        }
                        entryPos += eSize
                    }
                }
                pos = boxEnd
            }
        }

        var topOffset: UInt64 = 0
        var topCount = 0
        var patched = false
        while topOffset + 8 <= fileSize, topCount < 256 {
            topCount += 1
            do {
                try handle.seek(toOffset: topOffset)
                guard let headerData = try handle.read(upToCount: 8), headerData.count == 8 else { break }
                let rawSize = readU32BE(headerData, at: 0)
                let type = fourCC(headerData, at: 4)
                var headerSize: UInt64 = 8
                let boxSize: UInt64
                if rawSize == 0 {
                    boxSize = fileSize - topOffset
                } else if rawSize == 1 {
                    guard topOffset + 16 <= fileSize, let ext = try handle.read(upToCount: 8), ext.count == 8 else { break }
                    boxSize = readU64BE(ext, at: 0)
                    headerSize = 16
                } else {
                    boxSize = UInt64(rawSize)
                }
                guard boxSize >= headerSize, boxSize <= fileSize - topOffset else { break } // 加算はあふれて落ちるため、残りの長さと比べる
                if type == "moov", boxSize <= maxMoovBytes {
                    let payloadOffset = topOffset + headerSize
                    let payloadSize = Int(boxSize - headerSize)
                    try handle.seek(toOffset: payloadOffset)
                    guard let moovPayload = try handle.read(upToCount: payloadSize), moovPayload.count == payloadSize else { break }
                    var offsets: [Int] = []
                    collectHev1TypeOffsets(in: moovPayload, from: 0, to: moovPayload.count, depth: 0, out: &offsets)
                    let hvc1 = Data([0x68, 0x76, 0x63, 0x31]) // "hvc1"
                    for rel in offsets {
                        try handle.seek(toOffset: payloadOffset + UInt64(rel))
                        try handle.write(contentsOf: hvc1)
                        patched = true
                    }
                    break
                }
                topOffset += boxSize
            } catch {
                return false
            }
        }
        return patched
    }

    /// 動画：映像と音声を、再エンコードせずに（passthrough）1つのmp4へ結合し、検証する。失敗したら出力を残さない（呼び出し側は、音声だけの保存を残せる）。
    static func mergeVideo(video: URL, audio: URL, output: URL, expectedDuration: Double) async throws -> Double {
        let manager = FileManager.default
        if manager.fileExists(atPath: output.path) { try manager.removeItem(at: output) }
        _ = normalizeHevcBoxTagIfNeeded(at: video)
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: video), audioAsset = AVURLAsset(url: audio)
        guard let sourceVideo = try await videoAsset.loadTracks(withMediaType: .video).first, let sourceAudio = try await audioAsset.loadTracks(withMediaType: .audio).first else {
            throw DownloadError.message("映像・音声のトラックを読み取れません。")
        }
        let videoDuration = try await videoAsset.load(.duration), audioDuration = try await audioAsset.load(.duration)
        let length = CMTimeMinimum(videoDuration, audioDuration)
        guard let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw DownloadError.message("結合の準備ができません。")
        }
        try videoTrack.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: sourceVideo, at: .zero)
        try audioTrack.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: sourceAudio, at: .zero)
        guard let exportSession = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else { throw DownloadError.message("結合できません。") }
        nonisolated(unsafe) let session = exportSession
        session.outputURL = output
        session.outputFileType = .mp4
        let gate = ExportCancelGate()
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                guard gate.beginIfActive() else {
                    continuation.resume()
                    return
                }
                session.exportAsynchronously { continuation.resume() }
            }
        } onCancel: {
            if gate.markCancelledAndShouldAbort() { session.cancelExport() }
        }
        if Task.isCancelled {
            try? manager.removeItem(at: output)
            throw CancellationError()
        }
        guard session.status == .completed else {
            try? manager.removeItem(at: output)
            throw DownloadError.message("結合に失敗しました：\(session.error.map { ErrorText.safe($0) } ?? "不明なエラー")")
        }
        do {
            // 長さが合わないときの原因を切り分けられるよう、結合前の映像・音声それぞれの長さも、エラーの文へ添える
            return try await validate(file: output, needsVideo: true, expectedDuration: expectedDuration, detail: String(format: "・結合前の映像 %.1f秒・音声 %.1f秒", videoDuration.seconds, audioDuration.seconds))
        } catch {
            try? manager.removeItem(at: output)
            throw error
        }
    }

    /// 保存したファイルの映像の形式（hevc・h264）。それ以外・読み取れないときはnil。
    static func videoCodec(of file: URL) async -> String? {
        let asset = AVURLAsset(url: file)
        defer { withExtendedLifetime(asset) {} } // トラックは元のアセットを保持しないため、読み取りが終わるまで残す
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let format = try? await track.load(.formatDescriptions).first else { return nil }
        switch CMFormatDescriptionGetMediaSubType(format) {
        case kCMVideoCodecType_HEVC: return "hevc"
        case kCMVideoCodecType_H264: return "h264"
        default: return nil
        }
    }

    /// 読み込める・再生できる・必要なトラックがある・長さがAPIの値に近い（短すぎるものは、途中で切れた可能性がある）。
    static func validate(file: URL, needsVideo: Bool, expectedDuration: Double, detail: String = "") async throws -> Double {
        let asset = AVURLAsset(url: file)
        let playable = try await asset.load(.isPlayable)
        let duration = try await asset.load(.duration).seconds
        let audio = try await asset.loadTracks(withMediaType: .audio)
        let video = try await asset.loadTracks(withMediaType: .video)
        guard playable, duration.isFinite, duration > 0, !audio.isEmpty, !needsVideo || !video.isEmpty else {
            throw DownloadError.message("保存したファイルを再生できません（形式が対応していない可能性があります）。")
        }
        if expectedDuration > 0, abs(duration - expectedDuration) > max(3, expectedDuration * 0.05) {
            throw DownloadError.message(String(format: "保存したファイルの長さが、動画の長さと一致しません（途中で切れた可能性があります）。動画 %.1f秒・保存 %.1f秒", expectedDuration, duration) + detail + "。")
        }
        return duration
    }
}
