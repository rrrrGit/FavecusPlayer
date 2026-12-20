import Foundation

struct VideoAlias: Decodable, Equatable {
    var aid: String
    var bvid: String
}

struct LibrarySettings: Decodable, Equatable {
    var titleCleanupWords: [String]? = nil
    var titleCleanupWordsUpdatedAt: Double? = nil
}

/// プレイリスト選択画面（移動・追加・共有追加先）用の、親子階層を平坦化した選択肢。
struct FlattenedPlaylistChoice: Identifiable, Equatable {
    let id: String
    let name: String
    let depth: Int

    var label: String {
        depth > 0 ? String(repeating: "　", count: depth) + name : name
    }
}

/// 画面の表示用に読み取るだけのモデル。保存・編集の正本は共通JSが返すJSON文字列で、Swiftの構造体から書き戻さない
/// （未知の項目を落とさないため）。
struct LibraryDocument: Decodable, Equatable {
    var rootPlaylistIds: [String]
    var playlists: [PlaylistItem] { didSet { rebuildIndex() } }
    var activePlaylistId: String?
    var videoAliases: [VideoAlias]? = nil
    var settings: LibrarySettings? = nil
    private(set) var inheritedLocks = Set<String>()
    private var playlistIndex: [String: Int] = [:]

    private enum CodingKeys: String, CodingKey {
        case rootPlaylistIds, playlists, activePlaylistId, videoAliases, settings
    }

    init(rootPlaylistIds: [String], playlists: [PlaylistItem], activePlaylistId: String? = nil, videoAliases: [VideoAlias]? = nil, settings: LibrarySettings? = nil) {
        self.rootPlaylistIds = rootPlaylistIds
        self.playlists = playlists
        self.activePlaylistId = activePlaylistId
        self.videoAliases = videoAliases
        self.settings = settings
        rebuildIndex()
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        rootPlaylistIds = try c.decode([String].self, forKey: .rootPlaylistIds)
        playlists = try c.decode([PlaylistItem].self, forKey: .playlists)
        activePlaylistId = try c.decodeIfPresent(String.self, forKey: .activePlaylistId)
        videoAliases = try c.decodeIfPresent([VideoAlias].self, forKey: .videoAliases)
        settings = try c.decodeIfPresent(LibrarySettings.self, forKey: .settings)
        rebuildIndex()
    }

    private mutating func rebuildIndex() {
        var index: [String: Int] = Dictionary(minimumCapacity: playlists.count)
        for (i, item) in playlists.enumerated() where index[item.id] == nil {
            index[item.id] = i
        }
        playlistIndex = index
        // 共有リストはどの親から開いても同じ保護を表示する。保存・削除の判定は共通JS。
        inheritedLocks.removeAll(keepingCapacity: true)
        var pending = playlists.filter { $0.locked == true && $0.lockSelfOnly != true }.flatMap(\.childIds)
        while let id = pending.popLast() {
            guard inheritedLocks.insert(id).inserted, let i = index[id] else { continue }
            pending.append(contentsOf: playlists[i].childIds)
        }
    }

    static func == (lhs: LibraryDocument, rhs: LibraryDocument) -> Bool {
        lhs.rootPlaylistIds == rhs.rootPlaylistIds
            && lhs.playlists == rhs.playlists
            && lhs.activePlaylistId == rhs.activePlaylistId
            && lhs.videoAliases == rhs.videoAliases
            && lhs.settings == rhs.settings
    }

    func playlist(_ id: String) -> PlaylistItem? {
        playlistIndex[id].map { playlists[$0] }
    }

    /// 共有の子は最初の経路で一度だけ展開する。
    func branch(_ id: String, order: String? = nil) -> [PlaylistItem] {
        var pending = [id], result: [PlaylistItem] = [], seen = Set<String>()
        while let next = pending.popLast() {
            guard seen.insert(next).inserted, let list = playlist(next) else { continue }
            result.append(list)
            if let order {
                pending.append(contentsOf: sortedChildren(of: next, by: order).reversed().map(\.id))
            } else {
                pending.append(contentsOf: list.childIds.reversed())
            }
        }
        return result
    }

