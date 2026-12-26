import SwiftUI
import UIKit

/// 設定の「うまく動かないとき」。原因を調べるための、今の状態を文字にして渡す。
struct TroublePage: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    let sync: SyncCoordinator?
    let alarms: AlarmService
    @State private var working = false

    var body: some View {
        SettingsPage("うまく動かないとき") {
            VStack(alignment: .leading, spacing: 8) {
                Note("動作の記録をコピーして送ると、原因を調べやすくなります。曲名とログインの情報は含みません。")
                Button("動作の記録をコピー", action: copy).buttonStyle(SmallButtonStyle(kind: .main, fills: true)).disabled(working)
            }
            RowGroup {
                ValueRow("アプリ", value: AppInfo.version)
                ValueRow("iOS", value: UIDevice.current.systemVersion)
                if let free = services.downloads?.freeBytes() { ValueRow("空き容量", value: byteText(free)) }
            }
        }
    }

    private func copy() {
        working = true
        Task {
            Clipboard.copy(await text())
            working = false
            Toast.show("コピーしました。")
        }
    }

    /// 曲名・URL・メールアドレス・端末内の場所は入れない。
    private func text() async -> String {
        var lines = [AppInfo.versionText, "iOS \(UIDevice.current.systemVersion)（\(Self.model)）", "日時 \(Date().formatted(.iso8601))"]
        let playlists = store.document?.playlists ?? []
        lines.append("プレイリスト \(playlists.count)個、曲 \(playlists.reduce(0) { $0 + $1.entries.count })件")
        if let downloads = services.downloads {
            let records = Array(downloads.records.values), saved = records.filter { $0.state == .completed }
            lines.append("保存 \(saved.count)件（\(byteText(saved.reduce(0) { $0 + $1.bytes }))）、保存中 \(records.filter { $0.state.inProgress }.count)件、待ち \(downloads.downloadQueue.count)件")
            if let free = downloads.freeBytes() { lines.append("空き容量 \(byteText(free))") }
            let failed = records.filter { $0.state == .failed }.sorted { $0.updatedAt > $1.updatedAt }.prefix(10)
            for record in failed {
                let when = Date(timeIntervalSince1970: record.updatedAt).formatted(.iso8601)
                lines.append("保存の失敗 \(when) \(record.kind == "video" ? "動画" : "音声")：\(ErrorText.clean(record.message ?? "理由の記録なし"))")
            }
        }
        if let status = sync?.status {
            lines.append("同期 \(status.state.rawValue)、未送信 \(status.pending)件、保留 \(status.conflicts)件" + (status.message.isEmpty ? "" : "：\(ErrorText.clean(status.message))"))
        }
        let report = await alarms.inspectOSSchedules(), permission = await alarms.permission()
        lines.append("アラーム オン\(alarms.alarms.filter(\.enabled).count)件、登録\(report.entries.count)件、未登録\(report.missing.count)件、余分\(report.orphanCount)件、違い\(report.mismatchedCount)件")
        lines.append("許可 アラーム \(Self.name(permission.alarm))、通知 \(Self.name(permission.notification))")
        if let notice = alarms.notice { lines.append("アラームの知らせ：\(ErrorText.clean(notice))") }
        return lines.joined(separator: "\n")
    }

    private static func name(_ state: AlarmAuthorization?) -> String { state.map { "\($0)" } ?? "不明" }

    private static var model: String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
    }
}
