import SwiftUI

// プレイリストの操作のポップアップ：新規・リストの編集・同じ場所のリスト・並べ替えと絞り込み。並びと言葉は、PC版（02-add.js・07-list-view.js）と同じ。

/// 名前だけを決めて、新しいプレイリストを作る。
struct NewPlaylistForm: View {
    let store: LibraryStore
    /// 中に作るリスト（nil ならホーム）。
    let parentId: String?
    var created: (String) -> Void = { _ in }
    @State private var name = ""
    @FocusState private var focused: Bool

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("プレイリスト名", text: $name)
                .focused($focused).submitLabel(.done).onSubmit(create)
                .fieldStyle()
                .padding(.horizontal, 6).padding(.top, 8)
                .onAppear { focused = true }
            PopupButtons { Button("作成", action: create).buttonStyle(SmallButtonStyle(kind: .main)).disabled(trimmed.isEmpty) }
        }
    }

    private func create() {
        guard !trimmed.isEmpty else { return }
        var action: [String: Any] = ["type": "create", "name": String(trimmed.prefix(60)), "select": false]
        if let parentId { action["parentId"] = parentId }
        let before = Set(store.document?.playlists.map(\.id) ?? [])
        Popup.close {
            Task {
                guard await store.performAsync(action), let id = store.document?.playlists.first(where: { !before.contains($0.id) })?.id else { return }
                created(id)
            }
        }
    }
}

/// プレイリストの編集。
struct ListMenu: View {
    private enum Page { case menu, lock, artwork, removeSaved, delete }

    @EnvironmentObject private var observer: ServicesObserver
    @ObservedObject var store: LibraryStore
    let library: LibraryActions
    let listId: String
    /// リストの画面から開いたときだけ：曲を選ぶ・並べ替える。
    let select: (() -> Void)?
    let reorder: (() -> Void)?
    /// 移動や削除で、開いている画面を動かす必要があるとき。
    let moved: () -> Void
    let deleted: () -> Void
    @State private var page = Page.menu
    @State private var deletesChildren = false
    @State private var rule: AutoDownloadRule?
    @State private var pendingName: String?

    static func show(from anchor: PopupAnchor, listId: String, library: LibraryActions, select: (() -> Void)? = nil, reorder: (() -> Void)? = nil, moved: @escaping () -> Void = {}, deleted: @escaping () -> Void = {}) {
        Popup.show(from: anchor, width: 300, maxHeight: 620) {
            ListMenu(library: library, listId: listId, select: select, reorder: reorder, moved: moved, deleted: deleted)
        }
    }

    private init(library: LibraryActions, listId: String, select: (() -> Void)?, reorder: (() -> Void)?, moved: @escaping () -> Void, deleted: @escaping () -> Void) {
        store = library.store
        self.library = library
        self.listId = listId
        self.select = select
        self.reorder = reorder
        self.moved = moved
        self.deleted = deleted
        _rule = State(initialValue: library.services.downloads?.autoDownloads?.rule(for: listId))
    }

    private var list: PlaylistItem? { store.document?.playlist(listId) }
    private var downloads: DownloadService? { library.services.downloads }
    private var inheritedLock: Bool { store.document?.inheritedLocks.contains(listId) == true }
    private var isLocked: Bool { list?.locked == true || inheritedLock }

    var body: some View {
        let _ = observer
        VStack(alignment: .leading, spacing: 0) {
            if let list {
                switch page {
                case .menu: menu(list)
                case .lock: lockPage(list)
                case .artwork: artworkPage
                case .removeSaved: removeSavedPage
                case .delete: deletePage(list)
                }
            } else {
                PopupText("このプレイリストは削除されています。")
            }
        }
    }

    // MARK: 最初のページ

