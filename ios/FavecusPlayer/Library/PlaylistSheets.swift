import SwiftUI

// 一覧から選ぶ必要がある操作の画面（下から出る）：別のリストへ・移動・ほかのリストから追加・まとめて保存。

/// 曲やプレイリストの操作で使う部品一式。画面ごとに、シートの出し方（open）と、リストへの移り方（reveal）だけが違う。
@MainActor
struct LibraryActions {
    let store: LibraryStore
    let services: Services
    let open: (LibrarySheet) -> Void
    /// ホームから順のリストのIDと、その中の曲（nil ならリストだけ）を表示する。
    var reveal: (_ chain: [String], _ entryId: String?) -> Void
}

struct LibrarySheet: Identifiable, Equatable {
    enum Kind {
        case transfer(listId: String, entryIds: [String])
        case move(listId: String)
        case pick(listId: String)
        case save(listId: String)
    }

    let id = UUID()
    let kind: Kind
    /// 決定して、反映が終わったあと。
    let done: () -> Void

    init(_ kind: Kind, done: @escaping () -> Void = {}) {
        self.kind = kind
        self.done = done
    }

    static func == (lhs: LibrarySheet, rhs: LibrarySheet) -> Bool { lhs.id == rhs.id }
}

struct LibrarySheetView: View {
    let sheet: LibrarySheet
    let store: LibraryStore
    let services: Services

    var body: some View {
        Group {
            switch sheet.kind {
            case .transfer(let listId, let entryIds): TransferSheet(store: store, services: services, listId: listId, entryIds: entryIds, done: sheet.done)
            case .move(let listId): MovePlaylistSheet(store: store, services: services, listId: listId, done: sheet.done)
            case .pick(let listId): PickSongsSheet(store: store, services: services, listId: listId)
            case .save(let listId):
                if let downloads = services.downloads { SaveListSheet(store: store, downloads: downloads, listId: listId) }
            }
        }
        .environmentObject(AppEnvironment.shared.observer)
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
    }
}

/// 下から出る画面の枠：左にキャンセル、右に決定。
struct SheetPage<Content: View>: View {
    let title: String
    var confirm: String?
    var enabled = true
    var action: @MainActor () -> Void = {}
    @ViewBuilder let content: Content
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) { content }
                    .padding(.horizontal, 16).padding(.top, 14).padding(.bottom, 40)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(confirm == nil ? "閉じる" : "キャンセル") { dismiss() } }
                if let confirm {
                    ToolbarItem(placement: .confirmationAction) { Button(confirm) { action(); dismiss() }.disabled(!enabled) }
                }
            }
        }
    }
}

/// 最近、行き先に選んだリスト（最大5つ）。
enum RecentLists {
    private static let defaultsKey = "recentDestinationPlaylistIds"

    static var ids: [String] { UserDefaults.standard.stringArray(forKey: defaultsKey) ?? [] }

    static func add(_ picked: [String]) {
        guard !picked.isEmpty else { return }
        var merged: [String] = []
        for id in picked + ids where !merged.contains(id) && merged.count < 5 { merged.append(id) }
        UserDefaults.standard.set(merged, forKey: defaultsKey)
    }
}

/// リストの画像（16:9）。
struct ListThumbnail: View {
    let list: PlaylistItem?
    let document: LibraryDocument?
    let services: Services
    let width: CGFloat
    var corner: CGFloat = 7

    var body: some View {
        PlaylistCover(image: list.flatMap { firstCover(of: $0, document: document, services: services) }, placeholderSize: width * 0.22)
            .frame(width: width, height: width * 9 / 16)
            .clipShape(RoundedRectangle(cornerRadius: corner))
            .overlay(RoundedRectangle(cornerRadius: corner).stroke(Theme.coverLine, lineWidth: 1))
            .allowsHitTesting(false)
    }
}

/// 行き先を選ぶ、開け閉めできるプレイリストの一覧。
struct PlaylistTree: View {
    private struct Row: Identifiable {
        let id: String
        let list: PlaylistItem
        let depth: Int
    }

    @EnvironmentObject private var observer: ServicesObserver
    let document: LibraryDocument?
    let services: Services
    @Binding var picked: Set<String>
    /// 1つだけ選ぶ。
    var single = false
    /// 「ホーム」も選べる（IDは空文字）。
    var home = false
    var disabled: Set<String> = []
    @State private var open: Set<String>
    @State private var query = ""
    private let recent: [String]

