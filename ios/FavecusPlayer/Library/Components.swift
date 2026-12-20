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

/// 焦点（focus）があればそこを中心に、なければ中央を基準に scaledToFill で切り抜く共通画像ビュー。
/// clipped() は見た目だけを切り抜き当たり判定を切らないため、拡大画像本体は hit-testing を無効化し枠内へ限定する。
struct FocusedCoverImage: View {
    let image: UIImage
    var focus: ArtworkFocus? = nil

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            if let focus, image.size.width > 0, image.size.height > 0, w > 0, h > 0 {
                let scale = max(w / image.size.width, h / image.size.height)
                let drawW = image.size.width * scale
                let drawH = image.size.height * scale
                let maxDX = max(0, (drawW - w) / 2)
                let maxDY = max(0, (drawH - h) / 2)
                let dx = min(maxDX, max(-maxDX, (0.5 - focus.x) * drawW))
                let dy = min(maxDY, max(-maxDY, (0.5 - focus.y) * drawH))
                Image(uiImage: image)
                    .resizable()
                    .frame(width: drawW, height: drawH)
                    .offset(x: dx, y: dy)
                    .frame(width: w, height: h)
                    .clipped()
                    .allowsHitTesting(false)
            } else {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: w, height: h)
                    .clipped()
                    .allowsHitTesting(false)
            }
        }
        .clipped()
        .contentShape(Rectangle())
    }
}

/// ホームのプレイリストカード用の画像（既定は正方形・長方形カードでは aspectRatio に 16/10 などを指定）。
/// focus（ダウンロード済み動画のスマートクロップ焦点）があればそこを中心に、なければ中央を切り抜く。
struct SquareCover: View {
    let image: UIImage?
    var focus: ArtworkFocus? = nil
    var aspectRatio: CGFloat = 1
    var placeholderSize: CGFloat = 36

    var body: some View {
        ZStack {
            Theme.panel
            if let image {
                FocusedCoverImage(image: image, focus: focus)
            } else {
                Image(systemName: "music.note.list").font(.system(size: placeholderSize)).foregroundStyle(Color(hex: 0x50586F))
            }
        }
        .aspectRatio(aspectRatio, contentMode: .fit)
        .clipped()
        .contentShape(Rectangle())
    }
}

/// コラージュ表示用の画像とスマートクロップ焦点。
struct CoverTileInfo {
    let image: UIImage
    let focus: ArtworkFocus?
}

/// 4曲以上の異なる画像があるときは自動で2x2の4分割コラージュ、4枚未満はSquareCover 1枚表示にする。
struct CollageCover: View {
    let covers: [CoverTileInfo]
    var aspectRatio: CGFloat = 1
    var placeholderSize: CGFloat = 36

    var body: some View {
        if covers.count >= 4 {
            VStack(spacing: 1) {
                HStack(spacing: 1) {
                    FocusedCoverImage(image: covers[0].image, focus: covers[0].focus)
                    FocusedCoverImage(image: covers[1].image, focus: covers[1].focus)
                }
                HStack(spacing: 1) {
                    FocusedCoverImage(image: covers[2].image, focus: covers[2].focus)
                    FocusedCoverImage(image: covers[3].image, focus: covers[3].focus)
                }
            }
            .background(Theme.background)
            .aspectRatio(aspectRatio, contentMode: .fit)
            .clipped()
            .contentShape(Rectangle())
        } else {
            SquareCover(image: covers.first?.image, focus: covers.first?.focus, aspectRatio: aspectRatio, placeholderSize: placeholderSize)
        }
    }
}