    @ViewBuilder
    private func menu(_ list: PlaylistItem) -> some View {
        NameField(label: "プレイリスト名", value: pendingName ?? list.name, limit: 60) { name in
            guard store.document?.playlist(listId) != nil else { return }
            pendingName = name
            store.perform(["type": "rename", "playlistId": listId, "name": name])
        }
        SwitchRow("全体再生に含める", help: "オフにすると、ホームからの再生で、このリストと中のリストの曲を流しません。", isOn: Binding(get: { list.includeInAll != false }, set: { on in
            guard let current = store.document?.playlist(listId) else { return }
            store.perform(["type": "playlist-properties", "playlistId": listId, "name": pendingName ?? current.name, "includeInAll": on])
        }))
        .padding(.horizontal, 10)
        .onChange(of: list.name) { updated in
            if pendingName == updated { pendingName = nil }
        }
        if downloads?.autoDownloads != nil { autoSave(list).padding(.horizontal, 10) }
        PopupDivider()
        if let select { PopupItem("曲を選ぶ", icon: "checkmark.circle", action: select) }
        if let reorder { PopupItem("並べ替える", icon: "line.3.horizontal", action: reorder) }
        PopupItem("別の場所へ移動", icon: "arrow.turn.up.right") { library.open(LibrarySheet(.move(listId: listId), done: moved)) }
        if downloads != nil {
            PopupItem("曲を保存", icon: "arrow.down.circle") { library.open(LibrarySheet(.save(listId: listId))) }
            PopupItem("サムネイルを選び直す", icon: "photo", keepsOpen: true) { page = .artwork }
        }
        PopupItem("削除ロック", icon: isLocked ? "lock.fill" : "lock.open", keepsOpen: true) { page = .lock }
        PopupDivider()
        if savedTarget.saved.count > 0 { PopupItem("保存したデータを消す", icon: "arrow.down.circle.dotted", danger: true, keepsOpen: true) { page = .removeSaved } }
        PopupItem(isLocked ? "削除（ロック中）" : "プレイリストを削除", icon: "trash", danger: true, keepsOpen: true) { page = .delete }.disabled(isLocked)
    }

    @ViewBuilder
    private func autoSave(_ list: PlaylistItem) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            PickRow(title: "曲を自動で保存", options: [("off", "しない"), ("audio", "音声"), ("video", "動画")], value: rule?.kind ?? "off", help: "まだ保存していない曲と、これから追加する曲を保存します。") { kind in
                guard kind != "off" else { setRule(nil); return }
                setRule(AutoDownloadRule(kind: kind, includeChildren: rule?.includeChildren ?? false,
                                         audioForStillVideo: rule?.kind == "video" ? rule?.audioForStillVideo : DownloadService.defaultAudioForStillVideo))
            }
            if let rule, !list.childIds.isEmpty {
                SwitchRow("中のリストの曲も保存する", isOn: Binding(get: { rule.includeChildren }, set: { var next = rule; next.includeChildren = $0; setRule(next) }))
            }
            if let rule, rule.kind == "video" {
                SwitchRow("静止画だけの動画は音声で保存する", isOn: Binding(get: { rule.useAudioForStillVideo }, set: { var next = rule; next.audioForStillVideo = $0; setRule(next) }))
            }
        }
    }

    private func setRule(_ next: AutoDownloadRule?) {
        guard let downloads, let autoStore = downloads.autoDownloads else { return }
        autoStore.setRule(next, for: listId)
        rule = autoStore.rule(for: listId)
        if rule != nil { downloads.scheduleAutoDownload(resetPause: true, clearAttempted: true, delayNanoseconds: 1_500_000_000) }
    }

    // MARK: 続きのページ

    @ViewBuilder
    private func lockPage(_ list: PlaylistItem) -> some View {
        let own = list.locked == true, selfOnly = own && list.lockSelfOnly == true
        PopupTitle("間違えて削除しないようにする", back: { page = .menu })
        if inheritedLock { PopupText("上のリストのロックでも守られています。") }
        PopupItem("ロックしない", selected: !own) { setLock(false, includeChildren: own && !selfOnly) }
        PopupItem("このリストだけ", selected: selfOnly) { setLock(true, includeChildren: false) }
        PopupItem("中のリストも含める", selected: own && !selfOnly) { setLock(true, includeChildren: true) }
    }

    private func setLock(_ on: Bool, includeChildren: Bool) {
        store.perform(["type": "playlist-lock", "playlistId": listId, "locked": on, "includeChildren": includeChildren])
    }

    private var artworkPage: some View {
        let songs = store.document?.branch(listId).flatMap(\.entries) ?? []
        return PopupConfirm(title: "サムネイルを選び直す", message: "\(songs.count)曲の画像を、題名のロゴかキャラがはっきり分かるものへ選び直します。", button: "選び直す", cancel: { page = .menu }) {
            guard let document = store.document else { return }
            if downloads?.artworkRefresh?.isRunning == true { Toast.show("ほかのサムネイルを更新中です。終わってから、もう一度お試しください。"); return }
            downloads?.rebuildAllArtwork(entries: document.playlists.flatMap(\.entries), mediaDirectory: store.mediaDirectory, reselect: true, scope: Set(songs.map(\.id)))
            Toast.show("サムネイルを選び直しています。")
        }
    }

    /// このリストの曲のうち、ほかのリストが使っていない保存データ。
    private var savedTarget: (keys: [String], shared: Int, saved: (count: Int, bytes: Int64)) {
        guard let downloads, let list else { return ([], 0, (0, 0)) }
        let target = DownloadService.exclusiveKeys(target: list.entries, all: store.document?.playlists.flatMap(\.entries) ?? []) { downloads.entryKeys[$0.id] }
        return (target.keys, target.shared, downloads.savedSummary(keys: target.keys))
    }

    private var removeSavedPage: some View {
        let target = savedTarget
        let size = byteText(target.saved.bytes)
        let shared = target.shared > 0 ? "\nほかのリストにもある\(target.shared)曲の分は残します。" : ""
        return PopupConfirm(title: "保存したデータを消す", message: "このiPhoneに保存した音声と動画（\(size)）を消します。曲はリストに残ります。\(shared)", button: "消す", cancel: { page = .menu }) {
            Task {
                guard let downloads, downloads.savedSummary(keys: target.keys).count > 0 else { return }
                if let current = library.services.player?.current, list?.entries.contains(where: { $0.id == current.entryId }) == true { library.services.player?.stop() }
                _ = await downloads.removeOffline(keys: target.keys)
                Toast.show(downloads.savedSummary(keys: target.keys).count == 0 ? "保存したデータを消しました。" : "一部のデータを消せませんでした。もう一度お試しください。")
            }
        }
    }

    private func deletePage(_ list: PlaylistItem) -> some View {
        PopupConfirm(title: "「\(list.name)」を削除", message: "30日間は、設定の「最近削除」から戻せます。", button: "削除", cancel: { page = .menu }, run: {
            Task {
                if await store.performAsync(["type": "delete", "playlistId": listId, "includeChildren": deletesChildren]) { deleted() }
            }
        }) {
            if !list.childIds.isEmpty {
                SwitchRow("中のリストも削除する", help: "ほかの場所にも入っているリストは残ります。", isOn: $deletesChildren).padding(.horizontal, 8)
            }
        }
    }
}

