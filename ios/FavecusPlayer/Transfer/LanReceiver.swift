import Foundation
import UIKit

/// 同じWi-FiのPCから、このiPhoneに届いていない動画・音声と、PCで設定したサムネイルを受け取る（つなぐ → 調べる → 選ぶ → 受け取る）。
/// ライブラリ（曲・リスト）は変えない。1件ごとに確定するので、途中で止めても、次は残りから続けられる。
@MainActor
final class LanReceiver: ObservableObject {
    enum Kind: CaseIterable, Hashable { case local, video, audio, cover }

    /// PCへ頼む1件。
    struct Item {
        let path: String
        let kind: Kind
        let bytes: Int64
        /// ローカル曲とそのサムネイル：置き場での名前（同じファイルを使う曲が複数あれば、その数だけ）。
        var targets: [String] = []
        /// サムネイル：中身のSHA-256。
        var hash = ""
        /// 保存済みの動画・音声：記録と、曲のキー。
        var record: ImportDownload?
        var key = ""
    }

    struct Plan {
        let items: [Item]

        /// 種類を選んだときに受け取るもの。動画も受け取る曲は、動画から音声を再生できるので、音声を重ねて受け取らない。
        func chosen(_ kinds: Set<Kind>) -> [Item] {
            let videos = kinds.contains(.video) ? Set(items.filter { $0.kind == .video }.map(\.key)) : []
            return items.filter { kinds.contains($0.kind) && !($0.kind == .audio && videos.contains($0.key)) }
        }
    }

    struct Progress: Equatable {
        var done = 0
        let total: Int
        var bytes: Int64 = 0
        let totalBytes: Int64
    }

    struct Outcome: Equatable {
        /// 動画・音声の数。
        var received = 0
        /// サムネイルの数。
        var covers = 0
        var failed = 0
        /// 受け取らないまま終わった数（中止・切断・空き容量不足）と、その理由。
        var left = 0
        var reason: String?

        var text: String {
            var parts: [String] = []
            let arrived = [received > 0 ? "動画・音声\(received)件" : nil, covers > 0 ? "サムネイル\(covers)件" : nil].compactMap { $0 }
            if !arrived.isEmpty { parts.append(arrived.joined(separator: "と") + "を受け取りました。") }
            if failed > 0 { parts.append("\(failed)件は、このiPhoneで使えない形式か、PCのファイルが変わったため、受け取れませんでした。") }
            if let reason { parts.append(reason) }
            if left > 0 { parts.append("残りの\(left)件は、もう一度受け取ると続きから届きます。") }
            return parts.isEmpty ? "新しく受け取るものはありませんでした。" : parts.joined(separator: "\n")
        }
    }

    enum Phase {
        case idle
        case confirming(LanLink)
        case checking
        case choosing(Plan)
        case receiving(Progress)
        case done(Outcome)
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    /// つないでいるPCの名前。
    @Published private(set) var paired: String?
    /// 受け取る範囲（リストのID。"*" は、すべて）。
    @Published private(set) var scope = "*"
    /// 範囲を変えて、選び直しているところ（終わるまで、受け取りを始めない）。
    @Published private(set) var isPlanning = false
    /// 受け取りの画面を開いているか。閉じている間に終わったときは、短く知らせる。
    var isPresented = false

    private let vault: SessionVault
    private let store: LibraryStore
    private let core: SharedCore
    private let downloads: DownloadService?
    private let patience: Double
    private var link: LanLink?
    private var list: LanList?
    private var work: Task<Void, Never>?
    /// 調べる・選び直すたびに増やす。古い作業の結果で、新しい画面を上書きしない。
    private var round = 0
    private var reconnecting: Task<LanError?, Never>?
    private var refreshed = Date.distantPast

    init(vault: SessionVault, store: LibraryStore, core: SharedCore, downloads: DownloadService?, patience: Double = 20) {
        self.vault = vault
        self.store = store
        self.core = core
        self.downloads = downloads
        self.patience = patience
        reload()
    }

    var isReceiving: Bool { if case .receiving = phase { return true } else { return false } }

