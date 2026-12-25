import SwiftUI

// 画面とポップアップで共通の、選択ボタン・スイッチ・入力欄・設定の行。

/// 入らないときに折り返す横並び。
struct FlowLayout: Layout {
    var spacing: CGFloat = 7

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        let placed = place(subviews, width: width)
        return CGSize(width: width.isFinite ? width : placed.width, height: placed.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (index, point) in place(subviews, width: bounds.width).points.enumerated() {
            subviews[index].place(at: CGPoint(x: bounds.minX + point.x, y: bounds.minY + point.y), proposal: Self.fit(subviews[index], width: bounds.width))
        }
    }

    /// 1つだけで幅を超えるときは、幅に収める。
    private static func fit(_ view: LayoutSubview, width: CGFloat) -> ProposedViewSize {
        view.sizeThatFits(.unspecified).width > width ? ProposedViewSize(width: width, height: nil) : .unspecified
    }

    private func place(_ subviews: Subviews, width: CGFloat) -> (points: [CGPoint], width: CGFloat, height: CGFloat) {
        var points: [CGPoint] = [], x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(Self.fit(view, width: width))
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            points.append(CGPoint(x: x, y: y))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return (points, widest, y + rowHeight)
    }
}

/// 1つを選ぶボタンの並び。
struct Chips<Value: Hashable>: View {
    let options: [(Value, String)]
    let value: Value
    let change: (Value) -> Void

    init(_ options: [(Value, String)], value: Value, change: @escaping (Value) -> Void) {
        self.options = options
        self.value = value
        self.change = change
    }

    var body: some View {
        FlowLayout {
            ForEach(options, id: \.0) { option in
                let on = option.0 == value
                Button { change(option.0) } label: {
                    Text(option.1).font(.system(size: 14)).lineLimit(1).foregroundStyle(on ? Theme.selectedText : Theme.text)
                        .padding(.horizontal, 13).frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: 10).fill(on ? Theme.selected : Theme.chip))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(on ? Theme.accent : Theme.chipLine, lineWidth: 1))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }
}

/// 見出し付きの選択ボタン。
struct ChipField<Value: Hashable>: View {
    let title: String
    let options: [(Value, String)]
    let value: Value
    let change: (Value) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.system(size: 12)).foregroundStyle(Theme.muted)
            Chips(options, value: value, change: change).accessibilityElement(children: .contain).accessibilityLabel(title)
        }
        .padding(.horizontal, 6).padding(.top, 8).padding(.bottom, 10)
    }
}

/// 今の値を右に出し、押すとその場に選択肢が開く行。
struct PickRow<Value: Hashable>: View {
    let title: String
    let options: [(Value, String)]
    let value: Value
    var help: String?
    let change: (Value) -> Void
    @State private var open = false
    @State private var showsHelp = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 15)).foregroundStyle(Theme.text)
                if help != nil { HelpMark(title: title, open: $showsHelp) }
                Spacer(minLength: 8)
                Button { open.toggle() } label: {
                    HStack(spacing: 6) {
                        Text(options.first { $0.0 == value }?.1 ?? options.first?.1 ?? "").font(.system(size: 14)).lineLimit(1)
                        Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.popupIcon)
                    }
                    .foregroundStyle(Theme.text)
                    .padding(.leading, 12).padding(.trailing, 9).frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Color(hex: 0x1A1D29)))
                    .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.fieldLine, lineWidth: 1))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(options.first { $0.0 == value }?.1 ?? "")
            }
            .frame(minHeight: 44)
            if showsHelp, let help { HelpText(text: help) }
            if open { Chips(options, value: value) { change($0); open = false }.padding(.bottom, 8) }
        }
    }
}

/// スイッチの行。補足があるときは「?」を付け、押すとその場に開く。
struct SwitchRow: View {
    let title: String
    var help: String?
    @Binding var isOn: Bool
    @State private var showsHelp = false

