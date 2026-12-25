import Foundation

/// 端末間で共有する、サムネイルの決定（PC版 src/core/media/shared-cover.cjs と同じ規則。端末の機能を使わない計算だけ）。
/// shared/fixtures/cases.json の SharedCover〜 の例で、両方の結果が同じことを確かめる（ArtworkTests）。規則を変えるときは、両方を直す。
///
/// 同じ動画でも、読み取り方と保存した画質の違いで、選ぶ場面が端末によって変わる。そのため、先に決めた端末の結果を同期し、ほかの端末は同じ場面を自分の動画から取り出す。
/// 送るのは数字だけ（画像・動画・曲名は送らない）。
/// どちらを採るか：規則が新しいほう → 動画を最後まで調べたほう → 先にサーバーへ届いたほう（supabase/schema.sql の sync_thumbnails と同じ）。
enum SharedCover {
    private static let maxRule = 1_000_000, maxAt = 1_000_000_000, unit = 1000

    /// 画像がどの場面か。at：動画の何ミリ秒か（nil は、公開されている動画のサムネイル）。crop：切り抜く範囲 [左, 上, 幅, 高さ]（1000分の1単位。nil は全体）。
    /// どちらも整数にする（小数の丸めの違いで、同じ場面を別のものと数えないため）。
    struct View: Codable, Equatable, Sendable {
        var at: Int?
        var crop: [Int]?
        static let cover = View()

        init(at: Int? = nil, crop: [Int]? = nil) { self.at = at; self.crop = crop }

        /// 場面（秒・割合）から。
        init(seconds: Double, crop: [Double]?) {
            func rounded(_ value: Double, low: Int, high: Int) -> Int {
                guard value.isFinite else { return low }
                let scaled = (value * Double(SharedCover.unit)).rounded()
                if scaled <= Double(low) { return low }
                if scaled >= Double(high) { return high }
                return Int(scaled)
            }
            at = rounded(seconds, low: 0, high: SharedCover.maxAt)
            guard let crop, crop.count == 4, crop.allSatisfy(\.isFinite) else { return }
            let from = crop.prefix(2).map { rounded($0, low: 0, high: SharedCover.unit - 1) }
            self.crop = from + (0..<2).map { rounded(crop[$0 + 2], low: 1, high: SharedCover.unit - from[$0]) }
        }

        /// 動画の場面なら、その時刻（秒）と切り抜く範囲（割合）。公開されているサムネイルなら nil。
        var scene: SceneScan.Choice.Scene? {
            at.map { SceneScan.Choice.Scene(seconds: Double($0) / 1000, crop: crop?.map { Double($0) / Double(SharedCover.unit) }) }
        }

        /// 値がない項目も null として書く（省くと、JS側でまとめて送る行の形がそろわない）。
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(at, forKey: .at)
            try container.encode(crop, forKey: .crop)
        }
        private enum CodingKeys: String, CodingKey { case at, crop }
    }

    /// どちらを採るかを決める、規則の版と、調べた深さ。
    protocol Ranked {
        var rule: Int { get }
        var grade: Int { get }
    }

    /// 1曲の決定。rule：選び方の規則の版（ThumbnailRule.version）。grade：1＝動画を最後まで調べて決めた、0＝それ以外（音声だけを保存した曲など）。
    struct Decision: Ranked, Codable, Equatable, Sendable {
        var rule: Int
        var grade: Int
        var view: View

        var isValid: Bool {
            let unit = SharedCover.unit
            guard (1...SharedCover.maxRule).contains(rule), (0...1).contains(grade) else { return false }
            if let at = view.at, !(0...SharedCover.maxAt).contains(at) { return false }
            guard let crop = view.crop else { return true }
            return view.at != nil && crop.count == 4 && crop.allSatisfy { (0...unit).contains($0) } && crop[2] > 0 && crop[3] > 0
                && crop[0] + crop[2] <= unit && crop[1] + crop[3] <= unit
        }
    }

    /// この端末で決めた結果。view：今の画像がどの場面か（分からなければ nil）。wait：公開されているサムネイルを、まだ確かめられていない。declined：この端末では使えないと分かった決定（配信が終わった動画など）。
    struct Own: Ranked, Equatable, Sendable {
        var rule: Int
        var grade: Int
        var view: View?
        var wait = false
        var declined: View?
    }

    /// a が b より優先されるか。同じなら false（先に届いたほうを残す）。
    static func stronger(_ a: any Ranked, than b: (any Ranked)?) -> Bool {
        guard let b else { return true }
        return a.rule > b.rule || (a.rule == b.rule && a.grade > b.grade)
    }

    /// 届いた決定を、この端末の曲に使うか。rule：この端末の規則の版。hasVideo：動画を保存しているか。
    static func adopts(_ shared: Decision, own: Own?, rule: Int, hasVideo: Bool) -> Bool {
        guard shared.rule >= rule, shared.grade == 1 || !hasVideo else { return false }
        if let own, stronger(own, than: shared) || own.declined == shared.view { return false }
        return true
    }

    /// まだ反映していないか。場面が同じでも、この端末の結果が古い規則のもの・動画を調べていないもの・表紙を確かめていないものなら、調べ直さずに届いた決定で決め終える。
    static func pending(_ shared: Decision, own: Own?, rule: Int, hasVideo: Bool) -> Bool {
        guard adopts(shared, own: own, rule: rule, hasVideo: hasVideo) else { return false }
        guard let own, own.view == shared.view else { return true }
        return own.rule < rule || own.grade < shared.grade || own.wait
    }

    /// 端末間でやり取りする1行。
    struct Row: Ranked, Codable, Equatable, Sendable {
        var key: String
        var rule: Int
        var grade: Int
        var view: View
        var decision: Decision { Decision(rule: rule, grade: grade, view: view) }
    }
}

