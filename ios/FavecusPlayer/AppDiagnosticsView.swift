import SwiftUI

/// 設定 →「診断・アプリ情報」。バージョン・ライブラリ/キャッシュ状態・アラームOS予約診断・共通処理の速度計測をまとめる。
struct AppDiagnosticsView: View {
    @ObservedObject var store: LibraryStore
    let services: Services
    let sync: SyncCoordinator?
    let alarms: AlarmService?
    @Environment(\.dismiss) private var dismiss
    @State private var cacheSummary: (files: Int, bytes: Int64)?
    @State private var freeBytes: Int64?
    @State private var benchText = ""
    @State private var runningBench = false

    private var playlistCount: Int { store.document?.playlists.count ?? 0 }
    private var songCount: Int {
        var seen = Set<String>()
        for list in store.document?.playlists ?? [] {
            for entry in list.entries { seen.insert(entry.id) }
        }
        return seen.count
    }
    private var savedStats: (count: Int, bytes: Int64) {
        guard let downloads = services.downloads else { return (0, 0) }
        var count = 0
        var bytes: Int64 = 0
        for record in downloads.records.values where record.state == .completed {
            count += 1
            bytes += record.bytes
        }
        return (count, bytes)
    }

    var body: some View {
        NavigationStack {
            List {
                Section("アプリ情報") {
                    LabeledContent("アプリ名", value: AppInfo.name)
                    LabeledContent("バージョン", value: AppInfo.versionText)
                    if !AppInfo.stage.isEmpty {
                        LabeledContent("区分", value: AppInfo.stage)
                    }
                }
                Section("ライブラリ・容量の状態") {
                    LabeledContent("プレイリスト数", value: "\(playlistCount)件")
                    LabeledContent("曲数（重複除く）", value: "\(songCount)曲")
                    let saved = savedStats
                    LabeledContent("オフライン保存") {
                        Text("\(saved.count)件・\(ByteCountFormatter.string(fromByteCount: saved.bytes, countStyle: .file))")
                            .foregroundStyle(Theme.muted)
                            .monospacedDigit()
                    }
                    LabeledContent("サムネイルキャッシュ") {
                        if let cacheSummary {
                            Text("\(cacheSummary.files)件・\(ByteCountFormatter.string(fromByteCount: cacheSummary.bytes, countStyle: .file))")
                                .foregroundStyle(Theme.muted)
                                .monospacedDigit()
                        } else {
                            ProgressView().controlSize(.small)
                        }
                    }
                    if let freeBytes {
                        LabeledContent("端末の空き容量") {
                            Text(ByteCountFormatter.string(fromByteCount: freeBytes, countStyle: .file))
                                .foregroundStyle(Theme.muted)
                                .monospacedDigit()
                        }
                    }
                    if let sync {
                        DiagnosticsSyncRow(sync: sync)
                    }
                }
                if let alarms {
                    Section {
                        NavigationLink {
                            AlarmDiagnosticsView(service: alarms)
                        } label: {
                            Label("アラームOS予約の確認・整理", systemImage: "alarm")
                        }
                    } header: {
                        Text("アラーム診断")
                    } footer: {
                        Text("設定していない時刻に鳴る場合や予約のズレを確認・整理できます。")
                    }
                }
                Section {
                    Button {
                        runBench()
                    } label: {
                        HStack(spacing: 8) {
                            Label(runningBench ? "計測しています…" : "共通処理の速度を計測（999リスト・約1万登録）", systemImage: "speedometer")
                            if runningBench {
                                Spacer()
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(runningBench)
                    if !benchText.isEmpty {
                        Text(benchText)
                            .font(.system(.footnote, design: .monospaced))
                            .foregroundStyle(Theme.muted)
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("動作チェック")
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("診断・アプリ情報")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("閉じる") { dismiss() }
                }
            }
            .task {
                freeBytes = services.downloads?.freeBytes()
                cacheSummary = await services.artwork.cacheSummaryAsync()
            }
        }
        .tint(Theme.accent)
        .preferredColorScheme(.dark)
    }

    private func runBench() {
        runningBench = true
        benchText = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let text: String
            do {
                let core = try SharedCore(bundle: .main)
                text = try core.call("Bench", "{}")
                    .replacingOccurrences(of: ",\"", with: "\n\"")
                    .replacingOccurrences(of: "{", with: "")
                    .replacingOccurrences(of: "}", with: "")
            } catch {
                text = "失敗: \(ErrorText.safe(error))"
            }
            DispatchQueue.main.async {
                benchText = text
                runningBench = false
            }
        }
    }
}

private struct DiagnosticsSyncRow: View {
    @ObservedObject var sync: SyncCoordinator

    var body: some View {
        LabeledContent("プレイリスト同期") {
            Text(stateText)
                .foregroundStyle(sync.status.state == .error || sync.status.state == .blocked ? Theme.warning : Theme.muted)
        }
    }

    private var stateText: String {
        switch sync.status.state {
        case .blocked: return "停止中"
        case .off: return sync.status.signedIn ? "オフ（サインイン済み）" : "オフ"
        case .syncing: return "同期中"
        case .error: return "エラー"
        case .idle: return "オン"
        }
    }
}
