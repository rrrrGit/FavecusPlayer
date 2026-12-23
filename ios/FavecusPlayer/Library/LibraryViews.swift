import SwiftUI
import UniformTypeIdentifiers

/// アプリの骨組み（ライブラリ・保存・アラーム・設定の4つのタブ、ミニプレイヤー、再生画面）。
/// 表示・編集の規則はここに持たず、操作は LibraryStore.perform（共通JS）へ渡すだけ。
struct LibraryRootView: View {
    @ObservedObject var store: LibraryStore
    let importer: ImportCoordinator?
    let exporter: ExportCoordinator?
    let player: PlaybackEngine?
    let sync: SyncCoordinator?
    let bilibili: BilibiliAccount?
    let downloads: DownloadService?
    let artwork: ArtworkStore
    let observer: ServicesObserver
    var onLibraryLoaded: () async -> Void = {}
    var onDocumentChanged: () async -> Void = {}

    private enum ActiveModal: Identifiable, Equatable {
        case diagnostics
        case alarmDemo(AlarmDemoMode)
        case insightsDemo(String)
        case bilibili
        case sync
        case export
        case importZip
        case sharedAdd(SharedAddRequest)

        var id: String {
            switch self {
            case .diagnostics: return "diagnostics"
            case .alarmDemo(let mode): return "alarmDemo-\(mode.rawValue)"
            case .insightsDemo(let mode): return "insightsDemo-\(mode)"
            case .bilibili: return "bilibili"
            case .sync: return "sync"
            case .export: return "export"
            case .importZip: return "importZip"
            case .sharedAdd(let req): return "sharedAdd-\(req.id.uuidString)"
            }
        }
    }

    @State private var tab = 0
    @State private var path = NavigationPath()
    @State private var showPlayer = false
    /// 再生画面から「ライブラリで表示」が押された：再生画面を閉じたあとで、タブ・階層・曲の位置を切り替える（閉じている最中に切り替えると、無視されることがある）。
    @State private var pendingReveal: RevealTarget?
    @State private var reveal: RevealTarget?
    @State private var showPicker = false
    @State private var activeModal: ActiveModal?
    @State private var pendingImport = false
    @State private var pendingSharedAdd: SharedAddRequest?
    @State private var waitingForModalDismissal = false
    @State private var initialLoadDone = false
    @State private var lastHandledText = ""

    private var services: Services { Services(player: player, downloads: downloads, artwork: artwork) }

