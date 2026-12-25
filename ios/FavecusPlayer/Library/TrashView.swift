import SwiftUI

/// 設定の「最近削除」。削除したプレイリストと、リストから外した曲を30日間残す。
struct TrashPage: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var trash: TrashStore

    var body: some View {
        SettingsPage("最近削除") {
            if trash.items.isEmpty {
                Note("削除したものはありません。")
            } else {
                Note("30日たつと、完全に消えます。")
                RowGroup {
                    ForEach(trash.items) { item in
                        ValueRow(item.label, detail: "あと\(item.daysLeft(now: trash.currentTime))日") {
                            Button("元に戻す") { store.restoreFromTrash(id: item.id) }.buttonStyle(SmallButtonStyle())
                            PopupButton { anchor in
                                Popup.show(from: anchor, width: 290) {
                                    PopupConfirm(title: "完全に削除", message: "「\(item.label)」を完全に削除します。元に戻せません。", button: "完全に削除", cancel: { Popup.close() }) { trash.remove(id: item.id) }
                                }
                            } label: {
                                Image(systemName: "trash").foregroundStyle(Theme.muted).frame(width: 44, height: 44).contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.trailing, -8)
                            .accessibilityLabel("\(item.label)を完全に削除")
                        }
                    }
                }
                ConfirmButton(label: "すべて完全に削除", kind: .danger, fills: true, title: "すべて完全に削除", message: "\(trash.items.count)件を完全に削除します。元に戻せません。", button: "すべて完全に削除") { trash.clear() }
            }
        }
    }
}
