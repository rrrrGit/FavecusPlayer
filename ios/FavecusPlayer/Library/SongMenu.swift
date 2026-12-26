import SwiftUI
import UIKit

/// 1曲の操作（曲の行・検索結果・保存の一覧・再生画面の「…」で共通）。並びと言葉は、PC版の EntryMenu と同じ。
struct SongMenu: View {
    private enum Page { case menu, places, save, share, removeSaved, url }

    @EnvironmentObject private var observer: ServicesObserver // 保存の状態が変わったら描き直す
    @ObservedObject var store: LibraryStore
    let library: LibraryActions
    let entry: EntryItem
    /// 曲を持つリスト。
    let listId: String
    /// そのリストの画面から開いた（ほかの画面から開いたときは、リストへ移る項目を出す）。
    let inList: Bool
    let playInParent: (name: String, run: () -> Void)?
    @State private var places: [SongPlace]
    @State private var page = Page.menu
    @State private var preparing = false
    @State private var shareTask: Task<Void, Never>?
    @State private var problem: String?

    static func show(from anchor: PopupAnchor, entry: EntryItem, listId: String, library: LibraryActions, inList: Bool = false, places: [SongPlace] = [], playInParent: (name: String, run: () -> Void)? = nil) {
        Popup.show(from: anchor, width: 290) {
            SongMenu(store: library.store, library: library, entry: entry, listId: listId, inList: inList, playInParent: playInParent, places: places)
        }
    }

    private init(store: LibraryStore, library: LibraryActions, entry: EntryItem, listId: String, inList: Bool, playInParent: (name: String, run: () -> Void)?, places: [SongPlace]) {
        self.store = store
        self.library = library
        self.entry = entry
        self.listId = listId
        self.inList = inList
        self.playInParent = playInParent
        _places = State(initialValue: places)
    }

    private var player: PlaybackEngine? { library.services.player }
    private var downloads: DownloadService? { library.services.downloads }
    private var key: String? { downloads?.entryKeys[entry.id] }
    private var list: PlaylistItem? { store.document?.playlist(listId) }
    private var isBilibili: Bool { entry.type == "bilibili" }

    private func record(_ kind: String) -> DeviceMediaRecord? { key.flatMap { downloads?.record(key: $0, kind: kind) } }
    private func isSaved(_ kind: String) -> Bool { record(kind)?.state == .completed }
    private var savedKinds: [String] { ["video", "audio"].filter { isSaved($0) } }
    private var isSaving: Bool {
        guard let key, let downloads else { return false }
        return ["audio", "video"].contains { downloads.record(key: key, kind: $0)?.state.inProgress == true || downloads.isWaiting(key: key, kind: $0) }
    }
    private var shares: [ShareChoice] {
        if !isBilibili { return player?.localFile(for: entry).map { [ShareChoice(label: "ファイル", source: $0)] } ?? [] }
        guard let key, let downloads else { return [] }
        return ShareChoice.choices(video: downloads.savedFile(key: key, kind: "video"), audio: downloads.savedFile(key: key, kind: "audio"))
    }

    var body: some View {
        let _ = observer
        VStack(alignment: .leading, spacing: 0) {
            switch page {
            case .menu: menu
            case .places: placeList
            case .save: saveChoices
            case .share: shareChoices
            case .removeSaved: removeSavedPage
            case .url: ReplaceURLForm(store: store, services: library.services, listId: listId, entry: entry, placeCount: max(1, places.count), back: { page = .menu })
            }
        }
        .task {
            guard !inList, places.isEmpty, let player else { return }
            places = await player.songPlaces(playlistId: listId)[entry.id] ?? []
        }
        .onDisappear { shareTask?.cancel() }
    }

    // MARK: 最初のページ

    @ViewBuilder
    private var menu: some View {
        if list != nil {
            NameField(label: "曲名", value: entry.title, limit: 180) { title in
                guard store.document?.playlist(listId)?.entries.contains(where: { $0.id == entry.id }) == true else { return }
                store.perform(["type": "title", "playlistId": listId, "entryId": entry.id, "title": title])
            }
        } else {
            PopupTitle(entry.title.isEmpty ? "（無題）" : entry.title)
        }
        playItems
        if let player, let key {
            let on = player.isFavorite(key: key)
            PopupItem(on ? "お気に入りから外す" : "お気に入りに追加", icon: on ? "heart.fill" : "heart") { player.setFavorite(key: key, !on) }
        }
        if list != nil {
            PopupItem("別のリストへ追加・移動", icon: "arrow.turn.up.right") { library.open(LibrarySheet(.transfer(listId: listId, entryIds: [entry.id]))) }
        }
        placeItem
        PopupDivider()
        savedItems
        if let key, library.services.artwork.hasOwnCover(key) {
            PopupItem("サムネイルを外す", icon: "xmark") {
                library.services.artwork.removeOwnCover(key)
                Toast.show("サムネイルを外しました。PCから、もう一度受け取れます。")
            }
        }
        if isBilibili, list != nil { PopupItem("動画のURLを変える", icon: "link", keepsOpen: true) { page = .url } }
        if let problem { PopupText(problem, warning: true) }
        if let list {
            PopupDivider()
            PopupItem(inList ? "リストから外す" : "「\(list.name)」から外す", icon: "minus.circle", danger: true) {
                store.perform(["type": "remove", "playlistId": listId, "entryId": entry.id])
            }
        }
    }