    /// 新しい作業を始める：調べている・選び直している途中のものは、やめる。受け取っている間は呼ばない。
    private func begin() -> Int {
        work?.cancel()
        isPlanning = false
        round += 1
        return round
    }

    // MARK: つなぐ

    /// 起動してから初めてロックを解除するまでは読めないため、画面を開くたびに確かめる。
    func reload() {
        guard link == nil, let text = vault.get(), let saved = try? JSONDecoder().decode(LanLink.self, from: Data(text.utf8)) else { return }
        link = saved
        paired = saved.name
    }

    /// QRコードのURLを受け取る。外から開けるURLなので、確かめてからつなぐ。
    func open(_ url: URL) {
        guard !isReceiving else {
            Toast.show("受け取っている間は、QRコードを読み取れません。終わるか中止してから、もう一度読み取ってください。")
            return
        }
        _ = begin()
        reload()
        if let next = LanLink.parse(url) {
            // つないだことのあるPC（証明書も合言葉も同じ）なら、アドレスだけを新しくして、そのまま調べる
            if let link, link.fingerprint == next.fingerprint, link.token == next.token {
                do { try remember(next) } catch { phase = .failed(ErrorText.safe(error)); return }
                check()
            } else { phase = .confirming(next) }
        } else { phase = .failed("このQRコードは使えません。PCとiPhoneのFavecusPlayerを、同じバージョンにしてください。") }
    }

    func confirm() {
        guard case .confirming(let next) = phase else { return }
        do { try remember(next) } catch { phase = .failed(ErrorText.safe(error)); return }
        check()
    }

    func forget() {
        guard !isReceiving else { return }
        _ = begin()
        vault.clear()
        link = nil
        list = nil
        paired = nil
        phase = .idle
    }

    private func remember(_ next: LanLink) throws {
        try vault.set(String(decoding: try JSONEncoder().encode(next), as: UTF8.self))
        link = next
        paired = next.name
    }

    // MARK: 調べる

    func check() {
        guard !isReceiving else { return }
        let mine = begin()
        reload()
        guard let link else { phase = .idle; return }
        phase = .checking
        work = Task {
            let client = LanClient(link: link)
            defer { client.close() }
            do {
                // QRコードから起動した直後は、ライブラリと保存の記録を読み込み終えるまで待つ
                for _ in 0..<150 where !ready { try await Task.sleep(nanoseconds: 200_000_000) }
                guard ready else { throw LanError.message("ライブラリを読み込めていません。少し待ってから、もう一度お試しください。") }
                try await client.connect(patience: patience)
                let found = try await client.list()
                guard mine == round else { return }
                if !found.hosts.isEmpty, found.hosts != link.hosts {
                    var moved = link
                    moved.hosts = Array(found.hosts.prefix(8))
                    try? remember(moved) // 覚えられなくても、いまの受け取りには使える
                }
                list = found
                if scope != "*", store.document?.playlists.contains(where: { $0.id == scope }) != true { scope = "*" } // 前に選んだリストが、もうない
                let plan = try await makePlan()
                if mine == round { phase = .choosing(plan) }
            } catch {
                if mine == round { phase = error is CancellationError ? .idle : .failed(ErrorText.safe(error)) }
            }
        }
    }

    private var ready: Bool { store.isReady && downloads?.isStarted ?? true }

    /// 範囲を変えて、選び直す（PCへは聞き直さない）。
    func choose(scope next: String) {
        guard case .choosing = phase, next != scope else { return }
        let mine = begin()
        scope = next
        isPlanning = true
        work = Task {
            do {
                let plan = try await makePlan()
                guard mine == round else { return }
                phase = .choosing(plan)
            } catch {
                guard mine == round else { return }
                phase = .failed(ErrorText.safe(error))
            }
            isPlanning = false
        }
    }

    private struct Fills: Decodable {
        struct Fill: Decodable { let from: String; let to: String }
        let error: String?
        let fills: [Fill]?
    }