    init(document: LibraryDocument?, services: Services, picked: Binding<Set<String>>, single: Bool = false, home: Bool = false, disabled: Set<String> = []) {
        self.document = document
        self.services = services
        _picked = picked
        self.single = single
        self.home = home
        self.disabled = disabled
        // 初めから選んであるリストが見えるように、上のリストを開いておく
        _open = State(initialValue: Set(picked.wrappedValue.flatMap { document?.path(to: $0)?.dropLast() ?? [] }))
        recent = home ? [] : RecentLists.ids.filter { !disabled.contains($0) && document?.playlist($0) != nil }
    }

    private var words: [String] { PlaylistEntryFilter.normalize(query).split(whereSeparator: \.isWhitespace).map(String.init) }

    private var rows: [Row] {
        guard let document else { return [] }
        let words = self.words
        var result: [Row] = [], seen = Set<String>()
        func visit(_ id: String, _ depth: Int) {
            guard seen.insert(id).inserted, let list = document.playlist(id) else { return }
            if words.isEmpty {
                result.append(Row(id: id, list: list, depth: depth))
                if open.contains(id) { list.childIds.forEach { visit($0, depth + 1) } }
            } else {
                let name = PlaylistEntryFilter.normalize(list.name)
                if words.allSatisfy({ name.contains($0) }) { result.append(Row(id: id, list: list, depth: 0)) }
                list.childIds.forEach { visit($0, 0) }
            }
        }
        document.rootPlaylistIds.forEach { visit($0, 0) }
        return result
    }

    private func pick(_ id: String) {
        if single { picked = [id] } else if picked.contains(id) { picked.remove(id) } else { picked.insert(id) }
    }

    var body: some View {
        let _ = observer
        let rows = self.rows
        VStack(alignment: .leading, spacing: 10) {
            SearchField(prompt: "プレイリスト名で検索", text: $query)
            if words.isEmpty, !recent.isEmpty {
                SectionLabel(text: "最近選んだリスト")
                box { ForEach(recent, id: \.self) { id in if let list = document?.playlist(id) { row(list, depth: 0, folds: false) } } }
                SectionLabel(text: "すべてのプレイリスト").padding(.top, 6)
            }
            if rows.isEmpty, !home || !words.isEmpty {
                Note(words.isEmpty ? "プレイリストはまだありません。" : "見つかりませんでした。")
            } else {
                box {
                    if home, words.isEmpty { line(id: "", name: "ホーム", depth: 0) { Image(systemName: "house").foregroundStyle(Theme.popupIcon).frame(width: 46, height: 26) } }
                    ForEach(rows) { item in row(item.list, depth: item.depth, folds: words.isEmpty) }
                }
            }
        }
    }