    @ViewBuilder
    private var playItems: some View {
        let canQueue = player?.current.map { $0.entryId != entry.id } == true && player?.canPlay(entry) == true
        if canQueue {
            PopupItem("次に再生", icon: "text.insert") { queue("next") }
            PopupItem("最後に再生", icon: "text.append") { queue("end") }
        }
        if let playInParent, player?.canPlay(entry) == true {
            PopupItem("ここから「\(playInParent.name)」全体を再生", icon: "play.square.stack", action: playInParent.run)
        }
        if canQueue || playInParent != nil { PopupDivider() }
    }

    private func queue(_ position: String) {
        guard let player else { return }
        Task {
            if await player.enqueue(entry, listId: listId, where: position) { Toast.show(position == "next" ? "次に再生します。" : "最後に再生します。") }
        }
    }

    @ViewBuilder
    private var placeItem: some View {
        if places.count > 1 {
            PopupItem("この曲があるリスト（\(places.count)）", icon: "folder", keepsOpen: true) { page = .places }
        } else if !inList, let chain = store.document?.path(to: listId) {
            PopupItem("リストで表示", icon: "folder") { library.reveal(chain, entry.id) }
        }
    }

    @ViewBuilder
    private var savedItems: some View {
        if isBilibili, let key, let downloads {
            if isSaving {
                PopupItem("保存を取り消す", icon: "xmark") { for kind in ["audio", "video"] { downloads.cancel(key: key, kind: kind) } }
            } else {
                PopupItem(savedKinds.isEmpty ? "保存" : "別の形式で保存", icon: "arrow.down.circle", keepsOpen: true) { page = .save }
            }
        }
        let shares = self.shares
        if !shares.isEmpty {
            PopupItem(preparing ? "共有の準備中…" : "ファイルを共有", icon: "square.and.arrow.up", keepsOpen: true) {
                if shares.count == 1 { share(shares[0]) } else { page = .share }
            }
            .disabled(preparing)
        }
        if let note = record("video")?.codecNote, !note.isEmpty {
            PopupItem("H.264で保存した理由をコピー", icon: "doc.on.doc") {
                Clipboard.copy(note)
                Toast.show("コピーしました。")
            }
        }
        if !savedKinds.isEmpty { PopupItem("保存したデータを消す", icon: "trash", keepsOpen: true) { page = .removeSaved } }
    }

    // MARK: 続きのページ

    @ViewBuilder
    private var placeList: some View {
        PopupTitle("この曲があるリスト", back: { page = .menu })
        ForEach(places, id: \.playlistId) { place in
            PopupItem(shortPlacePath(place.path), icon: "music.note.list", selected: inList && place.playlistId == listId) {
                library.reveal(place.chain, place.playlistId == listId ? entry.id : place.entryId)
            }
        }
    }

    @ViewBuilder
    private var saveChoices: some View {
        PopupTitle("保存", back: { page = .menu })
        saveItem("audio", "音声だけ", icon: "music.note", detail: nil)
        saveItem("video", "動画", icon: "film", detail: "\(DownloadService.preferredHeight)p")
        if let note = record("video")?.codecNote { PopupText(note) }
    }

    private func saveItem(_ kind: String, _ title: String, icon: String, detail: String?) -> some View {
        let done = key.map { downloads?.covered(key: $0, kind: kind) == true } == true
        return PopupItem(title, icon: icon, detail: done ? "保存済み" : detail) { downloads?.save(entry: entry, kind: kind) }.disabled(done)
    }

    @ViewBuilder
    private var shareChoices: some View {
        PopupTitle("共有する形式", back: { page = .menu })
        ForEach(shares) { choice in
            PopupItem(choice.label, icon: choice.label == "動画" ? "film" : "music.note", keepsOpen: true) { share(choice) }
        }
        if preparing { PopupText("共有の準備中…") }
        if let problem { PopupText(problem, warning: true) }
    }

    private func share(_ choice: ShareChoice) {
        guard !preparing else { return }
        preparing = true
        problem = nil
        shareTask = Task {
            defer { preparing = false }
            do {
                let prepared = try await choice.prepare(title: entry.title)
                if Task.isCancelled { MediaShareFile.cleanup(prepared.cleanupDirectory) } else { prepared.present() }
            } catch is CancellationError {
                return
            } catch {
                problem = "共有の準備ができませんでした。\(ErrorText.safe(error))"
            }
        }
    }

