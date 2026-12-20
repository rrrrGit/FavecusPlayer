import Foundation
import UIKit

/// Bilibiliアプリの「リンクをコピー」で得たテキスト（「【題名】 https://b23.tv/…」のような形）から、動画のURLを取り出す。
/// 曲の追加の規則（URLの解釈・重複・保存）は共通JS。ここは、貼り付けたテキストを整える入口だけ（短縮リンクは、1回だけ転送先を確かめる。Cookieは送らない）。
enum ClipboardLink {
    static let shortHosts: Set<String> = ["b23.tv", "bili2233.cn"]
    static let videoHosts: Set<String> = ["www.bilibili.com", "bilibili.com", "m.bilibili.com"]
    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// テキストの中の、最初のhttps（またはhttp）のリンク。
    static func firstURL(in text: String) -> URL? {
        let range = NSRange(text.startIndex..., in: text)
        for match in linkDetector?.matches(in: text, options: [], range: range) ?? [] {
            if let url = match.url, let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" { return url }
        }
        return nil
    }

    static func isShortLink(_ url: URL) -> Bool { url.host.map { shortHosts.contains($0.lowercased()) } ?? false }

    static func upgradeToHTTPS(_ url: URL) -> URL? {
        guard let scheme = url.scheme?.lowercased() else { return nil }
        if scheme == "https" { return url }
        guard scheme == "http", var comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        comps.scheme = "https"
        return comps.url
    }

    /// 動画ページのURLか（www.bilibili.com / m.bilibili.com / bilibili.com の /video/）。http:// は https:// として扱う。
    static func isVideoPage(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host?.lowercased(), videoHosts.contains(host) else { return false }
        return url.path.hasPrefix("/video/")
    }

    /// 短縮リンクの転送先（最初の1回だけ）。短縮の宛先（b23.tv など）以外へは通信せず、転送先が動画ページでなければ nil。
    static func resolve(_ url: URL, session: URLSession? = nil) async -> URL? {
        guard isShortLink(url), let safeURL = upgradeToHTTPS(url) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.timeoutIntervalForRequest = 15
        let capture = RedirectCapture()
        let used = session ?? URLSession(configuration: configuration)
        defer { if session == nil { used.invalidateAndCancel() } }
        var request = URLRequest(url: safeURL)
        request.httpShouldHandleCookies = false
        _ = try? await used.data(for: request, delegate: capture)
        guard let target = capture.first, isVideoPage(target) else { return nil }
        return upgradeToHTTPS(target) ?? target
    }

    /// 追加の欄へ入れる文字列：テキストの中のリンクを取り出し、短縮リンクなら動画ページへ置き換える。リンクがなければ、元のテキスト。
    static func normalized(_ text: String, session: URLSession? = nil) async -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let link = firstURL(in: trimmed) else { return trimmed }
        if isShortLink(link) { return await resolve(link, session: session)?.absoluteString ?? link.absoluteString }
        return link.absoluteString
    }

    /// クリップボードに、Webのリンクらしいものがあるか。内容を読まないため、「他のAppからペースト」の許可を求められない。
    @MainActor
    static func pasteboardHasLink() async -> Bool {
        await withCheckedContinuation { continuation in
            UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
                if case .success(let patterns) = result { continuation.resume(returning: patterns.contains(.probableWebURL)) } else { continuation.resume(returning: false) }
            }
        }
    }
}

/// 最初の転送（リダイレクト）先だけを記録して、それ以上は追わない。
final class RedirectCapture: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var found: URL?

    var first: URL? { lock.lock(); defer { lock.unlock() }; return found }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        lock.lock()
        if found == nil { found = request.url }
        lock.unlock()
        completionHandler(nil)
    }
}

/// 外部（iOSの「ショートカット」アプリ等）から `favecus://add?url=…` で渡されたリンクを解釈する。
/// 意図しない自動登録を防ぐため、ここでは文字列を取り出すだけにし、必ず「曲を追加」画面で確認してから追加する。
enum IncomingAddLink {
    static let scheme = "favecus"
    static let host = "add"
    static let templateURL = "favecus://add?url="

    /// `favecus://add`（または `favecus:///add`）であれば渡された文字列（未指定時は空文字）を返す。対象外URLなら nil。
    static func parse(_ url: URL) -> String? {
        guard url.scheme?.lowercased() == scheme else { return nil }
        let normalizedHost = url.host?.lowercased() ?? ""
        let normalizedPath = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).lowercased()
        guard normalizedHost == host || (normalizedHost.isEmpty && normalizedPath == host) else { return nil }

        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return "" }
        let items = components.queryItems ?? []
        let keys = ["url", "text", "u"]
        guard let first = items.first(where: { keys.contains($0.name.lowercased()) }) else { return "" }
        let value = (first.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        // ショートカット側でURLエンコードを省いた場合、`&` を含む動画URLが複数クエリに分断されるため生文字列から救済する。
        if items.count > 1, let raw = rawQueryValue(in: url.absoluteString, keys: keys) {
            let trimmedRaw = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if ClipboardLink.firstURL(in: trimmedRaw) != nil {
                return trimmedRaw
            }
        }
        return value
    }

    private static func rawQueryValue(in absoluteString: String, keys: [String]) -> String? {
        guard let qIndex = absoluteString.firstIndex(of: "?") else { return nil }
        let query = String(absoluteString[absoluteString.index(after: qIndex)...])
        let lower = query.lowercased()
        for key in keys {
            let prefix = "\(key)="
            if lower.hasPrefix(prefix) {
                let raw = String(query.dropFirst(prefix.count))
                return raw.removingPercentEncoding ?? raw
            }
        }
        return nil
    }
}
