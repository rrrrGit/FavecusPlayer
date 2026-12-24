import Combine
import SwiftUI
import UniformTypeIdentifiers

// 1つのリストのページ。LibraryViews.swift から分けたもの（動作は同じ）。

/// 1つのリストのページ：上に先頭の曲のサムネイル（左上に戻る・右上にメニュー）→ 中央にプレイリスト名 → ボタン（子リスト作成・並べ替え/絞り込み・シャッフル再生・再生）
/// → 子のプレイリスト（幅いっぱいのカード。長押しで並べ替え）→ 曲。曲の追加は、右下に浮かぶ＋ボタン（このリストへ追加）。
struct PlaylistDetail: View {
    @EnvironmentObject private var observer: ServicesObserver
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: LibraryStore
    let services: Services
    let parentId: String
    @Binding var reveal: RevealTarget?
    /// 今の画面の下へ、順のリスト（子 → 孫 …）を続けて開く。戻るときは、来た道を1つずつ戻る。
    let openBelow: ([String]) -> Void
    /// 「この曲があるリスト」から選んだ場所を開く。
    let openPlace: (RevealTarget) -> Void

    private enum ActiveSheet: Identifiable {
        case artworkOptions
        case viewSetting
        case transfer(TransferRequest)
        case bulkAdd
        case replaceURL(EntryItem, listId: String)
        case siblingPicker
        case addSong(fromClipboard: Bool)
        case save
        case autoDownload
        case movePlaylist

        var id: String {
            switch self {
            case .artworkOptions: return "artworkOptions"
            case .viewSetting: return "viewSetting"
            case .transfer(let req): return "transfer-\(req.id.uuidString)"
            case .bulkAdd: return "bulkAdd"
            case .replaceURL(let entry, _): return "replaceURL-\(entry.id)"
            case .siblingPicker: return "siblingPicker"
            case .addSong(let clip): return "addSong-\(clip)"
            case .save: return "save"
            case .autoDownload: return "autoDownload"
            case .movePlaylist: return "movePlaylist"
            }
        }
    }

    private enum ActiveDialog: Identifiable {
        case removeSelected([String])
        case bulkSave([EntryItem])
        case removeOffline(title: String, keys: [String])
        case deleteList

        var id: String {
            switch self {
            case .removeSelected: return "removeSelected"
            case .bulkSave: return "bulkSave"
            case .removeOffline: return "removeOffline"
            case .deleteList: return "deleteList"
            }
        }

        var title: String {
            switch self {
            case .removeSelected(let ids):
                return "選んだ\(ids.count)曲を、このリストから外します。「最近削除」から、30日間、元に戻せます。"
            case .bulkSave:
                return "選んだBilibiliの曲を保存します"
            case .removeOffline(let title, _):
                return title
            case .deleteList:
                return "このプレイリストを削除"
            }
        }
    }

    private enum ActiveAlert: Identifiable {
        case renameSong(EntryItem, listId: String)
        case createChild
        case renamePlaylist

        var id: String {
            switch self {
            case .renameSong(let entry, _): return "renameSong-\(entry.id)"
            case .createChild: return "createChild"
            case .renamePlaylist: return "renamePlaylist"
            }
        }

        var title: String {
            switch self {
            case .renameSong: return "曲名を変更"
            case .createChild: return "子のプレイリストを作る"
            case .renamePlaylist: return "名前を変更"
            }
        }
    }

    @State private var parentPath = ""
    @State private var places: [String: [SongPlace]] = [:]
    @State private var placesRequest: SongPlacesRequest?
    /// 「Nリスト」を押した行の登録曲IDと、その曲を持つリスト（閉じたあとの移動で使う）。
    @State private var placesEntryId: String?
    @State private var placesOwnerId: String?
    @State private var pendingSiblingTarget: RevealTarget?
    @State private var editMode: EditMode = .inactive
    @State private var clipboardLink = false
    @State private var activeSheet: ActiveSheet?
    @State private var activeDialog: ActiveDialog?
    @State private var activeAlert: ActiveAlert?
    @State private var childName = ""
    @State private var renameText = ""
    @State private var renameSong = ""
    @State private var revealTask: Task<Void, Never>?
    /// 先頭の画像のスクロール進捗を上部バーだけに伝え、リスト本体の毎フレーム再描画を避ける。
    @State private var scrollBox = HeroScrollBox()
    @State private var dragging: String?
    /// 曲の並べ替え・絞り込み（選んでいるときだけ）。結果の曲のIDの並びは、共通JS（PC版と同じ規則）で求める。
    @State private var viewTick = 0
    @State private var arrangedIds: [String]?
    @State private var includeChildArtwork = false
    /// 複数の曲を選んで、まとめて操作する（移動・追加・お気に入り・保存・外す）。
    @State private var selecting = false
    @State private var selection: Set<String> = []
    /// リスト内検索の入力文字列。
    @State private var searchQuery = ""
    /// リスト内検索の結果（規則は共通JS。PC版と同じ）。検索していない間と、最初の結果が届くまでは nil。
    @State private var searchResult: ListSearchResult?
    @State private var extrasRevision = 0

    private var extrasChanges: AnyPublisher<Int, Never> {
        guard let player = services.player else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return player.$extrasRevision.eraseToAnyPublisher()
    }

    struct TransferRequest: Identifiable {
        let id = UUID()
        /// 曲を持つリスト（検索で見つけた子リストの曲は、その子リスト）。
        let listId: String
        let entryIds: [String]
        let mode: String
    }

