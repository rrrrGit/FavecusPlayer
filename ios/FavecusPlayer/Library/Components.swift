import Combine
import SwiftUI
import UIKit

/// 画面で共有する部品（再生・保存・サムネイル）。再生や保存が使えない起動（部品の読み込みに失敗）でも、一覧は出せるよう、どれも空にできる。
struct Services {
    let player: PlaybackEngine?
    let downloads: DownloadService?
    let artwork: ArtworkStore
}

/// 保存の状態・サムネイルの変化を、一覧へ知らせる（描き直しの合図）。進み具合は頻繁に変わるため、間引く。
@MainActor
final class ServicesObserver: ObservableObject {
    private var cancellables = Set<AnyCancellable>()

    init(downloads: DownloadService?, artwork: ArtworkStore) {
        // 進み具合（downloads.$progress）の連続更新でホーム・一覧全体を再描画しないよう、状態・キー・サムネイルの変化だけを監視する
        var signals: [AnyPublisher<Void, Never>] = [
            artwork.$revision.dropFirst().map { _ in () }.eraseToAnyPublisher()
        ]
        if let downloads {
            signals.append(downloads.$records.dropFirst().map { _ in () }.eraseToAnyPublisher())
            signals.append(downloads.$entryKeys.dropFirst().map { _ in () }.eraseToAnyPublisher())
            signals.append(downloads.$downloadQueue.dropFirst().map { _ in () }.eraseToAnyPublisher())
        }
        Publishers.MergeMany(signals)
            .throttle(for: .milliseconds(300), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }
}

/// 曲の画像。PC版と同じ16:9の枠。サムネイルがなければ、音符の代わりの画像を出す。
struct ArtworkTile: View {
    let image: UIImage?
    /// 幅（高さは16:9。PC版の曲の画像枠と同じ比率で、画像は切らずに収める）。
    var side: CGFloat = 72
    var corner: CGFloat = 5

    var body: some View {
        ZStack {
            Theme.background
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else {
                Image(systemName: "music.note").font(.system(size: side * 0.2)).foregroundStyle(Color(hex: 0x50586F))
            }
        }
        .frame(width: side, height: side * 9 / 16)
        .clipShape(RoundedRectangle(cornerRadius: corner))
        .overlay(RoundedRectangle(cornerRadius: corner).stroke(Theme.coverLine, lineWidth: 1))
    }
}

/// 常に画像の中央の一定座標を基準に scaledToFill で切り抜く共通画像ビュー。
/// clipped() は見た目だけを切り抜き当たり判定を切らないため、拡大画像本体は hit-testing を無効化し枠内へ限定する。
struct FilledCoverImage: View {
    let image: UIImage

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: w, height: h)
                .clipped()
                .allowsHitTesting(false)
        }
        .clipped()
        .contentShape(Rectangle())
    }
}

/// プレイリストの画像（既定は16:9。ホームのカードは 16/10）。枠いっぱいに広げ、中央を切り抜く。
/// 16:9の枠で大きく切れてしまう画像（正方形や4:3など）は、切らずに収める。
struct PlaylistCover: View {
    let image: UIImage?
    var aspectRatio: CGFloat = 16 / 9
    var placeholderSize: CGFloat = 36
    /// どの縦横比の画像でも、枠いっぱいに広げる（文字を重ねるホームのカード用）。
    var alwaysFills = false

    /// 16:9の枠いっぱいに広げると、2割より多く切れる画像か。PC版 list-artwork.js の ShowsWhole と同じ規則。
    nonisolated static func showsWhole(_ size: CGSize) -> Bool {
        guard size.width > 0, size.height > 0 else { return true }
        let ratio = size.width / size.height / (16 / 9)
        return min(ratio, 1 / ratio) < 0.8
    }

