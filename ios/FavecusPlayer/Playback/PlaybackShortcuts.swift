import AppIntents
import Foundation

/// ショートカットアクション用の失敗理由（日本語で通知される）。
enum PlaybackShortcutError: Error, CustomLocalizedStringResourceConvertible {
    case unavailable
    case playlistNotFound
    case empty

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .unavailable: return "FavecusPlayer の再生準備ができませんでした。"
        case .playlistNotFound: return "指定したプレイリストが見つかりませんでした。"
        case .empty: return "再生できる曲がありません。"
        }
    }
}

/// ショートカットの画面で選べるプレイリスト項目。
struct ShortcutPlaylistEntity: AppEntity, Equatable {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "プレイリスト" }
    static var defaultQuery = ShortcutPlaylistQuery()

    var id: String
    var name: String

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: LocalizedStringResource(stringLiteral: name))
    }
}

struct ShortcutPlaylistQuery: EntityStringQuery {
    @MainActor
    private func allPlaylists() async -> [ShortcutPlaylistEntity] {
        await AppEnvironment.shared.prepareForShortcut()
        return PlaybackShortcutLogic.playlists(from: AppEnvironment.shared.store.document)
    }

    func entities(for identifiers: [String]) async throws -> [ShortcutPlaylistEntity] {
        let wanted = Set(identifiers)
        return await allPlaylists().filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [ShortcutPlaylistEntity] {
        let query = PlaylistEntryFilter.normalize(string)
        let list = await allPlaylists()
        guard !query.isEmpty else { return list }
        return list.filter { PlaylistEntryFilter.normalize($0.name).contains(query) }
    }

    func suggestedEntities() async throws -> [ShortcutPlaylistEntity] {
        await allPlaylists()
    }
}

/// ショートカットで選べる自動リスト種別。
enum ShortcutAutoListKind: String, AppEnum {
    case favorites
    case frequent
    case recent
    case unplayed
    case history

    static var typeDisplayRepresentation: TypeDisplayRepresentation { "自動リスト" }
    static var caseDisplayRepresentations: [ShortcutAutoListKind: DisplayRepresentation] {
        [
            .favorites: "お気に入り",
            .frequent: "よく聴く曲",
            .recent: "最近追加した曲",
            .unplayed: "未再生",
            .history: "最近聴いた曲"
        ]
    }

    var autoKind: AutoListKind {
        switch self {
        case .favorites: return .favorites
        case .frequent: return .frequent
        case .recent: return .recent
        case .unplayed: return .unplayed
        case .history: return .history
        }
    }
}

enum ShortcutSkipDirection: String, AppEnum {
    case next
    case previous

    static var typeDisplayRepresentation: TypeDisplayRepresentation { "移動方向" }
    static var caseDisplayRepresentations: [ShortcutSkipDirection: DisplayRepresentation] {
        [
            .next: "次の曲",
            .previous: "前の曲"
        ]
    }
}

/// ショートカットアクション用の純粋ロジック（単体テスト対象）。
enum PlaybackShortcutLogic {
    static func playlists(from document: LibraryDocument?) -> [ShortcutPlaylistEntity] {
        guard let document else { return [] }
        return document.playlists.map { ShortcutPlaylistEntity(id: $0.id, name: $0.name) }
    }

