import AVFoundation
import Combine
import Foundation
import UIKit

// 終了・失敗時のフォールバック・音量平均化・前回位置の保存と復元・定期観測・システム再生表示連携。
// 本体（PlaybackEngine.swift）から分けたもの（動作は同じ）。
extension PlaybackEngine {
    /// ログイン要・リスク制御・混雑のような、続けても同じ結果になる失敗は、止めて知らせる。それ以外は、その曲を飛ばす。
    func onlineFailed(_ error: Error) {
        if let known = error as? BilibiliError, known.stopBatch {
            message = known.description
            stop()
            return
        }
        // 配信先の拒否・通信できない状態も、続けて他の曲を要求せずに止める（曲数ぶんの要求を連続して送らない）。
        if (error as? DownloadError)?.isRefusal == true || error is URLError {
            message = ErrorText.safe(error)
            stop()
            return
        }
        failed(ErrorText.safe(error))
    }

    func ended() {
        guard current != nil else { return }
        let mine = generation
        let session = loadedSession
        failureStreak = 0
        let duration = self.duration, rate = self.speed
        let beginTask = countsBeginTask
        let endedTask: Task<Void, Never>? = counts.map { counts in
            // 短い曲は、終わりまで聞いたときに数える（PlayBegin の完了を待ってから observe し、世代ガードで別曲混入を防ぐ）
            Task { [weak self] in
                await beginTask?.value
                guard let self, mine == self.generation, session == self.loadedSession, session == self.playSession else { return }
                await counts.observe(position: duration, duration: duration, paused: false, ended: true, playbackRate: rate)
            }
        }
        playTime.observe(position: duration, paused: true, rate: speed)
        playTime.flush()
        if sleepTimer.consumeEndOfSong() { // 「この曲の終わりまで」：次の曲へ進まず、ここで止める
            endedAtTail = true
            cancelPiPContinuation()
            backend.pause()
            refresh()
            return
        }
        Task {
            await endedTask?.value
            guard mine == self.generation, session == self.loadedSession, session == self.playSession else { return }
            await advance(direction: 1, automatic: true)
        }
    }

    /// 読み込み・再生に失敗した曲は飛ばす。続けて失敗したら（再生できる曲がない）、無限に回らず止める。
    func failed(_ reason: String) {
        guard current != nil else { return } // 止めたあとに届いた古い失敗は無視する
        // 動画を映しているときの失敗は、次の曲へ送らず、音声に戻す
        if videoMode, let audio = audioFile {
            let resume = position > 0 ? position : (videoFallbackPosition ?? 0)
            videoFallbackPosition = nil
            levelingGeneration += 1
            videoMode = false
            videoAvailable = false
            videoFile = nil
            prefersVideo = false // 動画を再生できなかったので、続けて動画へ切り替えない
            backend.load(url: audio)
            loadedFile = audio
            applyLeveling(file: audio, generation: generation)
            if resume > 0 { backend.seek(to: resume) }
            system?.activate()
            backend.play()
            message = "動画を再生できませんでした。音声に戻しました。"
            refresh()
            if position == 0, resume > 0 { position = resume }
            return
        }
        failureStreak += 1
        let scopeCount = scope.map { entriesInScope($0).filter(canPlay).count } ?? playableIds().count
        guard failureStreak <= max(3, scopeCount) else {
            message = "再生できる曲がありません：\(reason)"
            failureStreak = 0
            stop()
            return
        }
        message = "再生できない曲を飛ばしました：\(reason)"
        // 1曲リピートでも、壊れた曲を繰り返さず次へ進む（automaticにしない）。
        Task { await advance(direction: 1, automatic: false) }
    }

    /// 曲の音量を揃える：測ったことがあれば、すぐ倍率を反映する。なければ、いったん等倍で再生し、測り終えたら反映する（初めての曲だけ、数秒かかる）。
    func applyLeveling(file: URL, generation mine: Int) {
        levelingTask?.cancel()
        levelingTask = nil
        guard UserDefaults.standard.object(forKey: "volumeLeveling") as? Bool ?? true else { backend.gain = 1; return }
        if let cached = loudness.cachedGain(file) { backend.gain = Float(cached); return }
        backend.gain = 1
        // 保存曲は保存時・起動後に測る（再生時は記録を読むだけ）。
        if let downloads = provider as? DownloadService,
           file.deletingLastPathComponent().standardizedFileURL.path == downloads.directory.standardizedFileURL.path { return }
        let levelGen = levelingGeneration
        levelingTask = Task { [weak self] in
            guard let meanDb = await VolumeLeveling.meanDb(of: file), let self, !Task.isCancelled else { return }
            self.loudness.store(file, meanDb: meanDb)
            if mine == self.generation, levelGen == self.levelingGeneration, UserDefaults.standard.object(forKey: "volumeLeveling") as? Bool ?? true { self.backend.gain = Float(VolumeLeveling.gain(meanDb: meanDb)) }
        }
    }

