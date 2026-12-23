import AVFoundation
import SwiftUI

// 再生画面のメニュー（再生速度・おやすみタイマー）と、動画の画質の表示。MiniPlayerView.swift から分けたもの（動作は同じ）。

/// 再生速度の選択（0.5〜2.0倍）。
struct SpeedMenu: View {
    @ObservedObject var player: PlaybackEngine

    var body: some View {
        Menu {
            ForEach(PlaybackSpeed.options, id: \.self) { value in
                Button { player.setSpeed(value) } label: {
                    if abs(player.speed - value) < 0.001 { Label(PlaybackSpeed.text(value), systemImage: "checkmark") } else { Text(PlaybackSpeed.text(value)) }
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "speedometer")
                Text(PlaybackSpeed.text(player.speed))
            }
            .font(.system(size: 13))
            .foregroundStyle(abs(player.speed - 1) < 0.001 ? Theme.muted : Theme.accent)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("再生速度")
        .accessibilityValue(PlaybackSpeed.text(player.speed))
    }
}

/// 動画ファイルから読み取った画質と映像の形式。
struct VideoQuality: Equatable {
    let height: Int
    let codec: String?

    var text: String { ["\(height)p", Self.codecName(codec)].compactMap { $0 }.joined(separator: "・") }

    static func codecName(_ codec: String?) -> String? {
        switch codec {
        case "hevc": return "HEVC"
        case "h264": return "H.264"
        default: return nil
        }
    }

    /// 画質の呼び名（720pなど）にする高さ。縦長の動画や、上下を切った横長の動画も、配信の画質と同じ呼び名にする。
    static func nominalHeight(width: Double, height: Double) -> Int {
        let long = max(abs(width), abs(height)), short = min(abs(width), abs(height))
        let value = max(short, long * 9 / 16)
        let standard = [360.0, 480, 720, 1080, 1440, 2160].first { abs($0 - value) <= $0 * 0.03 }
        return Int((standard ?? value).rounded())
    }

    static func load(_ file: URL) async -> VideoQuality? {
        let asset = AVURLAsset(url: file)
        defer { withExtendedLifetime(asset) {} }
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize), size.width > 0, size.height > 0 else { return nil }
        let codec = await MediaProcessor.videoCodec(of: file)
        return VideoQuality(height: nominalHeight(width: Double(size.width), height: Double(size.height)), codec: codec)
    }
}

/// いまの曲の動画の画質（再生速度の並び）。動画がない曲では出さない。
struct VideoQualityLabel: View {
    @ObservedObject var player: PlaybackEngine
    @State private var loaded: (file: URL, quality: VideoQuality)?

    var body: some View {
        let file = player.videoAvailable ? player.videoFile : nil
        Group {
            if let file, let loaded, loaded.file == file { // 曲が変わった直後に、前の曲の画質を出さない
                HStack(spacing: 6) {
                    Image(systemName: "film")
                    Text(loaded.quality.text)
                }
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
                .frame(minHeight: 44)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("動画の画質")
                .accessibilityValue(loaded.quality.text)
            } else {
                Color.clear.frame(width: 0, height: 44)
            }
        }
        .task(id: file) {
            guard let file, let quality = await VideoQuality.load(file), !Task.isCancelled else { return }
            loaded = (file, quality)
        }
    }
}

/// おやすみタイマーの入口（再生画面の操作の下）。時間か「この曲の終わりまで」を選ぶ。設定中は、残り時間を表示する。
struct SleepTimerMenu: View {
    @ObservedObject var timer: SleepTimer

    var body: some View {
        Menu {
            ForEach(SleepTimerRules.minutes, id: \.self) { minutes in
                Button("\(minutes)分") { timer.start(minutes: minutes) }
            }
            Button("この曲の終わりまで") { timer.startEndOfSong() }
            if timer.isOn {
                Divider()
                Button("解除", role: .destructive) { timer.cancel() }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: timer.isOn ? "moon.zzz.fill" : "moon.zzz")
                Text(label)
            }
            .font(.system(size: 13))
            .foregroundStyle(timer.isOn ? Theme.accent : Theme.muted)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("おやすみタイマー")
        .accessibilityValue(label)
    }

    private var label: String {
        switch timer.mode {
        case .off: return "おやすみタイマー"
        case .endOfSong: return "この曲の終わりまで"
        case .minutes:
            let total = Int(timer.remaining.rounded(.up))
            return String(format: "残り %d:%02d", total / 60, total % 60)
        }
    }
}
