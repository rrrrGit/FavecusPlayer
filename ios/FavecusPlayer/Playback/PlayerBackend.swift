import AVFoundation
import Foundation

/// 再生の道具（AVPlayer）の抽象。再生順や再生できる曲の判断は共通JS・PlaybackEngineが行い、ここは「1曲を鳴らす」だけ。
/// テストでは偽の実装に差し替える。
@MainActor
protocol PlayerBackend: AnyObject {
    var onEnded: (() -> Void)? { get set }
    var onFailed: ((String) -> Void)? { get set }
    var onTick: (() -> Void)? { get set }
    var position: Double { get }
    var duration: Double { get }
    var isPlaying: Bool { get }
    /// 音量（0〜1）。おやすみタイマーの終わりのフェードに使う。
    var volume: Float { get set }
    /// 曲ごとの音量の自動調整の倍率（0〜4。1＝そのまま）。実際の音量は、volume × gain。
    var gain: Float { get set }
    /// 再生速度（0.5〜2.0。1＝そのまま）。音の高さは変えない。
    var speed: Float { get set }
    func load(url: URL)
    func play()
    func pause()
    func seek(to seconds: Double)
    func stop()
    /// 動画を映すためのプレイヤー（映像を持たない道具・テストではnil）。
    var videoPlayer: AVPlayer? { get }
}

extension PlayerBackend {
    var videoPlayer: AVPlayer? { nil }
    var volume: Float {
        get { 1 }
        set {}
    }
    var gain: Float {
        get { 1 }
        set {}
    }
    var speed: Float {
        get { 1 }
        set {}
    }
}

@MainActor
final class AVPlayerBackend: PlayerBackend {
    var onEnded: (() -> Void)?
    var onFailed: ((String) -> Void)?
    var onTick: (() -> Void)?

    private let player = AVPlayer()
    var videoPlayer: AVPlayer? { player }
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var stallObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var failureReported = false
    /// 再生開始を要求している状態（読み込み完了・保留シーク完了・一時ストール復帰時の再開判定に使う）。
    private var wantsPlay = false
    /// item が readyToPlay になる前に要求されたシーク位置。未準備アイテムへの直接 seek による停止を防ぐ。
    private var pendingSeek: Double?
    private var seekingToPlay = false
    private var seekSerial = 0
    private var stallRecoveryCount = 0

