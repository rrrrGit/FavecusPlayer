import Combine
import SwiftUI

/// 自動リスト（v0.7.3 F3）：よく聴く曲・最近追加した曲・未再生。PC版と同じ選び方（共通JS：src/core/library/auto-lists.cjs）。
/// 保存せず、ライブラリと再生回数から、その都度作る（同期しない・編集しない）。
enum AutoListKind: String, CaseIterable, Hashable, Identifiable {
    case frequent, recent, unplayed, favorites, history
    var id: String { rawValue }
    var title: String {
        switch self {
        case .frequent: return "よく聴く曲"
        case .recent: return "最近追加した曲"
        case .unplayed: return "未再生"
        case .favorites: return "お気に入り"
        case .history: return "最近聴いた曲"
        }
    }
    func note(using settings: AutoListSettings) -> String {
        let limit = settings.limits[rawValue] ?? AutoListSettings.defaultLimits[rawValue] ?? 50
        switch self {
        case .frequent:
            let cond = settings.frequentMin > 1 ? "・\(settings.frequentMin)回以上" : ""
            return "再生回数の多い順（上位\(limit)曲\(cond)）"
        case .recent:
            let period = settings.recentDays > 0 ? "・\(settings.recentDays)日以内" : ""
            return "登録の新しい順（\(limit)曲\(period)）"
        case .unplayed:
            return "まだ聴いていない曲（上限\(limit)曲・登録の新しい順）"
        case .favorites:
            return "お気に入りにした曲（上限\(limit)曲・登録の新しい順）"
        case .history:
            return "最近再生した曲（上限\(limit)曲・新しい順）"
        }
    }
    var icon: String {
        switch self {
        case .frequent: return "chart.bar"
        case .recent: return "clock"
        case .unplayed: return "sparkles"
        case .favorites: return "heart"
        case .history: return "clock.arrow.circlepath"
        }
    }
    /// 再生範囲の名前（共通JSの再生キューでは、曲のIDの並びを直接渡し、この名前は表示用）。
    var scope: String { "auto:" + rawValue }
}

struct AutoListItem: Decodable, Equatable {
    let id: String
    let playlistId: String
    let count: Int
}

struct AutoListsResult: Decodable, Equatable {
    var frequent: [AutoListItem] = []
    var recent: [AutoListItem] = []
    var unplayed: [AutoListItem] = []
    var favorites: [AutoListItem] = []
    var history: [AutoListItem] = []

    func items(_ kind: AutoListKind) -> [AutoListItem] {
        switch kind {
        case .frequent: return frequent
        case .recent: return recent
        case .unplayed: return unplayed
        case .favorites: return favorites
        case .history: return history
        }
    }
}

@MainActor
final class AutoListsModel: ObservableObject {
    @Published private(set) var result = AutoListsResult()

    func reload(_ player: PlaybackEngine?) async {
        if let next = await player?.autoLists(), next != result { result = next }
    }
}

private struct AutoReloadKey: Equatable {
    let document: LibraryDocument?
    let revision: Int
}

/// ホームの、自分のプレイリストの下に置く3つのカード。
struct AutoListsSection: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    @StateObject private var model = AutoListsModel()
    @State private var extrasRevision = 0

    private var extrasChanges: AnyPublisher<Int, Never> {
        guard let player = services.player else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return player.$extrasRevision.eraseToAnyPublisher()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(text: "自動リスト")
            ForEach(AutoListKind.allCases) { kind in
                NavigationLink(value: kind) {
                    HStack(spacing: 12) {
                        Image(systemName: kind.icon).frame(width: 24).foregroundStyle(Theme.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(kind.title).font(.system(size: 15, weight: .medium)).foregroundStyle(Theme.text)
                            Text(kind.note(using: services.player?.autoSettings.settings ?? AutoListSettings())).font(.system(size: 12)).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        Text("\(model.result.items(kind).count)曲").font(.system(size: 12)).foregroundStyle(Theme.faint)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.faint)
                    }
                    .padding(.horizontal, 14).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.line))
                }
                .buttonStyle(.plain)
            }
        }
        .task(id: AutoReloadKey(document: store.document, revision: extrasRevision)) { await model.reload(services.player) } // 表示のたびにも走るため、onAppearでの二重の読み込みはしない
        .onReceive(extrasChanges) { extrasRevision = $0 }
    }
}

/// 自動リストの曲の一覧。曲を押すと、この一覧の順（開いた時点の並び）で再生する。
struct AutoListDetail: View {
    let kind: AutoListKind
    @ObservedObject var store: LibraryStore
    let services: Services
    var onOpenPlaylist: (([String], String) -> Void)? = nil
    @StateObject private var model = AutoListsModel()
    @State private var loaded = false
    @State private var extrasRevision = 0