    /// PCのローカル曲を、この端末のどの曲へ入れるか（PCでの名前 → この端末での名前）。ZIPの取り込みと同じ規則（共通JS）で決める。existing にあるファイルの曲は除く。
    private func fills(_ locals: [LanList.Local], existing: [String], names: Set<String>) async throws -> [String: [String]] {
        let request = try JSONSerialization.data(withJSONObject: ["text": store.currentText, "locals": locals.map { ["id": $0.id, "fileName": $0.fileName] }, "existing": existing] as [String: Any])
        let response = try JSONDecoder().decode(Fills.self, from: Data(try await core.callAsync("TransferFills", String(decoding: request, as: UTF8.self)).utf8))
        if let message = response.error { throw LanError.message(message) }
        var targets: [String: [String]] = [:]
        for fill in response.fills ?? [] where names.contains(fill.to) && fill.to == URL(fileURLWithPath: fill.to).lastPathComponent && !fill.to.hasPrefix(".") { targets[fill.from, default: []].append(fill.to) }
        return targets
    }

    private func makePlan() async throws -> Plan {
        guard let list, let document = store.document else { return Plan(items: []) }
        let all = document.playlists.flatMap(\.entries), chosen = Self.entries(of: document, in: scope)
        var items: [Item] = []
        let names = Set(chosen.compactMap(\.fileName))
        // ローカル曲：この端末に、まだファイルがない曲
        var targets = try await fills(list.locals, existing: Array(store.mediaFiles), names: names)
        for local in list.locals {
            if let names = targets.removeValue(forKey: local.fileName) { items.append(Item(path: "/v1/file/local/\(local.fileName)", kind: .local, bytes: local.bytes, targets: names)) }
        }
        // PCで設定したサムネイル：曲のファイルをもう受け取った曲も含めて、まだ届いていない・PCで変えた画像
        if let artwork = downloads?.artwork, !list.covers.isEmpty {
            let places = try await fills(list.locals, existing: [], names: names)
            for cover in list.covers {
                var missing: [String] = []
                for name in places[cover.fileName] ?? [] {
                    let here = await artwork.hasOwnCover("local:" + name, bytes: cover.bytes, hash: cover.hash)
                    if !here { missing.append(name) }
                }
                if !missing.isEmpty { items.append(Item(path: "/v1/file/cover/\(cover.fileName)", kind: .cover, bytes: cover.bytes, targets: missing, hash: cover.hash)) }
            }
        }
        // 保存済みの動画・音声：いまのライブラリの曲と照らし合わせる（キーは全体で求めてから、範囲で絞る）
        if let downloads {
            let computed = await downloads.refreshKeys(entries: all), keys = Set(chosen.compactMap { computed[$0.id] })
            var seen = Set<String>()
            for (record, key) in await downloads.missing(records: list.saved, keys: keys) where seen.insert("\(key)|\(record.kind)").inserted {
                items.append(Item(path: "/v1/file/saved/\(record.media)", kind: record.kind == "video" ? .video : .audio, bytes: record.bytes, record: record, key: key))
            }
        }
        return Plan(items: items)
    }

