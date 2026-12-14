import Combine
import SwiftUI
import UniformTypeIdentifiers

// 1つのリストのページ。LibraryViews.swift から分けたもの（動作は同じ）。

/// 1つのリストのページ：上に先頭の曲のサムネイル（左上に戻る・右上にメニュー）→ 中央にプレイリスト名 → ボタン（左：子のプレイリストを作る／右：シャッフル再生・再生。アイコンだけ）
/// → 子のプレイリスト（幅いっぱいのカード。長押しで並べ替え）→ 曲。曲の追加は、右下に浮かぶ＋ボタン（このリストへ追加）。
struct PlaylistDetail: View {
    @EnvironmentObject private var observer: ServicesObserver
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: LibraryStore
    let services: Services
    let parentId: String
    @Binding var reveal: RevealTarget?
    /// 「この曲があるリスト」から選んだ場所を開く。
    let openPlace: (RevealTarget) -> Void
    @State private var parentPath = ""
    @State private var places: [String: [SongPlace]] = [:]
    @State private var placesRequest: SongPlacesRequest?
    /// 「Nリスト」を押した行の登録曲ID（閉じたあとの移動で使う）。
    @State private var placesEntryId: String?
    @State private var showSiblingPicker = false
    @State private var pendingSiblingTarget: RevealTarget?
    @State private var editMode: EditMode = .inactive
    @State private var showAdd = false
    /// 「コピーしたリンクを追加」から開いた（貼り付けたら、そのまま追加する）。クリップボードにリンクらしいものがあるときだけ、ボタンを出す。
    @State private var addFromClipboard = false
    @State private var clipboardLink = false
    @State private var showSave = false
    @State private var showAutoDownload = false
    @State private var creatingChild = false
    @State private var childName = ""
    @State private var renaming = false
    @State private var renameText = ""
    @State private var confirmDelete = false
    @State private var confirmRemoveOffline = false
    @State private var offlineRemovalDialogTitle = ""
    @State private var offlineRemovalKeys: [String] = []
    @State private var revealTask: Task<Void, Never>?
    /// 先頭の画像のスクロール進捗を上部バーだけに伝え、リスト本体の毎フレーム再描画を避ける。
    @State private var scrollBox = HeroScrollBox()
    @State private var dragging: String?
    /// 曲の並べ替え・絞り込み（選んでいるときだけ）。結果の曲のIDの並びは、共通JS（PC版と同じ規則）で求める。
    @State private var showView = false
    @State private var viewTick = 0
    @State private var arrangedIds: [String]?
    @State private var showArtworkOptions = false
    @State private var includeChildArtwork = false
    /// 複数の曲を選んで、まとめて操作する（移動・追加・お気に入り・保存・外す）。
    @State private var selecting = false
    @State private var selection: Set<String> = []
    @State private var confirmRemoveSelected = false
    @State private var confirmBulkSave = false
    /// リスト内検索の入力文字列。
    @State private var searchQuery = ""
    /// 曲名の変更・1曲の移動/追加・URLのまとめ追加・リンク切れURL差し替え。
    @State private var renameTarget: EntryItem?
    @State private var renameSong = ""
    @State private var replaceURLTarget: EntryItem?
    @State private var transfer: TransferRequest?
    @State private var showBulkAdd = false
    @State private var extrasRevision = 0

    private var extrasChanges: AnyPublisher<Int, Never> {
        guard let player = services.player else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return player.$extrasRevision.eraseToAnyPublisher()
    }

    struct TransferRequest: Identifiable {
        let id = UUID()
        let entryIds: [String]
        let mode: String
    }

