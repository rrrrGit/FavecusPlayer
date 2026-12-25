import SwiftUI

/// ライブラリの点検の結果（共通JSの Audit ＝ PC版と同じ規則）。報告だけで、自動では何も消さない。
struct LibraryAuditReport: Decodable, Equatable {
    struct Duplicate: Decodable, Equatable, Identifiable {
        struct Item: Decodable, Equatable, Identifiable { let id: String; let title: String }
        let playlistId: String
        let playlistName: String
        let title: String
        let entries: [Item]
        var id: String { playlistId + "/" + (entries.first?.id ?? title) }
    }
    struct Missing: Decodable, Equatable, Identifiable {
        let playlistId: String
        let playlistName: String
        let entryId: String
        let title: String
        let fileName: String
        var id: String { playlistId + "/" + entryId }
    }
    let duplicates: [Duplicate]
    let missing: [Missing]
    let checked: Int
}

extension PlaybackEngine {
    /// ライブラリの点検（重複・リンク切れ）。メディアの置き場にあるファイルの名前を、共通JSへ渡す。
    func libraryAudit() async -> LibraryAuditReport? {
        let request: [String: Any] = ["text": store.currentText, "existingFiles": Array(store.mediaFiles)]
        guard let data = try? JSONSerialization.data(withJSONObject: request),
              let reply = try? await core.callAsync("Audit", String(decoding: data, as: UTF8.self)) else { return nil }
        return try? JSONDecoder().decode(LibraryAuditReport.self, from: Data(reply.utf8))
    }
}

/// 設定の「重複とリンク切れ」。何も自動では消さない。外した曲は「最近削除」に入る。
struct AuditPage: View {
    @ObservedObject var store: LibraryStore
    let player: PlaybackEngine?
    @State private var report: LibraryAuditReport?
    @State private var loading = true

    var body: some View {
        SettingsPage("重複とリンク切れ") {
            if let report {
                if !report.duplicates.isEmpty {
                    RowGroup("同じリストに2回以上ある曲") {
                        ForEach(report.duplicates) { group in
                            ForEach(Array(group.entries.enumerated()), id: \.element.id) { index, entry in
                                row(entry.title, "\(group.playlistName)の\(index + 1)つ目", group.playlistId, entry.id)
                            }
                        }
                    }
                }
                if !report.missing.isEmpty {
                    RowGroup("ファイルが見つからない曲") {
                        ForEach(report.missing) { row($0.title, "\($0.playlistName)（\($0.fileName)）", $0.playlistId, $0.entryId) }
                    }
                }
                if report.duplicates.isEmpty, report.missing.isEmpty { Note("\(report.checked)曲を調べました。問題はありません。") }
            } else if loading {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            } else {
                Note("調べられませんでした。", warning: true)
            }
        }
        .task { await reload() }
    }

    private func row(_ title: String, _ detail: String, _ playlistId: String, _ entryId: String) -> some View {
        ValueRow(title.isEmpty ? "（無題）" : title, detail: detail) {
            Button("リストから外す") { remove(playlistId, entryId) }.buttonStyle(SmallButtonStyle()).disabled(loading)
        }
    }

    private func reload() async {
        loading = true
        report = await player?.libraryAudit()
        loading = false
    }

    private func remove(_ playlistId: String, _ entryId: String) {
        loading = true
        store.perform(["type": "remove", "playlistId": playlistId, "entryId": entryId])
        Task { await store.waitUntilIdle(); await reload() }
    }
}
