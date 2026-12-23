import AVFoundation
import SwiftUI

// 再生画面・曲のメニュー・再生キュー。MiniPlayerView.swift から分けたもの（動作は同じ）。

/// 再生画面：サムネイルと動画を切り替えられる黒い枠（動画は上下に黒い余白が出る）、曲名、再生位置、操作（シャッフル・前へ・再生/一時停止・次へ・リピート）。
/// 動画に切り替えられるのは、保存済みのBilibili動画、または映像のあるローカルファイル。
struct FullPlayerView: View {
    @ObservedObject var player: PlaybackEngine
    @ObservedObject private var artwork: ArtworkStore
    let services: Services
    @Binding var isPresented: Bool
    @State private var hint: String?
    @State private var location: [PlaybackEngine.LocationItem] = []
    @State private var maximized = false
    @State private var transitionBackdrop = false
    @State private var videoFillMode = false
    @State private var fullscreenDragOffset: CGFloat = 0
    @State private var mediaSlotFrame: CGRect = .zero
    @State private var transitionTask: Task<Void, Never>?
    @State private var queueOpen = false
    @StateObject private var pip = PictureInPictureBridge()
    /// シャッフル・リピートを切り替えた直後だけ、状態の文字を出す。
    @State private var toggleNote: String?
    @State private var toggleNoteTask: Task<Void, Never>?
    /// 所在の名前・曲名を押したとき：プレイリストの階層（ホームから）と、曲のID（曲の位置まで移動するとき）。再生画面を閉じて、ライブラリで表示する。
    let reveal: (_ chain: [String], _ entryId: String?) -> Void

    init(player: PlaybackEngine, services: Services, isPresented: Binding<Bool>, reveal: @escaping (_ chain: [String], _ entryId: String?) -> Void = { _, _ in }) {
        self.player = player
        self.services = services
        self.reveal = reveal
        _isPresented = isPresented
        _artwork = ObservedObject(wrappedValue: services.artwork)
    }

    private var title: String { player.current?.title ?? "" }
    private var image: UIImage? {
        _ = artwork.revision
        return player.current.flatMap { artwork.image(for: services.downloads?.entryKeys[$0.entryId]) }
    }

    private var fullscreenDragProgress: CGFloat {
        maximized ? min(1, max(0, fullscreenDragOffset / 240)) : 0
    }