    /// 前回の続きから再生のために、いまの曲・位置を保存する（約10秒ごと・一時停止の瞬間。保存の間隔は ResumeStore が管理）。
    func saveResume() {
        guard let resumeStore, let current, !isPreparing, !restoredPending else { return }
        resumeStore.observe(ResumeRecord(entryId: current.entryId, playlistId: current.playlistId, scope: (scope?.hasPrefix("auto:") == true ? "*" : scope) ?? "*", position: position, duration: duration), paused: !isPlaying)
    }

    /// アプリが背面へ移るとき・終了するときに、保存を確定する。
    func flushResume() {
        resumeStore?.flush()
        playTime.flush()
    }

    /// 起動後、前回の曲を、一時停止の状態で表示する（読み込まず、鳴らさない）。ライブラリの読み込みのあとに呼ぶ。
    func restoreLast() {
        guard current == nil, let record = resumeStore?.get(), let target = entry(record.entryId), canPlay(target) else { return }
        current = NowPlaying(entryId: record.entryId, playlistId: record.playlistId, title: target.title.isEmpty ? "（無題）" : target.title)
        scope = record.scope
        position = record.position
        duration = record.duration
        isPlaying = false
        restoredPending = true
        restoredQueuePrepared = false
        endedAtTail = false
    }

    /// 表示だけの前回の曲を、実際に読み込んで再生する（保存した位置から。fromStart なら頭から）。
    func playRestored(fromStart: Bool) async {
        guard restoredPending, let current else { return }
        let targetId = current.entryId
        let start = fromStart ? 0 : position
        let token = UUID()
        resumeSeek = start > 0 ? (id: targetId, position: start, token: token) : nil
        defer { if resumeSeek?.token == token { resumeSeek = nil } }
        if restoredQueuePrepared {
            failureStreak = 0
            await load(id: current.entryId, playlistId: current.playlistId)
        } else {
            await play(entryId: current.entryId, scope: scope ?? "*", keepResumeSeek: true)
        }
    }

    /// 表示だけの前回の曲を基準に、再生キューだけを作る（次の曲へ進む・キュー追加のため。再生自体はまだ始めない）。
    func prepareRestoredQueue() async {
        if let existing = restoredQueueTask { await existing.value; return }
        guard restoredPending, !restoredQueuePrepared, let current else { return }
        let task = Task { @MainActor in
            let mine = generation
            let restoreScope = scope ?? "*"
            var entryIds = await scopeArrangedIds(restoreScope)
            guard mine == generation, restoredPending, self.current?.entryId == current.entryId else { return }
            if let ids = entryIds, !ids.contains(current.entryId) { entryIds = [current.entryId] + ids }
            guard let result = await startQueue(entryId: current.entryId, scope: restoreScope, entryIds: entryIds),
                  mine == generation, restoredPending, self.current?.entryId == current.entryId, result.id == current.entryId else { return }
            scopeEntryIds = entryIds
            restoredQueuePrepared = true
            self.current = NowPlaying(entryId: current.entryId, playlistId: result.playlistId ?? current.playlistId, title: current.title)
        }
        restoredQueueTask = task
        await task.value
        restoredQueueTask = nil
    }

    func tick() {
        refresh()
        saveResume()
        if isPlaying && position > 0.5 {
            failureStreak = 0 // 実際に再生できたら、失敗の連続を数え直す
            videoFallbackPosition = nil
        }
        if current != nil, !isPreparing {
            playTime.observe(position: position, paused: !isPlaying, rate: speed)
        }
        if let counts, current != nil, !isPreparing {
            let mine = generation
            let session = loadedSession
            let position = self.position, duration = self.duration, paused = !isPlaying, rate = self.speed
            let beginTask = self.countsBeginTask
            Task { [weak self] in
                await beginTask?.value
                guard let self, mine == self.generation, session == self.loadedSession, session == self.playSession else { return }
                await counts.observe(position: position, duration: duration, paused: paused, playbackRate: rate)
            }
        }
    }

