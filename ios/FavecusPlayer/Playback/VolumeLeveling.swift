import AVFoundation
import Foundation

/// 音量の自動調整（v0.7.3 F5）。規則は、PC版（src/core/playback/loudness.cjs）と同じ：
/// 曲のRMSを目標へ近づける。増減は最大約12 dB。
/// 測った結果は、曲のファイルごとに端末内へ覚える（ファイルが変わったら測り直す）。同期しない。
enum VolumeLeveling {
    static let targetDb: Double = -16
    static let minGain: Double = 0.25

    /// 平均音量（dBFS）→ 再生音量の倍率（0.25〜4）。測れない・無音に近い曲は 1（変えない）。
    nonisolated static func gain(meanDb: Double) -> Double {
        guard meanDb.isFinite, meanDb > -60 else { return 1 }
        return max(minGain, min(4, pow(10, (targetDb - meanDb) / 20)))
    }

    /// 音声の平均音量（RMS、dBFS）を測る。元のサンプルレート・チャンネル数のPCMへ復号して、全体の二乗平均を取る（20分まで）。測れなければ nil。
    nonisolated static func meanDb(of url: URL, maxSeconds: Double = 1200) async -> Double? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .audio).first, let reader = try? AVAssetReader(asset: asset) else { return nil }
        reader.timeRange = CMTimeRange(start: .zero, duration: CMTime(seconds: maxSeconds, preferredTimescale: 600))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ]
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: settings)
        guard reader.canAdd(output) else { return nil }
        reader.add(output)
        guard reader.startReading() else { return nil }
        var sumSquares = 0.0
        var count = 0
        var bufferCount = 0
        while let buffer = output.copyNextSampleBuffer() {
            if Task.isCancelled { reader.cancelReading(); return nil }
            guard let block = CMSampleBufferGetDataBuffer(buffer) else { continue }
            guard PCM16Buffer.withSamples(in: block, { values in
                for sample in values {
                    let value = Double(sample) / 32768.0
                    sumSquares += value * value
                }
                count += values.count
            }) else { reader.cancelReading(); return nil }
            bufferCount += 1
            if bufferCount % 64 == 0 { await Task.yield() }
        }
        guard reader.status == .completed, count > 0 else { return nil }
        let meanSquare = sumSquares / Double(count)
        return meanSquare > 0 ? 10 * log10(meanSquare) : -120
    }
}

/// 測った平均音量の記録（曲のファイルの識別＝ファイル名・大きさ・更新時刻 → dB）。
/// Application Support/FavecusPlayer/loudness.json に、原子的に保存する（保存曲以外は最新2000件まで）。
/// 識別にフォルダのパスを含めない（アプリのコンテナのパスが変わっても、測り直さない）。以前の版（UserDefaults）の記録は、パスつきで引き継げないため、捨てる。
@MainActor
final class LoudnessCache {
    static let shared = LoudnessCache()
    static let limit = 2000
    private var downloadedNames: Set<String> = []

    func keepDownloads(_ names: Set<String>) {
        downloadedNames = names
    }

    func prepare(_ file: URL) async {
        guard cachedGain(file) == nil, let original = identity(file),
              let db = await VolumeLeveling.meanDb(of: file), !Task.isCancelled,
              identity(file) == original else { return }
        store(file, meanDb: db)
    }
    private struct Record: Codable { var db: Double; var at: Double }
    private struct Document: Codable { var version: Int; var records: [String: Record] }

    private let fileURL: URL
    private var records: [String: Record] = [:]
    private let now: () -> Date

    init(defaults: UserDefaults = .standard, directory: URL? = nil, now: @escaping () -> Date = Date.init) {
        self.now = now
        let folder = directory ?? AtomicJsonFile.defaultDirectory()
        fileURL = folder.appendingPathComponent("loudness.json")
        defaults.removeObject(forKey: "loudnessCache") // 以前の版の記録（パスつきの識別）
        if let document = AtomicJsonFile.readOptional(Document.self, from: fileURL), document.version == 1 {
            records = document.records
        }
    }

    private func identity(_ url: URL) -> String? {
        // URLの値の保持（キャッシュ）に頼らず、毎回ファイルから読む（ファイルが変わったことを見逃さない）
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path), let size = attributes[.size] as? NSNumber, let date = attributes[.modificationDate] as? Date else { return nil }
        return "\(url.lastPathComponent)|\(size.int64Value)|\(Int(date.timeIntervalSince1970 * 1000))"
    }

    func cachedGain(_ url: URL) -> Double? {
        guard let identity = identity(url), let record = records[identity] else { return nil }
        return VolumeLeveling.gain(meanDb: record.db)
    }

    func store(_ url: URL, meanDb: Double) {
        guard let identity = identity(url) else { return }
        records[identity] = Record(db: meanDb, at: now().timeIntervalSince1970)
        if records.count > Self.limit + downloadedNames.count {
            let other = records.filter { !downloadedNames.contains(String($0.key.prefix { $0 != "|" })) }
            let oldest = other.sorted { $0.value.at < $1.value.at }.prefix(max(0, other.count - Self.limit)).map(\.key)
            for key in oldest { records[key] = nil }
        }
        save()
    }

    var count: Int { records.count }

    private func save() {
        // 保存できなくても、再生は妨げない（次の起動で測り直すだけ）
        try? AtomicJsonFile.write(Document(version: 1, records: records), to: fileURL)
    }
}
