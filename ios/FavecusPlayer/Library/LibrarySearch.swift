import Foundation

/// 検索の結果の1行（共通の処理が返す）。所属リストと曲のID、経路の表示用の文字。
struct LibrarySearchHit: Decodable, Equatable {
    let playlistId: String
    let entryId: String
    let path: String
}

/// 検索の1ページぶん（共通の処理：全角半角・大小・ひらがな/カタカナを同一視、空白区切りのAND、経路も対象、50件ごと）。
struct LibrarySearchResult: Decodable, Equatable {
    let total: Int
    let page: Int
    let pages: Int
    let items: [LibrarySearchHit]
}

/// リスト内検索の結果の1行（共通の処理 ListSearch が返す）。子リスト（list・chain）か、曲（entry・owner・number）のどちらか。
struct ListSearchRow: Decodable, Equatable {
    /// 行ごとに異なる印（共有の子リストの曲は、親ごとに出る）。曲の最初の行は、曲のIDと同じ。
    let key: String
    let depth: Int
    var list: String? = nil
    /// 検索したリストから、この子リストまでの、順のリストID。
    var chain: [String]? = nil
    var entry: String? = nil
    /// 曲を持つリスト。
    var owner: String? = nil
    /// 曲を持つリストの中での番号。
    var number: Int? = nil
}

struct ListSearchReply: Decodable {
    let rows: [ListSearchRow]
}

/// リスト内検索の結果と、その検索語。
struct ListSearchResult: Equatable {
    let query: String
    let rows: [ListSearchRow]
}

/// 検索語・ライブラリ・画面の並びが変わったら、リスト内検索を取り直すための印。検索していない間は、どれも空にする。
struct ListSearchKey: Equatable {
    var query = ""
    var document: LibraryDocument? = nil
    var childIds: [String] = []
    var views: [String: EntryViewSetting] = [:]
    var revision = 0
}

/// リスト内検索の1行を、いまのライブラリの内容と結び付けたもの（消えた曲・リストは出さない）。
enum ListSearchItem: Identifiable, Equatable {
    case list(PlaylistItem, chain: [String], depth: Int, key: String)
    case song(EntryItem, owner: String, number: Int?, depth: Int, key: String)

    var id: String {
        switch self {
        case .list(_, _, _, let key), .song(_, _, _, _, let key): return key
        }
    }

    static func resolve(_ rows: [ListSearchRow], in document: LibraryDocument?) -> [ListSearchItem] {
        guard let document else { return [] }
        var songs: [String: [String: EntryItem]] = [:]
        return rows.compactMap { (row: ListSearchRow) -> ListSearchItem? in
            if let id = row.list { return document.playlist(id).map { ListSearchItem.list($0, chain: row.chain ?? [], depth: row.depth, key: row.key) } }
            guard let owner = row.owner, let entryId = row.entry else { return nil }
            if songs[owner] == nil { songs[owner] = Dictionary((document.playlist(owner)?.entries ?? []).map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }) }
            return songs[owner]?[entryId].map { ListSearchItem.song($0, owner: owner, number: row.number, depth: row.depth, key: row.key) }
        }
    }

    /// 見つかった曲（画面の順。共有の子リストで何度も出る曲は、1回だけ）。
    static func songs(_ items: [ListSearchItem]) -> [EntryItem] {
        var seen = Set<String>()
        return items.compactMap { item in
            guard case .song(let entry, _, _, _, _) = item, seen.insert(entry.id).inserted else { return nil }
            return entry
        }
    }
}

/// 入力かライブラリが変わったら、検索を取り直すための印。
struct SearchTrigger: Equatable {
    let query: String
    let document: LibraryDocument?
}

/// ほかのリストにもある曲の、所在の1件（共通の処理 SongPlaces が返す）。chain はホームから順のリストID。
struct SongPlace: Decodable, Equatable {
    let playlistId: String
    let entryId: String
    let path: String
    let chain: [String]
}

struct SongPlacesReply: Decodable {
    let entries: [String: [SongPlace]]
}

/// 経路の表示は、先頭の「ホーム ＞ 」を省く。
func shortPlacePath(_ path: String) -> String {
    let prefix = "ホーム ＞ "
    return path.hasPrefix(prefix) ? String(path.dropFirst(prefix.count)) : path
}
