import Foundation

/// 保存の1件分の作業（取得先の一覧と進み具合）。アプリが終了・再起動しても続けられるよう、ファイルとして残す。
/// 署名つきの配信URLを含むため、バックアップ対象外の保存先に置き、ログ・保存記録（downloads.json）・メッセージには出さない。
struct JobStream: Codable, Equatable {
    var urls: [String]
    var size: Int
    var ext: String
    var urlIndex: Int = 0
}

struct DownloadJob: Codable, Equatable {
    var id: String
    var key: String
    var kind: String
    var title: String
    var quality: Int
    var duration: Double
    var layout: String
    var streams: [JobStream]
    var createdAt: Double
    var referer: String? = nil
    var thumbnailURL: String? = nil
    var thumbnailVideo: ThumbnailVideoStream? = nil
    var probeVideo: ThumbnailVideoStream? = nil
    var retryCount: Int = 0
    var requestedHeight: Int = 720
    var codec: String? = nil
    var preferHevc: Bool = false
    /// HEVCの結合に失敗し、H.264で取り直しているときの、失敗の内容。
    var hevcFailure: String? = nil

    var recordId: String { "\(key)|\(kind)" }

    init(id: String, key: String, kind: String, title: String, quality: Int, duration: Double, layout: String, streams: [JobStream], createdAt: Double, referer: String? = nil, thumbnailURL: String? = nil, thumbnailVideo: ThumbnailVideoStream? = nil, probeVideo: ThumbnailVideoStream? = nil, retryCount: Int = 0, requestedHeight: Int = 720, codec: String? = nil, preferHevc: Bool = false) {
        self.id = id
        self.key = key
        self.kind = kind
        self.title = title
        self.quality = quality
        self.duration = duration
        self.layout = layout
        self.streams = streams
        self.createdAt = createdAt
        self.referer = referer
        self.thumbnailURL = thumbnailURL
        self.thumbnailVideo = thumbnailVideo
        self.probeVideo = probeVideo
        self.retryCount = retryCount
        self.requestedHeight = requestedHeight
        self.codec = codec
        self.preferHevc = preferHevc
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        key = try c.decode(String.self, forKey: .key)
        kind = try c.decode(String.self, forKey: .kind)
        title = try c.decode(String.self, forKey: .title)
        quality = try c.decode(Int.self, forKey: .quality)
        duration = try c.decode(Double.self, forKey: .duration)
        layout = try c.decode(String.self, forKey: .layout)
        streams = try c.decode([JobStream].self, forKey: .streams)
        createdAt = try c.decode(Double.self, forKey: .createdAt)
        referer = try c.decodeIfPresent(String.self, forKey: .referer)
        thumbnailURL = try c.decodeIfPresent(String.self, forKey: .thumbnailURL)
        thumbnailVideo = try c.decodeIfPresent(ThumbnailVideoStream.self, forKey: .thumbnailVideo)
        probeVideo = try c.decodeIfPresent(ThumbnailVideoStream.self, forKey: .probeVideo)
        // 旧版で保存されたジョブ JSON との後方互換を維持する
        retryCount = try c.decodeIfPresent(Int.self, forKey: .retryCount) ?? 0
        requestedHeight = try c.decodeIfPresent(Int.self, forKey: .requestedHeight) ?? (quality > 0 ? quality : 720)
        codec = try c.decodeIfPresent(String.self, forKey: .codec)
        preferHevc = try c.decodeIfPresent(Bool.self, forKey: .preferHevc) ?? false
        hevcFailure = try c.decodeIfPresent(String.self, forKey: .hevcFailure)
    }
}

enum StreamStatus: Equatable {
    case done(URL)
    case failed(String, refused: Bool, retryable: Bool)
    case pending
}

