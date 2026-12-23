import Foundation
#if canImport(UIKit)
import UIKit
#endif

// 動画情報・サムネイル取得/一括再構築・メディアキー解決・ZIP同梱メディア取り込み・オンライン再生キャッシュ。
// 本体（DownloadService.swift）から分けたもの（動作は同じ）。
extension DownloadService {
    @MainActor
    private final class ArtworkRefreshCursor {
        var index = 0
        var done = 0
        var updated = 0
        var failed = 0
        var stoppedByLimit = false
    }

    @MainActor
    private final class LocalFrameCursor {
        var index = 0
    }

    /// 曲を追加するときの動画情報（曲名・長さ）。
    func videoInfo(url: String) async throws -> VideoInfo { try await bilibili.info(url: url) }

    /// 追加した動画のサムネイル（動画の特定の場面）を用意する。失敗しても曲の追加には影響しない。
    func fetchThumbnail(forVideoURL url: String, thumbnailURL: String?) async {
        guard let key = await key(for: EntryItem(id: "", title: "", type: "bilibili", fileName: nil, url: url)) else { return }
        await ensureFrame(key: key, url: url, coverURL: thumbnailURL)
    }

    /// 曲のサムネイルを用意する（表紙優先・PC版と統一）。
    /// ・未ダウンロード／音声のみ保存：高画質の表紙（pic）を取得（低解像度 videoshot 通信は行わない）。
    /// ・ダウンロード済み動画あり（条件A）：表紙が単色・暗転・未取得のときだけ動画ファイルから最良フレームを採用し、スマートクロップ焦点を算出。
    /// 戻り値：制限（ログイン要・混雑など）が出て、続けて要求してはいけないとき true。
    @discardableResult
    func ensureFrame(key: String, url: String, coverURL: String?) async -> Bool {
        guard let artwork else { return false }
        if artwork.isVideoArtworkReady(for: key), artwork.hasCover(for: key) { return false }
        let savedVideo = savedFile(key: key, kind: "video")
        if savedVideo == nil, artwork.hasCover(for: key) { return false }
        // 取得に失敗した動画は、60秒のあいだ同じ要求を繰り返さない
        if let failedAt = frameFailures[key], Date().timeIntervalSince(failedAt) < 60 { return false }
        var resolvedCover = coverURL
        if !artwork.hasCover(for: key), resolvedCover == nil {
            do {
                resolvedCover = try await bilibili.info(url: url).thumbnailURL
            } catch {
                if (error as? BilibiliError)?.stopBatch == true { return true }
            }
        }
        if let file = savedVideo {
            await artwork.prepareForDownloadedVideo(file: file, key: key, coverURL: resolvedCover)
        } else {
            await artwork.fetch(key: key, urlString: resolvedCover)
        }
        if !artwork.hasImage(for: key) { frameFailures[key] = Date() }
        return false
    }

    /// このリストの曲のサムネイルを、順に取得する（1秒ずつ間隔をあけ、制限が出たら止める。利用者が押したときだけ）。
    func ensureFrames(entries: [EntryItem]) async {
        guard let artwork, framesTask == nil, artworkRefreshTask == nil else { return } // 実行中は、重ねて始めない
        framesTask = Task {}
        defer { framesTask = nil }
        for entry in entries where entry.type == "bilibili" {
            if Task.isCancelled { return }
            guard let url = entry.url, let key = entryKeys[entry.id] else { continue }
            let savedVideo = savedFile(key: key, kind: "video")
            if savedVideo == nil, artwork.hasCover(for: key) { continue }
            if savedVideo != nil, artwork.isVideoArtworkReady(for: key) { continue }
            if await ensureFrame(key: key, url: url, coverURL: nil) {
                message = "サムネイルの取得を止めました：Bilibiliから制限の応答がありました。時間を置いてください。"
                return
            }
            if Task.isCancelled { return }
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            if Task.isCancelled { return }
        }
    }