    private var extrasChanges: AnyPublisher<Int, Never> {
        guard let player = services.player else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return player.$extrasRevision.eraseToAnyPublisher()
    }

    private var items: [AutoListItem] { model.result.items(kind) }
    private var entriesById: [String: EntryItem] {
        var map: [String: EntryItem] = [:]
        for list in store.document?.playlists ?? [] {
            for entry in list.entries where map[entry.id] == nil { map[entry.id] = entry }
        }
        return map
    }

    private func play(_ entryId: String?) {
        guard let player = services.player, !items.isEmpty else { return }
        let ids = items.map(\.id)
        let beforeSession = player.playSession
        Task {
            await player.play(entryId: entryId, scope: kind.scope, entryIds: ids)
            if player.playSession != beforeSession && player.current != nil {
                OpenPlayer.request(after: 0.2)
            }
        }
    }

    var body: some View {
        List {
            Text(kind.note(using: services.player?.autoSettings.settings ?? AutoListSettings())).font(.system(size: 12)).foregroundStyle(Theme.muted)
                .listRowBackground(Theme.background).listRowSeparator(.hidden)
            HStack(spacing: 10) {
                Button { playOrdered() } label: { Label("再生", systemImage: "play.fill").frame(maxWidth: .infinity) }
                    .buttonStyle(PrimaryButtonStyle())
                Button { shuffled() } label: { Label("シャッフル", systemImage: "shuffle").frame(maxWidth: .infinity) }
                    .buttonStyle(SecondaryButtonStyle())
            }
            .disabled(items.isEmpty)
            .listRowBackground(Theme.background).listRowSeparator(.hidden)
            if !loaded {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("読み込んでいます…").font(.system(size: 13)).foregroundStyle(Theme.muted)
                }
                .listRowBackground(Theme.background)
            } else if items.isEmpty {
                Text("まだ曲がありません").font(.system(size: 13)).foregroundStyle(Theme.muted).listRowBackground(Theme.background)
            }
            let entryMap = entriesById
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let entry = entryMap[item.id]
                let title = (entry?.title.isEmpty == false ? entry?.title : nil) ?? "（無題）"
                HStack(spacing: 8) {
                    Button { play(item.id) } label: {
                        HStack(spacing: 10) {
                            Text(String(format: "%02d", index + 1)).font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.faint).frame(width: 26, alignment: .leading)
                            Text(title).font(.system(size: 15)).foregroundStyle(Theme.text).lineLimit(1)
                            Spacer()
                            if kind == .frequent { Text("\(item.count)回").font(.system(size: 12).monospacedDigit()).foregroundStyle(Theme.accent) }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)

                    Menu {
                        Button { play(item.id) } label: { Label("再生", systemImage: "play.fill") }
                        if let entry, let player = services.player, player.canPlay(entry) {
                            Button { Task { await player.enqueue(entry, listId: item.playlistId, where: "next") } } label: {
                                Label("次に再生", systemImage: "text.insert")
                            }
                            Button { Task { await player.enqueue(entry, listId: item.playlistId, where: "end") } } label: {
                                Label("キューの最後に追加", systemImage: "text.append")
                            }
                        }
                        if let player = services.player,
                           let key = services.downloads?.entryKeys[item.id],
                           let favAction = player.favoriteAction(key: key) {
                            Button { favAction.run() } label: { Label(favAction.title, systemImage: favAction.icon) }
                        }
                        if let onOpenPlaylist, let chain = store.document?.path(to: item.playlistId) {
                            Button { onOpenPlaylist(chain, item.id) } label: {
                                Label("所属リストを開く", systemImage: "folder")
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .foregroundStyle(Theme.muted)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("曲のメニュー")
                }
                .listRowBackground(Theme.background)
            }
            Color.clear.frame(height: 80).listRowBackground(Theme.background).listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: AutoReloadKey(document: store.document, revision: extrasRevision)) {
            await model.reload(services.player)
            loaded = true
        }
        .onReceive(extrasChanges) { extrasRevision = $0 }
    }

    private func playOrdered() {
        guard let player = services.player, !items.isEmpty else { return }
        let ids = items.map(\.id)
        let first = items.first { item in player.entry(item.id).map { player.canPlay($0) } == true }?.id ?? items[0].id
        player.setShuffle(false)
        let beforeSession = player.playSession
        Task {
            await player.play(entryId: first, scope: kind.scope, entryIds: ids)
            if player.playSession != beforeSession && player.current != nil {
                OpenPlayer.request(after: 0.2)
            }
        }
    }

    private func shuffled() {
        guard let player = services.player, !items.isEmpty else { return }
        let ids = items.map(\.id)
        let beforeSession = player.playSession
        Task {
            await player.play(entryId: nil, scope: kind.scope, entryIds: ids)
            if player.playSession != beforeSession && player.current != nil {
                OpenPlayer.request(after: 0.2)
            }
        }
    }
}
