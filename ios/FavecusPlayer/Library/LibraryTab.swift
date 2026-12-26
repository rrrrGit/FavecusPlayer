import SwiftUI
import UniformTypeIdentifiers

/// ライブラリのタブ：ホームのカード・自動リスト・全体の検索。
struct LibraryTab: View {
    @EnvironmentObject private var observer: ServicesObserver // 保存の状態・サムネイルが変わったら描き直す
    @ObservedObject var store: LibraryStore
    let library: LibraryActions
    @Binding var path: NavigationPath
    @Binding var showPlayer: Bool
    @Binding var reveal: RevealTarget?
    @State private var editing = false
    @State private var dragging: String?
    @State private var newAnchor = PopupAnchor()
    @State private var query = ""
    @State private var hits: [LibrarySearchHit] = []
    @State private var hitTotal = 0
    @State private var hitPage = 0
    @State private var hitPages = 1
    @State private var searchGeneration = 0
    @State private var searchedQuery = ""
    @State private var loadMoreTask: Task<Void, Never>?

    private struct SongResult: Identifiable {
        let id: String
        let entry: EntryItem
        let list: PlaylistItem
        let path: String
    }

    private var services: Services { library.services }
    private var document: LibraryDocument? { store.document }
    private var songCount: Int {
        var seen = Set<String>()
        for list in document?.playlists ?? [] { for entry in list.entries { seen.insert(entry.id) } }
        return seen.count
    }
    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]
    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack(path: $path) {
            // 検索欄と「新規プレイリスト」は固定（入力中に、下の表示が切り替わっても、入力が途切れないように）。
            // ホームのカードは、Listの1行にまとめず、ScrollViewへ置く（Listだと、横並びのカードが1つの行として、まとめて持ち上がってしまう）
            VStack(spacing: 0) {
                SearchField(prompt: "曲名・リスト名・URLで検索", text: $query)
                    .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 8)
                    .onChange(of: trimmedQuery) { next in
                        if next.isEmpty {
                            loadMoreTask?.cancel()
                            loadMoreTask = nil
                            searchGeneration += 1
                            hits = []
                            hitTotal = 0
                            hitPage = 0
                            hitPages = 1
                            searchedQuery = ""
                        } else if next != searchedQuery {
                            hits = []
                            hitTotal = 0
                            hitPage = 0
                            hitPages = 1
                        }
                    }
                if trimmedQuery.isEmpty { homeContent } else { searchResults }
            }
            .background(Theme.background)
            .navigationTitle("マイライブラリ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { EditToggle(editing: $editing) } }
            .navigationDestination(for: String.self) { id in
                PlaylistDetail(store: store, library: actions(for: id), parentId: id, reveal: $reveal, openBelow: { ids in
                    var next = path
                    for child in ids { next.append(child) }
                    path = next
                })
                .id(id) // 移動で同じ深さの画面が別のリストになるとき、検索語や編集の状態を引き継がない
            }
            .navigationDestination(for: AutoListKind.self) { kind in AutoListDetail(kind: kind, store: store, library: library) }
        }
        .miniPlayer(services, showPlayer: $showPlayer)
        .onAppear {
            #if DEBUG
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: "FavecusDemoHomeEdit") { editing = true }
            if let text = defaults.string(forKey: "FavecusDemoSearch") { query = text }
            if DemoOnce.take("FavecusDemoPopup", "new") { DemoOnce.after { newPlaylist(newAnchor) } }
            #endif
        }
    }

    /// リストの画面では、同じリストの曲を示すときに、画面を開き直さない（移動などでリストの経路が変わったときは更新する）。
    private func actions(for id: String) -> LibraryActions {
        var actions = library
        actions.reveal = { chain, entryId in
            guard let last = chain.last else { return }
            if last != id || entryId == nil { path = NavigationPath(chain) }
            reveal = RevealTarget(chain: chain, listId: last, entryId: entryId)
        }
        return actions
    }

    private func newPlaylist(_ anchor: PopupAnchor) {
        Popup.show(from: anchor, width: 300) { NewPlaylistForm(store: store, parentId: nil) }
    }

    // MARK: ホーム

    private var homeContent: some View {
        let _ = observer
        let roots = document?.children(of: nil) ?? []
        let rootIds = roots.map(\.id)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PopupButton(anchor: newAnchor, action: newPlaylist) {
                    Label("新規プレイリスト", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(SmallButtonStyle())
                HStack(spacing: 8) {
                    SectionLabel(text: "ホーム")
                    Text("\(songCount)曲").font(.system(size: 13)).foregroundStyle(Theme.muted)
                }
                .padding(.top, 14).padding(.bottom, 8)
                if roots.isEmpty { Note("プレイリストはまだありません。") }
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(roots) { list in
                        HomeCard(list: list, store: store, library: library, editing: editing) { path.append(list.id) }
                            .opacity(dragging == list.id ? 0.4 : 1)
                            .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 12)) // つかんだときに浮かぶ像は、このカード1枚だけ
                            .onDrag {
                                dragging = list.id
                                return NSItemProvider(object: list.id as NSString)
                            }
                            .onDrop(of: [.text], delegate: PlaylistReorderDrop(target: list.id, siblings: rootIds, dragging: $dragging) { id, target, after in
                                store.perform(["type": "playlist-reorder", "playlistId": id, "targetId": target, "after": after])
                            })
                    }
                }
                if !editing { AutoListsSection(store: store, services: services).padding(.top, 20) }
            }
            .padding(.horizontal, 16).padding(.top, 2).padding(.bottom, 40)
        }
        .scrollDismissesKeyboard(.interactively)
        .onDrop(of: [.text], delegate: ClearDrag(dragging: $dragging))
    }

    // MARK: 検索

    /// 名前が一致するプレイリスト（5つまで）。
    private var foundLists: [PlaylistItem] {
        let words = PlaylistEntryFilter.normalize(trimmedQuery).split(whereSeparator: \.isWhitespace).map(String.init)
        guard !words.isEmpty else { return [] }
        return Array((document?.playlists ?? []).lazy.filter { list in
            let name = PlaylistEntryFilter.normalize(list.name)
            return words.allSatisfy { name.contains($0) }
        }.prefix(5))
    }

    /// 見つかった曲（所属ごとに1行）。規則は共通の処理（50件ごと）。再生は、その行のリストの範囲で行う。
    private var foundSongs: [SongResult] {
        guard services.player != nil else { return fallbackResults }
        guard let document else { return [] }
        return hits.compactMap { hit in
            guard let list = document.playlist(hit.playlistId), let entry = list.entries.first(where: { $0.id == hit.entryId }) else { return nil }
            return SongResult(id: hit.playlistId + "/" + hit.entryId, entry: entry, list: list, path: shortPlacePath(hit.path))
        }
    }

    /// 曲の再生の準備がない画面確認用の、簡易な検索。
    private var fallbackResults: [SongResult] {
        var found: [SongResult] = []
        for list in document?.playlists ?? [] {
            for entry in PlaylistEntryFilter.filter(list.entries, query: trimmedQuery) {
                found.append(SongResult(id: list.id + "/" + entry.id, entry: entry, list: list, path: list.name))
                if found.count >= 100 { return found }
            }
        }
        return found
    }

    /// 検索の入力・ライブラリの変化で、先頭の50件を取り直す（入力が続く間は待つ）。
    private func runSearch(page: Int) async {
        if page == 0 {
            loadMoreTask?.cancel()
            loadMoreTask = nil
            searchGeneration += 1
        }
        let mine = searchGeneration, target = trimmedQuery
        guard !target.isEmpty, let player = services.player else { searchedQuery = target; return }
        if page == 0 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled || mine != searchGeneration || target != trimmedQuery { return }
        }
        let result = await player.search(query: target, page: page)
        guard !Task.isCancelled, mine == searchGeneration, target == trimmedQuery else { return }
        searchedQuery = target
        guard let result else { return }
        hits = page == 0 ? result.items : hits + result.items
        hitTotal = result.total; hitPage = result.page; hitPages = result.pages
    }

    private var searchResults: some View {
        let lists = foundLists, songs = foundSongs, waiting = searchedQuery != trimmedQuery
        return List {
            Group {
                if lists.isEmpty && songs.isEmpty {
                    if waiting { ProgressView().frame(maxWidth: .infinity) } else { Note("見つかりませんでした。") }
                }
                if !lists.isEmpty { SectionLabel(text: "プレイリスト") }
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
            .listRowSeparator(.hidden).listRowBackground(Theme.background)
            ForEach(lists) { list in
                ListCard(list: list, document: document, cover: firstCover(of: list, document: document, services: services)) { if let chain = document?.path(to: list.id) { library.reveal(chain, nil) } }
                    .listRowInsets(EdgeInsets(top: 3.5, leading: 16, bottom: 3.5, trailing: 16))
            }
            if !songs.isEmpty {
                HStack(spacing: 8) {
                    SectionLabel(text: "曲")
                    Text("\(services.player == nil ? songs.count : hitTotal)曲").font(.system(size: 13)).foregroundStyle(Theme.muted)
                }
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 2, trailing: 16))
                .listRowSeparator(.hidden).listRowBackground(Theme.background)
            }
            ForEach(songs) { item in
                SongRow(entry: item.entry, scope: item.list.id, listId: item.list.id, library: library, detail: item.path)
            }
            if services.player != nil, hitPage + 1 < hitPages {
                Button("さらに表示") {
                    loadMoreTask?.cancel()
                    loadMoreTask = Task { await runSearch(page: hitPage + 1) }
                }
                .buttonStyle(SmallButtonStyle(fills: true))
                .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 24, trailing: 16))
                .listRowSeparator(.hidden).listRowBackground(Theme.background)
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .task(id: SearchTrigger(query: trimmedQuery, document: document)) { await runSearch(page: 0) }
        .scrollDismissesKeyboard(.interactively)
    }
}

