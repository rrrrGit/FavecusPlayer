import SwiftUI

// MARK: 保存

/// 保存（ダウンロード）の一覧：保存中・失敗・保存済み。検索・再生・取り消し・もう一度・削除ができる。
struct DownloadsTab: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    @Binding var showPlayer: Bool

    var body: some View {
        NavigationStack {
            Group {
                if let downloads = services.downloads {
                    DownloadsList(store: store, downloads: downloads, services: services, stopPlayback: { services.player?.stop() })
                } else {
                    VStack { Spacer(); Text("保存を使えません").foregroundStyle(.secondary); Spacer() }.frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("保存")
        }
        .miniPlayer(services, showPlayer: $showPlayer)
    }
}

private struct DownloadItem: Identifiable {
    let entry: EntryItem
    let playlistId: String
    let key: String
    let record: DeviceMediaRecord
    var id: String { record.id }
}

private struct WaitingItem: Identifiable {
    let number: Int
    let item: DownloadService.QueuedDownload
    var id: String { item.id }
}

private struct DownloadListSnapshot {
    var active: [DownloadItem] = []
    var problems: [DownloadItem] = []
    var saved: [DownloadItem] = []
    var savedCount = 0
    var savedBytes: Int64 = 0
    var busy = false
}

private struct DownloadsList: View {
    @EnvironmentObject private var observer: ServicesObserver
    @ObservedObject var store: LibraryStore
    @ObservedObject var downloads: DownloadService
    let services: Services
    let stopPlayback: () -> Void
    @AppStorage("downloadWiFiOnly") private var wifiOnly = false
    @State private var searchQuery = ""
    @State private var problemLimit = 10
    @State private var savedLimit = 50
    @State private var waitingLimit = 30
    @State private var confirmCancelWaiting = false
    @State private var confirmDeleteAll = false
    @State private var pendingDeleteItem: DownloadItem?
    @State private var now = Date()
    @State private var reloading = false
    @State private var free: Int64?
    @State private var snapshot = DownloadListSnapshot()

    private func summaryText(savedBytes: Int64) -> String {
        let saved = ByteCountFormatter.string(fromByteCount: savedBytes, countStyle: .file)
        guard let free else { return "保存済み \(saved)" }
        return "保存済み \(saved)・空き \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file))"
    }

    private func filtered(_ items: [DownloadItem]) -> [DownloadItem] {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return items }
        let tokens = PlaylistEntryFilter.normalize(trimmed).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return items }
        return items.filter { item in
            let kindLabel = item.record.kind == "video" ? "動画 video" : "音声 audio"
            let hay = PlaylistEntryFilter.normalize("\(item.entry.title) \(item.entry.videoId ?? "") \(kindLabel)")
            return tokens.allSatisfy { hay.contains($0) }
        }
    }

    /// 保存待ち（始まる順）。検索中は一致するものだけ。番号は全体での順番。
    private func filteredWaiting() -> [WaitingItem] {
        let all = downloads.downloadQueue.enumerated().map { WaitingItem(number: $0.offset + 1, item: $0.element) }
        let tokens = PlaylistEntryFilter.normalize(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !tokens.isEmpty else { return all }
        return all.filter { row in
            let hay = PlaylistEntryFilter.normalize("\(row.item.entry.title) \(row.item.entry.videoId ?? "") \(row.item.kind == "video" ? "動画 video" : "音声 audio")")
            return tokens.allSatisfy { hay.contains($0) }
        }
    }

    /// 進み具合（downloads.progress）の連続更新ごとに全プレイリスト走査・ソートを繰り返さないよう、状態変化時だけ集計する。
    private func refreshSnapshot() {
        var seen = Set<String>()
        var active: [DownloadItem] = []
        var problems: [DownloadItem] = []
        var saved: [DownloadItem] = []
        for list in store.document?.playlists ?? [] {
            for entry in list.entries where entry.type == "bilibili" {
                guard let key = downloads.entryKeys[entry.id] else { continue }
                for kind in ["audio", "video"] {
                    guard let record = downloads.record(key: key, kind: kind), record.state != .notDownloaded, seen.insert(record.id).inserted else { continue }
                    let item = DownloadItem(entry: entry, playlistId: list.id, key: key, record: record)
                    if record.state.inProgress { active.append(item) }
                    else if downloads.isRecentProblem(record, now: now) { problems.append(item) }
                    else if record.state == .completed { saved.append(item) }
                }
            }
        }
        problems.sort { $0.record.updatedAt > $1.record.updatedAt }
        saved.sort { $0.record.updatedAt > $1.record.updatedAt }
        var savedCount = 0
        var savedBytes: Int64 = 0
        var busy = false
        for record in downloads.records.values {
            if record.state == .completed {
                savedCount += 1
                savedBytes += record.bytes
            } else if record.state.inProgress {
                busy = true
            }
        }
        snapshot = DownloadListSnapshot(active: active, problems: problems, saved: saved, savedCount: savedCount, savedBytes: savedBytes, busy: busy)
    }

    var body: some View {
        let _ = observer
        let active = filtered(snapshot.active)
        let problems = filtered(snapshot.problems)
        let saved = filtered(snapshot.saved)
        let savedCount = snapshot.savedCount
        let savedBytes = snapshot.savedBytes
        let waiting = filteredWaiting()
        let busy = snapshot.busy || !downloads.downloadQueue.isEmpty
        let hasQuery = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return List {
            Section {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(summaryText(savedBytes: savedBytes)).font(.caption).foregroundStyle(Theme.muted)
                        if busy && savedCount > 0 { Text("保存中のものがあるため、一括削除できません。").font(.caption2).foregroundStyle(Theme.muted) }
                    }
                    Spacer()
                    Button {
                        Task {
                            reloading = true
                            await downloads.reload()
                            free = downloads.freeBytes()
                            reloading = false
                        }
                    } label: {
                        Image(systemName: "arrow.clockwise").frame(width: 44, height: 44).contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .disabled(reloading)
                    .accessibilityLabel("一覧を更新")
                }
                Toggle("Wi-Fi接続時のみ保存", isOn: $wifiOnly)
                Text("動画と重複する保存音声の整理は、設定の「保存・画質・データ統合」で行えます。").font(.caption).foregroundStyle(Theme.muted)
                UnreferencedCleanupRow(store: store, downloads: downloads, disabled: busy || downloads.organizing) { free = downloads.freeBytes() }
                if savedCount > 0 {
                    Button(role: .destructive) { confirmDeleteAll = true } label: {
                        Label("保存済みデータをすべて削除", systemImage: "trash")
                    }
                    .disabled(busy || downloads.organizing)
                }
            }
            if let message = downloads.message, !message.isEmpty {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Text(message).font(.footnote).foregroundStyle(Theme.warning)
                        Spacer(minLength: 4)
                        Button("閉じる") { downloads.message = nil }.font(.caption)
                    }
                }
            }
            if !active.isEmpty {
                Section { ForEach(active) { row($0) } } header: { SectionLabel(text: "保存中（\(active.count)）") }
            }
            if !waiting.isEmpty {
                Section {
                    ForEach(waiting.prefix(waitingLimit)) { waitingRow($0.item, number: $0.number) }
                    if waiting.count > waitingLimit {
                        Button("さらに表示（残り \(waiting.count - waitingLimit)件）") { waitingLimit += 50 }.foregroundStyle(Theme.accent)
                    }
                } header: {
                    HStack {
                        SectionLabel(text: "保存待ち（\(waiting.count)）")
                        Spacer()
                        if !hasQuery { Button("すべて取り消す") { confirmCancelWaiting = true }.font(.caption).buttonStyle(.borderless) }
                    }
                } footer: {
                    Text("同時に\(downloads.maxConcurrentDownloads)曲まで保存し、空きが出ると上から順に始まります。").font(.caption2).foregroundStyle(Theme.muted)
                }
            }
            if !problems.isEmpty {
                Section {
                    ForEach(problems.prefix(problemLimit)) { row($0) }
                    if problems.count > problemLimit {
                        Button("さらに表示（残り \(problems.count - problemLimit)件）") {
                            problemLimit += 20
                        }
                        .foregroundStyle(Theme.accent)
                    }
                } header: {
                    SectionLabel(text: "保存できなかったもの（\(problems.count)）")
                }
            }
            Section {
                if saved.isEmpty {
                    Text(hasQuery ? "一致する保存済みの曲はありません" : "保存した曲はありません").foregroundStyle(.secondary)
                }
                ForEach(saved.prefix(savedLimit)) { row($0) }
                if saved.count > savedLimit {
                    Button("さらに表示（残り \(saved.count - savedLimit)件）") {
                        savedLimit += 50
                    }
                    .foregroundStyle(Theme.accent)
                }
            } header: {
                SectionLabel(text: "保存済み（\(saved.count)）")
            }
        }
        .searchable(text: $searchQuery, prompt: "曲名・動画ID・音声/動画で検索")
        .confirmationDialog("保存待ちの\(downloads.downloadQueue.count)件をすべて取り消しますか？保存中のものは続きます。", isPresented: $confirmCancelWaiting, titleVisibility: .visible) {
            Button("すべて取り消す", role: .destructive) { downloads.cancelWaiting() }
            Button("戻る", role: .cancel) {}
        }
        .confirmationDialog(
            "保存した音声・動画 \(savedCount)件（\(ByteCountFormatter.string(fromByteCount: savedBytes, countStyle: .file))）を、この端末から削除します。曲やプレイリストは消えません。再生を停止します。元に戻せません。",
            isPresented: $confirmDeleteAll, titleVisibility: .visible
        ) {
            Button("すべて削除", role: .destructive) {
                Task {
                    stopPlayback()
                    _ = await downloads.removeAllOffline()
                    free = downloads.freeBytes()
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
        .confirmationDialog(
            "「\(pendingDeleteItem?.entry.title.isEmpty == false ? (pendingDeleteItem?.entry.title ?? "") : "（無題）")」の保存データ（\(pendingDeleteItem?.record.kind == "video" ? "動画" : "音声")）を削除しますか？曲やプレイリストは消えません。",
            isPresented: Binding(get: { pendingDeleteItem != nil }, set: { if !$0 { pendingDeleteItem = nil } }),
            titleVisibility: .visible
        ) {
            Button("削除する", role: .destructive) {
                if let target = pendingDeleteItem {
                    Task {
                        await downloads.remove(key: target.key, kind: target.record.kind)
                        free = downloads.freeBytes()
                    }
                }
                pendingDeleteItem = nil
            }
            Button("キャンセル", role: .cancel) { pendingDeleteItem = nil }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .onAppear { free = downloads.freeBytes(); now = Date(); refreshSnapshot() }
        .onChange(of: downloads.records) { _ in refreshSnapshot() }
        .onChange(of: downloads.entryKeys) { _ in refreshSnapshot() }
        .onChange(of: store.document) { _ in refreshSnapshot() }
        .onChange(of: now) { _ in refreshSnapshot() }
        .task {
            // 一定時間を過ぎた失敗の表示を消す。この画面を開いている間は、受信が止まった取得も検知する
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 30_000_000_000)
                guard !Task.isCancelled else { break }
                now = Date()
                free = downloads.freeBytes()
                await downloads.reconcile()
            }
        }
    }

    private func waitingRow(_ item: DownloadService.QueuedDownload, number: Int) -> some View {
        HStack(spacing: 10) {
            ArtworkTile(image: services.artwork.thumbnailImage(for: item.key), side: 56, corner: 5)
            VStack(alignment: .leading, spacing: 4) {
                Text(item.entry.title.isEmpty ? "（無題）" : item.entry.title)
                    .font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(2)
                Text("\(number)番目・" + (item.kind == "video" ? "動画・\(item.height)p" : "音声")).font(.caption).foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
            Button { downloads.cancel(key: item.key, kind: item.kind) } label: {
                Image(systemName: "xmark").foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("保存待ちから外す")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("取り消し", role: .destructive) { downloads.cancel(key: item.key, kind: item.kind) }
        }
    }

    @ViewBuilder
    private func row(_ item: DownloadItem) -> some View {
        let record = item.record
        let thumb = services.artwork.thumbnailImage(for: item.key)
        HStack(spacing: 10) {
            HStack(spacing: 10) {
                ArtworkTile(image: thumb, side: 56, corner: 5)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.entry.title.isEmpty ? "（無題）" : item.entry.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                    HStack(spacing: 8) {
                        Text(detail(record))
                            .font(.caption)
                            .foregroundStyle(record.state == .failed ? Theme.warning : Theme.muted)
                            .lineLimit(record.state == .completed && record.codecNote != nil ? 5 : 2)
                        if record.state.inProgress {
                            if let value = downloads.progress[record.id] {
                                ProgressView(value: value).frame(maxWidth: 80)
                            } else {
                                ProgressView().controlSize(.mini)
                            }
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                guard record.state == .completed, let player = services.player else { return }
                Task { await player.play(entryId: item.entry.id, scope: item.playlistId) }
            }

            Menu {
                if record.state == .completed, let player = services.player {
                    Button {
                        Task { await player.play(entryId: item.entry.id, scope: item.playlistId) }
                    } label: {
                        Label("再生", systemImage: "play.fill")
                    }
                }
                if record.state.inProgress {
                    Button(role: .destructive) {
                        downloads.cancel(key: item.key, kind: record.kind)
                    } label: {
                        Label("取り消し", systemImage: "xmark.circle")
                    }
                } else {
                    if record.state != .completed {
                        Button {
                            downloads.save(entry: item.entry, kind: record.kind)
                        } label: {
                            Label("もう一度保存", systemImage: "arrow.clockwise")
                        }
                    }
                    if record.state == .completed, let note = record.codecNote {
                        Button { Clipboard.copy(note) } label: {
                            Label("H.264で保存した理由をコピー", systemImage: "doc.on.doc")
                        }
                    }
                    if let text = record.message, !text.isEmpty {
                        Button { Clipboard.copy(text) } label: {
                            Label("エラーの内容をコピー", systemImage: "doc.on.doc")
                        }
                    }
                    Button(role: .destructive) {
                        if record.state == .completed {
                            pendingDeleteItem = item
                        } else {
                            Task { await downloads.remove(key: item.key, kind: record.kind) }
                        }
                    } label: {
                        Label("削除", systemImage: "trash")
                    }
                }
            } label: {
                Image(systemName: "ellipsis")
                    .foregroundStyle(Theme.muted)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("操作メニュー")
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if record.state.inProgress {
                Button("取り消し", role: .destructive) { downloads.cancel(key: item.key, kind: record.kind) }
            } else if record.state == .completed {
                Button("削除", role: .destructive) { pendingDeleteItem = item }
            } else {
                Button("削除", role: .destructive) { Task { await downloads.remove(key: item.key, kind: record.kind) } }
                Button("もう一度") { downloads.save(entry: item.entry, kind: record.kind) }.tint(.blue)
            }
        }
    }

    private func detail(_ record: DeviceMediaRecord) -> String {
        let kind = record.kind == "video" ? "動画" : "音声"
        switch record.state {
        case .completed:
            var parts = [kind]
            if record.kind == "video", record.quality > 0 { parts.append("\(record.quality)p") }
            if let codec = record.codecLabel { parts.append(codec) }
            parts.append(ByteCountFormatter.string(fromByteCount: record.bytes, countStyle: .file))
            let text = parts.joined(separator: "・")
            guard let note = record.codecNote else { return text }
            return text + "\n" + note
        case .failed: return "\(kind)・" + (record.message ?? "保存に失敗しました。")
        case .cancelled: return "\(kind)・取り消しました"
        case .preparing:
            if let message = record.message, !message.isEmpty { return "\(kind)・\(message)" }
            return "\(kind)・準備中"
        case .downloading: return "\(kind)・取得中"
        case .processing, .validating: return "\(kind)・仕上げ中"
        case .notDownloaded: return kind
        }
    }
}

// MARK: 設定

/// 設定タブ：PC版と同じ4カテゴリ（再生・表示 / アカウント・連携 / ライブラリ管理 / アプリ・ヘルプ）に整理。
struct SettingsTab: View {
    @ObservedObject var store: LibraryStore
    let hasImporter: Bool
    let hasExporter: Bool
    let hasSync: Bool
    let hasBilibili: Bool
    let services: Services
    var sync: SyncCoordinator? = nil
    var bilibili: BilibiliAccount? = nil
    @Binding var showPlayer: Bool
    let openPicker: () -> Void
    let openExport: () -> Void
    let openSync: () -> Void
    let openBilibili: () -> Void
    let openDiagnostics: () -> Void
    @AppStorage("downloadWiFiOnly") private var wifiOnly = false
    @AppStorage("downloadVideoHeight") private var videoHeight = 720
    @AppStorage("downloadPreferHEVC") private var preferHEVC = false
    @AppStorage("weightedShuffle") private var weighted = true
    @AppStorage("volumeLeveling") private var leveling = true

    private var cleanupWordsCount: Int {
        store.document?.settings?.titleCleanupWords?.count ?? 0
    }

    var body: some View {
        NavigationStack {
            List {
                Section("再生・表示") {
                    NavigationLink {
                        PlaybackDisplaySettingsView(counts: services.player?.counts) {
                            if services.player?.isPlayingNow == true { services.player?.pause() }
                        }
                    } label: {
                        SettingsRowLabel(
                            title: "再生・音量・シャッフル",
                            icon: "slider.horizontal.3",
                            meta: "\(weighted ? "優先オン" : "均等")・\(leveling ? "音量揃え" : "標準")"
                        )
                    }
                    NavigationLink {
                        DownloadSettingsView(downloads: services.downloads)
                    } label: {
                        SettingsRowLabel(
                            title: "保存・画質・データ統合",
                            icon: "arrow.down.circle",
                            meta: "\(videoHeight)p\(preferHEVC ? "・HEVC" : "")\(wifiOnly ? "・Wi-Fiのみ" : "")"
                        )
                    }
                    if let autoSettings = services.player?.autoSettings {
                        NavigationLink {
                            AutoListSettingsView(store: autoSettings, player: services.player)
                        } label: {
                            SettingsRowLabel(title: "自動リストの設定", icon: "list.bullet.rectangle", meta: nil)
                        }
                    }
                }

                Section("アカウント・連携") {
                    if hasSync {
                        Button { openSync() } label: {
                            HStack(spacing: 8) {
                                Label("プレイリストの同期", systemImage: "arrow.triangle.2.circlepath")
                                    .foregroundStyle(Theme.text)
                                Spacer(minLength: 4)
                                if let sync {
                                    SyncStatusBadge(sync: sync)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Theme.faint)
                            }
                            .contentShape(Rectangle())
                        }
                    }
                    if hasBilibili {
                        Button { openBilibili() } label: {
                            HStack(spacing: 8) {
                                Label("Bilibiliのログイン", systemImage: "person.crop.circle")
                                    .foregroundStyle(Theme.text)
                                Spacer(minLength: 4)
                                if let bilibili {
                                    BilibiliStatusBadge(account: bilibili)
                                }
                                Image(systemName: "chevron.right")
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(Theme.faint)
                            }
                            .contentShape(Rectangle())
                        }
                    }
                    NavigationLink {
                        ShareShortcutGuideView()
                    } label: {
                        SettingsRowLabel(title: "共有シートから曲を追加", icon: "arrow.up.right.square", meta: nil)
                    }
                }

                Section("ライブラリ管理") {
                    if hasImporter {
                        Button { openPicker() } label: {
                            SettingsActionRow(title: "ZIPを取り込む", icon: "square.and.arrow.down")
                        }
                    }
                    if hasExporter {
                        Button { openExport() } label: {
                            SettingsActionRow(title: "ZIPへ出力する", icon: "square.and.arrow.up")
                        }
                    }
                    NavigationLink {
                        TitleCleanupWordsView(store: store)
                    } label: {
                        SettingsRowLabel(title: "自動消去単語", icon: "text.badge.minus", meta: "\(cleanupWordsCount)語句")
                    }
                    NavigationLink {
                        ArtworkRefreshView(store: store, artwork: services.artwork, downloads: services.downloads)
                    } label: {
                        SettingsRowLabel(title: "サムネイルの更新・管理", icon: "photo.on.rectangle.angled", meta: nil)
                    }
                    NavigationLink {
                        AuditView(store: store, player: services.player)
                    } label: {
                        SettingsRowLabel(title: "ライブラリの点検", icon: "checklist", meta: nil)
                    }
                    NavigationLink {
                        StatsView(player: services.player)
                    } label: {
                        SettingsRowLabel(title: "再生統計", icon: "chart.bar.xaxis", meta: nil)
                    }
                    NavigationLink {
                        TrashView(store: store)
                    } label: {
                        TrashCountRowLabel(trash: store.trash)
                    }
                }

                Section("アプリ・ヘルプ") {
                    Button { openDiagnostics() } label: {
                        SettingsActionRow(title: "診断・アプリ情報", icon: "stethoscope")
                    }
                    LabeledContent("バージョン", value: AppInfo.versionText)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("設定")
        }
        .miniPlayer(services, showPlayer: $showPlayer)
    }
}

private struct SettingsRowLabel: View {
    let title: String
    let icon: String
    let meta: String?

    var body: some View {
        HStack(spacing: 8) {
            Label(title, systemImage: icon).foregroundStyle(Theme.text)
            if let meta, !meta.isEmpty {
                Spacer(minLength: 4)
                Text(meta)
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
        }
    }
}

private struct SettingsActionRow: View {
    let title: String
    let icon: String

    var body: some View {
        HStack(spacing: 8) {
            Label(title, systemImage: icon).foregroundStyle(Theme.text)
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.faint)
        }
        .contentShape(Rectangle())
    }
}

private struct SyncStatusBadge: View {
    @ObservedObject var sync: SyncCoordinator

    var body: some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(isWarning ? Theme.warning : (sync.status.enabled ? Theme.mint : Theme.muted))
            .lineLimit(1)
    }

    private var isWarning: Bool {
        sync.status.state == .blocked || sync.status.state == .error
    }

    private var text: String {
        switch sync.status.state {
        case .blocked: return "停止中"
        case .off: return "オフ"
        case .syncing: return "同期中"
        case .error: return "エラー"
        case .idle: return "オン"
        }
    }
}

private struct BilibiliStatusBadge: View {
    @ObservedObject var account: BilibiliAccount

    var body: some View {
        Text(account.profile.loggedIn ? (account.profile.name.isEmpty ? "ログイン済み" : account.profile.name) : "未ログイン")
            .font(.footnote)
            .foregroundStyle(account.profile.loggedIn ? Theme.mint : Theme.muted)
            .lineLimit(1)
    }
}

private struct TrashCountRowLabel: View {
    @ObservedObject var trash: TrashStore

    var body: some View {
        SettingsRowLabel(
            title: "最近削除",
            icon: "trash.circle",
            meta: trash.items.isEmpty ? nil : "\(trash.items.count)件"
        )
    }
}

/// 設定 →「再生・音量・シャッフル」。音量揃えとシャッフルの重み付け・再生回数リセット。
struct PlaybackDisplaySettingsView: View {
    let counts: PlayCountStore?
    let pauseMusic: () -> Void
    @AppStorage("weightedShuffle") private var weighted = true
    @AppStorage("volumeLeveling") private var leveling = true
    @State private var confirmResetCounts = false

    var body: some View {
        Form {
            Section {
                Toggle("曲ごとの音量差を自動で揃える", isOn: $leveling)
                LevelSampleControls(pauseMusic: pauseMusic)
            } header: {
                Text("音量")
            } footer: {
                Text("小さい曲は大きく、大きい曲は小さくします。保存曲はダウンロード時、未保存の曲は再生時に測定します。")
            }
            if let counts {
                Section {
                    Toggle("最近聴いていない曲を優先する", isOn: Binding(get: { weighted }, set: { value in
                        weighted = value
                        counts.setWeighted(value)
                    }))
                    Button("再生回数をリセット", role: .destructive) { confirmResetCounts = true }
                } header: {
                    Text("シャッフル")
                } footer: {
                    Text("直近に再生した曲やスキップした曲を後ろへ回し、お気に入り・再生回数も考慮します。同期オン時はPC版と共通の回数になります。")
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("再生・音量・シャッフル")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("再生回数をすべて0に戻します。同期している他の端末の回数も、同じように0になります。元に戻せません。", isPresented: $confirmResetCounts, titleVisibility: .visible) {
            Button("リセットする", role: .destructive) { Task { await counts?.reset() } }
            Button("キャンセル", role: .cancel) {}
        }
    }
}

/// 設定 →「保存・画質・データ統合」。
struct DownloadSettingsView: View {
    var downloads: DownloadService? = nil
    @AppStorage("downloadWiFiOnly") private var wifiOnly = false
    @AppStorage("downloadVideoHeight") private var videoHeight = 720
    @AppStorage("downloadPreferHEVC") private var preferHEVC = false
    @AppStorage("mergeAudioVideo") private var mergeAudioVideo = true
    @AppStorage("audioForStillVideo") private var audioForStillVideo = true

    var body: some View {
        Form {
            Section {
                Toggle("Wi-Fi接続時のみ保存", isOn: $wifiOnly)
                Picker("動画の画質", selection: $videoHeight) {
                    ForEach(DownloadService.heightChoices, id: \.self) { Text("\($0)p").tag($0) }
                }
                Toggle("高効率形式（HEVC）を優先（軽量・iPhone専用）", isOn: $preferHEVC)
                Toggle("1枚絵のみの動画は音声のみで保存（既定）", isOn: $audioForStillVideo)
            } header: {
                Text("保存の設定")
            } footer: {
                Text("動画を保存するときの画質と既定の動作です。480pは360pより見やすく720pより軽量です。高効率形式（HEVC）をオンにすると同じ解像度のまま映像の容量を抑えます（目安は25〜50%減。HEVCで保存できない動画は、720p・1080pを選んでいても480pのH.264になります。Windows版へZIP共有すると一部のPCで映像が表示されない場合があります）。1枚絵のみの動画をオンにすると、プレイリスト動画保存・自動動画保存で静止画のみの楽曲を自動で音声（M4A）として保存します。")
            }
            Section {
                Toggle("音声と動画のデータを統合する", isOn: $mergeAudioVideo)
                if let downloads {
                    DuplicateAudioOrganizeRow(downloads: downloads)
                }
            } header: {
                Text("音声・動画データの統合")
            } footer: {
                Text("オンにすると、動画をダウンロードするときに保存済みの音声があれば再利用し、完了後は重複する単独音声を自動で整理します。動画のみの保存でも曲モード・背面再生では動画内の音声を再生します。")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("保存・画質・データ統合")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct DuplicateAudioOrganizeRow: View {
    @ObservedObject var downloads: DownloadService
    @State private var candidates: [DownloadService.Duplicate] = []
    @State private var confirmOrganize = false
    @State private var resultMessage: String?

    private var busy: Bool {
        downloads.batch != nil || downloads.records.values.contains { $0.state.inProgress }
    }

    var body: some View {
        let currentDuplicates = downloads.duplicates
        let bytes = currentDuplicates.reduce(Int64(0)) { $0 + $1.audio.bytes }
        VStack(alignment: .leading, spacing: 6) {
            Button(downloads.organizing ? "重複音声を確認・整理中…" : "重複する音声を削除して軽量化") {
                candidates = downloads.duplicates
                resultMessage = nil
                if candidates.isEmpty {
                    resultMessage = "重複している保存音声はありません。"
                } else {
                    confirmOrganize = true
                }
            }
            .disabled(busy || downloads.organizing)
            Text(
                currentDuplicates.isEmpty
                    ? "現在、動画と重複する保存音声はありません。"
                    : "候補：\(currentDuplicates.count)件（最大 約\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)) を削減可能）"
            )
            .font(.caption)
            .foregroundStyle(Theme.muted)
            if let resultMessage, !resultMessage.isEmpty {
                Text(resultMessage)
                    .font(.caption)
                    .foregroundStyle(Theme.accent)
            }
        }
        .confirmationDialog(
            "候補は\(candidates.count)件です。動画に破損のない映像・音声があることを確認できた曲だけ単独音声を削除します。再生中・検証失敗の曲は残します。元に戻せません。",
            isPresented: $confirmOrganize,
            titleVisibility: .visible
        ) {
            Button("確認して重複音声を削除", role: .destructive) {
                Task {
                    await downloads.organize(candidates)
                    resultMessage = downloads.message
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }
}

/// iOS標準の「ショートカット」アプリから、Bilibiliの「共有」→「もっと」で楽曲追加画面を開くための案内。
/// App Extensionを増やさずAltStoreのApp ID上限を消費しない構成。
struct ShareShortcutGuideView: View {
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    var body: some View {
        List {
            Section {
                Text("Bilibiliアプリの「共有」→「もっと」から FavecusPlayer の楽曲追加画面を開けます。iOS標準の「ショートカット」アプリで1回だけ設定してください（App IDは消費しません）。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            }
            Section("ショートカットの作り方") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("1. 「ショートカット」アプリを開き、右上の「＋」で新規作成（名前例：FavecusPlayerに追加）")
                    Text("2. 画面下の「i」（詳細）→「共有シートに表示」をオンにし、受け入れる種類を「URL・テキスト」にする")
                    Text("3. アクション「URLをエンコード」を追加し、入力に「ショートカットの入力」を選ぶ")
                    Text("4. アクション「URL」を追加し、下の文字列の後ろに「URLエンコードされたテキスト」を繋げる")
                    Text("5. アクション「URLを開く」を追加し、手順4の「URL」を指定する")
                }
                .font(.footnote)
                .foregroundStyle(Theme.text)
                .padding(.vertical, 4)
            }
            Section("手順4で使うURLの先頭") {
                Text(IncomingAddLink.templateURL)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(Theme.accent)
                    .textSelection(.enabled)
                Button {
                    Clipboard.copy(IncomingAddLink.templateURL)
                    copied = true
                } label: {
                    Label(copied ? "コピーしました" : "URLの先頭をコピー", systemImage: copied ? "checkmark" : "doc.on.doc")
                }
                Button {
                    if let url = URL(string: "shortcuts://") { openURL(url) }
                } label: {
                    Label("「ショートカット」アプリを開く", systemImage: "arrow.up.forward.app")
                }
            }
            Section("使い方") {
                Text("Bilibiliの動画画面で「共有」→「もっと」を押し、下側の一覧から作成したショートカットを選ぶと、URLが入った状態で FavecusPlayer の楽曲追加画面が開きます。よく使う場合は「アクションを編集」から上部に固定できます。")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("共有シートから曲を追加")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 曲名から自動で取り除く語句の設定（PC版と同期。最大200語句）。
struct TitleCleanupWordsView: View {
    @ObservedObject var store: LibraryStore
    @State private var draft = ""
    @State private var pendingAddWord: String?

    private var words: [String] { store.document?.settings?.titleCleanupWords ?? [] }

    var body: some View {
        List {
            Section {
                HStack(spacing: 8) {
                    TextField("例：ニコカラ、純k投屏", text: $draft)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .submitLabel(.done)
                        .onSubmit { requestAddWord() }
                    Button("追加") { requestAddWord() }
                        .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || words.count >= 200)
                }
            } header: {
                Text("自動消去する語句（\(words.count) / 200）")
            } footer: {
                Text("登録した語句に一致する部分を曲名から自動で取り除きます。PC版と同期されます。追加した語句は既存の曲名にも適用されます。")
            }
            Section("登録済みの語句") {
                if words.isEmpty {
                    Text("登録されている語句はありません").font(.footnote).foregroundStyle(Theme.muted)
                } else {
                    ForEach(words, id: \.self) { word in
                        HStack {
                            Text(word)
                            Spacer()
                            Button(role: .destructive) { removeWord(word) } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(Theme.muted)
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("\(word)を削除")
                        }
                    }
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("自動消去単語")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "「\(pendingAddWord ?? "")」を追加しますか？既存のすべての曲名からもこの語句が取り除かれます（元に戻せません）。",
            isPresented: Binding(get: { pendingAddWord != nil }, set: { if !$0 { pendingAddWord = nil } }),
            titleVisibility: .visible
        ) {
            Button("追加して適用") {
                if let word = pendingAddWord { commitAddWord(word) }
                pendingAddWord = nil
            }
            Button("キャンセル", role: .cancel) { pendingAddWord = nil }
        }
    }

    private func requestAddWord() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, words.count < 200 else { return }
        let lower = trimmed.lowercased()
        if words.contains(where: { $0.lowercased() == lower }) { draft = ""; return }
        pendingAddWord = trimmed
    }

    private func commitAddWord(_ word: String) {
        let next = words + [word]
        draft = ""
        Task { await store.applyTitleCleanupWords(next, updatedAt: Int(Date().timeIntervalSince1970 * 1000), bySync: false, applyExisting: true) }
    }

    private func removeWord(_ word: String) {
        let next = words.filter { $0 != word }
        Task { await store.applyTitleCleanupWords(next, updatedAt: Int(Date().timeIntervalSince1970 * 1000), bySync: false, applyExisting: false) }
    }
}

/// 古いサムネイルキャッシュを一括削除して全曲を最新画質（最大1920px・1曲1枚）で再取得・再生成する管理画面。
struct ArtworkRefreshView: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var artwork: ArtworkStore
    let downloads: DownloadService?

    var body: some View {
        Group {
            if let downloads {
                ArtworkRefreshContent(store: store, artwork: artwork, downloads: downloads)
            } else {
                List {
                    Section {
                        Text("サムネイルの更新機能を利用できません。")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                    }
                }
                .scrollContentBackground(.hidden)
                .background(Theme.background)
            }
        }
        .navigationTitle("サムネイルの更新・管理")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ArtworkSummaryTrigger: Equatable {
    let revision: Int
    let isRunning: Bool
}

private struct ArtworkRefreshContent: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var artwork: ArtworkStore
    @ObservedObject var downloads: DownloadService
    @State private var cacheSummary: (files: Int, bytes: Int64) = (0, 0)
    @State private var loadedSummary = false
    @State private var confirmRebuild = false

    private var allEntries: [EntryItem] {
        store.document?.playlists.flatMap(\.entries) ?? []
    }

    private var isRunning: Bool {
        downloads.artworkRefresh?.isRunning == true
    }

    var body: some View {
        List {
            Section {
                LabeledContent("保存済みキャッシュ") {
                    if loadedSummary {
                        Text("\(cacheSummary.files)件・\(ByteCountFormatter.string(fromByteCount: cacheSummary.bytes, countStyle: .file))")
                            .foregroundStyle(Theme.muted)
                            .monospacedDigit()
                    } else {
                        ProgressView().controlSize(.small)
                    }
                }
            } header: {
                Text("現在の状態")
            } footer: {
                Text("旧版で保存された低画質サムネイルを含むサムネイル専用キャッシュのみが対象です。曲・プレイリスト・保存済みの動画や音声ファイルは削除されません。")
            }

            if let progress = downloads.artworkRefresh {
                Section("更新の状況") {
                    if progress.isRunning {
                        VStack(alignment: .leading, spacing: 8) {
                            if progress.total > 0 {
                                ProgressView(value: Double(progress.done), total: Double(progress.total))
                                    .tint(Theme.accent)
                                Text("更新中：\(progress.done) / \(progress.total)曲（更新 \(progress.updated)件・未取得 \(progress.failed)件）")
                                    .font(.footnote)
                                    .foregroundStyle(Theme.text)
                                    .monospacedDigit()
                            } else {
                                HStack(spacing: 8) {
                                    ProgressView().controlSize(.small)
                                    Text(progress.currentTitle.isEmpty ? "準備しています…" : progress.currentTitle)
                                        .font(.footnote)
                                        .foregroundStyle(Theme.text)
                                }
                            }
                            if progress.total > 0, !progress.currentTitle.isEmpty {
                                Text(progress.currentTitle)
                                    .font(.caption)
                                    .foregroundStyle(Theme.muted)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 4)

                        Button("更新を中止", role: .destructive) {
                            downloads.cancelArtworkRefresh()
                        }
                    } else if let status = progress.statusMessage, !status.isEmpty {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(Theme.text)
                    }
                }
            }

            Section {
                Button {
                    confirmRebuild = true
                } label: {
                    Label("古いサムネイルを削除してすべて更新", systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(isRunning)

                Button {
                    downloads.rebuildAllArtwork(entries: allEntries, mediaDirectory: store.mediaDirectory, clearExisting: false)
                } label: {
                    Label("未取得のサムネイルのみ取得", systemImage: "photo.badge.plus")
                }
                .disabled(isRunning)
            } header: {
                Text("操作")
            } footer: {
                Text("「古いサムネイルを削除してすべて更新」は、古い低画質画像をすべて削除したあと、ライブラリ内の全曲を最新画質（最大1920px・1曲1枚保存）で取得し直します。1:1枠は常に中央を切り抜きます。途中で中止した場合や制限がかかった場合は、「未取得のサムネイルのみ取得」から続きを再開できます。")
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .task(id: ArtworkSummaryTrigger(revision: artwork.revision, isRunning: isRunning)) {
            if loadedSummary && isRunning {
                // 更新中の連続 revision 変化では毎回ディスク走査せず間引く
                try? await Task.sleep(nanoseconds: 400_000_000)
                if Task.isCancelled { return }
            }
            let summary = await artwork.cacheSummaryAsync()
            if !Task.isCancelled {
                cacheSummary = summary
                loadedSummary = true
            }
        }
        .confirmationDialog(
            "保存済みのサムネイル画像（古い低画質画像を含む）をすべて削除し、ライブラリ内の全曲を最新画質で取得し直します。曲・プレイリスト・保存済みの動画や音声は消えません。",
            isPresented: $confirmRebuild,
            titleVisibility: .visible
        ) {
            Button("削除してすべて更新", role: .destructive) {
                downloads.rebuildAllArtwork(entries: allEntries, mediaDirectory: store.mediaDirectory, clearExisting: true)
            }
            Button("キャンセル", role: .cancel) {}
        }
    }
}
