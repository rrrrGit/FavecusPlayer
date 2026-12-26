import SwiftUI
import UniformTypeIdentifiers

/// 1つのリストの画面：先頭の曲の画像に、上のリストの名前（押すと、同じ場所のリストへ切り替えられる）・名前・曲数を重ね、
/// その下に、丸いボタン（中にリストを作る・並べ替えと絞り込み・シャッフル・再生）、検索欄、中のリスト、曲を並べる。
/// 曲の追加は右下の＋、リストの編集は右上の「…」。
struct PlaylistDetail: View {
    private enum Mode { case normal, editing, selecting }

    @EnvironmentObject private var observer: ServicesObserver
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: LibraryStore
    /// reveal は、この画面から、ほかの場所を開く。
    let library: LibraryActions
    let parentId: String
    @Binding var reveal: RevealTarget?
    /// 今の画面の下へ、順のリスト（中のリスト → その中 …）を続けて開く。戻るときは、来た道を1つずつ戻る。
    let openBelow: ([String]) -> Void

    @State private var mode = Mode.normal
    @State private var selection: Set<String> = []
    /// この曲があるリスト（曲の「…」を開いたときに、項目が後から増えないよう、先に調べておく）。
    @State private var places: [String: [SongPlace]] = [:]
    @State private var revealTask: Task<Void, Never>?
    /// 先頭の画像のスクロール進捗を上部バーだけに伝え、リスト本体の毎フレーム再描画を避ける。
    @State private var scrollBox = HeroScrollBox()
    /// 並べ替え・絞り込みを選んでいるときの、曲のIDの並び。共通JS（PC版と同じ規則）で求める。
    @State private var viewTick = 0
    @State private var arrangedIds: [String]?
    @State private var searchQuery = ""
    /// リスト内検索の結果（規則は共通JS。PC版と同じ）。検索していない間と、最初の結果が届くまでは nil。
    @State private var searchResult: ListSearchResult?
    @State private var extrasRevision = 0
    @State private var addAnchor = PopupAnchor()
    @State private var menuAnchor = PopupAnchor()
    @State private var sortAnchor = PopupAnchor()
    @State private var whereAnchor = PopupAnchor()

    private struct PlacesKey: Equatable { let document: LibraryDocument? }

    private var services: Services { library.services }
    private var player: PlaybackEngine? { services.player }
    private var list: PlaylistItem? { store.document?.playlist(parentId) }
    private var entries: [EntryItem] { list?.entries ?? [] }
    private var totalSongCount: Int { store.document?.totalSongCount(parentId) ?? entries.count }
    private var viewSetting: EntryViewSetting? { _ = viewTick; return player?.listViews.view(for: parentId) }

    /// 画面に出す、このリストの曲（並べ替え・絞り込みを選んでいれば、その結果）。検索中は searchItems を使う。
    private var shown: [EntryItem] {
        guard viewSetting != nil, let ids = arrangedIds else { return entries }
        let byId = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byId[$0] }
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

    private var originalNumbers: [String: Int] {
        Dictionary(entries.enumerated().map { ($0.element.id, $0.offset + 1) }, uniquingKeysWith: { first, _ in first })
    }