    var body: some View {
        ZStack {
            // 1. 通常プレイヤー画面（画面サイズ内へ収め、全画面・回転中は隠して横向き崩れを見せない）
            GeometryReader { geo in
                let width = geo.size.width
                let compactHeight = geo.size.height < 700
                VStack(spacing: 0) {
                    topBar
                    if queueOpen {
                        compactHeader
                    } else {
                        Spacer(minLength: compactHeight ? 6 : 10)
                        media(width: width, maxHeight: compactHeight ? min(width * 0.6, geo.size.height * 0.34, CGFloat(240)) : min(width * 0.72, CGFloat(320)))
                        // 曲名・所在は、映像のすぐ下へ。操作（再生位置・ボタン）は、下へ寄せる
                        titleBlock
                            .padding(.horizontal, 20)
                            .padding(.top, compactHeight ? 10 : 16)
                        Spacer(minLength: compactHeight ? 10 : 20)
                    }
                    VStack(spacing: compactHeight ? 12 : 18) {
                        PlayerSeekBar(progress: player.progress, entryId: player.current?.entryId) { value in
                            player.seek(to: value)
                        }
                        controls
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, queueOpen ? 10 : 0)
                    if queueOpen {
                        QueuePanel(player: player, services: services, close: { withAnimation(.easeInOut(duration: 0.3)) { queueOpen = false } })
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        queueHandle
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .clipped()
            }
            .background(
                LinearGradient(colors: [Color(hex: 0x1B1E2A), Theme.background], startPoint: .top, endPoint: .center).ignoresSafeArea()
            )
            .opacity(maximized || transitionBackdrop ? 0 : 1)
            .allowsHitTesting(!maximized && !transitionBackdrop)

            // 2. 全画面・回転中の黒背景（縦向きへ戻る途中も維持し、裏の崩れたUIを隠す）
            if maximized || transitionBackdrop {
                Color.black
                    .ignoresSafeArea()
                    .opacity(1 - fullscreenDragProgress * 0.45)
                    .allowsHitTesting(false)
            }

            // 3. 通常画面と全画面で共有する単一の映像レイヤー（画面全体100%座標系で配置）
            if player.videoMode {
                sharedVideoLayer.opacity(queueOpen ? 0 : 1).allowsHitTesting(!queueOpen)
            }

            // 4. 全画面オーバーレイ（操作UI・シークバー・下スワイプ・ダブルタップ/ピンチ拡大）
            if maximized {
                FullscreenVideoOverlay(
                    player: player,
                    progress: player.progress,
                    pip: pip,
                    fillMode: $videoFillMode,
                    dragOffset: $fullscreenDragOffset,
                    onClose: { exitFullscreen() }
                )
                .preferredColorScheme(.dark)
                .transition(.opacity)
                .zIndex(2)
            }
        }
        .onPreferenceChange(MediaSlotFrameKey.self) { frame in
            // 縦向き通常表示中の枠だけを記憶し、横向き回転中の値は採用しない
            if !maximized && !transitionBackdrop && frame.width > 0 && frame.height > 0 {
                mediaSlotFrame = frame
            }
        }
        .onChange(of: pip.restoreRequest) { _ in
            queueOpen = false
            fullscreenDragOffset = 0
            exitFullscreen()
        }
        .saveNotice(services.downloads)
        .statusBarHidden(maximized)
        .persistentSystemOverlays(maximized ? .hidden : .automatic)
        .onChange(of: player.videoMode) { on in
            hint = nil // 切り替えたら、「動画を保存していません」の表示は消す
            if !on {
                pip.stopIfActive()
                player.isPictureInPictureActive = false
                exitFullscreen()
            } // 動画でなくなったら（曲が変わった・失敗した）、PiP・最大化を閉じる
        }
        .onChange(of: player.current?.entryId) { _ in hint = nil } // 曲が変わったら、前の曲の表示状態を消す
        .onDisappear {
            transitionTask?.cancel()
            toggleNoteTask?.cancel()
            pip.stopIfActive()
            player.isPictureInPictureActive = false
            if maximized || transitionBackdrop { OrientationLock.set(.portrait) }
        }
        .task(id: (player.current?.entryId ?? "") + "/" + (player.current?.playlistId ?? "")) { location = await player.location() }
        .alert("お知らせ", isPresented: Binding(get: { isPresented && player.message != nil }, set: { if !$0 && isPresented { player.message = nil } })) {
            Button("コピー") { Clipboard.copy(player.message ?? ""); player.message = nil }
            Button("閉じる", role: .cancel) { player.message = nil }
        } message: {
            Text(player.message ?? "")
        }
    }

    /// 通常表示枠と横全画面（画面100%）の間を1つの VideoSurface で滑らかに往復する。
    private var sharedVideoLayer: some View {
        GeometryReader { fullGeo in
            let fullFrame = fullGeo.frame(in: .global)
            let fallbackHeight = min(fullGeo.size.width * 0.72, 320)
            let slotReady = mediaSlotFrame.width > 0 && mediaSlotFrame.height > 0
            let targetWidth = maximized ? fullGeo.size.width : (slotReady ? mediaSlotFrame.width : fullGeo.size.width)
            let targetHeight = maximized ? fullGeo.size.height : (slotReady ? mediaSlotFrame.height : fallbackHeight)
            let targetX = maximized ? fullGeo.size.width / 2 : (slotReady ? (mediaSlotFrame.midX - fullFrame.minX) : fullGeo.size.width / 2)
            let targetY = maximized ? fullGeo.size.height / 2 : (slotReady ? (mediaSlotFrame.midY - fullFrame.minY) : fullGeo.size.height * 0.34)
            let dragProgress = fullscreenDragProgress
            let dragScale = 1 - dragProgress * 0.22
            let dragCorner = dragProgress * 20

            ZStack(alignment: .bottomTrailing) {
                VideoSurface(
                    player: player.videoPlayer,
                    videoGravity: maximized && videoFillMode ? .resizeAspectFill : .resizeAspect,
                    pipBridge: pip,
                    onShouldContinueAfterPiP: { [weak player] in
                        player?.canContinueAfterPiPStop == true
                    },
                    onPiPStopContinuation: { [weak player] in
                        player?.continuePlaybackAfterPiPStop()
                    },
                    onPiPActiveChanged: { [weak player] active in
                        player?.isPictureInPictureActive = active
                    }
                )
                .allowsHitTesting(false)

                if !maximized && !transitionBackdrop {
                    HStack(spacing: 6) {
                        if pip.isPossible {
                            Button { pip.toggle() } label: {
                                Image(systemName: pip.isActive ? "pip.exit" : "pip.enter")
                                    .font(.system(size: 14, weight: .bold))
                                    .foregroundStyle(.white)
                                    .frame(width: 44, height: 44)
                                    .background(Circle().fill(Color.black.opacity(0.55)))
                            }
                            .accessibilityLabel(pip.isActive ? "ピクチャ・イン・ピクチャを終了" : "ピクチャ・イン・ピクチャで再生")
                        }
                        Button { enterFullscreen() } label: {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 44, height: 44)
                                .background(Circle().fill(Color.black.opacity(0.55)))
                        }
                        .accessibilityLabel("動画を最大化")
                    }
                    .padding(6)
                }
            }
            .frame(width: targetWidth, height: targetHeight)
            .clipShape(RoundedRectangle(cornerRadius: dragCorner, style: .continuous))
            .scaleEffect(dragScale)
            .offset(y: maximized ? fullscreenDragOffset * 0.75 : 0)
            .position(x: targetX, y: targetY)
        }
        .ignoresSafeArea()
        .zIndex(1)
    }

    private func enterFullscreen() {
        guard !maximized else { return }
        transitionTask?.cancel()
        fullscreenDragOffset = 0
        transitionBackdrop = true
        OrientationLock.set(.landscape)
        withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
            maximized = true
        }
    }

