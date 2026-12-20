import AVFoundation
import AVKit
import SwiftUI

// 動画の表示（向きの制限・最大化・映像の層）。MiniPlayerView.swift から分けたもの（動作は同じ）。

/// 画面の向きの制限（動画の最大化の間だけ横を許す）。AppDelegate が、この値を返す。
enum OrientationLock {
    nonisolated(unsafe) static var mask: UIInterfaceOrientationMask = .portrait

    /// 向きを切り替える（landscape＝最大化、portrait＝元に戻す）。許す向きを更新してから、その向きへ回す。
    @MainActor
    static func set(_ next: UIInterfaceOrientationMask) {
        mask = next
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else { return }
        var top = scene.keyWindow?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        top?.setNeedsUpdateOfSupportedInterfaceOrientations()
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: next)) { _ in }
    }
}

/// 動画の全画面（横画面）オーバーレイ：操作UI・シークバー・ダブルタップ/ピンチ拡大・下スワイプ縮小を担う。
/// 映像本体（VideoSurface）は FullPlayerView 側で1つだけ共有し、切り替え時のちらつきと位置ズレを防ぐ。
struct FullscreenVideoOverlay: View {
    @ObservedObject var player: PlaybackEngine
    @ObservedObject var progress: PlaybackProgress
    @ObservedObject var pip: PictureInPictureBridge
    @Binding var fillMode: Bool
    @Binding var dragOffset: CGFloat
    let onClose: () -> Void

    @State private var controlsVisible = true
    @State private var scrubbing: Double?
    @State private var hideTask: Task<Void, Never>?

    var body: some View {
        ZStack {
            // タップ（操作表示切替）・ダブルタップ（全体表示/画面いっぱい切替）の全面受け口
            Color.clear
                .contentShape(Rectangle())
                .ignoresSafeArea()
                .onTapGesture(count: 2) {
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { fillMode.toggle() }
                    scheduleAutoHide()
                }
                .onTapGesture(count: 1) {
                    withAnimation(.easeInOut(duration: 0.2)) { controlsVisible.toggle() }
                    if controlsVisible { scheduleAutoHide() } else { hideTask?.cancel() }
                }

            if controlsVisible {
                VStack(spacing: 0) {
                    // 上段：閉じる・曲名・全体表示/画面いっぱい切替
                    HStack(spacing: 12) {
                        Button { onClose() } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(Color.black.opacity(0.55)))
                        }
                        .accessibilityLabel("最大化を終わる")

                        if let title = player.current?.title, !title.isEmpty {
                            Text(title)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .shadow(color: .black.opacity(0.75), radius: 3, y: 1)
                        }
                        Spacer(minLength: 8)
                        if pip.isPossible {
                            Button {
                                pip.toggle()
                                scheduleAutoHide()
                            } label: {
                                Image(systemName: pip.isActive ? "pip.exit" : "pip.enter")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .background(Capsule().fill(Color.black.opacity(0.55)))
                                    .contentShape(Rectangle())
                            }
                            .accessibilityLabel(pip.isActive ? "ピクチャ・イン・ピクチャを終了" : "ピクチャ・イン・ピクチャで再生")
                        }
                        Button {
                            withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { fillMode.toggle() }
                            scheduleAutoHide()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: fillMode ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                                    .font(.system(size: 13, weight: .bold))
                            }
                            .foregroundStyle(.white)
                            .frame(minWidth: 44, minHeight: 44)
                            .background(Capsule().fill(Color.black.opacity(0.55)))
                            .contentShape(Rectangle())
                        }
                        .accessibilityLabel(fillMode ? "動画全体を表示" : "画面いっぱいに拡大")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.55).ignoresSafeArea(edges: [.horizontal, .top]))

                    Spacer()

