import Foundation

/// 最近削除（v0.7.3 F4）の保管（Application Support/FavecusPlayer/trash.json。端末内だけ・同期しない）。
/// 保管の中身・復元の規則は、共通JS（src/core/library/trash.cjs。PC版と同じ）。ここは、保管ファイルの読み書きと、期限（30日）・件数の整理だけ。
/// 保管ファイルは外部入力として扱う：表示に必要な形が正しくない項目は、捨てる（復元の前に、共通JSが、全体の形を検証する）。
struct TrashEntry: Identifiable, Equatable {
    let id: String
    let kind: String
    let label: String
    let deletedAt: Date
    /// 曲の、外す前の位置（プレイリストは0）。
    let index: Int
    /// 項目の全体（JSON）。復元のときに、そのまま共通JSへ渡す。
    let json: String

    func daysLeft(now: Date) -> Int {
        let left = deletedAt.addingTimeInterval(TimeInterval(TrashStore.retentionDays * 86400)).timeIntervalSince(now)
        return max(0, Int((left / 86400).rounded(.up)))
    }
}

@MainActor
final class TrashStore: ObservableObject {
    nonisolated static let retentionDays = 30
    /// 共通JSの MAX_ITEMS と同じ（曲ごとに1件と数えるため、全リスト合計の曲数の上限まで）。
    static let maxItems = 10000

    @Published private(set) var items: [TrashEntry] = []
    private let file: URL
    /// まとめて追加している間の、保存前の項目（batch の外では nil）。
    private var staged: [TrashEntry]?
    private let now: () -> Date

    init(directory: URL, now: @escaping () -> Date = { Date() }) {
        file = directory.appendingPathComponent("trash.json")
        self.now = now
        load()
    }

    private static let fractionalDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static let basicDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    private static func date(_ text: String) -> Date? {
        fractionalDateFormatter.date(from: text) ?? basicDateFormatter.date(from: text)
    }

    /// 項目のJSON文字列を、表示用の形にする。形が正しくなければ nil。
    private func entry(from object: [String: Any]) -> TrashEntry? {
        guard let id = object["id"] as? String, !id.isEmpty, id.count <= 400,
              let kind = object["kind"] as? String, ["playlist", "entry"].contains(kind),
              let label = object["label"] as? String, !label.isEmpty, label.count <= 400,
              let deletedText = object["deletedAt"] as? String, let deleted = Self.date(deletedText),
              JSONSerialization.isValidJSONObject(object), let data = try? JSONSerialization.data(withJSONObject: object),
              let json = String(data: data, encoding: .utf8) else { return nil }
        return TrashEntry(id: id, kind: kind, label: label, deletedAt: deleted, index: object["index"] as? Int ?? 0, json: json)
    }

    /// 新しい削除が先。同じ操作で外した曲は、元の位置が小さい順（この順に戻すと、元の並びになる。共通JSの RestoreOrder と同じ）。
    private func pruned(_ list: [TrashEntry]) -> [TrashEntry] {
        let limit = now().addingTimeInterval(-TimeInterval(Self.retentionDays * 86400))
        return Array(list.filter { $0.deletedAt > limit }.sorted { $0.deletedAt != $1.deletedAt ? $0.deletedAt > $1.deletedAt : $0.index < $1.index }.prefix(Self.maxItems))
    }

    private func load() {
        let fm = FileManager.default
        let bak = file.appendingPathExtension("bak")
        let decode: (URL) -> (entries: [TrashEntry]?, exists: Bool) = { target in
            guard fm.fileExists(atPath: target.path) else { return (nil, false) }
            guard let data = try? Data(contentsOf: target),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  root["version"] as? Int == 1,
                  let raw = root["items"] as? [[String: Any]] else { return (nil, true) }
            return (self.pruned(raw.compactMap { self.entry(from: $0) }), true)
        }
        let main = decode(file)
        if let loaded = main.entries {
            items = loaded
            return
        }
        if main.exists {
            let aside = file.deletingLastPathComponent().appendingPathComponent("trash.damaged-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).json")
            try? fm.moveItem(at: file, to: aside)
        }
        if let recovered = decode(bak).entries {
            items = recovered
            _ = save()
        }
    }

    @discardableResult
    private func save() -> Bool {
        let objects = items.compactMap { try? JSONSerialization.jsonObject(with: Data($0.json.utf8)) }
        guard let data = try? JSONSerialization.data(withJSONObject: ["version": 1, "items": objects]) else { return false }
        do {
            try AtomicJsonFile.writeData(data, to: file, backup: true)
            return true
        } catch {
            return false
        }
    }

    /// 削除の保存に成功したあとに呼ぶ（共通JSが作った項目のJSON）。形が正しくなければ入れない。
    @discardableResult
    func add(json: String) -> Bool {
        addReturningId(json: json) != nil
    }

    /// body の中の add をまとめ、整理と保存を最後に1回だけ行う（多数の曲を外したとき用）。
    func batch(_ body: () -> Void) {
        staged = []
        body()
        let added = staged ?? []
        staged = nil
        guard !added.isEmpty else { return }
        let ids = Set(added.map(\.id)), prev = items
        items = pruned(added + items.filter { !ids.contains($0.id) })
        if !save() { items = prev }
    }

    /// 削除の保存に成功したあとに追加し、保存できた項目のIDを返す（トーストの「元に戻す」用）。
    @discardableResult
    func addReturningId(json: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any], let added = entry(from: object) else { return nil }
        if staged != nil {
            staged?.append(added)
            return added.id
        }
        let prev = items
        items = pruned([added] + items.filter { $0.id != added.id })
        if save() { return added.id }
        items = prev
        return nil
    }

    func remove(id: String) { remove(ids: [id]) }

    func remove(ids: Set<String>) {
        let prev = items
        items = items.filter { !ids.contains($0.id) }
        if items.count != prev.count && !save() { items = prev }
    }

    func clear() {
        let prev = items
        items = []
        if !save() { items = prev }
    }

    /// 復元のために、項目の中身（オブジェクト）を取り出す。
    func item(id: String) -> [String: Any]? {
        guard let found = items.first(where: { $0.id == id }) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(found.json.utf8)) as? [String: Any]
    }

    var currentTime: Date { now() }
}