    /// ライブラリ全曲のサムネイルを更新する。
    /// clearExisting == true のときは、旧低画質画像（frames/ を含む）と既存キャッシュをすべて削除してから全曲を最新画質（最大1920px）で再取得・再生成する。
    /// clearExisting == false のときは、既存の新規サムネイルを保ったまま未取得分だけを補完する。
    func rebuildAllArtwork(entries: [EntryItem], mediaDirectory: URL, clearExisting: Bool, scope: Set<String>? = nil) {
        guard let artwork, artworkRefreshTask == nil, framesTask == nil else { return }
        localFrameTask?.cancel()
        localFrameTask = nil
        artworkRefresh = ArtworkRefreshState(
            isRunning: true,
            done: 0,
            total: 0,
            updated: 0,
            failed: 0,
            currentTitle: clearExisting ? "古いサムネイルを削除しています…" : "対象を確認しています…",
            statusMessage: nil
        )
        artworkRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.artworkRefreshTask = nil }
            if clearExisting && scope == nil {
                await self.cancelAllArtworkPosts()
                _ = artwork.clearAll()
            }
            self.frameFailures.removeAll()
            let computedKeys = await self.refreshKeys(entries: entries)
            guard !Task.isCancelled else {
                self.artworkRefresh = ArtworkRefreshState(
                    isRunning: false,
                    done: 0,
                    total: 0,
                    updated: 0,
                    failed: 0,
                    currentTitle: "",
                    statusMessage: "サムネイルの更新を中止しました。"
                )
                return
            }

            // 同一動画・同一ローカルファイルは重複処理しない
            var seenKeys = Set<String>()
            var targets: [(key: String, entry: EntryItem)] = []
            for entry in entries {
                if let scope, !scope.contains(entry.id) { continue }
                if entry.type == "bilibili", entry.url != nil, let key = computedKeys[entry.id], seenKeys.insert(key).inserted {
                    if !clearExisting {
                        let savedVideo = self.savedFile(key: key, kind: "video")
                        if savedVideo == nil, artwork.hasCover(for: key) { continue }
                        if savedVideo != nil, artwork.isVideoArtworkReady(for: key) { continue }
                    }
                    targets.append((key, entry))
                } else if entry.type == "local", let name = entry.fileName {
                    let key = "local:" + name
                    guard seenKeys.insert(key).inserted else { continue }
                    let file = mediaDirectory.appendingPathComponent(name)
                    guard FileManager.default.fileExists(atPath: file.path) else { continue }
                    if !clearExisting, artwork.isVideoArtworkReady(for: key) || artwork.knownWithoutFrame(key) { continue }
                    targets.append((key, entry))
                }
            }

            guard !targets.isEmpty else {
                self.artworkRefresh = ArtworkRefreshState(
                    isRunning: false,
                    done: 0,
                    total: 0,
                    updated: 0,
                    failed: 0,
                    currentTitle: "",
                    statusMessage: clearExisting
                        ? "古いサムネイルを削除しました。更新対象の曲はありません。"
                        : "すべての曲のサムネイルが取得済みです。"
                )
                return
            }

            let total = targets.count
            self.artworkRefresh = ArtworkRefreshState(isRunning: true, done: 0, total: total, updated: 0, failed: 0, currentTitle: "", statusMessage: nil)

            let cursor = ArtworkRefreshCursor()
            // ローカル動画・保存済みのみは4並列、Bilibili API 通信を伴う場合は安全に3並列で処理する。
            let needsRemote = targets.contains { $0.entry.type == "bilibili" && !artwork.hasCover(for: $0.key) }
            let workerCount = min(needsRemote ? 3 : 4, targets.count)