/// 上のリストの再生と、同じ場所にあるプレイリストへの切り替え。
struct WhereMenu: View {
    let document: LibraryDocument
    let listId: String
    /// 上のリスト全体の再生。引数：シャッフルするか。
    let playParent: (name: String, run: (Bool) -> Void)?
    let open: ([String]) -> Void

    var body: some View {
        let chain = document.path(to: listId) ?? [listId]
        let above = Array(chain.dropLast())
        VStack(alignment: .leading, spacing: 0) {
            if let playParent {
                PopupItem("「\(playParent.name)」を全部再生", icon: "play.fill") { playParent.run(false) }
                PopupItem("「\(playParent.name)」をシャッフル", icon: "shuffle") { playParent.run(true) }
                PopupDivider()
            }
            ForEach(document.children(of: above.last)) { list in
                PopupItem(list.name, selected: list.id == listId) { if list.id != listId { open(above + [list.id]) } }
            }
        }
    }
}

/// 並べ替えと絞り込み。選ぶと、すぐ反映する。
struct SortMenu: View {
    @ObservedObject var views: ListViewStore
    let listId: String
    let hasChildren: Bool
    /// iPhoneの中のファイルの曲もあるときだけ、種類で絞り込める。
    let hasFiles: Bool
    let changed: () -> Void

    private var view: EntryViewSetting { views.view(for: listId) ?? EntryViewSetting() }

    private func update(_ edit: (inout EntryViewSetting) -> Void) {
        var next = view
        edit(&next)
        views.set(next, for: listId)
        changed()
    }

    private func options(_ values: [String], _ label: (String) -> String) -> [(String, String)] { values.map { ($0, label($0)) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Group {
                PickRow(title: "並べ替え", options: options(EntryViewSetting.sorts) { EntryViewSetting.label(sort: $0) }, value: view.sort) { value in update { $0.sort = value } }
                if hasChildren {
                    PickRow(title: "中のリスト", options: [("manual", "手動"), ("name", "名前順"), ("count-desc", "曲が多い順"), ("count-asc", "曲が少ない順")], value: view.childSort ?? "manual") { value in
                        update { $0.childSort = value == "manual" ? nil : value }
                    }
                }
            }
            .padding(.horizontal, 8)
            ChipField(title: "お気に入り", options: options(EntryViewSetting.favorites) { EntryViewSetting.label(favorite: $0) }, value: view.favorite) { value in update { $0.favorite = value } }
            ChipField(title: "保存", options: options(EntryViewSetting.saveds) { EntryViewSetting.label(saved: $0) }, value: view.saved) { value in update { $0.saved = value } }
            if hasFiles {
                ChipField(title: "種類", options: options(EntryViewSetting.sources) { EntryViewSetting.label(source: $0) }, value: view.source) { value in update { $0.source = value } }
            }
            ChipField(title: "再生", options: options(EntryViewSetting.playeds) { EntryViewSetting.label(played: $0) }, value: view.played) { value in update { $0.played = value } }
            if view.isActive {
                PopupDivider()
                PopupItem("元に戻す", icon: "arrow.uturn.backward", keepsOpen: true) { update { $0 = EntryViewSetting() } }
            }
        }
    }
}