    private func exitFullscreen() {
        guard maximized || transitionBackdrop else { return }
        transitionTask?.cancel()
        // 黒背景を維持したまま即座に縦回転を始め、横向きで崩れた縦UIを一瞬も見せない
        transitionBackdrop = true
        OrientationLock.set(.portrait)
        withAnimation(.spring(response: 0.36, dampingFraction: 0.88)) {
            maximized = false
            fullscreenDragOffset = 0
            videoFillMode = false
        }
        transitionTask = Task {
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) {
                transitionBackdrop = false
            }
        }
    }

    /// 曲名（少し大きく）と、その下に所在（ホーム ＞ 親 ＞ 子…）を小さく。名前を押すと、そのプレイリストを、曲名を押すと、曲の位置を、ライブラリで表示する。
    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .center, spacing: 2) {
                Button { if !location.isEmpty { reveal(location.map(\.id), player.current?.entryId) } } label: {
                    Text(title.isEmpty ? "（再生していません）" : title).font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.text).lineLimit(2).multilineTextAlignment(.leading)
                }
                .buttonStyle(.plain)
                .accessibilityHint("ライブラリで、この曲の位置を表示します")
                FavoriteToggle(player: player) // 曲名の後ろ（マークだけ）
                Spacer(minLength: 0)
            }
            if !location.isEmpty { locationLine }
            if let hint { Text(hint).font(.system(size: 12)).foregroundStyle(Theme.warning) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var locationLine: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                Text("ホーム").font(.system(size: 12)).foregroundStyle(Theme.faint)
                ForEach(Array(location.enumerated()), id: \.element.id) { index, item in
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .bold)).foregroundStyle(Theme.faint)
                    Button { reveal(Array(location.prefix(index + 1)).map(\.id), nil) } label: {
                        Text(item.name).font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("ライブラリで、このプレイリストを表示します")
                }
            }
        }
    }

    /// 再生キューを開いている間の、上の小さな曲の表示（画像・曲名・所在）。
    /// 映像レイヤーは sharedVideoLayer の単一 VideoSurface を維持し、二重マウントによる PiP 阻害を防ぐ。
    private var compactHeader: some View {
        let thumb = player.current.flatMap { artwork.thumbnailImage(for: services.downloads?.entryKeys[$0.entryId]) } ?? image
        return HStack(spacing: 12) {
            ZStack {
                Color.black
                if let thumb { Image(uiImage: thumb).resizable().scaledToFit() }
                else { Image(systemName: "music.note").foregroundStyle(Color(hex: 0x50586F)) }
                if player.videoMode {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Image(systemName: "play.rectangle.fill")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.white)
                                .padding(3)
                                .background(RoundedRectangle(cornerRadius: 3).fill(Color.black.opacity(0.65)))
                                .padding(3)
                        }
                    }
                }
            }
            .frame(width: 96, height: 54).clipShape(RoundedRectangle(cornerRadius: 6))
            VStack(alignment: .leading, spacing: 2) {
                Text(title.isEmpty ? "（再生していません）" : title).font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.text).lineLimit(2)
                if let last = location.last { Text(last.name).font(.system(size: 11)).foregroundStyle(Theme.muted).lineLimit(1) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20).padding(.top, 8)
        .transition(.opacity)
    }

    /// 下の「再生キュー」の取っ手：押す、または上へ引くと、キューが開く。次の曲の名前も、ここに出す。
    private var queueHandle: some View {
        Button { withAnimation(.easeInOut(duration: 0.3)) { queueOpen = true } } label: {
            VStack(spacing: 6) {
                Capsule().fill(Theme.faint).frame(width: 36, height: 4)
                HStack(spacing: 6) {
                    Image(systemName: "chevron.up").font(.system(size: 11, weight: .bold))
                    Text(player.upcoming.first.map { "次：" + ($0.title.isEmpty ? "（無題）" : $0.title) } ?? "再生キュー").font(.system(size: 13, weight: .semibold)).lineLimit(1)
                }
                .foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity).padding(.top, 14).padding(.bottom, 10).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("再生キューを開く")
        .gesture(DragGesture(minimumDistance: 20).onEnded { value in
            if value.translation.height < -30 { withAnimation(.easeInOut(duration: 0.3)) { queueOpen = true } }
        })
        .padding(.bottom, 6)
    }

    private var topBar: some View {
        HStack {
            Button { isPresented = false } label: { Image(systemName: "chevron.down").font(.title3.weight(.semibold)).frame(width: 44, height: 44) }
                .accessibilityLabel("閉じる")
            Spacer()
            modeSwitch
            Spacer()
            // 三点リーダーは、サムネイル／動画の切り替えと同じ高さ（同じ行の中央）の右端
            if let entry = player.currentEntry, let downloads = services.downloads {
                CurrentSongMenu(entry: entry, downloads: downloads, image: image, canReveal: !location.isEmpty) { reveal(location.map(\.id), entry.id) }
            } else {
                Color.clear.frame(width: 44, height: 44)
            }
        }
        .frame(height: 44)
        .padding(.horizontal, 8)
    }

    /// サムネイル／動画の切り替え（PC版と同じ）。動画がない曲では、動画の側を薄くして、理由を出す。
    private var modeSwitch: some View {
        HStack(spacing: 0) {
            segment(icon: "photo", label: "サムネイル", selected: !player.videoMode, enabled: true) { player.setVideoMode(false); hint = nil }
            segment(icon: "play.rectangle.fill", label: "動画", selected: player.videoMode, enabled: player.videoAvailable) {
                if player.videoAvailable { player.setVideoMode(true); hint = nil } else { hint = "この曲は動画を保存していません。曲の「…」から「動画を保存」すると、動画を表示できます。" }
            }
        }
        .padding(3)
        .background(Capsule().fill(Theme.control))
        .overlay(Capsule().stroke(Theme.controlLine, lineWidth: 1))
    }

    private func segment(icon: String, label: String, selected: Bool, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon).font(.system(size: 12))
                Text(label).font(.system(size: 12, weight: .semibold))
            }
            .foregroundStyle(selected ? Theme.accentText : (enabled ? Theme.text : Theme.faint))
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(Capsule().fill(selected ? Theme.accent : Color.clear))
        }
        .buttonStyle(.plain)
    }

    /// 黒い枠（サムネイルも動画も、枠の中に収める。上下・左右に黒い余白が出てよい）。
    private func media(width: CGFloat, maxHeight: CGFloat) -> some View {
        ZStack {
            Color.black
            if player.videoMode {
                // 映像本体はルートの sharedVideoLayer で1つだけ描画するため、ここは位置とサイズの枠だけを担う
                Color.clear
            } else if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "music.note").font(.system(size: 54)).foregroundStyle(Color(hex: 0x50586F))
            }
        }
        .frame(width: width, height: maxHeight)
        .clipped()
        .background(
            GeometryReader { proxy in
                Color.clear.preference(key: MediaSlotFrameKey.self, value: proxy.frame(in: .global))
            }
        )
    }

    /// 有効なシャッフル・リピートは、丸く塗る（無効は、塗らず、灰色）。色が見えにくくても、塗りの有無で分かる。
    private func toggleIcon(_ name: String, on: Bool) -> some View {
        Image(systemName: name)
            .foregroundStyle(on ? Theme.accentText : Theme.muted)
            .frame(width: 44, height: 44)
            .background(Circle().fill(on ? Theme.accent : Color.clear))
    }

    private func flash(_ text: String) {
        toggleNote = text
        toggleNoteTask?.cancel()
        toggleNoteTask = Task {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if !Task.isCancelled { toggleNote = nil }
        }
    }

    private var controls: some View {
        VStack(spacing: 4) {
            controlRow
            Text(toggleNote ?? " ").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.accent).frame(height: 14)
            HStack(spacing: 18) {
                SleepTimerMenu(timer: player.sleepTimer)
                SpeedMenu(player: player)
                if player.videoAvailable { VideoQualityLabel(player: player) }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
    }

    private var controlRow: some View {
        HStack(spacing: 0) {
            Button { player.setShuffle(!player.shuffle); flash(player.shuffle ? "シャッフル：オン" : "シャッフル：オフ") } label: { toggleIcon("shuffle", on: player.shuffle) }
                .accessibilityLabel(player.shuffle ? "シャッフル（オン）" : "シャッフル（オフ）")
            Spacer(minLength: 4)
            Button { player.previous() } label: { Image(systemName: "backward.end.fill").font(.title).frame(width: 44, height: 44) }
                .accessibilityLabel("前の曲")
            Spacer(minLength: 4)
            Button { player.toggle() } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill").font(.system(size: 28)).foregroundStyle(Theme.accentText)
                    .frame(width: 68, height: 68).background(Circle().fill(Theme.mainControl))
            }
            .accessibilityLabel(player.isPlaying ? "一時停止" : "再生")
            Spacer(minLength: 4)
            Button { player.next() } label: { Image(systemName: "forward.end.fill").font(.title).frame(width: 44, height: 44) }
                .accessibilityLabel("次の曲")
            Spacer(minLength: 4)
            Button { cycleRepeat(); flash(player.repeatMode == .off ? "リピート：オフ" : player.repeatMode == .all ? "リピート：全曲" : "リピート：1曲") } label: {
                toggleIcon(player.repeatMode == .one ? "repeat.1" : "repeat", on: player.repeatMode != .off)
            }
            .accessibilityLabel(player.repeatMode == .off ? "リピート（オフ）" : player.repeatMode == .all ? "リピート（全曲）" : "リピート（1曲）")
        }
        .frame(maxWidth: 360)
        .font(.title3)
        .foregroundStyle(Theme.text)
        .buttonStyle(.plain)
    }

    private func cycleRepeat() {
        switch player.repeatMode {
        case .off: player.repeatMode = .all
        case .all: player.repeatMode = .one
        case .one: player.repeatMode = .off
        }
    }
}