/// リスト代表画像用の最大4曲（異なる動画・ローカルソース）を集める。
/// 4枚揃っていれば2x2コラージュ用に4枚を返し、4枚未満または未読込の途中段階では先頭1枚（あれば）のみ返す。
@MainActor
func coverCollageInfo(of list: PlaylistItem, document: LibraryDocument?, services: Services, maxCount: Int = 4, thumbnail: Bool = true) -> [CoverTileInfo] {
    _ = services.artwork.revision
    var candidateKeys: [String] = []
    var seenSources = Set<String>()

    func appendEntry(_ entry: EntryItem) {
        guard candidateKeys.count < maxCount, let key = services.downloads?.entryKeys[entry.id] else { return }
        let sourceKey: String
        if entry.type == "local" {
            sourceKey = "local:\(entry.fileName ?? entry.id)"
        } else {
            sourceKey = "video:\(entry.videoId ?? entry.url ?? key)"
        }
        guard !seenSources.contains(sourceKey) else { return }
        if thumbnail {
            guard services.artwork.hasKnownImage(for: key) else { return }
        } else {
            guard services.artwork.hasImage(for: key) else { return }
        }
        seenSources.insert(sourceKey)
        candidateKeys.append(key)
    }

    func collectSubtree(_ current: PlaylistItem, depth: Int, visited: inout Set<String>) {
        guard candidateKeys.count < maxCount, depth <= 4, visited.insert(current.id).inserted else { return }
        for entry in current.entries {
            appendEntry(entry)
            if candidateKeys.count >= maxCount { return }
        }
        guard let document else { return }
        for child in document.children(of: current.id) {
            collectSubtree(child, depth: depth + 1, visited: &visited)
            if candidateKeys.count >= maxCount { return }
        }
    }

    // 1) リスト自身の曲から優先
    for entry in list.entries {
        appendEntry(entry)
        if candidateKeys.count >= maxCount { break }
    }
    // 2) 直下の子リストから代表曲を1枚ずつ拾い、ブランド親リストでも偏らず4分割にする
    if candidateKeys.count < maxCount, let document {
        for child in document.children(of: list.id) {
            let before = candidateKeys.count
            var visited = Set<String>([list.id])
            func pickFirst(_ node: PlaylistItem, depth: Int) {
                guard candidateKeys.count == before, depth <= 4, visited.insert(node.id).inserted else { return }
                for entry in node.entries {
                    appendEntry(entry)
                    if candidateKeys.count > before { return }
                }
                for grand in document.children(of: node.id) {
                    pickFirst(grand, depth: depth + 1)
                    if candidateKeys.count > before { return }
                }
            }
            pickFirst(child, depth: 1)
            if candidateKeys.count >= maxCount { break }
        }
    }
    // 3) まだ4枚未満なら子孫全体から補完
    if candidateKeys.count < maxCount, let document {
        var visited = Set<String>()
        collectSubtree(list, depth: 0, visited: &visited)
    }

    if candidateKeys.isEmpty { return [] }
    let keysToLoad = candidateKeys.count >= 4 ? Array(candidateKeys.prefix(4)) : [candidateKeys[0]]
    var loaded: [CoverTileInfo] = []
    for key in keysToLoad {
        let image = thumbnail ? services.artwork.thumbnailImage(for: key) : services.artwork.image(for: key)
        if let image {
            loaded.append(CoverTileInfo(image: image, focus: services.artwork.focus(for: key)))
        }
    }
    if loaded.count >= 4 { return Array(loaded.prefix(4)) }
    if let first = loaded.first { return [first] }
    return []
}

