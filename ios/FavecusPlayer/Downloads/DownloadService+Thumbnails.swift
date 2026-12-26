import Foundation
import UIKit

/// 保存済みのサムネイルを、今の規則（ThumbnailRule）で、裏で1曲ずつ選び直す（PC版 thumbnail-refresh.cjs と同じ方針）。
/// ・対象：動画を保存した曲、動画ファイルの曲、画像がすでにある曲。1曲につき、1回の起動で1度だけ調べる。途中で終了しても、次の起動で続きから行う。
/// ・画面を開いている間だけ進める。曲の保存中・低電力モード・本体が熱いときは待つ。
/// ・公開されている動画のサムネイルは、Wi-Fiのときだけ、間隔をあけて1件ずつ確かめる。制限の応答があればすぐに、通信の失敗は続けて3回で、その起動中はやめる。
///   確かめられなかった曲（Pick.wait）は、次の起動でもう一度確かめる。
/// ・動画の中の場面を選んだ曲は、その1場面だけを、保存した画質より高画質な配信（1080pまで）から取り出す（Wi-Fiのときだけ）。
///   取得できなければ保存したファイルから作っておき（Pick.rough）、次の起動で高画質の画像に替える。
/// ・ほかの端末が先に選んだ曲（SharedCover）は、調べずに同じ場面を取り出す。そのため、最初の同期が終わるのを待ってから始める。
extension DownloadService {
    @MainActor
    final class ThumbnailRefreshState {
        var entries: [EntryItem] = []
        var mediaDirectory: URL?
        var changed = false
        var synced = false // 最初の同期が終わるのを待った
        var handled: Set<String> = []
        var retries: [String: Int] = [:]
        var networkOff = false
        var refused = false // 制限の応答があった
        var coverFailures = 0, sceneFailures = 0 // 続けて失敗した回数（表紙・場面）
        var nextRequest = Date.distantPast
        var task: Task<Void, Never>?
    }

    private struct ThumbnailItem {
        var key: String
        var url: String?       // Bilibiliの曲のとき
        var file: URL?         // 保存した動画・動画ファイル
        var urgent = false     // 画像がまだない動画ファイルの曲（取り込んだ直後）
        var checksCover = false
        var coverLater = false // 公開されているサムネイルをまだ確かめていないが、ほかの端末が選んだ場面を使うので、今は確かめない
        var coverGone = false  // 公開されているサムネイルは使えない（複数パートの曲）
        var sharpens = false   // 決め終えた場面の、高画質の画像の取得だけが残っている
        var shared = false     // ほかの端末が選んだ決定を、まだ反映していない
    }

    enum OfficialCover {
        case image(UIImage)
        case unavailable // 削除・非公開・画像なしなど、待っても取得できない
        case failed
        case refused     // 制限の応答
    }

    private static let maxNetworkFailures = 3
    private static let gone: Set<Int> = [-400, -403, -404, 62002, 62004, 62012] // 削除・非公開など（PC版と同じ）

    /// 起動したとき・曲が変わったときに呼ぶ。動いていれば、対象だけを入れ替えて続ける。
    func refreshThumbnails(entries: [EntryItem], mediaDirectory: URL) {
        guard artwork != nil else { return }
        let state = thumbnailRefresh
        state.entries = entries
        state.mediaDirectory = mediaDirectory
        state.changed = true
        guard state.task == nil else { return }
        state.task = Task { [weak self] in
            repeat { await self?.runThumbnailRefresh() } while state.changed && !Task.isCancelled && self != nil
            state.task = nil
        }
    }

    /// ほかの端末の決定が届いたとき：その曲を、もう一度対象にする。
    func sharedCoversArrived(_ keys: Set<String>) {
        let state = thumbnailRefresh
        state.handled.subtract(keys)
        for key in keys { state.retries.removeValue(forKey: key) }
        guard let folder = state.mediaDirectory else { return }
        refreshThumbnails(entries: state.entries, mediaDirectory: folder)
    }