/// 受け取った決定の保存（Application Support/FavecusPlayer/shared-covers.json）と、同期の窓口（PC版 shared-cover-store.cjs と同じ方針）。
/// ・残すのは、受け取った決定と、どこまで受け取ったか（cursor）だけ。この端末の決定は ArtworkStore.Pick にある。
/// ・ファイルが壊れた・消えたときは、最初から受け取り直す（画像と曲には影響しない）。
@MainActor
final class SharedCoverStore {
    private struct Document: Codable {
        var version = 1
        var cursor = 0
        var items: [String: SharedCover.Decision] = [:]
    }

    private let fileURL: URL
    private let aliasesProvider: () -> [[String: String]]
    private var document: Document
    private var hasAvKeys = false
    /// 送る行（この端末で決め終えていて、受け取った決定より優先されるもの）。
    var rows: () -> [SharedCover.Row] = { [] }
    /// 新しく受け取った曲のキー（av・BV のどちらの形も含む）。
    var onArrived: ((Set<String>) -> Void)?

    init(directory: URL, aliasesProvider: @escaping () -> [[String: String]] = { [] }) {
        fileURL = directory.appendingPathComponent("shared-covers.json")
        self.aliasesProvider = aliasesProvider
        document = AtomicJsonFile.readProtected(Document.self, from: fileURL, validate: { $0.version == 1 && $0.cursor >= 0 }) ?? Document()
        document.items = document.items.filter { FavoritesStore.isSyncKey($0.key) && $0.value.isValid }
        noteAvKeys()
    }

    private static let avPrefix = "bili-av:"
    private func noteAvKeys() { hasAvKeys = document.items.keys.contains { $0.hasPrefix(Self.avPrefix) } }

    /// 同じ動画を指す、もう一方の形のキー（確認済みの av・BV の対応から）。
    private func otherForm(of key: String) -> String? {
        let parts = key.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3 else { return nil }
        let isAv = parts[0] == "bili-av"
        guard let alias = aliasesProvider().first(where: { $0[isAv ? "aid" : "bvid"] == parts[1] }), let id = alias[isAv ? "bvid" : "aid"] else { return nil }
        return (isAv ? "bili:" : Self.avPrefix) + id + ":" + parts[2]
    }

    /// 受け取った決定（なければ nil）。
    func decision(for key: String) -> SharedCover.Decision? {
        let direct = document.items[key]
        // 曲のキーは、対応が分かっていれば BV の形。相手の端末が対応を知らないときだけ、av の形で届く
        guard hasAvKeys, let form = otherForm(of: key), let other = document.items[form] else { return direct }
        return SharedCover.stronger(other, than: direct) ? other : direct
    }

    // MARK: 同期（sync-counts.cjs の thumbnails アダプター。JSの host から呼ばれる）

    func syncRead(deviceId: String) -> String? {
        struct State: Encodable { var deviceId: String, cursor: Int }
        return (try? JSONEncoder().encode(State(deviceId: deviceId, cursor: document.cursor))).map { String(decoding: $0, as: UTF8.self) }
    }

    /// 保存できなければ、受け取る前に戻す（次の同期でもう一度受け取る）。
    func syncApply(_ json: String) {
        struct Payload: Decodable { var rows: [SharedCover.Row], cursor: Int }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(json.utf8)) else { return }
        let rows = payload.rows.filter { FavoritesStore.isSyncKey($0.key) && $0.decision.isValid }
        var next = document
        for row in rows { next.items[row.key] = row.decision }
        next.cursor = max(document.cursor, payload.cursor)
        guard (try? AtomicJsonFile.write(next, to: fileURL, backup: true)) != nil else { return }
        document = next
        noteAvKeys()
        guard !rows.isEmpty else { return }
        let keys = rows.map(\.key)
        onArrived?(Set(keys + keys.compactMap { otherForm(of: $0) }))
    }

    func syncRows() -> String? { (try? JSONEncoder().encode(rows())).map { String(decoding: $0, as: UTF8.self) } }

    /// 同期のリンクを外したとき。
    func resetSync() {
        document = Document()
        hasAvKeys = false
        try? AtomicJsonFile.write(document, to: fileURL, backup: true)
    }
}

/// 決め終えた曲を、まとめて送る。1曲ごとに同期すると、通信と保存の回数が増えすぎるため（PC版 CoverBatch と同じ）。
@MainActor
final class CoverBatch {
    private let limit: Int, wait: UInt64, send: () -> Void
    private var count = 0
    private var timer: Task<Void, Never>?

    init(limit: Int = 50, seconds: Double = 600, send: @escaping () -> Void) {
        self.limit = limit
        self.send = send
        wait = UInt64(seconds * 1_000_000_000)
    }

    func add() {
        count += 1
        if count >= limit { flush(); return }
        guard timer == nil else { return }
        let delay = wait
        timer = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            if !Task.isCancelled { self?.flush() }
        }
    }

    func flush() {
        timer?.cancel()
        timer = nil
        guard count > 0 else { return }
        count = 0
        send()
    }
}