    private func box<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        LazyVStack(spacing: 0) { content() }
            .padding(4)
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.rowBorder, lineWidth: 1))
    }

    private func row(_ list: PlaylistItem, depth: Int, folds: Bool) -> some View {
        HStack(spacing: 0) {
            line(id: list.id, name: list.name, depth: depth) { ListThumbnail(list: list, document: document, services: services, width: 46, corner: 5) }
            if folds, !list.childIds.isEmpty {
                let isOpen = open.contains(list.id)
                Button { if isOpen { open.remove(list.id) } else { open.insert(list.id) } } label: {
                    Image(systemName: isOpen ? "chevron.up" : "chevron.down").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.popupIcon).frame(width: 44, height: 44).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isOpen ? "\(list.name)を閉じる" : "\(list.name)の中を見る")
            }
        }
        .background(RoundedRectangle(cornerRadius: 9).fill(picked.contains(list.id) ? Theme.selected : .clear))
    }

    private func line<Icon: View>(id: String, name: String, depth: Int, @ViewBuilder icon: () -> Icon) -> some View {
        let on = picked.contains(id), off = disabled.contains(id)
        return Button { pick(id) } label: {
            HStack(spacing: 10) {
                CheckMark(on: on)
                icon()
                Text(name).font(.system(size: 15)).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.leading, 8 + CGFloat(min(depth, 6)) * 18)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
            .opacity(off ? 0.35 : 1)
        }
        .buttonStyle(.plain)
        .disabled(off)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// 選んだ曲を、別のリストへ追加または移動する。
private struct TransferSheet: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    let listId: String
    let entryIds: [String]
    let done: () -> Void
    @State private var mode = "copy"
    @State private var picked: Set<String> = []

    var body: some View {
        SheetPage(title: entryIds.count > 1 ? "\(entryIds.count)曲を別のリストへ" : "別のリストへ", confirm: "決定", enabled: !picked.isEmpty, action: run) {
            Chips([("copy", "追加（今のリストにも残す）"), ("move", "移動")], value: mode) { mode = $0 }
            PopupButton { anchor in
                Popup.show(from: anchor, width: 300) { NewPlaylistForm(store: store, parentId: nil) { picked.insert($0) } }
            } label: {
                Label("新規プレイリスト", systemImage: "plus").frame(maxWidth: .infinity)
            }
            .buttonStyle(SmallButtonStyle())
            PlaylistTree(document: store.document, services: services, picked: $picked, disabled: [listId])
        }
    }

    private func run() {
        guard let document = store.document else { return }
        let ids = document.flattenedChoices().map(\.id).filter(picked.contains)
        let place = ids.count == 1 ? "「\(document.playlist(ids[0])?.name ?? "")」" : "\(ids.count)個のリスト"
        let copies = mode == "copy"
        RecentLists.add(ids)
        Task {
            guard await store.performAsync(["type": "entries-transfer", "playlistId": listId, "entryIds": entryIds, "destinationIds": ids, "mode": mode]) else { return }
            if copies { Toast.show("\(place)へ追加しました。") } // 移動は「元に戻す」付きの知らせが出る
            done()
        }
    }
}

/// プレイリストを、ホームか別のリストの中へ移す。
private struct MovePlaylistSheet: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    let listId: String
    let done: () -> Void
    @State private var picked: Set<String>
    private let before: String

    init(store: LibraryStore, services: Services, listId: String, done: @escaping () -> Void) {
        self.store = store
        self.services = services
        self.listId = listId
        self.done = done
        before = store.document?.path(to: listId)?.dropLast().last ?? ""
        _picked = State(initialValue: [before])
    }

    var body: some View {
        let own = Set(store.document?.branch(listId).map(\.id) ?? [listId])
        SheetPage(title: "「\(store.document?.playlist(listId)?.name ?? "")」を移動", confirm: "移動", enabled: picked != [before], action: run) {
            PlaylistTree(document: store.document, services: services, picked: $picked, single: true, home: true, disabled: own)
        }
    }

    private func run() {
        guard let target = picked.first else { return }
        var action: [String: Any] = ["type": "playlist-move", "playlistId": listId]
        if !target.isEmpty { action["parentId"] = target }
        Task { if await store.performAsync(action) { done() } }
    }
}

/// ほかのリストの曲を選んで、このリストにも追加する。
private struct PickSongsSheet: View {
    private struct Row: Identifiable {
        let id: String
        let entry: EntryItem
        let listId: String
        let listName: String
        let words: String
    }

    @ObservedObject var store: LibraryStore
    let services: Services
    let listId: String
    @State private var picked: Set<String> = []
    @State private var query = ""
    @State private var limit = 60
    private let all: [Row]

    init(store: LibraryStore, services: Services, listId: String) {
        self.store = store
        self.services = services
        self.listId = listId
        var rows: [Row] = []
        for list in store.document?.playlists ?? [] where list.id != listId {
            for entry in list.entries {
                rows.append(Row(id: entry.id, entry: entry, listId: list.id, listName: list.name, words: PlaylistEntryFilter.normalize("\(entry.title) \(entry.videoId ?? "") \(list.name)")))
            }
        }
        all = rows
    }

    var body: some View {
        let words = PlaylistEntryFilter.normalize(query).split(whereSeparator: \.isWhitespace).map(String.init)
        let found = words.isEmpty ? all : all.filter { row in words.allSatisfy { row.words.contains($0) } }
        SheetPage(title: "「\(store.document?.playlist(listId)?.name ?? "")」に追加", confirm: picked.isEmpty ? "追加" : "\(picked.count)曲を追加", enabled: !picked.isEmpty, action: run) {
            SearchField(prompt: "曲名・リスト名で検索", text: $query)
            if found.isEmpty { Note(words.isEmpty ? "ほかのリストに曲はありません。" : "見つかりませんでした。") }
            LazyVStack(spacing: 0) {
                ForEach(found.prefix(limit)) { row in line(row) }
            }
            if found.count > limit { Button("さらに表示") { limit += 60 }.buttonStyle(SmallButtonStyle(fills: true)) }
        }
        .onChange(of: query) { _ in limit = 60 }
    }

