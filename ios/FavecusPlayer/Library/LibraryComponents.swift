import SwiftUI
import UniformTypeIdentifiers

// ライブラリ画面の小さな部品。

/// 右上の編集ボタン（ペンのマーク。編集中はチェックのマークで、押すと終わる）。
struct EditToggle: View {
    @Binding var editing: Bool

    var body: some View {
        Button { withAnimation { editing.toggle() } } label: {
            Image(systemName: editing ? "checkmark.circle.fill" : "pencil").font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44)
        }
        .accessibilityLabel(editing ? "編集を終わる" : "編集")
    }
}

/// プレイリストのカードを長押しでつかみ、別のカードの上で離すと、その位置へ移す（左右の矢印は使わない）。
/// つかんだカードが、離した先より前にあったなら、その後ろへ。後ろにあったなら、その前へ入れる。
struct PlaylistReorderDrop: DropDelegate {
    let target: String
    let siblings: [String]
    @Binding var dragging: String?
    let move: (_ id: String, _ target: String, _ after: Bool) -> Void

    func validateDrop(info: DropInfo) -> Bool { dragging != nil && info.hasItemsConforming(to: [.text]) }
    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }
    func performDrop(info: DropInfo) -> Bool {
        defer { dragging = nil }
        guard let id = dragging, id != target, let from = siblings.firstIndex(of: id), let to = siblings.firstIndex(of: target) else { return false }
        move(id, target, from < to)
        return true
    }
}

/// カード以外の場所で離した（またはやめた）ときも、「つかんでいる」状態を戻す。
struct ClearDrag: DropDelegate {
    @Binding var dragging: String?
    func performDrop(info: DropInfo) -> Bool { dragging = nil; return false }
}

/// ナビゲーションバーを隠したページでも、画面の左端からのスワイプで前のページへ戻れるようにする。
struct SwipeBackEnabler: UIViewControllerRepresentable {
    /// 戻るスワイプを始めてよいのは、ページが2枚以上あるときだけ（ホームで始めると、画面が固まるため）。
    final class PopDelegate: NSObject, UIGestureRecognizerDelegate {
        weak var navigationController: UINavigationController?
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool { (navigationController?.viewControllers.count ?? 0) > 1 }
    }

    final class Holder: UIViewController {
        let popDelegate = PopDelegate()
        private weak var originalDelegate: UIGestureRecognizerDelegate?
        private weak var popGesture: UIGestureRecognizer?

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            guard let gesture = navigationController?.interactivePopGestureRecognizer else { return }
            if gesture.delegate !== popDelegate {
                restorePopDelegate()
                originalDelegate = gesture.delegate
                popGesture = gesture
            }
            popDelegate.navigationController = navigationController
            gesture.delegate = popDelegate
            gesture.isEnabled = true
        }

        override func viewWillDisappear(_ animated: Bool) {
            restorePopDelegate()
            super.viewWillDisappear(animated)
        }

        private func restorePopDelegate() {
            if let popGesture, popGesture.delegate === popDelegate { popGesture.delegate = originalDelegate }
            popGesture = nil
            originalDelegate = nil
        }

        deinit {
            let gesture = popGesture, original = originalDelegate, own = popDelegate
            Task { @MainActor in
                if let gesture, gesture.delegate === own { gesture.delegate = original }
            }
        }
    }

    func makeUIViewController(context: Context) -> Holder { Holder() }
    func updateUIViewController(_ controller: Holder, context: Context) {}
}

/// 右下に浮かぶ「＋」（いま開いているプレイリストへ曲を追加）。再生バーが出ているときは、その上に置く。
struct AddSongButton: View {
    let anchor: PopupAnchor
    let action: @MainActor (PopupAnchor) -> Void

    var body: some View {
        // ミニプレイヤーは親のVStackで独立領域になったため、追加の持ち上げ（lift）は不要
        PopupButton(anchor: anchor, action: action) {
            Image(systemName: "plus").font(.system(size: 24, weight: .bold)).foregroundStyle(Theme.accentText)
                .frame(width: 56, height: 56).background(Circle().fill(Theme.accent))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("曲を追加")
        .padding(.trailing, 18).padding(.bottom, 14)
    }
}

/// プレイリスト画面の先頭の画像の、画面上端からの位置（上のバーの濃さに使う）。
struct HeroTopKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}
