import AVFoundation
import SwiftUI
import UIKit
import XCTest
@testable import FavecusPlayer

/// アラームの音（v0.7.3 Step3）：選んだ範囲から音のファイルを作る処理と、予約への受け渡し。
@MainActor
final class AlarmSoundTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-alarm-sound-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// 無音ではない、指定の長さのテスト用の音声（44.1kHz・モノ・16bit・WAV）。
    private func makeSource(seconds: Double) throws -> URL {
        let url = directory.appendingPathComponent("source-\(UUID().uuidString).wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 44100, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount(seconds * 44100)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let samples = try XCTUnwrap(buffer.floatChannelData)[0]
        for index in 0..<Int(frames) { samples[index] = 0.3 * sin(Float(index) * 0.05) }
        try file.write(from: buffer)
        return url
    }

    private func duration(_ url: URL) async throws -> Double {
        try await AVURLAsset(url: url).load(.duration).seconds
    }

    func testMakesAFileOfTheChosenLength() async throws {
        let source = try makeSource(seconds: 6)
        let output = directory.appendingPathComponent("Sounds/out.caf")
        try await AlarmSoundMaker.make(source: source, start: 1, duration: 3, output: output)
        let length = try await duration(output)
        XCTAssertEqual(length, 3, accuracy: 0.2)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: output.deletingLastPathComponent().path), ["out.caf"], "一時ファイルが残らない")
    }

    func testRangeIsCutToTheSongEndAndTheLimit() async throws {
        let source = try makeSource(seconds: 5)
        let output = directory.appendingPathComponent("tail.caf")
        try await AlarmSoundMaker.make(source: source, start: 4, duration: 30, output: output)
        let length = try await duration(output)
        XCTAssertEqual(length, 1, accuracy: 0.2)
    }

    func testReplacingAnExistingSoundAndFailedRegenerationKeepAValidOutput() async throws {
        let source = try makeSource(seconds: 6)
        let output = directory.appendingPathComponent("replace.caf")
        try await AlarmSoundMaker.make(source: source, start: 0, duration: 2, output: output)
        try await AlarmSoundMaker.make(source: source, start: 1, duration: 3, output: output)
        let length = try await duration(output)
        XCTAssertEqual(length, 3, accuracy: 0.2)
        let previous = try Data(contentsOf: output)
        do {
            try await AlarmSoundMaker.make(source: directory.appendingPathComponent("missing.wav"), start: 0, duration: 2, output: output)
            XCTFail("音源がないので失敗するはず")
        } catch {}
        XCTAssertEqual(try Data(contentsOf: output), previous)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(".tmp-") })
    }

    func testCancelledSoundGenerationKeepsTheExistingOutput() async throws {
        let source = try makeSource(seconds: 4)
        let output = directory.appendingPathComponent("cancel.caf")
        let previous = Data("existing sound".utf8)
        try previous.write(to: output)
        let worker = Task { @MainActor in
            try await AlarmSoundMaker.make(source: source, start: 0, duration: 3, output: output)
        }
        worker.cancel()
        do { try await worker.value; XCTFail("キャンセルするはず") } catch {}
        XCTAssertEqual(try Data(contentsOf: output), previous)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: directory.path).contains { $0.hasPrefix(".tmp-") })
    }

    func testNonAudioSourceFailsWithoutLeavingAFile() async throws {
        let bogus = directory.appendingPathComponent("bogus.wav")
        try Data("not audio".utf8).write(to: bogus)
        let output = directory.appendingPathComponent("bad.caf")
        do { try await AlarmSoundMaker.make(source: bogus, start: 0, duration: 5, output: output); XCTFail("失敗するはず") } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    private func service(_ scheduler: AlarmTests.FakeScheduler, source: URL?) -> AlarmService {
        let sut = AlarmService(store: AlarmStore(directory: directory), scheduler: scheduler)
        sut.soundsDirectory = directory.appendingPathComponent("Sounds")
        sut.soundSource = { _ in source }
        return sut
    }

    func testScheduleReceivesTheMadeSoundFile() async throws {
        let scheduler = AlarmTests.FakeScheduler()
        let sut = service(scheduler, source: try makeSource(seconds: 8))
        let item = AlarmItem(hour: 7, minute: 0, sound: AlarmSound(mediaKey: "bili:BV1aaaaaaaaa:p1", startSeconds: 2, durationSeconds: 4))
        await sut.save(item)
        let name = try XCTUnwrap(scheduler.soundNames[item.id] ?? nil)
        XCTAssertEqual(name, AlarmService.soundFileName(id: item.id))
        let made = directory.appendingPathComponent("Sounds").appendingPathComponent(name)
        let length = try await duration(made)
        XCTAssertEqual(length, 4, accuracy: 0.2)
        await sut.remove(id: item.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.path), "削除したアラームの音は残さない")
    }

    func testMissingSongFallsBackToTheDefaultSoundWithANotice() async {
        let scheduler = AlarmTests.FakeScheduler()
        let sut = service(scheduler, source: nil)
        let item = AlarmItem(hour: 7, minute: 0, sound: AlarmSound(mediaKey: "bili:BV1aaaaaaaaa:p1", startSeconds: 0, durationSeconds: 5))
        await sut.save(item)
        XCTAssertNotNil(scheduler.scheduled[item.id], "音が作れなくても、アラーム自体は予約する")
        XCTAssertNil(scheduler.soundNames[item.id] ?? nil)
        XCTAssertNotNil(sut.notice)
        XCTAssertEqual(sut.alarms.first?.sound?.mediaKey, "bili:BV1aaaaaaaaa:p1", "選んだ曲の記録は残す")
    }

    func testResyncRecreatesMissingSoundFileWhenScheduleLost() async throws {
        let source = try makeSource(seconds: 6)
        let first = service(AlarmTests.FakeScheduler(), source: source)
        let item = AlarmItem(hour: 7, minute: 0, weekdays: [2], sound: AlarmSound(mediaKey: "bili:BV1aaaaaaaaa:p1", startSeconds: 0, durationSeconds: 3))
        await first.save(item)
        let name = AlarmService.soundFileName(id: item.id)
        let made = directory.appendingPathComponent("Sounds").appendingPathComponent(name)
        try FileManager.default.removeItem(at: made)
        XCTAssertFalse(FileManager.default.fileExists(atPath: made.path))

        let scheduler = AlarmTests.FakeScheduler()
        let second = service(scheduler, source: source)
        await second.resync()
        XCTAssertEqual(scheduler.soundNames[item.id] ?? nil, name, "消えていたアラーム音源ファイルを作り直して予約する")
        XCTAssertTrue(FileManager.default.fileExists(atPath: made.path))
    }

    func testResyncWhileLibraryNotReadyDoesNotLockOutCustomSound() async throws {
        let source = try makeSource(seconds: 6)
        let first = service(AlarmTests.FakeScheduler(), source: source)
        let item = AlarmItem(hour: 7, minute: 0, weekdays: [2], sound: AlarmSound(mediaKey: "bili:BV1aaaaaaaaa:p1", startSeconds: 0, durationSeconds: 3))
        await first.save(item)
        let name = AlarmService.soundFileName(id: item.id)
        let made = directory.appendingPathComponent("Sounds").appendingPathComponent(name)
        try FileManager.default.removeItem(at: made)

        let scheduler = AlarmTests.FakeScheduler()
        var ready = false
        let second = service(scheduler, source: source)
        second.isLibraryReady = { ready }
        await second.resync()
        XCTAssertNil(scheduler.scheduled[item.id], "ライブラリ未準備で音源欠損時は既定の音で仮予約しない")

        ready = true
        await second.resync()
        XCTAssertEqual(scheduler.soundNames[item.id] ?? nil, name, "ライブラリ読み込み完了後に音源を作り直して予約する")
        XCTAssertTrue(FileManager.default.fileExists(atPath: made.path))
    }

    private func makeToneWAV(seconds: Double, sampleRate: Double, frequency: Double, amplitude: Float = 0.5) throws -> URL {
        let url = directory.appendingPathComponent("tone-\(Int(sampleRate))-\(UUID().uuidString).wav")
        let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: sampleRate, AVNumberOfChannelsKey: 2, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let frames = AVAudioFrameCount(seconds * sampleRate)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
        buffer.frameLength = frames
        let ch0 = try XCTUnwrap(buffer.floatChannelData)[0]
        let ch1 = try XCTUnwrap(buffer.floatChannelData)[1]
        for i in 0..<Int(frames) {
            let v = amplitude * sin(Float(2.0 * Double.pi * frequency * Double(i) / sampleRate))
            ch0[i] = v
            ch1[i] = v
        }
        try file.write(from: buffer)
        return url
    }

    func testPreserves48kHzSampleRateAndAppliesClarityEQWithoutClipping() async throws {
        // 1) ClarityEQ の周波数特性確認：超低域(60Hz)は減衰し、高域(8kHz)は中域(1kHz)より持ち上がる
        func steadyPeak(frequency: Double) -> Double {
            var eq = AlarmSoundMaker.ClarityEQ(sampleRate: 48000)
            var peak = 0.0
            for i in 0..<4800 {
                let x = sin(2.0 * Double.pi * frequency * Double(i) / 48000.0)
                let y = eq.processLeft(x)
                if i >= 2400 { peak = max(peak, abs(y)) }
            }
            return peak
        }
        let lowGain = steadyPeak(frequency: 60)
        let midGain = steadyPeak(frequency: 1000)
        let highGain = steadyPeak(frequency: 8000)
        XCTAssertLessThan(lowGain, midGain * 0.5, "120Hzハイパスで60Hz超低域が減衰する")
        XCTAssertGreaterThan(highGain, midGain * 1.30, "3.5kHz +3.5dBハイシェルフで高域が持ち上がる")

        // 2) 48kHz 入力を 48kHz ステレオ CAF のまま書き出し、EQ後も音割れせず正規化される
        let source48 = try makeToneWAV(seconds: 3, sampleRate: 48000, frequency: 4000, amplitude: 0.95)
        let output = directory.appendingPathComponent("Sounds/out48.caf")
        try await AlarmSoundMaker.make(source: source48, start: 0, duration: 2, output: output)
        let file = try AVAudioFile(forReading: output)
        XCTAssertEqual(file.fileFormat.sampleRate, 48000, accuracy: 1, "48kHz 音声を 44.1kHz へダウンサンプリングせず維持する")
        XCTAssertEqual(file.fileFormat.channelCount, 2)
        let readBuf = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: readBuf)
        let ch0 = try XCTUnwrap(readBuf.floatChannelData)[0]
        var maxSample: Float = 0
        for i in 0..<Int(readBuf.frameLength) { maxSample = max(maxSample, abs(ch0[i])) }
        XCTAssertGreaterThan(maxSample, 0.85)
        XCTAssertLessThanOrEqual(maxSample, 0.95, "EQ後の真のピークで正規化されるためクリップしない")
    }

    func testResyncMigratesLegacySoundFilesOnce() async throws {
        let source48 = try makeToneWAV(seconds: 4, sampleRate: 48000, frequency: 1000, amplitude: 0.5)
        let scheduler = AlarmTests.FakeScheduler()
        let first = service(scheduler, source: source48)
        let item = AlarmItem(hour: 7, minute: 0, weekdays: [2], sound: AlarmSound(mediaKey: "bili:BV1aaaaaaaaa:p1", startSeconds: 0, durationSeconds: 2))
        await first.save(item)

        // 旧フォーマットで作られたファイルを模して中身をダミー化し、バージョンマーカーがない状態で resync
        let name = AlarmService.soundFileName(id: item.id)
        let cafURL = directory.appendingPathComponent("Sounds").appendingPathComponent(name)
        try Data("legacy-v1-caf".utf8).write(to: cafURL)

        let second = service(scheduler, source: source48)
        await second.resync()
        let migratedFile = try AVAudioFile(forReading: cafURL)
        XCTAssertEqual(migratedFile.fileFormat.sampleRate, 48000, accuracy: 1, "resync で旧 .caf が新フォーマットへ自動再生成される")
        let marker = directory.appendingPathComponent("Sounds/.sound-format-version")
        XCTAssertEqual((try? String(contentsOf: marker, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines), String(AlarmSoundMaker.formatVersion))

        // 2回目の resync では再生成しない
        let mtime1 = try FileManager.default.attributesOfItem(atPath: cafURL.path)[.modificationDate] as? Date
        try await Task.sleep(nanoseconds: 50_000_000)
        await second.resync()
        let mtime2 = try FileManager.default.attributesOfItem(atPath: cafURL.path)[.modificationDate] as? Date
        XCTAssertEqual(mtime1, mtime2, "移行完了後の resync では再生成しない")
    }

    func testAudioWaveformExtractsAmplitudeContrastFromWAV() async throws {
        // 前半は小音量（0.1）、後半は大音量（0.8）の WAV を作成し、波形の強弱が正しく反映されることを確認
        let url = directory.appendingPathComponent("contrast-\(UUID().uuidString).wav")
        // AVAudioFile はスコープ終了時の解放で WAV ヘッダ（長さ）を確定するため、書き出しをブロック内で閉じる
        try {
            let rate = 44100.0
            let settings: [String: Any] = [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false]
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let frames = AVAudioFrameCount(4.0 * rate)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames))
            buffer.frameLength = frames
            let ch0 = try XCTUnwrap(buffer.floatChannelData)[0]
            let half = Int(frames) / 2
            for i in 0..<Int(frames) {
                let amp: Float = i < half ? 0.1 : 0.8
                ch0[i] = amp * sin(Float(2.0 * Double.pi * 440.0 * Double(i) / rate))
            }
            try file.write(from: buffer)
        }()

        let peaks = await AudioWaveform.extract(from: url, buckets: 40)
        XCTAssertEqual(peaks.count, 40)
        XCTAssertTrue(peaks.allSatisfy { $0 >= 0.08 && $0 <= 1.0 })
        let firstHalfAvg = peaks[0..<18].reduce(0, +) / 18
        let secondHalfAvg = peaks[22..<40].reduce(0, +) / 18
        XCTAssertGreaterThan(secondHalfAvg, firstHalfAvg * 2.0, "後半の大音量パートが前半より明確に高く抽出される")
    }

    func testAlarmRangeStateScrollHandlesMinimapAndShortSongs() {
        // 1) 通常曲（240秒）: 波形を左へ引くと時間が進み、選択幅30秒を維持する
        let initial = AlarmRangeState(totalDuration: 240, startSeconds: 30, durationSeconds: 30)
        XCTAssertTrue(initial.isScrollable)
        XCTAssertEqual(initial.startSeconds, 30, accuracy: 0.01)
        XCTAssertEqual(initial.endSeconds, 60, accuracy: 0.01)

        let pps = initial.pixelsPerSecond(viewportWidth: 390)
        let scrolled = initial.scrolling(byPixelDelta: -10 * pps, viewportWidth: 390)
        XCTAssertEqual(scrolled.startSeconds, 40, accuracy: 0.01)
        XCTAssertEqual(scrolled.endSeconds, 70, accuracy: 0.01)
        XCTAssertEqual(scrolled.durationSeconds, 30, accuracy: 0.01)

        // 2) 左右ハンドルドラッグ: 最小1秒〜最大30秒に必ず収まる
        let narrowedLeft = initial.draggingLeft(byPixelDelta: 40 * pps, viewportWidth: 390)
        XCTAssertEqual(narrowedLeft.endSeconds, 60, accuracy: 0.01)
        XCTAssertEqual(narrowedLeft.durationSeconds, AlarmSound.minDuration, accuracy: 0.01)

        let stretchedRight = AlarmRangeState(totalDuration: 240, startSeconds: 30, durationSeconds: 15)
            .draggingRight(byPixelDelta: 50 * pps, viewportWidth: 390)
        XCTAssertEqual(stretchedRight.startSeconds, 30, accuracy: 0.01)
        XCTAssertEqual(stretchedRight.durationSeconds, AlarmSound.maxDuration, accuracy: 0.01)

        // 3) 全体ミニマップジャンプと −1秒/+1秒 微調整
        let jumped = initial.jumpingToMinimap(ratio: 0.75)
        XCTAssertEqual(jumped.durationSeconds, 30, accuracy: 0.01)
        XCTAssertEqual(jumped.startSeconds, 165, accuracy: 1.0)
        let nudged = jumped.nudged(by: -1)
        XCTAssertEqual(nudged.startSeconds, jumped.startSeconds - 1, accuracy: 0.01)
        XCTAssertEqual(nudged.durationSeconds, 30, accuracy: 0.01)

        // 4) 短い曲（24秒）: スクロール不要・右ドラッグで枠が直接右へ移動
        let short = AlarmRangeState(totalDuration: 24, startSeconds: 0, durationSeconds: 10)
        XCTAssertFalse(short.isScrollable)
        let shortPps = short.pixelsPerSecond(viewportWidth: 390)
        let movedShort = short.scrolling(byPixelDelta: 5 * shortPps, viewportWidth: 390)
        XCTAssertEqual(movedShort.startSeconds, 5, accuracy: 0.01)
        XCTAssertEqual(movedShort.endSeconds, 15, accuracy: 0.01)

        // 5) 曲の先頭・末尾や最大30秒伸縮時でも左右ハンドルが画面端で欠けない（390pt幅で左右20pt以上内側）
        let atHead = AlarmRangeState(totalDuration: 240, startSeconds: 0, durationSeconds: 30)
        XCTAssertGreaterThanOrEqual(atHead.x(for: atHead.startSeconds, viewportWidth: 390), 20)
        XCTAssertLessThanOrEqual(atHead.x(for: atHead.endSeconds, viewportWidth: 390), 370)

        let atTail = AlarmRangeState(totalDuration: 240, startSeconds: 210, durationSeconds: 30)
        XCTAssertGreaterThanOrEqual(atTail.x(for: atTail.startSeconds, viewportWidth: 390), 20)
        XCTAssertLessThanOrEqual(atTail.x(for: atTail.endSeconds, viewportWidth: 390), 370)

        let expandedNearEdge = AlarmRangeState(totalDuration: 240, startSeconds: 100, durationSeconds: 5)
            .draggingRight(byPixelDelta: 40 * pps, viewportWidth: 390)
        XCTAssertGreaterThanOrEqual(expandedNearEdge.x(for: expandedNearEdge.startSeconds, viewportWidth: 390), 20)
        XCTAssertLessThanOrEqual(expandedNearEdge.x(for: expandedNearEdge.endSeconds, viewportWidth: 390), 370)
    }

    func testAlarmRangeEditorDoesNotOverflowViewportWidthWithWide16x9Artwork() throws {
        // 1920x1080（16:9）のワイド背景画像でも、AlarmRangeEditor のレイアウト幅が画面幅（390pt）を超えないこと
        let wideArtwork = UIGraphicsImageRenderer(size: CGSize(width: 1920, height: 1080)).image { ctx in
            UIColor.systemPurple.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 1920, height: 1080))
        }
        let song = AlarmSong(key: "bili:BV1aaaaaaaaa:p1", title: "テスト曲", file: directory.appendingPathComponent("dummy.m4a"))
        let view = AlarmRangeEditor(song: song, initial: nil, artwork: wideArtwork, onDone: { _ in })
        let host = UIHostingController(rootView: view)
        let fitted = host.sizeThatFits(in: CGSize(width: 390, height: 844))
        XCTAssertLessThanOrEqual(fitted.width, 390.5, "16:9背景画像が画面幅を超えて横膨張しないこと: \(fitted.width)")
    }
}
