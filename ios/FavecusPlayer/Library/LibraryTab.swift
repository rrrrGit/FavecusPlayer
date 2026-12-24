import SwiftUI
import UniformTypeIdentifiers

// ライブラリのタブ（ホームのカード・検索・自動リスト）。LibraryViews.swift から分けたもの（動作は同じ）。

struct LibraryTab: View {
    @EnvironmentObject private var observer: ServicesObserver // 保存の状態・サムネイルが変わったら描き直す
    @ObservedObject var store: LibraryStore
    let services: Services
    @Binding var path: NavigationPath
    @Binding var showPlayer: Bool
    @Binding var reveal: RevealTarget?
    @State private var editing = false
    @State private var creating = false
    @State private var newName = ""
    @State private var renaming: PlaylistItem?
    @State private var renameText = ""
    @State private var pendingDelete: PlaylistItem?
    @State private var dragging: String?
    @State private var query = ""
    @State private var hits: [LibrarySearchHit] = []
    @State private var hitTotal = 0
    @State private var hitPage = 0
    @State private var hitPages = 1
    @State private var searchGeneration = 0
    @State private var isSearching = false
    @State private var loadMoreTask: Task<Void, Never>?

    private var document: LibraryDocument? { store.document }
    private var roots: [PlaylistItem] { document?.children(of: nil) ?? [] }
    private var songCount: Int {
        var seen = Set<String>()
        for list in document?.playlists ?? [] { for entry in list.entries { seen.insert(entry.id) } }
        return seen.count
    }
    private let columns = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

    private var trimmedQuery: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 検索の結果（所属ごとに1行）。規則は共通の処理（50件ごと）。再生は、その行のリストの範囲で行う。
    private var results: [(entry: EntryItem, list: PlaylistItem, key: String, path: String)] {
        guard !trimmedQuery.isEmpty else { return [] }
        guard services.player != nil else { return fallbackResults }
        guard let document else { return [] }
        return hits.compactMap { hit in
            guard let list = document.playlist(hit.playlistId), let entry = list.entries.first(where: { $0.id == hit.entryId }) else { return nil }
            return (entry, list, hit.playlistId + "/" + hit.entryId, shortPlacePath(hit.path))
        }
    }

    /// 検索の入力・ライブラリの変化で、先頭の50件を取り直す（入力が続く間は待つ）。
    private func runSearch(page: Int) async {
        if page == 0 {
            loadMoreTask?.cancel()
            loadMoreTask = nil
            searchGeneration += 1
        }
        let mine = searchGeneration
        let targetQuery = trimmedQuery
        guard !targetQuery.isEmpty, let player = services.player else {
            hits = []; hitTotal = 0; hitPage = 0; hitPages = 1; isSearching = false
            return
        }
        if page == 0 {
            isSearching = true
            try? await Task.sleep(nanoseconds: 200_000_000)
            if Task.isCancelled || mine != searchGeneration || targetQuery != trimmedQuery { return }
        }
        guard let result = await player.search(query: targetQuery, page: page), !Task.isCancelled, mine == searchGeneration, targetQuery == trimmedQuery else {
            if mine == searchGeneration { isSearching = false }
            return
        }
        hits = page == 0 ? result.items : hits + result.items
        hitTotal = result.total; hitPage = result.page; hitPages = result.pages
        isSearching = false
    }

    /// 曲の再生の準備がない画面確認用の、簡易な検索。
    private var fallbackResults: [(entry: EntryItem, list: PlaylistItem, key: String, path: String)] {
        var found: [(EntryItem, PlaylistItem, String, String)] = []
        for list in document?.playlists ?? [] {
            let listMatches = list.name.localizedStandardContains(trimmedQuery)
            for entry in list.entries where listMatches || entry.title.localizedStandardContains(trimmedQuery) || (entry.videoId ?? "").localizedCaseInsensitiveContains(trimmedQuery) || (entry.url ?? "").localizedCaseInsensitiveContains(trimmedQuery) {
                found.append((entry, list, list.id + "/" + entry.id, list.name))
                if found.count >= 100 { return found }
            }
        }
        return found
    }