/// ホームのカード。編集中は、押すと操作のポップアップを出す。
private struct HomeCard: View {
    let list: PlaylistItem
    @ObservedObject var store: LibraryStore
    let library: LibraryActions
    let editing: Bool
    let open: () -> Void
    @State private var anchor = PopupAnchor()

    private func showMenu() { ListMenu.show(from: anchor, listId: list.id, library: library) }

    var body: some View {
        Button { if editing { showMenu() } else { open() } } label: {
            ZStack(alignment: .bottom) {
                PlaylistCover(image: firstCover(of: list, document: store.document, services: library.services), aspectRatio: 16 / 10, alwaysFills: true)
                LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
                HStack(alignment: .bottom, spacing: 4) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(list.name).font(.system(size: 14, weight: .semibold)).foregroundStyle(.white).lineLimit(1)
                        PlaylistCount(list: list, document: store.document).foregroundStyle(Color(hex: 0xC0C4D4))
                    }
                    Spacer(minLength: 0)
                    if !editing { Image(systemName: "chevron.right").font(.system(size: 12, weight: .bold)).foregroundStyle(.white.opacity(0.85)) }
                }
                .padding(8)
            }
            .overlay(alignment: .topLeading) { if editing { cornerIcon("line.3.horizontal") } }
            .overlay(alignment: .topTrailing) { if editing { cornerIcon("ellipsis").popupAnchor(anchor) } }
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color(hex: 0x34394B), lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityHint(editing ? "プレイリストを編集します" : "")
        .task(id: editing) { if editing, DemoOnce.take("FavecusDemoPopup", "list") { DemoOnce.after(showMenu) } }
    }

    private func cornerIcon(_ icon: String) -> some View {
        Image(systemName: icon).font(.system(size: 15, weight: .bold)).foregroundStyle(.white)
            .frame(width: 40, height: 40).background(Circle().fill(.black.opacity(0.65))).padding(6)
    }
}
