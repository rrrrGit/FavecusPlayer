import Foundation

/// どのプレイリストの曲からも使われていない保存データの確認と整理。
/// 対象は、記録のある音声・動画と、ファイル名から曲を特定できるサムネイルだけ（それ以外のファイルには触れない）。曲の一覧やキーを1つでも確かめられないときは、何も対象にしない。
extension DownloadService {
    struct Unreferenced: Equatable {
        var keys: [String] = []
        var count = 0
        var bytes: Int64 = 0
        /// サムネイルのファイル名（拡張子なし）と、その合計容量。
        var images: Set<String> = []
        var imageBytes: Int64 = 0
        var isEmpty: Bool { count == 0 && images.isEmpty }
    }

    /// サムネイルのファイル名（キーの記号を「_」にしたもの）を、Bilibiliの曲のキーへ戻す。形が違うものはnil。
    nonisolated static func mediaKey(forImageName name: String) -> String? {
        let parts = name.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
        if name.range(of: "^bili_BV[A-Za-z0-9]{10}_p[1-9][0-9]{0,3}$", options: .regularExpression) != nil { return "bili:\(parts[1]):\(parts[2])" }
        if name.range(of: "^bili_av_[1-9][0-9]{0,17}_p[1-9][0-9]{0,3}$", options: .regularExpression) != nil { return "bili-av:\(parts[2]):\(parts[3])" }
        return nil
    }

    /// 保存の記録のキー（bili:<BV>:p<n>・bili-av:<aid>:p<n>）を、動画のURLへ戻す。読み取れないキーはnil。
    nonisolated static func mediaURL(forKey key: String) -> String? {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, !parts[1].isEmpty, parts[2].hasPrefix("p"), let part = Int(parts[2].dropFirst()), part >= 1 else { return nil }
        let id: String
        switch parts[0] {
        case "bili" where parts[1].hasPrefix("BV"): id = parts[1]
        case "bili-av" where Int64(parts[1]) != nil: id = "av" + parts[1]
        default: return nil
        }
        return "https://www.bilibili.com/video/\(id)/" + (part > 1 ? "?p=\(part)" : "")
    }

    /// 参照のない保存データ。確かめられないときはnil。再生中・保存中・保存待ちのものは含めない。
    /// keepingSavedImages：保存データが残っている曲の画像を、すべて対象から外す（音声・動画を削除した後の確認用）。
    func unreferencedDownloads(in document: LibraryDocument?, keepingSavedImages: Bool = false) async -> Unreferenced? {
        guard isStarted, let document else { return nil }
        let songs = document.playlists.flatMap(\.entries).filter { $0.type == "bilibili" }
        let songURLs = songs.compactMap(\.url)
        guard songURLs.count == songs.count else { return nil }
        let savedKeys = Array(Set(records.values.filter { $0.state == .completed }.map(\.key))).sorted()
        // 保存した後に av と BV の対応が分かった曲も同じ曲として扱えるよう、記録のキーも今の対応で求め直す
        let parsed = savedKeys.compactMap { key in Self.mediaURL(forKey: key).map { (key: key, url: $0) } }
        let stored = await artwork?.storedImages() ?? [:]
        let images = stored.keys.sorted().compactMap { name -> (name: String, key: String, url: String)? in
            guard let key = Self.mediaKey(forImageName: name), let url = Self.mediaURL(forKey: key) else { return nil }
            return (name: name, key: key, url: url)
        }
        let localImages = stored.keys.filter { $0.hasPrefix("local_") }
        guard !parsed.isEmpty || !images.isEmpty || !localImages.isEmpty else { return Unreferenced() }
        // 保存中・保存待ちの曲も、画像と見比べられるよう今の対応で求め直す
        let active = Set(records.values.filter { $0.state.inProgress }.map(\.key)).union(downloadQueue.map(\.key)).sorted()
            .compactMap { key in Self.mediaURL(forKey: key).map { (key: key, url: $0) } }
        let known = parsed + active
        let resolved = await mediaKeys(forURLs: songURLs + known.map(\.url) + images.map(\.url))
        guard resolved.count == songURLs.count + known.count + images.count else { return nil }
        let used = resolved.prefix(songURLs.count).compactMap { $0 }
        guard used.count == songURLs.count else { return nil }
        let referenced = Set(used)
        let playing = inUseFileNames?() ?? []
        var result = Unreferenced()
        for (item, current) in zip(parsed, resolved.dropFirst(songURLs.count).prefix(parsed.count)) {
            guard let current, !referenced.contains(current), !referenced.contains(item.key) else { continue }
            let both = ["audio", "video"].compactMap { record(key: item.key, kind: $0) }
            guard !both.contains(where: { $0.state.inProgress || playing.contains($0.fileName ?? "") }),
                  !["audio", "video"].contains(where: { isWaiting(key: item.key, kind: $0) }) else { continue }
            let saved = both.filter { $0.state == .completed }
            result.keys.append(item.key)
            result.count += saved.count
            result.bytes += saved.reduce(0) { $0 + $1.bytes }
        }
        // サムネイル：残す保存データ（再生中・保存中・保存待ちなど）の分は、曲がリストになくても残す
        let removing = keepingSavedImages ? [] : Set(result.keys)
        var keptKeys = Set(records.values.filter { ($0.state == .completed || $0.state.inProgress) && !removing.contains($0.key) }.map(\.key))
        keptKeys.formUnion(downloadQueue.map(\.key))
        for (item, current) in zip(known, resolved.dropFirst(songURLs.count).prefix(known.count)) where keptKeys.contains(item.key) {
            if let current { keptKeys.insert(current) }
        }
        for (item, current) in zip(images, resolved.dropFirst(songURLs.count + known.count)) {
            guard let current, !referenced.contains(current), !referenced.contains(item.key),
                  !keptKeys.contains(current), !keptKeys.contains(item.key) else { continue }
            result.images.insert(item.name)
        }
        let usedLocal = Set(document.playlists.flatMap(\.entries).filter { $0.type == "local" }.compactMap(\.fileName).map { ArtworkStore.name("local:" + $0) })
        result.images.formUnion(localImages.filter { !usedLocal.contains($0) })
        result.imageBytes = result.images.reduce(0) { $0 + (stored[$1] ?? 0) }
        return result
    }

    /// 確認した対象を削除する。確認の後に曲が追加されたものなどは、もう一度調べて外す。戻り値：実際に消えた件数と容量（確かめられなければnil）。
    func removeUnreferenced(_ confirmed: Unreferenced, document: () -> LibraryDocument?) async -> (count: Int, bytes: Int64, images: Int, imageBytes: Int64)? {
        let snapshot = document()
        guard let latest = await unreferencedDownloads(in: snapshot), document() == snapshot else { return nil }
        let allowed = Set(latest.keys)
        let keys = confirmed.keys.filter { allowed.contains($0) }
        let before = savedSummary(keys: keys)
        _ = await removeOffline(keys: keys, keepingInUse: true)
        let after = savedSummary(keys: keys)
        // 音声・動画の削除で残ったものの画像を消さないよう、削除の後にもう一度調べる。確認からここまで曲の一覧が変わったら画像は残す
        var images = (count: 0, bytes: Int64(0))
        if !confirmed.images.isEmpty, let artwork, let rest = await unreferencedDownloads(in: snapshot, keepingSavedImages: true), document() == snapshot {
            images = artwork.removeImages(named: confirmed.images.intersection(rest.images))
        }
        return (before.count - after.count, before.bytes - after.bytes, images.count, images.bytes)
    }
}
