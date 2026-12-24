import AVFoundation
import Combine
import Foundation
import UIKit

// 再生キューの操作・自動リスト・再生速度・検索。
// 本体（PlaybackEngine.swift）から分けたもの（動作は同じ）。
extension PlaybackEngine {
    // MARK: 再生キュー

    /// 再生キューの表示を、共通JSの再生順（再生済み履歴＋これからの予定）に合わせる。
    func refreshQueue() async {
        let mine = generation
        guard current != nil else { return }
        guard let text = try? await core.callAsync("QueueList", "{}"),
              mine == generation, current != nil,
              let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any], object["error"] == nil,
              let ids = object["upcoming"] as? [String] else { return }
        let historyIds = object["history"] as? [String] ?? []
        queueHistory = historyIds.compactMap { entry($0) }
        upcoming = ids.compactMap { entry($0) }
    }

    /// シャッフルの切り替え（利用者の操作）。端末内保存・同期反映のうえ、再生キューもすぐに組み直す。
    func setShuffle(_ on: Bool) {
        let changed = shuffle != on
        shuffle = on
        playbackDefaults?.set(on, forKey: Self.shuffleDefaultsKey)
        if changed {
            counts?.setShuffleEnabled(on)
        }
        guard changed else { return }
        resyncShuffleQueue(expected: on)
    }

    /// 他端末から同期受信したシャッフル状態を反映する（同期ループを避けるため counts.setShuffleEnabled は呼ばない）。
    func applySyncedShuffle(_ on: Bool) {
        playbackDefaults?.set(on, forKey: Self.shuffleDefaultsKey)
        guard shuffle != on else { return }
        shuffle = on
        resyncShuffleQueue(expected: on)
    }

    private func resyncShuffleQueue(expected on: Bool) {
        guard transitionDepth == 0 else {
            pendingResync = true
            return
        }
        let mine = generation
        queueSyncSerial += 1
        let serial = queueSyncSerial
        guard playScope != nil, current != nil else { return }
        Task {
            guard self.transitionDepth == 0 else { self.pendingResync = true; return }
            guard self.shuffle == on, mine == self.generation, serial == self.queueSyncSerial, let prepared = syncRequestWithShuffle() else { return }
            _ = await queue("QueueSync", prepared.request, shuffleSignature: prepared.signature)
            guard self.transitionDepth == 0 else { self.pendingResync = true; return }
            guard self.shuffle == on, mine == self.generation, serial == self.queueSyncSerial else { return }
            await refreshQueue()
        }
    }

    /// 再生キューの並べ替え：これから再生する曲の from 番目を to 番目へ。
    func moveQueued(from: Int, to: Int) async {
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["from": from, "to": to])) ?? Data(), as: UTF8.self)
        _ = try? await core.callAsync("QueueReorder", text)
        await refreshQueue()
    }

    /// 再生キューから、これから再生する曲の index 番目を1曲だけ外す（ライブラリからは消さない）。
    func removeQueued(at index: Int) async {
        let text = String(decoding: (try? JSONSerialization.data(withJSONObject: ["index": index])) ?? Data(), as: UTF8.self)
        _ = try? await core.callAsync("QueueRemove", text)
        await refreshQueue()
    }

    /// 再生中の曲は止めずに、これから再生する予定の曲をすべて空にする。
    func clearQueue() async {
        _ = try? await core.callAsync("QueueClear", "{}")
        await refreshQueue()
    }

    /// 曲を持つリストのID（自動リスト・すべて、のときも、実際の所属を使う）。
    private func ownerListId(of item: EntryItem) -> String? {
        store.document?.playlists.first { $0.entries.contains { $0.id == item.id } }?.id
    }

    /// 「次に再生」（where: "next"）・「キューの最後に追加」（where: "end"）。再生していないときは、何もしない。
    @discardableResult
    func enqueue(_ item: EntryItem, listId: String, where position: String) async -> Bool {
        guard current != nil, canPlay(item) else { message = "再生中の曲があるときに使えます"; return false }
        if restoredPending { await prepareRestoredQueue() }
        let entry: [String: Any] = ["id": item.id, "playlistId": ownerListId(of: item) ?? listId, "title": item.title, "type": item.type]
        let request: [String: Any] = ["entry": entry, "where": position]
        guard let text = try? String(decoding: JSONSerialization.data(withJSONObject: request), as: UTF8.self),
              let reply = try? await core.callAsync("QueueInsert", text),
              let object = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any], object["error"] == nil else { return false }
        await refreshQueue()
        let ok = object["ok"] as? Bool ?? false
        message = ok ? (position == "end" ? "キューの最後に追加しました" : "次に再生します") : "追加できませんでした"
        return ok
    }

    /// 再生キューの曲を選んだ：その曲へ移る。
    func playQueued(_ id: String) async {
        guard let canPlayEntry = entry(id), canPlay(canPlayEntry) else { return }
        beginTransition()
        defer { endTransition() }
        if restoredPending { await prepareRestoredQueue() }
        failureStreak = 0
        generation += 1
        let mine = generation
        guard let result = await queue("QueueJump", ["id": id]), let target = result.id, let playlistId = result.playlistId else { return }
        guard mine == generation else { return }
        await load(id: target, playlistId: playlistId)
    }

    /// 再生キューの再生済み履歴から曲を選んだ：その曲へさかのぼって移る。
    func playQueuedHistory(_ id: String) async {
        guard let canPlayEntry = entry(id), canPlay(canPlayEntry) else { return }
        beginTransition()
        defer { endTransition() }
        if restoredPending { await prepareRestoredQueue() }
        failureStreak = 0
        generation += 1
        let mine = generation
        guard let result = await queue("QueueJumpHistory", ["id": id]), let target = result.id, let playlistId = result.playlistId else { return }
        guard mine == generation else { return }
        await load(id: target, playlistId: playlistId)
    }

    /// 自動リスト（よく聴く曲・最近追加した曲・未再生）。選び方は共通JS（src/core/library/auto-lists.cjs。PC版と同じ）。ここは、曲のキーと再生回数を集めて渡すだけ。
    func autoLists() async -> AutoListsResult? {
        var seen = Set<String>(), unique: [EntryItem] = []
        for entry in (store.document?.playlists ?? []).flatMap(\.entries) where seen.insert(entry.id).inserted { unique.append(entry) }
        let keys = await countKeys(for: unique)
        var keyMap: [String: String] = [:]
        for (entry, key) in zip(unique, keys) { if let key { keyMap[entry.id] = key } }
        let countMap = await counts?.counts(for: Array(Set(keyMap.values))) ?? [:]
        let settings = autoSettings.settings
        var request: [String: Any] = ["text": store.currentText, "keys": keyMap, "counts": countMap, "favorites": Array(favorites.keys),
                                      "limits": settings.limits, "frequentMin": settings.frequentMin, "recentDays": settings.recentDays, "nowMs": (Date().timeIntervalSince1970 * 1000).rounded()]
        request["history"] = await history?.keys(limit: 500) ?? []
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let reply = try? await core.callAsync("AutoLists", String(decoding: data, as: UTF8.self)),
              let result = try? JSONDecoder().decode(AutoListsResult.self, from: Data(reply.utf8)) else { return nil }
        return result
    }

    /// 再生統計（月ごとの回数・よく聴いた曲）。曲名は、いまのライブラリから引く（なければ「ライブラリにない曲」）。
    func playStats() async -> PlayStats? {
        guard let raw = await counts?.stats() else { return nil }
        var seen = Set<String>(), unique: [EntryItem] = []
        for entry in (store.document?.playlists ?? []).flatMap(\.entries) where seen.insert(entry.id).inserted { unique.append(entry) }
        let keys = await countKeys(for: unique)
        var titles: [String: String] = [:]
        for (entry, key) in zip(unique, keys) { if let key, titles[key] == nil { titles[key] = entry.title.isEmpty ? "（無題）" : entry.title } }
        func songs(_ value: Any?) -> [StatsSong] {
            (value as? [[String: Any]] ?? []).compactMap { row in
                guard let key = row["key"] as? String, let count = row["count"] as? Int else { return nil }
                return StatsSong(title: titles[key] ?? "（ライブラリにない曲）", count: count)
            }
        }
        let time = playTime.stats(months: 12)
        let months = (raw["months"] as? [[String: Any]] ?? []).compactMap { row -> StatsMonth? in
            guard let month = row["month"] as? String, let plays = row["plays"] as? Int else { return nil }
            return StatsMonth(month: month, plays: plays, seconds: time.byMonth[month] ?? 0)
        }
        return PlayStats(total: raw["total"] as? Int ?? 0, totalSeconds: time.totalSeconds, months: months, top: songs(raw["top"]), thisMonthTop: songs(raw["thisMonthTop"]))
    }

    /// 再生速度を変える（決められた値のなかから）。再生中なら、すぐ反映する。
    func setSpeed(_ value: Double) {
        let next = PlaybackSpeed.nearest(value)
        speed = next
        backend.speed = Float(next)
        PlaybackSpeed.store(next)
        refresh()
    }

    /// 検索（PC版と同じ共通の規則：全角半角・大小・ひらがな/カタカナを同一視、空白区切りのAND、所属リストの経路も対象。50件ごと）。
    func search(query: String, page: Int) async -> LibrarySearchResult? {
        let request: [String: Any] = ["text": store.currentText, "query": query, "page": page]
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let reply = try? await core.callAsync("Search", String(decoding: data, as: UTF8.self)),
              let result = try? JSONDecoder().decode(LibrarySearchResult.self, from: Data(reply.utf8)) else { return nil }
        return result
    }

    /// リスト内の検索（PC版の「リスト内を検索」と同じ共通の規則：子・孫の曲とリスト名も対象。一致した所までの階層を残す）。
    /// childIds は、画面に出ている子リストの順。子リストの並びを選んでいれば、孫から先も同じ並びにする（再生順の scopeArrangedIds と同じ）。
    /// 曲は、並べ替え・絞り込みを選んでいれば、その順。返せなかったときは nil。
    func listSearch(playlistId: String, query: String, childIds: [String]) async -> [ListSearchRow]? {
        var children: [String: [String]] = [:]
        if let order = listViews.view(for: playlistId)?.childSort, let document = store.document {
            for list in document.branch(playlistId) where list.childIds.count > 1 { children[list.id] = document.sortedChildren(of: list.id, by: order).map(\.id) }
        }
        children[playlistId] = childIds
        let ids = await scopeArrangedIds(playlistId)
        var request: [String: Any] = ["text": store.currentText, "playlistId": playlistId, "query": query, "children": children]
        if let ids { request["ids"] = ids }
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let reply = try? await core.callAsync("ListSearch", String(decoding: data, as: UTF8.self)),
              let result = try? JSONDecoder().decode(ListSearchReply.self, from: Data(reply.utf8)) else { return nil }
        return result.rows
    }
}

extension PlaybackEngine {
    /// 1つのリストと、その子・孫の曲のうち、2つ以上のリストにある曲の所在（登録曲ID → 所在）。規則は共通JS（Windows版と同じ）。
    func songPlaces(playlistId: String) async -> [String: [SongPlace]] {
        let request: [String: Any] = ["text": store.currentText, "playlistId": playlistId, "includeChildren": true]
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let reply = try? await core.callAsync("SongPlaces", String(decoding: data, as: UTF8.self)),
              let result = try? JSONDecoder().decode(SongPlacesReply.self, from: Data(reply.utf8)) else { return [:] }
        return result.entries
    }

    /// リストの親の名前（最上位から順）。最上位のリストは空。共有の子は、最初の親の経路。
    func parentNames(playlistId: String) async -> [String] {
        struct Reply: Decodable { struct Item: Decodable { let name: String }; var path: [Item]? }
        let request = ["text": store.currentText, "playlistId": playlistId]
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let reply = try? await core.callAsync("PlaylistPath", String(decoding: data, as: UTF8.self)),
              let result = try? JSONDecoder().decode(Reply.self, from: Data(reply.utf8)) else { return [] }
        return (result.path ?? []).dropLast().map(\.name)
    }
}
