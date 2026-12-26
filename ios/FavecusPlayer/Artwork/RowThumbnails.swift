import Combine
import SwiftUI
import UIKit

/// 一覧の行・再生キューのサムネイル。行に合う小さい大きさで裏で読み込み、読み終えた画像を、待っている行だけへすぐ届ける。
/// 画面全体の描き直し（ArtworkStore.revision）は起こさない。見えている行を先に、手が空いたら先読みを進める。
@MainActor
final class RowThumbnailLoader {
    enum Event {
        /// 読み込みが終わった（画像がなければ nil）。
        case loaded(String, UIImage?)
        /// 保存されている画像が変わった（nil は全部）。
        case changed(String?)
    }

    /// 行の画像枠（幅60pt）を3倍の画面で表示できる大きさ。
    nonisolated static let maxPixel: CGFloat = 192
    nonisolated static let maxActive = 4
    nonisolated static let maxActivePrefetch = 2
    nonisolated static let maxPending = 200
    nonisolated static let maxPrefetch = 300

    let events = PassthroughSubject<Event, Never>()
    private let files: @MainActor (String) -> [URL]
    private let cache = NSCache<NSString, UIImage>()
    private var missing: Set<String> = []
    private var active: Set<String> = []
    private var pending: [String] = []
    private var upcoming: [String] = [] // 先読み（末尾から取り出す）
    private var epoch = 0
    private var keyEpochs: [String: Int] = [:]

    init(files: @escaping @MainActor (String) -> [URL]) {
        self.files = files
        cache.countLimit = 1000
        cache.totalCostLimit = 48 * 1024 * 1024 // 1枚は約80KB（16:9）
    }

    func cached(_ key: String) -> UIImage? { cache.object(forKey: key as NSString) }

    /// 画像がないと分かっているか。
    func isMissing(_ key: String) -> Bool { missing.contains(key) }

    /// 見えている行の読み込みを頼む。結果は events で届く。最後に頼まれたもの（いま見えている行）から読む。
    func request(_ key: String) {
        guard cached(key) == nil, !missing.contains(key), !active.contains(key) else { return }
        if let index = pending.lastIndex(of: key) { pending.remove(at: index) }
        else if pending.count >= Self.maxPending { pending.removeFirst() }
        pending.append(key)
        pump()
    }

    /// これから見えそうな行を、先頭から順に、空いた時間で読んでおく。前の先読みの残りは置き換える。
    func prefetch(_ keys: [String]) {
        upcoming = keys.prefix(Self.maxPrefetch).reversed()
        pump()
    }

    func invalidate(_ key: String) {
        keyEpochs[key, default: 0] += 1
        cache.removeObject(forKey: key as NSString)
        missing.remove(key)
        events.send(.changed(key))
    }

    func invalidateAll() {
        epoch += 1
        keyEpochs.removeAll()
        cache.removeAllObjects()
        missing.removeAll()
        events.send(.changed(nil))
    }

    private func pump() {
        while active.count < Self.maxActive, let key = pending.popLast() { start(key, priority: .userInitiated) }
        while active.count < Self.maxActivePrefetch, let key = upcoming.popLast() { start(key, priority: .utility) }
    }

    private func start(_ key: String, priority: TaskPriority) {
        guard cached(key) == nil, !missing.contains(key), !active.contains(key) else { return }
        active.insert(key)
        let urls = files(key)
        let startEpoch = epoch, startKeyEpoch = keyEpochs[key, default: 0]
        Task { @MainActor [weak self] in
            let image = await Task.detached(priority: priority) {
                ArtworkStore.decodeDownsampled(urls: urls, maxPixel: Self.maxPixel)
            }.value
            guard let self else { return }
            self.active.remove(key)
            if self.epoch == startEpoch, self.keyEpochs[key, default: 0] == startKeyEpoch {
                if let image {
                    self.cache.setObject(image, forKey: key as NSString, cost: max(1, Int(image.size.width * image.scale * image.size.height * image.scale) * 4))
                } else {
                    self.missing.insert(key)
                }
                self.events.send(.loaded(key, image))
            } else {
                self.pending.append(key) // 読んでいる間に画像が変わったので、読み直す
            }
            self.pump()
        }
    }
}

/// 一覧の行・再生キューの曲の画像。自分の画像が届いたときだけ描き直す。
@MainActor
struct SongArtworkTile: View {
    let loader: RowThumbnailLoader
    let key: String?
    var side: CGFloat = 60
    var corner: CGFloat = 5
    @State private var shown: (key: String, image: UIImage?)?

    private var image: UIImage? {
        guard let key else { return nil }
        if let cached = loader.cached(key) { return cached }
        return shown?.key == key ? shown?.image : nil // 画像が変わったときは、新しい画像が届くまで前の画像を出しておく
    }

    var body: some View {
        ArtworkTile(image: image, side: side, corner: corner)
            .task(id: key) { load() }
            .onReceive(loader.events) { event in
                switch event {
                case .loaded(let loadedKey, let image):
                    if loadedKey == key { shown = (loadedKey, image) }
                case .changed(let changedKey):
                    if changedKey == nil || changedKey == key { load() }
                }
            }
    }

    private func load() {
        guard let key else { return }
        if let cached = loader.cached(key) { shown = (key, cached) }
        else if loader.isMissing(key) { shown = nil } // 見えない間に消された画像を残さない
        else { loader.request(key) }
    }
}