    func descendantCount(_ id: String) -> Int {
        branch(id).dropFirst().reduce(0) { $0 + $1.entries.count }
    }

    /// 自身と子孫プレイリストを合わせた総曲数（共有の子は重複計上しない）。
    func totalSongCount(_ id: String) -> Int {
        branch(id).reduce(0) { $0 + $1.entries.count }
    }

    func sortedChildren(of id: String, by mode: String?) -> [PlaylistItem] {
        let items = children(of: id)
        switch mode {
        case "name": return items.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        case "count-desc", "count-asc":
            return items.map { ($0, $0.entries.count + descendantCount($0.id)) }
                .sorted { mode == "count-desc" ? $0.1 > $1.1 : $0.1 < $1.1 }.map { $0.0 }
        default: return items
        }
    }

    func path(to target: String) -> [String]? {
        var seen = Set<String>()
        func find(_ id: String) -> [String]? {
            guard seen.insert(id).inserted, let list = playlist(id) else { return nil }
            if id == target { return [id] }
            for child in list.childIds {
                if let rest = find(child) { return [id] + rest }
            }
            return nil
        }
        for id in rootPlaylistIds { if let path = find(id) { return path } }
        return nil
    }

    /// 親（nilなら最上位）の子リスト。見つからないIDは表示しない。
    func children(of parentId: String?) -> [PlaylistItem] {
        guard let parentId else { return rootPlaylistIds.compactMap { playlist($0) } }
        return (playlist(parentId)?.childIds ?? []).compactMap { playlist($0) }
    }

    /// 親子階層を深さ優先で平坦化したプレイリスト一覧（循環参照は1回だけ辿る）。
    func flattenedChoices() -> [FlattenedPlaylistChoice] {
        var result: [FlattenedPlaylistChoice] = []
        var seen = Set<String>()
        func visit(_ id: String, _ depth: Int) {
            guard seen.insert(id).inserted, let list = playlist(id) else { return }
            result.append(FlattenedPlaylistChoice(id: id, name: list.name, depth: depth))
            for child in list.childIds { visit(child, depth + 1) }
        }
        for id in rootPlaylistIds { visit(id, 0) }
        return result
    }
}

struct PlaylistItem: Decodable, Identifiable, Equatable {
    var id: String
    var name: String
    var childIds: [String]
    var entries: [EntryItem]
    var includeInAll: Bool?
    var locked: Bool?
    var lockSelfOnly: Bool?
}

struct EntryItem: Decodable, Identifiable, Equatable {
    var id: String
    var title: String
    var type: String
    /// ローカル曲のファイル名（メディアの置き場にある名前）。Bilibiliの曲にはない。
    var fileName: String?
    /// Bilibiliの曲の動画URL。ローカル曲にはない。
    var url: String?
    /// 一覧の2行目（長さ・動画ID・パート）に出す、登録済みの情報。
    var videoId: String?
    var part: Int?
    var duration: Double?
    /// 登録した日時（ISO文字列）。並べ替え（追加が新しい順）に使う。
    var addedAt: String?
}

/// SwiftUIのonMove（移動元・挿入位置）を、共通JSの並べ替え操作（対象の前/後ろ）へ変換する。
enum MoveMapper {
    struct Result: Equatable {
        var id: String
        var targetId: String
        var after: Bool
    }

    /// ids：現在の並び。from：移動元（1件のみ対応）。destination：元の配列での挿入位置。
    static func map(ids: [String], from: IndexSet, to destination: Int) -> Result? {
        guard from.count == 1, let index = from.first, ids.indices.contains(index), destination >= 0, destination <= ids.count else { return nil }
        if destination == index || destination == index + 1 { return nil }
        if destination > index { return Result(id: ids[index], targetId: ids[destination - 1], after: true) }
        return Result(id: ids[index], targetId: ids[destination], after: false)
    }
}