/// リストの画像とスマートクロップ焦点：そのリストの先頭の曲のサムネイル。曲がなければ子のリストの先頭から探す。
/// thumbnail == true（既定）のときは一覧用の縮小・非同期キャッシュを使い、画像がある最初の1曲だけを読み込む。
@MainActor
func firstCoverInfo(of list: PlaylistItem, document: LibraryDocument?, services: Services, depth: Int = 0, thumbnail: Bool = true) -> (image: UIImage, focus: ArtworkFocus?)? {
    _ = services.artwork.revision
    for entry in list.entries {
        guard let key = services.downloads?.entryKeys[entry.id] else { continue }
        if thumbnail {
            guard services.artwork.hasKnownImage(for: key) else { continue }
            guard let image = services.artwork.thumbnailImage(for: key) else { return nil }
            return (image, services.artwork.focus(for: key))
        }
        if let image = services.artwork.image(for: key) {
            return (image, services.artwork.focus(for: key))
        }
    }
    guard depth < 4, let document else { return nil }
    for child in document.children(of: list.id) {
        if let info = firstCoverInfo(of: child, document: document, services: services, depth: depth + 1, thumbnail: thumbnail) { return info }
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

/// リストの画像：そのリストの先頭の曲のサムネイル。曲がなければ（または画像がなければ）、子のリストの先頭から探す。
@MainActor
func firstCover(of list: PlaylistItem, document: LibraryDocument?, services: Services, depth: Int = 0, thumbnail: Bool = true) -> UIImage? {
    firstCoverInfo(of: list, document: document, services: services, depth: depth, thumbnail: thumbnail)?.image
}

/// 時間の表示（m:ss）。
func formatTime(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds)
    return String(format: "%d:%02d", total / 60, total % 60)
}

// MARK: 曲の行

/// 曲の「…」を押したときの操作（アイコン・名前・実行）。
/// 「次に再生」「キューの最後に追加」（再生中のキューへ足す）。
@MainActor
func queueActions(entry: EntryItem, scope: String, player: PlaybackEngine) -> [RowAction] {
    [RowAction(icon: "text.insert", title: "次に再生") { Task { await player.enqueue(entry, listId: scope, where: "next") } },
     RowAction(icon: "text.append", title: "キューの最後に追加") { Task { await player.enqueue(entry, listId: scope, where: "end") } }]
}

struct RowAction: Identifiable {
    let id = UUID()
    let icon: String
    let title: String
    var destructive = false
    var confirmMessage: String? = nil
    var shares: [ShareChoice] = []
    let run: () -> Void
}

/// 曲の「…」の画面：曲の画像・名前と、できる操作の一覧。
struct SongActionSheet: View {
    let title: String
    let subtitle: String
    let image: UIImage?
    let actions: [RowAction]
    let choose: (RowAction) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var options: [ShareChoice] = []
    @State private var picking = false
    @State private var item: MediaShareFile.Prepared?
    @State private var cleanup: URL?
    @State private var preparing = false
    @State private var prepareTask: Task<Void, Never>?
    @State private var errorText = ""

    private func prepare(_ choice: ShareChoice) {
        guard !preparing else { return }
        preparing = true
        prepareTask = Task {
            defer {
                preparing = false
                prepareTask = nil
            }
            do {
                let prepared = try await choice.prepare(title: title)
                if Task.isCancelled {
                    MediaShareFile.cleanup(prepared.cleanupDirectory)
                    return
                }
                cleanup = prepared.cleanupDirectory
                item = prepared
            } catch is CancellationError {
                return
            } catch {
                errorText = "共有の準備ができませんでした。\(error.localizedDescription)"
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                ArtworkTile(image: image, side: 112, corner: 8)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title.isEmpty ? "（無題）" : title).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(3)
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(Theme.muted)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            Divider().overlay(Theme.line)
            ScrollView {
                VStack(spacing: 0) {
                    ForEach(actions) { action in
                        Button {
                            if action.shares.isEmpty { choose(action); dismiss() }
                            else if action.shares.count == 1 { prepare(action.shares[0]) }
                            else { options = action.shares; picking = true }
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: action.icon).frame(width: 26)
                                Text(action.title)
                                Spacer()
                            }
                            .font(.system(size: 16))
                            .foregroundStyle(action.destructive ? Color(hex: 0xFF8A8A) : Theme.text)
                            .padding(.horizontal, 20).padding(.vertical, 14)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        Divider().overlay(Theme.rowLine)
                    }
                }
            }
        }
        .background(Theme.panel.ignoresSafeArea())
        .presentationDetents([.medium, .large])
        .disabled(preparing)
        .interactiveDismissDisabled(preparing)
        .overlay { if preparing { ProgressView("共有の準備中").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) } }
        .confirmationDialog("共有する形式", isPresented: $picking, titleVisibility: .visible) {
            ForEach(options) { option in Button(option.label) { prepare(option) } }
        }
        .sheet(item: $item, onDismiss: {
            if let directory = cleanup {
                cleanup = nil
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) { MediaShareFile.cleanup(directory) }
            }
        }) { MediaShareSheet(item: $0) }
        .alert("共有できません", isPresented: Binding(get: { !errorText.isEmpty }, set: { if !$0 { errorText = "" } })) {
            Button("閉じる", role: .cancel) {}
        } message: { Text(errorText) }
        .onDisappear {
            prepareTask?.cancel()
            prepareTask = nil
            if item == nil, let directory = cleanup {
                cleanup = nil
                MediaShareFile.cleanup(directory)
            }
        }
    }
}