    private var parent: PlaylistItem? { store.document?.playlist(parentId) }
    private var entries: [EntryItem] { parent?.entries ?? [] }
    private var viewSetting: EntryViewSetting? { _ = viewTick; return services.player?.listViews.view(for: parentId) }
    /// 画面に出す曲（並べ替え・絞り込みを選んでいれば、その結果。さらにリスト内検索があれば絞り込む）。
    private var shown: [EntryItem] {
        let base: [EntryItem]
        if viewSetting != nil, let ids = arrangedIds {
            var byId: [String: EntryItem] = [:]
            for entry in entries { byId[entry.id] = entry }
            base = ids.compactMap { byId[$0] }
        } else {
            base = entries
        }
        return PlaylistEntryFilter.filter(base, query: searchQuery)
    }
    private var trimmedQuery: String { searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var isSearching: Bool { !trimmedQuery.isEmpty }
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

    private func refreshArtwork(clear: Bool) {
        guard let document = store.document, let downloads = services.downloads else { return }
        let target = includeChildArtwork ? document.branch(parentId).flatMap(\.entries) : entries
        downloads.rebuildAllArtwork(entries: document.playlists.flatMap(\.entries), mediaDirectory: store.mediaDirectory,
                                    clearExisting: clear, scope: Set(target.map(\.id)))
        showArtworkOptions = false
    }

    private var artworkOptions: some View {
        NavigationStack {
            Form {
                Toggle("子プレイリストも対象にする", isOn: $includeChildArtwork).disabled(parent?.childIds.isEmpty != false)
                Button("未取得のサムネイルのみ取得") { refreshArtwork(clear: false) }
                Button("古いサムネイルを削除してすべて更新", role: .destructive) { refreshArtwork(clear: true) }
                Text("同じ曲の画像はほかのリストでも更新されます。進捗は設定から確認できます。").font(.footnote)
            }
            .navigationTitle("サムネイルを取得").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { showArtworkOptions = false } } }
        }.presentationDetents([.medium, .large])
    }
    private var editing: Bool { editMode == .active }
    private var coverInfo: (image: UIImage, focus: ArtworkFocus?)? { parent.flatMap { firstCoverInfo(of: $0, document: store.document, services: services, thumbnail: false) } }

    var body: some View {
        let shownEntries = shown
        let childLists = children
        let childIds = childLists.map(\.id)
        let currentTrimmedQuery = trimmedQuery
        let searching = !currentTrimmedQuery.isEmpty
        ScrollViewReader { proxy in
        List {
            hero
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
                .listRowBackground(Theme.background)
            titleBlock(childCount: childLists.count)
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(Theme.background)
            if !entries.isEmpty && !editing {
                searchBar
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 6, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Theme.background)
            }
            if clipboardLink && !editing {
                Button { addFromClipboard = true; showAdd = true } label: {
                    Label("コピーしたリンクを、このリストへ追加…", systemImage: "doc.on.clipboard").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(Theme.background)
            }
            if editing {
                EditNotice(text: "編集中です。曲は、右端のつまみ（≡）をドラッグして並べ替えます。曲を外すときは、曲の「…」から「このリストから外す」を選びます。プレイリストは、編集中でなくても、カードを長押ししてつかみ、動かして並べ替えられます。終わったら、右上のチェックを押します。")
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Theme.background)
            }
            ForEach(childLists) { list in childCard(list, siblingIds: childIds) }
            if entries.isEmpty { Text("曲はありません。右下の ＋ から追加できます。").font(.system(size: 13)).foregroundStyle(Theme.muted).listRowBackground(Theme.background) }
            if viewSetting != nil {
                Text("並べ替え・絞り込みを選んでいます（\(shownEntries.count)/\(entries.count)曲）。選んだ順で再生します。").font(.system(size: 12)).foregroundStyle(Theme.accent).listRowBackground(Theme.background)
            }
            if searching && shownEntries.isEmpty {
                HStack {
                    Text("「\(currentTrimmedQuery)」に一致する曲がありません").font(.system(size: 13)).foregroundStyle(Theme.muted)
                    Spacer()
                    Button("クリア") { searchQuery = "" }.font(.system(size: 13))
                }
                .listRowBackground(Theme.background)
            }
            let numbers = originalNumbers
            ForEach(shownEntries) { entry in
                let isSelected = selecting && selection.contains(entry.id)
                HStack(spacing: 8) {
                    if selecting {
                        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle").font(.system(size: 20)).foregroundStyle(isSelected ? Theme.accent : Theme.faint)
                    }
                    SongRow(entry: entry, scope: parentId, services: services, number: numbers[entry.id], onRemove: {
                        store.perform(["type": "remove", "playlistId": parentId, "entryId": entry.id])
                    }, extra: selecting ? { [] } : { songActions(entry) }, placeCount: places[entry.id]?.count, showPlaces: {
                        placesEntryId = entry.id
                        placesRequest = SongPlacesRequest(id: entry.id, title: entry.title, listId: parentId, places: places[entry.id] ?? [])
                    })
                    .allowsHitTesting(!selecting) // 選んでいる間は、行を押すと、選ぶ・外すだけ（再生しない）
                }
                .overlay { if selecting { Color.clear.contentShape(Rectangle()).onTapGesture { toggle(entry.id) } } }
            }
            .onMove(perform: (viewSetting != nil || searching) ? nil : moveEntries)
            Color.clear.frame(height: 90).listRowBackground(Theme.background).listRowSeparator(.hidden) // 右下の＋ボタンと再生バーに隠れないための余白
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .ignoresSafeArea(edges: .top)
        .onAppear { scrollToRevealed(proxy) }
        .sheet(isPresented: $showArtworkOptions) { artworkOptions }
        .task(id: ArrangeKey(view: viewSetting, entries: arrangementEntries, revision: extrasRevision)) {
            guard let view = viewSetting, let player = services.player else { arrangedIds = nil; return }
            let result = await player.arrangedIds(forEntries: arrangementEntries, view: view)
            if !Task.isCancelled { arrangedIds = result }
        }
        .onReceive(extrasChanges) { extrasRevision = $0 }
        .sheet(isPresented: $showView) {
            EntryViewSheet(initial: viewSetting ?? EntryViewSetting()) { next in
                services.player?.listViews.set(next, for: parentId)
                arrangedIds = nil
                viewTick += 1
                Task { await services.player?.onListViewChanged(playlistId: parentId) }
            }
        }
        .safeAreaInset(edge: .bottom) { if selecting { bulkBar(shownEntries: shownEntries) } }
        .sheet(item: $transfer) { request in
            PlaylistPickerSheet(document: store.document, services: services, exclude: [parentId], title: request.mode == "move" ? "移動先のリスト" : "追加先のリスト", actionLabel: request.mode == "move" ? "移動する" : "追加する") { destinations in
                store.perform(["type": "entries-transfer", "playlistId": parentId, "entryIds": request.entryIds, "destinationIds": destinations, "mode": request.mode])
                selection = []
                if request.mode == "move" { selecting = false }
            }
        }
        .sheet(isPresented: $showBulkAdd) {
            BulkAddSheet(store: store, downloads: services.downloads, playlistId: parentId, playlistName: parent?.name ?? "", isPresented: $showBulkAdd)
        }
        .sheet(item: $replaceURLTarget) { entry in
            ReplaceURLSheet(
                store: store,
                services: services,
                playlistId: parentId,
                entry: entry,
                placeCount: places[entry.id]?.count ?? 1
            )
        }
        .alert("曲名を変更", isPresented: Binding(get: { renameTarget != nil }, set: { if !$0 { renameTarget = nil } })) {
            TextField("曲名", text: $renameSong)
            Button("保存") {
                if let target = renameTarget { store.perform(["type": "title", "playlistId": parentId, "entryId": target.id, "title": renameSong.trimmingCharacters(in: .whitespacesAndNewlines)]) }
                renameTarget = nil
            }
            Button("キャンセル", role: .cancel) { renameTarget = nil }
        } message: { Text("このリストでの曲名です。空にすると、動画IDの名前になります。") }
        .confirmationDialog("選んだ\(selection.count)曲を、このリストから外します。「最近削除」から、30日間、元に戻せます。", isPresented: $confirmRemoveSelected, titleVisibility: .visible) {
            Button("外す", role: .destructive) {
                store.perform(["type": "remove-many", "playlistId": parentId, "entryIds": Array(selection)])
                selection = []; selecting = false
            }
            Button("キャンセル", role: .cancel) {}
        }
        .confirmationDialog("選んだBilibiliの曲を保存します", isPresented: $confirmBulkSave, titleVisibility: .visible) {
            let targets = shownEntries.filter { selection.contains($0.id) && $0.type == "bilibili" }
            Button("音声を保存（\(targets.count)曲）") {
                services.downloads?.saveAll(entries: targets, kind: "audio")
                selection = []; selecting = false
            }
            Button("動画を保存（\(DownloadService.preferredHeight)p・\(targets.count)曲）") {
                services.downloads?.saveAll(entries: targets, kind: "video")
                selection = []; selecting = false
            }
            Button("キャンセル", role: .cancel) {}
        }
        .onChange(of: reveal) { _ in scrollToRevealed(proxy) }
        .modifier(PlaylistLocations(document: store.document, services: services, player: services.player, playlistId: parentId, parentPath: $parentPath, places: $places, request: $placesRequest) { place in
            // 同じリストに同じ曲が複数あるときは、押した行へ戻る
            let entryId = place.playlistId == parentId ? (placesEntryId ?? place.entryId) : place.entryId
            openPlace(RevealTarget(chain: place.chain, listId: place.playlistId, entryId: entryId))
        })
        .sheet(isPresented: $showSiblingPicker, onDismiss: {
            guard let target = pendingSiblingTarget else { return }
            pendingSiblingTarget = nil
            openPlace(target)
        }) {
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
                    showSiblingPicker = false
                }
            }
        }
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
            if !selecting { AddSongButton(player: services.player) { showAdd = true } } // 曲を選んでいる間は、操作欄と重なるため隠す
        }
        .sheet(isPresented: $showAdd, onDismiss: {
            addFromClipboard = false
            Task { clipboardLink = await ClipboardLink.pasteboardHasLink() }
        }) {
            AddSongSheet(store: store, downloads: services.downloads, playlistId: parentId, playlistName: parent?.name ?? "", isPresented: $showAdd, startWithPaste: addFromClipboard)
        }
        .task { clipboardLink = await ClipboardLink.pasteboardHasLink() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { clipboardLink = await ClipboardLink.pasteboardHasLink() }
        }
        .sheet(isPresented: $showSave) {
            if let downloads = services.downloads {
                PlaylistSaveSheet(store: store, downloads: downloads, playlistId: parentId, playlistName: parent?.name ?? "", isPresented: $showSave)
            }
        }
        .sheet(isPresented: $showAutoDownload) {
            if let downloads = services.downloads, let autoStore = downloads.autoDownloads {
                PlaylistAutoDownloadSheet(playlistId: parentId, playlistName: parent?.name ?? "", store: autoStore) { rule in
                    if rule != nil {
                        downloads.scheduleAutoDownload(resetPause: true, clearAttempted: true, delayNanoseconds: 400_000_000)
                    }
                }
            }
        }
        .alert("子のプレイリストを作る", isPresented: $creatingChild) {
            TextField("名前", text: $childName)
            Button("作成") { store.perform(["type": "create", "name": childName, "parentId": parentId, "select": false]) }
            Button("キャンセル", role: .cancel) {}
        }
        .alert("名前を変更", isPresented: $renaming) {
            TextField("名前", text: $renameText)
            Button("変更") { store.perform(["type": "rename", "playlistId": parentId, "name": renameText]) }
            Button("キャンセル", role: .cancel) {}
        }
        .confirmationDialog(offlineRemovalDialogTitle, isPresented: $confirmRemoveOffline, titleVisibility: .visible) {
            if !offlineRemovalKeys.isEmpty {
                Button("削除", role: .destructive) {
                    let keys = offlineRemovalKeys
                    Task {
                        guard let downloads = services.downloads, downloads.savedSummary(keys: keys).count > 0 else { return }
                        if let current = services.player?.current, entries.contains(where: { $0.id == current.entryId }) { services.player?.stop() }
                        _ = await downloads.removeOffline(keys: keys)
                    }
                }
            }
            Button("キャンセル", role: .cancel) {}
        }
        .confirmationDialog("このプレイリストを削除", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("このリストだけ削除", role: .destructive) { deleteList(includeChildren: false) }
            if parent?.childIds.isEmpty == false {
                Button("子孫もまとめて削除", role: .destructive) { deleteList(includeChildren: true) }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("このリストだけ削除すると子は1つ上へ移ります。まとめて削除しても、ほかの親に属する子は残ります。")
        }
        .onAppear {
            #if DEBUG
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: "FavecusDemoEdit") { editMode = .active }
            if defaults.bool(forKey: "FavecusDemoAdd") { showAdd = true }
            if defaults.bool(forKey: "FavecusDemoSave") { showSave = true }
            if defaults.bool(forKey: "FavecusDemoSelect") { selecting = true; selection = Set(entries.prefix(2).map(\.id)) }
            if defaults.bool(forKey: "FavecusDemoView") { showView = true }
            if defaults.bool(forKey: "FavecusDemoBulkAdd") { showBulkAdd = true }
            #endif
        }
        } // ScrollViewReader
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

    /// 再生画面から曲の位置を指定されたとき、このリストの曲まで動かす（画面が出そろってから）。ほかのリストの指定は、何もしない。
    private func scrollToRevealed(_ proxy: ScrollViewProxy) {
        revealTask?.cancel()
        guard let target = reveal, target.listId == parentId else { return }
        guard let entryId = target.entryId, entries.contains(where: { $0.id == entryId }) else { reveal = nil; return }
        revealTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled, reveal == target else { return }
            withAnimation { proxy.scrollTo(entryId, anchor: .center) }
            reveal = nil
        }
    }

    // MARK: 上の部分

    /// 先頭の曲のサムネイルを大きく。左上に戻る、右上にメニュー（編集中は終わるチェック）。
    private var hero: some View {
        Theme.panel
            .frame(maxWidth: .infinity)
            .frame(height: 260 + Self.topInset)
            .overlay {
                if let coverInfo {
                    FocusedCoverImage(image: coverInfo.image, focus: coverInfo.focus)
                } else {
                    Image(systemName: "music.note.list").font(.system(size: 56)).foregroundStyle(Color(hex: 0x50586F))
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

    private func toggleLock(children: Bool) {
        let selected = children ? locksChildren : parent?.lockSelfOnly == true
        store.perform(["type": "playlist-lock", "playlistId": parentId, "locked": !selected, "includeChildren": children])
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
                            Button { withAnimation { editMode = .active } } label: { Label("編集（名前・並べ替え・削除）", systemImage: "pencil") }
                            Button { withAnimation { selecting.toggle(); selection = [] } } label: { Label(selecting ? "選択を終わる" : "曲を選ぶ", systemImage: selecting ? "checkmark.circle" : "checkmark.circle.badge.questionmark") }
                            Button { showBulkAdd = true } label: { Label("URLをまとめて追加", systemImage: "link.badge.plus") }
                            Button { showView = true } label: { Label(viewSetting != nil ? "曲の並べ替え・絞り込み（選択中）" : "曲の並べ替え・絞り込み", systemImage: "line.3.horizontal.decrease.circle") }
                            if services.downloads != nil { Button { showSave = true } label: { Label("このプレイリストの曲を保存", systemImage: "arrow.down.circle") } }
                            if let autoStore = services.downloads?.autoDownloads {
                                let rule = autoStore.rule(for: parentId)
                                let autoLabel = rule == nil ? "自動オフライン保存" : (rule?.kind == "video" ? "自動オフライン保存（動画）" : "自動オフライン保存（音声）")
                                Button { showAutoDownload = true } label: { Label(autoLabel, systemImage: "arrow.triangle.2.circlepath.circle") }
                            }
                            if services.downloads != nil { Button { includeChildArtwork = false; showArtworkOptions = true } label: { Label("サムネイルを取得", systemImage: "photo") } }
                            if services.downloads != nil { Button { let target = offlineTarget; let saved: (count: Int, bytes: Int64) = services.downloads?.savedSummary(keys: target.keys) ?? (0, 0); offlineRemovalDialogTitle = offlineRemovalTitle(for: target, saved: saved); offlineRemovalKeys = saved.count > 0 ? target.keys : []; confirmRemoveOffline = true } label: { Label("このプレイリストのオフライン用データを削除", systemImage: "trash.slash") } }
                            Menu { lockOptions } label: { Label("削除ロックの設定", systemImage: lockIcon) }
                            if !isLocked {
                                Button(role: .destructive) { confirmDelete = true } label: { Label("プレイリストを削除", systemImage: "trash") }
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

    /// 中央にプレイリスト名、その下に、ボタン（アイコンだけ）。
    private func titleBlock(childCount: Int) -> some View {
        VStack(spacing: 12) {
            if let document = store.document, let chain = document.path(to: parentId) {
                let prefix = Array(chain.dropLast())
                let siblings = document.children(of: prefix.last)
                Button {
                    showSiblingPicker = true
                } label: {
                    HStack(spacing: 4) {
                        Text(parentPath.isEmpty ? "ホーム" : parentPath).lineLimit(1).truncationMode(.head)
                        if siblings.count > 1 { Image(systemName: "chevron.down.circle") }
                    }.font(.system(size: 13)).foregroundStyle(Theme.mint).padding(.vertical, 2).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(siblings.count < 2)
                .accessibilityHint("同じ階層のプレイリストへ移動")
            }
            HStack {
                if editing {
                    Button { renameText = parent?.name ?? ""; renaming = true } label: {
                        Image(systemName: "pencil").foregroundStyle(Theme.accent).frame(width: 44, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("プレイリスト名を変更")
                }
                Text(parent?.name ?? "").font(.system(size: 26, weight: .bold)).foregroundStyle(Theme.text).multilineTextAlignment(.center).lineLimit(2)
            }
            Text("\(entries.count)曲" + (childCount == 0 ? "" : " ・ 子のプレイリスト \(childCount)")).font(.system(size: 12)).foregroundStyle(Theme.muted)
            HStack(spacing: 12) {
                Button { childName = ""; creatingChild = true } label: {
                    Image(systemName: "folder.badge.plus").font(.system(size: 18)).foregroundStyle(Theme.text)
                        .frame(width: 48, height: 48).background(Circle().fill(Theme.control)).overlay(Circle().stroke(Theme.controlLine, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("子のプレイリストを作る")
                Menu { lockOptions } label: {
                    Image(systemName: lockIcon).font(.system(size: 18, weight: .medium))
                        .foregroundStyle(isLocked ? Theme.accent : Theme.text)
                        .frame(width: 48, height: 48)
                        .background(Circle().fill(isLocked ? Color(hex: 0x2A2440) : Theme.control))
                        .overlay(Circle().stroke(isLocked ? Theme.accent.opacity(0.5) : Theme.controlLine, lineWidth: 1))
                }
                .accessibilityLabel("削除ロックを設定")
                .accessibilityValue(lockStatus)
                Spacer(minLength: 0)
                Button { play(shuffled: true) } label: {
                    Image(systemName: "shuffle").font(.system(size: 18)).foregroundStyle(Theme.accent)
                        .frame(width: 48, height: 48).background(Circle().fill(Color(hex: 0x2A2440))).overlay(Circle().stroke(Theme.accent.opacity(0.45), lineWidth: 1))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("シャッフル再生")
                .disabled(services.player == nil)
                Button { play(shuffled: false) } label: {
                    Image(systemName: "play.fill").font(.system(size: 24)).foregroundStyle(.white)
                        .frame(width: 64, height: 64).background(Circle().fill(Color(hex: 0x7951D8)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("再生")
                .disabled(services.player == nil)
            }
        }
        .frame(maxWidth: .infinity)
    }

    /// 子のプレイリスト：幅いっぱいのカード（≡・先頭の曲のサムネイル・名前・曲数・›）。長押しでつかんで並べ替える。
    @ViewBuilder
    private func childCard(_ list: PlaylistItem, siblingIds: [String]) -> some View {
        let card = HStack(spacing: 12) {
            if viewSetting == nil { Image(systemName: "line.3.horizontal").font(.system(size: 14)).foregroundStyle(Theme.accent.opacity(0.85)) }
            ArtworkTile(image: firstCover(of: list, document: store.document, services: services), side: 56, corner: 4)
            Text(list.name).font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: 4)
            PlaylistCount(list: list, document: store.document)
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(hex: 0x1C1F2B)))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line, lineWidth: 1))
        .opacity(dragging == list.id ? 0.4 : 1)
        ZStack {
            card
            NavigationLink(value: list.id) { EmptyView() }.opacity(0) // 標準の矢印は出さず、カード全体を押せるようにする
        }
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

    /// 曲の操作に足す項目：曲名の変更・別のリストへ移動/追加・リンク切れURL差し替え。
    private func songActions(_ entry: EntryItem) -> [RowAction] {
        var actions = [
            RowAction(icon: "pencil", title: "曲名を変更") { renameSong = entry.title; renameTarget = entry },
            RowAction(icon: "arrow.right.circle", title: "別のリストへ移動") { transfer = TransferRequest(entryIds: [entry.id], mode: "move") },
            RowAction(icon: "plus.circle", title: "別のリストへ追加") { transfer = TransferRequest(entryIds: [entry.id], mode: "copy") }
        ]
        if entry.type == "bilibili" {
            actions.append(RowAction(icon: "link.badge.plus", title: "リンク切れURLを差し替え") { replaceURLTarget = entry })
        }
        return actions
    }

    private func toggle(_ id: String) {
        if selection.contains(id) { selection.remove(id) } else { selection.insert(id) }
    }

    /// 選んだ曲の操作（画面の下）。
    private func bulkBar(shownEntries: [EntryItem]) -> some View {
        let picked = shownEntries.filter { selection.contains($0.id) }
        let pickedIds = picked.map(\.id)
        let allSelected = !shownEntries.isEmpty && selection.count == shownEntries.count
        return VStack(spacing: 6) {
            HStack {
                Text("\(selection.count)曲を選択中").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.accent)
                Spacer()
                Button(allSelected ? "選びなおす" : "すべて選ぶ") { selection = allSelected ? [] : Set(shownEntries.map(\.id)) }.font(.system(size: 13))
            }
            HStack(spacing: 0) {
                barButton("arrow.right.circle", "移動") { transfer = TransferRequest(entryIds: pickedIds, mode: "move") }
                barButton("plus.circle", "追加") { transfer = TransferRequest(entryIds: pickedIds, mode: "copy") }
                barButton("heart", "お気に入り") { Task { await services.player?.setFavorites(entries: picked, true) } }
                barButton("heart.slash", "外す") { Task { await services.player?.setFavorites(entries: picked, false) } }
                if services.downloads != nil {
                    let hasBili = picked.contains { $0.type == "bilibili" }
                    barButton("arrow.down.circle", "保存") { confirmBulkSave = true }
                        .disabled(!hasBili)
                        .opacity(hasBili ? 1 : 0.4)
                }
                barButton("minus.circle", "リストから", destructive: true) { confirmRemoveSelected = true }
            }
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 4)
        .background(.ultraThinMaterial)
    }

    private func barButton(_ icon: String, _ label: String, destructive: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.system(size: 18))
                Text(label).font(.system(size: 10))
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(destructive ? Theme.warning : Theme.text)
        }
        .disabled(selection.isEmpty)
    }

    /// 手動の並べ替え（保存した順。並べ替え・絞り込みを選んでいる間は、使えない）。
    private func moveEntries(_ source: IndexSet, _ destination: Int) {
        guard let move = MoveMapper.map(ids: entries.map(\.id), from: source, to: destination) else { return }
        store.perform(["type": "reorder", "playlistId": parentId, "entryId": move.id, "targetId": move.targetId, "after": move.after])
    }

    private func play(shuffled: Bool) {
        guard let player = services.player else { return }
        let match = isSearching && !shuffled ? shown.first(where: { player.canPlay($0) }) : nil
        if !shuffled { player.setShuffle(false) }
        OpenPlayer.request()
        Task { await player.play(entryId: match?.id, scope: parentId, fromStart: !shuffled && match == nil) }
    }

    /// プレイリスト内の曲名・動画ID・パート絞り込みバー。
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
                }
                .buttonStyle(.plain)
                .accessibilityLabel("検索をクリア")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.control))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.controlLine, lineWidth: 1))
    }
}

/// スクロール進捗（0〜1）を上部固定バーだけに配信するための軽量トラッカー。
private final class HeroScrollTracker: ObservableObject {
    @Published var progress: CGFloat = 0

    @MainActor
    func update(heroTop: CGFloat) {
        let next = min(1, max(0, (-heroTop - 120) / 100))
        if abs(progress - next) > 0.005 || (next == 0 && progress != 0) || (next == 1 && progress != 1) {
            progress = next
        }
    }
}

/// PlaylistDetail 本体が HeroScrollTracker を購読しないように包むボックス。
private struct HeroScrollBox {
    let tracker = HeroScrollTracker()
}

/// 上に固定するバー：戻る・（スクロールすると）題名・再生・メニュー（編集中は終わるチェック）。
private struct PinnedPlaylistBar<MenuContent: View>: View {
    @ObservedObject var tracker: HeroScrollTracker
    let title: String
    let subtitle: String
    let editing: Bool
    let topInset: CGFloat
    let canPlay: Bool
    let onBack: () -> Void
    let onDoneEdit: () -> Void
    let onPlay: () -> Void
    @ViewBuilder let menu: () -> MenuContent

    var body: some View {
        let progress = tracker.progress
        HStack(spacing: 10) {
            circle("chevron.left", label: "ひとつ前へ戻る", action: onBack)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1)
                if !subtitle.isEmpty { Text(subtitle).font(.system(size: 10)).foregroundStyle(Theme.mint).lineLimit(1).truncationMode(.head) }
            }
            .opacity(progress)
            Spacer(minLength: 0)
            if editing {
                circle("checkmark", label: "編集を終わる", action: onDoneEdit)
            } else {
                if progress > 0.5 {
                    circle("play.fill", label: "再生", action: onPlay)
                        .disabled(!canPlay)
                }
                menu()
            }
        }
        .padding(.horizontal, 12).padding(.top, topInset + 8).padding(.bottom, 6)
        .background(Theme.background.opacity(progress).ignoresSafeArea(edges: .top))
    }

    private func circle(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
                .frame(width: 44, height: 44).background(Circle().fill(Color.black.opacity(0.45)))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// プレイリスト内検索（全角半角・大小・ひらがな/カタカナ同一視、空白区切り AND）。
enum PlaylistEntryFilter {
    static func normalize(_ text: String) -> String {
        let half = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        let kana = half.applyingTransform(.hiraganaToKatakana, reverse: false) ?? half
        return kana.lowercased()
    }

    static func filter(_ entries: [EntryItem], query: String) -> [EntryItem] {
        let tokens = normalize(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return entries }
        return entries.filter { entry in
            var haystack = entry.title
            if let videoId = entry.videoId { haystack += " " + videoId }
            if let part = entry.part { haystack += " p\(part)" }
            if let url = entry.url { haystack += " " + url }
            if let fileName = entry.fileName { haystack += " " + fileName }
            let normalized = normalize(haystack)
            return tokens.allSatisfy { normalized.contains($0) }
        }
    }
}

/// 「この曲があるリスト」の表示の指定。
struct SongPlacesRequest: Identifiable {
    let id: String
    let title: String
    let listId: String
    let places: [SongPlace]
}

/// リンク切れ時に曲名・並び順・所属リスト・再生回数・お気に入りを引き継いでURLだけを差し替えるシート。
private struct ReplaceURLSheet: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    let playlistId: String
    let entry: EntryItem
    let placeCount: Int
    @Environment(\.dismiss) private var dismiss
    @State private var newURL = ""
    @State private var applyAll = true
    @State private var working = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(entry.title.isEmpty ? (entry.videoId ?? "（無題）") : entry.title)
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.text)
                        Text(entry.url ?? entry.videoId ?? "")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(2)
                    }
                    TextField("https://www.bilibili.com/video/BV…/", text: $newURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.text)
                    if placeCount > 1 {
                        Toggle("同じ動画がある他のリスト（全\(placeCount)箇所）も差し替える", isOn: $applyAll)
                            .font(.system(size: 13))
                            .tint(Theme.accent)
                    }
                } header: {
                    Text("新しい動画URL（またはBV番号）")
                } footer: {
                    Text("曲名・並び順・所属リスト・再生回数・お気に入りを引き継いだまま、動画のURLだけを差し替えます。")
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage).font(.footnote).foregroundStyle(Theme.warning)
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("URLを差し替え")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") { dismiss() }.disabled(working)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(working ? "処理中…" : "差し替える") { submit() }
                        .disabled(working || newURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
        .presentationDetents([.medium, .large])
    }

    private func submit() {
        let trimmed = newURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !working else { return }
        working = true
        errorMessage = nil
        Task {
            // Bilibili共有文（題名つき・b23.tv短縮リンク）も展開してから共通JSへ渡す（PC版の ExpandShortBilibiliURLs と揃える）。
            let normalized = await ClipboardLink.normalized(trimmed)
            if normalized != trimmed { newURL = normalized }
            var duration: Double?
            var thumbnail: String?
            if let downloads = services.downloads, let info = try? await downloads.videoInfo(url: normalized) {
                if info.duration > 0 { duration = info.duration }
                thumbnail = info.thumbnailURL
            }
            guard let replaced = await store.replaceURL(
                playlistId: playlistId,
                entryId: entry.id,
                url: normalized,
                applyAll: placeCount > 1 ? applyAll : true,
                duration: duration
            ) else {
                errorMessage = store.notice ?? "URLを差し替えできませんでした。"
                store.notice = nil
                working = false
                return
            }
            if let oldKey = replaced.oldKey, let newKey = replaced.newKey, oldKey != newKey {
                await services.player?.counts?.transferKey(from: oldKey, to: newKey)
                if let fav = services.player?.favorites, fav.contains(oldKey) {
                    _ = fav.set(newKey, true)
                    if !replaced.oldStillUsed { _ = fav.set(oldKey, false) }
                }
                if let hist = services.player?.history {
                    let recent = await hist.keys(limit: 500)
                    if recent.contains(oldKey) { await hist.add(key: newKey) }
                }
            }
            await services.downloads?.refreshKeys(entries: store.document?.playlists.flatMap(\.entries) ?? [])
            if let updatedURL = store.document?.playlist(playlistId)?.entries.first(where: { $0.id == entry.id })?.url {
                await services.downloads?.fetchThumbnail(forVideoURL: updatedURL, thumbnailURL: thumbnail)
            }
            working = false
            dismiss()
        }
    }
}

