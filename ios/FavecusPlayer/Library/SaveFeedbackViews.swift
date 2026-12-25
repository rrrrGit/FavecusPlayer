import SwiftUI

// 画面の上に短く出す知らせと、参照のない保存データの整理。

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

/// 保存タブの「どのリストにもない保存データを整理」。調べてから件数と容量を示し、確認のうえで削除する。
struct UnreferencedCleanupRow: View {
    @ObservedObject var store: LibraryStore
    @ObservedObject var downloads: DownloadService
    let disabled: Bool
    let finished: () -> Void
    @State private var found = DownloadService.Unreferenced()
    @State private var confirming = false
    @State private var working = false
    @State private var resultText: String?

    private func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
    private let unknownText = "曲の一覧を確認できなかったため、何も削除していません。少し待ってからもう一度お試しください。"

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { check() } label: {
                Label(working ? "確認・整理中…" : "どのリストにもない保存データを整理", systemImage: "tray.and.arrow.down")
            }
            .buttonStyle(.borderless)
            .disabled(disabled || working)
            Text(resultText ?? "リストから外した曲や、削除したプレイリストの曲の音声・動画・サムネイルを探します。")
                .font(.caption)
                .foregroundStyle(resultText == nil ? Theme.muted : Theme.accent)
        }
        .confirmationDialog(
            "どのリストにもない音声・動画が\(found.count)件（\(size(found.bytes))）、サムネイルが\(found.images.count)枚（\(size(found.imageBytes))）あります。この端末から削除しますか？「最近削除」にある曲の分も含まれ、曲を元に戻したときは音声・動画の保存し直しが必要です（サムネイルは、次に保存・再生・更新したときに取り直します）。元に戻せません。",
            isPresented: $confirming,
            titleVisibility: .visible
        ) {
            Button("削除する", role: .destructive) { remove() }
            Button("キャンセル", role: .cancel) {}
        }
    }

    private func check() {
        guard !working else { return }
        working = true
        resultText = nil
        Task {
            defer { working = false }
            guard let result = await downloads.unreferencedDownloads(in: store.document) else { resultText = unknownText; return }
            guard !result.isEmpty else { resultText = "整理できる保存データはありません。"; return }
            found = result
            confirming = true
        }
    }

    private func remove() {
        guard !working else { return }
        working = true
        Task {
            defer { working = false; finished() }
            guard let removed = await downloads.removeUnreferenced(found, document: { store.document }) else { resultText = unknownText; return }
            let kept = found.count - removed.count + found.images.count - removed.images
            resultText = "音声・動画\(removed.count)件とサムネイル\(removed.images)枚（計\(size(removed.bytes + removed.imageBytes))）を整理しました。" + (kept > 0 ? "\(kept)件は、使用中などのため残しました。" : "")
        }
    }
}