    private func runThumbnailRefresh() async {
        let state = thumbnailRefresh
        guard let artwork else { state.changed = false; return }
        defer { thumbnailsDecided?() }
        let start = Date().addingTimeInterval(thumbnailStartDelay)
        var queue: [ThumbnailItem] = []
        while !Task.isCancelled {
            if state.changed { state.changed = false; queue = thumbnailItems(artwork) }
            guard let item = queue.first else { return }
            if !item.urgent {
                // 待っている間に曲が変わったら、対象を作り直す（取り込んだ直後の動画ファイルは、待たずに始める）
                while !Task.isCancelled, !state.changed, Date() < start || !canRefreshThumbnails { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                if Task.isCancelled { return }
                if state.changed { continue }
                if !state.synced {
                    state.synced = true
                    await thumbnailsSynced?()
                    if Task.isCancelled { return }
                    if state.changed { continue } // 届いた決定を使う
                }
            }
            queue.removeFirst()
            state.handled.insert(item.key)
            let completed = await refreshThumbnail(item, artwork: artwork)
            // 画面を閉じて中断された曲や、一時的にデコーダが中断された曲は、あとで調べ直す
            if item.file != nil, !completed, item.shared || !artwork.isJudged(item.key, hasVideo: true) {
                if UIApplication.shared.applicationState != .active {
                    if state.handled.remove(item.key) != nil { state.changed = true }
                    while !Task.isCancelled, UIApplication.shared.applicationState != .active { try? await Task.sleep(nanoseconds: 1_000_000_000) }
                } else if state.retries[item.key, default: 0] < 1 {
                    state.retries[item.key, default: 0] += 1
                    if state.handled.remove(item.key) != nil { state.changed = true }
                }
            }
            try? await Task.sleep(nanoseconds: thumbnailIntervalNanoseconds)
        }
    }

    private var canRefreshThumbnails: Bool {
        if let ready = thumbnailRefreshReady { return ready() }
        let device = ProcessInfo.processInfo
        guard UIApplication.shared.applicationState == .active, !device.isLowPowerModeEnabled,
              device.thermalState != .serious, device.thermalState != .critical else { return false }
        return activeDownloadCount == 0 && artworkPostTasks.isEmpty && artworkRefreshTask == nil && !organizing
    }

    /// 選び直しが必要な曲。画像のない動画ファイル → 動画を保存した曲 → 画像だけがある曲の順。
    private func thumbnailItems(_ artwork: ArtworkStore) -> [ThumbnailItem] {
        let multiPart = multiPartKeys()
        var seen = thumbnailRefresh.handled
        var missing: [ThumbnailItem] = [], videos: [ThumbnailItem] = [], covers: [ThumbnailItem] = []
        for entry in thumbnailRefresh.entries {
            guard let key = entryKeys[entry.id], seen.insert(key).inserted else { continue }
            if entry.type == "local" {
                guard let name = entry.fileName, let folder = thumbnailRefresh.mediaDirectory, !artwork.isJudged(key, hasVideo: true), !artwork.knownWithoutFrame(key), !artwork.hasOwnCover(key) else { continue }
                let file = folder.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                if artwork.hasKnownImage(for: key) { videos.append(ThumbnailItem(key: key, file: file)) } else { missing.append(ThumbnailItem(key: key, file: file, urgent: true)) }
            } else if let url = entry.url {
                let file = savedFile(key: key, kind: "video")
                // 保存も画像もない曲は、自動では取得しない
                guard file != nil || artwork.hasKnownImage(for: key) else { continue }
                let unchecked = !artwork.hasCheckedCover(key) && !multiPart.contains(key)
                var item = ThumbnailItem(key: key, url: url, file: file, checksCover: unchecked, coverGone: multiPart.contains(key))
                if let decision = artwork.pendingShared(key, hasVideo: file != nil) {
                    item.shared = true
                    item.checksCover = decision.view == .cover && !item.coverGone && artwork.pick(for: key)?.published != true
                    item.coverLater = unchecked && !item.checksCover
                } else {
                    let judged = artwork.isJudged(key, hasVideo: file != nil)
                    item.sharpens = judged && artwork.pick(for: key)?.rough != nil
                    if judged, !unchecked, !item.sharpens { continue }
                }
                if file == nil { covers.append(item) } else { videos.append(item) }
            }
        }
        return missing + videos + covers
    }

    /// 複数パートの動画の曲。公開されているサムネイルは全パート共通で、曲を見分けられないため、取り直さない。
    func multiPartKeys() -> Set<String> {
        var parts: [Substring: Set<String>] = [:]
        for key in Set(entryKeys.values) where !key.hasPrefix("local:") {
            guard let split = key.lastIndex(of: ":") else { continue }
            parts[key[..<split], default: []].insert(key)
        }
        return parts.values.reduce(into: Set<String>()) { result, keys in
            result.formUnion(keys.count > 1 ? keys : keys.filter { !$0.hasSuffix(":p1") })
        }
    }

    private func refreshThumbnail(_ item: ThumbnailItem, artwork: ArtworkStore) async -> Bool {
        guard let url = item.url else {
            guard let file = item.file else { return true }
            return await artwork.makeFrame(fromFile: file, key: item.key)
        }
        var official: UIImage?, wait = item.coverLater, gone = item.coverGone
        if item.checksCover {
            var cover = OfficialCover.failed
            if thumbnailNetworkAllowed { cover = await spacedOfficialCover(url: url, interval: thumbnailCoverInterval) }
            switch cover {
            case .image(let image): official = image
            case .unavailable: gone = true
            case .failed, .refused: wait = true
            }
        }
        if Task.isCancelled { return false }
        // 待っている間に曲を保存し、届いた決定への対応が済んでいることもある
        let shared = item.shared && artwork.pendingShared(item.key, hasVideo: savedFile(key: item.key, kind: "video") != nil) != nil
        // 表紙の確認か、高画質の場面の取得だけが残っていた曲：今も取得できなければ、前回の結果のまま
        if !shared, official == nil, artwork.isJudged(item.key, hasVideo: item.file != nil) {
            guard var pick = artwork.pick(for: item.key) else { return true }
            if !wait { pick.wait = nil; artwork.remember(pick, for: item.key); artwork.onDecided?() }
            if item.sharpens { await sharpen(item.key, url: url, pick: pick, coverAsked: item.checksCover, artwork: artwork) }
            return true
        }
        // 確かめている間に、曲を外して保存データを整理していたら、作り直さない
        let file = savedFile(key: item.key, kind: "video")
        guard file != nil || artwork.hasImage(for: item.key) else { return true }
        let ask = sceneStreamSource(url: url, interval: thumbnailCoverInterval, coverAsked: item.checksCover)
        let lastTry = thumbnailRefresh.retries[item.key, default: 0] > 0
        return await artwork.choose(ArtworkStore.ThumbnailRequest(official: official, coverGone: gone, file: file, height: savedHeight(item.key), referer: url, wait: wait, sceneStream: ask, sceneFetched: sceneFetched(), lastTry: lastTry), for: item.key)
    }

    private var thumbnailNetworkAllowed: Bool { thumbnailNetworkReady?() ?? wifiMonitor.isOnWiFi }

    func savedHeight(_ key: String) -> Int { record(key: key, kind: "video")?.quality ?? 0 }

    /// 決め終えた場面の画像だけを、高画質の配信から取り直す。
    private func sharpen(_ key: String, url: String, pick: ArtworkStore.Pick, coverAsked: Bool, artwork: ArtworkStore) async {
        let height = savedHeight(key)
        var stream: ThumbnailVideoStream?
        if height < ArtworkStore.sharpHeight {
            switch await spacedSceneStream(url: url, interval: thumbnailCoverInterval, coverAsked: coverAsked) {
            case .stream(let found): if found.height > height { stream = found }
            case .unavailable: break
            case .later: return
            }
        }
        let file = savedFile(key: key, kind: "video")
        if stream != nil || file != nil {
            // 高画質の配信がなければ、保存した動画から同じ場面を作り直す（あとから動画を保存した曲は、そのほうが高画質なこともある）
            await artwork.choose(ArtworkStore.ThumbnailRequest(file: file, thumbnailVideo: stream, referer: url, sceneFetched: sceneFetched(), sharpens: pick), for: key)
        } else if artwork.pick(for: key) == pick { // 問い合わせている間に選び直されていない
            var pick = pick
            pick.rough = nil; pick.crop = nil
            artwork.remember(pick, for: key)
        }
    }

    /// 高画質の配信から場面を取得した結果を数える処理（ThumbnailRequest に渡す）。
    func sceneFetched() -> @Sendable (Bool, Bool) async -> Void {
        { [weak self] failed, refused in await self?.noteScene(failed: failed, refused: refused) }
    }

    private func noteScene(failed: Bool, refused: Bool) {
        if failed || refused { noteNetworkFailure(refused: refused, scene: true) } else { thumbnailRefresh.sceneFailures = 0 }
    }

    /// 場面を選んだあとで、高画質の配信を問い合わせる処理（ThumbnailRequest に渡す）。
    func sceneStreamSource(url: String, interval: TimeInterval, coverAsked: Bool) -> @Sendable () async -> ArtworkStore.SceneStream {
        { [weak self] in await self?.spacedSceneStream(url: url, interval: interval, coverAsked: coverAsked) ?? .later }
    }

    /// 選んだ1場面を取り出す高画質の配信を、間隔をあけて問い合わせる。Wi-Fiでなければ取得せず、あとに回す。
    /// coverAsked：直前に表紙を確かめた曲（動画の情報は、もう一度は問い合わせない）。そうでない曲は、問い合わせ2件分の間隔をあける。
    private func spacedSceneStream(url: String, interval: TimeInterval, coverAsked: Bool) async -> ArtworkStore.SceneStream {
        guard thumbnailNetworkAllowed, await waitForTurn(interval: coverAsked ? interval : interval * 2) else { return .later }
        do {
            let stream = try await bilibili.sceneStream(url: url)
            guard let stream else {
                thumbnailRefresh.sceneFailures = 0
                return .unavailable
            }
            return .stream(stream)
        } catch {
            let error = error as? BilibiliError
            if let code = error?.apiCode, Self.gone.contains(code) { return .unavailable }
            noteNetworkFailure(refused: error?.stopBatch == true, scene: true)
            return .later
        }
    }

    /// 問い合わせの順番を待つ。戻り値：問い合わせてよいとき true。
    /// 間隔と、制限の応答・続けての失敗でやめる状態は、表紙・場面と、裏の選び直し・一括更新のすべてで共有する。
    private func waitForTurn(interval: TimeInterval) async -> Bool {
        let state = thumbnailRefresh
        if artwork?.scenesOff == true { noteNetworkFailure(refused: true, scene: true) } // 曲の保存中に、制限の応答があった
        guard !state.networkOff else { return false }
        let start = max(Date(), state.nextRequest)
        state.nextRequest = start.addingTimeInterval(interval)
        let pause = start.timeIntervalSinceNow
        if pause > 0 { try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
        return !Task.isCancelled && !state.networkOff
    }

    /// 新しい保存を始めるとき：配信からの場面の取得を、もう一度試す。前の保存で受けた制限の応答は、裏の選び直しに引き継ぐ。
    func allowScenes() {
        if artwork?.scenesOff == true { noteNetworkFailure(refused: true, scene: true) }
        artwork?.scenesOff = false
    }

    /// refused：制限の応答（曲の保存で受けたものも含む）。この起動中は、裏の選び直しからは問い合わせない。
    func noteNetworkFailure(refused: Bool, scene: Bool) {
        let state = thumbnailRefresh
        if scene { state.sceneFailures += 1 } else { state.coverFailures += 1 }
        if refused {
            state.refused = true
            artwork?.scenesOff = true
        }
        if refused || max(state.coverFailures, state.sceneFailures) >= Self.maxNetworkFailures { state.networkOff = true }
    }

    /// 公開されているサムネイルを、間隔をあけて1件ずつ取得する。
    func spacedOfficialCover(url: String, interval: TimeInterval) async -> OfficialCover {
        guard await waitForTurn(interval: interval) else { return .failed }
        let cover = await officialCover(url: url)
        switch cover {
        case .image, .unavailable: thumbnailRefresh.coverFailures = 0
        case .refused: noteNetworkFailure(refused: true, scene: false)
        case .failed: noteNetworkFailure(refused: false, scene: false)
        }
        return cover
    }

    /// 公開されている動画のサムネイルを取得する（動画の情報 → 画像）。
    private func officialCover(url: String) async -> OfficialCover {
        guard let artwork else { return .unavailable }
        do {
            guard let raw = try await bilibili.info(url: url).thumbnailURL else { return .unavailable }
            if thumbnailRefresh.networkOff { return .failed } // 並行する問い合わせが、制限の応答を受けた
            switch await ArtworkStore.downloadCover(raw, configuration: artwork.configuration) {
            case .image(let image): return .image(image)
            case .unusable: return .unavailable
            case .failed(let refused): return refused ? .refused : .failed
            }
        } catch let error as BilibiliError {
            if error.stopBatch { return .refused }
            if let code = error.apiCode { return Self.gone.contains(code) ? .unavailable : .refused }
            return .failed
        } catch { return .failed }
    }
}
