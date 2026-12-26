import SwiftUI

// 画面の上に短く出す知らせ。

/// 操作が終わったことの、短い知らせ（2.6秒で消える）。取り消せる操作は、下に「元に戻す」付きの知らせ（UndoBanner）が出る。
@MainActor
final class Toast: ObservableObject {
    static let shared = Toast()
    @Published private(set) var text: String?
    private var hideTask: Task<Void, Never>?

    static func show(_ text: String) { shared.show(text) }

    private func show(_ next: String) {
        text = next
        UIAccessibility.post(notification: .announcement, argument: next)
        hideTask?.cancel()
        hideTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            if !Task.isCancelled { self?.text = nil }
        }
    }
}

/// 短い知らせの表示。シートや再生画面の上には親の表示が出ないため、それぞれの画面に付ける。
private struct NoticeBanner: View {
    @StateObject private var toast = Toast.shared
    let downloads: DownloadService?

    var body: some View {
        ZStack(alignment: .top) {
            if let text = toast.text {
                NoticeText(text: text)
            } else if let downloads {
                SaveNotice(downloads: downloads)
            }
        }
        .animation(.easeOut(duration: 0.2), value: toast.text)
        .allowsHitTesting(false)
    }
}

/// 保存を受け付けたことの知らせ。
private struct SaveNotice: View {
    @ObservedObject var downloads: DownloadService

    var body: some View {
        ZStack { if let notice = downloads.saveNotice { NoticeText(text: notice.text) } }
            .animation(.easeOut(duration: 0.2), value: downloads.saveNotice)
    }
}

private struct NoticeText: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Theme.text)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 16).padding(.vertical, 12)
            .background(RoundedRectangle(cornerRadius: 12).fill(Theme.control))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.controlLine, lineWidth: 1))
            .padding(.horizontal, 16).padding(.top, 8)
            .transition(.move(edge: .top).combined(with: .opacity))
    }
}

extension View {
    func notices(_ downloads: DownloadService?) -> some View {
        overlay(alignment: .top) { NoticeBanner(downloads: downloads) }
    }
}
