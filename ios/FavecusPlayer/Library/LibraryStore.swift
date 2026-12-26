import Foundation

/// iPhone版のローカル保存（Windows版と同じv3のlibrary.json）。読み込みの判定と編集の規則はすべて共通JS（FavecusCore.LibraryOpen / LibraryApply）。
/// ここは「ファイルの読み書き」「新しいIDと時刻を渡す」「失敗したら保存しない・壊れた/未対応のファイルを上書きしない」だけを担う。
@MainActor
final class LibraryStore: ObservableObject {
    enum State: Equatable {
        case loading
        case ready
        /// 読み込めない／この版では扱えない。保存データは変更せず、書き込みも止める。
        case blocked(String)
    }

    struct UndoBanner: Identifiable {
        let id = UUID()
        let message: String
        let undo: @MainActor () -> Void
    }

    @Published private(set) var state: State = .loading
    @Published private(set) var document: LibraryDocument?
    @Published var notice: String?
    @Published private(set) var undoBanner: UndoBanner?
    private var undoDismissTask: Task<Void, Never>?
    /// 今回の起動で、壊れた・なくなったライブラリをバックアップから復元した（同期は、空の状態を他の端末へ反映しないよう止まる）。
    private(set) var restoredThisLaunch = false
    /// ライブラリが変わった通知（引数：同期自身の書き込みか）。同期が、利用者の編集だけで再実行を予約するために使う。
    var onChange: (@MainActor (Bool) -> Void)?
    /// 自動消去単語を利用者が変更した通知（同期の extras 再実行を予約する）。
    var onTitleWordsChange: (@MainActor () -> Void)?
    /// メディアの置き場にある実体のファイル名（再生できるローカル曲の判断に使う）。
    @Published private(set) var mediaFiles: Set<String> = []

    private let core: SharedCore?
    private let directory: URL
    private var text = ""
    private var chain: Task<Void, Never>?
    private var loading = false

    var fileURL: URL { directory.appendingPathComponent("library.json") }
    var backupURL: URL { directory.appendingPathComponent("library.json.bak") }
    var syncDirectory: URL { directory.appendingPathComponent("sync", isDirectory: true) }

    /// 同期を有効にする前の library.json を、別名で残す。
    func backupLibrary() throws -> String {
        let target = directory.appendingPathComponent("library.pre-sync-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8)).json")
        try FileManager.default.copyItem(at: fileURL, to: target)
        return target.lastPathComponent
    }

    /// 最近削除（削除したプレイリスト・曲を30日間保管する。端末内だけ）。
    let trash: TrashStore

    init(core: SharedCore?, directory: URL, startupError: String? = nil) {
        self.core = core
        self.directory = directory
        trash = TrashStore(directory: directory)
        if let startupError { state = .blocked(startupError) }
    }