    init() {
        // バックグラウンド・ロック中・PiP 終了後も再生が止まらないよう、音声継続ポリシーと待機設定を有効にする。
        player.automaticallyWaitsToMinimizeStalling = true
        player.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
        player.defaultRate = speed
        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main) { [weak self] _ in
            Task { @MainActor in self?.onTick?() }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor in self?.onTick?() }
        }
    }

    deinit {
        timeControlObservation?.invalidate()
        statusObservation?.invalidate()
        if let timeObserver { player.removeTimeObserver(timeObserver) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
    }

    private var fade: Float = 1
    private var levelGain: Float = 1
    private func applyVolume() { player.volume = fade * min(1, levelGain) }

    var volume: Float {
        get { fade }
        set { fade = max(0, min(1, newValue)); applyVolume() }
    }

    var gain: Float {
        get { levelGain }
        set {
            levelGain = max(0, min(4, newValue))
            applyVolume()
            guard let item = player.currentItem else { return }
            item.audioMix = nil
            let boost = levelGain
            guard boost > 1 else { return }
            Task { [weak self, weak item] in
                guard let item,
                      let track = try? await item.asset.loadTracks(withMediaType: .audio).first,
                      let self, self.player.currentItem === item, self.levelGain == boost else { return }
                let params = AVMutableAudioMixInputParameters(track: track)
                FPSetBoost(params, boost)
                let mix = AVMutableAudioMix()
                mix.inputParameters = [params]
                item.audioMix = mix
            }
        }
    }

    var position: Double {
        if let pendingSeek { return pendingSeek }
        let seconds = player.currentTime().seconds
        return seconds.isFinite && seconds >= 0 ? seconds : 0
    }

    var duration: Double {
        let seconds = player.currentItem?.duration.seconds ?? 0
        return seconds.isFinite && seconds > 0 ? seconds : 0
    }

    var isPlaying: Bool { ((pendingSeek != nil || seekingToPlay) && wantsPlay) || player.timeControlStatus != .paused || player.rate > 0 }

    func load(url: URL) {
        removeItemObservers()
        wantsPlay = false
        pendingSeek = nil
        seekingToPlay = false
        seekSerial += 1
        stallRecoveryCount = 0
        let item = AVPlayerItem(url: url)
        let itemId = ObjectIdentifier(item)
        item.audioTimePitchAlgorithm = .spectral // 速度を変えても、音の高さを変えない
        failureReported = false
        // 通知は、いま読み込んでいる曲（item）のものだけを扱う。差し替え前の古い通知で、新しい曲を送らない。
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
            let status = item.status
            let errorText = item.error.map { ErrorText.safe($0) }
            Task { @MainActor [weak self] in
                guard let self, let current = self.player.currentItem, ObjectIdentifier(current) == itemId else { return }
                switch status {
                case .failed:
                    self.wantsPlay = false
                    self.pendingSeek = nil
                    self.reportFailure(errorText ?? "再生できません。")
                case .readyToPlay:
                    if let target = self.pendingSeek {
                        self.pendingSeek = nil
                        self.applySeek(to: target, for: current, itemId: itemId)
                    } else if self.wantsPlay, self.player.timeControlStatus == .paused, self.player.rate == 0 {
                        self.startPlaybackIfWanted(for: current)
                    }
                default:
                    break
                }
                self.onTick?()
            }
        }
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let current = self.player.currentItem, ObjectIdentifier(current) == itemId else { return }
                self.wantsPlay = false
                self.pendingSeek = nil
                self.onEnded?()
            }
        }
        failObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main) { [weak self] notification in
            let error = notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            Task { @MainActor [weak self] in
                guard let self, let current = self.player.currentItem, ObjectIdentifier(current) == itemId else { return }
                self.wantsPlay = false
                self.pendingSeek = nil
                self.reportFailure(error.map { ErrorText.safe($0) } ?? "再生が途中で止まりました。")
            }
        }
        stallObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemPlaybackStalled, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let current = self.player.currentItem, ObjectIdentifier(current) == itemId else { return }
                guard self.wantsPlay, self.stallRecoveryCount < 3 else { return }
                self.stallRecoveryCount += 1
                self.startPlaybackIfWanted(for: current)
            }
        }
        player.replaceCurrentItem(with: item)
    }

    /// 再生速度。再生中なら、すぐ反映する。一時停止中は、次に再生するとき（defaultRate）から。
    var speed: Float = 1 {
        didSet {
            player.defaultRate = speed
            if player.rate > 0 { player.rate = speed }
        }
    }

    func play() {
        wantsPlay = true
        stallRecoveryCount = 0
        player.defaultRate = speed
        if let target = pendingSeek, let current = player.currentItem {
            if current.status == .readyToPlay {
                pendingSeek = nil
                applySeek(to: target, for: current, itemId: ObjectIdentifier(current))
            }
            return
        }
        player.play()
    }

    func pause() {
        wantsPlay = false
        pendingSeek = nil
        seekingToPlay = false
        seekSerial += 1
        player.pause()
    }

    func seek(to seconds: Double) {
        let clamped = max(0, seconds)
        guard let current = player.currentItem else { return }
        if current.status == .readyToPlay {
            pendingSeek = nil
            applySeek(to: clamped, for: current, itemId: ObjectIdentifier(current))
        } else {
            // readyToPlay 前の精密シークは AVPlayer の開始停止を招くため、準備完了後に適用する。
            pendingSeek = clamped
        }
    }

    func stop() {
        wantsPlay = false
        pendingSeek = nil
        seekingToPlay = false
        seekSerial += 1
        stallRecoveryCount = 0
        player.pause()
        removeItemObservers()
        player.replaceCurrentItem(with: nil)
    }

    private func startPlaybackIfWanted(for item: AVPlayerItem) {
        guard wantsPlay, player.currentItem === item else { return }
        player.defaultRate = speed
        player.play()
    }

    private func applySeek(to seconds: Double, for item: AVPlayerItem, itemId: ObjectIdentifier) {
        seekSerial += 1
        let serial = seekSerial
        seekingToPlay = wantsPlay
        let target = CMTime(seconds: max(0, seconds), preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, serial == self.seekSerial else { return }
                self.seekingToPlay = false
                guard finished, let current = self.player.currentItem, ObjectIdentifier(current) == itemId else { return }
                if self.wantsPlay, self.player.timeControlStatus == .paused {
                    self.startPlaybackIfWanted(for: current)
                }
                self.onTick?()
            }
        }
    }

    /// 同じ曲の失敗は1回だけ伝える（statusの失敗と再生途中の失敗の両方が届いても、二重に送らない）。
    private func reportFailure(_ reason: String) {
        guard !failureReported else { return }
        failureReported = true
        onFailed?(reason)
    }

    private func removeItemObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failObserver { NotificationCenter.default.removeObserver(failObserver) }
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        endObserver = nil
        failObserver = nil
        stallObserver = nil
    }
}