    init(_ title: String, help: String? = nil, isOn: Binding<Bool>) {
        self.title = title
        self.help = help
        _isOn = isOn
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 15)).foregroundStyle(Theme.text).fixedSize(horizontal: false, vertical: true)
                if help != nil { HelpMark(title: title, open: $showsHelp) }
                Spacer(minLength: 8)
                Toggle(title, isOn: $isOn).labelsHidden().tint(Theme.switchOn)
            }
            .frame(minHeight: 44)
            if showsHelp, let help { HelpText(text: help) }
        }
    }
}

struct HelpMark: View {
    let title: String
    @Binding var open: Bool

    var body: some View {
        Button { open.toggle() } label: {
            Text("?").font(.system(size: 12, weight: .medium)).foregroundStyle(open ? Theme.accent : Color(hex: 0xA9AFC4))
                .frame(width: 20, height: 20)
                .overlay(Circle().stroke(open ? Theme.accent : Color(hex: 0x5A6079), lineWidth: 1))
                .padding(8).contentShape(Rectangle()).padding(-8)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)の説明")
    }
}

struct HelpText: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 13)).lineSpacing(3).foregroundStyle(Theme.popupText)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 8)
    }
}

/// ポップアップや入力の中の、小さなボタン。
struct SmallButtonStyle: ButtonStyle {
    enum Kind { case plain, main, danger }
    var kind = Kind.plain
    var fills = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 14, weight: .semibold))
            .lineLimit(1)
            .foregroundStyle(kind == .main ? Theme.accentText : (kind == .danger ? Theme.danger : Theme.text))
            .padding(.horizontal, 16)
            .frame(maxWidth: fills ? .infinity : nil, minHeight: 40)
            .background(RoundedRectangle(cornerRadius: 10).fill(kind == .main ? Theme.accent : Theme.control))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(kind == .main ? Theme.accent : Theme.controlLine, lineWidth: 1))
            .contentShape(Rectangle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
    }
}

/// 丸いボタンの見た目（リストの操作・再生）。
struct CircleIcon: View {
    enum Kind { case plain, on, shuffle, play }
    let icon: String
    var kind = Kind.plain

    var body: some View {
        let size: CGFloat = kind == .play ? 54 : 44
        Image(systemName: icon)
            .font(.system(size: kind == .play ? 21 : 17, weight: .medium))
            .foregroundStyle(kind == .play ? .white : (kind == .on ? Theme.accentText : (kind == .shuffle ? Theme.accent : Color(hex: 0xC9CDE0))))
            .frame(width: size, height: size)
            .background(Circle().fill(kind == .play ? Theme.play : (kind == .on ? Theme.accent : (kind == .shuffle ? Theme.shuffle : Theme.control))))
            .overlay(Circle().stroke(kind == .plain ? Theme.controlLine : (kind == .shuffle ? Theme.shuffleLine : .clear), lineWidth: 1))
            .contentShape(Circle())
    }
}

/// 選択の丸印。
struct CheckMark: View {
    let on: Bool

    var body: some View {
        ZStack {
            Circle().fill(on ? Theme.accent : .clear)
            Circle().stroke(on ? Theme.accent : Color(hex: 0x6A708A), lineWidth: 1.5)
            if on { Image(systemName: "checkmark").font(.system(size: 12, weight: .bold)).foregroundStyle(Theme.accentText) }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

extension View {
    /// 入力欄の枠。
    func fieldStyle() -> some View {
        font(.system(size: 15)).foregroundStyle(Theme.text)
            .padding(.horizontal, 12).frame(minHeight: 42)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.field))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.fieldLine, lineWidth: 1))
    }

    /// 設定などの、1行ずつの枠。
    func rowCard() -> some View {
        padding(.leading, 14).padding(.trailing, 12).padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.row))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.rowBorder, lineWidth: 1))
            .contentShape(Rectangle())
    }
}

