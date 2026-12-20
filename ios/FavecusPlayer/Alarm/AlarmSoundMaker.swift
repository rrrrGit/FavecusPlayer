import AVFoundation
import Foundation

/// 保存済みの曲の、選んだ範囲（開始・長さ）から、アラームの音のファイル（CAF・リニアPCM 16bit・ステレオ）を作る。
/// 元のファイルは変えない。出力は、一時ファイルへ書いてから置き換える。
///
/// iOS（AlarmKit）のシステムアラーム再生経路では通常再生より高域が抜けてこもりやすいため、
/// 1) 元トラックのサンプルレート（48kHz / 44.1kHz）を維持して不要な2重リサンプリングを防止
/// 2) ステレオのチャンネルレイアウト（AVChannelLayoutKey）を CAF へ明示
/// 3) アラーム専用ファイルにのみ、超低域のダブつき整理（120Hzハイパス）と高域の抜け補正（3.5kHz +3.5dBハイシェルフ）を適用し、
///    フィルタ後の真のピークを −0.5 dBFS へ正規化して音割れなく明瞭に鳴らす。
enum AlarmSoundMaker {
    /// 出力フォーマット仕様の版番（既存アラームの自動再生成の判定に使用）。
    static let formatVersion = 2
    /// 音量を揃える：EQ＋フェードイン適用後のピークを −0.7 dBFS（0.92）へ（小さい音を上げるのは、最大 +12 dB まで）。最初の0.2秒はなめらかに立ち上げる。
    static let targetPeak: Float = 0.92
    static let maxBoost: Float = 4
    static let fadeInSeconds = 0.2
    /// アラーム用の明瞭化EQ設定（原本の曲ファイルは変更しない）。
    static let highPassHz: Double = 120
    static let highShelfHz: Double = 3500
    static let highShelfGainDB: Double = 3.5
    static let highShelfSlope: Double = 0.75

    /// 2次 IIR バイクワッドフィルタ（Direct Form II Transposed・Double精度）。
    struct Biquad {
        let b0: Double, b1: Double, b2: Double
        let a1: Double, a2: Double
        var z1: Double = 0
        var z2: Double = 0

        static func highPass(frequency: Double, q: Double = 0.7071067811865476, sampleRate: Double) -> Biquad {
            let w0 = 2.0 * .pi * frequency / sampleRate
            let cosW0 = cos(w0)
            let alpha = sin(w0) / (2.0 * q)
            let a0 = 1.0 + alpha
            return Biquad(
                b0: ((1.0 + cosW0) * 0.5) / a0,
                b1: -(1.0 + cosW0) / a0,
                b2: ((1.0 + cosW0) * 0.5) / a0,
                a1: (-2.0 * cosW0) / a0,
                a2: (1.0 - alpha) / a0
            )
        }

        static func highShelf(frequency: Double, gainDB: Double, slope: Double, sampleRate: Double) -> Biquad {
            let a = pow(10.0, gainDB / 40.0)
            let w0 = 2.0 * .pi * frequency / sampleRate
            let cosW0 = cos(w0)
            let sinW0 = sin(w0)
            let alpha = (sinW0 * 0.5) * sqrt(max(0.0, (a + 1.0 / a) * (1.0 / slope - 1.0) + 2.0))
            let twoSqrtAAlpha = 2.0 * sqrt(a) * alpha
            let a0 = (a + 1.0) - (a - 1.0) * cosW0 + twoSqrtAAlpha
            return Biquad(
                b0: (a * ((a + 1.0) + (a - 1.0) * cosW0 + twoSqrtAAlpha)) / a0,
                b1: (-2.0 * a * ((a - 1.0) + (a + 1.0) * cosW0)) / a0,
                b2: (a * ((a + 1.0) + (a - 1.0) * cosW0 - twoSqrtAAlpha)) / a0,
                a1: (2.0 * ((a - 1.0) - (a + 1.0) * cosW0)) / a0,
                a2: ((a + 1.0) - (a - 1.0) * cosW0 - twoSqrtAAlpha) / a0
            )
        }

        mutating func process(_ x: Double) -> Double {
            let y = b0 * x + z1
            z1 = b1 * x - a1 * y + z2
            z2 = b2 * x - a2 * y
            return y
        }
    }

    /// ステレオ（L/R 独立状態）の明瞭化フィルタ（ハイパス → ハイシェルフ）。
    struct ClarityEQ {
        var hpL: Biquad
        var hpR: Biquad
        var hsL: Biquad
        var hsR: Biquad

