import SwiftUI

/// 保存のタブ：保存できなかった曲・保存中・保存した曲。
struct DownloadsTab: View {
    @ObservedObject var store: LibraryStore
    let library: LibraryActions
    @Binding var showPlayer: Bool
    let openSettings: @MainActor () -> Void

    var body: some View {
        NavigationStack {
            Group {
                if let downloads = library.services.downloads {
                    DownloadsList(store: store, downloads: downloads, library: library, openSettings: openSettings)
                } else {
                    Note("保存を使えません。").padding(16).frame(maxHeight: .infinity, alignment: .top)
                }
            }
            .background(Theme.background)
            .navigationTitle("保存")
            .navigationBarTitleDisplayMode(.inline)
        }
        .miniPlayer(library.services, showPlayer: $showPlayer)
    }
}

private struct DownloadItem: Identifiable {
    let entry: EntryItem
    let playlistId: String
    let key: String
    let record: DeviceMediaRecord
    var id: String { record.id }
}

private struct DownloadListSnapshot {
    var active: [DownloadItem] = []
    var problems: [DownloadItem] = []
    var saved: [DownloadItem] = []
    var savedBytes: Int64 = 0
}

private struct DownloadsList: View {
    @EnvironmentObject private var observer: ServicesObserver
    @ObservedObject var store: LibraryStore
    @ObservedObject var downloads: DownloadService
    let library: LibraryActions
    let openSettings: @MainActor () -> Void
    @State private var query = ""
    /// 表示する形式（空はすべて）。
    @State private var kind = ""
    @State private var problemLimit = 10
    @State private var waitingLimit = 20
    @State private var savedLimit = 50
    @State private var now = Date()
    @State private var free: Int64?
    @State private var snapshot = DownloadListSnapshot()