/// 検索の入力欄。
struct SearchField: View {
    let prompt: String
    @Binding var text: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted).accessibilityHidden(true)
            TextField(prompt, text: $text).textInputAutocapitalization(.never).autocorrectionDisabled().foregroundStyle(Theme.text).submitLabel(.search)
            if !text.isEmpty {
                Button { text = "" } label: { Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.muted).frame(width: 40, height: 40).contentShape(Rectangle()) }
                    .buttonStyle(.plain).padding(.trailing, -10).accessibilityLabel("検索を消す")
            }
        }
        .font(.system(size: 14))
        .padding(.horizontal, 12).frame(height: 43)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.search))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.controlLine, lineWidth: 1))
    }
}

/// 1段落の説明や案内。
struct Note: View {
    let text: String
    var warning = false

    init(_ text: String, warning: Bool = false) {
        self.text = text
        self.warning = warning
    }

    var body: some View {
        Text(text).font(.system(size: 13)).lineSpacing(3).foregroundStyle(warning ? Theme.warning : Theme.muted)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 2).padding(.vertical, 6)
    }
}

// MARK: 設定などの行

/// 見出しと、その下に並ぶ行。
struct RowGroup<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String = "", @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if !title.isEmpty { SectionLabel(text: title).padding(.horizontal, 2).accessibilityAddTraits(.isHeader) }
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 名前と、今の値やボタンの行。
struct ValueRow<Trailing: View>: View {
    let title: String
    let detail: String?
    let value: String?
    let warning: Bool
    let trailing: Trailing

    init(_ title: String, detail: String? = nil, value: String? = nil, warning: Bool = false, @ViewBuilder trailing: () -> Trailing) {
        self.title = title
        self.detail = detail
        self.value = value
        self.warning = warning
        self.trailing = trailing()
    }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 15)).foregroundStyle(Theme.text)
                if let detail { Text(detail).font(.system(size: 12)).foregroundStyle(warning && value == nil ? Theme.warning : Theme.muted) }
            }
            .multilineTextAlignment(.leading).padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
            if let value {
                Text(value).font(.system(size: 13)).monospacedDigit().foregroundStyle(warning ? Theme.warning : Theme.muted)
                    .multilineTextAlignment(.trailing).lineLimit(2)
            }
            trailing
        }
        .rowCard()
    }
}

extension ValueRow where Trailing == EmptyView {
    init(_ title: String, detail: String? = nil, value: String? = nil, warning: Bool = false) {
        self.init(title, detail: detail, value: value, warning: warning) { EmptyView() }
    }
}

/// 押すと次の画面へ進む行の見た目。
struct LinkRow: View {
    let title: String
    var value: String?
    var warning = false

    init(_ title: String, value: String? = nil, warning: Bool = false) {
        self.title = title
        self.value = value
        self.warning = warning
    }

    var body: some View {
        ValueRow(title, value: value, warning: warning) {
            Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(Theme.faint).accessibilityHidden(true)
        }
    }
}

/// 押すと、確認のポップアップをそばに出すボタン。
struct ConfirmButton: View {
    let label: String
    var kind = SmallButtonStyle.Kind.plain
    var fills = false
    let title: String
    let message: String
    let button: String
    let run: @MainActor () -> Void

    var body: some View {
        PopupButton { anchor in
            Popup.show(from: anchor, width: 300) {
                PopupConfirm(title: title, message: message, button: button, cancel: { Popup.close() }, run: run)
            }
        } label: {
            Text(label)
        }
        .buttonStyle(SmallButtonStyle(kind: kind, fills: fills))
    }
}

/// 容量の表示。
func byteText(_ bytes: Int64) -> String {
    let formatter = ByteCountFormatter()
    formatter.countStyle = .file
    formatter.allowsNonnumericFormatting = false // 0のときに「ゼロKB」としない
    return formatter.string(fromByteCount: bytes)
}