                    // 中央：前曲・再生/一時停止・次曲
                    HStack(spacing: 36) {
                        Button {
                            player.previous()
                            scheduleAutoHide()
                        } label: {
                            Image(systemName: "backward.end.fill").font(.system(size: 24)).foregroundStyle(.white)
                                .frame(width: 56, height: 56).background(Circle().fill(Color.black.opacity(0.55)))
                        }
                        .accessibilityLabel("前の曲")
                        Button {
                            player.toggle()
                            scheduleAutoHide()
                        } label: {
                            Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 28)).foregroundStyle(.white)
                                .frame(width: 64, height: 64).background(Circle().fill(Color.black.opacity(0.6)))
                        }
                        .accessibilityLabel(player.isPlaying ? "一時停止" : "再生")
                        Button {
                            player.next()
                            scheduleAutoHide()
                        } label: {
                            Image(systemName: "forward.end.fill").font(.system(size: 24)).foregroundStyle(.white)
                                .frame(width: 56, height: 56).background(Circle().fill(Color.black.opacity(0.55)))
                        }
                        .accessibilityLabel("次の曲")
                    }

                    Spacer()

                    // 下段：シークバーと操作ヒント
                    VStack(spacing: 6) {
                        HStack(spacing: 10) {
                            Text(formatTime(scrubbing ?? progress.position))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(minWidth: 36, alignment: .leading)
                            Slider(
                                value: Binding(
                                    get: { scrubbing ?? min(progress.position, max(progress.duration, 1)) },
                                    set: { scrubbing = $0 }
                                ),
                                in: 0...max(progress.duration, 1)
                            ) { editing in
                                if editing {
                                    hideTask?.cancel()
                                } else if let value = scrubbing {
                                    player.seek(to: value)
                                    scrubbing = nil
                                    scheduleAutoHide()
                                }
                            }
                            .tint(Theme.accent)
                            Text(formatTime(progress.duration))
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.white.opacity(0.9))
                                .frame(minWidth: 36, alignment: .trailing)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Color.black.opacity(0.55).ignoresSafeArea(edges: [.horizontal, .bottom]))
                }
                .transition(.opacity)
            }
        }
        .gesture(
            DragGesture(minimumDistance: 20)
                .onChanged { value in
                    // 縦の動きが主のときだけ、下へ引く動きに映像を縮小追従させる
                    if abs(value.translation.height) > abs(value.translation.width) {
                        hideTask?.cancel()
                        dragOffset = max(0, value.translation.height)
                    }
                }
                .onEnded { value in
                    let vertical = abs(value.translation.height) > abs(value.translation.width)
                    if vertical && (value.translation.height > 90 || value.predictedEndTranslation.height > 160) {
                        onClose()
                    } else {
                        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) { dragOffset = 0 }
                        if controlsVisible { scheduleAutoHide() }
                    }
                }
        )
        .simultaneousGesture(
            MagnificationGesture()
                .onEnded { scale in
                    if scale > 1.12 && !fillMode {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { fillMode = true }
                    } else if scale < 0.88 && fillMode {
                        withAnimation(.spring(response: 0.28, dampingFraction: 0.85)) { fillMode = false }
                    }
                }
        )
        .onAppear { scheduleAutoHide() }
        .onChange(of: player.current?.entryId) { _ in scrubbing = nil }
        .onDisappear { hideTask?.cancel() }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            guard !Task.isCancelled, scrubbing == nil, dragOffset == 0 else { return }
            withAnimation(.easeInOut(duration: 0.25)) { controlsVisible = false }
        }
    }
}

/// SwiftUI 側（ボタン表示・トグル）と VideoSurface の AVPictureInPictureController を結ぶ橋渡し。
@MainActor
final class PictureInPictureBridge: ObservableObject {
    @Published var isPossible = false
    @Published var isActive = false
    @Published fileprivate(set) var restoreRequest = 0
    fileprivate weak var layerView: VideoSurface.LayerView?

    func toggle() {
        layerView?.togglePictureInPicture()
    }

    func stopIfActive() {
        layerView?.stopPictureInPicture()
    }
}

/// 動画の映像（AVPlayerのプレイヤー層＋Picture-in-Picture）。
struct VideoSurface: UIViewRepresentable {
    let player: AVPlayer?
    var videoGravity: AVLayerVideoGravity = .resizeAspect
    var pipBridge: PictureInPictureBridge? = nil
    /// PiP 終了時に音声を継続してよいか（明示的な一時停止・停止中でないか）を問い合わせる。
    var onShouldContinueAfterPiP: (() -> Bool)? = nil
    /// PiP を閉じた（×・画面閉じ・サムネイル切替等）ときに再生を継続させるコールバック。
    var onPiPStopContinuation: (() -> Void)? = nil
    /// PiP の有効状態変化をエンジンへ伝える（背面での PiP 中の曲送り維持に使う）。
    var onPiPActiveChanged: ((Bool) -> Void)? = nil

    final class LayerView: UIView, AVPictureInPictureControllerDelegate {
        weak var currentPlayer: AVPlayer?
        var isInBackground = UIApplication.shared.applicationState == .background
        var observers: [NSObjectProtocol] = []
        var onShouldContinueAfterPiP: (() -> Bool)?
        var onPiPStopContinuation: (() -> Void)?
        var onPiPActiveChanged: ((Bool) -> Void)?
        var now: () -> Date = { Date() }
        private var pipController: AVPictureInPictureController?
        private nonisolated(unsafe) var possibleObservation: NSKeyValueObservation?
        private nonisolated(unsafe) var timeControlObservation: NSKeyValueObservation?
        private var isPiPStarting = false
        private var resumeInlineOnActivation = false
        private var shouldContinueAfterPiPStop = false
        private var lastActivePlaybackAt: Date?

