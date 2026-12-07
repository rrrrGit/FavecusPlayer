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
