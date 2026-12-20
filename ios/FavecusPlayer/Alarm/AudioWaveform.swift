import AVFoundation
import CoreMedia
import Foundation

/// 保存済み音声・動画ファイルからアラーム範囲選択用の振幅波形（0.08〜1.0）を高速抽出する。
enum AudioWaveform {
    /// VolumeLeveling と同じ実績ある 22.05 kHz モノラルへ復号して読む。
    private static let analysisSampleRate: Double = 22050
    /// 0.1 秒ごとの小ブロックへ集計してから要求本数へ均等リサンプルする（VBR 等の長さズレを防ぐ）。
    private static let blockFrames: Int = 2205

    /// 曲の長さに応じた見やすいバー本数（1 秒あたり約 2.5 本・80〜900 本）。
    static func recommendedBucketCount(for duration: Double) -> Int {
        guard duration.isFinite, duration > 0 else { return 80 }
        return min(900, max(80, Int((duration * 2.5).rounded())))
    }

    /// 音声ファイルの全曲波形をバックグラウンドで抽出する。失敗・キャンセル時は空配列。
    static func extract(from url: URL, buckets: Int? = nil) async -> [Float] {
        let asset = AVURLAsset(url: url)
        let duration = (try? await asset.load(.duration).seconds) ?? 0
        guard duration.isFinite, duration > 0 else { return [] }
        let targetCount = max(16, buckets ?? recommendedBucketCount(for: duration))
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first else { return [] }
        let worker = Task.detached(priority: .userInitiated) {
            Self.readWaveform(asset: asset, track: track, targetCount: targetCount)
        }
        return await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private static func readWaveform(asset: AVAsset, track: AVAssetTrack, targetCount: Int) -> [Float] {
        guard let reader = try? AVAssetReader(asset: asset) else { return [] }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: analysisSampleRate,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { return [] }
        reader.add(output)
        guard reader.startReading() else { return [] }

        var blocks: [Float] = []
        blocks.reserveCapacity(4096)
        var accSumSq: Double = 0
        var accPeak: Float = 0
        var accCount = 0

        while let sampleBuffer = output.copyNextSampleBuffer() {
            if Task.isCancelled {
                reader.cancelReading()
                return []
            }
            if let blockBuffer = CMSampleBufferGetDataBuffer(sampleBuffer) {
                PCM16Buffer.withSamples(in: blockBuffer) { samples in
                    for sample in samples {
                        let normalized = abs(Float(sample)) / 32768.0
                        accSumSq += Double(normalized * normalized)
                        if normalized > accPeak { accPeak = normalized }
                        accCount += 1
                        if accCount >= blockFrames {
                            let rms = Float((accSumSq / Double(accCount)).squareRoot())
                            // RMS とピークを混ぜることで、無音部とサビの盛り上がり両方を視認しやすくする
                            blocks.append(rms * 0.65 + accPeak * 0.35)
                            accSumSq = 0
                            accPeak = 0
                            accCount = 0
                        }
                    }
                }
            }
        }
        if accCount > 0 {
            let rms = Float((accSumSq / Double(accCount)).squareRoot())
            blocks.append(rms * 0.65 + accPeak * 0.35)
        }
        guard reader.status != .failed, reader.status != .cancelled, !blocks.isEmpty else { return [] }
        return resampleAndNormalize(blocks, to: targetCount)
    }

    /// 粗ブロック配列を目標本数へ均等リサンプルし、強弱が見やすい 0.08〜1.0 へ正規化する。
    static func resampleAndNormalize(_ blocks: [Float], to targetCount: Int) -> [Float] {
        guard !blocks.isEmpty, targetCount > 0 else { return [] }
        var buckets = [Float](repeating: 0, count: targetCount)
        let ratio = Double(blocks.count) / Double(targetCount)
        var maxVal: Float = 0
        for i in 0..<targetCount {
            let lo = min(blocks.count - 1, Int(Double(i) * ratio))
            let hi = max(lo + 1, min(blocks.count, Int(ceil(Double(i + 1) * ratio))))
            var best: Float = 0
            for j in lo..<hi where blocks[j] > best { best = blocks[j] }
            buckets[i] = best
            if best > maxVal { maxVal = best }
        }
        guard maxVal > 1e-5 else {
            return [Float](repeating: 0.12, count: targetCount)
        }
        return buckets.map { value in
            let linear = min(1, max(0, value / maxVal))
            // 軽いガンマ補正で静かなイントロも見失わず、サビの山も潰れないようにする
            let shaped = powf(linear, 0.72)
            return 0.08 + shaped * 0.92
        }
    }
}

/// 波形スクロール＋左右ハンドル伸縮＋全体ミニマップの範囲計算（UI 非依存の純粋ロジック）。
struct AlarmRangeState: Equatable {
    static let visibleSeconds: Double = 48
    static let shortSongHorizontalPadding: Double = 24
    /// 曲の先頭（0秒）や末尾でも左右の丸つまみが画面端で欠けないための余白（秒）。
    static let edgeMarginSeconds: Double = 3.0