/// 同じ階層のプレイリストをサムネイル付きの一覧から選んで移動するシート。
private struct SiblingPlaylistPickerSheet: View {
    @EnvironmentObject private var observer: ServicesObserver
    let document: LibraryDocument
    let services: Services
    let siblings: [PlaylistItem]
    let currentId: String
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var filtered: [PlaylistItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return siblings }
        let normalizedQuery = Self.normalize(trimmed)
        let tokens = normalizedQuery.split(whereSeparator: \.isWhitespace).map(String.init)
        return siblings.filter { list in
            let target = Self.normalize(list.name)
            return tokens.allSatisfy { target.contains($0) }
        }
    }

    private static func normalize(_ value: String) -> String {
        let folded = value.precomposedStringWithCompatibilityMapping.lowercased()
        let katakanaToHiragana = folded.applyingTransform(.hiraganaToKatakana, reverse: true) ?? folded
        return katakanaToHiragana
    }

    var body: some View {
        let _ = observer
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if filtered.isEmpty {
                        Text("一致するプレイリストがありません。")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, 28)
                            .listRowBackground(Theme.background)
                            .listRowSeparator(.hidden)
                    } else {
                        ForEach(filtered) { list in
                            let isCurrent = list.id == currentId
                            let covers = coverCollageInfo(of: list, document: document, services: services)
                            Button {
                                onPick(list.id)
                            } label: {
                                HStack(spacing: 12) {
                                    CollageCover(covers: covers, aspectRatio: 1, placeholderSize: 18)
                                        .frame(width: 46, height: 46)
                                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                        .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.coverLine, lineWidth: 1))
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(list.name)
                                            .font(.system(size: 15, weight: isCurrent ? .bold : .semibold))
                                            .foregroundStyle(isCurrent ? Theme.accent : Theme.text)
                                            .lineLimit(2)
                                        PlaylistCount(list: list, document: document)
                                    }
                                    Spacer(minLength: 4)
                                    if isCurrent {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(Theme.accent)
                                    }
                                }
                                .padding(.vertical, 2)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .id(list.id)
                            .listRowBackground(isCurrent ? Color(hex: 0x2A2440) : Theme.panel)
                        }
                    }
                }
                .listStyle(.plain)
                .scrollContentBackground(.hidden)
                .background(Theme.background)
                .onAppear {
                    proxy.scrollTo(currentId, anchor: .center)
                }
            }
            .searchable(text: $query, prompt: "同じ階層のプレイリストを検索")
            .navigationTitle("同じ階層のプレイリスト")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .preferredColorScheme(.dark)
        .tint(Theme.accent)
    }
}