/// 再生画面の右上の「…」：曲の行の「…」と同じ操作の画面で、保存・削除と、ライブラリでの位置の表示を選ぶ。
struct CurrentSongMenu: View {
    let entry: EntryItem
    @ObservedObject var downloads: DownloadService
    let image: UIImage?
    let canReveal: Bool
    let reveal: () -> Void
    @State private var showActions = false
    @State private var pendingAction: RowAction?
    @State private var confirmingAction: RowAction?

    private var key: String? { downloads.entryKeys[entry.id] }

    private var status: String? {
        guard entry.type == "bilibili", let key else { return nil }
        let kinds = ["video", "audio"]
        if kinds.contains(where: { downloads.record(key: key, kind: $0)?.state.inProgress == true }) { return "保存中" }
        return kinds.contains { downloads.isWaiting(key: key, kind: $0) } ? "保存待ち" : nil
    }

    private var actions: [RowAction] {
        var result: [RowAction] = []
        if entry.type == "bilibili", let key { result.append(contentsOf: saveActions(entry: entry, key: key, downloads: downloads)) }
        if canReveal { result.append(RowAction(icon: "scope", title: "ライブラリで位置を表示", run: reveal)) }
        return result
    }

    var body: some View {
        Button { showActions = true } label: {
            HStack(spacing: 4) {
                if let status {
                    if status == "保存中" { ProgressView().controlSize(.small) }
                    Text(status).font(.caption2)
                }
                Image(systemName: "ellipsis").font(.title3.weight(.semibold)).frame(width: 44, height: 44)
            }.foregroundStyle(Theme.text).contentShape(Rectangle())
        }
        .accessibilityLabel("曲のメニュー")
        .sheet(isPresented: $showActions, onDismiss: {
            let selected = pendingAction
            pendingAction = nil
            guard let selected else { return }
            if selected.confirmMessage != nil { confirmingAction = selected } else { selected.run() }
        }) {
            SongActionSheet(title: entry.title, subtitle: status ?? "再生中の曲", image: image, actions: actions) { pendingAction = $0 }
        }
        .confirmationDialog(
            confirmingAction?.confirmMessage ?? "",
            isPresented: Binding(get: { confirmingAction != nil }, set: { if !$0 { confirmingAction = nil } }),
            titleVisibility: .visible
        ) {
            if let target = confirmingAction {
                Button("削除する", role: .destructive) {
                    target.run()
                    confirmingAction = nil
                }
            }
            Button("キャンセル", role: .cancel) { confirmingAction = nil }
        }
    }
}