    @MainActor
    static func firstPlayableEntryId(in playlistId: String, document: LibraryDocument?, canPlay: (EntryItem) -> Bool) -> String? {
        guard let document else { return nil }
        var visited: Set<String> = []
        func walk(_ id: String) -> String? {
            guard visited.insert(id).inserted, let list = document.playlist(id) else { return nil }
            if let direct = list.entries.first(where: canPlay) { return direct.id }
            for childId in list.childIds {
                if let found = walk(childId) { return found }
            }
            return nil
        }
        return walk(playlistId)
    }
}

/// ショートカット：指定したプレイリストを再生（シャッフル切替可）。
struct PlayPlaylistIntent: AppIntent {
    static var title: LocalizedStringResource = "プレイリストを再生"
    static var description = IntentDescription("選んだプレイリストを FavecusPlayer で再生します。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "プレイリスト")
    var playlist: ShortcutPlaylistEntity

    @Parameter(title: "シャッフル再生", default: true)
    var shuffle: Bool

    @MainActor
    func perform() async throws -> some IntentResult {
        let env = AppEnvironment.shared
        await env.prepareForShortcut()
        guard let player = env.player else { throw PlaybackShortcutError.unavailable }
        guard let doc = env.store.document, doc.playlist(playlist.id) != nil else { throw PlaybackShortcutError.playlistNotFound }
        if shuffle {
            await player.play(entryId: nil, scope: playlist.id)
        } else {
            guard let firstId = PlaybackShortcutLogic.firstPlayableEntryId(in: playlist.id, document: doc, canPlay: { player.canPlay($0) }) else {
                throw PlaybackShortcutError.empty
            }
            player.setShuffle(false)
            await player.play(entryId: firstId, scope: playlist.id)
        }
        guard player.current != nil else { throw PlaybackShortcutError.empty }
        return .result()
    }
}

/// ショートカット：すべての曲を再生（全体再生／シャッフル）。
struct PlayAllSongsIntent: AppIntent {
    static var title: LocalizedStringResource = "すべての曲を再生"
    static var description = IntentDescription("FavecusPlayer の全体再生対象リストから曲を再生します。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "シャッフル再生", default: true)
    var shuffle: Bool

    @MainActor
    func perform() async throws -> some IntentResult {
        let env = AppEnvironment.shared
        await env.prepareForShortcut()
        guard let player = env.player else { throw PlaybackShortcutError.unavailable }
        if shuffle {
            await player.play(entryId: nil, scope: "*")
        } else {
            guard let doc = env.store.document,
                  let first = doc.playlists.filter({ $0.includeInAll != false }).flatMap(\.entries).first(where: { player.canPlay($0) }) else {
                throw PlaybackShortcutError.empty
            }
            player.setShuffle(false)
            await player.play(entryId: first.id, scope: "*")
        }
        guard player.current != nil else { throw PlaybackShortcutError.empty }
        return .result()
    }
}

/// ショートカット：自動リスト（お気に入り・よく聴く曲・未再生など）を再生。
struct PlayAutoListIntent: AppIntent {
    static var title: LocalizedStringResource = "自動リストを再生"
    static var description = IntentDescription("お気に入りやよく聴く曲などの自動リストを再生します。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "自動リスト", default: .favorites)
    var listKind: ShortcutAutoListKind

    @Parameter(title: "シャッフル再生", default: true)
    var shuffle: Bool

    @MainActor
    func perform() async throws -> some IntentResult {
        let env = AppEnvironment.shared
        await env.prepareForShortcut()
        guard let player = env.player else { throw PlaybackShortcutError.unavailable }
        let autoKind = listKind.autoKind
        guard let result = await player.autoLists() else { throw PlaybackShortcutError.unavailable }
        let ids = result.items(autoKind).map(\.id)
        guard !ids.isEmpty else { throw PlaybackShortcutError.empty }
        if shuffle {
            await player.play(entryId: nil, scope: autoKind.scope, entryIds: ids)
        } else {
            guard let firstId = ids.first(where: { id in player.entry(id).map { player.canPlay($0) } == true }) else {
                throw PlaybackShortcutError.empty
            }
            player.setShuffle(false)
            await player.play(entryId: firstId, scope: autoKind.scope, entryIds: ids)
        }
        guard player.current != nil else { throw PlaybackShortcutError.empty }
        return .result()
    }
}

/// ショートカット：再生と一時停止を切り替え。
struct TogglePlaybackIntent: AppIntent {
    static var title: LocalizedStringResource = "再生 / 一時停止"
    static var description = IntentDescription("FavecusPlayer の再生と一時停止を切り替えます。")
    static var openAppWhenRun: Bool = false

    @MainActor
    func perform() async throws -> some IntentResult {
        let env = AppEnvironment.shared
        await env.prepareForShortcut()
        guard let player = env.player else { throw PlaybackShortcutError.unavailable }
        if player.current == nil { player.restoreLast() }
        player.toggle()
        return .result()
    }
}

/// ショートカット：次の曲／前の曲へ移動。
struct SkipTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "曲を送る / 戻す"
    static var description = IntentDescription("FavecusPlayer で次の曲または前の曲へ移ります。")
    static var openAppWhenRun: Bool = false

    @Parameter(title: "方向", default: .next)
    var direction: ShortcutSkipDirection

    @MainActor
    func perform() async throws -> some IntentResult {
        let env = AppEnvironment.shared
        await env.prepareForShortcut()
        guard let player = env.player else { throw PlaybackShortcutError.unavailable }
        switch direction {
        case .next: await player.goNext()
        case .previous: await player.goPrevious()
        }
        return .result()
    }
}