        init(sampleRate: Double) {
            let hp = Biquad.highPass(frequency: AlarmSoundMaker.highPassHz, sampleRate: sampleRate)
            let hs = Biquad.highShelf(
                frequency: AlarmSoundMaker.highShelfHz,
                gainDB: AlarmSoundMaker.highShelfGainDB,
                slope: AlarmSoundMaker.highShelfSlope,
                sampleRate: sampleRate
            )
            hpL = hp; hpR = hp; hsL = hs; hsR = hs
        }

        mutating func processLeft(_ x: Double) -> Double { hsL.process(hpL.process(x)) }
        mutating func processRight(_ x: Double) -> Double { hsR.process(hpR.process(x)) }
    }

    private final class ProcessState: @unchecked Sendable {
        var framesDone = 0
        var eq: ClarityEQ

        init(sampleRate: Double) {
            eq = ClarityEQ(sampleRate: sampleRate)
        }
    }

    /// キャンセルがcontinuation登録より先でも、終了処理と再開をそれぞれ1回だけ行う。
    final class CompletionState: @unchecked Sendable {
        private let lock = NSLock()
        private var finished = false
        private var cancelled = false
        private var continuation: CheckedContinuation<Void, Never>?
        private let markFinished: @Sendable () -> Void

        init(markFinished: @escaping @Sendable () -> Void) { self.markFinished = markFinished }
        var isFinished: Bool { lock.withLock { finished } }
        var isCancelled: Bool { lock.withLock { cancelled } }

        func bind(_ continuation: CheckedContinuation<Void, Never>) {
            let alreadyFinished = lock.withLock {
                if finished { return true }
                self.continuation = continuation
                return false
            }
            if alreadyFinished { continuation.resume() }
        }

        func cancel() { lock.withLock { cancelled = true } }

        func complete() {
            let pending: CheckedContinuation<Void, Never>? = lock.withLock {
                guard !finished else { return nil }
                finished = true
                markFinished()
                let pending = continuation
                continuation = nil
                return pending
            }
            pending?.resume()
        }
    }

    /// 元トラックのネイティブサンプルレート（32〜48kHz、主に 48kHz / 44.1kHz）をそのまま維持する。範囲外・不明時は iPhone ネイティブの 48kHz。
    static func preferredSampleRate(for track: AVAssetTrack) async -> Double {
        if let descriptions = try? await track.load(.formatDescriptions) {
            for desc in descriptions {
                if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(desc)?.pointee {
                    let sr = asbd.mSampleRate
                    if sr.isFinite, sr >= 32000, sr <= 48000 { return sr }
                }
            }
        }
        return 48000
    }

    private static func stereoChannelLayoutData() -> Data {
        var layout = AudioChannelLayout()
        layout.mChannelLayoutTag = kAudioChannelLayoutTag_Stereo
        return withUnsafeBytes(of: &layout) { Data($0) }
    }

