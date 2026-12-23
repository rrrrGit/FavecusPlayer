import SwiftUI

// 保存の受付の知らせ・保存の操作・参照のない保存データの整理。

/// 保存を受け付けたことを、画面の上に短く知らせる。シートや再生画面の上には親の表示が出ないため、それぞれの画面に付ける。
private struct SaveNoticeBanner: View {
    @ObservedObject var downloads: DownloadService

    var body: some View {
        ZStack {
            if let notice = downloads.saveNotice {
                Label(notice.text, systemImage: notice.symbol)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Theme.control))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.controlLine, lineWidth: 1))
                    .padding(.horizontal, 16).padding(.top, 8)
                    .transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: downloads.saveNotice)
        .allowsHitTesting(false)
    }
}

extension View {
    func saveNotice(_ downloads: DownloadService?) -> some View {
        overlay(alignment: .top) { if let downloads { SaveNoticeBanner(downloads: downloads) } }
    }
}

/// 曲の保存・取り消し・保存データの削除の操作（曲の行と再生画面で共通）。
@MainActor
func saveActions(entry: EntryItem, key: String, downloads: DownloadService) -> [RowAction] {
    var result: [RowAction] = []
    for (kind, label) in [("audio", "音声"), ("video", "動画")] {
        let state = downloads.record(key: key, kind: kind)?.state
        if state?.inProgress == true {
            result.append(RowAction(icon: "xmark.circle", title: "\(label)の保存を取り消す", destructive: true) { downloads.cancel(key: key, kind: kind) })
        } else if downloads.isWaiting(key: key, kind: kind) {
            result.append(RowAction(icon: "xmark.circle", title: "\(label)の保存待ちを取り消す", destructive: true) { downloads.cancel(key: key, kind: kind) })
        } else if state == .completed {
            result.append(RowAction(
                icon: "trash",
                title: "\(label)の保存を削除",
                destructive: true,
                confirmMessage: "この端末に保存した\(label)データを削除しますか？曲やプレイリストは消えません。"
            ) { Task { await downloads.remove(key: key, kind: kind) } })
        } else if !downloads.covered(key: key, kind: kind) {
            let title = kind == "video" ? "動画を保存（\(DownloadService.preferredHeight)p）" : "音声を保存"
            result.append(RowAction(icon: kind == "video" ? "film" : "arrow.down.circle", title: title) { downloads.save(entry: entry, kind: kind) })
        }
    }
    return result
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