/// 画面確認用（スクリーンショット）：起動引数 -FavecusDemoMenu YES で、最初の曲の「…」の画面を1回だけ開く。通常の起動では何もしない。
@MainActor
private enum DemoMenu {
    static var consumed = false
    static func take() -> Bool {
        #if DEBUG
        guard !consumed, UserDefaults.standard.bool(forKey: "FavecusDemoMenu") else { return false }
        consumed = true
        return true
        #else
        return false
        #endif
    }
}

/// 曲の1行。再生できる曲は押すと再生、できない曲は薄く表示して理由を出す。Bilibiliの曲は、保存の状態を表示する。「…」で、保存・削除などの操作の画面を開く。
struct SongRow: View {
    let entry: EntryItem
    let scope: String
    let services: Services
    /// 一覧での番号（PC版と同じ「01」）。
    var number: Int?
    /// 検索結果の行で、所属のリスト名を2行目に添える。
    var context: String?
    /// このリストから曲を外す（nil なら出さない）。
    var onRemove: (() -> Void)?
    /// 曲の操作に足す項目（曲名の変更・別のリストへ移動など）。メニューを開いたときだけ構築する。
    var extra: () -> [RowAction] = { [] }
    /// この曲があるリストの数（2つ以上のときだけ指定する）と、押したときの動き。
    var placeCount: Int?
    var showPlaces: () -> Void = {}
    /// 検索結果の行から所属リストを開く操作（nil ならテキスト表示のみ）。
    var onOpenContext: (() -> Void)? = nil

    var body: some View {
        if let player = services.player {
            if entry.type == "bilibili", let downloads = services.downloads {
                BiliSongRow(entry: entry, scope: scope, number: number, context: context, player: player, downloads: downloads, artwork: services.artwork, onRemove: onRemove, extra: extra, placeCount: placeCount, showPlaces: showPlaces, onOpenContext: onOpenContext)
            } else {
                LocalSongRow(entry: entry, scope: scope, number: number, context: context, player: player, artwork: services.artwork, key: services.downloads?.entryKeys[entry.id], onRemove: onRemove, extra: extra, placeCount: placeCount, showPlaces: showPlaces, onOpenContext: onOpenContext)
            }
        } else {
            Text(entry.title.isEmpty ? "（無題）" : entry.title)
        }
    }
}

private struct DownloadProgressView: View {
    @ObservedObject var downloads: DownloadService
    let recordId: String

    var body: some View {
        if let value = downloads.progress[recordId] {
            ProgressView(value: value).tint(Theme.accent).frame(width: 44)
        } else {
            ProgressView().controlSize(.mini)
        }
    }
}

private struct RowLayout: View {
    let number: Int?
    let title: String
    /// 2行目（PC版と同じ：長さ・動画ID・パート）。
    let meta: String
    /// 保存の状態の補足（保存中・失敗など。なければnil）。
    let status: String?
    let image: UIImage?
    let current: Bool
    let playing: Bool
    let dimmed: Bool
    /// 保存済み（PC版と同じ「DL済み」の印）。
    let saved: Bool
    let progressDownloads: DownloadService?
    let progressRecordId: String?
    let actions: () -> [RowAction]
    let tap: () -> Void
    /// 検索結果の行の、所属リストの経路。
    var context: String? = nil
    var placeCount: Int? = nil
    var showPlaces: () -> Void = {}
    var onOpenContext: (() -> Void)? = nil
    @State private var pendingAction: RowAction?
    @State private var confirmingAction: RowAction?
    @State private var showActions = false