    var body: some View {
        Group {
            switch store.state {
            case .loading:
                ProgressView("読み込み中…")
            case .blocked(let message):
                BlockedView(message: message)
            case .ready:
                TabView(selection: $tab) {
                    LibraryTab(store: store, services: services, path: $path, showPlayer: $showPlayer, reveal: $reveal)
                        .tabItem { Label("ライブラリ", systemImage: "books.vertical.fill") }
                        .tag(0)
                    DownloadsTab(store: store, services: services, showPlayer: $showPlayer)
                        .tabItem { Label("保存", systemImage: "arrow.down.circle.fill") }
                        .tag(1)
                    AlarmTab(store: store, services: services, showPlayer: $showPlayer)
                        .tabItem { Label("アラーム", systemImage: "alarm.fill") }
                        .tag(2)
                    SettingsTab(
                        store: store,
                        hasImporter: importer != nil,
                        hasExporter: exporter != nil,
                        hasSync: sync != nil,
                        hasBilibili: bilibili != nil,
                        services: services,
                        sync: sync,
                        bilibili: bilibili,
                        showPlayer: $showPlayer,
                        openPicker: { showPicker = true },
                        openExport: { activeModal = .export },
                        openSync: { activeModal = .sync },
                        openBilibili: { activeModal = .bilibili },
                        openDiagnostics: { activeModal = .diagnostics }
                    )
                    .tabItem { Label("設定", systemImage: "gearshape.fill") }
                    .tag(3)
                }
            }
        }
        .environmentObject(observer)
        .saveNotice(downloads)
        .tint(Theme.accent)
        .background(Theme.background.ignoresSafeArea())
        .preferredColorScheme(.dark)
        .background {
            if let player { RootPlayerAlert(player: player, showPlayer: showPlayer) }
        }
        .task {
            await store.load()
            lastHandledText = store.currentText
            initialLoadDone = true
            let initialEntries = store.document?.playlists.flatMap(\.entries) ?? []
            player?.restoreLast() // 前回の曲を、一時停止の状態で表示する（鳴らさない）
            if let downloads, !downloads.isStarted { await downloads.start() } // 保存の記録を先に読み込み、アラーム再生やオフライン再生を待たせない
            await downloads?.refreshKeys(entries: initialEntries)
            downloads?.ensureLocalFrames(entries: initialEntries, mediaDirectory: store.mediaDirectory)
            await onLibraryLoaded()
            await sync?.start() // 同期が有効なら、状態を読み込んで同期を始める
            // 画面確認用（シミュレーターのスクリーンショット）：起動引数で、タブ・階層・再生画面を指定する。通常の起動では何もしない。
            #if DEBUG
            let defaults = UserDefaults.standard
            if let raw = defaults.string(forKey: "FavecusDemoPath"), path.isEmpty {
                for id in raw.split(separator: ",") { path.append(String(id)) }
            }
            if defaults.object(forKey: "FavecusDemoTab") != nil { tab = defaults.integer(forKey: "FavecusDemoTab") }
            if defaults.bool(forKey: "FavecusDemoSync") { activeModal = .sync }
            if let raw = defaults.string(forKey: "FavecusDemoAlarm"), let mode = AlarmDemoMode(rawValue: raw) { activeModal = .alarmDemo(mode) }
            if let raw = defaults.string(forKey: "FavecusDemoInsights") { activeModal = .insightsDemo(raw) }
            if defaults.bool(forKey: "FavecusDemoMini") { player?.showDemo(title: "朝のピアノ", position: 62, duration: 257) }
            if defaults.bool(forKey: "FavecusDemoPlayer") {
                // 所在の表示を確かめるため、模擬ライブラリの深い階層のリスト（作業用BGM ＞ 集中 ＞ 試験前）を持つ曲として表示する
                player?.showDemo(title: "朝のピアノ", position: 62, duration: 257, playlistId: "00000001-0000-4000-8000-000000000004")
                showPlayer = true
            }
            #endif
        }
        .onChange(of: store.document) { document in
            guard initialLoadDone, store.currentText != lastHandledText else { return }
            lastHandledText = store.currentText
            let entries = document?.playlists.flatMap(\.entries) ?? []
            Task {
                await downloads?.refreshKeys(entries: entries)
                downloads?.ensureLocalFrames(entries: entries, mediaDirectory: store.mediaDirectory)
                await onDocumentChanged()
            }
        }
        .onChange(of: store.state) { state in
            if state == .ready { presentPendingModal() }
        }
        .sheet(item: $activeModal, onDismiss: finishModalDismissal) { modal in
            modalContent(modal)
        }
        .fileImporter(isPresented: $showPicker, allowedContentTypes: [.zip]) { result in
            guard let importer else { return }
            switch result {
            case .success(let url):
                importer.begin(url: url)
                Task { @MainActor in
                    await Task.yield()
                    requestImportPresentation()
                }
            case .failure(let error):
                store.notice = "ファイルを開けません：\(ErrorText.safe(error))"
            }
        }
        .onOpenURL { url in
            if let rawText = IncomingAddLink.parse(url) {
                requestSharedAddPresentation(rawText: rawText)
                return
            }
            // 「このアプリで開く」で渡されたZIP（ファイルアプリ・共有シート）。
            guard let importer, url.isFileURL, url.pathExtension.lowercased() == "zip" else { return }
            importer.begin(url: url)
            requestImportPresentation()
        }
        .onReceive(NotificationCenter.default.publisher(for: .openFullPlayer)) { _ in showPlayer = true } // 再生ボタンを押したとき、再生画面を大きく開く
        .fullScreenCover(isPresented: $showPlayer, onDismiss: { applyReveal(); finishModalDismissal() }) {
            if let player {
                FullPlayerView(player: player, services: services, isPresented: $showPlayer) { chain, entryId in
                    guard let last = chain.last else { return }
                    pendingReveal = RevealTarget(chain: chain, listId: last, entryId: entryId)
                    showPlayer = false
                }
                .tint(Theme.accent).preferredColorScheme(.dark)
            }
        }
        .overlay(alignment: .bottom) {
            UndoBannerContainer(
                store: store,
                player: player,
                avoidFloatingButton: tab == 0 && !path.isEmpty
            )
        }
        .alert("お知らせ", isPresented: Binding(get: { store.notice != nil }, set: { if !$0 { store.notice = nil } })) {
            Button("コピー") { Clipboard.copy(store.notice ?? ""); store.notice = nil }
            Button("閉じる", role: .cancel) { store.notice = nil }
        } message: {
            Text(store.notice ?? "")
        }
    }