    var totalDuration: Double
    var startSeconds: Double
    var endSeconds: Double
    var scrollSeconds: Double

    var durationSeconds: Double { max(0, endSeconds - startSeconds) }
    var effectiveMinDuration: Double { min(AlarmSound.minDuration, max(0, totalDuration)) }
    var effectiveMaxDuration: Double { min(AlarmSound.maxDuration, max(0, totalDuration)) }
    var isScrollable: Bool { totalDuration > Self.visibleSeconds }

    init(totalDuration: Double, startSeconds: Double, durationSeconds: Double) {
        let total = (totalDuration.isFinite && totalDuration > 0) ? totalDuration : 0
        self.totalDuration = total
        let minDur = min(AlarmSound.minDuration, total)
        let maxDur = min(AlarmSound.maxDuration, total)
        let dur = max(minDur, min(maxDur, durationSeconds.isFinite ? durationSeconds : min(15, maxDur)))
        let start = max(0, min(max(0, total - minDur), startSeconds.isFinite ? startSeconds : 0))
        let end = min(total, max(start + minDur, min(start + maxDur, start + dur)))
        self.startSeconds = start
        self.endSeconds = end
        self.scrollSeconds = 0
        self = centered()
    }

    private init(total: Double, start: Double, end: Double, scroll: Double) {
        self.totalDuration = total
        self.startSeconds = start
        self.endSeconds = end
        self.scrollSeconds = scroll
    }

    func leftPadding(viewportWidth: Double) -> Double {
        isScrollable ? 0 : Self.shortSongHorizontalPadding
    }

    func pixelsPerSecond(viewportWidth: Double) -> Double {
        guard viewportWidth > 0 else { return 1 }
        if isScrollable {
            return viewportWidth / Self.visibleSeconds
        }
        let usable = max(1, viewportWidth - Self.shortSongHorizontalPadding * 2)
        return usable / max(1, totalDuration)
    }

    func x(for seconds: Double, viewportWidth: Double) -> Double {
        leftPadding(viewportWidth: viewportWidth) + (seconds - scrollSeconds) * pixelsPerSecond(viewportWidth: viewportWidth)
    }

    func seconds(forX x: Double, viewportWidth: Double) -> Double {
        scrollSeconds + (x - leftPadding(viewportWidth: viewportWidth)) / pixelsPerSecond(viewportWidth: viewportWidth)
    }

    /// 現在の選択区間が画面中央に来るようにスクロール位置を合わせる。
    func centered() -> AlarmRangeState {
        guard isScrollable else {
            return AlarmRangeState(total: totalDuration, start: startSeconds, end: endSeconds, scroll: 0)
        }
        let mid = (startSeconds + endSeconds) / 2
        let scroll = clampedScroll(mid - Self.visibleSeconds / 2)
        return AlarmRangeState(total: totalDuration, start: startSeconds, end: endSeconds, scroll: scroll)
    }

    /// 波形エリアの左右ドラッグ：選択幅を保ったまま移動（長尺曲は波形を引っ張る感覚、短尺曲は枠を直接移動）。
    func scrolling(byPixelDelta dx: Double, viewportWidth: Double) -> AlarmRangeState {
        guard totalDuration > 0 else { return self }
        let pps = pixelsPerSecond(viewportWidth: viewportWidth)
        let dSec = dx / pps
        let dur = durationSeconds
        let maxStart = max(0, totalDuration - dur)
        if !isScrollable {
            let nextStart = snapped(start: startSeconds + dSec, maxStart: maxStart)
            return AlarmRangeState(total: totalDuration, start: nextStart, end: min(totalDuration, nextStart + dur), scroll: 0)
        }
        // 波形を左へ引く（dx < 0）＝時間が先へ進む
        let rawNext = startSeconds - dSec
        let nextStart = snapped(start: rawNext, maxStart: maxStart)
        let appliedDelta = nextStart - startSeconds
        let nextScroll = clampedScroll(scrollSeconds + appliedDelta)
        return AlarmRangeState(total: totalDuration, start: nextStart, end: min(totalDuration, nextStart + dur), scroll: nextScroll).ensuringHandlesVisible()
    }