    @ViewBuilder
    private var removeSavedPage: some View {
        let kinds = savedKinds
        let size = { (kinds: [String]) in byteText(kinds.compactMap { record($0)?.bytes }.reduce(0, +)) }
        if kinds.count > 1 {
            PopupTitle("保存したデータを消す", back: { page = .menu })
            PopupText("このiPhoneから消します。曲はリストに残ります。")
            PopupItem("動画と音声", detail: size(kinds), danger: true) { removeSaved(kinds) }
            PopupItem("動画だけ", detail: size(["video"]), danger: true) { removeSaved(["video"]) }
            PopupItem("音声だけ", detail: size(["audio"]), danger: true) { removeSaved(["audio"]) }
        } else {
            PopupConfirm(title: "保存したデータを消す", message: "このiPhoneに保存した\(kinds == ["video"] ? "動画" : "音声")（\(size(kinds))）を消します。曲はリストに残ります。", button: "消す", cancel: { page = .menu }) { removeSaved(kinds) }
        }
    }

    private func removeSaved(_ kinds: [String]) {
        guard let key, let downloads else { return }
        Task { for kind in kinds { await downloads.remove(key: key, kind: kind) } }
    }
}

extension MediaShareFile.Prepared {
    /// 共有の画面を出し、終わったら一時ファイルを片付ける。
    @MainActor
    func present() {
        let controller = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        let directory = cleanupDirectory
        controller.completionWithItemsHandler = { _, _, _, _ in
            // 渡した先が読み終わるのを待つ
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { MediaShareFile.cleanup(directory) }
        }
        Popup.present(controller)
    }
}

/// 動画のURLだけを変える（曲名・順番・再生回数・お気に入りはそのまま）。
private struct ReplaceURLForm: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    let listId: String
    let entry: EntryItem
    let placeCount: Int
    let back: () -> Void
    @State private var text = ""
    @State private var applyAll = true
    @State private var working = false
    @State private var problem: String?
    @FocusState private var focused: Bool

    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        PopupTitle("動画のURLを変える", back: working ? nil : back)
        TextField("新しいURL、またはBV番号", text: $text)
            .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            .focused($focused).submitLabel(.done).onSubmit(submit)
            .fieldStyle()
            .padding(.horizontal, 6).padding(.bottom, 8)
            .onAppear { focused = true }
        if placeCount > 1 {
            SwitchRow("同じ動画があるほかのリストも変える（\(placeCount - 1)か所）", isOn: $applyAll).padding(.horizontal, 8)
        }
        if let problem { PopupText(problem, warning: true) }
        PopupButtons {
            if working { ProgressView().controlSize(.small) }
            Button("変える", action: submit).buttonStyle(SmallButtonStyle(kind: .main)).disabled(working || trimmed.isEmpty)
        }
    }

    private func submit() {
        guard !trimmed.isEmpty, !working else { return }
        working = true
        problem = nil
        Popup.hold(true)
        Task {
            let failure = await replace(trimmed)
            Popup.hold(false)
            working = false
            if let failure { problem = failure; return }
            Popup.close { Toast.show("動画のURLを変えました。") }
        }
    }

    /// 失敗したときは、その理由を返す。
    private func replace(_ raw: String) async -> String? {
        // 題名つきの共有文・短縮リンク（b23.tv）も、動画ページのURLへ直してから共通JSへ渡す（PC版と同じ）
        let url = await ClipboardLink.normalized(raw)
        var duration: Double?
        var thumbnail: String?
        if let downloads = services.downloads, let info = try? await downloads.videoInfo(url: url) {
            if info.duration > 0 { duration = info.duration }
            thumbnail = info.thumbnailURL
        }
        guard let replaced = await store.replaceURL(playlistId: listId, entryId: entry.id, url: url, applyAll: placeCount > 1 ? applyAll : true, duration: duration) else {
            let reason = store.notice ?? "URLを変えられませんでした。"
            store.notice = nil
            return reason
        }
        if let oldKey = replaced.oldKey, let newKey = replaced.newKey, oldKey != newKey {
            await services.player?.counts?.transferKey(from: oldKey, to: newKey)
            if let favorites = services.player?.favorites, favorites.contains(oldKey) {
                _ = favorites.set(newKey, true)
                if !replaced.oldStillUsed { _ = favorites.set(oldKey, false) }
            }
            await services.player?.history?.transferKey(from: oldKey, to: newKey)
        }
        await services.downloads?.refreshKeys(entries: store.document?.playlists.flatMap(\.entries) ?? [])
        if let updated = store.document?.playlist(listId)?.entries.first(where: { $0.id == entry.id })?.url {
            await services.downloads?.fetchThumbnail(forVideoURL: updated, thumbnailURL: thumbnail)
        }
        return nil
    }
}