        private func resumeInlineIfNeeded() {
            guard resumeInlineOnActivation, UIApplication.shared.applicationState == .active else { return }
            if isPiPStarting { return } // 開始完了後に再判定
            resumeInlineOnActivation = false
            guard pipController?.isPictureInPictureActive == true, let player = currentPlayer else { return }
            detachTask?.cancel()
            playerLayer.player = player
            // アプリアイコン復帰で restoreUserInterface が呼ばれない場合もキュー等を閉じて映像を表示する。
            pipBridge?.restoreRequest &+= 1
            pipController?.stopPictureInPicture()
        }
        private nonisolated(unsafe) var detachTask: Task<Void, Never>?
        weak var pipBridge: PictureInPictureBridge?

        deinit {
            detachTask?.cancel()
            possibleObservation?.invalidate()
            timeControlObservation?.invalidate()
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }

        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer } // swiftlint:disable:this force_cast

        var isPiPActiveOrStarting: Bool {
            isPiPStarting || (pipController?.isPictureInPictureActive == true)
        }

        private func recordPlaybackActivity(oldStatus: AVPlayer.TimeControlStatus?, newStatus: AVPlayer.TimeControlStatus, rate: Float) {
            if newStatus != .paused || rate > 0 || (oldStatus != nil && oldStatus != .paused) {
                lastActivePlaybackAt = now()
            }
        }

        /// PiP を閉じる直前に再生中だったかを判定する。
        /// PiP 内の ⏸ ボタンやアプリ側の一時停止で既に止まっていた場合は再開しない。
        func shouldResumeWhenPiPStops() -> Bool {
            guard let player = currentPlayer, player.currentItem != nil else { return false }
            if let check = onShouldContinueAfterPiP, !check() { return false }
            if player.timeControlStatus != .paused || player.rate > 0 { return true }
            if let lastActive = lastActivePlaybackAt, now().timeIntervalSince(lastActive) <= 0.6 { return true }
            return false
        }

        func updatePlayer(_ player: AVPlayer?) {
            if currentPlayer !== player {
                timeControlObservation?.invalidate()
                timeControlObservation = nil
                lastActivePlaybackAt = nil
                currentPlayer = player
                if let player {
                    if player.timeControlStatus != .paused || player.rate > 0 {
                        lastActivePlaybackAt = now()
                    }
                    timeControlObservation = player.observe(\.timeControlStatus, options: [.old, .new]) { [weak self] observed, change in
                        let oldStatus = change.oldValue
                        let newStatus = change.newValue ?? observed.timeControlStatus
                        let rate = observed.rate
                        if Thread.isMainThread {
                            MainActor.assumeIsolated {
                                self?.recordPlaybackActivity(oldStatus: oldStatus, newStatus: newStatus, rate: rate)
                            }
                        } else {
                            Task { @MainActor [weak self] in
                                self?.recordPlaybackActivity(oldStatus: oldStatus, newStatus: newStatus, rate: rate)
                            }
                        }
                    }
                }
            }
            if !isInBackground || isPiPActiveOrStarting {
                if playerLayer.player !== player { playerLayer.player = player }
            }
            if player != nil, pipBridge != nil {
                setupPictureInPictureIfNeeded()
            }
        }

