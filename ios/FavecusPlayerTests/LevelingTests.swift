import AVFoundation
import XCTest
@testable import FavecusPlayer

/// 音量の自動調整（v0.7.3 F5）：アラーム音の正規化と、曲の音量の測り方・倍率。
@MainActor
final class LevelingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-leveling-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 振幅 amplitude の正弦波（44.1kHz・モノ・16bit・WAV）。
    private func makeTone(amplitude: Float, seconds: Double) throws -> URL {
        let url = directory.appendingPathComponent("tone-\(UUID().uuidString).wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount(seconds * 44100)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<Int(frames) { samples[index] = amplitude * sin(Float(index) * 0.05) }
        try file.write(from: buffer)
        return url
    }

    /// 書き出した音声の、最大の大きさ（0〜1）と、最初の1フレームの大きさ。
    private func levels(_ url: URL) throws -> (peak: Float, first: Float) {
        let file = try AVAudioFile(forReading: url)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)
        var peak: Float = 0
        let channel = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<Int(buffer.frameLength) { peak = max(peak, abs(channel[index])) }
        return (peak, abs(channel[0]))
    }

    func testAlarmSoundIsRaisedToTheTargetPeakAndFadesIn() async throws {
        let source = try makeTone(amplitude: 0.3, seconds: 4)
        let output = directory.appendingPathComponent("Sounds/quiet.caf")
        try await AlarmSoundMaker.make(source: source, start: 0, duration: 3, output: output)
        let result = try levels(output)
        XCTAssertEqual(result.peak, AlarmSoundMaker.targetPeak, accuracy: 0.04, "ピークは、−1 dBFS付近")
        XCTAssertLessThan(result.first, 0.02, "最初は、音量0から立ち上がる")
    }

    func testAnAlreadyLoudAlarmSoundIsNotClippedAndAVeryQuietOneIsRaisedByAtMostTwelveDecibels() async throws {
        let loud = try makeTone(amplitude: 0.99, seconds: 3)
        let loudOut = directory.appendingPathComponent("Sounds/loud.caf")
        try await AlarmSoundMaker.make(source: loud, start: 0, duration: 2, output: loudOut)
        XCTAssertLessThanOrEqual(try levels(loudOut).peak, 0.95)
        let tiny = try makeTone(amplitude: 0.02, seconds: 3)
        let tinyOut = directory.appendingPathComponent("Sounds/tiny.caf")
        try await AlarmSoundMaker.make(source: tiny, start: 0, duration: 2, output: tinyOut)
        XCTAssertEqual(try levels(tinyOut).peak, 0.02 * AlarmSoundMaker.maxBoost, accuracy: 0.02, "上げるのは、最大4倍（+12 dB）まで")
    }

    /// 平均音量（dB）→ 倍率。PC版の test/playback/loudness.test.cjs と同じ表。
    func testGainTableMatchesThePCRule() {
        let table: [(Double, Double)] = [(-30, 4), (-20, 1.5849), (-16, 1), (-14, 0.7943), (-10, 0.5012), (-6, 0.3162), (-3, 0.25), (0, 0.25)]
        for (db, expected) in table { XCTAssertEqual(VolumeLeveling.gain(meanDb: db), expected, accuracy: 0.001, "\(db) dB") }
        XCTAssertEqual(VolumeLeveling.gain(meanDb: .nan), 1)
        XCTAssertEqual(VolumeLeveling.gain(meanDb: -70), 1, "無音に近い曲は、変えない")
    }

    func testSampleComparesTheSamePhraseAtTwoLevels() throws {
        for corrected in [false, true] {
            let buffer = try XCTUnwrap(LevelSample.buffer(corrected: corrected))
            let data = try XCTUnwrap(buffer.floatChannelData)[0]
            let n = LevelSample.frames
            XCTAssertEqual(Int(buffer.frameLength), 2 * n)
            var sums = [0.0, 0.0]
            for i in 0..<(2 * n) {
                let sample = Double(data[i])
                sums[i / n] += sample * sample
            }
            XCTAssertEqual(10 * log10(sums[1] / sums[0]), corrected ? 0 : 16, accuracy: 0.01)
        }
    }

    func testPreparedGainSurvivesRestartWithoutChangingAudio() async throws {
        let file = try makeTone(amplitude: 0.1, seconds: 2)
        let before = try Data(contentsOf: file)
        let cache = LoudnessCache(directory: directory)
        await cache.prepare(file)
        XCTAssertEqual(try Data(contentsOf: file), before)
        let gain = try XCTUnwrap(LoudnessCache(directory: directory).cachedGain(file))
        XCTAssertEqual(gain, 2.24, accuracy: 0.05)
        let backend = AVPlayerBackend()
        backend.load(url: file)
        backend.gain = Float(gain)
        for _ in 0..<100 {
            if backend.videoPlayer?.currentItem?.audioMix != nil { break }
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertNotNil(backend.videoPlayer?.currentItem?.audioMix)
        backend.gain = 1
        XCTAssertNil(backend.videoPlayer?.currentItem?.audioMix)
        backend.stop()
    }

    func testMeanVolumeIsMeasuredFromTheDecodedAudio() async throws {
        let tone = try makeTone(amplitude: 0.5, seconds: 3) // 振幅0.5の正弦波のRMSは 約 −9.0 dB
        let measured = await VolumeLeveling.meanDb(of: tone)
        XCTAssertEqual(try XCTUnwrap(measured), -9.0, accuracy: 0.5)
        let bogus = directory.appendingPathComponent("bogus.wav")
        try Data("not audio".utf8).write(to: bogus)
        let none = await VolumeLeveling.meanDb(of: bogus)
        XCTAssertNil(none)
    }

    func testTheCacheRemembersAMeasurementUntilTheFileChanges() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "favecus-loudness-\(UUID().uuidString)"))
        let cache = LoudnessCache(defaults: defaults, directory: directory.appendingPathComponent("cache"))
        let file = directory.appendingPathComponent("song.m4a")
        try Data(repeating: 1, count: 100).write(to: file)
        XCTAssertNil(cache.cachedGain(file))
        cache.store(file, meanDb: -10)
        XCTAssertEqual(try XCTUnwrap(cache.cachedGain(file)), 0.5012, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(LoudnessCache(defaults: defaults, directory: directory.appendingPathComponent("cache")).cachedGain(file)), 0.5012, accuracy: 0.001, "再起動しても覚えている")
        try Data(repeating: 2, count: 200).write(to: file) // ファイルが変わった
        XCTAssertNil(cache.cachedGain(file), "変わったら、測り直す")
    }

    func testTheCacheKeepsTheNewestRecordsWhenTheLimitIsExceededAndIgnoresTheFolderPath() throws {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "favecus-loudness-\(UUID().uuidString)"))
        defaults.set(["old|1|1": -5.0], forKey: "loudnessCache")
        var clock = Date(timeIntervalSince1970: 1_800_000_000)
        let cache = LoudnessCache(defaults: defaults, directory: directory.appendingPathComponent("cache"), now: { clock })
        XCTAssertNil(defaults.dictionary(forKey: "loudnessCache"), "以前の版の記録は捨てる")
        var first: URL?
        for index in 0..<(LoudnessCache.limit + 3) {
            let file = directory.appendingPathComponent("s\(index).m4a")
            try Data(repeating: 1, count: 10 + index).write(to: file)
            clock = clock.addingTimeInterval(1)
            cache.store(file, meanDb: -10)
            if index == 0 { first = file }
        }
        XCTAssertEqual(cache.count, LoudnessCache.limit)
        XCTAssertNil(cache.cachedGain(try XCTUnwrap(first)), "最後に測った時刻が古いものから消える")
        // 同じ名前・大きさ・更新時刻のファイルは、フォルダが変わっても、同じ記録（コンテナのパスが変わっても測り直さない）
        let moved = directory.appendingPathComponent("moved", isDirectory: true)
        try FileManager.default.createDirectory(at: moved, withIntermediateDirectories: true)
        let last = directory.appendingPathComponent("s\(LoudnessCache.limit + 2).m4a"), copy = moved.appendingPathComponent(last.lastPathComponent)
        try FileManager.default.copyItem(at: last, to: copy)
        try FileManager.default.setAttributes([.modificationDate: try XCTUnwrap(FileManager.default.attributesOfItem(atPath: last.path)[.modificationDate] as? Date)], ofItemAtPath: copy.path)
        XCTAssertNotNil(cache.cachedGain(copy))
    }
}