    var body: some View {
        let _ = observer
        let searching = isSearching
        let foundItems = searchItems
        let songs = searching ? ListSearchItem.songs(foundItems) : shown
        let thumbnailKeys = songs.prefix(RowThumbnailLoader.maxPrefetch).compactMap { services.downloads?.entryKeys[$0.id] }
        let lists = children
        let above = playableAbove
        let query = trimmedQuery
        let searchKey = searching ? ListSearchKey(query: query, document: store.document, childIds: lists.map(\.id), views: player?.listViews.views ?? [:], revision: extrasRevision) : ListSearchKey()
        ScrollViewReader { proxy in
            List {
                Group {
                    hero.listRowInsets(EdgeInsets())
                    actionRow.listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    if mode != .editing, !entries.isEmpty || list?.childIds.isEmpty == false {
                        SearchField(prompt: "このリスト内を検索", text: $searchQuery)
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 6, trailing: 16))
                    }
                }
                .listRowSeparator(.hidden)
                .listRowBackground(Theme.background)
                if searching {
                    if foundItems.isEmpty { note(loading: searchResult?.query != query, "見つかりませんでした。") }
                    ForEach(foundItems) { item in
                        switch item {
                        case .list(let list, let chain, let depth, _):
                            ListCard(list: list, document: store.document, cover: firstCover(of: list, document: store.document, services: services)) { openBelow(Array(chain.dropFirst())) }
                                .listRowInsets(EdgeInsets(top: 3.5, leading: 16 + Self.searchIndent(depth), bottom: 3.5, trailing: 16))
                        case .song(let entry, let owner, let number, let depth, _):
                            songRow(entry, owner: owner, number: number, above: above).padding(.leading, Self.searchIndent(depth))
                        }
                    }
                } else {
                    if mode != .selecting { childRows(lists) }
                    if songs.isEmpty { emptyNote(hasLists: !lists.isEmpty) }
                    let numbers = originalNumbers
                    ForEach(songs) { entry in songRow(entry, owner: parentId, number: numbers[entry.id], above: above) }
                        .onMove(perform: viewSetting == nil && mode != .selecting ? moveEntries : nil)
                }
                Color.clear.frame(height: 90).listRowBackground(Theme.background).listRowSeparator(.hidden) // 右下の＋ボタンに隠れないための余白
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.background)
            .ignoresSafeArea(edges: .top)
            .environment(\.editMode, .constant(mode == .editing ? .active : .inactive))
            .onAppear { scrollToRevealed(proxy) }
            .onChange(of: reveal) { _ in scrollToRevealed(proxy) }
            .task(id: thumbnailKeys) { services.artwork.rows.prefetch(thumbnailKeys) }
            .task(id: ArrangeKey(view: viewSetting, entries: arrangementEntries, revision: extrasRevision)) {
                guard let view = viewSetting, let player else { arrangedIds = nil; return }
                let result = await player.arrangedIds(forEntries: arrangementEntries, view: view)
                if !Task.isCancelled { arrangedIds = result }
            }
            .task(id: searchKey) { await runListSearch(query: searchKey.query, childIds: searchKey.childIds) }
            .task(id: PlacesKey(document: store.document)) {
                guard let found = await player?.songPlaces(playlistId: parentId), !Task.isCancelled else { return }
                places = found
            }
            .onReceive(services.extrasChanges) { extrasRevision = $0 }
            .safeAreaInset(edge: .bottom, spacing: 0) { if mode == .selecting { selectionBar(songs) } }
            .toolbar(.hidden, for: .navigationBar)
            .background(SwipeBackEnabler()) // ナビゲーションバーを隠しても、画面の端からのスワイプで戻れるようにする
            .onPreferenceChange(HeroTopKey.self) { scrollBox.tracker.update(heroTop: $0) }
            .overlay(alignment: .top) { pinnedBar } // スクロールしても、常に表示する
            .overlay(alignment: .bottomTrailing) { if mode == .normal { AddSongButton(anchor: addAnchor, action: showAdd) } }
            .onAppear(perform: showDemo)
        }
    }

    // MARK: 上の部分

    private var pinnedBar: some View {
        PinnedPlaylistBar(tracker: scrollBox.tracker, title: list?.name ?? "", topInset: Self.topInset, back: { dismiss() }, play: pinnedPlay) {
            if mode == .normal {
                PopupButton(anchor: menuAnchor, action: showMenu) { BarIcon("ellipsis") }.accessibilityLabel("プレイリストのメニュー")
            } else {
                Button { setMode(.normal) } label: { BarIcon("checkmark") }.accessibilityLabel(mode == .editing ? "並べ替えを終わる" : "選択を終わる")
            }
        }
    }

    private var pinnedPlay: (@MainActor () -> Void)? {
        guard mode == .normal, player != nil else { return nil }
        return { play(shuffled: false) }
    }

    /// 画面上端の安全領域（ステータスバーの高さ）。画像を、画面の上端まで広げるために使う。
    private static var topInset: CGFloat {
        UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.keyWindow }.first?.safeAreaInsets.top ?? 0
    }

    private var hero: some View {
        let cover = list.flatMap { firstCover(of: $0, document: store.document, services: services, thumbnail: false) }
        return Theme.panel
            .frame(maxWidth: .infinity)
            .frame(height: 172 + Self.topInset)
            .overlay {
                if let cover {
                    FilledCoverImage(image: cover)
                } else {
                    Image(systemName: "music.note.list").font(.system(size: 48)).foregroundStyle(Color(hex: 0x50586F))
                }
            }
            .clipped()
            .overlay(LinearGradient(stops: [.init(color: .black.opacity(0.3), location: 0), .init(color: .black.opacity(0.15), location: 0.35), .init(color: Theme.background.opacity(0.85), location: 0.78), .init(color: Theme.background, location: 1)], startPoint: .top, endPoint: .bottom))
            .overlay(alignment: .bottom) { heroText }
            .background(GeometryReader { Color.clear.preference(key: HeroTopKey.self, value: $0.frame(in: .global).minY) })
    }

    private var heroText: some View {
        VStack(spacing: 0) {
            PopupButton(anchor: whereAnchor, action: showPlaces) {
                HStack(spacing: 5) {
                    Text(aboveList?.name ?? "ホーム").lineLimit(1)
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                }
                .font(.system(size: 13)).foregroundStyle(Theme.mint)
                .padding(.horizontal, 12).frame(minHeight: 36).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("上のリストの再生と、同じ場所のプレイリストへの切り替え")
            Text(list?.name ?? "").font(.system(size: 21, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1).minimumScaleFactor(0.7)
            if let list {
                Group {
                    if viewSetting?.filtering == true { Text("\(totalSongCount)曲から絞り込み中").font(.system(size: 13)).monospacedDigit() } else { PlaylistCount(list: list, document: store.document) }
                }
                .foregroundStyle(Theme.muted).padding(.top, 4)
            }
        }
        .padding(.horizontal, 24).padding(.bottom, 6)
    }

    private var actionRow: some View {
        HStack(spacing: 10) {
            PopupButton { anchor in
                Popup.show(from: anchor, width: 300) { NewPlaylistForm(store: store, parentId: parentId) }
            } label: { CircleIcon(icon: "folder.badge.plus") }
                .accessibilityLabel("中にプレイリストを作る")
            PopupButton(anchor: sortAnchor, action: showSort) { CircleIcon(icon: "line.3.horizontal.decrease", kind: viewSetting == nil ? .plain : .on) }
                .accessibilityLabel(viewSetting == nil ? "並べ替えと絞り込み" : "並べ替えと絞り込み（使用中）")
            Spacer(minLength: 0)
            Button { play(shuffled: true) } label: { CircleIcon(icon: "shuffle", kind: .shuffle) }.accessibilityLabel("シャッフル再生")
            Button { play(shuffled: false) } label: { CircleIcon(icon: "play.fill", kind: .play) }.accessibilityLabel("再生")
        }
        .buttonStyle(.plain)
        .disabled(player == nil || mode != .normal)
        .opacity(mode == .normal ? 1 : 0.4)
    }

    private var aboveList: PlaylistItem? {
        guard let document = store.document, let chain = document.path(to: parentId), chain.count >= 2 else { return nil }
        return document.playlist(chain[chain.count - 2])
    }

    /// 上のリスト（このリスト以外の曲があるときだけ）。全体を続けて再生できる。
    private var playableAbove: PlaylistItem? {
        guard let above = aboveList, let document = store.document, document.totalSongCount(above.id) > totalSongCount else { return nil }
        return above
    }

    private func playAbove(_ id: String, entryId: String? = nil, shuffled: Bool = false) {
        startPlaying { await $0.playInParent(id, from: parentId, entryId: entryId, shuffled: shuffled) }
    }

    // MARK: ポップアップ

    private func showAdd(_ anchor: PopupAnchor) {
        Popup.show(from: anchor, width: 330) { AddSongForm(library: library, listId: parentId) }
    }

    private func showSort(_ anchor: PopupAnchor) {
        guard let player else { return }
        let hasFiles = store.document?.branch(parentId).contains { $0.entries.contains { $0.type != "bilibili" } } == true
        Popup.show(from: anchor, width: 322, maxHeight: 620) {
            SortMenu(views: player.listViews, listId: parentId, hasChildren: list?.childIds.isEmpty == false, hasFiles: hasFiles, changed: viewChanged)
        }
    }

    private func viewChanged() {
        arrangedIds = nil
        viewTick += 1
        Task { await player?.onListViewChanged(playlistId: parentId) }
    }

    private func clearView() {
        guard viewSetting != nil else { return }
        player?.listViews.set(EntryViewSetting(), for: parentId)
        viewChanged()
    }

    private func showPlaces(_ anchor: PopupAnchor) {
        guard let document = store.document else { return }
        let above = playableAbove.map { above in (name: above.name, run: { (shuffled: Bool) in playAbove(above.id, shuffled: shuffled) }) }
        Popup.show(from: anchor, width: 270, maxHeight: 440) {
            WhereMenu(document: document, listId: parentId, playParent: above) { chain in library.reveal(chain, nil) }
        }
    }

    private func showMenu(_ anchor: PopupAnchor) {
        ListMenu.show(from: anchor, listId: parentId, library: library, select: { setMode(.selecting) }, reorder: {
            clearView() // 手で並べた順を直すため、並べ替えと絞り込みは元に戻す
            searchQuery = ""
            setMode(.editing)
        }, moved: {
            if let chain = store.document?.path(to: parentId) { library.reveal(chain, nil) }
        }, deleted: {
            if store.document?.playlist(parentId) == nil { dismiss() }
        })
    }

    private func setMode(_ next: Mode) {
        withAnimation { mode = next; selection = [] }
    }

    private func showDemo() {
        #if DEBUG
        let defaults = UserDefaults.standard
        if let query = defaults.string(forKey: "FavecusDemoListSearch") { searchQuery = query }
        if defaults.bool(forKey: "FavecusDemoEdit") { mode = .editing }
        if defaults.bool(forKey: "FavecusDemoSelect") { mode = .selecting; selection = Set(entries.prefix(2).map(\.id)) }
        if DemoOnce.take("FavecusDemoSheet", "save") { DemoOnce.after { library.open(LibrarySheet(.save(listId: parentId))) } }
        if DemoOnce.take("FavecusDemoSheet", "pick") { DemoOnce.after { library.open(LibrarySheet(.pick(listId: parentId))) } }
        if DemoOnce.take("FavecusDemoSheet", "move") { DemoOnce.after { library.open(LibrarySheet(.move(listId: parentId))) } }
        if DemoOnce.take("FavecusDemoSheet", "transfer") { DemoOnce.after { library.open(LibrarySheet(.transfer(listId: parentId, entryIds: entries.prefix(1).map(\.id)))) } }
        if DemoOnce.take("FavecusDemoPopup", "add") { DemoOnce.after { showAdd(addAnchor) } }
        if DemoOnce.take("FavecusDemoPopup", "sort") { DemoOnce.after { showSort(sortAnchor) } }
        if DemoOnce.take("FavecusDemoPopup", "where") { DemoOnce.after { showPlaces(whereAnchor) } }
        if DemoOnce.take("FavecusDemoPopup", "menu") { DemoOnce.after { showMenu(menuAnchor) } }
        #endif
    }

    // MARK: 一覧

    @ViewBuilder
    private func note(loading: Bool, _ text: String) -> some View {
        Group { if loading { ProgressView().frame(maxWidth: .infinity) } else { Note(text) } }
            .listRowBackground(Theme.background).listRowSeparator(.hidden)
    }

    @ViewBuilder
    private func emptyNote(hasLists: Bool) -> some View {
        if viewSetting?.filtering == true, arrangedIds != nil {
            if !hasLists {
                VStack(alignment: .leading, spacing: 8) {
                    Note("見つかりませんでした。")
                    Button("絞り込みをやめる", action: clearView).buttonStyle(SmallButtonStyle())
                }
                .listRowBackground(Theme.background).listRowSeparator(.hidden)
            }
        } else if entries.isEmpty, !hasLists {
            Note("曲はまだありません。").listRowBackground(Theme.background).listRowSeparator(.hidden)
        }
    }

    /// 中のプレイリスト。並べ替え中は「…」で編集でき、つまみで並べ替えられる。
    private func childRows(_ lists: [PlaylistItem]) -> some View {
        ForEach(lists) { list in
            ListCard(list: list, document: store.document, cover: firstCover(of: list, document: store.document, services: services), menu: rowMenu(list.id)) { openBelow([list.id]) }
                .listRowInsets(EdgeInsets(top: 3.5, leading: 16, bottom: 3.5, trailing: 16))
        }
        .onMove(perform: viewSetting == nil ? moveLists : nil)
    }

    private func rowMenu(_ id: String) -> (@MainActor (PopupAnchor) -> Void)? {
        guard mode == .editing else { return nil }
        return { anchor in ListMenu.show(from: anchor, listId: id, library: library) }
    }

    private func moveLists(_ source: IndexSet, _ destination: Int) {
        guard let move = MoveMapper.map(ids: children.map(\.id), from: source, to: destination) else { return }
        store.perform(["type": "playlist-reorder", "playlistId": move.id, "targetId": move.targetId, "after": move.after, "parentId": parentId])
    }

    private func moveEntries(_ source: IndexSet, _ destination: Int) {
        guard let move = MoveMapper.map(ids: entries.map(\.id), from: source, to: destination) else { return }
        store.perform(["type": "reorder", "playlistId": parentId, "entryId": move.id, "targetId": move.targetId, "after": move.after])
    }

    /// 曲の1行。owner：その曲を持つリスト（検索で見つけた、中のリストの曲は、そのリスト）。再生は、開いているリスト全体の中で行う（PC版と同じ）。
    private func songRow(_ entry: EntryItem, owner: String, number: Int?, above: PlaylistItem?) -> some View {
        let selecting = mode == .selecting, on = selection.contains(entry.id)
        let playInAbove = above.map { above in (name: above.name, run: { playAbove(above.id, entryId: entry.id) }) }
        // 行をHStackなどで包まない（行の背景と余白の指定が、一覧まで届かなくなる）
        return SongRow(entry: entry, scope: parentId, listId: owner, library: library, number: selecting ? nil : number, mark: selecting ? on : nil, inList: owner == parentId, places: places[entry.id] ?? [], playInParent: playInAbove)
            .allowsHitTesting(!selecting) // 選んでいる間は、行を押すと、選ぶ・外すだけ（再生しない）
            .overlay {
                if selecting {
                    Button { if on { selection.remove(entry.id) } else { selection.insert(entry.id) } } label: { Color.clear.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityLabel(entry.title)
                        .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
    }

    // MARK: 選んだ曲の操作

    /// 検索・絞り込みで隠れている曲は、選んであっても対象にしない。
    private func selectionBar(_ songs: [EntryItem]) -> some View {
        let picked = songs.filter { selection.contains($0.id) }, ids = picked.map(\.id)
        let all = !songs.isEmpty && picked.count == songs.count
        let keys = picked.compactMap { services.downloads?.entryKeys[$0.id] }
        let favorite = !keys.isEmpty && keys.allSatisfy { player?.isFavorite(key: $0) == true }
        let canSave = picked.filter { $0.type == "bilibili" }
        return VStack(spacing: 4) {
            HStack {
                Text("\(picked.count)曲を選択中").font(.system(size: 14, weight: .semibold)).monospacedDigit().foregroundStyle(Theme.accent)
                Spacer()
                Button(all ? "すべて外す" : "すべて選ぶ") { selection = all ? [] : Set(songs.map(\.id)) }
                    .font(.system(size: 14)).foregroundStyle(Theme.text).frame(minHeight: 36)
            }
            .padding(.horizontal, 6)
            HStack(spacing: 4) {
                Button {
                    Task {
                        guard let player else { return }
                        let changed = await player.setFavorites(entries: picked, !favorite)
                        if changed > 0 { Toast.show(favorite ? "お気に入りから外しました。" : "お気に入りに追加しました。") }
                    }
                } label: { barLabel(favorite ? "heart.fill" : "heart", favorite ? "外す" : "お気に入り") }
                if let downloads = services.downloads {
                    PopupButton { anchor in
                        Popup.show(from: anchor, width: 200) {
                            VStack(alignment: .leading, spacing: 0) {
                                PopupItem("音声だけ", icon: "music.note") { downloads.saveAll(entries: canSave, kind: "audio") }
                                PopupItem("動画", icon: "film", detail: "\(DownloadService.preferredHeight)p") { downloads.saveAll(entries: canSave, kind: "video", audioForStillVideo: DownloadService.defaultAudioForStillVideo) }
                            }
                        }
                    } label: { barLabel("arrow.down.circle", "保存") }
                        .disabled(canSave.isEmpty)
                }
                Button { library.open(LibrarySheet(.transfer(listId: parentId, entryIds: ids), done: { setMode(.normal) })) } label: { barLabel("arrow.turn.up.right", "別のリストへ") }
                Button(role: .destructive) {
                    store.perform(["type": "remove-many", "playlistId": parentId, "entryIds": ids]) // 「元に戻す」が出る
                    selection.subtract(ids)
                    if selection.isEmpty { setMode(.normal) }
                } label: { barLabel("minus.circle", "リストから外す").foregroundStyle(Theme.danger) }
            }
            .buttonStyle(BarButtonStyle())
            .disabled(picked.isEmpty)
        }
        .padding(.horizontal, 12).padding(.top, 8).padding(.bottom, 6)
        .background(Color(hex: 0x1A1D28).ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Color(hex: 0x353A4D).frame(height: 1) }
    }

    private func barLabel(_ icon: String, _ text: String) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon).font(.system(size: 18)).frame(height: 20)
            Text(text).font(.system(size: 12)).lineLimit(1).minimumScaleFactor(0.8)
        }
    }

    // MARK: 再生

    private func startPlaying(_ action: @escaping @MainActor (PlaybackEngine) async -> Void) {
        guard let player else { return }
        let before = player.playSession
        Task {
            await action(player)
            if player.playSession != before, player.current != nil { OpenPlayer.request() }
        }
    }

    private func play(shuffled: Bool) {
        guard isSearching else {
            startPlaying { await $0.play(entryId: nil, scope: parentId, fromStart: !shuffled, setShuffle: shuffled ? nil : false) }
            return
        }
        let songs = ListSearchItem.songs(searchItems)
        guard !songs.isEmpty else { return }
        startPlaying { player in
            let first = shuffled ? nil : songs.first { player.canPlay($0) }?.id
            await player.play(entryId: first, scope: parentId, entryIds: songs.map(\.id), fromStart: !shuffled && first == nil, setShuffle: shuffled ? nil : false)
        }
    }

    // MARK: リスト内検索

    private var trimmedQuery: String { searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) }
    /// 並べ替えの間は、検索欄を隠し、保存した順のまま全部出す。
    private var isSearching: Bool { !trimmedQuery.isEmpty && mode != .editing }

    /// 一致した、中のリスト・曲と、そこまでの階層。曲を選んでいる間は、まとめて操作できる、このリスト自身の曲だけにする。
    private var searchItems: [ListSearchItem] {
        guard isSearching, let searchResult else { return [] }
        let items = ListSearchItem.resolve(searchResult.rows, in: store.document)
        guard mode == .selecting else { return items }
        return items.filter { item in
            if case .song(_, let owner, _, _, _) = item { return owner == parentId }
            return false
        }
    }

    /// 階層の深さぶんの字下げ（深い階層でも、曲名の幅が残るように止める）。
    private static func searchIndent(_ depth: Int) -> CGFloat { CGFloat(min(depth, 4)) * 12 }

    private func runListSearch(query: String, childIds: [String]) async {
        guard !query.isEmpty else { searchResult = nil; return }
        if searchResult?.query != query {
            try? await Task.sleep(nanoseconds: 150_000_000) // 入力が続く間は待つ
            if Task.isCancelled { return }
        }
        let rows = await player?.listSearch(playlistId: parentId, query: query, childIds: childIds)
        if Task.isCancelled { return }
        searchResult = ListSearchResult(query: query, rows: rows ?? ownMatches(query))
    }

    /// 共通の処理が使えないとき（画面確認用など）の、このリスト自身の曲だけの検索。
    private func ownMatches(_ query: String) -> [ListSearchRow] {
        let numbers = originalNumbers
        return PlaylistEntryFilter.filter(shown, query: query).map { ListSearchRow(key: $0.id, depth: 0, entry: $0.id, owner: parentId, number: numbers[$0.id]) }
    }

    /// 曲の位置を指定されたとき、このリストの曲まで動かす。ほかのリストの指定は、何もしない。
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
}

/// 選んだ曲の操作の、横並びのボタン。
private struct BarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Theme.text)
            .frame(maxWidth: .infinity, minHeight: 58)
            .background(RoundedRectangle(cornerRadius: 12).fill(configuration.isPressed ? Theme.popupPressed : .clear))
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
    }
}
