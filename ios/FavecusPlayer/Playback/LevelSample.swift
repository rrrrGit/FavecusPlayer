import AVFoundation
import SwiftUI

enum LevelSample {
    static let rate = 24000
    static let frames = 57600

    // PCと同じ短いフレーズを、元の音量だけ変えて2回演奏する。
    static func buffer(corrected: Bool) -> AVAudioPCMBuffer? {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames * 2)),
              let data = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = buffer.frameCapacity
        let notes = [392.0, 493.88, 587.33, 739.99, 659.25, 587.33, 493.88, 440]
        var phrase = [Double](repeating: 0, count: frames)
        for (index, hz) in notes.enumerated() {
            let start = Int((Double(index) * 0.27 * Double(rate)).rounded())
            for i in start..<frames {
                let t = Double(i - start) / Double(rate)
                let phase = 2 * Double.pi * hz * t
                let fade = Double(frames - i) / (0.1 * Double(rate))
                let env = min(1, t / 0.012, fade) * exp(-4.2 * t)
                phrase[i] += env * (sin(phase) + 0.18 * sin(2 * phase) + 0.24 * sin(phase / 2))
            }
        }
        let rms = sqrt(phrase.reduce(0.0) { $0 + $1 * $1 } / Double(frames))
        for (part, db) in [-26.0, -10.0].enumerated() {
            let gain = corrected ? VolumeLeveling.gain(meanDb: db) : 1
            let scale = 0.32 * pow(10.0, db / 20) * gain / rms
            for i in 0..<frames { data[i + part * frames] = Float(phrase[i] * scale) }
        }
        return buffer
    }
}

struct LevelSampleControls: View {
    let pauseMusic: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var engine: AVAudioEngine?
    @State private var generation = 0
    @State private var status = ""
    @State private var showsHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("聞き比べる").font(.system(size: 15)).foregroundStyle(Theme.text)
                HelpMark(title: "聞き比べる", open: $showsHelp)
            }
            if showsHelp { HelpText(text: "同じメロディーを、小さい音と大きい音で約5秒流します。再生中の曲は一時停止します。") }
            FlowLayout(spacing: 8) {
                Button("そろえる前") { play(corrected: false) }
                Button("そろえた後") { play(corrected: true) }
                Button("停止") { stop() }.disabled(engine == nil)
            }
            .buttonStyle(SmallButtonStyle())
            if !status.isEmpty { Text(status).font(.system(size: 13)).foregroundStyle(Theme.muted) }
        }
        .padding(.vertical, 10)
        .rowCard()
        .onDisappear { stop() }
        .onChange(of: scenePhase) { phase in if phase != .active { stop() } }
    }

    private func stop() {
        generation += 1
        engine?.stop()
        engine = nil
        status = ""
    }

    private func play(corrected: Bool) {
        stop()
        let id = generation
        guard let buffer = LevelSample.buffer(corrected: corrected) else {
            status = "音を用意できませんでした。"
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            let graph = AVAudioEngine()
            let node = AVAudioPlayerNode()
            graph.attach(node)
            graph.connect(node, to: graph.mainMixerNode, format: buffer.format)
            try graph.start()
            engine = graph
            pauseMusic()
            node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in
                Task { @MainActor in
                    if generation == id { stop() }
                }
            }
            status = corrected ? "そろえた後の音を流しています。" : "そろえる前の音を流しています。"
            node.play()
        } catch {
            stop()
            status = "流せませんでした。音の出力先を確認してください。"
        }
    }
}
