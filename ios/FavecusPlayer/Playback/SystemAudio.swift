import AVFoundation
import Foundation
import MediaPlayer

/// OSとの連携：オーディオセッション（バックグラウンド再生）、割り込み、ロック画面・コントロールセンターの操作と表示。
/// 実機のロック画面・イヤホン・他アプリの割り込みでの動作は、シミュレーターでは確認できない（実機で確認する項目）。
@MainActor
protocol SystemAudioHooks: AnyObject {
    func activate()
    func update(title: String?, subtitle: String?, position: Double, duration: Double, playing: Bool, artwork: UIImage?, rate: Double, favorite: Bool?)
    func clear()
}

/// エンジンが提供する、OSからの操作の受け口。
@MainActor
protocol PlaybackControls: AnyObject {
    func resume()
    func pause()
    func toggle()
    func next()
    func previous()
    func seek(to seconds: Double)
    func toggleFavorite()
    var isPlayingNow: Bool { get }
}

@MainActor
final class SystemAudio: SystemAudioHooks {
    private weak var controls: PlaybackControls?
    private var resumeAfterInterruption = false
    private var observers: [NSObjectProtocol] = []
    private nonisolated(unsafe) var commandTargets: [(MPRemoteCommand, Any)] = []
    private var configured = false

    init(controls: PlaybackControls) {
        self.controls = controls
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] notification in
            let type = (notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init(rawValue:))
            let reason = (notification.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt).flatMap(AVAudioSession.InterruptionReason.init(rawValue:))
            let suspended = reason == .appWasSuspended
            Task { @MainActor in self?.interruption(type: type, options: options, wasSuspended: suspended) }
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] notification in
            let reason = (notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt).flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
            let previous = notification.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
            // イヤホン・Bluetoothなどが外れたときだけ、そのまま鳴らさず一時停止する（スピーカーへ切り替わる場合の標準的な動作）。
            let external: Set<AVAudioSession.Port> = [.headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio, .airPlay, .carAudio]
            let wasExternal = previous?.outputs.contains { external.contains($0.portType) } ?? false
            Task { @MainActor in
                if reason == .oldDeviceUnavailable, wasExternal { self?.controls?.pause() }
            }
        })
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for (command, target) in commandTargets { command.removeTarget(target) }
    }

    func activate() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
        } catch {
            // 再生自体は続ける（シミュレーターや一部の環境では失敗することがある）。
        }
        configureCommands()
    }

    private func interruption(type: AVAudioSession.InterruptionType?, options: AVAudioSession.InterruptionOptions?, wasSuspended: Bool) {
        switch type {
        case .began:
            // 再生中だったときだけ、終わったあとに再開する（利用者が止めていた曲を勝手に鳴らさない）。
            resumeAfterInterruption = !wasSuspended && controls?.isPlayingNow == true
            controls?.pause()
        case .ended:
            if resumeAfterInterruption, options?.contains(.shouldResume) == true { controls?.resume() }
            resumeAfterInterruption = false
        default:
            break
        }
    }

    private func configureCommands() {
        guard !configured else { return }
        configured = true
        let commands = MPRemoteCommandCenter.shared()
        commands.likeCommand.localizedTitle = "お気に入り"
        commands.likeCommand.localizedShortTitle = "お気に入り"
        commands.likeCommand.isEnabled = false
        commandTargets = [
            (commands.playCommand, commands.playCommand.addTarget { [weak self] _ in self.map { $0.run { $0.resume() } } ?? .commandFailed }),
            (commands.pauseCommand, commands.pauseCommand.addTarget { [weak self] _ in self.map { $0.run { $0.pause() } } ?? .commandFailed }),
            (commands.togglePlayPauseCommand, commands.togglePlayPauseCommand.addTarget { [weak self] _ in self.map { $0.run { $0.toggle() } } ?? .commandFailed }),
            (commands.nextTrackCommand, commands.nextTrackCommand.addTarget { [weak self] _ in self.map { $0.run { $0.next() } } ?? .commandFailed }),
            (commands.previousTrackCommand, commands.previousTrackCommand.addTarget { [weak self] _ in self.map { $0.run { $0.previous() } } ?? .commandFailed }),
            (commands.likeCommand, commands.likeCommand.addTarget { [weak self] _ in self.map { $0.run { $0.toggleFavorite() } } ?? .commandFailed }),
            (commands.changePlaybackPositionCommand, commands.changePlaybackPositionCommand.addTarget { [weak self] event in
                guard let self, let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
                let position = event.positionTime
                return self.run { $0.seek(to: position) }
            })
        ]
    }

    /// リモートコマンドはメインスレッドで呼ばれる前提（MPRemoteCommandCenterの既定）。メインアクター上の操作へ橋渡しする。
    private nonisolated func run(_ action: @escaping @MainActor (PlaybackControls) -> Void) -> MPRemoteCommandHandlerStatus {
        Task { @MainActor in
            if let controls = self.controls { action(controls) }
        }
        return .success
    }

    /// ロック画面・コントロールセンターの表示。サムネイル（動画の場面）があれば、アートワークとして出す。
    private var artworkSource: UIImage?
    private var artworkItem: MPMediaItemArtwork?

    func update(title: String?, subtitle: String?, position: Double, duration: Double, playing: Bool, artwork: UIImage?, rate: Double, favorite: Bool?) {
        guard let title else { artworkSource = nil; artworkItem = nil; clear(); return }
        if artwork !== artworkSource {
            artworkSource = artwork
            // 要求の処理はメインスレッド以外で呼ばれるため、画像そのものを持たせる（画面の部品には触れない）
            artworkItem = artwork.map { image in MPMediaItemArtwork(boundsSize: image.size) { _ in image } }
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position,
            MPNowPlayingInfoPropertyPlaybackRate: playing ? rate : 0.0
        ]
        if let subtitle, !subtitle.isEmpty {
            // ロック画面の曲名の下（2行目）にプレイリスト名を表示する
            info[MPMediaItemPropertyArtist] = subtitle
        }
        if let artworkItem { info[MPMediaItemPropertyArtwork] = artworkItem }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info

        let like = MPRemoteCommandCenter.shared().likeCommand
        let enabled = favorite != nil
        let active = favorite ?? false
        if like.isEnabled != enabled { like.isEnabled = enabled }
        if like.isActive != active { like.isActive = active }
    }

    func clear() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        let like = MPRemoteCommandCenter.shared().likeCommand
        like.isEnabled = false
        like.isActive = false
    }
}