/// 現在地（親の経路）と、ほかのリストにもある曲の読み込み・一覧。画面本体の式を大きくしないため分けている。
private struct PlaylistLocations: ViewModifier {
    @EnvironmentObject private var observer: ServicesObserver
    let document: LibraryDocument?
    let services: Services
    let player: PlaybackEngine?
    let playlistId: String
    @Binding var parentPath: String
    @Binding var places: [String: [SongPlace]]
    @Binding var request: SongPlacesRequest?
    let open: (SongPlace) -> Void
    /// 画面を閉じきってから移動する（閉じている最中に切り替えると、無視されることがある）。
    @State private var picked: SongPlace?

    private struct Key: Equatable {
        let playlistId: String
        let document: LibraryDocument?
    }

    func body(content: Content) -> some View {
        let _ = observer
        content
            .task(id: Key(playlistId: playlistId, document: document)) {
                guard let player else { return }
                let names = await player.parentNames(playlistId: playlistId)
                let found = await player.songPlaces(playlistId: playlistId)
                if Task.isCancelled { return }
                parentPath = names.joined(separator: " ＞ ")
                places = found
            }
            .sheet(item: $request, onDismiss: {
                guard let place = picked else { return }
                picked = nil
                open(place)
            }) { current in
                NavigationStack {
                    List(current.places, id: \.playlistId) { place in
                        let list = document?.playlist(place.playlistId)
                        let covers = list.map { coverCollageInfo(of: $0, document: document, services: services) } ?? []
                        Button {
                            picked = place
                            request = nil
                        } label: {
                            HStack(spacing: 12) {
                                CollageCover(covers: covers, aspectRatio: 1, placeholderSize: 16)
                                    .frame(width: 40, height: 40)
                                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).stroke(Theme.coverLine, lineWidth: 1))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(shortPlacePath(place.path)).font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.text)
                                    if place.playlistId == current.listId { Text("このリスト").font(.system(size: 11)).foregroundStyle(Theme.mint) }
                                }
                                Spacer(minLength: 0)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Theme.panel)
                    }
                    .scrollContentBackground(.hidden)
                    .background(Theme.background)
                    .navigationTitle("この曲があるリスト")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar { ToolbarItem(placement: .cancellationAction) { Button("閉じる") { request = nil } } }
                }
                .presentationDetents([.medium, .large])
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
            }
    }
}