    private var modalDismissBinding: Binding<Bool> {
        Binding(get: { activeModal != nil }, set: { if !$0 { activeModal = nil } })
    }

    @ViewBuilder
    private func modalContent(_ modal: ActiveModal) -> some View {
        switch modal {
        case .diagnostics:
            AppDiagnosticsView(store: store, services: services, sync: sync, alarms: AppEnvironment.shared.alarms)
        case .alarmDemo(let mode):
            AlarmDemoView(mode: mode, store: store, downloads: downloads)
        case .insightsDemo(let mode):
            NavigationStack {
                switch mode {
                case "auto": if let autoSettings = player?.autoSettings { AutoListSettingsView(store: autoSettings, player: player) }
                case "audit": AuditView(store: store, player: player)
                default: StatsView(player: player)
                }
            }
            .tint(Theme.accent)
            .preferredColorScheme(.dark)
        case .bilibili:
            if let bilibili { BilibiliSheet(account: bilibili, isPresented: modalDismissBinding) }
        case .sync:
            if let sync { SyncSheet(sync: sync, isPresented: modalDismissBinding) }
        case .export:
            if let exporter { ExportSheet(coordinator: exporter, isPresented: modalDismissBinding) }
        case .importZip:
            if let importer { ImportSheet(coordinator: importer, isPresented: modalDismissBinding) }
        case .sharedAdd(let request):
            AddSongSheet(
                store: store,
                downloads: downloads,
                playlistId: "",
                playlistName: "",
                isPresented: modalDismissBinding,
                initialText: request.rawText,
                allowPlaylistSelection: true
            )
        }
    }
}

/// 再生画面からライブラリへ移動する先（ホームからのプレイリストの階層、最後のリスト、曲の位置まで動かすときの曲のID）。
struct RevealTarget: Equatable {
    let chain: [String]
    let listId: String
    let entryId: String?
}

private struct SharedAddRequest: Identifiable, Equatable {
    let id = UUID()
    let rawText: String
}

extension LibraryRootView {
    private func requestImportPresentation() {
        if case .importZip = activeModal { return }
        pendingImport = true
        pendingSharedAdd = nil
        dismissOtherModals(keepImport: true, keepSharedAdd: false)
    }

    private func requestSharedAddPresentation(rawText: String) {
        pendingSharedAdd = SharedAddRequest(rawText: rawText)
        pendingImport = false
        dismissOtherModals(keepImport: false, keepSharedAdd: false)
    }

    private func dismissOtherModals(keepImport: Bool, keepSharedAdd: Bool) {
        // シートのアニメーションが終わるまで、次の表示はonDismissに任せる。
        let shouldDismissActive: Bool
        switch activeModal {
        case .none: shouldDismissActive = false
        case .importZip: shouldDismissActive = !keepImport
        case .sharedAdd: shouldDismissActive = !keepSharedAdd
        default: shouldDismissActive = true
        }
        let dismissingSheet = shouldDismissActive || showPlayer
        waitingForModalDismissal = waitingForModalDismissal || dismissingSheet
        if shouldDismissActive { activeModal = nil }
        showPlayer = false
        showPicker = false
        if !dismissingSheet {
            Task { @MainActor in
                await Task.yield()
                presentPendingModal()
            }
        }
    }

