import CryptoKit
import Foundation
import Security

// 同じWi-FiのPCと直接やり取りする（PC→iPhone）。約束は、PC版の src/core/transfer/lan-share.cjs と docs/DESIGN.md にある。

/// つなぐ先（PC版のQRコード `favecus://pair?…` の中身）。合言葉を含むため、Keychainにだけ置く。
struct LanLink: Codable, Equatable {
    let name: String
    let port: Int
    var hosts: [String]
    let fingerprint: String
    let token: String

    /// PCとつなぐためのURLか（中身が正しいかは parse で確かめる）。
    static func isPair(_ url: URL) -> Bool { url.scheme?.lowercased() == "favecus" && url.host?.lowercased() == "pair" }

    static func parse(_ url: URL) -> LanLink? {
        guard isPair(url), let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return nil }
        let values = Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { first, _ in first })
        let hosts = (values["a"] ?? "").split(separator: ",").map(String.init).filter(isPrivate)
        guard values["v"] == "1", let port = Int(values["p"] ?? ""), (1...65535).contains(port), !hosts.isEmpty, hosts.count <= 8,
              let fingerprint = values["c"], matches(fingerprint, "[A-Za-z0-9_-]{43}"),
              let token = values["t"], matches(token, "[A-Za-z0-9_-]{20,128}") else { return nil }
        let name = (values["n"] ?? "").components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces)
        return LanLink(name: name.isEmpty ? "PC" : String(name.prefix(40)), port: port, hosts: hosts, fingerprint: fingerprint, token: token)
    }

    /// 同じネットワークの中のアドレスか。外のアドレスへは、つながない。
    static func isPrivate(_ address: String) -> Bool {
        let parts = address.split(separator: ".").compactMap { UInt8($0) }
        guard parts.count == 4, matches(address, "[0-9]{1,3}(\\.[0-9]{1,3}){3}") else { return false }
        return parts[0] == 10 || parts[0] == 127 || (parts[0] == 192 && parts[1] == 168) || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 169 && parts[1] == 254)
    }

    /// 試すアドレス。PCのアドレスが変わっていても見つかるように、PCの名前でも探す。
    var candidates: [String] { hosts + (Self.matches(name, "[A-Za-z0-9-]{1,63}") ? ["\(name).local"] : []) }

    /// 全体が pattern に一致するか。
    static func matches(_ text: String, _ pattern: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .anchored]) == text.startIndex..<text.endIndex }
}

/// PCから渡せるものの一覧。
struct LanList {
    struct Local: Decodable, Equatable {
        let id: String
        let fileName: String
        let bytes: Int64
    }

    /// PCで設定したサムネイル（PCに追加した音声ファイルの曲）。hash は、中身のSHA-256（LanClient.fingerprint と同じ形）。
    struct Cover: Decodable, Equatable {
        let fileName: String
        let bytes: Int64
        let hash: String
    }

    /// PCのいまのアドレス。
    let hosts: [String]
    /// PCに実体があるローカル曲。
    let locals: [Local]
    let covers: [Cover]
    /// PCに保存済みの動画・音声。media は、PCへ頼むときの名前。
    let saved: [ImportDownload]

    private struct Wire: Decodable {
        struct Saved: Decodable {
            let token: String
            let url: String
            let aliases: [String]?
            let kind: String
            let bytes: Int64
            let duration: Double?
            let height: Int?
        }

        let version: Int
        let hosts: [String]
        let locals: [Local]
        /// v0.8.4 までのPCは、送ってこない。
        let covers: [Cover]?
        let downloads: [Saved]
    }

    init(data: Data) throws {
        guard let wire = try? JSONDecoder().decode(Wire.self, from: data), wire.version == 1, wire.locals.count <= 20000, wire.downloads.count <= 40000 else {
            throw LanError.message("PCからの一覧を読み取れません。PCとiPhoneのFavecusPlayerを、同じバージョンにしてください。")
        }
        hosts = wire.hosts.filter(LanLink.isPrivate)
        locals = wire.locals.filter { $0.bytes > 0 && LanLink.matches($0.fileName, "[a-f0-9-]{36}\\.[a-z0-9]{2,5}") }
        covers = (wire.covers ?? []).filter {
            $0.bytes > 0 && $0.bytes <= Int64(ArtworkStore.limit) && LanLink.matches($0.fileName, "[a-f0-9-]{36}\\.(wav|mp3|flac|m4a|ogg)") && LanLink.matches($0.hash, "[A-Za-z0-9_-]{43}")
        }
        saved = wire.downloads.filter { $0.bytes > 0 && LanLink.matches($0.token, $0.kind == "video" ? "[a-f0-9]{64}\\.mp4" : "[a-f0-9]{64}\\.m4a") && ["audio", "video"].contains($0.kind) }
            .map { ImportDownload(url: $0.url, aliases: ($0.aliases ?? []).filter { !$0.isEmpty }, kind: $0.kind, media: $0.token, bytes: $0.bytes, duration: $0.duration ?? 0, height: $0.height ?? 0) }
    }
}