    var body: some View {
        ZStack {
            Theme.panel
            if let image {
                if !alwaysFills, Self.showsWhole(image.size) {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    FilledCoverImage(image: image)
                }
            } else {
                Image(systemName: "music.note.list").font(.system(size: placeholderSize)).foregroundStyle(Color(hex: 0x50586F))
            }
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipped()
        .contentShape(Rectangle())
    }
}

/// リストの画像：そのリストの先頭の曲のサムネイル。曲がなければ子のリストの先頭から探す。
/// thumbnail == true（既定）のときは一覧用の縮小・非同期キャッシュを使い、画像がある最初の1曲だけを読み込む。
@MainActor
func firstCover(of list: PlaylistItem, document: LibraryDocument?, services: Services, depth: Int = 0, thumbnail: Bool = true) -> UIImage? {
    _ = services.artwork.revision
    for entry in list.entries {
        guard let key = services.downloads?.entryKeys[entry.id] else { continue }
        if thumbnail {
            guard services.artwork.hasKnownImage(for: key) else { continue }
            return services.artwork.thumbnailImage(for: key)
        }
        if let image = services.artwork.image(for: key) { return image }
    }
    guard depth < 4, let document else { return nil }
    for child in document.children(of: list.id) {
        if let image = firstCover(of: child, document: document, services: services, depth: depth + 1, thumbnail: thumbnail) { return image }
        if thumbnail && hasAnyKnownCover(in: child, document: document, services: services, depth: depth + 1) { return nil }
    }
    return nil
}

@MainActor
private func hasAnyKnownCover(in list: PlaylistItem, document: LibraryDocument?, services: Services, depth: Int) -> Bool {
    for entry in list.entries {
        if let key = services.downloads?.entryKeys[entry.id], services.artwork.hasKnownImage(for: key) {
            return true
        }
    }
    guard depth < 4, let document else { return false }
    for child in document.children(of: list.id) {
        if hasAnyKnownCover(in: child, document: document, services: services, depth: depth + 1) { return true }
    }
    return false
}

/// 時間の表示（1時間以上は h:mm:ss、それより短いときは m:ss）。
func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds)
    if total >= 3600 { return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60) }
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: 曲の行

/// 画面確認用（スクリーンショット）：起動引数で、画面を開いたときにポップアップなどを1回だけ出す。通常の起動では何もしない。
@MainActor
enum DemoOnce {
    private static var used = Set<String>()

    static func take(_ name: String, _ value: String = "YES") -> Bool {
        #if DEBUG
        guard UserDefaults.standard.string(forKey: name).map({ $0 == value || (value == "YES" && $0 == "1") }) == true else { return false }
        return used.insert(name + "=" + value).inserted
        #else
        return false
        #endif
    }

    /// 画面が出きってから実行する。
    static func after(_ action: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            action()
        }
    }
}

/// 曲の「…」の左隣に出す印。動画を保存・音声を保存・ローカルファイルは、絵と色だけで分ける（PC版の SavedState と同じ）。両方保存した曲は動画。
struct SavedMark: View {
    enum Kind: Equatable {
        case video, audio, local, unsaved

        /// 保存の記録とまだ照らし合わせていない曲（key が nil）は、「未保存」と決めつけず、印を出さない。
        static func of(_ entry: EntryItem, key: String?, savedKind: String?) -> Kind? {
            if entry.type == "local" { return .local }
            guard key != nil else { return nil }
            switch savedKind {
            case "video": return .video
            case "audio": return .audio
            default: return .unsaved
            }
        }

        /// 絵と色は読み上げでは伝わらないので、言葉で補う。
        var spoken: String {
            switch self {
            case .video: return "動画を保存済み"
            case .audio: return "音声を保存済み"
            case .local: return "ローカルファイル"
            case .unsaved: return "未保存"
            }
        }
        var icon: String? {
            switch self {
            case .video: return "film"
            case .audio: return "music.note"
            case .local: return "doc"
            case .unsaved: return nil
            }
        }
        var color: Color {
            switch self {
            case .video: return Theme.mint
            case .audio: return Theme.savedAudio
            case .local: return Theme.localFile
            case .unsaved: return Theme.muted
            }
        }
    }

    let kind: Kind

    var body: some View {
        Group {
            if let icon = kind.icon { Image(systemName: icon).font(.system(size: 14, weight: .medium)).frame(width: 20) } else { Text("未保存").font(.system(size: 11)) }
        }
        .foregroundStyle(kind.color)
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(kind.spoken)
    }
}

/// 曲の1行。押すと再生し、「…」で操作のポップアップ（SongMenu）を出す。再生できない曲は、薄く表示して理由を出す。
struct SongRow: View {
    let entry: EntryItem
    /// 再生する範囲（リストのID、または自動リスト）。
    let scope: String
    /// 曲を持つリスト。
    let listId: String
    let library: LibraryActions
    var number: Int?
    /// 曲を選んでいる間の、選んだ印。nil なら出さない。
    var mark: Bool?
    /// 2行目。nil なら曲の長さ。
    var detail: String?
    /// そのリストの画面の行。
    var inList = false
    /// この曲があるリスト（リストの画面では、先に調べて渡す）。
    var places: [SongPlace] = []
    var playInParent: (name: String, run: () -> Void)?
    /// 再生のしかたが違うとき（自動リスト）。
    var play: (() -> Void)?

    var body: some View {
        if let player = library.services.player {
            SongRowContent(row: self, player: player, artwork: library.services.artwork)
        } else {
            Text(entry.title.isEmpty ? "（無題）" : entry.title)
        }
    }
}