            let workers: [Task<Void, Never>] = (0..<workerCount).map { _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    while !Task.isCancelled && !cursor.stoppedByLimit {
                        guard cursor.index < targets.count else { break }
                        let item = targets[cursor.index]
                        cursor.index += 1
                        if clearExisting && scope != nil { await artwork.clearArtwork(for: item.key) }
                        if Task.isCancelled || cursor.stoppedByLimit { break }
                        let title = item.entry.title.isEmpty ? "（無題）" : item.entry.title
                        self.artworkRefresh = ArtworkRefreshState(isRunning: true, done: cursor.done, total: total, updated: cursor.updated, failed: cursor.failed, currentTitle: title, statusMessage: nil)

                        if item.entry.type == "local", let name = item.entry.fileName {
                            let file = mediaDirectory.appendingPathComponent(name)
                            if await artwork.makeFrame(fromFile: file, key: item.key, force: clearExisting) {
                                cursor.updated += 1
                            } else if !artwork.knownWithoutFrame(item.key) {
                                cursor.failed += 1
                            }
                            cursor.done += 1
                            self.artworkRefresh = ArtworkRefreshState(isRunning: true, done: cursor.done, total: total, updated: cursor.updated, failed: cursor.failed, currentTitle: title, statusMessage: nil)
                        } else if let url = item.entry.url {
                            let savedVideo = self.savedFile(key: item.key, kind: "video")
                            var resolvedCover: String?
                            var requestedAPI = false
                            if !artwork.hasCover(for: item.key) {
                                requestedAPI = true
                                do {
                                    resolvedCover = try await self.bilibili.info(url: url).thumbnailURL
                                } catch {
                                    if (error as? BilibiliError)?.stopBatch == true {
                                        cursor.stoppedByLimit = true
                                        break
                                    }
                                }
                            }
                            if Task.isCancelled || cursor.stoppedByLimit { break }
                            if let file = savedVideo {
                                await artwork.prepareForDownloadedVideo(file: file, key: item.key, coverURL: resolvedCover)
                            } else {
                                await artwork.fetch(key: item.key, urlString: resolvedCover)
                            }
                            if artwork.hasCover(for: item.key) || artwork.hasVideoFrame(for: item.key) {
                                cursor.updated += 1
                            } else {
                                cursor.failed += 1
                            }
                            cursor.done += 1
                            self.artworkRefresh = ArtworkRefreshState(isRunning: true, done: cursor.done, total: total, updated: cursor.updated, failed: cursor.failed, currentTitle: title, statusMessage: nil)
                            if requestedAPI, cursor.index < targets.count, !Task.isCancelled, !cursor.stoppedByLimit, self.artworkRefreshIntervalNanoseconds > 0 {
                                try? await Task.sleep(nanoseconds: self.artworkRefreshIntervalNanoseconds)
                            }
                        }
                    }
                }
            }
            await withTaskCancellationHandler {
                for worker in workers {
                    await worker.value
                }
            } onCancel: {
                for worker in workers { worker.cancel() }
            }

            let done = cursor.done
            let updated = cursor.updated
            let failed = cursor.failed
            let stoppedByLimit = cursor.stoppedByLimit

            let status: String
            if Task.isCancelled {
                status = "サムネイルの更新を中止しました（\(updated)件更新済み）。「未取得のサムネイルのみ取得」から続きを再開できます。"
            } else if stoppedByLimit {
                status = "Bilibiliから制限の応答があったため停止しました（\(updated)件更新済み）。時間を置いて「未取得のサムネイルのみ取得」から続きを再開してください。"
            } else if failed > 0 {
                status = "サムネイルの更新が完了しました（\(updated)件更新・\(failed)件未取得）。"
            } else {
                status = "サムネイルの更新が完了しました（\(updated)件更新）。"
            }
            self.artworkRefresh = ArtworkRefreshState(
                isRunning: false,
                done: done,
                total: total,
                updated: updated,
                failed: failed,
                currentTitle: "",
                statusMessage: status
            )
        }
    }

    /// 実行中の全曲サムネイル更新を中止する（それまでに更新された画像は残る）。
    func cancelArtworkRefresh() {
        artworkRefreshTask?.cancel()
    }

    /// ローカルの動画ファイルのサムネイル（目標の場面）を最大4並列で作成する。映像のないファイル（音声だけ）は調べ直さない。
    func ensureLocalFrames(entries: [EntryItem], mediaDirectory: URL) {
        guard let artwork else { return }
        localFrameTask?.cancel()
        let targets = entries.filter { $0.type == "local" && $0.fileName != nil }
        guard !targets.isEmpty else { return }
        localFrameTask = Task { @MainActor in
            let cursor = LocalFrameCursor()
            let workerCount = min(4, targets.count)
            let workers: [Task<Void, Never>] = (0..<workerCount).map { _ in
                Task { @MainActor in
                    while !Task.isCancelled {
                        guard cursor.index < targets.count else { break }
                        let entry = targets[cursor.index]
                        cursor.index += 1
                        guard let name = entry.fileName else { continue }
                        let key = "local:" + name
                        let file = mediaDirectory.appendingPathComponent(name)
                        if artwork.isVideoArtworkReady(for: key) || artwork.knownWithoutFrame(key) || !FileManager.default.fileExists(atPath: file.path) { continue }
                        _ = await artwork.makeFrame(fromFile: file, key: key)
                    }
                }
            }
            await withTaskCancellationHandler {
                for worker in workers {
                    await worker.value
                }
            } onCancel: {
                for worker in workers { worker.cancel() }
            }
        }
    }

    /// 保存済みの動画ファイル（再生画面の「動画」表示）。
    func savedVideoFile(for entry: EntryItem) async -> URL? {
        guard let key = await key(for: entry) else { return nil }
        return savedFile(key: key, kind: "video")
    }

    func cachedSyncKey(for entry: EntryItem) -> String? {
        entry.type == "bilibili" ? entryKeys[entry.id] : nil
    }

    /// 曲の同期用メディアキー（再生回数の台帳のキー）。MediaProvider。
    func syncKeys(for entries: [EntryItem]) async -> [String?] {
        let keys = await mediaKeys(forURLs: entries.map { $0.url ?? "" })
        return zip(entries, keys).map { entry, key in entry.type == "bilibili" && entry.url != nil ? key : nil }
    }

    /// 動画のURLの一覧に対する同期用メディアキー（共通JS）。求められないURLはnil。
    func mediaKeys(forURLs urls: [String]) async -> [String?] {
        guard !urls.isEmpty else { return [] }
        do {
            let request = String(decoding: try JSONSerialization.data(withJSONObject: ["entries": urls.map { ["url": $0] }, "aliases": currentAliases()]), as: UTF8.self)
            guard let response = try JSONSerialization.jsonObject(with: Data(try await core.callAsync("MediaKeys", request).utf8)) as? [String: Any], let keys = response["keys"] as? [Any], keys.count == urls.count else { return urls.map { _ in nil } }
            return keys.map { $0 as? String }
        } catch { return urls.map { _ in nil } }
    }

    /// ZIPに同梱された保存済みの動画・音声を取り込む：ライブラリにある曲（取り込んだ曲・すでにあって保存のない曲）の分だけ。
    /// 端末内へ取り出して再生できるか確かめ、保存先へ移してから、記録（完了）を保存する。読み取れないものは取り込まず、数えて知らせる。
    func importDownloaded(from zipURL: URL, records: [ImportDownload], entries: [EntryItem]) async -> (imported: Int, failed: Int) {
        guard started else { return (0, records.count) }
        // 取り込み中に .onChange(of: store.document) の別 refreshKeys が世代を進めても、ここで計算したキー自体を直接照合に使う。
        let computed = await refreshKeys(entries: entries)
        let wanted = Set(computed.values)
        var allURLs: [String] = []
        var candidateIndices: [[Int]] = []
        for record in records {
            var indices: [Int] = []
            var seenURL = Set<String>()
            for candidate in [record.url] + record.aliases where !candidate.isEmpty && seenURL.insert(candidate).inserted {
                indices.append(allURLs.count)
                allURLs.append(candidate)
            }
            candidateIndices.append(indices)
        }
        let resolvedKeys = await mediaKeys(forURLs: allURLs)
        var imported = 0, failed = 0
        let archive: ZipArchive
        do {
            archive = try await Task.detached { try ZipArchive(source: try FileSource(url: zipURL)) }.value
        } catch {
            return (0, records.count)
        }
        nonisolated(unsafe) let sharedArchive = archive
        for (record, indices) in zip(records, candidateIndices) {
            guard let key = indices.compactMap({ resolvedKeys[$0] }).first(where: { wanted.contains($0) }) else { continue }
            if covered(key: key, kind: record.kind) { continue }
            let staging = directory.appendingPathComponent(".dl-import-" + UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: staging) }
            do {
                try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
                try Self.ensureSpace(for: record.bytes, at: directory)
                let name = UUID().uuidString.lowercased() + (record.kind == "video" ? ".mp4" : ".m4a")
                let staged = staging.appendingPathComponent(name)
                let media = record.media
                try await Task.detached {
                    try sharedArchive.extract(media, to: staged)
                }.value
                let duration = try await MediaProcessor.validate(file: staged, needsVideo: record.kind == "video", expectedDuration: record.duration)
                let meanDb = await VolumeLeveling.meanDb(of: staged)
                // 取り出している間に、同じ曲の保存が始まった・終わった場合は、重ねて記録しない
                if covered(key: key, kind: record.kind) { continue }
                let destination = directory.appendingPathComponent(name)
                try FileManager.default.moveItem(at: staged, to: destination)
                if let meanDb { LoudnessCache.shared.store(destination, meanDb: meanDb) }
                var saved = DeviceMediaRecord(key: key, kind: record.kind, state: .completed)
                saved.fileName = name
                saved.quality = record.height
                saved.duration = duration
                saved.bytes = record.bytes
                if record.kind == "video" { saved.codec = await MediaProcessor.videoCodec(of: destination) }
                if record.kind == "video", let artwork {
                    let length = record.duration
                    enqueueArtworkPost { await artwork.prepareForDownloadedVideo(file: destination, key: key, duration: length) }
                }
                if await save(saved) { imported += 1 } else { try? FileManager.default.removeItem(at: destination); failed += 1 }
            } catch { failed += 1 }
        }
        return (imported, failed)
    }

    /// 一覧の曲のキーを、共通JSで1回にまとめて求める。
    @discardableResult
    func refreshKeys(entries: [EntryItem]) async -> [String: String] {
        refreshKeysGeneration += 1
        let mine = refreshKeysGeneration
        // ローカルのファイルの曲：サムネイル用のキー（ファイル名）。Bilibiliの曲は、共通JSのメディアキー
        var locals: [String: String] = [:]
        for entry in entries where entry.type == "local" { if let name = entry.fileName { locals[entry.id] = "local:" + name } }
        let targets = entries.filter { $0.type == "bilibili" && $0.url != nil }
        guard !targets.isEmpty else { if entryKeys != locals { entryKeys = locals }; return locals }
        do {
            let request = String(decoding: try JSONSerialization.data(withJSONObject: ["entries": targets.map { ["url": $0.url ?? ""] }, "aliases": currentAliases()]), as: UTF8.self)
            guard let response = try JSONSerialization.jsonObject(with: Data(try await core.callAsync("MediaKeys", request).utf8)) as? [String: Any], let keys = response["keys"] as? [Any], keys.count == targets.count else { return entryKeys }
            var result = locals
            for (entry, key) in zip(targets, keys) { if let key = key as? String { result[entry.id] = key } }
            if mine == refreshKeysGeneration, result != entryKeys { entryKeys = result }
            return result
        } catch { return entryKeys }
    }

    // MARK: オンライン再生

    /// 再生に使う音声ファイル。保存済みならそれ、なければ一時ファイルへ取得する（オンライン再生）。同じ曲の取得が重なったら、1つにまとめる。取得できなければ、理由つきで失敗する（再試行や回避はしない）。
    /// 音声を保存していなくても、動画を保存済みなら、その音声を使う（動画だけを保存した曲が、オフラインで再生できないのを防ぐ）。
    func playableFile(for entry: EntryItem) async throws -> URL {
        guard let key = await key(for: entry), let url = entry.url else { throw DownloadError.message("この曲の情報を確認できません。") }
        if let saved = savedFile(key: key) ?? savedFile(key: key, kind: "video") { return saved }
        if let existing = fetching[key] { return try await existing.value }
        let task = Task { try await self.fetchOnline(key: key, url: url) }
        fetching[key] = task
        defer { fetching[key] = nil }
        let file = try await task.value
        served = Array((served.filter { $0 != file } + [file]).suffix(3))
        return file
    }

    private func fetchOnline(key: String, url: String) async throws -> URL {
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        let name = key.replacingOccurrences(of: ":", with: "_") + ".m4a"
        let cached = cacheDirectory.appendingPathComponent(name)
        if FileManager.default.fileExists(atPath: cached.path), (try? await MediaProcessor.validate(file: cached, needsVideo: false, expectedDuration: 0)) != nil {
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cached.path)
            return cached
        }
        let staging = cacheDirectory.appendingPathComponent(".dl-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let media = try await bilibili.resolve(url: url, kind: "audio")
        Task { if await self.ensureFrame(key: key, url: url, coverURL: media.thumbnailURL) { self.batchStopped = true } }
        try Self.ensureSpace(for: Int64(media.streams.reduce(0) { $0 + $1.size }), at: cacheDirectory)
        let files = try await downloader.download(streams: media.streams, into: staging) { _ in }
        guard let first = files.first else { throw DownloadError.message("配信先から取得できません。") }
        let output = staging.appendingPathComponent(name)
        _ = try await MediaProcessor.finalizeAudio(input: first, output: output, expectedDuration: media.duration)
        // 再生中のファイルを置き換えない：再生に渡している最中の名前とぶつかる場合は別名へ移して壊れたキャッシュを返さない
        var destination = cached
        if FileManager.default.fileExists(atPath: cached.path) {
            if served.contains(cached) {
                destination = cacheDirectory.appendingPathComponent(key.replacingOccurrences(of: ":", with: "_") + "-\(UUID().uuidString.prefix(8)).m4a")
            } else {
                try? FileManager.default.removeItem(at: cached)
            }
        }
        try FileManager.default.moveItem(at: output, to: destination)
        trimCache(keeping: [destination] + served)
        return destination
    }

    /// 大量ダウンロード完了時のサムネイル後処理を最大3並列の有界キューで高速かつ安全に消化する。
    func enqueueArtworkPost(_ work: @escaping @MainActor () async -> Void) {
        artworkPostQueue.append(work)
        pumpArtworkPosts()
    }

    private func pumpArtworkPosts() {
        while artworkPostTasks.count < maxConcurrentArtworkPosts, !artworkPostQueue.isEmpty {
            let work = artworkPostQueue.removeFirst()
            let id = UUID()
            let task = Task { @MainActor [weak self] in
                await work()
                guard let self else { return }
                self.artworkPostTasks.removeValue(forKey: id)
                self.pumpArtworkPosts()
            }
            artworkPostTasks[id] = task
        }
    }

    func cancelAllArtworkPosts() async {
        artworkPostQueue.removeAll()
        let running = Array(artworkPostTasks.values)
        for task in running { task.cancel() }
        for task in running { await task.value }
        artworkPostTasks.removeAll()
    }

    /// 一時ファイルが上限を超えたら、古いものから消す（いま取得したもの・直近に再生へ渡したものは消さない。自分のキャッシュだけ）。
    private func trimCache(keeping: [URL]) {
        let cacheDir = cacheDirectory
        let keep = Set(keeping)
        let limit = Self.cacheLimit
        Task.detached(priority: .utility) {
            let manager = FileManager.default
            guard let names = try? manager.contentsOfDirectory(atPath: cacheDir.path) else { return }
            var items: [(url: URL, date: Date, size: Int64)] = names.filter { !$0.hasPrefix(".") }.compactMap { name in
                let url = cacheDir.appendingPathComponent(name)
                guard let attributes = try? manager.attributesOfItem(atPath: url.path) else { return nil }
                return (url, (attributes[.modificationDate] as? Date) ?? .distantPast, (attributes[.size] as? NSNumber)?.int64Value ?? 0)
            }
            items.sort { $0.date < $1.date }
            var total = items.reduce(0) { $0 + $1.size }
            for item in items where total > limit && !keep.contains(item.url) {
                try? manager.removeItem(at: item.url)
                total -= item.size
            }
        }
    }
}
