import SwiftUI

// リストの画面（PlaylistDetailView.swift）の、上のバー・リストの行・端末内の検索。

/// スクロール進捗（0〜1）を上部固定バーだけに配信するための軽量トラッカー。
final class HeroScrollTracker: ObservableObject {
    @Published var progress: CGFloat = 0

    @MainActor
    func update(heroTop: CGFloat) {
        let next = min(1, max(0, (-heroTop - 70) / 80))
        if abs(progress - next) > 0.005 || (next == 0 && progress != 0) || (next == 1 && progress != 1) {
            progress = next
        }
    }
}

/// PlaylistDetail 本体が HeroScrollTracker を購読しないように包むボックス。
struct HeroScrollBox {
    let tracker = HeroScrollTracker()
}

/// 上に固定するバー：戻る・（スクロールすると）題名と再生・右端のボタン。
struct PinnedPlaylistBar<Trailing: View>: View {
    @ObservedObject var tracker: HeroScrollTracker
    let title: String
    let topInset: CGFloat
    let back: @MainActor () -> Void
    /// 並べ替え中・選択中は nil（出さない）。
    let play: (@MainActor () -> Void)?
    @ViewBuilder let trailing: Trailing

    var body: some View {
        let progress = tracker.progress
        HStack(spacing: 10) {
            Button(action: back) { BarIcon("chevron.left") }.accessibilityLabel("戻る")
            Text(title).font(.system(size: 16, weight: .bold)).foregroundStyle(Theme.text).lineLimit(1).opacity(progress)
            Spacer(minLength: 0)
            if progress > 0.5, let play { Button(action: play) { BarIcon("play.fill") }.accessibilityLabel("再生") }
            trailing
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 12).padding(.top, topInset + 8).padding(.bottom, 6)
        .background(Theme.background.opacity(progress).ignoresSafeArea(edges: .top))
    }
}

/// 画像の上に置く、丸いボタンの見た目。
struct BarIcon: View {
    let icon: String

    init(_ icon: String) { self.icon = icon }

    var body: some View {
        Image(systemName: icon).font(.system(size: 16, weight: .bold)).foregroundStyle(.white)
            .frame(width: 44, height: 44).background(Circle().fill(Color.black.opacity(0.45))).contentShape(Circle())
    }
}

/// プレイリストの1行（中のリスト・検索で見つけたリスト）。
struct ListCard: View {
    let list: PlaylistItem
    let document: LibraryDocument?
    let services: Services
    /// 渡すと、行の右端が「…」になり、押すとその操作を出す。
    var menu: (@MainActor (PopupAnchor) -> Void)?
    let open: () -> Void
    @State private var anchor = PopupAnchor()

    var body: some View {
        Button { if let menu { menu(anchor) } else { open() } } label: {
            HStack(spacing: 12) {
                ListThumbnail(list: list, document: document, services: services, width: 78)
                Text(list.name).font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.text).lineLimit(1)
                Spacer(minLength: 4)
                PlaylistCount(list: list, document: document).foregroundStyle(Theme.muted)
                Image(systemName: menu == nil ? "chevron.right" : "ellipsis").font(.system(size: menu == nil ? 13 : 16, weight: .semibold)).foregroundStyle(Theme.muted)
                    .frame(width: menu == nil ? nil : 28, height: 44)
                    .popupAnchor(anchor)
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 62)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.listRow))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.listRowBorder, lineWidth: 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .listRowSeparator(.hidden)
        .listRowBackground(Theme.background)
    }
}

/// 曲数（中のリストも含む）。削除をロックしているリストには、鍵の印を付ける。
struct PlaylistCount: View {
    let list: PlaylistItem
    let document: LibraryDocument?

    var body: some View {
        HStack(spacing: 5) {
            if list.locked == true || document?.inheritedLocks.contains(list.id) == true {
                Image(systemName: "lock.fill").font(.system(size: 11)).accessibilityLabel("削除ロック中")
            }
            Text("\(document?.totalSongCount(list.id) ?? list.entries.count)曲")
        }
        .font(.system(size: 13)).monospacedDigit().lineLimit(1).fixedSize()
    }
}

/// プレイリスト内検索（全角半角・大小・ひらがな/カタカナ同一視、空白区切り AND）。
enum PlaylistEntryFilter {
    static func normalize(_ text: String) -> String {
        let half = text.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? text
        let kana = half.applyingTransform(.hiraganaToKatakana, reverse: false) ?? half
        return kana.lowercased()
    }

    static func filter(_ entries: [EntryItem], query: String) -> [EntryItem] {
        let tokens = normalize(query).split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !tokens.isEmpty else { return entries }
        return entries.filter { entry in
            var haystack = entry.title
            if let videoId = entry.videoId { haystack += " " + videoId }
            if let part = entry.part { haystack += " p\(part)" }
            if let url = entry.url { haystack += " " + url }
            if let fileName = entry.fileName { haystack += " " + fileName }
            let normalized = normalize(haystack)
            return tokens.allSatisfy { normalized.contains($0) }
        }
    }
}
