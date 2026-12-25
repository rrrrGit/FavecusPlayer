import SwiftUI

/// PC版（src/ui/style.css）と同じ配色。画面の色はここだけで決める。
enum Theme {
    static let background = Color(hex: 0x11131B)
    static let panel = Color(hex: 0x171923)
    static let transport = Color(hex: 0x191C27)
    static let line = Color(hex: 0x2B2D3C)
    static let rowLine = Color(hex: 0x242837)
    static let currentRow = Color(hex: 0x242139)
    static let control = Color(hex: 0x232633)      // 副ボタン・チップの背景
    static let controlLine = Color(hex: 0x36394B)
    static let coverLine = Color(hex: 0x34394B)
    static let text = Color(hex: 0xEDF0F8)
    static let muted = Color(hex: 0x9297AD)
    static let faint = Color(hex: 0x77819C)
    static let accent = Color(hex: 0xB1A2FF)
    static let accentText = Color(hex: 0x211B36)   // 主ボタン（アクセント色の上）の文字
    static let mint = Color(hex: 0x85D9C2)
    static let mainControl = Color(hex: 0xD7CEF9)  // ミニプレイヤーの再生ボタン
    static let warning = Color(hex: 0xE5B097)
    static let danger = Color(hex: 0xFFB6C1)       // 消す・外す操作
    static let play = Color(hex: 0x7C5CE0)         // 再生の丸いボタン
    static let shuffle = Color(hex: 0x2C2644)
    static let shuffleLine = Color(hex: 0x5B5386)
    static let switchOn = Color(hex: 0x8D7BE8)
    // 1行ずつの枠（設定の行・中のリスト）
    static let row = Color(hex: 0x1B1E2B)
    static let rowBorder = Color(hex: 0x2B2F40)
    static let listRow = Color(hex: 0x1F2230)
    static let listRowBorder = Color(hex: 0x393D55)
    // 入力欄と選択ボタン
    static let field = Color(hex: 0x121520)
    static let fieldLine = Color(hex: 0x41465B)
    static let search = Color(hex: 0x14161F)
    static let chip = Color(hex: 0x262A3A)
    static let chipLine = Color(hex: 0x3C4057)
    static let selected = Color(hex: 0x37304F)     // 選んだもの
    static let selectedText = Color(hex: 0xECE7FF)
    // ポップアップ
    static let popup = Color(hex: 0x202332)
    static let popupLine = Color(hex: 0x34384D)
    static let popupPressed = Color(hex: 0x2D3045)
    static let popupIcon = Color(hex: 0xB6BBD0)
    static let popupText = Color(hex: 0xC3C8DA)
    static let popupSelected = Color(hex: 0xCFC5FF)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

/// 小見出し：通常の表記・字間なし・落ち着いた灰色（大文字・広い字間・色の点は使わない）。
struct SectionLabel: View {
    let text: String

    var body: some View {
        Text(text).font(.system(size: 13, weight: .medium)).foregroundStyle(Theme.muted)
    }
}

/// PC版の主ボタン（アクセント色）と副ボタン。
struct PrimaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(Theme.accentText)
            .padding(.horizontal, 18).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.accent.opacity(configuration.isPressed ? 0.8 : 1)))
    }
}

struct SecondaryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .medium))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 16).padding(.vertical, 10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Theme.control.opacity(configuration.isPressed ? 0.7 : 1)))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.controlLine, lineWidth: 1))
    }
}
