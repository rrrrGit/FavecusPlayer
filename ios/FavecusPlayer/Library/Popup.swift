import SwiftUI
import UIKit

/// 押した場所のそばに出すポップアップ。画面の編集・選択は、すべてこの部品で出す（PC版の src/ui/app/01-popup.js と同じ役割）。
///
/// UIKitで直接出すのは、iOS 16.0のiPhoneでも全画面の一覧に変わらず、一覧の行が画面の外へ出ても閉じず、
/// 閉じ終わってから次の画面（共有・行き先の選択など）を出せるようにするため。
/// 重ねては出さない。確認や形式の選択は、同じポップアップの中でページを切り替える。
@MainActor
final class Popup: ObservableObject {
    static let shared = Popup()

    /// 出ている間は、お知らせ（alert）やシートを出せない。出す側は、これを見て待つ。
    @Published private(set) var isOpen = false
    private var controller: PopupController?
    private var closing = false
    private var afterClose: [@MainActor () -> Void] = []

    static func show<Content: View>(from anchor: PopupAnchor, width: CGFloat = 290, maxHeight: CGFloat = 520, @ViewBuilder content: () -> Content) {
        let view = AnyView(content())
        shared.close { shared.present(view, from: anchor, width: width, maxHeight: maxHeight) }
    }

    /// 閉じ終わってから action を実行する。出ていなければ、すぐ実行する。
    static func close(then action: (@MainActor () -> Void)? = nil) {
        shared.close(then: action)
    }

    /// 途中で閉じると困る処理の間だけ、外を押しても、お知らせが来ても、閉じないようにする。
    static func hold(_ on: Bool) {
        shared.controller?.isModalInPresentation = on
    }

    /// お知らせ（alert）を出すために閉じる。
    static func makeWay() {
        if shared.controller?.isModalInPresentation != true { shared.close(then: nil) }
    }

    /// いちばん手前の画面から、UIKitの画面（共有など）を出す。
    static func present(_ next: UIViewController) {
        shared.close {
            guard let top = topController() else { return }
            next.popoverPresentationController?.sourceView = top.view
            next.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.maxY - 80, width: 1, height: 1)
            top.present(next, animated: true)
        }
    }

    private func close(then action: (@MainActor () -> Void)?) {
        guard let controller else { action?(); return }
        if let action { afterClose.append(action) }
        guard !closing else { return }
        closing = true
        controller.dismiss(animated: true) { [weak self, weak controller] in
            if let controller { self?.finished(controller) }
        }
    }

    private func present(_ content: AnyView, from anchor: PopupAnchor, width: CGFloat, maxHeight: CGFloat) {
        guard let source = anchor.view, let window = source.window, let top = Self.topController(in: window) else { return }
        let next = PopupController(content: content, anchor: anchor, width: min(width, window.bounds.width - 20), maxHeight: min(maxHeight, window.bounds.height * 0.72))
        next.modalPresentationStyle = .popover
        guard let popover = next.popoverPresentationController else { return }
        popover.delegate = next
        popover.sourceView = top.view
        popover.sourceRect = source.convert(source.bounds, to: top.view)
        popover.permittedArrowDirections = Self.directions(for: next.preferredContentSize, around: source.convert(source.bounds, to: window), in: window)
        popover.backgroundColor = UIColor(Theme.popup)
        controller = next
        closing = false
        isOpen = true
        top.present(next, animated: true)
        // 画面の切り替えの途中などで断られたときは、出ていない状態へ戻す（以後のポップアップやお知らせを止めない）
        Task { @MainActor [weak self] in
            if next.presentingViewController == nil { self?.finished(next) }
        }
    }

    /// 中身がそのまま収まる向き。どこにも収まらないときは上下（中身を縦に送れる）。横は、幅が足りないと中身が狭くなる。
    private static func directions(for size: CGSize, around rect: CGRect, in window: UIWindow) -> UIPopoverArrowDirection {
        let area = window.bounds.inset(by: window.safeAreaInsets).insetBy(dx: 10, dy: 10), arrow: CGFloat = 14
        var found: UIPopoverArrowDirection = []
        if area.maxY - rect.maxY - arrow >= size.height { found.insert(.up) }
        if rect.minY - area.minY - arrow >= size.height { found.insert(.down) }
        if rect.minX - area.minX - arrow >= size.width { found.insert(.right) }
        if area.maxX - rect.maxX - arrow >= size.width { found.insert(.left) }
        return found.isEmpty ? [.up, .down] : found
    }

    fileprivate func willClose(_ closed: PopupController) {
        if controller === closed { closing = true }
    }

    fileprivate func finished(_ closed: PopupController) {
        guard controller === closed else { return }
        controller = nil
        closing = false
        isOpen = false
        let actions = afterClose
        afterClose = []
        for action in actions { action() }
    }

    private static func topController(in window: UIWindow? = nil) -> UIViewController? {
        let window = window ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows).first(where: \.isKeyWindow)
        var top = window?.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed { top = next }
        return top
    }
}

