import Foundation
import UIKit

/// 保存済みのサムネイルを、今の規則（ThumbnailRule）で、裏で1曲ずつ選び直す（PC版 thumbnail-refresh.cjs と同じ方針）。
/// ・対象：動画を保存した曲、動画ファイルの曲、画像がすでにある曲。1曲につき、1回の起動で1度だけ調べる。途中で終了しても、次の起動で続きから行う。
/// ・画面を開いている間だけ進める。曲の保存中・低電力モード・本体が熱いときは待つ。
/// ・公開されている動画のサムネイルは、Wi-Fiのときだけ、間隔をあけて1件ずつ確かめる。制限の応答があればすぐに、通信の失敗は続けて3回で、その起動中はやめる。
///   確かめられなかった曲（Pick.wait）は、次の起動でもう一度確かめる。
extension DownloadService {
    @MainActor
    final class ThumbnailRefreshState {
        var entries: [EntryItem] = []
        var mediaDirectory: URL?
        var changed = false
        var handled: Set<String> = []
        var networkOff = false
        var networkFailures = 0
        var nextRequest = Date.distantPast
        var task: Task<Void, Never>?
    }

    private struct ThumbnailItem {
        var key: String
        var url: String?       // Bilibiliの曲のとき
        var file: URL?         // 保存した動画・動画ファイル
        var urgent = false     // 画像がまだない動画ファイルの曲（取り込んだ直後）
        var checksCover = false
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

    private func runThumbnailRefresh() async {
        let state = thumbnailRefresh
        guard let artwork else { state.changed = false; return }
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
            }
            queue.removeFirst()
            state.handled.insert(item.key)
            await refreshThumbnail(item, artwork: artwork)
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
        let shared = multiPartKeys()
        var seen = thumbnailRefresh.handled
        var missing: [ThumbnailItem] = [], videos: [ThumbnailItem] = [], covers: [ThumbnailItem] = []
        for entry in thumbnailRefresh.entries {
            guard let key = entryKeys[entry.id], seen.insert(key).inserted else { continue }
            if entry.type == "local" {
                guard let name = entry.fileName, let folder = thumbnailRefresh.mediaDirectory, !artwork.isJudged(key, hasVideo: true), !artwork.knownWithoutFrame(key) else { continue }
                let file = folder.appendingPathComponent(name)
                guard FileManager.default.fileExists(atPath: file.path) else { continue }
                if artwork.hasKnownImage(for: key) { videos.append(ThumbnailItem(key: key, file: file)) } else { missing.append(ThumbnailItem(key: key, file: file, urgent: true)) }
            } else if let url = entry.url {
                let file = savedFile(key: key, kind: "video")
                // 保存も画像もない曲は、自動では取得しない
                guard file != nil || artwork.hasKnownImage(for: key) else { continue }
                let checksCover = !artwork.hasCheckedCover(key) && !shared.contains(key)
                if artwork.isJudged(key, hasVideo: file != nil), !checksCover { continue }
                let item = ThumbnailItem(key: key, url: url, file: file, checksCover: checksCover)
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

    private func refreshThumbnail(_ item: ThumbnailItem, artwork: ArtworkStore) async {
        guard item.url != nil else {
            if let file = item.file { await artwork.makeFrame(fromFile: file, key: item.key) }
            return
        }
        var official: UIImage?, wait = false
        if item.checksCover, let url = item.url {
            var cover = OfficialCover.failed
            if thumbnailNetworkReady?() ?? wifiMonitor.isOnWiFi { cover = await spacedOfficialCover(url: url, interval: thumbnailCoverInterval) }
            switch cover {
            case .image(let image): official = image
            case .unavailable: break
            case .failed, .refused: wait = true
            }
        }
        if Task.isCancelled { return }
        // 表紙の確認だけが残っていた曲：表紙が今も取得できなければ、前回の結果のまま
        if official == nil, artwork.isJudged(item.key, hasVideo: item.file != nil) {
            if !wait, var pick = artwork.pick(for: item.key) { pick.wait = nil; artwork.remember(pick, for: item.key) }
            return
        }
        // 確かめている間に、曲を外して保存データを整理していたら、作り直さない
        let file = savedFile(key: item.key, kind: "video")
        guard file != nil || artwork.hasImage(for: item.key) else { return }
        await artwork.choose(ArtworkStore.ThumbnailRequest(official: official, file: file, wait: wait), for: item.key)
    }

    /// 公開されているサムネイルを、間隔をあけて1件ずつ取得する。間隔と、制限の応答・続けての失敗でやめる状態は、裏の選び直しと一括更新で共有する。
    func spacedOfficialCover(url: String, interval: TimeInterval) async -> OfficialCover {
        let state = thumbnailRefresh
        guard !state.networkOff else { return .failed }
        let start = max(Date(), state.nextRequest)
        state.nextRequest = start.addingTimeInterval(interval)
        let pause = start.timeIntervalSinceNow
        if pause > 0 { try? await Task.sleep(nanoseconds: UInt64(pause * 1_000_000_000)) }
        if Task.isCancelled || state.networkOff { return .failed }
        let cover = await officialCover(url: url)
        switch cover {
        case .image, .unavailable: state.networkFailures = 0
        case .refused: state.networkOff = true
        case .failed:
            state.networkFailures += 1
            if state.networkFailures >= Self.maxNetworkFailures { state.networkOff = true }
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