    /// 1パス目：EQ＋フェードイン適用後の真のピーク振幅を計測する（切り出し先頭の過渡応答による音量低下と、EQ後の音割れを両方防ぐ）。
    private static func filteredPeakOf(asset: AVURLAsset, track: AVAssetTrack, range: CMTimeRange, settings: [String: Any], sampleRate: Double, fadeFrames: Int) async throws -> Double {
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { throw AlarmError.sound("音声を読み込めません") }
        reader.add(output)
        guard reader.startReading() else { throw AlarmError.sound("音声を読み込めません") }
        var eq = ClarityEQ(sampleRate: sampleRate)
        var peak: Double = 0
        var framesDone = 0
        var buffersRead = 0
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); throw CancellationError() }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            guard PCM16Buffer.withSamples(in: block, { values in
                let frames = values.count / 2
                for f in 0..<frames {
                    let frame = framesDone + f
                    let fade = frame < fadeFrames ? Double(frame) / Double(fadeFrames) : 1.0
                    let i = f * 2
                    let l = eq.processLeft(Double(values[i]) / 32768.0) * fade
                    let r = eq.processRight(Double(values[i + 1]) / 32768.0) * fade
                    peak = max(peak, abs(l), abs(r))
                }
                framesDone += frames
            }) else { throw AlarmError.sound("音声を読み込めません") }
            buffersRead += 1
            if buffersRead & 63 == 0 { await Task.yield() }
        }
        guard reader.status == .completed else { throw AlarmError.sound("音声を読み込めません") }
        return peak
    }

    /// 2パス目：ステレオ・インターリーブの16bitサンプルに明瞭化EQ・正規化ゲイン・フェードインを適用して書き戻す。
    private static func processBuffer(_ buffer: CMSampleBuffer, gain: Double, fadeFrames: Int, state: ProcessState) -> Bool {
        guard let block = CMSampleBufferGetDataBuffer(buffer) else { return false }
        let start = state.framesDone
        return PCM16Buffer.withSamples(in: block, writingBack: true) { values in
            let frames = values.count / 2
            for f in 0..<frames {
                let frame = start + f
                var factor = gain
                if frame < fadeFrames { factor *= Double(frame) / Double(fadeFrames) }
                let i = f * 2
                let l = state.eq.processLeft(Double(values[i]) / 32768.0) * factor * 32768.0
                let r = state.eq.processRight(Double(values[i + 1]) / 32768.0) * factor * 32768.0
                values[i] = Int16(max(-32768.0, min(32767.0, l.rounded())))
                values[i + 1] = Int16(max(-32768.0, min(32767.0, r.rounded())))
            }
            state.framesDone += frames
        }
    }

    static func make(source: URL, start: Double, duration: Double, output: URL) async throws {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw AlarmError.sound("音声がありません") }
        let total = try await asset.load(.duration).seconds
        guard total.isFinite, total > 0 else { throw AlarmError.sound("曲の長さを読めません") }
        let from = min(max(0, start), max(0, total - AlarmSound.minDuration))
        let length = min(max(AlarmSound.minDuration, duration), AlarmSound.maxDuration, total - from)
        guard length > 0 else { throw AlarmError.sound("範囲が曲の外です") }

        let sampleRate = await preferredSampleRate(for: track)
        let layoutData = stereoChannelLayoutData()
        let writerPCM: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVChannelLayoutKey: layoutData,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        var readerPCM = writerPCM
        readerPCM[AVSampleRateConverterAlgorithmKey] = AVSampleRateConverterAlgorithm_Mastering

        let range = CMTimeRange(start: CMTime(seconds: from, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
        let fadeFrames = Int(fadeInSeconds * sampleRate)
        let peak = try await filteredPeakOf(asset: asset, track: track, range: range, settings: readerPCM, sampleRate: sampleRate, fadeFrames: fadeFrames)
        let gain: Double = peak > 1e-6 ? min(Double(maxBoost), Double(targetPeak) / peak) : 1.0
        let state = ProcessState(sampleRate: sampleRate)

        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = range
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: readerPCM)
        guard reader.canAdd(readerOutput) else { throw AlarmError.sound("音声を読み込めません") }
        reader.add(readerOutput)

        let directory = output.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let temp = directory.appendingPathComponent(".tmp-\(UUID().uuidString).caf")
        defer { try? FileManager.default.removeItem(at: temp) }
        let writer = try AVAssetWriter(outputURL: temp, fileType: .caf)
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: writerPCM)
        guard writer.canAdd(input) else { throw AlarmError.sound("音声を書き出せません") }
        writer.add(input)

        guard reader.startReading() else { throw AlarmError.sound("音声を読み込めません") }
        guard writer.startWriting() else { throw AlarmError.sound("音声を書き出せません") }
        writer.startSession(atSourceTime: CMTime(seconds: from, preferredTimescale: 600))
        let completion = CompletionState { if writer.status == .writing { input.markAsFinished() } }
        let queue = DispatchQueue(label: "favecus.alarm.sound")
        await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                completion.bind(continuation)
                if completion.isFinished { return }
                input.requestMediaDataWhenReady(on: queue) {
                    if completion.isFinished { return }
                    while input.isReadyForMoreMediaData {
                        guard !completion.isCancelled, !completion.isFinished, writer.status == .writing, reader.status == .reading || reader.status == .completed else {
                            completion.complete()
                            return
                        }
                        if let buffer = readerOutput.copyNextSampleBuffer() {
                            if !processBuffer(buffer, gain: gain, fadeFrames: fadeFrames, state: state) || !input.append(buffer) {
                                completion.complete()
                                return
                            }
                        } else {
                            completion.complete()
                            return
                        }
                    }
                    if writer.status != .writing || reader.status == .failed || reader.status == .cancelled {
                        completion.complete()
                    }
                }
            }
            if !completion.isCancelled { await writer.finishWriting() }
        } onCancel: {
            completion.cancel()
            // AVAssetReader / AVAssetWriter の操作を同じ直列キューに揃えて並行キャンセル競合を防ぐ（P1-19）。
            queue.async {
                reader.cancelReading()
                writer.cancelWriting()
                completion.complete()
            }
        }
        if Task.isCancelled {
            queue.sync {
                reader.cancelReading()
                writer.cancelWriting()
            }
            throw CancellationError()
        }
        guard reader.status == .completed, writer.status == .completed else { throw AlarmError.sound("音声の書き出しに失敗しました") }
        if FileManager.default.fileExists(atPath: output.path) {
            _ = try FileManager.default.replaceItemAt(output, withItemAt: temp)
        } else {
            try FileManager.default.moveItem(at: temp, to: output)
        }
        // ロック画面中でもシステムがアラーム音源を確実に読める保護レベルを明示する。
        try? FileManager.default.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: output.path)
    }
}