/// 再生キュー：再生中の曲と、これから再生する曲。右端の「≡」をドラッグして並べ替え、曲を押すとその曲へ移る。下へ引く（または見出しを押す）と閉じる。
struct QueuePanel: View {
    @ObservedObject var player: PlaybackEngine
    let services: Services
    let close: () -> Void
    @State private var sorting = false
    @State private var confirmClear = false
    @State private var queueOpTask: Task<Void, Never>?

    init(player: PlaybackEngine, services: Services, close: @escaping () -> Void) {
        self.player = player
        self.services = services
        self.close = close
    }

    private func enqueueOp(_ op: @escaping @MainActor () async -> Void) {
        let previous = queueOpTask
        queueOpTask = Task { @MainActor in
            await previous?.value
            await op()
        }
    }

    /// 先読みするサムネイル（これから再生する曲の先頭から）。
    private var thumbnailKeys: [String] {
        player.upcoming.prefix(RowThumbnailLoader.maxPrefetch).compactMap { services.downloads?.entryKeys[$0.id] }
    }

    private func thumbnail(_ id: String) -> some View {
        SongArtworkTile(loader: services.artwork.rows, key: services.downloads?.entryKeys[id], side: 50)
    }

    private var remainingSummary: String? {
        guard !player.upcoming.isEmpty else { return nil }
        var knownSeconds = 0.0
        var unknownCount = 0
        for entry in player.upcoming {
            if let d = entry.duration, d.isFinite, d > 0 { knownSeconds += d }
            else { unknownCount += 1 }
        }
        guard knownSeconds > 0 else { return "残り \(player.upcoming.count)曲" }
        let total = Int(knownSeconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        let formatted = h > 0 ? "\(h)時間\(m)分" : m > 0 ? String(format: "%d分%02d秒", m, s) : "\(s)秒"
        return "残り \(player.upcoming.count)曲 · \(unknownCount > 0 ? "約" : "")\(formatted)"
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                Button(action: close) {
                    Capsule().fill(Theme.faint).frame(width: 36, height: 4)
                        .frame(maxWidth: .infinity)
                        .padding(.top, 10)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("再生キューを閉じる")
                HStack(spacing: 12) {
                    Button(action: close) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("再生キュー").font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.text)
                            if let summary = remainingSummary {
                                Text(summary).font(.system(size: 11)).foregroundStyle(Theme.muted).monospacedDigit()
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    Spacer()
                if !player.upcoming.isEmpty {
                    Button(sorting ? "完了" : "並べ替え") { sorting.toggle() }
                        .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.accent)
                        Button {
                            confirmClear = true
                        } label: {
                            Text("クリア")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(Theme.warning)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Capsule().fill(Theme.control))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("再生キューをすべてクリア")
                    }
                    Button(action: close) {
                        Image(systemName: "chevron.down").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.muted)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("再生キューを閉じる")
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 8)
            }
            .gesture(DragGesture(minimumDistance: 20).onEnded { value in
                if value.translation.height > 30 { close() }
            })
            ScrollViewReader { proxy in
                List {
                    ForEach(Array(player.queueHistory.enumerated()), id: \.offset) { _, entry in
                        Button { Task { await player.playQueuedHistory(entry.id) } } label: {
                            HStack(spacing: 8) {
                                thumbnail(entry.id)
                                Text(entry.title.isEmpty ? "（無題）" : entry.title)
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.muted)
                                    .lineLimit(2)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text("再生済み")
                                    .font(.system(size: 11))
                                    .foregroundStyle(Theme.faint)
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .moveDisabled(true)
                        .deleteDisabled(true)
                    }
                    if let current = player.current {
                    HStack(spacing: 8) {
                        thumbnail(current.entryId)
                            Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill").foregroundStyle(Theme.accent)
                            Text(current.title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.accent).lineLimit(1)
                            Spacer()
                            Text("再生中").font(.system(size: 11)).foregroundStyle(Theme.muted)
                        }
                        .id("queue-current")
                        .listRowBackground(Color.clear)
                        .moveDisabled(true)
                        .deleteDisabled(true)
                    }
                    ForEach(player.upcoming) { entry in
                        Button { Task { await player.playQueued(entry.id) } } label: {
                            HStack(spacing: 8) {
                                thumbnail(entry.id)
                                Text(entry.title.isEmpty ? "（無題）" : entry.title).font(.system(size: 14)).foregroundStyle(Theme.text).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("キューから外す", role: .destructive) {
                                guard let index = player.upcoming.firstIndex(where: { $0.id == entry.id }) else { return }
                                player.upcoming.remove(at: index)
                                enqueueOp { await player.removeQueued(at: index) }
                            }
                        }
                    }
                    .onMove { source, destination in
                        guard let from = source.first else { return }
                        let to = destination > from ? destination - 1 : destination
                        guard from != to, player.upcoming.indices.contains(from), player.upcoming.indices.contains(to) else { return }
                        player.upcoming.move(fromOffsets: source, toOffset: destination)
                        enqueueOp { await player.moveQueued(from: from, to: to) }
                    }
                    if player.upcoming.isEmpty {
                        Text(player.repeatMode == .off ? "このあとの曲はありません" : "この周の最後です。このあと、最初から続きます").font(.system(size: 12)).foregroundStyle(Theme.muted)
                            .listRowBackground(Color.clear)
                            .moveDisabled(true)
                            .deleteDisabled(true)
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .environment(\.editMode, .constant(sorting ? .active : .inactive))
                .task(id: thumbnailKeys) { services.artwork.rows.prefetch(thumbnailKeys) }
                .onChange(of: player.upcoming.isEmpty) { if $0 { sorting = false } }
                .task {
                    await player.refreshQueue()
                    if player.current != nil {
                        proxy.scrollTo("queue-current", anchor: .top)
                    }
                }
                .onChange(of: player.current?.entryId) { id in
                    guard id != nil else { return }
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo("queue-current", anchor: .top)
                    }
                }
            }
        }
        .confirmationDialog("これからの再生キュー（\(player.upcoming.count)曲）をすべてクリアしますか？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("クリアする", role: .destructive) {
                player.upcoming = []
                enqueueOp { await player.clearQueue() }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }
}

/// 0.5秒ごとの再生進捗更新をシークバーだけに限定するサブビュー。
private struct PlayerSeekBar: View {
    @ObservedObject var progress: PlaybackProgress
    let entryId: String?
    let onSeek: (Double) -> Void
    @State private var scrubbing: Double?

    var body: some View {
        VStack(spacing: 4) {
            Slider(value: Binding(get: { scrubbing ?? min(progress.position, max(progress.duration, 1)) }, set: { scrubbing = $0 }), in: 0...max(progress.duration, 1)) { editing in
                if !editing, let value = scrubbing { onSeek(value); scrubbing = nil }
            }
            .tint(Theme.accent)
            HStack {
                Text(formatTime(scrubbing ?? progress.position))
                Spacer()
                Text(formatTime(progress.duration))
            }
            .font(.system(size: 10)).monospacedDigit().foregroundStyle(Theme.muted)
        }
        .onChange(of: entryId) { _ in scrubbing = nil }
    }
}

private struct MediaSlotFrameKey: PreferenceKey {
    static var defaultValue: CGRect { .zero }
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) {
        let next = nextValue()
        if next != .zero { value = next }
    }
}