enum LanError: Error, Equatable, CustomStringConvertible {
    /// つながらない・途中で切れた（時間をおけば、つながることがある）。code は通信のエラー番号。
    case unreachable(Int)
    /// 証明書か合言葉が、QRコードと合わない。
    case refused
    /// 一覧を受け取ったあとに、PCのファイルがなくなった・変わった。
    case changed
    case message(String)

    var description: String {
        switch self {
        case .unreachable(let code): return "PCが見つかりません（\(code)）。PCのFavecusPlayerで「iPhoneから受け取れるようにする」がオンになっているか、PCとiPhoneが同じWi-Fiにつながっているかを確かめてください。それでもつながらないときは、PCの画面のQRコードを、もう一度読み取ってください。"
        case .refused: return "PCにつなぐ許可がありません。PCの画面のQRコードを、もう一度読み取ってください。"
        case .changed: return "PCのファイルが変わりました。"
        case .message(let text): return text
        }
    }
}

/// PCとの通信。証明書は、QRコードで受け取った指紋と一致するものだけを信用する。使い終わったら close する。
final class LanClient: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    /// 1件の通信の途中経過。delegateQueue（1件ずつ）と lock の中だけで触る。
    private final class Transfer {
        let limit: Int64
        let handle: FileHandle?
        let progress: (@Sendable (Int64) -> Void)?
        var data = Data()
        var received: Int64 = 0
        var failure: Error?
        var continuation: CheckedContinuation<Data, Error>?
        var result: Result<Data, Error>?

        init(limit: Int64, handle: FileHandle?, progress: (@Sendable (Int64) -> Void)?) {
            self.limit = limit
            self.handle = handle
            self.progress = progress
        }
    }

    private static let listLimit: Int64 = 32 * 1024 * 1024
    private static let answerTimeout = 8.0
    private let link: LanLink
    private let lock = NSLock()
    private var transfers: [Int: Transfer] = [:]
    private var found: String?
    private var closed = false
    private var session: URLSession!

    init(link: LanLink) {
        self.link = link
        super.init()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.allowsCellularAccess = false
        configuration.connectionProxyDictionary = [:]
        configuration.httpMaximumConnectionsPerHost = 4
        configuration.timeoutIntervalForResource = 6 * 3600
        configuration.tlsMinimumSupportedProtocolVersion = .TLSv12
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
    }

    func close() {
        lock.withLock { closed = true }
        session.invalidateAndCancel()
    }

    // MARK: 一覧とファイル

    /// 候補のアドレスを一度に試し、最初に答えたPCを相手にする。ローカルネットワークの許可を確かめている間などは、すぐに失敗するため、約 patience 秒の間、試し直す。
    func connect(patience: Double = 20) async throws {
        var spent = 0.0
        while true {
            let began = Date()
            do {
                let host = try await firstAnswer()
                lock.withLock { found = host }
                return
            } catch let error as LanError {
                // 背面で止まっていた時間は数えない（戻ってきたときに、もう一度試すため）
                spent += min(max(Date().timeIntervalSince(began), 0), Self.answerTimeout) + 2
                guard case .unreachable = error, spent < patience else { throw error }
            }
            try await Task.sleep(nanoseconds: 2_000_000_000)
        }
    }

    private func firstAnswer() async throws -> String {
        try await withThrowingTaskGroup(of: Result<String, LanError>.self) { group in
            for host in link.candidates {
                group.addTask {
                    do {
                        _ = try await self.fetch("/v1/ping", from: host, limit: 1024, timeout: Self.answerTimeout)
                        return .success(host)
                    } catch let error as LanError { return .failure(error) }
                }
            }
            var failure = LanError.unreachable(0)
            while let result = try await group.next() {
                switch result {
                case .success(let host):
                    group.cancelAll()
                    return host
                case .failure(let error):
                    // 「許可がない」は、ほかのアドレスでつながらなかったことより、先に伝える
                    if case .unreachable = failure { failure = error }
                }
            }
            throw failure
        }
    }

    /// PCから渡せるものの一覧（connect のあとで使う）。曲が多いと、PCで調べ終えるまでに時間がかかる。
    func list() async throws -> LanList {
        guard let host = lock.withLock({ found }) else { throw LanError.unreachable(0) }
        return try LanList(data: try await fetch("/v1/list", from: host, limit: Self.listLimit, timeout: 90))
    }

    /// PCのファイルを、file（まだない場所）へ受け取る。大きさが一覧と違うときは、失敗にする。
    func download(_ path: String, bytes: Int64, to file: URL, progress: (@Sendable (Int64) -> Void)? = nil) async throws {
        guard let host = lock.withLock({ found }) else { throw LanError.unreachable(0) }
        _ = try await fetch(path, from: host, to: file, limit: bytes, timeout: 30, progress: progress)
    }

    private func fetch(_ path: String, from host: String, to file: URL? = nil, limit: Int64, timeout: TimeInterval, progress: (@Sendable (Int64) -> Void)? = nil) async throws -> Data {
        try Task.checkCancellation()
        guard let url = URL(string: "https://\(host):\(link.port)\(path)") else { throw LanError.unreachable(0) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.setValue("Bearer \(link.token)", forHTTPHeaderField: "Authorization")
        var handle: FileHandle?
        if let file {
            guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw DownloadError.message("保存先を作成できません。") }
            handle = try FileHandle(forWritingTo: file)
        }
        let transfer = Transfer(limit: limit, handle: handle, progress: progress)
        guard let task = start(request, transfer) else {
            try? handle?.close()
            throw CancellationError()
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let finished = lock.withLock { () -> Result<Data, Error>? in
                    if transfer.result == nil { transfer.continuation = continuation }
                    return transfer.result
                }
                if let finished { continuation.resume(with: finished) }
            }
        } onCancel: { task.cancel() }
    }

    /// 閉じたあとは、始めない（無効にした URLSession で通信を作ると、アプリが止まるため）。
    private func start(_ request: URLRequest, _ transfer: Transfer) -> URLSessionDataTask? {
        lock.withLock {
            guard !closed else { return nil }
            let task = session.dataTask(with: request)
            transfers[task.taskIdentifier] = transfer
            task.resume()
            return task
        }
    }

    private func transfer(for task: URLSessionTask) -> Transfer? { lock.withLock { transfers[task.taskIdentifier] } }

    // MARK: URLSessionDataDelegate

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge, completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust else { return completionHandler(.performDefaultHandling, nil) }
        guard let trust = challenge.protectionSpace.serverTrust, let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let certificate = chain.first,
              Self.fingerprint(of: SecCertificateCopyData(certificate) as Data) == link.fingerprint else {
            transfer(for: task)?.failure = LanError.refused
            return completionHandler(.cancelAuthenticationChallenge, nil)
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    /// 証明書・画像のSHA-256（PC版のQRコード・一覧と同じ、URLに使える形のBase64）。
    static func fingerprint(of data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil) // ほかの場所へは進まない
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let transfer = transfer(for: dataTask) else { return completionHandler(.cancel) }
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200 where transfer.handle == nil || response.expectedContentLength == transfer.limit: return completionHandler(.allow)
        case 200, 404: transfer.failure = LanError.changed
        case 401: transfer.failure = LanError.refused
        case let status: transfer.failure = LanError.message("PCから受け取れませんでした（\(status)）。")
        }
        completionHandler(.cancel)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let transfer = transfer(for: dataTask), transfer.failure == nil else { return }
        transfer.received += Int64(data.count)
        do {
            guard transfer.received <= transfer.limit else { throw LanError.changed }
            if let handle = transfer.handle { try handle.write(contentsOf: data) } else { transfer.data.append(data) }
        } catch {
            transfer.failure = error
            dataTask.cancel()
            return
        }
        transfer.progress?(Int64(data.count))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let transfer = lock.withLock({ transfers.removeValue(forKey: task.taskIdentifier) }) else { return }
        try? transfer.handle?.close()
        let result: Result<Data, Error>
        if let failure = transfer.failure { result = .failure(failure) }
        else if let error { result = .failure((error as? URLError)?.code == .cancelled ? CancellationError() : LanError.unreachable((error as NSError).code)) }
        else if transfer.handle != nil, transfer.received != transfer.limit { result = .failure(LanError.unreachable(0)) }
        else { result = .success(transfer.data) }
        let waiting = lock.withLock { () -> CheckedContinuation<Data, Error>? in
            transfer.result = result
            return transfer.continuation
        }
        waiting?.resume(with: result)
    }
}