/// ポップアップを出す場所（押したボタン）。
final class PopupAnchor {
    weak var view: UIView?
}

private struct PopupAnchorReader: UIViewRepresentable {
    let anchor: PopupAnchor

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        anchor.view = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { anchor.view = view }
}

extension View {
    func popupAnchor(_ anchor: PopupAnchor) -> some View { background(PopupAnchorReader(anchor: anchor)) }
}

/// 押すと、そのそばにポップアップを出すボタン。
struct PopupButton<Label: View>: View {
    let action: @MainActor (PopupAnchor) -> Void
    let label: Label
    @State private var anchor: PopupAnchor

    init(anchor: PopupAnchor = PopupAnchor(), action: @escaping @MainActor (PopupAnchor) -> Void, @ViewBuilder label: () -> Label) {
        _anchor = State(initialValue: anchor)
        self.action = action
        self.label = label()
    }

    var body: some View {
        Button { action(anchor) } label: { label.popupAnchor(anchor) }
    }
}

// MARK: 中身を入れる枠

private final class PopupHeight {
    var changed: ((CGFloat) -> Void)?
}

private struct PopupFrame: View {
    let content: AnyView
    let height: PopupHeight

    var body: some View {
        ScrollView {
            PopupContent(content: content)
                .background(GeometryReader { proxy in
                    Color.clear
                        .onAppear { height.changed?(proxy.size.height) }
                        .onChange(of: proxy.size.height) { height.changed?($0) }
                })
        }
        .scrollIndicators(.hidden)
        .background(Theme.popup.ignoresSafeArea())
        .tint(Theme.accent)
        .environmentObject(AppEnvironment.shared.observer) // UIKitで出すため、親の画面の環境は引き継がれない
    }
}

private struct PopupContent: View {
    let content: AnyView
    /// 先に大きさを測るときだけ渡す。出したあとは、枠の幅に合わせる（枠が狭くなっても、端が切れない）。
    var width: CGFloat?

    var body: some View {
        content
            .font(.system(size: 15))
            .foregroundStyle(Theme.text)
            .padding(6)
            .frame(width: width, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private final class PopupController: UIHostingController<PopupFrame>, UIPopoverPresentationControllerDelegate {
    private let anchor: PopupAnchor
    private let contentWidth: CGFloat
    private let maxHeight: CGFloat

    init(content: AnyView, anchor: PopupAnchor, width: CGFloat, maxHeight: CGFloat) {
        self.anchor = anchor
        contentWidth = width
        self.maxHeight = maxHeight
        let height = PopupHeight()
        super.init(rootView: PopupFrame(content: content, height: height))
        overrideUserInterfaceStyle = .dark
        view.backgroundColor = UIColor(Theme.popup)
        // 出したあとに大きさが変わって見えないよう、先に測る
        let measured = UIHostingController(rootView: PopupContent(content: content, width: width).environmentObject(AppEnvironment.shared.observer))
            .sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        preferredContentSize = CGSize(width: width, height: min(max(measured.height, 44), maxHeight))
        height.changed = { [weak self] value in self?.fit(value) }
    }

    @available(*, unavailable)
    required dynamic init?(coder: NSCoder) { fatalError("init(coder:) は使わない") }

    private func fit(_ height: CGFloat) {
        let next = min(height, maxHeight)
        guard next > 1, abs(next - preferredContentSize.height) > 0.5 else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.preferredContentSize = CGSize(width: self.contentWidth, height: next)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        // 下の画面ごと閉じられたときなど、閉じた知らせが来ない場合の備え
        guard isBeingDismissed || presentingViewController == nil else { return }
        DispatchQueue.main.async { [self] in Popup.shared.finished(self) }
    }

    func adaptivePresentationStyle(for controller: UIPresentationController, traitCollection: UITraitCollection) -> UIModalPresentationStyle { .none }

    func presentationControllerWillDismiss(_ presentationController: UIPresentationController) { Popup.shared.willClose(self) }

    func presentationControllerDidDismiss(_ presentationController: UIPresentationController) { Popup.shared.finished(self) }

    func popoverPresentationController(_ controller: UIPopoverPresentationController, willRepositionPopoverTo rect: UnsafeMutablePointer<CGRect>, in view: AutoreleasingUnsafeMutablePointer<UIView>) {
        guard let source = anchor.view, source.window != nil else { return }
        rect.pointee = source.convert(source.bounds, to: view.pointee)
    }
}

// MARK: 中身の部品

/// 1つの操作。押すと閉じてから実行する（keepsOpen のときは、閉じずに実行する）。
struct PopupItem: View {
    let title: String
    var icon: String?
    var detail: String?
    var danger = false
    var selected = false
    var keepsOpen = false
    let action: @MainActor () -> Void

    init(_ title: String, icon: String? = nil, detail: String? = nil, danger: Bool = false, selected: Bool = false, keepsOpen: Bool = false, action: @escaping @MainActor () -> Void) {
        self.title = title
        self.icon = icon
        self.detail = detail
        self.danger = danger
        self.selected = selected
        self.keepsOpen = keepsOpen
        self.action = action
    }

    private var color: Color { danger ? Theme.danger : (selected ? Theme.popupSelected : Theme.text) }

    var body: some View {
        Button {
            if keepsOpen { action() } else { Popup.close(then: action) }
        } label: {
            HStack(spacing: 12) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 16))
                        .foregroundStyle(danger || selected ? color : Theme.popupIcon)
                        .frame(width: 22)
                }
                Text(title).foregroundStyle(color).multilineTextAlignment(.leading).frame(maxWidth: .infinity, alignment: .leading)
                if let detail { Text(detail).font(.system(size: 13)).foregroundStyle(Theme.muted) }
                if selected { Image(systemName: "checkmark").font(.system(size: 14, weight: .semibold)).foregroundStyle(color) }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .frame(minHeight: 44)
        }
        .buttonStyle(PopupItemStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct PopupItemStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(RoundedRectangle(cornerRadius: 9).fill(configuration.isPressed ? Theme.popupPressed : .clear))
            .contentShape(Rectangle())
            .opacity(isEnabled ? 1 : 0.4)
    }
}

struct PopupDivider: View {
    var body: some View { Theme.popupLine.frame(height: 1).padding(.horizontal, 6).padding(.vertical, 5) }
}

/// 見出し。back を渡すと、前のページへ戻るボタンを付ける。
struct PopupTitle: View {
    let text: String
    var back: (() -> Void)?