    /// 曲の所在（ホームから、再生中の曲があるリストまでの階層）。規則は共通JS（Windows版の「再生中」の経路と同じ。再生範囲を通る経路を優先）。見つからなければ空。
    struct LocationItem: Equatable, Identifiable {
        let id: String
        let name: String
    }

    func location() async -> [LocationItem] {
        guard let current else { return [] }
        struct Reply: Decodable { struct Item: Decodable { let id: String; let name: String }; var path: [Item]? }
        do {
            let request = ["text": store.currentText, "playlistId": current.playlistId, "scope": scope ?? "*"]
            let text = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
            let reply = try JSONDecoder().decode(Reply.self, from: Data(try await core.callAsync("PlaylistPath", text).utf8))
            return (reply.path ?? []).map { LocationItem(id: $0.id, name: $0.name) }
        } catch { return [] }
    }

    /// 画面確認用（シミュレーターのスクリーンショット）：再生中の表示だけを作る。音は鳴らさず、通常の起動では使わない。
    func showDemo(title: String, position: Double, duration: Double, playlistId: String = "demo") {
        current = NowPlaying(entryId: "demo", playlistId: playlistId, title: title)
        isPlaying = true
        self.position = position
        self.duration = duration
    }

    /// 再生中の曲のサムネイル。画像が見つかるまでは、毎回探す（見つかったら、曲が変わるまで覚える）。
    private func currentArtwork() -> UIImage? {
        guard let current else { artworkCache = nil; return nil }
        if let artworkCache, artworkCache.id == current.entryId { return artworkCache.image }
        // 画像が見つかるまでの探索は、1.5秒に1回まで（毎回の更新で、曲の検索と画像の読み込みをしない）
        guard lastArtworkEntry != current.entryId || Date().timeIntervalSince(lastArtworkLookup) > 1.5 else { return nil }
        lastArtworkEntry = current.entryId
        lastArtworkLookup = Date()
        guard let entry = entry(current.entryId), let image = artworkProvider?(entry) else { return nil }
        artworkCache = (current.entryId, image)
        return image
    }

    /// ローカル曲の画像が変わった（キーは local:<ファイル名>）。再生中の曲なら、覚えている画像を捨てて、ロック画面の画像も替える。
    func artworkChanged(_ keys: [String]) {
        guard let current, let name = entry(current.entryId)?.fileName, keys.contains("local:" + name) else { return }
        artworkCache = nil
        lastArtworkEntry = nil
        refresh()
    }

    private func currentPlaylistName() -> String? {
        guard let current, let name = store.document?.playlist(current.playlistId)?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
        return name
    }

    /// ロック画面のお気に入りボタン用の状態（キー未解決の間は非同期で1回だけ引いて refresh する）。
    private func currentFavoriteState() -> Bool? {
        guard let current else {
            favoriteKeyCache = nil
            favoriteKeyLookupId = nil
            favoriteKeyLookupTask?.cancel()
            favoriteKeyLookupTask = nil
            return nil
        }
        if let cached = favoriteKeyCache, cached.entryId == current.entryId {
            return isFavorite(key: cached.key)
        }
        if favoriteKeyLookupId != current.entryId {
            favoriteKeyLookupTask?.cancel()
            let targetId = current.entryId
            favoriteKeyLookupId = targetId
            favoriteKeyLookupTask = Task { @MainActor [weak self] in
                guard let self, let key = await self.currentFavoriteKey() else { return }
                guard !Task.isCancelled, self.current?.entryId == targetId else { return }
                self.favoriteKeyCache = (targetId, key)
                self.refresh()
            }
        }
        return nil
    }

    func pushSystem(position: Double, playing: Bool) {
        system?.update(
            title: current?.title,
            subtitle: currentPlaylistName(),
            position: position,
            duration: duration,
            playing: playing,
            artwork: currentArtwork(),
            rate: speed,
            favorite: currentFavoriteState()
        )
    }

    func refresh() {
        isPlaying = backend.isPlaying
        noteResumedFromPiP()
        position = backend.position
        if isPlaying && position > 0 { playedBeforeMove = true }
        duration = backend.duration
        pushSystem(position: position, playing: isPlaying)
    }
}
