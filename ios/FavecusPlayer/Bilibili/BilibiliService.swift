import Foundation

/// 動画の情報（曲を追加するときの曲名・長さ）。
struct VideoInfo: Equatable {
    var title: String
    var duration: Double
    var thumbnailURL: String?
}

/// 共通JS（BiliResolve）が決めた、保存・再生用の配信先。URLは署名つきで短時間だけ有効（ログ・保存データには出さない）。
struct ResolvedStream: Decodable, Equatable {
    var urls: [String]
    var bandwidth: Int
    var size: Int
}

struct ResolvedMedia: Decodable, Equatable {
    var layout: String
    var streams: [ResolvedStream]
    var height: Int?
    var codec: String?
    var kind: String
    var url: String
    var duration: Double
    var thumbnailURL: String?
    var thumbnailVideo: ThumbnailVideoStream?
    var probeVideo: ThumbnailVideoStream?
}

enum BilibiliError: Error, CustomStringConvertible {
    /// stopBatch：続けて別の動画を試さず、止めて知らせる（ログイン要・リスク制御・混雑）。
    /// apiCode：APIが返したエラーコード（削除・非公開などの見分けに使う）。
    case failed(String, stopBatch: Bool, httpStatus: Int? = nil, retryable: Bool = false, apiCode: Int? = nil)

    var description: String {
        switch self { case .failed(let message, _, _, _, _): return message }
    }

    var stopBatch: Bool {
        switch self { case .failed(_, let stop, _, _, _): return stop }
    }

    var httpStatus: Int? {
        switch self { case .failed(_, _, let status, _, _): return status }
    }

    var retryable: Bool {
        switch self { case .failed(_, _, _, let canRetry, _): return canRetry }
    }

    var apiCode: Int? {
        switch self { case .failed(_, _, _, _, let code): return code }
    }
}

final class BilibiliService: @unchecked Sendable {
    private let core: BiliCore

    init(core: BiliCore) { self.core = core }

    private struct Response: Decodable {
        var resolved: ResolvedMedia?
        var error: String?
        var stopBatch: Bool?
        var httpStatus: Int?
        var retryable: Bool?
        var apiCode: Int?
        var unsupported: Bool?
    }

    /// 動画の情報だけを取得する（view API）。拒否・制限は、そのまま知らせる。
    func info(url: String) async throws -> VideoInfo {
        struct Reply: Decodable { var title: String?; var duration: Double?; var thumbnailURL: String?; var error: String?; var stopBatch: Bool?; var httpStatus: Int?; var retryable: Bool?; var apiCode: Int? }
        let request = String(decoding: try JSONSerialization.data(withJSONObject: ["url": url]), as: UTF8.self)
        let reply = try JSONDecoder().decode(Reply.self, from: Data(try await core.call("BiliInfo", request).utf8))
        if let message = reply.error { throw BilibiliError.failed(message, stopBatch: reply.stopBatch == true, httpStatus: reply.httpStatus, retryable: reply.retryable == true, apiCode: reply.apiCode) }
        return VideoInfo(title: reply.title ?? "", duration: reply.duration ?? 0, thumbnailURL: reply.thumbnailURL)
    }

    /// 動画の特定の場面（60秒付近）の1コマの場所（公式のプレビュー画像 videoshot の中）。拒否・制限は、そのまま知らせる。
    func shotCell(url: String) async throws -> SheetCell {
        struct Reply: Decodable { var cell: SheetCell?; var error: String?; var stopBatch: Bool?; var httpStatus: Int?; var retryable: Bool? }
        let request = String(decoding: try JSONSerialization.data(withJSONObject: ["url": url]), as: UTF8.self)
        let reply = try JSONDecoder().decode(Reply.self, from: Data(try await core.call("BiliShots", request).utf8))
        if let message = reply.error { throw BilibiliError.failed(message, stopBatch: reply.stopBatch == true, httpStatus: reply.httpStatus, retryable: reply.retryable == true) }
        guard let cell = reply.cell else { throw BilibiliError.failed("動画の場面を取得できません。", stopBatch: false) }
        return cell
    }

    /// kind：audio または video。height：video のときの希望の高さ。preferHevc：iPhone版でHEVC(H.265)を優先するか。hevcFailed：HEVCの結合に失敗し、480pを上限にH.264で取り直すか。
    /// 拒否・制限の応答は、方法を変えて再試行せず、そのまま知らせる。
    func resolve(url: String, kind: String, height: Int = 720, preferHevc: Bool = false, hevcFailed: Bool = false) async throws -> ResolvedMedia {
        var payload: [String: Any] = ["url": url, "kind": kind, "height": height]
        if preferHevc { payload["preferHevc"] = true }
        if hevcFailed { payload["hevcFailed"] = true }
        let request = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let response = try JSONDecoder().decode(Response.self, from: Data(try await core.call("BiliResolve", request).utf8))
        if let message = response.error { throw BilibiliError.failed(message, stopBatch: response.stopBatch == true, httpStatus: response.httpStatus, retryable: response.retryable == true) }
        guard let resolved = response.resolved else { throw BilibiliError.failed("配信先を取得できません。", stopBatch: false) }
        return resolved
    }

    /// サムネイルの1場面を取り出すための、最も高画質な配信（1080pまで）。直前に info で取得した動画の情報は、もう一度は問い合わせない。配信がない・形式が合わない動画は nil。
    func sceneStream(url: String) async throws -> ThumbnailVideoStream? {
        let payload: [String: Any] = ["url": url, "kind": "video", "height": 1080, "scene": true]
        let request = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let response = try JSONDecoder().decode(Response.self, from: Data(try await core.call("BiliResolve", request).utf8))
        if response.unsupported == true { return nil }
        if let message = response.error { throw BilibiliError.failed(message, stopBatch: response.stopBatch == true, httpStatus: response.httpStatus, retryable: response.retryable == true, apiCode: response.apiCode) }
        return response.resolved?.thumbnailVideo
    }
}