    init(_ text: String, back: (() -> Void)? = nil) {
        self.text = text
        self.back = back
    }

    var body: some View {
        HStack(spacing: 2) {
            if let back {
                Button(action: back) {
                    Image(systemName: "chevron.left").font(.system(size: 15, weight: .semibold)).foregroundStyle(Theme.popupIcon).frame(width: 36, height: 36).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("戻る")
            }
            Text(text).font(.system(size: 15, weight: .semibold)).lineLimit(3).accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
        }
        .padding(.leading, back == nil ? 8 : 0).padding(.trailing, 8)
        .padding(.vertical, back == nil ? 8 : 2)
    }
}

struct PopupText: View {
    let text: String
    var warning = false

    init(_ text: String, warning: Bool = false) {
        self.text = text
        self.warning = warning
    }

    var body: some View {
        Text(text).font(.system(size: 13)).lineSpacing(3).foregroundStyle(warning ? Theme.warning : Theme.popupText)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8).padding(.top, 4).padding(.bottom, 8)
    }
}

/// 右寄せのボタンの列。
struct PopupButtons<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: 8) { Spacer(minLength: 0); content }
            .padding(.horizontal, 4).padding(.top, 8).padding(.bottom, 4)
    }
}

/// 取り消しにくい操作の確認（ポップアップの中の1ページ）。
struct PopupConfirm<Extra: View>: View {
    let title: String
    let message: String
    let button: String
    let cancel: @MainActor () -> Void
    let run: @MainActor () -> Void
    @ViewBuilder let extra: Extra

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            PopupTitle(title)
            PopupText(message)
            extra
            PopupButtons {
                Button("キャンセル", action: cancel).buttonStyle(SmallButtonStyle())
                Button(button) { Popup.close(then: run) }.buttonStyle(SmallButtonStyle(kind: .danger))
            }
        }
    }
}

extension PopupConfirm where Extra == EmptyView {
    init(title: String, message: String, button: String, cancel: @escaping @MainActor () -> Void, run: @escaping @MainActor () -> Void) {
        self.init(title: title, message: message, button: button, cancel: cancel, run: run) { EmptyView() }
    }
}

/// 名前の入力欄。確定・ほかの場所を押したとき・閉じたときに保存する。空にしたときは、元の名前へ戻す。
struct NameField: View {
    let label: String
    let limit: Int
    let save: (String) -> Void
    @State private var text: String
    @State private var saved: String
    @FocusState private var focused: Bool

    init(label: String, value: String, limit: Int, save: @escaping (String) -> Void) {
        self.label = label
        self.limit = limit
        self.save = save
        _text = State(initialValue: value)
        _saved = State(initialValue: value)
    }

    private func commit() {
        let name = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit))
        guard !name.isEmpty else { text = saved; return }
        guard name != saved else { return }
        saved = name
        save(name)
    }

    var body: some View {
        TextField(label, text: $text)
            .focused($focused)
            .submitLabel(.done)
            .onSubmit(commit)
            .onChange(of: focused) { if !$0 { commit() } }
            .onDisappear(perform: commit)
            .fieldStyle()
            .padding(.horizontal, 6).padding(.top, 8).padding(.bottom, 10)
            .accessibilityLabel(label)
    }
}