    private func line(_ row: Row) -> some View {
        let on = picked.contains(row.id)
        return Button { if on { picked.remove(row.id) } else { picked.insert(row.id) } } label: {
            HStack(spacing: 10) {
                CheckMark(on: on)
                SongArtworkTile(loader: services.artwork.rows, key: services.downloads?.entryKeys[row.id], side: 78, corner: 7)
                VStack(alignment: .leading, spacing: 2) {
                    Text(row.entry.title.isEmpty ? "（無題）" : row.entry.title).font(.system(size: 14.5, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                    Text(row.listName).font(.system(size: 12)).foregroundStyle(Theme.muted).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(minHeight: 64)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .overlay(alignment: .bottom) { Theme.rowLine.frame(height: 1) }
    }

    private func run() {
        let chosen = all.filter { picked.contains($0.id) }
        var sources: [String] = []
        for row in chosen where !sources.contains(row.listId) { sources.append(row.listId) }
        Task {
            let before = store.document?.playlist(listId)?.entries.count ?? 0
            var failed = false
            for source in sources where !failed {
                failed = await !store.performAsync(["type": "entries-transfer", "playlistId": source, "entryIds": chosen.filter { $0.listId == source }.map(\.id), "destinationIds": [listId], "mode": "copy"])
            }
            let added = (store.document?.playlist(listId)?.entries.count ?? 0) - before
            if failed { // 理由は、お知らせに出る
                if added > 0 { Toast.show("\(added)曲を追加しました。残りは追加できませんでした。") }
                return
            }
            Toast.show(added == chosen.count ? "\(added)曲を追加しました。" : "\(added)曲を追加しました。\(chosen.count - added)曲は、このリストに入っていました。")
        }
    }
}

/// リストの曲を、まとめて保存する。保存済み・保存中の曲は飛ばす。
private struct SaveListSheet: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var downloads: DownloadService
    let listId: String
    @Environment(\.dismiss) private var dismiss
    @State private var kind = "video"
    @State private var includesChildren = true
    @AppStorage("downloadVideoHeight") private var videoHeight = 720
    @AppStorage("audioForStillVideo") private var audioForStillVideo = true

    private var pending: [EntryItem] {
        guard let document = store.document else { return [] }
        let lists = includesChildren ? document.branch(listId) : [document.playlist(listId)].compactMap { $0 }
        return lists.flatMap(\.entries).filter { entry in
            guard entry.type == "bilibili" else { return false }
            guard let key = downloads.entryKeys[entry.id] else { return true }
            return !downloads.covered(key: key, kind: kind, audioForStillVideo: kind == "video" && audioForStillVideo) && !downloads.isWaiting(key: key, kind: kind)
        }
    }

    var body: some View {
        let targets = pending
        let height = DownloadService.heightChoices.contains(videoHeight) ? videoHeight : 720
        SheetPage(title: "「\(store.document?.playlist(listId)?.name ?? "")」を保存") {
            ChipField(title: "形式", options: [("audio", "音声だけ"), ("video", "動画")], value: kind) { kind = $0 }
            if kind == "video" {
                ChipField(title: "画質", options: DownloadService.heightChoices.map { ($0, "\($0)p") }, value: height) { videoHeight = $0 }
                SwitchRow("静止画だけの動画は音声で保存する", isOn: $audioForStillVideo).padding(.horizontal, 6)
            }
            if store.document?.playlist(listId)?.childIds.isEmpty == false {
                SwitchRow("中のリストの曲も保存する", isOn: $includesChildren).padding(.horizontal, 6)
            }
            Button(targets.isEmpty ? "すべて保存済みです" : "\(targets.count)曲を保存") {
                downloads.saveAll(entries: targets, kind: kind, height: height, audioForStillVideo: kind == "video" && audioForStillVideo)
                dismiss()
            }
            .buttonStyle(SmallButtonStyle(kind: .main, fills: true))
            .disabled(targets.isEmpty)
            .padding(.top, 8)
        }
        .presentationDetents([.medium, .large])
    }
}