    /// リストと、その中のリストの曲。
    static func entries(of document: LibraryDocument, in scope: String) -> [EntryItem] {
        guard scope != "*" else { return document.playlists.flatMap(\.entries) }
        let lists = Dictionary(document.playlists.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seen = Set<String>(), next = [scope], found: [EntryItem] = []
        while let id = next.popLast() {
            guard let list = lists[id], seen.insert(id).inserted else { continue }
            found += list.entries
            next += list.childIds
        }
        return found
    }

    // MARK: 受け取る

    func receive(_ kinds: Set<Kind>) {
        guard case .choosing(let plan) = phase, !isPlanning, let link else { return }
        let items = plan.chosen(kinds)
        guard !items.isEmpty else { return }
        phase = .receiving(Progress(total: items.count, totalBytes: items.reduce(0) { $0 + $1.bytes }))
        work = Task {
            let outcome = await run(items, link)
            phase = isPresented ? .done(outcome) : .idle
            if !isPresented { Toast.show(outcome.text) }
        }
    }

    /// 受け取りを中止する。受け取り終えた分は残る。
    func stop() {
        work?.cancel()
        reconnecting?.cancel()
    }

    /// 結果や選ぶ画面を閉じる（受け取っている間は、続ける）。
    func dismissed() {
        isPresented = false
        guard !isReceiving else { return }
        _ = begin()
        phase = .idle
    }

    /// postponed：この1件だけ何度も切れたので、あとに回す。stopped：続けられないので、全体を止める。
    private enum Step { case received(Kind), skipped, failed, postponed, stopped(String?) }

    private func run(_ items: [Item], _ link: LanLink) async -> Outcome {
        let client = LanClient(link: link), meter = LanMeter()
        // 受け取っている間は、画面を自動で消さない（消えると、しばらくして通信が止まるため）
        UIApplication.shared.isIdleTimerDisabled = true
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "favecus-lan") { UIApplication.shared.endBackgroundTask(background); background = .invalid }
        let ticker = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if case .receiving(var progress) = phase {
                    progress.bytes = min(max(meter.value, 0), progress.totalBytes)
                    phase = .receiving(progress)
                }
            }
        }
        defer {
            ticker.cancel()
            client.close()
            store.refreshMedia()
            UIApplication.shared.isIdleTimerDisabled = false
            if background != .invalid { UIApplication.shared.endBackgroundTask(background) }
        }
        var outcome = Outcome()
        do {
            try store.prepareMediaDirectory()
            try await client.connect(patience: patience)
        } catch {
            return Outcome(left: items.count, reason: error is CancellationError ? nil : ErrorText.safe(error))
        }
        var finished = 0, ended = false
        await withTaskGroup(of: Step.self) { group in
            var waiting = items[...]
            for _ in 0..<3 {
                if let item = waiting.popFirst() { group.addTask { await self.take(item, client, meter) } }
            }
            while let step = await group.next() {
                switch step {
                case .received(let kind): if kind == .cover { outcome.covers += 1 } else { outcome.received += 1 }
                case .skipped: break
                case .failed: outcome.failed += 1
                case .postponed: outcome.left += 1
                case .stopped(let reason):
                    if !ended { outcome.reason = reason }
                    ended = true
                    group.cancelAll()
                    continue
                }
                finished += 1
                if case .receiving(var progress) = phase {
                    progress.done = finished
                    phase = .receiving(progress)
                }
                if !ended, let item = waiting.popFirst() { group.addTask { await self.take(item, client, meter) } }
            }
        }
        outcome.left += items.count - finished
        return outcome
    }

    private func take(_ item: Item, _ client: LanClient, _ meter: LanMeter) async -> Step {
        var tries = 0
        while true {
            if Task.isCancelled { return .stopped(nil) }
            do { try DownloadService.ensureSpace(for: item.bytes, at: store.mediaDirectory) } catch { return .stopped(ErrorText.safe(error)) }
            let part = LanMeter()
            do {
                let placed = try await place(item, client) { meter.add($0); part.add($0) }
                meter.add(item.bytes - part.value)
                return placed ? .received(item.kind) : .skipped
            } catch is CancellationError {
                return .stopped(nil)
            } catch LanError.refused {
                return .stopped(LanError.refused.description)
            } catch LanError.unreachable(_) {
                meter.add(-part.value)
                tries += 1
                if let problem = await reconnect(client) { return .stopped(Task.isCancelled ? nil : problem.description) }
                if tries >= 3 { meter.add(item.bytes); return .postponed }
            } catch LanError.changed, is UnplayableMedia {
                meter.add(item.bytes - part.value)
                return .failed
            } catch LanError.message(_) { // PCで、いまは読み取れない（ほかのアプリが使っているなど）
                meter.add(item.bytes - part.value)
                return .postponed
            } catch { // 空き容量・記録の保存など、このiPhoneの側の失敗：続けても同じなので止める
                return .stopped(Task.isCancelled ? nil : ErrorText.safe(error))
            }
        }
    }

    /// つながり直すのを待つ。同時に受け取っている分が、いっしょに待つ。つながらなければ、その理由を返す。
    private func reconnect(_ client: LanClient) async -> LanError? {
        if let reconnecting { return await reconnecting.value }
        let task = Task { () -> LanError? in
            do { try await client.connect(patience: patience); return nil }
            catch { return error as? LanError ?? .unreachable(0) }
        }
        reconnecting = task
        let problem = await task.value
        reconnecting = nil
        return problem
    }

    /// 1件を受け取って、使える場所へ置く。受け取っている間に要らなくなったときは、false を返す。
    private func place(_ item: Item, _ client: LanClient, progress: @escaping @Sendable (Int64) -> Void) async throws -> Bool {
        if let record = item.record {
            guard let downloads else { return false }
            return try await downloads.adopt(record, key: item.key) { try await client.download(item.path, bytes: item.bytes, to: $0, progress: progress) }
        }
        if item.kind == .cover { return try await placeCover(item, client, progress: progress) }
        let manager = FileManager.default, folder = store.mediaDirectory
        let staging = folder.appendingPathComponent(".import-" + UUID().uuidString, isDirectory: true)
        defer { try? manager.removeItem(at: staging) } // 自分で作った一時フォルダーだけを消す
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        let file = staging.appendingPathComponent("file")
        try await client.download(item.path, bytes: item.bytes, to: file, progress: progress)
        // 受け取っている間に、曲が消えた・ファイルが置かれたときは、入れない（置き換えない）
        let names = localNames
        let targets = item.targets.filter { names.contains($0) && !manager.fileExists(atPath: folder.appendingPathComponent($0).path) }
        for name in targets.dropLast() { try manager.copyItem(at: file, to: folder.appendingPathComponent(name)) }
        guard let last = targets.last else { return false }
        try manager.moveItem(at: file, to: folder.appendingPathComponent(last))
        if Date().timeIntervalSince(refreshed) > 3 { refreshed = Date(); store.refreshMedia() } // 終わりを待たずに、再生できるようにする
        return true
    }

    /// いまのライブラリにあるローカル曲のファイル名。
    private var localNames: Set<String> { Set((store.document?.playlists ?? []).flatMap(\.entries).compactMap(\.fileName)) }

    private func placeCover(_ item: Item, _ client: LanClient, progress: @escaping @Sendable (Int64) -> Void) async throws -> Bool {
        guard let artwork = downloads?.artwork else { return false }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("favecus-cover-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try await client.download(item.path, bytes: item.bytes, to: file, progress: progress)
        let names = localNames, keys = item.targets.filter(names.contains).map { "local:" + $0 }
        guard !keys.isEmpty else { return false }
        guard try await artwork.setOwnCover(from: file, hash: item.hash, for: keys) else { throw LanError.changed }
        return true
    }

    #if DEBUG
    /// 画面確認用（シミュレーターのスクリーンショット）。
    func showDemo(_ name: String) {
        let link = LanLink(name: "DESKTOP-DEMO", port: 38917, hosts: ["192.168.1.10"], fingerprint: "", token: "")
        paired = link.name
        var items = (0..<48).map { Item(path: "\($0)", kind: $0 < 12 ? .local : ($0 < 40 ? .video : .audio), bytes: 12_600_000, key: "\($0)") }
        items += (0..<5).map { Item(path: "cover-\($0)", kind: .cover, bytes: 340_000) }
        switch name {
        case "confirm": phase = .confirming(link)
        case "checking": phase = .checking
        case "receiving": phase = .receiving(Progress(done: 18, total: 53, bytes: 231_000_000, totalBytes: 604_800_000))
        case "done": phase = .done(Outcome(received: 31, covers: 5, failed: 1, left: 16, reason: LanError.unreachable(-1004).description))
        case "failed": phase = .failed(LanError.unreachable(-1004).description)
        default: phase = .choosing(Plan(items: items))
        }
    }
    #endif
}

/// 受け取った量。通信の側（別のスレッド）から足す。
final class LanMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var total: Int64 = 0

    var value: Int64 { lock.withLock { total } }
    func add(_ bytes: Int64) { lock.withLock { total += bytes } }
}