    private var parent: PlaylistItem? { store.document?.playlist(parentId) }
    private var entries: [EntryItem] { parent?.entries ?? [] }
    private var totalSongCount: Int { store.document?.totalSongCount(parentId) ?? entries.count }
    private var viewSetting: EntryViewSetting? { _ = viewTick; return services.player?.listViews.view(for: parentId) }
    /// 画面に出す、このリストの曲（並べ替え・絞り込みを選んでいれば、その結果）。検索中は searchItems を使う。
    private var shown: [EntryItem] {
        guard viewSetting != nil, let ids = arrangedIds else { return entries }
        var byId: [String: EntryItem] = [:]
        for entry in entries { byId[entry.id] = entry }
        return ids.compactMap { byId[$0] }
    }
    private var trimmedQuery: String { searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// 曲順の編集中は、検索欄を隠し、保存した順のまま全部出す。
    private var isSearching: Bool { !trimmedQuery.isEmpty && !editing }
    /// リスト内検索の行：一致した子リスト・曲と、そこまでの階層。曲を選んでいる間は、まとめて操作できる、このリスト自身の曲だけにする。
    private var searchItems: [ListSearchItem] {
        guard isSearching, let searchResult else { return [] }
        let items = ListSearchItem.resolve(searchResult.rows, in: store.document)
        guard selecting else { return items }
        return items.filter { item in
            if case .song(_, let owner, _, _, _) = item { return owner == parentId }
            return false
        }
    }

    private func runListSearch(query: String, childIds: [String]) async {
        guard !query.isEmpty else { searchResult = nil; return }
        if searchResult?.query != query {
            try? await Task.sleep(nanoseconds: 150_000_000) // 入力が続く間は待つ
            if Task.isCancelled { return }
        }
        let rows = await services.player?.listSearch(playlistId: parentId, query: query, childIds: childIds)
        if Task.isCancelled { return }
        searchResult = ListSearchResult(query: query, rows: rows ?? ownMatches(query))
    }

    /// 共通の処理が使えないとき（画面確認用など）の、このリスト自身の曲だけの検索。
    private func ownMatches(_ query: String) -> [ListSearchRow] {
        let numbers = originalNumbers
        return PlaylistEntryFilter.filter(shown, query: query).map { ListSearchRow(key: $0.id, depth: 0, entry: $0.id, owner: parentId, number: numbers[$0.id]) }
    }
    private var originalNumbers: [String: Int] {
        var result: [String: Int] = [:]
        for (index, entry) in entries.enumerated() { result[entry.id] = index + 1 }
        return result
    }
    private var arrangementEntries: [EntryItem] {
        guard viewSetting?.filtering == true, let document = store.document else { return entries }
        return document.branch(parentId).flatMap(\.entries)
    }

    private var children: [PlaylistItem] {
        guard let document = store.document else { return [] }
        let lists = document.sortedChildren(of: parentId, by: viewSetting?.childSort)
        guard viewSetting?.filtering == true, let arrangedIds else { return lists }
        let matches = Set(arrangedIds)
        return lists.filter { list in
            document.branch(list.id).contains { item in item.entries.contains { matches.contains($0.id) } }
        }
    }

    private var currentParentId: String? {
        guard let chain = store.document?.path(to: parentId), chain.count >= 2 else { return nil }
        return chain[chain.count - 2]
    }

    /// 親のリスト（このリスト以外の曲があるときだけ）。「親リスト全体で再生」に使う。
    private var playableParent: PlaylistItem? {
        guard let document = store.document, let id = currentParentId, document.totalSongCount(id) > totalSongCount else { return nil }
        return document.playlist(id)
    }

    private func playInParent(_ id: String, entryId: String? = nil, shuffled: Bool = false) {
        guard let player = services.player else { return }
        let beforeSession = player.playSession
        Task {
            await player.playInParent(id, from: parentId, entryId: entryId, shuffled: shuffled)
            if player.playSession != beforeSession && player.current != nil { OpenPlayer.request() }
        }
    }

    private func parentPlayActions(_ entry: EntryItem) -> [RowAction] {
        guard let target = playableParent, services.player?.canPlay(entry) == true else { return [] }
        return [RowAction(icon: "play.square.stack", title: "ここから親リスト「\(target.name)」全体で再生") { playInParent(target.id, entryId: entry.id) }]
    }

    /// 親リスト全体（同じ親の、ほかの子も含む）の再生・シャッフル。上の丸いボタンは、このリストの中だけ。
    private func parentPlayBar(_ target: PlaylistItem) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text("親リスト全体で再生").font(.system(size: 11)).foregroundStyle(Theme.muted)
                Text(target.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
            }
            Spacer(minLength: 4)
            Button { playInParent(target.id, shuffled: true) } label: {
                Image(systemName: "shuffle").font(.system(size: 16)).foregroundStyle(Theme.accent).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("親リスト「\(target.name)」全体でシャッフル再生")
            Button { playInParent(target.id) } label: {
                Image(systemName: "play.fill").font(.system(size: 16)).foregroundStyle(Theme.text).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("このリストから、親リスト「\(target.name)」全体を続けて再生")
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.control))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.controlLine, lineWidth: 1))
        .disabled(services.player == nil)
    }

    private func refreshArtwork(reselect: Bool) {
        guard let document = store.document, let downloads = services.downloads else { return }
        let target = includeChildArtwork ? document.branch(parentId).flatMap(\.entries) : entries
        downloads.rebuildAllArtwork(entries: document.playlists.flatMap(\.entries), mediaDirectory: store.mediaDirectory,
                                    reselect: reselect, scope: Set(target.map(\.id)))
        activeSheet = nil
    }

    private var artworkOptions: some View {
        NavigationStack {
            Form {
                Toggle("子プレイリストも対象にする", isOn: $includeChildArtwork).disabled(parent?.childIds.isEmpty != false)
                Button("未取得のサムネイルのみ取得") { refreshArtwork(reselect: false) }
                Button("すべてのサムネイルを選び直す") { refreshArtwork(reselect: true) }
                Text("選び直しでは、人物の顔がある画像を優先します。新しい画像を用意できない曲は、今の画像が残ります。同じ曲の画像はほかのリストでも更新されます。進捗は設定から確認できます。").font(.footnote)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("サムネイルを取得").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { activeSheet = nil } } }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
    }
    private var editing: Bool { editMode == .active }
    private var coverInfo: (image: UIImage, focus: ArtworkFocus?)? { parent.flatMap { firstCoverInfo(of: $0, document: store.document, services: services, thumbnail: false) } }

    var body: some View {
        let searching = isSearching
        let foundItems = searchItems
        let shownEntries = searching ? ListSearchItem.songs(foundItems) : shown
        let thumbnailKeys = shownEntries.prefix(RowThumbnailLoader.maxPrefetch).compactMap { services.downloads?.entryKeys[$0.id] }
        let childLists = children
        let childIds = childLists.map(\.id)
        let currentTrimmedQuery = trimmedQuery
        let searchKey = searching ? ListSearchKey(query: currentTrimmedQuery, document: store.document, childIds: childIds, views: services.player?.listViews.views ?? [:], revision: extrasRevision) : ListSearchKey()
        ScrollViewReader { proxy in
            List {
                hero
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
                    .listRowBackground(Theme.background)
                titleBlock(childCount: childLists.count)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Theme.background)
                if !(entries.isEmpty && parent?.childIds.isEmpty != false) && !editing {
                    searchBar
                        .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Theme.background)
                }
                if clipboardLink && !editing {
                    Button { activeSheet = .addSong(fromClipboard: true) } label: {
                        Label("コピーしたリンクを、このリストへ追加…", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Theme.background)
                }
                if editing {
                    EditNotice(text: "編集中です。曲は、右端のつまみ（≡）をドラッグして並べ替えます。曲を外すときは、曲の「…」から「このリストから外す」を選びます。プレイリストは、編集中でなくても、カードを長押ししてつかみ、動かして並べ替えられます。終わったら、右上のチェックを押します。")
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Theme.background)
                }
                if searching {
                    searchNotice(query: currentTrimmedQuery, items: foundItems, songCount: shownEntries.count)
                    ForEach(foundItems) { item in
                        switch item {
                        case .list(let list, let chain, let depth, _): searchListCard(list, chain: chain, depth: depth)
                        case .song(let entry, let owner, let number, let depth, _): songRow(entry, owner: owner, number: number).padding(.leading, Self.searchIndent(depth))
                        }
                    }
                } else {
                    ForEach(childLists) { list in childCard(list, siblingIds: childIds) }
                    if entries.isEmpty && childLists.isEmpty {
                        Text("曲はありません。右下の ＋ から追加できます。").font(.system(size: 13)).foregroundStyle(Theme.muted).listRowBackground(Theme.background)
                    } else if entries.isEmpty {
                        Text("このリスト直下に曲はありません（子プレイリストに曲があります）。").font(.system(size: 12)).foregroundStyle(Theme.muted).listRowBackground(Theme.background)
                    }
                    if viewSetting != nil {
                        Text("並べ替え・絞り込みを選んでいます（\(shownEntries.count)/\(entries.count)曲）。選んだ順で再生します。").font(.system(size: 12)).foregroundStyle(Theme.accent).listRowBackground(Theme.background)
                    }
                    let numbers = originalNumbers
                    ForEach(shownEntries) { entry in songRow(entry, owner: parentId, number: numbers[entry.id]) }
                        .onMove(perform: viewSetting != nil ? nil : moveEntries)
                }
                Color.clear.frame(height: 90).listRowBackground(Theme.background).listRowSeparator(.hidden) // 右下の＋ボタンと再生バーに隠れないための余白
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .ignoresSafeArea(edges: .top)
            .onAppear { scrollToRevealed(proxy) }
            .task(id: thumbnailKeys) { services.artwork.rows.prefetch(thumbnailKeys) }
            .task(id: ArrangeKey(view: viewSetting, entries: arrangementEntries, revision: extrasRevision)) {
                guard let view = viewSetting, let player = services.player else { arrangedIds = nil; return }
                let result = await player.arrangedIds(forEntries: arrangementEntries, view: view)
                if !Task.isCancelled { arrangedIds = result }
            }
            .task(id: searchKey) { await runListSearch(query: searchKey.query, childIds: searchKey.childIds) }
            .onReceive(extrasChanges) { extrasRevision = $0 }
            .onChange(of: editMode) { mode in
                if mode == .active && selecting {
                    selecting = false
                    selection = []
                }
            }
            .onChange(of: selecting) { active in
                if active && editMode == .active {
                    editMode = .inactive
                }
            }
            .safeAreaInset(edge: .bottom) { if selecting { bulkBar(shownEntries: shownEntries) } }
            .onChange(of: reveal) { _ in scrollToRevealed(proxy) }
            .modifier(PlaylistLocations(document: store.document, services: services, player: services.player, playlistId: parentId, parentPath: $parentPath, places: $places, request: $placesRequest) { place in
                // 同じリストに同じ曲が複数あるときは、押した行へ戻る
                let entryId = place.playlistId == placesOwnerId ? (placesEntryId ?? place.entryId) : place.entryId
                openPlace(RevealTarget(chain: place.chain, listId: place.playlistId, entryId: entryId))
            })
            .onDrop(of: [.text], delegate: ClearDrag(dragging: $dragging))
            .environment(\.editMode, $editMode)
            .toolbar(.hidden, for: .navigationBar)
            .background(SwipeBackEnabler()) // ナビゲーションバーを隠しても、画面の端からのスワイプで戻れるようにする
            .onPreferenceChange(HeroTopKey.self) { scrollBox.tracker.update(heroTop: $0) }
            .overlay(alignment: .top) {
                PinnedPlaylistBar(
                    tracker: scrollBox.tracker,
                    title: parent?.name ?? "",
                    subtitle: parentPath,
                    editing: editing,
                    topInset: Self.topInset,
                    canPlay: services.player != nil,
                    onBack: { dismiss() },
                    onDoneEdit: { withAnimation { editMode = .inactive } },
                    onPlay: { play(shuffled: false) },
                    menu: { menuButton }
                )
            } // 上のメニューは、スクロールしても常に表示する
            .overlay(alignment: .bottomTrailing) {
                if !selecting { AddSongButton(player: services.player) { activeSheet = .addSong(fromClipboard: false) } } // 曲を選んでいる間は、操作欄と重なるため隠す
            }
            .task { clipboardLink = await ClipboardLink.pasteboardHasLink() }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                Task { clipboardLink = await ClipboardLink.pasteboardHasLink() }
            }
            .sheet(item: $activeSheet, onDismiss: handleSheetDismiss) { sheet in
                sheetContent(sheet)
            }
            .confirmationDialog(
                activeDialog?.title ?? "",
                isPresented: Binding(get: { activeDialog != nil }, set: { if !$0 { activeDialog = nil } }),
                titleVisibility: .visible,
                presenting: activeDialog
            ) { dialog in
                dialogButtons(dialog)
            } message: { dialog in
                if case .deleteList = dialog {
                    Text("このリストだけ削除すると子は1つ上へ移ります。まとめて削除しても、ほかの親に属する子は残ります。")
                }
            }
            .alert(
                activeAlert?.title ?? "",
                isPresented: Binding(get: { activeAlert != nil }, set: { if !$0 { activeAlert = nil } }),
                presenting: activeAlert
            ) { alert in
                alertButtons(alert)
            } message: { alert in
                if case .renameSong(_, let listId) = alert {
                    let place = listId == parentId ? nil : store.document?.playlist(listId)?.name
                    Text("\(place.map { "「\($0)」" } ?? "このリスト")での曲名です。空にすると、動画IDの名前になります。")
                }
            }
            .onAppear {
                #if DEBUG
                let defaults = UserDefaults.standard
                if let query = defaults.string(forKey: "FavecusDemoListSearch") { searchQuery = query }
                if defaults.bool(forKey: "FavecusDemoEdit") { editMode = .active }
                if defaults.bool(forKey: "FavecusDemoAdd") { activeSheet = .addSong(fromClipboard: false) }
                if defaults.bool(forKey: "FavecusDemoSave") { activeSheet = .save }
                if defaults.bool(forKey: "FavecusDemoSelect") { selecting = true; selection = Set(entries.prefix(2).map(\.id)) }
                if defaults.bool(forKey: "FavecusDemoView") { activeSheet = .viewSetting }
                if defaults.bool(forKey: "FavecusDemoBulkAdd") { activeSheet = .bulkAdd }
                #endif
            }
        } // ScrollViewReader
    }

    private var sheetDismissBinding: Binding<Bool> {
        Binding(get: { activeSheet != nil }, set: { if !$0 { activeSheet = nil } })
    }

    private func handleSheetDismiss() {
        Task { clipboardLink = await ClipboardLink.pasteboardHasLink() }
        if let target = pendingSiblingTarget {
            pendingSiblingTarget = nil
            openPlace(target)
        }
    }

    @ViewBuilder
    private func sheetContent(_ sheet: ActiveSheet) -> some View {
        switch sheet {
        case .artworkOptions:
            artworkOptions
        case .viewSetting:
            EntryViewSheet(initial: viewSetting ?? EntryViewSetting()) { next in
                services.player?.listViews.set(next, for: parentId)
                arrangedIds = nil
                viewTick += 1
                Task { await services.player?.onListViewChanged(playlistId: parentId) }
            }
        case .transfer(let request):
            PlaylistPickerSheet(document: store.document, services: services, exclude: [request.listId], title: request.mode == "move" ? "移動先のリスト" : "追加先のリスト", actionLabel: request.mode == "move" ? "移動する" : "追加する") { destinations in
                store.perform(["type": "entries-transfer", "playlistId": request.listId, "entryIds": request.entryIds, "destinationIds": destinations, "mode": request.mode])
                selection = []
                if request.mode == "move" { selecting = false }
            }
        case .bulkAdd:
            BulkAddSheet(store: store, downloads: services.downloads, playlistId: parentId, playlistName: parent?.name ?? "", isPresented: sheetDismissBinding)
        case .replaceURL(let entry, let listId):
            ReplaceURLSheet(
                store: store,
                services: services,
                playlistId: listId,
                entry: entry,
                placeCount: places[entry.id]?.count ?? 1
            )
        case .siblingPicker:
            if let document = store.document, let chain = document.path(to: parentId) {
                let prefix = Array(chain.dropLast())
                let siblings = document.children(of: prefix.last)
                SiblingPlaylistPickerSheet(
                    document: document,
                    services: services,
                    siblings: siblings,
                    currentId: parentId
                ) { selectedId in
                    if selectedId != parentId {
                        pendingSiblingTarget = RevealTarget(chain: prefix + [selectedId], listId: selectedId, entryId: nil)
                    }
                    activeSheet = nil
                }
            }
        case .addSong(let fromClipboard):
            AddSongSheet(store: store, downloads: services.downloads, playlistId: parentId, playlistName: parent?.name ?? "", isPresented: sheetDismissBinding, startWithPaste: fromClipboard)
        case .save:
            if let downloads = services.downloads {
                PlaylistSaveSheet(store: store, downloads: downloads, playlistId: parentId, playlistName: parent?.name ?? "", isPresented: sheetDismissBinding)
            }
        case .autoDownload:
            if let downloads = services.downloads, let autoStore = downloads.autoDownloads {
                PlaylistAutoDownloadSheet(playlistId: parentId, playlistName: parent?.name ?? "", store: autoStore) { rule in
                    if rule != nil {
                        downloads.scheduleAutoDownload(resetPause: true, clearAttempted: true, delayNanoseconds: 400_000_000)
                    }
                }
            }
        case .movePlaylist:
            MovePlaylistSheet(document: store.document, services: services, playlistId: parentId, currentParentId: currentParentId) { destinationParentId in
                var action: [String: Any] = ["type": "playlist-move", "playlistId": parentId]
                if let destinationParentId { action["parentId"] = destinationParentId }
                store.perform(action)
                Task {
                    await store.waitUntilIdle()
                    if let newChain = store.document?.path(to: parentId), let last = newChain.last {
                        openPlace(RevealTarget(chain: newChain, listId: last, entryId: nil))
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func dialogButtons(_ dialog: ActiveDialog) -> some View {
        switch dialog {
        case .removeSelected(let ids):
            Button("外す", role: .destructive) {
                store.perform(["type": "remove-many", "playlistId": parentId, "entryIds": ids])
                selection.subtract(ids)
                if selection.isEmpty { selecting = false }
            }
            Button("キャンセル", role: .cancel) {}
        case .bulkSave(let targets):
            Button("音声を保存（\(targets.count)曲）") {
                services.downloads?.saveAll(entries: targets, kind: "audio")
                selection = []; selecting = false
            }
            Button("動画を保存（\(DownloadService.preferredHeight)p・\(targets.count)曲）") {
                services.downloads?.saveAll(entries: targets, kind: "video", audioForStillVideo: DownloadService.defaultAudioForStillVideo)
                selection = []; selecting = false
            }
            Button("キャンセル", role: .cancel) {}
        case .removeOffline(_, let keys):
            if !keys.isEmpty {
                Button("削除", role: .destructive) {
                    Task {
                        guard let downloads = services.downloads, downloads.savedSummary(keys: keys).count > 0 else { return }
                        if let current = services.player?.current, entries.contains(where: { $0.id == current.entryId }) { services.player?.stop() }
                        _ = await downloads.removeOffline(keys: keys)
                    }
                }
            }
            Button("キャンセル", role: .cancel) {}
        case .deleteList:
            Button("このリストだけ削除", role: .destructive) { deleteList(includeChildren: false) }
            if parent?.childIds.isEmpty == false {
                Button("子孫もまとめて削除", role: .destructive) { deleteList(includeChildren: true) }
            }
            Button("キャンセル", role: .cancel) {}
        }
    }

    @ViewBuilder
    private func alertButtons(_ alert: ActiveAlert) -> some View {
        switch alert {
        case .renameSong(let target, let listId):
            TextField("曲名", text: $renameSong)
            Button("保存") {
                store.perform(["type": "title", "playlistId": listId, "entryId": target.id, "title": renameSong.trimmingCharacters(in: .whitespacesAndNewlines)])
                activeAlert = nil
            }
            Button("キャンセル", role: .cancel) { activeAlert = nil }
        case .createChild:
            TextField("名前", text: $childName)
            Button("作成") {
                store.perform(["type": "create", "name": childName, "parentId": parentId, "select": false])
                activeAlert = nil
            }
            Button("キャンセル", role: .cancel) { activeAlert = nil }
        case .renamePlaylist:
            TextField("名前", text: $renameText)
            Button("変更") {
                store.perform(["type": "rename", "playlistId": parentId, "name": renameText])
                activeAlert = nil
            }
            Button("キャンセル", role: .cancel) { activeAlert = nil }
        }
    }

    /// このリストの曲のうち、ほかのリストが使っていない保存済みの動画（オフライン用データの削除の対象）。
    private var offlineTarget: (keys: [String], shared: Int) {
        let all = store.document?.playlists.flatMap(\.entries) ?? []
        return DownloadService.exclusiveKeys(target: entries, all: all) { services.downloads?.entryKeys[$0.id] }
    }

    private func offlineRemovalTitle(for target: (keys: [String], shared: Int), saved: (count: Int, bytes: Int64)) -> String {
        if saved.count == 0 { return "このプレイリストに、削除できるオフライン用データはありません。" + (target.shared > 0 ? "（他のプレイリストにもある動画 \(target.shared)件は、削除の対象外です）" : "") }
        let size = ByteCountFormatter.string(fromByteCount: saved.bytes, countStyle: .file)
        let sharedNote = target.shared > 0 ? "他のプレイリストにもある動画 \(target.shared)件は、残します。" : ""
        return "「\(parent?.name ?? "")」の保存した音声・動画 \(saved.count)件（\(size)）を、この端末から削除します。曲は消えません。\(sharedNote)元に戻せません。"
    }

    /// 再生画面から曲の位置を指定されたとき、このリストの曲まで動かす。ほかのリストの指定は、何もしない。
    private func scrollToRevealed(_ proxy: ScrollViewProxy) {
        revealTask?.cancel()
        guard let target = reveal, target.listId == parentId else { return }
        guard let entryId = target.entryId, entries.contains(where: { $0.id == entryId }) else { reveal = nil; return }
        let concealed = isSearching && !ListSearchItem.songs(searchItems).contains { $0.id == entryId }
        if concealed { searchQuery = "" } // 検索で隠れている曲へは、検索を消してから移動する
        revealTask = Task { @MainActor in
            if concealed { try? await Task.sleep(nanoseconds: 100_000_000) } else { await Task.yield() }
            guard !Task.isCancelled, reveal == target else { return }
            withAnimation { proxy.scrollTo(entryId, anchor: .center) }
            reveal = nil
        }
    }

    // MARK: 上の部分

    /// 先頭の曲のサムネイル（SEでも子リストや曲が初期表示で見える高さに抑える）。
    private var hero: some View {
        Theme.panel
            .frame(maxWidth: .infinity)
            .frame(height: 184 + Self.topInset)
            .overlay {
                if let coverInfo {
                    FocusedCoverImage(image: coverInfo.image, focus: coverInfo.focus)
                } else {
                    Image(systemName: "music.note.list").font(.system(size: 48)).foregroundStyle(Color(hex: 0x50586F))
                }
            }
            .clipped()
            .overlay(LinearGradient(colors: [.black.opacity(0.35), .clear, Theme.background], startPoint: .top, endPoint: .bottom))
            .background(GeometryReader { Color.clear.preference(key: HeroTopKey.self, value: $0.frame(in: .global).minY) })
    }

    private func deleteList(includeChildren: Bool) {
        store.perform(["type": "delete", "playlistId": parentId, "includeChildren": includeChildren])
        Task {
            await store.waitUntilIdle()
            if store.document?.playlist(parentId) == nil { dismiss() }
        }
    }

    private var inheritedLock: Bool { store.document?.inheritedLocks.contains(parentId) == true }
    private var isLocked: Bool { parent?.locked == true || inheritedLock }
    private var lockIcon: String { isLocked ? "lock.fill" : "lock.open" }
    private var lockStatus: String {
        let own = parent?.locked == true
            ? (parent?.lockSelfOnly == true ? "このリストだけロック中" : "子リストを含めてロック中")
            : "個別のロックなし"
        return inheritedLock ? "親からの保護は親で解除できます。\(own)" : own
    }

    private var locksChildren: Bool { parent?.locked == true && parent?.lockSelfOnly != true }
    private var includesInAll: Bool { parent?.includeInAll != false }

    private func toggleLock(children: Bool) {
        let selected = children ? locksChildren : parent?.lockSelfOnly == true
        store.perform(["type": "playlist-lock", "playlistId": parentId, "locked": !selected, "includeChildren": children])
    }

    private func toggleIncludeInAll() {
        guard let parent else { return }
        store.perform([
            "type": "playlist-properties",
            "playlistId": parentId,
            "name": parent.name,
            "includeInAll": !includesInAll
        ])
    }

    private var lockHeader: String {
        let parentNote = inheritedLock ? "親からの保護は親で解除できます。" : ""
        if locksChildren { return "\(parentNote)チェックを再度押すと子・孫の個別の鍵も解除します" }
        return "削除ロック ・ \(lockStatus)"
    }

    private var lockOptions: some View {
        Section {
            Button { toggleLock(children: false) } label: {
                Label("このプレイリストだけ", systemImage: parent?.lockSelfOnly == true ? "checkmark" : "lock")
            }
            Button { toggleLock(children: true) } label: {
                Label("子リストもすべて含める", systemImage: locksChildren ? "checkmark" : "folder")
            }
        } header: {
            Text(lockHeader)
        }
    }

    private var menuButton: some View {
        Menu {
            Section("表示・選択") {
                Button {
                    withAnimation {
                        if selecting { selecting = false; selection = [] }
                        else { editMode = .inactive; selecting = true; selection = [] }
                    }
                } label: {
                    Label(selecting ? "選択を終わる" : "曲を選ぶ", systemImage: selecting ? "checkmark.circle" : "checkmark.circle.badge.questionmark")
                }
                Button { activeSheet = .viewSetting } label: {
                    Label(viewSetting != nil ? "曲の並べ替え・絞り込み（選択中）" : "曲の並べ替え・絞り込み", systemImage: "line.3.horizontal.decrease.circle")
                }
                Button {
                    withAnimation {
                        selecting = false
                        selection = []
                        editMode = .active
                    }
                } label: {
                    Label("曲順を編集（ドラッグ）", systemImage: "arrow.up.arrow.down")
                }
            }
            Section("追加・保存") {
                Button { activeSheet = .bulkAdd } label: { Label("URLをまとめて追加", systemImage: "link.badge.plus") }
                if services.downloads != nil {
                    Button { activeSheet = .save } label: { Label("このプレイリストの曲を保存", systemImage: "arrow.down.circle") }
                }
                if let autoStore = services.downloads?.autoDownloads {
                    let rule = autoStore.rule(for: parentId)
                    let autoLabel = rule == nil ? "自動オフライン保存" : (rule?.kind == "video" ? "自動オフライン保存（動画）" : "自動オフライン保存（音声）")
                    Button { activeSheet = .autoDownload } label: { Label(autoLabel, systemImage: "arrow.triangle.2.circlepath.circle") }
                }
                if services.downloads != nil {
                    Button { includeChildArtwork = false; activeSheet = .artworkOptions } label: { Label("サムネイルを取得", systemImage: "photo") }
                }
            }
            Section("プレイリスト設定") {
                Button { renameText = parent?.name ?? ""; activeAlert = .renamePlaylist } label: {
                    Label("名前を変更", systemImage: "pencil")
                }
                Button { activeSheet = .movePlaylist } label: {
                    Label("階層を移動", systemImage: "folder")
                }
                Button { toggleIncludeInAll() } label: {
                    Label(includesInAll ? "全体再生に含める（オン）" : "全体再生に含める（オフ）", systemImage: includesInAll ? "checkmark.circle.fill" : "circle")
                }
                Menu { lockOptions } label: { Label("削除ロックの設定", systemImage: lockIcon) }
            }
            Section("削除") {
                if services.downloads != nil {
                    Button {
                        let target = offlineTarget
                        let saved: (count: Int, bytes: Int64) = services.downloads?.savedSummary(keys: target.keys) ?? (0, 0)
                        let title = offlineRemovalTitle(for: target, saved: saved)
                        activeDialog = .removeOffline(title: title, keys: saved.count > 0 ? target.keys : [])
                    } label: {
                        Label("オフライン用データを削除", systemImage: "trash.slash")
                    }
                }
                if !isLocked {
                    Button(role: .destructive) { activeDialog = .deleteList } label: { Label("プレイリストを削除", systemImage: "trash") }
                }
            }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                .frame(width: 44, height: 44).background(Circle().fill(Color.black.opacity(0.45)))
        }
        .accessibilityLabel("メニュー")
    }

    /// 画面上端の安全領域（ステータスバーの高さ）。見出しの画像を、画面の上端まで広げるために使う。
    private static var topInset: CGFloat {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets.top ?? 0
    }

    /// 中央にプレイリスト名、その下に曲数（子リスト込み合計）と主要操作ボタン。
    private func titleBlock(childCount: Int) -> some View {
        VStack(spacing: 8) {
            if let document = store.document, let chain = document.path(to: parentId) {
                let prefix = Array(chain.dropLast())
                let siblings = document.children(of: prefix.last)
                Button {
                    activeSheet = .siblingPicker
                } label: {
                    HStack(spacing: 4) {
                        Text(parentPath.isEmpty ? "ホーム" : parentPath).lineLimit(1).truncationMode(.head)
                        if siblings.count > 1 { Image(systemName: "chevron.down.circle") }
                    }.font(.system(size: 12)).foregroundStyle(Theme.mint).padding(.vertical, 2).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(siblings.count < 2)
                .accessibilityHint("同じ階層のプレイリストへ移動")
            }
            HStack(spacing: 4) {
                if editing {
                    Button { renameText = parent?.name ?? ""; activeAlert = .renamePlaylist } label: {
                        Image(systemName: "pencil").foregroundStyle(Theme.accent).frame(width: 44, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("プレイリスト名を変更")
                }
                Text(parent?.name ?? "").font(.system(size: 22, weight: .bold)).foregroundStyle(Theme.text).multilineTextAlignment(.center).lineLimit(2)
            }
            HStack(spacing: 6) {
                if isLocked {
                    Image(systemName: "lock.fill").font(.system(size: 11)).foregroundStyle(Theme.accent).accessibilityLabel("削除ロック中")
                }
                if !includesInAll {
                    Text("全体再生から除外")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .overlay(Capsule().stroke(Theme.line, lineWidth: 1))
                }
                Text("\(totalSongCount)曲" + (childCount == 0 ? "" : " ・ 子リスト \(childCount)"))
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
                    .monospacedDigit()
            }
            HStack(spacing: 10) {
                Button { childName = ""; activeAlert = .createChild } label: {
                    Image(systemName: "folder.badge.plus").font(.system(size: 17)).foregroundStyle(Theme.text)
                        .frame(width: 44, height: 44).background(Circle().fill(Theme.control)).overlay(Circle().stroke(Theme.controlLine, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("子のプレイリストを作る")
                Button { activeSheet = .viewSetting } label: {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(viewSetting != nil ? Theme.accent : Theme.text)
                        .frame(width: 44, height: 44)
                        .background(Circle().fill(viewSetting != nil ? Color(hex: 0x2A2440) : Theme.control))
                        .overlay(Circle().stroke(viewSetting != nil ? Theme.accent.opacity(0.5) : Theme.controlLine, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(viewSetting != nil ? "曲の並べ替え・絞り込み（適用中）" : "曲の並べ替え・絞り込み")
                Spacer(minLength: 0)
                Button { play(shuffled: true) } label: {
                    Image(systemName: "shuffle").font(.system(size: 17)).foregroundStyle(Theme.accent)
                        .frame(width: 44, height: 44).background(Circle().fill(Color(hex: 0x2A2440))).overlay(Circle().stroke(Theme.accent.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("シャッフル再生")
                .disabled(services.player == nil)
                Button { play(shuffled: false) } label: {
                    Image(systemName: "play.fill").font(.system(size: 21)).foregroundStyle(.white)
                        .frame(width: 54, height: 54).background(Circle().fill(Color(hex: 0x7951D8)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("再生")
                .disabled(services.player == nil)
            }
            if let target = playableParent { parentPlayBar(target) }
        }
        .frame(maxWidth: .infinity)
    }

    /// 子のプレイリスト：幅いっぱいのカード（≡・サムネイル・名前・曲数・›）。長押しでつかんで並べ替える。
    private func childCard(_ list: PlaylistItem, siblingIds: [String]) -> some View {
        ZStack {
            cardFace(list, handle: viewSetting == nil).opacity(dragging == list.id ? 0.4 : 1)
            NavigationLink(value: list.id) { EmptyView() }.opacity(0) // 標準の矢印は出さず、カード全体を押せるようにする
        }
        .contentShape(RoundedRectangle(cornerRadius: 12))
        .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 12))
        .onDrag {
            guard viewSetting == nil else { return NSItemProvider() }
            dragging = list.id
            return NSItemProvider(object: list.id as NSString)
        }
        .onDrop(of: [.text], delegate: PlaylistReorderDrop(target: list.id, siblings: siblingIds, dragging: $dragging) { id, target, after in
            guard viewSetting == nil else { return }
            store.perform(["type": "playlist-reorder", "playlistId": id, "targetId": target, "after": after, "parentId": parentId])
        })
        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Theme.background)
    }

    /// 子のプレイリストのカードの見た目。handle：並べ替えのつまみ（≡）を出す。
    private func cardFace(_ list: PlaylistItem, handle: Bool) -> some View {
        let cover = firstCoverInfo(of: list, document: store.document, services: services)
        return HStack(spacing: 12) {
            if handle { Image(systemName: "line.3.horizontal").font(.system(size: 14)).foregroundStyle(Theme.accent.opacity(0.85)) }
            SquareCover(image: cover?.image, focus: cover?.focus, aspectRatio: 1, placeholderSize: 18)
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.coverLine, lineWidth: 1))
                .allowsHitTesting(false)
            Text(list.name).font(.system(size: 15, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: 4)
            PlaylistCount(list: list, document: store.document)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x1C1F2B)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
    }

    // MARK: リスト内検索

    /// 階層の深さぶんの字下げ（深い階層でも、曲名の幅が残るように止める）。
    private static func searchIndent(_ depth: Int) -> CGFloat { CGFloat(min(depth, 4)) * 12 }

    /// 検索の途中・見つからない・並べ替えや絞り込みを選んでいるときの案内。
    @ViewBuilder
    private func searchNotice(query: String, items: [ListSearchItem], songCount: Int) -> some View {
        if items.isEmpty && searchResult?.query != query { // 入力した語の結果が、まだ届いていない
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("検索しています…").font(.system(size: 13)).foregroundStyle(Theme.muted)
            }
            .listRowBackground(Theme.background)
        } else if items.isEmpty {
            HStack {
                Text("「\(query)」に一致する曲がありません").font(.system(size: 13)).foregroundStyle(Theme.muted)
                Spacer()
                Button("クリア") { searchQuery = "" }.font(.system(size: 13))
            }
            .listRowBackground(Theme.background)
        }
        if viewSetting != nil {
            Text("並べ替え・絞り込みを選んでいます（検索結果 \(songCount)曲）。選んだ順で再生します。").font(.system(size: 12)).foregroundStyle(Theme.accent).listRowBackground(Theme.background)
        }
        if selecting && parent?.childIds.isEmpty == false {
            Text("曲を選んでいる間は、このリスト直下の曲だけを検索します。").font(.system(size: 12)).foregroundStyle(Theme.muted).listRowBackground(Theme.background)
        }
    }

    /// 検索で見つかった子リスト（一致した曲がある所までの階層も出す）。途中のリストも通って開き、1つずつ戻れるようにする。
    private func searchListCard(_ list: PlaylistItem, chain: [String], depth: Int) -> some View {
        Button { openBelow(Array(chain.dropFirst())) } label: {
            cardFace(list, handle: false).contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 4, leading: 16 + Self.searchIndent(depth), bottom: 4, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Theme.background)
    }

    /// 曲の1行。owner：その曲を持つリスト（検索で見つけた子リストの曲は、その子リスト）。再生は、開いているリスト全体の中で行う（PC版と同じ）。
    private func songRow(_ entry: EntryItem, owner: String, number: Int?) -> some View {
        let isSelected = selecting && selection.contains(entry.id)
        return HStack(spacing: 8) {
            if selecting {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle").font(.system(size: 20)).foregroundStyle(isSelected ? Theme.accent : Theme.faint)
            }
            SongRow(entry: entry, scope: parentId, services: services, number: number, onRemove: {
                store.perform(["type": "remove", "playlistId": owner, "entryId": entry.id])
            }, removeTitle: owner == parentId ? nil : store.document?.playlist(owner).map { "「\($0.name)」から外す" }, extra: selecting ? { [] } : { parentPlayActions(entry) + songActions(entry, owner: owner) }, placeCount: places[entry.id]?.count, showPlaces: {
                placesEntryId = entry.id
                placesOwnerId = owner
                placesRequest = SongPlacesRequest(id: entry.id, title: entry.title, listId: parentId, places: places[entry.id] ?? [])
            })
            .allowsHitTesting(!selecting) // 選んでいる間は、行を押すと、選ぶ・外すだけ（再生しない）
        }
        .overlay { if selecting { Color.clear.contentShape(Rectangle()).onTapGesture { toggle(entry.id) } } }
    }

    /// 曲の操作に足す項目：曲名の変更・別のリストへ移動/追加・リンク切れURL差し替え。
    private func songActions(_ entry: EntryItem, owner: String) -> [RowAction] {
        var actions = [
            RowAction(icon: "pencil", title: "曲名を変更") { renameSong = entry.title; activeAlert = .renameSong(entry, listId: owner) },
            RowAction(icon: "arrow.right.circle", title: "別のリストへ移動") { activeSheet = .transfer(TransferRequest(listId: owner, entryIds: [entry.id], mode: "move")) },
            RowAction(icon: "plus.circle", title: "別のリストへ追加") { activeSheet = .transfer(TransferRequest(listId: owner, entryIds: [entry.id], mode: "copy")) }
        ]
        if entry.type == "bilibili" {
            actions.append(RowAction(icon: "link.badge.plus", title: "リンク切れURLを差し替え") { activeSheet = .replaceURL(entry, listId: owner) })
        }
        return actions
    }

    private func toggle(_ id: String) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    /// 選んだ曲の操作（画面の下）。検索・絞り込み中も表示中の曲のみを対象にして誤削除を防ぐ。
    private func bulkBar(shownEntries: [EntryItem]) -> some View {
        let shownIds = Set(shownEntries.map(\.id))
        let picked = shownEntries.filter { selection.contains($0.id) }
        let pickedIds = picked.map(\.id)
        let allSelected = !shownEntries.isEmpty && picked.count == shownEntries.count
        let hiddenSelectedCount = selection.subtracting(shownIds).count
        return VStack(spacing: 6) {
            HStack {
                if hiddenSelectedCount > 0 {
                    Text("\(picked.count)曲を選択中（他\(hiddenSelectedCount)件は検索で非表示）")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.accent).lineLimit(1)
                } else {
                    Text("\(picked.count)曲を選択中").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                }
                Spacer()
                Button(allSelected ? "すべて解除" : "すべて選ぶ") {
                    if allSelected { selection.subtract(shownIds) }
                    else { selection.formUnion(shownIds) }
                }.font(.system(size: 13))
            }
            HStack(spacing: 0) {
                barButton("arrow.right.circle", "移動", enabled: !pickedIds.isEmpty) { activeSheet = .transfer(TransferRequest(listId: parentId, entryIds: pickedIds, mode: "move")) }
                barButton("plus.circle", "追加", enabled: !pickedIds.isEmpty) { activeSheet = .transfer(TransferRequest(listId: parentId, entryIds: pickedIds, mode: "copy")) }
                barButton("heart", "お気に入り", enabled: !picked.isEmpty) { Task { await services.player?.setFavorites(entries: picked, true) } }
                barButton("heart.slash", "Fav解除", enabled: !picked.isEmpty) { Task { await services.player?.setFavorites(entries: picked, false) } }
                    .accessibilityLabel("お気に入りから外す")
                if services.downloads != nil {
                    let biliTargets = picked.filter { $0.type == "bilibili" }
                    barButton("arrow.down.circle", "保存", enabled: !biliTargets.isEmpty) { activeDialog = .bulkSave(biliTargets) }
                        .opacity(biliTargets.isEmpty ? 0.4 : 1)
                }
                barButton("minus.circle", "リストから外す", destructive: true, enabled: !pickedIds.isEmpty) { activeDialog = .removeSelected(pickedIds) }
            }
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
        .background(.ultraThinMaterial)
    }

    private func barButton(_ icon: String, _ label: String, destructive: Bool = false, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 17))
                Text(label).font(.system(size: 10)).lineLimit(1).minimumScaleFactor(0.7)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(destructive ? Theme.warning : Theme.text)
        }
        .disabled(!enabled)
    }

    /// 手動の並べ替え（保存した順。並べ替え・絞り込みを選んでいる間は、使えない）。
    private func moveEntries(_ source: IndexSet, _ destination: Int) {
        guard let move = MoveMapper.map(ids: entries.map(\.id), from: source, to: destination) else { return }
        store.perform(["type": "reorder", "playlistId": parentId, "entryId": move.id, "targetId": move.targetId, "after": move.after])
    }

    private func play(shuffled: Bool) {
        guard let player = services.player else { return }
        if isSearching {
            let visible = ListSearchItem.songs(searchItems)
            guard !visible.isEmpty else { return }
            let visibleIds = visible.map(\.id)
            let startId = shuffled ? nil : visible.first(where: { player.canPlay($0) })?.id
            let beforeSession = player.playSession
            Task {
                await player.play(entryId: startId, scope: parentId, entryIds: visibleIds, fromStart: !shuffled && startId == nil, setShuffle: shuffled ? nil : false)
                if player.playSession != beforeSession && player.current != nil {
                    OpenPlayer.request()
                }
            }
            return
        }
        let beforeSession = player.playSession
        Task {
            await player.play(entryId: nil, scope: parentId, fromStart: !shuffled, setShuffle: shuffled ? nil : false)
            if player.playSession != beforeSession && player.current != nil {
                OpenPlayer.request()
            }
        }
    }

    /// リスト内の検索バー（子・孫のリストの曲と、リスト名も対象）。
    private var searchBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
            TextField("このリスト内を検索", text: $searchQuery)
                .font(.system(size: 14))
                .foregroundStyle(Theme.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
            if !searchQuery.isEmpty {
                Button { searchQuery = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.muted)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("検索をクリア")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.line, lineWidth: 1))
    }
}
