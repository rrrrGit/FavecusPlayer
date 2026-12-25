import Foundation

// 曲の並べ替え・絞り込み（共通JSの ArrangeEntries ＝ ui/entry-view.js。PC版と同じ規則）。表示と、再生順の両方に使う。
// 本体（PlaybackEngine.swift）から分けたもの。
extension PlaybackEngine {
    /// 選んだ曲を、まとめて、お気に入りに追加する・外す（曲のメディア単位。キーが分からない曲は、飛ばす）。戻り値：変えた曲の数。
    @discardableResult
    func setFavorites(entries: [EntryItem], _ value: Bool) async -> Int {
        let keys = await countKeys(for: entries)
        var changed = 0
        for key in Set(keys.compactMap { $0 }) where favorites.set(key, value) { changed += 1 }
        if changed == 0 { message = value ? "お気に入りに追加できる曲がありませんでした。" : "お気に入りから外せる曲がありませんでした。" }
        return changed
    }

    /// リストの曲（子のリストの曲も含む。親→子の順）。scope == "*" のときは全体再生から除外された枝をスキップする（PC 版 tree.Walk と同仕様）。
    func entriesInScope(_ scope: String) -> [EntryItem] {
        guard let document = store.document else { return [] }
        let onlyIncluded = scope == "*"
        var seen = Set<String>(), result: [EntryItem] = []
        func visit(_ id: String) {
            guard seen.insert(id).inserted, let list = document.playlist(id) else { return }
            if onlyIncluded && list.includeInAll == false { return }
            result.append(contentsOf: list.entries)
            for child in list.childIds { visit(child) }
        }
        if onlyIncluded { for id in document.rootPlaylistIds { visit(id) } } else { visit(scope) }
        return result
    }

    /// 子のリストから、親のリスト全体（同じ親の、ほかの子も含む）を再生する。
    /// shuffled は親全体から選ぶ。通常再生は、選んだ曲（なければ、親の絞り込みに合う子のリストの最初の曲）から始めて、親の順に続ける。
    func playInParent(_ parentId: String, from childId: String, entryId: String? = nil, shuffled: Bool = false) async {
        if shuffled {
            await play(entryId: nil, scope: parentId)
            return
        }
        var start = entryId
        if start == nil {
            let ids = await scopeArrangedIds(childId) ?? entriesInScope(childId).map(\.id)
            let included = Set(await scopeArrangedIds(parentId) ?? entriesInScope(parentId).map(\.id))
            start = ids.first { id in included.contains(id) && (entry(id).map { canPlay($0) } ?? false) }
        }
        await play(entryId: start, scope: parentId, fromStart: start == nil, setShuffle: entryId == nil ? false : nil)
    }

    /// 画面と同じ規則：リストごとに、そのリスト自身の曲へ、そのリスト自身の選択を適用し、リストの順（親→子）に並べた、再生順の曲のID。どのリストにも選択がなければ nil（保存した順のまま）。
    func scopeArrangedIds(_ scope: String) async -> [String]? {
        guard scope != "*", let document = store.document else { return nil }
        let rootView = listViews.view(for: scope)
        let order = document.branch(scope, order: rootView?.childSort)
        guard order.contains(where: { listViews.view(for: $0.id) != nil }) else { return nil }
        var ids: [String] = []
        for list in order {
            if let view = listViews.view(for: list.id) { ids += await arrangedIds(forEntries: list.entries, view: view) ?? list.entries.map(\.id) } else { ids += list.entries.map(\.id) }
        }
        if let view = rootView, view.filtering,
           let matches = await arrangedIds(forEntries: order.flatMap(\.entries), view: view) {
            let allowed = Set(matches)
            return ids.filter { allowed.contains($0) }
        }
        return ids
    }

    /// そのリストの再生順の曲のID（選んだ並べ替え・絞り込みの結果）。
    func arrangedIds(scope: String, view: EntryViewSetting) async -> [String]? {
        await arrangedIds(forEntries: entriesInScope(scope), view: view)
    }

    /// 曲の並びを、並べ替え・絞り込みした結果のID。共通JSが返せなかったときは nil（保存した順のまま）。
    func arrangedIds(forEntries entries: [EntryItem], view: EntryViewSetting) async -> [String]? {
        let keys = await countKeys(for: entries)
        let counts = await counts?.counts(for: Array(Set(keys.compactMap { $0 }))) ?? [:]
        let items: [[String: Any]] = zip(entries, keys).map { entry, key in
            var item: [String: Any] = ["id": entry.id, "title": entry.title, "type": entry.type, "count": key.flatMap { counts[$0] } ?? 0,
                                       "favorite": favorites.contains(key), "saved": entry.type == "local" || (provider?.isSaved(entry) ?? false)]
            item["savedKind"] = provider?.savedKind(entry)
            if let videoId = entry.videoId { item["videoId"] = videoId }
            if let addedAt = entry.addedAt { item["addedAt"] = addedAt }
            if let duration = entry.duration { item["duration"] = duration }
            return item
        }
        let viewJSON: [String: Any] = ["sort": view.sort, "favorite": view.favorite, "saved": view.saved, "source": view.source, "played": view.played]
        let request: [String: Any] = ["items": items, "view": viewJSON]
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let reply = try? await core.callAsync("ArrangeEntries", String(decoding: data, as: UTF8.self)),
              let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any], object["error"] == nil,
              let ids = object["ids"] as? [String] else { return nil }
        return ids
    }
}
