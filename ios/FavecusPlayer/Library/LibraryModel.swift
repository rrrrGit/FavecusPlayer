import Foundation

struct VideoAlias: Decodable, Equatable {
    var aid: String
    var bvid: String
}

struct LibrarySettings: Decodable, Equatable {
    var titleCleanupWords: [String]? = nil
    var titleCleanupWordsUpdatedAt: Double? = nil
}

/// 画面の表示用に読み取るだけのモデル。保存・編集の正本は共通JSが返すJSON文字列で、Swiftの構造体から書き戻さない
/// （未知の項目を落とさないため）。
struct LibraryDocument: Decodable, Equatable {
    var rootPlaylistIds: [String]
    var playlists: [PlaylistItem]
    var activePlaylistId: String?
    var videoAliases: [VideoAlias]? = nil
    var settings: LibrarySettings? = nil

    func playlist(_ id: String) -> PlaylistItem? { playlists.first { $0.id == id } }

    /// 親（nilなら最上位）の子リスト。見つからないIDは表示しない。
    func children(of parentId: String?) -> [PlaylistItem] {
        guard let parentId else { return rootPlaylistIds.compactMap { playlist($0) } }
        return (playlist(parentId)?.childIds ?? []).compactMap { playlist($0) }
    }
}

struct PlaylistItem: Decodable, Identifiable, Equatable {
    var id: String
    var name: String
    var childIds: [String]
    var entries: [EntryItem]
    var includeInAll: Bool?
    /// 自分で設定した画像（PNGのdata URL。PC版で設定。なければ空）。
    var icon: String?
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