/// 配信先からの取得。iPhoneでは、アプリが背面・画面ロック中でも続く background の URLSession で動かす
/// （アプリを上へスワイプして終了した場合は、iOSの仕様で取得が止まる）。テストでは、決まった応答を返す通常の設定へ差し替える。
/// 取得の結果は、ファイルで残す（取得できた分は staging/stream-N.ext、失敗は stream-N.err）ので、再起動後も実際のファイルから状態を決められる。
/// 続けても同じ結果になる拒否（401/412/429）は、別の候補へ進まず止める。403 は PC 版と同じく次の候補 URL を試す。Cookieは付けない。
final class BackgroundTransfers: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    static let identifier = "app.favecus.player.downloads"
    /// AppDelegate が受け取った、背面で終わった通信の完了通知（identifier ごと。MainActor 上で保護）。
    @MainActor static var pendingCompletion: [String: () -> Void] = [:]
    @MainActor private static var eventsFinished: Set<String> = []

    /// AppDelegate から：背面の通信の完了通知を登録する（先に終了イベントが届いていれば、すぐ呼ぶ）。
    @MainActor static func register(identifier: String, completion: @escaping () -> Void) {
        if eventsFinished.remove(identifier) != nil { completion() } else { pendingCompletion[identifier] = completion }
    }

    static func backgroundConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.background(withIdentifier: identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.waitsForConnectivity = true // 背面のセッションでは無視され、常に接続を待つ（Appleの仕様）。待ち続けたままにならないよう、受信の途絶は restartStalled で検知する
        configuration.timeoutIntervalForResource = 6 * 3600 // 既定は7日。進まない取得を、いつまでも残さない
        return configuration
    }

    private let identifier: String
    private let jobsDirectory: URL
    private let stagingRoot: URL
    private let wifiOnly: @Sendable () -> Bool
    private var session: URLSession!
    private let lock = NSLock()
    private var written: [String: [Int: Int64]] = [:]
    private var totals: [String: Int64] = [:]
    private var lastProgressSent: [String: Date] = [:]
    private var jobsCache: [String: DownloadJob] = [:]
    private var jobsCacheLoaded = false
    private var resumes: [String: Int] = [:] // 通信の途中切れからの再開の回数（取得の単位ごと）
    private var resumedTaskIds: Set<Int> = [] // withResumeData で途中再開したタスク識別子（206 offset>0 許容判定）
    private var cancelling: Set<String> = [] // アプリ自身が取り消したジョブ（それ以外の取り消し＝システムによる中断は、失敗として残す）
    private var removed: Set<String> = [] // 削除済みジョブ（遅れて届くデリゲート通知で .err を復活させない）
    private var activity: [String: Date] = [:] // 取得の単位（ジョブID#番号）ごとの、最後にデータを受け取った（または始めた）時刻
    private var restarting: Set<Int> = [] // 受信が途絶えたため、アプリ自身が取り直しているタスク（taskIdentifier 単位）
    private var _onChange: (@Sendable (String) -> Void)?
    private var _onProgress: (@Sendable (String, Double) -> Void)?
    /// 取得の状態が変わった（ジョブID）。
    var onChange: (@Sendable (String) -> Void)? {
        get { lock.withLock { _onChange } }
        set { lock.withLock { _onChange = newValue } }
    }
    /// 進み具合（ジョブID、0〜1）。
    var onProgress: (@Sendable (String, Double) -> Void)? {
        get { lock.withLock { _onProgress } }
        set { lock.withLock { _onProgress = newValue } }
    }

    init(configuration: URLSessionConfiguration, identifier: String = BackgroundTransfers.identifier, jobsDirectory: URL, stagingRoot: URL, wifiOnly: @escaping @Sendable () -> Bool = { false }) {
        self.identifier = identifier
        self.jobsDirectory = jobsDirectory
        self.stagingRoot = stagingRoot
        self.wifiOnly = wifiOnly
        super.init()
        let copy = configuration.copy() as? URLSessionConfiguration ?? configuration
        copy.httpCookieStorage = nil
        copy.httpShouldSetCookies = false
        session = URLSession(configuration: copy, delegate: self, delegateQueue: nil)
    }

    func invalidate() {
        session.invalidateAndCancel()
    }

    // MARK: 場所

    func staging(_ id: String) -> URL { stagingRoot.appendingPathComponent(".dl-\(id)", isDirectory: true) }
    private func jobFile(_ id: String) -> URL { jobsDirectory.appendingPathComponent("\(id).json") }
    private func streamFile(_ job: DownloadJob, _ index: Int) -> URL { staging(job.id).appendingPathComponent("stream-\(index).\(job.streams[index].ext)") }
    private func errorFile(_ id: String, _ index: Int) -> URL { staging(id).appendingPathComponent("stream-\(index).err") }

    // MARK: ジョブ

    func jobs() -> [DownloadJob] {
        lock.withLock {
            if !jobsCacheLoaded {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: jobsDirectory.path)) ?? []
                for name in names where name.hasSuffix(".json") {
                    let id = String(name.dropLast(5))
                    if let loaded = readJobLocked(id) { jobsCache[id] = loaded }
                }
                jobsCacheLoaded = true
            }
            return jobsCache.values.sorted { $0.createdAt < $1.createdAt }
        }
    }

    func job(_ id: String) -> DownloadJob? {
        lock.withLock { jobLocked(id) }
    }

    private func readJobLocked(_ id: String) -> DownloadJob? {
        guard let data = try? Data(contentsOf: jobFile(id)), let job = try? JSONDecoder().decode(DownloadJob.self, from: data), job.id == id else { return nil }
        return job
    }

    private func jobLocked(_ id: String) -> DownloadJob? {
        if let cached = jobsCache[id] { return cached }
        if jobsCacheLoaded { return nil }
        guard let loaded = readJobLocked(id) else { return nil }
        jobsCache[id] = loaded
        return loaded
    }

    private func write(_ job: DownloadJob) throws {
        try FileManager.default.createDirectory(at: jobsDirectory, withIntermediateDirectories: true)
        var folder = jobsDirectory
        var values = URLResourceValues()
        values.isExcludedFromBackup = true // 署名つきの配信URLを含むため、バックアップに入れない
        try? folder.setResourceValues(values)
        try JSONEncoder().encode(job).write(to: jobFile(job.id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        jobsCache[job.id] = job
    }

    /// 取得を始める。取得先が1つもない（許可されていないホストだけ）ときは、何も始めずに失敗する。
    func start(_ job: DownloadJob) throws {
        if job.streams.isEmpty || job.streams.contains(where: { stream in !stream.urls.contains { URL(string: $0).map(MediaHostPolicy.isAllowed) == true } }) {
            throw DownloadError.message("保存可能な配信先がありません。")
        }
        try FileManager.default.createDirectory(at: staging(job.id), withIntermediateDirectories: true)
        lock.withLock {
            removed.remove(job.id)
            cancelling.remove(job.id)
            totals[job.id] = Int64(job.streams.reduce(0) { $0 + $1.size })
        }
        // 許可されたホストの候補だけを残して、1回で書き込んでから始める
        var next = job
        for index in next.streams.indices { next.streams[index].urls = next.streams[index].urls.filter { URL(string: $0).map(MediaHostPolicy.isAllowed) == true } }
        try lock.withLock { try write(next) }
        for index in next.streams.indices { try enqueue(next, index) }
    }

    private func enqueue(_ job: DownloadJob, _ index: Int) throws {
        let stream = job.streams[index]
        guard stream.urlIndex < stream.urls.count, let url = URL(string: stream.urls[stream.urlIndex]), MediaHostPolicy.isAllowed(url) else { throw DownloadError.message("保存可能な配信先がありません。") }
        var request = URLRequest(url: url)
        request.setValue(MediaHeaders.referer, forHTTPHeaderField: "Referer")
        request.setValue(MediaHeaders.origin, forHTTPHeaderField: "Origin")
        request.setValue(MediaHeaders.range, forHTTPHeaderField: "Range")
        request.setValue(MediaHeaders.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpShouldHandleCookies = false
        request.allowsCellularAccess = !wifiOnly()
        let task = session.downloadTask(with: request)
        task.taskDescription = "\(job.id)#\(index)"
        lock.lock(); activity["\(job.id)#\(index)"] = Date(); lock.unlock()
        task.resume()
    }

    func status(of job: DownloadJob) -> [StreamStatus] {
        job.streams.indices.map { index in
            let file = streamFile(job, index)
            if FileManager.default.fileExists(atPath: file.path) { return .done(file) }
            if let text = try? String(contentsOf: errorFile(job.id, index), encoding: .utf8) {
                if text.hasPrefix("refused:") { return .failed(String(text.dropFirst(8)), refused: true, retryable: false) }
                if text.hasPrefix("retry:") { return .failed(String(text.dropFirst(6)), refused: false, retryable: true) }
                return .failed(text.hasPrefix("error:") ? String(text.dropFirst(6)) : text, refused: false, retryable: false)
            }
            return .pending
        }
    }

    /// いま通信中（または待機中）のジョブ。
    func liveJobIds() async -> Set<String> {
        Set(await session.allTasks.compactMap { Self.parse($0.taskDescription)?.id })
    }

    /// 前面へ戻ったとき：背面の間は進み具合の通知が届かず、時刻が古いままなので、いまから数え直す（順調な取得を、止まったと誤判定しない）。
    func markForeground() {
        lock.lock()
        for key in activity.keys { activity[key] = Date() }
        lock.unlock()
    }

    /// 受信が一定時間まったく進まないジョブの、未完了の取得を取り直す：次の候補のURLがあればそちらで、なければ失敗として残す
    /// （背面のセッションは接続を待ち続けるため、止まったままの取得を検知する）。URLは記録しない。戻り値：取り直した・失敗にした取得の数。
    @discardableResult
    func restartStalled(_ id: String, idleFor: TimeInterval) async -> Int {
        guard let initial = self.job(id) else { return 0 }
        let pending = initial.streams.indices.filter { index in
            !FileManager.default.fileExists(atPath: streamFile(initial, index).path) && !FileManager.default.fileExists(atPath: errorFile(id, index).path)
        }
        guard !pending.isEmpty else { return 0 }
        // ジョブのどの取得にも動きがなければ、止まっているとみなす（再起動直後など、時刻が分からないときは、いまから数える）
        lock.lock()
        let times = initial.streams.indices.compactMap { activity["\(id)#\($0)"] }
        if times.isEmpty { for index in initial.streams.indices { activity["\(id)#\(index)"] = Date() } }
        let last = times.max() ?? Date()
        let idle = Date().timeIntervalSince(last)
        lock.unlock()
        guard idle >= idleFor else { return 0 }
        let tasks = await session.allTasks.filter { Self.parse($0.taskDescription)?.id == id }
        var handled = 0
        for index in pending {
            let description = "\(id)#\(index)"
            let step: (bytes: Int64, stream: JobStream, streamCount: Int, nextJob: DownloadJob?)? = lock.withLock {
                guard !removed.contains(id), !cancelling.contains(id), var latest = jobLocked(id),
                      latest.streams.indices.contains(index),
                      !FileManager.default.fileExists(atPath: streamFile(latest, index).path),
                      !FileManager.default.fileExists(atPath: errorFile(id, index).path) else { return nil }
                let bytes = written[id]?[index] ?? 0
                for task in tasks where task.taskDescription == description { restarting.insert(task.taskIdentifier) }
                written[id]?[index] = 0
                let currentStream = latest.streams[index]
                var advanced: DownloadJob? = nil
                if currentStream.urlIndex + 1 < currentStream.urls.count {
                    latest.streams[index].urlIndex += 1
                    if (try? write(latest)) != nil { advanced = latest }
                }
                return (bytes, currentStream, latest.streams.count, advanced)
            }
            guard let step else { continue }
            for task in tasks where task.taskDescription == description { task.cancel() }
            if let nextJob = step.nextJob, (try? enqueue(nextJob, index)) != nil {
                handled += 1
                continue
            }
            let wifi = wifiOnly() ? "・Wi-Fi接続時のみ保存がオン" : ""
            // 原因の切り分け用：どの配信先の候補で止まったか（ホスト名のみ。パス・検索条件・認証に関わる部分は出さない）と、何本目の取得か
            let hosts = step.stream.urls.compactMap { URL(string: $0)?.host }.joined(separator: " → ")
            let detail = "受信 \(ByteCountFormatter.string(fromByteCount: step.bytes, countStyle: .file))・候補 \(step.stream.urlIndex + 1)/\(max(step.stream.urls.count, 1))・\(Int(idle / 60))分 受信なし・\(index + 1)/\(step.streamCount)本目\(hosts.isEmpty ? "" : "・配信先 " + hosts)\(wifi)"
            fail(id, index, "取得が進みません（\(detail)）。時間を置いて、もう一度保存してください。", refused: false, retryable: true)
            handled += 1
        }
        return handled
    }

    func cancel(_ id: String) async {
        lock.lock(); cancelling.insert(id); lock.unlock()
        for task in await session.allTasks where Self.parse(task.taskDescription)?.id == id { task.cancel() }
    }

    /// ジョブの記録と作業フォルダを消す（取得中のものは、先に cancel する）。
    func remove(_ id: String) {
        lock.withLock {
            removed.insert(id)
            try? FileManager.default.removeItem(at: jobFile(id))
            try? FileManager.default.removeItem(at: staging(id))
            written[id] = nil
            totals[id] = nil
            lastProgressSent.removeValue(forKey: id)
            jobsCache.removeValue(forKey: id)
            cancelling.remove(id)
            resumes = resumes.filter { !$0.key.hasPrefix(id + "#") }
            activity = activity.filter { !$0.key.hasPrefix(id + "#") }
        }
    }

    private static func parse(_ description: String?) -> (id: String, index: Int)? {
        guard let description, let split = description.lastIndex(of: "#"), let index = Int(description[description.index(after: split)...]) else { return nil }
        return (String(description[..<split]), index)
    }

    private func fail(_ id: String, _ index: Int, _ text: String, refused: Bool, retryable: Bool = false) {
        let shouldNotify: Bool = lock.withLock {
            guard !removed.contains(id), jobLocked(id) != nil else { return false }
            try? FileManager.default.createDirectory(at: staging(id), withIntermediateDirectories: true)
            let prefix = refused ? "refused:" : (retryable ? "retry:" : "error:")
            try? (prefix + text).write(to: errorFile(id, index), atomically: true, encoding: .utf8)
            return true
        }
        if shouldNotify { onChange?(id) }
    }

    // MARK: URLSession

    /// 取得できなかった：拒否（401・412・429）以外は、次の候補のURLがあれば、そちらで試す。なければ失敗として残す。
    private func reject(_ id: String, _ index: Int, _ text: String, refused: Bool, retryable: Bool = false) {
        let nextJob: DownloadJob? = lock.withLock {
            guard !refused, !removed.contains(id), var job = jobLocked(id), index < job.streams.count, job.streams[index].urlIndex + 1 < job.streams[index].urls.count else { return nil }
            job.streams[index].urlIndex += 1
            guard (try? write(job)) != nil else { return nil }
            return job
        }
        if let nextJob, (try? enqueue(nextJob, index)) != nil { return }
        fail(id, index, text, refused: refused, retryable: retryable)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard let (id, index) = Self.parse(downloadTask.taskDescription) else { return }
        let ratio: Double? = lock.withLock {
            let now = Date()
            written[id, default: [:]][index] = totalBytesWritten
            activity["\(id)#\(index)"] = now
            if totals[id] == nil, let j = jobLocked(id) {
                totals[id] = Int64(j.streams.reduce(0) { $0 + $1.size })
            }
            let total = totals[id] ?? 0
            guard total > 0 else { return nil }
            let sum = written[id]?.values.reduce(0, +) ?? 0
            let value = min(1, Double(sum) / Double(total))
            if value < 1, let prev = lastProgressSent[id], now.timeIntervalSince(prev) < 0.15 { return nil }
            lastProgressSent[id] = now
            return value
        }
        if let ratio { onProgress?(id, ratio) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let resumed = lock.withLock { resumedTaskIds.remove(downloadTask.taskIdentifier) != nil }
        handleFinishedDownload(taskDescription: downloadTask.taskDescription, response: downloadTask.response, originalURL: downloadTask.originalRequest?.url, location: location, isResumed: resumed)
    }

    func handleFinishedDownload(taskDescription: String?, response rawResponse: URLResponse?, originalURL: URL?, location: URL, isResumed: Bool = false) {
        // このメソッドを抜けると一時ファイルが消えるため、確認と移動をここで終える。
        guard let (id, index) = Self.parse(taskDescription) else { return }
        let active: (job: DownloadJob, resumedByRecord: Bool)? = lock.withLock {
            guard !removed.contains(id), let job = jobLocked(id) else { return nil }
            let resumed = isResumed || (resumes["\(id)#\(index)"] ?? 0) > 0
            return (job, resumed)
        }
        guard let active, active.job.streams.indices.contains(index) else { return }
        let job = active.job
        guard let response = rawResponse as? HTTPURLResponse else { reject(id, index, "配信先の応答を確認できません。", refused: false, retryable: true); return }
        guard response.statusCode == 200 || response.statusCode == 206 else {
            let host = originalURL?.host.map { "・配信先 " + $0 } ?? ""
            let text = "配信先から取得できません（HTTP \(response.statusCode)\(host)）。時間を置いて再実行してください。"
            let refused = [401, 412, 429].contains(response.statusCode)
            let retryable = !refused && (response.statusCode == 403 || response.statusCode >= 500)
            reject(id, index, text, refused: refused, retryable: retryable)
            return
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)?.int64Value ?? -1
        if size <= 0 { reject(id, index, "取得したデータが空です。", refused: false, retryable: true); return }
        if response.statusCode == 206 {
            // 途中再開タスク（withResumeData）では bytes <offset>-<end>/<total>（offset > 0）を許可する（P0-13）。
            guard let rangeTotal = MediaHeaders.contentRangeTotal(response.value(forHTTPHeaderField: "Content-Range"), allowNonZeroStart: active.resumedByRecord), size == rangeTotal else {
                reject(id, index, "取得したサイズが想定と一致しません。", refused: false, retryable: true)
                return
            }
        } else if response.statusCode == 200,
                  let lengthHeader = response.value(forHTTPHeaderField: "Content-Length")?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let expectedLength = Int64(lengthHeader), expectedLength > 0, size != expectedLength {
            reject(id, index, "取得したサイズが想定と一致しません。", refused: false, retryable: true)
            return
        }
        if job.streams[index].size > 0, size != Int64(job.streams[index].size) { reject(id, index, "取得したサイズが想定と一致しません。", refused: false, retryable: true); return }
        let destination = streamFile(job, index)
        do {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            lock.withLock {
                if removed.contains(id) { try? FileManager.default.removeItem(at: staging(id)) }
            }
            let ns = error as NSError
            let fatalStorage = (ns.domain == NSCocoaErrorDomain && (ns.code == NSFileWriteOutOfSpaceError || ns.code == NSFileWriteNoPermissionError))
                || (ns.domain == NSPOSIXErrorDomain && [Int(ENOSPC), Int(EACCES), Int(EPERM), Int(EROFS)].contains(ns.code))
            let message = fatalStorage ? "空き容量または書き込み権限が不足しているため保存できません。" : "取得したファイルを保存できません。"
            fail(id, index, message, refused: fatalStorage, retryable: false)
            return
        }
        let shouldNotify = lock.withLock {
            guard !removed.contains(id) else {
                try? FileManager.default.removeItem(at: destination)
                try? FileManager.default.removeItem(at: staging(id))
                return false
            }
            return true
        }
        guard shouldNotify else { return }
        onChange?(id)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.withLock { _ = resumedTaskIds.remove(task.taskIdentifier) }
        guard let error, let (id, index) = Self.parse(task.taskDescription) else { return }
        if (error as? URLError)?.code == .cancelled {
            let own: Bool = lock.withLock { cancelling.contains(id) || removed.contains(id) || restarting.remove(task.taskIdentifier) != nil }
            if !own { fail(id, index, "中断されました。もう一度保存してください。", refused: false) } // システムによる取り消し（終了など）。既に削除済みのジョブは復活させない
            return
        }
        // 通信の途中切れ：OSが持つ再開用のデータがあれば、続きから取得し直す（同じURL。2回まで。Wi-Fiのみ設定・キャンセル中・削除済みは使わない）。
        if !wifiOnly(), let description = task.taskDescription, let data = (error as NSError).userInfo[NSURLSessionDownloadTaskResumeData] as? Data {
            let canRetry: Bool = lock.withLock {
                guard !removed.contains(id), !cancelling.contains(id) else { return false }
                let attempts = resumes[description, default: 0]
                if attempts < 2 { resumes[description] = attempts + 1; return true }
                return false
            }
            if canRetry {
                let retry = session.downloadTask(withResumeData: data)
                retry.taskDescription = description
                lock.withLock {
                    resumedTaskIds.insert(retry.taskIdentifier)
                    activity[description] = Date()
                }
                retry.resume()
                return
            }
        }
        // 通信の失敗（拒否ではない）：次の候補があれば、そちらで試す。なければ失敗として残す。
        let nextJob: DownloadJob? = lock.withLock {
            guard !removed.contains(id), !cancelling.contains(id), var job = jobLocked(id), index < job.streams.count, job.streams[index].urlIndex + 1 < job.streams[index].urls.count else { return nil }
            job.streams[index].urlIndex += 1
            guard (try? write(job)) != nil else { return nil }
            return job
        }
        if let nextJob, (try? enqueue(nextJob, index)) != nil { return }
        let code = (error as? URLError)?.code.rawValue ?? (error as NSError).code
        fail(id, index, "通信に失敗しました（コード \(code)）。", refused: false, retryable: true)
    }

    /// リダイレクト先も、許可したホストだけ。
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let url = request.url, MediaHostPolicy.isAllowed(url) { completionHandler(request) } else { completionHandler(nil) }
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        let identifier = identifier
        Task { @MainActor in
            if let completion = BackgroundTransfers.pendingCompletion.removeValue(forKey: identifier) { completion() } else { BackgroundTransfers.eventsFinished.insert(identifier) }
        }
    }
}