    /// Application Support/FavecusPlayer（Documentsではなく、利用者が直接触る場所にしない）。
    static func defaultDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return base.appendingPathComponent("FavecusPlayer", isDirectory: true)
    }

    // MARK: 読み込み

    func load() async {
        guard let core, case .loading = state, !loading else { return }
        loading = true
        defer { loading = false }
        do {
            var fileText: String? = nil
            var readError: Error? = nil
            do { fileText = try readFile(fileURL) }
            catch { readError = error }
            var result: OpenResult
            if let readError {
                guard FileManager.default.fileExists(atPath: fileURL.path) else { throw readError }
                // UTF-8 デコード不能などファイル実体はあるが読めない破損も、.bak からの復元対象にする。
                result = OpenResult(status: "invalid", text: nil, message: "保存データを読み込めません：\(ErrorText.safe(readError))")
            } else {
                result = try await open(core, fileText)
            }
            var restored = false
            // 本体がない場合も、直前のバックアップがあれば先にそれを試す（Windows版のStore.Readと同じ順序）。
            // .bak が存在するのに壊れている・上位版の場合は無警告で空初期化せず停止して .bak を保護する（P1-3）。
            if result.status == "new", fileText == nil, FileManager.default.fileExists(atPath: backupURL.path) {
                guard let backup = try? readFile(backupURL) else {
                    state = .blocked("バックアップファイルを読み込めないため、保護のため停止しました。")
                    return
                }
                let fromBackup = try await open(core, backup)
                if fromBackup.status == "ok" {
                    result = fromBackup
                    restored = true
                    restoredThisLaunch = true
                    notice = "保存データが見つからなかったため、バックアップから復元しました。"
                } else {
                    state = .blocked(fromBackup.message ?? "バックアップファイルをこの版で読み込めないため、保護のため停止しました。")
                    return
                }
            }
            switch result.status {
            case "new", "ok":
                break
            case "invalid":
                // 壊れている：直前のバックアップを試す。元のファイルは別名で残す（削除・上書きしない）。
                if (fileText != nil || readError != nil), let backup = try? readFile(backupURL) {
                    let fromBackup = try await open(core, backup)
                    if fromBackup.status == "ok" {
                        try keepDamaged(fileURL)
                        result = fromBackup
                        restored = true
                        restoredThisLaunch = true
                        notice = "保存データを読み込めなかったため、バックアップから復元しました。"
                        break
                    }
                }
                state = .blocked(result.message ?? "保存データを読み込めません。")
                return
            default:
                state = .blocked(result.message ?? "この版では扱えない保存データです。")
                return
            }
            guard let loaded = result.text else {
                state = .blocked("保存データを読み込めません。")
                return
            }
            // ファイルがない（新規）か、バックアップから復元したときだけ書く。正常に読めたファイルは書き換えない。
            if result.status == "new" || restored { try persist(loaded) }
            try show(loaded)
            state = .ready
            cleanStaging()
        } catch {
            state = .blocked("保存データを読み込めません：\(ErrorText.safe(error))")
        }
    }

    // MARK: 取り込み・出力との連携

    /// 現在のライブラリ（共通JSが整えたJSON文字列）。取り込み・出力の入力に使う。
    var currentText: String { text }

    var isReady: Bool { if case .ready = state { return true } else { return false } }

    /// ローカル曲のメディアの置き場（Application Support配下）。バックアップ対象から外す（再取り込みできるため）。
    var mediaDirectory: URL { directory.appendingPathComponent("media", isDirectory: true) }

    func prepareMediaDirectory() throws {
        var url = mediaDirectory
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
    }

    /// 取り込みの結果で、ライブラリ全体を置き換える。取り込み準備中に保存データが変わっていたら、何も書かずに失敗する。
    /// 編集操作と同じ順番待ち（chain）に積む：実行中の編集の結果を、取り込みが上書きしたり、取り込みを編集が上書きしたりしない。
    func replaceLibrary(expecting base: String, with newText: String, bySync: Bool = false) async throws {
        let previous = chain
        let work = Task { () -> Result<Void, Error> in
            await previous?.value
            do { try self.replaceNow(expecting: base, with: newText, bySync: bySync); return .success(()) }
            catch { return .failure(error) }
        }
        chain = Task { _ = await work.value }
        try await work.value.get()
    }

    private func replaceNow(expecting base: String, with newText: String, bySync: Bool) throws {
        guard isReady else { throw ZipError.invalid("保存データを開けないため、取り込めません。") }
        guard text == base else { throw ZipError.invalid("読み取り後に保存データが変更されました。やり直します。") }
        // 先に表示用の読み取りを確認してから保存する（保存した後に失敗して、参照されるメディアを消すことがないように）。
        let decoded = try JSONDecoder().decode(LibraryDocument.self, from: Data(newText.utf8))
        try persist(newText)
        try show(newText, decoded: decoded, bySync: bySync)
    }

    /// 前回の取り込みが途中で終了して残った、自分のステージング（.import-*）を片付ける。
    func cleanStaging() {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: mediaDirectory.path) else { return }
        for name in names where name.hasPrefix(".import-") { try? FileManager.default.removeItem(at: mediaDirectory.appendingPathComponent(name)) }
    }

    // MARK: 編集

    /// 編集操作（共通JSの操作の辞書）を1つ適用して保存する。操作は積んだ順に処理する。
    func perform(_ action: [String: Any]) {
        let previous = chain
        chain = Task { [weak self] in
            await previous?.value
            await self?.run(action)
        }
    }

    /// 編集操作を1つ適用し、保存の成否を返す（成功後に後続処理を行う画面向け）。
    func performAsync(_ action: [String: Any]) async -> Bool {
        let previous = chain
        let task = Task { @MainActor [weak self] () -> Bool in
            await previous?.value
            guard let self else { return false }
            return await self.run(action)
        }
        chain = Task { _ = await task.value }
        return await task.value
    }

    /// URL差し替えを適用し、共通JS（videoAliases反映）が導出した旧・新SyncMediaKeyと旧キー残存有無を返す。
    func replaceURL(playlistId: String, entryId: String, url: String, applyAll: Bool = true, duration: Double? = nil) async -> ReplaceURLResult? {
        var action: [String: Any] = [
            "type": "replace-url",
            "playlistId": playlistId,
            "entryId": entryId,
            "url": url,
            "applyAll": applyAll
        ]
        if let duration, duration > 0 { action["duration"] = duration }
        let previous = chain
        let task = Task { @MainActor [weak self] () -> ReplaceURLResult? in
            await previous?.value
            guard let self else { return nil }
            return await self.runResult(action)?.replaced
        }
        chain = Task { _ = await task.value }
        return await task.value
    }

    /// 直前に積んだ操作がすべて終わるまで待つ（テスト・終了処理用）。
    func waitUntilIdle() async { await chain?.value }

    /// 最近削除から元に戻す。成功したときだけ、保管から外す（失敗したときは、保管を残し、理由を知らせる）。
    func restoreFromTrash(id: String) {
        restoreFromTrash(ids: [id], notifyAlert: true)
    }

    func restoreFromTrash(ids: [String], notifyAlert: Bool = false) {
        guard !ids.isEmpty else { return }
        let previous = chain
        chain = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            // まとめて外した曲は、1回の編集・保存で戻す（戻す順は共通JSが決める）
            let items = ids.compactMap { self.trash.item(id: $0) }
            guard let first = items.first else {
                self.notice = "この項目は、保管の期限が切れたか、なくなっています。"
                return
            }
            let before = self.presentIds()
            let action: [String: Any] = items.count == 1 ? ["type": "restore", "item": first] : ["type": "restore", "items": items]
            guard await self.run(action, recordUndo: false) else { return } // 理由は run が知らせる
            let after = self.presentIds()
            let restored = items.filter { item in
                guard let id = Self.trashedId(item) else { return false }
                return !before.contains(id) && after.contains(id)
            }
            self.trash.remove(ids: Set(restored.compactMap { $0["id"] as? String }))
            if restored.count < items.count {
                self.notice = "\(restored.count)件を元に戻しました。戻せなかった\(items.count - restored.count)件は「最近削除」に残っています。"
            } else if notifyAlert {
                self.notice = "元に戻しました。"
            }
        }
    }

    /// いまのライブラリにある、プレイリストと曲のID。
    private func presentIds() -> Set<String> {
        var ids = Set<String>()
        for list in document?.playlists ?? [] {
            ids.insert(list.id)
            for entry in list.entries { ids.insert(entry.id) }
        }
        return ids
    }

    /// 最近削除の項目が表す、曲またはプレイリストのID。
    private static func trashedId(_ item: [String: Any]) -> String? {
        let target = (item["entry"] ?? item["playlist"]) as? [String: Any]
        return target?["id"] as? String
    }

    func dismissUndoBanner() {
        undoDismissTask?.cancel()
        undoDismissTask = nil
        undoBanner = nil
    }

    func performUndo(_ banner: UndoBanner) {
        guard undoBanner?.id == banner.id else { return }
        dismissUndoBanner()
        banner.undo()
    }

    private func presentUndoBanner(message: String, undo: @escaping @MainActor () -> Void) {
        undoDismissTask?.cancel()
        let banner = UndoBanner(message: message, undo: undo)
        undoBanner = banner
        undoDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 7_000_000_000)
            guard !Task.isCancelled, let self, self.undoBanner?.id == banner.id else { return }
            self.undoBanner = nil
            self.undoDismissTask = nil
        }
    }

    private func performWithoutUndo(_ action: [String: Any], keepTrash: Bool = true) {
        let previous = chain
        chain = Task { [weak self] in
            await previous?.value
            _ = await self?.run(action, recordUndo: false, keepTrash: keepTrash)
        }
    }

    private func buildUndo(for action: [String: Any], before: LibraryDocument?, after: LibraryDocument, trashIds: [String]) -> (String, @MainActor () -> Void)? {
        guard let type = action["type"] as? String else { return nil }
        switch type {
        case "remove", "remove-many", "delete":
            guard !trashIds.isEmpty else { return nil }
            let message: String
            if type == "delete" { message = "プレイリストを削除しました" }
            else if trashIds.count > 1 { message = "\(trashIds.count)曲をリストから外しました" }
            else { message = "曲をリストから外しました" }
            return (message, { [weak self] in self?.restoreFromTrash(ids: trashIds, notifyAlert: false) })
        case "title":
            guard let pid = action["playlistId"] as? String, let eid = action["entryId"] as? String,
                  let prev = before?.playlist(pid)?.entries.first(where: { $0.id == eid })?.title else { return nil }
            return ("曲名を変更しました", { [weak self] in
                self?.performWithoutUndo(["type": "title", "playlistId": pid, "entryId": eid, "title": prev])
            })
        case "rename":
            guard let pid = action["playlistId"] as? String, let prev = before?.playlist(pid)?.name else { return nil }
            return ("「\(prev)」の名前を変更しました", { [weak self] in
                self?.performWithoutUndo(["type": "rename", "playlistId": pid, "name": prev])
            })
        case "reorder":
            guard let pid = action["playlistId"] as? String, let eid = action["entryId"] as? String,
                  let entries = before?.playlist(pid)?.entries,
                  let idx = entries.firstIndex(where: { $0.id == eid }), entries.count >= 2 else { return nil }
            let anchorId = idx > 0 ? entries[idx - 1].id : entries[1].id
            let afterFlag = idx > 0
            return ("曲の並び順を変更しました", { [weak self] in
                self?.performWithoutUndo(["type": "reorder", "playlistId": pid, "entryId": eid, "targetId": anchorId, "after": afterFlag])
            })
        case "playlist-reorder":
            guard let pid = action["playlistId"] as? String, let before else { return nil }
            let parentId = action["parentId"] as? String
            let siblings = parentId.flatMap { before.playlist($0)?.childIds } ?? before.rootPlaylistIds
            guard let idx = siblings.firstIndex(of: pid), siblings.count >= 2 else { return nil }
            let anchorId = idx > 0 ? siblings[idx - 1] : siblings[1]
            let afterFlag = idx > 0
            return ("プレイリストの並び順を変更しました", { [weak self] in
                var rev: [String: Any] = ["type": "playlist-reorder", "playlistId": pid, "targetId": anchorId, "after": afterFlag]
                if let parentId { rev["parentId"] = parentId }
                self?.performWithoutUndo(rev)
            })
        case "playlist-move":
            guard let pid = action["playlistId"] as? String, let before else { return nil }
            let parents = before.playlists.filter { $0.childIds.contains(pid) }.map(\.id)
            let wasRoot = before.rootPlaylistIds.contains(pid)
            // 複数親・ルート兼子の共有リストは単一 playlist-move で元構造を復元できないため Undo 対象外にする（P1-18）。
            guard parents.count <= 1, !(wasRoot && !parents.isEmpty) else { return nil }
            let prevParent = parents.first
            return ("プレイリストの階層を変更しました", { [weak self] in
                var rev: [String: Any] = ["type": "playlist-move", "playlistId": pid]
                if let prevParent { rev["parentId"] = prevParent }
                self?.performWithoutUndo(rev)
            })
        case "entries-transfer":
            guard (action["mode"] as? String) == "move",
                  let originId = action["playlistId"] as? String,
                  let destIds = action["destinationIds"] as? [String], !destIds.isEmpty,
                  let before else { return nil }
            let requestedIds = action["entryIds"] as? [String] ?? []
            let originBeforeEntries = before.playlist(originId)?.entries ?? []
            let movedEntries = requestedIds.compactMap { eid in originBeforeEntries.first { $0.id == eid } }
            var addedByDest: [(String, [String])] = []
            for destId in destIds where destId != originId {
                let beforeIds = Set((before.playlist(destId)?.entries ?? []).map(\.id))
                let added = (after.playlist(destId)?.entries ?? []).filter { !beforeIds.contains($0.id) }.map(\.id)
                if !added.isEmpty { addedByDest.append((destId, added)) }
            }
            // 重複スキップで新規追加されなかった曲は、移動先に既存する同一曲から copy で元リストへ戻す（P1-18）。
            let addedIdsInPrimary = Set(addedByDest.first?.1 ?? [])
            var copyBackByDest: [(String, [String])] = []
            for entry in movedEntries where !addedIdsInPrimary.contains(entry.id) {
                for destId in destIds where destId != originId {
                    if let match = (after.playlist(destId)?.entries ?? []).first(where: { candidate in
                        if entry.type == "local" {
                            return candidate.type == "local" && candidate.fileName == entry.fileName
                        }
                        return candidate.type == entry.type && candidate.videoId == entry.videoId && (candidate.part ?? 1) == (entry.part ?? 1)
                    }) {
                        if let idx = copyBackByDest.firstIndex(where: { $0.0 == destId }) {
                            copyBackByDest[idx].1.append(match.id)
                        } else {
                            copyBackByDest.append((destId, [match.id]))
                        }
                        break
                    }
                }
            }
            guard !addedByDest.isEmpty || !copyBackByDest.isEmpty else { return nil }
            let movedCount = requestedIds.isEmpty ? (addedByDest.first?.1.count ?? 0) : requestedIds.count
            return ("\(movedCount)曲を移動しました", { [weak self] in
                guard let self else { return }
                if let (primaryDest, primaryIds) = addedByDest.first {
                    self.performWithoutUndo(["type": "entries-transfer", "playlistId": primaryDest, "entryIds": primaryIds, "destinationIds": [originId], "mode": "move"])
                    for (extraDest, extraIds) in addedByDest.dropFirst() {
                        // 複数移動先の余分コピー解除はゴミ箱へ積まない（P1-18）。
                        self.performWithoutUndo(["type": "remove-many", "playlistId": extraDest, "entryIds": extraIds], keepTrash: false)
                    }
                }
                for (destId, dupIds) in copyBackByDest {
                    self.performWithoutUndo(["type": "entries-transfer", "playlistId": destId, "entryIds": dupIds, "destinationIds": [originId], "mode": "copy"])
                }
            })
        default:
            return nil
        }
    }

    /// 自動消去単語の更新（同期受信時は bySync=true・既存曲名は変えない。利用者編集時は既存曲名にも適用し同期を予約する）。
    func applyTitleCleanupWords(_ words: [String], updatedAt: Int, bySync: Bool = false, applyExisting: Bool = false) async {
        let previous = chain
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            let ok = await self.run(
                ["type": "title-cleanup-words", "words": words, "updatedAt": updatedAt, "applyExisting": applyExisting],
                bySync: bySync
            )
            if ok && !bySync { self.onTitleWordsChange?() }
        }
        chain = task
        await task.value
    }

    struct ReplaceURLResult: Decodable, Equatable {
        var oldKey: String?
        var newKey: String?
        var oldStillUsed: Bool
    }

    @discardableResult
    private func run(_ action: [String: Any], bySync: Bool = false, recordUndo: Bool = true, keepTrash: Bool = true) async -> Bool {
        await runResult(action, bySync: bySync, recordUndo: recordUndo, keepTrash: keepTrash) != nil
    }

    private func runResult(_ action: [String: Any], bySync: Bool = false, recordUndo: Bool = true, keepTrash: Bool = true) async -> ApplyResult? {
        guard let core, state == .ready else { return nil }
        let beforeDocument = document
        do {
            let request: [String: Any] = ["text": text, "action": action, "ids": Self.freshIds(count: Self.idsNeeded(for: action)), "now": Self.now(for: action), "keepTrash": keepTrash]
            let response = try await core.callAsync("LibraryApply", try Self.json(request))
            let result = try JSONDecoder().decode(ApplyResult.self, from: Data(response.utf8))
            if let message = result.error {
                notice = message
                return nil
            }
            guard let updated = result.text else {
                notice = "編集結果を取得できません。"
                return nil
            }
            let decoded = try JSONDecoder().decode(LibraryDocument.self, from: Data(updated.utf8))
            try persist(updated) // 保存できなければ、画面も更新しない
            try show(updated, decoded: decoded, bySync: bySync)
            // 削除は、保存に成功したあとに、最近削除へ保管する（複数の曲を外したときは、曲ごと）
            let beforeTrashIds = Set(trash.items.map(\.id))
            if let items = result.trashItems { trash.batch { for kept in items { trash.add(json: kept) } } } else if let kept = result.trash { trash.add(json: kept) }
            let addedTrashIds = trash.items.map(\.id).filter { !beforeTrashIds.contains($0) }
            if addedTrashIds.isEmpty, result.trash != nil || result.trashItems?.isEmpty == false {
                notice = "最近削除に保管できなかったため、この削除は元に戻せません。空き容量を確認してください。"
            }
            if !bySync && recordUndo, let (message, undo) = buildUndo(for: action, before: beforeDocument, after: decoded, trashIds: addedTrashIds) {
                presentUndoBanner(message: message, undo: undo)
            }
            return result
        } catch {
            notice = "保存できません：\(ErrorText.safe(error))"
            return nil
        }
    }

    // MARK: 共通JSの入出力

    private struct OpenResult: Decodable {
        var status: String
        var text: String?
        var message: String?
    }

    private struct ApplyResult: Decodable {
        var text: String?
        var error: String?
        /// 削除（プレイリスト・曲）のとき、最近削除へ保管する内容（JSON文字列）。`keepTrash` を渡したときだけ。
        var trash: String?
        /// 保管する内容のすべて（複数の曲を外したときは、曲ごと）。
        var trashItems: [String]?
        /// URL差し替え時の旧・新SyncMediaKey情報。
        var replaced: ReplaceURLResult?
    }

    private func open(_ core: SharedCore, _ fileText: String?) async throws -> OpenResult {
        var request: [String: Any] = ["ids": Self.freshIds(), "now": Self.now()]
        if let fileText { request["text"] = fileText }
        let response = try await core.callAsync("LibraryOpen", try Self.json(request))
        return try JSONDecoder().decode(OpenResult.self, from: Data(response.utf8))
    }

    private func show(_ newText: String, decoded: LibraryDocument? = nil, bySync: Bool = false) throws {
        let parsed = try decoded ?? JSONDecoder().decode(LibraryDocument.self, from: Data(newText.utf8))
        text = newText
        document = parsed
        let nextMedia = Self.listMedia(mediaDirectory)
        if mediaFiles != nextMedia { mediaFiles = nextMedia }
        onChange?(bySync)
    }

    /// ローカル曲のファイルだけが増えたとき（ライブラリは変わらない）、一覧と再生の対象へ反映する。
    func refreshMedia() {
        let next = Self.listMedia(mediaDirectory)
        guard mediaFiles != next else { return }
        mediaFiles = next
        let unchanged = document
        document = unchanged // 再生中のキューにも、再生できるようになった曲を入れる（監視している側へ知らせる）
    }

    nonisolated static func listMedia(_ directory: URL) -> Set<String> {
        Set(((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []).filter { !$0.hasPrefix(".") })
    }

    /// 新しいID（小文字。共通JSのID規則は小文字のみ）。操作1回に必要な数より十分多く渡す。
    nonisolated static func freshIds(count: Int = 16) -> [String] { (0..<max(1, count)).map { _ in UUID().uuidString.lowercased() } }

    /// 操作が使う、新しい識別番号の数（キューの保存・複数の曲の移動/追加・ゴミ箱復元時のmediaId再採番に応じて増やす）。
    nonisolated static func idsNeeded(for action: [String: Any]) -> Int {
        var needed = 16
        if let entries = action["entries"] as? [Any] { needed = max(needed, entries.count + 4) }
        if let ids = action["entryIds"] as? [Any], let destinations = action["destinationIds"] as? [Any] { needed = max(needed, ids.count * destinations.count + 4) }
        if (action["type"] as? String) == "restore" {
            let rawItems: [[String: Any]]
            if let many = action["items"] as? [[String: Any]] { rawItems = many }
            else if let single = action["item"] as? [String: Any] { rawItems = [single] }
            else { rawItems = [] }
            var count = 0
            for item in rawItems {
                if let lists = (item["subtree"] as? [[String: Any]]) ?? (item["playlists"] as? [[String: Any]]) {
                    count += lists.count + lists.reduce(0) { $0 + (($1["entries"] as? [Any])?.count ?? 0) }
                } else {
                    count += 1
                }
            }
            needed = max(needed, count + 16)
        }
        return min(needed, 20500)
    }

    nonisolated private static let isoFormatterLock = NSLock()
    nonisolated(unsafe) private static let isoFormatter = ISO8601DateFormatter()

    /// 操作の時刻。削除は、続けて外した順を最近削除で区別できるよう、ミリ秒まで付ける（PC版と同じ）。
    private static func now(for action: [String: Any]) -> String {
        guard let type = action["type"] as? String, ["remove", "remove-many", "delete"].contains(type) else { return now() }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: Date())
    }

    nonisolated static func now() -> String {
        isoFormatterLock.withLock { isoFormatter.string(from: Date()) }
    }

    static func json(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let value = String(data: data, encoding: .utf8) else { throw SharedCoreError.invalidResult("json") }
        return value
    }

    // MARK: ファイル

    private func readFile(_ url: URL) throws -> String? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let data = try Data(contentsOf: url)
        guard let value = String(data: data, encoding: .utf8) else { throw CocoaError(.fileReadInapplicableStringEncoding) }
        return value
    }

    /// 置換前の正常な内容を .bak に残してから、一時ファイル経由で原子的に置き換える。
    /// バックグラウンドの音声・ダウンロード（後の工程）から端末のロック中も読めるよう、初回ロック解除までの保護にする。
    private func persist(_ newText: String) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        if fm.fileExists(atPath: fileURL.path), !text.isEmpty {
            // 新しい複製を作ってから置き換える（複製に失敗しても、これまでの.bakを失わない）。
            let temporary = directory.appendingPathComponent("library.json.bak.tmp")
            try? fm.removeItem(at: temporary)
            try fm.copyItem(at: fileURL, to: temporary)
            if fm.fileExists(atPath: backupURL.path) { _ = try fm.replaceItemAt(backupURL, withItemAt: temporary) }
            else { try fm.moveItem(at: temporary, to: backupURL) }
        }
        try Data(newText.utf8).write(to: fileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    /// 壊れたファイルは別名で複製して残す（元の位置には、復元後に原子的に置き換えるまで残す）。名前は衝突しない。
    private func keepDamaged(_ url: URL) throws {
        let target = directory.appendingPathComponent("library.json.damaged-\(Int(Date().timeIntervalSince1970))-\(UUID().uuidString.prefix(8))")
        try FileManager.default.copyItem(at: url, to: target)
    }
}