    private var words: [String] {
        PlaylistEntryFilter.normalize(query.trimmingCharacters(in: .whitespacesAndNewlines)).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private func matches(_ entry: EntryItem, _ words: [String]) -> Bool {
        guard !words.isEmpty else { return true }
        let text = PlaylistEntryFilter.normalize("\(entry.title) \(entry.videoId ?? "")")
        return words.allSatisfy { text.contains($0) }
    }

    /// 進み具合（downloads.progress）の連続更新ごとに全プレイリスト走査・ソートを繰り返さないよう、状態変化時だけ集計する。
    private func refreshSnapshot() {
        var seen = Set<String>()
        var next = DownloadListSnapshot()
        for list in store.document?.playlists ?? [] {
            for entry in list.entries where entry.type == "bilibili" {
                guard let key = downloads.entryKeys[entry.id] else { continue }
                for kind in ["audio", "video"] {
                    guard let record = downloads.record(key: key, kind: kind), record.state != .notDownloaded, seen.insert(record.id).inserted else { continue }
                    let item = DownloadItem(entry: entry, playlistId: list.id, key: key, record: record)
                    if record.state.inProgress { next.active.append(item) }
                    else if downloads.isRecentProblem(record, now: now) { next.problems.append(item) }
                    else if record.state == .completed { next.saved.append(item) }
                }
            }
        }
        next.problems.sort { $0.record.updatedAt > $1.record.updatedAt }
        next.saved.sort { $0.record.updatedAt > $1.record.updatedAt }
        next.savedBytes = downloads.records.values.reduce(0) { $1.state == .completed ? $0 + $1.bytes : $0 }
        snapshot = next
        free = downloads.freeBytes()
    }

    var body: some View {
        let _ = observer
        let words = self.words
        let problems = snapshot.problems.filter { matches($0.entry, words) }
        let active = snapshot.active.filter { matches($0.entry, words) }
        let waiting = downloads.downloadQueue.filter { matches($0.entry, words) }
        let saved = snapshot.saved.filter { (kind.isEmpty || $0.record.kind == kind) && matches($0.entry, words) }
        VStack(spacing: 0) {
            SearchField(prompt: "保存した曲を検索", text: $query).padding(.horizontal, 16).padding(.vertical, 8)
            List {
                if let message = downloads.message, !message.isEmpty { messageRow(message) }
                if !problems.isEmpty {
                    heading("保存できなかった曲") {
                        if problems.count > 1, words.isEmpty { link("すべて消す") { Task { await downloads.reload() } } }
                    }
                    ForEach(problems.prefix(problemLimit)) { problemRow($0) }
                    moreRow(problems.count, limit: $problemLimit)
                }
                if !active.isEmpty || !waiting.isEmpty {
                    heading("保存中") {
                        if active.count + waiting.count > 1, words.isEmpty { cancelAll(active.count + waiting.count) }
                    }
                    ForEach(active) { activeRow($0) }
                    ForEach(waiting.prefix(waitingLimit)) { waitingRow($0) }
                    moreRow(waiting.count, limit: $waitingLimit)
                }
                heading("使用中 \(byteText(snapshot.savedBytes))") {
                    if let free { SectionLabel(text: "空き \(byteText(free))") }
                }
                Chips([("", "すべて"), ("video", "動画"), ("audio", "音声だけ")], value: kind) { kind = $0 }
                    .modifier(PlainListRow(bottom: 8))
                if saved.isEmpty { Note(words.isEmpty ? "保存した曲はありません。" : "見つかりませんでした。").modifier(PlainListRow()) }
                ForEach(saved.prefix(savedLimit)) { savedRow($0) }
                moreRow(saved.count, limit: $savedLimit)
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
        }
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                PopupButton { anchor in
                    Popup.show(from: anchor, width: 290) {
                        SaveMenu(downloads: downloads, openSettings: openSettings) { library.services.player?.stop() }
                    }
                } label: {
                    Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44)
                }
                .accessibilityLabel("保存の操作")
            }
        }
        .onAppear { now = Date(); refreshSnapshot() }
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
                await downloads.reconcile()
            }
        }
    }

    // MARK: 見出しと操作

    private func heading<Trailing: View>(_ text: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 8) {
            SectionLabel(text: text).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            trailing()
        }
        .monospacedDigit()
        .frame(minHeight: 32)
        .modifier(PlainListRow(top: 8))
    }

    private func link(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action).font(.system(size: 13)).foregroundStyle(Theme.accent).buttonStyle(.borderless)
    }

    private func cancelAll(_ count: Int) -> some View {
        PopupButton { anchor in
            Popup.show(from: anchor, width: 290) {
                PopupConfirm(title: "すべて取り消す", message: "\(count)件の保存を取り消します。保存した曲は残ります。", button: "すべて取り消す", cancel: { Popup.close() }) {
                    downloads.cancelWaiting()
                    for item in snapshot.active { downloads.cancel(key: item.key, kind: item.record.kind) }
                }
            }
        } label: {
            Text("すべて取り消す").font(.system(size: 13)).foregroundStyle(Theme.accent)
        }
        .buttonStyle(.borderless)
    }

    private func messageRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 4) {
            Note(message, warning: true)
            iconButton("xmark", label: "知らせを閉じる") { downloads.message = nil }
        }
        .modifier(PlainListRow(trailing: 8))
    }

    @ViewBuilder
    private func moreRow(_ count: Int, limit: Binding<Int>) -> some View {
        if count > limit.wrappedValue {
            Button { limit.wrappedValue += 50 } label: { Text("さらに表示").frame(maxWidth: .infinity) }
                .buttonStyle(SmallButtonStyle())
                .modifier(PlainListRow(top: 8, bottom: 8))
        }
    }

    private func iconButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel(label)
    }

    // MARK: 曲の行

    private func problemRow(_ item: DownloadItem) -> some View {
        SavedSongRow(item: item.entry, key: item.key, playlistId: item.playlistId, services: library.services) {
            Text(item.record.message ?? "保存できませんでした。").foregroundStyle(Theme.warning).lineLimit(2)
        } trailing: {
            Button("もう一度") { downloads.save(entry: item.entry, kind: item.record.kind) }.buttonStyle(SmallButtonStyle())
            iconButton("xmark", label: "一覧から消す") { Task { await downloads.remove(key: item.key, kind: item.record.kind) } }
        }
    }

    private func activeRow(_ item: DownloadItem) -> some View {
        SavedSongRow(item: item.entry, key: item.key, playlistId: item.playlistId, services: library.services) {
            SavingState(downloads: downloads, record: item.record)
        } trailing: {
            iconButton("xmark", label: "\(item.entry.title)の保存を取り消す") { downloads.cancel(key: item.key, kind: item.record.kind) }
        }
    }

    private func waitingRow(_ item: DownloadService.QueuedDownload) -> some View {
        SavedSongRow(item: item.entry, key: item.key, playlistId: nil, services: library.services) {
            Text("保存待ち").foregroundStyle(Theme.muted)
        } trailing: {
            iconButton("xmark", label: "\(item.entry.title)の保存を取り消す") { downloads.cancel(key: item.key, kind: item.kind) }
        }
    }

    private func savedSummary(_ record: DeviceMediaRecord) -> String {
        var parts = [record.kind == "video" ? "動画" : "音声"]
        if record.kind == "video", record.quality > 0 { parts.append("\(record.quality)p") }
        if let codec = record.codecLabel { parts.append(codec) }
        parts.append(byteText(record.bytes))
        return parts.joined(separator: " ")
    }

    private func savedRow(_ item: DownloadItem) -> some View {
        SavedSongRow(item: item.entry, key: item.key, playlistId: item.playlistId, services: library.services) {
            VStack(alignment: .leading, spacing: 2) {
                Text(savedSummary(item.record)).foregroundStyle(Theme.muted)
                if let note = item.record.codecNote, !note.isEmpty {
                    Text(note).foregroundStyle(Theme.muted).lineLimit(2)
                }
            }
        } trailing: {
            SavedMark(kind: item.record.kind == "video" ? .video : .audio)
            PopupButton { SongMenu.show(from: $0, entry: item.entry, listId: item.playlistId, library: library) } label: {
                Image(systemName: "ellipsis").foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("曲のメニュー")
        }
    }
}

