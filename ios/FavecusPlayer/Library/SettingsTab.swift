import SwiftUI

/// 設定の各ページ。
enum SettingsRoute: String, Hashable {
    case bilibili, sync, syncSetup, share, playback, download, stats, auto, words, audit, transfer, artwork, trash, trouble
}

/// 設定のタブ：分類・並び・言葉はPC版と同じ。どの項目も、変えるとすぐに保存する。
struct SettingsTab: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    let importer: ImportCoordinator?
    let exporter: ExportCoordinator?
    let receiver: LanReceiver?
    let sync: SyncCoordinator?
    let bilibili: BilibiliAccount?
    @Binding var path: [SettingsRoute]
    @Binding var showPlayer: Bool
    let openPicker: @MainActor () -> Void
    let openLogin: @MainActor () -> Void
    let openReceiver: @MainActor () -> Void

    var body: some View {
        NavigationStack(path: $path) {
            SettingsPage("設定") {
                RowGroup("アカウントと連携") {
                    if let bilibili { NavigationLink(value: SettingsRoute.bilibili) { BilibiliRow(account: bilibili) } }
                    if let sync { NavigationLink(value: SettingsRoute.sync) { SyncRow(sync: sync) } }
                    link(.share, "共有メニューから曲を追加")
                }
                RowGroup("再生と表示") {
                    link(.playback, "再生")
                    link(.download, "保存")
                }
                RowGroup("ライブラリ") {
                    link(.stats, "再生の記録")
                    link(.auto, "自動リスト")
                    link(.words, "曲名から消す語句", value: "\(store.document?.settings?.titleCleanupWords?.count ?? 0)語")
                    link(.audit, "重複とリンク切れ")
                    link(.transfer, "書き出しと取り込み")
                    link(.artwork, "サムネイル")
                    link(.trash, "最近削除")
                }
                RowGroup("アプリ") {
                    ValueRow("バージョン", value: AppInfo.version)
                    link(.trouble, "うまく動かないとき")
                }
            }
            .buttonStyle(.plain)
            .navigationDestination(for: SettingsRoute.self) { page($0) }
        }
        .miniPlayer(services, showPlayer: $showPlayer)
    }

    private var picker: (@MainActor () -> Void)? {
        guard importer != nil else { return nil }
        return openPicker
    }

    private func link(_ route: SettingsRoute, _ title: String, value: String? = nil) -> some View {
        NavigationLink(value: route) { LinkRow(title, value: value) }
    }

    @ViewBuilder
    private func page(_ route: SettingsRoute) -> some View {
        switch route {
        case .bilibili: if let bilibili { BilibiliPage(account: bilibili, openLogin: openLogin) }
        case .sync: if let sync { SyncPage(sync: sync) { path.append(.syncSetup) } }
        case .syncSetup: if let sync { SyncSetupPage(sync: sync) }
        case .share: ShareGuidePage()
        case .playback: PlaybackPage(player: services.player)
        case .download: DownloadPage(store: store, downloads: services.downloads)
        case .stats: StatsPage(services: services)
        case .auto: if let settings = services.player?.autoSettings { AutoListPage(store: settings, player: services.player) }
        case .words: TitleWordsPage(store: store)
        case .audit: AuditPage(store: store, player: services.player)
        case .transfer: TransferPage(receiver: receiver, exporter: exporter, openReceiver: openReceiver, openPicker: picker)
        case .artwork: if let downloads = services.downloads { ArtworkPage(store: store, artwork: services.artwork, downloads: downloads) }
        case .trash: TrashPage(store: store, trash: store.trash)
        case .trouble: TroublePage(store: store, services: services, sync: sync, alarms: AppEnvironment.shared.alarms)
        }
    }
}

/// 設定の1ページ。中身は、見出し付きのまとまり（RowGroup）を並べる。
struct SettingsPage<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) { content }
                .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 40)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct BilibiliRow: View {
    @ObservedObject var account: BilibiliAccount

    var body: some View {
        LinkRow("bilibili", value: account.accountText)
            .task { if account.profile.loggedIn, account.profile.name.isEmpty { await account.refresh() } } // 名前を出すため、最初に1回だけ問い合わせる
    }
}

private struct SyncRow: View {
    @ObservedObject var sync: SyncCoordinator

    var body: some View {
        let status = sync.status
        LinkRow("同期", value: status.state == .blocked ? "停止中" : (status.enabled ? (status.state == .error ? "エラー" : "オン") : "オフ"),
                warning: status.state == .blocked || (status.enabled && status.state == .error))
    }
}
