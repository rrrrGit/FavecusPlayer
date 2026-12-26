import SwiftUI

/// 再生画面の「お気に入り」（♡／♥。マークだけ。曲名の後ろに置く）。お気に入りの曲は、シャッフル再生で、少しだけ選ばれやすくなる。曲のメディア単位（同じ動画・パートは共通）。
struct FavoriteToggle: View {
    private struct LookupKey: Equatable {
        let entryId: String?
        let url: String?
    }

    @ObservedObject var player: PlaybackEngine
    @State private var key: String?

    var body: some View {
        _ = player.favoriteRevision // 変わったら、表示を更新する
        let on = player.isFavorite(key: key)
        return Button { player.setFavorite(key: key, !on) } label: {
            Image(systemName: on ? "heart.fill" : "heart")
                .font(.system(size: 20))
                .foregroundStyle(on ? Theme.accent : Theme.muted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(key == nil)
        .accessibilityLabel(on ? "お気に入りから外す" : "お気に入りにする")
        .task(id: LookupKey(entryId: player.current?.entryId, url: player.currentEntry?.url)) {
            key = nil
            let resolved = await player.currentFavoriteKey()
            if !Task.isCancelled { key = resolved }
        }
    }
}