private struct SongRowContent: View {
    @EnvironmentObject private var observer: ServicesObserver // 保存の状態・サムネイル（300ミリ秒ごとにまとめた変化）だけを見て、進み具合では描き直さない
    let row: SongRow
    @ObservedObject var player: PlaybackEngine
    let artwork: ArtworkStore
    @State private var anchor = PopupAnchor()

    private var entry: EntryItem { row.entry }
    private var downloads: DownloadService? { row.library.services.downloads }

    /// 保存中や失敗のときだけ出す、状態。
    private func status(key: String?, playable: Bool) -> String? {
        guard playable else { return "このiPhoneにファイルがありません" }
        guard entry.type == "bilibili", let key, let downloads else { return nil }
        let kinds = ["audio", "video"]
        if kinds.contains(where: { downloads.record(key: key, kind: $0)?.state.inProgress == true }) { return "保存中" }
        if kinds.contains(where: { downloads.isWaiting(key: key, kind: $0) }) { return "保存待ち" }
        return downloads.problemStatus(key: key)
    }

    private func tap() {
        if let play = row.play { play() } else { Task { await player.play(entryId: entry.id, scope: row.scope) } }
    }

    private func showMenu() {
        SongMenu.show(from: anchor, entry: entry, listId: row.listId, library: row.library, inList: row.inList, places: row.places, playInParent: row.playInParent)
    }

    var body: some View {
        let _ = observer
        let key = downloads?.entryKeys[entry.id]
        let playable = player.canPlay(entry)
        let current = player.current?.entryId == entry.id
        let status = self.status(key: key, playable: playable)
        let saved = SavedMark.Kind.of(entry, key: key, savedKind: downloads?.savedKind(entry))
        let saving = status == "保存中" ? ["audio", "video"].first { kind in key.flatMap { downloads?.record(key: $0, kind: kind) }?.state.inProgress == true } : nil
        HStack(spacing: 10) {
            if let mark = row.mark { CheckMark(on: mark) }
            HStack(spacing: 10) {
                if let number = row.number {
                    Text("\(number)").font(.system(size: 12)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.6)
                        .foregroundStyle(current ? Theme.accent : Theme.faint).frame(width: 22)
                }
                SongArtworkTile(loader: artwork.rows, key: key, side: 78, corner: 7)
                    .overlay {
                        if current {
                            RoundedRectangle(cornerRadius: 7).fill(.black.opacity(0.5))
                            Image(systemName: player.isPlaying ? "speaker.wave.2.fill" : "speaker.fill").foregroundStyle(Theme.accent)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.title.isEmpty ? "（無題）" : entry.title)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(current ? Theme.accent : (playable ? Theme.text : Theme.muted))
                        .lineLimit(1)
                    HStack(spacing: 8) {
                        if let detail = row.detail ?? entry.duration.flatMap({ $0 > 0 ? formatTime($0) : nil }) {
                            Text(detail).foregroundStyle(Theme.muted).truncationMode(.head) // 長い経路は、末尾（曲があるリスト）を残す
                        }
                        if let status { Text(status).foregroundStyle(Theme.warning).layoutPriority(1) }
                        if let saving, let key, let downloads { DownloadProgressView(downloads: downloads, recordId: "\(key)|\(saving)") }
                    }
                    .font(.system(size: 12)).monospacedDigit().lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if let saved, status == nil || saved != .unsaved { SavedMark(kind: saved).padding(.trailing, row.mark == nil ? -8 : 0) } // 「…」の枠の余白の分だけ寄せる
            }
            .contentShape(Rectangle())
            .onTapGesture(perform: tap)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)

            if row.mark == nil {
                Button(action: showMenu) {
                    Image(systemName: "ellipsis").foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(Rectangle()).popupAnchor(anchor)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("曲のメニュー")
            }
        }
        .frame(minHeight: 64)
        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 8))
        .listRowBackground(current ? Theme.currentRow : Theme.background)
        .listRowSeparatorTint(Theme.rowLine)
        .onAppear { if DemoOnce.take("FavecusDemoMenu") { DemoOnce.after(showMenu) } }
    }
}

struct DownloadProgressView: View {
    @ObservedObject var downloads: DownloadService
    let recordId: String

    var body: some View {
        if let value = downloads.progress[recordId] {
            ProgressView(value: value).tint(Theme.accent).frame(width: 60)
        } else {
            ProgressView().controlSize(.mini)
        }
    }
}

extension Notification.Name {
    static let openFullPlayer = Notification.Name("FavecusOpenFullPlayer")
}

/// リストの再生・シャッフルのボタンを押したとき、再生画面を開く。曲の行を押したときは開かない。
enum OpenPlayer {
    static func request() { NotificationCenter.default.post(name: .openFullPlayer, object: nil) }
}