    /// 左ハンドル（開始位置）のドラッグ：終了位置を固定し、最小1秒〜最大30秒の範囲で伸縮。
    func draggingLeft(byPixelDelta dx: Double, viewportWidth: Double) -> AlarmRangeState {
        guard totalDuration > 0 else { return self }
        let dSec = dx / pixelsPerSecond(viewportWidth: viewportWidth)
        let minAllowed = max(0, endSeconds - effectiveMaxDuration)
        let maxAllowed = max(0, endSeconds - effectiveMinDuration)
        let raw = startSeconds + dSec
        let nextStart = min(maxAllowed, max(minAllowed, raw.rounded()))
        return AlarmRangeState(total: totalDuration, start: nextStart, end: endSeconds, scroll: clampedScroll(scrollSeconds)).ensuringHandlesVisible()
    }

    /// 右ハンドル（終了位置）のドラッグ：開始位置を固定し、最小1秒〜最大30秒の範囲で伸縮。
    func draggingRight(byPixelDelta dx: Double, viewportWidth: Double) -> AlarmRangeState {
        guard totalDuration > 0 else { return self }
        let dSec = dx / pixelsPerSecond(viewportWidth: viewportWidth)
        let minAllowed = min(totalDuration, startSeconds + effectiveMinDuration)
        let maxAllowed = min(totalDuration, startSeconds + effectiveMaxDuration)
        let raw = endSeconds + dSec
        let nextEnd = min(maxAllowed, max(minAllowed, raw.rounded()))
        return AlarmRangeState(total: totalDuration, start: startSeconds, end: nextEnd, scroll: clampedScroll(scrollSeconds)).ensuringHandlesVisible()
    }

    /// 全体ミニマップ上のタップ／ドラッグ（ratio: 0.0〜1.0）で選択区間をジャンプし中央表示する。
    func jumpingToMinimap(ratio: Double) -> AlarmRangeState {
        guard totalDuration > 0 else { return self }
        let clampedRatio = min(1, max(0, ratio))
        let dur = durationSeconds
        let maxStart = max(0, totalDuration - dur)
        let targetCenter = clampedRatio * totalDuration
        let nextStart = snapped(start: targetCenter - dur / 2, maxStart: maxStart)
        return AlarmRangeState(total: totalDuration, start: nextStart, end: min(totalDuration, nextStart + dur), scroll: scrollSeconds).centered()
    }

    /// −1秒 / +1秒 の微調整（選択幅を維持したままスライド）。
    func nudged(by delta: Double) -> AlarmRangeState {
        guard totalDuration > 0 else { return self }
        let dur = durationSeconds
        let maxStart = max(0, totalDuration - dur)
        let nextStart = max(0, min(maxStart, (startSeconds + delta).rounded()))
        return AlarmRangeState(total: totalDuration, start: nextStart, end: min(totalDuration, nextStart + dur), scroll: scrollSeconds).centered()
    }

    private func snapped(start: Double, maxStart: Double) -> Double {
        let clamped = max(0, min(maxStart, start))
        // 端（0秒 / maxStart）は丸めで届かなくならないよう優先スナップ
        if clamped <= 0.4 { return 0 }
        if maxStart - clamped <= 0.4 { return maxStart }
        return max(0, min(maxStart, clamped.rounded()))
    }

    /// 左右の丸つまみが画面端から edgeMarginSeconds 内側に必ず収まるようスクロールを補正する。
    private func ensuringHandlesVisible() -> AlarmRangeState {
        guard isScrollable else { return self }
        let minNeeded = endSeconds - (Self.visibleSeconds - Self.edgeMarginSeconds)
        let maxNeeded = startSeconds - Self.edgeMarginSeconds
        let adjusted = clampedScroll(min(maxNeeded, max(minNeeded, scrollSeconds)))
        return AlarmRangeState(total: totalDuration, start: startSeconds, end: endSeconds, scroll: adjusted)
    }

    private func clampedScroll(_ value: Double) -> Double {
        guard isScrollable else { return 0 }
        let minScroll = -Self.edgeMarginSeconds
        let maxScroll = max(0, totalDuration - Self.visibleSeconds) + Self.edgeMarginSeconds
        return max(minScroll, min(maxScroll, value))
    }
}
