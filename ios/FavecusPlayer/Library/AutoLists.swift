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
    var icon: String {
        switch self {
        case .frequent: return "chart.bar"
        case .recent: return "clock"
        case .unplayed: return "play.slash"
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

/// ホームの、自分のプレイリストの下に置く、自動リストの入口。
struct AutoListsSection: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    @StateObject private var model = AutoListsModel()
    @State private var extrasRevision = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            SectionLabel(text: "自動リスト")
            ForEach(AutoListKind.allCases) { kind in
                NavigationLink(value: kind) {
                    HStack(spacing: 12) {
                        Image(systemName: kind.icon).foregroundStyle(Theme.popupIcon).frame(width: 22)
                        Text(kind.title).font(.system(size: 15)).foregroundStyle(Theme.text)
                        Spacer(minLength: 8)
                        Text("\(model.result.items(kind).count)曲").font(.system(size: 13)).monospacedDigit().foregroundStyle(Theme.muted)
                        Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted)
                    }
                    .rowCard()
                }
                .buttonStyle(.plain)
            }
        }
        .task(id: AutoReloadKey(document: store.document, revision: extrasRevision)) { await model.reload(services.player) } // 表示のたびにも走るため、onAppearでの二重の読み込みはしない
        .onReceive(services.extrasChanges) { extrasRevision = $0 }
    }
}

extension Services {
    /// 再生回数・お気に入り・履歴が変わった合図。
    @MainActor
    var extrasChanges: AnyPublisher<Int, Never> {
        guard let player else { return Empty(completeImmediately: false).eraseToAnyPublisher() }
        return player.$extrasRevision.eraseToAnyPublisher()
    }
}

/// 自動リストの曲の一覧。曲を押すと、この一覧の順（開いた時点の並び）で再生する。
struct AutoListDetail: View {
    let kind: AutoListKind
    @ObservedObject var store: LibraryStore
    let library: LibraryActions
    @StateObject private var model = AutoListsModel()
    @State private var loaded = false
    @State private var extrasRevision = 0

    private var player: PlaybackEngine? { library.services.player }
    private var items: [AutoListItem] { model.result.items(kind) }
    private var firstPlayable: String? {
        let first = items.first { item in
            guard let player, let entry = player.entry(item.id) else { return false }
            return player.canPlay(entry)
        }
        return (first ?? items.first)?.id
    }

    var body: some View {
        let entries = Dictionary((store.document?.playlists.flatMap(\.entries) ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        List {
            HStack(spacing: 10) {
                Text(loaded ? "\(items.count)曲" : "").font(.system(size: 14)).monospacedDigit().foregroundStyle(Theme.muted)
                Spacer(minLength: 0)
                Button { play(nil, shuffled: true) } label: { CircleIcon(icon: "shuffle", kind: .shuffle) }.accessibilityLabel("シャッフル再生")
                Button { play(firstPlayable, shuffled: false) } label: { CircleIcon(icon: "play.fill", kind: .play) }.accessibilityLabel("再生")
            }
            .buttonStyle(.plain)
            .disabled(items.isEmpty)
            .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 8, trailing: 16))
            .listRowBackground(Theme.background).listRowSeparator(.hidden)
            if !loaded {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Theme.background).listRowSeparator(.hidden)
            } else if items.isEmpty {
                EmptyNote(kind == .favorites ? "お気に入りの曲はまだありません。" : "曲はまだありません。").listRowBackground(Theme.background).listRowSeparator(.hidden)
            }
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                if let entry = entries[item.id] {
                    SongRow(entry: entry, scope: kind.scope, listId: item.playlistId, library: library, number: index + 1,
                            detail: kind == .frequent ? "\(item.count)回" : nil, play: { play(item.id, shuffled: nil) })
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: AutoReloadKey(document: store.document, revision: extrasRevision)) {
            await model.reload(player)
            loaded = true
        }
        .onReceive(library.services.extrasChanges) { extrasRevision = $0 }
    }

    /// shuffled：上のボタンから再生するときの、シャッフルの有無。曲の行を押したときは nil（今の設定のまま）。
    private func play(_ entryId: String?, shuffled: Bool?) {
        guard let player, !items.isEmpty else { return }
        let ids = items.map(\.id), before = player.playSession
        Task {
            await player.play(entryId: entryId, scope: kind.scope, entryIds: ids, setShuffle: shuffled == false ? false : nil)
            if shuffled != nil, player.playSession != before, player.current != nil { OpenPlayer.request() }
        }
    }
}