/// 保存の一覧の1行。押すと、曲があるリストの範囲で再生する。
private struct SavedSongRow<Detail: View, Trailing: View>: View {
    let item: EntryItem
    let key: String
    let playlistId: String?
    let services: Services
    @ViewBuilder let detail: Detail
    @ViewBuilder let trailing: Trailing

    private func play() {
        guard let playlistId, let player = services.player, player.canPlay(item) else { return }
        Task { await player.play(entryId: item.id, scope: playlistId) }
    }

    var body: some View {
        HStack(spacing: 4) {
            HStack(spacing: 10) {
                SongArtworkTile(loader: services.artwork.rows, key: key, side: 78, corner: 7)
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title.isEmpty ? "（無題）" : item.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    detail.font(.system(size: 12)).monospacedDigit()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: play)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(playlistId == nil ? [] : .isButton)
            trailing
        }
        .frame(minHeight: 64)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 8))
        .listRowBackground(Theme.background)
        .listRowSeparatorTint(Theme.rowLine)
    }
}

/// 保存中の曲の、進み具合。
private struct SavingState: View {
    @ObservedObject var downloads: DownloadService
    let record: DeviceMediaRecord

    var body: some View {
        if let message = record.message, !message.isEmpty {
            Text(message).foregroundStyle(Theme.muted).lineLimit(1)
        } else if record.state == .processing || record.state == .validating {
            Text("仕上げています").foregroundStyle(Theme.muted)
        } else if let value = downloads.progress[record.id] {
            ProgressView(value: value).tint(Theme.accent).padding(.trailing, 8)
        } else {
            Text("準備しています").foregroundStyle(Theme.muted)
        }
    }
}

/// 曲ではない行（見出し・選択ボタンなど）の余白。
private struct PlainListRow: ViewModifier {
    var top: CGFloat = 0
    var bottom: CGFloat = 0
    var trailing: CGFloat = 16

    func body(content: Content) -> some View {
        content
            .listRowInsets(EdgeInsets(top: top, leading: 16, bottom: bottom, trailing: trailing))
            .listRowSeparator(.hidden)
            .listRowBackground(Theme.background)
    }
}

/// 右上の「…」。
private struct SaveMenu: View {
    @ObservedObject var downloads: DownloadService
    let openSettings: @MainActor () -> Void
    let stopPlayback: @MainActor () -> Void
    @AppStorage("downloadWiFiOnly") private var wifiOnly = false
    @State private var confirming = false

    private var busy: Bool {
        downloads.batch != nil || !downloads.downloadQueue.isEmpty || downloads.organizing || downloads.records.values.contains { $0.state.inProgress }
    }
    private var saved: [DeviceMediaRecord] { downloads.records.values.filter { $0.state == .completed } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if confirming {
                PopupConfirm(title: "保存したデータをすべて消す", message: "\(byteText(saved.reduce(0) { $0 + $1.bytes }))の音声と動画を消します。曲はリストに残ります。", button: "すべて消す", cancel: { confirming = false }, run: removeAll)
            } else {
                SwitchRow("Wi-Fiのときだけ保存", isOn: $wifiOnly).padding(.horizontal, 10)
                PopupDivider()
                PopupItem("保存の設定", icon: "gearshape", action: openSettings)
                PopupDivider()
                PopupItem("保存したデータをすべて消す", icon: "trash", danger: true, keepsOpen: true) { confirming = true }
                    .disabled(busy || saved.isEmpty)
                if busy, !saved.isEmpty { PopupText("保存が終わると、すべて消せるようになります。") }
            }
        }
    }

    private func removeAll() {
        Task {
            stopPlayback()
            guard let done = await downloads.removeAllOffline() else { Toast.show("保存が終わってから、もう一度お試しください。"); return }
            Toast.show(done.failed == 0 ? "保存したデータをすべて消しました。" : "\(done.count)件を消しました。\(done.failed)件は消せませんでした。")
        }
    }
}