    /// HOME：プレイリストのカード（2列・16:10横長）。1枚ずつ長押しでつかめる。
    private var homeContent: some View {
        let rootLists = roots
        let rootIds = rootLists.map(\.id)
        return ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 8) {
                    SectionLabel(text: "ホーム")
                    Text("\(songCount)曲").font(.system(size: 12)).foregroundStyle(Theme.mint)
                }
                .padding(.horizontal, 16).padding(.top, 4)
                if editing {
                    EditNotice(text: "編集中です。各カードの ✎ で名前を変更、ごみ箱で削除します。並べ替えは、編集中でなくても、カードを長押ししてつかみ、動かしたい場所のカードの上で離します。終わったら、右上のチェックを押します。")
                        .padding(.horizontal, 16).padding(.vertical, 4)
                }
                if rootLists.isEmpty {
                    Text("プレイリストはありません。上の「新規プレイリスト」から作れます。").font(.system(size: 13)).foregroundStyle(Theme.muted)
                        .padding(.horizontal, 16).padding(.vertical, 8)
                }
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(rootLists) { list in
                        card(list, siblingIds: rootIds)
                    }
                }
                .padding(.horizontal, 16).padding(.top, 8)
                // 自分のプレイリストの下：自動リスト（保存せず、その都度作る。曲の選び方は共通JS）
                AutoListsSection(store: store, services: services)
                    .padding(.horizontal, 16).padding(.top, 20).padding(.bottom, 90)
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
        .onDrop(of: [.text], delegate: ClearDrag(dragging: $dragging))
    }

    private var searchResults: some View {
        let currentResults = results
        return List {
            HStack(spacing: 8) {
                SectionLabel(text: "検索結果")
                Text("\(services.player == nil ? currentResults.count : hitTotal)件").font(.system(size: 12)).foregroundStyle(Theme.mint)
            }
            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 0, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Theme.background)
            if isSearching && currentResults.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("検索しています…").font(.system(size: 13)).foregroundStyle(Theme.muted)
                }
                .listRowBackground(Theme.background)
            } else if currentResults.isEmpty {
                Text("見つかりませんでした").font(.system(size: 13)).foregroundStyle(Theme.muted).listRowBackground(Theme.background)
            }
            ForEach(currentResults, id: \.key) { item in
                SongRow(
                    entry: item.entry,
                    scope: item.list.id,
                    services: services,
                    context: item.path,
                    extra: {
                        guard let chain = document?.path(to: item.list.id) else { return [] }
                        return [RowAction(icon: "folder", title: "所属リストを開く") {
                            path = NavigationPath(chain)
                            reveal = RevealTarget(chain: chain, listId: item.list.id, entryId: item.entry.id)
                        }]
                    },
                    onOpenContext: {
                        guard let chain = document?.path(to: item.list.id) else { return }
                        path = NavigationPath(chain)
                        reveal = RevealTarget(chain: chain, listId: item.list.id, entryId: item.entry.id)
                    }
                )
            }
            if services.player != nil, hitPage + 1 < hitPages {
                Button("さらに表示") {
                    loadMoreTask?.cancel()
                    loadMoreTask = Task { await runSearch(page: hitPage + 1) }
                }
                .listRowBackground(Theme.background)
            }
            Color.clear.frame(height: 80).listRowBackground(Theme.background).listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .task(id: SearchTrigger(query: trimmedQuery, document: document)) { await runSearch(page: 0) }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.background)
    }

    var body: some View {
        NavigationStack(path: $path) {
            // 検索欄と「新規プレイリスト」は固定（入力中に、下の表示が切り替わっても、入力が途切れないように）。
            // HOMEのカードは、Listの1行にまとめず、ScrollViewへ置く（Listだと、横並びの3枚が1つの行として、まとめて持ち上がってしまう）。検索結果は、行ごとの操作があるためListのまま。
            VStack(spacing: 0) {
                SearchField(text: $query)
                    .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 4)
                Button { newName = ""; creating = true } label: {
                    Label("新規プレイリスト", systemImage: "plus").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryButtonStyle())
                .padding(.horizontal, 16).padding(.top, 4).padding(.bottom, 8)
                if trimmedQuery.isEmpty { homeContent } else { searchResults }
            }
            .background(Theme.background)
            .navigationTitle("マイライブラリ")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .navigationBarTrailing) { EditToggle(editing: $editing) } }
            .navigationDestination(for: String.self) { id in
                PlaylistDetail(store: store, services: services, parentId: id, reveal: $reveal, openBelow: { ids in
                    var next = path
                    for child in ids { next.append(child) }
                    path = next
                }) { target in
                    if target.listId != id { path = NavigationPath(target.chain) }
                    reveal = target
                }
                .id(id) // 移動で同じ深さの画面が別のリストになるとき、検索語や編集の状態を引き継がない
            }
            .navigationDestination(for: AutoListKind.self) { kind in
                AutoListDetail(kind: kind, store: store, services: services) { chain, entryId in
                    guard let last = chain.last else { return }
                    path = NavigationPath(chain)
                    reveal = RevealTarget(chain: chain, listId: last, entryId: entryId)
                }
            }
            .alert("新しいプレイリスト", isPresented: $creating) {
                TextField("名前", text: $newName)
                Button("作成") { store.perform(["type": "create", "name": newName, "select": false]) }
                Button("キャンセル", role: .cancel) {}
            }
            .alert("名前を変更", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }), presenting: renaming) { item in
                TextField("名前", text: $renameText)
                Button("変更") { store.perform(["type": "rename", "playlistId": item.id, "name": renameText]) }
                Button("キャンセル", role: .cancel) {}
            }
            .confirmationDialog("プレイリストを削除", isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }), titleVisibility: .visible, presenting: pendingDelete) { item in
            Button("このリストだけ削除", role: .destructive) { store.perform(["type": "delete", "playlistId": item.id]) }
            if !item.childIds.isEmpty {
                Button("子孫もまとめて削除", role: .destructive) { store.perform(["type": "delete", "playlistId": item.id, "includeChildren": true]) }
            }
                Button("キャンセル", role: .cancel) {}
            } message: { item in
            Text("このリストだけ削除すると子は1つ上へ移ります。まとめて削除しても、ほかの親に属する子は残ります。")
            }
        }
        .miniPlayer(services, showPlayer: $showPlayer)
        .onAppear {
            #if DEBUG
            let defaults = UserDefaults.standard
            if defaults.bool(forKey: "FavecusDemoHomeEdit") { editing = true }
            if let text = defaults.string(forKey: "FavecusDemoSearch") { query = text }
            #endif
        }
    }

    @ViewBuilder
    private func card(_ list: PlaylistItem, siblingIds: [String]) -> some View {
        let cover = firstCoverInfo(of: list, document: document, services: services)
        let face = ZStack(alignment: .bottom) {
            SquareCover(image: cover?.image, focus: cover?.focus, aspectRatio: 16 / 10)
            LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
                .allowsHitTesting(false)
            HStack(alignment: .bottom, spacing: 4) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(list.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(.white).lineLimit(2).multilineTextAlignment(.leading)
                        PlaylistCount(list: list, document: document)
                    }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.white.opacity(0.85))
            }
            .padding(8)
            .allowsHitTesting(false)
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.coverLine, lineWidth: 1))
        .contentShape(RoundedRectangle(cornerRadius: 10))
        Group {
            if editing {
                face.overlay(alignment: .top) { editControls(list) }
            } else {
                Button { path.append(list.id) } label: { face }
                    .buttonStyle(.plain)
                    .contentShape(RoundedRectangle(cornerRadius: 10))
            }
        }
        .opacity(dragging == list.id ? 0.4 : 1)
        .contentShape(RoundedRectangle(cornerRadius: 10))
        .contentShape(.dragPreview, RoundedRectangle(cornerRadius: 10)) // つかんだときに浮かぶ像は、このカード1枚だけ
        .onDrag {
            dragging = list.id
            return NSItemProvider(object: list.id as NSString)
        }
        .onDrop(of: [.text], delegate: PlaylistReorderDrop(target: list.id, siblings: siblingIds, dragging: $dragging) { id, target, after in
            store.perform(["type": "playlist-reorder", "playlistId": id, "targetId": target, "after": after])
        })
    }

    private func editControls(_ list: PlaylistItem) -> some View {
        HStack(spacing: 4) {
            round("pencil", label: "名前を変更") { renaming = list; renameText = list.name }
            if list.locked != true && store.document?.inheritedLocks.contains(list.id) != true { round("trash", label: "削除") { pendingDelete = list } }
            Spacer(minLength: 0)
        }
        .padding(6)
    }

    private func round(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 12, weight: .bold)).foregroundStyle(.white)
                .frame(width: 32, height: 32).background(Circle().fill(Color.black.opacity(0.65)))
                .frame(width: 44, height: 44).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

struct PlaylistCount: View {
    let list: PlaylistItem
    let document: LibraryDocument?
    var body: some View {
        let total = document?.totalSongCount(list.id) ?? list.entries.count
        HStack(spacing: 5) {
            if list.locked == true || document?.inheritedLocks.contains(list.id) == true {
                Image(systemName: "lock.fill").foregroundStyle(Theme.accent).accessibilityLabel("削除ロック中")
            }
            Text("\(total)曲").foregroundStyle(Theme.muted)
        }.font(.system(size: 12, weight: .semibold)).monospacedDigit()
    }
}