        func setupPictureInPictureIfNeeded() {
            guard pipController == nil, AVPictureInPictureController.isPictureInPictureSupported() else {
                syncBridgeState()
                return
            }
            guard let controller = AVPictureInPictureController(playerLayer: playerLayer) else { return }
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            pipController = controller
            possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor in self?.syncBridgeState() }
            }
            syncBridgeState()
        }

        func togglePictureInPicture() {
            setupPictureInPictureIfNeeded()
            guard let pipController else { return }
            if pipController.isPictureInPictureActive {
                pipController.stopPictureInPicture()
            } else if pipController.isPictureInPicturePossible {
                isPiPStarting = true
                pipController.startPictureInPicture()
            }
        }

        func stopPictureInPicture() {
            let wasActiveOrStarting = isPiPActiveOrStarting
            let shouldContinue = wasActiveOrStarting && shouldResumeWhenPiPStops()
            if shouldContinue {
                shouldContinueAfterPiPStop = true
                // SwiftUI が直後に VideoSurface を破棄しても、エンジン側で遅延一時停止から継続再生を守る。
                onPiPStopContinuation?()
            }
            if pipController?.isPictureInPictureActive == true {
                pipController?.stopPictureInPicture()
            }
            isPiPStarting = false
            syncBridgeState()
        }

        func handleWillStopPictureInPicture() {
            shouldContinueAfterPiPStop = shouldResumeWhenPiPStops()
        }

        func handleDidStopPictureInPicture() {
            let shouldContinue = shouldContinueAfterPiPStop || shouldResumeWhenPiPStops()
            shouldContinueAfterPiPStop = false
            isPiPStarting = false
            resumeInlineOnActivation = false
            // 背面（ホーム画面・他アプリ）で PiP を閉じたときは、映像の層を外してから音声再生を継続する。
            playerLayer.player = isInBackground ? nil : currentPlayer
            syncBridgeState()
            if shouldContinue {
                onPiPStopContinuation?()
            }
        }

        private func syncBridgeState() {
            let possible = pipController?.isPictureInPicturePossible == true || pipController?.isPictureInPictureActive == true
            let active = pipController?.isPictureInPictureActive == true
            onPiPActiveChanged?(active)
            guard let pipBridge else { return }
            if pipBridge.isPossible != possible { pipBridge.isPossible = possible }
            if pipBridge.isActive != active { pipBridge.isActive = active }
        }

        func observeApplicationState() {
            guard observers.isEmpty else { return }
            let center = NotificationCenter.default
            observers = [
                center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    self.isInBackground = true
                    self.resumeInlineOnActivation = true
                    self.detachTask?.cancel()
                    // PiP が有効なときは自動 PiP 開始を妨げないよう一瞬待ってから、PiP に入らなかった場合（画面ロック等）だけ層を外す
                    if self.pipController != nil {
                        if self.isPiPActiveOrStarting { return }
                        self.detachTask = Task { @MainActor [weak self] in
                            try? await Task.sleep(nanoseconds: 350_000_000)
                            guard let self, !Task.isCancelled, self.isInBackground, !self.isPiPActiveOrStarting else { return }
                            self.playerLayer.player = nil
                        }
                    } else {
                        self.playerLayer.player = nil
                    }
                },
                center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                    guard let self else { return }
                    self.detachTask?.cancel()
                    self.isInBackground = false
                    self.playerLayer.player = self.currentPlayer
                },
                center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                    Task { @MainActor in self?.resumeInlineIfNeeded() }
                }
            ]
        }

        // MARK: AVPictureInPictureControllerDelegate

        nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            Task { @MainActor in
                self.isPiPStarting = true
                self.shouldContinueAfterPiPStop = false
                self.detachTask?.cancel()
                if self.playerLayer.player !== self.currentPlayer { self.playerLayer.player = self.currentPlayer }
                self.syncBridgeState()
            }
        }

        nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            Task { @MainActor in
                self.isPiPStarting = false
                self.resumeInlineIfNeeded()
                self.syncBridgeState()
            }
        }

        nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
            Task { @MainActor in
                self.isPiPStarting = false
                self.resumeInlineOnActivation = false
                self.shouldContinueAfterPiPStop = false
                if self.isInBackground { self.playerLayer.player = nil }
                self.syncBridgeState()
            }
        }

        nonisolated func pictureInPictureControllerWillStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.handleWillStopPictureInPicture() }
            } else {
                Task { @MainActor in self.handleWillStopPictureInPicture() }
            }
        }

        nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            if Thread.isMainThread {
                MainActor.assumeIsolated { self.handleDidStopPictureInPicture() }
            } else {
                Task { @MainActor in self.handleDidStopPictureInPicture() }
            }
        }

        nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
            Task { @MainActor in
                guard let bridge = self.pipBridge, bridge.layerView === self, self.currentPlayer != nil else {
                    completionHandler(false)
                    return
                }
                self.detachTask?.cancel()
                self.resumeInlineOnActivation = false
                self.isInBackground = false
                self.playerLayer.player = self.currentPlayer
                bridge.restoreRequest &+= 1
                OpenPlayer.request()
                await Task.yield()
                self.setNeedsLayout()
                self.layoutIfNeeded()
                completionHandler(self.window != nil && self.playerLayer.player != nil)
            }
        }
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.backgroundColor = .black
        view.playerLayer.videoGravity = videoGravity
        view.pipBridge = pipBridge
        view.onShouldContinueAfterPiP = onShouldContinueAfterPiP
        view.onPiPStopContinuation = onPiPStopContinuation
        view.onPiPActiveChanged = onPiPActiveChanged
        pipBridge?.layerView = view
        view.updatePlayer(player)
        // 画面が見えなくなる間（ロック等）は、PiP 中を除き映像の層をプレイヤーから外す（音声の背面再生を保つため）。
        view.observeApplicationState()
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        view.pipBridge = pipBridge
        view.onShouldContinueAfterPiP = onShouldContinueAfterPiP
        view.onPiPStopContinuation = onPiPStopContinuation
        view.onPiPActiveChanged = onPiPActiveChanged
        pipBridge?.layerView = view
        if view.playerLayer.videoGravity != videoGravity {
            view.playerLayer.videoGravity = videoGravity
        }
        view.updatePlayer(player)
    }
}