    var body: some View {
        HStack(spacing: 8) {
            if let number {
                Text(String(format: "%02d", number))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(current ? Theme.accent : Theme.faint)
                    .frame(width: 20, alignment: .trailing)
            }
            ZStack {
                ArtworkTile(image: image, side: 60)
                if current {
                    Color.black.opacity(0.5).clipShape(RoundedRectangle(cornerRadius: 5))
                    Image(systemName: playing ? "speaker.wave.2.fill" : "speaker.fill").foregroundStyle(Theme.accent)
                }
            }
            .frame(width: 60, height: 34)
            .contentShape(Rectangle())
            .onTapGesture(perform: tap)

            VStack(alignment: .leading, spacing: 3) {
                Text(title.isEmpty ? "（無題）" : title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(current ? Theme.accent : (dimmed ? Theme.muted : Theme.text))
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                    .onTapGesture(perform: tap)
                HStack(spacing: 6) {
                    if saved {
                        Text("DL済み")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(Theme.mint)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .overlay(RoundedRectangle(cornerRadius: 3).stroke(Theme.mint.opacity(0.7), lineWidth: 1))
                            .fixedSize()
                    }
                    Text(meta)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.faint)
                        .lineLimit(1)
                    if let status {
                        Text(status)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.warning)
                            .lineLimit(1)
                    }
                    if let progressDownloads, let progressRecordId {
                        DownloadProgressView(downloads: progressDownloads, recordId: progressRecordId)
                    }
                    if let placeCount {
                        Button(action: showPlaces) {
                            Text("\(placeCount)リスト")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .overlay(Capsule().stroke(Theme.accent.opacity(0.55), lineWidth: 1))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .accessibilityLabel("この曲があるリスト（\(placeCount)件）")
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture(perform: tap)
                if let context {
                    if let onOpenContext {
                        Button(action: onOpenContext) {
                            HStack(spacing: 4) {
                                Image(systemName: "folder").font(.system(size: 9))
                                Text(context).font(.system(size: 10)).lineLimit(1).truncationMode(.head)
                            }
                            .foregroundStyle(Theme.mint)
                            .padding(.vertical, 2)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("所属リスト \(context) を開く")
                    } else {
                        Text(context).font(.system(size: 10)).foregroundStyle(Theme.mint).lineLimit(1).truncationMode(.head) // 長いときは、末尾（曲があるリスト）を残す
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Button { showActions = true } label: {
                Image(systemName: "ellipsis").foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("曲のメニュー")
        }
        .padding(.vertical, 3)
        .listRowBackground(current ? Theme.currentRow : Theme.background)
        .listRowSeparatorTint(Theme.rowLine)
        .sheet(isPresented: $showActions, onDismiss: {
            let selected = pendingAction
            pendingAction = nil
            guard let selected else { return }
            if selected.confirmMessage != nil {
                confirmingAction = selected
            } else {
                selected.run()
            }
        }) {
            SongActionSheet(title: title, subtitle: meta, image: image, actions: actions()) { pendingAction = $0 }
        }
        .confirmationDialog(
            confirmingAction?.confirmMessage ?? "",
            isPresented: Binding(get: { confirmingAction != nil }, set: { if !$0 { confirmingAction = nil } }),
            titleVisibility: .visible
        ) {
            if let target = confirmingAction {
                Button(target.title, role: target.destructive ? .destructive : nil) {
                    target.run()
                    confirmingAction = nil
                }
            }
            Button("キャンセル", role: .cancel) { confirmingAction = nil }
        }
        .onAppear { if DemoMenu.take() { showActions = true } }
    }
}

/// 長さ・動画ID・パートの2行目（PC版と同じ）。
private func metaText(for entry: EntryItem) -> String {
    var parts: [String] = []
    if let duration = entry.duration, duration > 0 {
        let total = Int(duration)
        parts.append(total >= 3600 ? String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60) : String(format: "%02d:%02d", total / 60, total % 60))
    }
    if let id = entry.videoId { parts.append(id) }
    if let part = entry.part { parts.append("P\(part)") }
    return parts.isEmpty ? (entry.type == "bilibili" ? "Bilibili" : "ローカル") : parts.joined(separator: " · ")
}

private struct LocalSongRow: View {
    @EnvironmentObject private var observer: ServicesObserver
    let entry: EntryItem
    let scope: String
    let number: Int?
    let context: String?
    @ObservedObject var player: PlaybackEngine
    let artwork: ArtworkStore
    let key: String?
    var onRemove: (() -> Void)?
    var extra: () -> [RowAction] = { [] }
    var placeCount: Int? = nil
    var showPlaces: () -> Void = {}
    var onOpenContext: (() -> Void)? = nil

    private func buildActions(playable: Bool) -> [RowAction] {
        var actions: [RowAction] = []
        if playable { actions.append(RowAction(icon: "play.fill", title: "再生") { OpenPlayer.request(after: 0.45); Task { await player.play(entryId: entry.id, scope: scope) } }) }
        if playable { actions.append(contentsOf: queueActions(entry: entry, scope: scope, player: player)) }
        if let favorite = player.favoriteAction(key: key) { actions.append(favorite) }
        if let placeCount {
            actions.append(RowAction(icon: "list.bullet", title: "この曲があるリスト（\(placeCount)件）", run: showPlaces))
        }
        actions.append(contentsOf: extra())
        if let fileURL = player.localFile(for: entry) {
            actions.append(RowAction(icon: "square.and.arrow.up", title: "共有・ファイルに保存", shares: [.init(label: "ファイル", source: fileURL)]) {})
        }
        if let onRemove { actions.append(RowAction(icon: "minus.circle", title: "このリストから外す", destructive: true, run: onRemove)) }
        return actions
    }

    var body: some View {
        let _ = observer
        _ = player.favoriteRevision // お気に入りが変わったら、表示を更新する
        let playable = player.canPlay(entry)
        return RowLayout(number: number, title: entry.title, meta: metaText(for: entry), status: playable ? nil : "この端末にファイルがありません", image: artwork.thumbnailImage(for: key),
                         current: player.current?.entryId == entry.id, playing: player.isPlaying, dimmed: !playable, saved: false, progressDownloads: nil, progressRecordId: nil,
                         actions: { buildActions(playable: playable) },
                         tap: { Task { await player.play(entryId: entry.id, scope: scope) } },
                         context: context, placeCount: placeCount, showPlaces: showPlaces, onOpenContext: onOpenContext)
    }
}

private struct BiliSongRow: View {
    @EnvironmentObject private var observer: ServicesObserver
    let entry: EntryItem
    let scope: String
    let number: Int?
    let context: String?
    @ObservedObject var player: PlaybackEngine
    let downloads: DownloadService
    let artwork: ArtworkStore
    var onRemove: (() -> Void)?
    var extra: () -> [RowAction] = { [] }
    var placeCount: Int? = nil
    var showPlaces: () -> Void = {}
    var onOpenContext: (() -> Void)? = nil

    private var key: String? { downloads.entryKeys[entry.id] }
    private func record(_ kind: String) -> DeviceMediaRecord? { key.flatMap { downloads.record(key: $0, kind: kind) } }

    private func statusText(key: String?, audio: DeviceMediaRecord?, video: DeviceMediaRecord?) -> String? {
        if audio?.state.inProgress == true || video?.state.inProgress == true { return "保存中" }
        return key.flatMap { downloads.problemStatus(key: $0) }
    }

    private func buildActions() -> [RowAction] {
        var result = [RowAction(icon: "play.fill", title: "再生") { OpenPlayer.request(after: 0.45); Task { await player.play(entryId: entry.id, scope: scope) } }]
        if player.canPlay(entry) { result.append(contentsOf: queueActions(entry: entry, scope: scope, player: player)) }
        if let favorite = player.favoriteAction(key: key) { result.append(favorite) }
        if let placeCount {
            result.append(RowAction(icon: "list.bullet", title: "この曲があるリスト（\(placeCount)件）", run: showPlaces))
        }
        if let key {
            for (kind, label) in [("audio", "音声"), ("video", "動画")] {
                let state = record(kind)?.state
                if state?.inProgress != true && state != .completed && downloads.covered(key: key, kind: kind) { continue }
                if state?.inProgress == true {
                    result.append(RowAction(icon: "xmark.circle", title: "\(label)の保存を取り消す", destructive: true) { downloads.cancel(key: key, kind: kind) })
                } else if state == .completed {
                    result.append(RowAction(
                        icon: "trash",
                        title: "\(label)の保存を削除",
                        destructive: true,
                        confirmMessage: "この端末に保存した\(label)データを削除しますか？曲やプレイリストは消えません。"
                    ) { Task { await downloads.remove(key: key, kind: kind) } })
                } else {
                    result.append(RowAction(icon: kind == "video" ? "film" : "arrow.down.circle", title: kind == "video" ? "動画を保存（\(DownloadService.preferredHeight)p）" : "\(label)を保存") { downloads.save(entry: entry, kind: kind) })
                }
            }
        }
        result.append(contentsOf: extra())
        if let key {
            let choices = ShareChoice.choices(video: downloads.savedFile(key: key, kind: "video"), audio: downloads.savedFile(key: key, kind: "audio"))
            if !choices.isEmpty {
                result.append(RowAction(icon: "square.and.arrow.up", title: "共有・ファイルに保存", shares: choices) {})
            }
        }
        if let onRemove { result.append(RowAction(icon: "minus.circle", title: "このリストから外す", destructive: true, run: onRemove)) }
        return result
    }

    var body: some View {
        let _ = observer // 保存状態・サムネイル変更（300ms間引き）のみ購読し、DL進捗による全行再描画を防ぐ
        _ = player.favoriteRevision // お気に入りが変わったら、表示を更新する
        let entryKey = key
        let audio = entryKey.flatMap { downloads.record(key: $0, kind: "audio") }
        let video = entryKey.flatMap { downloads.record(key: $0, kind: "video") }
        let saved = audio?.state == .completed || video?.state == .completed
        let activeKind = audio?.state.inProgress == true ? "audio" : (video?.state.inProgress == true ? "video" : nil)
        let activeRecordId = activeKind.flatMap { kind in entryKey.map { "\($0)|\(kind)" } }
        return RowLayout(number: number, title: entry.title, meta: metaText(for: entry), status: statusText(key: entryKey, audio: audio, video: video), image: artwork.thumbnailImage(for: entryKey),
                         current: player.current?.entryId == entry.id, playing: player.isPlaying, dimmed: false, saved: saved,
                         progressDownloads: activeRecordId == nil ? nil : downloads,
                         progressRecordId: activeRecordId,
                         actions: { buildActions() },
                         tap: { Task { await player.play(entryId: entry.id, scope: scope) } },
                         context: context, placeCount: placeCount, showPlaces: showPlaces, onOpenContext: onOpenContext)
    }
}

extension Notification.Name {
    static let openFullPlayer = Notification.Name("FavecusOpenFullPlayer")
}

/// 再生ボタン（プレイリストの再生・シャッフル、曲の「…」の再生）を押したとき、再生画面を大きく開く。曲の行のタップでは開かない。
/// 「…」の画面が閉じきる前に開くと、表示がぶつかるため、少し待てる。
enum OpenPlayer {
    static func request(after delay: TimeInterval = 0) {
        if delay <= 0 { NotificationCenter.default.post(name: .openFullPlayer, object: nil); return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { NotificationCenter.default.post(name: .openFullPlayer, object: nil) }
    }
}