    private func presentPendingModal() {
        guard !waitingForModalDismissal, !showPicker, !showPlayer, activeModal == nil else { return }
        if pendingImport {
            pendingImport = false
            activeModal = .importZip
            return
        }
        if let request = pendingSharedAdd, store.state == .ready {
            pendingSharedAdd = nil
            activeModal = .sharedAdd(request)
        }
    }

    private func finishModalDismissal() {
        waitingForModalDismissal = false
        presentPendingModal()
    }

    fileprivate func applyReveal() {
        guard let target = pendingReveal else { return }
        pendingReveal = nil
        tab = 0
        path = NavigationPath(target.chain)
        reveal = target
    }
}

/// Undoバナー：player.current の有無を購読してミニプレイヤーと右下浮遊ボタン（＋）を避けて表示する。
private struct UndoBannerContainer: View {
    @ObservedObject var store: LibraryStore
    let player: PlaybackEngine?
    let avoidFloatingButton: Bool

    var body: some View {
        if let player {
            UndoBannerWithPlayer(store: store, player: player, avoidFloatingButton: avoidFloatingButton)
        } else {
            UndoBannerView(store: store, hasMiniPlayer: false, avoidFloatingButton: avoidFloatingButton)
        }
    }
}

private struct UndoBannerWithPlayer: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var player: PlaybackEngine
    let avoidFloatingButton: Bool

    var body: some View {
        UndoBannerView(store: store, hasMiniPlayer: player.current != nil, avoidFloatingButton: avoidFloatingButton)
    }
}

private struct UndoBannerView: View {
    @ObservedObject var store: LibraryStore
    let hasMiniPlayer: Bool
    let avoidFloatingButton: Bool

    var body: some View {
        Group {
            if let banner = store.undoBanner {
                HStack(spacing: 10) {
                    Text(banner.message)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                    Button("元に戻す") { store.performUndo(banner) }
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Theme.accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(Color(hex: 0x2E2647)))
                        .buttonStyle(.plain)
                    Button { store.dismissUndoBanner() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 32, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("閉じる")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(hex: 0x222536)))
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(Theme.accent.opacity(0.45), lineWidth: 1))
                .shadow(color: .black.opacity(0.45), radius: 12, y: 4)
                .padding(.horizontal, 14)
                .padding(.bottom, (hasMiniPlayer ? 116 : 62) + (avoidFloatingButton ? 68 : 0))
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: store.undoBanner?.id)
    }
}

/// 各タブで同時に提示せず、再生画面が閉じている間だけルートが通知を受け持つ。
private struct RootPlayerAlert: View {
    @ObservedObject var player: PlaybackEngine
    let showPlayer: Bool

    var body: some View {
        Color.clear
            .alert("お知らせ", isPresented: Binding(get: { player.message != nil && !showPlayer }, set: { if !$0 && !showPlayer { player.message = nil } })) {
                Button("コピー") { Clipboard.copy(player.message ?? ""); player.message = nil }
                Button("閉じる", role: .cancel) { player.message = nil }
            } message: { Text(player.message ?? "") }
    }
}

private struct BlockedView: View {
    let message: String

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.largeTitle)
            Text("保存データを開けません").font(.headline)
            Text(message).font(.footnote).multilineTextAlignment(.center)
            Text("保存データは変更していません。アプリを更新するか、バックアップから復元してください。")
                .font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding()
    }
}

/// 各タブの下に出す、ミニプレイヤー。
/// NavigationStackの外側にsafeAreaInsetを付けると内部List/ScrollViewの下余白へ反映されず末尾が隠れるため、
/// VStackで領域を上下に分けて、どのタブ・遷移先でも下端がミニプレイヤーの上端で終わるようにする。
extension View {
    func miniPlayer(_ services: Services, showPlayer: Binding<Bool>) -> some View {
        VStack(spacing: 0) {
            self
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if let player = services.player {
                MiniPlayerBar(player: player, services: services, showPlayer: showPlayer)
            }
        }
    }
}
